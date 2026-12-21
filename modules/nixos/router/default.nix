# homelab.router — the home router (pfSense replacement).
#
# This module is mechanism only: every site-specific fact (zones, addresses,
# rules, leases, tunnels) lives in the sops-encrypted site file and is compiled
# at runtime by router-render (render.py). See README.md for the site schema,
# mark layout and service graph, and nix/checks/router/ for the VM test that
# pins the behaviour.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.router;
  run = "/run/router";

  routerRender = pkgs.writers.writePython3Bin "router-render" {
    flakeIgnore = ["E501" "E731" "W503"];
  } (builtins.readFile ./render.py);

  vpnFailover = pkgs.writers.writePython3Bin "vpn-failover" {
    flakeIgnore = ["E501" "W503"];
  } (builtins.readFile ./failover.py);

  mech = pkgs.writeText "router-mech.json" (builtins.toJSON {
    wanIf = cfg.wanInterface;
    trunkIf = cfg.trunkInterface;
    inherit (cfg) secretsDir managementZone;
    tailscaleIf = "tailscale0";
    caBundle = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  });

  # Apply cached blocklist sets after the table is (re)loaded.
  loadBlocklistCache = pkgs.writeShellScript "router-load-blocklist-cache" ''
    shopt -s nullglob
    for f in /var/lib/router/blocklists/*.nft; do
      ${pkgs.nftables}/bin/nft -f "$f" || echo "router: failed to load $f" >&2
    done
  '';

  fetchBlocklists = pkgs.writeShellScript "router-fetch-blocklists" ''
    set -u
    export PATH=${lib.makeBinPath [pkgs.curl pkgs.jq pkgs.gnugrep pkgs.coreutils pkgs.nftables pkgs.iprange]}
    dir=/var/lib/router/blocklists
    mkdir -p "$dir"
    for set in $(jq -r 'keys[]' ${run}/blocklists.json); do
      tmp=$(mktemp)
      for url in $(jq -r --arg s "$set" '.[$s][]' ${run}/blocklists.json); do
        curl -fsSL --max-time 60 "$url" || echo "router-blocklists: $set: fetch failed: $url" >&2
      done | grep -oE '^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?' | iprange --optimize > "$tmp" || true
      {
        echo "flush set inet router $set"
        if [ -s "$tmp" ]; then
          echo "add element inet router $set {"
          sed 's/$/,/' "$tmp"
          echo "}"
        fi
      } > "$dir/$set.nft.new"
      rm -f "$tmp"
      if nft -c -f "$dir/$set.nft.new"; then
        mv "$dir/$set.nft.new" "$dir/$set.nft" && nft -f "$dir/$set.nft"
      else
        echo "router-blocklists: $set: rejected update, keeping previous" >&2
        rm -f "$dir/$set.nft.new"
      fi
    done
    ${lib.optionalString (cfg.dnsBlocklists != []) ''
      out=/var/lib/router/dnsbl.conf
      {
        echo "server:"
        for url in ${lib.escapeShellArgs cfg.dnsBlocklists}; do
          curl -fsSL --max-time 120 "$url" || echo "router-blocklists: dns fetch failed: $url" >&2
        done | grep -oE '^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$' | sort -u \
          | sed 's/.*/\tlocal-zone: "&." always_nxdomain/'
      } > "$out.new"
      if [ "$(wc -l < "$out.new")" -gt 100 ]; then
        mv "$out.new" "$out" && systemctl try-reload-or-restart unbound.service
      else
        echo "router-blocklists: dns list suspiciously small, keeping previous" >&2
        rm -f "$out.new"
      fi
    ''}
  '';

  limiters = pkgs.writeShellScript "router-limiters" ''
    set -eu
    export PATH=${lib.makeBinPath [pkgs.iproute2 pkgs.jq]}
    j=${run}/limiters.json
    wan=$(jq -r .wanIf "$j")
    tc qdisc del dev "$wan" root 2>/dev/null || true
    [ "$(jq '.classes | length' "$j")" -gt 0 ] || exit 0
    tc qdisc add dev "$wan" root handle 1: htb default 99
    tc class add dev "$wan" parent 1: classid 1:99 htb rate 10gbit
    jq -r '.classes[] | "\(.classid) \(.rate) \(.mark)"' "$j" | while read -r id rate mark; do
      tc class add dev "$wan" parent 1: classid "1:$id" htb rate "$rate" ceil "$rate"
      tc qdisc add dev "$wan" parent "1:$id" fq_codel
      tc filter add dev "$wan" parent 1: protocol ip prio "$id" handle "$(printf '0x%x/0x%x' "$mark" "$mark")" fw flowid "1:$id"
    done
  '';
in {
  options.homelab.router = {
    enable = lib.mkEnableOption "the home router (site config compiled from the sops site file)";

    wanInterface = lib.mkOption {
      type = lib.types.str;
      description = "Physical WAN interface (DHCP client).";
    };

    trunkInterface = lib.mkOption {
      type = lib.types.str;
      description = "Physical LAN trunk: untagged LAN zone plus 802.1Q VLAN zones.";
    };

    managementZone = lib.mkOption {
      type = lib.types.str;
      default = "lan";
      description = "Zone always allowed SSH to the router (anti-lockout).";
    };

    siteFile = lib.mkOption {
      type = lib.types.str;
      default = config.sops.secrets."router/site".path;
      defaultText = lib.literalExpression ''config.sops.secrets."router/site".path'';
      description = "Path to router-site.json at runtime.";
    };

    secretsDir = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/router";
      description = "Directory holding the WireGuard key files named by the site file.";
    };

    useSops = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Declare the sops secrets for the site file and WireGuard keys. Off in the VM test.";
    };

    wireguardSecrets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["wg_us_private_key" "wg_nl_private_key"];
      description = "Key file names (keySecret/pskSecret in the site file) to decrypt into secretsDir.";
    };

    failover = {
      probeTargets = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["1.1.1.1" "9.9.9.9"];
        description = "Hosts pinged through each tunnel; a tunnel is up while any answers.";
      };
      interval = lib.mkOption {
        type = lib.types.int;
        default = 5;
      };
      downAfter = lib.mkOption {
        type = lib.types.int;
        default = 3;
        description = "Consecutive failed probe rounds before a tunnel is marked down.";
      };
      upAfter = lib.mkOption {
        type = lib.types.int;
        default = 6;
        description = "Consecutive good probe rounds before a down tunnel is used again.";
      };
    };

    dhcpServer = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run Kea DHCPv4. Off for a gateway whose zones are all static.";
    };

    dnsBlocklists = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Domain-list URLs (one domain per line) turned into Unbound always_nxdomain zones.";
    };

    textfileDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "node-exporter textfile directory for vpn-failover state metrics.";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.kernelPackages = lib.mkDefault pkgs.linuxPackages_latest;
    boot.kernel.sysctl = {
      # Forwarding is switched on by router-nftables once the filter is loaded.
      "net.ipv4.ip_forward" = lib.mkForce 0;
      "net.ipv4.conf.all.rp_filter" = lib.mkForce 2; # also set by the base profile
      "net.ipv4.conf.default.rp_filter" = lib.mkForce 2;
      "net.ipv6.conf.all.disable_ipv6" = 1;
      "net.ipv6.conf.default.disable_ipv6" = 1;
      "net.netfilter.nf_conntrack_max" = 262144;
    };

    sops.secrets = lib.mkIf cfg.useSops ({
        "router/site" = {
          sopsFile = config.homelab.secrets.sopsFile "router-site.json";
          format = "binary";
          mode = "0400";
          restartUnits = ["router-render.service"];
        };
      }
      // lib.listToAttrs (map (n:
          lib.nameValuePair "router/${n}" {
            sopsFile = config.homelab.secrets.sopsFile "router-wireguard.yaml";
            key = n;
            owner = "systemd-network";
            mode = "0400";
            restartUnits = ["router-render.service"];
          })
        cfg.wireguardSecrets));

    networking = {
      useNetworkd = true;
      useDHCP = false;
      firewall.enable = false; # the router table is the firewall
      nftables.enable = true;
      nameservers = ["127.0.0.1"];
    };

    systemd.network = {
      enable = true;
      # vpn-failover owns policy rules and the per-target routing tables.
      config.networkConfig = {
        ManageForeignRoutingPolicyRules = false;
        ManageForeignRoutes = false;
      };
      wait-online.anyInterface = true;
      networks."10-wan" = {
        matchConfig.Name = cfg.wanInterface;
        networkConfig = {
          DHCP = "ipv4";
          IPv6AcceptRA = false;
          LinkLocalAddressing = "no";
        };
        dhcpV4Config = {
          UseDNS = false;
          UseNTP = false;
        };
        linkConfig.RequiredForOnline = "routable";
      };
    };

    systemd.tmpfiles.rules = [
      "d /var/lib/router 0755 root root -"
      "d /var/lib/router/blocklists 0750 root root -"
      "f /var/lib/router/dnsbl.conf 0644 root root - server:"
    ];

    systemd.services = {
      router-render = {
        description = "Compile the router site file into runtime config";
        wantedBy = ["multi-user.target"];
        before = ["systemd-networkd.service" "router-nftables.service" "network-pre.target"];
        wants = ["network-pre.target"];
        after = ["local-fs.target"];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          RuntimeDirectory = "router";
          RuntimeDirectoryMode = "0755";
          RuntimeDirectoryPreserve = true;
          UMask = "0022";
        };
        path = [pkgs.coreutils pkgs.systemd];
        script = ''
          ${routerRender}/bin/router-render ${lib.escapeShellArg cfg.siteFile} ${mech} ${run}
          chmod 0644 ${run}/*.json ${run}/*.conf ${run}/*.nft ${run}/networkd/*
          mkdir -p /run/systemd/network
          rm -f /run/systemd/network/*-router-*
          for f in ${run}/networkd/*; do
            b=$(basename "$f")
            cp "$f" "/run/systemd/network/''${b%%-*}-router-''${b#*-}"
          done
          # On a re-render (deploy), push the new config into running services.
          if systemctl -q is-active systemd-networkd.service; then
            networkctl reload || true
            systemctl try-reload-or-restart router-nftables.service vpn-failover.service \
              ${lib.optionalString cfg.dhcpServer "kea-dhcp4-server.service"} unbound.service router-limiters.service || true
          fi
        '';
      };

      router-nftables = {
        description = "Load the router nftables table, then enable forwarding";
        wantedBy = ["multi-user.target"];
        requires = ["router-render.service"];
        after = ["router-render.service" "nftables.service"];
        before = ["network-pre.target"];
        wants = ["network-pre.target"];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = [
            "${pkgs.nftables}/bin/nft -f ${run}/nftables.nft"
            loadBlocklistCache
            "${pkgs.procps}/bin/sysctl -w net.ipv4.ip_forward=1"
          ];
          ExecReload = [
            "${pkgs.nftables}/bin/nft -f ${run}/nftables.nft"
            loadBlocklistCache
          ];
          # Fail closed: stop forwarding before dropping the filter.
          ExecStop = [
            "${pkgs.procps}/bin/sysctl -w net.ipv4.ip_forward=0"
            "-${pkgs.nftables}/bin/nft delete table inet router"
          ];
        };
      };

      vpn-failover = {
        description = "Policy routing and failover across WireGuard tunnels";
        wantedBy = ["multi-user.target"];
        requires = ["router-render.service"];
        after = ["router-render.service" "systemd-networkd.service"];
        path = [pkgs.iproute2 pkgs.iputils pkgs.wireguard-tools pkgs.conntrack-tools];
        serviceConfig = {
          ExecStart = lib.concatStringsSep " " ([
              "${vpnFailover}/bin/vpn-failover"
              "--routing ${run}/routing.json"
              "--state ${run}/failover-state.json"
              "--interval ${toString cfg.failover.interval}"
              "--down-after ${toString cfg.failover.downAfter}"
              "--up-after ${toString cfg.failover.upAfter}"
            ]
            ++ map (t: "--probe ${t}") cfg.failover.probeTargets
            ++ lib.optional (cfg.textfileDir != null) "--textfile ${cfg.textfileDir}/vpn_failover.prom");
          ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
          Restart = "always";
          RestartSec = 2;
        };
      };

      router-limiters = {
        description = "tc limiters on the WAN egress";
        wantedBy = ["multi-user.target"];
        requires = ["router-render.service"];
        after = ["router-render.service" "systemd-networkd.service"];
        bindsTo = ["sys-subsystem-net-devices-${cfg.wanInterface}.device"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = limiters;
          ExecReload = limiters;
        };
      };

      router-blocklists = {
        description = "Refresh router IP and DNS blocklists";
        after = ["router-nftables.service" "network-online.target"];
        wants = ["network-online.target"];
        requires = ["router-nftables.service"];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = fetchBlocklists;
        };
      };

      kea-dhcp4-server = lib.mkIf cfg.dhcpServer {
        requires = ["router-render.service"];
        after = ["router-render.service" "systemd-networkd.service"];
      };

      unbound = {
        requires = ["router-render.service"];
        after = ["router-render.service"];
      };
    };

    systemd.timers.router-blocklists = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "1d";
        RandomizedDelaySec = "1h";
      };
    };

    # Unbound is the resolver on :53 for every zone; resolved would hold the port.
    services.resolved.enable = false;

    services.kea.dhcp4 = lib.mkIf cfg.dhcpServer {
      enable = true;
      configFile = "${run}/kea-dhcp4.json";
    };

    services.unbound = {
      enable = true;
      resolveLocalQueries = true;
      settings = {
        server = {
          interface = ["0.0.0.0"];
          interface-automatic = true;
          access-control = ["0.0.0.0/0 refuse"];
          do-ip6 = false;
          # Every tailnet node holds persistent TCP/53 sessions and DoT upstreams are TCP;
          # the 10-slot defaults starve under that (see wiki pfsense-dns-resolver).
          incoming-num-tcp = lib.mkDefault 100;
          outgoing-num-tcp = lib.mkDefault 100;
        };
        include = ["${run}/unbound.conf" "/var/lib/router/dnsbl.conf"];
      };
    };

    environment.systemPackages = [
      routerRender
      vpnFailover
      pkgs.nftables
      pkgs.wireguard-tools
      pkgs.conntrack-tools
      pkgs.tcpdump
      pkgs.ethtool
    ];
  };
}
