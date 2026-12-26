{
  config,
  lib,
  pkgs,
  hostConfig,
  ...
}: let
  cfg = config.homelab.services.cullen-dashboard;

  metadataDir = "${pkgs.vinsight-local}/share/vinsight-local/spec/metadata";
  dbPath = "${cfg.stateDir}/vinsight.db";
  metricsDbPath = "${cfg.stateDir}/tank-metrics.db";
  vinsight = "${pkgs.vinsight-local}/bin/vinsight-sync";

  baseArgs = "--db ${dbPath} --metadata ${metadataDir}";

  seedScript = pkgs.writeShellScript "cullen-dashboard-seed" ''
    set -euo pipefail
    if [[ ! -s ${dbPath} ]]; then
      echo "cullen-dashboard: seeding Vinsight mirror at ${dbPath}"
      ${vinsight} ${baseArgs} init
      ${vinsight} ${baseArgs} run --full
    else
      echo "cullen-dashboard: ${dbPath} already exists, skipping seed"
    fi
  '';
in {
  options.homelab.services.cullen-dashboard = {
    enable = lib.mkEnableOption "Cullen winery dashboards + vinsight-local FastAPI server";

    dashboardsDir = lib.mkOption {
      type = lib.types.str;
      default = "/home/${hostConfig.user}/cellar-manager/dashboards";
      description = "Directory of static dashboard HTML/CSV files, mounted at /dashboards/ by the FastAPI app. Defaults to the cellar-manager checkout so symlinked sub-dashboards (e.g. fruit-weights) resolve.";
    };

    fqdn = lib.mkOption {
      type = lib.types.str;
      default = "cullen.ablz.au";
      description = "Public FQDN. Cloudflare A record is synced to homelab.localProxy.localIp.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8421;
      description = "Loopback port the FastAPI app binds to. Nginx proxies https://fqdn to 127.0.0.1:<port>.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = hostConfig.user;
      description = "User to run the FastAPI server and sync timer as. Needs read on dashboardsDir.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "users";
      description = "Primary group of user. systemd-tmpfiles skips the rule silently if the group can't be resolved, so this must be a real group on the host.";
    };

    envFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/mcp/vinsight.env";
      description = "Env file containing VINSIGHT_API_KEY. Decrypted by homelab.mcp.vinsight.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/cullen-dashboard";
      description = "Persistent location for the SQLite mirror.";
    };

    syncOnCalendar = lib.mkOption {
      type = lib.types.str;
      default = "*:0/30";
      description = "systemd OnCalendar spec for the incremental Vinsight sync timer.";
    };

    upstreamHost = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Serve the public FQDN from another host's copy of the dashboards (http://<upstreamHost>:<port>) instead of this host's app. /api/tank-thermal stays on this host's app, which keeps the tank collector and its Vinsight mirror.";
    };

    movedTo = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "https://dashboards.cullenwines.com.au";
      description = "Bare https:// origin the dashboards moved to. When set, the FQDN answers 301 to it (path and query kept), except the tank-thermal API and page, which stay here with the collector (needs upstreamHost).";
    };

    tankControllerEndpoint = lib.mkOption {
      type = lib.types.str;
      default = "opc.tcp://192.168.107.194:4840";
      description = "Read-only Fermecraft OPC UA endpoint for tank telemetry.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.movedTo == null || (cfg.upstreamHost != null && builtins.match "https://[^/]+" cfg.movedTo != null);
        message = "homelab.services.cullen-dashboard.movedTo must be a bare https:// origin and needs upstreamHost.";
      }
    ];

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0750 ${cfg.user} ${cfg.group} -"
    ];

    systemd.services.cullen-dashboard-init = {
      description = "Seed local Vinsight mirror if missing";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.user;
        EnvironmentFile = cfg.envFile;
        ExecStart = seedScript;
        TimeoutStartSec = "15min";
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        PrivateTmp = true;
        NoNewPrivileges = true;
        ReadWritePaths = [cfg.stateDir];
      };
    };

    systemd.services.cullen-dashboard-sync = {
      description = "Incremental Vinsight audit-log sync for Cullen dashboards";
      after = ["network-online.target" "cullen-dashboard-init.service"];
      wants = ["network-online.target"];
      requires = ["cullen-dashboard-init.service"];
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        EnvironmentFile = cfg.envFile;
        ExecStart = "${vinsight} ${baseArgs} run";
        TimeoutStartSec = "10min";
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        PrivateTmp = true;
        NoNewPrivileges = true;
        ReadWritePaths = [cfg.stateDir];
      };
    };

    systemd.timers.cullen-dashboard-sync = {
      description = "Run vinsight-sync every ${cfg.syncOnCalendar}";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = cfg.syncOnCalendar;
        OnBootSec = "3min";
        Persistent = true;
        Unit = "cullen-dashboard-sync.service";
      };
    };

    systemd.services.cullen-dashboard = {
      description = "Cullen winery dashboards (FastAPI + static)";
      after = ["network.target" "cullen-dashboard-init.service"];
      requires = ["cullen-dashboard-init.service"];
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "simple";
        User = cfg.user;
        EnvironmentFile = cfg.envFile;
        ExecStart = "${vinsight} ${baseArgs} serve --host 127.0.0.1 --port ${toString cfg.port} --dashboards ${cfg.dashboardsDir} --metrics-db ${metricsDbPath}";
        Restart = "on-failure";
        RestartSec = "5s";
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        PrivateTmp = true;
        NoNewPrivileges = true;
        ReadWritePaths = [cfg.stateDir];
        RestrictAddressFamilies = ["AF_INET" "AF_INET6"];
        RestrictNamespaces = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
      };
    };

    systemd.services.cullen-tank-metrics = {
      description = "Collect read-only Fermecraft tank thermal telemetry";
      after = ["network-online.target" "cullen-dashboard-init.service"];
      wants = ["network-online.target"];
      requires = ["cullen-dashboard-init.service"];
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "simple";
        User = cfg.user;
        ExecStart = "${vinsight} ${baseArgs} collect-tanks --metrics-db ${metricsDbPath} --endpoint ${cfg.tankControllerEndpoint} --interval 60";
        Restart = "always";
        RestartSec = "10s";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ReadWritePaths = [cfg.stateDir];
        RestrictAddressFamilies = ["AF_INET" "AF_INET6"];
        IPAddressDeny = "any";
        IPAddressAllow = "192.168.107.194";
        RestrictNamespaces = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
      };
    };

    homelab.localProxy.hosts = [
      ({
          host = cfg.fqdn;
          inherit (cfg) port;
        }
        // lib.optionalAttrs (cfg.upstreamHost != null) {inherit (cfg) upstreamHost;})
    ];

    # See #253 audit. Skipped — small FastAPI dashboard with no
    # actionable failure log fingerprint; outages surface via the Kuma
    # HTTP monitor (and via the sync timer's own systemd state).
    homelab.monitoring.errorPatterns = [];

    # Redirect the root path to the dashboards index. Uses an exact match so
    # it takes precedence over localProxy's prefix `/` proxy without breaking
    # /api or /dashboards/* (those continue to fall through to the proxy).
    #
    # movedTo: everything else answers 301 to the new name. The tank-thermal page
    # and its API stay on the old name because only this host's collector has
    # live telemetry; the page fetches /api/tank-thermal relative to its origin.
    services.nginx.virtualHosts.${cfg.fqdn}.locations =
      {
        "= /".return =
          if cfg.movedTo == null
          then "301 /dashboards/"
          else "301 ${cfg.movedTo}/dashboards/";
        "/api/tank-thermal" = lib.mkIf (cfg.upstreamHost != null) {
          proxyPass = "http://127.0.0.1:${toString cfg.port}";
          recommendedProxySettings = true;
        };
      }
      // lib.optionalAttrs (cfg.movedTo != null) {
        "/" = {
          proxyPass = lib.mkForce null;
          return = "301 ${cfg.movedTo}$request_uri";
          # Only redirects, so localProxy's proxy_set_header lines do nothing here,
          # and without the recommended headers beside them gixy fails the build.
          extraConfig = lib.mkForce "";
        };
        "= /dashboards/tank-thermal.html" = {
          proxyPass = "http://${cfg.upstreamHost}:${toString cfg.port}";
          recommendedProxySettings = true;
        };
      };
  };
}
