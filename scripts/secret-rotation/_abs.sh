# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Audiobookshelf helpers for rotate-secret recipes (abs-*). ABS API keys are
# JWTs ({keyId, name, type: "api"}) managed under /api/api-keys by admins;
# the key itself is shown only once, in the create reply.
# docs/wiki/infrastructure/secret-rotation.md

ABS_URL=https://audiobooks.ablz.au
ABS_SH_FILE=secrets/hosts/doc2/shelfarr-bootstrap.json
# doc1's rendered root (abl030) key; the admin key for user changes.
ABS_ROOT_ENV=/run/secrets/mcp/audiobookshelf.env

_abs_sha() { tr -d '\n' | sha256sum | cut -d' ' -f1; }
_abs_work() { printf '%s' "${OLD%/*}"; }

# Key, URL and body via curl config/stdin, never argv.
_abs() { # <key file> <method> <path> [out] [json body file] -> HTTP status
  local data=()
  [ -z "${5:-}" ] || data=(--data-binary "@$5")
  printf 'header = "Authorization: Bearer %s"\nheader = "Content-Type: application/json"\nurl = "%s%s"\n' \
    "$(tr -d '\n' < "$1")" "$ABS_URL" "$3" |
    curl -s -o "${4:-/dev/null}" -w '%{http_code}' --max-time 30 --config - -X "$2" "${data[@]}"
}

_abs_key_id() { # <key file> -> keyId claim
  python3 -c '
import base64, json, sys
p = open(sys.argv[1]).read().strip().split(".")[1]
print(json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))["keyId"])' "$1"
}

_abs_me() { # <key file> -> "<user id> <type>"
  local out code
  out=$(_abs_work)/abs-me.json
  code=$(_abs "$1" GET /api/me "$out")
  [ "$code" = 200 ] || { echo "ABS /api/me gets HTTP $code" >&2; return 1; }
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["id"], d["type"])' "$out"
  rm -f "$out"
}

# Mint an API key for <user id> named <name> with admin key <file>; key to
# $NEW, its id to $NEW.id.
_abs_mint() { # <admin key file> <user id> <name>
  local w code
  w=$(_abs_work)
  python3 -c 'import json,sys; print(json.dumps({"name": sys.argv[1], "userId": sys.argv[2], "isActive": True}))' \
    "$3" "$2" > "$w/abs-req.json"
  code=$(_abs "$1" POST /api/api-keys "$w/abs-new.json" "$w/abs-req.json")
  [ "$code" = 200 ] || { rm -f "$w/abs-new.json"; echo "minting an ABS key got HTTP $code" >&2; return 1; }
  python3 - "$w/abs-new.json" "$NEW" "$NEW.id" <<'PY'
import json, os, sys
k = json.load(open(sys.argv[1]))["apiKey"]
for path, val in ((sys.argv[2], k["apiKey"]), (sys.argv[3], k["id"])):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, val.encode()); os.close(fd)
print(f"minted ABS key {k['id']} ({k['name']})", file=sys.stderr)
PY
  local rc=$?
  shred -u "$w/abs-new.json"
  return $rc
}

# Delete the old key (id from its JWT) with the new one; old 401, new 200.
_abs_revoke_old() {
  local code
  code=$(_abs "$NEW" DELETE "/api/api-keys/$(_abs_key_id "$OLD")")
  [ "$code" = 200 ] || [ "$code" = 204 ] || { echo "deleting the old ABS key got HTTP $code" >&2; return 1; }
  code=$(_abs "$OLD" GET /api/me)
  [ "$code" = 401 ] || [ "$code" = 403 ] || { echo "old ABS key gets HTTP $code after delete" >&2; return 1; }
  code=$(_abs "$NEW" GET /api/me)
  [ "$code" = 200 ] || { echo "new ABS key gets HTTP $code after delete" >&2; return 1; }
  echo "verified: old ABS key refused, new key 200" >&2
}

# ABS password login: ok | refused | error <code>.
_abs_login() { # <username file> <password file>
  local w code
  w=$(_abs_work)
  (umask 077 && python3 -c 'import json,sys; print(json.dumps({"username": open(sys.argv[1]).read().strip(), "password": open(sys.argv[2]).read().rstrip("\n")}))' \
    "$1" "$2" > "$w/abs-login.json")
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 -H 'Content-Type: application/json' \
    --data-binary "@$w/abs-login.json" "$ABS_URL/login")
  shred -u "$w/abs-login.json"
  case $code in 200) echo ok ;; 401) echo refused ;; *) echo "error $code" ;; esac
}

_abs_sh_field() { # <field> -> file with that shelfarr-bootstrap.json value
  local out
  out=$(_abs_work)/abs-sh-$1
  (umask 077 && cd "${wt:-$src}" && sops -d --extract "[\"$1\"]" "$ABS_SH_FILE" > "$out") && printf '%s' "$out"
}

_abs_root_key() { # -> file with doc1's rendered root key
  local out
  out=$(_abs_work)/abs-root
  (umask 077 && sed -n 's/^AUDIOBOOKSHELF_TOKEN=//p' "$ABS_ROOT_ENV" | tr -d '\n' > "$out") && [ -s "$out" ] && printf '%s' "$out"
}

# Ruby on stdin-fed values inside the Shelfarr container (doc2); prints the last line.
_abs_shelfarr_runner() { # <ruby code>; stdin: values
  local b64
  b64=$(printf '%s' "$1" | base64 -w0)
  ssh -o BatchMode=yes doc2 "sudo podman exec -i shelfarr bash -c 'export SECRET_KEY_BASE=\$(cat /rails/storage/.secret_key_base); . /rails/storage/.encryption_keys; RAILS_LOG_LEVEL=warn exec bin/rails runner \"\$(echo $b64 | base64 -d)\"'" 2>/dev/null | tail -1
}
