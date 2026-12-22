# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: NZBGet's restricted account "shelfarr"
# (nzbget_restricted_password in doc2's shelfarr-bootstrap.json). NZBGet runs
# in the usenet guest on the downloads VM, which has no shell access, so its
# config is read and written over JSON-RPC (RestrictedUsername/
# RestrictedPassword; only Shelfarr uses that account). The calls are made on
# servarr, one of the two hosts the gateway admits, with the control login
# Sonarr already stores. Nothing renders the sops copy; the live copies are
# nzbget.conf and Shelfarr's NZBGet download client row. verify (after the
# push) saves RestrictedPassword (value on stdin), reloads NZBGet, sets the
# Shelfarr client password (rails runner) and has Shelfarr call NZBGet
# with it, then checks new 200 / old 401 through https://nzbget.ablz.au.
# docs/wiki/services/shelfarr.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/doc2/shelfarr-bootstrap.json:nzbget_restricted_password")
# shellcheck disable=SC2034
DEPLOY_HOSTS=()

NZB_URL=https://nzbget.ablz.au/jsonrpc/version

_nzb_sha() { tr -d '\n' | sha256sum | cut -d' ' -f1; }
_nzb_status() { # <password file> -> HTTP status as the restricted user
  printf 'user = "shelfarr:%s"\n' "$(tr -d '\n' < "$1")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 30 --config - "$NZB_URL"
}

# NZBGet's stored config over JSON-RPC, value on stdin.
#   check  prints ok when the restricted account is shelfarr with that password
#   set    saves that password, reloads, prints ok
_nzb_config() { # check|set
  local b64
  b64=$(base64 -w0 << 'PY'
import base64, json, sqlite3, sys, urllib.request
value = sys.stdin.read().strip()
db = sqlite3.connect("file:/var/lib/sonarr/.config/NzbDrone/sonarr.db?mode=ro", uri=True)
login = json.loads(db.execute("select Settings from DownloadClients where Implementation='Nzbget'").fetchone()[0])
auth = "Basic " + base64.b64encode(f"{login['username']}:{login['password']}".encode()).decode()
def call(method, *params):
    req = urllib.request.Request(
        f"http://{login['host']}:{login['port']}/jsonrpc",
        data=json.dumps({"method": method, "params": list(params)}).encode(),
        headers={"Authorization": auth},
    )
    return json.load(urllib.request.urlopen(req, timeout=30))["result"]
config = call("loadconfig")
rows = {o["Name"]: o for o in config}
if rows["RestrictedUsername"]["Value"] != "shelfarr" or not value:
    sys.exit("restricted user is not shelfarr, or no value given")
if sys.argv[1] == "set":
    rows["RestrictedPassword"]["Value"] = value
    if not call("saveconfig", config):
        sys.exit("saveconfig refused")
    call("reload")
    print("ok")
else:
    print("ok" if rows["RestrictedPassword"]["Value"] == value else "differs")
PY
  )
  ssh -o BatchMode=yes servarr "sudo -n python3 -I -c \"\$(echo $b64 | base64 -d)\" $1"
}

_nzb_runner() { # <ruby code>; stdin: values. Shelfarr container on doc2.
  local b64
  b64=$(printf '%s' "$1" | base64 -w0)
  ssh -o BatchMode=yes doc2 "sudo podman exec -i shelfarr bash -c 'export SECRET_KEY_BASE=\$(cat /rails/storage/.secret_key_base); . /rails/storage/.encryption_keys; RAILS_LOG_LEVEL=warn exec bin/rails runner \"\$(echo $b64 | base64 -d)\"'" 2>/dev/null | tail -1
}

preflight() {
  local code
  code=$(_nzb_status "$OLD")
  [ "$code" = 200 ] || { echo "NZBGet: current restricted password gets HTTP $code" >&2; return 1; }
  [ "$(_nzb_config check < "$OLD")" = ok ] ||
    { echo "NZBGet's config does not hold the sops value for shelfarr" >&2; return 1; }
  echo "NZBGet: current restricted login works; nzbget.conf matches sops" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
}

verify() {
  local r i code
  r=$(_nzb_config set < "$NEW")
  [ "$r" = ok ] || { echo "NZBGet: saving the new password got '$r'" >&2; return 1; }
  for i in 1 2 3 4 5 6; do
    sleep $((i * 5))
    code=$(_nzb_status "$NEW")
    [ "$code" = 200 ] && break
  done
  [ "$code" = 200 ] || { echo "NZBGet: new restricted password gets HTTP $code after reload" >&2; return 1; }
  code=$(_nzb_status "$OLD")
  [ "$code" = 401 ] || { echo "NZBGet: old restricted password gets HTTP $code, not 401" >&2; return 1; }
  echo "verified: NZBGet new restricted login 200, old 401" >&2
  r=$(_nzb_runner '
require "net/http"
require "digest"
n = STDIN.read.strip
c = DownloadClient.find_by(client_type: "nzbget", username: "shelfarr")
if c.nil? then puts "noclient"; exit end
c.update!(password: n)
c.reload
u = URI.join(c.url.chomp("/") + "/", "jsonrpc/version")
req = Net::HTTP::Get.new(u)
req.basic_auth(c.username, c.password)
r = Net::HTTP.start(u.host, u.port, use_ssl: u.scheme == "https", open_timeout: 15, read_timeout: 30) { |h| h.request(req) }
puts(r.code == "200" ? "ok #{Digest::SHA256.hexdigest(c.password)}" : "http#{r.code}")
' < "$NEW")
  [ "$r" = "ok $(_nzb_sha < "$NEW")" ] || { echo "Shelfarr NZBGet client: ${r%% *}" >&2; return 1; }
  echo "verified: Shelfarr stores the new NZBGet password and reaches NZBGet with it" >&2
}
