# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: doc1's Audiobookshelf API key
# (AUDIOBOOKSHELF_TOKEN in proxmox-vm/audiobookshelf-mcp.env), an API key of
# the ABS root user (first one named "Claude"). Rendered to
# /run/secrets/mcp/audiobookshelf.env, which the audiobookshelf agent and
# scripts (abs-runtime-audit.py, audiobook-chapter-rebuild.py) read per use;
# nothing holds it in a long-running process. new_value mints a key for the
# same user with the old one; revoke_old deletes the old key.
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_abs.sh
. "$(dirname "${BASH_SOURCE[0]}")/_abs.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/proxmox-vm/audiobookshelf-mcp.env:AUDIOBOOKSHELF_TOKEN")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)

preflight() {
  local me
  me=$(_abs_me "$OLD") || return 1
  [ "${me#* }" = root ] || { echo "the current key is not the ABS root user's" >&2; return 1; }
  echo "current ABS key works (root user)" >&2
}

new_value() {
  local me
  me=$(_abs_me "$OLD") || return 1
  _abs_mint "$OLD" "${me%% *}" "Claude (doc1) $(date +%Y-%m-%d)"
}

verify() {
  local live code lib
  live=$(_abs_root_key) || { echo "$ABS_ROOT_ENV has no key" >&2; return 1; }
  [ "$(_abs_sha < "$live")" = "$(_abs_sha < "$NEW")" ] || { echo "$ABS_ROOT_ENV does not hold the new key" >&2; return 1; }
  lib=$(sed -n 's/^AUDIOBOOKSHELF_LIBRARY_ID=//p' "$ABS_ROOT_ENV")
  code=$(_abs "$live" GET "/api/libraries/$lib")
  [ "$code" = 200 ] || { echo "rendered ABS key gets HTTP $code on the library" >&2; return 1; }
  echo "verified: $ABS_ROOT_ENV holds the new key; library read 200" >&2
}

revoke_old() { _abs_revoke_old; }
