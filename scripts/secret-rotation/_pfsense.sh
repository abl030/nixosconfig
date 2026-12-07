# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD, $NEW come from scripts/rotate-secret
# Shared helpers for the pfSense REST API key recipes (pfsense-mcp-api-key,
# pfsense-exporter-api-key). Sourced by a recipe; not a recipe itself.
#
# pfSense REST API v2 mints keys only for a BasicAuth caller (POST
# /api/v2/auth/key) and stores only their hash, so with no admin password on
# doc1 the recipes mint through the one sanctioned on-box path,
# POST /api/v2/diagnostics/command_prompt, running the REST package's own
# RESTAPIKey model in PHP as the key's user. Same code path as the endpoint:
# random_bytes key, sha256 hash in config.xml, backup + sync on apply.
# Keys are identified by sha256(key) == the stored hash (read via the model;
# the API redacts it), never by array id alone: ids shift when a key is deleted.
# docs/wiki/infrastructure/secret-rotation.md

PF_API=$src/scripts/pfsense-api
PF_ENV=/run/secrets/mcp/pfsense.env

# Run PHP on pfSense via command_prompt; stdout = the command's output.
# The PHP travels base64-encoded in a JSON body file (no quoting, no argv).
_pf_php() { # <php code>
  local b64 out
  b64=$(printf '%s' "$1" | base64 -w0)
  out=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/pfphp.XXXXXX")
  jq -n --arg c "php -r \"eval(base64_decode('$b64'));\"" '{command: $c}' |
    "$PF_API" POST /api/v2/diagnostics/command_prompt - > "$out" 2>/dev/null || {
    echo "command_prompt failed" >&2
    rm -f "$out"
    return 1
  }
  jq -r '.data.output // empty' "$out"
  rm -f "$out"
}

# One JSON line per key: {"id","username","descr","hash_algo","hash"}.
_pf_keys() {
  # shellcheck disable=SC2016 # PHP, not shell
  _pf_php 'require_once("RESTAPI/autoloader.inc");
foreach (RESTAPI\Models\RESTAPIKey::read_all()->model_objects as $k) {
  echo json_encode(["id" => $k->id, "username" => $k->username->value, "descr" => $k->descr->value,
    "hash_algo" => $k->hash_algo->value, "hash" => $k->hash->value]), "\n";
}'
}

# The key (JSON line) whose stored hash matches the key in <file>; empty if none.
_pf_key_for() { # <key file>
  local keys h
  keys=$(_pf_keys) || return 1
  h=$(tr -d '\n' < "$1" | sha256sum | cut -d' ' -f1)
  printf '%s\n' "$keys" | jq -c --arg h "$h" 'select(.hash_algo == "sha256" and .hash == $h) | del(.hash)'
}

# Mint a 32-byte sha256 key for <user> with <descr>; key written to <out> (0600).
_pf_mint() { # <user> <descr> <out file>
  local raw
  raw=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/pfmint.XXXXXX")
  _pf_php "require_once(\"RESTAPI/autoloader.inc\");
\$c = new RESTAPI\\Core\\Auth();
\$c->username = $(jq -n --arg u "$1" '$u');
\$k = new RESTAPI\\Models\\RESTAPIKey(data: [\"descr\" => $(jq -n --arg d "$2" '$d'), \"length_bytes\" => 32, \"hash_algo\" => \"sha256\"], client: \$c);
\$k->create();
echo json_encode([\"id\" => \$k->id, \"username\" => \$k->username->value, \"key\" => \$k->key->value]);" > "$raw" || { rm -f "$raw"; return 1; }
  python3 - "$raw" "$3" "$1" <<'PY' || { rm -f "$raw"; return 1; }
import json, os, sys
raw, out, user = sys.argv[1:]
try:
    d = json.loads(open(raw).read().strip().splitlines()[-1])
except Exception:
    sys.exit("mint: no JSON from pfSense (output not shown: it may hold a key)")
if d.get("username") != user or len(d.get("key") or "") != 64:
    sys.exit("mint: unexpected result (username/key length)")
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, d["key"].encode()); os.close(fd)
print(f"minted a key for {user} (id {d['id']})", file=sys.stderr)
PY
  shred -u "$raw"
}

# HTTP code for GET <path> with the key in <file> (header via file, not argv).
# Only for keys expected to work: a failed login feeds pfSense login protection.
_pf_status() { # <key file> [path]
  local h code
  h=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/pfh.XXXXXX")
  printf 'X-API-Key: %s\nAccept: application/json\n' "$(cat "$1")" > "$h"
  code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 60 -H "@$h" \
    "$(grep -m1 '^PFSENSE_HOST=' "$PF_ENV" | cut -d= -f2- | sed 's:/*$::')${2:-/api/v2/status/interfaces}")
  rm -f "$h"
  printf '%s' "$code"
}

# Delete the key whose hash matches <file> (re-resolved by hash right before
# the delete), then require its hash to be gone from the key store. A key
# authenticates only by matching a stored hash, so that proves it is refused.
# Deliberately no "old key gets 401" probe: every failed REST login counts
# toward pfSense's login protection (sshguard), and three within its window
# block doc1 from :443 for minutes (hit 2026-12-07 while writing this).
_pf_delete() { # <key file> <expected username>
  local k id h
  k=$(_pf_key_for "$1") || return 1
  [ "$(printf '%s\n' "$k" | grep -c .)" = 1 ] || { echo "old key: not exactly one stored key matches its hash" >&2; return 1; }
  [ "$(jq -r .username <<< "$k")" = "$2" ] || { echo "old key belongs to an unexpected user" >&2; return 1; }
  id=$(jq -r .id <<< "$k")
  # DELETE /api/v2/auth/key is BasicAuth-only too: delete through the model,
  # matching the hash again on the box so a shifted id cannot hit another key.
  h=$(tr -d '\n' < "$1" | sha256sum | cut -d' ' -f1)
  [ "$(_pf_php "require_once(\"RESTAPI/autoloader.inc\");
foreach (RESTAPI\\Models\\RESTAPIKey::read_all()->model_objects as \$k) {
  if (\$k->hash_algo->value === \"sha256\" && \$k->hash->value === \"$h\") { \$k->delete(); echo \"deleted\"; break; }
}")" = deleted ] || { echo "delete of key id $id failed" >&2; return 1; }
  [ -z "$(_pf_key_for "$1")" ] || { echo "key still stored after delete" >&2; return 1; }
  echo "verified: key (was id $id, user $2) deleted; its hash is no longer stored, so it cannot authenticate" >&2
}
