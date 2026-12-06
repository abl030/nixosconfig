# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $wt, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: Shelfarr's admin login (password in doc2's
# shelfarr-bootstrap.json; was the first-run password and still the live
# login on 2026-12-06; no OIDC configured). Shelfarr reads nothing from sops
# (the rendered /run/secrets/shelfarr/admin-password is operator recovery
# only), so verify changes the login after the new value is pushed and
# rendered: `rails runner` in the container (Shelfarr's own User model, the
# same has_secure_password check the login form uses), with the username and
# old/new values on stdin, code base64-encoded on argv. Then a real web login
# through https://shelfarr.ablz.au: new accepted, old refused (that leaves one
# failed-login count, reset by the owner's next successful login).
# The other keys in that file (ABS account/key, NZBGet restricted account)
# are integration credentials with their own recipes, or todo.
# docs/wiki/services/shelfarr.md

SH_FILE=secrets/hosts/doc2/shelfarr-bootstrap.json
SH_AUTH=$src/scripts/secret-rotation/_book_auth.py

# shellcheck disable=SC2034 # read by the driver
TARGETS=("$SH_FILE:password")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(doc2)

_sh_sha() { sha256sum | cut -d' ' -f1; }
_sh_user() {
  local out=${OLD%/*}/sh-user
  (umask 077 && cd "${wt:-$src}" && sops -d --extract '["username"]' "$SH_FILE" > "$out") && printf '%s' "$out"
}
_sh_check() { python3 -I "$SH_AUTH" check shelfarr "$1" "$2"; }

# Ruby on stdin-fed values inside the Shelfarr container; prints one word.
_sh_runner() { # <ruby code>; stdin: values
  local b64
  b64=$(printf '%s' "$1" | base64 -w0)
  ssh -o BatchMode=yes doc2 "sudo podman exec -i shelfarr bash -c 'export SECRET_KEY_BASE=\$(cat /rails/storage/.secret_key_base); . /rails/storage/.encryption_keys; RAILS_LOG_LEVEL=warn exec bin/rails runner \"\$(echo $b64 | base64 -d)\"'" 2>/dev/null | tail -1
}

preflight() {
  local u r
  u=$(_sh_user) || return 1
  r=$(_sh_check "$u" "$OLD")
  [ "$r" = ok ] || { echo "Shelfarr: current login gets '$r'" >&2; return 1; }
  echo "Shelfarr: current web login works" >&2
}

new_value() {
  (umask 077 && openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 > "$NEW")
}

verify() {
  local u r
  [ "$(ssh -o BatchMode=yes doc2 'sudo cat /run/secrets/shelfarr/admin-password' | _sh_sha)" = "$(_sh_sha < "$NEW")" ] ||
    { echo "doc2 /run/secrets/shelfarr/admin-password does not hold the new value" >&2; return 1; }
  u=$(_sh_user) || return 1
  r=$({ cat "$u"; printf '\n'; cat "$OLD"; printf '\n'; cat "$NEW"; } | _sh_runner '
u, o, n = STDIN.read.split("\n")
x = User.active.find_by(username: u.strip.downcase)
if x.nil? then puts "nouser"
elsif !x.authenticate(o) then puts "oldrefused"
else
  x.update!(password: n, password_confirmation: n)
  puts(x.reload.authenticate(n) ? "changed" : "notchanged")
end')
  [ "$r" = changed ] || { echo "Shelfarr: password change: '$r'" >&2; return 1; }
  r=$(_sh_check "$u" "$NEW")
  [ "$r" = ok ] || { echo "Shelfarr: new web login gets '$r'" >&2; return 1; }
  r=$(_sh_check "$u" "$OLD")
  [ "$r" = refused ] || { echo "Shelfarr: old web login gets '$r', not refused" >&2; return 1; }
  echo "verified: doc2 renders the new value; Shelfarr web login new ok, old refused" >&2
}

after() {
  local u
  u=$(_sh_user) && {
    printf 'Shelfarr admin login rotated (https://shelfarr.ablz.au).\nUsername: %s\nPassword: %s\n' "$(cat "$u")" "$(cat "$NEW")" |
      /home/abl030/cullen-assistant/scripts/brain-send "Shelfarr admin login (Bitwarden)" - >/dev/null &&
      echo "New Shelfarr login sent to brain for Bitwarden."
  } || echo "brain-send failed: send the new Shelfarr login to the owner by hand." >&2
}
