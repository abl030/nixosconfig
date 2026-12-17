# homelab.ssh — fleet SSH server + trust. The doc1 bastion model (keyless
# siblings, declarative auth, deployIdentity) is documented in
# docs/wiki/infrastructure/ssh-bastion-model.md. See issue #270.
{
  lib,
  config,
  pkgs,
  allHosts,
  hostname,
  ...
}: let
  cfg = config.homelab.ssh;
  hostConfig = allHosts.${hostname};
  inherit (hostConfig) user homeDirectory;
in {
  imports = [
    ./inhibitors.nix
  ];

  options.homelab.ssh = {
    enable = lib.mkEnableOption "Standard SSH Configuration";
    secure = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "If true, disable password auth and root login. Set false for new installs or internal VMs.";
    };
    tailnetOnly = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        If true, do not open port 22 on the host firewall, so sshd is reachable
        over the tailnet only and not on any physical interface.

        For roaming laptops this is the difference between "key-only sshd on
        airport wifi" and "not listening to that network at all". Defence in
        depth, not a replacement for `secure` — keep both on.

        Implemented as a firewall rule rather than by binding the Tailscale IP
        in `listenAddresses`. Binding a specific address means sshd must start
        *after* tailscale0 exists or it fails to bind, which turns a dropped
        tailnet into a host you cannot ssh to even from the console's own
        network. The firewall approach has no such ordering dependency.

        Note this leaves nothing listening on the LAN either — recovery is
        physical console, or bring the tailnet back.
      '';
    };

    deployIdentity = lib.mkOption {
      type = lib.types.bool;
      # Keyless by default (#270): the fleet identity private key lives ONLY on
      # the doc1 bastion, which sets this true. Every other host stays false so
      # a popped sibling holds no fleet-trusted key and can't move laterally.
      default = false;
      description = "If true, deploy the fleet identity key from SOPS secrets. ONLY the doc1 bastion should set this; siblings stay keyless (see issue #270).";
    };
    identitySecretName = lib.mkOption {
      type = lib.types.str;
      default = hostConfig.sshKeyName or "ssh_key_abl030";
      description = "The name of the SOPS secret file. Defaults to the value in hosts.nix.";
    };
  };

  config = lib.mkIf cfg.enable {
    # 1. Enable OpenSSH
    services.openssh = {
      enable = true;
      ports = [22];
      # Be careful here. You can lock yourself out of a host if tailscale is down.
      openFirewall = !cfg.tailnetOnly;

      # Authorization is 100% declarative from hosts.nix (#270). sshd reads ONLY
      # /etc/ssh/authorized_keys.d/%u (rendered from authorizedKeys), NEVER the
      # hand-editable ~/.ssh/authorized_keys — which on several hosts (incl. the
      # doc1 bastion) held stray personal/legacy/unknown keys that bypassed the
      # whole key model. Closing that surface is what actually locks the door.
      authorizedKeysInHomedir = false;

      # BIND-ALL-INTERFACES-OK: sshd is the bastion/proxyjump door — key-only
      # (secure mode) and `from=`-pinned to tailnet/LAN. Binding all interfaces
      # is intentional; the auth + source pinning are the controls, not the bind.
      # `tailnetOnly` narrows *reachability* at the firewall for hosts that live
      # on untrusted networks; the bind stays 0.0.0.0 deliberately (see the
      # option description for why binding the Tailscale IP is the worse option).
      listenAddresses = [
        {
          addr = "0.0.0.0";
        }
      ];

      # Host keys: ML-DSA-44+Ed25519 hybrid (PQ, preferred by OpenSSH 10.6
      # clients) plus ECDSA P-384 for clients without ML-DSA support. hosts.nix
      # pins both. Plain Ed25519 was retired (and its key files removed below).
      # See docs/wiki/infrastructure/post-quantum-crypto-migration.md
      hostKeys = [
        {
          type = "mldsa44-ed25519";
          path = "/etc/ssh/ssh_host_mldsa44_ed25519_key";
        }
        {
          type = "ecdsa";
          bits = 384;
          path = "/etc/ssh/ssh_host_ecdsa384_key";
        }
        {
          type = "rsa";
          bits = 4096;
          path = "/etc/ssh/ssh_host_rsa_key";
        }
      ];

      settings = {
        PermitRootLogin =
          if cfg.secure
          then "no"
          else "prohibit-password"; # "no" overrides this if set manually in host config, but logic holds

        PasswordAuthentication = !cfg.secure;
        KbdInteractiveAuthentication = !cfg.secure;

        # Basically as we are all in on tailscale SSH the only reason we need this is for X11 forwarding.
        X11Forwarding = true;

        # --- Hardening (#232; docs/wiki/infrastructure/host-hardening-baseline.md)
        # Bound the UNAUTHENTICATED login window (default 120s) so slow-loris /
        # half-open connections can't squat a listener slot. 30s is ample for
        # key auth. (The matching idle-AUTHENTICATED-session reap lives in
        # base.nix via logind StopIdleSessionSec.)
        LoginGraceTime = 30;

        # Cipher / KEX / MAC pin — ssh-audit "hardened" set, every entry verified
        # present in `ssh -Q` on the fleet's OpenSSH 10.3 (one flake.lock ⇒ no
        # cross-host version skew, so sshd can't fail to start on an unknown
        # algo). Inbound-only: client and Tailscale-SSH paths are unaffected, and
        # every fleet host + workstation client runs this same OpenSSH.
        # MaxAuthTries is deliberately left at the default 6: with password auth
        # off the brute-force win is marginal, and a lower cap breaks multi-key
        # ssh-agents (each offered key counts as one attempt).
        KexAlgorithms = [
          "mlkem768x25519-sha256"
          "sntrup761x25519-sha512@openssh.com"
          "curve25519-sha256"
          "curve25519-sha256@libssh.org"
          "diffie-hellman-group16-sha512"
          "diffie-hellman-group18-sha512"
        ];
        Ciphers = [
          "chacha20-poly1305@openssh.com"
          "aes256-gcm@openssh.com"
          "aes128-gcm@openssh.com"
        ];
        Macs = [
          "hmac-sha2-512-etm@openssh.com"
          "hmac-sha2-256-etm@openssh.com"
          "umac-128-etm@openssh.com"
        ];
      };
    };

    # 1b. Tailnet pinhole for tailnetOnly hosts.
    #
    # Belt and braces across both netfilter modes. With
    # homelab.tailscale.netfilterMode = "on" (the roaming-workstation setting)
    # tailscaled already blanket-accepts tailscale0 ahead of nixos-fw, so this
    # is redundant; with "off" nixos-fw is the real gate and this pinhole is
    # what keeps ssh reachable at all. Declaring it unconditionally means
    # flipping netfilterMode later cannot silently lock the host away.
    networking.firewall.interfaces."tailscale0".allowedTCPPorts =
      lib.mkIf cfg.tailnetOnly [22];

    # 2. Authorized Keys: set once in profiles/base.nix from hosts.nix (a
    # second assignment here would merge and render every key twice).

    # 2a. Two-key front door (doc1 only, hosts.nix `twoKeyLogin`): a login
    # must present two different authorized keys, in practice the device's
    # P-384 key plus its YubiKey FIDO key. The listed addresses (the phone,
    # whose key is also from=-pinned to that address) need one key.
    # mkAfter keeps the Match blocks last in sshd_config.
    # See docs/wiki/infrastructure/post-quantum-crypto-migration.md
    services.openssh.extraConfig = lib.mkIf (hostConfig ? twoKeyLogin) (lib.mkAfter ''
      Match User ${user} Address ${lib.concatStringsSep "," hostConfig.twoKeyLogin.singleKeyAddresses}
        AuthenticationMethods publickey
      Match User ${user}
        AuthenticationMethods publickey,publickey
    '');

    # 3. Decrypt the Master Identity (System Level)
    # We do this here because only root can read the Host Key needed to decrypt it
    # Can be disabled for isolated/sandbox VMs via deployIdentity = false
    # P-384 fleet identity (PQ migration). ~/.ssh/id_ecdsa is in ssh's default
    # identity list.
    sops.secrets."${cfg.identitySecretName}_p384" = lib.mkIf cfg.deployIdentity {
      sopsFile = config.homelab.secrets.sopsFile "${cfg.identitySecretName}_p384";
      format = "binary";
      owner = user;
      path = "${homeDirectory}/.ssh/id_ecdsa";
      mode = "0600";
    };

    # Ed25519 host keys were retired in the PQ migration. Remove the files so a
    # stolen disk can't yield the old ssh-to-age identity that decrypts the
    # pre-migration sops history. sshd no longer references them.
    system.activationScripts.retireEd25519HostKey = {
      deps = ["specialfs"];
      text = ''
        ${pkgs.coreutils}/bin/rm -f /etc/ssh/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key.pub
      '';
    };

    # On keyless (non-bastion) hosts, assert NO fleet identity lingers anywhere.
    # Two distinct remnants from the keyed era (#270):
    #   1. /root/.ssh/id_ed25519 — a REAL copy the old rootFleetIdentity mirror
    #      (removed in step 2a) installed. rm -f unconditionally; root never
    #      holds a legitimate id_ed25519 on a keyless host.
    #   2. ${homeDirectory}/.ssh/id_ed25519 — a sops symlink whose TARGET sops
    #      removes when deployIdentity flips off, but it leaves the dangling
    #      link behind. Drop it ONLY if it is a broken symlink, so we never
    #      delete a real personal key a user might place there later.
    system.activationScripts.purgeFleetKeyOnKeylessHost = lib.mkIf (!cfg.deployIdentity) {
      # Order after sops only when sops actually has an activation script to
      # run — a host that consumes no secrets has none, and hard-coding the
      # dependency there fails evaluation. See homelab.secrets.hasSetupSecrets.
      deps = ["users"] ++ lib.optional config.homelab.secrets.hasSetupSecrets "setupSecrets";
      text = ''
        ${pkgs.coreutils}/bin/rm -f /root/.ssh/id_ed25519
        u="${homeDirectory}/.ssh/id_ed25519"
        if [ -L "$u" ] && [ ! -e "$u" ]; then ${pkgs.coreutils}/bin/rm -f "$u"; fi
      '';
    };

    # (Former 3b/3c removed in #270.) root no longer needs the fleet key
    # mirrored into /root/.ssh, and no longer routes github.com through it:
    # the last `git+ssh://` flake input (vinsight-mcp) now fetches via
    # github: + the nix-netrc PAT, so no fleet host SSHes to GitHub for flake
    # inputs. This is what lets siblings drop the fleet key entirely
    # (deployIdentity = false). See issue #270.

    # 3d. Client host-key preference for root and system jobs (Home Manager sets
    # the same list for users). PQ hybrid, then P-384, then RSA; 256-bit curves
    # last. nix/lib/ssh-hostkey-order.nix
    programs.ssh.hostKeyAlgorithms = import ../../../../nix/lib/ssh-hostkey-order.nix;

    # 4. Declarative Known Hosts
    # Automatically trust all other hosts in the fleet defined in hosts.nix
    # plus GitHub (pinned so SSH `git push` to github.com never TOFUs).
    programs.ssh.knownHosts = let
      # Filter to find other hosts that have a valid public key
      otherHostsWithKeys =
        lib.filterAttrs (
          name: host:
            name != hostname && (host ? publicKey) && host.publicKey != ""
        )
        allHosts;

      # One known_hosts entry per pinned key: publicKey (ECDSA P-384) plus any
      # extraHostKeys (ML-DSA-44+Ed25519 hybrid; transitional ed25519).
      fleetKnownHosts = lib.listToAttrs (lib.concatLists (lib.mapAttrsToList (
          name: host: let
            # Trust the hostname and the sshAlias, plus any sshHostName override
            # (e.g. wsl, reached via the Windows host's Tailscale port-forward —
            # the key presented there is still the VM's own host key; or epi,
            # whose sshHostName is its LAN IP so the key stays pinned when we
            # bypass the ACL-blocked tailnet path). sshHostName may be a bare IP.
            hostNames =
              lib.unique ([host.hostname host.sshAlias]
                ++ lib.optional (host ? sshHostName) host.sshHostName);
          in
            lib.imap0 (
              i: key:
                lib.nameValuePair
                (
                  if i == 0
                  then "homelab-${name}"
                  else "homelab-${name}-${toString i}"
                )
                {
                  inherit hostNames;
                  publicKey = key;
                }
            )
            ([host.publicKey] ++ (host.extraHostKeys or []))
        )
        otherHostsWithKeys));

      # GitHub's documented SSH host keys — see
      # https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
      # Update if GitHub rotates (rare; last rotation 2023-03-24 for RSA).
      # Pinned UNCONDITIONALLY (#270): it was formerly gated behind deployIdentity
      # because only the git+ssh-fetching root needed it, but that fetch moved to
      # HTTPS+PAT. Keyless siblings still benefit — interactive `git push` over
      # SSH to github.com stays pinned (no TOFU) instead of silently un-pinned.
      githubKnownHosts = {
        # RSA, not Ed25519/P-256: GitHub offers no P-384 or post-quantum host
        # key, and the client prefers RSA over 256-bit curves (HM ssh.nix
        # HostKeyAlgorithms). SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s
        # docs/wiki/infrastructure/pq-exposure-register.md
        "github.com-rsa" = {
          hostNames = ["github.com"];
          publicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=";
        };
      };

      windowsLaptopKnownHost = {
        "laptop-btibh4ie-windows-p384" = {
          # The WSL VM owns laptop-btibh4ie's default SSH host key at :22.
          # Pin Windows separately at its non-default, tailnet-only port.
          hostNames = ["[laptop-btibh4ie]:2222"];
          publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBJ2yyxcoge5j/LNXS7V9qMw5Dqd+O0lpwwTK9ekS+jGQ4GSnKGweeXeadykTnyE4KeTZaUT1F63sqiYpbLHDbdErUJLOol61hNn64ugIrb12gz6hq6g36KgRExchjFPvOQ==";
        };
      };

      # prom (Proxmox, not in hosts.nix). Pinned so `ssh root@prom` never TOFUs:
      # its 2026-12-06 P-384 rotation left interactive known_hosts with no line.
      promKnownHost = {
        "prom-p384" = {
          hostNames = ["prom" "prom.local.com" "192.168.1.12"];
          publicKey = import ../../../../nix/lib/prom-host-key.nix;
        };
      };
    in
      fleetKnownHosts // githubKnownHosts // windowsLaptopKnownHost // promKnownHost;
  };
}
