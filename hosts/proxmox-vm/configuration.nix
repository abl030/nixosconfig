{
  lib,
  pkgs,
  config,
  ...
}: let
  # Folder on the unbacked disk -> the path everything already uses. Symlinks
  # into one mount, not a bind mount each: fh and the publisher hard-link
  # between these folders, and link() fails across mounts even on one disk.
  agentScratch = "/mnt/agent-scratch";
  scratchLinks = {
    family-map = "/var/lib/family-map";
    riverslea-map = "/var/lib/riverslea-map";
    public-site = "/var/lib/family-archive/public-site";
    tainsh-site = "/var/lib/family-archive/tainsh-site";
    fh-cache = "/home/abl030/.cache/fh";
    # Agent session scratch: rewritten all day, worth nothing in a backup.
    claude-jobs = "/home/abl030/.claude/jobs";
    claude-cullen-jobs = "/home/abl030/.claude-cullen/jobs";
    "tmp/fh-1000" = "/tmp/fh-1000";
  };
in {
  imports = [
    ./hardware-configuration.nix
    ./forgejo-push.nix
    ./hermes-gateway.nix
    ./hermes-rca-failure-watch.nix
    ./hermes-self-edits.nix
    ./agent-browser.nix
    ./cullen-shares.nix
    ../../modules/nixos/services/podcast.nix
    ../../modules/nixos/lib/kaslr-fingerprint.nix
  ];

  # GC-root fleet build inputs that no public cache carries. doc1 builds every
  # host's closure but roots none of them, so without this the 3-day GC drops
  # the archive and each nixpkgs bump re-downloads it from archive.org during
  # the rolling update (a flaky fetch there fails the whole core group).
  system.extraDependencies = [
    (import ../../home/games/museum-madness-archive.nix pkgs)
  ];

  # Forgejo push token for the rolling-flake-update bot (nixbot). Decryptable by
  # doc1 only (per-host sops scope, #234); read by the bot service (User=abl030)
  # and sent as an Authorization header on push. See
  # docs/wiki/infrastructure/signed-fleet-deploys.md.
  sops.secrets."forgejo/nixbot-token" = {
    sopsFile = config.homelab.secrets.sopsFile "forgejo-nixbot-token";
    format = "binary";
    owner = "abl030";
    mode = "0400";
  };

  # Persistent Forgejo administrator API token for interactive Hermes sessions.
  # This is the operator-authorized control-plane credential for repository,
  # pull-request, issue, account, and instance administration.
  sops.secrets."forgejo/hermes-token" = {
    sopsFile = config.homelab.secrets.sopsFile "forgejo-hermes-token.yaml";
    format = "yaml";
    key = "token";
    owner = "abl030";
    mode = "0400";
  };

  # Immich API key, so the doc1 agent can read photos the operator points it at.
  # This is the "send the agent a photo" channel: snap it on the phone, paste the
  # photos.ablz.au link, the agent pulls the asset over the API and looks at it.
  # Invaluable for anything physical — a screen showing an error dialog, a cable
  # run, a serial number. See docs/wiki/services/immich.md.
  # NOTE: this key carries the owner's full Immich privileges (it is not
  # read-only, and Immich has no scoped API keys), so it stays doc1-only like the
  # other control-plane credentials rather than going fleet-wide.
  # Cullen SonicWall (192.168.100.14) SonicOS API login: a local user in the
  # SonicWALL Read-Only Admins group, no OTP. Read by cullen-assistant
  # scripts/sonicwall (GET-only). Read-only on the firewall side, doc1-only here.
  # brain.ablz.au: Andy's private dashboard. The app is a home-manager user
  # service (home.nix, port 8870). Tailnet-only; trusted clients/servers and the
  # Cullen laptop (ipset:cullen, exact doc1 tcp:443 grant) reach it. tag:edge
  # (hermes) has no grant to doc1:443.
  homelab.localProxy.hosts = [
    {
      host = "brain.ablz.au";
      port = 8870;
      tailscaleOnly = true;
    }
  ];
  # The Cullen laptop's doc1:443 grant exists for brain (the staff gateway moved to CW-NIX01, 10 Dec 2026). voice.ablz.au is
  # the other tailnet-bound vhost and is unauthenticated, so fence it off here.
  # Keep in sync with host:cullen / host:cullen-v6 in tailscale/acl.hujson.
  services.nginx.virtualHosts."voice.ablz.au".locations."/".extraConfig = ''
    deny 100.75.246.114;
    deny fd7a:115c:a1e0::1a33:f672;
  '';
  # Google OAuth refresh token for brain's own "Assistant" calendar (scopes
  # calendar.app.created + calendar.readonly for clash checks, 2026-10-30;
  # Desktop client shared with the doc2 Gmail backup).
  sops.secrets."brain-google.env" = {
    sopsFile = config.homelab.secrets.sopsFile "brain-google.env";
    format = "dotenv";
    owner = "abl030";
    mode = "0400";
  };
  # Gmail API refresh token for the mail-organising helper that runs on doc1
  # with a human present: labels, moves and drafts. Scope gmail.modify only,
  # which cannot permanently delete; the helper has no send path. Separate from
  # doc2's backup token (full IMAP scope, never leaves doc2). Same Desktop
  # client as above. doc1-only: this is a write credential to a mailbox.
  sops.secrets."assistant-gmail.env" = {
    sopsFile = config.homelab.secrets.sopsFile "assistant-gmail.env";
    format = "dotenv";
    owner = "abl030";
    mode = "0400";
  };
  # doc1's own O365 IMAP login (Thunderbird client, device-code) so brain can
  # save Andy-approved reply drafts into his work Drafts. APPEND only, never sends.
  sops.secrets."brain-o365.env" = {
    sopsFile = config.homelab.secrets.sopsFile "brain-o365.env";
    format = "dotenv";
    owner = "abl030";
    mode = "0400";
  };
  homelab.monitoring.monitors = [
    {
      name = "Brain (Tailnet)";
      url = "https://brain.ablz.au/healthz";
    }
  ];

  # Wix REST API key (account-level) plus account and site ids, for editing a
  # Wix site from doc1 with a human present. doc1-only: a write credential.
  sops.secrets."wix-api.env" = {
    sopsFile = config.homelab.secrets.sopsFile "wix-api.env";
    format = "dotenv";
    owner = "abl030";
    mode = "0400";
  };

  # eBay Browse API keyset (client credentials, read-only listing search).
  sops.secrets."ebay-api.env" = {
    sopsFile = config.homelab.secrets.sopsFile "ebay-api.env";
    format = "dotenv";
    owner = "abl030";
    mode = "0400";
  };

  # AirVPN account API key: devices, WireGuard config generation, sessions, for
  # router tunnel automation (scripts/router/airvpn.py). Account-level: it can
  # create/delete devices and end sessions, so it stays on doc1, never the router.
  sops.secrets."airvpn-api.env" = {
    sopsFile = config.homelab.secrets.sopsFile "airvpn-api.env";
    format = "dotenv";
    owner = "abl030";
    mode = "0400";
  };

  sops.secrets."sonicwall-api.env" = {
    sopsFile = config.homelab.secrets.sopsFile "sonicwall-api.env";
    format = "dotenv";
    owner = "abl030";
    mode = "0400";
  };

  sops.secrets."immich/api-token" = {
    sopsFile = config.homelab.secrets.sopsFile "immich-api-token.yaml";
    format = "yaml";
    key = "token";
    owner = "abl030";
    mode = "0400";
  };

  # Trove API v3 key (NLA, ref RSref189767; 200 calls/min, no full text;
  # expires 3 Nov 2027). Read by the family-history fh CLI for newspaper
  # search (header X-API-KEY) instead of the scraped front-end key.
  sops.secrets."trove/api-key" = {
    sopsFile = config.homelab.secrets.sopsFile "trove-api-key.yaml";
    format = "yaml";
    key = "token";
    owner = "abl030";
    mode = "0400";
  };

  # GitHub deploy key used ONLY by the doc1 Forgejo→GitHub mirror timer. The
  # GitHub repo is a read-only human-facing mirror/fallback; Forgejo remains the
  # write root and fleet deploy source. Deploy keys are repo-scoped, so this is
  # narrower than storing an account PAT in Forgejo.
  sops.secrets."github/nixosconfig-mirror-deploy-key" = {
    sopsFile = config.homelab.secrets.sopsFile "github-nixosconfig-mirror-deploy-key";
    format = "binary";
    owner = "abl030";
    mode = "0400";
  };

  # *arr-stack API keys (Radarr/Sonarr/Prowlarr + NZBHydra2) so the doc1 agent can
  # manage indexers/downloaders from the bastion. Decryptable by doc1 ONLY (per-host
  # sops scope, #234); deployed as a dotenv to /run/secrets/arr-api-keys, read by the
  # agent (User=abl030). Read a key: `grep -m1 '^PROWLARR_API_KEY=' /run/secrets/arr-api-keys | cut -d= -f2`.
  sops.secrets."arr-api-keys" = {
    sopsFile = config.homelab.secrets.sopsFile "arr-api-keys.env";
    format = "dotenv";
    owner = "abl030";
    mode = "0400";
  };

  homelab = {
    # doc1 is the fleet's netconsole collector for everyone else, so it cannot be
    # its own — and doc2 is a bad choice too, because it wedged during the same
    # 2026-07-24 event we are trying to capture. prom is the only sound target:
    # it is the hypervisor, and its journal was pristine through the entire
    # window in which both guests died.
    #
    # kdump is enabled here specifically so a repeat of the 2026-07-24 panic
    # yields the faulting frames that EFI pstore truncated. Note doc1 runs
    # panic=0 (hang forever) by default; the module sets a panic=30 safety net
    # for the case where kexec itself fails.
    # See docs/wiki/infrastructure/fleet-crash-capture.md and issue #51.
    crashCapture = {
      netconsole = {
        collectorAddress = "192.168.1.12";
        collectorMac = "9c:6b:00:95:f5:51";
      };
      kdump = {
        enable = true;
        # 512M left the 2026-10-24 capture kernel ~170M usable after its
        # kernel, initrd and allocation-profiling overhead.
        reservedMemory = "768M";
      };
      notifyHint = "Serial console: root@prom:/var/log/doc1-serial.log. Host-side memory dumps (doc2's doc1Recovery): root@prom:/var/lib/doc1-crash/.";
    };

    mounts = {
      nfsLocal.enable = true;
      nfsLocal.readOnly = false; # Safety during podman testing
      mumNfs.enable = true;
      fuse.enable = true;
    };
    # Bastion front door is key-only (#270 step 4): no password auth, no root
    # login. Entry is via the from=-pinned bastionKeys only. Break-glass if ever
    # locked out: Proxmox console on prom (console login is unaffected by this).
    ssh.secure = true;

    # doc1 is the bastion: the ONLY host that holds the fleet identity private
    # key (deployIdentity defaults to false everywhere else now). This is what
    # lets doc1 reach the keyless siblings. See issue #270.
    ssh.deployIdentity = true;

    # forgejo#2: doc1 is the ONE bastion. role = "bastion" gives it passwordless
    # sudo (base.nix), the passwordless diagnostic tools, the deploy-trigger
    # private key, and the `fleet-deploy <host>` wrapper to kick a sibling's
    # verified rebuild over a forced-command key (no sudo on the sibling). Every
    # other host defaults to role = "locked"; fleetBastionRoleCheck asserts this
    # is the only host that sets "bastion".
    fleetDeploy.role = "bastion";

    # MCP agent creds live ONLY here (#234): doc1 is the sole host the
    # pfsense/unifi/HA/vinsight/abs/paperless control agents run from.
    # Base default is now false everywhere.
    mcp = {
      enable = true;
      pfsense.enable = true;
      unifi.enable = true;
      homeassistant.enable = true;
      vinsight.enable = true;
      audiobookshelf.enable = true;
      paperless.enable = true;
    };

    # Base.nix enables tailscale=true.
    # ACL apply (#239 U4): doc1/bastion holds the policy_file OAuth credential and
    # runs gitops-pusher (timer + manual). The credential can rewrite the whole
    # tailnet, so it lives ONLY here (same rationale as the MCP control creds).
    tailscale.aclApply.enable = true;

    # Base.nix enables update=true.
    # We just add specific timing/dates here.
    # Keep clear of prom's 03:00 vzdump of VM 104 (doc1): a kernel reboot
    # mid-backup hung the guest for 45 min on 2026-10-27 until manual qmstop.
    update = {
      updateDates = "01:30";
      gcDates = "02:00";
      rebootOnKernelUpdate = true;
    };

    cache = {
      enable = true;
      mirrorHost = "nix-mirror.ablz.au";
      localHost = "nixcache.ablz.au";
      # On the /nix disk, which is not backed up. Nix leaves this folder alone.
      mirrorCacheRoot = "/nix/mirror-cache";
      # Limit mirror retention; see docs/wiki/infrastructure/doc1-root-disk.md.
      mirrorRetentionDays = 14;
      nixServeSecretKeyFile = "/var/lib/nixcache/secret.key";
    };

    # Override profile from "internal" (base default) to "server"
    nixCaches.profile = "server";

    ci.cratediggerDailyChecks.enable = true;

    ci.rollingFlakeUpdate = {
      enable = true;
      repoDir = "/home/abl030/nixosconfig";
      onCalendar = "23:00"; # AWST (15:00 UTC) — out of the way of interactive coding
      # Push to Forgejo (write root, #235). remoteUrl defaults to git.ablz.au;
      # clone is anonymous (public repo), push uses this token via a header.
      pushTokenFile = config.sops.secrets."forgejo/nixbot-token".path;
      # Failed groups go to the unattended RCA agent first; it sends the single
      # user-facing Gotify analysis. The updater falls back to direct Gotify only
      # if Hermes/webhook delivery is down.
      rcaWebhookUrl = "http://127.0.0.1:8644/webhooks/alert-rca";
      rcaWebhookSecret = "alert-bridge-rca";
      # Push-deploy (forgejo#10): after each nightly run, activate the freshly
      # built closure on hosts that can't rebuild locally. doc1 SSHes root@<host>
      # with its deploy key; the host's forced-command key realises the doc1-signed
      # closure from the cache and switch-to-configuration's it. These hosts each
      # set homelab.update.pushDeploy.enable = true.
      pushDeployHosts = ["servarr" "igpu" "caddy" "musicbrainz" "discogs" "kopia" "vpngw" "downloads"];
    };
    services = {
      wineryHistory.enable = true;
      cullenWanUsage.enable = true;
      dadnasProxy.enable = true;
      beets.enable = true;
      bdday.enable = true;
      # Moved to Cullen's own server (cullen-it); carbon.ablz.au only redirects there
      # until bookmarks catch up (Dec 2026 + ~1 month), then remove this.
      cullenCarbon = {
        enable = true;
        movedTo = "https://carbon.cullenwines.com.au";
      };
      familyMap = {
        enable = true;
        tilesDir = "${agentScratch}/family-map/tiles";
      };
      familyArchive = {
        enable = true;
        mirror.enable = true;
        nightly.enable = true;
        tilesDir = "${agentScratch}/family-map/tiles";
        publicPreview = {
          enable = true;
          siteDir = "${agentScratch}/public-site";
        };
        # family.barrett-lennard.com via doc2's familypub guest (#250).
        publicSite = {
          enable = true;
          hostKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBG8KVohXUHnNZ4/NwsziMkGbE8R+8j1jtCxkVwhB3+npwYQrs4AyVMwKr4FQqh0CF9j1KuaulonGq6YxyASR1934xKc118PgcC8wiY43msirC+6udrOc4Oxs7Uslunh1Fw==";
          reports.enable = true;
        };
        # tainsh.ablz.au (Rosie Tainsh's family): live since 2026-11-08, open
        # (no Cloudflare Access), indexable, no LAN preview. Its own site, never
        # on family.barrett-lennard.com; docs/wiki/services/family-public-site.md.
        tainshSite = {
          enable = true;
          siteDir = "${agentScratch}/tainsh-site";
        };
      };
      riversleaMap = {
        enable = true;
        tilesDir = "${agentScratch}/riverslea-map/tiles";
      };
      mrnews.enable = true;

      # Immich moved to doc2 (2026-02-25)
      immich.enable = false;

      # Mailsearch TUI on doc1: the Xapian DB lives on the shared /mnt/virtio
      # (same ZFS pool as doc2), so doc1 can read it directly. tuiOnly installs
      # the wrappers + mailsearch group without the index timer/services.
      mailsearch = {
        tuiOnly = true;
        tuiUser = "abl030";
      };

      # SSE bridge that streams this host's Claude transcripts to the phone.
      # Tailnet-only via homelab.localProxy.tailscaleOnly; bound to
      # voice.ablz.au which Cloudflare resolves to the Tailscale IP.
      claude-voice = {
        enable = true;
        user = "abl030";
      };

      promRpoolBackup.enable = true;
      containersBackup.enable = true;
      doc2Recovery = {
        enable = true;
        # Reuse the existing doc1-only, source-restricted root@prom key. The
        # watchdog needs qm status/screendump/reset; no new credential surface.
        sshKeyFile = config.sops.secrets."prom-rpool-backup/key".path;
      };
      # Installs the prom-side wrapper that doc2's doc1Recovery watcher drives.
      # doc2's key may run only that wrapper (status|dump|nmi|reset, VM 104).
      doc1RescueProm = {
        enable = true;
        sshKeyFile = config.sops.secrets."prom-rpool-backup/key".path;
        watcherPublicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBCvmpsvrjGqq7BKokp14P0W5qscicp0Ac+8FskrerE9S44Z805yrIs05cqb6WG2a2+5+jNJ0DofqKrxWmmUfOKyHtAVo/gOesjF0qevy+IKm4FNZoaf1i8fZCbHml1N7/w==";
      };
    };
  };

  # Base.nix enables NetworkManager.
  # We just set interface specifics here.
  networking = {
    interfaces.ens18.mtu = 1400;
    firewall = {
      enable = true;
      allowedTCPPorts = [8096];
      # Hermes webhook listener for alert-bridge/RCA pipeline.
      # Port 8644 is NOT in allowedTCPPorts — it is opened only for doc2 on
      # LAN and for fleet nodes over Tailscale. Direct negative alert hooks
      # use this path first; direct Gotify is fallback-only.
      extraCommands = ''
        iptables -A nixos-fw -p tcp --dport 8644 -s 192.168.1.35 -j nixos-fw-accept
        iptables -A nixos-fw -p tcp --dport 8644 -s 100.64.0.0/10 -j nixos-fw-accept
        iptables -A nixos-fw -p tcp --dport 8644 -j DROP
      '';
    };
  };

  boot = {
    # Track the newest kernel carried by nixpkgs-unstable rather than the
    # package set's conservative default kernel.
    kernelPackages = pkgs.linuxPackages_latest;

    # Crash text that does not depend on the dying guest (2026-10-24: netconsole
    # and pstore both missed the main-kernel panic). ttyS0 is a QEMU file
    # chardev on prom (/var/log/doc1-serial.log, VM 104 `args:`); tty0 stays
    # last so it remains /dev/console. crash_kexec_post_notifiers was dropped
    # 2026-11-10: on the 2026-11-09 panic it ran an EFI pstore write from a
    # double-fault context before kexec, and the guest hung there for 9h with
    # no capture kernel. Serial already carries the full main-kernel text.
    # See docs/wiki/infrastructure/fleet-crash-capture.md.
    kernelParams = [
      "console=ttyS0,115200"
      "console=tty0"
    ];
    # Merges with the module's list: the capture kernel prints to serial too.
    crashDump.kernelParams = ["console=ttyS0,115200"];

    kernel.sysctl = {
      # Allow rootless containers to use ping (required by smokeping/fping).
      "net.ipv4.ping_group_range" = "0 2147483647";
    };
  };

  # VM Specifics
  services.qemuGuest.enable = true;

  # Workloads
  virtualisation.docker = {
    enable = false;
    liveRestore = false;
  };

  # ADD ONLY HOST SPECIFIC GROUPS
  users.users.abl030 = {
    extraGroups = ["libvirtd" "vboxusers"];
    # Keep user@.service running with zero sessions so the tmux server below
    # (which lives IN user@.service, not a login-session scope) survives a FULL
    # disconnect. NB: a tmux started by hand from a shell does NOT "escape" into
    # the user manager — it stays in that login's session-<n>.scope, so linger
    # ALONE does not save it. base.nix's StopIdleSessionSec=55min idle-stop
    # force-stops that scope and takes the in-scope server down with it
    # (KillUserProcesses=false only guards the graceful-logout path, NOT an
    # explicit session stop). The systemd.user.services.tmux unit below is what
    # actually puts the server in user@.service so linger protects it. Was set
    # imperatively (loginctl enable-linger); made declarative here. Interactive
    # host only (doc1/framework/epi).
    linger = true;
  };

  # Durable tmux server: born inside user@1000.service (NOT a login-session
  # scope), so base.nix's StopIdleSessionSec=55min idle-stop can't reap it and,
  # with linger above, it persists across full disconnects and reboots. doc1 ONLY
  # — it's the bastion attached to from the phone (Termux), where idling is
  # guaranteed: locking the phone used to leave the server in the SSH session's
  # scope and the 55-min reaper killed it ("[server exited]"). Uses the same
  # socket the interactive shells do (TMUX_TMPDIR=/run/user/1000, i.e. %t for a
  # user unit -> /run/user/1000/tmux-1000/default), so plain `tmux attach` finds
  # it. After deploy the existing in-scope server keeps the socket until it dies;
  # a reboot (or one `systemctl --user restart tmux` after killing the old
  # server) hands the socket to this unit. Full mechanics + diagnosis:
  # docs/wiki/infrastructure/tmux-durable-idle-reap.md.
  systemd.user.services.tmux = {
    description = "Durable tmux server (user@.service-scoped; survives idle-session reap)";
    wantedBy = ["default.target"];
    # A config switch must not restart the server: any store-path change in the
    # unit (tmux, coreutils, systemd bump) made switch-to-configuration stop and
    # restart it, killing every pane (2026-10-15 nightly upgrade). The new unit
    # definition takes effect at the next reboot instead.
    restartIfChanged = false;
    serviceConfig = {
      Type = "forking";
      Environment = "TMUX_TMPDIR=%t";
      ExecStart = "${pkgs.tmux}/bin/tmux new-session -d -s 0";
      ExecStop = "${pkgs.tmux}/bin/tmux kill-server";
      Restart = "on-failure";
    };
  };

  # The tmux unit above survives the idle reaper but NOT its own container:
  # everything in user@1000.service dies with the manager. On 2026-08-22 the
  # manager took an unattributed SIGKILL and the durable server, every claude
  # process and hermes went with it — the journal proved it was neither the idle
  # reaper nor the OOM killer, but PID 1 never records who signalled it. Arm the
  # audit trail so the next occurrence names its sender. doc1 only: this is the
  # host that actually hit it, and the interactive one worth the audit volume.
  homelab.killTrace = {
    enable = true;
    watchedUnits = ["user@1000.service"];
  };

  # Keep GitHub as a read-only mirror/fallback of the Forgejo write root (#235).
  # Forgejo's built-in push-mirror API would require storing a GitHub PAT there;
  # this uses a repo-scoped GitHub deploy key on doc1 instead. The mirror prunes
  # GitHub branches/tags that no longer exist on Forgejo so stale pre-cutover
  # branches do not masquerade as current source-of-truth state.
  systemd.services.github-nixosconfig-mirror = {
    description = "Mirror Forgejo nixosconfig to GitHub";
    wants = ["network-online.target"];
    after = ["network-online.target"];
    path = [pkgs.git pkgs.openssh pkgs.coreutils];
    script = ''
      set -euo pipefail
      state=/var/lib/github-nixosconfig-mirror
      repo="$state/nixosconfig.git"
      key=${config.sops.secrets."github/nixosconfig-mirror-deploy-key".path}

      mkdir -p "$state"
      chmod 700 "$state"

      if [ ! -d "$repo/objects" ]; then
        rm -rf "$repo"
        git clone --mirror https://git.ablz.au/abl030/nixosconfig.git "$repo"
      else
        git -C "$repo" remote set-url origin https://git.ablz.au/abl030/nixosconfig.git
        git -C "$repo" fetch --prune origin '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*'
      fi

      export GIT_SSH_COMMAND="ssh -i $key -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$state/known_hosts"
      git -C "$repo" push --prune git@github.com:abl030/nixosconfig.git \
        '+refs/heads/*:refs/heads/*' \
        '+refs/tags/*:refs/tags/*'
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "abl030";
      Group = "users";
      StateDirectory = "github-nixosconfig-mirror";
      StateDirectoryMode = "0700";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = "read-only";
      ProtectSystem = "strict";
      ReadWritePaths = ["/var/lib/github-nixosconfig-mirror"];
    };
  };

  systemd.timers.github-nixosconfig-mirror = {
    description = "Periodic Forgejo→GitHub nixosconfig mirror";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "5min";
      Persistent = true;
    };
  };

  environment.systemPackages = lib.mkOrder 3000 (with pkgs; [
    butane
    hermes-agent
  ]);

  # NOTE: doc1 is the bastion (homelab.fleetDeploy.role = "bastion") →
  # `wheelNeedsPassword = false`, so abl030 already has GLOBAL passwordless sudo
  # and this allowlist is currently redundant. It's kept as the *explicit
  # deploy/debug allowlist* — the set we'd keep NOPASSWD if doc1 were ever
  # flipped to password-required (role = "locked"). The
  # unbounded `cat` and `rm` primitives were removed 2026-06-19 (#232): they let
  # any abl030-context process read the fleet key / delete audit logs with no
  # auth, and `cat`/`rm` are NOT something the deploy/debug path needs as a
  # blanket grant. (doc1 staying globally passwordless is the accepted
  # bastion/automation-host posture — same risk profile as the nightly agent.)
  security.sudo.extraRules = lib.mkAfter [
    {
      users = ["abl030"];
      commands = [
        {
          command = "/run/current-system/sw/bin/nixos-rebuild";
          options = ["NOPASSWD"];
        }
        {
          command = "/run/current-system/sw/bin/systemctl";
          options = ["NOPASSWD"];
        }
        {
          command = "/run/current-system/sw/bin/journalctl";
          options = ["NOPASSWD"];
        }
      ];
    }
  ];

  fileSystems = {
    "/" = {
      device = "/dev/disk/by-label/nixos";
      fsType = "ext4";
    };
    "/boot" = {
      device = "/dev/disk/by-label/BOOT";
      fsType = "vfat";
    };
    # Virtiofs mount — persistent service state on ZFS on the Proxmox host
    "/mnt/virtio" = {
      device = "containers";
      fsType = "virtiofs";
      options = ["rw" "relatime"];
    };
    # The Nix store on its own disk (scsi2 on prom, left out of the nightly VM
    # backup): it is also the fleet's binary cache and can all be rebuilt. No
    # noatime: the mirror prune on this disk goes by access time. A restore of
    # doc1 from backup has to refill this disk before it boots:
    # docs/wiki/infrastructure/doc1-root-disk.md, "Third disk".
    "/nix" = {
      device = "/dev/disk/by-label/nix";
      fsType = "xfs";
      options = ["relatime"];
      neededForBoot = true;
    };
    # Test rigs on their own disk (scsi1, on prom's Test pool): XFS, because its
    # reflinks make a rig reset instant and a new rig almost free.
    # docs/wiki/infrastructure/doc1-root-disk.md, "Second disk".
    "/home/abl030/cullen-ezy" = {
      device = "/dev/disk/by-label/ezy";
      fsType = "xfs";
      options = ["noatime" "nodev" "nosuid" "nofail" "x-systemd.device-timeout=15s"];
    };
    # The family-history source archive on its own disk (scsi3, on prom's NVMe
    # pool, left out of the nightly VM backup: tower gets a copy every night,
    # homelab.services.familyArchive.mirror). nofail: doc1 boots without it,
    # and the bare mount point is root's, so nothing lands on the root disk.
    # docs/wiki/infrastructure/doc1-root-disk.md, "Fourth disk".
    "/mnt/family-archive" = {
      device = "/dev/disk/by-label/famarchive";
      fsType = "xfs";
      options = ["noatime" "nodev" "nosuid" "noexec" "nofail" "x-systemd.device-timeout=15s"];
    };
    # Rebuildable map tiles, imagery and caches on their own disk (scsi4, on
    # prom's Test pool, left out of the nightly VM backup): about 225 GB and 15
    # million files that were re-sent to the backup server after every imagery
    # run. The originals are on tower. Every old path is a symlink (scratchLinks).
    # docs/wiki/infrastructure/doc1-root-disk.md, "Fifth disk".
    ${agentScratch} = {
      device = "/dev/disk/by-label/agentscratch";
      fsType = "xfs";
      options = ["noatime" "nodev" "nosuid" "nofail" "x-systemd.device-timeout=15s"];
    };
  };

  systemd.tmpfiles.rules =
    [
      "d /mnt/virtio 0755 root root - -"
      # Agents' TMPDIR (claude-clean-bash); emptied like /tmp.
      "d ${agentScratch}/tmp 1777 root root 10d -"
    ]
    # L, never L+: L leaves an existing folder alone, L+ would delete it.
    ++ lib.mapAttrsToList (name: path: "L ${path} - abl030 users - ${agentScratch}/${name}") scratchLinks;

  # nofail mounts are not ordered before nginx, and nginx keeps whatever folder
  # it found at start. Wants, not Requires: without the disk only the maps go.
  systemd.services.nginx.unitConfig.WantsMountsFor = [agentScratch];

  system.stateVersion = "24.05";
}
