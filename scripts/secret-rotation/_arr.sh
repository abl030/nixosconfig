# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Shared helpers for the *arr API-key recipes (radarr-api-key, sonarr-api-key,
# prowlarr-api-key, nzbhydra-api-key). Not a recipe itself: sourced by them.
#
# servarr's Radarr/Sonarr/Prowlarr take their key from sops as
# <APP>__AUTH__APIKEY (modules/nixos/services/servarr.nix); an ExecStartPre
# copies it into config.xml. doc1 holds a copy for the arr agent. Keys travel
# only through 0600 files, stdin and curl config, never argv or output.
# docs/wiki/infrastructure/secret-rotation.md

ARR_IP=192.168.1.4 # servarr; FQDNs are pinned to it (pfSense DNS can lag)
SEERR_SETTINGS=/mnt/virtio/overseerr/settings.json # doc2

_arr_work() { printf '%s' "${OLD%/*}"; } # the driver's private 0700 dir

_arr_port() { case $1 in radarr) echo 7878 ;; sonarr) echo 8989 ;; prowlarr) echo 9696 ;; esac; }
_arr_ver() { case $1 in prowlarr) echo v1 ;; *) echo v3 ;; esac; }

# Decrypt one value of the current repo state into a 0600 work file.
_arr_sops_file() { # <sops file> <key> <out name> -> path
  local out
  out=$(_arr_work)/$3
  (umask 077 && cd "${wt:-$src}" && sops -d --extract "[\"$2\"]" "$1" > "$out") || return 1
  printf '%s' "$out"
}

# API call from doc1 through servarr's nginx, key from <key file>.
_arr() { # <key file> <app> <method> <path> [body out] [json body file] -> HTTP status
  local data=()
  [ -z "${6:-}" ] || data=(-H 'Content-Type: application/json' --data-binary "@$6")
  printf 'header = "X-Api-Key: %s"\n' "$(cat "$1")" |
    curl -s -o "${5:-/dev/null}" -w '%{http_code}' --max-time 90 --config - \
      --resolve "$2.ablz.au:443:$ARR_IP" -X "$3" "${data[@]}" "https://$2.ablz.au/api/$(_arr_ver "$2")$4"
}

# The same GET on servarr's loopback (the arr agent's slow-op path).
_arr_loopback() { # <key file> <app> <path> -> HTTP status
  printf 'url = "http://127.0.0.1:%s/api/%s%s"\nheader = "X-Api-Key: %s"\n' \
    "$(_arr_port "$2")" "$(_arr_ver "$2")" "$3" "$(cat "$1")" |
    ssh -o BatchMode=yes servarr 'curl -s -o /dev/null -w "%{http_code}" --max-time 60 -K -'
}

# Retry a command up to <n> times, 10 s apart (restarts pull in dependants).
_arr_retry() { # <n> <cmd...>
  local n=$1 i
  shift
  for i in $(seq 1 "$n"); do
    "$@" && return 0
    [ "$i" = "$n" ] || sleep 10
  done
  return 1
}

_arr_expect() { # <want> <key file> <app> <path>
  local code
  code=$(_arr "$2" "$3" GET "$4")
  [ "$code" = "$1" ] || { echo "$3 $4 gets HTTP $code, want $1" >&2; return 1; }
}

# sha256 of a dotenv var rendered on a host equals $NEW.
_arr_rendered_ok() { # <host> <file> <var>
  local cmd="sudo -n grep -m1 ^$3= $2 | cut -d= -f2- | tr -d '\n' | sha256sum"
  if [ "$1" = "$(hostname)" ]; then
    [ "$(bash -c "$cmd")" = "$(sha256sum < "$NEW")" ]
  else
    [ "$(ssh -o BatchMode=yes "$1" "$cmd")" = "$(sha256sum < "$NEW")" ]
  fi
}

# config.xml on servarr holds $NEW (the ExecStartPre copy).
_arr_configxml_ok() { # <app>
  local f
  case $1 in
    radarr) f=/var/lib/radarr/.config/Radarr/config.xml ;;
    sonarr) f=/var/lib/sonarr/.config/NzbDrone/config.xml ;;
    prowlarr) f=/var/lib/private/prowlarr/config.xml ;;
  esac
  [ "$(ssh -o BatchMode=yes servarr "sudo -n sed -n 's|.*<ApiKey>\([^<]*\)</ApiKey>.*|\1|p' $f | tr -d '\n' | sha256sum")" = \
    "$(sha256sum < "$NEW")" ]
}

# Common checks for a servarr app whose key just changed: new key 200 from
# doc1 and servarr loopback, old key 401, both sops copies rendered.
_arr_verify_app() { # <app> <servarr env var> <doc1 var>
  _arr_retry 18 _arr_expect 200 "$NEW" "$1" /system/status || return 1
  [ "$(_arr_loopback "$NEW" "$1" /system/status)" = 200 ] || { echo "$1 loopback refuses the new key" >&2; return 1; }
  _arr_rendered_ok servarr "/run/secrets/$1-env" "$2" || { echo "servarr /run/secrets/$1-env does not hold the new key" >&2; return 1; }
  _arr_rendered_ok proxmox-vm /run/secrets/arr-api-keys "$3" || { echo "doc1 arr-api-keys does not hold the new key" >&2; return 1; }
  _arr_configxml_ok "$1" || { echo "$1 config.xml does not hold the new key" >&2; return 1; }
  echo "verified: $1 new key 200 (doc1 via nginx, servarr loopback); servarr env, config.xml and doc1 copy hash-match" >&2
}

_arr_old_refused() { # <app>
  _arr_expect 401 "$OLD" "$1" /system/status || return 1
  echo "verified: $1 refuses the old key (401)" >&2
}

# Prowlarr application entry (Radarr/Sonarr): set its apiKey to $NEW. The PUT
# makes Prowlarr test the connection with the new key; then the explicit test.
_arr_prowlarr_set_app_key() { # <implementation>
  local w pk code
  w=$(_arr_work)
  pk=$(_arr_sops_file secrets/hosts/servarr/prowlarr.env PROWLARR__AUTH__APIKEY prowlarr-key) || return 1
  code=$(_arr "$pk" prowlarr GET /applications "$w/apps.json")
  [ "$code" = 200 ] || { echo "Prowlarr applications: HTTP $code" >&2; return 1; }
  (umask 077 && python3 - "$w/apps.json" "$1" "$NEW" > "$w/app.json") <<'PY' || return 1
import json, sys
apps = [a for a in json.load(open(sys.argv[1])) if a["implementation"] == sys.argv[2]]
if len(apps) != 1:
    sys.exit(f"want one Prowlarr {sys.argv[2]} application, found {len(apps)}")
a = apps[0]
for f in a["fields"]:
    if f["name"] == "apiKey":
        f["value"] = open(sys.argv[3]).read().strip()
print(json.dumps(a))
PY
  local id
  id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$w/app.json")
  code=$(_arr "$pk" prowlarr PUT "/applications/$id" "$w/app-put.json" "$w/app.json")
  [ "$code" = 202 ] || [ "$code" = 200 ] || { echo "Prowlarr PUT application $1: HTTP $code" >&2; return 1; }
  code=$(_arr "$pk" prowlarr POST /applications/test "$w/app-test.json" "$w/app.json")
  shred -u "$w/app.json" "$w/app-put.json" 2>/dev/null || true
  [ "$code" = 200 ] || { echo "Prowlarr application test for $1: HTTP $code" >&2; return 1; }
  echo "verified: Prowlarr's $1 application holds the new key and its test passes" >&2
}

# Run a full Prowlarr -> apps indexer sync and wait for it to finish.
_arr_prowlarr_sync() { # <prowlarr key file>
  local w code id st i
  w=$(_arr_work)
  printf '{"name":"ApplicationIndexerSync","forceSync":true}' > "$w/sync.json"
  code=$(_arr "$1" prowlarr POST /command "$w/cmd.json" "$w/sync.json")
  [ "$code" = 201 ] || { echo "Prowlarr ApplicationIndexerSync: HTTP $code" >&2; return 1; }
  id=$(jq -r .id "$w/cmd.json")
  for i in $(seq 1 30); do
    _arr "$1" prowlarr GET "/command/$id" "$w/cmd.json" > /dev/null
    st=$(jq -r .status "$w/cmd.json")
    case $st in completed) break ;; failed | aborted) break ;; esac
    sleep 5
  done
  # Readarr (tower) is a stale app entry, so the sync reports failure for it;
  # the real check is the indexer tests on Radarr and Sonarr.
  echo "Prowlarr ApplicationIndexerSync $st (after ${i}x5 s)" >&2
}

# Write $NEW (Prowlarr's key) into every Prowlarr-synced indexer of an app.
# Prowlarr's own sync updates an indexer only if the app's save-time test
# passes, so indexers in a 429 backoff kept the old key (2026-12-06); a
# forceSave PUT skips that test.
_arr_set_prowlarr_key_in_app() { # <app> <app key file>
  local w ids id code n=0
  w=$(_arr_work)
  code=$(_arr "$2" "$1" GET /indexer "$w/idx.json")
  [ "$code" = 200 ] || { echo "$1 indexer list: HTTP $code" >&2; return 1; }
  ids=$(jq -r '.[]|select(any(.fields[]?; .name=="baseUrl" and (.value|tostring|test("localhost:9696"))))|.id' "$w/idx.json")
  for id in $ids; do
    (umask 077 && jq --rawfile k "$NEW" ".[]|select(.id==$id)|del(.message)|.fields|=map(if .name==\"apiKey\" then .value=(\$k|rtrimstr(\"\\n\")) else . end)" \
      "$w/idx.json" > "$w/one.json") || return 1
    code=$(_arr "$2" "$1" PUT "/indexer/$id?forceSave=true" "$w/put.json" "$w/one.json")
    shred -u "$w/one.json" "$w/put.json" 2>/dev/null || true
    [ "$code" = 202 ] || [ "$code" = 200 ] || { echo "$1 PUT indexer $id: HTTP $code" >&2; return 1; }
    n=$((n + 1))
  done
  echo "$1: wrote the new Prowlarr key into $n synced indexers" >&2
}

# Test the Prowlarr-synced indexers of a servarr app (Torznab/Newznab entries
# that point at Prowlarr carry Prowlarr's key). Passes when at least one test
# succeeds and none is refused with 401; other failures (429 backoff, empty
# categories) are indexer trouble, not the key. Error text carries the key in
# the URL, so only the reason class is printed.
_arr_test_prowlarr_indexers() { # <app> <app key file>
  local w ids id code n=0 ok=0 auth=0
  w=$(_arr_work)
  code=$(_arr "$2" "$1" GET /indexer "$w/idx.json")
  [ "$code" = 200 ] || { echo "$1 indexer list: HTTP $code" >&2; return 1; }
  ids=$(jq -r '.[]|select(.enableRss or .enableAutomaticSearch)|select(any(.fields[]?; .name=="baseUrl" and (.value|tostring|test("localhost:9696"))))|.id' "$w/idx.json")
  for id in $ids; do
    # A populated .message (backoff) makes the test 400; drop it.
    jq ".[]|select(.id==$id)|del(.message)" "$w/idx.json" > "$w/one.json"
    code=$(_arr "$2" "$1" POST /indexer/test "$w/test.json" "$w/one.json")
    n=$((n + 1))
    if [ "$code" = 200 ] || [ "$code" = 204 ]; then
      ok=$((ok + 1))
    elif grep -q -E '\[401:|Unauthorized' "$w/test.json"; then
      auth=$((auth + 1))
      echo "$1 indexer $id: Prowlarr refused the key (401)" >&2
    else
      echo "$1 indexer $id: test HTTP $code, $(grep -o -E '\[[0-9]{3}:[A-Za-z]+\]|no results' "$w/test.json" | head -1)" >&2
    fi
    sleep 2
  done
  shred -u "$w/test.json" 2>/dev/null || true
  [ "$auth" = 0 ] && [ "$ok" -gt 0 ] || { echo "$1: $ok of $n Prowlarr indexers passed, $auth refused the key" >&2; return 1; }
  echo "verified: $1 Prowlarr indexers: $ok of $n tests pass, none refused the key" >&2
}

# Seerr (doc2) holds Radarr's and Sonarr's keys in settings.json. Update its
# entry through Seerr's API on doc2's loopback (Seerr's own key read there),
# then test it. The new key goes over stdin; nothing is printed.
_arr_seerr_set_key() { # <radarr|sonarr>
  local code
  # shellcheck disable=SC2016 # expanded on doc2
  code=$(ssh -o BatchMode=yes doc2 "bash -c $(printf %q '
    set -eu
    umask 077
    t=$(mktemp -d); trap "rm -rf $t" EXIT
    cat > "$t/new"
    sk=$(sudo -n jq -r .main.apiKey '"$SEERR_SETTINGS"')
    c() { curl -s -o "$t/out" -w "%{http_code}" --max-time 60 -H @<(printf "X-Api-Key: %s" "$sk") -H "Content-Type: application/json" "$@"; }
    [ "$(c http://127.0.0.1:5055/api/v1/settings/'"$1"')" = 200 ] || { echo seerr-get; exit 0; }
    n=$(jq length "$t/out"); [ "$n" = 1 ] || { echo "seerr-count-$n"; exit 0; }
    jq --rawfile k "$t/new" ".[0] | .apiKey = (\$k|rtrimstr(\"\\n\"))" "$t/out" > "$t/body"
    id=$(jq -r .id "$t/body"); jq "del(.id)" "$t/body" > "$t/put"
    pc=$(c -X PUT --data-binary @"$t/put" http://127.0.0.1:5055/api/v1/settings/'"$1"'/$id); [ "$pc" = 200 ] || { echo "seerr-put-$pc-$(jq -r .message? "$t/out" 2>/dev/null | head -c 120)"; exit 0; }
    jq "{hostname,port,apiKey,useSsl,baseUrl:(.baseUrl // \"\")}" "$t/body" > "$t/test"
    code=$(c -X POST --data-binary @"$t/test" http://127.0.0.1:5055/api/v1/settings/'"$1"'/test)
    if [ "$code" = 200 ]; then echo test-200; else echo "test-$code-$(jq -r .message? "$t/out" 2>/dev/null | head -c 160)"; fi
  ')" < "$NEW")
  [ "$code" = test-200 ] || { echo "Seerr $1 update/test: $code" >&2; return 1; }
  [ "$(ssh -o BatchMode=yes doc2 "sudo -n jq -j '.$1[0].apiKey' $SEERR_SETTINGS | sha256sum")" = "$(sha256sum < "$NEW")" ] ||
    { echo "Seerr settings.json does not hold the new $1 key" >&2; return 1; }
  echo "verified: Seerr's $1 entry holds the new key and its connection test passes" >&2
}

# The personal-assistant arr scripts read doc1's /run/secrets/arr-api-keys.
_arr_pa_script_ok() { # <radarr|sonarr>
  /home/abl030/personal-assistant/scripts/"$1"-api GET system/status > /dev/null ||
    { echo "personal-assistant scripts/$1-api failed" >&2; return 1; }
  echo "verified: personal-assistant scripts/$1-api works with doc1's copy" >&2
}

# Shelfarr (doc2) keeps Prowlarr's key as setting prowlarr_api_key. Set it
# with Shelfarr's SettingsService (rails runner, value on stdin), then call
# Prowlarr from inside the container with the stored key.
_arr_shelfarr_set_prowlarr() {
  local code b64 res
  code='
require "net/http"
require "digest"
n = STDIN.read.strip
if SettingsService.send(:env_managed?, :prowlarr_api_key) then puts "envmanaged"; exit end
SettingsService.set(:prowlarr_api_key, n)
k = SettingsService.get(:prowlarr_api_key).to_s
u = URI.join(SettingsService.get(:prowlarr_url).to_s.chomp("/") + "/", "api/v1/system/status")
r = Net::HTTP.start(u.host, u.port, use_ssl: u.scheme == "https", open_timeout: 15, read_timeout: 30) { |h| h.get(u.request_uri, "X-Api-Key" => k) }
puts(r.code == "200" ? "ok #{Digest::SHA256.hexdigest(k)}" : "http#{r.code}")
'
  b64=$(printf '%s' "$code" | base64 -w0)
  res=$(ssh -o BatchMode=yes doc2 "sudo podman exec -i shelfarr bash -c 'export SECRET_KEY_BASE=\$(cat /rails/storage/.secret_key_base); . /rails/storage/.encryption_keys; RAILS_LOG_LEVEL=warn exec bin/rails runner \"\$(echo $b64 | base64 -d)\"'" < "$NEW" 2>/dev/null | tail -1)
  [ "$res" = "ok $(sha256sum < "$NEW" | cut -d' ' -f1)" ] || { echo "Shelfarr Prowlarr key: ${res%% *}" >&2; return 1; }
  echo "verified: Shelfarr stores the new Prowlarr key and reaches Prowlarr with it" >&2
}

# ReadMeABook (doc2) stores Prowlarr's key encrypted: set it through RMAB's
# admin API (login from book-trials-bootstrap.json), then RMAB lists Prowlarr's
# indexers with it. RMAB rate-limits logins: no retry loop around this.
_arr_rmab_set_prowlarr() {
  local w r
  w=$(_arr_work)
  (umask 077 && cd "${wt:-$src}" &&
    sops -d --extract '["readmeabook"]["username"]' secrets/hosts/doc2/book-trials-bootstrap.json > "$w/rmab-u" &&
    sops -d --extract '["readmeabook"]["password"]' secrets/hosts/doc2/book-trials-bootstrap.json > "$w/rmab-p") || return 1
  r=$(python3 -I "$src/scripts/secret-rotation/_book_auth.py" rmab-prowlarr - "$w/rmab-u" "$w/rmab-p" "$NEW")
  [ "$r" = ok ] || { echo "ReadMeABook Prowlarr key: $r" >&2; return 1; }
  echo "verified: ReadMeABook stores the new Prowlarr key and lists Prowlarr's indexers with it" >&2
}

# Maintainerr (doc2, loopback 6246, no API login) holds Radarr's and Sonarr's
# keys in its SQLite settings. PUT the entry with the new key, run its
# connection test, then read the stored key back (hash only).
_arr_maintainerr_set_key() { # <radarr|sonarr>
  local res
  # shellcheck disable=SC2016 # expanded on doc2
  res=$(ssh -o BatchMode=yes doc2 "bash -c $(printf %q '
    set -u
    umask 077
    t=$(mktemp -d); trap "rm -rf $t" EXIT
    cat > "$t/k"
    m=http://127.0.0.1:6246/api/settings/'"$1"'
    c() { curl -s -o "$t/o" -w "%{http_code}" --max-time 60 -H "Content-Type: application/json" "$@"; }
    [ "$(c "$m")" = 200 ] && [ "$(jq length "$t/o")" = 1 ] || { echo get; exit 0; }
    jq --rawfile k "$t/k" ".[0] | .apiKey = (\$k|rtrimstr(\"\\n\"))" "$t/o" > "$t/b"
    id=$(jq -r .id "$t/b")
    [ "$(c -X PUT --data-binary @"$t/b" "$m/$id")" = 200 ] && [ "$(jq -r .status "$t/o")" = OK ] || { echo put; exit 0; }
    [ "$(c -X POST --data-binary @"$t/b" http://127.0.0.1:6246/api/settings/test/'"$1"')" = 201 ] && [ "$(jq -r .status "$t/o")" = OK ] || { echo test; exit 0; }
    c "$m" > /dev/null
    jq -j ".[0].apiKey" "$t/o" | sha256sum
  ')" < "$NEW")
  [ "$res" = "$(sha256sum < "$NEW")" ] || { echo "Maintainerr $1 update/test failed at: ${res%% *}" >&2; return 1; }
  echo "verified: Maintainerr's $1 entry holds the new key and its connection test passes" >&2
}
