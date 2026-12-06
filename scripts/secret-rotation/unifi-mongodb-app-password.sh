# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: app_password in doc2's unifi-mongodb.yaml,
# the UniFi controller's MongoDB login (dbOwner on ace*, clusterMonitor).
# Nothing to change by hand: on deploy, sops restartUnits re-runs
# unifi-mongodb-setup, which (as root) sets the app user's DB password to the
# rendered value and rewrites the db.mongo.uri/statdb.mongo.uri lines of
# UniFi's system.properties; unifi.service Requires= setup, so the controller
# restarts with the new URI (about a minute of controller UI downtime; the
# network data plane does not depend on it). The deep probe reads the same
# rendered file. Rollback: git revert + redeploy doc2 (setup re-sets the old
# value the same way). Not a human login; nothing for brain.
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_unifi_mongo.sh
. "$src/scripts/secret-rotation/_unifi_mongo.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=("$UM_FILE:app_password")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)

# Both URIs in UniFi's system.properties carry the password in <file>. doc2
# prints only a sha256 per URI (Java's Properties.store may escape ':').
_um_props_hold() {
  local props h
  props=$(ssh -o BatchMode=yes doc2 'sudo python3 -I -' <<'PY'
import hashlib, re
for line in open("/mnt/virtio/unifi/data/system.properties"):
    m = re.match(r"(db|statdb)\.mongo\.uri=(.*)", line.rstrip("\n"))
    if m:
        p = re.match(r"mongodb://[^:]+:([^@]+)@", m.group(2).replace("\\", ""))
        print(hashlib.sha256(p.group(1).encode()).hexdigest() if p else "unparsed")
PY
)
  h=$(_um_sha < "$1")
  [ "$props" = "$(printf '%s\n%s' "$h" "$h")" ]
}

preflight() {
  _um_preflight app_password app-password || return 1
  _um_props_hold "$OLD" || { echo "system.properties does not carry the current app password" >&2; return 1; }
}

new_value() { _um_new; }

verify() {
  local u
  _um_after_deploy app-password || return 1
  u=$(_um_user app_username) || return 1
  [ "$(_um_auth "$u" "$NEW")" = true ] || { echo "new app password does not authenticate" >&2; return 1; }
  [ "$(_um_auth "$u" "$OLD")" = false ] || { echo "old app password still authenticates" >&2; return 1; }
  _um_props_hold "$NEW" || { echo "system.properties URIs do not both carry the new password" >&2; return 1; }
  echo "verified: new app login works, old refused, both system.properties URIs updated" >&2
}

after() {
  echo "UniFi MongoDB app password rotated; no human login changed."
}
