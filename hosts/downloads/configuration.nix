# downloads: VM on prom that owns the download scratch disk and runs the
# download apps as two caged microVM guests.
#
#   qbt     VLAN 10  qBittorrent            (./qbt.nix)
#   usenet  VLAN 20  NZBGet + NZBHydra2     (./usenet.nix)
#
# The guests' only network is a VLAN each on prom's port-less bridge, where the
# vpngw VM is the sole way out: tunnels only, no LAN. This host carries their
# frames but has no address there. It exports finished files to the importers.
# docs/plans/2026-12-22-001-feat-vpn-gateway-vm-and-nvme-downloads-plan.md
{
  inputs,
  lib,
  modulesPath,
  ...
}: let
  scratch = "/srv/downloads";
  # Radarr/Sonarr (servarr) and the book apps (doc2).
  importers = ["192.168.1.4" "192.168.1.35"];
  zones = {
    torrent = {
      vlan = 10;
      tap = "vm-qbt";
    };
    usenet = {
      vlan = 20;
      tap = "vm-usenet";
    };
  };
in {
  imports = [
    inputs.disko.nixosModules.disko
    inputs.microvm.nixosModules.host
    ./disko.nix
    ./qbt.nix
    ./usenet.nix
    (modulesPath + "/profiles/qemu-guest.nix")
  ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  boot.initrd.availableKernelModules = ["virtio_pci" "virtio_scsi" "sd_mod"];
  boot.kernelModules = ["kvm-amd"];
  services.qemuGuest.enable = true;

  networking = {
    hostName = "downloads";
    networkmanager.enable = false;
    useNetworkd = true;
    useDHCP = false;
    wireless.enable = lib.mkForce false;
    firewall = {
      # NFSv4 for the importers only.
      extraInputRules = "ip saddr { ${lib.concatStringsSep ", " importers} } tcp dport 2049 accept";
    };
    nftables.enable = true;
  };

  # Names pinned to the MACs set on the Proxmox VM.
  systemd.network = lib.mkMerge ([
      {
        enable = true;
        wait-online.extraArgs = ["--interface=lan0"];
        links."10-lan0" = {
          matchConfig.PermanentMACAddress = "02:00:00:00:49:01";
          linkConfig.Name = "lan0";
        };
        links."10-trunk0" = {
          matchConfig.PermanentMACAddress = "02:00:00:00:49:02";
          linkConfig.Name = "trunk0";
        };
        networks."10-lan0" = {
          matchConfig.Name = "lan0";
          address = ["192.168.1.49/24"];
          routes = [{Gateway = "192.168.1.1";}];
          networkConfig = {
            DNS = "192.168.1.1";
            IPv6AcceptRA = false;
            LinkLocalAddressing = "no";
          };
        };
        networks."20-trunk0" = {
          matchConfig.Name = "trunk0";
          networkConfig = {
            VLAN = map (z: "trunk0.${toString z.vlan}") (lib.attrValues zones);
            LinkLocalAddressing = "no";
            IPv6AcceptRA = false;
          };
          linkConfig.RequiredForOnline = false;
        };
      }
    ]
    # One bridge per zone: VLAN uplink + the guest's tap. The host gets no address.
    ++ lib.mapAttrsToList (name: z: {
      netdevs."20-trunk0.${toString z.vlan}" = {
        netdevConfig = {
          Name = "trunk0.${toString z.vlan}";
          Kind = "vlan";
        };
        vlanConfig.Id = z.vlan;
      };
      netdevs."20-br-${name}".netdevConfig = {
        Name = "br-${name}";
        Kind = "bridge";
      };
      networks."30-br-${name}" = {
        matchConfig.Name = "br-${name}";
        networkConfig = {
          LinkLocalAddressing = "no";
          IPv6AcceptRA = false;
          ConfigureWithoutCarrier = true;
        };
        linkConfig.RequiredForOnline = false;
      };
      networks."30-br-${name}-ports" = {
        matchConfig.Name = "trunk0.${toString z.vlan} ${z.tap}";
        networkConfig = {
          Bridge = "br-${name}";
          LinkLocalAddressing = "no";
        };
        linkConfig.RequiredForOnline = false;
      };
    })
    zones);

  # 1 TB on prom's spare NVMe (LVM-thin, no redundancy: everything here can be
  # downloaded again). Nothing on it may execute or carry privileges.
  fileSystems.${scratch} = {
    device = "/dev/disk/by-label/downloads";
    fsType = "ext4";
    options = ["noatime" "nodev" "nosuid" "noexec" "nofail"];
  };
  systemd.services = {
    "microvm-virtiofsd@qbt".unitConfig.RequiresMountsFor = scratch;
    "microvm-virtiofsd@usenet".unitConfig.RequiresMountsFor = scratch;
    nfs-server.unitConfig.RequiresMountsFor = scratch;
  };

  # Torrents are read-only to importers: they copy, and qBittorrent keeps
  # seeding. Usenet is writable because importers remove what they have taken.
  services.nfs.server = {
    enable = true;
    exports = let
      to = opts: lib.concatMapStringsSep " " (h: "${h}(${opts},sync,no_subtree_check,root_squash,mountpoint=${scratch})") importers;
    in ''
      ${scratch}/torrent ${to "ro"}
      ${scratch}/usenet ${to "rw"}
    '';
  };
  services.nfs.settings.nfsd = {
    vers3 = false;
    vers4 = true;
  };
  services.rpcbind.enable = lib.mkForce false;

  homelab = {
    syncthing.enable = false;
    gotify.enable = false; # no fleet-shared secrets here; alerts come from Loki
    ssh.enable = true;
    tailscale.enable = false;
    nixCaches = {
      enable = true;
      profile = "internal";
    };
    update = {
      enable = false;
      pushDeploy.enable = true;
    };
  };

  system.stateVersion = "26.11";
}
