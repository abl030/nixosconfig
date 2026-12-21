# Native Kopia backup server module
# Replaces the podman-compose stack with systemd services
#
# See docs/wiki/services/kopia.md for the full backup architecture:
# Object Lock policy, Wasabi IAM scoping, secret handling, snapshot
# policies, and the key rotation playbook.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.services.kopia;
  sendNegativeAlert = import ../lib/negative-alert.nix {inherit config lib pkgs;};
  kopiaCurlAuth = builtins.readFile ./probes/kopia-curl-auth.sh;

  # Reconciliation script — makes `inst.sources` the source of truth
  # for what's registered in the running kopia daemon. Runs once on every
  # rebuild via `kopia-<name>-source-sync.service`. Idempotent.
  #
  # See #255 for the motivating incident (12 weeks of silent backup loss
  # because the 2026-02-26 migration's `sources = ["/mnt/data"]` was
  # never registered with the new daemon, and the orphaned per-subdir
  # sources lost their schedules).
  #
  # Logic:
  #   1. Wait up to 90s for the daemon to be reachable.
  #   2. Query /api/v1/sources for the current source list.
  #   3. For every path in inst.sources:
  #        - If the source key isn't registered, POST /api/v1/sources/upload
  #          (auto-creates + triggers initial snapshot).
  #        - Always PUT /api/v1/policy with the configured timeOfDay.
  #   4. For every registered source NOT in inst.sources, log a WARNING
  #      to stderr. Do not auto-remove — that's destructive.
  mkSourceSyncScript = {
    name,
    inst,
  }:
    pkgs.writeShellScript "kopia-${name}-source-sync" ''
      set -uo pipefail
      ${kopiaCurlAuth}

      base="http://127.0.0.1:${toString inst.port}"
      hour="${toString inst.snapshotScheduleHour}"
      min="${toString inst.snapshotScheduleMinute}"

      kopia_auth_user="''${KOPIA_SERVER_USER:?}"
      kopia_auth_pass="''${KOPIA_SERVER_PASSWORD:?}"
      kopia_curl_bin=${pkgs.curl}/bin/curl

      override_host="${
        if inst.overrideHostname != null
        then inst.overrideHostname
        else "doc2"
      }"
      override_user="${
        if inst.overrideUsername != null
        then inst.overrideUsername
        else "kopia"
      }"

      # Wait for daemon ready (HTTP 200 from /api/v1/repo/status).
      max_wait=90
      waited=0
      while ! kopia_curl -fsS --max-time 3 \
        "$base/api/v1/repo/status" >/dev/null 2>&1; do
        if [ "$waited" -ge "$max_wait" ]; then
          echo "kopia-${name}-source-sync: daemon not reachable after ''${max_wait}s — aborting" >&2
          exit 1
        fi
        sleep 3
        waited=$((waited + 3))
      done

      declared_paths=(${
        lib.concatMapStringsSep " "
        (s: lib.escapeShellArg s)
        inst.sources
      })

      # Current registered paths (for orphan detection).
      current_json=$(kopia_curl -fsS --max-time 30 "$base/api/v1/sources")
      current_paths=$(printf '%s' "$current_json" | ${pkgs.jq}/bin/jq -r '.sources[].source.path')

      # NOTE: use `printf '%s'`, NOT `<<<` — bash here-strings add a
      # trailing newline, which jq's @uri then URL-encodes as %0A.
      # kopia accepts the encoded form and CREATES A SOURCE with a
      # literal \n in the path. (Bit me on first deploy.)
      url_encode() {
        printf '%s' "$1" | ${pkgs.jq}/bin/jq -sRr @uri
      }

      # Per-source ignore rules (kopia policy files.ignore), keyed by source
      # path. Generated from inst.sourceExcludes so exclusions stay declarative
      # in nix, not as a .kopiaignore file inside the backed-up tree.
      declare -A ignore_json=(
        ${
        lib.concatStringsSep "\n        "
        (lib.mapAttrsToList
          (p: rules: "[${lib.escapeShellArg p}]=${lib.escapeShellArg (builtins.toJSON rules)}")
          inst.sourceExcludes)
      }
      )

      # PUT policy with the configured schedule plus any per-source ignore
      # rules (idempotent; works for both new and existing sources).
      set_policy() {
        local path="$1"
        local encp body
        encp=$(url_encode "$path")
        body="{\"scheduling\":{\"timeOfDay\":[{\"hour\":$hour,\"min\":$min}],\"runMissed\":true}"
        if [ -n "''${ignore_json[$path]:-}" ]; then
          body="$body,\"files\":{\"ignore\":''${ignore_json[$path]}}"
        fi
        body="$body}"
        kopia_curl -fsS --max-time 30 \
          -X PUT \
          -H 'content-type: application/json' \
          --data "$body" \
          "$base/api/v1/policy?host=$override_host&userName=$override_user&path=$encp" \
          >/dev/null
      }

      # Trigger upload (creates source + snapshot on first call;
      # idempotent thereafter — kopia just notes the source is busy or
      # queues another snapshot).
      trigger_upload() {
        local path="$1"
        local encp
        encp=$(url_encode "$path")
        kopia_curl -fsS --max-time 30 \
          -X POST \
          "$base/api/v1/sources/upload?host=$override_host&userName=$override_user&path=$encp" \
          >/dev/null
      }

      missing=0
      for path in "''${declared_paths[@]}"; do
        if printf '%s\n' "$current_paths" | ${pkgs.gnugrep}/bin/grep -Fxq "$path"; then
          echo "kopia-${name}-source-sync: source ALREADY registered: $path — refreshing policy"
          set_policy "$path" || echo "  (policy update failed for $path)" >&2
        else
          echo "kopia-${name}-source-sync: source MISSING: $path — creating + triggering initial snapshot"
          set_policy "$path" || echo "  (policy create failed for $path)" >&2
          trigger_upload "$path" || echo "  (upload trigger failed for $path)" >&2
          missing=$((missing + 1))
        fi
      done

      # Orphan detection — sources in the daemon but not in nix.
      orphans=0
      for path in $current_paths; do
        if ! printf '%s\n' "''${declared_paths[@]}" | ${pkgs.gnugrep}/bin/grep -Fxq "$path"; then
          echo "kopia-${name}-source-sync: WARNING orphan source in daemon (not in nix): $path" >&2
          orphans=$((orphans + 1))
        fi
      done

      echo "kopia-${name}-source-sync: reconcile complete — declared=''${#declared_paths[@]} missing=$missing orphans=$orphans"
    '';

  # Generate a verify script for a kopia instance
  mkVerifyScript = {
    name,
    inst,
  }:
    pkgs.writeShellScript "kopia-verify-${name}" ''
      set -euo pipefail

      echo "=== Kopia verify starting for ${name} ==="
      echo "timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)"

      start_epoch=$(date +%s)
      exit_code=0
      output_file="$RUNTIME_DIRECTORY/output.log"
      ${pkgs.kopia}/bin/kopia snapshot verify \
        --config-file=${inst.configDir}/repository.config \
        --verify-files-percent=${toString inst.verifyPercent} \
        --parallel=2 2>&1 | ${pkgs.coreutils}/bin/tee "$output_file" \
        || exit_code=$?
      end_epoch=$(date +%s)

      elapsed=$((end_epoch - start_epoch))
      elapsed_min=$((elapsed / 60))

      # Extract the "Finished processing" summary line from kopia output
      finished_line=$(${pkgs.gnugrep}/bin/grep -i '^Finished processing' "$output_file" | tail -1 || true)

      # Parse "Read N files (X.Y MB/GB/TB)" from the finished line
      read_amount=""
      read_unit=""
      if [ -n "$finished_line" ]; then
        read_amount=$(echo "$finished_line" | ${pkgs.gnused}/bin/sed -n 's/.*Read [0-9]* files (\([0-9.]*\) \([A-Z]*\)).*/\1/p')
        read_unit=$(echo "$finished_line" | ${pkgs.gnused}/bin/sed -n 's/.*Read [0-9]* files ([0-9.]* \([A-Z]*\)).*/\1/p')
      fi

      # Calculate bandwidth if we have bytes and elapsed time
      bandwidth_msg=""
      if [ -n "$read_amount" ] && [ "$elapsed" -gt 0 ]; then
        case "$read_unit" in
          B)  multiplier="0.000001";;
          KB) multiplier="0.001";;
          MB) multiplier="1";;
          GB) multiplier="1024";;
          TB) multiplier="1048576";;
          *)  multiplier="1";;
        esac
        read_mb=$(${pkgs.bc}/bin/bc <<< "scale=1; $read_amount * $multiplier")
        mb_per_sec=$(${pkgs.bc}/bin/bc <<< "scale=1; $read_mb / $elapsed")
        mbps=$(${pkgs.bc}/bin/bc <<< "scale=0; $mb_per_sec * 8")
        bandwidth_msg="bandwidth=''${read_amount}''${read_unit} in ''${elapsed}s = ''${mb_per_sec} MB/s (~''${mbps} Mbps)"
      fi

      echo "=== Kopia verify finished for ${name} ==="
      echo "timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ) exit_code=$exit_code elapsed_seconds=$elapsed elapsed_minutes=$elapsed_min"
      if [ -n "$finished_line" ]; then
        echo "summary=$finished_line"
      fi
      if [ -n "$bandwidth_msg" ]; then
        echo "$bandwidth_msg"
      fi

      # systemd's separate OnFailure handler also covers timeouts/signals that
      # kill this wrapper before it can report. Keep progress visible meanwhile.
      exit "$exit_code"
    '';

  # Check if any instance references /mnt/mum
  needsMumMount = lib.any (inst:
    lib.any (s: lib.hasPrefix "/mnt/mum" s) (inst.sources ++ inst.repositoryMounts))
  (lib.attrValues cfg.instances);

  # Every path an instance touches, for RequiresMountsFor.
  #
  # This used to be a hardcoded prefix table mapping /mnt/data -> mnt-data.mount,
  # /mnt/mum -> mnt-mum.automount, /mnt/virtio -> mnt-virtio.mount and so on.
  # That encoded ONE host's mount topology (doc2's), and broke the moment kopia
  # moved to its own LXC on 2026-09-11: there /mnt/mum is a plain bind (so
  # mnt-mum.automount does not exist) and /mnt/virtio is not a mount at all —
  # only its children are, bind-mounted individually for least privilege. The
  # units stayed `inactive` forever with no log line, because a Requires= on a
  # non-existent unit is not a startup failure.
  #
  # RequiresMountsFor asks systemd to resolve the actual mount unit backing each
  # path, whatever it happens to be, so the module no longer needs to know how
  # any particular host arranges its storage.
  mountPathsFor = inst: inst.sources ++ inst.repositoryMounts;

  instanceModule = lib.types.submodule {
    options = {
      port = lib.mkOption {
        type = lib.types.port;
        description = "Listen port for kopia server.";
      };

      configDir = lib.mkOption {
        type = lib.types.str;
        description = "Directory containing repository.config for this instance.";
      };

      # Source vs repository: kopia "sources" are paths kopia walks and snapshots
      # (read-only — kopia never modifies the data it's backing up).
      # kopia "repositories" are destinations where kopia writes blob/index files
      # (read-write — kopia owns these). For filesystem-type repos the repo lives
      # on a mounted path that must be brought up before kopia starts and watched
      # for staleness. The two roles look identical to the host config (both are
      # just paths) but failure modes diverge — a stale source means a snapshot
      # might miss data; a stale repo means a snapshot can't land at all. Don't
      # mix them up.
      sources = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = ''
          Read-only source paths kopia walks and snapshots. Mounts referenced
          here are added as systemd dependencies so kopia waits for them at
          startup. Use `repositoryMounts` for the destination side.
        '';
      };

      sourceExcludes = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = {};
        example = {"/mnt/data/Life" = ["/Photos/library" "/Tech/Backups/UnraidUSB"];};
        description = ''
          Per-source kopia ignore rules, keyed by source path (which must also
          appear in `sources`). Each rule is a gitignore-style pattern resolved
          against that source's root — a leading `/` anchors to the source dir.
          The reconciler writes these into the source's kopia policy
          (`files.ignore`) on every rebuild, keeping exclusions declarative here
          rather than as a `.kopiaignore` file in the backed-up tree. Sources not
          listed here get no ignore rules.
        '';
      };

      repositoryMounts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = ''
          Mounted filesystem paths hosting kopia repositories that this instance
          writes to (i.e. the destination side — where kopia stores its
          `kopia.repository`, indexes, and blob packs). Kopia needs read-write
          access; mount staleness here is more catastrophic than a stale source
          because snapshots can't land. Triggers the same systemd dependency
          wiring as `sources`. Currently used for `/mnt/mum` (mum's Synology
          over Tailscale).
        '';
      };

      proxyHost = lib.mkOption {
        type = lib.types.str;
        description = "Domain name for nginx reverse proxy (e.g. kopiaphotos.ablz.au).";
      };

      verifyPercent = lib.mkOption {
        type = lib.types.int;
        default = 5;
        description = "Percentage of files to verify in each scheduled snapshot verify.";
      };

      verifySchedule = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 05:30:00";
        description = "systemd calendar for sampled verification; stagger it from snapshots and full maintenance.";
      };

      verifyTimeout = lib.mkOption {
        type = lib.types.str;
        default = "12h";
        description = "Finite timeout for sampled verification; keep it below the timer cadence and clear of full maintenance.";
      };

      overrideHostname = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Override hostname kopia uses for source matching (for container migration).";
      };

      overrideUsername = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Override username kopia uses for source matching (for container migration).";
      };

      runAsRoot = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Run this instance as root (needed when NFS repo has restrictive perms).";
      };

      extraArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "Additional arguments for kopia server start.";
      };

      snapshotScheduleHour = lib.mkOption {
        type = lib.types.int;
        default = 6;
        description = ''
          Hour-of-day (0-23, local time) the source-reconciler sets as
          the kopia snapshot schedule for every source declared in
          `sources`. Used by `kopia-<name>-source-sync.service` on
          every rebuild. See #255 for the migration that motivated
          declarative source registration.
        '';
      };

      snapshotScheduleMinute = lib.mkOption {
        type = lib.types.int;
        default = 0;
        description = "Minute-of-hour for the snapshot schedule.";
      };
    };
  };

  kopiaMonitoringSecret = "kopia-monitoring/env";
in {
  options.homelab.services.kopia = {
    enable = lib.mkEnableOption "Kopia backup server (native NixOS module)";

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/kopia";
      description = "Base directory for kopia state.";
    };

    instances = lib.mkOption {
      type = lib.types.attrsOf instanceModule;
      default = {};
      description = "Kopia server instances to run.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Static user — needs NFS access via users group
    users.users.kopia = {
      isSystemUser = true;
      group = "kopia";
      home = cfg.dataDir;
      extraGroups = ["users"];
    };
    users.groups.kopia = {};

    # Sops secrets: kopia env (KOPIA_PASSWORD, KOPIA_SERVER_USER, KOPIA_SERVER_PASSWORD)
    sops.secrets."kopia/env" = {
      sopsFile = config.homelab.secrets.sopsFile "kopia.env";
      format = "dotenv";
      owner = "kopia";
      mode = "0400";
      # The servers read their Basic-auth login only at start; restart them
      # when the file changes (scripts/secret-rotation/kopia-server-password.sh).
      restartUnits = lib.mapAttrsToList (name: _: "kopia-${name}.service") cfg.instances;
    };

    # Monitoring secret for Uptime Kuma json-query auth
    sops.secrets.${kopiaMonitoringSecret} = {
      sopsFile = config.homelab.secrets.sopsFile "kopia.env";
      format = "dotenv";
      owner = "root";
      group = "root";
      mode = "0400";
    };
    # /mnt/mum is the kopia *repository* destination (Mum's Synology over
    # Tailscale), NOT a source path. The actual fileSystems definition lives
    # in modules/nixos/services/mounts/mum-nfs.nix — kopia just opts in here
    # whenever an instance references /mnt/mum.

    # Per-instance systemd services + verify services
    systemd.services =
      (lib.mapAttrs' (name: inst:
        lib.nameValuePair "kopia-${name}" {
          description = "Kopia backup server (${name})";
          after = ["network-online.target"];
          unitConfig.RequiresMountsFor = mountPathsFor inst;
          wants = ["network-online.target"];
          wantedBy = ["multi-user.target"];

          # CSRF protection trade-off: --disable-csrf-token-checks is on because
          # kopia's CSRF middleware is all-or-nothing for the standard /api/v1
          # endpoints. With it enabled, programmatic monitoring (uptime-kuma's
          # json-query on /api/v1/sources) breaks — kopia rejects with
          # "Invalid or missing CSRF token" even with valid basic auth.
          # Threat model with the flag on but loopback bind + Object Lock:
          # - "any local process" attack → loopback bind reduces this to
          #   root-on-doc2 only, which is game-over regardless
          # - "XSS-on-UI fires CSRF" → still real, but Object Lock Compliance
          #   on the Wasabi side physically blocks the catastrophic outcomes
          #   (delete snapshots, shorten retention, wipe repo). The damage a
          #   CSRF attack can actually do is reduced to "trigger a wrong
          #   snapshot" or "change UI preferences" — annoying, not data-loss.
          # See docs/wiki/services/kopia.md "Network exposure" for full reasoning.
          script = ''
            { set +x; } 2>/dev/null
            export KOPIA_SERVER_USERNAME="$KOPIA_SERVER_USER"
            unset KOPIA_SERVER_USER
            exec ${pkgs.kopia}/bin/kopia server start \
              --config-file=${inst.configDir}/repository.config \
              --address=127.0.0.1:${toString inst.port} \
              --insecure \
              --no-persist-credentials \
              --disable-csrf-token-checks \
              ${lib.optionalString (inst.overrideHostname != null) "--override-hostname=${inst.overrideHostname}"} \
              ${lib.optionalString (inst.overrideUsername != null) "--override-username=${inst.overrideUsername}"} \
              ${lib.concatStringsSep " " inst.extraArgs}
          '';
          environment.HOME = cfg.dataDir;
          serviceConfig = {
            Type = "simple";
            User =
              if inst.runAsRoot
              then "root"
              else "kopia";
            Group =
              if inst.runAsRoot
              then "root"
              else "kopia";
            EnvironmentFile = [config.sops.secrets."kopia/env".path];
            Restart = "on-failure";
            RestartSec = 10;
            ProtectHome = lib.mkIf (!inst.runAsRoot) true;
            NoNewPrivileges = true;
          };
        })
      cfg.instances)
      // (lib.mapAttrs' (name: inst:
          lib.nameValuePair "kopia-verify-${name}" {
            description = "Kopia snapshot verify for ${name}";
            after = ["kopia-${name}.service"];
            # wants, NOT requires: the verify is a standalone `kopia` CLI run
            # against the repository config and never talks to the server.
            # Requires= propagates a server restart into SIGTERM on the verify;
            # on 2026-10-02 the NFS watchdog restarted kopia-mum over one slow
            # /mnt/mum stat and killed a 6.7h-old verify (result=signal page).
            # A genuinely broken repository still fails the verify on its own.
            wants = ["kopia-${name}.service"];
            unitConfig.OnFailure = ["kopia-verify-${name}-notify-failure.service"];
            environment.HOME = cfg.dataDir;
            # The verify is a long oneshot (killed runs have exceeded 2h) whose
            # ExecStart derivation changes on every rebuild. With the default
            # restartIfChanged=true, each deploy restarts it and
            # switch-to-configuration blocks on the oneshot until it finishes —
            # wedging activation, and re-killing the in-flight verify from
            # scratch every deploy so it never completes. Keep deploys off a
            # running verify; the next timer run uses the new script.
            restartIfChanged = false;
            serviceConfig = {
              Type = "oneshot";
              # Backstop only — restartIfChanged=false already decouples this
              # from deploys. Keep each repository's bound under its timer
              # cadence while allowing measured long-running verifies to finish.
              TimeoutStartSec = inst.verifyTimeout;
              RuntimeDirectory = "kopia-verify-${name}";
              RuntimeDirectoryMode = "0700";
              NoNewPrivileges = true;
              User =
                if inst.runAsRoot
                then "root"
                else "kopia";
              Group =
                if inst.runAsRoot
                then "root"
                else "kopia";
              EnvironmentFile = [config.sops.secrets."kopia/env".path];
              ExecStart = mkVerifyScript {inherit name inst;};
            };
          })
        cfg.instances
        // (lib.mapAttrs' (name: _inst:
          lib.nameValuePair "kopia-verify-${name}-notify-failure" {
            description = "Report failed Kopia verification (${name}), including systemd timeouts";
            script = ''
              set -euo pipefail
              ${sendNegativeAlert}
              message="Verification failed: result=''${MONITOR_SERVICE_RESULT:-unknown}, code=''${MONITOR_EXIT_CODE:-unknown}, status=''${MONITOR_EXIT_STATUS:-unknown}. Check journalctl -u kopia-verify-${name}.service."
              send_negative_alert "kopia-verify failed: ${name} on ${config.networking.hostName}" "$message" 8
            '';
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = "60s";
              # The fallback token is 0400 and owned by this user. Notification
              # needs no repository access or root capabilities.
              User = config.homelab.gotify.user;
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              CapabilityBoundingSet = "";
              RestrictSUIDSGID = true;
            };
          })
        cfg.instances)
        // (lib.mapAttrs' (name: inst:
          lib.nameValuePair "kopia-${name}-source-sync" {
            description = "Reconcile kopia ${name} declared sources with the daemon";
            after = ["kopia-${name}.service"];
            requires = ["kopia-${name}.service"];
            wantedBy = ["multi-user.target"];
            environment.HOME = cfg.dataDir;
            # Re-run on every deploy where the source list or schedule
            # changes. The script itself is idempotent so re-running on
            # unrelated rebuilds is cheap (one PUT per source = ~50 ms each).
            restartTriggers = [
              (builtins.toJSON {
                inherit (inst) sources sourceExcludes snapshotScheduleHour snapshotScheduleMinute;
              })
            ];
            # A restarted daemon can take minutes to answer (a large repository
            # opening), far longer than the script's 90 s wait, and a longer
            # wait would hold up the deploy. Retry in the background instead:
            # systemd fails the start job after the first attempt, so
            # activation proceeds, then keeps retrying until the daemon is up.
            # Twelve attempts, about 30 minutes, before the unit stays failed.
            # See docs/wiki/services/kopia-lxc.md (Gotchas).
            startLimitIntervalSec = 3600;
            startLimitBurst = 12;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              Restart = "on-failure";
              RestartSec = 60;
              # Backstop: per-curl --max-time bounds the reconcile, but never
              # let a busy daemon (mid-upload, API stalled) hang a deploy
              # forever — fail the oneshot so switch-to-configuration proceeds.
              # The source registration that matters already happened.
              TimeoutStartSec = 600;
              User =
                if inst.runAsRoot
                then "root"
                else "kopia";
              Group =
                if inst.runAsRoot
                then "root"
                else "kopia";
              EnvironmentFile = [config.sops.secrets."kopia/env".path];
              ExecStart = mkSourceSyncScript {inherit name inst;};
            };
          })
        cfg.instances));

    systemd.timers = lib.mapAttrs' (name: inst:
      lib.nameValuePair "kopia-verify-${name}" {
        description = "Scheduled Kopia verify for ${name}";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = inst.verifySchedule;
          Persistent = true;
          Unit = "kopia-verify-${name}.service";
        };
      })
    cfg.instances;

    homelab = {
      monitoring = {
        # HTTPS availability monitors (accept 401).
        # `timeout = 180`: kopia's HTTP listener stalls under the repository
        # lock during maintenance, so Kuma's default 48s timeout would trip
        # on every maintenance window.
        #
        # `maxretries = 90` (× retryInterval 60s ≈ 90 min to DOWN): kopia
        # blocks its OWN HTTP API for the duration of a maintenance run — the
        # process stays up and the port stays bound, but every request 504s.
        # On 2026-06-16 a quick-maintenance epoch-compaction step stalled the
        # API for 26 min (08:46→09:12, the /mnt/mum NFS-over-Tailscale dest
        # briefly wedged it); the old `maxretries=25` (25 min) tripped at 09:08
        # with ~1 min to spare and paged a critical that self-cleared minutes
        # later. Full maintenance ran 60 min the same morning. 90 min rides
        # out the worst observed maintenance lock and only pages on sustained
        # unreachability — genuine repo-broken is still caught fast by the
        # errorPatterns journald alerts below, and silent-failure by the deep
        # probes. (2026-06-16 triage.)
        #
        # Per-snapshot backup health (errorCount > 0) is handled by the
        # "Kopia <name> Backup" DEEP PROBE below (check-kopia-backup-errors),
        # which requires TWO consecutive bad snapshots before paging — not the
        # old single-snapshot json-query monitor that paged on one transient
        # incomplete snapshot and stayed down ~24h (2026-06-09 triage). Repo-
        # broken / verify failures are caught by the errorPatterns alerts below
        # (journald) rather than poking the busy API.
        monitors =
          lib.mapAttrsToList (name: inst: {
            name = "Kopia ${name}";
            url = "https://${inst.proxyHost}/";
            acceptedStatusCodes = ["200-299" "300-399" "401"];
            interval = 300;
            timeout = 180;
            retryInterval = 60;
            maxretries = 90;
          })
          cfg.instances;

        # See #253 audit + rules-doc "Per-service errorPatterns".
        # Excludes the chronic `broken pipe` / `error encoding response`
        # noise from kopia's web UI clients — we want repository-broken
        # signals only.
        errorPatterns = [
          # `threshold = 0` on every kopia pattern: these are single-shot
          # terminal errors logged exactly once after kopia exhausts its
          # internal retry budget (25 retries × backoff = many minutes).
          # By the time the line lands in journald the failure is real and
          # sustained — no reason to require a 2nd occurrence to page.
          {
            name = "Kopia mum repository broken";
            unit = "kopia-mum.service";
            # Match ONLY the genuine terminal repo-broken signatures.
            # The broad `unable to (write|read) ... despite N retries` arm was
            # DROPPED (2026-06-18 triage): on every doc2 nightly reboot kopia
            # logs a transient "unable to write diagnostics blob ... despite N
            # retries: host is down" as the /mnt/mum NFS dest tears down, which
            # matched that arm and paged a false critical. forDuration=10m did
            # NOT suppress it — the reboot restarts Grafana/alert-bridge, so the
            # pending-period clock resets and it fired ~10m AFTER the reboot
            # instead of self-clearing. `cannot open storage` / `backup failed`
            # are single-shot terminal lines the shutdown teardown never emits.
            # The hourly kopia deep-probe (freshness + last-2-errored) is the
            # backstop for the rarer "NFS dest vanished while idle" case.
            pattern = "(?i)cannot open storage|backup failed";
            severity = "critical";
            summary = "kopia-mum backup is unable to write";
            threshold = 0;
          }
          {
            name = "Kopia photos repository broken";
            unit = "kopia-photos.service";
            # Wasabi/DNS outage class. Same 2026-06-18 narrowing as kopia-mum:
            # dropped the `refresh error ... despite N retries` arm, which a
            # transient post-backoff line at doc2 shutdown matched (forDuration
            # is unreliable across the very reboot that causes it — see the
            # kopia-mum comment). `cannot open storage` is the single-shot
            # terminal signature; the hourly deep-probe backstops sustained
            # breakage.
            pattern = "(?i)cannot open storage";
            severity = "critical";
            summary = "kopia-photos backup cannot reach repository";
            threshold = 0;
          }
          {
            name = "Kopia mum verify failed";
            unit = "kopia-verify-mum.service";
            pattern = "(?i)unable to open repository|verification failed|Temporary failure in name resolution";
            severity = "warning";
            summary = "kopia-mum integrity verification did not run";
            threshold = 0;
          }
          {
            name = "Kopia photos verify failed";
            unit = "kopia-verify-photos.service";
            pattern = "(?i)unable to open repository|verification failed|Temporary failure in name resolution";
            severity = "warning";
            summary = "kopia-photos integrity verification did not run";
            threshold = 0;
          }
        ];

        # Deep probes per kopia instance — see #254.
        #   freshness : "backups stopped silently" — kopia is up and the repo
        #               reachable, but no new snapshot landed within
        #               KOPIA_MAX_AGE_HOURS (36h = daily 06:00 schedule + slack).
        #   Backup    : snapshots ARE landing but the last TWO both errored
        #               (errorCount > 0) — a sustained partial-backup problem,
        #               not a one-off slow-link hiccup. Replaced the old
        #               single-snapshot json-query monitor (2026-06-09 triage).
        #
        # intervalSecs 4500 (= 1h + 15m): headroom over the 1h cadence so on-time
        # pushes don't race Kuma's deadline and false-flap DOWN (2026-06-05 RCA,
        # lgtm-stack.md). timeout 300s: the probe's curl (250s) waits out kopia's
        # full-maintenance repository lock.
        #
        # maxretries 55 (× retryInterval 60s) → time-to-DOWN = 4500 + 55×60 =
        # 7800s ≈ 130 min, i.e. the monitor rides out TWO consecutive failed
        # hourly probes before paging. The old default (maxretries=10 → 85 min)
        # paged on a SINGLE failed probe: when one hourly probe times out it
        # pushes nothing, and the next push isn't due for ~2h, which always
        # blows past an 85-min deadline. On 2026-06-16 kopia's API wedged for
        # 26 min during quick-maintenance (NFS-over-Tailscale stall), one probe
        # timed out (curl exit 28, no push), and all three kopia monitors paged
        # criticals that self-cleared minutes later. 130 min means a lone
        # maintenance stall self-clears on the next good push, while a genuine
        # silent-failure (no snapshot in 36h, repo unreachable) still pages
        # after the 2nd consecutive miss — and repo-broken is caught far sooner
        # by the errorPatterns journald alerts above. (2026-06-16 triage.)
        deepProbes = lib.concatLists (lib.mapAttrsToList (name: inst: let
            baseEnv = [
              "KOPIA_BASE_URL=http://localhost:${toString inst.port}"
              "KOPIA_AUTH_FILE=${config.sops.secrets.${kopiaMonitoringSecret}.path}"
            ];
          in [
            {
              name = "Kopia ${name} freshness";
              # Both kopia probes call the repo server's HTTP API, so a
              # rebuild restarting kopia-${name}.service would fail them
              # mid-switch and fail the switch. See `requiresUnit`.
              requiresUnit = ["kopia-${name}.service"];
              command = "${pkgs.callPackage ./probes/check-kopia-fresh.nix {}}/bin/check-kopia-fresh";
              interval = "1h";
              intervalSecs = 4500;
              timeout = "300s";
              retryInterval = 60;
              maxretries = 55;
              serviceConfig.Environment = baseEnv ++ ["KOPIA_MAX_AGE_HOURS=36"];
            }
            {
              name = "Kopia ${name} Backup";
              # Both kopia probes call the repo server's HTTP API, so a
              # rebuild restarting kopia-${name}.service would fail them
              # mid-switch and fail the switch. See `requiresUnit`.
              requiresUnit = ["kopia-${name}.service"];
              command = "${pkgs.callPackage ./probes/check-kopia-backup-errors.nix {}}/bin/check-kopia-backup-errors";
              interval = "1h";
              intervalSecs = 4500;
              timeout = "300s";
              retryInterval = 60;
              maxretries = 55;
              serviceConfig.Environment = baseEnv;
            }
          ])
          cfg.instances);
      };

      mounts.mumNfs.enable = lib.mkIf needsMumMount true;

      # NFS watchdog — restart kopia instance if its NFS paths go stale.
      # Probe the path more likely to flake: /mnt/mum (Tailscale → mum's
      # residential Synology) ranks above /mnt/data (LAN → tower). The
      # single-path nfsWatchdog can't probe both, so we pick the more
      # failure-prone one and rely on kopia's own errorCount monitor to
      # catch the rarer /mnt/data flake.
      nfsWatchdog = lib.mapAttrs' (name: inst: let
        allPaths = inst.sources ++ inst.repositoryMounts;
        hasMntMum = lib.any (s: lib.hasPrefix "/mnt/mum" s) allPaths;
        hasMntData = lib.any (s: lib.hasPrefix "/mnt/data" s) allPaths;
      in
        lib.nameValuePair "kopia-${name}" {
          # /mnt/mum is NFS-over-Tailscale to a residential Synology; under
          # verify load a healthy stat has taken 15-38 s (2026-10-01/02). A
          # false trip restarts the server mid-snapshot, and on the kopia LXC
          # prom owns the mount, so the restart cannot repair it anyway.
          timeout =
            if hasMntMum
            then 60
            else 10;
          path =
            if hasMntMum
            then "/mnt/mum"
            else if hasMntData
            then "/mnt/data"
            else builtins.head allPaths;
        })
      (lib.filterAttrs (_name: inst: (inst.sources ++ inst.repositoryMounts) != []) cfg.instances);

      localProxy.hosts =
        lib.mapAttrsToList (_name: inst: {
          host = inst.proxyHost;
          inherit (inst) port;
        })
        cfg.instances;
    };
  };
}
