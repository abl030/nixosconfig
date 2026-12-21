# vpn-gateway-vm test script: homelab.router as a VPN-only gateway.
# `inet` is the internet and the one LAN host allowed to the WebUI; `lanhost` is any
# other LAN machine. Tunnel egress shows as US/NL; WAN means a leak.
import json

US, NL = "203.0.113.10", "203.0.113.20"

start_all()

inet.wait_for_unit("echo.service")
lanhost.wait_for_unit("echo.service")
for m in (vpnus, vpnnl):
    m.wait_for_unit("wireguard-wg0.service")
for u in ("router-nftables", "vpn-failover", "unbound"):
    router.wait_for_unit(f"{u}.service")
router.wait_until_succeeds("ip -4 -o addr show wan0 | grep -q 203.0.113.", timeout=60)
WAN = router.succeed("ip -4 -o addr show wan0 | awk '{print $4}' | cut -d/ -f1").strip()
for m in (torrent, usenet):
    m.wait_for_unit("echo.service")


def wait_targets(expect):
    def ok(_):
        raw = router.succeed("cat /run/router/failover-state.json 2>/dev/null || echo '{\"targets\": {}}'")
        t = json.loads(raw)["targets"]
        return all(k in t and t[k] == v for k, v in expect.items())
    retry(ok, timeout_seconds=120)


def get(m, url):
    return m.succeed(f"curl -sf --max-time 5 {url}").strip()


def fails(m, url):
    m.fail(f"curl -sf --max-time 4 {url}")


def egress(m):
    return get(m, "http://203.0.113.1/")


with subtest("each zone leaves by its own tunnel"):
    wait_targets({"us_pref": "wg_us", "nl_pref": "wg_nl"})
    assert egress(torrent) == US
    assert egress(usenet) == NL

with subtest("zones reach neither the LAN, each other, nor the gateway"):
    assert get(inet, "http://203.0.113.200/") == "lanhost", "control: lanhost answers"
    for m in (torrent, usenet):
        fails(m, "http://203.0.113.200/")
    fails(torrent, "http://10.20.20.2:6789/")
    fails(usenet, "http://10.20.10.2:8080/")
    for m, gw in ((torrent, "10.20.10.1"), (usenet, "10.20.20.1")):
        m.fail(f"nc -z -w 3 {gw} 22")
        m.fail(f"nc -z -w 3 {WAN} 22")
        assert m.succeed(f"dig +short @{gw} echo.inetsim.net").strip() == "203.0.113.1"

with subtest("LAN side: SSH and the one permitted WebUI client only"):
    lanhost.succeed(f"nc -z -w 3 {WAN} 22")
    assert get(inet, f"http://{WAN}:8080/") == "torrent"
    fails(lanhost, f"http://{WAN}:8080/")
    # A LAN host that routes via the gateway gets no transit into the zones.
    lanhost.succeed(f"ip route add 10.20.0.0/16 via {WAN}")
    fails(lanhost, "http://10.20.10.2:8080/")
    fails(lanhost, "http://10.20.20.2:6789/")

with subtest("inbound peers arrive and are answered through the tunnel"):
    assert get(inet, f"http://{US}:45726/") == "torrent"

with subtest("failover to the other tunnel and back"):
    vpnus.succeed("ip link set wg0 down")
    wait_targets({"us_pref": "wg_nl"})
    assert egress(torrent) == NL
    vpnus.succeed("ip link set wg0 up")
    wait_targets({"us_pref": "wg_us"})
    assert egress(torrent) == US

with subtest("kill switch: tunnels down, then routing leaked to WAN"):
    inet.succeed("echo MARK >> /var/log/echo.log")
    vpnus.succeed("ip link set wg0 down")
    vpnnl.succeed("ip link set wg0 down")
    wait_targets({"us_pref": None, "nl_pref": None})
    for m in (torrent, usenet):
        fails(m, "http://203.0.113.1/")
    router.succeed("systemctl stop vpn-failover.service")
    tables = json.loads(router.succeed("cat /run/router/routing.json"))["targets"]
    for t in tables.values():
        router.succeed(f"ip route replace default via 203.0.113.1 dev wan0 table {t['table']} metric 1")
    for m in (torrent, usenet):
        fails(m, "http://203.0.113.1/")
    # Replies to the WebUI client still work: only new outbound traffic is confined.
    assert get(inet, f"http://{WAN}:8080/") == "torrent"
    since = inet.succeed("sed -n '/^MARK$/,$p' /var/log/echo.log").strip()
    assert since == "MARK", f"leaked: {since}"

with subtest("fail closed: no filter means no forwarding"):
    router.succeed("systemctl stop router-nftables.service")
    assert router.succeed("cat /proc/sys/net/ipv4/ip_forward").strip() == "0"
    fails(torrent, "http://203.0.113.1/")
