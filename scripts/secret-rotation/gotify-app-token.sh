# shellcheck shell=bash
# Recipe for scripts/rotate-secret: the fleet's Gotify *application* token
# (app "claude": agent pings, alert-bridge, Grafana contact point, rolling
# update, watchdogs). Client tokens (phone, browsers) are out of scope.
#
# The repo holds no Gotify admin password, so new_value mints a short-lived
# temporary *client* straight into the Gotify sqlite DB on the server host
# (service stopped for the insert), then uses the REST API with it to create
# the new application. revoke_old deletes the old application (found by its
# token) and then the temporary client. The temp client also self-expires
# after 3h if the run stops early.
# docs/wiki/services/gotify.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/gotify.env:GOTIFY_TOKEN")
# Every recipient of secrets/gotify.env (fleet-wide rule in .sops.yaml).
# musicbrainz/discogs set homelab.gotify.enable = false and are not recipients.
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm doc2 igpu caddy epimetheus framework wsl)
# servarr and kopia have no nixos-upgrade unit, so fleet-deploy cannot reach
# them; verify builds their closures here and activates them with doc1's
# push-deploy trigger key (scripts/push_deploy.sh, forgejo#10).
PUSH_HOSTS=(servarr kopia)
# No RESTART: every consumer (gotify module, ai-gotify-notify, alert-bridge,
# negative-alert, Hermes alert-RCA) reads the token file on each send, and
# Grafana's contact point goes through alert-bridge, so it holds no token.

GOTIFY_HOST=doc2
VERIFY_HOSTS=(proxmox-vm doc2 igpu servarr)

# Gotify >= 3 issues "gtfy<ident>.<ed25519 seed>" tokens and stores only the
# public form "gtfy<ident>.<public key>"; legacy 15-char tokens are stored as is.
# Print the form the DB holds, deriving the key locally (seed via stdin only).
_gotify_public_form() { # < token file
  python3 -c '
import base64, subprocess, sys
t = sys.stdin.read().strip()
if not t.startswith("gtfy"):
    print(t); sys.exit()
ident, seed = t[4:].split(".")
b = lambda x: base64.urlsafe_b64decode(x + "=" * (-len(x) % 4))
der = bytes.fromhex("302e020100300506032b657004220420") + b(seed)
pub = subprocess.run(["openssl", "pkey", "-inform", "DER", "-pubout", "-outform", "DER"],
                     input=der, capture_output=True, check=True).stdout[-32:]
print("gtfy" + ident + "." + base64.urlsafe_b64encode(pub).decode().rstrip("="))
'
}

_gotify_py() { # <python source> -- runs as root on the Gotify host, stdin passes through
  ssh -o BatchMode=yes "$GOTIFY_HOST" "sudo python3 -c $(printf '%q' "$1")"
}

_GOTIFY_COMMON='
import json, os, sqlite3, subprocess, sys, time, urllib.request
wd = subprocess.run(["systemctl", "show", "-p", "WorkingDirectory", "--value", "gotify-server"],
                    capture_output=True, text=True, check=True).stdout.strip()
DB = os.path.join(wd, "data", "gotify.db")
STATE = "/root/rotate-gotify"
API = "http://127.0.0.1:8050"
def api(method, path, key, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(API + path, data=data, method=method,
                                 headers={"X-Gotify-Key": key, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=15) as r:
        raw = r.read()
        return json.loads(raw) if raw else None
def app_by_token(tok):
    con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    rows = con.execute("SELECT id, name, description, default_priority FROM applications WHERE token = ?", (tok,)).fetchall()
    con.close()
    return rows
'

preflight() {
  ssh -o BatchMode=yes "$GOTIFY_HOST" 'sudo -n true && systemctl is-active --quiet gotify-server' ||
    { echo "need passwordless sudo and a running gotify-server on $GOTIFY_HOST" >&2; return 1; }
  # The old token must belong to exactly one application (prints id/name only).
  _gotify_py "$_GOTIFY_COMMON"'
rows = app_by_token(sys.stdin.read().strip())
if len(rows) != 1:
    sys.exit(f"old token matches {len(rows)} applications")
print(f"old application: id={rows[0][0]} name={rows[0][1]}", file=sys.stderr)
'  < <(_gotify_public_form < "$OLD")
}

new_value() {
  # Prints JSON {old_id,new_id,token}; the token goes straight to $NEW.
  _gotify_py "$_GOTIFY_COMMON"'
import datetime, secrets
rows = app_by_token(sys.stdin.read().strip())
if len(rows) != 1:
    sys.exit("old token does not identify one application")
old_id, name, desc, prio = rows[0]
os.makedirs(STATE, mode=0o700, exist_ok=True)
cs = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"
ctok = "C" + "".join(secrets.choice(cs) for _ in range(14))
now = datetime.datetime.now(datetime.timezone.utc).astimezone()
fmt = lambda d: d.isoformat(sep=" ")
subprocess.run(["systemctl", "stop", "gotify-server"], check=True)
try:
    con = sqlite3.connect(DB)
    cur = con.execute(
        "INSERT INTO clients(token, user_id, name, created_at, elevated_until, expires_after_inactivity_seconds, expires_at)"
        " VALUES (?, (SELECT user_id FROM applications WHERE id = ?), ?, ?, ?, ?, ?)",
        (ctok, old_id, "rotate-secret-temp", fmt(now), fmt(now + datetime.timedelta(hours=2)),
         7200, fmt(now + datetime.timedelta(hours=3))))
    cid = cur.lastrowid
    con.commit(); con.close()
finally:
    subprocess.run(["systemctl", "start", "gotify-server"], check=True)
fd = os.open(f"{STATE}/client", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps({"id": cid, "token": ctok}).encode()); os.close(fd)
for _ in range(30):
    try:
        urllib.request.urlopen(API + "/health", timeout=3); break
    except Exception:
        time.sleep(1)
app = api("POST", "/application", ctok, {"name": name, "description": desc, "defaultPriority": prio})
print(json.dumps({"old_id": old_id, "new_id": app["id"], "token": app["token"]}))
'  < <(_gotify_public_form < "$OLD") > "$NEW.json" || return 1
  python3 - "$NEW.json" "$NEW" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1]))
fd = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, d["token"].encode()); os.close(fd)
open(sys.argv[2] + ".ids", "w").write(f'{d["old_id"]} {d["new_id"]}\n')
print(f'created application id={d["new_id"]} (replaces id={d["old_id"]})', file=sys.stderr)
PY
  shred -u "$NEW.json"
}

_push_deploy() { # cwd is the driver's worktree at the pushed commit
  local ci map="" h
  ci=$(dirname "$NEW")/ci
  mkdir -p "$ci"
  for h in "${PUSH_HOSTS[@]}"; do
    nix build --out-link "$ci/$h-system" ".#nixosConfigurations.$h.config.system.build.toplevel" || return 1
    map+="${map:+,}$h:$h"
  done
  RFU_PUSH_DEPLOY_HOST_MAP=$map RFU_CI_RESULTS_DIR=$ci RFU_DEPLOY_KEY=/run/secrets/deploy-trigger/key \
    bash scripts/push_deploy.sh
}

verify() {
  local want h me new_id got resp
  read -r _ new_id < "$NEW.ids"
  _push_deploy || { echo "push-deploy of ${PUSH_HOSTS[*]} failed" >&2; return 1; }
  want=$(tr -d '\n' < "$NEW" | sha256sum | cut -d' ' -f1)
  me=$(hostname)
  # sops renders these dotenv secrets as "GOTIFY_TOKEN=<value>"; consumers strip it.
  local val="sed 's/^GOTIFY_TOKEN=//' /run/secrets/gotify/token | tr -d '\n'"
  # Every deployed host renders the new value (hash comparison only).
  for h in "${DEPLOY_HOSTS[@]}" "${PUSH_HOSTS[@]}"; do
    if [ "$h" = "$me" ]; then
      got=$(bash -c "$val" | sha256sum | cut -d' ' -f1)
    else
      got=$(ssh -o BatchMode=yes "$h" "$val | sha256sum" | cut -d' ' -f1)
    fi
    [ "$got" = "$want" ] || { echo "$h: rendered token is not the new one" >&2; return 1; }
  done
  # doc2's alert-bridge and alerting keep their own copies of the secret.
  for f in /run/secrets/alert-bridge/gotify-token /run/secrets/gotify-alerting/token; do
    got=$(ssh -o BatchMode=yes "$GOTIFY_HOST" "sudo sed 's/^GOTIFY_TOKEN=//' $f | tr -d '\n' | sha256sum" | cut -d' ' -f1)
    [ "$got" = "$want" ] || { echo "$GOTIFY_HOST:$f is not the new token" >&2; return 1; }
  done
  # A test message from each verify host lands on the new application.
  local cmd
  # shellcheck disable=SC2016 # expanded on the target host
  cmd='printf "X-Gotify-Key: %s\n" "$('"$val"')" | curl -sf -H @- --form-string "title=rotate-secret test from $(hostname)" --form-string "message=gotify-app-token rotation check" --form-string priority=0 "http://192.168.1.35:8050/message"'
  for h in "${VERIFY_HOSTS[@]}"; do
    if [ "$h" = "$me" ]; then resp=$(bash -c "$cmd"); else resp=$(ssh -o BatchMode=yes "$h" "$cmd"); fi || { echo "$h: post failed" >&2; return 1; }
    got=$(printf '%s' "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin)["appid"])')
    [ "$got" = "$new_id" ] || { echo "$h: message landed on app $got, not $new_id" >&2; return 1; }
    echo "verified: $h -> app $new_id" >&2
  done
}

revoke_old() {
  local old_id
  read -r old_id _ < "$NEW.ids"
  # stdin: old token (DB form), then the application id new_value recorded for it.
  { _gotify_public_form < "$OLD"; printf '%s\n' "$old_id"; } | _gotify_py "$_GOTIFY_COMMON"'
tok, want = sys.stdin.read().split()
rows = app_by_token(tok)
if len(rows) != 1 or rows[0][0] != int(want):
    sys.exit("old token no longer identifies the recorded application")
c = json.load(open(f"{STATE}/client"))
api("DELETE", f"/application/{rows[0][0]}", c["token"])
print(f"deleted old application id={rows[0][0]}", file=sys.stderr)
api("DELETE", "/client/%d" % c["id"], c["token"])
os.remove(f"{STATE}/client"); os.rmdir(STATE)
print("deleted temporary client", file=sys.stderr)
'
}

after() {
  echo "Deleting the old application also deleted its message history in Gotify."
  echo "Phone/browser clients are unaffected (client tokens). Non-sops copies of the old"
  echo "app token (e.g. hand-configured apps) stop working; none were known at the last rotation."
}
