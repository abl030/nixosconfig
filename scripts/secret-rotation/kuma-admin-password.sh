# shellcheck shell=bash
# Recipe for scripts/rotate-secret: the Uptime Kuma admin login
# (status.ablz.au, KUMA_PASSWORD). It is a real UI login (no SSO in front of
# Kuma) and the credential homelab-monitoring-sync uses on every host that
# declares monitors.
#
# apply_in_app changes the password through Kuma's socket.io API with the old
# one. Kuma drops the other sessions and the old JWTs (they embed a password
# hash), so there is no separate revoke step. Consumers read the env file once
# per sync run; sops restartUnits re-runs homelab-monitoring-sync on every host
# when the file changes, which is how locked hosts (no remote sudo) pick it up.
# verify checks that run succeeded everywhere after the rotation started.
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_kuma.sh
. "$(dirname "${BASH_SOURCE[0]}")/_kuma.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/uptime-kuma.env:KUMA_PASSWORD")
# Every recipient of secrets/uptime-kuma.env (.sops.yaml); all run the sync.
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm doc2 igpu caddy)
# No nixos-upgrade unit on these; the driver push-deploys them.
# shellcheck disable=SC2034
PUSH_HOSTS=(servarr musicbrainz discogs kopia)

_user() { _kuma_sops_file secrets/uptime-kuma.env KUMA_USERNAME user; }

preflight() {
  local u
  u=$(_user) || return 1
  _kuma_run "$_KUMA_COMMON"'
api = login(c["old"]); api.disconnect()
print("old admin login works", file=sys.stderr)
' user="$u" old="$OLD"
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
  date +%s > "$NEW.t0"
}

apply_in_app() {
  local u
  u=$(_user) || return 1
  _kuma_run "$_KUMA_COMMON"'
api = login(c["old"])
r = api.change_password(c["old"], c["new"])
api.disconnect()
api = login(c["new"]); api.disconnect()
print("password changed in Kuma; new login works", file=sys.stderr)
' user="$u" old="$OLD" new="$NEW"
}

verify() {
  local u t0 h start state result
  u=$(_user) || return 1
  t0=$(cat "$NEW.t0")
  _kuma_run "$_KUMA_COMMON"'
api = login(c["new"]); api.disconnect()
if not login_fails(c["old"]):
    sys.exit("old Kuma password still logs in")
print("verified: new admin login works, old one is refused", file=sys.stderr)
' user="$u" old="$OLD" new="$NEW" || return 1
  # Every consumer re-ran its sync with the rendered (new) file and succeeded.
  for h in "${DEPLOY_HOSTS[@]}" "${PUSH_HOSTS[@]}"; do
    read -r start state result < <(_unit_state "$h" homelab-monitoring-sync.service)
    if [ "$start" -lt "$t0" ] || [ "$state" != active ] || [ "$result" != success ]; then
      echo "$h: homelab-monitoring-sync not re-run OK since rotation (start=$start state=$state result=$result)" >&2
      return 1
    fi
    echo "verified: $h homelab-monitoring-sync logged in with the new password" >&2
  done
}

after() {
  local u
  u=$(_user) && {
    printf 'Uptime Kuma admin login rotated (status.ablz.au).\nUsername: %s\nPassword: %s\n' \
      "$(cat "$u")" "$(cat "$NEW")" |
      /home/abl030/cullen-assistant/scripts/brain-send "Uptime Kuma admin password (Bitwarden)" - >/dev/null &&
      echo "New Kuma login sent to brain for Bitwarden."
  } || echo "brain-send failed: send the new Kuma login to the owner by hand." >&2
  echo "Browser sessions on status.ablz.au were logged out by the change."
}
