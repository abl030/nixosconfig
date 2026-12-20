#!/usr/bin/env python3
"""Minimal AirVPN API client for router tunnel automation (doc1 only).

  airvpn.py status [CC ...]             public server list (load, users, health)
  airvpn.py sessions                    active sessions on the account
  airvpn.py devices                     list devices
  airvpn.py device-add NAME             create a device (WireGuard key pair) named NAME
  airvpn.py device-del NAME             delete the device named NAME
  airvpn.py wg NAME SERVER OUT [ENTRY]  write a WireGuard config for device NAME and
                                        server/country SERVER to OUT (0600); ENTRY 1-4

Key: $AIRVPN_API_ENV (dotenv, default /run/secrets/airvpn-api.env), else
`sops -d secrets/hosts/proxmox-vm/airvpn-api.env`. It is sent only as the
API-KEY header. Generated configs hold private keys: never print them.
Limit: 600 requests / 10 min per IP, or AirVPN bans the IP.
"""

import json
import os
import subprocess
import sys
import urllib.parse
import urllib.request
from pathlib import Path

API = "https://airvpn.org/api/"
REPO = Path(__file__).resolve().parents[2]


def key():
    env = Path(os.environ.get("AIRVPN_API_ENV", "/run/secrets/airvpn-api.env"))
    text = env.read_text() if env.is_file() and os.access(env, os.R_OK) else subprocess.run(
        ["sops", "-d", "hosts/proxmox-vm/airvpn-api.env"], cwd=REPO / "secrets",
        check=True, capture_output=True, text=True).stdout
    for line in text.splitlines():
        if line.startswith("AIRVPN_API_KEY="):
            return line.split("=", 1)[1].strip()
    sys.exit("airvpn: no AIRVPN_API_KEY")


def call(service, params=None, method="GET", auth=True, raw=False):
    params = dict(params or {}, format="json") if not raw else dict(params or {})
    data = None
    url = API + service + "/"
    if method == "GET":
        url += "?" + urllib.parse.urlencode(params)
    else:
        data = urllib.parse.urlencode(params).encode()
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("User-Agent", "router-automation")
    if auth:
        req.add_header("API-KEY", key())
    with urllib.request.urlopen(req, timeout=30) as r:
        body = r.read()
    if raw:
        return body
    j = json.loads(body)
    if isinstance(j, dict) and j.get("result") not in (None, "ok"):
        sys.exit(f"airvpn {service}: {j.get('result')}")
    return j


def devices():
    j = call("devices", {"action": "list"}, method="POST")
    return j.get("devices", j if isinstance(j, list) else [])


def find(name):
    return next((d for d in devices() if d.get("name") == name), None)


def main(a):
    if not a:
        sys.exit(__doc__)
    cmd = a[0]
    if cmd == "status":
        for s in call("status", auth=False)["servers"]:
            if len(a) == 1 or s.get("country_code") in a[1:]:
                print(f"{s['country_code']} {s['public_name']:<14} {s.get('location',''):<14} load={s.get('currentload')}% users={s.get('users')} {s.get('health')}")
    elif cmd == "sessions":
        for s in call("userinfo").get("sessions", []):
            print(s.get("device_name"), s.get("server_name"), s.get("server_country_code"), s.get("connected_since_date"))
    elif cmd == "devices":
        for d in devices():
            print({k: v for k, v in d.items() if "key" not in k.lower() and "psk" not in k.lower()})
    elif cmd == "device-add":
        if find(a[1]):
            sys.exit(f"device {a[1]} exists")
        before = {d.get("id") for d in devices()}
        call("devices", {"action": "add"}, method="POST")
        new = [d for d in devices() if d.get("id") not in before]
        if len(new) != 1:
            sys.exit(f"device-add: expected one new device, saw {len(new)}")
        call("devices", {"action": "modify", "id": new[0]["id"], "name": a[1]}, method="POST")
        print("added", a[1])
    elif cmd == "device-del":
        d = find(a[1])
        if not d:
            sys.exit(f"no device {a[1]}")
        call("devices", {"action": "delete", "id": d["id"]}, method="POST")
        print("deleted", a[1])
    elif cmd == "wg":
        name, server, out = a[1], a[2], Path(a[3])
        entry = a[4] if len(a) > 4 else "1"
        dev = find(name)
        if not dev:
            sys.exit(f"no device {name}")
        conf = call("generator", {"protocols": f"wireguard_{entry}_udp_1637", "servers": server, "device": name,
                                  "system": "linux", "iplayer_entry": "ipv4", "iplayer_exit": "ipv4",
                                  "wireguard_persistent_keepalive": "15"}, raw=True).decode()
        if "[Interface]" not in conf or "your_private_key" in conf:
            sys.exit("generator: no usable WireGuard config (new device not ready yet? retry in a minute)")
        # An unknown `device` silently yields the account's FIRST device (another host's live
        # tunnel key). Refuse unless the address is this device's own.
        addrs = [x.strip() for l in conf.splitlines() if l.startswith("Address") for x in l.split("=", 1)[1].split(",")]
        if f"{dev['wireguard_ipv4']}/32" not in addrs:
            sys.exit(f"generator returned another device's config (wanted {name}); refusing")
        fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(conf)
        print("wrote", out)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
