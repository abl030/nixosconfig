# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: the Booklore account Bookkeep uses
# (bookkeep.booklore_password in book-trials-bootstrap.json). Its live copy is
# Bookkeep's booklore_servers row, not sops. verify (after the new value is
# pushed and rendered) changes the Booklore account's password as itself,
# then stores it in Bookkeep with PUT /api/booklore/<id> (which drops
# Bookkeep's cached Booklore tokens) and makes Bookkeep log in to Booklore
# afresh by listing that server's books. Service account: nothing for brain.
# Mechanics and rationale: _book_trials.sh.
# shellcheck disable=SC2034 # read by _book_trials.sh
BT_APP=bookkeep BT_KIND=booklore BT_USER=booklore_username BT_PW=booklore_password BT_TITLE="Bookkeep's Booklore account"
# shellcheck source=scripts/secret-rotation/_book_trials.sh
. "$src/scripts/secret-rotation/_book_trials.sh"

_bk_server() { # [new-password file]
  local au ap bu
  au=$(_bt_field bookkeep username) && ap=$(_bt_field bookkeep password) && bu=$(_bt_field bookkeep booklore_username) || return 1
  python3 -I "$BT_AUTH" bookkeep-server bookkeep "$au" "$ap" "$bu" "$@"
}

preflight() {
  local u r
  u=$(_bt_field bookkeep booklore_username) || return 1
  r=$(_bt_check "$u" "$OLD")
  [ "$r" = ok ] || { echo "Booklore login of Bookkeep's account gets '$r'" >&2; return 1; }
  r=$(_bk_server)
  [ "$r" = ok ] || { echo "Bookkeep -> Booklore: $r" >&2; return 1; }
  echo "Bookkeep's Booklore account logs in; Bookkeep reaches Booklore" >&2
}

verify() {
  local r
  # Booklore side: as the account itself, then new ok / old refused (shared code).
  _bt_verify_change || return 1
  r=$(_bk_server "$NEW")
  [ "$r" = ok ] || { echo "Bookkeep -> Booklore with the new password: $r" >&2; return 1; }
  echo "verified: Bookkeep stores the new Booklore password and lists books with a fresh login" >&2
}

after() {
  echo "Bookkeep's Booklore service account rotated; no human login changed."
}
