#!/usr/bin/env bash
# hermes-self-edit-sync: keep Hermes' own nixosconfig checkout on origin/master
# and turn its runtime self-edits into a reviewable Forgejo PR.
#
# Hermes loads its skills (skills.external_dirs) and config (~/.hermes/config.yaml)
# from LIVE, a clone it owns, never from the operator checkout at
# ~/nixosconfig. Its end-of-turn skill review edits those files in place. This
# script, run hourly by hermes-self-edit-sync.timer on doc1:
#   1. creates LIVE and the config symlink if missing;
#   2. moves LIVE onto origin/master, carrying any uncommitted edits under hermes/;
#   3. if edits remain, commits them (signed) on a fresh branch
#      hermes/self-edits-<hash>, runs aiPortabilityCheck, pushes and opens a PR,
#      and closes the PR it supersedes. The same edits never open a second PR.
# Once that PR lands, step 2 finds nothing left to carry.
#
# Usage: hermes-self-edit-sync [--dry-run]
#   --dry-run  report what would happen; change nothing.
# Env: HERMES_LIVE_CHECKOUT (default ~/.hermes/nixosconfig-live),
#      FORGEJO_TOKEN_FILE (default /run/secrets/forgejo/hermes-token),
#      FORGEJO_AUTH (default LIVE/scripts/forgejo-auth.sh).
# See docs/wiki/services/hermes-agent.md ("Self-edits").
set -euo pipefail

LIVE="${HERMES_LIVE_CHECKOUT:-$HOME/.hermes/nixosconfig-live}"
REMOTE_URL="https://git.ablz.au/abl030/nixosconfig.git"
API="https://git.ablz.au/api/v1/repos/abl030/nixosconfig"
TOKEN_FILE="${FORGEJO_TOKEN_FILE:-/run/secrets/forgejo/hermes-token}"
PREFIX="hermes/self-edits-"
SCOPE="hermes"
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

log() { echo "[hermes-self-edit-sync] $*"; }
run() { if [ "$DRY" = 1 ]; then log "dry-run: $*"; else "$@"; fi; }

work="$(mktemp -d)"
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
    [ -d "$work/pr" ] && git -C "$LIVE" worktree remove --force "$work/pr" >/dev/null 2>&1
    rm -rf "$work"
}
trap cleanup EXIT

forgejo() { "${FORGEJO_AUTH:-$LIVE/scripts/forgejo-auth.sh}" rest --token-file "$TOKEN_FILE" "$@"; }

# Patch of everything uncommitted under hermes/ in LIVE, untracked files
# included, built in a scratch index so LIVE's own index is never touched.
capture_edits() {
    local idx="$work/index.$1"
    GIT_INDEX_FILE="$idx" git -C "$LIVE" read-tree HEAD
    GIT_INDEX_FILE="$idx" git -C "$LIVE" add -A -- "$SCOPE"
    GIT_INDEX_FILE="$idx" git -C "$LIVE" diff --cached --binary HEAD -- "$SCOPE" >"$work/$1.patch"
}

# 1. Layout.
if [ ! -d "$LIVE/.git" ]; then
    log "cloning $LIVE"
    run git clone -q "$REMOTE_URL" "$LIVE"
    [ "$DRY" = 1 ] && exit 0
    git -C "$LIVE" checkout -q --detach origin/master
fi
link="$HOME/.hermes/config.yaml"
want="$LIVE/$SCOPE/config/default/config.yaml"
if [ "$(readlink "$link" || true)" != "$want" ]; then
    log "pointing $link at $want"
    run ln -sfn "$want" "$link"
fi

git -C "$LIVE" fetch -q origin
master="$(git -C "$LIVE" rev-parse origin/master)"

# Anything dirty outside hermes/ is not a self-edit: someone used LIVE by hand.
outside="$(git -C "$LIVE" status --porcelain -- . ":!$SCOPE")"
if [ -n "$outside" ]; then
    log "LIVE has changes outside $SCOPE/; refusing to touch it:"
    echo "$outside" >&2
    exit 1
fi

# 2. Carry the edits onto origin/master in a scratch worktree.
capture_edits before
git -C "$LIVE" worktree add -q --detach "$work/pr" "$master"
if [ -s "$work/before.patch" ] \
    && ! git -C "$work/pr" apply --3way --index "$work/before.patch" 2>"$work/apply.err"; then
    log "Hermes' edits conflict with origin/master; leaving LIVE on $(git -C "$LIVE" rev-parse --short HEAD):"
    cat "$work/apply.err" >&2
    exit 1
fi
# LIVE may predate a new ignore rule, so its scratch index can stage an artifact
# that origin/master now ignores. Drop ignored additions according to the target
# tree before carrying the patch back; ignored runtime files remain in LIVE.
while IFS= read -r -d '' path; do
    git -C "$work/pr" restore --source=HEAD --staged --worktree -- "$path"
done < <(
    git -C "$work/pr" diff --cached --name-only --diff-filter=A -z \
        | git -C "$work/pr" check-ignore --no-index -z --stdin || true
)
git -C "$work/pr" diff --cached --binary HEAD >"$work/carried.patch"

if [ "$(git -C "$LIVE" rev-parse HEAD)" != "$master" ]; then
    # Hermes may write while we move. Re-capture and give up this run if it did.
    capture_edits again
    if ! cmp -s "$work/before.patch" "$work/again.patch"; then
        log "Hermes edited during the sync; retrying next run."
        exit 0
    fi
    log "moving LIVE $(git -C "$LIVE" rev-parse --short HEAD) -> ${master:0:8}"
    if [ "$DRY" = 0 ]; then
        git -C "$LIVE" reset -q --hard "$master"
        git -C "$LIVE" clean -fdq -- "$SCOPE"
        [ -s "$work/carried.patch" ] && git -C "$LIVE" apply "$work/carried.patch"
    fi
fi

open_prs() {
    forgejo --method GET --url "$API/pulls?state=open&limit=50" \
        | jq -r --arg p "$PREFIX" '.[] | select(.head.ref | startswith($p)) | "\(.number) \(.head.ref)"'
}

close_pr() { # number branch reason
    run forgejo --method POST --url "$API/issues/$1/comments" \
        --body "$(jq -nc --arg b "$3" '{body: $b}')" >/dev/null
    run forgejo --method PATCH --url "$API/issues/$1" --body '{"state":"closed"}' >/dev/null
    run forgejo --method DELETE --url "$API/branches/${2//\//%2F}" >/dev/null || true
    log "closed PR #$1 ($2)"
}

# 3. Nothing left to carry: close any self-edit PR that is still open.
if [ ! -s "$work/carried.patch" ]; then
    while read -r num ref; do
        [ -n "$num" ] && close_pr "$num" "$ref" "origin/master already holds these edits, or Hermes reverted them."
    done < <(open_prs)
    log "no pending self-edits; LIVE is on ${master:0:8}"
    exit 0
fi

key="$(sha256sum "$work/carried.patch" | cut -c1-12)"
branch="$PREFIX$key"
if git -C "$LIVE" ls-remote --exit-code origin "refs/heads/$branch" >/dev/null 2>&1; then
    log "PR branch $branch already carries these edits"
    exit 0
fi

files="$(git -C "$work/pr" diff --cached --name-status HEAD)"
log "new self-edits:"
echo "$files"
if [ "$DRY" = 1 ]; then
    log "dry-run: would commit, check, push $branch and open a PR"
    exit 0
fi

git -C "$work/pr" commit -q -m "chore(hermes): self-edits $(date +%F)" \
    -m "Hermes' runtime skill/config edits, carried by hermes-self-edit-sync." \
    -m "$files"
[ "$(git -C "$work/pr" log -1 --format=%G?)" = G ] || { log "commit is not signed with a trusted key"; exit 1; }

if nix build --no-link "git+file://$work/pr#checks.x86_64-linux.aiPortabilityCheck" >"$work/check.log" 2>&1; then
    check="aiPortabilityCheck: passed."
else
    check="aiPortabilityCheck: FAILED. Do not merge until fixed. Last lines:"$'\n\n```\n'"$(tail -20 "$work/check.log")"$'\n```'
fi

git -C "$work/pr" push -q origin "HEAD:refs/heads/$branch"
fence='```'
body="$(printf 'Hermes edited its own skills or config at runtime. Review the diff: no secret values, no weakened safety rail (alert-rca checkout gates especially).\n\n%s\n\nFiles:\n\n%s\n%s\n%s\n\nOpened by hermes-self-edit-sync on doc1. A newer self-edit PR closes this one.' "$check" "$fence" "$files" "$fence")"
pr="$(forgejo --method POST --url "$API/pulls" --body "$(jq -nc \
    --arg h "$branch" --arg t "chore(hermes): self-edits $(date +%F)" --arg b "$body" \
    '{head: $h, base: "master", title: $t, body: $b}')" | jq -r .number)"
log "opened PR #$pr ($branch)"

while read -r num ref; do
    [ -n "$num" ] && [ "$num" != "$pr" ] && close_pr "$num" "$ref" "Superseded by #$pr, which carries all pending Hermes self-edits."
done < <(open_prs)
exit 0
