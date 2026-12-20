"""router-render: compile router-site.json into the router's runtime config.

    router-render SITE_JSON MECH_JSON OUT_DIR

SITE_JSON is the private site document (sops-decrypted at runtime; a fixture in
tests). MECH_JSON is written by the NixOS module and names the physical
interfaces and paths. OUT_DIR receives:

    nftables.nft         the whole `inet router` table (flush + define)
    networkd/*.netdev    VLAN and WireGuard links
    networkd/*.network   addresses for every zone
    kea-dhcp4.json       Kea DHCPv4 server config
    unbound.conf         Unbound include: access control, overrides, custom
    routing.json         policy-routing targets for vpn-failover
    limiters.json        tc limiter classes for router-limiters
    blocklists.json      urltable feeds for router-blocklists

The semantics follow pfSense, which the site schema mirrors (README.md):
floating rules first, then the ingress zone's rules, first match wins, default
deny. A pass rule with a gateway policy-routes new connections; the kill switch
is enforced in the forward chain, independent of routing state.
"""

import ipaddress
import json
import re
import sys
from pathlib import Path

# Mark layout (also documented in README.md).
ROUTE_MASK = 0xFF  # bits 0-7: routing target id -> table 100 + id
KILL_BIT = 0x100  # set when a policy rule chose a VPN egress
INBOUND_BIT = 0x200  # ct mark only: connection arrived on a tunnel; replies return through it
LIMITER_SHIFT = 16  # bit 16 + n: limiter n
ROUTE_TABLE_BASE = 100
PROBE_TABLE_BASE = 200


class SiteError(Exception):
    pass


def nft_name(name):
    return re.sub(r"[^A-Za-z0-9_]", "_", name)


def zone_ifname(zone, z, mech):
    kind = z["kind"]
    if kind == "wan":
        return mech["wanIf"]
    if kind == "lan":
        return f"{mech['trunkIf']}.{z['vlan']}" if z.get("vlan") else mech["trunkIf"]
    if kind == "wireguard":
        return zone
    if kind == "tailscale":
        return mech.get("tailscaleIf", "tailscale0")
    raise SiteError(f"zone {zone}: unknown kind {kind}")


class Compiler:
    def __init__(self, site, mech):
        self.site = site
        self.mech = mech
        self.zones = site["zones"]
        self.ifname = {n: zone_ifname(n, z, mech) for n, z in self.zones.items()}
        self.tunnels = sorted(n for n, z in self.zones.items() if z["kind"] == "wireguard")
        self.groups = site.get("gatewayGroups", {})
        for g, members in self.groups.items():
            for m in members:
                if m not in self.tunnels:
                    raise SiteError(f"gateway group {g}: {m} is not a wireguard zone")
        # Routing targets: every tunnel and every group, stable ids.
        self.targets = {}
        for i, name in enumerate(self.tunnels + sorted(self.groups), start=1):
            self.targets[name] = i
        self.limiters = sorted(site.get("limiters", {}))
        self.aliases = site.get("aliases", {})

    # ---- address and port expressions -------------------------------------

    def zone_net(self, zone):
        z = self.zones.get(zone)
        if not z or "address" not in z:
            raise SiteError(f"zone {zone} has no static network")
        return str(ipaddress.ip_interface(z["address"]).network)

    def zone_ip(self, zone):
        z = self.zones.get(zone)
        if not z or "address" not in z:
            raise SiteError(f"zone {zone} has no static address")
        return str(ipaddress.ip_interface(z["address"]).ip)

    def addr(self, token, side):
        """Return an nft match for an address token, or None for 'any'."""
        if token in (None, "any"):
            return None
        neg = token.startswith("!")
        t = token[1:] if neg else token
        op = "!= " if neg else ""
        if t == "(self)":
            return f"fib {side}addr type {'!= ' if neg else ''}local"
        if t.endswith(":ip"):
            zone = t[:-3]
            if self.zones.get(zone, {}).get("kind") == "wan":
                # Dynamic WAN address: match "a local address arriving on WAN".
                return f"fib {side}addr type {'!= ' if neg else ''}local"
            return f"ip {side}addr {op}{self.zone_ip(zone)}"
        if t in self.zones:
            return f"ip {side}addr {op}{self.zone_net(t)}"
        if t in self.aliases:
            return f"ip {side}addr {op}@{nft_name(t)}"
        try:
            ipaddress.ip_network(t, strict=False)
        except ValueError:
            raise SiteError(f"unknown address token {token!r}")
        return f"ip {side}addr {op}{t}"

    @staticmethod
    def ports(p):
        if p in (None, "", "any"):
            return None
        p = str(p).replace(":", "-")
        return "{ " + p.replace(" ", ", ") + " }" if " " in p else p

    def l4(self, proto, sport, dport):
        sp, dp = self.ports(sport), self.ports(dport)
        if proto in (None, "any"):
            if sp or dp:
                raise SiteError("ports given without a protocol")
            return []
        if proto in ("tcp", "udp"):
            parts = [f"meta l4proto {proto}"]
            pfx = proto
        elif proto == "tcp/udp":
            parts = ["meta l4proto { tcp, udp }"]
            pfx = "th"
        elif proto == "icmp":
            return ["meta l4proto icmp"]
        else:
            raise SiteError(f"unsupported protocol {proto!r}")
        if sp:
            parts.append(f"{pfx} sport {sp}")
        if dp:
            parts.append(f"{pfx} dport {dp}")
        return parts

    def match(self, r):
        m = []
        for side, key in (("s", "src"), ("d", "dst")):
            e = self.addr(r.get(key), side)
            if e:
                m.append(e)
        m += self.l4(r.get("proto"), r.get("srcPort"), r.get("dstPort"))
        return " ".join(m)

    @staticmethod
    def comment(r):
        d = (r.get("descr") or "")[:120].replace('"', "'")
        return f' comment "{d}"' if d else ""

    # ---- rule lists ---------------------------------------------------------

    def rules_for(self, zone):
        rules = self.site.get("rules", [])
        floating = [r for r in rules if r.get("floating") and zone in r["zones"]]
        own = [r for r in rules if not r.get("floating") and zone in r["zones"]]
        return floating + own

    def route_mark(self, gw):
        if gw in (None, "wan"):
            return None
        if gw not in self.targets:
            raise SiteError(f"unknown gateway {gw!r}")
        return self.targets[gw] | KILL_BIT

    def limiter_bit(self, name):
        if name not in self.limiters:
            raise SiteError(f"unknown limiter {name!r}")
        return 1 << (LIMITER_SHIFT + self.limiters.index(name))

    # ---- nftables -----------------------------------------------------------

    def sets(self):
        out = []
        for name, a in sorted(self.aliases.items()):
            entries = []
            for e in a.get("entries", []):
                try:
                    entries.append(str(ipaddress.ip_network(e, strict=False)))
                except ValueError:
                    continue  # FQDN entries are resolved at runtime (TODO)
            elems = f"\n\t\telements = {{ {', '.join(entries)} }}" if entries else ""
            out.append(f"\tset {nft_name(name)} {{\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\tauto-merge{elems}\n\t}}")
        local = sorted(self.zone_net(n) for n, z in self.zones.items() if z["kind"] == "lan")
        out.append(f"\tset local_nets {{\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\telements = {{ {', '.join(local)} }}\n\t}}")
        vpn = ", ".join(f'"{self.ifname[t]}"' for t in self.tunnels) or '"none"'
        out.append(f"\tset vpn_ifs {{\n\t\ttype ifname\n\t\telements = {{ {vpn} }}\n\t}}")
        return out

    def vmap(self, prefix, zones):
        items = ", ".join(f'"{self.ifname[z]}" : jump {prefix}_{z}' for z in zones)
        return f"\t\tiifname vmap {{ {items} }}" if items else ""

    def policy_chains(self):
        chains = []
        for zone in self.zones:
            lines = []
            for r in self.rules_for(zone):
                m = self.match(r)
                mark = self.route_mark(r.get("gateway")) if r["action"] == "pass" else None
                if mark is not None:
                    lines.append(f"\t\t{m} meta mark set {mark:#x} ct mark set meta mark return{self.comment(r)}".replace("\t\t ", "\t\t"))
                else:
                    lines.append(f"\t\t{m} return".replace("\t\t ", "\t\t"))
            chains.append(f"\tchain pr_{zone} {{\n" + "\n".join(lines) + "\n\t}")
        return chains

    def filter_chains(self):
        chains = []
        verdict = {"pass": "accept", "block": "drop", "reject": "reject"}
        for zone in self.zones:
            lines = []
            rules = self.rules_for(zone)
            floating = [r for r in rules if r.get("floating")]
            own = [r for r in rules if not r.get("floating")]
            for r in floating:
                lines.append(self.filter_line(r, verdict))
            # pfSense's associated pass rules for port forwards / redirects.
            lines.append("\t\tct status dnat accept")
            for r in own:
                lines.append(self.filter_line(r, verdict))
            chains.append(f"\tchain fw_{zone} {{\n" + "\n".join(lines) + "\n\t}")
        return chains

    def filter_line(self, r, verdict):
        m = self.match(r)
        v = verdict[r["action"]]
        lim = r.get("limiter")
        if lim and r["action"] == "pass":
            bit = self.limiter_bit(lim)
            v = f"meta mark set meta mark or {bit:#x} ct mark set meta mark accept"
        return f"\t\t{m} {v}{self.comment(r)}".replace("\t\t ", "\t\t")

    def nat_lines(self):
        lines = []
        for f in self.site.get("forwards", []):
            zone = f["zone"]
            m = [f'iifname "{self.ifname[zone]}"']
            for side, key in (("s", "src"), ("d", "dst")):
                e = self.addr(f.get(key), side)
                if e:
                    m.append(e)
            m += self.l4(f["proto"], None, f["dstPort"])
            tp = self.ports(f.get("targetPort")) or ""
            if f["target"] == "self":
                act = f"redirect to :{tp}" if tp else "redirect"
            else:
                act = f"dnat ip to {f['target']}" + (f":{tp}" if tp else "")
            lines.append(f"\t\t{' '.join(m)} {act}{self.comment(f)}")
        return lines

    def nftables(self):
        z = self.zones
        dhcp_ifs = [self.ifname[n] for n in self.site.get("dhcp", {})]
        egress = [self.ifname[n] for n, v in z.items() if v["kind"] in ("wan", "wireguard")]
        tunnel_in = []
        for t in self.tunnels:
            tunnel_in.append(
                f'\t\tiifname "{self.ifname[t]}" ct state new ct mark set {self.targets[t] | INBOUND_BIT:#x} '
                f"return comment \"replies to inbound {t} go back via {t}\""
            )
        wan = self.mech["wanIf"]
        lan = self.ifname.get(self.mech.get("managementZone", "lan"), self.mech["trunkIf"])
        q = lambda xs: ", ".join(f'"{x}"' for x in xs)  # noqa: E731
        parts = ["table inet router", "delete table inet router", "table inet router {"]
        parts += self.sets()
        parts.append(
            "\tchain mangle_pre {\n\t\ttype filter hook prerouting priority mangle; policy accept;\n"
            f"\t\tct direction original ct mark & {INBOUND_BIT:#x} == 0 meta mark set ct mark\n"
            f"\t\tct direction reply ct mark & {KILL_BIT:#x} == 0 meta mark set ct mark "
            'comment "replies to outbound VPN flows use the main table; inbound-tunnel replies keep their mark"\n'
            "\t\tct state != new return\n"
            + "\n".join(tunnel_in)
            + ("\n" if tunnel_in else "")
            + "\t\tip daddr @local_nets return comment \"connected nets are never policy-routed\"\n"
            "\t\tfib daddr type local return\n"
            + self.vmap("pr", z)
            + "\n\t}"
        )
        parts += self.policy_chains()
        input_extra = [f'\t\tiifname "{wan}" udp sport 67 udp dport 68 accept']
        if dhcp_ifs:
            input_extra.append(f"\t\tiifname {{ {q(dhcp_ifs)} }} udp dport 67 accept")
        if any(v["kind"] == "tailscale" for v in z.values()):
            input_extra.append(f'\t\tiifname "{wan}" udp dport 41641 accept')
        input_extra.append(f'\t\tiifname "{lan}" tcp dport 22 accept comment "anti-lockout"')
        parts.append(
            "\tchain input {\n\t\ttype filter hook input priority filter; policy drop;\n"
            "\t\tiif lo accept\n\t\tct state invalid drop\n\t\tct state established,related accept\n"
            "\t\tmeta l4proto icmp icmp type { destination-unreachable, time-exceeded, parameter-problem } accept\n"
            + "\n".join(input_extra)
            + "\n"
            + self.vmap("fw", z)
            + "\n\t}"
        )
        parts.append(
            "\tchain forward {\n\t\ttype filter hook forward priority filter; policy drop;\n"
            "\t\tct state invalid drop\n"
            f"\t\tct direction original meta mark & {KILL_BIT:#x} == {KILL_BIT:#x} oifname != @vpn_ifs "
            'counter drop comment "kill switch: VPN-policy traffic may only leave by a tunnel"\n'
            "\t\tct state established,related accept\n"
            + self.vmap("fw", z)
            + "\n\t}"
        )
        parts += self.filter_chains()
        parts.append(
            "\tchain nat_pre {\n\t\ttype nat hook prerouting priority dstnat; policy accept;\n"
            + "\n".join(self.nat_lines())
            + "\n\t}"
        )
        parts.append(
            "\tchain nat_post {\n\t\ttype nat hook postrouting priority srcnat; policy accept;\n"
            f"\t\toifname {{ {q(egress)} }} masquerade\n\t}}"
        )
        parts.append("}")
        return "\n".join(parts) + "\n"

    # ---- networkd -------------------------------------------------------------

    def networkd(self):
        files = {}
        trunk = self.mech["trunkIf"]
        vlans = [n for n, z in self.zones.items() if z["kind"] == "lan" and z.get("vlan")]
        trunk_zone = next((n for n, z in self.zones.items() if z["kind"] == "lan" and not z.get("vlan")), None)
        net = ["[Match]", f"Name={trunk}", "", "[Network]", "LinkLocalAddressing=no", "IPv6AcceptRA=no", "ConfigureWithoutCarrier=yes"]
        net += [f"VLAN={self.ifname[v]}" for v in vlans]
        if trunk_zone:
            net.append(f"Address={self.zones[trunk_zone]['address']}")
        files[f"30-{trunk}.network"] = "\n".join(net) + "\n"
        for v in vlans:
            ifn = self.ifname[v]
            files[f"20-{ifn}.netdev"] = f"[NetDev]\nName={ifn}\nKind=vlan\n\n[VLAN]\nId={self.zones[v]['vlan']}\n"
            files[f"30-{ifn}.network"] = (
                f"[Match]\nName={ifn}\n\n[Network]\nAddress={self.zones[v]['address']}\n"
                "LinkLocalAddressing=no\nIPv6AcceptRA=no\nConfigureWithoutCarrier=yes\n"
            )
        secrets = self.mech["secretsDir"]
        for t in self.tunnels:
            z = self.zones[t]
            p = z["peer"]
            nd = [
                "[NetDev]", f"Name={t}", "Kind=wireguard", f"MTUBytes={z.get('mtu', 1420)}", "",
                "[WireGuard]", f"PrivateKeyFile={secrets}/{z['keySecret']}",
            ]
            if z.get("listenPort"):
                nd.append(f"ListenPort={z['listenPort']}")
            nd += ["", "[WireGuardPeer]", f"PublicKey={p['publicKey']}", f"Endpoint={p['endpoint']}:{p['port']}"]
            nd.append("AllowedIPs=" + ",".join(p.get("allowedIPs") or ["0.0.0.0/0"]))
            if z.get("pskSecret"):
                nd.append(f"PresharedKeyFile={secrets}/{z['pskSecret']}")
            nd.append(f"PersistentKeepalive={p.get('keepalive') or 25}")
            files[f"20-{t}.netdev"] = "\n".join(nd) + "\n"
            files[f"30-{t}.network"] = (
                f"[Match]\nName={t}\n\n[Network]\nAddress={z['address']}\n"
                "LinkLocalAddressing=no\nIPv6AcceptRA=no\n"
                # AllowedIPs=0.0.0.0/0 must not become a main-table default.
                "\n[Link]\nRequiredForOnline=no\n"
            )
        return files

    # ---- routing / limiters / blocklists ----------------------------------------

    def routing(self):
        tunnels = {}
        for i, t in enumerate(self.tunnels, start=1):
            tunnels[t] = {"ifname": self.ifname[t], "probeTable": PROBE_TABLE_BASE + i}
        targets = {}
        for name, tid in self.targets.items():
            members = self.groups.get(name, [name])
            targets[name] = {"mark": tid, "table": ROUTE_TABLE_BASE + tid, "members": members}
        return {"routeMask": ROUTE_MASK, "tunnels": tunnels, "targets": targets}

    def limiters_json(self):
        return {
            "wanIf": self.mech["wanIf"],
            "classes": [
                {"name": n, "rate": self.site["limiters"][n]["rate"], "mark": self.limiter_bit(n),
                 "classid": 10 + i}
                for i, n in enumerate(self.limiters)
            ],
        }

    def blocklists(self):
        return {
            nft_name(n): a.get("feeds", [])
            for n, a in self.aliases.items()
            if a.get("type") == "urltable"
        }

    # ---- kea ------------------------------------------------------------------

    def kea(self):
        subnets = []
        ifs = []
        for i, (zone, d) in enumerate(sorted(self.site.get("dhcp", {}).items()), start=1):
            ifs.append(self.ifname[zone])
            router = self.zone_ip(zone)
            opts: list[dict] = [
                {"name": "routers", "data": router},
                {"name": "domain-name-servers", "data": ", ".join(d.get("dns") or [router])},
            ]
            if self.site.get("domain"):
                opts.append({"name": "domain-name", "data": self.site["domain"]})
            for o in d.get("options", []):
                if o["type"] == "string" and re.fullmatch(r"([0-9A-Fa-f]{2}:)*[0-9A-Fa-f]{2}", o["value"]):
                    opts.append({"code": o["code"], "csv-format": False, "data": o["value"].replace(":", ""),
                                 "always-send": True})
                else:
                    opts.append({"code": o["code"], "data": o["value"]})
            subnets.append(
                {
                    "id": i,
                    "subnet": self.zone_net(zone),
                    "pools": [{"pool": f"{d['range'][0]} - {d['range'][1]}"}],
                    "option-data": opts,
                    "reservations": [
                        {k: v for k, v in (("hw-address", s["mac"].lower()), ("ip-address", s["ip"]),
                                           ("hostname", s.get("hostname"))) if v}
                        for s in d.get("static", [])
                    ],
                }
            )
        return {
            "Dhcp4": {
                # VLAN links may come up after Kea starts: keep retrying socket opens.
                "interfaces-config": {
                    "interfaces": ifs,
                    "service-sockets-require-all": True,
                    "service-sockets-max-retries": 120,
                    "service-sockets-retry-wait-time": 1000,
                },
                "lease-database": {"type": "memfile", "persist": True, "name": "/var/lib/kea/dhcp4.leases"},
                "valid-lifetime": 7200,
                "subnet4": subnets,
            }
        }

    # ---- unbound -------------------------------------------------------------

    def unbound(self):
        dns = self.site.get("dns", {})
        lines = ["server:", "\taccess-control: 127.0.0.0/8 allow"]
        for n, z in sorted(self.zones.items()):
            if z["kind"] == "lan":
                lines.append(f"\taccess-control: {self.zone_net(n)} allow")
        for net in dns.get("accessAllow", []):
            lines.append(f"\taccess-control: {net} allow")
        for o in dns.get("overrides", []):
            name = o["name"].rstrip(".") + "."
            for ip in o["ips"]:
                rr = "AAAA" if ":" in ip else "A"
                lines.append(f'\tlocal-data: "{name} {rr} {ip}"')
        if not dns.get("dnssec", True):
            lines.append('\tmodule-config: "iterator"')
        tls = dns.get("forwardTls")
        if tls and dns.get("forwarders"):
            lines.append(f"\ttls-cert-bundle: {self.mech.get('caBundle', '/etc/ssl/certs/ca-certificates.crt')}")
        custom = dns.get("unboundCustom", "").strip()
        if custom:
            if not custom.startswith("server:"):
                custom = "server:\n" + custom
            lines.append(custom)
        if dns.get("forwarders"):
            lines += ["forward-zone:", '\tname: "."']
            if tls:
                # DoT: certificate is checked against authName; port 853 unless the entry names one.
                auth = tls.get("authName")
                lines.append("\tforward-tls-upstream: yes")
                for a in dns["forwarders"]:
                    addr = a if "@" in a else f"{a}@853"
                    lines.append(f"\tforward-addr: {addr}#{auth}" if auth and "#" not in addr else f"\tforward-addr: {addr}")
            else:
                lines += [f"\tforward-addr: {a}" for a in dns["forwarders"]]
        return "\n".join(lines) + "\n"


def render(site, mech):
    if site.get("version") != 1:
        raise SiteError("unsupported site version")
    c = Compiler(site, mech)
    out = {
        "nftables.nft": c.nftables(),
        "kea-dhcp4.json": json.dumps(c.kea(), indent=2) + "\n",
        "unbound.conf": c.unbound(),
        "routing.json": json.dumps(c.routing(), indent=2) + "\n",
        "limiters.json": json.dumps(c.limiters_json(), indent=2) + "\n",
        "blocklists.json": json.dumps(c.blocklists(), indent=2) + "\n",
    }
    for name, text in c.networkd().items():
        out[f"networkd/{name}"] = text
    return out


def main(argv):
    if len(argv) != 4:
        sys.exit(__doc__)
    site = json.loads(Path(argv[1]).read_text())
    mech = json.loads(Path(argv[2]).read_text())
    out = Path(argv[3])
    try:
        files = render(site, mech)
    except SiteError as e:
        sys.exit(f"router-render: {e}")
    (out / "networkd").mkdir(parents=True, exist_ok=True)
    for name, text in files.items():
        p = out / name
        tmp = p.with_suffix(p.suffix + ".tmp")
        tmp.write_text(text)
        tmp.chmod(0o640)
        tmp.replace(p)


if __name__ == "__main__":
    main(sys.argv)
