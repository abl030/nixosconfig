# Host Definitions & Fleet Trust
# ============================
#
# 1. Host Identity
#    The attribute name (e.g., "epimetheus") serves as the unique ID for the host.
#    The 'sshAlias' is used for SSH config shortcuts (e.g., `ssh epi`).
#    The 'hostname' must match the machine's actual hostname (for NixOS config).
#
# 2. Host Trust (Public Keys)
#    This file acts as the source of truth for the fleet's 'known_hosts'.
#    Each host entry must have a 'publicKey' attribute containing its
#    /etc/ssh/ssh_host_ed25519_key.pub.
#
# 3. Git Signing Trust
#    Hosts that can author fleet-valid commits declare signingKeys. The private
#    half is a local signing-only key on that machine; never authorize it for
#    SSH login and never copy it to another host. Non-host service principals
#    live in the reserved _signingPrincipals attr.
#
#    MANUAL KEY RETRIEVAL:
#    If the script fails, run this on the target host to get the string:
#      $ cat /etc/ssh/ssh_host_ed25519_key.pub
#
let
  # The single fleet identity. Its PRIVATE half lives ONLY on the doc1 bastion
  # (deployIdentity = true there, false everywhere else — see modules/nixos/
  # services/ssh/default.nix). Every non-bastion host trusts it so doc1 can
  # reach them; no sibling holds it, so a popped sibling can't move laterally.
  fleetIdentity = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBJGtuf5SnPd15Io+v5NYLieF3cNjTD1KWSBVXnZkzxNfC5vRFpJvmD1wDcFLHYLcWHM9ZVUyPBhNauaolZb/3/k488L3XZGr0ndylhrzzn09icQxV8gODQ+YYK6arBw/5g== master-fleet-identity";
  # Pre-PQ-migration ed25519 identity: trusted only until the cutover lands.
  fleetIdentityLegacy = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDGR7mbMKs8alVN4K1ynvqT5K3KcXdeqlV77QQS0K1qy master-fleet-identity-legacy";

  # What every non-bastion (sibling) host trusts: the bastion's resident key
  # only. Phone + pihole keys deliberately excluded here — reach siblings via
  # the doc1 stepping-stone. See issue #270.
  fleetKeys = [fleetIdentity fleetIdentityLegacy];

  # Phone (Termux on Galaxy A55) — separate identity, revocable if lost. Reaches
  # the doc1 bastion only; never a sibling. (Old root@pihole key dropped in #270.)
  phoneKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHmUU7BKMmjF53n0uCOg1w6uRe1erG13nembAiIE8ybN phone-fleet@s-a55";

  # doc1 bastion entry keys — per-device, passphrase-protected, also on GitHub.
  # Authorized on doc1 ONLY (the bastion's front door); siblings never trust these.
  bastionDeviceKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBl/6XgvT5NLe1R0Yu0Lduy/4nYnyDgAufGFppUJfUom abl030@epimetheus-bastion"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPyOTF8UNEwGkxNpzcdetGGShyX6aAG3BBk/8jLeCg11 abl030@framework-bastion"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEmXjAlxENRxMQ1qmw/K5nsLiHLFByywTqQdotRAye79 abl030@wsl-bastion"
  ];

  # doc1's front door trusts ONLY these: the per-device entry keys + the phone,
  # each pinned with from= so a key only works from inside the tailnet or home
  # LAN — never the open internet. No fleet key / pihole inbound. The passphrase
  # on each key is the real gate; from= bounds where it can be presented. #270.
  bastionFrom = ''from="100.64.0.0/10,192.168.1.0/24"'';
  bastionKeys = map (k: "${bastionFrom} ${k}") (bastionDeviceKeys ++ [phoneKey]);

  gitSigningKeys = {
    epimetheus = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJbk76ibG3QuI4hpHytjt+fcib3DwS56/ZcRSL3+Rktq git-signing:epimetheus";
    framework = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIArtfNPWfiwfos9DXYYUE5nSNj2M0ALCz2TwU5NsxBjm git-signing:framework";
    wsl = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAII5iTwmDvCAemE2p9vm0aOOj9oFnCwQZC9JQQAQnSnTE git-signing:wsl";
    proxmox-vm = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIp/G54mPRjf5aZIZIrqFC065w1SHAz4oJethLkep0mO git-signing:proxmox-vm";
    nixBot = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOzUflpYoSH5vtyQiEYy4vI/KiCQqkpDKV9EtZMUvpZV git-signing:nix-bot";
    forgejoMerge = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFHbnp0jItnexAICg9EAu0N0WS0ib1jASIwuApgpyOAi forgejo-merge@doc2";
    # P-384 replacements (PQ migration); the ed25519 entries above go at cutover.
    epimetheusP384 = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBEdNuTqJRiARHGU+xOHMCSIM4ttDM1FzZAzh3fya6PmGojz4Z/mnB54zTIDkIVCnnV3t/2tAv9t9OvDd9ttCY1VbNkD8A892AGw8qfb7wuJQeWcvoccmPRGX9ZOCt9duEw== git-signing:epimetheus";
    frameworkP384 = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBCuZbM/a3+c3urLdiBrRta4nRK8RKszVJ5cUc1RSpx81vZCD7JiFNli6ThJfMTZyquuZuoGETi5OUF8PUwa/DTEc016lLm+TUVD6TkLOJa1v2cglaWdY12OOU8Nc0PKUFQ== git-signing:framework";
    wslP384 = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBLhG8AYHZAGg9jQsiI7vVhO0E6xq0WqSIhX5fZUGITpODo8I5J3+MctzwJJI7sGNM5li28W4/WqZgb1NdD+KHloOdOXvep8/+0fbX8NabEbq9DrRhjCBqSE7LSPspiicNg== git-signing:wsl";
    "proxmox-vmP384" = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBKwXTKnuqxvWA0PzH5/Xq6fY3TfmEBIK2DOXZETIbaE5UkJUlZAmnx9hQthxRdy8luqapEcNYdhld5rbuVQxyW4t1Lcyw3t0KRc7ZlHAq6sfxavSN2jwE6xGDiwpmGFrOQ== git-signing:proxmox-vm";
    nixBotP384 = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBIOKrfvDTkZoVsi5NUaz/V7ygySR40iN9J9cfCAL+88BHh75Qe73vxa0jyKlzeAxTME3NT8q6fUSHEIYxThJ/9y5Ii08gTcpFKAgcuY+utYfsCzsXWNzxLIAuh7xlhzIjQ== git-signing:nix-bot";
    forgejoMergeP384 = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBAg8XPvwY8iiG5ap9HBhKY1no1/nJKkhSU7hw5BcP1rk3uv2Hr8k8y4heEpM1W498RD+m8EMOKCM/xLJe74VKmKHTv4Wb9+fr5EpFnIMtnfLfL1Bv/GmUEO3ZrNGTlXIIQ== forgejo-merge@doc2";
  };
in {
  _signingPrincipals = [
    {
      principal = "nix bot <acme@ablz.au>";
      key = gitSigningKeys.nixBot;
    }
    {
      principal = "nix bot <acme@ablz.au>";
      key = gitSigningKeys.nixBotP384;
    }
    {
      # This key is constrained by fleet-update and rolling-flake-update to
      # deterministic two-parent merges with the Forgejo committer identity.
      principal = "forgejo-merge@doc2";
      key = gitSigningKeys.forgejoMerge;
    }
    {
      principal = "forgejo-merge@doc2";
      key = gitSigningKeys.forgejoMergeP384;
    }
  ];

  epimetheus = {
    configurationFile = ./hosts/epi/configuration.nix;
    homeFile = ./hosts/epi/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030";
    hostname = "epimetheus";
    sshAlias = "epi";
    # Reach epi over its LAN IP, not the tailnet. The Tailscale ACL went
    # default-deny (#239, 2026-06-21) and doc1→epi tcp:22 isn't granted, so the
    # bare `epimetheus` MagicDNS name resolves to the (blocked) tailnet IP and
    # `ssh epi` hangs. The LAN path is fine; pin the matchBlock + known_hosts to
    # the IP. (Same sshHostName override the wsl entry uses for its forward.)
    sshHostName = "192.168.1.5";
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBGvNiw7QRruQha6xLP7HAtpXtLIsj9iApS1kaoYWaCcote8E8i3yTFThHWzh9MLCXWWuQAkf0Y1IfrJjDmxxcYr+sm+y5QDTp7BzPwqRKMfXBlS/WWry1mrs9r1eFvZhLQ==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAclccqNK6hYyqi3mOnGQveQKSMyPTdiDdQMSUbWbpLmWWvb6WC4VkYj5X0EsOG+npi5MnR/dIEmNtZ7dYp+UMaqOq7m9w6aRhtwyZ/NeVqrvHIadQ0AX+ZXuha5dB7k7lqRbKRdqlircSe2gBdSi+caihNDZtlOvq/6+FGyH/7wROHQhLJH1WEaWPgG0hKfGQvRXEY0KcZRqI7mKV9mHx3QGAE4g8BiLlcVilWjf1iNeIiZOydlQzpFVuJcF4+ysnQDJHfneY0fXsnjiEPJa6/u96SUJrZJzdmYN1BWYLx6+TI7vUU/6KAFfvgmV+5vAdzuIL3UnfOLocenj1YUA+0RAJBJZ8IHAT1vT75QW543n5GKrnt3zoX2W2KTqsjwff9bzZwBN6bynPIkm3B0lCY6yaqs8fl7twF4dPkagobe8nyUc+wQiCVQGUIrYxYpbQVceRdAXcPhDTv7OYVnJQoAgdcxVwjfLEMD19VCsgbtXSRMmEBufZlTzOGPbNeLgzVqYkYO0U0FXGoxDNtCtxlog4K/RkzXAEoNZBpbwZO2+5Woi8vADvZ7Ve4X5ZCH/HQVLqQJL2KuQV7/uO/LE4xAK9xaOvHqu5X6ecn5K8KdDFUKpdXSBUTwhhgy/Jxjy4b680ku/faGYtiDfI5sqC2UazzO83zStvN2cfJc3mRGf+rZhzuzQpDuXjFtxPJSxKkmtLHYMGn+NEcve65FSZlCls7Xpr9TzZdNikkUoy9sXl/d+cWCE0DKEl+vWU4Yc1Hm9qXlxtfiJO7yKPlRAEOxo+2SOXujaReng9e79FiqeF8egM+vrtoCfgEZKEHE478tjHuQzytPZVI1UvoXKdI2kXc5WdOmt2Vi9KwtB3OiywizfLQR4YV5T/Ix+1Ys2M4x22Z3OOAe6lPWMJZ5cFoPBKJuGSC/zl0D/8HoHE3E0xTgK0Qnn4x9hg64Ia/T45dfkVfpeEx2tVWMKNVdRKzztbu6as5mS8nYDZSH+wegQNp3Ht3GKbnRekyDJckGruLmWsRbSbh3H7VqZyHQ6NW0YqpyV1zivx7qAIJ0WTHzKd7zOps1qdk0xrczEzB42EhNPnChyQWmN3QgRPs5Lmk4uoDralomcQnzpkFqzvB5Dz3DD89zRvJdppAOQlZqdFBqWRvttNhjesKdHla4cOAB8WT3BrKEssb932nMrec72Rj2sXpKE1kcZGTG2UWTrg+QFOs87QkLSDi8mlOtm35ptWpJcI3rq0XKCBell9kqdqQGBchX683tRNuKk9EV6Y8nFwCOV0HN12Z8dlGk2IKDBrJZ/sSFX2897KvvZd4iR7ePCiETTszTik98qRlplpFtZcusnMieCQgTkP7qBA/uQ3oUJQfdOJaQYr3zBJU5fxVuutrxYOhDSBdJx0sbWFvlXziDUW2mL3uwvEIz+ljWYJxwhXMCgFknw9mrfCDpff89+UjpNKDSbQJ9NZBDhxgoWGegczVTMP41QbB1wSIUhOwdnBFKqjLgx88R0P6bRph3VLblnnwViJ0KjHXNCAw2JbUJYaRpd83AVCPTyZ3a5K757HyNlHw6kXhynVUW4HONKTqWTv81CO4h1rMslf1HCgF84eiCZB7whY5HZs3AXbOKcLJsjOfe9lVjceR7FZTedetPXo3TcIdSmfAmslO31yAIrryR9zkZtTbXCs/w+1lvAm+/vnZKyHMXrYFOQFqoXx5lm/nAjps4PFpf7pXrgjXeH268G/Zt/MYiGe7ssdGRymFozocRTzITicUJNTXlhhkZJSa7i5nGKsM1RY"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGuTUS6W9BBOpoDWU7f1jUtlA3B1niCfEtuutfIKPYdr"
    ];
    authorizedKeys = fleetKeys;
    # forgejo#2: LOCKED by default (homelab.fleetDeploy.role defaults to
    # "locked" → no passwordless sudo; the passwordless nixos-rebuild grant in
    # configuration.nix is removed). Interactive workstation: abl030 has a
    # password = break-glass + interactive deploy path.
    signingKeys = [
      {
        principal = "abl030@epimetheus";
        key = gitSigningKeys.epimetheus;
      }
      {
        principal = "abl030@epimetheus";
        key = gitSigningKeys.epimetheusP384;
        primary = true;
        privateKeyPath = "/home/abl030/.ssh/id_ecdsa384_git_sign";
      }
    ];
    syncthingDeviceId = "ZUEV7QP-JVG3ZE3-UIVJBSW-RMJ55TN-ZJRBGBX-5442PJS-3A2SMMI-RU7NAAX";
  };

  caddy = {
    configurationFile = ./hosts/caddy/configuration-lxc.nix;
    homeFile = ./hosts/caddy/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030";
    hostname = "caddy";
    # LAN IP of the caddy LXC (CT 108). Cut over from the temporary .60 build-out
    # IP once the old Ubuntu caddy VM was stopped (edge-services migration).
    localIp = "192.168.1.6";
    # Reach caddy over LAN, not MagicDNS: on 2026-07-03 tailscaled was down for
    # ~14h (missing CT TUN device) and `ssh caddy` + the nightly push-deploy
    # trigger both timed out on the dead tailnet address. The LAN IP keeps the
    # deploy path independent of tailnet state (same pattern as wsl).
    sshHostName = "192.168.1.6";
    sshAlias = "cad";
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBMHjDsNsZRVUi+owSFrfcRM/bKKHCNr8jwQ5z7n3p9p6HaZtP98WPjY2T0BVHuRo1Z/4ecHZ5i7srkdDw+ECxE6U2+5dACgb8FTlrz+A4+p/dJK6Uq4/umRluLx5GBDLsA==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAUQdBsU5m7o3pbBL7nNHp26APyB4xbvPbxyT82ICGVYE/tLQvZGO8XgDx4pxLRh268EUEkFhqhGA6ITwx0UJlfmNjJ3NNNIzrY3xymQY8LYLBm87IekBaVyWkgDfgbsK5QdHm/mEACOLqkoUeAPfFF6eCnFfrF1hhsE9raI3Z8R1kMMqztya+PwAIcIGdSNUgQNwoe6acH5GaF0aLGGGoWxDe7/RBznAlbBvAtnYFhx5aNSQPu7jbh8YzxM6jelOgHDChfcD3fFYKgLw0Q/MymksbHQUE5hnCwJJbNx+y7nvmjyfiK9rRSNMcItAprj7G8vKJVRjjUlA/8Ksb+ONRQ22cKROGZksNZqIUXkcZacZXyYwZaqsbJc2yj7rwq8seo/DtnSggHSAc3/KJKfCqczNoKZNrzHCD/d1HJ9ENqbg4/pcRqwVtW0KsCkHACRN+o4ZrYc9oT+JG9ZdA32lznL/QCL/UKvwaATBLymTF97fC+JvIyG9irSKpA5fM0mpl+Xh7jdX1qmENUM9owwvcvCKQwnJvLXAAy18VheWOmk5D0dwGvFTf300xx2cgn6HDuyyfJ1qbJMZYfixwCbZLlLI9DcZ4SOiHXS2O2sD7NfC63JNLWe0CY4b4z9yzCMUwy36xKdTAx7n3lqKKdKwsQNAGpgxG1C8QbTJhup0RJPeDA6b7a7gF2JdixqjPKO0inOtS1QhPv0pAkDc6X+pAoiHJlgLPPMT45Zdwv1fc0YZ0jzPshmxWg8YYt8ro1LYJ8nYjlzj0+LGEk73j962TvQVs3TDGceWuXXTSEXD0eBgE2eR8Z4vsLCHDJi2JJcrImaz+1mpKjFw4bA+WXQMOf4rGm77pNzLEipWAxZQLX2clvFhRkv3Gzp7TSkwqmravMv3NjjbFRinbgTUbhENDlVwsbUBhvmHVqgkNb4whsb5C8pqw5ctemBZgVn3dn4oe8HmhKWZ1yVaoAKCb5XocAjzBHfQzT+JjsEMX+yCqvww045AHhw7p7moFYa3g20gztTYEp/bVmyG7wwBt96064QaqUWkJuwfqnn444K9rlJZ1/TSllDr3yx21YHI9G0aG/n4RyDduFMFrjRfLMAbtBUbMaUZDNXAo/FyeC8FLFLODwxx6rg94X2/MBxxzcEabvie2TZPi1BFZbPBJGxOncz5Y/w8g8t1dnow2HT45Yd5HjT3gs6I9VcZbmSgBlE9bDob+UpWPvBKKCW/TMZcyqKakvaLezsQ/3/G2WLBLJNx6qktxl34ktGAvhhOiv4JQqEnMPuhPtNOGcBI2vk8YPXYPDUalqxYPkj9SRYlRt5X79+3a0VIoc9ORLtWiMjDd/EYfOKZMmQxccDUiK8tUR+ICNyzcMXORE9AXFYSV7By55ICJP0xQvtcIEVH7O4kFNrbRVice3UX1DUtXmuLbtieJzHH+a19yWyq+43HzCT5/zulapa+ktTB7tOpY7digAppPcMeVwnmdsUbNfXa9VwQTZ8KgDZC2gN6AvBm1PVxSzRdf23VGpFWhuC0iWbqB6lqMjXXthOa4H+je6z90BXSSgFIx5sRCwdq73CJuzcaU0ScwMZgX8oGM+wEIbHYLsVf+85Q0AdWKVe+uwqBX3M78IjX0ojcUUQyOzt4x6Rbd4aZqxqq1x5wWOEhf3A/s0CfSAsr6hT7owq3tR0U3jfJM5x82621ojcjawAmxxKm4HmErz6HtLcZQ2KM0/dVHer1C0vR+wosQJbHtfEpbmR9Lr7ww4u+AYdw8GmF2fl+rfwCuTzAuB/RdM4baQYwI"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICOXKdOCzhkvsqQFnHo7LAntR9fq9C4qAbWbz8N1ckj/"
    ];
    authorizedKeys = fleetKeys;
  };

  # kopia — the backup service, split off doc2 (forgejo#218). Unprivileged LXC
  # CT 111 on prom. Its sources are bind-mounted from prom (an unprivileged CT
  # cannot mount NFS), and the pfSense tree uses a raw rbind so ZFS child
  # datasets are actually traversable. See hosts/kopia/configuration-lxc.nix.
  kopia = {
    configurationFile = ./hosts/kopia/configuration-lxc.nix;
    homeFile = ./hosts/kopia/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030";
    hostname = "kopia";
    localIp = "192.168.1.46";
    sshHostName = "192.168.1.46";
    sshAlias = "kopia";
    privateFlakeAuth = false;
    atuinCredentials = false;
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBETRd+wkoejDsxTd34tjUPt4wVy0uuDyHq6II2yxT91rIINTAcOs/NyE+KmjdZVT7JidifikXH9R0jyUS5sR/ANJg4aTHXyXFAUXCVG/jRoCYGLldI1tuInDvr5FBM78iQ==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAEaUH7ZgMN095OXlMzP7G3GZ4q7c98nMdgjx2gK12Mby8fqSkgkKe/jD5pwKcm5tR3DMpcFmhP3W6bL6ZO9vSwTgKH4RyDjBKe7h3mNggg979rG0L1U4hp5HYmZVw2mhDEbeVyKeIN1nhtbu6k3H0/qn0ypqlklM5bcV+6Q37wFfyX+iddzlwYJbFAa0HGjVMwV4loVw45Z/HH5TXUMSbbUxppyn9tfPzG+CXrZ+1cpep3sogPsHStLMCRqUwwFvAQWwfMa0w3i83s4FvVKur+uKuPuUpIh1Z/yKGNGIWYRSOk8tQ5cavZQzzpD3bDV6UjGhgT7M3bqDEkL1UOd9Mv9PLe+ZFz7ctmW+K6m9q+g/5gy/AfA+zijKMB3180yIuXeIwe3I5mJAK39M8FM6G9AL4ARDYPZPv/6vMOh3DZpjDqq3dNzcbxrvHvUZL0zxe9rz3zSZmmPNL+uesCaAxnkyUaU+SZbx960yFzVsIoGwjmCrKoI+37W1T6ZpOm3d5Qw2fzMvZW9RLwQ+/RIyorqWDqSxNixYvUzDrNrDacXN1lJ8anykRvEsUAz65R8mJz2HG5EsFffhwlkKZhgK/0iXaKe5TeVEU23B4SgKvVBbIrO+IeN5cMtCA3vO1P4GG3UwdeZLq2LD3dHLXTpulbX61a+l+nXxnuL45n91QSn2xjHHtHNMwPsTWBy6WEhKI4qrWgL0WF7pPbLtnrY4hoLrH64t/y0jREtWRlU4Y904123S8SqdySMC5EhVh5i7QFzbksmxifbyPR+Eaen4h+18SC9R8NpBFtfwBHUGbQNnIHwf9MxqRnmtvwr+XVxfv/fcD4r74eYhReBSHm5QwnBXFV7lXlHMrepADZ4N02WGGJbw1H4u0Up9ueGH1uaDxH7bBF4Fwg/ksrFFPh6Y7/Eja9kfQJLzXS/ZvlPQ3uWCf5d7lfwlsXELhnZ/j0MfGe/1REtfM1/W4OSZwWNUMzcEArqGW/2pSvSn/BYduVhjFbYOh+x2bLKyGCUaWUZydUThCtHq+K4I6Yo7qA38KtXQIlYiwkvR+YdUPhwrnFgONu4wq2L+mBUIbGu2hMtUA95kckSm6DXpvUrLonWnbff7MxP9rkUDnZjgI2hHcN1fxlzRNUiQHZsIcy8mwND47fwoP/BxK5kMzDEaLaZix3QEybXeO5juaik6nXhOz7pPTWdrXWYU6WYNufXOMtv6/Dr/jqPuBn15Ka8VPfJSMwXxX4wlOk4b6/gwf/e3tQa+KoocfWvcVxZMKY7A1NubB+8cIU0VA+MvP682CaUQ9L70GboH/KiYk3ldoPXnxzXcSYaQa+9NFQnBYswph8D/RMeMN/D6LG/aDI7wDUvKfDArlTKLuk0uI2xKgeUMVqLGMtzSNlM1g+91E6fhy08c7BvNrDzdS5l2EXjq1gVFVV0iP9ekXfyZtpBY4q56zFZ8mvpd401IqTHoknzQOrOWW1v61etkYGWe0Hy3qnAjFnligYzb9Mnxqkvnvu3AaLTYLyKix4HLo76Im8tKQVOoHAkWAHXiQjv1+KdghDUNZg2vSHBgiqIzpQ35m5SO1vrP+9DvvndlNNZra6XmyEkUNcuaZFo0kQW1r++HgSEBw1qb1PrTHiKWsJtV86+5QSh1tcjH66XUE8AfZ/a6pCM0Zb0jJhc7ya7pWvtH1bqBxGJOnKl/4NC5N8MtbcohKQ8M+rYJc+nutn449dFzLi5YKneanARmOQLxYRqcJjjpMdpJd3slGjzQIUKz3isEOSDCPztcF8RPU5EoXz/PmfZFO"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHGF1Mo2rk+htyr2y6R//0iLOn+oMldf2ZqXwdXf9vno"
    ];
    authorizedKeys = fleetKeys;
  };

  musicbrainz = {
    configurationFile = ./hosts/musicbrainz/configuration-lxc.nix;
    homeFile = ./hosts/musicbrainz/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030";
    hostname = "musicbrainz";
    localIp = "192.168.1.43";
    sshHostName = "192.168.1.43";
    sshAlias = "mb";
    privateFlakeAuth = false;
    atuinCredentials = false;
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBKuvo9fouxwacyboBA0v2d4xWfcXkucbKWFtTLBfFSln+eCPdMqUgepO+rXgYtMgzVPgcVilVR2etgOT1CtK568umMsU35RzUIJaNJpGsxmHd8W2kA1FuPDOgN2hznZJLw==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAvXzBXyYXJKqhng40PBg8jxr+pddn26uIoCOeuLe9ds4t0pjWHOROei1l8tB94njidb/4tgSdu8YHAbAMjQnQ283cT26BxluESq4UFjod+/Koc6CvQA5GNosLqhbieOK8vWQjtFmY/U7NuxrKx5KGD8E+NwxwbVoTXzVpRmA+R4zj/fUcJBA1eLhEhdB/PWF66TphNUco1uB2cKNRiPAxBiwrfH1heyMJfkyW/6xESLsG0MwAumTcvJ31meZNJQhesxz5WIIAbkumlSgvHPla0n0eUkKl8Wx7hX5P9KPf7WxtGc18Ru+lhN69rS2+S9YhDpAyMeYRnupwmO/S9+IeVueijR3037TwFX6U4o/Q0KGLkoD0M5aIu5H5vGE3RJKEf/swlMYNXzvLknWRY/e8ls0JIkdinCa6PcwYlvDC6qMxdPI9IhBRZV+IounNWQ49JigVJeejk5B4hVWMqShv25C4QrU88yYE6QqkGNVCg5E08yIG/BROpvp91JrzFpMuVuozh2Ws47hDQYRaBD5Q62/aCGKfeSljbR2kb/x5wxTbTSL7w+huAecQVYMPIVVCY1cu5+SPjz73EKnBX5Gy5QWjTWXkZ9YSU6o8esVvaI741hR1+gp+I+NtLl2Igi/PqZh9+4MavbsKx76MJ9f4CUtyw5KFrrc5mnV0K9Z4QdyWkAOr3yfIgkea2Tv2RXNJF1LmlGTiVlnz2BeoFwwzw/oBt4/dgCDkCueTWB7pmHan23QkbRriyNzTSCAaWT0RmOJ80EfhnNETTWZXtQ3idnfQ9xRjizgfFqIG6r3J2vX5cyZfr5LvQkj6V5OMhxLNd1gYosHLIiWghhBGW1F8wL0pexK4xP1qWbUbPHySbwtHvGIgSSJb89xBjdAn3bth37uPy1JGD2p6ssC3bqbK5vIhyipw3MsFH51l/RVPuH6HXCd+43yODLaRo4LaeAogzwBQjQ/NWEyssqG/lNj/JLNuu+yZY9+hxoo009FvSdAQW3Vc1FAHZ3uFtYqv5SMg4pOMzrrzaRYvMPWkzw4dNoPspN1X34CXCW/qBpBskIksVbxotnzNGYKa9eSgzVBisbqooRisx7nCr/Q3frqcsXjT30jHrbWSSjYFwmjO2CRuaeOqhH6qR0ZU83gRPu9T17HCtdSTtOZ8KMwnwPFlnjmmmcOJA2zzJYxRAvC3D41l//Hfqfgiu6WUW5mVdg77SQZAHxi7wMGazU17dFUxncJFXvdjK1oOub2cR2yTJUuWCrI52hwnUue8JRNrT+s7aoHeJV4lrJYTDnzee84+Q76ct1A1F0r0lRRk/vISJe/lVvYYZwCiLp1s529kYoB2ogMdbl8KSUsERED5uM33oZOgvS9f8G5VbaGYUiyj9LHmJT843FvlBKxc4wbEph1T22Y1/Imt4zVEo9/GWNcWL8rk3HXgj6Pt9G/So9PSSFseRPBCUNa08IFOkJOxDvEngneAYH+86Nz57AKkUVTdf8ODBWryTMefxd1CGIIqTNibDHKtGonybPfTBmOYqLI2lKhFzUFj3cHfzo/mNStXXV7Dgo5pofaa0vrrUJvfdUs76uLESj7N63hfQfgaimXEzW46QuMxm0Q7yHIBTidCXQaPIejWODYoXEcrvjSqsd90wvw/LAe4tQrhyAkpjJgC5Wff4O9GgavceBRa1nVKn87v+SHAAzy0awI3fhwsXbjUGZ4J+cCfG3U4tuiQ0C83cP7lK52CHCfrq7Qq5//XGa0Bp6K9i9mkQPK08H8YKQJpa3sQ/Yq1ve30F0sA3G1k"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFl+37MytWD3tb0Qo2RSWWUrZ7tKc3GKK0xXJIwuKb04"
    ];
    authorizedKeys = fleetKeys;
  };

  discogs = {
    configurationFile = ./hosts/discogs/configuration-lxc.nix;
    homeFile = ./hosts/discogs/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030";
    hostname = "discogs";
    localIp = "192.168.1.44";
    sshHostName = "192.168.1.44";
    sshAlias = "discogs";
    privateFlakeAuth = false;
    atuinCredentials = false;
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBOprgHHCGJLz5VwCDpPgGivH9N33vrFWytAa+Y4HBnFBWYhJdhGGPGYx0upZh4lmWi8kUB8lhH2yfAs20vVLuiraMeFgWpIJsOj59gGc+qOk/BcKy3t2+ni/n1xd6VicPQ==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAOK6g6/LpzNS6F2sYK5ZSqzzgoIjPeAht5POBuE9ZPD5GIcaXg7OqHukA2Z4wGkOZ74t6oNyvKHlAsc6PbGzc/cnw6ceb8skemI7NYqlcgCLvxRNg7D4vZrkC09jxy6TsMs1i016MKlkWjxOmeBATgJKGYg+k5hdVLQWLYQyTjGRurjT7gvIzw8PPE6mV3WZX3ByXLs6/jo5hvS86DHMGxB9Ew305V+nEIUUSU+PpgcnxOByXXaifTHLnF5rfle3rFF9GseHHR5uq1SqGGrDPBoW9VEcFp+zmX0j7bv677DSPLK73P3AuvYuNwjxf0nBGKvEsPk4hrvlxMS4TyA5BFnM0JbChvdiiZEaIO1VRcuULihOlDFRJtsbszNxg6Kbv3IW36uDhJ+82YGRiSkiIBkdD+bRmiexyJeL4A+e08O4gPw6/R28thPcbHdJbq6LPbySIyTOxnMtpTxyqat2PN2o6LzKEDk19epcwdVIa8sgksMTV+b4G3ryPTU5F2ccdu6j90ZwOrrDvAS0epGjlQMOeby/nKUsnxnBPD3AcifFabknhVsRdzAYx4aqUpnrHrHvXUtq1WZdXsvL0SDHoBWSUbrvrpZAWmwL6j/lqXQfWFQG+UU85hELzCmPd7x2oc66qpn93fmxYCltURuFBD/1jIW2cq0fpiNhp8s9RrLb2/2ZmeOv1lg7vbaCF3lSteeh1ZjHz9ufukihuCD2vw1/ChBVvA56vv3JJBIL0EdHIZqZ4/MwKGNEjaklR5yEuYYfv/aXZEMNVa6su02ASH0VLjVpzCL4xRN3XUItGobLoc4WC8Earqg36ScYwr+NkeiqPJ3vpxb2LOtejP4F14+CiPrxNEFeECgVU9hlKMTl6D8JcadznVxPAibj72Io50UQmtn7n5Rrcy8HRHlbF/aCCuSxHco1ES+6hanytxS1r0cZTF+5uxdVr5WVAyHhuDr+mdbl13nadQFx7lqgT3ceh5Muftf5riSZrXDpXTNgpFBC0LN1Zn6/O5KdHcHTtaZj9jPuxPi4ypPpqcMSsnKxvtwtUM2MrgPiD6WrUxiUlwSC7JbVQ5JMWNgdq+whoYnHsQclCcNm4xGn+DjSQ52mbu+hPhvQhnHqnr78t0OLORkEsmR0PWlbmmrNKjDb8YutTQSwGCx9a6SicaXw993kT4+O4cvn0GbwdrvMm5MsuDNBcG5THbJkCEp5mSVVjbpTBx4sUpZHbBdWnAMHHEztecnEDh8Lqt71Us10gutZvdz3hkuIfZnfLYQuztAXQyJCLOul2njQP5PJ/B9fhhITOvsh9G1L3dSxVzspChmlIwXA7TlP4vCJxEZG5/4xYD2KtU7egEDweCmajMIaiCyCCWD55PzJZGeLN0YmAjwR1ihRaSfZ7umll2UcAmqkWpzuqLqekzq7ahndgaXmC2fwCfKVM3sQa+gdKAE07KozyLt9VEmFHgWetGlBfgjCNnegtXBdc/KO2XF5YF7TEeuQ/ffWWQBGP8CT6QlsgJcIV+8iCK0myub+iLvH4b6cnx3Grlitu0NxdYarbLfytHn+skbIYBRKnvhoCKkyat6C4yA9T4LTusu1bTFIhs5KnJth7Z4n28pIpAj+CUQs0TSGQffPEUJaBp+qddl+kgJFwoT1mhyX1XPz+PqNNPu6zJ1v9o0ezYNaP2dyZcpzmB3OYWqeqES8m++UeaP0hh6zsAQU6ItUaCvzAts90DrrBK4RZ8YT51AWstuBl1sAhWYQbk1zqzYd3Abv7XTBLkbL3tB/k0JUwPuwtgQrPAF2g"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDDvEW+z0C4FkrGN7IywOnmLq1GKNQ7Yl0Z48WKgcB7l"
    ];
    authorizedKeys = fleetKeys;
  };

  framework = {
    configurationFile = ./hosts/framework/configuration.nix;
    homeFile = ./hosts/framework/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030"; # keep as a plain string for Home Manager
    hostname = "framework";
    sshAlias = "fra";
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBA3nZ1kxvA14XmHVzssNJqGvfUBuo19gei3aKEjGggvws9HqFGlykEEi8nf7MUhTCOjVtZN4iJbHF+gPtQhWppZeLwBJo7Cfy6KYQNCvYYqakP6IK7qgHcGQZu43l4s6OA==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAU/oURqmbyq8ewmMk/QSJrwPJVJKEQFB+ZceOfEOefqrkf/KSZxbRsDX/lI7XEgYG1VBQpfFHXWvQQ/zJ0jtsr+x1sAxTaeKuRv5uJuL7DaqjfHLyEsWoo2HnU4LOkuLRGR4yxU3QtoP7WjR5Dz9qm5biYaLH4bJxgKWI2rz6vNV3QVa9hntk4d51/ZkSqW478cAzw/OjcG+FVbKq9Ii6+skagxynBm8v/0L1IQamBKVKBluUqxU9JTZmPpUXSt80UebU62C/URHr9XZwC/53Y1alz85aN1CyX3T6Ah2qHuEfRIqkA6XiJfjW8uVEOUFp9RPwKYfUolTf2AVTIu+90tCNbxTEs3LK3kT8cGLeQzRYT5aBIz+Y2LdCcU1FqNtCCs+FTcQBmFVxR3vYcjkqdJth+HVqStWaMMRowtLh0CqsI1fMeL7Yk2zQ8W7kaKA6pVv1z7pS7p1iOyW3T/d7qZFUe9zrGRaI22Sc//dcRh6T/K0MAUHmTI5z+85BbKA7SIU0bkUFFOTY9Oxq7LU4XIfdAhQdfHEwjalcH4XerQs1H5jm7k89PUx6V667JJarBNhNME1Oxw1ltNOCsEWSbjukhU/oWbhGzmO1ZMs1AQuYfLsG/mr+2dCBYAZW0p1pAY/++eDw21zM7uCW+K1Los8+iKNHKSf8/t85Sv3NQBdR7tmdlnkL8LMuPYVlukawg5cQw42+qp0ULyg+unsQr0Vnktvgjp1YfAtc/MCiq77TV61TE0wBkElqvGS71GwAK6XsFlmer7hDbzFAnTlvEbmvDRA3gIqQ76e7/MoP58RKiitbMVw6eoWCxoUP7rVAsN3FRylqZdD/fOp4M5Mg6i4soyvcwLhLNNFquY2dFAnaVz/I3AY+xciq1HN6Q1vowjs2UZyVXHCu+L8KWFEb+1xnrkbL7tIRntbxhhBd/bJD6DnAlvPukqlSscjlzQC2ntDByJ53hw3V1VhElV6qmL8/WzKa/I1VGsFs22ykz4O/PH3h6FOfGTsr6fd3uuCS5+80x8Ut9Xx9LI/yPVGoOGMyLEJxGvy7pgW3HM661d46u2wPMMwVnlMaFqd1O5Sfd6b9hmFDxOAxHY+JLE16UbUY/Q+sVl1c3MT25eG1W9lTQjz/07SpcvKWBGpghY8mBJ6m/4VfeFAoF+nKsgi6Fb4JekwsM5wBA80SkoZ856oaDVues4NxGkYMxQTiUP5cli8bDpY0sxp725Pk3KO0L88P2+pbfKGVgyhAa2Mpuq870mJ5yutYGMO2G2xSLmeayTxPi963YMoqy/LWU/R4353WfXjFU/rVbXiMkgeFAijVukoVz47iwb7vbjgw2xgeuy55XF9HX9M0VNXKTv9Hzd5PJrbl11+SjZ0s9FcKzi65j7zecji2FaJsm3WOd2Af84ADzpxj+CVsDSXeiWiC/qw0FbR7tr9078DSh8pFsyp+UlJfkmw6jvjJDKo2j0knvfuKL1h+65LDhWRDiHO5MNKBhKooZH9o30ImkBhKWD8C8nCwdakXFnRcp0nIkoLWevPJlNE+zxAlHojO66bGA8UQxxyKBuFkzU1fIftr7M45OL0nBe7ZHLrviFjYYqjRWppjaX+bXg4l0ocMoyb9gEqIuRKgRTciBqwIXLtsLBUJxTgXYx2pAisIjJyOMBRTMdon1OZPU5KWdaJJ9BG6JPNa9y44ZvLUXpSsgTz0mERkiJv2rcQig+j5+gIRp1Nam/44xKhuiwZ6IVSPNXxOCcTaaWjQtbh4hTQD8YGzvGLjkGFK7/+trhd0+UL7fiaL"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP0atvH47232nLwq1b4P7583cj+WGJYHU4vx/4lgtNgl"
    ];
    authorizedKeys = fleetKeys;
    # forgejo#2: LOCKED by default (homelab.fleetDeploy.role defaults to
    # "locked" → no passwordless sudo; the passwordless nixos-rebuild grant in
    # configuration.nix removed). Laptop: abl030 has a password = break-glass +
    # interactive deploy path.
    signingKeys = [
      {
        principal = "abl030@framework";
        key = gitSigningKeys.framework;
      }
      {
        principal = "abl030@framework";
        key = gitSigningKeys.frameworkP384;
        primary = true;
        privateKeyPath = "/home/abl030/.ssh/id_ecdsa384_git_sign";
      }
    ];
    syncthingDeviceId = "Z4IPNF4-564WG7C-IYNIPPN-WSQHH74-RCBMJV3-KIJ3PJT-KS4HBF3-JVDPWAY";
  };

  wsl = {
    configurationFile = ./hosts/wsl/configuration.nix;
    homeFile = ./hosts/wsl/home.nix;
    user = "nixos";
    homeDirectory = "/home/nixos";
    hostname = "wsl"; # Added to match ssh.nix
    sshAlias = "wsl"; # Added to match ssh.nix
    # The WSL VM has no Tailscale identity of its own; it's reached over the
    # tailnet at the WINDOWS host, which port-forwards its Tailscale-IP:22 into
    # the VM's sshd. `ssh wsl` therefore targets the Windows MagicDNS name, not
    # "wsl". The host key presented there is still this VM's (root@wsl), so the
    # publicKey below stays correct. See docs/wiki/infrastructure/wsl-tailscale-ssh.md
    sshHostName = "laptop-btibh4ie"; # Windows host MagicDNS name (Tailscale IP 100.75.246.114)
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBKLBQrwp18Bd/hXkZBFu1KD3b4crJOk2hMPGHIXctaZrVvtwDYvxJTiGrwmBWHDxDWog5UCVsSjceKLOgOujjPwzVPSS4xBem712uE2tzpj3C25o6avN+Pwl5L2k0tGg1Q==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAauTkFQtOxpFQSE1r6wfz9F/T7W+TD63EN58vrHM4LZqZ1roBxtaAueHOfRhpwshTf2zNyUD65/LbKVsdM5psffU28NcD+0/HlSvznoZa72eVJeKdceRzgpbqMrm5YGRrGrbwk6Z2gYjVMY9e/LTvEohA7LvFfBxs47OR68uccUlxI+BBI4ZuS569ljKvAdAaP5b3GbMD1PLpAh7uJyuqx3m8GsYWeLg1glAyKuMQs+ZuxD37mqcc+mz39ivbKA6UeNxnSUCEyM/7/uoEoDsOYGEZcAEwS0WO1s6Q0RwES3zSEzytxq+/5onI4nbxXACitPUzG0/Ecn5Y4P19+kWcoCFSrmWBCfqY58SFJt96rqXLd3+ustofbli5mMYm8dQ4LVPrZVKRu5O1vZEp3zbFheuNEwEd17uGqzW5Y09KLcbgk4MT+9zy4zyt9Ez46eloggI9xn/cVdLeM8uG+6t+qSod2uxlDvlOMaikCQq/7SflPRAzwq4TJbtKMLJvXLISzVz9dKnifH7P1QhziPdS0MhRxl7faVXv9G0EoQuIWmJfPualdDWXM52Z2HgWIMSkuAQDrg2m8dGHF+mQ5N52O82PPRjKg9ZOgmMr8CCRealjPAjUjp9D3dCWin88eMlOolNEHAYkKKwXP1V1IOqOp4con8yVLgZi5xt2SpG9r1dSPzyWVIWHT7L663ufJfJLsxgBsX4HvHzECxfDkwmos1clWW/hPAXgXLL21GzWbvXddsolj0zAU7posVWJglK06v6Y5hXjPBtXePKpuYOvI1HnKZlgBzybnJemmUe+K4IjmXg7jQfCfbaZ3o1ne4KFP5EAJ7x955ZWFN6ZASbCBvOtBWpz3Fpj5iajxp5Whf5jYdXNUwHuBQ+4mWI5uWck94E3OKbCwZeNmhs0fwj3zkG7UI0zRDTtshNoO/9BzIi2O7fd27Pvc+gJB85SLyYaKUv+afw4cx7w4sYhoDh3IhA8wanOnx2Mv1ryZsmblIR7Jh84xJUb7mPNP9rAALIae3lhxiGdzV14wuFzFitSmOcRBOhdTpuS8DfZR+W3S3iQ5fVStwX/w882K0DBuPhjKTp7ntirQ3LhKZv974/dOJgcj4znsnvEOznhi/at1E4fxkLMqqYhoTSjPp/Y8V5aXB1TDCbaiCZBRnDF4DvmLTxjU81Gr3E5x9rCxyQjgNR0itoh6QhzaYBZZgKAsCS7CYa4AfL/GIWn8CCX9YjhK50BKNgywra0va/IKVR4CD9poCagde9DtBzuwpxr5aP5eF+D7hhWnMvbq0vFid0UFEsIjUzIw86IL1bjGNRORBYKN4CkPBwVlbbVUipa/ulU59+FIjJ6ByxOutdNJ9yRNXxL/Mb4biSrxSHGXhAUG6K92U2FgNfIjHS2McJxczgfOnre6O+W7ajMQsBs4rOwvCwbO9qGJq0/+tc852CaDv2O0XKQAdd1eoCF9O3yhaJzlic4vHiLMHyrKSYqzhtLHk3RN2CLw43GV3IHP+pX/8LzOTQ0qpozyO1APFmm1hOiCzx1iAKjKEuKsPBQ1a/ARqSMYU72Pmjgfx1M1EGNspKQ7GRae0N6OLrnD7xJrnmPdT315g9zlFM0fNwxWayJ8BY5b+KlmxBlR4m/V4ITKYzU3DAPNJeUsDY9K/sibZrU0Gn2W5eBiFnQ4rkkw1AsA5opkFqMc2Gq58TqvRcdYLgjcvXqv7kUInSvkrXucZm49e9lAmHtNXt6UDBpM70RFnfYka0uVMOcU0wN1QAe5Huob3aPCsIBV3tpBiYIYkmF"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJFKj3zCDzBVEYSUTyCN4QIDU5S8uUP/NdPi0T8wk0HF"
    ];
    authorizedKeys = fleetKeys;
    signingKeys = [
      {
        principal = "abl030@wsl";
        key = gitSigningKeys.wsl;
      }
      {
        principal = "abl030@wsl";
        key = gitSigningKeys.wslP384;
        primary = true;
        privateKeyPath = "/home/nixos/.ssh/id_ecdsa384_git_sign";
      }
    ];
    # forgejo#2: LOCKED by default (role defaults to "locked"). nixos has no
    # usable password here, so interactive sudo won't work until one is set —
    # but `wsl -u root` from Windows is always root with no password (the WSL
    # "console" break-glass), so this is NOT a hard lockout. To enable
    # interactive sudo: `wsl -u root passwd nixos`. Deploy via the nightly
    # nixos-upgrade timer or `wsl -u root fleet-update`; `fleet-deploy wsl` also
    # works once the widened triggerFrom (configuration.nix — the Windows
    # portproxy makes wsl's sshd see connections from the WSL bridge, not the
    # tailnet) has landed.
    # forgejo#4: wsl is deliberately OUT of the fleet Syncthing mesh. Removing its
    # syncthingDeviceId both stops syncthing on wsl (the module's config is gated
    # on `hostConfig ? syncthingDeviceId`) and drops wsl as a peer from every other
    # member's device list (built from hosts WITH an id). Cullen-isolation (#239)
    # wants the least standing reach into the fleet; a full-copy sync mesh is the
    # opposite, and can't hold the whole NAS anyway. Wider home NAS access stays
    # behind hosts/wsl/data-mounts.nix. The native Windows Syncthing client
    # independently receives only doc2's Scans folder.
    # Windows host LAN IP at the Cullen office. Cloudflare A records for
    # services exposed via homelab.localProxy point here; Windows then
    # port-forwards 443 into the WSL VM's eth0.
    localIp = "192.168.100.128";
  };

  proxmox-vm = {
    configurationFile = ./hosts/proxmox-vm/configuration.nix;
    homeFile = ./hosts/proxmox-vm/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030";
    hostname = "proxmox-vm"; # Note: ssh.nix used "nixos", assuming "proxmox-vm" is the correct Tailscale name
    sshAlias = "doc1";
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBLU87c9/d0WyoejUzqefBp8ts1duR7VNd5kY1wcuJy2YAXUstmu/jO6DPcTM4JW4Sy7Yt6Ariw+f/n8SBnID9MRb2M2IDadrrFF73FU68Si0Pgh7X1IHtM90y2lKMHLYsA==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAFvnyEzBhylzQswtJOaqdFPX6pIqnCNacziMs5lrwUnxViovBfPvo4zExYezjBHppnryKNtQXWxJVm7nmQHqDcCbagplCdiyuHq1jdnV2Fal2Ex2BTrB+3aa8PUTh0bpP+U4m5we+GkAiK1KSs0BRHzro/o+KeES2THGWTJ7iP2+4mMY8jnvmLzynSti6XR03B0XJSLUpoz+ifLsVCI/opdcpjtEE3BOrCNdMYM3OE8WKuIca0/O7nF/mfnv31JqI84+1lLrsj0RjOaTNlSFY2XxIT4rywkhDxEF85cGYQYspGa5a5OdzXn4GQ4C/KWh4B0Ug9GiFkK1WETawppBfMnVtVp7xdkqng4941ZoQ8hF2NyhdzffSVjJYTgA2c+FgY+zPwH5PDY4ATadiU43XENb0mGrc4BwGF25G+BFcR38L/6L5fgA7W1TVZ+/OmmBNIpJUauYEaKFkYI2GxSfKN1q8HFk+XIAbeoZFCcRwBPWbPI+W2A7Ts4KCDptU0ILaFi4CG7xA4OqSjFJvka2IJMG2jTKBvihCvA5Z4ylU9O/a4yc1+UC67szbmehKYtlQSIXb2rv0mQPewXaMJeVjf9kPeaRbAvY9Q7K/IuzQwHs83XRWSi7BfQu2WUSlFOha7bo2oJ23GXVaKjk8DJe1Vv5jNPLmYuFCPvWR9lplKwu4yEsMa3UPxkvpSHyKdiBY4woHSWyi5u9ocDATXEhXpEyxihsHKhFZkaWKnnCMfYMH44pmYJ1tEyAZ1FCnAt+oB7qoS2mloFtvdEwKdinltvqZOM/UtY8O7GQT0zjBrqNPm9jwKrDqYb0U3UKWO3Ux12422fy8KCdcseIxwXl1Xd2Uw5AHtAbB+iIuiKjhWUvsbUi5NylE/p86DoHOHp7JRlXL18MbHVSIV7183r69Wgr+d0Lo+l7ZhbqMuZnYEWcPdYs7En+75ZCPHsWeeFXuFBIi0iyQdxB2XQcP4ZjwJvU3sNBcOi90ZHmjaKbUaI0CSaM7hmrVm5Vr5C/uP6KovYVfzZEot0hC1U3qREdLKJuAL5OaDFNHXXW6Jqp1Mn/9OOhwmj9+r6kIbSj7Ylv5chc7HEe8aZGxRoTedG3I4PrUODRL1tXFTaNIRTqZ+kRjB0zgddV2hgnj5EVfyvFVJVu496HLgKaKhRKL+mkLPlQ0nv3nj3jJYQDQs0y8DZUy9MGuPJNYODlPhyMs+sX4uV9+CEwqH3sDovdpZwimgKFRck1HujMrjmg2jwFtkJdoIJvjrMzZMJoQFIrW5c5FNeKQxOJKWMsq267AqeWX8O0TNaX5qtMgBbLEPRxvSkOPT+/UiXHXqOHPIuQPeE50k1xrx3Rc2BWX3L8svYzhHRL45Ua7Nr+cr0lLjqt3RRBel+0qMCofzJ6FXHMQsMXvwsb1AYk4dYJq4APhENztXgS1RlxP6zHOxE4GwqpYkQdq7OQooSSWV9YOfZXfj6F6+s23V/Rzh3z2iZQvaFBLmHy71PlJ3S/E63n/1au/c2kD232FtowclZkAgwK1ObsRWqBqjKT7/97O5IdfO7P6aBymTQ52VYuYs+mnIB2g1nO4cwZz52h2l5MZfcFb4suHNQh7VUVZgZRDQjFAiX/VWlzt5Lh1RJm7NjbGWr8nN8BxaYChh9TwE3iStzOo3dm04IIj1bo2kQJVkkRg+ThhwnLnwiQ4itcPrYJOf/i557glu4bbHRtVof0KYdE85Ao3aMwxjp3OWAkPZpmLJfeh2TOx2ZiMpArrUhTEfSRm2vTu8TjrN6K5QVhFNkms4bzk"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOJrhodI7gb1zaitbZayGHtpc+CO3MfFHK1+DG4Y6IZw"
    ];
    # Step 4 (#270): doc1's front door = bastion keys ONLY (per-device entry keys
    # + phone, each from=-pinned to tailnet/LAN). No fleet/pihole inbound; the
    # fleet key it HOLDS (deployIdentity) is for reaching siblings, not entering.
    authorizedKeys = bastionKeys;
    # forgejo#2: the ONE bastion — passwordless sudo + the deploy-trigger key +
    # the `fleet-deploy` wrapper come from homelab.fleetDeploy.role = "bastion"
    # set in hosts/proxmox-vm/configuration.nix (the only host that may set it;
    # fleetBastionRoleCheck enforces exactly one).
    signingKeys = [
      {
        principal = "abl030@proxmox-vm";
        key = gitSigningKeys.proxmox-vm;
      }
      {
        principal = "abl030@proxmox-vm";
        key = gitSigningKeys."proxmox-vmP384";
        primary = true;
        privateKeyPath = "/home/abl030/.ssh/id_ecdsa384_git_sign";
      }
    ];
    # Narrow Git ownership exemption for a single music-tagging workspace on the
    # shared media mount. This only suppresses Git's ownership guard for abl030's
    # doc1 Git CLI; it grants no filesystem access. Do not replace with a
    # wildcard: shared /mnt/data paths remain untrusted unless named here with a
    # path-specific rationale.
    gitSafeDirectories = ["/mnt/data/Media/Music/tagging-workspace"];
    syncthingDeviceId = "YQV3LUJ-MDJZYGB-7S7G3EM-DG6JFRV-SMBEGXH-OM2YYHE-63YVDT7-EE5YMAI";
    localIp = "192.168.1.29";
    tailscaleIp = "100.89.160.60";
  };

  igpu = {
    # MIGRATED to an unprivileged Proxmox LXC (CT 107) — see
    # docs/wiki/infrastructure/igpu-lxc-migration.md. Was a VFIO-passthrough VM.
    configurationFile = ./hosts/igpu/configuration-lxc.nix;
    homeFile = ./hosts/igpu/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030";
    hostname = "igpu";
    localIp = "192.168.1.33";
    tailscaleIp = "100.99.161.18"; # was 100.112.123.5 (old VM); updated to CT's actual tailscale ip -4
    sshAlias = "igpu";
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBPzlq2X0fiMcXjHCH7UDsaAOCLWWSWKe0a+AdLYBYun5PtNuWjwV1cE5Is/J5P9Y45Pu/dCrnb12/91FoQM3FUK+RuDON+OVj+ShyV6ly+CR56RuZosmSMxEWiaUGXiaVw==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAj4mBFsTbZqqnnsV/rK2/68wzYE+/AaW4gurNtsPUEuPjBDzwUU2t5vq8DgRSnzNBgN6LzE9uGGTwYwzHp7qz6UNgLbjifz/+Bkj1092HAoSUPKUTQqZgtm6Ooyx5Qi2hVh9ZBeFaekLH94BcEzIITnk79YGHmrH5d9bNmPwZ6KmjHkmxaPX0NHJKAaydXZE0maDP0OYXpVRRkL3msT/NdgIxt/+3DcEbIYPyAYxpSTZQhGGzKsX9YkDzu67ZSgog+gvhliov2ereSR4KzsEshy13SpVfwLuzulbJJaeQBHgBxFffUwpTIl9WuoCfki1DvLmG1MBn5T/nJgEo83wanDvzCVpkt3nMn7pQ8qJ+CEkJgbHv4Eb4cvoWAMeIvs07KAPA/Wi/S60oL3pwcKyqG+gUQt4K9Ne30gWqywmcuo5tm/xxzZ1OQhXhUxyXaNOvuMZU/VWBsnCbdb4wcIe0YYQeMl4EVhMD4hp1Ym1nAZuL2cd6yXGbHQ0efekzTUZExuCTN440GrCoztstDahwT2sOQDCI12vOldohFTtwIuhn6/kDV031AzO/zkPXEfeuIcaFQUJu1jEI1IoEmvkMhxq5bBFSqfVVe4Z0tW3NX4lTwpdkluV7CDuuuIThtBkMs3KbInhzUEjwelHwYmcxG4f19DTTWA4EhxsetH949KFGlM3TgIr20+peRZmylj12uHXySfWSObuE98HaZlbV7UB/h5/xHSsZNjkFv/If13vJYJqRtqZoPj4rXLkuU736cX7mzs/94jtsngExm4m3eu/RNovAFyagAFX2TZIF9McEOws0NERoLweYqlT9lXpocFHwabC1PW8dfxGchJ3i2LoRAGN9nZS+lDGwK69yFX7g3BmbtgWl3ZKQedjXeD9ktGC87jQneziJXMHwLS5N01Xj8FZ1hLwZpCNs66mXlXBGRQsnEdeCEhMwPBehXav7CX+2RnkxJReJxjgC3XO7WW8OJt3ay5VhD+KGJLz6jOiw5Ynf9FeC3Q0J63SULjo3nFhwkH97fOUn9I281t7AFAeMDzc1fPW0WbS2pKvUhzwlDvS+sOUbfqwsQWu9jEQRQcJ9Oz0s3bqeVQ4WmO5Ui37qU22Ux+xEWzqHxG0OiqoYFqYhHuqQ1fh87TDUUDVrJaIelXhx4HFRQKtzo71lcwY60sWFrZYO+B6iWi8mjL95T+R/7i4K2pNvhGzum5DWCN1SI29O54lThx5IDvbMO9Z4ilb+SXXJOTkbrPg5h+LcxouQeX3ME1Pecn/TDKzIaHuDLoOyajCcNHi5nOoBQFTPJjX00UuI08J3Sh4mHKWXfFZhb5oS5zTi8cmZIobvLfay9ZO9RRoWeIXqF9Zp9MSkuy0h/vEUcLQhYi4jCjYyYcV/FJyKdhVmsWPKqEmrqTPmXYDJVXtscm+l5vP0bpbDfRecxzDQ9kFUVSD1S4B+2DJBQ0ADlfQaDlqcVHCvtOmK6xe0Y9FTqmFFbvp8BBz0OcgT+M3Y0NncW81uuH7g2qPoG9Ms2+tTio2jwLY0gV3AhyJgG58j4335LhNqnSirYECAND+MUdZHGMznw7lPYL3idKF6EIOle/S2NciICgyfiPq2BI+ibX6WQiE7pH2DD61tgqKx80LDgB7QHmFiKTjd8GTO/qGKcCaaw2kz63KH00vf4fX4CsNp/zIFAN7YNQoMPRtC+5dmp/WvOigDjNfjsS7xp12wrEz7E0DWLmuWndEaZAmXyLtMVygWGDggG15V6uEcnqM9xDymJkvZW4kAuL/X6Ur1zq3ryYhb"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN0D4iWhnKUXWX+khGN4hXyzvqw/K4jyoL/w4q/1I8fH"
    ];
    authorizedKeys = fleetKeys;
    # forgejo#2: LOCKED by default (role defaults to "locked"). Deploys come from
    # doc1 via `fleet-deploy igpu` (forced-command key → nixos-upgrade, polkit, no
    # sudo). abl030 keeps only the role=locked read-only/deploy-hygiene allowlist.
    # abl030 has a password here (unlike doc2) so interactive sudo is the
    # break-glass; Proxmox console otherwise. No service/abl030 root pivot.
    # syncthing dropped on the LXC migration (not needed on igpu).
  };

  doc2 = {
    configurationFile = ./hosts/doc2/configuration.nix;
    homeFile = ./hosts/doc2/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030";
    hostname = "doc2";
    sshAlias = "doc2";
    sshKeyName = "ssh_key_abl030";
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBCCF3S2glNXScjqHl4n9BLuuXJCxDlDm1+4jKgthlKYLjafUdoyct8Xu6soAbQJ9jRIRDtqrD2Ux75jhgktP9RLTRn8tGlvuNub6vKafdi1Swgd8plBDCGYNeFINjRGWAw==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAhzGSHYzspQEQzf/Kr3CTtAhQpHO6MblEg3gYcorz6eylV6EC5bOm0RB/f5ot7u4VTjYwRhPw0yPN6Q4/DOItyXoJ8Cmu31qyeCmHSUyII17+HTAhw1pfHUy8MKYO83ytRQN6+wwXdxsVwnD7+5tiEbR/BBVBRXXABDBFxUztFkUJ2Y/0jcV34wozeRXZvcSvgGZ/g9AMSLvs2GmmwT7VXDa2GRuLhXIZhNgvmXN9RPpOeK/p3VoSwadabBYIBlje3Ynhc2zeN+ksyGC772p/KbKDZv/kXXGClkWNdbqpc8NphF284PsniUY7yh7aOuYOQev7pZF+XcmYGHpWxbEudAtd0eeUfTdSzSszGN25RnUYey+eo947O7Fm875pK5b/OURK9/zMJ7YHUsCVS0jddeU0P1151im7Ws/2c/y5hseR6rnKVBe7gQhPaajKQCadNQUWKBW7uHSFwF+pYGdoIl0iP6vJQXEjOoYghSKIMzvZlKi7AWincHVFs6CT9TpVcWKJKNKlWsgI4CC4+Bwl9YWr+jaVQt4izQsJF1evdN0ju9/wRPh4AzIKmNZ1eMFc9LkWBqqafDIBiOEWFQOWKo+7xCO1R9X3dlsCYLEdpV6XbqJCXFYVPf+tpVYfVB9hdPR70VSyP2knhcnxBy2cDgtAu9McQ+GNsxiTMqoRW9hL6VOM8/VYt+9X2nNX/4vkeOer079dixr8/fDNscWiDsggTadqTut2/t97QAjY8CezGDYzeI8hIEe7dFUxOQe4/6T6ZkM03qLpRiUS+0ecXOqUmYuLoRslE2BcVlzKsR5holAYMEJI5ydFIX6xsMLRYH7XX7sZj6BYu0i/U9YMDfTDmK7RvV0PW7qKRobLLAoF9cpqKG0SnN3VKoCHM32d5QPUzQ1iDbihPdcNj65+lPp1fp7aqcIYpgnYpWlaTNgS0k3ZwDwj3ZnBVQPGmQ9R2aDvGq1hBprYiDwvEpl6mcVr9Ms4qEWYcmXaUDtgC/d6T7XOkRssgpSCA2UaAqJbq+NFTdPqPZA8hcs9G+vnO6gcREiH52pbNKKOlDicydBkDGDL79o5vq8u10raDNt98x4XrbwSMsFlEKO/eWIxxbKQOto50cA9TddzZ4N4Rre46SRhJ1y7ZPH2eVMTEqtvehrwzExUj/s0PdxhEILj/D97HcCT+Od2vW03N1crmhTSHluqzRCyBL1sMchFSdUj+PJDdpMr6LZWAFRGCn2rUSyoT00WLXPkD1yS+If7paWM7DW5iatPqWXYn6HCxB18YomYK1qQxhmptljTxrSjeNx3Cp4+6+Coob6Nls2BcZDCkEwM6zXbm4KuqtBLdvWFiyV34K9pjeXTpxN/gKENEZqlIDjOBKujNbxSMYVscpy66lcc6cacKHvctZQ7C+VYKh6/xM7XbkRHURC75xdISG27myZmhVLzpdoGt2Ji2tMMfk4T6d30CyKIq59R4KRUvZlHeIIYWfmOcQHtFVsJf9L6PrhYO9rOvxSDOujobSVFJE3RA3MfBM3qGET++OZg4b8oQO+n6nQFeSQoE1yimRaC9PuNlZ9XQSoh6bOmMVaRrI2S2BADa5lTQgnJ+PbIKUyHS9lpcpv2ibz+Sq9kbSnZD3+oaNg9DtRS7Y2wxT5OP1wohq4pegv96QhbjEHtMrX5qr/KkpJR5RBV3fSqy2RTqc2JbWk51sC0U4zgYH440EhEqYomdgE8BP5Va9KtMXuB9O7q8DzX2w6yBwfpPS6rLkm679E9TsfFRMKHCPVBosaUfplh7HYVBoVPtk6k"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPv9MVIv00FafaGR/mPE3nW565bycshuwxlh3vhT+bZp"
    ];
    authorizedKeys = fleetKeys;
    # forgejo#2: LOCKED by default (role defaults to "locked"). No passwordless
    # sudo — abl030 has no password here either (`!`), so the only root abl030
    # keeps is the narrow read-only/deploy-hygiene allowlist (read-only podman +
    # deploy-switch-stop + podman-* restart; NOT journalctl — logs via Loki).
    # Deploys come from doc1 via `fleet-deploy doc2` (forced-command key →
    # nixos-upgrade, polkit, no sudo). Break-glass for anything else: the Proxmox
    # console on prom. A popped service/abl030 here can no longer pivot to root.
    localIp = "192.168.1.35";
    gotifyServer = true;
  };

  # servarr — dedicated NixOS VM on tower for the *arr stack (Radarr / Sonarr /
  # Prowlarr), which replaced the legacy Ubuntu `genericvm` and reclaimed its
  # 192.168.1.4. qBittorrent runs SEPARATELY in an isolated microvm.nix guest on
  # VLAN 20 (Torrent_DMZ) — see Forgejo issue #1. LIVE on 192.168.1.4 (pfSense DHCP
  # static reservation, MAC 52:54:00:5e:a1:04; egresses via WAN, not MV_VPN_IPS).
  servarr = {
    configurationFile = ./hosts/servarr/configuration.nix;
    homeFile = ./hosts/servarr/home.nix;
    user = "abl030";
    homeDirectory = "/home/abl030";
    hostname = "servarr";
    sshAlias = "servarr";
    sshKeyName = "ssh_key_abl030";
    localIp = "192.168.1.4"; # LAN IP (pfSense DHCP reservation); drives Cloudflare A + nginx
    publicKey = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBKEZqZ3yXFLxEpKGPlraUfxn6mlWCFBT097k8D8FpDYblO6S0lbj0CTCtwBhwKGDH1EBn4tTsY0W3+OclH1vKq4mKm1YF45vgLgS2f/2oaHDVPBHOcZOPoQQw/srUw9/pg==";
    # PQ migration: ML-DSA-44+Ed25519 hybrid is pinned too; the ed25519 key is
    # transitional and is dropped at cutover.
    extraHostKeys = [
      "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAvLexQ95u2fOQev0fa7/cpCOymXLmKUEp/qCrKGe5IgSlyYOQE9Ifs1z/FOGhHJqhtNCE78djPPQl4d8SlxKdCE1k5uDQ4mRC5RLISIKg6lpQOOOeA3d6eQJV+dg6Mg9yxtRCAoALXzcIg5TFzVNZpryJt8hyAl0JzNW0CzeC1wisBNqvKmho41AHGp1kEQqhAD6ZF2ap0XMF7Ldh3O4hRFCIIPXwwYlHg1r96+PQeV9tkku2lAGxf+rG9Vz9HVpUKYYjdpohu+2F75QtS8tMHfv0x++g/HcQpHHx5ovLVw8CL5sKuC28QIfokxs53L1sq47UAV1YOFSDIrhZioBI7jAhe8eqtN9ws39eUOrOsj+DsbYUauDfHXoZ2dR6AS2yhmCvGVUEuYVRChX8ufFLqCwSxj7tDCIpUxBUvZaTOTCVOcx0TPitXM0y2CT50gZnuvgRonkNx7+3N67Slw0/xMo4Oj1gurXGwgXYymouR71pVI8CpOkWlVk/1uFmgktlsi8tYLmtJmz0hWKGwzDSg/1GZ6re8rEkv1FSIzxCQ0R1U/rFRcVtookBb1nSwty+y+QNd7psy+V9Avf4mTPoG28aU/GBeKW0OKFz2sItta+GjiF0/kKAAZ997bMSqtRyfTEWzuadG36xVbiGECpo/zBfF0mSSHFUmF1bcCcKfN+wsMeTf7ml7skETzrEGJWdayZfedecALclDFyLpDcaNdPznc84SCZ5kcZvRdpUyazLjF2Pz8PVfIhNA7E6noQMui6lSQFA+dnsXm3sPQUSVIGK9iMTEnzeiThxj79cY51DkcsshmlF53dVnTvdJUdSIs++fzCaawA9TY/q7GET9YXu5gl+LVtjd6f+KBQ3kqaP1rPy1pj8sSaEM70x/7dje/G8Nc+Q6MrZqwwcORlxBekRVWkJVztryF8j/0zBWkzRFLkOD/HK3ZKGNUGhnAUol/EVEUBfwp37/De+RcZmsAaxcjpydhKo10YX69te44CDOs2/Rm35GLi4liamuB3BFvL5I4hDUWq8DesIXYKPtld4h/Q0Yjo2K/H9ANH3devbPaL/DubmN5dKCu0hEIZfaTCCw0jScqRq0xVpMYCRmLxmQ6sHnIw5sMiQ1yxtFcFfPQo8srkVFZ1yUzcif5js9E99Zuzx3fXFluzOhhh4EmlPUfgKNDDiWn3X8816LhediMPOqdO+iRvvjNhz1nL57vQZKsoVz4yMSDnv8WMq+bZOH+D8KU+9/XVyHoQfU5gYR5VXZhiGo44G58xj3Ivn7+OkF1stZpqHEb2KHSSElATYSvWcfwLC5IqMZHZwb82h/ji1VUMCyBNYJ/YtISNT+nXnh4JJMVg7Ruz5By3CbxxgmLDN0CFGdDl9aXEWvL7/3GVFQTshOEkemP3KToMlOFpQJ/Z87F9HX/7GnQHfYNt/oeVbbynCEzb9SGMP2E9Oag0C5qL3C8GtumFuQkRPD4snjK+yKfYsgZSeHpMkak/EPhcs8+w/lKvZxO4I3zPlRQ4vEIZ8INrNneBdg6hI3MSsZRqhc2nFvufrL9mcJhCmjk7ab23s4Rg86tIRm9pcLJHDXpjNmQh/wl/boboov5eIf2ADxJmI8AFStkp6u3DALYzeQ+7IIhB+E0He0syx6h6SLITlZkaM4k+9uGde3Ehg9KGhdNs8EyYZ3du2TiaGwWhLug9/4tvYgNW0RHbb3Q78lWGU/fRos/6OYFo1Ggmvfwi9x2P8GKze45dOg0Na32aisoll/8sJLklRwjn5tbH+xrJrgodOhkDzG+64"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIL0GmBqKYliqhnLSAfQ6HMBT3M8lfg5yXtPd59bxIGnh"
    ];
    authorizedKeys = fleetKeys; # fleet member: trusts ONLY the doc1 bastion key
  };
}
