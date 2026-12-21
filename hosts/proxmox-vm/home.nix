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
    # S3 client for the off-site backup watcher (scripts/offsite-watch).
    pkgs.awscli2
    # Password manager CLI (bw). Never unlocked unattended: a person unlocks it
    # for a few minutes at a time and a user timer runs `bw lock` after. No
    # master password or API key is stored on the host.
    pkgs.bitwarden-cli
    # `bitwarden` on PATH: the assistant's unlock-for-N-minutes wrapper around bw.
    (pkgs.writeShellScriptBin "bitwarden" ''exec "$HOME/personal-assistant/scripts/bitwarden" "$@"'')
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

  # ezy.ablz.au: a scratch copy of the Ezy ERP under Wine (no network), shown in a
  # browser by Xpra on 127.0.0.1:14500. Proxy: configuration.nix.
  # Docs: cullen-assistant scripts/ezy-web.
  systemd.user.services.ezy-web = {
    Unit.Description = "ezy.ablz.au (Ezy copy in a browser)";
    Service = {
      WorkingDirectory = "%h/cullen-assistant";
      ExecStart = "%h/cullen-assistant/scripts/ezy-web serve";
      Environment = ["PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin"];
      Restart = "always";
      RestartSec = "10s";
    };
    Install.WantedBy = ["default.target"];
  };

  # Weekly: bring the Cullen staff knowledge base back in line with the
  # processes it summarises (unattended Claude edit, leak scan, review pass,
  # commit); a brain card only for what is left for a person.
  # Docs: cullen-assistant .claude/skills/kb-drift-fix/SKILL.md.
  systemd.user.services.kb-drift = {
    Unit.Description = "Cullen staff knowledge base drift fix";
    Service = {
      Type = "oneshot";
      WorkingDirectory = "%h/cullen-assistant";
      ExecStart = "%h/cullen-assistant/scripts/kb-drift-fix";
      Environment = ["PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin"];
      TimeoutStartSec = "1h";
    };
  };
  # Daily: check from outside the Cullen network that the off-site backup is still
  # receiving uploads and is not being wiped (list-only key); Gotify alert on a problem,
  # an "all good" push on Mondays. Docs: cullen-assistant scripts/offsite-watch.
  systemd.user.services.offsite-watch = {
    Unit = {
      Description = "Cullen off-site backup watcher";
      ConditionPathExists = "%h/cullen-assistant/scripts/offsite-watch";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/cullen-assistant/scripts/offsite-watch --daily";
      Environment = ["PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin"];
      TimeoutStartSec = "10min";
    };
  };
  systemd.user.timers.offsite-watch = {
    Unit.Description = "Daily Cullen off-site backup check";
    Timer = {
      OnCalendar = "*-*-* 09:15:00";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
    Install.WantedBy = ["timers.target"];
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

  # Carbon dashboard: Cullen's own server serves the page; this sends it there
  # when ~/cullen-carbon/dashboard/index.html changes (forced-command key on the
  # VM, which accepts only the page). The VM never connects here.
  systemd.user.services.carbon-push = {
    Unit.Description = "Push the carbon dashboard page to the on-site server";
    Service = {
      Type = "oneshot";
      WorkingDirectory = "%h/cullen-assistant";
      ExecStart = "%h/cullen-assistant/scripts/carbon-push";
      Environment = ["PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin"];
      SuccessExitStatus = [0 3]; # 3 = VM unreachable: the next run retries
    };
  };
  systemd.user.timers.carbon-push = {
    Unit.Description = "Push the carbon dashboard page every 15 minutes if changed";
    Timer = {
      OnCalendar = "*:0/15";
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

  # Daily eBay price record for a hardware watchlist: one read-only Browse API
  # search per watch, stored in a local SQLite file. Script and watchlist live
  # in the assistant repo; this only schedules it.
  systemd.user.services.ebay-watch = {
    Unit = {
      Description = "Record eBay prices for the hardware watchlist";
      ConditionPathExists = "%h/personal-assistant/scripts/ebay-watch";
    };
    Service = {
      Type = "oneshot";
      WorkingDirectory = "%h/personal-assistant";
      Environment = "PATH=/run/wrappers/bin:/etc/profiles/per-user/abl030/bin:/run/current-system/sw/bin";
      ExecStart = "%h/personal-assistant/scripts/ebay-watch run";
      TimeoutStartSec = "15m";
    };
  };
  systemd.user.timers.ebay-watch = {
    Unit.Description = "Daily eBay hardware price record";
    Timer = {
      OnCalendar = "*-*-* 07:10:00";
      Persistent = true;
      RandomizedDelaySec = "20m";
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
      # Pin to the key types in known_hosts. The global list asks for RSA first,
      # which DSM offers but was never recorded, so ssh reported a changed key.
      HostKeyAlgorithms = "ssh-ed25519,ecdsa-sha2-nistp256";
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
      # Only its ed25519 key is recorded; see the dadnas block above.
      HostKeyAlgorithms = "ssh-ed25519";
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
