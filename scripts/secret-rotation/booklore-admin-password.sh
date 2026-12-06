# shellcheck shell=bash
# shellcheck disable=SC2154 # $src comes from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Booklore's admin login, in
# book-trials-bootstrap.json. Changed with /api/v1/users/change-password as the
# admin. Mechanics and rationale: _book_trials.sh.
# shellcheck disable=SC2034 # read by _book_trials.sh
BT_APP=booklore BT_KIND=booklore BT_USER=username BT_PW=password BT_TITLE="Booklore admin login"
# shellcheck source=scripts/secret-rotation/_book_trials.sh
. "$src/scripts/secret-rotation/_book_trials.sh"
