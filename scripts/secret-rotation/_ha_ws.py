#!/usr/bin/env python3
"""Home Assistant long-lived token helper for rotate-secret recipes (stdlib only).

  _ha_ws.py check  <url> <token-file>                       -> "ok" | "refused"
  _ha_ws.py whoami <url> <token-file>                       -> "<user id> admin=<bool> token=<refresh id>"
  _ha_ws.py mint   <url> <token-file> <client-name> <out>   -> writes a new
        long-lived token for the same user (10-year lifespan) to <out> (0600)
  _ha_ws.py revoke <url> <token-file> <old-token-file>      -> deletes the old
        token's refresh token (its JWT "iss"), authenticated with <token-file>
  _ha_ws.py revoke-id <url> <token-file> <refresh id>       -> deletes that refresh
        token of the same user (an orphan minted by a run that stopped)

Tokens come only from files and go only into the websocket auth message;
nothing secret is printed. A long-lived token is a JWT whose "iss" claim is
the id of its refresh token, which is what auth/delete_refresh_token removes.
docs/wiki/infrastructure/secret-rotation.md
"""
import base64
import json
import os
import socket
import ssl
import struct
import sys
import urllib.parse


def read(path):
    with open(path) as f:
        return f.read().strip()


def iss(token):
    p = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))["iss"]


class WS:
    def __init__(self, url):
        u = urllib.parse.urlsplit(url)
        host, port = u.hostname, u.port or 443
        raw = socket.create_connection((host, port), timeout=30)
        self.s = ssl.create_default_context().wrap_socket(raw, server_hostname=host)
        key = base64.b64encode(os.urandom(16)).decode()
        self.s.sendall((f"GET /api/websocket HTTP/1.1\r\nHost: {host}\r\nUpgrade: websocket\r\n"
                        f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
                        "Sec-WebSocket-Version: 13\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.s.recv(1)
            if not chunk:
                raise RuntimeError("websocket handshake closed")
            head += chunk
        if b" 101 " not in head.split(b"\r\n")[0]:
            raise RuntimeError("websocket handshake: " + head.split(b"\r\n")[0].decode(errors="replace"))
        self.id = 0

    def _exact(self, n):
        b = b""
        while len(b) < n:
            c = self.s.recv(n - len(b))
            if not c:
                raise RuntimeError("websocket closed")
            b += c
        return b

    def send(self, obj):
        data = json.dumps(obj).encode()
        n = len(data)
        hdr = bytes([0x81])
        if n < 126:
            hdr += bytes([0x80 | n])
        elif n < 65536:
            hdr += bytes([0x80 | 126]) + struct.pack(">H", n)
        else:
            hdr += bytes([0x80 | 127]) + struct.pack(">Q", n)
        mask = os.urandom(4)
        self.s.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def recv(self):
        msg = b""
        while True:
            b0, b1 = self._exact(2)
            n = b1 & 0x7F
            if n == 126:
                n = struct.unpack(">H", self._exact(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._exact(8))[0]
            payload = self._exact(n)
            op = b0 & 0x0F
            if op == 8:
                raise RuntimeError("websocket closed by server")
            if op in (9, 10):
                continue
            msg += payload
            if b0 & 0x80:
                return json.loads(msg)

    def auth(self, token):
        """True if accepted, False if refused."""
        if self.recv().get("type") != "auth_required":
            raise RuntimeError("no auth_required")
        self.send({"type": "auth", "access_token": token})
        t = self.recv().get("type")
        if t == "auth_ok":
            return True
        if t == "auth_invalid":
            return False
        raise RuntimeError(f"unexpected auth reply {t}")

    def call(self, msg):
        self.id += 1
        msg = dict(msg, id=self.id)
        self.send(msg)
        while True:
            r = self.recv()
            if r.get("id") == self.id and r.get("type") == "result":
                if not r.get("success"):
                    raise RuntimeError(f"{msg['type']} failed: {(r.get('error') or {}).get('code')}")
                return r.get("result")


def session(url, token_file):
    ws = WS(url)
    if not ws.auth(read(token_file)):
        print("refused")
        sys.exit(3)
    return ws


def main():
    cmd, url = sys.argv[1], sys.argv[2]
    if cmd == "check":
        ws = WS(url)
        print("ok" if ws.auth(read(sys.argv[3])) else "refused")
    elif cmd == "whoami":
        ws = session(url, sys.argv[3])
        me = ws.call({"type": "auth/current_user"})
        print(f"{me['id']} admin={me['is_admin']} token={iss(read(sys.argv[3]))}")
    elif cmd == "mint":
        ws = session(url, sys.argv[3])
        tok = ws.call({"type": "auth/long_lived_access_token",
                       "client_name": sys.argv[4], "lifespan": 3650})
        if not isinstance(tok, str) or tok.count(".") != 2:
            raise RuntimeError("unexpected mint reply")
        fd = os.open(sys.argv[5], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.write(fd, tok.encode())
        os.close(fd)
        print(f"minted token {iss(tok)} ({sys.argv[4]})", file=sys.stderr)
    elif cmd == "revoke":
        ws = session(url, sys.argv[3])
        old = iss(read(sys.argv[4]))
        if old == iss(read(sys.argv[3])):
            raise RuntimeError("refusing to revoke the token this session uses")
        ws.call({"type": "auth/delete_refresh_token", "refresh_token_id": old})
        print(f"revoked refresh token {old}", file=sys.stderr)
    elif cmd == "revoke-id":  # clean up a token minted by a run that stopped
        ws = session(url, sys.argv[3])
        if sys.argv[4] == iss(read(sys.argv[3])):
            raise RuntimeError("refusing to revoke the token this session uses")
        ws.call({"type": "auth/delete_refresh_token", "refresh_token_id": sys.argv[4]})
        print(f"revoked refresh token {sys.argv[4]}", file=sys.stderr)
    else:
        sys.exit(f"unknown command {cmd}")


if __name__ == "__main__":
    try:
        main()
    except RuntimeError as e:
        print(f"error {e}", file=sys.stderr)
        sys.exit(1)
