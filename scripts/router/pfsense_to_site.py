#!/usr/bin/env python3
"""Convert a pfSense REST API v2 export into a router-site.json document.

Usage: pfsense_to_site.py EXPORT_DIR > site.json

EXPORT_DIR holds one JSON file per endpoint, named after the endpoint path with
"/" replaced by "_" (firewall_rules.json, interfaces.json, ...), as written by
`scripts/router/pfsense-export`. The output is site data and is private: write
it to a 0600 file and encrypt it with sops; never commit it in plaintext.

The schema is documented in modules/nixos/router/README.md. This converter is a
first draft generator: review its warnings (stderr) and the result by hand.
"""

import json
import re
import sys
from pathlib import Path
from typing import Any


def warn(msg):
    print(f"pfsense_to_site: warning: {msg}", file=sys.stderr)


def load(d, name, default=None):
    """Return the endpoint's `data` (a list or dict), or `default` if absent."""
    p = Path(d) / f"{name}.json"
    if not p.exists():
        warn(f"missing {p.name}")
        return [] if default is None else default
    data: Any = json.loads(p.read_text())["data"]
    return data


def slug(s):
    return re.sub(r"[^a-z0-9]+", "_", s.lower()).strip("_")


# pfSense interface descr -> zone name. Anything else is slugged from descr.
ZONE_RENAMES = {
    "wan": "wan",
    "lan": "lan",
    "opt3": "docker",
    "iot_of_death": "iot",
    "torrent_dmz": "torrent",
    "media_dmz": "media",
    "slskd_dmz": "slskd",
    "family_dmz": "family",
    "airvpn_us": "wg_us",
    "airvpn_nl": "wg_nl",
}


def convert(d):
    ifaces = load(d, "interfaces")
    tunnels = {t["name"]: t for t in load(d, "vpn_wireguard_tunnels")}
    peers = load(d, "vpn_wireguard_peers")

    zone_of = {}  # pfSense id (lan, opt3, ...) -> zone name
    zones = {}
    for i in ifaces:
        if not i.get("enable"):
            continue
        name = ZONE_RENAMES.get(slug(i["descr"]), ZONE_RENAMES.get(i["id"], slug(i["descr"])))
        zone_of[i["id"]] = name
        hw = i["if"]
        if i["id"] == "wan":
            zones[name] = {"kind": "wan", "addressing": i["typev4"]}
        elif hw.startswith("tun_wg"):
            t = tunnels.get(hw, {})
            ps = [p for p in peers if p["tun"] == hw]
            if len(ps) != 1:
                warn(f"{hw}: expected 1 peer, found {len(ps)}")
            p = ps[0] if ps else {}
            zones[name] = {
                "kind": "wireguard",
                "address": f"{i['ipaddr']}/{i['subnet']}",
                "mtu": int(t.get("mtu") or 1420),
                "listenPort": int(t["listenport"]) if t.get("listenport") else None,
                "keySecret": f"{name}_private_key",
                "pskSecret": f"{name}_preshared_key" if p.get("presharedkey") else None,
                "peer": {
                    "endpoint": p.get("endpoint"),
                    "port": int(p["port"]) if p.get("port") else None,
                    "publicKey": p.get("publickey"),
                    "allowedIPs": [
                        f"{a['address']}/{a['mask']}"
                        for a in (p.get("allowedips") or [])
                        if ":" not in a["address"]
                    ],
                    "keepalive": int(p["persistentkeepalive"]) if p.get("persistentkeepalive") else None,
                    "descr": p.get("descr"),
                },
            }
        else:
            vlan = int(hw.split(".", 1)[1]) if "." in hw else None
            zones[name] = {"kind": "lan", "vlan": vlan, "address": f"{i['ipaddr']}/{i['subnet']}"}
    # pfSense's Tailscale package interface: referenced by rules as "Tailscale".
    zones["tailscale"] = {"kind": "tailscale"}
    zone_of["Tailscale"] = "tailscale"

    # Gateways and groups -> egress targets.
    gw_target = {}
    for g in load(d, "routing_gateways"):
        z = zone_of.get(g["interface"])
        gw_target[g["name"]] = z
    groups = {}
    for g in load(d, "routing_gateway_groups"):
        members = sorted(g["priorities"], key=lambda m: int(m["tier"]))
        name = slug(g["name"].replace("AIRVPN_", "").replace("_PREFERRED", "_pref"))
        groups[name] = [gw_target[m["gateway"]] for m in members]
        gw_target[g["name"]] = name

    def addr(a):
        """pfSense address token -> site address token."""
        if a is None:
            return "any"
        neg = a.startswith("!")
        a = a[1:] if neg else a
        base, _, suffix = a.partition(":")
        if base in zone_of and suffix in ("", "ip"):
            a = zone_of[base] + (":ip" if suffix == "ip" else "")
        return ("!" if neg else "") + a

    aliases = {}
    for a in load(d, "firewall_aliases"):
        if a["type"] == "urltable":
            aliases[a["name"]] = {"type": "urltable", "feeds": []}
            warn(f"alias {a['name']}: urltable feed URLs not in API export; fill 'feeds' by hand")
        else:
            entries = [e for e in a["address"] if ":" not in e]
            dropped = [e for e in a["address"] if ":" in e]
            if dropped:
                warn(f"alias {a['name']}: dropped IPv6 entries {dropped}")
            fqdn = [e for e in entries if re.search(r"[a-z]", e)]
            if fqdn:
                warn(f"alias {a['name']}: FQDN entries {fqdn} need runtime resolution")
            aliases[a["name"]] = {"type": a["type"], "entries": entries}

    rules = []
    for r in load(d, "firewall_rules"):
        if r.get("disabled"):
            continue
        if r.get("ipprotocol") == "inet6":
            continue  # IPv6 is off on this router
        gw = r.get("gateway")
        rules.append(
            {
                "floating": bool(r.get("floating")),
                "zones": [zone_of.get(z, z) for z in r["interface"]],
                "action": r["type"],
                "proto": r.get("protocol"),
                "src": addr(r.get("source")),
                "srcPort": r.get("source_port"),
                "dst": addr(r.get("destination")),
                "dstPort": r.get("destination_port"),
                "gateway": gw_target.get(gw, gw) if gw and r["type"] == "pass" else None,
                "limiter": r.get("dnpipe") or None,
                "descr": r.get("descr") or "",
            }
        )

    forwards = []
    for f in load(d, "firewall_nat_port_forwards"):
        if f.get("disabled"):
            continue
        forwards.append(
            {
                "zone": zone_of.get(f["interface"], f["interface"]),
                "proto": f["protocol"],
                "src": addr(f.get("source")),
                "dst": addr(f.get("destination")),
                "dstPort": f["destination_port"],
                "target": "self" if f["target"] == "127.0.0.1" else f["target"],
                "targetPort": f["local_port"],
                "descr": f.get("descr") or "",
            }
        )

    limiters = {}
    for l in load(d, "firewall_traffic_shaper_limiters"):
        bw = l["bandwidth"][0]
        limiters[l["name"]] = {"rate": f"{bw['bw']}{bw['bwscale'][0].lower()}bit"}
    used = {r["limiter"] for r in rules if r["limiter"]}
    limiters = {k: v for k, v in limiters.items() if k in used}

    dhcp = {}
    for s in load(d, "services_dhcp_servers"):
        if not s.get("enable"):
            continue
        z = zone_of[s["interface"]]
        opts = [
            {"code": int(o["number"]), "type": o["type"], "value": o["value"]}
            for o in (s.get("numberoptions") or [])
        ]
        dhcp[z] = {
            "range": [s["range_from"], s["range_to"]],
            "dns": s.get("dnsserver") or None,
            "options": opts,
            "static": [
                {"mac": m["mac"], "ip": m["ipaddr"], "hostname": m.get("hostname") or None}
                for m in (s.get("staticmap") or [])
            ],
        }
        if s.get("netboot"):
            warn(f"dhcp {z}: netboot enabled in pfSense; not carried over")

    res = load(d, "services_dns_resolver_settings", {})
    sysdns = load(d, "system_dns", {})
    domain = load(d, "system_hostname", {}).get("domain")
    dns = {
        "forwarders": sysdns.get("dnsserver", []) if res.get("forwarding") else [],
        "dnssec": bool(res.get("dnssec")),
        "overrides": [
            {"name": f"{h['host']}.{h['domain']}", "ips": h["ip"]}
            for h in load(d, "services_dns_resolver_host_overrides")
        ],
        "accessAllow": [
            f"{n['network']}/{n['mask']}"
            for acl in load(d, "services_dns_resolver_access_lists")
            if acl["action"] == "allow"
            for n in acl["networks"]
        ],
        "unboundCustom": res.get("custom_options") or "",
    }
    if dns["forwarders"] and (res.get("forward_tls_upstream") or res.get("tls_forwarding")):
        dns["forwardTls"] = {"authName": None}
        warn("dns: forwarding uses DoT; set dns.forwardTls.authName (e.g. security.cloudflare-dns.com) or certs go unverified")
    elif dns["forwarders"]:
        warn("dns: forwarders found but no DoT flag in the export; if pfSense uses TLS upstream, add dns.forwardTls")

    return {
        "version": 1,
        "domain": domain,
        "zones": zones,
        "gatewayGroups": groups,
        "aliases": aliases,
        "rules": rules,
        "forwards": forwards,
        "limiters": limiters,
        "dhcp": dhcp,
        "dns": dns,
        "tailscale": {"advertiseRoutes": []},
    }


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    json.dump(convert(sys.argv[1]), sys.stdout, indent=2)
    print()
