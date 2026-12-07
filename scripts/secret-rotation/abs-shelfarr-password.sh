# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: the password of ABS user "shelfarr"
# (abs_password in doc2's shelfarr-bootstrap.json). A service account: Shelfarr
# itself uses the account's API key (abs-shelfarr-api-key), not this login,
# and nothing renders it. It was still the live login, so verify changes it
# after the new value is pushed (Grafana pattern): PATCH /api/users/<id> with
# doc1's root key, then new login ok, old refused, and the account's API key
# (Shelfarr's stored one) still works. Not sent to brain: nobody types it.
# docs/wiki/services/shelfarr.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_abs.sh
. "$(dirname "${BASH_SOURCE[0]}")/_abs.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=("$ABS_SH_FILE:abs_password")
# shellcheck disable=SC2034
DEPLOY_HOSTS=()

preflight() {
  local u r
  u=$(_abs_sh_field abs_username) || return 1
  r=$(_abs_login "$u" "$OLD")
  [ "$r" = ok ] || { echo "ABS shelfarr: current login gets '$r'" >&2; return 1; }
  _abs_root_key > /dev/null || { echo "no ABS root key in $ABS_ROOT_ENV" >&2; return 1; }
  echo "ABS shelfarr: current login works" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 36 > "$NEW")
}

verify() {
  local u id root w code r k
  w=$(_abs_work)
  u=$(_abs_sh_field abs_username) || return 1
  id=$(cat "$(_abs_sh_field abs_user_id)") || return 1
  root=$(_abs_root_key) || return 1
  (umask 077 && python3 -c 'import json,sys; print(json.dumps({"password": open(sys.argv[1]).read().rstrip("\n")}))' "$NEW" > "$w/abs-pw.json")
  code=$(_abs "$root" PATCH "/api/users/$id" /dev/null "$w/abs-pw.json")
  shred -u "$w/abs-pw.json"
  [ "$code" = 200 ] || { echo "ABS password change got HTTP $code" >&2; return 1; }
  r=$(_abs_login "$u" "$NEW")
  [ "$r" = ok ] || { echo "ABS shelfarr: new login gets '$r'" >&2; return 1; }
  r=$(_abs_login "$u" "$OLD")
  [ "$r" = refused ] || { echo "ABS shelfarr: old login gets '$r', not refused" >&2; return 1; }
  k=$(_abs_sh_field abs_api_key) || return 1
  code=$(_abs "$k" GET /api/me)
  [ "$code" = 200 ] || { echo "the shelfarr API key gets HTTP $code after the password change" >&2; return 1; }
  echo "verified: ABS shelfarr login new ok, old refused; its API key still 200" >&2
}
