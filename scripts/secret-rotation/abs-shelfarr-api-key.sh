# shellcheck shell=bash
# shellcheck disable=SC2154 # $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Shelfarr's Audiobookshelf API key
# (abs_api_key in doc2's shelfarr-bootstrap.json; key of ABS user "shelfarr",
# first named "Shelfarr on doc2"). No host renders it: the live copy is
# Shelfarr's own setting audiobookshelf_api_key (its DB). new_value mints a
# key for the same user with the old one (that user is ABS admin-type, which
# Shelfarr needs for scans) and records the new key id in abs_key_id; verify
# sets Shelfarr's setting (rails runner, value on stdin) and has Shelfarr call
# ABS with it; revoke_old deletes the old key.
# docs/wiki/services/shelfarr.md, docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_abs.sh
. "$(dirname "${BASH_SOURCE[0]}")/_abs.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=("$ABS_SH_FILE:abs_api_key")
# Nothing renders it; Shelfarr's DB holds the live copy.
# shellcheck disable=SC2034
DEPLOY_HOSTS=()

_abs_shelfarr_set_key() {
  local res
  res=$(_abs_shelfarr_runner '
require "net/http"
require "digest"
n = STDIN.read.strip
if SettingsService.send(:env_managed?, :audiobookshelf_api_key) then puts "envmanaged"; exit end
SettingsService.set(:audiobookshelf_api_key, n)
k = SettingsService.get(:audiobookshelf_api_key).to_s
u = URI.join(SettingsService.get(:audiobookshelf_url).to_s.chomp("/") + "/", "api/me")
r = Net::HTTP.start(u.host, u.port, use_ssl: u.scheme == "https", open_timeout: 15, read_timeout: 30) { |h| h.get(u.request_uri, "Authorization" => "Bearer #{k}") }
puts(r.code == "200" ? "ok #{Digest::SHA256.hexdigest(k)}" : "http#{r.code}")
' < "$NEW")
  [ "$res" = "ok $(_abs_sha < "$NEW")" ] || { echo "Shelfarr ABS key: ${res%% *}" >&2; return 1; }
  echo "verified: Shelfarr stores the new ABS key and reaches ABS with it" >&2
}

preflight() {
  local me
  me=$(_abs_me "$OLD") || return 1
  [ "${me#* }" = admin ] || { echo "the Shelfarr ABS key's user is '${me#* }', expected admin" >&2; return 1; }
  ssh -o BatchMode=yes doc2 'sudo -n true && sudo podman container exists shelfarr' || { echo "need sudo and the shelfarr container on doc2" >&2; return 1; }
  echo "current Shelfarr ABS key works (admin-type user)" >&2
}

new_value() {
  local me
  me=$(_abs_me "$OLD") || return 1
  _abs_mint "$OLD" "${me%% *}" "Shelfarr on doc2 $(date +%Y-%m-%d)" || return 1
  # Keep the recorded key id in step (committed with the new key).
  (cd "$wt" && sops set "$ABS_SH_FILE" '["abs_key_id"]' "\"$(cat "$NEW.id")\"")
}

verify() { _abs_shelfarr_set_key; }

revoke_old() { _abs_revoke_old; }
