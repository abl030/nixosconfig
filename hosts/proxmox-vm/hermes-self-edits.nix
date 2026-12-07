# Hermes self-edits: Hermes loads its skills and config from its own clone
# (~/.hermes/nixosconfig-live), never from the operator checkout, and this
# hourly job turns whatever it changed there into a signed Forgejo PR.
# Before 2026-12-08 Hermes edited ~/nixosconfig in place, which tripped its own
# alert-rca checkout-safety gate and blocked an overnight fix PR.
# See scripts/hermes-self-edit-sync.sh and docs/wiki/services/hermes-agent.md.
{
  lib,
  pkgs,
  config,
  ...
}: let
  user = "abl030";
  sendNegativeAlert = import ../../modules/nixos/lib/negative-alert.nix {inherit config lib pkgs;};

  forgejoAuth = pkgs.writeTextFile {
    name = "forgejo-auth.sh";
    executable = true;
    text = lib.replaceStrings ["#!/usr/bin/env -S bash -p"] ["#!${pkgs.bash}/bin/bash -p"] (builtins.readFile ../../scripts/forgejo-auth.sh);
  };

  syncScript = pkgs.writeShellApplication {
    name = "hermes-self-edit-sync";
    runtimeInputs = with pkgs; [bash coreutils curl diffutils findutils git gnugrep gnused jq nix openssh];
    text = builtins.readFile ../../scripts/hermes-self-edit-sync.sh;
  };

  notifyFailure = pkgs.writeShellScript "hermes-self-edit-sync-notify-failure" ''
    set -euo pipefail
    ${sendNegativeAlert}
    message="$(journalctl -u hermes-self-edit-sync.service -n 40 --no-pager 2>/dev/null \
                 | sed 's/[[:cntrl:]]/ /g')"
    send_negative_alert "Hermes self-edit sync failed (${config.networking.hostName})" "$message" 5
  '';
in {
  environment.systemPackages = [syncScript];

  systemd.services.hermes-self-edit-sync-notify-failure = {
    description = "Page when Hermes' self-edits cannot be synced";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = notifyFailure;
    };
  };

  # Runs as Hermes' owner: it writes only that user's ~/.hermes, signs with that
  # user's git key, and opens the PR with the Hermes Forgejo token.
  systemd.services.hermes-self-edit-sync = {
    description = "Carry Hermes' skill/config self-edits onto master as a PR";
    after = ["network-online.target"];
    wants = ["network-online.target"];
    unitConfig.OnFailure = ["hermes-self-edit-sync-notify-failure.service"];
    environment.FORGEJO_AUTH = "${forgejoAuth}";
    serviceConfig = {
      Type = "oneshot";
      User = user;
      ExecStart = lib.getExe syncScript;
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
    };
  };

  systemd.timers.hermes-self-edit-sync = {
    description = "Hourly sync of Hermes' self-edits";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "5min";
      Persistent = true;
    };
  };
}
