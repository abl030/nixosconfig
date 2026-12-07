# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: the winery-history collector's Home
# Assistant token (HA_TOKEN in proxmox-vm/winery-history.env), a long-lived
# token of the local-only, read-only HA user winery_history_archive. Rendered
# to /run/secrets/winery-history/env (root 0400) and handed to the hourly
# winery-history.service via LoadCredential, so each run reads it afresh.
# new_value mints a token for the same user with the old one; verify runs the
# collector now; revoke_old deletes the old token's refresh token (_ha_ws.py).
# docs/wiki/services/winery-history.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/proxmox-vm/winery-history.env:HA_TOKEN")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)

WH_ENV=/run/secrets/winery-history/env
WH_URL=https://home.ablz.au
HA_WS=$src/scripts/secret-rotation/_ha_ws.py
_ha() { python3 -I "$HA_WS" "$1" "$WH_URL" "${@:2}"; }
_sha() { tr -d '\n' | sha256sum | cut -d' ' -f1; }

preflight() {
  local r
  r=$(_ha check "$OLD")
  [ "$r" = ok ] || { echo "current winery HA token gets '$r'" >&2; return 1; }
  sudo -n true || { echo "need sudo on doc1 to read $WH_ENV" >&2; return 1; }
  echo "current winery HA token accepted ($(_ha whoami "$OLD" | cut -d' ' -f2))" >&2
}

new_value() {
  _ha mint "$OLD" "winery-history $(date +%Y-%m-%dT%H%M)" "$NEW"
}

verify() {
  [ "$(sudo sed -n 's/^HA_TOKEN=//p' "$WH_ENV" | _sha)" = "$(_sha < "$NEW")" ] ||
    { echo "$WH_ENV does not hold the new token" >&2; return 1; }
  # Oneshot: start blocks until the collector exits and fails if it does.
  sudo systemctl start winery-history.service || { echo "winery-history.service failed with the new token" >&2; return 1; }
  [ "$(systemctl show -p Result --value winery-history.service)" = success ] ||
    { echo "winery-history.service did not succeed" >&2; return 1; }
  echo "verified: $WH_ENV holds the new token; winery-history ran OK with it" >&2
}

revoke_old() {
  local r
  _ha revoke "$NEW" "$OLD" || return 1
  r=$(_ha check "$OLD")
  [ "$r" = refused ] || { echo "old winery HA token gets '$r' after revoke" >&2; return 1; }
  r=$(_ha check "$NEW")
  [ "$r" = ok ] || { echo "new winery HA token gets '$r' after revoke" >&2; return 1; }
  echo "verified: old winery HA token refused, new ok" >&2
}
