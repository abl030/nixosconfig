# Router checks.
#   router-render  always: renderer unit tests + fixture render through nft/kea/unbound validators.
#   router-vm      opt-in (FULL_CHECK=1 or ROUTER_VM=1, --impure): boots the router with the
#                  fixture site among zone clients, a fake internet and two fake AirVPN servers,
#                  and asserts reachability, egress path, failover and the kill switch.
#   vpn-gateway-vm opt-in (same switches): the module as a VPN-only gateway. "WAN" is the home
#                  LAN and two isolated zones may leave only by a tunnel, one preferred each.
{
  inputs,
  lib,
  pkgs,
}: let
  runVm = builtins.getEnv "FULL_CHECK" == "1" || builtins.getEnv "ROUTER_VM" == "1";

  routerDir = ../../../modules/nixos/router;
  fixture = ./fixture-site.json;

  mechTest = pkgs.writeText "mech.json" (builtins.toJSON {
    wanIf = "wan0";
    trunkIf = "trunk0";
    secretsDir = "/etc/router-test-keys";
    managementZone = "lan";
    caBundle = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  });

  pyTest = pkgs.python3.withPackages (p: [p.pytest]);

  routerRender =
    pkgs.runCommand "router-render-check" {
      nativeBuildInputs = [pyTest pkgs.nftables pkgs.kea pkgs.unbound pkgs.jq pkgs.util-linux];
    } ''
      export ROUTER_RENDER_PY=${routerDir}/render.py
      cp ${./test_render.py} test_render.py
      cp ${fixture} fixture-site.json
      python3 -m pytest -q -p no:cacheprovider test_render.py

      mkdir out
      python3 ${routerDir}/render.py ${fixture} ${mechTest} out
      # nft -c needs CAP_NET_ADMIN in a netns; the build sandbox may not allow a user ns.
      if unshare -rn true 2>/dev/null; then
        unshare -rn nft -c -f out/nftables.nft
      else
        echo "router-render-check: no user namespaces, skipping nft -c"
      fi
      jq '.Dhcp4["interfaces-config"].interfaces=["lo"] | .Dhcp4["lease-database"].name="'$PWD'/leases"' \
        out/kea-dhcp4.json > kea.json
      kea-dhcp4 -t kea.json > kea.log 2>&1 || { cat kea.log; exit 1; }
      printf 'server:\n chroot: ""\n directory: "%s"\n pidfile: "%s/ub.pid"\n username: ""\ninclude: %s/out/unbound.conf\n' \
        "$PWD" "$PWD" "$PWD" > ub.conf
      unbound-checkconf ub.conf
      # DoT + DNSSEC variant, as the real site runs it.
      mkdir out-tls
      jq '.dns.dnssec=true | .dns.forwardTls={authName:"security.cloudflare-dns.com"}' ${fixture} > tls-site.json
      python3 ${routerDir}/render.py tls-site.json ${mechTest} out-tls
      sed "s|/out/unbound.conf|/out-tls/unbound.conf|" ub.conf > ub-tls.conf
      unbound-checkconf ub-tls.conf
      touch $out
    '';

  keys = {
    router_us = "SJTBpOSNyNg1AkuXZOtCxQtQi5ozufMVb6+tTYJ4kVE=";
    router_us_pub = "9sqH7r7pdXfM8nbMTwVf1kOvQUim64eKVpkwYgN0GF0=";
    router_nl = "CBO27UBjfMlJIDUxlacuDj+R5nsZD+EN+1a2soz38FA=";
    router_nl_pub = "7l9Ps2paBAgBWHRfteeeTS12vTcIkWoVXcVW7TSGKEI=";
    vpnus = "2Ajji038qd23H7ocF2owgyn9iuxORFEIMW51P9gOY3Y=";
    vpnnl = "AGcOeVS9YcBIs3drw3aww2CJwldtrMv+IsbEO6N7KW0=";
  };

  # A tiny HTTP server: GET returns the client address, POST swallows the body.
  # Every request is appended to /var/log/echo.log as "<port> <client>".
  echoServer = pkgs.writers.writePython3 "echo-server" {flakeIgnore = ["E501"];} ''
    import sys
    import threading
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    LOG = open("/var/log/echo.log", "a", buffering=1)
    REPLY = sys.argv[1]


    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            LOG.write(f"{self.server.server_port} {self.client_address[0]}\n")
            body = (REPLY if REPLY != "-" else self.client_address[0]).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            n = int(self.headers.get("Content-Length", 0))
            while n > 0:
                n -= len(self.rfile.read(min(n, 65536)))
            self.do_GET()

        def log_message(self, *a):
            pass


    for port in map(int, sys.argv[2:]):
        s = ThreadingHTTPServer(("0.0.0.0", port), H)
        threading.Thread(target=s.serve_forever, daemon=True).start()
    threading.Event().wait()
  '';

  echoService = reply: ports: {
    wantedBy = ["multi-user.target"];
    after = ["network.target"];
    serviceConfig.ExecStart = "${echoServer} ${reply} ${lib.concatMapStringsSep " " toString ports}";
  };

  # A zone client on the trunk: optional 802.1Q tag, static addresses or DHCP.
  client = {
    vlan ? null,
    addrs ? [],
    gw ? null,
    dhcp ? false,
    extra ? {},
  }: let
    ifn =
      if vlan == null
      then "eth1"
      else "eth1.${toString vlan}";
  in {
    imports = [extra];
    config = {
      virtualisation.vlans = [];
      virtualisation.interfaces.eth1 = {
        vlan = 2;
        assignIP = false;
      };
      virtualisation.memorySize = 384;
      networking = {
        useDHCP = false;
        firewall.enable = false;
        vlans = lib.optionalAttrs (vlan != null) {
          ${ifn} = {
            id = vlan;
            interface = "eth1";
          };
        };
        interfaces.${ifn} = {
          useDHCP = dhcp;
          ipv4.addresses =
            map (a: {
              address = a;
              prefixLength = 24;
            })
            addrs;
        };
        defaultGateway = lib.mkIf (gw != null) {
          address = gw;
          interface = ifn;
        };
        nameservers = lib.optional (gw != null) gw;
      };
      environment.systemPackages = [pkgs.curl pkgs.dig pkgs.netcat-openbsd];
    };
  };

  vpnServer = {
    ip,
    tunnelNet,
    priv,
    peerPub,
    peerIp,
    forwardPort ? null,
  }: {
    virtualisation.vlans = [];
    virtualisation.interfaces.eth1 = {
      vlan = 1;
      assignIP = false;
    };
    virtualisation.memorySize = 384;
    networking = {
      useDHCP = false;
      firewall.enable = false;
      interfaces.eth1.ipv4.addresses = [
        {
          address = ip;
          prefixLength = 24;
        }
      ];
      wireguard.interfaces.wg0 = {
        ips = ["${tunnelNet}.1/24"];
        listenPort = 51820;
        privateKeyFile = "/etc/wg.key";
        peers = [
          {
            publicKey = peerPub;
            allowedIPs = ["${peerIp}/32"];
          }
        ];
      };
      nftables = {
        enable = true;
        ruleset = ''
          table ip vpn {
            chain pre {
              type nat hook prerouting priority dstnat;
              ${lib.optionalString (forwardPort != null)
            ''iifname "eth1" tcp dport ${toString forwardPort} dnat to ${peerIp}''}
            }
            chain post {
              type nat hook postrouting priority srcnat;
              iifname "wg0" oifname "eth1" masquerade
            }
          }
        '';
      };
    };
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    environment.etc."wg.key" = {
      text = priv;
      mode = "0400";
    };
    environment.systemPackages = [pkgs.wireguard-tools];
  };

  # Shared nodes: the router under test, the fake internet and two fake AirVPN servers.
  routerNode = {
    siteFile,
    extra ? {},
  }: {pkgs, ...}: {
    imports = [routerDir inputs.sops-nix.nixosModules.sops extra];
    virtualisation.vlans = [];
    virtualisation.interfaces = {
      wan0 = {
        vlan = 1;
        assignIP = false;
      };
      trunk0 = {
        vlan = 2;
        assignIP = false;
      };
    };
    virtualisation.memorySize = 1024;
    homelab.router = {
      enable = true;
      wanInterface = "wan0";
      trunkInterface = "trunk0";
      siteFile = "${siteFile}";
      secretsDir = "/etc/router-test-keys";
      useSops = false;
      failover = {
        probeTargets = ["203.0.113.1"];
        interval = 1;
        downAfter = 2;
        upAfter = 2;
      };
    };
    environment.etc = {
      "router-test-keys/wg_us_private_key" = {
        text = keys.router_us;
        mode = "0440";
        group = "systemd-network";
      };
      "router-test-keys/wg_nl_private_key" = {
        text = keys.router_nl;
        mode = "0440";
        group = "systemd-network";
      };
    };
    services.openssh.enable = true;
    environment.systemPackages = [pkgs.jq pkgs.curl];
  };

  internetNodes = {
    # Fake internet: DHCP for the router WAN, DNS, and echo servers.
    inet = {pkgs, ...}: {
      virtualisation.vlans = [];
      virtualisation.interfaces.eth1 = {
        vlan = 1;
        assignIP = false;
      };
      virtualisation.memorySize = 384;
      networking = {
        useDHCP = false;
        firewall.enable = false;
        interfaces.eth1.ipv4.addresses = [
          {
            address = "203.0.113.1";
            prefixLength = 24;
          }
          {
            address = "203.0.113.66";
            prefixLength = 24;
          }
        ];
      };
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          interface = "eth1";
          bind-interfaces = true;
          no-resolv = true;
          dhcp-range = ["203.0.113.100,203.0.113.150,1h"];
          dhcp-option = ["option:router,203.0.113.1"];
          address = ["/echo.inetsim.net/203.0.113.1" "/youtube.com/203.0.113.1"];
        };
      };
      systemd.services.echo = echoService "-" [80 853 7844];
      environment.systemPackages = [pkgs.curl];
    };

    vpnus = vpnServer {
      ip = "203.0.113.10";
      tunnelNet = "172.30.1";
      priv = keys.vpnus;
      peerPub = keys.router_us_pub;
      peerIp = "172.30.1.2";
      forwardPort = 45726;
    };

    vpnnl = vpnServer {
      ip = "203.0.113.20";
      tunnelNet = "172.30.2";
      priv = keys.vpnnl;
      peerPub = keys.router_nl_pub;
      peerIp = "172.30.2.2";
    };
  };

  routerVm = pkgs.testers.runNixOSTest {
    name = "router-vm";

    nodes =
      internetNodes
      // {
        router = routerNode {siteFile = fixture;};

        lan = client {
          addrs = ["10.10.1.10" "10.10.1.17" "10.10.1.18" "10.10.1.4" "10.10.1.38" "10.10.1.150"];
          gw = "10.10.1.1";
          extra = {
            systemd.services.echo = echoService "lan" [80];
            environment.systemPackages = [pkgs.openssh];
          };
        };

        torrent = client {
          vlan = 20;
          addrs = ["10.10.20.2"];
          gw = "10.10.20.1";
          extra.systemd.services.echo = echoService "torrent" [8080 45726];
        };

        iot = client {
          vlan = 100;
          dhcp = true;
          extra.environment.systemPackages = [pkgs.openssh];
        };

        media = client {
          vlan = 30;
          addrs = ["10.10.30.2"];
          gw = "10.10.30.1";
          extra.systemd.services.echo = echoService "plex" [32400];
        };

        family = client {
          vlan = 22;
          addrs = ["10.10.22.2"];
          gw = "10.10.22.1";
        };
      };

    testScript = builtins.readFile ./test_vm.py;
  };

  # The home router's fixture reduced to a VPN-only gateway: no LAN or DHCP zones, and
  # the "WAN" is a trusted-ish LAN that the zones must not reach.
  gatewaySite = let
    base = lib.importJSON fixture;
    rule = {
      floating = false;
      action = "pass";
      proto = null;
      src = "any";
      srcPort = null;
      dst = "any";
      dstPort = null;
      gateway = null;
      limiter = null;
    };
    zoneRules = zone: gateway: [
      (rule
        // {
          zones = [zone];
          proto = "tcp/udp";
          src = zone;
          dst = "${zone}:ip";
          dstPort = "53";
          descr = "DNS on the gateway";
        })
      (rule
        // {
          zones = [zone];
          action = "block";
          dst = "(self)";
          descr = "nothing else on the gateway";
        })
      (rule
        // {
          zones = [zone];
          action = "block";
          dst = "PRIVATE";
          descr = "no LAN, no other zone";
        })
      (rule
        // {
          zones = [zone];
          src = zone;
          inherit gateway;
          descr = "tunnels only";
        })
    ];
    forward = {
      proto = "tcp";
      target = "10.20.10.2";
    };
  in
    pkgs.writeText "gateway-site.json" (builtins.toJSON {
      inherit (base) version dns;
      zones = {
        inherit (base.zones) wan wg_us wg_nl;
        torrent = {
          kind = "lan";
          vlan = 10;
          address = "10.20.10.1/24";
        };
        usenet = {
          kind = "lan";
          vlan = 20;
          address = "10.20.20.1/24";
        };
      };
      inherit (base) gatewayGroups;
      # 203.0.113.200 stands in for another host on the home LAN.
      aliases.PRIVATE = {
        type = "network";
        entries = ["10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "203.0.113.200/32"];
      };
      rules =
        zoneRules "torrent" "us_pref"
        ++ zoneRules "usenet" "nl_pref"
        ++ [
          (rule
            // {
              zones = ["wg_us"];
              proto = "tcp";
              dst = "10.20.10.2";
              dstPort = "45726";
              descr = "inbound peers";
            })
        ];
      forwards = [
        (forward
          // {
            zone = "wan";
            src = "203.0.113.1";
            dst = "wan:ip";
            dstPort = "8080";
            targetPort = "8080";
            descr = "WebUI from one LAN host";
          })
        (forward
          // {
            zone = "wg_us";
            src = "any";
            dst = "wg_us:ip";
            dstPort = "45726";
            targetPort = "45726";
            descr = "inbound peers";
          })
      ];
    });

  gatewayVm = pkgs.testers.runNixOSTest {
    name = "vpn-gateway-vm";
    nodes =
      internetNodes
      // {
        router = routerNode {
          siteFile = gatewaySite;
          extra.homelab.router = {
            dhcpServer = false;
            managementZone = "wan";
          };
        };
        lanhost = {
          virtualisation.vlans = [];
          virtualisation.interfaces.eth1 = {
            vlan = 1;
            assignIP = false;
          };
          virtualisation.memorySize = 384;
          networking = {
            useDHCP = false;
            firewall.enable = false;
            interfaces.eth1.ipv4.addresses = [
              {
                address = "203.0.113.200";
                prefixLength = 24;
              }
            ];
          };
          systemd.services.echo = echoService "lanhost" [80];
          environment.systemPackages = [pkgs.curl pkgs.netcat-openbsd];
        };
        torrent = client {
          vlan = 10;
          addrs = ["10.20.10.2"];
          gw = "10.20.10.1";
          extra.systemd.services.echo = echoService "torrent" [8080 45726];
        };
        usenet = client {
          vlan = 20;
          addrs = ["10.20.20.2"];
          gw = "10.20.20.1";
          extra.systemd.services.echo = echoService "usenet" [6789];
        };
      };
    testScript = builtins.readFile ./test_gateway.py;
  };
in
  {router-render = routerRender;}
  // lib.optionalAttrs runVm {
    router-vm = routerVm;
    vpn-gateway-vm = gatewayVm;
  }
