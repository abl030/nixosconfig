# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Prowlarr's API key on servarr.
#
# Source of truth: servarr prowlarr.env (PROWLARR__AUTH__APIKEY, overrides
# config.xml; an ExecStartPre copies it into config.xml). sops restartUnits
# restarts prowlarr on the push-deploy, which retires the old key at once.
# Copies and consumers:
#   doc1 arr-api-keys.env PROWLARR_API_KEY (arr agent: read per call)
#   every indexer Prowlarr synced into Radarr and Sonarr (Torznab/Newznab
#     entries at localhost:9696 carry Prowlarr's key): verify runs a forced
#     ApplicationIndexerSync, then writes the key into each of them with a
#     forceSave PUT (the sync skips indexers whose save-time test fails, e.g.
#     a 429 backoff), then tests them from each app
#   Shelfarr (doc2 setting prowlarr_api_key): rails runner SettingsService
#   ReadMeABook (doc2, stored encrypted): its admin settings API
#   Old copies that are history, not consumers: Radarr/RMAB download history
#   URLs, Prowlarr-side logs.
# Prowlarr's "Readarr" application (tower 192.168.1.2:8787) is a dead entry
# (no Readarr there since the tower clean-up); its sync step fails either way.
# docs/wiki/infrastructure/secret-rotation.md
. "$src/scripts/secret-rotation/_arr.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=(
  "secrets/hosts/servarr/prowlarr.env:PROWLARR__AUTH__APIKEY"
  "secrets/hosts/proxmox-vm/arr-api-keys.env:PROWLARR_API_KEY"
)
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)
# shellcheck disable=SC2034
PUSH_HOSTS=(servarr)

_prowlarr_app_keys() { # app keys for the indexer tests, from the current repo
  _arr_sops_file secrets/hosts/servarr/radarr.env RADARR__AUTH__APIKEY radarr-key > /dev/null &&
    _arr_sops_file secrets/hosts/servarr/sonarr.env SONARR__AUTH__APIKEY sonarr-key > /dev/null
}

preflight() {
  local doc1 w
  w=$(_arr_work)
  doc1=$(_arr_sops_file secrets/hosts/proxmox-vm/arr-api-keys.env PROWLARR_API_KEY doc1-copy) || return 1
  cmp -s "$OLD" "$doc1" || { echo "doc1 copy differs from servarr's prowlarr.env" >&2; return 1; }
  _arr_expect 200 "$OLD" prowlarr /system/status || return 1
  _prowlarr_app_keys || return 1
  _arr_test_prowlarr_indexers radarr "$w/radarr-key" || return 1
  _arr_test_prowlarr_indexers sonarr "$w/sonarr-key" || return 1
  echo "old Prowlarr key works; both sops copies agree" >&2
}

new_value() { (umask 077 && openssl rand -hex 16 > "$NEW"); }

_prowlarr_apps_ok() {
  local w
  w=$(_arr_work)
  _arr_test_prowlarr_indexers radarr "$w/radarr-key" && _arr_test_prowlarr_indexers sonarr "$w/sonarr-key"
}

verify() {
  _arr_verify_app prowlarr PROWLARR__AUTH__APIKEY PROWLARR_API_KEY || return 1
  _prowlarr_app_keys || return 1
  local w
  w=$(_arr_work)
  _arr_prowlarr_sync "$NEW"
  _arr_set_prowlarr_key_in_app radarr "$w/radarr-key" || return 1
  _arr_set_prowlarr_key_in_app sonarr "$w/sonarr-key" || return 1
  _arr_retry 6 _prowlarr_apps_ok || return 1
  _arr_retry 3 _arr_shelfarr_set_prowlarr || return 1
  _arr_rmab_set_prowlarr
}

revoke_old() { _arr_old_refused prowlarr; }
