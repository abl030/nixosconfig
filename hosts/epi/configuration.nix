{
  config,
  lib,
  pkgs,
  ...
}: {
  imports = [
    ./hardware-configuration.nix
    ./airvpn.nix
    ../common/desktop.nix # Includes Printing, Fonts, Spotify
    ../common/realtime-audio.nix # Moonlight audio-thread rtprio (anti-stutter)
  ];

  # --- INCEPTION MODE: VM Specialisation ---
  specialisation = {
    vm.configuration = {
      system.nixos.tags = ["vm"];
      services.qemuGuest.enable = true;
      system.activationScripts.update-bootloader = ''
        echo "Updating Virtual EFI Bootloader..."
        /nix/var/nix/profiles/system/bin/switch-to-configuration boot
      '';
    };
  };

  homelab = {
    # Firefox extension "unlock with biometrics" -> desktop app -> polkit,
    # where the YubiKey Bio's own fingerprint (FIDO2 UV) or the password
    # satisfies it. Proven on framework first. See
    # docs/wiki/services/bitwarden-yubikey-unlock.md
    bitwardenDesktop = {
      enable = true;
      yubikeyUnlock.enable = true;
    };
    gpu.intel.enable = true;
    mounts.nfs.enable = true;
    mounts.nfsMusic.enable = true; # prom ZFS-direct NFS over LAN
    # Dedicated magazine archive share — marker-convert reads PDFs + writes
    # EPUBs here. rw, automount (epi suspends / is WOL-woken), LAN.
    mounts.magazines = {
      enable = true;
      automount = true;
    };
    rdpInhibitor.enable = true;
    ssh = {
      enable = true;
      inhibitors.enable = true;
    };
    hyprland.enable = false; # Kept available, just disabled
    sunshine.enable = true;
    vnc = {
      enable = true;
      secure = true;
      openFirewall = false;
    };
    tailscale = {
      enable = true;
      tpmOverride = true;
      # Roaming workstation, not a service host: let tailscaled manage netfilter
      # (blanket-accept the tailnet) so sunshine/vnc/etc. stay reachable without
      # per-port pinholes. Servers default to "off" (nixos-fw gates the tailnet).
      netfilterMode = "on";
    };
    nixCaches = {
      enable = true;
      profile = "internal";
    };
    update = {
      enable = true;
      collectGarbage = false;
      trim = true;

      # Graphical workstation: a nightly rebuild done while logged in returns
      # switch-to-configuration exit 4 (live GNOME --user units can't restart)
      # even though the system switched — don't page for that. See update.nix.
      tolerateUserUnitFailure = true;
    };

    # Magazine PDF->EPUB conversion "last mile". Triggered by doc2's
    # gwm-archiver after a new download (WOL + SSH), weekly RTC-wake safety
    # net. See docs/wiki/services/magazine-epub-pipeline.md.
    services.marker-convert.enable = true;
  };

  boot = {
    kernelPackages = pkgs.linuxPackages_latest;
    kernelParams = [
      "i915.force_probe=56a6"
      "i915.enable_guc=3"
      "nvme_core.default_ps_max_latency_us=0"
      # Connector names must match what the display is actually plugged into.
      # The trailing `e` force-enables the connector, so pointing one of these
      # at an empty port does not fail quietly — it fabricates a phantom
      # 640x480 "Unknown Display" with no EDID that GNOME then lays out
      # alongside the real screens. That is what `video=DP-3:...e` was doing
      # from 2026-09-07, after the 32" moved to DP-1.
      # Cross-check with: for c in /sys/class/drm/card1-*/; do
      #   echo "$c $(cat $c/status)"; done   and an EDID read per connector.
      "video=HDMI-A-2:1920x1080@75e"
      "video=DP-1:2560x1440@144e"
      "video=HDMI-A-3:1920x1080@60e"
    ];
    blacklistedKernelModules = ["xe"];
    initrd.kernelModules = ["i915"];

    # Motherboard fan/temp telemetry. The B450 I AORUS PRO WIFI carries two ITE
    # Super I/O chips and the in-tree it87 rejects the primary one --
    # "it87: Unsupported chip (DEVID=0x8686)" -- which is the IT8686E that owns
    # CPU_FAN. Result: lm-sensors reports no motherboard fan at all, so a
    # stalled CPU fan cooks the machine silently (2026-09-07: 105.9 C under
    # load before anyone noticed). The out-of-tree driver knows it8686.
    #
    # ignore_resource_conflict is required because the IT8686E's environment
    # controller sits at I/O 0x0a40, which the DSDT reserves as PNP0C02
    # motherboard resources; the driver refuses to attach otherwise.
    # See docs/wiki/infrastructure/epi-thermals.md.
    #
    # Install it under updates/ rather than kernel/drivers/hwmon: since nixpkgs
    # moved it87 to the kernel's modules_install (Dec 2026) it lands as
    # it87.ko.xz at exactly the in-tree module's path and the modules tree
    # refuses to build. depmod searches updates/ first, so ours wins.
    extraModulePackages = [
      (config.boot.kernelPackages.it87.overrideAttrs (old: {
        makeFlags =
          builtins.filter (f: !(lib.hasPrefix "INSTALL_MOD_DIR=" f)) old.makeFlags
          ++ ["INSTALL_MOD_DIR=updates"];
      }))
    ];
    kernelModules = ["it87"];
    extraModprobeConfig = ''
      options it87 ignore_resource_conflict=1
    '';

    loader.systemd-boot.enable = true;
    loader.efi.canTouchEfiVariables = true;
  };

  hardware = {
    enableRedistributableFirmware = true;
    bluetooth.enable = true;
    graphics.enable = true;
    logitech.wireless = {
      enable = true;
      enableGraphical = true;
    };
  };

  networking = {
    hostName = "epimetheus";
    networkmanager.enable = true;
    firewall = {
      allowedTCPPorts = [3389 3390];
      allowedUDPPorts = [5140];
    };
  };

  services = {
    udev.extraRules = ''
      SUBSYSTEM=="usb", ATTRS{idVendor}=="8087", ATTRS{idProduct}=="0025", ATTR{authorized}="0"
    '';
    fstrim.enable = true;

    # Audio
    pulseaudio.enable = false;
    pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
    };

    qemuGuest.enable = true;

    # GNOME Desktop + GDM (swapped from Hyprland/SDDM)
    xserver.enable = true;
    displayManager.gdm.enable = true;
    desktopManager.gnome.enable = true;

    # Use our plain 1h-TTL ssh-agent (homelab.ssh.localAgent) instead of
    # GNOME's session-long gcr-ssh-agent. Only the SSH agent component is
    # disabled — gnome-keyring's secret service is unaffected.
    gnome.gcr-ssh-agent.enable = false;

    # Autologin deliberately OFF (2026-09-08). It made physical access a
    # single factor: power on, get a live session with a gnome-keyring already
    # unlocked and an ssh-agent that can reach the doc1 bastion. GDM asking for
    # a password is the only thing standing between "someone is alone with this
    # box" and the fleet.
    displayManager.autoLogin.enable = false;

    # Hyprland/SDDM xrandr setup (kept for swap-back)
    # xserver.displayManager.setupCommands = ''
    #   ${pkgs.xorg.xrandr}/bin/xrandr --auto
    #   ${pkgs.xorg.xrandr}/bin/xrandr --output HDMI-2 --mode 1920x1080 --rotate right --pos 0x0
    #   ${pkgs.xorg.xrandr}/bin/xrandr --output DP-1 --mode 2560x1440 --primary --pos 1080x0
    #   ${pkgs.xorg.xrandr}/bin/xrandr --output HDMI-3 --mode 1920x1080 --pos 3640x0
    # '';
  };

  virtualisation.docker.enable = false;
  virtualisation.docker.liveRestore = false;

  # GDM auto-login workaround: prevent race with getty on tty1
  systemd.services = {
    "getty@tty1".enable = false;
    "autovt@tty1".enable = false;
    "gnome-remote-desktop".wantedBy = ["graphical.target"];
  };
  security.rtkit.enable = true;

  # Do NOT let base.nix's #232 idle-stop (StopIdleSessionSec = 55min) apply here.
  # It is an SSH-session hardening for the SERVERS, but it stops ANY idle logind
  # session — on this GNOME/Wayland desktop it KILLS the whole session after 55min
  # idle (SIGTERM to gnome-session + every app), so a "suspend → unlock" is really
  # session-death → fresh GDM login with all windows gone. epi is an interactive
  # workstation, not the SSH-hardening target; the screen still locks. See
  # base.nix and docs/wiki/infrastructure/fleet-deploy-and-sibling-lockdown.md.
  services.logind.settings.Login.StopIdleSessionSec = "infinity";

  # The G502 X Plus (046D:4099, Lightspeed) wakes from suspend with its HIRES_WHEEL
  # (0x2121) mode reset to low-res while the kernel still scales by the 8x
  # multiplier, so every notch scrolls 1/8 as far. The receiver never disconnects,
  # so hid-logitech-hidpp never re-sends the mode. Rebinding re-runs its probe,
  # which restores hi-res. See docs/wiki/infrastructure/epi-g502-hires-wheel-resume.md.
  powerManagement.resumeCommands = ''
    sleep 2
    for dev in /sys/bus/hid/drivers/logitech-hidpp-device/0003:046D:4099.*; do
      [ -e "$dev" ] || continue
      id=''${dev##*/}
      echo "$id" > /sys/bus/hid/drivers/logitech-hidpp-device/unbind || true
      echo "$id" > /sys/bus/hid/drivers/logitech-hidpp-device/bind || true
    done
  '';

  users.users.abl030 = {
    extraGroups = ["libvirtd" "vboxusers" "dialout"];
    # Keep user@.service alive with no sessions so a detached tmux/mosh survives
    # a full disconnect (not just the base.nix #232 55-min idle-stop). Without
    # linger, closing the last connection stops user@.service and kills the
    # scope-escaped server. Interactive host. (Mirrors doc1/framework.)
    linger = true;
  };

  # forgejo#2 Phase 4: passwordless `nixos-rebuild` REMOVED. It was a passwordless
  # root pivot (rebuild → a config with a setuid shell), the same class we closed
  # on doc2/igpu. This is an interactive workstation — abl030 has a password, so
  # deploy/admin is interactive `sudo` (you're at the keyboard), and fleet-wide
  # changes also converge via the nightly nixos-upgrade timer (runs as root, no
  # sudo). A popped abl030/service can no longer rebuild-to-root without the
  # password. See docs/wiki/infrastructure/fleet-deploy-and-sibling-lockdown.md.

  # !! TEMPORARY (2026-07-01) — REVERT AFTER USE !!
  # Full passwordless sudo for abl030 so the doc1 agent can drive the USB-floppy
  # recovery hands-off (imaging a raw block device with ddrescue needs root, and
  # the agent's SSH session can't type a password). This deliberately REVERSES
  # the forgejo#2 Phase 4 hardening documented directly above — it is a temporary
  # break-glass for recovering the grandad-memoirs floppy, mirroring the framework
  # MT7922 debug precedent. Remove this block (and the ddrescue/mtools packages
  # below) once the floppy is imaged. mkAfter → renders last → wins (sudoers is
  # last-match). Same shape as hosts/servarr/configuration.nix.
  security.sudo.extraRules = lib.mkAfter [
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

  environment.systemPackages = lib.mkOrder 3000 (with pkgs; [
    # TEMPORARY (2026-07-01) — floppy recovery; remove with the sudo block above.
    ddrescue # GNU ddrescue: image the failing floppy read-only w/ a mapfile
    mtools # mdir/mcopy: read the FAT12 image without mounting the physical disk
    gnome-remote-desktop
    kdiskmark
    # Morrowind via OpenMW (open-source engine reimplementation) + portmod, a
    # CLI mod manager (used to install Tamriel Rebuilt, the mainland expansion).
    # OpenMW ships NO copyrighted assets — the game DATA files come from the
    # Steam copy enabled below. Runtime setup (wizard + TR) is a one-time at-the-
    # keyboard step; see the OpenMW/Tamriel-Rebuilt runbook handed off in chat.
    openmw # engine + openmw-launcher + openmw-wizard + openmw-navmeshtool
    portmod # `portmod openmw merge tamriel-rebuilt` (+ Tamriel_Data) on first run
  ]);

  # Steam — only needed to DOWNLOAD Morrowind's data files (buy the GOTY edition;
  # it bundles Tribunal + Bloodmoon). OpenMW then plays them natively, no Proton
  # at runtime. Unfree is already allowed fleet-wide via profiles/base.nix.
  programs.steam.enable = true;

  programs.firefox.enable = true;

  system.stateVersion = "24.05";
}
