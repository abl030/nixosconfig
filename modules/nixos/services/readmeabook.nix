# ABS-aware request trial with separate downloads. See book-platform-exploration.md.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.services.readmeabook;
  image = "ghcr.io/kikootwo/readmeabook:latest";
  library = "/mnt/data/Media/Books/Audiobooks/ReadMeABook";
  torrents = "/mnt/downloads/torrent/readmeabook";
  usenet = "/mnt/downloads/usenet/completed/readmeabook";
  dbSecret = config.sops.secrets.readmeabook-env.path;
  db = import ../lib/mk-pg-container.nix {
    inherit pkgs;
    name = "readmeabook";
    hostNum = 13;
    dataDir = "${cfg.dataDir}/database";
    passwordFile = dbSecret;
  };
in {
  options.homelab.services.readmeabook = {
    enable = lib.mkEnableOption "ReadMeABook ABS request trial";
    fqdn = lib.mkOption {
      type = lib.types.str;
      default = "readmeabook.ablz.au";
    };
    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/virtio/readmeabook";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3031;
    };
  };
  config = lib.mkIf cfg.enable {
    users.groups.readmeabook.gid = 2024;
    # Userns remap (#140): supervisord and app-start.sh stay root for the
    # container's life, so map container root -> host 500000+. PUID and both
    # groups pass through 1:1: shared media is written via `users` (gid 100)
    # and the entrypoint chowns /app/config to PUID, which needs every UID/GID
    # it touches mapped. No `:U` anywhere: the media mounts are shared trees.
    homelab.podman.userns.readmeabook = {
      base = 500000;
      uids = [config.users.users.readmeabook.uid];
      gids = [config.users.groups.users.gid config.users.groups.readmeabook.gid];
    };
    users.users.readmeabook = {
      isSystemUser = true;
      uid = 2024;
      group = "readmeabook";
      extraGroups = ["users"];
    };
    sops.secrets.readmeabook-env = {
      sopsFile = config.homelab.secrets.sopsFile "readmeabook.env";
      format = "dotenv";
      mode = "0400";
    };
    # Operator recovery record for the ReadMeABook and Chaptarr logins, read by
    # scripts/secret-rotation; never mounted into a container.
    sops.secrets."book-trials/bootstrap" = {
      sopsFile = config.homelab.secrets.sopsFile "book-trials-bootstrap.json";
      format = "json";
      key = "";
      mode = "0400";
    };
    containers.readmeabook-db = db.containerConfig;
    systemd.tmpfiles.rules =
      (map (p: "d ${cfg.dataDir}/${p} 0750 readmeabook readmeabook - -") ["config" "cache" "redis" "downloads"])
      ++ ["d ${cfg.dataDir} 0755 root root - -" "d ${cfg.dataDir}/database 0755 root root - -" "d ${cfg.dataDir}/database/postgres 0755 root root - -"]
      # Match the NAS all_squash identity without changing application UID.
      ++ ["d ${library} 2775 99 users - -"];
    homelab.mounts.downloads = {
      "torrent/readmeabook" = "rw";
      "usenet/completed/readmeabook" = "rw";
    };
    virtualisation.oci-containers.containers.readmeabook = {
      inherit image;
      # Local probes and the service-specific Tailscale proxy only.
      ports = ["127.0.0.1:${toString cfg.port}:3030" "10.88.0.1:${toString cfg.port}:3030"];
      environmentFiles = [dbSecret];
      environment = {
        PUID = "2024";
        PGID = "100";
        TZ = "Australia/Perth";
        PUBLIC_URL = "https://${cfg.fqdn}";
      };
      volumes = [
        "${cfg.dataDir}/config:/app/config"
        "${cfg.dataDir}/cache:/app/cache"
        "${cfg.dataDir}/redis:/var/lib/redis"
        "${cfg.dataDir}/downloads:/downloads"
        "${library}:/media"
        # The tagger writes temporary siblings then copies to /media, preserving
        # seeding originals. Only this application's categories are writable.
        "${torrents}:/downloads/readmeabook"
        "${usenet}:/downloads/completed/readmeabook"
      ];
      # Unified image remaps users, starts Redis, then drops the app to PUID.
      # PostgreSQL is external and isolated in its own nspawn container.
      extraOptions = config.homelab.podman.hardenOptions ++ ["--cap-add=CHOWN" "--cap-add=SETUID" "--cap-add=SETGID" "--cap-add=DAC_OVERRIDE" "--cap-add=FOWNER" "--cap-add=KILL" "--memory=2g" "--pids-limit=384"];
    };
    systemd.services.podman-readmeabook = {
      after = ["container@readmeabook-db.service"];
      requires = ["container@readmeabook-db.service"];
      restartTriggers = [config.systemd.units."container@readmeabook-db.service".unit dbSecret];
      unitConfig.RequiresMountsFor = [cfg.dataDir library torrents usenet];
      serviceConfig = {
        TemporaryFileSystem = "/mnt";
        BindPaths = [cfg.dataDir library torrents usenet];
      };
    };
    homelab.podman.containers = [
      {
        unit = "podman-readmeabook.service";
        inherit image;
      }
    ];
    homelab.tailscaleShare.readmeabook = {
      enable = true;
      inherit (cfg) fqdn;
      upstream = "http://host.docker.internal:${toString cfg.port}";
      dataDir = "/mnt/virtio/tailscale-share/readmeabook";
      hostname = "readmeabook";
      authKeySecret = null;
      tags = ["tag:share"];
      publishIpv6 = true;
      firewallPorts = [cfg.port];
      monitorName = "ReadMeABook (Tailnet)";
      monitorPath = "/api/health";
    };
    # Retire the old LAN DNS owner before the sidecar publishes this hostname.
    systemd.services.tailscale-share-dns-sync-readmeabook.after = ["homelab-dns-sync.service"];
    homelab.nfsWatchdog.podman-readmeabook.path = library;
    homelab.monitoring = {
      deepProbes = [
        {
          name = "ReadMeABook trial state";
          command = "${pkgs.callPackage ./probes/check-book-trial.nix {}}/bin/check-book-trial readmeabook ${cfg.dataDir} ${toString cfg.port}";
          interval = "5m";
          requiresUnit = ["podman-readmeabook.service"];
        }
      ];
      errorPatterns = [
        {
          name = "ReadMeABook database failure";
          unit = "podman-readmeabook.service";
          pattern = "PrismaClientInitializationError|Migrations may have failed|Server process .* exited unexpectedly";
          severity = "critical";
          summary = "ReadMeABook trial failed database or application startup";
          threshold = 0;
        }
      ];
    };
  };
}
