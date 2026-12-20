"""vpn-failover: keep each policy-routing table pointed at a healthy tunnel.

Reads routing.json (written by router-render):

    {"routeMask": 255,
     "tunnels": {"wg_us": {"ifname": "wg_us", "probeTable": 201}, ...},
     "targets": {"us_pref": {"mark": 4, "table": 104, "members": ["wg_us", "wg_nl"]}, ...}}

Owns, and re-asserts every round:
  * ip rule  fwmark <mark>/<routeMask> lookup <table>        (prio 1000 + mark)
  * ip rule  oif <tunnel> lookup <probeTable>                  (prio 900)
  * ip route blackhole default table <table> metric 4000      (never removed)
  * ip route default dev <tunnel> table <probeTable>
  * ip route default dev <chosen> table <table> metric 10     (only while a member is up)

A tunnel is healthy when its last WireGuard handshake is recent and at least
one probe target answers a ping bound to the tunnel. Hysteresis: down after
--down-after failed rounds, up after --up-after good rounds. When a target's
chosen tunnel changes, conntrack entries carrying that target's mark are
deleted so NAT'd flows re-establish on the new path.

The kill switch does not depend on this daemon: the router nftables forward
chain drops VPN-policy traffic leaving by any non-tunnel interface.
"""

import argparse
import json
import signal
import subprocess
import sys
import time

METRIC = 10
BLACKHOLE_METRIC = 4000
HANDSHAKE_MAX = 180


def log(msg):
    print(msg, flush=True)


def sh(*args, check=False):
    r = subprocess.run(args, capture_output=True, text=True)
    if check and r.returncode != 0:
        log(f"command failed: {' '.join(args)}: {r.stderr.strip()}")
    return r


class Tunnel:
    def __init__(self, name, spec):
        self.name = name
        self.ifname = spec["ifname"]
        self.probe_table = spec["probeTable"]
        self.up = None  # unknown until the first round
        self.good = 0
        self.bad = 0

    def handshake_recent(self):
        r = sh("wg", "show", self.ifname, "latest-handshakes")
        if r.returncode != 0:
            return False
        stamps = [int(line.split()[1]) for line in r.stdout.splitlines() if len(line.split()) == 2]
        return bool(stamps) and time.time() - max(stamps) < HANDSHAKE_MAX

    def ping(self, targets):
        for t in targets:
            r = sh("ping", "-n", "-q", "-c", "1", "-W", "2", "-I", self.ifname, t)
            if r.returncode == 0:
                return True
        return False

    def probe(self, targets):
        # Pinging first also triggers a handshake on an idle tunnel.
        pinged = self.ping(targets)
        return pinged and self.handshake_recent()

    def update(self, ok, down_after, up_after):
        """Apply hysteresis; return True if the state changed."""
        if ok:
            self.good, self.bad = self.good + 1, 0
        else:
            self.good, self.bad = 0, self.bad + 1
        before = self.up
        if self.up is None:
            self.up = ok
        elif self.up and self.bad >= down_after:
            self.up = False
        elif not self.up and self.good >= up_after:
            self.up = True
        return self.up != before


class Failover:
    def __init__(self, args):
        self.args = args
        self.load()

    def load(self):
        cfg = json.loads(open(self.args.routing).read())
        self.mask = cfg["routeMask"]
        old = getattr(self, "tunnels", {})
        self.tunnels = {}
        for name, spec in cfg["tunnels"].items():
            t = Tunnel(name, spec)
            if name in old:  # keep health across reloads
                t.up, t.good, t.bad = old[name].up, old[name].good, old[name].bad
            self.tunnels[name] = t
        self.targets = cfg["targets"]
        self.chosen = getattr(self, "chosen", {})
        self.assert_static()

    def assert_static(self):
        for t in self.tunnels.values():
            sh("ip", "route", "replace", "default", "dev", t.ifname, "table", str(t.probe_table), check=True)
            sh("ip", "rule", "del", "oif", t.ifname, "lookup", str(t.probe_table), "prio", "900")
            sh("ip", "rule", "add", "oif", t.ifname, "lookup", str(t.probe_table), "prio", "900", check=True)
        for spec in self.targets.values():
            table, mark = str(spec["table"]), spec["mark"]
            sh("ip", "route", "replace", "blackhole", "default", "table", table,
               "metric", str(BLACKHOLE_METRIC), check=True)
            fw = f"{mark:#x}/{self.mask:#x}"
            prio = str(1000 + mark)
            sh("ip", "rule", "del", "fwmark", fw, "lookup", table, "prio", prio)
            sh("ip", "rule", "add", "fwmark", fw, "lookup", table, "prio", prio, check=True)

    def choose(self, spec):
        for m in spec["members"]:
            t = self.tunnels.get(m)
            if t and t.up:
                return m
        return None

    def apply(self, name, spec):
        new = self.choose(spec)
        old = self.chosen.get(name, "unset")
        table = str(spec["table"])
        if new:
            dev = self.tunnels[new].ifname
            sh("ip", "route", "replace", "default", "dev", dev, "table", table, "metric", str(METRIC), check=True)
        else:
            sh("ip", "route", "del", "default", "table", table, "metric", str(METRIC))
        if new != old:
            log(f"target {name}: {old} -> {new or 'NONE (blackhole)'}")
            if old != "unset":
                mark = f"{spec['mark']:#x}/{self.mask:#x}"
                sh("conntrack", "-D", "--mark", mark)
            self.chosen[name] = new

    def write_state(self):
        state = {
            "tunnels": {n: {"up": t.up, "good": t.good, "bad": t.bad} for n, t in self.tunnels.items()},
            "targets": {n: self.chosen.get(n) for n in self.targets},
            "time": int(time.time()),
        }
        tmp = self.args.state + ".tmp"
        with open(tmp, "w") as f:
            json.dump(state, f)
        subprocess.run(["mv", tmp, self.args.state])
        if self.args.textfile:
            lines = ["# HELP vpn_failover_tunnel_up Tunnel health as judged by vpn-failover.",
                     "# TYPE vpn_failover_tunnel_up gauge"]
            for n, t in self.tunnels.items():
                lines.append(f'vpn_failover_tunnel_up{{tunnel="{n}"}} {1 if t.up else 0}')
            lines += ["# HELP vpn_failover_target_blackholed 1 when no member of a target is up.",
                      "# TYPE vpn_failover_target_blackholed gauge"]
            for n in self.targets:
                lines.append(f'vpn_failover_target_blackholed{{target="{n}"}} {0 if self.chosen.get(n) else 1}')
            with open(self.args.textfile + ".tmp", "w") as f:
                f.write("\n".join(lines) + "\n")
            subprocess.run(["mv", self.args.textfile + ".tmp", self.args.textfile])

    def round(self):
        for t in self.tunnels.values():
            ok = t.probe(self.args.probe)
            if t.update(ok, self.args.down_after, self.args.up_after):
                log(f"tunnel {t.name}: {'UP' if t.up else 'DOWN'}")
        self.assert_static()
        for name, spec in self.targets.items():
            self.apply(name, spec)
        self.write_state()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--routing", required=True)
    p.add_argument("--state", required=True)
    p.add_argument("--probe", action="append", required=True)
    p.add_argument("--interval", type=float, default=5)
    p.add_argument("--down-after", type=int, default=3)
    p.add_argument("--up-after", type=int, default=6)
    p.add_argument("--textfile")
    args = p.parse_args()

    f = Failover(args)
    reload = {"pending": False}
    signal.signal(signal.SIGHUP, lambda *_: reload.update(pending=True))
    while True:
        if reload["pending"]:
            reload["pending"] = False
            log("reloading routing.json")
            f.load()
        try:
            f.round()
        except Exception as e:  # keep running; routing state is re-asserted next round
            log(f"round failed: {e!r}")
        time.sleep(args.interval)


if __name__ == "__main__":
    sys.exit(main())
