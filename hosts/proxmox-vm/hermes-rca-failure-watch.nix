# Pages when a Hermes alert-RCA run fails after its webhook accepted the alert:
# until 2026-12-30 such alerts were lost without a word. See the script header
# and docs/wiki/services/hermes-agent.md, "Failed RCA runs".
{
  config,
  pkgs,
  ...
}: let
  user = "abl030";
in {
  systemd.services.hermes-rca-failure-watch = {
    description = "Page when a Hermes alert diagnosis fails";
    after = ["network-online.target"];
    wants = ["network-online.target"];
    environment = {
      HERMES_HOME = "/home/${user}/.hermes";
      GOTIFY_URL = config.homelab.gotify.endpoint;
      GOTIFY_TOKEN_FILE = config.sops.secrets."gotify/token".path;
    };
    serviceConfig = {
      Type = "oneshot";
      User = user;
      ExecStart = "${pkgs.python3}/bin/python3 -I ${./hermes-rca-failure-watch.py}";
      StateDirectory = "hermes-rca-failure-watch";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
    };
  };

  systemd.timers.hermes-rca-failure-watch = {
    description = "Check for failed Hermes alert diagnoses";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "*:0/10";
      AccuracySec = "1min";
    };
  };
}
