# Post-quantum sops identity (age1pq1 = ML-KEM-768 + X25519 hybrid).
#
# Every host generates its own PQ age identity on first activation; the private
# half never leaves the host. The public recipient is written world-readable so
# doc1 can collect it into secrets/.sops.yaml without root on the sibling.
# Rationale, rollout stages and recovery:
# docs/wiki/infrastructure/post-quantum-crypto-migration.md
{
  config,
  lib,
  pkgs,
  ...
}: let
  dir = "/var/lib/sops-nix-pq";
  keyFile = "${dir}/age.key";
  pubFile = "${dir}/recipient.pub";
in {
  # PQ identity only: no ssh-to-age identity derived from host keys.
  sops.age = {
    inherit keyFile;
    sshKeyPaths = lib.mkForce [];
  };

  system.activationScripts = {
    sopsPqAgeKey = {
      deps = ["specialfs"];
      text = ''
        ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root ${dir}
        # Retired pre-PQ ssh-to-age identity (X25519).
        ${pkgs.coreutils}/bin/rm -f /var/lib/sops-nix/key.txt
        if [ ! -s ${keyFile} ]; then
          (
            umask 077
            ${pkgs.age}/bin/age-keygen -pq -o ${keyFile}.tmp 2>/dev/null
          ) && ${pkgs.coreutils}/bin/mv -f ${keyFile}.tmp ${keyFile}
        fi
        ${pkgs.coreutils}/bin/chown root:root ${keyFile}
        ${pkgs.coreutils}/bin/chmod 0400 ${keyFile}
        if ${pkgs.age}/bin/age-keygen -y ${keyFile} > ${pubFile}.tmp; then
          ${pkgs.coreutils}/bin/chmod 0444 ${pubFile}.tmp
          ${pkgs.coreutils}/bin/mv -f ${pubFile}.tmp ${pubFile}
        fi
      '';
    };
    setupSecrets = lib.mkIf config.homelab.secrets.hasSetupSecrets {
      deps = lib.mkBefore ["sopsPqAgeKey"];
    };
  };
}
