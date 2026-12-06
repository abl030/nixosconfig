# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: the Komga API key (magazines.ablz.au)
# that the automation uses, KOMGA_API_KEY in doc2's and epimetheus'
# komga-sync.env (one value, two copies). App-issued: new_value mints a key
# for the same Komga user with the old one, revoke_old deletes the old key.
#
# Consumers, all read the file per run (no restart):
#   doc2: komga-sync (daily), komga-readmeabook-scan (every 2 min),
#         shelfarr-calibre (timer)
#   epimetheus: marker-convert (rescans Komga after a conversion)
# epimetheus is a roaming dev box: preflight drops it from DEPLOY_HOSTS when
# it is offline; its nightly update renders the new key later, and until then
# marker-convert's rescan just fails soft (`|| true`).
#
# Keys minted here carry the comment "fleet-automation <date>". The first
# key was made by hand with the comment "claude"; revoke_old deletes that and
# every older "fleet-automation" key, never other keys (e.g. koreader-phone).
# docs/wiki/services/komga.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=(
  "secrets/hosts/doc2/komga-sync.env:KOMGA_API_KEY"
  "secrets/hosts/epimetheus/komga-sync.env:KOMGA_API_KEY"
)
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2 epimetheus)

KOMGA_URL=https://magazines.ablz.au
KOMGA_KEY_COMMENT=fleet-automation
KOMGA_LEGACY_COMMENTS='["claude"]'

# Komga API call with the key in <file> (header via curl config on stdin).
_komga() { # <key file> <method> <path> [body out] [json body file] -> HTTP status
  local data=()
  [ -z "${5:-}" ] || data=(-H 'Content-Type: application/json' --data-binary "@$5")
  printf 'header = "X-API-Key: %s"\n' "$(cat "$1")" |
    curl -s -o "${4:-/dev/null}" -w '%{http_code}' --max-time 60 --config - -X "$2" "${data[@]}" "$KOMGA_URL$3"
}

# sha256 of KOMGA_API_KEY in a rendered dotenv on a host, compared with $NEW.
_rendered_ok() { # <host> <file> <sudo|"">
  [ "$(ssh -o BatchMode=yes "$1" "$3 grep ^KOMGA_API_KEY= $2 | cut -d= -f2- | sha256sum")" = \
    "$(printf '%s\n' "$(cat "$NEW")" | sha256sum)" ]
}

preflight() {
  local code
  code=$(_komga "$OLD" GET /api/v2/users/me/api-keys)
  [ "$code" = 200 ] || { echo "old Komga key gets HTTP $code" >&2; return 1; }
  echo "old Komga key works" >&2
  if ! timeout 15 ssh -o BatchMode=yes -o ConnectTimeout=8 epimetheus true 2>/dev/null; then
    DEPLOY_HOSTS=(doc2)
    echo "epimetheus offline: not deploying it now; its nightly update renders the new key" >&2
  fi
}

new_value() {
  local work=${OLD%/*} code
  printf '{"comment": "%s %s"}' "$KOMGA_KEY_COMMENT" "$(date +%Y-%m-%dT%H%M)" > "$work/komga-req.json"
  code=$(_komga "$OLD" POST /api/v2/users/me/api-keys "$work/komga-new.json" "$work/komga-req.json")
  [ "$code" = 200 ] || [ "$code" = 201 ] || { echo "minting a Komga key got HTTP $code" >&2; return 1; }
  # Key into $NEW, id beside it; the key never reaches stdout.
  python3 - "$work/komga-new.json" "$NEW" "$NEW.id" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1]))
for path, val in ((sys.argv[2], d["key"]), (sys.argv[3], d["id"])):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, val.encode())
    os.close(fd)
print(f"minted Komga key id {d['id']}", file=sys.stderr)
PY
  shred -u "$work/komga-new.json"
}

verify() {
  local code
  code=$(_komga "$NEW" GET /api/v1/libraries)
  [ "$code" = 200 ] || { echo "new Komga key gets HTTP $code" >&2; return 1; }
  _rendered_ok doc2 /run/secrets/komga-sync/env sudo || { echo "doc2 komga-sync env does not hold the new key" >&2; return 1; }
  # A consumer on doc2 end to end: the daily sync, run now (about 30 s).
  ssh -o BatchMode=yes doc2 'sudo systemctl start komga-sync.service' ||
    { echo "doc2 komga-sync.service failed with the new key" >&2; return 1; }
  echo "verified: doc2 renders the new key; komga-sync ran OK with it" >&2
  if [[ " ${DEPLOY_HOSTS[*]} " == *" epimetheus "* ]]; then
    # marker-convert runs as abl030, which owns the rendered file.
    _rendered_ok epimetheus /run/secrets/marker-convert/komga-key "" ||
      { echo "epimetheus marker-convert key file does not hold the new key" >&2; return 1; }
    echo "verified: epimetheus renders the new key for marker-convert" >&2
  fi
}

revoke_old() {
  local work=${OLD%/*} code
  code=$(_komga "$NEW" GET /api/v2/users/me/api-keys "$work/komga-keys.json")
  [ "$code" = 200 ] || { echo "listing Komga keys got HTTP $code" >&2; return 1; }
  python3 - "$work/komga-keys.json" "$(cat "$NEW.id")" "$KOMGA_KEY_COMMENT" "$KOMGA_LEGACY_COMMENTS" > "$work/komga-old-ids" <<'PY'
import json, sys
keys, new_id, prefix, legacy = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3], json.loads(sys.argv[4])
for k in keys:
    if k["id"] != new_id and (k["comment"] in legacy or k["comment"].startswith(prefix + " ")):
        print(k["id"])
PY
  [ -s "$work/komga-old-ids" ] || { echo "no old Komga key found to delete" >&2; return 1; }
  while read -r id; do
    code=$(_komga "$NEW" DELETE "/api/v2/users/me/api-keys/$id")
    [ "$code" = 204 ] || [ "$code" = 200 ] || { echo "deleting Komga key $id got HTTP $code" >&2; return 1; }
    echo "deleted Komga key $id" >&2
  done < "$work/komga-old-ids"
  code=$(_komga "$OLD" GET /api/v1/libraries)
  [ "$code" = 401 ] || [ "$code" = 403 ] || { echo "old Komga key gets HTTP $code after delete, not 401/403" >&2; return 1; }
  code=$(_komga "$NEW" GET /api/v1/libraries)
  [ "$code" = 200 ] || { echo "new Komga key gets HTTP $code after delete" >&2; return 1; }
  echo "verified: old key refused, new key 200" >&2
}

after() {
  [[ " ${DEPLOY_HOSTS[*]} " == *" epimetheus "* ]] ||
    echo "epimetheus was offline: its nightly update renders the new key for marker-convert."
}
