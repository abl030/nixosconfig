# shellcheck shell=bash
# shellcheck disable=SC2154 # $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: secrets/nix-netrc, the netrc with the
# fleet's read-only GitHub fine-grained PAT (machine github.com and
# api.github.com, same token). It is NOT a binary-cache credential (the
# caches are unauthenticated, signature-checked). Nix uses it for the private
# flake inputs vinsight-mcp and cellar-manager, and refresh-access-tokens
# derives /run/secrets/nix-access-tokens from it for every github: fetch.
# docs/wiki/infrastructure/github-pat-and-private-inputs.md
#
# GitHub has no API to mint or delete a fine-grained PAT, so the owner makes
# the new one (Contents: read-only on abl030/vinsight-mcp + abl030/cellar-manager,
# no expiry) and hands it over in a 0600 file:
#   ROTATE_NEW_VALUE_FILE=/run/user/1000/new-pat scripts/rotate-secret nix-netrc-pat
# Old and new PATs are both valid until the owner deletes the old one, so the
# rollout has no outage window. The danger is the other order: a host that
# still renders the old PAT when it is revoked gets an empty access-tokens
# file, cannot fetch the private inputs, so its own update can never deliver
# the new netrc (recovery is by hand). Hence: every consumer must render the
# new PAT before revoke, including roaming epimetheus/framework/wsl; preflight
# refuses to run if one is unreachable unless ROTATE_ALLOW_OFFLINE=1, and then
# after() names the hosts still to update before the old PAT may go.

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/nix-netrc:data")
# Consumers: hosts with privateFlakeAuth (base.nix), i.e. every .sops.yaml
# recipient except kopia (privateFlakeAuth = false; it holds an unused copy).
NN_HOSTS=(proxmox-vm doc2 igpu caddy wsl epimetheus framework)
# shellcheck disable=SC2034
DEPLOY_HOSTS=()
# shellcheck disable=SC2034
PUSH_HOSTS=(servarr)
NN_SKIPPED=()

# PAT from a netrc (the api.github.com entry).
_nn_pat() { awk '/machine api.github.com/{f=1} f&&/password/{print $2; exit}' "$1" | tr -d '\n'; }

# HTTP code for GET /repos/<repo> with the PAT in <file>.
_nn_repo() { # <pat file> <owner/repo>
  printf 'header = "Authorization: Bearer %s"\n' "$(cat "$1")" |
    curl -s -o /dev/null -w '%{http_code}' --max-time 20 --config - "https://api.github.com/repos/$2"
}

_nn_check_pat() { # <pat file> <label>
  local r c
  for r in abl030/vinsight-mcp abl030/cellar-manager; do
    c=$(_nn_repo "$1" "$r")
    [ "$c" = 200 ] || { echo "$2 PAT: $r HTTP $c" >&2; return 1; }
  done
}

# sha256 of the token in a host's world-readable access-tokens file.
_nn_host_hash() { # <host>
  # shellcheck disable=SC2016 # runs on the host
  local cmd='sed -n "s/.*github.com=\([^ ]*\).*/\1/p" /run/secrets/nix-access-tokens | head -1 | tr -d "\n" | sha256sum | cut -d" " -f1'
  if [ "$1" = "$(hostname)" ]; then bash -c "$cmd"; else timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=8 "$1" "$cmd"; fi
}

preflight() {
  local h
  DEPLOY_HOSTS=() NN_SKIPPED=()
  _nn_pat "$OLD" > "$OLD.pat"
  _nn_check_pat "$OLD.pat" current || return 1
  for h in "${NN_HOSTS[@]}" "${PUSH_HOSTS[@]}"; do
    if [ "$h" = "$(hostname)" ] || timeout 15 ssh -o BatchMode=yes -o ConnectTimeout=8 "$h" true 2>/dev/null; then
      [[ " ${PUSH_HOSTS[*]} " == *" $h "* ]] || DEPLOY_HOSTS+=("$h")
    else
      NN_SKIPPED+=("$h")
    fi
  done
  if [ ${#NN_SKIPPED[@]} -gt 0 ]; then
    echo "unreachable: ${NN_SKIPPED[*]}" >&2
    [ "${ROTATE_ALLOW_OFFLINE:-0}" = 1 ] || { echo "set ROTATE_ALLOW_OFFLINE=1 to roll out without them (they must be updated before the old PAT is deleted)" >&2; return 1; }
  fi
  echo "deploy (reachable): ${DEPLOY_HOSTS[*]}; push: ${PUSH_HOSTS[*]}" >&2
  if [ -z "${ROTATE_NEW_VALUE_FILE:-}" ]; then
    echo "ROTATE_NEW_VALUE_FILE unset: the owner must mint the new PAT first (dry run only)" >&2
    [ "${dry:-}" = --dry-run ] || return 1
  fi
}

new_value() {
  local f=${ROTATE_NEW_VALUE_FILE:?}
  [ "$(stat -c %a "$f")" = 600 ] || { echo "$f must be mode 0600" >&2; return 1; }
  tr -d ' \n' < "$f" > "$NEW.pat"
  grep -qx 'github_pat_[A-Za-z0-9_]\{40,\}' "$NEW.pat" || { echo "new value is not a fine-grained PAT" >&2; return 1; }
  _nn_check_pat "$NEW.pat" new || return 1
  # Same netrc, every password replaced with the new PAT.
  python3 - "$OLD" "$NEW.pat" "$NEW" <<'PY'
import os, re, sys
old, pat, out = open(sys.argv[1]).read(), open(sys.argv[2]).read().strip(), sys.argv[3]
new, n = re.subn(r"(\bpassword\s+)\S+", lambda m: m.group(1) + pat, old)
if n != 2:
    sys.exit(f"expected 2 password entries, found {n}")
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, new.encode()); os.close(fd)
PY
}

verify() {
  local want h got bad=0
  want=$(sha256sum < "$NEW.pat" | cut -d' ' -f1)
  for h in "${DEPLOY_HOSTS[@]}" "${PUSH_HOSTS[@]}"; do
    got=$(_nn_host_hash "$h" 2>/dev/null || true)
    if [ "$got" = "$want" ]; then echo "verified: $h access-tokens carry the new PAT" >&2; else echo "$h does not render the new PAT" >&2; bad=1; fi
  done
  [ "$bad" = 0 ] || return 1
  # A real private fetch on doc1 through the new token.
  nix flake metadata --refresh github:abl030/vinsight-mcp >/dev/null 2>&1 || { echo "doc1: private flake fetch fails" >&2; return 1; }
  echo "verified: doc1 fetches github:abl030/vinsight-mcp with the new PAT" >&2
}

after() {
  if [ ${#NN_SKIPPED[@]} -gt 0 ]; then
    echo "NOT DONE: ${NN_SKIPPED[*]} still render the OLD PAT. Deploy them (fleet-deploy <host> or a local switch) and check"
    echo "  /run/secrets/nix-access-tokens before deleting the old PAT, or their updates break for good."
  else
    echo "Every consumer renders the new PAT. The owner can now delete the OLD fine-grained PAT on GitHub"
    echo "(Settings > Developer settings > Fine-grained tokens)."
  fi
}
