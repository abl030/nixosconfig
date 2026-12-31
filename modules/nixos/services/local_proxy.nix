{
  lib,
  config,
  hostConfig,
  pkgs,
  ...
}: let
  cfg = config.homelab.localProxy;

  haveHosts = cfg.hosts != [];
  hostEntries = cfg.hosts;

  # Per-host effective IP: tailscaleOnly hosts get the tailnet IP, others get LAN.
  ipForEntry = entry:
    if entry.tailscaleOnly or false
    then cfg.tailscaleIp
    else cfg.localIp;

  enrichedEntries = map (entry: entry // {ip = ipForEntry entry;}) hostEntries;

  hostsJson = pkgs.writeTextFile {
    name = "local-proxy-hosts.json";
    text = builtins.toJSON enrichedEntries;
  };

  anyTailscaleOnly = lib.any (e: e.tailscaleOnly or false) hostEntries;
  anyLanHost = lib.any (e: ! (e.tailscaleOnly or false)) hostEntries;

  backendKeys = map (entry: let
    scheme =
      if entry.https or false
      then "https"
      else "http";
  in "${scheme}://${entry.upstreamHost}:${toString entry.port}") hostEntries;
  duplicateBackendKeys = lib.unique (lib.filter (
    key: lib.count (candidate: candidate == key) backendKeys > 1
  ) backendKeys);

  dnsSyncScript = pkgs.writeShellScript "homelab-dns-sync" ''
    set -euo pipefail

    api="https://api.cloudflare.com/client/v4"
    zone_name="ablz.au"
    ttl=60

    # Ownership tag stamped into each managed record's Cloudflare comment.
    # Cleanup only deletes records that are unclaimed or owned by THIS host, so
    # one host can never delete a record another host has claimed during a
    # service migration. See issue #202 and
    # docs/wiki/services/local-proxy-dns-sync.md.
    owner_tag="managed-by:${config.networking.hostName}"

    cache_dir="/var/lib/homelab/dns"
    zone_cache="$cache_dir/zone-id"
    records_cache="$cache_dir/records.json"
    hosts_json=${hostsJson}

    mkdir -p "$cache_dir"

    token_file=${lib.escapeShellArg config.sops.secrets."acme/cloudflare".path}
    if [[ ! -r "$token_file" ]]; then
      echo "homelab-dns-sync: token file not readable: $token_file" >&2
      exit 1
    fi

    raw_token=$(cat "$token_file")
    if [[ "$raw_token" == *CLOUDFLARE_DNS_API_TOKEN=* ]]; then
      token=$(printf '%s' "$raw_token" | ${pkgs.gnugrep}/bin/grep -m1 '^CLOUDFLARE_DNS_API_TOKEN=' | ${pkgs.coreutils}/bin/cut -d= -f2-)
    else
      token="$raw_token"
    fi
    token=$(printf '%s' "$token" | ${pkgs.coreutils}/bin/tr -d '\r\n')

    auth_header="Authorization: Bearer $token"
    content_header="Content-Type: application/json"

    api_calls_file="$cache_dir/api-calls-run"
    : > "$api_calls_file"

    cf_request() {
      local method=$1
      local url=$2
      local data=''${3:-}
      local resp
      printf '.' >> "$api_calls_file"
      if [[ -n "$data" ]]; then
        resp=$(${pkgs.curl}/bin/curl -fsS -X "$method" -H "$auth_header" -H "$content_header" --data "$data" "$url")
      else
        resp=$(${pkgs.curl}/bin/curl -fsS -X "$method" -H "$auth_header" -H "$content_header" "$url")
      fi
      local ok
      ok=$(printf '%s' "$resp" | ${pkgs.jq}/bin/jq -r '.success')
      if [[ "$ok" != "true" ]]; then
        echo "homelab-dns-sync: Cloudflare API error for $url" >&2
        printf '%s' "$resp" | ${pkgs.jq}/bin/jq -r '.errors[]?.message' >&2 || true
        exit 1
      fi
      printf '%s' "$resp"
    }

    if [[ -s "$zone_cache" ]]; then
      zone_id=$(cat "$zone_cache")
    else
      resp=$(cf_request GET "$api/zones?name=$zone_name")
      zone_id=$(printf '%s' "$resp" | ${pkgs.jq}/bin/jq -r '.result[0].id')
      if [[ -z "$zone_id" || "$zone_id" == "null" ]]; then
        echo "homelab-dns-sync: could not resolve zone id for $zone_name" >&2
        exit 1
      fi
      printf '%s' "$zone_id" > "$zone_cache"
    fi

    if [[ ! -f "$records_cache" ]]; then
      printf '{}' > "$records_cache"
    fi

    tmp_cache="$records_cache.tmp"
    cp "$records_cache" "$tmp_cache"

    desired_hosts=$(${pkgs.jq}/bin/jq -r '.[].host' "$hosts_json" | ${pkgs.coreutils}/bin/sort -u)

    while read -r cached_host; do
      if ! printf '%s\n' "$desired_hosts" | ${pkgs.gnugrep}/bin/grep -qx "$cached_host"; then
        # A host dropped from our desired list. Do NOT trust the cached record
        # ID — another host may have claimed this name since we last synced
        # (issue #202). Look up the LIVE record and only delete it when it is
        # unclaimed (empty comment) or still owned by us. If another host's
        # owner tag is on it, leave Cloudflare untouched and just forget our
        # stale cache entry.
        resp=$(cf_request GET "$api/zones/$zone_id/dns_records?type=A&name=$cached_host")
        live_id=$(printf '%s' "$resp" | ${pkgs.jq}/bin/jq -r '.result[0].id // ""')
        live_owner=$(printf '%s' "$resp" | ${pkgs.jq}/bin/jq -r '.result[0].comment // ""')
        if [[ -n "$live_id" ]]; then
          if [[ -n "$live_owner" && "$live_owner" != "$owner_tag" ]]; then
            echo "homelab-dns-sync: $cached_host now $live_owner — leaving Cloudflare record intact"
          else
            cf_request DELETE "$api/zones/$zone_id/dns_records/$live_id" >/dev/null
            echo "homelab-dns-sync: removed $cached_host"
          fi
        fi
        ${pkgs.jq}/bin/jq --arg host "$cached_host" 'del(.[$host])' "$tmp_cache" > "$tmp_cache.next"
        mv "$tmp_cache.next" "$tmp_cache"
      fi
    done < <(${pkgs.jq}/bin/jq -r 'keys[]' "$records_cache")

    while read -r entry; do
      host=$(printf '%s' "$entry" | ${pkgs.jq}/bin/jq -r '.host')
      entry_ip=$(printf '%s' "$entry" | ${pkgs.jq}/bin/jq -r '.ip')
      if [[ -z "$host" || "$host" == "null" ]]; then
        continue
      fi
      if [[ -z "$entry_ip" || "$entry_ip" == "null" ]]; then
        echo "homelab-dns-sync: $host has no resolved ip — skipping" >&2
        continue
      fi

      cache_ip=$(${pkgs.jq}/bin/jq -r --arg host "$host" '.[$host].ip // ""' "$records_cache")
      cache_ttl=$(${pkgs.jq}/bin/jq -r --arg host "$host" '.[$host].ttl // ""' "$records_cache")
      cache_id=$(${pkgs.jq}/bin/jq -r --arg host "$host" '.[$host].recordId // ""' "$records_cache")

      if [[ "$cache_ip" == "$entry_ip" && "$cache_ttl" == "$ttl" && -n "$cache_id" ]]; then
        # The cache is only an API-call optimisation. An out-of-band DNS change
        # (for example a rollback rehearsal) can leave it claiming the desired
        # address while Cloudflare points elsewhere. Verify resolution before
        # trusting the cache so every activation repairs that drift immediately
        # instead of waiting for the nightly validator.
        resolved_ip=$(${pkgs.dnsutils}/bin/dig +short "$host" | ${pkgs.coreutils}/bin/head -1)
        if [[ "$resolved_ip" == "$entry_ip" ]]; then
          echo "homelab-dns-sync: $host up-to-date (cache + DNS)"
          continue
        fi
        echo "homelab-dns-sync: $host resolves to ''${resolved_ip:-<none>}, expected $entry_ip — refreshing"
      fi

      record_id="$cache_id"
      if [[ -z "$record_id" ]]; then
        resp=$(cf_request GET "$api/zones/$zone_id/dns_records?type=A&name=$host")
        record_id=$(printf '%s' "$resp" | ${pkgs.jq}/bin/jq -r '.result[0].id // ""')
      fi

      # Stamp our ownership tag so the cleanup path on other hosts won't delete
      # a record we manage. A PUT/POST claims (or re-claims) the record for us.
      payload=$(printf '{"type":"A","name":"%s","content":"%s","ttl":%s,"proxied":false,"comment":"%s"}' "$host" "$entry_ip" "$ttl" "$owner_tag")

      if [[ -n "$record_id" ]]; then
        cf_request PUT "$api/zones/$zone_id/dns_records/$record_id" "$payload" >/dev/null
      else
        resp=$(cf_request POST "$api/zones/$zone_id/dns_records" "$payload")
        record_id=$(printf '%s' "$resp" | ${pkgs.jq}/bin/jq -r '.result.id')
      fi

      if [[ -z "$record_id" || "$record_id" == "null" ]]; then
        echo "homelab-dns-sync: failed to resolve record id for $host" >&2
        exit 1
      fi

      ${pkgs.jq}/bin/jq --arg host "$host" --arg ip "$entry_ip" --arg ttl "$ttl" --arg id "$record_id" \
        '. + {($host): {ip: $ip, ttl: ($ttl|tonumber), recordId: $id}}' \
        "$tmp_cache" > "$tmp_cache.next"
      mv "$tmp_cache.next" "$tmp_cache"

      echo "homelab-dns-sync: ensured $host -> $entry_ip"
    done < <(${pkgs.jq}/bin/jq -c '.[]' "$hosts_json")

    mv "$tmp_cache" "$records_cache"

    api_calls=$(${pkgs.coreutils}/bin/wc -c < "$api_calls_file" | ${pkgs.coreutils}/bin/tr -d '[:space:]')
    count_file="$cache_dir/api-call-count"
    total=0
    if [[ -s "$count_file" ]]; then
      total=$(cat "$count_file")
    fi
    total=$((total + api_calls))
    printf '%s' "$total" > "$count_file"
    echo "homelab-dns-sync: cloudflare_api_calls=$api_calls total=$total"
  '';

  dnsValidateScript = pkgs.writeShellScript "homelab-dns-validate" ''
    set -euo pipefail

    cache="/var/lib/homelab/dns/records.json"

    if [[ ! -f "$cache" ]]; then
      echo "homelab-dns-validate: no cache file, nothing to validate"
      exit 0
    fi

    invalidated=0

    for host in $(${pkgs.jq}/bin/jq -r 'keys[]' "$cache"); do
      expected=$(${pkgs.jq}/bin/jq -r --arg host "$host" '.[$host].ip // ""' "$cache")
      if [[ -z "$expected" ]]; then
        echo "homelab-dns-validate: $host has no cached ip — skipping"
        continue
      fi
      actual=$(${pkgs.dnsutils}/bin/dig +short "$host" | ${pkgs.coreutils}/bin/head -1)
      if [[ -z "$actual" ]]; then
        echo "homelab-dns-validate: $host did not resolve — skipping"
        continue
      fi
      if [[ "$actual" != "$expected" ]]; then
        echo "homelab-dns-validate: $host resolves to $actual, expected $expected — invalidating"
        ${pkgs.jq}/bin/jq --arg host "$host" 'del(.[$host])' "$cache" > "$cache.tmp" && mv "$cache.tmp" "$cache"
        invalidated=$((invalidated + 1))
      fi
    done

    echo "homelab-dns-validate: checked $(${pkgs.jq}/bin/jq 'length' "$cache") entries, invalidated $invalidated"
  '';

  vhosts = builtins.listToAttrs (map (entry: let
      websocketConfig =
        if entry.websocket or false
        then ''
          proxy_http_version 1.1;
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection $connection_upgrade;
        ''
        else "";
      maxBodySizeConfig =
        if entry.maxBodySize or null != null
        then "client_max_body_size ${entry.maxBodySize};"
        else "";
      proxyTimeoutConfig =
        if entry.proxyTimeout or null != null
        then ''
          proxy_read_timeout ${entry.proxyTimeout};
          proxy_send_timeout ${entry.proxyTimeout};
        ''
        else "";
      # HTTPS upstream (e.g. UniFi's self-signed :8443). Default is a plain
      # http upstream, so existing entries are unaffected.
      upstreamScheme =
        if entry.https or false
        then "https"
        else "http";
      upstreamTlsConfig =
        if entry.https or false
        then ''
          proxy_ssl_server_name on;
          ${lib.optionalString (entry.insecureSkipVerify or false) "proxy_ssl_verify off;"}
        ''
        else "";
      # When tailscaleOnly, bind nginx to the tailnet IP only. Anything hitting
      # the LAN IP with this Host header will fall through to whatever default
      # server happens to be on that interface (typically a 404).
      vhostListen =
        lib.optionalAttrs (entry.tailscaleOnly or false)
        {listenAddresses = [cfg.tailscaleIp];};
    in {
      name = entry.host;
      value =
        vhostListen
        // {
          useACMEHost = entry.host;
          onlySSL = true;
          locations."/" = {
            proxyPass = "${upstreamScheme}://${entry.upstreamHost}:${toString entry.port}";
            # services.nginx.recommendedProxySettings already supplies
            # X-Forwarded-Proto from $scheme; do not duplicate that header here.
            extraConfig = ''
              ${maxBodySizeConfig}
              ${proxyTimeoutConfig}
              ${websocketConfig}
              ${upstreamTlsConfig}
              proxy_set_header X-Forwarded-Port 443;
              proxy_redirect http://$host/ https://$host/;
              proxy_redirect http:// https://;
            '';
          };
        };
    })
    hostEntries);

  acmeCerts = builtins.listToAttrs (map (entry: {
      name = entry.host;
      value = {domain = entry.host;};
    })
    hostEntries);
in {
  options.homelab.localProxy = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable per-host local proxy + Cloudflare DNS sync for stacks.";
    };

    localIp = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = hostConfig.localIp or null;
      description = "Local IPv4 for host A records (e.g., 192.168.1.29).";
    };

    tailscaleIp = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = hostConfig.tailscaleIp or null;
      description = ''
        Tailnet IPv4 for this host (e.g., 100.89.160.60). Used by entries with
        tailscaleOnly = true: nginx binds to this address only, and the
        Cloudflare A record points here so the FQDN is only routable via
        Tailscale.
      '';
    };

    hosts = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          host = lib.mkOption {
            type = lib.types.str;
            description = "Hostname for local proxy (e.g., immich.ablz.au).";
          };
          port = lib.mkOption {
            type = lib.types.port;
            description = "Local service port to proxy (e.g., 2283).";
          };
          upstreamHost = lib.mkOption {
            type = lib.types.str;
            default = "127.0.0.1";
            description = ''
              Address nginx dials for this vhost's backend. Defaults to
              127.0.0.1 (the service listens on loopback). Set to the podman
              bridge gateway (10.88.0.1) for a service deliberately bound to the
              bridge instead of loopback so a tailscale-share sidecar can reach
              it — e.g. audiobookshelf. nginx reaches 10.88.0.1 over the host's
              own loopback routing, so this stays a host-local dial.
            '';
          };
          websocket = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Enable websocket proxy headers for this host.";
          };
          https = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Proxy to an HTTPS upstream instead of plain HTTP. Needed for
              backends that only speak TLS (e.g. UniFi's self-signed :8443).
            '';
          };
          insecureSkipVerify = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              When https = true, skip verification of the upstream's TLS cert.
              Required for self-signed backends (UniFi, appliance UIs, etc.).
            '';
          };
          maxBodySize = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = "100M";
            description = "Nginx client_max_body_size for this host (e.g., \"0\" for unlimited, \"50G\"). Defaults to 100M; null inherits the global nginx limit.";
          };
          proxyTimeout = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "900s";
            description = ''
              Nginx proxy_read_timeout / proxy_send_timeout for this host. Null
              uses nginx's default of 60s.

              Needed by upstreams that legitimately hold a request open for
              minutes. Whisper is the motivating case: a 17-minute recording
              takes ~4 minutes to transcribe, and the default 60s produced a
              hard 504 while the backend kept working — the client just never
              saw the result. See docs/wiki/services/whisper-vad-long-audio.md.
            '';
          };
          tailscaleOnly = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              When true, this vhost is only reachable from the tailnet:
              nginx binds to the host's Tailscale IP (not the LAN IP),
              and the Cloudflare A record points at the Tailscale IP.
              Requires homelab.localProxy.tailscaleIp to be set.
            '';
          };
        };
      });
      default = [];
      description = "List of hostnames and proxy ports for local per-host routing.";
    };
  };

  config = lib.mkIf (cfg.enable && haveHosts) {
    assertions = [
      {
        assertion = !anyLanHost || (cfg.localIp != null && cfg.localIp != "");
        message = "homelab.localProxy.localIp must be set when there is at least one LAN-routable host.";
      }
      {
        assertion = !anyTailscaleOnly || (cfg.tailscaleIp != null && cfg.tailscaleIp != "");
        message = "homelab.localProxy.tailscaleIp must be set when any host has tailscaleOnly = true.";
      }
      {
        # localProxy preserves the public Host header. Sharing one backend
        # socket between nginx vhosts therefore falls through to whichever
        # backend server block is first instead of selecting by public FQDN.
        assertion = duplicateBackendKeys == [];
        message = "homelab.localProxy backend sockets must be unique; duplicates: ${lib.concatStringsSep ", " duplicateBackendKeys}";
      }
    ];

    homelab.nginx.enable = true;

    security.acme.certs = acmeCerts;

    services.nginx.virtualHosts = vhosts;

    systemd = {
      tmpfiles.rules = lib.mkOrder 2000 [
        "d /var/lib/homelab/dns 0750 root root -"
      ];

      services.homelab-dns-sync = {
        description = "Sync local proxy DNS records in Cloudflare";
        wants = ["network-online.target"];
        after = ["network-online.target"];
        serviceConfig = {
          Type = "oneshot";
          NoNewPrivileges = true; # curl-only DNS sync; no setuid exec (#232)
          ExecStart = dnsSyncScript;
          StateDirectory = "homelab/dns";
          StateDirectoryMode = "0750";
          ReadWritePaths = ["/var/lib/homelab/dns"];
        };
      };

      services.homelab-dns-validate = {
        description = "Validate DNS cache against actual resolution";
        wants = ["network-online.target"];
        after = ["network-online.target"];
        serviceConfig = {
          Type = "oneshot";
          NoNewPrivileges = true; # curl-only DNS validate; no setuid exec (#232)
          ExecStart = dnsValidateScript;
          ExecStartPost = "${pkgs.systemd}/bin/systemctl start homelab-dns-sync.service";
          ReadWritePaths = ["/var/lib/homelab/dns"];
        };
      };

      timers.homelab-dns-validate = {
        description = "Nightly DNS cache validation";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "*-*-* 02:00:00";
          Persistent = true;
        };
      };
    };

    system.activationScripts.homelabDnsSync.text = ''
      if ${pkgs.coreutils}/bin/test -x ${dnsSyncScript}; then
        ${pkgs.systemd}/bin/systemctl daemon-reload || true
        if ${pkgs.systemd}/bin/systemctl list-unit-files | ${pkgs.gnugrep}/bin/grep -q '^homelab-dns-sync.service'; then
          ${pkgs.systemd}/bin/systemctl start homelab-dns-sync.service || true
        fi
      fi
    '';
  };
}
