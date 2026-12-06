# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: the Grafana admin login on logs.ablz.au
# (GRAFANA_ADMIN_PASSWORD in doc2's loki.env). A real UI login (no SSO, no
# auth proxy in front of Grafana); nothing else authenticates with it.
# NOT GRAFANA_SECRET_KEY (encrypts datasource secrets; exempt).
#
# Grafana reads admin_password only when it creates its database, so the
# deploy alone changes nothing: verify sets the password through Grafana's
# HTTP API (old -> new) once the new value is already pushed and rendered, so
# a failed run never leaves Grafana holding a value that exists nowhere else.
# Changing the password is the revoke. No restart is needed.
# docs/wiki/infrastructure/secret-rotation.md, docs/wiki/services/lgtm-stack.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/doc2/loki.env:GRAFANA_ADMIN_PASSWORD")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)

GRAFANA_URL=https://logs.ablz.au

_grafana_user() {
  local out=${OLD%/*}/grafana-user
  (umask 077 && cd "${wt:-$src}" && sops -d --extract '["GRAFANA_ADMIN_USER"]' secrets/hosts/doc2/loki.env > "$out") &&
    printf '%s' "$out"
}

# HTTP status of GET /api/user with the password in <file> (curl config on
# stdin, never argv).
_grafana_status() { # <password file>
  local u
  u=$(_grafana_user) || return 1
  printf 'user = "%s:%s"\n' "$(cat "$u")" "$(cat "$1")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 30 --config - "$GRAFANA_URL/api/user"
}

preflight() {
  local code
  code=$(_grafana_status "$OLD")
  [ "$code" = 200 ] || { echo "old Grafana admin login gets HTTP $code" >&2; return 1; }
  echo "old Grafana admin login works" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
}

verify() {
  local u body code
  u=$(_grafana_user) || return 1
  # The rendered env file on doc2 holds the new value (doc2: passwordless sudo).
  [ "$(ssh -o BatchMode=yes doc2 'sudo grep ^GRAFANA_ADMIN_PASSWORD= /run/secrets/loki/grafana.env | cut -d= -f2- | sha256sum')" = \
    "$(printf '%s\n' "$(cat "$NEW")" | sha256sum)" ] || { echo "doc2 grafana.env does not hold the new value" >&2; return 1; }
  # Body and credentials from 0600 files; nothing on argv.
  body=${OLD%/*}/grafana-body.json
  python3 - "$OLD" "$NEW" "$body" <<'PY'
import json, os, sys
old, new, out = (open(sys.argv[1]).read().rstrip("\n"), open(sys.argv[2]).read().rstrip("\n"), sys.argv[3])
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps({"oldPassword": old, "newPassword": new, "confirmNew": new}).encode())
os.close(fd)
PY
  code=$(printf 'user = "%s:%s"\n' "$(cat "$u")" "$(cat "$OLD")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 30 --config - -X PUT \
      -H 'Content-Type: application/json' --data-binary "@$body" "$GRAFANA_URL/api/user/password")
  shred -u "$body"
  [ "$code" = 200 ] || { echo "Grafana password change got HTTP $code" >&2; return 1; }
  code=$(_grafana_status "$NEW")
  [ "$code" = 200 ] || { echo "new Grafana admin login gets HTTP $code" >&2; return 1; }
  code=$(_grafana_status "$OLD")
  [ "$code" = 401 ] || { echo "old Grafana admin login gets HTTP $code, not 401" >&2; return 1; }
  echo "verified: doc2 renders the new value; new admin login 200, old 401" >&2
}

after() {
  local u
  u=$(_grafana_user) && {
    printf 'Grafana admin login rotated (https://logs.ablz.au).\nUsername: %s\nPassword: %s\n' \
      "$(cat "$u")" "$(cat "$NEW")" |
      /home/abl030/cullen-assistant/scripts/brain-send "Grafana admin password (Bitwarden)" - >/dev/null &&
      echo "New Grafana login sent to brain for Bitwarden."
  } || echo "brain-send failed: send the new Grafana login to the owner by hand." >&2
}
