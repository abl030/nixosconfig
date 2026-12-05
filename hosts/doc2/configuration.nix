{
  inputs,
  lib,
  pkgs,
  ...
}: {
  imports = [
    inputs.disko.nixosModules.disko
    ./disko.nix
    ./hardware-configuration.nix
    ./slskd-microvm.nix
    ./family-public-microvm.nix
    ./family-public-metrics.nix
    ../../modules/nixos/lib/kaslr-fingerprint.nix
  ];

  boot = {
    # Match template 9003 bootloader (seabios + GRUB)
    loader = {
      systemd-boot.enable = false;
      efi.canTouchEfiVariables = false;
      grub = {
        enable = true;
        devices = ["nodev"];
      };
    };
    supportedFilesystems = ["zfs"];
    # pfsensebackup pool REMOVED 2026-09-11 (forgejo#218) — the replica lives
    # on prom now, where the kopia LXC can read it. Nothing imports it here.
    # A kernel panic must not leave this service appliance frozen indefinitely.
    # The independent doc1 watchdog still captures the console before resetting
    # failures that do not reach the kernel's own reboot path.
    #
    # ttyS0 is a QEMU file chardev on prom (/var/log/doc2-serial.log, VM 114
    # `args:`), crash text that does not depend on the dying guest; tty0 stays
    # last so it remains /dev/console. No crash_kexec_post_notifiers here:
    # SeaBIOS means no EFI pstore backend for it to write to.
    # See docs/wiki/infrastructure/fleet-crash-capture.md.
    kernelParams = [
      "panic=30"
      "console=ttyS0,115200"
      "console=tty0"
    ];
    # Merges with crash-capture's list: the capture kernel prints to serial too.
    crashDump.kernelParams = ["console=ttyS0,115200"];
  };

  # Kernel printk streaming now comes from homelab.crashCapture, which generalises
  # this host's 2026-07-22 sender to the whole fleet — doc1 had no sender of its
  # own, which is why its 2026-07-24 panic frames were lost (#51).
  #
  # Collector is prom, not doc1. On 2026-07-24 doc1 panicked and doc2 wedged in
  # the same window, so pointing doc2's kernel log at doc1 loses exactly the
  # records worth having. prom is the hypervisor and its journal was pristine
  # throughout. Note doc1 also hosts the doc2Recovery watchdog, so a doc1 outage
  # takes out doc2's capture path twice over; the prom-side collector removes one
  # of those dependencies.
  # See docs/wiki/infrastructure/doc2-kernel-panic-2026-07-22.md and
  # docs/wiki/infrastructure/fleet-crash-capture.md.
  homelab.crashCapture = {
    netconsole = {
      collectorAddress = "192.168.1.12";
      collectorMac = "9c:6b:00:95:f5:51";
      # Dedicated prom receiver. UDP/6666 belongs to the issue-51 lab receiver;
      # sharing it hid the 2026-08-03 panic in vm951-netconsole.log.
      collectorPort = 6667;
    };

    # The 2026-08-03 double fault destroyed the initiating stack before the
    # terminal panic reached netconsole. Preserve the dead kernel so crash(8)
    # can inspect the first fault rather than only its recursive aftermath.
    kdump = {
      enable = true;
      # 512M left doc1's 2026-10-24 capture kernel ~170M usable; 768M passed
      # doc1's end-to-end test on 2026-10-25.
      reservedMemory = "768M";
    };
  };

  # Include tasks, memory, timers, locks, ftrace and all-CPU backtraces in any
  # panic that still has enough kernel state to print them. kdump remains the
  # primary path when the text trace itself is damaged.
  boot.kernel.sysctl."kernel.panic_print" = 63;

  homelab = {
    ssh = {
      enable = true;
      secure = true;
    };
    # forgejo#2: LOCKED by default (homelab.fleetDeploy.role defaults to
    # "locked") — accepts the doc1 bastion's forced-command deploy trigger
    # (polkit-scoped to start ONLY nixos-upgrade.service) AND keeps the narrow
    # read-only/deploy-hygiene NOPASSWD allowlist, with no passwordless sudo.
    # Nothing to set here; the default IS the doc2 model.
    tailscale.enable = true;

    # tainsh.ablz.au (Rosie Tainsh's family) on the familypub guest: its own
    # nginx server and tunnel ingress. Live from 2026-11-08 at the user's word.
    familyPublic.tainsh.enable = true;

    # LGTM observability stack — migrated from igpu per #208.
    # Also receive syslog (pfSense, tower) on 1514/udp+tcp.
    loki = {
      syslogReceiver = {
        enable = true;
        sources = [
          {
            ip = "192.168.1.1";
            label = "pfsense";
          }
        ];
      };
      pfsenseExporter.enable = true;
      # Scrape Mimir's own metrics so we can alert on it silently failing to
      # write. It did exactly that for 12 days from 2026-08-26: the 3.1.4 ->
      # 3.2.0 bump started writing a sha256sum xattr on every uploaded object,
      # /mnt/virtio (virtiofs) had xattrs disabled, every write returned
      # EOPNOTSUPP, and nothing noticed because /ready returns 200 throughout.
      # Kept to a handful of names — Mimir's full surface is ~4200 series.
      extraScrapeTargets = [
        {
          job = "mimir";
          address = "localhost:9009";
          instance = "doc2";
          keepMetricsRegex = "cortex_bucket_index_last_successful_update_timestamp_seconds|cortex_ingester_shipper_upload_failures_total|cortex_ingester_shipper_last_successful_upload_timestamp_seconds|cortex_compactor_runs_completed_total|cortex_compactor_runs_failed_total";
        }
      ];
      ntopngExporter = {
        # Disabled 2026-06-25: ntopng was turned off on pfSense, so the exporter
        # had nothing to scrape and was crash-looping (status=2/INVALIDARGUMENT,
        # ~140 restarts, spamming "ntopng Exporter DOWN"). Re-enable when ntopng
        # is running on pfSense again.
        enable = false;
        # Must stay in sync with pfSense's MV_VPN_IPS alias — consumed by the
        # custom ntopng client-traffic dashboard to tag VPN-routed LAN hosts.
        # The pfsense subagent is contractually obliged to update this list
        # (and flag a rebuild) whenever MV_VPN_IPS changes. See
        # .claude/agents/pfsense.md front-matter and
        # docs/wiki/services/lgtm-stack.md §"VPN-routed IP sync contract".
        vpnClientIPs = [
          # 192.168.1.4 = servarr (*arr stack). Re-added to MV_VPN_IPS 2026-06-28 so
          # its Prowlarr indexer / Cloudflare-solver egress exits via AirVPN (USA preferred) and
          # not the home WAN IP — which 1337x.to banned. servarr→qbt .20.2:8080 is
          # carved out by a pfSense floating bypass rule so the qbt WebUI stays direct.
          # (.4 was the decommissioned downloader2 before; removed 2026-06-23 at the
          # servarr .4 cutover, restored now.)
          "192.168.1.4" # servarr (*arr) — VPN egress, 1337x.to ban dodge (2026-06-28)
          "192.168.1.15"
          "192.168.1.17" # tower nzbget (ipvlan on br0)
          "192.168.1.18" # tower nzbhydra2 (ipvlan on br0)
          "192.168.1.24"
          "192.168.1.34"
          "192.168.1.36" # doc2-vpn (2nd NIC — yt-dlp rescue egress)
          "192.168.1.118"
        ];
      };
    };

    # NFS for Immich media — same writable mount as doc1
    mounts.nfsLocal.enable = true;

    # Dedicated single-disk magazine archive share (escapes the /mnt/data
    # shfs-union ESTALE). Static + rw: doc2 runs gwm-archiver (write),
    # komga/komga-sync (read) and kopia (read for backup) against it.
    mounts.magazines.enable = true;

    nixCaches = {
      enable = true;
      profile = "internal";
    };

    # Unattended appliance — auto-update and reboot
    update = {
      enable = true;
      collectGarbage = true;
      trim = true;
      rebootOnKernelUpdate = true;
      updateDates = "04:00";
      gcDates = "04:30";
    };

    # Rootful podman for OCI containers, native NixOS services for the rest.
    # Syncthing is deliberately isolated from the fleet conversation-archive
    # mesh: it serves only the scanner drop directory to the Cullen laptop over
    # one direct Tailscale connection.
    syncthing = {
      enable = true;
      isolated = true;
      guiAddress = "127.0.0.1:8384";
      openDefaultPorts = false;
      openTailscaleGui = false;
      openTailscaleDataPort = true;
      requiredMountsFor = ["/mnt/data"];
      extraDevices.work-laptop = {
        id = "JKM5WVM-LHKKORH-6URSCJK-W3A2UMO-6JMZTDR-PI6Z7HF-KOUHJY3-M6MKKAX";
        name = "work-laptop";
      };
      # Andy's phone (Syncthing-Fork). Delivers car voice recordings for
      # homelab.services.voiceDiary. Announce/relays are off on this instance,
      # so the phone dials doc2 explicitly at tcp://100.87.177.120:22000 over
      # the tailnet; doc2 never initiates.
      extraDevices.phone = {
        id = "TMJNBBK-BKWLK2T-QGKMH2M-3VIM2TK-PGIEST7-GEZKIZH-DEKCKFL-MM7JRAZ";
        name = "phone";
      };
      extraFolders.meg-andy-scans = {
        id = "meg-andy-scans";
        path = "/mnt/data/Life/Meg and Andy/Scans";
        devices = ["work-laptop"];
        type = "sendreceive";
      };
      # RECEIVE-ONLY IS A DATA-SAFETY REQUIREMENT, NOT A PREFERENCE — but be
      # clear about which direction it protects. This folder is transient
      # staging that mirrors the phone: deletions arriving FROM the phone are
      # expected to remove files here, and the durable copy is the pair
      # voice-diary writes into the Diary Inbox. What receive-only prevents is
      # doc2 SENDING its local changes — so a stray cleanup, an ingest bug or a
      # hand-run rm here cannot propagate back and destroy an original on the
      # phone that has not been archived yet. voice-diary additionally binds
      # this path read-only. See docs/wiki/services/voice-diary.md.
      extraFolders.voice-recordings = {
        id = "voice-recordings";
        path = "/mnt/data/Life/Andy/VoiceRecordings";
        devices = ["phone"];
        type = "receiveonly";
      };
      # Phone's Android/media/com.whatsapp/WhatsApp (nightly crypt15 backup +
      # full-resolution Media/) for whatsapp-archive-import. Receive-only: a
      # bug on doc2 can never reach the phone. See whatsapp-archive.md.
      extraFolders.whatsapp-phone = {
        id = "whatsapp-phone";
        path = "/mnt/data/Life/Andy/WhatsApp/phone";
        devices = ["phone"];
        type = "receiveonly";
      };
      options = {
        listenAddresses = ["tcp://0.0.0.0:22000"];
        globalAnnounceEnabled = false;
        localAnnounceEnabled = false;
        relaysEnabled = false;
        natEnabled = false;
      };
    };

    # Services
    services = {
      # Mirror of doc1's doc2Recovery: doc1 cannot watch itself, and its
      # 2026-11-09 panic hung VM 104 for 9h. Pages "doc1 DOWN" at 5 min; at 25
      # min asks prom (forced-command key, VM 104 only) to dump guest memory,
      # NMI, then reset. See modules/nixos/services/doc1-recovery.nix.
      doc1Recovery.enable = true;

      # LGTM observability stack (migrated from igpu per #208).
      # Data on virtiofs so the VM is disposable.
      loki = {
        enable = true;
        dataDir = "/mnt/virtio/loki";
      };
      # Grafana alerting → Gotify (#201). Default rule: alert on
      # unexpected reboots of prom (the canonical case from 2026-02-22).
      alerting = {
        enable = true;
        vpnGatewayAlert.enable = true;
        # epi's CPU fan. It stalled unnoticed until 2026-09-07 because the
        # board's fans were invisible to lm-sensors at all (the in-tree it87
        # rejects its IT8686E); the box sat at Tjmax, throttled to 562 MHz.
        # Now that it87 exports fan1, alert on it actually stopping.
        # Only fans that should be turning belong here — see the option docs
        # and docs/wiki/infrastructure/epi-thermals.md.
        fanStallAlert.fans = [
          {
            host = "epimetheus";
            chip = "platform_it87_2624";
            sensor = "fan1";
            label = "CPU fan";
          }
          # The exhaust fan below the PSU (Forgejo #211). Fitted 2026-09-07,
          # confirmed turning 2026-09-09 at ~1150 rpm once it had a working
          # extension cable. Same chip, second tach channel.
          {
            host = "epimetheus";
            chip = "platform_it87_2624";
            sensor = "fan2";
            label = "exhaust fan";
          }
        ];
      };
      # pfSense ZFS backup chain — doc2 hosts the receiver natively on its
      # own local ZFS pool (pfsensebackup, backed by a zvol passthrough from
      # prom's nvmeprom). syncoid pulls directly from pfSense; sanoid prunes;
      # kopia-mum walks the local mount tree.
      # Full architecture: docs/wiki/infrastructure/pfsense-backup.md
      syncoidPfsense = {
        enable = true;
        # Target moved to prom on 2026-09-11 (forgejo#218). kopia now runs in
        # its own LXC on prom and reads this tree through a bindfs view, so the
        # replica has to be THERE and live — otherwise kopia keeps backing up a
        # frozen copy, which is the silently-stale-source failure this whole
        # migration exists to avoid.
        #
        # doc2 still does the pulling (it holds the pfSense key and the
        # watchdog), it just lands the stream on prom. syncoid accepts only one
        # --sshkey for both ends, so the pfSense key authenticates to prom as
        # well; that account there is receive-only, source-pinned to doc2, and
        # has ZFS rights delegated on this one dataset and nothing else.
        target = "syncoid-recv@192.168.1.12:nvmeprom/backup/pfsense";
        # That account has no sudo by design; its zfs rights come from
        # `zfs allow` on the one dataset instead.
        noPrivilegeElevation = true;
        # The replicated tree no longer exists on doc2, so the status JSON
        # cannot live in it any more. Keep a local copy for journald/debugging
        # and push one to prom, where the watchdog now runs beside the tree.
        mountpoint = "/var/lib/syncoid-pfsense";
        statusPushTarget = "syncoid-recv@192.168.1.12:/nvmeprom/backup/pfsense-status/.syncoid-status.json";
      };
      # Watchdog MOVED to the kopia LXC on 2026-09-11 (forgejo#218). It checks
      # two things — run freshness and a content canary inside the replicated
      # tree — and that tree now lives on prom, so only the CT can see the
      # canary. doc2 pushes its status JSON there after each run; the CT does
      # the checking. Leaving it enabled here would fail on canary-missing
      # forever. See hosts/kopia/configuration-lxc.nix.
      pfsenseBackupWatchdog.enable = false;
      # claude-p summary bridge in front of Gotify. When enabled,
      # alerting.nix automatically points Grafana's webhook at the
      # bridge (127.0.0.1:9876) instead of Gotify, and the bridge
      # forwards a summarised push.
      alertBridge = {
        enable = true;
        # Forward enriched alerts to Hermes on doc1 for automated RCA.
        # The webhook triggers the alert-rca skill which investigates
        # read-only and optionally opens a signed PR to nixosconfig.
        rcaWebhookUrl = "http://192.168.1.29:8644/webhooks/alert-rca";
        rcaWebhookSecret = "alert-bridge-rca";
      };
      immich = {
        enable = true;
        dataDir = "/mnt/virtio/immich";
        # External library for the family-history slide work (2026-10-08):
        # Fynes's scanned slides in "Photos_Do_Not_Import/Dad's Photos"
        # (parent bound: the folder name has a space). The genealogy source
        # archive was a library too until 2026-10-25, when it was removed:
        # its rescans flooded the timeline and its face work went unused.
        readOnlyLibraryPaths = [
          "/mnt/data/Life/Photos_Do_Not_Import"
        ];
      };
      gotify = {
        enable = true;
        dataDir = "/mnt/virtio/gotify";
      };
      ntfy.enable = true;
      tautulli = {
        enable = true;
        dataDir = "/mnt/virtio/tautulli";
      };
      audiobookshelf = {
        enable = true;
        dataDir = "/mnt/virtio/audiobookshelf";
      };
      shelfarr = {
        enable = true;
        dataDir = "/mnt/virtio/shelfarr";
        calibre.enable = true;
      };
      # Parallel LAN-only evaluations; production Shelfarr remains available.
      # docs/wiki/services/book-platform-exploration.md
      chaptarr.enable = true;
      booklore.enable = true;
      bookkeep.enable = true;
      readmeabook.enable = true;
      storyteller.enable = true;
      # Browse the source audiobook library and stream card ZIPs on demand.
      # Splits long files for Yoto without storing prepared copies on NFS.
      yotoShare = {
        enable = true;
        andysMusicDir = "/mnt/virtio/Music/Beets";
      };
      atuin = {
        enable = true;
        dataDir = "/mnt/virtio/atuin";
      };
      beancount.enable = true;
      beets = {
        enable = true;
        manageSharedStorage = true;
      };
      cratedigger = {
        enable = true;
        downloadDir = "/mnt/virtio/music/slskd";
        metadataGate.remoteDiscogsImportHost = "192.168.1.44";
      };
      aliCratedigger.enable = true;
      paperless = {
        enable = true;
        dataDir = "/mnt/virtio/paperless";
      };
      mealie = {
        enable = true;
        dataDir = "/mnt/virtio/mealie";
      };
      stirlingpdf.enable = true;

      # Car voice-diary ingest. Syncthing mirrors the phone's recordings into
      # dropDir (transient staging — deleting on the phone clears it), and this
      # transcribes each new one into a dated audio+transcript pair in the
      # inbox, which is the durable archive, for manual filing into the
      # Zettelkasten diary.
      # See docs/wiki/services/voice-diary.md.
      voiceDiary = {
        enable = true;
        dropDir = "/mnt/data/Life/Andy/VoiceRecordings";
        inboxDir = "/mnt/data/Life/Zet/Projects/Diary/Inbox";
        # Recurring names, to bias whisper. Natural sentences work better than
        # a bare word list. Names this cannot reach (Gerlinde, Dacre) are
        # corrected deterministically in the ingest script instead.
        prompt = "This is Andy's spoken diary. He is a winemaker at Cullen. People he mentions: his wife Meg, his children Harriet, Primrose and Dacre, his colleagues Vanya and Gerlinde, and his friends Stu, Ryan White and Nia. Places: Churchview, Stirlings, Langtons, the LIA.";
      };

      webdav.enable = true;
      smokeping.enable = true;
      uptime-kuma = {
        enable = true;
        dataDir = "/mnt/virtio/uptime-kuma";
      };
      netboot = {
        enable = true;
        dataDir = "/mnt/virtio/netboot";
        # 8080 (the default) collides with UniFi's device-inform port now that
        # the controller lives on doc2 — move netboot's asset HTTP server off it.
        assetsPort = 8070;
      };
      youtarr = {
        enable = true;
        dataDir = "/mnt/virtio/youtarr";
      };
      musicbrainz = {
        enable = false;
        dataDir = "/mnt/virtio/musicbrainz";
        mirrorDir = "/mnt/mirrors/musicbrainz";
      };
      discogs = {
        enable = false;
        mirrorDir = "/mnt/mirrors/discogs";
      };
      overseerr = {
        enable = true;
        dataDir = "/mnt/virtio/overseerr";
      };
      maintainerr = {
        enable = true;
        dataDir = "/mnt/virtio/maintainerr";
      };
      # Jellystat + watchstate live on doc2; jellyfin itself stays on igpu.
      # All three sub-services share the homelab.services.jellyfin module —
      # see modules/nixos/services/jellyfin.nix header.
      jellyfin = {
        jellystat.enable = true;
        watchstate.enable = true;
      };
      domain-monitor.enable = true;
      forgejo.enable = true;
      rtrfm-nowplaying.enable = true;
      gwm-archiver = {
        enable = true;
        # After a new download, WOL epi + trigger its marker-convert unit so
        # the EPUB lands without waiting for the weekly RTC-wake safety net.
        triggerConvert.enable = true;
      };
      komga = {
        enable = true;
        dataDir = "/mnt/virtio/komga";
      };
      komga-sync.enable = true;
      # UniFi Network controller — migrated off the caddy LXC to a standard
      # localProxy/nginx service module. State on portable, kopia-backed
      # virtiofs (was stranded on the LXC's unbacked-up root); UI surfaced via
      # localProxy (https upstream), which also fixes the CSRF/Host login bug.
      unifiController = {
        enable = true;
        dataDir = "/mnt/virtio/unifi";
      };
      # Static MSN history viewer — sandboxed static server behind localProxy.
      msnHistoryViewer.enable = true;
      # Mail archival — replaces Win10 MailStore VM (VMID 102).
      # Two accounts: personal Gmail and work O365 (cullenwines.com.au).
      # Bootstrap procedure (per-account refresh tokens, sops env files):
      #   docs/wiki/services/mailarchive.md
      # Both secrets/hosts/doc2/mailarchive-{work,gmail}.env exist (seeded
      # 2026-06-18), so the fetchers are live.
      mailarchive = {
        enable = true;
        accounts = {
          work = {
            provider = "o365";
            remoteUser = "andy@cullenwines.com.au";
          };
          # Shared Cullen mailbox; andy@ has FullAccess. IMAPed with andy's
          # token (XOAUTH2 user = the shared mailbox), no credential of its own.
          gerlinde = {
            provider = "o365";
            remoteUser = "Gerlinde@cullenwines.com.au";
            tokenAccount = "work";
          };
          # Cullen accounts@ shared mailbox (andy@ FullAccess, AutoMapping off,
          # 2026-11-28) for supplier invoices entered via the Ezy API. Only the
          # A/P working folders (~4.3k items / 1.1 GB of 77k / 16.5 GB): no
          # history, Sent, or Staff and Payroll. Sync Pull + PEEK: read state on
          # the server is never changed, so staff keep their unread markers.
          accounts = {
            provider = "o365";
            remoteUser = "accounts@cullenwines.com.au";
            tokenAccount = "work";
            folderPatterns = [
              "INBOX"
              "INBOX/Accounts Payable/Current Invoices*"
              "INBOX/Accounts Payable/Statements"
            ];
          };
          # Cullen ex-staff shared mailbox mbowles@ (andy@ FullAccess,
          # AutoMapping off, 2026-12-02): full history, 2016-2021. Forwards to
          # andy@ without a copy, so new mail lands in `work`.
          mbowles = {
            provider = "o365";
            remoteUser = "mbowles@cullenwines.com.au";
            tokenAccount = "work";
          };
          # Cullen ex-staff shared mailbox anna@ (andy@ FullAccess, AutoMapping
          # off, 2026-12-04): full history. Forwards to accounts@ without a
          # copy, so new mail lands in `accounts`.
          anna = {
            provider = "o365";
            remoteUser = "anna@cullenwines.com.au";
            tokenAccount = "work";
          };
          gmail = {
            provider = "gmail";
            remoteUser = "abl030@gmail.com";
          };
        };
      };

      # Hybrid (keyword + semantic) search over the mailarchive Maildir.
      # notmuch keyword index + nomic/sqlite-vec embeddings; index on virtiofs
      # (NOT the NFS Maildir); read-only MCP for the doc1 agents only
      # (forced-command SSH). See docs/wiki/services/mailsearch.md.
      mailsearch = {
        enable = true;
        tuiUser = "abl030";
        # Embeddings moved to the igpu iGPU (Vulkan) — CPU embedding of the large
        # backlog was the wall (~7-8s/email). Index + MCP stay here and call igpu
        # over the LAN; the shared vectors.db carries the work over.
        embed = {
          enable = false;
          url = "http://192.168.1.33:18181/v1/embeddings";
          readyUrl = "http://192.168.1.33:18181/health";
        };
      };

      # Receive-only WhatsApp linked device -> SQLite archive + media under
      # /mnt/data/Life/Andy/WhatsApp. Query with `whatsapp-sql`.
      # See docs/wiki/services/whatsapp-archive.md.
      whatsapp-archive = {
        enable = true;
        readers = ["abl030"];
      };

      # kopia MOVED to its own LXC (CT 111, hosts/kopia/) on 2026-09-11.
      #
      # It lived here until a stray kopia process wedged doc2's kernel-update
      # reboot: systemd-shutdown blocked forever on a process it could not reap,
      # which also held /mnt/virtio busy. doc2 carries most services plus the
      # whole LGTM stack AND Gotify, so kopia taking doc2 down also silenced the
      # alert path. Its verify legitimately runs 05:30-12:00 daily against a
      # ~45 Mbit/s offsite link, so any reboot in that window killed it mid-flight.
      #
      # See forgejo#218, hosts/kopia/configuration-lxc.nix, and
      # docs/wiki/services/kopia.md.
    };

    # Per-service tailscale shares — each gets its own dedicated tailscale node
    # (pinhole access: only that service is shared, not the whole VM).
    # Kuma → alert-bridge route (#256). The bridge re-shapes Kuma's raw
    # DOWN body through claude opus and pushes a summarised message to
    # Gotify, same as it already does for Grafana alerts. Existing
    # manually-configured Gotify direct webhook (if any) stays available
    # in Kuma as a non-default fallback that a human can promote in the
    # UI if the bridge itself goes down.
    monitoring.notifications = [
      {
        name = "alert-bridge";
        type = "webhook";
        isDefault = true;
        webhookURL = "http://127.0.0.1:9876/alert";
        webhookContentType = "application/json";
      }
    ];

    # Cullen Wines' PUBLIC website (a client site we don't host). Uptime only —
    # cert/domain expiry is covered separately in domain-monitor.nix. This
    # pre-existed as a hand-made Kuma monitor with maxretries=2, so one slow
    # response on the external site tripped a DOWN→UP flap constantly, and it
    # still carried the legacy direct-Gotify notification (double-paging).
    # Declaring it here adopts that monitor (matched by URL) so the reconciler
    # (a) resets it to the alert-bridge notification ONLY — no more double-ping —
    # and (b) widens maxretries to 10 (~10 min of continuous failure before it
    # pages) so brief upstream blips no longer flap. 2026-07-07.
    monitoring.monitors = [
      {
        name = "Cullen Wines";
        url = "https://cullenwines.com.au";
        maxretries = 10;
      }
      # Home Assistant is not a NixOS flake host (HAOS on prom VM 116), so it
      # had no monitor at all until 2026-08-21. It now auto-updates Core, OS,
      # add-ons and HACS unattended, and this is the only out-of-band signal
      # that an unattended update failed to come back up — the in-band one
      # (the "report versions after restart" automation) cannot fire if HA is
      # the thing that is down. /manifest.json is served by HA itself with no
      # auth, so a 200 proves HA's HTTP stack is up, not just the caddy edge.
      # See docs/wiki/services/home-assistant-auto-update.md.
      {
        name = "Home Assistant";
        url = "https://home.ablz.au/manifest.json";
        maxretries = 3;
      }
    ];

    # See modules/nixos/services/tailscale-share.nix.
    tailscaleShare.overseerr = {
      enable = true;
      fqdn = "overseer.ablz.au";
      upstream = "http://host.docker.internal:5055";
      # Keep sidecar state outside the seerr-owned app data root. A compromised
      # Overseerr process must not be able to rename or replace TS/Caddy state.
      dataDir = "/mnt/virtio/tailscale-share/overseerr";
      hostname = "overseer";
      # Tag-owned interactive enrolment: the original auth key is retired and
      # the hand-tagged user-owned node kept a 180-day key expiry (expired
      # 2026-10-11). Re-enrol with `sudo tailscale-share-login overseerr`.
      tags = ["tag:share"];
      authKeySecret = null;
      # A sharee's tailnet re-addressed this node (100.70.211.50 there, .51
      # here), so the A record alone fails for them. Trial of the AAAA path.
      publishIpv6 = true;
      firewallPorts = [5055];
      monitorName = "Overseerr (Tailnet)";
      monitorPath = "/api/v1/status";
    };

    # Family-history map (doc1, LAN-only family.ablz.au) shared to Dad's
    # tailnet. The sidecar lives here, not on doc1, so the bastion gets no
    # container runtime or auto-updated images; Caddy proxies over the LAN to
    # doc1's existing vhost. See docs/wiki/services/family-map.md.
    tailscaleShare.family-map = {
      enable = true;
      fqdn = "familymap.ablz.au";
      upstream = "https://family.ablz.au";
      upstreamHostHeader = true;
      dataDir = "/mnt/virtio/tailscale-share/family-map";
      hostname = "familymap";
      tags = ["tag:share"];
      authKeySecret = null;
      monitorName = "Family map (Tailnet)";
      monitorPath = "/tiles/manifest.json";
    };

    # Family source archive (doc1, LAN-only sources.ablz.au) for Mum's house.
    # Her OpenWrt router (mumrouter, tag:edge) masquerades her whole LAN onto
    # the tailnet; one ACL grant lets it reach this node and nothing else.
    # IPv4 only: her LAN has no IPv6 path into the tailnet (fw4 masquerades
    # v4 only), so an AAAA record would only stall clients.
    # See docs/wiki/infrastructure/mum-site-gateway.md.
    tailscaleShare.family-sources = {
      enable = true;
      fqdn = "familysources.ablz.au";
      upstream = "https://sources.ablz.au";
      upstreamHostHeader = true;
      dataDir = "/mnt/virtio/tailscale-share/family-sources";
      hostname = "familysources";
      tags = ["tag:share"];
      authKeySecret = null;
      publishIpv6 = false;
      monitorName = "Family sources (Tailnet)";
    };
  };

  # Cratedigger — host-specific app tuning. Everything else lives in the
  # homelab wrapper at modules/nixos/services/cratedigger.nix, which configures
  # the upstream module from the cratedigger flake (inputs.cratedigger-src).
  services.cratedigger.beets.validation.verifiedLosslessTarget = "opus 128";

  # Virtiofs mount — ALL service state lives here
  # This is the whole point: storage decoupled from compute.
  # VM is disposable, data survives on ZFS on the Proxmox host.
  # prom-side virtiofsd fd-exhaustion fix (--inode-file-handles=prefer via a
  # dpkg-divert wrapper) — large tree walks here (e.g. kopia) would otherwise
  # drive virtiofsd to its 1M fd ceiling and ENFILE every service on this mount.
  # See docs/wiki/infrastructure/virtiofsd-fd-exhaustion.md (#267).
  fileSystems."/mnt/virtio" = {
    device = "containers";
    fsType = "virtiofs";
    options = ["rw" "relatime"];
  };

  # Ownership guard for igpu's mergerfs RW metadata branches.
  #
  # These directories belong to the Jellyfin unions on igpu, not to doc2 — but
  # the guard has to live HERE, because doc2 is the only host that can actually
  # repair them. doc2 mounts this virtiofs WITHOUT idmapping, so doc2's root is
  # the hypervisor's root on these paths. igpu is an unprivileged container
  # whose idmap starts at host uid 100000, so once these are reset to host
  # root:root they are outside its map and chown is refused with EPERM there —
  # igpu can maintain correct ownership but never restore it.
  #
  # Twice now (2026-09-10 03:53, 2026-09-11 08:59) all three were reset to
  # root:root 0755 at the exact second doc2 activated a new generation. What
  # does it is STILL UNIDENTIFIED: doc2's own tmpfiles is ruled out by
  # `systemd-tmpfiles --create --dry-run`, which touches /mnt/virtio/Music but
  # never media_metadata. Until that is found this is a repair, not a cure — if
  # the unknown writer runs AFTER tmpfiles during activation it will still win,
  # and the symptom is fuse-mergerfs-music failing its `test -w` ExecStartPre on
  # igpu, leaving the Jellyfin music library an empty directory.
  #
  # 165534 = host uid for container `nobody` (65534 + the 100000 idmap offset),
  # i.e. an owner INSIDE igpu's map. gid 100 (`users`) + setgid is what actually
  # grants the write and matches every directory already below these.
  # `z` adjusts an existing path and never creates one: `d` would create these
  # if the virtiofs mount were late, shadowing the real mount.
  # See docs/wiki/services/jellyfin-mergerfs-metadata-ownership.md
  systemd.tmpfiles.rules = [
    "z /mnt/virtio/media_metadata/Movies 2775 165534 100 -"
    "z /mnt/virtio/media_metadata/TV\\x20Shows 2775 165534 100 -"
    "z /mnt/virtio/media_metadata/Music 2775 165534 100 -"
  ];

  # VM backup archives — read-only NFS mount of tower's VMBackups share.
  # Kopia-mum walks /mnt/backup/vm-backups/{containers,homeassistant} to ship the
  # age-encrypted .tar.gz.age files (written by containers-backup.service on doc1)
  # and HA's nightly backups to mum's Synology.
  # Automount (lazy): only attached when kopia accesses it; nofail so a down tower
  # doesn't block boot or activation.
  #
  # Tower side (2026-08-21): the VMBackups export was `*(rw)` — world-writable to
  # anything that could reach tower's NFS — despite this comment previously claiming
  # it was scoped. It is now genuinely scoped in /boot/config/shares/VMBackups.cfg:
  #   192.168.1.35 ro, 192.168.1.36 ro  (doc2's two NICs, this mount)
  #   192.168.1.25 rw                   (HAOS Supervisor backup mount)
  # Nothing else reaches that share over NFS — doc1's containers-backup and
  # prom-rpool-backup use SSH, and the PBS VM uses virtiofs passthrough.
  # See docs/wiki/services/home-assistant-auto-update.md.
  fileSystems."/mnt/backup/vm-backups" = {
    device = "192.168.1.2:/mnt/user/VMBackups";
    fsType = "nfs";
    options = [
      "x-systemd.automount"
      "noauto"
      "nofail"
      "_netdev"
      "x-systemd.requires=network-online.target"
      "x-systemd.after=network-online.target"
      "x-systemd.mount-timeout=30s"
      "x-systemd.idle-timeout=300"
      "noatime"
      "nfsvers=4.2"
      "ro"
    ];
  };

  # Mirrors virtiofs mount — re-downloadable data (MusicBrainz, etc.), NOT backed up
  fileSystems."/mnt/mirrors" = {
    device = "mirrors";
    fsType = "virtiofs";
    options = ["rw" "relatime"];
  };

  # pfSense ZFS backup — native ZFS on this host.
  #
  # 2026-05-26 cutover: prom previously hosted the replica and exposed it
  # to doc2 via virtiofs and then NFS. Both layers failed to traverse the
  # 12 child ZFS datasets reliably (virtiofsd's --announce-submounts only
  # propagated one child; Linux kernel NFS server can't crossmnt ZFS-on-Linux
  # child datasets with valid file handles even with per-child explicit fsids,
  # see docs.kernel.org/filesystems/nfs/reexport.html). The native answer is
  # to put ZFS on doc2 directly — pool `pfsensebackup` lives on virtio1, a
  # zvol passthrough from prom's nvmeprom. syncoid pulls directly here; the
  # 12 child datasets are real ZFS submounts (kernel ZFS, native traversal).
  #
  # Pool bootstrap (one-off):
  #   sudo zpool create -o ashift=12 -O compression=lz4 -O atime=off \
  #     -O mountpoint=/mnt/backup/pfsense pfsensebackup /dev/disk/by-id/...
  # Then auto-imports on subsequent boots via boot.zfs.extraPools above.
  #
  # Full architecture: docs/wiki/infrastructure/pfsense-backup.md
  # 8-char hex required for ZFS. Stable across rebuilds.
  networking.hostId = "deadbe14";

  # The retired pfsensebackup pool must not have a service override here:
  # without boot.zfs.extraPools it creates an orphan unit with no ExecStart.

  # No tmpfiles rules for virtiofs directories — they already exist on
  # persistent ZFS storage (nvmeprom/containers) shared between VMs.
  # Service modules create their own dirs; re-asserting ownership here
  # risks clobbering permissions on shared storage.

  services = {
    # Immich ML cache on virtiofs
    immich.machine-learning.environment = {
      MACHINE_LEARNING_CACHE_FOLDER = lib.mkForce "/mnt/virtio/immich/ml-cache";
    };

    # QEMU guest agent
    qemuGuest.enable = true;
  };

  # Static IPs — previously set manually, NM would drop them after ~2h
  networking = {
    useDHCP = false;
    # Keep the pre-existing VPN-routed source address for Cratedigger's yt-dlp
    # rescue worker. slskd no longer uses ens19; it is jailed on SLSKD_DMZ.
    iproute2.enable = true;
    localCommands = ''
      for i in $(seq 1 30); do
        main_ip=$(ip -4 addr show ens18 2>/dev/null | grep -oP 'inet \K[0-9.]+' | head -1)
        vpn_ip=$(ip -4 addr show ens19 2>/dev/null | grep -oP 'inet \K[0-9.]+' | head -1)
        [ -n "$main_ip" ] && [ -n "$vpn_ip" ] && break
        sleep 1
      done
      ip route replace 192.168.1.0/24 dev ens18 src "$main_ip" table main
      ip route replace 192.168.1.0/24 dev ens19 src 192.168.1.36 table 100
      ip route replace default via 192.168.1.1 dev ens19 table 100
      ip rule del from 192.168.1.36 table 100 2>/dev/null || true
      ip rule add from 192.168.1.36 table 100 priority 101
    '';
    interfaces = {
      ens18 = {
        ipv4.addresses = [
          {
            address = "192.168.1.35";
            prefixLength = 24;
          }
        ];
      };
      ens19 = {
        ipv4.addresses = [
          {
            address = "192.168.1.36";
            prefixLength = 24;
          }
        ];
      };
    };
    defaultGateway = {
      address = "192.168.1.1";
      interface = "ens18";
    };
    nameservers = ["192.168.1.1"];
    firewall.enable = true;
  };

  # 30GB swapfile — RAM bumped to 30GB on 2026-05-13 after cratedigger +
  # kopia thrashing pushed the previous 16GB swap to 11GB used. Matching swap
  # to RAM gives headroom for parallel import_preview workers without paging
  # death.
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 30 * 1024; # 30 GiB in MiB
    }
  ];

  # Derive age key from SSH host key for SOPS secret decryption
  sops.age = {
    keyFile = "/var/lib/sops-nix/key.txt";
    sshKeyPaths = ["/etc/ssh/ssh_host_ed25519_key"];
  };
  system = {
    activationScripts.sopsAgeKey = {
      deps = ["specialfs"];
      text = ''
        if [ ! -s /var/lib/sops-nix/key.txt ]; then
          install -d -m 0700 /var/lib/sops-nix
          ${pkgs.ssh-to-age}/bin/ssh-to-age -private-key -i /etc/ssh/ssh_host_ed25519_key > /var/lib/sops-nix/key.txt
          chmod 600 /var/lib/sops-nix/key.txt
        fi
      '';
    };
    activationScripts.setupSecrets.deps = lib.mkBefore ["sopsAgeKey"];
    stateVersion = "25.05";
  };

  # Keep the headless operator account's user manager alive between short-lived
  # SSH sessions. Otherwise logind can stop user@1000.service while
  # switch-to-configuration is reloading its units, leaving a stale
  # /run/user/1000/bus socket and making an otherwise successful deployment exit 4.
  users.users.abl030.linger = true;

  # Indexer recovery (2026-06-25): mailsearch-index is a long bootstrap oneshot
  # (hours). `restartIfChanged = false` means a deploy never touches a running
  # instance, so if it wedges on a pathological message the bastion otherwise has
  # no way to clear it short of the 6h start-timeout. Scoped NOPASSWD to restart
  # EXACTLY this one unit (`--no-block` returns immediately; the indexer runs as a
  # dedicated low-priv user, tiny blast radius). Pairs with the per-message guard
  # in nix/pkgs/mailsearch-indexer.nix. doc2-only since mailsearch lives only here.
  security.sudo.extraRules = lib.mkAfter [
    {
      users = ["abl030"];
      commands = [
        {
          command = "/run/current-system/sw/bin/systemctl restart --no-block mailsearch-index.service";
          options = ["NOPASSWD"];
        }
      ];
    }
    # Full passwordless sudo for abl030 on doc2 (2026-06-25, user-requested).
    # Deliberate relaxation of the locked-role posture: the role default is
    # `wheelNeedsPassword = true`, which forced every bastion-driven op into the
    # narrow read-only allowlist above and made routine incident response (e.g.
    # `podman network reload`, restarting arbitrary units) impossible from doc1.
    # This is the sanctioned per-host override documented in CLAUDE.md
    # ("LOCKED-HOST sudo is role-driven, NOT guarded by a flake check" — same
    # `mkAfter` ALL/NOPASSWD pattern already live on hermes). mkAfter renders last
    # so it wins (sudoers = last match), subsuming the scoped rule above.
    #
    # Blast radius: anyone reaching doc2 via the doc1 fleet key now gets root
    # without the password gate. To revert: delete this rule and `fleet-deploy doc2`.
    {
      users = ["abl030"];
      commands = [
        {
          command = "ALL";
          options = ["NOPASSWD"];
        }
      ];
    }
  ];
}
