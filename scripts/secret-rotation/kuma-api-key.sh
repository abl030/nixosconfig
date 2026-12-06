# shellcheck shell=bash
# Recipe for scripts/rotate-secret: the Uptime Kuma API key (KUMA_API_KEY,
# "uk<id>_<secret>"), used as Basic-auth password on status.ablz.au/metrics by
# the uptime-kuma skill and operators ($KUMA_API_KEY_FILE on each host).
#
# The key is app-issued: Kuma stores only a bcrypt hash per key id. new_value
# logs in with the admin password from sops and creates a new key with the old
# key's name; revoke_old deletes the old key id (the "uk<id>_" prefix of the
# old value). Consumers read the file on each use, so no restart is needed.
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_kuma.sh
. "$(dirname "${BASH_SOURCE[0]}")/_kuma.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/uptime-kuma-api.env:KUMA_API_KEY")
# Every recipient of secrets/uptime-kuma-api.env (.sops.yaml): musicbrainz and
# discogs set deployOperatorApiKey = false.
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm doc2 igpu caddy)
# No nixos-upgrade unit on these; the driver push-deploys them.
# shellcheck disable=SC2034
PUSH_HOSTS=(servarr kopia)

_creds() { # -> "user=<file> pass=<file>"
  local u p
  u=$(_kuma_sops_file secrets/uptime-kuma.env KUMA_USERNAME user) &&
    p=$(_kuma_sops_file secrets/uptime-kuma.env KUMA_PASSWORD pass) &&
    printf 'user=%s pass=%s' "$u" "$p"
}

_KUMA_KEYS="$_KUMA_COMMON"'
def old_id():
    k = c["old"]
    if not (k.startswith("uk") and "_" in k):
        sys.exit("old value is not a uk<id>_ API key")
    return int(k[2:k.index("_")])
'

preflight() {
  local creds code
  creds=$(_creds) || return 1
  code=$(_kuma_metrics_status "$OLD")
  [ "$code" = 200 ] || { echo "old API key gets HTTP $code on /metrics" >&2; return 1; }
  # shellcheck disable=SC2086 # name=file pairs
  _kuma_run "$_KUMA_KEYS"'
api = login(c["pass"])
keys = {k["id"]: k for k in api.get_api_keys()}
api.disconnect()
k = keys.get(old_id())
if not k or not k["active"]:
    sys.exit("old API key id is not an active Kuma key")
print("old API key: id=%s name=%s" % (k["id"], k["name"]), file=sys.stderr)
' $creds old="$OLD"
}

new_value() {
  local creds
  creds=$(_creds) || return 1
  # shellcheck disable=SC2086
  _kuma_run "$_KUMA_KEYS"'
api = login(c["pass"])
keys = {k["id"]: k for k in api.get_api_keys()}
oid = old_id()
r = api.add_api_key(name=keys[oid]["name"], expires=None, active=True)
api.disconnect()
print(json.dumps({"old_id": oid, "new_id": r["keyID"], "key": r["key"]}))
' $creds old="$OLD" > "$NEW.json" || return 1
  python3 - "$NEW.json" "$NEW" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1]))
fd = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, d["key"].encode()); os.close(fd)
open(sys.argv[2] + ".ids", "w").write(f'{d["old_id"]} {d["new_id"]}\n')
print(f'created API key id={d["new_id"]} (replaces id={d["old_id"]})', file=sys.stderr)
PY
  shred -u "$NEW.json"
}

verify() {
  local want h me got code
  want=$(sha256sum < "$NEW" | cut -d' ' -f1)
  me=$(hostname)
  # The operator copy is abl030-owned, so no sudo is needed (locked hosts too).
  # sops renders the whole dotenv file; the key is the KUMA_API_KEY= line.
  # shellcheck disable=SC2016 # expanded on the target host
  local cmd='k=$(grep -m1 "^KUMA_API_KEY=" /run/secrets/uptime-kuma/api | cut -d= -f2-); printf "user = \":%s\"\n" "$k" | curl -s -o /dev/null -w "%{http_code}" --max-time 30 --config - https://status.ablz.au/metrics; printf " "; printf "%s" "$k" | sha256sum'
  for h in "${DEPLOY_HOSTS[@]}" "${PUSH_HOSTS[@]}"; do
    if [ "$h" = "$me" ]; then got=$(bash -c "$cmd"); else got=$(ssh -o BatchMode=yes "$h" "$cmd"); fi
    read -r code got _ <<< "$got"
    [ "$got" = "$want" ] || { echo "$h: rendered API key is not the new one" >&2; return 1; }
    [ "$code" = 200 ] || { echo "$h: new key gets HTTP $code on /metrics" >&2; return 1; }
    echo "verified: $h renders the new key and reads /metrics with it" >&2
  done
}

revoke_old() {
  local creds old_id code
  creds=$(_creds) || return 1
  read -r old_id _ < "$NEW.ids"
  # shellcheck disable=SC2086
  _kuma_run "$_KUMA_KEYS"'
oid = old_id()
if oid != int(c["want"]):
    sys.exit("old key id changed since new_value")
api = login(c["pass"])
api.delete_api_key(oid)
api.disconnect()
print(f"deleted old API key id={oid}", file=sys.stderr)
' $creds old="$OLD" want=<(printf '%s' "$old_id") || return 1
  code=$(_kuma_metrics_status "$OLD")
  [ "$code" = 401 ] || { echo "old API key still gets HTTP $code" >&2; return 1; }
  echo "verified: old API key refused (HTTP 401)" >&2
}

after() {
  echo "Non-sops copies of the old Kuma API key (hand-configured clients) stop working."
}
