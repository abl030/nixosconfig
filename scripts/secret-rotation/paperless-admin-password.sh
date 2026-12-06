# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: doc2's paperless-admin-password, the
# NixOS services.paperless.passwordFile. It is a bootstrap value only: the
# scheduler's preStart runs `manage_superuser`, which creates a superuser
# named "admin" when the database has no superuser yet, and otherwise does
# nothing. The live database has no "admin" account (the owner logs in as his
# own superuser, whose password is not in sops), so this value logs in to
# nothing today; it matters only if Paperless is rebuilt from an empty DB.
# The paperless MCP on doc1 uses a DRF token (PAPERLESS_TOKEN), not this.
#
# preStart also keeps "admin:<password>" in <dataDir>/superuser-state and
# re-runs manage_superuser when it differs, so the scheduler is restarted to
# replace the old value there. No UI login changes; nothing for brain.
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/doc2/paperless-admin-password:data")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)
# doc2 gives abl030 passwordless sudo, so the driver's RESTART reaches it.
# shellcheck disable=SC2034
RESTART=("doc2:paperless-scheduler.service")

PAPERLESS_STATE=/mnt/virtio/paperless/superuser-state

# sha256 (hex only) of stdin, and of a root-only file on doc2.
_sha() { sha256sum | cut -d' ' -f1; }
_doc2_sha() { ssh -o BatchMode=yes doc2 "sudo sha256sum $1" | cut -d' ' -f1; }

preflight() {
  [ "$(_doc2_sha "$PAPERLESS_STATE")" = "$(printf 'admin:%s\n' "$(cat "$OLD")" | _sha)" ] ||
    { echo "superuser-state on doc2 does not hold admin:<current value>" >&2; return 1; }
  echo "doc2 superuser-state matches the current value" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
}

verify() {
  local state code tok
  [ "$(_doc2_sha /run/secrets/paperless/password)" = "$(_sha < "$NEW")" ] ||
    { echo "doc2 /run/secrets/paperless/password does not hold the new value" >&2; return 1; }
  state=$(ssh -o BatchMode=yes doc2 'systemctl is-active paperless-scheduler.service paperless-web.service' | sort -u)
  [ "$state" = active ] || { echo "paperless units not active after restart: $state" >&2; return 1; }
  [ "$(_doc2_sha "$PAPERLESS_STATE")" = "$(printf 'admin:%s\n' "$(cat "$NEW")" | _sha)" ] ||
    { echo "superuser-state on doc2 still holds the old value" >&2; return 1; }
  # Paperless serves its API again, checked with the doc1 MCP's token.
  tok=${OLD%/*}/paperless-token
  (umask 077 && cd "${wt:-$src}" && sops -d --extract '["PAPERLESS_TOKEN"]' secrets/hosts/proxmox-vm/paperless-mcp.env > "$tok") || return 1
  # The scheduler restart also restarts paperless-web (it Requires= the
  # scheduler); the web workers need a moment before nginx stops answering 502.
  for _ in $(seq 1 30); do
    code=$(printf 'header = "Authorization: Token %s"\n' "$(cat "$tok")" |
      curl -s -o /dev/null -w '%{http_code}' --max-time 30 --config - https://paperless.ablz.au/api/profile/)
    [ "$code" = 200 ] && break
    sleep 5
  done
  [ "$code" = 200 ] || { echo "paperless API answers HTTP $code to the MCP token" >&2; return 1; }
  echo "verified: doc2 renders the new value, scheduler restarted and rewrote superuser-state, API 200" >&2
}

after() {
  echo "No account uses this value; the owner's own Paperless login is unchanged."
}
