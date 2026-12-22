# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: NZBHydra2's API key (usenet guest on
# the downloads VM, https://nzbhydra.ablz.au). Hydra owns its config, so it keeps its
# key in its own nzbhydra.yml; sops holds doc1's copy for the arr agent.
#
# apply_in_app (before the push, undone by rollback_in_app):
#   1. Hydra: main.apiKey via its config API (GET + PUT /internalapi/config;
#      Hydra runs with authType NONE, so the API needs no login). The change
#      is live at once: the old key gets error 100.
#   2. Prowlarr's "NZBHydra2" Newznab indexer: apiKey via Prowlarr's API (the
#      PUT tests the indexer with the new key).
# Radarr/Sonarr reach Hydra only through Prowlarr (their "NZBHydra2
# (Prowlarr)" indexer carries Prowlarr's key), so nothing there changes.
# docs/wiki/infrastructure/secret-rotation.md
. "$src/scripts/secret-rotation/_arr.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/proxmox-vm/arr-api-keys.env:NZBHYDRA_API_KEY")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)

HYDRA_URL=https://nzbhydra.ablz.au

# Newznab caps with the key in <file>: ok, refused (error 100) or other.
_hydra_caps() { # <key file>
  local w
  w=$(_arr_work)
  printf 'url = "%s/api?t=caps&apikey=%s"\n' "$HYDRA_URL" "$(cat "$1")" |
    curl -s -o "$w/caps.xml" --max-time 30 --config -
  if grep -q '<caps' "$w/caps.xml"; then echo ok; elif grep -q 'code="100"' "$w/caps.xml"; then echo refused; else echo other; fi
}

# Set Hydra's main.apiKey to the value in <file>.
_hydra_set_key() { # <key file>
  local w code xsrf
  w=$(_arr_work)
  # Hydra's Spring CSRF: echo the HYDRA-XSRF-TOKEN cookie as X-XSRF-TOKEN.
  (umask 077 && curl -s -c "$w/hydra.jar" -o "$w/hydra.json" -w '%{http_code}' --max-time 30 "$HYDRA_URL/internalapi/config" > "$w/code") || return 1
  [ "$(cat "$w/code")" = 200 ] || { echo "Hydra config GET: HTTP $(cat "$w/code")" >&2; return 1; }
  xsrf=$(awk '$6 == "HYDRA-XSRF-TOKEN" { print $7 }' "$w/hydra.jar" | tail -1)
  (umask 077 && jq --rawfile k "$1" '.main.apiKey = ($k|rtrimstr("\n"))' "$w/hydra.json" > "$w/hydra-put.json") || return 1
  code=$(printf 'header = "X-XSRF-TOKEN: %s"\n' "$xsrf" |
    curl -s -b "$w/hydra.jar" -o "$w/hydra-res.json" -w '%{http_code}' --max-time 60 -X PUT --config - \
      -H 'Content-Type: application/json' --data-binary "@$w/hydra-put.json" "$HYDRA_URL/internalapi/config")
  shred -u "$w/hydra.json" "$w/hydra-put.json" "$w/hydra.jar"
  # The reply echoes the whole config (secrets): read only the error list.
  local errs
  errs=$(jq -c '.errorMessages // ["no errorMessages field"]' "$w/hydra-res.json" 2>/dev/null || echo '["unparsable reply"]')
  shred -u "$w/hydra-res.json"
  [ "$code" = 200 ] && [ "$errs" = '[]' ] || { echo "Hydra config PUT: HTTP $code, errors $errs" >&2; return 1; }
}

# Prowlarr's NZBHydra2 indexer: set its apiKey to the value in <file>.
_hydra_prowlarr_set() { # <key file>
  local w pk code id
  w=$(_arr_work)
  pk=$(_arr_sops_file secrets/hosts/servarr/prowlarr.env PROWLARR__AUTH__APIKEY prowlarr-key) || return 1
  code=$(_arr "$pk" prowlarr GET /indexer "$w/pidx.json")
  [ "$code" = 200 ] || { echo "Prowlarr indexers: HTTP $code" >&2; return 1; }
  (umask 077 && jq --rawfile k "$1" -e '[.[]|select(.implementation=="Newznab" and any(.fields[]; .name=="baseUrl" and .value=="https://nzbhydra.ablz.au"))] | if length==1 then .[0]|del(.message)|.fields|=map(if .name=="apiKey" then .value=($k|rtrimstr("\n")) else . end) else error("want one Hydra indexer") end' \
    "$w/pidx.json" > "$w/pone.json") || return 1
  id=$(jq -r .id "$w/pone.json")
  code=$(_arr "$pk" prowlarr PUT "/indexer/$id" "$w/pput.json" "$w/pone.json")
  shred -u "$w/pone.json" "$w/pput.json" 2>/dev/null || true
  [ "$code" = 202 ] || [ "$code" = 200 ] || { echo "Prowlarr PUT Hydra indexer: HTTP $code" >&2; return 1; }
  printf '%s' "$id" > "$w/hydra-idx-id"
}

preflight() {
  local w pk code
  w=$(_arr_work)
  [ "$(_hydra_caps "$OLD")" = ok ] || { echo "old Hydra key not accepted" >&2; return 1; }
  (umask 077 && curl -s -o "$w/hydra.json" --max-time 30 "$HYDRA_URL/internalapi/config") || return 1
  jq -j .main.apiKey "$w/hydra.json" | cmp -s - "$OLD" || { shred -u "$w/hydra.json"; echo "Hydra's live key differs from doc1's copy" >&2; return 1; }
  shred -u "$w/hydra.json"
  pk=$(_arr_sops_file secrets/hosts/servarr/prowlarr.env PROWLARR__AUTH__APIKEY prowlarr-key) || return 1
  code=$(_arr "$pk" prowlarr GET /indexer "$w/pidx.json")
  [ "$code" = 200 ] && [ "$(jq '[.[]|select(.implementation=="Newznab" and any(.fields[]; .name=="baseUrl" and .value=="https://nzbhydra.ablz.au"))]|length' "$w/pidx.json")" = 1 ] ||
    { echo "Prowlarr has no single Hydra indexer" >&2; return 1; }
  echo "old Hydra key works and matches Hydra's config; Prowlarr's Hydra indexer found" >&2
}

new_value() { (umask 077 && openssl rand -hex 16 > "$NEW"); }

apply_in_app() {
  _hydra_set_key "$NEW" || return 1
  [ "$(_hydra_caps "$NEW")" = ok ] || { echo "Hydra refuses the new key after the change" >&2; return 1; }
  _hydra_prowlarr_set "$NEW" || return 1
  echo "Hydra and Prowlarr's Hydra indexer now hold the new key" >&2
}

rollback_in_app() {
  _hydra_set_key "$OLD" && _hydra_prowlarr_set "$OLD"
}

verify() {
  local w pk code n
  w=$(_arr_work)
  [ "$(_hydra_caps "$NEW")" = ok ] || { echo "Hydra refuses the new key" >&2; return 1; }
  _arr_rendered_ok proxmox-vm /run/secrets/arr-api-keys NZBHYDRA_API_KEY || { echo "doc1 arr-api-keys does not hold the new key" >&2; return 1; }
  pk=$(_arr_sops_file secrets/hosts/servarr/prowlarr.env PROWLARR__AUTH__APIKEY prowlarr-key) || return 1
  code=$(_arr "$pk" prowlarr GET "/search?query=1080p&indexerIds=$(cat "$w/hydra-idx-id")&limit=5" "$w/search.json")
  n=$(jq length "$w/search.json" 2>/dev/null || echo 0)
  [ "$code" = 200 ] && [ "$n" -gt 0 ] || { echo "Prowlarr search through Hydra: HTTP $code, $n results" >&2; return 1; }
  echo "verified: Hydra accepts the new key from doc1's copy; Prowlarr search through Hydra returns $n results" >&2
}

revoke_old() {
  [ "$(_hydra_caps "$OLD")" = refused ] || { echo "Hydra still accepts the old key" >&2; return 1; }
  echo "verified: Hydra refuses the old key (error 100)" >&2
}
