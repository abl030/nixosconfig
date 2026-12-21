# Mounts of the downloads VM's exports for the apps that import from it.
# Static like nfs-local.nix, but softerr: everything there is a copy that can be
# fetched again, so an outage should fail an import, not hang the importer.
# docs/plans/2026-12-22-001-feat-vpn-gateway-vm-and-nvme-downloads-plan.md
{
  config,
  lib,
  ...
}: let
  cfg = config.homelab.mounts.downloads;
in {
  options.homelab.mounts.downloads = lib.mkOption {
    type = lib.types.attrsOf (lib.types.enum ["ro" "rw"]);
    default = {};
    example = {torrent = "ro";};
    description = "Folders of the downloads VM to mount under /mnt/downloads, with their mode. The VM's export list must match.";
  };

  config = lib.mkIf (cfg != {}) {
    boot.supportedFilesystems = ["nfs"];
    fileSystems =
      lib.mapAttrs' (path: mode:
        lib.nameValuePair "/mnt/downloads/${path}" {
          device = "192.168.1.49:/srv/downloads/${path}";
          fsType = "nfs";
          options = [mode "nfsvers=4.2" "softerr" "softreval" "timeo=100" "retrans=3" "noatime" "nodev" "nosuid" "noexec" "_netdev" "nofail" "x-systemd.requires=network-online.target" "x-systemd.after=network-online.target"];
        })
      cfg;
  };
}
