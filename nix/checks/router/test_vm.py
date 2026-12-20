# router-vm test script (NixOS test driver; machines are globals).
# Echo servers on `inet` answer with the client address they saw, so egress
# identity is: router WAN address (direct), 203.0.113.10 (US), 203.0.113.20 (NL).
import json
import time

US, NL = "203.0.113.10", "203.0.113.20"

start_all()

inet.wait_for_unit("dnsmasq.service")
inet.wait_for_unit("echo.service")
for m in (vpnus, vpnnl):
    m.wait_for_unit("wireguard-wg0.service")
router.wait_for_unit("router-nftables.service")
router.wait_for_unit("vpn-failover.service")
router.wait_for_unit("unbound.service")
router.wait_for_unit("kea-dhcp4-server.service")
router.wait_until_succeeds("ip -4 -o addr show wan0 | grep -q 203.0.113.", timeout=60)
WAN = router.succeed("ip -4 -o addr show wan0 | awk '{print $4}' | cut -d/ -f1").strip()


def failover_state():
    return json.loads(router.succeed("cat /run/router/failover-state.json 2>/dev/null || echo '{\"targets\": {}}'"))


def wait_targets(expect, timeout=60):
    def ok(_):
        t = failover_state()["targets"]
        return all(t.get(k) == v for k, v in expect.items())
    try:
        retry(ok, timeout_seconds=timeout)
    except Exception:
        print(router.execute("journalctl -u vpn-failover --no-pager | tail -40; ip rule; ip route show table all | grep -v local; wg show")[1])
        raise


def get(m, url, src=None, timeout=5):
    iface = f"--interface {src} " if src else ""
    return m.succeed(f"curl -sf --max-time {timeout} {iface}{url}").strip()


def fails(m, url, src=None, timeout=4):
    iface = f"--interface {src} " if src else ""
    m.fail(f"curl -sf --max-time {timeout} {iface}{url}")


def egress(m, src=None):
    return get(m, "http://203.0.113.1/", src)


with subtest("both tunnels come up and targets pick their preferred tunnel"):
    wait_targets({"us_pref": "wg_us", "nl_pref": "wg_nl"}, timeout=120)

with subtest("1. egress identity per zone"):
    assert egress(lan, "10.10.1.10") == WAN
    assert egress(lan, "10.10.1.17") == NL, "nl_pref host"
    assert egress(lan, "10.10.1.18") == US, "VPN_HOSTS alias"
    assert egress(torrent) == US
    iot.wait_until_succeeds("ip -4 addr show eth1.100 | grep -q 10.10.100.", timeout=60)
    assert egress(iot) == WAN
    assert egress(media) == WAN

with subtest("2. isolation and exceptions"):
    fails(iot, "http://10.10.1.10/")
    assert get(iot, "http://10.10.30.2:32400/") == "plex"
    fails(torrent, "http://10.10.1.10/")
    fails(media, "http://10.10.1.10/")
    fails(family, "http://203.0.113.1/")
    assert get(family, "http://203.0.113.1:7844/") == WAN
    assert get(lan, "http://10.10.20.2:8080/", "10.10.1.4") == "torrent"
    fails(lan, "http://10.10.20.2:8080/", "10.10.1.10")
    assert get(lan, "http://10.10.30.2:32400/", "10.10.1.10") == "plex"
    # A VPN-routed LAN host still reaches local zones directly (negate rule).
    assert get(lan, "http://10.10.30.2:32400/", "10.10.1.18") == "plex"

with subtest("3. DNS: redirect, overrides, tags, DoT"):
    r = iot.succeed("dig +short @8.8.8.8 echo.inetsim.net").strip()
    if r != "203.0.113.1":
        print(iot.execute("dig @8.8.8.8 echo.inetsim.net; dig @10.10.100.1 echo.inetsim.net; ip route")[1])
        print(router.execute("journalctl -u unbound --no-pager | tail -30; ss -ulpn | grep :53; nft list chain inet router nat_pre")[1])
    assert r == "203.0.113.1", f"redirected: {r!r}"
    assert iot.succeed("dig +short @10.10.100.1 echo.inetsim.net").strip() == "203.0.113.1", "DHCP-given DNS"
    assert lan.succeed("dig +short -b 10.10.1.10 @10.10.1.1 nas.home.test").strip() == "10.10.1.50"
    assert lan.succeed("dig +short -b 10.10.1.10 @10.10.1.1 youtube.com").strip() == "203.0.113.1"
    out = lan.succeed("dig -b 10.10.1.38 @10.10.1.1 youtube.com")
    assert "NXDOMAIN" in out, out
    fails(lan, "http://203.0.113.1:853/", "10.10.1.150")
    assert get(lan, "http://203.0.113.1:853/", "10.10.1.10") == WAN

with subtest("4. FAMILY upload limiter (1 Mbit/s)"):
    family.succeed("head -c 1000000 /dev/urandom > /tmp/blob")
    t0 = time.time()
    family.succeed("curl -sf --max-time 60 --data-binary @/tmp/blob http://203.0.113.1:7844/")
    took = time.time() - t0
    assert took > 5, f"1 MB at 1 Mbit/s should take ~8 s, took {took:.1f} s"

with subtest("5. inbound forwards: WAN and through the US tunnel"):
    assert get(inet, f"http://{WAN}:11338/") == "plex"
    fails(inet, f"http://{WAN}:11338/", "203.0.113.66")
    # vpnus DNATs :45726 into the tunnel; the reply must come back through it.
    rc, body = inet.execute(f"curl -sf --max-time 5 http://{US}:45726/")
    if body.strip() != "torrent":
        print(vpnus.execute("nft list ruleset; ip route; ss -tln; systemctl status nftables --no-pager | tail -5")[1])
        print(router.execute("conntrack -L 2>/dev/null | grep 45726; nft list chain inet router mangle_pre; ip rule; ip route show table 102")[1])
    assert body.strip() == "torrent", f"inbound via tunnel: rc={rc} {body!r}"

with subtest("6. failover: US down -> US-preferred traffic moves to NL, and back"):
    vpnus.succeed("ip link set wg0 down")
    wait_targets({"us_pref": "wg_nl"})
    assert egress(torrent) == NL
    assert egress(lan, "10.10.1.18") == NL
    vpnus.succeed("ip link set wg0 up")
    wait_targets({"us_pref": "wg_us"})
    assert egress(torrent) == US

with subtest("7a. kill switch: both tunnels down -> VPN sources get nothing"):
    inet.succeed("echo MARK >> /var/log/echo.log")
    vpnus.succeed("ip link set wg0 down")
    vpnnl.succeed("ip link set wg0 down")
    wait_targets({"us_pref": None, "nl_pref": None})
    fails(torrent, "http://203.0.113.1/")
    fails(lan, "http://203.0.113.1/", "10.10.1.17")
    fails(lan, "http://203.0.113.1/", "10.10.1.18")
    assert egress(lan, "10.10.1.10") == WAN, "non-VPN hosts unaffected"

with subtest("7b. kill switch holds even if routing leaks to WAN"):
    router.succeed("systemctl stop vpn-failover.service")
    gw = "203.0.113.1"
    for table in (103, 104):
        router.succeed(f"ip route replace default via {gw} dev wan0 table {table} metric 1")
    fails(torrent, "http://203.0.113.1/")
    fails(lan, "http://203.0.113.1/", "10.10.1.17")
    since = inet.succeed("sed -n '/^MARK$/,$p' /var/log/echo.log")
    leaked = [l for l in since.splitlines() if l.endswith(" " + WAN) and not l.startswith("853")]
    # Only the one deliberate non-VPN request from .10 may appear from the WAN address.
    assert len(leaked) == 1, f"VPN-policy traffic leaked to WAN: {since}"
    for table in (103, 104):
        router.succeed(f"ip route del default via {gw} dev wan0 table {table} metric 1")
    vpnus.succeed("ip link set wg0 up")
    vpnnl.succeed("ip link set wg0 up")
    router.succeed("systemctl start vpn-failover.service")
    wait_targets({"us_pref": "wg_us", "nl_pref": "wg_nl"})
    assert egress(torrent) == US

with subtest("8. router self-protection"):
    iot.fail("nc -z -w 3 10.10.100.1 22")
    lan.succeed("nc -z -w 3 10.10.1.1 22")

with subtest("9. DHCP lease in range"):
    out = iot.succeed("ip -4 -o addr show eth1.100")
    ip = out.split()[3].split("/")[0]
    assert 100 <= int(ip.split(".")[-1]) <= 200, ip

with subtest("10. re-render on change keeps working"):
    router.succeed("systemctl restart router-render.service")
    router.wait_for_unit("router-nftables.service")
    assert egress(torrent) == US
    assert egress(iot) == WAN
