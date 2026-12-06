# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Shared by the unifi-mongodb-* recipes: the native MongoDB 8.0 behind doc2's
# UniFi controller (modules/nixos/services/unifi-controller.nix).
#
# unifi-mongodb-setup.service (oneshot, RemainAfterExit) authenticates as root
# from /run/secrets/unifi-mongodb/*, re-sets the app user's password in the DB
# (updateUser) and re-renders UniFi's system.properties URI on every run; the
# secrets carry sops restartUnits for it, and unifi.service Requires= it, so a
# deploy that changes a value restarts setup and then the controller.
# Credentials reach mongosh only on stdin (printf is a builtin): never argv.
# docs/wiki/infrastructure/secret-rotation.md, docs/wiki/services/unifi-mongodb80-native.md

UM_FILE=secrets/hosts/doc2/unifi-mongodb.yaml

_um_sha() { sha256sum | cut -d' ' -f1; }
_um_doc2_sha() { ssh -o BatchMode=yes doc2 "sudo sha256sum $1" | cut -d' ' -f1; }

# Username for <key> (root_username|app_username) into a 0600 file; prints its path.
_um_user() {
  local out=${OLD%/*}/um-$1
  (umask 077 && cd "${wt:-$src}" && sops -d --extract "[\"$1\"]" "$UM_FILE" > "$out") && printf '%s' "$out"
}

# Run JS on doc2's mongosh with U/P (and optional N) bound from files, via stdin.
_um_js() { # <user file> <password file> <new-password file or -> <js>
  {
    printf 'var U = "%s", P = "%s";\n' "$(cat "$1")" "$(cat "$2")"
    [ "$3" = - ] || printf 'var N = "%s";\n' "$(cat "$3")"
    printf '%s\n' "$4"
  } | ssh -o BatchMode=yes doc2 'timeout 30 mongosh --quiet --norc --host 127.0.0.1 --port 27117 --file /dev/stdin' 2>&1
}

# "true"/"false": does <user file>/<password file> authenticate?
_um_auth() {
  _um_js "$1" "$2" - 'var ok = false; try { ok = db.getSiblingDB("admin").auth(U, P) ? true : false; } catch (e) { ok = false; } print(ok);' | tail -1
}

_um_alnum() { grep -qE '^[A-Za-z0-9]{40}$' "$NEW"; }

_um_new() {
  (umask 077 && openssl rand -base64 64 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW") && _um_alnum
}

_um_preflight() { # <sops key> <rendered secret name>
  UM_T0=$(date +%s)
  ssh -o BatchMode=yes doc2 'sudo unifi-mongodb-verify' | tail -1 | grep -q 'all checks passed' ||
    { echo "unifi-mongodb-verify fails before rotation" >&2; return 1; }
  [ "$(_um_doc2_sha "/run/secrets/unifi-mongodb/$2")" = "$(_um_sha < "$OLD")" ] ||
    { echo "doc2 /run/secrets/unifi-mongodb/$2 does not hold the current sops value" >&2; return 1; }
  _um_devices > "${OLD%/*}/um-devices" || return 1
  echo "unifi-mongodb-verify passes; doc2 renders the current $1; controller devices: $(cat "${OLD%/*}/um-devices")" >&2
}

# "<count> <sorted states>" of the controller's devices through scripts/unifi-api.
_um_devices() {
  "$src/scripts/unifi-api" GET stat/device-basic |
    python3 -I -c 'import json,sys; d=json.load(sys.stdin)["data"]; print(len(d), sorted(set(x.get("state") for x in d)))'
}

# After deploy: setup must have re-run (sops restartUnits) since preflight, the
# controller must come back up, the fleet verifier must pass, and unifi-api must
# see the same devices as before.
_um_after_deploy() { # <rendered secret name>
  local ts dev
  [ "$(_um_doc2_sha "/run/secrets/unifi-mongodb/$1")" = "$(_um_sha < "$NEW")" ] ||
    { echo "doc2 /run/secrets/unifi-mongodb/$1 does not hold the new value" >&2; return 1; }
  ts=$(ssh -o BatchMode=yes doc2 'systemctl show --timestamp=unix -p ActiveEnterTimestamp --value unifi-mongodb-setup.service' | tr -d @)
  if [ "${ts:-0}" -lt "${UM_T0:?}" ]; then
    echo "setup did not re-run on deploy; restarting it (restarts unifi.service too)" >&2
    ssh -o BatchMode=yes doc2 'sudo systemctl restart unifi-mongodb-setup.service unifi.service' || return 1
  fi
  for _ in $(seq 1 40); do
    ssh -o BatchMode=yes doc2 'sudo unifi-mongodb-verify' > "${OLD%/*}/um-verify" 2>&1 && break
    sleep 15
  done
  grep -q 'all checks passed' "${OLD%/*}/um-verify" || { cat "${OLD%/*}/um-verify" >&2; return 1; }
  for _ in $(seq 1 20); do
    dev=$(_um_devices 2>/dev/null) && [ "$dev" = "$(cat "${OLD%/*}/um-devices")" ] && break
    sleep 15
  done
  [ "$dev" = "$(cat "${OLD%/*}/um-devices")" ] ||
    { echo "unifi-api devices now '$dev', before '$(cat "${OLD%/*}/um-devices")'" >&2; return 1; }
  echo "unifi-mongodb-verify all checks passed; unifi-api sees the same devices ($dev)" >&2
}
