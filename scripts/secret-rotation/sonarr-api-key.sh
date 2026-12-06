# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Sonarr's API key on servarr.
#
# Source of truth: servarr sonarr.env (SONARR__AUTH__APIKEY, overrides
# config.xml; an ExecStartPre copies it into config.xml). sops restartUnits
# restarts sonarr on the push-deploy, which retires the old key at once.
# Copies and consumers:
#   doc1 arr-api-keys.env SONARR_API_KEY (arr agent, personal-assistant
#     scripts/sonarr-api: read per call)
#   Prowlarr's "Sonarr" application (Prowlarr DB): updated in verify via
#     Prowlarr's API, which tests the connection
#   Seerr's sonarr entry (doc2 settings.json): updated in verify via Seerr's
#     API, then its connection test
#   Maintainerr's sonarr entry (doc2 maintainerr.sqlite): same, via its API
# docs/wiki/infrastructure/secret-rotation.md
. "$src/scripts/secret-rotation/_arr.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=(
  "secrets/hosts/servarr/sonarr.env:SONARR__AUTH__APIKEY"
  "secrets/hosts/proxmox-vm/arr-api-keys.env:SONARR_API_KEY"
)
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)
# shellcheck disable=SC2034
PUSH_HOSTS=(servarr)

preflight() {
  local doc1
  doc1=$(_arr_sops_file secrets/hosts/proxmox-vm/arr-api-keys.env SONARR_API_KEY doc1-copy) || return 1
  cmp -s "$OLD" "$doc1" || { echo "doc1 copy differs from servarr's sonarr.env" >&2; return 1; }
  _arr_expect 200 "$OLD" sonarr /system/status || return 1
  echo "old Sonarr key works; both sops copies agree" >&2
}

new_value() { (umask 077 && openssl rand -hex 16 > "$NEW"); }

verify() {
  _arr_verify_app sonarr SONARR__AUTH__APIKEY SONARR_API_KEY || return 1
  _arr_retry 6 _arr_prowlarr_set_app_key Sonarr || return 1
  _arr_retry 6 _arr_seerr_set_key sonarr || return 1
  _arr_retry 6 _arr_maintainerr_set_key sonarr || return 1
  _arr_pa_script_ok sonarr
}

revoke_old() { _arr_old_refused sonarr; }
