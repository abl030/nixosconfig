# BookOrbit library and reader over the read-only ebook and audiobook files.
# Successor to Booklore. See docs/wiki/services/bookorbit.md.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.services.bookorbit;
  image = "ghcr.io/bookorbit/bookorbit:latest";
  existing = "/mnt/data/Media/Books/Calibre LIbrary";
  audiobooks = "/mnt/data/Media/Books/Audiobooks";
  envSecret = config.sops.secrets.bookorbit-env.path;
  db = import ../lib/mk-pg-container.nix {
    inherit pkgs;
    name = "bookorbit";
    hostNum = 14;
    dataDir = "${cfg.dataDir}/database";
    passwordFile = envSecret;
    extensions = ps: [ps.pgvector];
    # pgvector is not a trusted extension, so the app role cannot create it.
    postStartSQL = ''
      CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
      CREATE EXTENSION IF NOT EXISTS "pg_trgm";
      CREATE EXTENSION IF NOT EXISTS "unaccent";
      CREATE EXTENSION IF NOT EXISTS "vector";
      ALTER EXTENSION "vector" UPDATE;
    '';
  };
in {
  options.homelab.services.bookorbit = {
    enable = lib.mkEnableOption "BookOrbit ebook library and reader";
    fqdn = lib.mkOption {
      type = lib.types.str;
      default = "bookorbit.ablz.au";
    };
    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/virtio/bookorbit";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3032;
    };
  };
  config = lib.mkIf cfg.enable {
    users.groups.bookorbit.gid = 2027;
    users.users.bookorbit = {
      isSystemUser = true;
      uid = 2027;
      group = "bookorbit";
    };
    sops.secrets.bookorbit-env = {
      sopsFile = config.homelab.secrets.sopsFile "bookorbit.env";
      format = "dotenv";
      mode = "0400";
    };
    # Operator recovery record; never mounted into the container.
    sops.secrets."bookorbit/bootstrap" = {
      sopsFile = config.homelab.secrets.sopsFile "bookorbit-bootstrap.json";
      format = "json";
      key = "";
      mode = "0400";
    };
    containers.bookorbit-db = db.containerConfig;
    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0755 root root - -"
      "d ${cfg.dataDir}/data 0750 bookorbit bookorbit - -"
      "d ${cfg.dataDir}/database 0755 root root - -"
      "d ${cfg.dataDir}/database/postgres 0755 root root - -"
    ];
    virtualisation.oci-containers.containers.bookorbit = {
      inherit image;
      ports = ["127.0.0.1:${toString cfg.port}:3000"];
      environmentFiles = [envSecret];
      environment = {
        TZ = "Australia/Perth";
        APP_URL = "https://${cfg.fqdn}";
        POSTGRES_HOST = db.dbHost;
        POSTGRES_USER = "bookorbit";
        POSTGRES_DB = "bookorbit";
        LIBRARY_BROWSE_ROOT = "/books";
      };
      # Upstream supports NFS libraries only when mounted read-only.
      volumes = ["${cfg.dataDir}/data:/data" "/mnt/bookorbit-existing:/books/existing:ro" "/mnt/bookorbit-audiobooks:/books/audiobooks:ro"];
      # Run as the app user, not remapped root: virtiofs ignores a remapped
      # root's DAC_OVERRIDE, so the root entrypoint cannot write /data. The
      # entrypoint supports this and then needs no capabilities.
      extraOptions =
        config.homelab.podman.hardenOptions
        ++ [
          "--user=2027:2027"
          "--read-only"
          "--tmpfs=/tmp"
          "--memory=2g"
          "--pids-limit=384"
        ];
    };
    systemd.services.podman-bookorbit = {
      after = ["container@bookorbit-db.service"];
      requires = ["container@bookorbit-db.service"];
      restartTriggers = [config.systemd.units."container@bookorbit-db.service".unit envSecret];
      unitConfig.RequiresMountsFor = [cfg.dataDir "\"${existing}\"" audiobooks];
      serviceConfig = {
        TemporaryFileSystem = "/mnt";
        BindPaths = [cfg.dataDir];
        BindReadOnlyPaths = ["\"${existing}\":/mnt/bookorbit-existing" "${audiobooks}:/mnt/bookorbit-audiobooks"];
      };
    };
    homelab.podman.containers = [
      {
        unit = "podman-bookorbit.service";
        inherit image;
      }
    ];
    homelab.nfsWatchdog.podman-bookorbit.path = existing;
    homelab.localProxy.hosts = [
      {
        host = cfg.fqdn;
        inherit (cfg) port;
        websocket = true;
      }
    ];
    homelab.monitoring = {
      monitors = [
        {
          name = "BookOrbit";
          url = "https://${cfg.fqdn}/api/v1/health";
        }
      ];
      deepProbes = [
        {
          name = "BookOrbit state";
          command = "${pkgs.callPackage ./probes/check-book-trial.nix {}}/bin/check-book-trial bookorbit ${cfg.dataDir} ${toString cfg.port}";
          interval = "5m";
          requiresUnit = ["podman-bookorbit.service"];
        }
      ];
      # A failed migration dies as an uncaught rejection whose stack names
      # migrate.js; a successful start never logs that path.
      errorPatterns = [
        {
          name = "BookOrbit migration failure";
          unit = "podman-bookorbit.service";
          pattern = "scripts/migrate\\.js|is not writable by|cannot create /";
          severity = "critical";
          summary = "BookOrbit failed database migration or startup";
          threshold = 0;
        }
      ];
    };
  };
}
