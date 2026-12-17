{
  lib,
  pkgs,
  inputs,
  hostConfig,
  ...
}: let
  # doc1-served hostnames that Cullen-LAN clients reach through this box (see
  # the vhosts below). Deliberately NOT localProxy hosts: that would take their
  # public Cloudflare A records away from doc1.
  cullenDoc1Hosts = ["bd.ablz.au" "carbon.ablz.au"];
in {
  imports = [
    inputs.nixos-wsl.nixosModules.default
    ../common/desktop.nix
    # forgejo#4: on-demand /mnt/data + narrow ops-sync mount (see file header).
    ./data-mounts.nix
  ];

  # --- Base.nix Overrides for WSL ---
  # WSL uses its own bootloader logic, conflicting with systemd-boot
  boot.loader.systemd-boot.enable = false;
  # WSL doesn't use standard NetworkManager logic
  networking.networkmanager.enable = false;
  # WSL manages /etc/resolv.conf itself (wsl.wslConf.network.generateResolvConf).
  # nixos-wsl sets environment.etc."resolv.conf".enable = false, which trips
  # the upstream resolvconf assertion (checks for attr presence, not enable).
  networking.resolvconf.enable = false;
  # Opt out of base.nix's systemd-resolved default (#262). With NM disabled and
  # DNS bridged from the Windows host, resolved would fight WSL's own resolv.conf
  # management. (networking.networkmanager.dns from base is inert here — NM off.)
  services.resolved.enable = false;
  # fstrim is handled by the host OS / WSL engine usually
  services.fstrim.enable = false;

  # forgejo#2: LOCK wsl like every other non-bastion host. base.nix derives
  # wheelNeedsPassword = true from homelab.fleetDeploy.role = "locked" (the
  # default), but NixOS-WSL's wsl-distro.nix sets it `mkDefault false` (WSL wants
  # passwordless sudo) — two mkDefaults of differing values collide, so force it.
  # nixos has no usable password here, so interactive sudo won't work until one
  # is set; break-glass is ALWAYS `wsl -u root` from Windows (root, no password).
  # To restore interactive sudo: `wsl -u root passwd nixos`. Deploy via the
  # nightly nixos-upgrade timer, `wsl -u root fleet-update`, or `fleet-deploy
  # wsl` from doc1 (needs the triggerFrom widening below).
  security.sudo.wheelNeedsPassword = lib.mkForce true;

  # nixpkgs' merged-/usr step (activation snippet `binsh`) swaps the old /bin
  # directory for a symlink and then rmdirs it as /.bin.tmp, expecting only `sh`
  # inside. NixOS-WSL fills /bin with more, so the rmdir fails and every later
  # activation dies moving a directory over the /bin symlink. Finish the move:
  # carry over what /usr/bin lacks (WSL's own mount.drvfs and wslinfo links),
  # then drop the leftover. Does nothing once /.bin.tmp is gone.
  system.activationScripts.finishBinMerge = ''
    if [ -L /bin ] && [ -d /.bin.tmp ] && [ ! -L /.bin.tmp ]; then
      rm -f /.bin.tmp/bin
      cp -a --update=none /.bin.tmp/. /usr/bin/
      rm -rf /.bin.tmp
    fi
  '';
  system.activationScripts.binsh.deps = ["finishBinMerge"];

  homelab = {
    # The Cullen WAN ping record moved to the Cullen-owned server CW-NIX01 (10 Dec 2026);
    # docs/wiki/services/cullen-wan-usage.md.
    nixCaches = {
      enable = true;
      profile = "internal";
    };
    update = {
      enable = true;
      collectGarbage = true;
      trim = false; # Redundant with service disable, but good for clarity
    };
    ssh.enable = true;
    # Tailscale runs on the WINDOWS host, not in WSL (a second tailscaled fought
    # the host's and broke connectivity). SSH-from-tailnet is bridged via a
    # Windows-side netsh portproxy + scheduled task — see
    # docs/wiki/infrastructure/wsl-tailscale-ssh.md
    tailscale.enable = false;

    # forgejo#2: widen the deploy-trigger key's source pin so `fleet-deploy wsl`
    # works. Because of the portproxy above, wsl's sshd sees EVERY connection
    # from the WSL vEthernet gateway (172.26.224.1, in 172.16.0.0/12) — NOT
    # doc1's tailnet IP — so the default from="100.64.0.0/10,192.168.1.0/24"
    # rejects the trigger key (publickey denial). The WSL bridge is wsl's ONLY
    # ingress, so pinning to 172.16/12 is equivalent to LAN-pinning a normal
    # host; the key is still doc1-only + forced-command (systemctl start
    # nixos-upgrade, nothing else). 172.16/12 (not the exact gateway IP) tolerates
    # WSL reassigning the bridge subnet across restarts.
    fleetDeploy.triggerFrom = "100.64.0.0/10,192.168.1.0/24,172.16.0.0/12";
    mounts = {
      # forgejo#4: DO NOT re-enable the shared automount here. That module mounts
      # the WHOLE tower data share RW on *any* filesystem access, so a ransomware
      # crawler on this least-trusted (Cullen-site) box silently mounts and
      # encrypts the entire home NAS overnight — and the NAS can't snapshot to
      # roll back. wsl instead uses an on-demand manual mount + idle/nightly
      # auto-unmount, defined in ./data-mounts.nix; ops-sync gets its own narrow
      # just-in-time mount scoped to the Cullen backup folder only.
      nfs.enable = false;
      drvfs = {
        enable = true;
        drives.z = {
          label = "Z:";
          mountPoint = "/mnt/z";
        };
      };
      # Reads the Cullen SMB share with rclone (userspace, no mount); no longer
      # reads the Windows Z: mapping. Credential:
      # secrets/hosts/wsl/ops-sync-cifs.cred.
      opsSync.enable = true;
      nfsMusic.enable = false;
    };
    services.cullen-dashboard.enable = true;
    # cullen.ablz.au is served from the Cullen-owned server's copy (CW-NIX01, LAN :8421);
    # only the tank-thermal API stays here with the OPC UA collector until the
    # SiteManager forwards to that server too.
    services.cullen-dashboard.upstreamHost = "192.168.100.203";
    # The dashboards' own name is dashboards.cullenwines.com.au (cullen-it):
    # cullen.ablz.au answers 301 there for about a month, apart from the
    # tank-thermal page and API, whose live data is still only here.
    services.cullen-dashboard.movedTo = "https://dashboards.cullenwines.com.au";
    # The paste board moved to the Cullen-owned server (paste.cullenwines.com.au,
    # cullen-it); paste.ablz.au only redirects there (vhost below) until bookmarks
    # have caught up. The localProxy entry keeps its cert and DNS record; nothing
    # listens on the port.
    localProxy.hosts = [
      {
        host = "paste.ablz.au";
        port = 8890;
      }
    ];
    # Serves the Cullen split-horizon vhosts for cullenDoc1Hosts (below).
    nginx.enable = true;
    # cullen-dashboard syncs Vinsight via /run/secrets/mcp/vinsight.env. Base
    # default is OFF fleet-wide (#234 scoped MCP creds to doc1). WSL is the host
    # that actually runs the dashboard, so it opts in to vinsight ONLY — none of
    # the infra-control tokens (pfsense/unifi/HA). Secret lives at
    # secrets/hosts/wsl/vinsight-mcp.env (WSL host key + editor + break-glass).
    mcp = {
      enable = true;
      vinsight.enable = true;
    };
  };

  # Cullen-LAN clients resolve these names to the Windows host, whose existing
  # :443 portproxy reaches this nginx. Keep doc1 as the only authority: each
  # vhost terminates TLS locally and proxies over the existing routed HTTPS
  # path to doc1. See docs/wiki/infrastructure/cullen-bd-split-dns.md.
  security.acme.certs = lib.genAttrs cullenDoc1Hosts (fqdn: {domain = fqdn;});
  services.nginx.virtualHosts =
    lib.genAttrs cullenDoc1Hosts (fqdn: {
      useACMEHost = fqdn;
      onlySSL = true;
      locations."/" = {
        proxyPass = "https://192.168.1.29:443";
        extraConfig = ''
          proxy_ssl_server_name on;
          proxy_ssl_name ${fqdn};
          proxy_ssl_verify on;
          # doc1's current Let’s Encrypt YE2 chain terminates at ISRG Root X1,
          # absent from WSL's generated CA bundle. Pin the public CA root (not
          # doc1's leaf) so upstream TLS remains verified across leaf rotation.
          proxy_ssl_trusted_certificate ${./isrg-root-x1.pem};
          # The current doc1 chain is leaf → YE2 → Root YE → ISRG Root X2 → X1;
          # nginx defaults to verify depth 1, which rejects it before X1 is read.
          proxy_ssl_verify_depth 4;
        '';
      };
    })
    // {
      # Server-level return runs before the proxy location is chosen.
      "paste.ablz.au".extraConfig = ''
        return 301 https://paste.cullenwines.com.au$request_uri;
      '';
    };

  # Suppress duplicate filesystem metric warnings for /run/user tmpfs
  services.prometheus.exporters.node.extraFlags = [
    "--collector.filesystem.mount-points-exclude=^/run/user"
  ];

  # Docker for container-based development/testing. forgejo#2: nixos is NO LONGER
  # in the `docker` group — docker-group membership is root-equivalent
  # (`docker run -v /:/host …`), which would have made the sudo lock above
  # pure theatre. The daemon stays enabled but is now root-only: use it via
  # `wsl -u root docker …` (or `sudo docker …` once a password is set). If you
  # want frictionless docker as nixos again WITHOUT the root door, switch to
  # rootless (`virtualisation.docker.rootless.enable`) — userns-isolated, no
  # root-equivalence — rather than re-adding the group.
  virtualisation.docker.enable = true;

  # 3. Standard WSL Configuration
  wsl.enable = true;
  wsl.defaultUser = hostConfig.user;

  environment.systemPackages = lib.mkOrder 3000 (with pkgs; [
    neovim
    gh
  ]);

  system.stateVersion = "25.05";
}
