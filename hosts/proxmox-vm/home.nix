{pkgs, ...}: let
  # Safety net for ~/fleet-notes, the private repository behind this
  # repository's `docs` and `.claude/memory` symlinks (CLAUDE.md "Public
  # Repository, Private Notes"). Agents write memory files mid-session with no
  # commit step, and unattended agents edit wiki pages, so anything left
  # uncommitted is committed and pushed here. Uses the same Forgejo credential
  # helper as any plain git on doc1; no new credential.
  fleetNotesSync = pkgs.writeShellApplication {
    name = "fleet-notes-sync";
    runtimeInputs = [pkgs.git pkgs.openssh pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.python3 pkgs.bash];
    text = ''
      cd "$HOME/fleet-notes"
      gitdir="$(git rev-parse --absolute-git-dir)"
      if [ -d "$gitdir/rebase-merge" ] || [ -d "$gitdir/rebase-apply" ] || [ -f "$gitdir/MERGE_HEAD" ]; then
        echo "a rebase or merge is in progress; leaving it for whoever started it" >&2
        exit 1
      fi

      git add -A
      if ! git diff --cached --quiet; then
        # The pre-commit hook runs scripts/check; a failure leaves the changes
        # staged and fails this unit rather than pushing them.
        git commit -q -m "notes: autosync from $(</proc/sys/kernel/hostname) $(date '+%F %H:%M')"
      fi

      git fetch -q origin
      if ! git rebase -q origin/master; then
        git rebase --abort
        echo "local notes commits conflict with origin; resolve by hand" >&2
        exit 1
      fi
      if [ -n "$(git rev-list origin/master..HEAD)" ]; then
        git push -q origin HEAD:master
      fi

      # Read replicas, for hosts that hold no credential to fetch a private
      # repository themselves. Any remote named replica-* in this clone gets a
      # fast-forward push over SSH. One-way on purpose: a lower-trust host never
      # feeds notes back automatically. An offline, dirty or diverged replica is
      # reported and skipped. The remotes are local git config, not Nix.
      export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=8"
      for remote in $(git remote); do
        case "$remote" in
          replica-*)
            if ! timeout 90 git push -q "$remote" HEAD:master; then
              echo "replica $remote not updated (offline, dirty or diverged)" >&2
            fi
            ;;
        esac
      done
    '';
  };
in {
  imports = [
    ../../home/home.nix
    ../../home/utils/common.nix
    ./agent-disk-cleanup.nix
  ];

  home.packages = [
    pkgs.officecli
    (pkgs.python3.withPackages (pythonPackages: [pythonPackages.openpyxl]))
    # Data tools for the Cullen assistant (~/cullen-assistant): the Ezy DuckDB
    # snapshot, SQLite pulls, PDF attachments, docx/csv wrangling.
    pkgs.duckdb
    pkgs.sqlite
    pkgs.poppler-utils
    pkgs.pandoc
    pkgs.csvkit
    # Headless recalculation/conversion of xlsx/docx (soffice --headless).
    pkgs.libreoffice
  ];

  # brain.ablz.au: Andy's task tracker (+ Messages tab). The code runs straight
  # from the ~/cullen-assistant checkout (brain/) so agents iterate with a commit
  # plus `systemctl --user restart brain`; state lives in ~/.local/state/brain.
  # The daily mail sweep (brain-sweep) was retired 2026-11-21: mail is filed from
  # sessions now. Proxy + Google token: configuration.nix.
  # Docs: cullen-assistant knowledge/systems/brain.md.
  systemd.user.services.brain = {
    Unit.Description = "brain.ablz.au dashboard";
    Service = {
      WorkingDirectory = "%h/cullen-assistant";
      ExecStart = "${pkgs.python3}/bin/python3 -m brain.app --port=8870";
      Restart = "always";
      RestartSec = "5s";
    };
    Install.WantedBy = ["default.target"];
  };

  # Cullen staff MCP gateway: moved to the on-site VM CW-NIX01 on 10 Dec 2026 (cullen-it gateway.nix). Kept defined
  # but not started (no WantedBy) for a rollback: `scripts/gateway-to-vm back`, then `systemctl --user start
  # cullen-gateway` (cullen-assistant knowledge/systems/cullen-gateway.md). Removed after a quiet week.
  # Runs straight from ~/cullen-gateway like brain; tokens + data stay outside
  # git. Proxy (tailnet-only, device allow list) in configuration.nix.
  # Docs: ~/cullen-gateway/README.md.
  systemd.user.services.cullen-gateway = {
    Unit.Description = "Cullen staff MCP gateway (cullen-mcp.ablz.au)";
    Service = {
      WorkingDirectory = "%h/cullen-gateway";
      ExecStart = "${pkgs.python3.withPackages (p: [p.mcp p.openpyxl])}/bin/python3 -m gateway.server --port=8872 --extra-port=8874 --extra-port=8875";
      # The import scripts it runs need the user's normal tools (nix, ssh, git, python3 + openpyxl, duckdb).
      # GATEWAY_RIG_LOCK: every driver rehearsal runs on the Ezy rig `rehearse` (ezy-api 362f0ca), so only its lock
      # makes a staff rig/live job wait; `ezy test` on the rig `api` (.rig.lock) no longer refuses staff.
      Environment = [
        "PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin"
        "GATEWAY_RIG_LOCK=%h/cullen-ezy/work/.rig-rehearse.lock"
      ];
      Restart = "always";
      RestartSec = "5s";
      # A restart drains: the gateway refuses new jobs and waits for the running one (up to 25 min for a live Ezy
      # write). KillMode=process: SIGTERM goes to the gateway alone, never to a driver mid-APPLY; a live run the
      # drain gives up on finishes by itself and the next start finds it (job "left-running"). gateway README.
      KillMode = "process";
      TimeoutStopSec = "30min";
    };
  };

  # Weekly check that the Cullen staff knowledge base still matches the
  # processes it summarises; puts one card on brain if anything is stale.
  # Docs: cullen-assistant knowledge/systems/cullen-gateway.md.
  systemd.user.services.kb-drift = {
    Unit.Description = "Cullen staff knowledge base drift check";
    Service = {
      Type = "oneshot";
      WorkingDirectory = "%h/cullen-assistant";
      ExecStart = "%h/cullen-assistant/scripts/kb-drift --brain --quiet";
      Environment = ["PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin"];
      SuccessExitStatus = [0 1];
    };
  };
  systemd.user.timers.kb-drift = {
    Unit.Description = "Weekly Cullen staff knowledge base drift check";
    Timer = {
      OnCalendar = "Mon *-*-* 06:30:00";
      Persistent = true;
    };
    Install.WantedBy = ["timers.target"];
  };

  # Staff gateway on the on-site VM: its access requests and problem cards wait
  # in a queue there; this pulls them into brain over SSH (forced-command key).
  # The VM never connects here.
  systemd.user.services.brain-queue-pull = {
    Unit.Description = "Pull the on-site staff gateway's brain queue into brain";
    Service = {
      Type = "oneshot";
      WorkingDirectory = "%h/cullen-assistant";
      ExecStart = "%h/cullen-assistant/scripts/brain-queue-pull";
      Environment = ["PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin"];
      SuccessExitStatus = [0 3]; # 3 = VM unreachable: nothing lost, next run retries
    };
  };
  systemd.user.timers.brain-queue-pull = {
    Unit.Description = "Pull the on-site staff gateway's brain queue every 5 minutes";
    Timer = {
      OnCalendar = "*:0/5";
      Persistent = true;
    };
    Install.WantedBy = ["timers.target"];
  };

  systemd.user.services.fleet-notes-sync = {
    Unit = {
      Description = "Commit and push uncommitted fleet-notes changes";
      ConditionPathIsDirectory = "%h/fleet-notes/.git";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${fleetNotesSync}/bin/fleet-notes-sync";
    };
  };
  systemd.user.timers.fleet-notes-sync = {
    Unit.Description = "Half-hourly fleet-notes safety-net sync";
    Timer = {
      OnCalendar = "*:0/30";
      Persistent = true;
      RandomizedDelaySec = "3m";
    };
    Install.WantedBy = ["timers.target"];
  };

  # Weekly Ezy (ERP) refresh: VSS snapshot from the Cullen terminal server, then a
  # scrubbed copy (no card/password fields) pushed to an on-site finance PC.
  # Script and docs: cullen-assistant scripts/ezy-weekly, knowledge/systems/ezy-gl.md.
  # Runs weekdays at lunch; the script itself skips when nothing is due, so a missed
  # day (laptop subnet route down) just retries the next weekday.
  systemd.user.services.ezy-weekly = {
    Unit = {
      Description = "Weekly Ezy snapshot + scrubbed copy push";
      ConditionPathExists = "%h/cullen-assistant/scripts/ezy-weekly";
    };
    Service = {
      Type = "oneshot";
      Environment = "PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin";
      ExecStart = "%h/cullen-assistant/scripts/ezy-weekly";
      TimeoutStartSec = "2h";
    };
  };
  systemd.user.timers.ezy-weekly = {
    Unit.Description = "Weekday check for the weekly Ezy refresh";
    Timer = {
      OnCalendar = "Mon..Fri 12:30";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
    Install.WantedBy = ["timers.target"];
  };

  # Weekly agent note audit: starts a background Claude session in each
  # assistant repo that checks the repo's notes against the session log
  # (ai-sessions) and corrects them. The launcher and the skill live in the
  # repos; this only schedules it.
  systemd.user.services.note-audit-weekly = {
    Unit = {
      Description = "Start the weekly agent note audit";
      ConditionPathExists = "%h/personal-assistant/scripts/note-audit-weekly";
    };
    Service = {
      Type = "oneshot";
      WorkingDirectory = "%h/personal-assistant";
      Environment = "PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin";
      ExecStart = "%h/personal-assistant/scripts/note-audit-weekly";
      # The sessions belong to the Claude background daemon; never take it down with this unit.
      KillMode = "process";
    };
  };
  systemd.user.timers.note-audit-weekly = {
    Unit.Description = "Weekly agent note audit";
    Timer = {
      OnCalendar = "Mon *-*-* 05:30:00";
      Persistent = true;
    };
    Install.WantedBy = ["timers.target"];
  };

  # Dad's incoming NAS share needs doc1's private user-owned Tailscale daemon.
  # Account, host fingerprint and recovery: docs/wiki/services/dadnas.md.
  programs.ssh.matchBlocks.dadnas = {
    hostname = "100.103.36.101";
    user = "ibl";
    port = 22;
    identityFile = "~/.ssh/id_ecdsa";
    forwardAgent = false;
    extraOptions = {
      IdentitiesOnly = "yes";
      ProxyCommand = "/run/wrappers/bin/sudo -n -u dadnas-tailnet ${pkgs.tailscale}/bin/tailscale --socket=/run/dadnas-tailnet/tailscaled.sock nc %h %p";
    };
  };

  # Host aliases that would name people (this repo is public) live in the private
  # fleet-notes repo instead. A missing include file is silently skipped.
  programs.ssh.includes = ["~/fleet-notes/ssh/config"];

  # Windows shop laptop, shared in from Dad's tailnet; same private daemon as dadnas.
  # Key-only Win32-OpenSSH as local admin `ibl`. See docs/wiki/services/shop-laptop.md.
  programs.ssh.matchBlocks.shoplaptop = {
    hostname = "100.71.143.121";
    user = "ibl";
    port = 22;
    identityFile = "~/.ssh/id_ed25519_legacy_offline"; # pre-PQ key until this offline device gets the P-384 one
    forwardAgent = false;
    extraOptions = {
      IdentitiesOnly = "yes";
      ProxyCommand = "/run/wrappers/bin/sudo -n -u dadnas-tailnet ${pkgs.tailscale}/bin/tailscale --socket=/run/dadnas-tailnet/tailscaled.sock nc %h %p";
    };
  };

  # doc1 is the sole writer to Forgejo master. Audit-gate pushes (so a policy
  # violation can't reach master and break overnight's rolling-flake-update),
  # plus warn-only staged-file lint at commit time (decoupled from deploys).
  # See modules/home-manager/services/git-hooks.nix.
  homelab.gitHooks.enable = true;

  # Cullen Wines work runs on the Cullen Claude subscription: `claude` started in
  # these repos uses ~/.claude-cullen (log in once with `claude-cullen`, /login);
  # everything else stays on the personal login. brain's claude -p calls run
  # from ~/cullen-assistant, so they follow too.
  # See docs/wiki/claude-code/two-accounts.md.
  homelab.claudeWorkAccount = {
    enable = true;
    name = "cullen";
    directories = [
      "cullen-assistant"
      "cullen-carbon"
      "cullen-cellar-ledger"
      "cullen-ezy"
      "cullen-reports"
      "cellar-manager"
      "ezy-api"
    ];
  };
}
