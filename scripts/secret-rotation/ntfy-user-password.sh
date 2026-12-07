# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: NTFY_AUTH_USERS in doc2's ntfy-server.env,
# the provisioned ntfy users ("user:bcrypt:role", comma-separated). The only
# user, abl030, is the ntfy Android app's login for the Hermes phone channel
# (docs/wiki/services/ntfy.md); Hermes itself uses a token
# (NTFY_AUTH_TOKENS), which this does not touch.
#
# new_value makes a random password, bcrypts it (htpasswd -B, the existing
# $2y$ format) and swaps only that user's entry. ntfy re-provisions users from
# the env at start, so ntfy-sh restarts after deploy. Only the hash is in
# sops, so the old password cannot be tried: verify proves the new password
# logs in and that user.db holds exactly the new hash (one hash per user, so
# the old password is refused). after() sends the new password to brain; the
# phone app must log in again with it.
# docs/wiki/infrastructure/secret-rotation.md

NTFY_USER=abl030
NTFY_URL=https://ntfy.ablz.au
# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/ntfy-server.env:NTFY_AUTH_USERS")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)
# shellcheck disable=SC2034
RESTART=("doc2:ntfy-sh.service")

# sha256 of the bcrypt hash user.db holds for $NTFY_USER.
_ntfy_db_hash() {
  ssh -o BatchMode=yes doc2 "sudo python3 -c '
import hashlib, sqlite3
c = sqlite3.connect(\"file:/var/lib/ntfy-sh/user.db?mode=ro\", uri=True)
r = c.execute(\"select pass from user where user = ? and deleted is null\", (\"$NTFY_USER\",)).fetchall()
print(len(r), hashlib.sha256(r[0][0].encode()).hexdigest() if r else \"-\")
'"
}

# sha256 of the bcrypt field of $NTFY_USER's entry in <users file>.
_ntfy_entry_hash() {
  python3 - "$1" "$NTFY_USER" <<'PY'
import hashlib, sys
v, user = open(sys.argv[1]).read().strip(), sys.argv[2]
e = [x.split(":") for x in v.split(",") if x.split(":")[0] == user]
if len(e) != 1 or len(e[0]) != 3:
    sys.exit(f"expected one {user}:hash:role entry")
print(hashlib.sha256(e[0][1].encode()).hexdigest())
PY
}

# HTTP code for GET /v1/account as $NTFY_USER with the password in <file>.
_ntfy_login() {
  printf 'user = "%s:%s"\n' "$NTFY_USER" "$(cat "$1")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 30 --config - "$NTFY_URL/v1/account"
}

preflight() {
  local want got n
  want=$(_ntfy_entry_hash "$OLD") || return 1
  read -r n got <<< "$(_ntfy_db_hash)"
  [ "$n" = 1 ] && [ "$got" = "$want" ] || { echo "user.db does not hold the sops hash for $NTFY_USER" >&2; return 1; }
  command -v nix >/dev/null || return 1
}

new_value() {
  openssl rand -base64 32 | tr -d '/+=\n' | head -c 24 > "$NEW.pw"
  chmod 600 "$NEW.pw"
  [ "$(wc -c < "$NEW.pw")" = 24 ] || return 1
  nix shell nixpkgs#apacheHttpd -c htpasswd -niB -C 10 "$NTFY_USER" < "$NEW.pw" 2>/dev/null |
    tr -d '\n' > "$NEW.entry" || return 1
  python3 - "$OLD" "$NEW.entry" "$NEW" "$NTFY_USER" <<'PY'
import os, sys
old, entry, out, user = sys.argv[1:]
line = open(entry).read().strip()
u, h = line.split(":", 1)
if u != user or not h.startswith("$2y$10$") or len(h) != 60:
    sys.exit("htpasswd gave no bcrypt hash")
items = []
for x in open(old).read().strip().split(","):
    p = x.split(":")
    items.append(f"{user}:{h}:{p[2]}" if p[0] == user else x)
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, ",".join(items).encode()); os.close(fd)
PY
  shred -u "$NEW.entry"
}

verify() {
  local want n got code
  want=$(_ntfy_entry_hash "$NEW") || return 1
  for _ in $(seq 1 12); do
    code=$(_ntfy_login "$NEW.pw")
    [ "$code" = 200 ] && break
    sleep 5
  done
  [ "$code" = 200 ] || { echo "new password: /v1/account HTTP $code" >&2; return 1; }
  read -r n got <<< "$(_ntfy_db_hash)"
  [ "$n" = 1 ] && [ "$got" = "$want" ] || { echo "user.db does not hold the new hash" >&2; return 1; }
  echo "verified: new password logs in (HTTP 200); user.db holds only the new hash, so the old password is refused" >&2
}

after() {
  {
    printf 'ntfy login rotated (%s, Hermes phone channel).\nUsername: %s\nPassword: %s\n\nThe ntfy Android app needs this new password (Settings > Users) or it stops receiving Hermes messages.\n' \
      "$NTFY_URL" "$NTFY_USER" "$(cat "$NEW.pw")" |
      /home/abl030/cullen-assistant/scripts/brain-send "ntfy phone login (update the app + Bitwarden)" - >/dev/null &&
      echo "New ntfy login sent to brain: update the phone app."
  } || echo "brain-send failed: send the new ntfy login to the owner by hand." >&2
}
