# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: the Jellyfin API key in doc2's
# soularr.env (JELLYFIN_TOKEN). Jellyfin runs on igpu (https://jelly.ablz.au).
# One key, two consumers on doc2:
#   - cratedigger's Jellyfin notifier: cratedigger-secrets-split copies the
#     key to /run/cratedigger-secrets/JELLYFIN_TOKEN, and cratedigger reads
#     that file on every call (no worker restart; the split unit is restarted).
#   - watchstate (Plex<->Jellyfin sync, not Nix-configured): the same key sits
#     in /mnt/virtio/watchstate/config/servers.yaml and in every sub-user's
#     users/<name>/servers.yaml (plus servers.yaml.bak). verify rewrites those
#     after the new key is pushed and rendered, then restarts the container.
# App-issued: new_value mints a key with the old one (POST /Auth/Keys), and
# revoke_old deletes the old one. Jellyfin 10.11+ accepts only the
# `Authorization: MediaBrowser Token="..."` header, not X-Emby-Token.
# The first key was named "Watchstate"; new ones are "fleet-automation <date>".
# docs/wiki/services/jellyfin.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/doc2/soularr.env:JELLYFIN_TOKEN")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)
# shellcheck disable=SC2034
RESTART=("doc2:cratedigger-secrets-split.service")

JF_URL=https://jelly.ablz.au
JF_APP=fleet-automation
WS_DIR=/mnt/virtio/watchstate

# Key and URL go through curl's config on stdin (a DELETE URL carries a key).
_jf() { # <key file> <method> <path> [body out] -> HTTP status
  printf 'header = "Authorization: MediaBrowser Token=\\"%s\\""\nurl = "%s%s"\n' "$(tr -d '\n' < "$1")" "$JF_URL" "$3" |
    curl -s -o "${4:-/dev/null}" -w '%{http_code}' --max-time 30 --config - -X "$2"
}

_jf_keys() { # <key file> <out> -> lists keys into <out>
  local code
  code=$(_jf "$1" GET /Auth/Keys "$2")
  [ "$code" = 200 ] || { echo "listing Jellyfin keys got HTTP $code" >&2; return 1; }
}

_sha() { tr -d '\n' | sha256sum | cut -d' ' -f1; }

# Count of watchstate files on doc2 holding the key in <file> (key on stdin).
_ws_count() {
  tr -d '\n' < "$1" | ssh -o BatchMode=yes doc2 "sudo grep -rlF -f /dev/stdin $WS_DIR/config $WS_DIR/users | wc -l"
}

preflight() {
  local code n
  code=$(_jf "$OLD" GET /Users)
  [ "$code" = 200 ] || { echo "old Jellyfin key gets HTTP $code" >&2; return 1; }
  ssh -o BatchMode=yes doc2 'sudo -n true && systemctl is-active --quiet podman-watchstate' ||
    { echo "need sudo and a running watchstate on doc2" >&2; return 1; }
  n=$(_ws_count "$OLD")
  echo "old Jellyfin key works; watchstate holds it in $n file(s)" >&2
}

new_value() {
  local work=${OLD%/*} code name
  _jf_keys "$OLD" "$work/jf-before.json" || return 1
  name="$JF_APP $(date +%Y-%m-%dT%H%M)"
  code=$(_jf "$OLD" POST "/Auth/Keys?app=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$name")")
  [ "$code" = 204 ] || [ "$code" = 200 ] || { echo "minting a Jellyfin key got HTTP $code" >&2; return 1; }
  _jf_keys "$OLD" "$work/jf-after.json" || return 1
  python3 - "$work/jf-before.json" "$work/jf-after.json" "$name" "$NEW" <<'PY'
import json, os, sys
before = {k["AccessToken"] for k in json.load(open(sys.argv[1]))["Items"]}
new = [k for k in json.load(open(sys.argv[2]))["Items"]
       if k["AccessToken"] not in before and k.get("AppName") == sys.argv[3]]
if len(new) != 1:
    sys.exit(f"expected one new key named {sys.argv[3]!r}, found {len(new)}")
fd = os.open(sys.argv[4], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, new[0]["AccessToken"].encode()); os.close(fd)
print(f"minted Jellyfin key {sys.argv[3]!r}", file=sys.stderr)
PY
  local rc=$?
  shred -u "$work/jf-before.json" "$work/jf-after.json"
  return $rc
}

# Rewrite every watchstate copy of the old key to the new one in place
# (keeps owner and mode); prints the number of files changed.
_ws_rewrite() {
  { tr -d '\n' < "$OLD"; printf '\n'; tr -d '\n' < "$NEW"; printf '\n'; } |
    ssh -o BatchMode=yes doc2 "sudo python3 -c $(printf '%q' '
import glob, sys
old, new = sys.stdin.read().split()
n = 0
for p in glob.glob("'"$WS_DIR"'/config/servers.yaml*") + glob.glob("'"$WS_DIR"'/users/*/servers.yaml"):
    s = open(p).read()
    if old in s:
        with open(p, "r+") as f:
            f.write(s.replace(old, new)); f.truncate()
        n += 1
print(n)
')"
}

verify() {
  local want got code n i
  want=$(_sha < "$NEW")
  got=$(ssh -o BatchMode=yes doc2 'sudo cat /run/cratedigger-secrets/JELLYFIN_TOKEN' | _sha)
  [ "$got" = "$want" ] || { echo "doc2 /run/cratedigger-secrets/JELLYFIN_TOKEN is not the new key" >&2; return 1; }
  # cratedigger's notifier path: the split file, used from doc2 as root.
  # shellcheck disable=SC2087 # $JF_URL expands here on purpose; \$(cat) runs on doc2
  code=$(ssh -o BatchMode=yes doc2 'sudo bash -s' <<EOF
printf 'Authorization: MediaBrowser Token="%s"\n' "\$(cat /run/cratedigger-secrets/JELLYFIN_TOKEN)" |
  curl -s -o /dev/null -w '%{http_code}' --max-time 30 -H @- $JF_URL/Library/VirtualFolders
EOF
)
  [ "$code" = 200 ] || { echo "doc2 split key gets HTTP $code" >&2; return 1; }
  echo "verified: doc2 cratedigger split file holds the new key, Jellyfin 200" >&2
  n=$(_ws_rewrite) || { echo "watchstate rewrite failed" >&2; return 1; }
  echo "watchstate: rewrote $n file(s)" >&2
  [ "$(_ws_count "$OLD")" = 0 ] || { echo "watchstate still holds the old key" >&2; return 1; }
  ssh -o BatchMode=yes doc2 'sudo systemctl restart podman-watchstate.service' || { echo "watchstate restart failed" >&2; return 1; }
  for i in 1 2 3 4 5 6; do
    sleep $((i * 5))
    if ssh -o BatchMode=yes doc2 'sudo podman exec watchstate console backend:test -s jellyfin getUsersList --json 2>/dev/null' |
      python3 -c 'import json,sys; sys.exit(0 if isinstance(json.load(sys.stdin).get("result"), list) else 1)' 2>/dev/null; then
      echo "verified: watchstate lists Jellyfin users with the new key" >&2
      return 0
    fi
  done
  echo "watchstate cannot list Jellyfin users after the rewrite" >&2
  return 1
}

revoke_old() {
  local code
  code=$(printf '%s' "$(tr -d '\n' < "$OLD")" | python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.stdin.read(), safe=""))' |
    { read -r k; _jf "$NEW" DELETE "/Auth/Keys/$k"; })
  [ "$code" = 204 ] || [ "$code" = 200 ] || { echo "deleting the old Jellyfin key got HTTP $code" >&2; return 1; }
  code=$(_jf "$OLD" GET /Users)
  [ "$code" = 401 ] || [ "$code" = 403 ] || { echo "old Jellyfin key gets HTTP $code after delete" >&2; return 1; }
  code=$(_jf "$NEW" GET /Users)
  [ "$code" = 200 ] || { echo "new Jellyfin key gets HTTP $code after delete" >&2; return 1; }
  echo "verified: old Jellyfin key 401, new key 200" >&2
}

after() {
  echo "Jellystat has its own Jellyfin key (\"Jellystat\"), untouched."
}
