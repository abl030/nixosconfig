# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: the shared atuin sync session token
# (secrets/atuin-session, binary). Every host with atuinCredentials (all but
# kopia, musicbrainz, discogs) renders it to ~/.local/share/atuin/session and
# the atuin client sends it on each sync to https://atuin.ablz.au (doc2).
# The server keeps sessions as plain rows (sessions: user_id, token) in its
# atuin-db container, so no `atuin login` (and no owner password) is needed:
# apply_in_app inserts a second session row for the same user with the new
# token, verify checks every host renders it and the API accepts it, and
# revoke_old deletes the old row. The atuin *key* (encrypts history) is
# exempt and untouched. Offline roaming hosts are dropped from DEPLOY_HOSTS
# by preflight; their nightly update renders the new token, and until then
# their sync fails with 403 (history stays local and syncs afterwards).
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/atuin-session:data")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm doc2 igpu caddy epimetheus framework wsl)
# shellcheck disable=SC2034
PUSH_HOSTS=(servarr)

ATUIN_API=https://atuin.ablz.au/api/v0/me
SESSION=.local/share/atuin/session

_at_sha() { tr -d '\n' | sha256sum | cut -d' ' -f1; }
_at_status() { # <token file> -> HTTP status of /api/v0/me
  printf 'header = "Authorization: Token %s"\n' "$(tr -d '\n' < "$1")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 30 --config - "$ATUIN_API"
}
_at_sql() { # SQL on stdin -> psql output (values travel in the SQL, on stdin)
  ssh -o BatchMode=yes doc2 'sudo nixos-container run atuin-db -- sudo -u postgres psql -d atuin -At -v ON_ERROR_STOP=1'
}
_at_rows_for() { # <token file> -> number of session rows with that token
  printf "SELECT count(*) FROM sessions WHERE token = '%s';\n" "$(tr -d '\n' < "$1")" | _at_sql
}

preflight() {
  local h code live=()
  code=$(_at_status "$OLD")
  [ "$code" = 200 ] || { echo "atuin: current session gets HTTP $code" >&2; return 1; }
  [ "$(_at_rows_for "$OLD")" = 1 ] || { echo "atuin: current session is not exactly one DB row" >&2; return 1; }
  for h in "${DEPLOY_HOSTS[@]}"; do
    case $h in
      epimetheus | framework | wsl)
        if timeout 15 ssh -o BatchMode=yes -o ConnectTimeout=8 "$h" true 2>/dev/null; then live+=("$h"); else
          echo "$h offline: not deploying it now; its nightly update renders the new session" >&2
        fi
        ;;
      *) live+=("$h") ;;
    esac
  done
  DEPLOY_HOSTS=("${live[@]}")
  echo "atuin: current session works (one DB row)" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 32 > "$NEW")
}

apply_in_app() {
  printf "INSERT INTO sessions (user_id, token) SELECT user_id, '%s' FROM sessions WHERE token = '%s';\n" \
    "$(tr -d '\n' < "$NEW")" "$(tr -d '\n' < "$OLD")" | _at_sql > /dev/null || return 1
  [ "$(_at_rows_for "$NEW")" = 1 ] || { echo "atuin: new session row not created" >&2; return 1; }
  [ "$(_at_status "$NEW")" = 200 ] || { echo "atuin: new session not accepted" >&2; return 1; }
  echo "atuin: added a session row for the new token (old still valid)" >&2
}

rollback_in_app() {
  printf "DELETE FROM sessions WHERE token = '%s';\n" "$(tr -d '\n' < "$NEW")" | _at_sql > /dev/null
}

verify() {
  local h want got me
  want=$(_at_sha < "$NEW")
  me=$(hostname)
  for h in "${DEPLOY_HOSTS[@]}" "${PUSH_HOSTS[@]}"; do
    if [ "$h" = "$me" ]; then got=$(_at_sha < "$HOME/$SESSION")
    else got=$(ssh -o BatchMode=yes "$h" "tr -d '\n' < $SESSION | sha256sum" | cut -d' ' -f1); fi
    [ "$got" = "$want" ] || { echo "$h: $SESSION is not the new session" >&2; return 1; }
  done
  [ "$(_at_status "$HOME/$SESSION")" = 200 ] || { echo "atuin: rendered session not accepted" >&2; return 1; }
  atuin sync > /dev/null 2>&1 || { echo "atuin sync on $me failed with the new session" >&2; return 1; }
  echo "verified: ${DEPLOY_HOSTS[*]} ${PUSH_HOSTS[*]} render the new session; API 200; atuin sync OK" >&2
}

revoke_old() {
  local code
  printf "DELETE FROM sessions WHERE token = '%s';\n" "$(tr -d '\n' < "$OLD")" | _at_sql > /dev/null || return 1
  [ "$(_at_rows_for "$OLD")" = 0 ] || { echo "atuin: old session row still present" >&2; return 1; }
  code=$(_at_status "$OLD")
  [ "$code" = 401 ] || [ "$code" = 403 ] || { echo "atuin: old session gets HTTP $code after delete" >&2; return 1; }
  [ "$(_at_status "$NEW")" = 200 ] || { echo "atuin: new session not accepted after delete" >&2; return 1; }
  echo "verified: old atuin session refused ($code), new 200" >&2
}

after() {
  local h
  for h in epimetheus framework wsl; do
    [[ " ${DEPLOY_HOSTS[*]} " == *" $h "* ]] || echo "$h was offline: its next update renders the new atuin session."
  done
}
