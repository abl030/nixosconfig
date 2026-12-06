# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Booklore's OPDS (KOReader) login, in
# book-trials-bootstrap.json. Booklore OPDS users have no password update, so
# the change deletes the OPDS user and recreates it with the same name and
# sort order (restoring the old value if the recreate fails), as the Booklore
# admin (its current sops value). Mechanics and rationale: _book_trials.sh.
# shellcheck disable=SC2034 # read by _book_trials.sh
BT_APP=booklore BT_KIND=booklore-opds BT_USER=opds_username BT_PW=opds_password BT_TITLE="Booklore OPDS login"
# shellcheck source=scripts/secret-rotation/_book_trials.sh
. "$src/scripts/secret-rotation/_book_trials.sh"

_bt_change_env() {
  BOOKLORE_ADMIN_USER_FILE=$(_bt_field booklore username) &&
    BOOKLORE_ADMIN_PASSWORD_FILE=$(_bt_field booklore password) &&
    export BOOKLORE_ADMIN_USER_FILE BOOKLORE_ADMIN_PASSWORD_FILE
}
