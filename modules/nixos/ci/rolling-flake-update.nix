{
  lib,
  pkgs,
  config,
  allHosts,
  ...
}: let
  cfg = config.homelab.ci.rollingFlakeUpdate or {};
  gotifyTokenFile = lib.attrByPath ["sops" "secrets" "gotify/token" "path"] null config;
  gotifyUrl = config.homelab.gotify.endpoint;

  # Push-deploy (forgejo#10): "name:addr" per target host, addr resolved from
  # hosts.nix so it stays in sync with the fleet definition. doc1 connects as
  # root@addr (the target's push-deploy forced-command key), so no login user is
  # encoded here. Lazy eval makes referencing cfg.pushDeployHosts here safe.
  pushDeployHostMap = lib.concatStringsSep "," (
    map (name: let
      h = allHosts.${name};
    in "${name}:${h.sshHostName or h.hostname}")
    (cfg.pushDeployHosts or [])
  );

  # doc1's deploy-trigger private key (reused for push-deploy). Defined by the
  # fleet-deploy bastion role; guard the lookup so this module still evaluates on
  # a host without it (push-deploy is only ever driven from the bastion anyway).
  deployKeyPath =
    if (config.sops.secrets ? "deploy-trigger/key")
    then config.sops.secrets."deploy-trigger/key".path
    else "";

  # Per-group failure triage prompt for the Gotify FALLBACK only. The script
  # (scripts/rolling_flake_update.sh) ships raw build-log excerpts plus artifact
  # paths to the Hermes RCA webhook first; it runs this one-shot claude triage
  # against each failed group's log only when that webhook is unreachable, so
  # the direct Gotify page still carries a verdict. Kept as a file so the
  # multi-line prompt survives env.
  triageSystemPrompt = ''
    You are triaging a NixOS rolling flake update build failure.
    You receive the last 200 lines of build log via stdin.

    Output ONLY this format, nothing else:

    **Classification**: upstream | actionable
    **Summary**: 1-2 sentences describing what failed and why.
    **Fix**: If actionable, state the file and option to change. If upstream, say "wait for nixpkgs" and mention the relevant package/module.

    Rules:
    - "upstream" means the failure is in nixpkgs itself (e.g. broken package, upstream deprecation with no config-side fix yet). We just wait.
    - "actionable" means we need to change our flake config (e.g. removed option we still set, renamed module, missing input).
    - Keep total output under 400 characters.
    - Do not include markdown headers, preamble, or sign-off.
  '';
  triagePromptFile = pkgs.writeText "rolling-flake-update-triage-prompt" triageSystemPrompt;
  forgejoAuthScript = pkgs.writeTextFile {
    name = "forgejo-auth.sh";
    executable = true;
    text = lib.replaceStrings ["#!/usr/bin/env -S bash -p"] ["#!${pkgs.bash}/bin/bash -p"] (builtins.readFile ../../../scripts/forgejo-auth.sh);
  };
  updaterScript = pkgs.writeTextFile {
    name = "rolling-flake-update.sh";
    executable = true;
    text = builtins.readFile ../../../scripts/rolling_flake_update.sh;
  };

  alertScript = pkgs.writeShellApplication {
    name = "rolling-flake-update-alert";
    runtimeInputs = [pkgs.coreutils pkgs.curl pkgs.jq pkgs.gnused pkgs.gnugrep config.systemd.package];
    text = builtins.readFile ../../../scripts/rolling_flake_update_alert.sh;
  };
  alertEnv = {
    RFU_STATE_DIR = cfg.stateDir;
    RFU_HEARTBEAT_URL = "${lib.removeSuffix ".git" cfg.remoteUrl}/raw/branch/master/${cfg.heartbeatFile}";
    GOTIFY_URL = toString gotifyUrl;
    GOTIFY_TOKEN_FILE = toString gotifyTokenFile;
  };

  # Thin wrapper: execute the updater script from the evaluated closure, not from
  # the mutable checkout. The checkout remains the source for clone context only.
  # Signing and freshness-heartbeat runbook:
  # docs/wiki/infrastructure/signed-fleet-deploys.md
  wrapperScript = pkgs.writeShellScript "rolling-flake-update-wrapper" ''
    set -uo pipefail
    exec ${pkgs.bash}/bin/bash ${updaterScript}
  '';
in {
  options.homelab.ci.rollingFlakeUpdate = {
    enable = lib.mkEnableOption "Daily rolling flake update (Update -> Build -> Push)";

    repoDir = lib.mkOption {
      type = lib.types.path;
      default = "/home/abl030/nixosconfig";
      description = "Local path to the repo.";
    };

    remoteUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://git.ablz.au/abl030/nixosconfig.git";
      description = ''
        Pinned clone and push URL for the rolling update bot. Forgejo write root
        (#235); the repo is public so clone is anonymous and only push needs a
        token (pushTokenFile). GitHub is no longer the bot's push target.
      '';
    };

    pushTokenFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        File containing the Forgejo push token (nixbot). Sent as an
        `Authorization` header on push and exact ref readback — never embedded in the
        remote URL, so it cannot leak into logs, the saved remote, or failure
        artifacts. Clone stays anonymous (public repo).
      '';
    };

    rcaWebhookUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Optional Hermes webhook endpoint for failed rolling-update summaries.
        When set, failures go to the RCA agent first; direct Gotify is only the
        delivery fallback if the webhook call fails.
      '';
    };

    rcaWebhookSecret = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Shared secret sent as X-Gitlab-Token to rcaWebhookUrl.";
    };

    signingKeyFile = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.stateDir}/bot_signing_key_p384";
      description = "Signing-only SSH private key used by the rolling update bot.";
    };

    allowedSignersFile = lib.mkOption {
      type = lib.types.str;
      default = config.homelab.update.verify.allowedSignersPath;
      description = "OpenSSH allowed_signers file used to verify the fetched base and bot commits.";
    };

    baseAnchorFile = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.stateDir}/last-verified-base";
      description = "Durable last verified bot base. The updater refuses signed replays that do not descend from this commit.";
    };

    failureDir = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.stateDir}/failures";
      description = "Directory where failed update group logs and recovery artifacts are copied.";
    };

    requireSignedBase = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Refuse to commit on top of an unsigned or untrusted fetched base commit.";
    };

    heartbeatFile = lib.mkOption {
      type = lib.types.str;
      default = "fleet/freshness.json";
      description = "Repo-relative freshness heartbeat file committed by the bot at least once per run.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/rolling-flake-update";
      description = "Local state directory for the bot signing key and future bot state.";
    };

    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "23:00"; # AWST — late enough that interactive coding/pushes are done
    };

    groups = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      default = {
        # These inputs are compatibility-coupled. Home Manager follows nixpkgs,
        # while sops-nix may need a newer Go builder as nixpkgs retires old ones.
        # Updating them independently can create an invalid intermediate lock.
        core = ["nixpkgs" "home-manager" "sops-nix"];
        # LLM tooling ships ~daily and is near-self-contained — always gets through
        # even when core/rest are red, so we keep the latest models.
        llm = [
          "claude-code-nix"
          "codex-cli-nix"
          "claude-plugin-compound-engineering"
          "claude-plugin-ha-skills"
        ];
        # "rest" is implicit and COMPUTED in the script (all inputs - named groups),
        # so newly-added flake inputs fall into it automatically.
      };
      description = ''
        Named input groups for the rolling update. Each group is updated and
        build-tested independently; a failing group is reverted while the others
        still commit. The "rest" group is computed (all inputs minus these), so it
        is intentionally not listed here. See GitHub issue #260.
      '';
    };

    pushDeployHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = ''
        Hostnames (hosts.nix attr names) of push-deploy targets (forgejo#10).
        After each nightly run, doc1 SSHes to `root@<host>` with the pre-built
        closure store path; the host's forced-command key realises it from
        nixcache.ablz.au and runs switch-to-configuration — no local eval or
        build. Use for hosts that OOM under a local nixos-rebuild (servarr) or
        cannot rebuild at all (igpu LXC). Each host must set
        `homelab.update.pushDeploy.enable = true`.
      '';
    };

    pushDeployOptionalHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["gpu-appliance"];
      description = ''
        Subset of `pushDeployHosts` that is EXPECTED to be powered off much of
        the time. When one of these is unreachable the nightly run logs a skip
        and stays green, instead of reporting a deploy failure and paging.

        Only unreachability is forgiven. If the host answers on SSH, it is
        deployed and any failure after that is a real failure, exactly as for
        every other host. Hosts NOT listed here still hard-fail when
        unreachable, which is what you want for a host that should always be
        up.

        2026-09-11: added for imagegen-gpu (VM 123, retired 2026-10-16), which
        was powered off by default because the GTX 1080 has one owner at a
        time, so enrolling it in push-deploy made the rolling run report a
        failed deploy EVERY night for a host that was off on purpose. Such a host should also carry a boot-time catch-up
        update so it self-heals when it is actually started.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd = {
      services.rolling-flake-update = {
        description = "Rolling flake update";
        wants = ["network-online.target"];
        after = ["network-online.target"];

        # Keep git's configured credential helper available inside the service.
        # curl/gawk/gnused/gnugrep/tar/cmp are used by scripts/rolling_flake_update.sh
        # for official MongoDB archive verification, triage, and the bundled
        # Gotify notification.
        path = [pkgs.git pkgs.gh pkgs.jq pkgs.nix pkgs.nix-eval-jobs pkgs.coreutils pkgs.openssh pkgs.bash pkgs.claude-code pkgs.curl pkgs.gawk pkgs.gnused pkgs.gnugrep pkgs.gnutar pkgs.gzip pkgs.diffutils];

        serviceConfig = {
          Type = "oneshot";
          User = "abl030";
          WorkingDirectory = cfg.repoDir;
          TimeoutStartSec = "6h";
          # Bounds the updater's own processes (fleet-wide eval peaked at 15G
          # plus 12G swap on the ballooned ~24-46G VM). Builds run under
          # nix-daemon's cgroup, so this caps evaluation, not build parallelism.
          MemoryHigh = "20G";

          ExecStart = wrapperScript;
        };

        # A switch mid-run (doc1's 03:10 nixos-upgrade) must not restart and
        # kill a long update; the next timer run picks up the new unit.
        restartIfChanged = false;
        # Direct priority-8/10 page for every failed run, including timeouts
        # and kills the script's own traps cannot report.
        unitConfig.OnFailure = ["rolling-flake-update-alert.service"];

        # Use the `environment` attrset (NOT serviceConfig.Environment) so values
        # containing spaces — the space-separated group lists — are quoted correctly.
        # systemd's Environment= splits on whitespace and would mangle them.
        environment =
          {
            # No NIX_CONFIG override: builds use doc1's defaults (max-jobs = 30,
            # cores = 0). The former max-jobs = 1 / cores = 1 serialization was
            # for MongoDB's SCons source build (gone since mongodb80 went to
            # vendor binaries, 2026-09-06) and left 30 CPUs ~2% busy until the
            # 4h timeout killed every run from 2026-09-12 to 09-22.
            REPO_DIR = cfg.repoDir;
            BASE_BRANCH = "master";
            RFU_REMOTE_URL = cfg.remoteUrl;
            RFU_FORGEJO_AUTH = "${forgejoAuthScript}";
            RFU_GIT_SIGNING_KEY = cfg.signingKeyFile;
            RFU_ALLOWED_SIGNERS_FILE = cfg.allowedSignersFile;
            RFU_BASE_ANCHOR_FILE = cfg.baseAnchorFile;
            RFU_FAILURE_DIR = cfg.failureDir;
            RFU_STATE_DIR = cfg.stateDir;
            RFU_REQUIRE_SIGNED_BASE =
              if cfg.requireSignedBase
              then "1"
              else "0";
            RFU_HEARTBEAT_FILE = cfg.heartbeatFile;
            RFU_HOSTNAME = config.networking.hostName;
            RFU_TRIAGE_PROMPT_FILE = "${triagePromptFile}";
            RFU_GROUP_CORE = lib.concatStringsSep " " (cfg.groups.core or []);
            RFU_GROUP_LLM = lib.concatStringsSep " " (cfg.groups.llm or []);

            # Push-deploy (forgejo#10): comma-separated "name:addr" pairs (empty
            # ⇒ the script skips the step), the GC-root dir, and doc1's deploy key.
            RFU_PUSH_DEPLOY_HOST_MAP = pushDeployHostMap;
            RFU_PUSH_DEPLOY_OPTIONAL = lib.concatStringsSep "," (cfg.pushDeployOptionalHosts or []);
            RFU_CI_RESULTS_DIR = "/home/abl030/.cache/nix-ci-results";
            RFU_DEPLOY_KEY = deployKeyPath;
          }
          // lib.optionalAttrs (gotifyUrl != null) {
            GOTIFY_URL = gotifyUrl;
          }
          // lib.optionalAttrs (cfg.pushTokenFile != null) {
            RFU_PUSH_TOKEN_FILE = "${cfg.pushTokenFile}";
          }
          // lib.optionalAttrs (gotifyTokenFile != null) {
            GOTIFY_TOKEN_FILE = "${gotifyTokenFile}";
          }
          // lib.optionalAttrs (cfg.rcaWebhookUrl != null) {
            RFU_RCA_WEBHOOK_URL = cfg.rcaWebhookUrl;
            RFU_RCA_WEBHOOK_SECRET = cfg.rcaWebhookSecret;
          };
      };

      timers.rolling-flake-update = {
        description = "Daily rolling flake update";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = cfg.onCalendar;
          Persistent = true;
          AccuracySec = "5m";
        };
      };

      # Direct Gotify paging, independent of the Hermes RCA path.
      # See docs/wiki/infrastructure/rolling-flake-update.md.
      services.rolling-flake-update-alert = {
        description = "Page on a failed rolling flake update";
        serviceConfig = {
          Type = "oneshot";
          User = "abl030";
          ExecStart = "${alertScript}/bin/rolling-flake-update-alert failure";
        };
        environment = alertEnv;
      };

      services.rolling-flake-update-stale = {
        description = "Page when no rolling flake update has completed recently";
        serviceConfig = {
          Type = "oneshot";
          User = "abl030";
          ExecStart = "${alertScript}/bin/rolling-flake-update-alert stale";
        };
        environment = alertEnv;
      };

      timers.rolling-flake-update-stale = {
        description = "Daily rolling flake update staleness check";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "09:00";
          Persistent = true;
        };
      };

      tmpfiles.rules = [
        "d ${cfg.stateDir} 0700 abl030 users - -"
      ];
    };
  };
}
