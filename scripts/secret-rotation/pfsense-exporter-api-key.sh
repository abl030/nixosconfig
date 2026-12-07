# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: PFSENSE_API_KEY in doc2's
# pfsense-exporter.env, the read-only REST API key (pfSense user
# metrics-exporter-ro, #234) the pfsense-exporter container scrapes with.
#
# new_value mints a new key for that user on pfSense (see _pfsense.sh for why
# it goes through command_prompt); rollback_in_app deletes it again if the run
# stops before the push. The exporter's ExecStartPre writes the key into its
# config.yml, so the unit restarts after deploy. verify: config.yml holds the
# new key and the exporter scrapes; revoke_old deletes the old key (matched by
# hash), checks it is gone from the key store, and scrapes again.
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_pfsense.sh
. "$src/scripts/secret-rotation/_pfsense.sh"

PFE_USER=metrics-exporter-ro
# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/doc2/pfsense-exporter.env:PFSENSE_API_KEY")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)
# shellcheck disable=SC2034
RESTART=("doc2:podman-pfsense-exporter.service")

# The exporter's series count for pfSense; >0 interface series means it scraped.
_pfe_scrape() {
  local i n
  for i in $(seq 1 12); do
    n=$(ssh -o BatchMode=yes doc2 'curl -s --max-time 90 "http://127.0.0.1:9945/metrics?target=192.168.1.1" | grep -c "^pfsense_interface_up"' 2>/dev/null || true)
    [ "${n:-0}" -gt 0 ] && { printf '%s' "$n"; return 0; }
    [ "$i" = 12 ] || sleep 10
  done
  return 1
}

preflight() {
  local k
  [ -r "$PF_ENV" ] || { echo "$PF_ENV unreadable (doc1 only)" >&2; return 1; }
  k=$(_pf_key_for "$OLD") || return 1
  [ "$(jq -r .username <<< "$k")" = "$PFE_USER" ] || { echo "current key is not a stored $PFE_USER key" >&2; return 1; }
  [ "$(_pf_status "$OLD")" = 200 ] || { echo "current key does not authenticate" >&2; return 1; }
  echo "current key: id $(jq -r .id <<< "$k") user $PFE_USER" >&2
}

new_value() {
  _pf_mint "$PFE_USER" "$PFE_USER $(date +%F)" "$NEW" || return 1
  [ "$(_pf_status "$NEW")" = 200 ] || { echo "new key does not authenticate" >&2; return 1; }
}

apply_in_app() { :; } # minted in new_value; this only arms rollback_in_app

rollback_in_app() { _pf_delete "$NEW" "$PFE_USER"; }

verify() {
  local want got n
  want=$(sha256sum < "$NEW" | cut -d' ' -f1)
  # shellcheck disable=SC2016 # runs on doc2
  got=$(ssh -o BatchMode=yes doc2 'sudo grep -m1 "^ *key:" /var/lib/pfsense-exporter/config.yml | sed "s/^ *key: *//" | tr -d "\n" | sha256sum | cut -d" " -f1')
  [ "$got" = "$want" ] || { echo "doc2 exporter config does not hold the new key" >&2; return 1; }
  n=$(_pfe_scrape) || { echo "exporter does not scrape pfSense with the new key" >&2; return 1; }
  echo "verified: doc2 exporter config holds the new key; scrape OK ($n interface series)" >&2
}

revoke_old() {
  local n
  _pf_delete "$OLD" "$PFE_USER" || return 1
  n=$(_pfe_scrape) || { echo "exporter stopped scraping after the old key was deleted" >&2; return 1; }
  echo "verified: exporter still scrapes after revoke ($n interface series)" >&2
}

after() {
  echo "Not a human login; nothing for brain."
}
