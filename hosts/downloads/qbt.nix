# qBittorrent guest. Internet-facing libtorrent with an inbound port, so it is
# caged: it sees the torrent scratch folder and the VPN, nothing else.
{
  inputs,
  lib,
  pkgs,
  ...
}: let
  # Public tracker list from the `trackerslist` input, refreshed nightly.
  additionalTrackers =
    lib.concatStringsSep "\\n" (lib.filter (l: lib.strings.hasInfix "://" l)
      (lib.splitString "\n" (builtins.readFile "${inputs.trackerslist}/trackers_best.txt")));

  # Keys Nix owns. They are merged into the live file, because the upstream
  # module would replace it and lose every WebUI-set preference.
  # Limits: ratio 5 or 60 days, then STOP. Radarr/Sonarr remove a stopped
  # torrent once imported; qBittorrent itself never deletes. Anna's Archive
  # torrents carry their own "no limit".
  # Connections: measured on a large swarm, 500 peers per torrent doubled the
  # download rate over 100, and 250 did not.
  managedConf = pkgs.writeText "qBittorrent-managed.conf" ''
    [BitTorrent]
    Session\AddTrackersEnabled=true
    Session\AdditionalTrackers=${additionalTrackers}
    Session\ConnectionSpeed=100
    Session\DefaultSavePath=/downloads/
    Session\GlobalMaxRatio=5
    Session\GlobalMaxSeedingMinutes=86400
    Session\MaxConnections=2000
    Session\MaxConnectionsPerTorrent=500
    Session\MaxUploads=400
    Session\MaxUploadsPerTorrent=50
    Session\SendBufferWatermark=2048
    Session\ShareLimitAction=Stop

    [Preferences]
    WebUI\Address=*
    WebUI\AuthSubnetWhitelistEnabled=true
    WebUI\AuthSubnetWhitelist=192.168.1.4/32

    # Settings schema 12 moved the keys above here; the old spelling seeds a
    # fresh volume, this one governs a migrated file.
    [WebUI]
    Address=*
    AuthSubnetWhitelistEnabled=true
    AuthSubnetWhitelist=192.168.1.4/32
  '';

  mergeConfig = pkgs.writeShellScript "qbt-merge-config" ''
    set -u
    conf="/var/lib/qBittorrent/qBittorrent/config/qBittorrent.conf"
    if [ ! -e "$conf" ]; then
      ${pkgs.coreutils}/bin/install -Dm600 ${managedConf} "$conf"
      exit 0
    fi
    if ${pkgs.crudini}/bin/crudini --merge --inplace "$conf" < ${managedConf}; then
      ${pkgs.gnused}/bin/sed -i -E 's/^([^=]*[^= ]) = /\1=/' "$conf"
      ${pkgs.coreutils}/bin/chmod 600 "$conf"
    else
      echo "qbt-merge-config: crudini merge failed; starting with existing conf" >&2
    fi
  '';
in {
  microvm.vms.qbt = {
    specialArgs = {inherit inputs;};
    config = {
      imports = [
        (import ./guest.nix {
          name = "qbt";
          zone = "torrent";
          vlan = 10;
          mem = 6144;
          stateDir = "/var/lib/qBittorrent";
          stateSize = 2048;
        })
      ];

      networking.firewall.allowedUDPPorts = [45726]; # uTP/DHT; TCP via openFirewall
      services.qbittorrent = {
        enable = true;
        group = "users"; # gid 100 owns the scratch folder
        webuiPort = 8080;
        torrentingPort = 45726;
        openFirewall = true;
      };
      systemd.services.qbittorrent = {
        restartTriggers = [managedConf];
        # Never start against an unmounted folder.
        unitConfig.RequiresMountsFor = "/downloads";
        serviceConfig = {
          ExecStartPre = lib.mkForce "${mergeConfig}";
          UMask = "0002";
        };
      };
    };
  };
}
