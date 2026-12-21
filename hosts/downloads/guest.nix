# Shared shape of a caged download guest: one tap, one scratch folder, one
# state volume. No fleet trust, no secrets, no way out except the vpngw tunnels.
{
  name,
  zone,
  vlan,
  mem,
  stateDir,
  stateSize,
}: {
  inputs,
  lib,
  ...
}: {
  imports = [inputs.microvm.nixosModules.microvm];

  networking = {
    hostName = name;
    firewall.enable = true;
  };
  system.stateVersion = "26.11";

  microvm = {
    hypervisor = "cloud-hypervisor";
    vcpu = 4;
    inherit mem;
    vsock.cid = vlan;
    shares = [
      {
        source = "/nix/store";
        mountPoint = "/nix/.ro-store";
        tag = "ro-store";
        proto = "virtiofs";
      }
      {
        source = "/srv/downloads/${zone}";
        mountPoint = "/downloads";
        tag = "downloads";
        proto = "virtiofs";
      }
    ];
    volumes = [
      {
        mountPoint = stateDir;
        image = "${name}-state.img";
        size = stateSize;
      }
    ];
    interfaces = [
      {
        type = "tap";
        id = "vm-${name}";
        mac = "02:00:00:00:${toString vlan}:02";
      }
    ];
  };

  systemd.network = {
    enable = true;
    networks."10-eth" = {
      matchConfig.Type = "ether";
      address = ["10.48.${toString vlan}.2/24"];
      routes = [{Gateway = "10.48.${toString vlan}.1";}];
      networkConfig = {
        DNS = "10.48.${toString vlan}.1";
        LinkLocalAddressing = "no";
        IPv6AcceptRA = false;
      };
    };
  };
  networking.useDHCP = lib.mkForce false;
}
