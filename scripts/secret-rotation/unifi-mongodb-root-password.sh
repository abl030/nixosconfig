# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: root_password in doc2's unifi-mongodb.yaml,
# the root user of the UniFi controller's native MongoDB. Only the
# unifi-mongodb-setup and unifi-mongodb-verify root boundaries read it.
#
# Nothing re-sets root's own password, and setup must authenticate as root
# with the rendered value before the controller may start (unifi.service
# Requires= setup). So the DB is changed first: apply_in_app runs
# changeUserPassword(root) with the old value, before the commit is pushed;
# rollback_in_app sets it back if the run stops before the push succeeds.
# Between push and deploy doc2 still renders the old value, which nothing
# reads unless mongodb.service restarts (keep that window short). On deploy,
# sops restartUnits re-runs setup with the new value, then the controller
# restarts (Requires=). Rollback after push: git revert + redeploy AND
# changeUserPassword back (authenticate with the value now in git).
# Not a human login; nothing for brain.
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_unifi_mongo.sh
. "$src/scripts/secret-rotation/_unifi_mongo.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=("$UM_FILE:root_password")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)

preflight() {
  local u
  _um_preflight root_password root-password || return 1
  u=$(_um_user root_username) || return 1
  [ "$(_um_auth "$u" "$OLD")" = true ] || { echo "current root password does not authenticate" >&2; return 1; }
}

new_value() { _um_new; }

# changeUserPassword(root) authenticated with <from>, to <to>; then <to> must work.
_um_set_root() { # <from file> <to file>
  local u
  u=$(_um_user root_username) || return 1
  _um_js "$u" "$1" "$2" 'var a = db.getSiblingDB("admin");
if (!a.auth(U, P)) { print("root auth failed"); quit(11); }
a.changeUserPassword(U, N);
print("changed");' | tail -1 | grep -qx changed || { echo "changeUserPassword failed" >&2; return 1; }
  [ "$(_um_auth "$u" "$2")" = true ] || { echo "root does not authenticate with the value just set" >&2; return 1; }
}

apply_in_app() { _um_set_root "$OLD" "$NEW" && echo "MongoDB root password changed in the DB" >&2; }

rollback_in_app() { _um_set_root "$NEW" "$OLD" && echo "MongoDB root password set back to the old value" >&2; }

verify() {
  local u
  _um_after_deploy root-password || return 1
  u=$(_um_user root_username) || return 1
  [ "$(_um_auth "$u" "$OLD")" = false ] || { echo "old root password still authenticates" >&2; return 1; }
  echo "verified: setup and verifier authenticate as root with the new value, old refused" >&2
}

after() {
  echo "UniFi MongoDB root password rotated; no human login changed."
}
