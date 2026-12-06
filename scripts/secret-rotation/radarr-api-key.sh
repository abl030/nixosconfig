# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Radarr's API key on servarr.
#
# Source of truth: servarr radarr.env (RADARR__AUTH__APIKEY, overrides
# config.xml; an ExecStartPre copies it into config.xml). sops restartUnits
# restarts radarr on the push-deploy, which retires the old key at once.
# Copies and consumers:
#   doc1 arr-api-keys.env RADARR_API_KEY (arr agent, personal-assistant
#     scripts/radarr-api: read per call)
#   Prowlarr's "Radarr" application (Prowlarr DB): updated in verify via
#     Prowlarr's API, which tests the connection
#   Seerr's radarr entry (doc2 settings.json): updated in verify via Seerr's
#     API, then its connection test
#   Maintainerr's radarr entry (doc2 maintainerr.sqlite): same, via its API
# docs/wiki/infrastructure/secret-rotation.md
. "$src/scripts/secret-rotation/_arr.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=(
  "secrets/hosts/servarr/radarr.env:RADARR__AUTH__APIKEY"
  "secrets/hosts/proxmox-vm/arr-api-keys.env:RADARR_API_KEY"
)
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)
# shellcheck disable=SC2034
PUSH_HOSTS=(servarr)

preflight() {
  local doc1
  doc1=$(_arr_sops_file secrets/hosts/proxmox-vm/arr-api-keys.env RADARR_API_KEY doc1-copy) || return 1
  cmp -s "$OLD" "$doc1" || { echo "doc1 copy differs from servarr's radarr.env" >&2; return 1; }
  _arr_expect 200 "$OLD" radarr /system/status || return 1
  echo "old Radarr key works; both sops copies agree" >&2
}

new_value() { (umask 077 && openssl rand -hex 16 > "$NEW"); }

verify() {
  _arr_verify_app radarr RADARR__AUTH__APIKEY RADARR_API_KEY || return 1
  _arr_retry 6 _arr_prowlarr_set_app_key Radarr || return 1
  _arr_retry 6 _arr_seerr_set_key radarr || return 1
  _arr_retry 6 _arr_maintainerr_set_key radarr || return 1
  _arr_pa_script_ok radarr
}

revoke_old() { _arr_old_refused radarr; }
