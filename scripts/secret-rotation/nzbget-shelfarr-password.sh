# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: NZBGet's restricted account "shelfarr"
# (nzbget_restricted_password in doc2's shelfarr-bootstrap.json). NZBGet runs
# on tower (container nzbget, /mnt/user/appdata/nzbget/nzbget.conf:
# RestrictedUsername/RestrictedPassword; only Shelfarr uses that account).
# Nothing renders the sops copy; the live copies are nzbget.conf and
# Shelfarr's NZBGet download client row. verify (after the push) rewrites
# RestrictedPassword in nzbget.conf (value on stdin, file kept in place),
# reloads NZBGet over its loopback JSON-RPC (AuthorizedIP=127.0.0.1), sets
# the Shelfarr client password (rails runner) and has Shelfarr call NZBGet
# with it, then checks new 200 / old 401 through https://nzbget.ablz.au.
# docs/wiki/services/shelfarr.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/doc2/shelfarr-bootstrap.json:nzbget_restricted_password")
# shellcheck disable=SC2034
DEPLOY_HOSTS=()

NZB_CONF=/mnt/user/appdata/nzbget/nzbget.conf
NZB_URL=https://nzbget.ablz.au/jsonrpc/version

_nzb_sha() { tr -d '\n' | sha256sum | cut -d' ' -f1; }
_nzb_status() { # <password file> -> HTTP status as the restricted user
  printf 'user = "shelfarr:%s"\n' "$(tr -d '\n' < "$1")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 30 --config - "$NZB_URL"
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
  [ "$(ssh -o BatchMode=yes root@tower "sed -n 's/^RestrictedUsername=//p' $NZB_CONF")" = shelfarr ] ||
    { echo "NZBGet's restricted user is not shelfarr" >&2; return 1; }
  [ "$(ssh -o BatchMode=yes root@tower "sed -n 's/^RestrictedPassword=//p' $NZB_CONF" | _nzb_sha)" = "$(_nzb_sha < "$OLD")" ] ||
    { echo "nzbget.conf does not hold the sops value" >&2; return 1; }
  echo "NZBGet: current restricted login works; nzbget.conf matches sops" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
}

verify() {
  local r i code
  # shellcheck disable=SC2016 # runs on tower
  r=$(ssh -o BatchMode=yes root@tower 'set -e
    f='"$NZB_CONF"'
    t=$(mktemp); trap "rm -f $t" EXIT
    awk '\''NR==FNR { v = $0; next } /^RestrictedPassword=/ { print "RestrictedPassword=" v; next } { print }'\'' /dev/stdin "$f" > "$t"
    [ "$(grep -c "^RestrictedPassword=" "$t")" = 1 ] && [ "$(wc -l < "$t")" = "$(wc -l < "$f")" ]
    cat "$t" > "$f"
    docker exec nzbget curl -s -o /dev/null -w "%{http_code}" -d "{\"method\":\"reload\",\"params\":[]}" http://127.0.0.1:6789/jsonrpc' < "$NEW")
  [ "$r" = 200 ] || { echo "NZBGet: rewrite/reload got '$r'" >&2; return 1; }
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
