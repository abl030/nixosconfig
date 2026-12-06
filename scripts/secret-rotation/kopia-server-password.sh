# shellcheck shell=bash
# Recipe for scripts/rotate-secret: the kopia *server* Basic-auth password
# (KOPIA_SERVER_PASSWORD), i.e. the web UI login on kopiaphotos.ablz.au /
# kopiamum.ablz.au and the credential the source-sync units and the Kuma deep
# probes (check-kopia-fresh, check-kopia-backup-errors) send to the servers.
# NOT KOPIA_PASSWORD (repository encryption; exempt).
#
# The value comes from config: each kopia-<instance>.service reads it once at
# start, so sops restartUnits restarts the servers when kopia.env changes (the
# kopia LXC is locked, no remote sudo). The doc2 copy is a leftover from before
# kopia moved to its own LXC; nothing renders it, but it is a copy of the value
# and is kept in step.
# docs/wiki/services/kopia.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=(
  "secrets/hosts/kopia/kopia.env:KOPIA_SERVER_PASSWORD"
  "secrets/hosts/doc2/kopia.env:KOPIA_SERVER_PASSWORD"
)
# shellcheck disable=SC2034
DEPLOY_HOSTS=()
# The kopia LXC has no nixos-upgrade unit; the driver push-deploys it.
# shellcheck disable=SC2034
PUSH_HOSTS=(kopia)

KOPIA_HOST=kopia
# instance -> proxied UI/API (hosts/kopia/configuration-lxc.nix proxyHost)
KOPIA_INSTANCES=(photos:kopiaphotos.ablz.au mum:kopiamum.ablz.au)

_kopia_user() {
  local out=${OLD%/*}/kopia-user
  (umask 077 && cd "${wt:-$src}" && sops -d --extract '["KOPIA_SERVER_USER"]' secrets/hosts/kopia/kopia.env > "$out") &&
    printf '%s' "$out"
}

# GET <url path> on <proxy host> with the password in <file>; prints the HTTP
# status. Credentials go to curl as a config on stdin, never argv.
_kopia_get() { # <proxy host> <path> <password file> [body out]
  local u
  u=$(_kopia_user) || return 1
  printf 'user = "%s:%s"\n' "$(cat "$u")" "$(cat "$3")" |
    curl -s -o "${4:-/dev/null}" -w '%{http_code}' --max-time 120 --config - "https://$1$2"
}

preflight() {
  local i name host code body
  body=${OLD%/*}/kopia-sources.json
  for i in "${KOPIA_INSTANCES[@]}"; do
    name=${i%%:*} host=${i#*:}
    code=$(_kopia_get "$host" /api/v1/sources "$OLD" "$body")
    [ "$code" = 200 ] || { echo "$name: old password gets HTTP $code from $host" >&2; return 1; }
    # Restarting a server mid-upload loses that snapshot run; wait instead.
    python3 - "$name" "$body" <<'PY' || return 1
import json, sys
name, f = sys.argv[1], sys.argv[2]
busy = [s["source"]["path"] for s in json.load(open(f)).get("sources", [])
        if s.get("status") not in ("IDLE", "PAUSED", None)]
if busy:
    sys.exit(f"{name}: snapshot running for {busy}; rotate after it finishes")
print(f"{name}: old password works, no snapshot running", file=sys.stderr)
PY
  done
  ssh -o BatchMode=yes "$KOPIA_HOST" true || { echo "cannot ssh to $KOPIA_HOST" >&2; return 1; }
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
  date +%s > "$NEW.t0"
}

verify() {
  local i name host code t0 start state result tries
  t0=$(cat "$NEW.t0")
  for i in "${KOPIA_INSTANCES[@]}"; do
    name=${i%%:*} host=${i#*:}
    read -r start state result < <(ssh -o BatchMode=yes "$KOPIA_HOST" \
      "systemctl show -p ExecMainStartTimestamp -p ActiveState -p Result --timestamp=unix kopia-$name.service" |
      awk -F= '{v[$1]=$2} END {sub(/^@/, "", v["ExecMainStartTimestamp"]); print v["ExecMainStartTimestamp"]+0, v["ActiveState"], v["Result"]}')
    if [ "$start" -lt "$t0" ] || [ "$state" != active ]; then
      echo "$name: kopia-$name.service not restarted since rotation (start=$start state=$state result=$result)" >&2
      return 1
    fi
    # The server needs a moment to open the repository after a restart.
    for tries in $(seq 1 30); do
      code=$(_kopia_get "$host" /api/v1/repo/status "$NEW")
      [ "$code" = 200 ] && break
      sleep 10
    done
    [ "$code" = 200 ] || { echo "$name: new password gets HTTP $code (after $tries tries)" >&2; return 1; }
    code=$(_kopia_get "$host" /api/v1/repo/status "$OLD")
    [ "$code" = 401 ] || { echo "$name: old password gets HTTP $code, not 401" >&2; return 1; }
    echo "verified: $name restarted; new password 200, old 401 via $host" >&2
  done
}

after() {
  local u
  u=$(_kopia_user) && {
    printf 'Kopia server (web UI) login rotated: https://kopiaphotos.ablz.au and https://kopiamum.ablz.au\nUsername: %s\nPassword: %s\n' \
      "$(cat "$u")" "$(cat "$NEW")" |
      /home/abl030/cullen-assistant/scripts/brain-send "Kopia web UI password (Bitwarden)" - >/dev/null &&
      echo "New kopia UI login sent to brain for Bitwarden."
  } || echo "brain-send failed: send the new kopia UI login to the owner by hand." >&2
  echo "The deep probes (Kopia <instance> freshness/Backup) read the file on each hourly run."
}
