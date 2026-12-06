# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: UNIFI_PASSWORD in doc1's unifi-mcp.env, the
# UniFi Network controller (doc2) local super-admin login that scripts/unifi-api
# uses. It is also the owner's UI login, so after() sends it to brain.
#
# The controller changes its own password with PUT /api/self
# {"x_oldpassword": old, "x_password": new} (found in the controller's React
# admin page; a wrong x_oldpassword gives api.err.PasswordsDontMatch).
# apply_in_app does that before the push; rollback_in_app reverses it if the
# run stops before the push lands. doc1 re-renders /run/secrets/mcp/unifi.env
# on fleet-update; unifi-api reads it on every login, so nothing restarts.
# Between push and doc1's switch unifi-api cannot log in (seconds).
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/proxmox-vm/unifi-mcp.env:UNIFI_PASSWORD")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)

_UF_ENV=/run/secrets/mcp/unifi.env
_uf_env() { grep -m1 "^$1=" "$_UF_ENV" | cut -d= -f2-; }
_uf_base() { printf 'https://%s:%s' "$(_uf_env UNIFI_HOST)" "$(_uf_env UNIFI_PORT)"; }

# Fresh login with the password in <file> (no shared cookie jar) -> HTTP code.
# <jar> optional: keep the session cookie there.
_uf_login() { # <password file> [jar]
  local jar=${2:-/dev/null}
  jq -n --arg u "$(_uf_env UNIFI_USERNAME)" --rawfile p "$1" '{username: $u, password: $p}' |
    curl -sk --max-time 30 -o /dev/null -w '%{http_code}' -c "$jar" \
      -H 'Content-Type: application/json' --data-binary @- "$(_uf_base)/api/login"
}

# PUT /api/self changing the password <from> -> <to>; then <to> must log in.
_uf_set() { # <from file> <to file>
  local jar=$NEW.jar code
  [ "$(_uf_login "$1" "$jar")" = 200 ] || { echo "login with the current password failed" >&2; return 1; }
  code=$(jq -n --rawfile o "$1" --rawfile n "$2" '{x_oldpassword: $o, x_password: $n}' |
    curl -sk --max-time 30 -o "$NEW.resp" -w '%{http_code}' -b "$jar" -X PUT \
      -H 'Content-Type: application/json' --data-binary @- "$(_uf_base)/api/self")
  rm -f "$jar"
  [ "$code" = 200 ] && [ "$(jq -r '.meta.rc' "$NEW.resp" 2>/dev/null)" = ok ] || {
    echo "PUT /api/self: HTTP $code $(jq -r '.meta.msg // empty' "$NEW.resp" 2>/dev/null)" >&2
    rm -f "$NEW.resp"
    return 1
  }
  rm -f "$NEW.resp"
  [ "$(_uf_login "$2")" = 200 ] || { echo "the password just set does not log in" >&2; return 1; }
}

preflight() {
  local code
  [ -r "$_UF_ENV" ] || { echo "$_UF_ENV unreadable (doc1 only)" >&2; return 1; }
  _uf_env UNIFI_PASSWORD | tr -d '\n' | cmp -s - "$OLD" || { echo "rendered UNIFI_PASSWORD differs from sops" >&2; return 1; }
  code=$(_uf_login "$OLD")
  [ "$code" = 200 ] || { echo "current password: login HTTP $code" >&2; return 1; }
}

new_value() { openssl rand -base64 36 | tr -d '/+=\n' | head -c 40 > "$NEW"; }

apply_in_app() { _uf_set "$OLD" "$NEW" && echo "UniFi controller password changed" >&2; }

rollback_in_app() { _uf_set "$NEW" "$OLD" && echo "UniFi controller password set back" >&2; }

verify() {
  local code tmp n
  _uf_env UNIFI_PASSWORD | tr -d '\n' | cmp -s - "$NEW" || { echo "doc1 does not render the new password" >&2; return 1; }
  # Own XDG_RUNTIME_DIR: unifi-api must log in afresh, not reuse a cached session.
  tmp=$(mktemp -d)
  n=$(XDG_RUNTIME_DIR=$tmp "$src/scripts/unifi-api" GET stat/device | jq '.data | length') || { rm -rf "$tmp"; echo "unifi-api failed with the new password" >&2; return 1; }
  rm -rf "$tmp"
  echo "verified: unifi-api logs in afresh with the rendered password ($n devices)" >&2
  code=$(_uf_login "$OLD")
  [ "$code" != 200 ] || { echo "old password still logs in" >&2; return 1; }
  echo "verified: old password refused (HTTP $code)" >&2
  # Drop unifi-api's cached session so its next call logs in with the new value.
  rm -f "${XDG_RUNTIME_DIR:-/tmp}/unifi-api-$(id -u)/cookies"
}

after() {
  {
    printf 'UniFi Network controller login rotated (doc2, %s).\nUsername: %s\nPassword: %s\n' \
      "$(_uf_base)" "$(_uf_env UNIFI_USERNAME)" "$(cat "$NEW")" |
      /home/abl030/cullen-assistant/scripts/brain-send "UniFi controller password (Bitwarden)" - >/dev/null &&
      echo "New UniFi login sent to brain for Bitwarden."
  } || echo "brain-send failed: send the new UniFi login to the owner by hand." >&2
  echo "Other UniFi UI sessions of this admin may need a fresh login."
}
