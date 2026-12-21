# vpngw: VPN-only gateway VM on prom for the download apps.
#
# homelab.router with the home LAN as its "WAN" (lan0) and a prom-only bridge
# with no physical port as its trunk (trunk0). Each zone behind it leaves by an
# AirVPN tunnel or not at all; zones, rules and tunnels are in the sops site
# file. checks.vpn-gateway-vm pins the behaviour.
# docs/plans/2026-12-22-001-feat-vpn-gateway-vm-and-nvme-downloads-plan.md
{
  config,
  inputs,
  lib,
  modulesPath,
  ...
}: {
  imports = [
    inputs.disko.nixosModules.disko
    ./disko.nix
    (modulesPath + "/profiles/qemu-guest.nix")
  ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  boot.initrd.availableKernelModules = ["virtio_pci" "virtio_scsi" "sd_mod"];
  services.qemuGuest.enable = true;

  networking = {
    hostName = "vpngw";
    networkmanager.enable = false;
    useNetworkd = true;
    useDHCP = false;
    wireless.enable = lib.mkForce false;
  };

  # Names pinned to the MACs set on the Proxmox VM.
  systemd.network = {
    enable = true;
    links = {
      "10-lan0" = {
        matchConfig.PermanentMACAddress = "02:00:00:00:48:01";
        linkConfig.Name = "lan0";
      };
      "10-trunk0" = {
        matchConfig.PermanentMACAddress = "02:00:00:00:48:02";
        linkConfig.Name = "trunk0";
      };
    };
    # Static, so the gateway does not depend on pfSense's DHCP server.
    networks."10-wan" = {
      matchConfig.Name = "lan0";
      address = ["192.168.1.48/24"];
      routes = [{Gateway = "192.168.1.1";}];
      networkConfig =
        {
          DHCP = lib.mkForce "no";
          IPv6AcceptRA = false;
          LinkLocalAddressing = "no";
        }
        // lib.optionalAttrs (!config.homelab.router.enable) {DNS = "192.168.1.1";};
      linkConfig.RequiredForOnline = "routable";
    };
  };

  homelab = {
    router = {
      enable = true;
      wanInterface = "lan0";
      trunkInterface = "trunk0";
      # Administered from the home LAN, never from the zones it serves.
      managementZone = "wan";
      dhcpServer = false;
      wireguardSecrets = ["wg_sg_private_key" "wg_sg_psk" "wg_nl_private_key" "wg_nl_psk"];
    };
    syncthing.enable = false;
    gotify.enable = false; # no fleet-shared secrets here; alerts come from Loki
    ssh.enable = true;
    tailscale.enable = false;
    nixCaches = {
      enable = true;
      profile = "internal";
    };
    # Small VM: doc1 builds and signs the closure, this host only activates it.
    update = {
      enable = false;
      pushDeploy.enable = true;
    };
  };

  system.stateVersion = "26.11";
}
