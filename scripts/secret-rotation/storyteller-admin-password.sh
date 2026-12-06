# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Storyteller's admin login (password in
# doc2's storyteller-bootstrap.json; was the first-run password and still the
# live login on 2026-12-06). Storyteller reads nothing from that file (the
# rendered /run/secrets/storyteller/bootstrap is an operator recovery record),
# so verify changes the login after the new value is pushed and rendered:
# Storyteller's own argon2 module hashes it inside the container (value on
# stdin), and PUT /api/v2/user stores the hash for the logged-in admin. No
# SSO in front; the owner's login changes, so after() sends it to brain.
# NOT STORYTELLER_SECRET_KEY (exempt). docs/wiki/services/storyteller.md

ST_FILE=secrets/hosts/doc2/storyteller-bootstrap.json
ST_AUTH=$src/scripts/secret-rotation/_book_auth.py

# shellcheck disable=SC2034 # read by the driver
TARGETS=("$ST_FILE:password")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)

_st_sha() { sha256sum | cut -d' ' -f1; }
_st_user() {
  local out=${OLD%/*}/st-user
  (umask 077 && cd "${wt:-$src}" && sops -d --extract '["username"]' "$ST_FILE" > "$out") && printf '%s' "$out"
}
_st_check() { python3 -I "$ST_AUTH" check storyteller "$1" "$2"; }

preflight() {
  local u r
  u=$(_st_user) || return 1
  r=$(_st_check "$u" "$OLD")
  [ "$r" = ok ] || { echo "Storyteller: current login gets '$r'" >&2; return 1; }
  echo "Storyteller: current login works" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
}

verify() {
  local u r js
  [ "$(ssh -o BatchMode=yes doc2 "sudo jq -j .password /run/secrets/storyteller/bootstrap" | _st_sha)" = "$(_st_sha < "$NEW")" ] ||
    { echo "doc2 /run/secrets/storyteller/bootstrap does not hold the new value" >&2; return 1; }
  u=$(_st_user) || return 1
  STORYTELLER_HASH_FILE=${OLD%/*}/st-hash
  # No single quotes, $ or backticks in the JS: it survives both shells as is.
  js='const a = require("argon2"); let s = ""; process.stdin.on("data", d => s += d).on("end", async () => process.stdout.write(await a.hash(s)));'
  (umask 077 && ssh -o BatchMode=yes doc2 "sudo podman exec -i -w /app/.next/standalone storyteller node -e '$js'" \
    < "$NEW" > "$STORYTELLER_HASH_FILE") || return 1
  grep -qF "\$argon2id\$" "$STORYTELLER_HASH_FILE" || { echo "Storyteller: no argon2id hash produced" >&2; return 1; }
  export STORYTELLER_HASH_FILE
  r=$(python3 -I "$ST_AUTH" change storyteller "$u" "$OLD" "$NEW")
  [ "$r" = changed ] || { echo "Storyteller: password change: $r" >&2; return 1; }
  r=$(_st_check "$u" "$NEW")
  [ "$r" = ok ] || { echo "Storyteller: new login gets '$r'" >&2; return 1; }
  r=$(_st_check "$u" "$OLD")
  [ "$r" = refused ] || { echo "Storyteller: old login gets '$r', not refused" >&2; return 1; }
  echo "verified: doc2 renders the new value; Storyteller new login ok, old refused" >&2
}

after() {
  local u
  u=$(_st_user) && {
    printf 'Storyteller admin login rotated (https://storyteller.ablz.au).\nUsername: %s\nPassword: %s\n' "$(cat "$u")" "$(cat "$NEW")" |
      /home/abl030/cullen-assistant/scripts/brain-send "Storyteller admin login (Bitwarden)" - >/dev/null &&
      echo "New Storyteller login sent to brain for Bitwarden."
  } || echo "brain-send failed: send the new Storyteller login to the owner by hand." >&2
}
