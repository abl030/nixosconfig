# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Shared by the doc2 book-trial login recipes (chaptarr, booklore, booklore
# OPDS, bookkeep, readmeabook). Each value in book-trials-bootstrap.json was
# the app's first-run admin password and is still the live login (checked
# 2026-12-06); the apps read nothing from sops (the rendered
# /run/secrets/book-trials/bootstrap is an operator recovery record), so the
# deploy changes nothing in the app. As with grafana-admin-password, verify
# changes the password through the app's own API only after the new value is
# pushed and rendered, so a failed run never leaves an app on a value that
# exists nowhere else. Changing it is the revoke. No SSO/forward-auth fronts
# these apps, so the owner's login changes: after() sends it to brain.
# A recipe sets BT_APP (key in the JSON), BT_KIND (_book_auth.py app name),
# BT_PW / BT_USER (field names) and BT_TITLE, then sources this file.
# docs/wiki/infrastructure/secret-rotation.md, docs/wiki/services/book-platform-exploration.md

BT_FILE=secrets/hosts/doc2/book-trials-bootstrap.json
BT_AUTH=$src/scripts/secret-rotation/_book_auth.py

# shellcheck disable=SC2034 # read by the driver
TARGETS=("$BT_FILE:[\"$BT_APP\"][\"$BT_PW\"]")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)

_bt_sha() { sha256sum | cut -d' ' -f1; }

# <app> <field> from the sops file into a 0600 file; prints its path.
_bt_field() {
  local out=${OLD%/*}/bt-$1-$2
  (umask 077 && cd "${wt:-$src}" && sops -d --extract "[\"$1\"][\"$2\"]" "$BT_FILE" > "$out") && printf '%s' "$out"
}

_bt_check() { python3 -I "$BT_AUTH" check "$BT_KIND" "$1" "$2"; }

preflight() {
  local u r
  u=$(_bt_field "$BT_APP" "$BT_USER") || return 1
  r=$(_bt_check "$u" "$OLD")
  [ "$r" = ok ] || { echo "$BT_TITLE: current login gets '$r'" >&2; return 1; }
  echo "$BT_TITLE: current login works" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
}

# Extra environment for _book_auth.py change (chaptarr API key, OPDS admin).
_bt_change_env() { :; }

verify() { _bt_verify_change; }

_bt_verify_change() {
  local u r
  [ "$(ssh -o BatchMode=yes doc2 "sudo jq -j '.$BT_APP.$BT_PW' /run/secrets/book-trials/bootstrap" | _bt_sha)" = "$(_bt_sha < "$NEW")" ] ||
    { echo "doc2 /run/secrets/book-trials/bootstrap does not hold the new value" >&2; return 1; }
  u=$(_bt_field "$BT_APP" "$BT_USER") || return 1
  _bt_change_env || return 1
  r=$(python3 -I "$BT_AUTH" change "$BT_KIND" "$u" "$OLD" "$NEW")
  [ "$r" = changed ] || { echo "$BT_TITLE: password change: $r" >&2; return 1; }
  # Booklore refused the new login right after the change once (2026-12-06),
  # then accepted it; give the app a moment.
  for _ in 1 2 3 4 5 6; do
    r=$(_bt_check "$u" "$NEW")
    [ "$r" = ok ] && break
    sleep 10
  done
  [ "$r" = ok ] || { echo "$BT_TITLE: new login gets '$r'" >&2; return 1; }
  r=$(_bt_check "$u" "$OLD")
  [ "$r" = refused ] || { echo "$BT_TITLE: old login gets '$r', not refused" >&2; return 1; }
  echo "verified: doc2 renders the new value; $BT_TITLE new login ok, old refused" >&2
}

after() {
  local u
  u=$(_bt_field "$BT_APP" "$BT_USER") && {
    printf '%s rotated.\nUsername: %s\nPassword: %s\n' "$BT_TITLE" "$(cat "$u")" "$(cat "$NEW")" |
      /home/abl030/cullen-assistant/scripts/brain-send "$BT_TITLE (Bitwarden)" - >/dev/null &&
      echo "New $BT_TITLE sent to brain for Bitwarden."
  } || echo "brain-send failed: send the new $BT_TITLE to the owner by hand." >&2
}
