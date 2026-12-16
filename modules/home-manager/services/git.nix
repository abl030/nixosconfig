{
  # Fleet signing trust model and rollout/recovery runbook:
  # docs/wiki/infrastructure/signed-fleet-deploys.md
  config,
  lib,
  pkgs,
  hostConfig,
  ...
}: let
  signingKeys = hostConfig.signingKeys or [];
  explicitPrimarySigningKeys = lib.filter (entry: entry.primary or false) signingKeys;
  primarySigningKey =
    if signingKeys == []
    then null
    else if explicitPrimarySigningKeys != []
    then builtins.head explicitPrimarySigningKeys
    else if builtins.length signingKeys == 1
    then builtins.head signingKeys
    else null;
  signingKeyPath =
    if primarySigningKey == null
    then null
    else primarySigningKey.privateKeyPath or "${config.home.homeDirectory}/.ssh/id_ed25519_git_sign";
  ghCredentialHelper = "!${lib.getExe pkgs.gh} auth git-credential";
  # Signing keys are passphrase-less files, so signing never needs an agent. With
  # SSH_AUTH_SOCK set, ssh-keygen -Y sign asks the agent first, and a stale
  # forwarded agent (its client asleep) hangs every commit. Sign from the file.
  sshSigner = pkgs.writeShellScript "git-ssh-signer" ''
    unset SSH_AUTH_SOCK
    exec ${pkgs.openssh}/bin/ssh-keygen "$@"
  '';
  gitSafeDirectories = hostConfig.gitSafeDirectories or [];
in {
  assertions = [
    {
      assertion = builtins.length explicitPrimarySigningKeys <= 1;
      message = "hostConfig.signingKeys must not mark more than one primary signing key";
    }
    {
      assertion = signingKeys == [] || primarySigningKey != null;
      message = "hostConfig.signingKeys with multiple keys must mark exactly one entry with primary = true for local git signing";
    }
  ];

  programs.git = {
    enable = true;

    settings =
      [
        {
          user = {
            name = hostConfig.gitUserName or "abl030";
            email = hostConfig.gitUserEmail or "abl030@gmail.com";
          };
          credential = {
            helper = ghCredentialHelper;
            "https://github.com".helper = [
              ""
              ghCredentialHelper
            ];
            "https://gist.github.com".helper = [
              ""
              ghCredentialHelper
            ];
          };
        }
      ]
      ++ lib.optional (primarySigningKey != null) {
        gpg.ssh.allowedSignersFile = "/etc/fleet-update/allowed_signers";
      }
      ++ lib.optional (gitSafeDirectories != []) {
        safe.directory = gitSafeDirectories;
      };

    signing = lib.mkIf (primarySigningKey != null) {
      format = "ssh";
      key = signingKeyPath;
      signer = "${sshSigner}";
      signByDefault = true;
    };
  };

  # Git reads ~/.gitconfig instead of the XDG config when the legacy file exists.
  # Own the legacy path too so existing hand-written credential helpers do not
  # mask the declarative signing configuration.
  home.file.".gitconfig" = {
    source = config.xdg.configFile."git/config".source;
    force = true;
  };

  home.activation.gitSigningWarnings = lib.hm.dag.entryAfter ["writeBoundary"] ''
    ${lib.optionalString (primarySigningKey != null) ''
      signing_key="${signingKeyPath}"
      if [ ! -r "$signing_key" ]; then
        echo "warning: git signing key missing or unreadable: $signing_key"
        echo "warning: generate it with: ssh-keygen -t ecdsa -b 384 -N \"\" -C \"git-signing:${hostConfig.hostname}\" -f \"$signing_key\""
      fi
    ''}
  '';
}
