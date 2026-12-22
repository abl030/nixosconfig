# NZBGet + NZBHydra2 guest. Both configs are owned by their web interfaces and
# live on the state volume; Nix sets only paths and logging.
{inputs, ...}: {
  microvm.vms.usenet = {
    specialArgs = {inherit inputs;};
    config = {
      config,
      pkgs,
      ...
    }: {
      imports = [
        (import ./guest.nix {
          name = "usenet";
          zone = "usenet";
          vlan = 20;
          mem = 4096;
          stateDir = "/var/lib";
          stateSize = 8192;
        })
      ];

      networking.firewall.allowedTCPPorts = [6789 5076];

      services.nzbget = {
        enable = true;
        group = "users"; # gid 100 owns the scratch folder
        settings = {
          MainDir = "/downloads";
          ScriptDir = "/var/lib/nzbget/scripts";
          ControlIP = "0.0.0.0";
          UMask = "0002";
          CertStore = "/etc/ssl/certs/ca-bundle.crt";
        };
      };
      systemd.services.nzbget = {
        # Post-processing scripts start with `#!/usr/bin/env sh`; without a shell
        # on the path each one fails and marks its download failed.
        path = [pkgs.bash];
        unitConfig.RequiresMountsFor = "/downloads";
      };

      services.nzbhydra2.enable = true;
      assertions = [
        {
          assertion = config.services.nzbhydra2.dataDir == "/var/lib/nzbhydra2";
          message = "NZBHydra2 state must stay on the persistent volume";
        }
      ];
    };
  };
}
