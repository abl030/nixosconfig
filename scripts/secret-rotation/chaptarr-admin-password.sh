# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Chaptarr's admin login (forms auth), in
# book-trials-bootstrap.json. Changed through PUT /api/v1/config/host with the
# instance API key, read from doc2's config.xml into a 0600 file.
# Mechanics and rationale: _book_trials.sh.
# shellcheck disable=SC2034 # read by _book_trials.sh
BT_APP=chaptarr BT_KIND=chaptarr BT_USER=username BT_PW=password BT_TITLE="Chaptarr admin login"
# shellcheck source=scripts/secret-rotation/_book_trials.sh
. "$src/scripts/secret-rotation/_book_trials.sh"

_bt_change_env() {
  CHAPTARR_APIKEY_FILE=${OLD%/*}/chaptarr-apikey
  (umask 077 && ssh -o BatchMode=yes doc2 \
    'sudo sed -n "s#.*<ApiKey>\(.*\)</ApiKey>.*#\1#p" /mnt/virtio/chaptarr/config/config.xml' > "$CHAPTARR_APIKEY_FILE") &&
    [ -s "$CHAPTARR_APIKEY_FILE" ] && export CHAPTARR_APIKEY_FILE
}
