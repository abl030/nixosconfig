# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: PFSENSE_API_KEY in doc1's pfsense-mcp.env,
# the full-control REST API key (pfSense user admin) that scripts/pfsense-api
# and the pfsense agent use from /run/secrets/mcp/pfsense.env.
#
# new_value mints a new admin key on pfSense (see _pfsense.sh for why it goes
# through command_prompt); rollback_in_app deletes it again if the run stops
# before the push. pfsense-api reads the env file per call, so nothing
# restarts. revoke_old (by then running on the new key) deletes the old key,
# matched by hash, and checks it is gone from the key store.
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_pfsense.sh
. "$src/scripts/secret-rotation/_pfsense.sh"

PFM_USER="admin"
# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/proxmox-vm/pfsense-mcp.env:PFSENSE_API_KEY")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)

preflight() {
  local k
  [ -r "$PF_ENV" ] || { echo "$PF_ENV unreadable (doc1 only)" >&2; return 1; }
  grep -m1 '^PFSENSE_API_KEY=' "$PF_ENV" | cut -d= -f2- | tr -d '\n' | cmp -s - "$OLD" ||
    { echo "rendered PFSENSE_API_KEY differs from sops" >&2; return 1; }
  k=$(_pf_key_for "$OLD") || return 1
  [ "$(jq -r .username <<< "$k")" = "$PFM_USER" ] || { echo "current key is not a stored $PFM_USER key" >&2; return 1; }
  echo "current key: id $(jq -r .id <<< "$k") user $PFM_USER descr '$(jq -r .descr <<< "$k")'" >&2
}

new_value() {
  _pf_mint "$PFM_USER" "doc1 pfsense-api $(date +%F)" "$NEW" || return 1
  [ "$(_pf_status "$NEW")" = 200 ] || { echo "new key does not authenticate" >&2; return 1; }
}

apply_in_app() { :; } # minted in new_value; this only arms rollback_in_app

rollback_in_app() { _pf_delete "$NEW" "$PFM_USER"; }

verify() {
  local v
  grep -m1 '^PFSENSE_API_KEY=' "$PF_ENV" | cut -d= -f2- | tr -d '\n' | cmp -s - "$NEW" ||
    { echo "doc1 does not render the new key" >&2; return 1; }
  v=$("$PF_API" GET /api/v2/system/version 2>/dev/null | jq -r '.data.version // empty') || v=
  [ -n "$v" ] || { echo "scripts/pfsense-api fails with the rendered key" >&2; return 1; }
  echo "verified: doc1 renders the new key; scripts/pfsense-api works (pfSense $v)" >&2
}

revoke_old() { _pf_delete "$OLD" "$PFM_USER"; }

after() {
  echo "Not a human login; nothing for brain."
}
