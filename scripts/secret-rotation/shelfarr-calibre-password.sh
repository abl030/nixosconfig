# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: the Calibre content-server account
# "shelfarr" on tower (password in doc2's shelfarr-calibre.json). doc2's
# shelfarr-calibre.service gets it as a systemd credential on every timer run
# and sends ebooks to http://tower:8086/calibre with HTTP Digest auth.
# Calibre keeps server users (plaintext, needed for Digest) in the calibre
# container's /config/.config/calibre/server-users.sqlite and reads the
# password per request. verify changes it after the new value is pushed and
# rendered (Calibre's own UserManager via calibre-debug, value on stdin, as
# the container user), runs shelfarr-calibre once, then checks new 200 / old
# 401. Service account: not sent to brain.
# docs/wiki/services/shelfarr.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/doc2/shelfarr-calibre.json:password")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)

CAL_URL=http://tower:8086/calibre/ajax/library-info
CAL_USER=shelfarr
CAL_DB=/config/.config/calibre/server-users.sqlite

_cal_sha() { tr -d '\n' | sha256sum | cut -d' ' -f1; }
_cal_status() { # <password file> -> HTTP status of an authenticated library call
  printf 'user = "%s:%s"\n' "$CAL_USER" "$(tr -d '\n' < "$1")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 30 --digest --config - "$CAL_URL"
}

preflight() {
  local code
  code=$(_cal_status "$OLD")
  [ "$code" = 200 ] || { echo "Calibre: current shelfarr password gets HTTP $code" >&2; return 1; }
  ssh -o BatchMode=yes root@tower 'docker inspect -f "{{.State.Running}}" calibre' | grep -qx true ||
    { echo "tower calibre container not running" >&2; return 1; }
  echo "Calibre: current shelfarr password works" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
}

verify() {
  local r i code
  [ "$(ssh -o BatchMode=yes doc2 'sudo cat /run/secrets/shelfarr/calibre-password' | _cal_sha)" = "$(_cal_sha < "$NEW")" ] ||
    { echo "doc2 /run/secrets/shelfarr/calibre-password does not hold the new value" >&2; return 1; }
  r=$(ssh -o BatchMode=yes root@tower "docker exec -i -u abc -w /tmp calibre calibre-debug -c $(printf '%q' "
import sys
from calibre.srv.users import UserManager
m = UserManager('$CAL_DB')
if not m.has_user('$CAL_USER'):
    print('nouser'); sys.exit()
m.change_password('$CAL_USER', sys.stdin.read().strip())
print('changed')")" < "$NEW" 2>/dev/null | tail -1)
  [ "$r" = changed ] || { echo "Calibre password change: '$r'" >&2; return 1; }
  for i in 1 2 3 4 5; do
    code=$(_cal_status "$NEW")
    [ "$code" = 200 ] && break
    sleep $((i * 3))
  done
  [ "$code" = 200 ] || { echo "Calibre: new password gets HTTP $code" >&2; return 1; }
  code=$(_cal_status "$OLD")
  [ "$code" = 401 ] || { echo "Calibre: old password gets HTTP $code, not 401" >&2; return 1; }
  ssh -o BatchMode=yes doc2 'sudo systemctl start shelfarr-calibre.service' ||
    { echo "doc2 shelfarr-calibre.service failed with the new password" >&2; return 1; }
  echo "verified: doc2 renders the new value; Calibre new 200, old 401; shelfarr-calibre ran OK" >&2
}
