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
  servarr = ["192.168.1.4"];
  doc2 = ["192.168.1.35" "192.168.1.36"]; # one host, two NICs
  # Per importer, only the folders it reads. Radarr and Sonarr copy torrents that
  # still seed, but move one that already hit its seed limit, so they need rw
  # (ro made that move fail and retry forever). Usenet files are moved. Shelfarr copies both;
  # ReadMeABook writes tagging scratch files next to its own downloads.
  exports = [
    {
      path = "torrent";
      hosts = servarr;
      mode = "rw";
    }
    {
      path = "usenet";
      hosts = servarr;
      mode = "rw";
    }
    {
      path = "torrent/shelfarr";
      hosts = doc2;
      mode = "ro";
    }
    {
      path = "torrent/readmeabook";
      hosts = doc2;
      mode = "rw";
    }
    {
      path = "usenet/completed/shelfarr";
      hosts = doc2;
      mode = "ro";
    }
    {
      path = "usenet/completed/readmeabook";
      hosts = doc2;
      mode = "rw";
    }
  ];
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
      extraInputRules = "ip saddr { ${lib.concatStringsSep ", " (servarr ++ doc2)} } tcp dport 2049 accept";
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
    downloads-layout = {
      description = "Create the shared download folders";
      wantedBy = ["multi-user.target"];
      before = ["nfs-server.service" "microvm-virtiofsd@qbt.service" "microvm-virtiofsd@usenet.service"];
      requiredBy = ["nfs-server.service"];
      unitConfig.RequiresMountsFor = scratch;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      # 99:100 is the identity the media stack already uses on the NAS.
      script = lib.concatMapStringsSep "\n" (d: "install -d -m 2775 -o 99 -g 100 ${scratch}/${d}") (
        ["torrent" "usenet" "usenet/completed"]
        ++ lib.unique (map (e: e.path) (lib.filter (e: lib.hasInfix "/" e.path) exports))
      );
    };
  };

  # Squashed to the NAS identity (99:100), so ownership looks to the importers
  # exactly as it did on the array.
  services.nfs.server = {
    enable = true;
    exports =
      lib.concatMapStringsSep "\n" (
        e:
          "${scratch}/${e.path} "
          + lib.concatMapStringsSep " " (h: "${h}(${e.mode},sync,no_subtree_check,all_squash,anonuid=99,anongid=100,mountpoint=${scratch})") e.hosts
      )
      exports;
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
