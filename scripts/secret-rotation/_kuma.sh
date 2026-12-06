# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD come from scripts/rotate-secret
# Shared helpers for the Uptime Kuma recipes (kuma-admin-password,
# kuma-api-key). Not a recipe itself: sourced by them.
# docs/wiki/infrastructure/secret-rotation.md

KUMA_URL=https://status.ablz.au

_kuma_work() { printf '%s' "${OLD%/*}"; } # the driver's private 0700 dir

# Python with uptime-kuma-api from the same nixpkgs the fleet runs.
_kuma_python() {
  local f out
  f=$(_kuma_work)/python
  if [ ! -x "$f" ]; then
    out=$(nix build --no-link --print-out-paths --impure --expr \
      "(builtins.getFlake \"git+file://$src\").nixosConfigurations.proxmox-vm.pkgs.python3.withPackages (p: [p.uptime-kuma-api])") || return 1
    ln -sfn "$out/bin/python3" "$f"
  fi
  printf '%s' "$f"
}

# Decrypt one value of the current repo state into a 0600 file in the work
# dir. Before the driver's worktree exists ($wt), read $src.
_kuma_sops_file() { # <sops file> <key> <out name> -> path
  local out
  out=$(_kuma_work)/$3
  (umask 077 && cd "${wt:-$src}" && sops -d --extract "[\"$2\"]" "$1" > "$out") || return 1
  printf '%s' "$out"
}

# Run python with a JSON object on stdin built from {name: file} pairs, so
# credentials never reach argv or the environment.
_kuma_run() { # <python source> name=file ...
  local py src_code=$1
  shift
  py=$(_kuma_python) || return 1
  python3 - "$@" <<'PY' | KUMA_URL=$KUMA_URL "$py" -c "$src_code"
import json, sys
d = {}
for a in sys.argv[1:]:
    k, f = a.split("=", 1)
    d[k] = open(f).read().rstrip("\n")
print(json.dumps(d))
PY
}

_KUMA_COMMON='
import json, os, sys
from uptime_kuma_api import UptimeKumaApi
c = json.loads(sys.stdin.read())
URL = os.environ["KUMA_URL"]
def login(password):
    api = UptimeKumaApi(URL, timeout=30)
    api.login(username=c["user"], password=password)
    return api
def login_fails(password):
    api = UptimeKumaApi(URL, timeout=30)
    try:
        api.login(username=c["user"], password=password)
    except Exception:
        return True
    finally:
        api.disconnect()
    return False
'

# HTTP status of /metrics with the API key in a file (curl config on stdin).
_kuma_metrics_status() { # <key file>
  printf 'user = ":%s"\n' "$(cat "$1")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 30 --config - "$KUMA_URL/metrics"
}

# Start time (unix seconds) and result of a unit on a host, without sudo.
_unit_state() { # <host> <unit> -> "<start epoch> <ActiveState> <Result>"
  local cmd="systemctl show -p ExecMainStartTimestamp -p ActiveState -p Result --timestamp=unix $2"
  if [ "$1" = "$(hostname)" ]; then bash -c "$cmd"; else ssh -o BatchMode=yes "$1" "$cmd"; fi |
    awk -F= '{v[$1]=$2} END {sub(/^@/, "", v["ExecMainStartTimestamp"]); print v["ExecMainStartTimestamp"]+0, v["ActiveState"], v["Result"]}'
}
