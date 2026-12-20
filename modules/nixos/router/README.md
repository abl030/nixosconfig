# homelab.router

The home router, replacing pfSense. This directory is **mechanism only**; the
repository is public, so every site fact lives in the sops-encrypted site file
`secrets/router-site.json` (moves to `secrets/hosts/router/` with the host key at install) and is compiled at boot by
`router-render`.

```
sops site file ──► router-render ──► /run/router/
                                      ├─ nftables.nft     ──► router-nftables (then ip_forward=1)
                                      ├─ networkd/*       ──► /run/systemd/network ──► systemd-networkd
                                      ├─ kea-dhcp4.json   ──► kea-dhcp4-server
                                      ├─ unbound.conf     ──► unbound (include)
                                      ├─ routing.json     ──► vpn-failover
                                      ├─ limiters.json    ──► router-limiters (tc)
                                      └─ blocklists.json  ──► router-blocklists (timer)
```

Re-rendering (a deploy that changes the site file) reloads every consumer.

## Site file schema (version 1)

The schema mirrors pfSense so the export translates faithfully
(`scripts/router/pfsense_to_site.py`).

| Key | Meaning |
|---|---|
| `zones.<name>` | `kind`: `wan` (DHCP on the WAN NIC), `lan` (`vlan`: null = untagged on the trunk, or an 802.1Q id; `address`: router CIDR), `wireguard` (`address`, `mtu`, `keySecret`, `pskSecret`, `peer{endpoint,port,publicKey,allowedIPs,keepalive}`), `tailscale` |
| `gatewayGroups.<name>` | Ordered list of wireguard zones; first healthy one wins |
| `aliases.<name>` | `host`/`network` with `entries`, or `urltable` with `feeds` (filled by router-blocklists) |
| `rules[]` | pfSense-style, in order: `floating`, `zones`, `action` (pass/block/reject), `proto` (tcp, udp, tcp/udp, icmp, null), `src`, `srcPort`, `dst`, `dstPort`, `gateway` (null, `wan`, a tunnel or a group), `limiter`, `descr` |
| `forwards[]` | Port forwards / redirects: `zone`, `proto`, `src`, `dst`, `dstPort`, `target` (IP or `self` = redirect), `targetPort` |
| `limiters.<name>` | `rate` (tc syntax) applied to WAN egress |
| `dhcp.<zone>` | `range`, `dns`, `options[{code,type,value}]`, `static[{mac,ip,hostname}]` |
| `dns` | `forwarders` (`ip` or `ip@port`), `forwardTls` (`{authName}`: DoT on 853, cert checked against authName), `dnssec`, `overrides[{name,ips}]`, `accessAllow`, `unboundCustom` (verbatim) |

Address tokens: `any`, `(self)`, `<zone>` (its subnet), `<zone>:ip` (router
address; `wan:ip` = any local address on WAN), alias names, IPs/CIDRs; `!`
negates.

## Semantics

* Floating rules first, then the ingress zone's rules; first match wins;
  default deny (input and forward). Port forwards are auto-accepted after
  floating rules (pfSense's associated rules).
* A `pass` rule with a tunnel/group gateway marks new connections for policy
  routing. Traffic to connected zone subnets or the router is never
  policy-routed (pfSense negate rules).
* **Kill switch**: every VPN-gateway mark carries `0x100`; the forward chain
  drops such traffic in the original direction unless it leaves by a tunnel.
  This holds even if routing is wrong or vpn-failover is dead. (pfSense only
  did this where an explicit block rule followed the gateway rule.)
* Inbound connections arriving on a tunnel are marked so replies return
  through the same tunnel (pfSense `reply-to`).

### Mark layout

| Bits | Use |
|---|---|
| 0–7 | routing target id → `ip rule fwmark id/0xff lookup 100+id` |
| 8 (`0x100`) | kill switch |
| 9 (`0x200`) | ct mark only: connection arrived on a tunnel. Never restored in the original direction (so the inbound packet routes normally); restored on replies so they return through that tunnel |
| 16+n | limiter n → tc `fw` filter on WAN egress |

Tunnels also get probe tables `200+n` selected by `ip rule oif <tunnel>`, so
vpn-failover's pings can only leave by the tunnel under test.

## Tests

* `checks.router-render` — renderer unit tests, fixture render through
  `nft -c`, `kea-dhcp4 -t`, `unbound-checkconf`.
* `checks.router-vm` (`ROUTER_VM=1 nix build --impure .#checks.x86_64-linux.router-vm`)
  — nine VMs: router, fake internet, fake AirVPN US/NL, LAN/torrent/IoT/media/
  family clients. Asserts egress identity per zone, isolation, DNS redirect /
  tags / overrides, the limiter, inbound forwards (including replies through
  the tunnel), failover both ways, the kill switch with both tunnels down and
  with routing deliberately leaking to WAN, and router self-protection.

Change a behaviour by changing the fixture and the test first.
