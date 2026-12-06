# shellcheck shell=bash
# shellcheck disable=SC2154 # $src comes from scripts/rotate-secret
# Recipe for scripts/rotate-secret: ReadMeABook's local admin login, in
# book-trials-bootstrap.json. Changed with /api/auth/change-password
# (rate-limited: don't loop failed attempts). Mechanics: _book_trials.sh.
# shellcheck disable=SC2034 # read by _book_trials.sh
BT_APP=readmeabook BT_KIND=readmeabook BT_USER=username BT_PW=password BT_TITLE="ReadMeABook admin login"
# shellcheck source=scripts/secret-rotation/_book_trials.sh
. "$src/scripts/secret-rotation/_book_trials.sh"
