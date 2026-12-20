"""Unit tests for modules/nixos/router/render.py against the fixture site."""

import copy
import importlib.util
import json
import os
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
RENDER = Path(os.environ["ROUTER_RENDER_PY"]) if "ROUTER_RENDER_PY" in os.environ else HERE.parents[2] / "modules/nixos/router/render.py"

_spec = importlib.util.spec_from_file_location("render", RENDER)
assert _spec is not None and _spec.loader is not None
render = importlib.util.module_from_spec(_spec)
sys.modules["render"] = render
_spec.loader.exec_module(render)

MECH = {"wanIf": "wan0", "trunkIf": "trunk0", "secretsDir": "/keys", "managementZone": "lan"}


@pytest.fixture
def site():
    return json.loads((HERE / "fixture-site.json").read_text())


def out(site):
    return render.render(site, MECH)


def chain(nft, name):
    start = nft.index(f"\tchain {name} {{")
    return nft[start: nft.index("\n\t}", start)]


def test_vpn_policy_sets_route_mark_and_kill_bit(site):
    nft = out(site)["nftables.nft"]
    routing = json.loads(out(site)["routing.json"])
    us = routing["targets"]["us_pref"]
    assert us["members"] == ["wg_us", "wg_nl"]
    mark = us["mark"] | render.KILL_BIT
    assert f"ip saddr 10.10.20.0/24 meta mark set {mark:#x}" in chain(nft, "pr_torrent")


def test_wan_gateway_is_not_marked(site):
    assert "meta mark set" not in chain(out(site)["nftables.nft"], "pr_iot")


def test_first_match_order_is_preserved(site):
    lan = chain(out(site)["nftables.nft"], "fw_lan")
    assert lan.index("10.10.1.4") < lan.index("ip daddr 10.10.20.0/24 drop")
    assert lan.index(".17 via NL") < lan.index(".17 kill switch")


def test_floating_rules_come_before_dnat_accept_and_zone_rules(site):
    wan = chain(out(site)["nftables.nft"], "fw_wan")
    assert wan.index("@BAD_NETS drop") < wan.index("ct status dnat accept")


def test_kill_switch_is_in_forward_chain(site):
    fwd = chain(out(site)["nftables.nft"], "forward")
    kill = fwd.index("kill switch")
    assert kill < fwd.index("ct state established,related accept")
    assert "ct direction original" in fwd


def test_inbound_tunnel_connections_get_reply_mark_without_kill_bit(site):
    pre = chain(out(site)["nftables.nft"], "mangle_pre")
    routing = json.loads(out(site)["routing.json"])
    m = routing["targets"]["wg_us"]["mark"] | render.INBOUND_BIT
    assert f'iifname "wg_us" ct state new ct mark set {m:#x} return' in pre


def test_local_nets_bypass_policy_routing(site):
    pre = chain(out(site)["nftables.nft"], "mangle_pre")
    assert pre.index("@local_nets return") < pre.index("iifname vmap")


def test_dns_redirect_and_dnat(site):
    nat = chain(out(site)["nftables.nft"], "nat_pre")
    assert 'iifname "trunk0.100" fib daddr type != local' in nat and "redirect to :53" in nat
    assert "dnat ip to 10.10.30.2:32400" in nat


def test_limiter_marks_and_class(site):
    fam = chain(out(site)["nftables.nft"], "fw_family")
    lim = json.loads(out(site)["limiters.json"])
    assert lim["classes"][0]["rate"] == "1mbit"
    assert f"meta mark or {lim['classes'][0]['mark']:#x}" in fam


def test_kea_reservations_and_raw_option(site):
    kea = json.loads(out(site)["kea-dhcp4.json"])["Dhcp4"]
    assert kea["interfaces-config"]["interfaces"] == ["trunk0.100", "trunk0"]
    lan = next(s for s in kea["subnet4"] if s["subnet"] == "10.10.1.0/24")
    assert lan["reservations"] == [{"hw-address": "02:00:00:00:00:99", "ip-address": "10.10.1.99", "hostname": "reserved"}]
    assert {"code": 43, "csv-format": False, "data": "01040A0A0123", "always-send": True} in lan["option-data"]


def test_unbound_overrides_custom_and_dnssec(site):
    ub = out(site)["unbound.conf"]
    assert 'local-data: "nas.home.test. A 10.10.1.50"' in ub
    assert 'module-config: "iterator"' in ub
    assert "forward-addr: 203.0.113.1" in ub
    site["dns"]["dnssec"] = True
    assert "module-config" not in out(site)["unbound.conf"]


def test_unbound_dot_forwarding(site):
    site["dns"]["forwarders"] = ["203.0.113.1", "203.0.113.2@8853"]
    site["dns"]["forwardTls"] = {"authName": "dns.example"}
    ub = out(site)["unbound.conf"]
    assert "forward-tls-upstream: yes" in ub
    assert "forward-addr: 203.0.113.1@853#dns.example" in ub
    assert "forward-addr: 203.0.113.2@8853#dns.example" in ub
    # cert bundle must land in server:, ahead of the verbatim custom block
    assert ub.index("tls-cert-bundle:") < ub.index("define-tag")


def test_networkd_vlans_and_wireguard(site):
    files = out(site)
    assert "VLAN=trunk0.100" in files["networkd/30-trunk0.network"]
    wg = files["networkd/20-wg_us.netdev"]
    assert "PrivateKeyFile=/keys/wg_us_private_key" in wg
    assert "Endpoint=203.0.113.10:51820" in wg


@pytest.mark.parametrize(
    "mutate",
    [
        lambda s: s["rules"].append({**s["rules"][0], "src": "NO_SUCH_ALIAS"}),
        lambda s: s["rules"].append({**s["rules"][0], "action": "pass", "gateway": "nope"}),
        lambda s: s["gatewayGroups"].update(bad=["wg_xx"]),
        lambda s: s["rules"].append({**s["rules"][0], "proto": None, "dstPort": "53"}),
        lambda s: s.update(version=2),
    ],
)
def test_bad_site_is_rejected(site, mutate):
    s = copy.deepcopy(site)
    mutate(s)
    with pytest.raises(render.SiteError):
        out(s)


def test_reply_direction_only_restores_non_kill_marks(site):
    pre = chain(out(site)["nftables.nft"], "mangle_pre")
    assert f"ct direction original ct mark & {render.INBOUND_BIT:#x} == 0 meta mark set ct mark" in pre
    assert f"ct direction reply ct mark & {render.KILL_BIT:#x} == 0 meta mark set ct mark" in pre
