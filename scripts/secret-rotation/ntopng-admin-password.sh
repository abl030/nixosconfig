# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: NTOPNG_PASSWORD in doc2's ntopng.env, the
# ntopng "admin" login the doc2 ntopng-exporter would scrape with. ntopng runs
# on pfSense (package pfSense-pkg-ntopng), whose config field
# installedpackages/ntopng/config/0/redis_password IS that admin password:
# ntopng_sync_package() writes md5(it) into redis as ntopng.user.admin.password
# every time the package syncs with ntopng enabled.
#
# As of 2026-12-07 ntopng is disabled on pfSense and the doc2 exporter is off
# (homelab.loki.ntopngExporter.enable = false), so nothing renders or reads
# the doc2 copy and no login can be tested. The recipe changes the pfSense
# config field (new value generated on the box and returned, so it never
# travels in a command line), and rollback_in_app restores the old one if the
# run stops before the push. Enabling ntopng later syncs the new password into
# redis before ntopng starts. If ntopng is running when this runs, verify also
# re-syncs the package and checks a login. No deploy is needed while the
# exporter is off; add doc2 + a restart if it is enabled again.
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck source=scripts/secret-rotation/_pfsense.sh
. "$src/scripts/secret-rotation/_pfsense.sh"

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/doc2/ntopng.env:NTOPNG_PASSWORD")
# shellcheck disable=SC2034
DEPLOY_HOSTS=()

# sha256 of the pfSense config's ntopng admin password, and whether ntopng runs.
_nt_state() { # -> "<sha256> <enable:on|off> <running:0|1>"
  # shellcheck disable=SC2016 # PHP, not shell
  _pf_php 'require_once("config.inc");
$p = (string)config_get_path("installedpackages/ntopng/config/0/redis_password", "");
$e = config_get_path("installedpackages/ntopng/config/0/enable") == "on" ? "on" : "off";
exec("/bin/pgrep -q ntopng", $o, $rc);
echo hash("sha256", $p), " ", $e, " ", $rc == 0 ? 1 : 0, "\n";'
}

_sha() { tr -d '\n' < "$1" | sha256sum | cut -d' ' -f1; }

preflight() {
  local h e r
  [ -r "$PF_ENV" ] || { echo "$PF_ENV unreadable (doc1 only)" >&2; return 1; }
  read -r h e r <<< "$(_nt_state)"
  [ "$h" = "$(_sha "$OLD")" ] || { echo "pfSense ntopng password differs from sops" >&2; return 1; }
  echo "pfSense ntopng: enable=$e running=$r" >&2
}

# Generate on the box, store in config, print it; the driver commits it.
new_value() {
  local raw h
  raw=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/ntnew.XXXXXX")
  # shellcheck disable=SC2016 # PHP, not shell
  _pf_php 'require_once("config.inc");
$a = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"; $p = "";
for ($i = 0; $i < 24; $i++) { $p .= $a[random_int(0, strlen($a) - 1)]; }
config_set_path("installedpackages/ntopng/config/0/redis_password", $p);
write_config("ntopng admin password rotated (secret-rotation)");
echo "NEW:", $p, "\n";' > "$raw" || { rm -f "$raw"; return 1; }
  sed -n 's/^NEW://p' "$raw" | tr -d '\n' > "$NEW"
  shred -u "$raw"
  [ "$(wc -c < "$NEW")" = 24 ] || { echo "no new password from pfSense" >&2; return 1; }
  read -r h _ <<< "$(_nt_state)"
  [ "$h" = "$(_sha "$NEW")" ] || { echo "pfSense config does not hold the new password" >&2; return 1; }
  echo "pfSense ntopng admin password changed in config" >&2
}

apply_in_app() { :; } # changed in new_value; this only arms rollback_in_app

rollback_in_app() {
  local h b64
  b64=$(base64 -w0 < "$OLD")
  _pf_php "require_once(\"config.inc\");
config_set_path(\"installedpackages/ntopng/config/0/redis_password\", base64_decode(\"$b64\"));
write_config(\"ntopng admin password rollback (secret-rotation)\");" > /dev/null || return 1
  read -r h _ <<< "$(_nt_state)"
  [ "$h" = "$(_sha "$OLD")" ] && echo "pfSense ntopng password set back" >&2
}

verify() {
  local h e r code
  read -r h e r <<< "$(_nt_state)"
  [ "$h" = "$(_sha "$NEW")" ] || { echo "pfSense config does not hold the new password" >&2; return 1; }
  if [ "$r" = 1 ]; then
    _pf_php 'require_once("/usr/local/pkg/ntopng.inc"); ntopng_sync_package();' > /dev/null || return 1
    sleep 15
    code=$(printf 'user = "admin:%s"\n' "$(cat "$NEW")" |
      curl -sk -o /dev/null -w '%{http_code}' --max-time 30 --config - "https://192.168.1.1:3000/lua/rest/v2/get/ntopng/interfaces.lua")
    [ "$code" = 200 ] || { echo "ntopng login with the new password: HTTP $code" >&2; return 1; }
    echo "verified: ntopng running, re-synced, new admin login 200" >&2
  else
    echo "verified: pfSense config holds the new password (ntopng enable=$e, not running: redis gets it on the next sync)" >&2
  fi
}

after() {
  # The ntopng web UI (https://192.168.1.1:3000) logs in as admin with it.
  {
    printf 'ntopng admin login rotated (pfSense ntopng, https://192.168.1.1:3000; ntopng is currently disabled).\nUsername: admin\nPassword: %s\n' \
      "$(cat "$NEW")" |
      /home/abl030/cullen-assistant/scripts/brain-send "ntopng admin password (Bitwarden)" - >/dev/null &&
      echo "New ntopng login sent to brain for Bitwarden."
  } || echo "brain-send failed: send the new ntopng login to the owner by hand." >&2
}
