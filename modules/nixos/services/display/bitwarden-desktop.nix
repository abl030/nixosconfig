{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.bitwardenDesktop;
  yk = cfg.yubikeyUnlock;
  host = config.networking.hostName;
in {
  # Bitwarden desktop as the browser extension's "unlock with biometrics"
  # backend, optionally satisfied by a FIDO2 YubiKey through pam_u2f on the
  # polkit-1 PAM service only. Rationale, threat model and enrolment steps:
  # docs/wiki/services/bitwarden-yubikey-unlock.md
  options.homelab.bitwardenDesktop = {
    enable = lib.mkEnableOption "the Bitwarden desktop app with polkit system-auth unlock";

    autostart = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Start Bitwarden at graphical login through /etc/xdg/autostart. The
        browser extension can only hand unlock off while the app is running.
        The app's own "start automatically" setting writes a Nix store path
        that goes stale on the next update, so this entry calls the binary
        through PATH instead.
      '';
    };

    yubikeyUnlock = {
      enable = lib.mkEnableOption ''
        a FIDO2 key (pam_u2f) as a sufficient factor for polkit-1 only.
        sudo, login, GDM and the screen lock are untouched, and the password
        stays as the fallback in the same stack
      '';

      requirePin = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Require the key's FIDO2 PIN as well as a touch. polkit-1 also
          gates admin actions such as pkexec, so a touch alone would let
          anyone at the unlocked session with the key plugged in become
          root. With the PIN the factor is the key plus something known.
        '';
      };

      mappingFile = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/pam-u2f/u2f_mappings";
        description = ''
          Root-owned pam_u2f mapping file written at enrolment. It sits
          outside $HOME so a process running as the user cannot enrol its own
          credential, and the polkit helper keeps ProtectHome=yes.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      # The package ships share/polkit-1/actions/com.bitwarden.Bitwarden.policy
      # (allow_active = auth_self); the polkit module links share/polkit-1.
      environment.systemPackages = [pkgs.bitwarden-desktop];

      environment.etc."xdg/autostart/bitwarden.desktop" = lib.mkIf cfg.autostart {
        text = ''
          [Desktop Entry]
          Type=Application
          Name=Bitwarden
          Exec=bitwarden
          Icon=bitwarden
          X-GNOME-Autostart-enabled=true
        '';
      };
    }

    (lib.mkIf yk.enable {
      environment.systemPackages = [pkgs.pam_u2f]; # pamu2fcfg for enrolment

      # Global u2f stays disabled so no other PAM service picks it up; these
      # settings are only read by services that enable u2f themselves.
      security.pam.u2f = {
        control = "sufficient";
        settings =
          {
            authfile = yk.mappingFile;
            origin = "pam://${host}";
            appid = "pam://${host}";
            cue = true;
            userpresence = 1;
          }
          // lib.optionalAttrs yk.requirePin {pinverification = 1;};
      };

      security.pam.services.polkit-1.u2f.enable = true;

      # nixpkgs' polkit module relaxes the agent helper's sandbox when polkit-1
      # uses u2f: PrivateDevices off with DeviceAllow limited to hidraw and
      # urandom, which pam_u2f needs. It also opens ProtectHome read-only for
      # the default ~/.config key file. The mapping lives under /var/lib, so
      # put ProtectHome back.
      systemd.services."polkit-agent-helper@".serviceConfig.ProtectHome = lib.mkForce true;

      systemd.tmpfiles.rules = [
        "d ${builtins.dirOf yk.mappingFile} 0755 root root -"
        "z ${yk.mappingFile} 0644 root root -"
      ];
    })
  ]);
}
