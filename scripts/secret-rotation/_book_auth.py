#!/usr/bin/env python3
"""Login check / password change for the doc2 book-trial apps (rotate-secret recipes).

  _book_auth.py check  <app> <user-file> <password-file>            -> "ok" | "refused" | "error <detail>"
  _book_auth.py change <app> <user-file> <old-file> <new-file>      -> "changed" | "error <detail>"
  _book_auth.py rmab-prowlarr - <user-file> <password-file> [<key-file>] -> "ok" | "error <detail>"
      (set ReadMeABook's Prowlarr API key if given, then list indexers through it)

Credentials come only from files and go only into HTTPS request bodies/headers;
nothing secret is printed. Apps: chaptarr, booklore, booklore-opds, bookkeep,
readmeabook, storyteller, shelfarr (check only). chaptarr's change needs CHAPTARR_APIKEY_FILE (API key file).
docs/wiki/infrastructure/secret-rotation.md
"""
import base64
import html
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

URL = {
    "chaptarr": "https://chaptarr.ablz.au",
    "booklore": "https://booklore.ablz.au",
    "booklore-opds": "https://booklore.ablz.au",
    "bookkeep": "https://bookkeep.ablz.au",
    "readmeabook": "https://readmeabook.ablz.au",
    "storyteller": "https://storyteller.ablz.au",
    "shelfarr": "https://shelfarr.ablz.au",
}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def read(path):
    with open(path) as f:
        return f.read().rstrip("\n")


def req(method, url, body=None, headers=None, form=False):
    h = dict(headers or {})
    data = None
    if body is not None:
        if form:
            data = urllib.parse.urlencode(body).encode()
            h["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            data = json.dumps(body).encode()
            h["Content-Type"] = "application/json"
    r = urllib.request.Request(url, data=data, headers=h, method=method)
    try:
        resp = OPENER.open(r, timeout=30)
        return resp.status, resp.headers, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read()


def login(app, user, pw):
    """Return a bearer token / True on success, None when refused."""
    base = URL[app]
    if app == "chaptarr":
        code, hdr, _ = req("POST", base + "/login", {"username": user, "password": pw, "rememberMe": "on"}, form=True)
        loc = hdr.get("Location", "") if hdr else ""
        cookies = hdr.get_all("Set-Cookie") or [] if hdr else []
        if code in (302, 303) and "loginFailed" not in loc and any("Auth" in c for c in cookies):
            return True
        if code in (302, 303) and "loginFailed" in loc:
            return None
        raise RuntimeError(f"chaptarr login HTTP {code}")
    if app == "booklore-opds":
        tok = base64.b64encode(f"{user}:{pw}".encode()).decode()
        code, _, _ = req("GET", base + "/api/v1/opds", headers={"Authorization": "Basic " + tok})
        if code == 200:
            return True
        if code == 401:
            return None
        raise RuntimeError(f"opds HTTP {code}")
    if app == "shelfarr":
        # Rails form login: session cookie + CSRF token from the login page.
        code, hdr, body = req("GET", base + "/session/new")
        m = re.search(rb'name="authenticity_token" value="([^"]+)"', body)
        if code != 200 or not m:
            raise RuntimeError(f"shelfarr login page HTTP {code}")
        cookie = "; ".join(c.split(";", 1)[0] for c in (hdr.get_all("Set-Cookie") or []))
        code, hdr, _ = req("POST", base + "/session",
                           {"authenticity_token": html.unescape(m.group(1).decode()), "username": user, "password": pw},
                           headers={"Cookie": cookie}, form=True)
        loc = hdr.get("Location", "") if hdr else ""
        if code in (302, 303) and "/session" not in loc:
            return True
        if code in (302, 303) and "/session/new" in loc:
            return None
        raise RuntimeError(f"shelfarr login HTTP {code}")
    if app == "storyteller":
        code, _, body = req("POST", base + "/api/v2/token", {"usernameOrEmail": user, "password": pw}, form=True)
        if code == 200:
            return json.loads(body)["access_token"]
        if code in (400, 401, 403):
            return None
        raise RuntimeError(f"storyteller token HTTP {code}")
    path = {"booklore": "/api/v1/auth/login", "bookkeep": "/api/auth/login",
            "readmeabook": "/api/auth/local/login"}[app]
    code, _, body = req("POST", base + path, {"username": user, "password": pw})
    if code == 200:
        d = json.loads(body)
        return d.get("accessToken") or d.get("access_token")
    if code in (400, 401, 403):
        return None
    raise RuntimeError(f"{app} login HTTP {code}")


def change(app, user, old, new):
    base = URL[app]
    if app == "chaptarr":
        key = read(os.environ["CHAPTARR_APIKEY_FILE"])
        hk = {"X-Api-Key": key}
        code, _, body = req("GET", base + "/api/v1/config/host", headers=hk)
        if code != 200:
            raise RuntimeError(f"GET config/host HTTP {code}")
        cfg = json.loads(body)
        if cfg.get("username") != user:
            raise RuntimeError("chaptarr host config username differs")
        cfg["password"] = new
        cfg["passwordConfirmation"] = new
        code, _, _ = req("PUT", f"{base}/api/v1/config/host/{cfg['id']}", cfg, headers=hk)
        if code not in (200, 202):
            raise RuntimeError(f"PUT config/host HTTP {code}")
        return
    if app == "booklore-opds":
        admin_user, admin_pw = read(os.environ["BOOKLORE_ADMIN_USER_FILE"]), read(os.environ["BOOKLORE_ADMIN_PASSWORD_FILE"])
        tok = login("booklore", admin_user, admin_pw)
        if not tok:
            raise RuntimeError("booklore admin login refused")
        ha = {"Authorization": "Bearer " + tok}
        code, _, body = req("GET", base + "/api/v2/opds-users", headers=ha)
        if code != 200:
            raise RuntimeError(f"GET opds-users HTTP {code}")
        users = [u for u in json.loads(body) if u.get("username") == user]
        if len(users) != 1:
            raise RuntimeError(f"{len(users)} OPDS users with that name")
        u = users[0]
        sort = u.get("sortOrder")
        # No password update exists for OPDS users: delete, then recreate with
        # the same name and sort order; recreate with the old value on failure.
        code, _, _ = req("DELETE", f"{base}/api/v2/opds-users/{u['id']}", headers=ha)
        if code not in (200, 204):
            raise RuntimeError(f"DELETE opds user HTTP {code}")
        body = {"username": user, "password": new}
        if sort:
            body["sortOrder"] = sort
        code, _, _ = req("POST", base + "/api/v2/opds-users", body, headers=ha)
        if code not in (200, 201):
            body["password"] = old
            code2, _, _ = req("POST", base + "/api/v2/opds-users", body, headers=ha)
            raise RuntimeError(f"recreate OPDS user HTTP {code}; restored old: HTTP {code2}")
        return
    tok = login(app, user, old)
    if not tok:
        raise RuntimeError("old password refused")
    ha = {"Authorization": "Bearer " + tok}
    if app == "booklore":
        body = {"currentPassword": old, "newPassword": new}
        code, _, _ = req("PUT", base + "/api/v1/users/change-password", body, headers=ha)
        if code == 405:
            code, _, _ = req("POST", base + "/api/v1/users/change-password", body, headers=ha)
    elif app == "bookkeep":
        code, _, _ = req("PUT", base + "/api/users/me/password",
                         {"current_password": old, "new_password": new}, headers=ha)
    elif app == "storyteller":
        # Storyteller's only password change is a Next.js server action; its
        # PUT /api/v2/user stores the fields it is given, so send the argon2
        # hash made by Storyteller's own argon2 module (STORYTELLER_HASH_FILE).
        code, _, _ = req("PUT", base + "/api/v2/user",
                         {"hashedPassword": read(os.environ["STORYTELLER_HASH_FILE"])}, headers=ha)
    elif app == "readmeabook":
        body = {"currentPassword": old, "newPassword": new, "confirmPassword": new}
        code, _, _ = req("POST", base + "/api/auth/change-password", body, headers=ha)
        if code == 405:
            code, _, _ = req("PUT", base + "/api/auth/change-password", body, headers=ha)
    else:
        raise RuntimeError("unknown app")
    if code not in (200, 204):
        raise RuntimeError(f"change-password HTTP {code}")


def rmab_prowlarr(admin_user, admin_pw, key_file):
    """ReadMeABook's Prowlarr connection: optionally set its API key from
    key_file (RMAB stores it encrypted, so only its API can), then make RMAB
    list Prowlarr's indexers with the stored key."""
    base = URL["readmeabook"]
    tok = login("readmeabook", admin_user, admin_pw)
    if not tok:
        raise RuntimeError("readmeabook admin login refused")
    ha = {"Authorization": "Bearer " + tok}
    if key_file:
        code, _, body = req("GET", base + "/api/admin/settings", headers=ha)
        if code != 200:
            raise RuntimeError(f"GET settings HTTP {code}")
        url = (json.loads(body).get("prowlarr") or {}).get("url")
        if not url:
            raise RuntimeError("no Prowlarr URL in RMAB settings")
        code, _, _ = req("PUT", base + "/api/admin/settings/prowlarr",
                         {"url": url, "apiKey": read(key_file)}, headers=ha)
        if code != 200:
            raise RuntimeError(f"PUT prowlarr settings HTTP {code}")
    code, _, body = req("GET", base + "/api/admin/settings/prowlarr/indexers", headers=ha)
    if code != 200 or not json.loads(body).get("indexers"):
        raise RuntimeError(f"RMAB -> Prowlarr indexers HTTP {code}")


def bookkeep_server(admin_user, admin_pw, booklore_user, new_file):
    """Bookkeep's stored Booklore login: optionally set its password from
    new_file (which clears Bookkeep's cached tokens), then make Bookkeep
    authenticate to Booklore afresh by listing that server's books."""
    base = URL["bookkeep"]
    tok = login("bookkeep", admin_user, admin_pw)
    if not tok:
        raise RuntimeError("bookkeep admin login refused")
    ha = {"Authorization": "Bearer " + tok}
    code, _, body = req("GET", base + "/api/booklore/", headers=ha)
    if code != 200:
        raise RuntimeError(f"GET booklore servers HTTP {code}")
    servers = [s for s in json.loads(body) if s.get("username") == booklore_user]
    if len(servers) != 1:
        raise RuntimeError(f"{len(servers)} bookkeep Booklore servers use that account")
    sid = servers[0]["id"]
    if new_file:
        code, _, _ = req("PUT", f"{base}/api/booklore/{sid}", {"password": read(new_file)}, headers=ha)
        if code != 200:
            raise RuntimeError(f"PUT booklore server HTTP {code}")
    code, _, _ = req("GET", f"{base}/api/booklore/{sid}/books", headers=ha)
    if code != 200:
        raise RuntimeError(f"bookkeep -> Booklore books HTTP {code}")


def main():
    action, app = sys.argv[1], sys.argv[2]
    user = read(sys.argv[3])
    try:
        if action == "check":
            print("ok" if login(app, user, read(sys.argv[4])) else "refused")
        elif action == "change":
            change(app, user, read(sys.argv[4]), read(sys.argv[5]))
            print("changed")
        elif action == "rmab-prowlarr":
            rmab_prowlarr(user, read(sys.argv[4]), sys.argv[5] if len(sys.argv) > 5 else None)
            print("ok")
        elif action == "bookkeep-server":
            bookkeep_server(user, read(sys.argv[4]), read(sys.argv[5]), sys.argv[6] if len(sys.argv) > 6 else None)
            print("ok")
        else:
            sys.exit("usage: _book_auth.py check|change ...")
    except Exception as e:  # report the kind of failure, never a value
        print(f"error {type(e).__name__}: {e}")


if __name__ == "__main__":
    main()
