#!/usr/bin/env bash
set -Eeuo pipefail

# Rolling flake update — grouped, fail-isolated.
#
# First every group is updated together and verified in one pass (parallel eval
# + one build of checks and every host, scripts/populate_cache.sh). On a green
# night that single commit lands. If it fails, the tree is restored and inputs
# are retried in independent GROUPS, each its own transaction: update -> check +
# build -> commit-or-revert. A red group is reverted and skipped; green groups
# still land. One bundled notification is sent at the end summarising the night.
#
# See design + rationale: GitHub issue #260, and #259 for the deadlock this fixes.
#
# Group order is fixed: MongoDB 8.0 binary patch, core, yt-dlp tip, llm,
# nvchad (independently maintained and prone to breaking flake-output changes),
# hermes (fast-moving, and our overlay patches its source), and rest. Rest is computed as all inputs minus the named groups, so new inputs
# still fall into it automatically.
#
# MongoDB is a package-file transaction rather than a flake input. Its updater
# reads the official Community release page, prefetches and verifies the exact
# Ubuntu 24.04 archive, and changes only the protected 8.0 patch series.

# --- Configuration ---------------------------------------------------------
SCRIPT_DIR="$(CDPATH=; cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_REPO_DIR="${REPO_DIR:-/home/abl030/nixosconfig}"
BRANCH="${BASE_BRANCH:-master}"
REMOTE_URL_OVERRIDE="${RFU_REMOTE_URL:-}"
# Forgejo authentication is owned by one executable boundary. It validates the
# remote URL set before opening the token file and passes auth only to a
# short-lived child. Nix packages the helper separately and injects its path.
FORGEJO_AUTH_HELPER="${RFU_FORGEJO_AUTH:-$SCRIPT_DIR/forgejo-auth.sh}"
PUSH_TOKEN_FILE="${RFU_PUSH_TOKEN_FILE:-}"
GIT_USER_NAME="${GIT_USER_NAME:-nix bot}"
GIT_USER_EMAIL="${GIT_USER_EMAIL:-acme@ablz.au}"
GIT_SIGNING_KEY="${RFU_GIT_SIGNING_KEY:-}"
ALLOWED_SIGNERS_FILE="${RFU_ALLOWED_SIGNERS_FILE:-/etc/fleet-update/allowed_signers}"
FORGEJO_MERGE_PRINCIPAL="${RFU_FORGEJO_MERGE_PRINCIPAL:-forgejo-merge@doc2}"
FORGEJO_MERGE_COMMITTER_NAME="${RFU_FORGEJO_MERGE_COMMITTER_NAME:-Forgejo Merge}"
FORGEJO_MERGE_COMMITTER_EMAIL="${RFU_FORGEJO_MERGE_COMMITTER_EMAIL:-forgejo-merge@ablz.au}"
REQUIRE_SIGNED_BASE="${RFU_REQUIRE_SIGNED_BASE:-0}"
HEARTBEAT_FILE="${RFU_HEARTBEAT_FILE:-fleet/freshness.json}"
SKIP_HEARTBEAT="${RFU_SKIP_HEARTBEAT:-0}"
STATE_DIR="${RFU_STATE_DIR:-}"
BASE_ANCHOR_FILE="${RFU_BASE_ANCHOR_FILE:-${STATE_DIR:+$STATE_DIR/last-verified-base}}"
FAILURE_DIR="${RFU_FAILURE_DIR:-${STATE_DIR:+$STATE_DIR/failures}}"
TAG="nix-rolling"

# Group membership (space-separated input names). Core and LLM are configurable
# from the Nix module. MongoDB, yt-dlp, and NvChad are hardcoded isolation
# boundaries.
GROUP_CORE="${RFU_GROUP_CORE:-nixpkgs home-manager sops-nix}"
GROUP_LLM="${RFU_GROUP_LLM:-claude-code-nix codex-cli-nix claude-plugin-compound-engineering claude-plugin-ha-skills}"
# Deliberately not configurable: MongoDB's package-file update must never be
# folded into the ordinary flake-input groups or silently cross series.
GROUP_MONGODB80="mongodb80"
# Not a flake input: Go deps of nix/pkgs/whatsapp-archive (scripts/update_whatsapp_archive.sh).
GROUP_WHATSAPP="whatsapp-archive"
WHATSAPP_PATHS="nix/pkgs/whatsapp-archive/go.mod nix/pkgs/whatsapp-archive/go.sum nix/pkgs/whatsapp-archive/package.nix"
# Deliberately not configurable: upstream yt-dlp tip must advance even when an
# unrelated rest input fails.
GROUP_YTDLP="yt-dlp-src"
# Deliberately not configurable: nvchad4nix must never leak back into rest.
GROUP_NVCHAD="nvchad4nix"
# Deliberately not configurable: hermes-agent moves fast and nix/overlay.nix
# patches its source, so it breaks often. In rest it froze ~20 unrelated inputs
# for two nights (2026-12-01/02); alone, only it reverts.
GROUP_HERMES="hermes-agent"

# Notification / triage knobs (passed by the module; empty = skip that bit).
GOTIFY_URL="${GOTIFY_URL:-}"
GOTIFY_TOKEN_FILE="${GOTIFY_TOKEN_FILE:-}"
TRIAGE_PROMPT_FILE="${RFU_TRIAGE_PROMPT_FILE:-}"
RFU_HOSTNAME="${RFU_HOSTNAME:-$(cat /proc/sys/kernel/hostname 2>/dev/null || echo unknown)}"
RCA_WEBHOOK_URL="${RFU_RCA_WEBHOOK_URL:-}"
RCA_WEBHOOK_SECRET="${RFU_RCA_WEBHOOK_SECRET:-}"

# Testing knobs: NO_COMMIT=1 (build but never commit/push), ONLY_GROUP=<name>.
ONLY_GROUP="${ONLY_GROUP:-}"

# Package holds: nix/held-packages.json lists top-level packages served from the
# rev-pinned nixpkgs-held input (see nix/overlay.nix). The core group releases a
# hold once the package builds on the candidate nixpkgs, and auto-holds a broken
# leaf package instead of reverting all of nixpkgs for it. nixpkgs-held is never
# part of any group. See docs/wiki/infrastructure/rolling-flake-update.md.
HELD_FILE="nix/held-packages.json"
HELD_INPUT="nixpkgs-held"
HOLD_MAX_AUTO="${RFU_HOLD_MAX_AUTO:-3}"
HOLD_MAX_CLIMB="${RFU_HOLD_MAX_CLIMB:-6}"
HOLD_STALE_DAYS="${RFU_HOLD_STALE_DAYS:-30}"
HOLD_NOTIFY=0

# --- Helpers ---------------------------------------------------------------
log() { echo "[$TAG] $1"; }

signed_base_required() {
    [ "$REQUIRE_SIGNED_BASE" = "1" ] || [ "$REQUIRE_SIGNED_BASE" = "true" ]
}

verify_forgejo_merge_policy() {
    local rev="$1"
    local record signer identity committer_name committer_email actual_tree expected_tree merge_output
    local -a parents

    record="$(git \
        -c "gpg.ssh.allowedSignersFile=$ALLOWED_SIGNERS_FILE" \
        log -1 --format='%G?%n%GS' "$rev")"
    signer="$(printf '%s\n' "$record" | sed -n '2p')"
    [ "$signer" = "$FORGEJO_MERGE_PRINCIPAL" ] || return 0

    read -r -a parents <<<"$(git show -s --format='%P' "$rev")"
    if [ "${#parents[@]}" -ne 2 ]; then
        log "❌ Forgejo merge signer is restricted to two-parent commits: $rev"
        return 1
    fi

    identity="$(git show -s --format='%cn%n%ce' "$rev")"
    committer_name="$(printf '%s\n' "$identity" | sed -n '1p')"
    committer_email="$(printf '%s\n' "$identity" | sed -n '2p')"
    if [ "$committer_name" != "$FORGEJO_MERGE_COMMITTER_NAME" ] || [ "$committer_email" != "$FORGEJO_MERGE_COMMITTER_EMAIL" ]; then
        log "❌ Forgejo merge signer has unexpected committer identity on $rev"
        return 1
    fi

    if ! merge_output="$(git merge-tree --write-tree "${parents[0]}" "${parents[1]}" 2>/dev/null)"; then
        log "❌ Forgejo merge signer produced a conflicted or non-reproducible merge: $rev"
        return 1
    fi
    expected_tree="$(printf '%s\n' "$merge_output" | sed -n '1p')"
    actual_tree="$(git show -s --format='%T' "$rev")"
    if [ "$actual_tree" != "$expected_tree" ]; then
        log "❌ Forgejo merge signer produced a non-deterministic merge tree: $rev"
        return 1
    fi
}

verify_commit() {
    local rev="$1"

    if [ ! -r "$ALLOWED_SIGNERS_FILE" ]; then
        log "❌ signed-base gate requires readable allowed_signers: $ALLOWED_SIGNERS_FILE"
        return 1
    fi

    if ! git -c "gpg.ssh.allowedSignersFile=$ALLOWED_SIGNERS_FILE" verify-commit "$rev" >/dev/null 2>&1; then
        log "❌ commit $rev does not verify against $ALLOWED_SIGNERS_FILE"
        git -c "gpg.ssh.allowedSignersFile=$ALLOWED_SIGNERS_FILE" verify-commit "$rev" || true
        return 1
    fi

    verify_forgejo_merge_policy "$rev"
}

verify_commit_range() {
    local base="$1"
    local target="$2"
    local rev revisions

    if ! revisions="$(git rev-list "$base..$target")"; then
        log "❌ could not enumerate the complete signed range: $base..$target"
        return 1
    fi
    while IFS= read -r rev; do
        [ -n "$rev" ] || continue
        verify_commit "$rev"
    done <<<"$revisions"
}

verify_base_anchor() {
    if ! signed_base_required || [ -z "$BASE_ANCHOR_FILE" ]; then
        return 0
    fi

    if [ ! -s "$BASE_ANCHOR_FILE" ]; then
        log "❌ missing bot base anchor: $BASE_ANCHOR_FILE"
        log "   Seed it with the expected signed master SHA before enabling RFU_REQUIRE_SIGNED_BASE."
        return 1
    fi

    local anchor
    anchor="$(tr -d '[:space:]' <"$BASE_ANCHOR_FILE")"
    if [[ ! "$anchor" =~ ^[0-9a-fA-F]{40}$ ]]; then
        log "❌ bot base anchor is not a commit SHA: $BASE_ANCHOR_FILE"
        return 1
    fi
    if ! git cat-file -e "$anchor^{commit}" 2>/dev/null; then
        log "❌ bot base anchor $anchor is not present in fetched history."
        return 1
    fi
    if ! git merge-base --is-ancestor "$anchor" HEAD; then
        log "❌ fetched base $(git rev-parse HEAD) does not descend from bot anchor $anchor"
        return 1
    fi
    verify_commit_range "$anchor" HEAD
}

write_base_anchor() {
    if ! signed_base_required || [ -z "$BASE_ANCHOR_FILE" ]; then
        return 0
    fi

    local tmp
    mkdir -p "$(dirname "$BASE_ANCHOR_FILE")"
    tmp="$BASE_ANCHOR_FILE.tmp"
    git rev-parse HEAD >"$tmp"
    mv "$tmp" "$BASE_ANCHOR_FILE"
}

configure_git_signing() {
    if [ -z "$GIT_SIGNING_KEY" ]; then
        if signed_base_required; then
            log "❌ RFU_REQUIRE_SIGNED_BASE is set but RFU_GIT_SIGNING_KEY is empty."
            return 1
        fi
        log "⚠️  No RFU_GIT_SIGNING_KEY configured; generated commits use ambient git config."
        return 0
    fi

    if [ ! -r "$GIT_SIGNING_KEY" ]; then
        log "❌ Git signing key missing or unreadable: $GIT_SIGNING_KEY"
        return 1
    fi

    git config gpg.format ssh
    git config user.signingkey "$GIT_SIGNING_KEY"
    git config commit.gpgsign true
    git config tag.gpgsign true
    git config gpg.ssh.allowedSignersFile "$ALLOWED_SIGNERS_FILE"
}

verify_new_commits() {
    if ! signed_base_required; then
        return 0
    fi

    local rev revisions
    if ! revisions="$(git rev-list "origin/$BRANCH..HEAD")"; then
        log "❌ could not enumerate generated commits for verification"
        return 1
    fi
    while IFS= read -r rev; do
        [ -n "$rev" ] || continue
        verify_commit "$rev"
    done <<<"$revisions"
}

# Use the same pure policy as the flake check, but today's UTC date rather
# than yesterday's signed heartbeat. No build-time clock or cached verdict.
check_mongodb80_eol() {
    local today
    today=$(date -u +%F)
    nix eval --impure --expr '
      let flake = builtins.getFlake (toString ./.);
      in import ./nix/lib/mongodb80-eol.nix {
        date = "'"$today"'";
        configurations = flake.nixosConfigurations;
      }' >/dev/null
}

# Insecure-package permits (nix/insecure-exemptions.json) announce their own
# expiry: once the dependent package evaluates without its permit, warn and
# notify every night until the entry is deleted. Deliberately non-blocking
# (populate_cache.sh skips the matching hard check): a dead permit is unused,
# so it is cleanup, never a reason to hold back nixpkgs.
# See docs/wiki/infrastructure/self-expiring-workarounds.md.
check_insecure_exemptions() {
    local stale name needed
    [ -f nix/insecure-exemptions.json ] || return 0
    if ! stale="$(nix eval --impure --json --expr '
      let
        flake = builtins.getFlake (toString ./.);
        inherit (flake.inputs.nixpkgs) lib;
      in (import ./nix/lib/insecure-exemptions.nix {inherit lib;}).stale {
        inherit (flake.inputs) nixpkgs;
        system = "x86_64-linux";
        overlays = import ./nix/overlay.nix {inherit (flake) inputs;};
      }' 2>>"$WORK_DIR/exemptions.log")"; then
        SUMMARY_LINES+=("⚠️ insecure exemptions — staleness check did not evaluate; see $WORK_DIR/exemptions.log")
        HOLD_NOTIFY=1
        return 0
    fi
    for name in $(jq -r '.[]' <<<"$stale"); do
        needed="$(jq -r --arg n "$name" '.[$n].neededBy' nix/insecure-exemptions.json)"
        SUMMARY_LINES+=("⚠️ stale insecure exemption — $name: $needed no longer needs it; delete it from nix/insecure-exemptions.json")
        HOLD_NOTIFY=1
    done
}

# Tailscale post-quantum floor (nix/lib/tailscale-pq-floor.nix): once nixpkgs
# ships the floor version itself the overlay is a no-op. Warn and notify every
# night until it is deleted; never block (populate_cache.sh skips the check).
check_tailscale_floor() {
    local upstream floor
    [ -f nix/lib/tailscale-pq-floor.nix ] || return 0
    if ! upstream="$(nix eval --impure --raw --expr '
      (builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.x86_64-linux.tailscale.version' 2>>"$WORK_DIR/tailscale-floor.log")" \
        || ! floor="$(nix eval --raw --file nix/lib/tailscale-pq-floor.nix version 2>>"$WORK_DIR/tailscale-floor.log")"; then
        SUMMARY_LINES+=("⚠️ tailscale floor — check did not evaluate; see $WORK_DIR/tailscale-floor.log")
        HOLD_NOTIFY=1
        return 0
    fi
    if [ "$(printf '%s\n%s\n' "$floor" "$upstream" | sort -V | head -1)" = "$floor" ]; then
        SUMMARY_LINES+=("⚠️ stale tailscale floor — nixpkgs ships $upstream (floor $floor); delete nix/lib/tailscale-pq-floor.nix, its overlay, check and hooks")
        HOLD_NOTIFY=1
    fi
}

write_heartbeat() {
    local previous_epoch=0
    local now_epoch heartbeat_epoch timestamp tmp status failed_count summary_count

    if [ -f "$HEARTBEAT_FILE" ]; then
        previous_epoch="$(jq -r '.epoch // 0' "$HEARTBEAT_FILE" 2>/dev/null || echo 0)"
        case "$previous_epoch" in
            ''|*[!0-9]*) previous_epoch=0 ;;
        esac
    fi

    now_epoch="$(date -u +%s)"
    heartbeat_epoch="$now_epoch"
    if [ "$heartbeat_epoch" -le "$previous_epoch" ]; then
        heartbeat_epoch=$((previous_epoch + 1))
    fi
    timestamp="$(date -u -d "@$heartbeat_epoch" '+%Y-%m-%dT%H:%M:%SZ')"
    if [ "$ANY_FAIL" -eq 0 ]; then
        status="green"
    else
        status="partial_failure"
    fi
    summary_count=${#SUMMARY_LINES[@]}
    failed_count=$(printf '%s\n' "${SUMMARY_LINES[@]:-}" | grep -c '^❌' || true)

    mkdir -p "$(dirname "$HEARTBEAT_FILE")"
    tmp="$HEARTBEAT_FILE.tmp"
    jq -n \
        --argjson epoch "$heartbeat_epoch" \
        --arg timestamp "$timestamp" \
        --arg actor "$GIT_USER_NAME <$GIT_USER_EMAIL>" \
        --arg host "$RFU_HOSTNAME" \
        --arg status "$status" \
        --argjson failed_groups "$failed_count" \
        --argjson summary_lines "$summary_count" \
        '{epoch: $epoch, timestamp: $timestamp, actor: $actor, host: $host, status: $status, failed_groups: $failed_groups, summary_lines: $summary_lines}' >"$tmp"
    mv "$tmp" "$HEARTBEAT_FILE"
}

persist_group_failure() {
    local name="$1"
    local logf="$2"
    local dir

    if [ -z "$FAILURE_DIR" ]; then
        return 0
    fi

    dir="$FAILURE_DIR/$(date -u +%Y%m%dT%H%M%SZ)-$name"
    mkdir -p "$dir"
    chmod 700 "$dir"
    cp "$logf" "$dir/build.log"
    git rev-parse HEAD >"$dir/head-rev.txt" 2>/dev/null || true
    git status --short >"$dir/git-status.txt" 2>/dev/null || true
    printf '%s\n' "$dir"
}

# shellcheck disable=SC2329  # Invoked indirectly from cleanup_work_dir through the EXIT trap.
redacted_remote_url() {
    printf '%s\n' "$1" | sed -E 's#^(https?://)[^/@]+(:[^/@]*)?@#\1redacted@#'
}

push_with_retries() {
    local attempt rc
    for attempt in 1 2 3; do
        if "$FORGEJO_AUTH_HELPER" git-push \
            --repo "$PWD" \
            --remote origin \
            --expected-fetch-url "$REMOTE_URL" \
            --expected-push-url "$REMOTE_URL" \
            --token-file "$PUSH_TOKEN_FILE" \
            --refspec "$BRANCH"; then
            return 0
        fi
        log "⚠️  push attempt $attempt failed."
        if [ "$attempt" -lt 3 ]; then
            # A rejected push is usually a commit race: an interactive push
            # landed on master during the multi-hour build window (the run
            # clones at 23:00, evening pushes overlap). If the remote moved,
            # rebase onto the new tip and retry immediately; otherwise back
            # off and retry (transient network / Forgejo blip).
            rc=0
            rebase_onto_moved_remote || rc=$?
            case "$rc" in
                0) ;;          # rebased; retry the push immediately
                2) break ;;    # unrecoverable (conflict / untrusted commits)
                *) sleep $((attempt * 10)) ;;
            esac
        fi
    done
    SUMMARY_LINES+=("❌ push — gave up; our commits are preserved in the workdir")
    return 1
}

# Keep the push transport and the caller's authoritative ref check separate:
# the helper preserves git's exit status, while the updater verifies the exact
# branch tip before advancing its durable base anchor.
verify_remote_push() {
    local expected actual
    expected="$(git rev-parse HEAD)"
    actual="$("$FORGEJO_AUTH_HELPER" git-ls-remote \
        --repo "$PWD" --remote origin \
        --expected-fetch-url "$REMOTE_URL" --expected-push-url "$REMOTE_URL" \
        --token-file "$PUSH_TOKEN_FILE" --ref "refs/heads/$BRANCH" | awk 'NR == 1 { print $1 }')" || return 1
    if [ "$actual" != "$expected" ]; then
        log "❌ push — remote $BRANCH did not advance to ${expected:0:12}"
        return 1
    fi
    log "✅ push — verified origin/$BRANCH at ${expected:0:12}"
}

# Condition-safe range verification. verify_commit_range relies on `set -e` to
# abort on a bad commit, which is suspended when called inside a condition —
# this variant explicitly fails if ANY commit in base..target fails to verify.
verify_range_strict() {
    local rev revisions ok=0
    if ! revisions="$(git rev-list "$1..$2")"; then
        log "❌ could not enumerate the complete rebase verification range: $1..$2"
        return 1
    fi
    while IFS= read -r rev; do
        [ -n "$rev" ] || continue
        verify_commit "$rev" || ok=1
    done <<<"$revisions"
    return "$ok"
}

# Handle the commit race: master gained commits while we were building. Fetch,
# verify the new commits against allowed_signers, and rebase our bot commits on
# top — commit.gpgsign re-signs them with the bot key during the rewrite.
# Returns 0 if a rebase happened (caller retries the push at once), 1 if the
# remote never moved (not a race — plain retry), 2 if unrecoverable.
rebase_onto_moved_remote() {
    local new_tip nnew
    git fetch origin "$BRANCH" || return 1
    new_tip="$(git rev-parse "origin/$BRANCH")" || return 1
    if git merge-base --is-ancestor "$new_tip" HEAD; then
        return 1 # remote did not move; rejection was not a commit race
    fi
    nnew="$(git rev-list --count "HEAD..$new_tip" 2>/dev/null || echo '?')"
    log "🔀 Commit race: master gained $nnew commit(s) mid-run; verifying and rebasing onto ${new_tip:0:12}..."
    if signed_base_required && ! verify_range_strict HEAD "$new_tip"; then
        SUMMARY_LINES+=("❌ push — commit race: new master tip ${new_tip:0:12} contains unverified commits; refusing to rebase")
        return 2
    fi
    if ! git rebase "$new_tip"; then
        git rebase --abort 2>/dev/null || true
        SUMMARY_LINES+=("❌ push — commit race: rebase onto ${new_tip:0:12} conflicted; manual merge needed from preserved workdir")
        return 2
    fi
    if signed_base_required && ! verify_range_strict "origin/$BRANCH" HEAD; then
        SUMMARY_LINES+=("❌ push — commit race: rebased commits failed signature re-verification")
        return 2
    fi
    log "🔀 Rebase complete; retrying push."
    SUMMARY_LINES+=("🔀 push — commit race: $nnew commit(s) landed on master mid-run; rebased ours on top")
    return 0
}

# Result accumulators.
declare -a SUMMARY_LINES=()
ANY_FAIL=0
ANY_COMMIT=0
FATAL_TRANSACTION=0
ACTIVE_GROUP=""
ACTIVE_GROUP_LOG=""

# Fallback-only triage of a failed group's build log via headless Claude. The
# normal path ships raw log excerpts plus artifact paths to the Hermes RCA agent
# (it has the repo and opens fix PRs); this one-shot verdict is produced only
# when that webhook is unreachable, so the direct Gotify page still says
# something useful. Uses opus for the same reason nixos-upgrade's fallback
# does — everything else on the fleet defaults to haiku. Falls back to a
# sanitised log tail. Echoes a summary.
triage() {
    local logf="$1"
    local out=""
    if [ -n "$TRIAGE_PROMPT_FILE" ] && [ -r "$TRIAGE_PROMPT_FILE" ] && command -v claude >/dev/null 2>&1; then
        out="$(tail -n 200 "$logf" | timeout 600 claude -p \
            --system-prompt "$(cat "$TRIAGE_PROMPT_FILE")" \
            --model opus \
            --no-session-persistence \
            --tools "" \
            "Triage this NixOS build failure log from stdin." 2>/dev/null || true)"
    fi
    if [ -z "$out" ]; then
        out="(claude triage unavailable) $(tail -n 15 "$logf" | sed 's/[[:cntrl:]]/ /g' | tr '\n' ' ')"
    fi
    echo "$out"
}

# Failed groups and their build logs, in failure order. $WORK_DIR outlives the
# notification step (the EXIT trap removes it), so the raw log can be excerpted
# for Hermes or triaged for the Gotify fallback without re-reading the artifact.
FAILED_GROUP_NAMES=()
FAILED_GROUP_LOGS=()

# Sanitised tail of a build log for a notification body.
log_excerpt() {
    local logf="$1"
    local lines="${2:-40}"
    tail -n "$lines" "$logf" 2>/dev/null | sed 's/[[:cntrl:]]/ /g'
}

# SUMMARY_LINES with the fallback claude verdict appended to every failed group
# whose build log is still on disk. Only the Gotify fallback pays for this.
triaged_summary_lines() {
    local line name i
    for line in "${SUMMARY_LINES[@]}"; do
        case "$line" in
            "❌ "*)
                name="${line#❌ }"
                name="${name%% —*}"
                for i in "${!FAILED_GROUP_NAMES[@]}"; do
                    if [ "${FAILED_GROUP_NAMES[$i]}" = "$name" ]; then
                        line="$line — $(triage "${FAILED_GROUP_LOGS[$i]}")"
                        break
                    fi
                done
                ;;
        esac
        printf '%s\n' "$line"
    done
}

# A failed rollback poisons the whole temporary transaction. Later groups must
# not run, and no prior successful group commits may be pushed from this clone.
restore_group_state() {
    local name="$1"
    local glog="$2"
    local restore_failed=0
    local path

    # Keep every transaction-owned path in this list. Each command is checked
    # explicitly because this function is called from a conditional context
    # where Bash's errexit is suppressed.
    for path in flake.lock nix/overlay.nix nix/pkgs/mongodb80.nix $WHATSAPP_PATHS flake.nix "$HELD_FILE"; do
        if ! git reset -q -- "$path" >>"$glog" 2>&1; then
            restore_failed=1
        fi
        if ! git checkout -- "$path" >>"$glog" 2>&1; then
            restore_failed=1
        fi
    done
    if [ "$restore_failed" -ne 0 ]; then
        log "🛑 [$name] rollback failed; poisoning this update transaction."
        ANY_FAIL=1
        FATAL_TRANSACTION=1
        SUMMARY_LINES+=("❌ $name — rollback failed; no commits will be pushed")
        return 1
    fi
}

# Record a failed input update consistently for ordinary and package-gated
# groups.
record_group_update_failure() {
    local name="$1"
    local glog="$2"
    local reason="${3:-flake update failed}"
    log "❌ [$name] $reason; reverting."
    ANY_FAIL=1
    local artifact; artifact="$(persist_group_failure "$name" "$glog")"
    FAILED_GROUP_NAMES+=("$name")
    FAILED_GROUP_LOGS+=("$glog")
    if [ -n "$artifact" ]; then
        SUMMARY_LINES+=("❌ $name — $reason (artifact: $artifact)")
    else
        SUMMARY_LINES+=("❌ $name — $reason")
    fi
    restore_group_state "$name" "$glog" || true
}

finish_updated_group() {
    local name="$1"
    local inputs="$2"
    local glog="$3"
    local changed_paths="${4:-flake.lock nix/overlay.nix}"
    local base_lock="${5:-}"

    # shellcheck disable=SC2086  # changed_paths is a deliberate path list
    if git diff --quiet -- $changed_paths; then
        log "➖ [$name] no changes."
        SUMMARY_LINES+=("➖ $name — no changes")
        return 0
    fi

    log "🚧 [$name] check + build (all hosts)..."
    # One parallel eval + build of checks and every host; see populate_cache.sh.
    if build_group "$name" "$glog" "$base_lock"; then
        local commit_failed=0
        # shellcheck disable=SC2086  # changed_paths is a deliberate path list
        if ! git add -- $changed_paths; then
            commit_failed=1
        fi
        if [ "$commit_failed" -ne 0 ] || ! git commit -q -m "rolling: $name ($DATE)" >>"$glog" 2>&1; then
            log "❌ [$name] commit failed; reverting group."
            ANY_FAIL=1
            restore_group_state "$name" "$glog" || true
            local artifact; artifact="$(persist_group_failure "$name" "$glog")"
            if [ -n "$artifact" ]; then
                SUMMARY_LINES+=("❌ $name — commit failed (artifact: $artifact)")
            else
                SUMMARY_LINES+=("❌ $name — commit failed")
            fi
            return 1
        fi
        log "✅ [$name] passed."
        ANY_COMMIT=1
        SUMMARY_LINES+=("✅ $name — ${inputs// /, }")
        return 0
    else
        log "❌ [$name] build failed; reverting group."
        ANY_FAIL=1
        local artifact; artifact="$(persist_group_failure "$name" "$glog")"
        FAILED_GROUP_NAMES+=("$name")
        FAILED_GROUP_LOGS+=("$glog")
        restore_group_state "$name" "$glog" || true
        if [ -n "$artifact" ]; then
            SUMMARY_LINES+=("❌ $name — build failed (artifact: $artifact)")
        else
            SUMMARY_LINES+=("❌ $name — build failed")
        fi
        return 1
    fi
}

# True if any named top-level input's locked node differs between two locks.
lock_inputs_changed() {
    local base="$1"; shift
    local inp query
    # shellcheck disable=SC2016  # jq program, not shell
    query='(.nodes[.root].inputs[$i]) as $k | if ($k | type) == "string" then .nodes[$k].locked else $k end'
    for inp in "$@"; do
        if [ "$(jq -c --arg i "$inp" "$query" "$base")" != "$(jq -c --arg i "$inp" "$query" flake.lock)" ]; then
            return 0
        fi
    done
    return 1
}

# --- Package holds -----------------------------------------------------------
# See HELD_FILE above and docs/wiki/infrastructure/rolling-flake-update.md.

# github: flake reference for a root input at its locked revision.
locked_input_ref() {
    local lockfile="$1" inp="$2"
    # shellcheck disable=SC2016  # jq program, not shell
    jq -er --arg i "$inp" '(.nodes[.root].inputs[$i]) as $k
        | (if ($k | type) == "string" then .nodes[$k] else empty end).locked
        | select(.type == "github")
        | "github:\(.owner)/\(.repo)/\(.rev)"' "$lockfile"
}

# Hold names become flake attribute paths; never let one carry other syntax.
valid_hold_name() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_+-]*$ ]]
}

# Package holds (served by the overlay). Input holds carry kind "input".
held_names() {
    if [ -f "$HELD_FILE" ]; then
        jq -r 'to_entries[] | select(.value.kind != "input") | .key' "$HELD_FILE"
    fi
}

# Input holds: flake inputs whose nixpkgs is pinned to the last rev they built
# on, instead of following ours. The pinned rev is the entry's "rev".
held_inputs() {
    if [ -f "$HELD_FILE" ]; then
        jq -r 'to_entries[] | select(.value.kind == "input") | .key' "$HELD_FILE"
    fi
}

# Root inputs whose own nixpkgs follows ours; only these can take an input hold.
nixpkgs_following_inputs() {
    # shellcheck disable=SC2016  # jq program, not shell
    jq -r '.root as $r | .nodes as $n | $n[$r].inputs | to_entries[]
        | select(.value | type == "string")
        | select($n[.value].inputs.nixpkgs == ["nixpkgs"]) | .key' flake.lock
}

# flake.nix line giving an input's nixpkgs: following ours, or (input $1)
# pinned to rev $2. The pinned line carries its own NIXPKGS-OWN-OK marker, or
# nixpkgs-follows-audit fails the very build the hold exists to unblock
# (2026-11-15: hermes-agent's hold failed the audit, so core reverted anyway).
# Marker and pin share one line, so release swaps it back and leaves nothing.
follows_line() {
    printf '      inputs.nixpkgs.follows = "nixpkgs";'
}
pinned_line() {
    printf '      inputs.nixpkgs.url = "github:NixOS/nixpkgs/%s"; # NIXPKGS-OWN-OK: %s — auto input hold by rolling-flake-update; released once it builds on our nixpkgs' "$2" "$1"
}

# Replace line $2 with line $3 inside input $1's top-level block in flake.nix.
# Exactly one line must match, so any other layout is refused, not mangled.
replace_input_line() {
    local inp="$1" from="$2" to="$3" n
    n="$(awk -v i="$inp" -v f="$from" '
        $0 == "    " i " = {" { inb = 1; next }
        inb && $0 == "    };" { inb = 0 }
        inb && $0 == f { n++ }
        END { print n + 0 }' flake.nix)"
    [ "$n" = 1 ] || return 1
    awk -v i="$inp" -v f="$from" -v t="$to" '
        $0 == "    " i " = {" { inb = 1 }
        inb && $0 == "    };" { inb = 0 }
        inb && $0 == f { $0 = t }
        { print }' flake.nix >flake.nix.tmp && mv flake.nix.tmp flake.nix
}

# With no package hold active, pin nixpkgs-held to the last nixpkgs that built.
# With package holds active, keep their pin: moving it could break them.
pin_held_nixpkgs() {
    local base_lock="$1" glog="$2" rev
    if [ -n "$(held_names)" ]; then
        return 0
    fi
    rev="$(locked_input_ref "$base_lock" nixpkgs)" || return 1
    rev="${rev##*/}"
    sed -i -E "s|^(    $HELD_INPUT\\.url = \"github:NixOS/nixpkgs/)[0-9a-f]{40}(\";)\$|\\1$rev\\2|" flake.nix
    if ! grep -q "^    $HELD_INPUT.url = \"github:NixOS/nixpkgs/$rev\";\$" flake.nix; then
        log "🧊 auto-hold: could not re-pin $HELD_INPUT in flake.nix."
        return 1
    fi
    nix flake lock >>"$glog" 2>&1
}

drv_name() {
    local base="${1##*/}"
    base="${base#*-}"
    printf '%s\n' "${base%.drv}"
}

# pname of a .drv, or empty. Searches the whole JSON so it tolerates both the
# old (path-keyed) and newer (versioned) `nix derivation show` layouts, and
# __structuredAttrs derivations (pname lives under .structuredAttrs, not .env).
drv_pname() {
    nix derivation show "$1" 2>/dev/null \
        | jq -r '[.. | objects | (.env?.pname?, .structuredAttrs?.pname?) | strings] | first // empty' \
        || true
}

# Kernels and anything compiled against one (out-of-tree modules, the modules
# tree, initrd) are never auto-held: pinning them to an older nixpkgs splits
# the boot set, and a kernel failure needs a human decision. Operator decision,
# 2026-12-08. Matches by name, or by a dependency on a kernel's dev output.
drv_is_kernel() {
    local dname
    dname="$(drv_name "$1")"
    [[ "$dname" =~ ^(initrd-)?linux-[0-9] ]] && return 0
    nix derivation show "$1" 2>/dev/null | jq -e '
        [.. | objects | ((.inputDrvs? // {}), (.inputs?.drvs? // {}))
         | objects | to_entries[]
         | select((.key | test("-linux-[0-9][^/]*\\.drv$"))
                  and ((.value.outputs? // .value) | tostring | test("\\bdev\\b")))]
        | length > 0' >/dev/null 2>&1
}

# Fixed-output derivations are fetches. Most fetch failures are network blips
# or hash drift and must never become a hold; fod_failure_is_deterministic
# separates out the ones that are real nixpkgs regressions.
drv_is_fixed_output() {
    local n
    n="$(nix derivation show "$1" 2>/dev/null \
        | jq '[.. | objects | (.outputHash?, .hash?) | strings] | length' 2>/dev/null || echo 0)"
    [ "${n:-0}" -gt 0 ]
}

# Retry a failed fetch once and classify it. Returns 0 only when it fails again
# with no hash mismatch and no network error: the fetcher's own builder broke
# the same way twice, which is a nixpkgs regression a hold can route around
# (2026-11-06: neovide 0.17.1 shipped the Skia source hash, so the cargo
# vendor-staging builder found no Cargo.lock). Sets FOD_VERDICT for the log.
fod_failure_is_deterministic() {
    local drv="$1" rlog
    rlog="$WORK_DIR/fod-retry-$(drv_name "$drv").log"
    if nix-store --realise "$drv" >"$rlog" 2>&1; then
        FOD_VERDICT="passed on retry"
        return 1
    fi
    if grep -q 'hash mismatch in fixed-output derivation' "$rlog"; then
        FOD_VERDICT="hit a hash mismatch"
        return 1
    fi
    # Specific phrases only: a vendoring log lists crates like rustls and
    # openssl-sys, so bare "ssl"/"tls" would refuse every Rust package.
    if grep -qiE 'could not resolve|name resolution|connection (timed out|refused|reset)|failed to connect|timed out|network is unreachable|curl: \([0-9]+\)|unable to download|cannot download|http error|ssl error|tls handshake|certificate verify failed|ConnectionError|max retries exceeded' "$rlog"; then
        FOD_VERDICT="hit a network error"
        return 1
    fi
    FOD_VERDICT="fails the same way on retry with no network or hash error"
    return 0
}

# Failed derivations in a build log. A root failure is "Cannot build '<drv>'."
# followed by "Reason: builder failed"; a dependent says "N dependency failed".
build_failures() {
    local glog="$1" kind="$2"
    awk -v kind="$kind" '
        /^error: Cannot build \047\/nix\/store\/[^\047]+\.drv\047\.$/ {
            drv = $0
            sub(/^error: Cannot build \047/, "", drv)
            sub(/\047\.$/, "", drv)
            next
        }
        drv != "" {
            if (kind == "root" && $0 ~ /^ +Reason: builder failed/) print drv
            if (kind == "dependent" && $0 ~ /^ +Reason: [0-9]+ dependenc(y|ies) failed/) print drv
            drv = ""
        }' "$glog" | sort -u
}

# Drop every hold whose package now builds from the candidate nixpkgs. This
# runs inside the transaction that moved nixpkgs, so a release only lands if the
# whole fleet then builds with the real package back in place.
release_holds() {
    local glog="$1" ref name
    [ -f "$HELD_FILE" ] || return 0
    ref="$(locked_input_ref flake.lock nixpkgs)" || return 0
    for name in $(held_names); do
        valid_hold_name "$name" || continue
        log "🧊 hold $name: test-building on $ref..."
        if NIXPKGS_ALLOW_UNFREE=1 nix build --no-link --impure "$ref#$name" >>"$WORK_DIR/holds.log" 2>&1; then
            jq --arg n "$name" 'del(.[$n])' "$HELD_FILE" >"$HELD_FILE.tmp" && mv "$HELD_FILE.tmp" "$HELD_FILE"
            log "🔓 hold $name: builds again; releasing."
            printf '[%s] released hold %s (builds on %s)\n' "$TAG" "$name" "$ref" >>"$glog"
        else
            log "🧊 hold $name: still fails on $ref; keeping."
        fi
    done
    # Input holds: release when the input's default package builds on the
    # candidate nixpkgs, by making its nixpkgs follow ours again.
    local iref pin released=0
    for name in $(held_inputs); do
        valid_hold_name "$name" || continue
        iref="$(locked_input_ref flake.lock "$name")" || continue
        pin="$(jq -r --arg n "$name" '.[$n].rev // ""' "$HELD_FILE")"
        [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || continue
        log "🧊 input hold $name: test-building on $ref..."
        if NIXPKGS_ALLOW_UNFREE=1 nix build --no-link --impure --override-input nixpkgs "$ref" "$iref" >>"$WORK_DIR/holds.log" 2>&1 \
            && replace_input_line "$name" "$(pinned_line "$name" "$pin")" "$(follows_line)"; then
            jq --arg n "$name" 'del(.[$n])' "$HELD_FILE" >"$HELD_FILE.tmp" && mv "$HELD_FILE.tmp" "$HELD_FILE"
            released=1
            log "🔓 input hold $name: builds again; releasing."
            printf '[%s] released input hold %s (builds on %s)\n' "$TAG" "$name" "$ref" >>"$glog"
        else
            log "🧊 input hold $name: still fails on $ref; keeping."
        fi
    done
    if [ "$released" = 1 ]; then
        nix flake lock >>"$glog" 2>&1
    fi
}

# Print the evaluation error that breaks input $1's default package on candidate
# nixpkgs $2, and succeed, only when all three hold: it fails to evaluate there,
# that same error text is in build log $4, and it evaluates on base rev $3. The
# log match keeps an input without a default package (home-manager, sops-nix)
# or with an unrelated failure from being held. $5 collects probe output.
input_eval_error() {
    local inp="$1" ref="$2" base_rev="$3" glog="$4" probe="$5" iref out msg
    iref="$(locked_input_ref flake.lock "$inp")" || return 1
    if out="$(NIXPKGS_ALLOW_UNFREE=1 nix eval --override-input nixpkgs "$ref" --impure --raw "$iref#default.drvPath" 2>&1)"; then
        return 1
    fi
    printf '[%s] %s on %s:\n%s\n' "$TAG" "$inp" "$ref" "$out" >>"$probe"
    msg="$(printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g' \
        | sed -nE 's/^ *error: +(.+)$/\1/p' | sed -n '$p')"
    [ "${#msg}" -ge 12 ] || return 1
    # grep without -q: an early exit on a match far up a large log breaks sed's
    # pipe, and pipefail would read that as no match (2026-12-11: codex-cli-nix
    # was found and then dropped with "sed: couldn't write ... Broken pipe").
    sed 's/\x1b\[[0-9;]*m//g' "$glog" | grep -F -- "$msg" >/dev/null || return 1
    NIXPKGS_ALLOW_UNFREE=1 nix eval --override-input nixpkgs "github:NixOS/nixpkgs/$base_rev" --impure --raw \
        "$iref#default.drvPath" >>"$probe" 2>&1 || return 1
    printf '%s\n' "${msg:0:160}"
}

# After a failed core build, hold any flake input whose own package failed
# (a failed drv named <input> or <input>-<version>) and whose nixpkgs follows
# ours: pin its nixpkgs to the rev it last built on, so it stays exactly as it
# was while the fleet moves on. The overlay cannot swap an input's packages,
# so package holds never cover these, and the shared nixpkgs-held pin may be
# older than the input supports (2026-11-14: hermes-agent's patchelf patch
# fails on 0.15.2, which both the new nixpkgs and the 09-28 held pin ship).
# A held input no longer follows ours, so it is never picked twice.
# Returns 0 only when at least one input was held, so the caller rebuilds.
auto_hold_inputs() {
    local glog="$1" base_lock="$2" ref base_rev inp drv dname
    local failed=() picks=() reasons=()
    ref="$(locked_input_ref flake.lock nixpkgs)" || return 1
    base_rev="$(locked_input_ref "$base_lock" nixpkgs)" || return 1
    base_rev="${base_rev##*/}"
    [[ "$base_rev" =~ ^[0-9a-f]{40}$ ]] || return 1
    mapfile -t failed < <(build_failures "$glog" root; build_failures "$glog" dependent)
    for inp in $(nixpkgs_following_inputs); do
        valid_hold_name "$inp" || continue
        for drv in "${failed[@]}"; do
            dname="$(drv_name "$drv")"
            if [[ "$dname" == "$inp" || "$dname" == "$inp"-[0-9]* ]]; then
                picks+=("$inp")
                reasons+=("auto: input $inp ($dname) failed to build on nixpkgs ${ref##*/}")
                break
            fi
        done
    done
    # No failed drv names an input: the failure may be at evaluation, where no
    # drv exists (2026-12-09/10: codex-cli-nix still asked for the removed libz,
    # so core reverted two nights running with "0 root build failure(s)").
    if [ "${#picks[@]}" -eq 0 ]; then
        local probe err
        probe="$WORK_DIR/input-eval-probe.log"
        for inp in $(nixpkgs_following_inputs); do
            valid_hold_name "$inp" || continue
            err="$(input_eval_error "$inp" "$ref" "$base_rev" "$glog" "$probe")" || continue
            picks+=("$inp")
            reasons+=("auto: input $inp failed to evaluate on nixpkgs ${ref##*/}: $err")
            log "🧊 input hold: $inp fails to evaluate on ${ref##*/} (\"$err\") and evaluates on $base_rev."
        done
    fi
    [ "${#picks[@]}" -gt 0 ] || return 1
    if [ "${#picks[@]}" -gt "$HOLD_MAX_AUTO" ]; then
        log "🧊 input hold refused: ${#picks[@]} inputs failed; only 1-$HOLD_MAX_AUTO can be held."
        return 1
    fi

    [ -f "$HELD_FILE" ] || printf '{}\n' >"$HELD_FILE"
    local i
    for i in "${!picks[@]}"; do
        if ! replace_input_line "${picks[$i]}" "$(follows_line)" "$(pinned_line "${picks[$i]}" "$base_rev")"; then
            log "🧊 input hold refused: could not pin ${picks[$i]}'s nixpkgs in flake.nix."
            return 1
        fi
        jq --arg n "${picks[$i]}" --arg since "$DATE" --arg reason "${reasons[$i]}" --arg rev "$base_rev" \
            '. + {($n): {kind: "input", rev: $rev, since: $since, added_by: "rolling-flake-update", reason: $reason, tracking: ""}}' \
            "$HELD_FILE" >"$HELD_FILE.tmp" && mv "$HELD_FILE.tmp" "$HELD_FILE"
        log "🧊 input hold: pinning ${picks[$i]}'s nixpkgs at $base_rev."
    done
    nix flake lock >>"$glog" 2>&1
}

# Whether derivation $2 is in the build closure of derivation $1.
drv_depends_on() {
    # No -q: see input_eval_error; a closure lists thousands of paths.
    nix-store --query --requisites "$1" 2>/dev/null | grep -Fx -- "$2" >/dev/null
}

# Whether a failed drv is nixpkgs' unmodified top-level <pname>, the only kind
# of attribute the overlay can swap.
drv_is_top_level() {
    local ref="$1" dname="$2" pname="$3"
    [ "$(nix eval --raw "$ref#$pname.name" 2>/dev/null || true)" = "$dname" ]
}

# After a failed core build, hold the broken packages when every root failure
# is a top-level nixpkgs leaf. Without a hold the whole group reverts and the
# package stays old anyway, along with the rest of nixpkgs. A root that is not
# top-level (a python3Packages library, say) climbs instead: the top-level
# packages that failed because of it are held, and bring their own copy of the
# library from nixpkgs-held. Returns 0 only when at least one hold was added,
# so the caller retries the build once.
auto_hold_failures() {
    local glog="$1" base_lock="$2"
    local ref held_ref drv dname pname dep dep_pname other top
    local roots=() dependents=() picks=() reasons=() climb=() pkg_deps=() above=() tops=()
    ref="$(locked_input_ref flake.lock nixpkgs)" || return 1
    mapfile -t roots < <(build_failures "$glog" root)
    mapfile -t dependents < <(build_failures "$glog" dependent)

    if [ "${#roots[@]}" -eq 0 ] || [ "${#roots[@]}" -gt "$HOLD_MAX_AUTO" ]; then
        log "🧊 auto-hold: ${#roots[@]} root build failure(s); only 1-$HOLD_MAX_AUTO can be held."
        return 1
    fi
    for drv in "${roots[@]}"; do
        dname="$(drv_name "$drv")"
        if drv_is_kernel "$drv"; then
            log "🧊 auto-hold refused: $dname is a kernel or kernel module; kernels are never auto-held."
            return 1
        fi
        if drv_is_fixed_output "$drv"; then
            if ! fod_failure_is_deterministic "$drv"; then
                log "🧊 auto-hold refused: $dname is a fetch (fixed-output) failure that $FOD_VERDICT."
                return 1
            fi
            # A fetch is never itself a top-level package: climb to the one
            # above it, exactly as for a broken library.
            log "🧊 auto-hold: $dname is a fetch (fixed-output) that $FOD_VERDICT; climbing."
            climb+=("$drv")
            continue
        fi
        pname="$(drv_pname "$drv")"
        if [ -z "$pname" ] || ! valid_hold_name "$pname"; then
            log "🧊 auto-hold refused: $dname has no usable pname."
            return 1
        fi
        if ! drv_is_top_level "$ref" "$dname" "$pname"; then
            climb+=("$drv")
            continue
        fi
        if held_names | grep -Fxq -- "$pname"; then
            log "🧊 auto-hold refused: $pname is already held and still breaks the build."
            return 1
        fi
        picks+=("$pname")
        reasons+=("auto: $dname failed to build on nixpkgs ${ref##*/}")
    done

    for dep in "${dependents[@]}"; do
        [ -n "$(drv_pname "$dep")" ] && pkg_deps+=("$dep")
    done

    # Climb: hold the topmost failed packages above each non-top-level root.
    # A library many packages use fails a wide fan of them; refuse that rather
    # than hold half the fleet on old nixpkgs.
    if [ "${#climb[@]}" -gt 0 ]; then
        for dep in "${pkg_deps[@]}"; do
            for drv in "${climb[@]}"; do
                if drv_depends_on "$dep" "$drv"; then
                    above+=("$dep")
                    break
                fi
            done
        done
        if [ "${#above[@]}" -gt "$HOLD_MAX_CLIMB" ]; then
            log "🧊 auto-hold refused: ${#above[@]} packages failed above $(drv_name "${climb[0]}"); only $HOLD_MAX_CLIMB can be climbed."
            return 1
        fi
        for dep in "${above[@]}"; do
            top=1
            for other in "${above[@]}"; do
                if [ "$other" != "$dep" ] && drv_depends_on "$other" "$dep"; then
                    top=0
                    break
                fi
            done
            [ "$top" = 1 ] && tops+=("$dep")
        done
        for drv in "${climb[@]}"; do
            dname="$(drv_name "$drv")"
            other=""
            for top in "${tops[@]}"; do
                drv_depends_on "$top" "$drv" && other="$top" && break
            done
            if [ -z "$other" ]; then
                log "🧊 auto-hold refused: $dname is not nixpkgs' top-level $(drv_pname "$drv"), and no top-level package above it failed."
                return 1
            fi
        done
        for top in "${tops[@]}"; do
            dname="$(drv_name "$top")"
            pname="$(drv_pname "$top")"
            if drv_is_kernel "$top"; then
                log "🧊 auto-hold refused: $dname is a kernel or kernel module; kernels are never auto-held."
                return 1
            fi
            if ! valid_hold_name "$pname" || ! drv_is_top_level "$ref" "$dname" "$pname"; then
                log "🧊 auto-hold refused: $dname failed above a library but is not nixpkgs' top-level $pname."
                return 1
            fi
            if held_names | grep -Fxq -- "$pname"; then
                log "🧊 auto-hold refused: $pname is already held and still breaks the build."
                return 1
            fi
            if ! printf '%s\n' "${picks[@]:-}" | grep -Fxq -- "$pname"; then
                picks+=("$pname")
                reasons+=("auto: $dname failed on nixpkgs ${ref##*/} because a dependency did not build")
            fi
        done
        if [ "${#picks[@]}" -gt "$HOLD_MAX_AUTO" ]; then
            log "🧊 auto-hold refused: ${#picks[@]} holds needed; only 1-$HOLD_MAX_AUTO allowed."
            return 1
        fi
    fi

    # Leaf guard: the overlay swaps a held package for its dependents too. If
    # any other package (anything with a pname) failed because of these roots,
    # a root is a library, and holding it would rebuild a mixed-nixpkgs world.
    # Packages under a climbed hold are covered: they come from nixpkgs-held.
    for dep in "${pkg_deps[@]}"; do
        dep_pname="$(drv_pname "$dep")"
        printf '%s\n' "${picks[@]}" | grep -Fxq -- "$dep_pname" && continue
        other=""
        for top in "${tops[@]}"; do
            drv_depends_on "$top" "$dep" && other="$top" && break
        done
        [ -n "$other" ] && continue
        log "🧊 auto-hold refused: package $(drv_name "$dep") depends on ${picks[*]}."
        return 1
    done

    pin_held_nixpkgs "$base_lock" "$glog" || return 1
    held_ref="$(locked_input_ref flake.lock "$HELD_INPUT")" || return 1

    [ -f "$HELD_FILE" ] || printf '{}\n' >"$HELD_FILE"
    local i
    for i in "${!picks[@]}"; do
        if ! nix eval --raw "$held_ref#${picks[$i]}.name" >/dev/null 2>&1; then
            log "🧊 auto-hold refused: ${picks[$i]} does not exist in $held_ref."
            return 1
        fi
        jq --arg n "${picks[$i]}" --arg since "$DATE" --arg reason "${reasons[$i]}" \
            '. + {($n): {since: $since, added_by: "rolling-flake-update", reason: $reason, tracking: ""}}' \
            "$HELD_FILE" >"$HELD_FILE.tmp" && mv "$HELD_FILE.tmp" "$HELD_FILE"
        log "🧊 auto-hold: holding ${picks[$i]} at $held_ref."
    done
    return 0
}

# Build a group's candidate tree. Core retries after auto-holding the flake
# inputs, then the leaf packages, that broke on the new nixpkgs.
build_group() {
    local name="$1" glog="$2" base_lock="${3:-}"
    if ./scripts/populate_cache.sh >>"$glog" 2>&1; then
        return 0
    fi
    if [ "$name" != core ] || [ -z "$base_lock" ]; then
        return 1
    fi
    # Input holds first: their failures (a broken patch on a nixpkgs tool, say)
    # would otherwise make the package-hold guards refuse. Package holds then
    # look only at what still fails with the inputs held.
    local hold_log="$glog"
    if auto_hold_inputs "$glog" "$base_lock"; then
        log "🔁 [$name] rebuilding with input hold(s)..."
        hold_log="$WORK_DIR/${name}.input-hold.build.log"
        if ./scripts/populate_cache.sh >"$hold_log" 2>&1; then
            cat "$hold_log" >>"$glog"
            return 0
        fi
        cat "$hold_log" >>"$glog"
    fi
    auto_hold_failures "$hold_log" "$base_lock" || return 1
    log "🔁 [$name] rebuilding with new package hold(s)..."
    ./scripts/populate_cache.sh >>"$glog" 2>&1
}

# Report holds: added/released against the fetched base, then every active hold
# with its age. A change notifies; a hold past HOLD_STALE_DAYS re-notifies weekly.
hold_summary() {
    local start="$WORK_DIR/held.start.json" now='{}' name since age tracking reason today
    [ -f "$HELD_FILE" ] && now="$(cat "$HELD_FILE")"
    [ -f "$start" ] || printf '{}\n' >"$start"
    today="$(date -d "$DATE" +%s)"
    for name in $(jq -r --argjson now "$now" 'keys - ($now | keys) | .[]' "$start"); do
        SUMMARY_LINES+=("🔓 hold released — $name builds on current nixpkgs")
        HOLD_NOTIFY=1
    done
    for name in $(jq -r --slurpfile s "$start" 'keys - ($s[0] | keys) | .[]' <<<"$now"); do
        reason="$(jq -r --arg n "$name" '.[$n].reason // ""' <<<"$now")"
        SUMMARY_LINES+=("🧊 hold added — $name${reason:+ ($reason)}")
        HOLD_NOTIFY=1
    done
    for name in $(jq -r 'keys[]' <<<"$now"); do
        since="$(jq -r --arg n "$name" '.[$n].since // ""' <<<"$now")"
        tracking="$(jq -r --arg n "$name" '.[$n].tracking // ""' <<<"$now")"
        age=$(( (today - $(date -d "${since:-today}" +%s 2>/dev/null || echo "$today")) / 86400 ))
        if [ "$age" -ge "$HOLD_STALE_DAYS" ]; then
            SUMMARY_LINES+=("⚠️ held $name ${age}d — past ${HOLD_STALE_DAYS}d; check ${tracking:-upstream} or drop it")
            if [ $(( (age - HOLD_STALE_DAYS) % 7 )) -eq 0 ]; then
                HOLD_NOTIFY=1
            fi
        else
            SUMMARY_LINES+=("🧊 held $name ${age}d${tracking:+ ($tracking)}")
        fi
    done
}

# Optimistic pass: update every group together and verify once. On a green
# night that is one evaluation + build instead of one per group. Any failure
# restores the tree and returns 1 so the caller falls back to the isolated
# per-group transactions, which still decide what lands.
# See docs/wiki/infrastructure/rolling-flake-update.md.
try_all_groups() {
    local glog="$WORK_DIR/all.build.log"
    local paths="flake.lock nix/overlay.nix nix/pkgs/mongodb80.nix $WHATSAPP_PATHS flake.nix $HELD_FILE"
    local base_lock="$WORK_DIR/all.base.flake.lock"
    local inputs="$GROUP_CORE $GROUP_YTDLP $GROUP_LLM $GROUP_NVCHAD $GROUP_HERMES $GROUP_REST"
    local group group_inputs changed=()

    [ "$FATAL_TRANSACTION" -eq 0 ] || return 1
    cp flake.lock "$base_lock"

    log "🔄 [all] updating every group together..."
    ACTIVE_GROUP="all"
    ACTIVE_GROUP_LOG="$glog"
    # shellcheck disable=SC2086  # $inputs is a space-separated list of input names
    if ! ./scripts/update_mongodb80.sh >"$glog" 2>&1 \
        || ! ./scripts/update_whatsapp_archive.sh >>"$glog" 2>&1 \
        || ! nix flake update $inputs >>"$glog" 2>&1; then
        log "↩️  [all] combined update failed; falling back to one group at a time."
        restore_group_state all "$glog" || true
        ACTIVE_GROUP=""
        ACTIVE_GROUP_LOG=""
        return 1
    fi

    # shellcheck disable=SC2086  # deliberate path list
    if git diff --quiet -- $paths; then
        log "➖ [all] no changes."
        for group in mongodb80 whatsapp-archive core yt-dlp llm nvchad hermes rest; do
            SUMMARY_LINES+=("➖ $group — no changes")
        done
        ACTIVE_GROUP=""
        ACTIVE_GROUP_LOG=""
        return 0
    fi

    if lock_inputs_changed "$base_lock" nixpkgs; then
        release_holds "$glog" || true
    fi

    log "🚧 [all] check + build (all hosts, one pass)..."
    if ! ./scripts/populate_cache.sh >>"$glog" 2>&1; then
        log "↩️  [all] combined build failed; retrying one group at a time."
        restore_group_state all "$glog" || true
        ACTIVE_GROUP=""
        ACTIVE_GROUP_LOG=""
        return 1
    fi

    local summary=()
    for group in mongodb80 whatsapp-archive core yt-dlp llm nvchad hermes rest; do
        case "$group" in
            mongodb80 | whatsapp-archive) group_inputs="" ;;
            core) group_inputs="$GROUP_CORE" ;;
            yt-dlp) group_inputs="$GROUP_YTDLP" ;;
            llm) group_inputs="$GROUP_LLM" ;;
            nvchad) group_inputs="$GROUP_NVCHAD" ;;
            hermes) group_inputs="$GROUP_HERMES" ;;
            rest) group_inputs="$GROUP_REST" ;;
        esac
        # shellcheck disable=SC2086  # $group_inputs is a space-separated input list
        # shellcheck disable=SC2086  # WHATSAPP_PATHS is a deliberate path list
        if { [ "$group" = mongodb80 ] && ! git diff --quiet -- nix/pkgs/mongodb80.nix; } \
            || { [ "$group" = whatsapp-archive ] && ! git diff --quiet -- $WHATSAPP_PATHS; } \
            || { [ -n "${group_inputs// /}" ] && lock_inputs_changed "$base_lock" $group_inputs; }; then
            changed+=("$group")
            if [ "$group" = mongodb80 ] || [ "$group" = whatsapp-archive ]; then
                summary+=("✅ $group — $group")
            else
                summary+=("✅ $group — $(printf '%s' "$group_inputs" | tr -s ' ' | sed 's/^ //; s/ $//; s/ /, /g')")
            fi
        else
            summary+=("➖ $group — no changes")
        fi
    done

    # shellcheck disable=SC2086  # deliberate path list
    if ! git add -- $paths >>"$glog" 2>&1 \
        || ! git commit -q -m "rolling: ${changed[*]:-lock refresh} ($DATE)" >>"$glog" 2>&1; then
        log "↩️  [all] commit failed; retrying one group at a time."
        restore_group_state all "$glog" || true
        ACTIVE_GROUP=""
        ACTIVE_GROUP_LOG=""
        return 1
    fi

    SUMMARY_LINES+=("${summary[@]}")
    ANY_COMMIT=1
    log "✅ [all] passed: ${changed[*]:-lock refresh}."
    ACTIVE_GROUP=""
    ACTIVE_GROUP_LOG=""
    return 0
}

# Run one ordinary group as an isolated transaction. Never aborts the script
# (call with || true).
try_group() {
    local name="$1"; shift
    local inputs="$*"

    [ "$FATAL_TRANSACTION" -eq 0 ] || return 1

    if [ -n "$ONLY_GROUP" ] && [ "$ONLY_GROUP" != "$name" ]; then
        return 0
    fi
    if [ -z "${inputs// /}" ]; then
        log "⏭️  [$name] no inputs; skipping."
        return 0
    fi

    log "🔄 [$name] updating: $inputs"
    local glog="$WORK_DIR/${name}.build.log"
    ACTIVE_GROUP="$name"
    ACTIVE_GROUP_LOG="$glog"

    if [ "$name" = "$GROUP_MONGODB80" ]; then
        if ! ./scripts/update_mongodb80.sh >"$glog" 2>&1; then
            record_group_update_failure "$name" "$glog" "official MongoDB 8.0 patch update failed"
            ACTIVE_GROUP=""
            ACTIVE_GROUP_LOG=""
            return 1
        fi
        local rc=0
        finish_updated_group "$name" "$inputs" "$glog" "nix/pkgs/mongodb80.nix" || rc=$?
        ACTIVE_GROUP=""
        ACTIVE_GROUP_LOG=""
        return "$rc"
    fi

    if [ "$name" = "$GROUP_WHATSAPP" ]; then
        if ! ./scripts/update_whatsapp_archive.sh >"$glog" 2>&1; then
            record_group_update_failure "$name" "$glog" "whatsapp-archive Go dependency bump failed"
            ACTIVE_GROUP=""
            ACTIVE_GROUP_LOG=""
            return 1
        fi
        local rc=0
        finish_updated_group "$name" "$inputs" "$glog" "$WHATSAPP_PATHS" || rc=$?
        ACTIVE_GROUP=""
        ACTIVE_GROUP_LOG=""
        return "$rc"
    fi

    # Core owns package holds: keep its pre-update lock so a new hold can pin
    # nixpkgs-held to the last nixpkgs that built.
    local base_lock=""
    if [ "$name" = core ]; then
        base_lock="$WORK_DIR/core.base.flake.lock"
        cp flake.lock "$base_lock"
    fi

    # shellcheck disable=SC2086  # $inputs is a space-separated list of input names, splitting is intended
    if ! nix flake update $inputs >"$glog" 2>&1; then
        record_group_update_failure "$name" "$glog"
        ACTIVE_GROUP=""
        ACTIVE_GROUP_LOG=""
        return 1
    fi

    local rc=0
    if [ -n "$base_lock" ] && lock_inputs_changed "$base_lock" nixpkgs; then
        release_holds "$glog" || true
    fi
    finish_updated_group "$name" "$inputs" "$glog" \
        "flake.lock nix/overlay.nix${base_lock:+ flake.nix $HELD_FILE}" "$base_lock" || rc=$?
    ACTIVE_GROUP=""
    ACTIVE_GROUP_LOG=""
    return "$rc"
}

# Send ONE bundled Gotify with the whole night's per-group results. This is the
# fallback when Hermes RCA is unreachable, so each failed group's line gets the
# local claude verdict appended here — the phone page has to stand on its own.
send_summary_notification() {
    [ -z "$GOTIFY_URL" ] && return 0
    [ -z "$GOTIFY_TOKEN_FILE" ] && return 0
    [ ! -r "$GOTIFY_TOKEN_FILE" ] && return 0
    local token; token="$(awk -F= '/^GOTIFY_TOKEN=/{print $2}' "$GOTIFY_TOKEN_FILE")"
    [ -z "$token" ] && return 0

    local nfail ntotal body title priority=8
    ntotal=${#SUMMARY_LINES[@]}
    nfail=$(printf '%s\n' "${SUMMARY_LINES[@]}" | grep -c '^❌' || true)
    body="$(triaged_summary_lines)"
    title="rolling flake update: ${nfail}/${ntotal} groups failed on ${RFU_HOSTNAME}"
    if [ "$nfail" -eq 0 ]; then
        title="rolling flake update: package holds or exemptions need attention on ${RFU_HOSTNAME}"
        priority=5
    fi

    curl -fsS --connect-timeout 5 --max-time 20 -X POST "${GOTIFY_URL}/message?token=$token" \
        -F "title=$title" \
        -F "message=$body" \
        -F "priority=$priority" >/dev/null || true
}

# Prefer the unattended RCA agent for rolling-update failures. The agent sends
# the user one phone-readable Gotify with classification + local action; direct
# Gotify here is only the safety fallback if Hermes/webhook delivery is down.
send_rca_notification() {
    [ -z "$RCA_WEBHOOK_URL" ] && return 1
    local nfail ntotal body payload
    ntotal=${#SUMMARY_LINES[@]}
    nfail=$(printf '%s\n' "${SUMMARY_LINES[@]}" | grep -c '^❌' || true)
    body="$(printf '%s\n' "${SUMMARY_LINES[@]}")"
    # Raw evidence for the agent. It has the repo and the artifact directories,
    # but the excerpt lets it start from the actual error rather than from a
    # pre-chewed one-shot verdict it would then have to argue against.
    local excerpts="" i
    if [ "${#FAILED_GROUP_NAMES[@]}" -eq 0 ]; then
        # Fatal abort outside any group: no build log exists, and the error
        # text went to the unit journal, so point the agent there.
        excerpts="
### fatal — no group build log
The updater aborted outside a group. The error text is in the unit journal:
Loki {unit=\"rolling-flake-update.service\", host=\"${RFU_HOSTNAME}\"} around $(date -u +%FT%TZ); the workdir is preserved at ${WORK_DIR:-unknown}.
"
    fi
    for i in "${!FAILED_GROUP_NAMES[@]}"; do
        excerpts="${excerpts}
### ${FAILED_GROUP_NAMES[$i]} — last 40 build-log lines
$(log_excerpt "${FAILED_GROUP_LOGS[$i]}" 40)
"
    done
    payload="$(jq -n \
        --arg title "rolling flake update: ${nfail}/${ntotal} groups failed on ${RFU_HOSTNAME}" \
        --arg message "## Rolling flake update failed\nhost: ${RFU_HOSTNAME}\nfailed_groups: ${nfail}/${ntotal}\n\n${body}\n${excerpts}\nInvestigate read-only, starting from the excerpts and the artifact directories (build.log, head-rev.txt). Check our own overlays, checks and service PATHs before blaming nixpkgs. Tell the user once: failing package/input, classification, and whether there is anything to do locally." \
        '{title: $title, message: $message, priority: 8}')"

    curl -fsS --connect-timeout 5 --max-time 20 -X POST "$RCA_WEBHOOK_URL" \
        -H "Content-Type: application/json" \
        -H "X-Gitlab-Token: $RCA_WEBHOOK_SECRET" \
        -d "$payload" >/dev/null
}

# shellcheck disable=SC2329  # Invoked by the EXIT trap.
cleanup_work_dir() {
    if [ -z "${WORK_DIR:-}" ] || [ ! -d "$WORK_DIR" ]; then
        return 0
    fi

    if [ "${PRESERVE_WORK_DIR:-0}" = "1" ]; then
        if [ -d "$WORK_DIR/repo/.git" ] && [ -n "${REMOTE_URL:-}" ]; then
            git -C "$WORK_DIR/repo" remote set-url origin "$(redacted_remote_url "$REMOTE_URL")" 2>/dev/null || true
        fi
        log "🧰 Preserving failed workdir for recovery: $WORK_DIR"
        return 0
    fi

    rm -rf "$WORK_DIR"
}

# shellcheck disable=SC2329  # Invoked by the ERR trap.
fatal_error() {
    # shellcheck disable=SC2155  # Must capture the failing status before any other command.
    local code=$?
    local line="${BASH_LINENO[0]:-unknown}"

    trap - ERR
    PRESERVE_WORK_DIR=1
    ANY_FAIL=1
    SUMMARY_LINES+=("❌ fatal — updater aborted near line $line (exit $code); workdir preserved at ${WORK_DIR:-unknown}")
    log "❌ Fatal updater failure near line $line (exit $code)."
    send_rca_notification || send_summary_notification || true
    exit "$code"
}

# systemd enforces TimeoutStartSec with SIGTERM. Signals do not trigger Bash's
# ERR trap, so without this handler the EXIT trap deletes the evidence and the
# bundled RCA/Gotify notification is skipped entirely.
# shellcheck disable=SC2329  # Invoked by the signal traps.
terminated() {
    local signal="$1"
    local code=143
    local artifact=""

    [ "$signal" = "INT" ] && code=130
    trap - ERR TERM INT
    set +e
    PRESERVE_WORK_DIR=1
    ANY_FAIL=1

    if [ -n "$ACTIVE_GROUP" ] && [ -f "$ACTIVE_GROUP_LOG" ]; then
        artifact="$(persist_group_failure "$ACTIVE_GROUP" "$ACTIVE_GROUP_LOG")"
        FAILED_GROUP_NAMES+=("$ACTIVE_GROUP")
        FAILED_GROUP_LOGS+=("$ACTIVE_GROUP_LOG")
        if [ -n "$artifact" ]; then
            SUMMARY_LINES+=("❌ $ACTIVE_GROUP — updater terminated by $signal (systemd timeout or explicit stop; artifact: $artifact)")
        else
            SUMMARY_LINES+=("❌ $ACTIVE_GROUP — updater terminated by $signal (systemd timeout or explicit stop)")
        fi
    else
        SUMMARY_LINES+=("❌ fatal — updater terminated by $signal (systemd timeout or explicit stop); workdir preserved at ${WORK_DIR:-unknown}")
    fi

    log "❌ Updater terminated by $signal; preserving evidence and notifying."
    send_rca_notification || send_summary_notification
    exit "$code"
}

# --- Setup -----------------------------------------------------------------
PRESERVE_WORK_DIR=0
WORK_DIR=$(mktemp -d)
log "📂 Working in temp dir: $WORK_DIR"
trap cleanup_work_dir EXIT
trap fatal_error ERR
trap 'terminated TERM' TERM
trap 'terminated INT' INT

if [ ! -x "$FORGEJO_AUTH_HELPER" ]; then
    log "❌ Forgejo authentication helper is missing or not executable: $FORGEJO_AUTH_HELPER"
    false
fi

if [ ! -d "$LOCAL_REPO_DIR/.git" ]; then
    log "❌ Could not find local repo at $LOCAL_REPO_DIR to determine remote."
    false
fi

if [ -n "$REMOTE_URL_OVERRIDE" ]; then
    REMOTE_URL="$REMOTE_URL_OVERRIDE"
else
    REMOTE_URL=$(git -C "$LOCAL_REPO_DIR" remote get-url origin)
fi
if ! "$FORGEJO_AUTH_HELPER" validate-git-url --url "$REMOTE_URL"; then
    log "❌ Refusing a non-Forgejo or credential-bearing clone URL."
    false
fi
log "⬇️  Cloning from: $(redacted_remote_url "$REMOTE_URL")"
git clone --single-branch --branch "$BRANCH" "$REMOTE_URL" "$WORK_DIR/repo"
cd "$WORK_DIR/repo"
# Holds at the fetched base; hold_summary diffs the night's result against it.
if [ -f "$HELD_FILE" ]; then
    cp "$HELD_FILE" "$WORK_DIR/held.start.json"
else
    printf '{}\n' >"$WORK_DIR/held.start.json"
fi

git config user.name "$GIT_USER_NAME"
git config user.email "$GIT_USER_EMAIL"
# No background auto-maintenance in the throwaway clone: a detached post-commit
# `git maintenance run --auto` creates and removes .git/objects/maintenance.lock
# while `builtins.getFlake (toString ./.)` walks the tree, failing the run with
# "path .../maintenance.lock does not exist" (2026-11-22).
git config maintenance.auto false
git config gc.auto 0
configure_git_signing

# The helper reads PUSH_TOKEN_FILE only after validating the cloned remote's
# complete fetch and push URL sets. No token is retained in this updater shell.

if signed_base_required; then
    log "🔏 Verifying fetched base commit before updating..."
    verify_commit HEAD
    verify_base_anchor
fi

DATE=$(date +%F)

# Fatal (not a fail-isolated group): even a no-change run must check the live
# date before updates. A stale source heartbeat cannot keep this green.
check_mongodb80_eol

# Compute the "rest" group = all top-level inputs minus the named groups.
log "🧮 Computing input groups..."
ALL_INPUTS=$(nix flake metadata --json | jq -r '.locks as $l | ($l.nodes[$l.root].inputs // {}) | keys[]')
# nixpkgs-held is listed so rest never touches it; it belongs to no group.
NAMED=" $GROUP_MONGODB80 $GROUP_CORE $GROUP_YTDLP $GROUP_LLM $GROUP_NVCHAD $GROUP_HERMES $HELD_INPUT "
GROUP_REST=""
for inp in $ALL_INPUTS; do
    case "$NAMED" in
        *" $inp "*) ;;                       # already in an isolated group
        *) GROUP_REST="$GROUP_REST $inp" ;;
    esac
done
log "   mongodb80: $GROUP_MONGODB80"
log "   core: $GROUP_CORE"
log "   yt-dlp: $GROUP_YTDLP"
log "   llm : $GROUP_LLM"
log "   nvchad: $GROUP_NVCHAD"
log "   hermes: $GROUP_HERMES"
log "   rest:$GROUP_REST"

# --- All groups at once; per-group transactions only if that fails ---------
COMBINED_LANDED=0
if [ -z "$ONLY_GROUP" ] && try_all_groups; then
    COMBINED_LANDED=1
fi

if [ "$COMBINED_LANDED" -eq 0 ]; then
    # MongoDB is first so its package candidate is independently verified before
    # the core lock moves; a core failure cannot discard a good binary patch.
    try_group mongodb80 $GROUP_MONGODB80 || true
    try_group whatsapp-archive $GROUP_WHATSAPP || true
    # shellcheck disable=SC2086  # group vars are space-separated input lists; splitting into args is intended
    try_group core $GROUP_CORE || true
    # shellcheck disable=SC2086
    try_group yt-dlp $GROUP_YTDLP || true
    # shellcheck disable=SC2086
    try_group llm $GROUP_LLM || true
    # shellcheck disable=SC2086
    try_group nvchad $GROUP_NVCHAD || true
    # shellcheck disable=SC2086
    try_group hermes $GROUP_HERMES || true
    # shellcheck disable=SC2086
    try_group rest $GROUP_REST || true
fi

# --- Finalise: hash baselines, single push, single notification ------------
if [ "$FATAL_TRANSACTION" -eq 1 ]; then
    send_rca_notification || send_summary_notification
    log "===== summary ====="
    for line in "${SUMMARY_LINES[@]:-}"; do
        [ -n "$line" ] && log "$line"
    done
    log "🔴 Aborted: rollback failed; no commits were pushed or deployed."
    exit 1
fi

# Recheck after potentially long builds, before issuing freshness or pushing.
check_mongodb80_eol

if [ "$SKIP_HEARTBEAT" != "1" ]; then
    log "💓 Writing signed freshness heartbeat..."
    write_heartbeat
    git add "$HEARTBEAT_FILE"
    if ! git diff --cached --quiet -- "$HEARTBEAT_FILE"; then
        git commit -q -m "rolling: freshness heartbeat ($DATE)"
        ANY_COMMIT=1
        SUMMARY_LINES+=("✅ heartbeat — $HEARTBEAT_FILE")
    else
        log "➖ heartbeat unchanged."
    fi
fi

if [ "$ANY_COMMIT" -eq 1 ]; then
    verify_new_commits

    if [ -n "${NO_COMMIT:-}" ]; then
        log "⏭️  NO_COMMIT set; not pushing ($(git rev-list --count origin/"$BRANCH"..HEAD) commit(s) held locally)."
    else
        log "🚀 Pushing $(git rev-list --count origin/"$BRANCH"..HEAD) commit(s) to origin/$BRANCH..."
        push_with_retries
        verify_remote_push
        write_base_anchor
    fi
else
    log "✅ No group produced a committable change."
    write_base_anchor
fi

# Push-deploy: activate the freshly-built closures on RAM-constrained hosts that
# can't rebuild locally. Runs after the Forgejo push so the activated rev is
# already on the remote, and on no-op nights too (so a host that missed a night
# still catches up to the current build). Failures fold into the notification.
# See forgejo#10 and modules/nixos/autoupdate/push-deploy.nix.
if [ -n "${RFU_PUSH_DEPLOY_HOST_MAP:-}" ] && [ -x ./scripts/push_deploy.sh ]; then
    log "📦 Running push-deploy for configured hosts..."
    if ! ./scripts/push_deploy.sh; then
        ANY_FAIL=1
        SUMMARY_LINES+=("❌ push-deploy — one or more hosts failed (see log above)")
    else
        SUMMARY_LINES+=("✅ push-deploy — all hosts activated")
    fi
fi

hold_summary || true
check_insecure_exemptions || true
check_tailscale_floor || true

# Bundled notification only if something failed, or a package hold changed or
# went stale, or an insecure exemption went stale (informational: no RCA,
# everything landed).
if [ "$ANY_FAIL" -eq 1 ]; then
    send_rca_notification || send_summary_notification
elif [ "$HOLD_NOTIFY" -eq 1 ]; then
    send_summary_notification
fi

log "===== summary ====="
for line in "${SUMMARY_LINES[@]:-}"; do
    [ -n "$line" ] && log "$line"
done

if [ "$ANY_FAIL" -eq 1 ]; then
    log "🟡 Completed with $(printf '%s\n' "${SUMMARY_LINES[@]}" | grep -c '^❌' || true) failed group(s)."
else
    log "🎉 All groups succeeded or were no-ops."
    # rolling-flake-update-alert (OnFailure=) counts consecutive failed runs.
    if [ -n "$STATE_DIR" ] && [ -d "$STATE_DIR" ]; then
        echo 0 >"$STATE_DIR/failure-streak" || true
    fi
fi

# Exit non-zero iff a group failed, so systemd/Loki still flag the night.
exit "$ANY_FAIL"
