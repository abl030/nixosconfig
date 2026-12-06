# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: doc1's Paperless API token (PAPERLESS_TOKEN
# in paperless-mcp.env), the owner superuser's DRF token. Its only consumers
# read /run/secrets/mcp/paperless.env on doc1 (modules/nixos/services/mcp.nix
# re-decrypts it on activation): the paperless/accounting agents and skills.
#
# Paperless keeps one token per user, and POST /api/profile/generate_auth_token/
# replaces it, so new_value revokes the old token as it mints the new one.
# If the run stops after that, recover with the new value or mint another one:
#   ssh doc2 sudo paperless-manage drf_create_token <user>  (prints it; use a file)
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/proxmox-vm/paperless-mcp.env:PAPERLESS_TOKEN")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)

ENV_FILE=/run/secrets/mcp/paperless.env
_url() { sed -n 's/^PAPERLESS_URL=//p' "$ENV_FILE" | sed 's:/*$::'; }

# HTTP status of GET <path> with the token in file $1 (header via stdin, never argv).
_status() {
  printf 'Authorization: Token %s\n' "$(tr -d '\n' < "$1")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 20 -H @- "$(_url)$2"
}

preflight() {
  [ -n "$(_url)" ] || { echo "no PAPERLESS_URL in $ENV_FILE" >&2; return 1; }
  [ "$(_status "$OLD" /api/profile/)" = 200 ] || { echo "current token is not accepted" >&2; return 1; }
  echo "current token accepted by $(_url)" >&2
}

new_value() {
  printf 'Authorization: Token %s\n' "$(tr -d '\n' < "$OLD")" |
    curl -sf --max-time 30 -X POST -H @- -H 'Accept: application/json' \
      "$(_url)/api/profile/generate_auth_token/" > "$NEW.json" || return 1
  python3 - "$NEW.json" "$NEW" <<'PY' || return 1
import json, os, sys
tok = json.load(open(sys.argv[1]))
assert isinstance(tok, str) and len(tok) >= 32, "unexpected response"
fd = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, tok.encode()); os.close(fd)
PY
  shred -u "$NEW.json"
  echo "new token minted; the old one is already revoked" >&2
}

verify() {
  local live="$NEW.live" code i
  (umask 077 && sed -n 's/^PAPERLESS_TOKEN=//p' "$ENV_FILE" | tr -d '\n' > "$live")
  cmp -s "$live" "$NEW" || { echo "$ENV_FILE does not hold the new token" >&2; return 1; }
  for i in 1 2 3 4 5; do
    code=$(_status "$live" "/api/documents/?page_size=1")
    [ "$code" = 200 ] && break
    sleep $((i * 3))
  done
  [ "$code" = 200 ] || { echo "rendered token got $code" >&2; return 1; }
  [ "$(_status "$OLD" /api/profile/)" = 401 ] || { echo "old token is still accepted" >&2; return 1; }
  echo "verified: rendered token 200, old token 401" >&2
}

after() {
  echo "Any non-fleet client that held the old token (none known) needs the new one."
}
