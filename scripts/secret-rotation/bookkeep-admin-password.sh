# shellcheck shell=bash
# shellcheck disable=SC2154 # $src comes from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Bookkeep's admin login, in
# book-trials-bootstrap.json. Changed with PUT /api/users/me/password.
# Mechanics and rationale: _book_trials.sh.
# shellcheck disable=SC2034 # read by _book_trials.sh
BT_APP=bookkeep BT_KIND=bookkeep BT_USER=username BT_PW=password BT_TITLE="Bookkeep admin login"
# shellcheck source=scripts/secret-rotation/_book_trials.sh
. "$src/scripts/secret-rotation/_book_trials.sh"
