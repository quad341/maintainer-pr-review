#!/usr/bin/env bash
#
# test-fix-pending-blocks-automerge.sh — regression guard for gm-kxx5i2:
# a fix-merge/cherry-pick run must not let the ACTUAL merge step fire while
# fix_pending is true, even on a CLEAN, auto-merge-enabled PR.
#
# THE BUG: gm-dfvz4j (see test-fix-pending-ready-to-merge.sh) gated the
# review body's "ready to merge" text and the READY_TO_MERGE_LABEL add on
# fix_pending, but every one of those tests invokes publish-review.sh with
# --no-merge (clear-hold's own invocation shape), which routes into the
# NO_MERGE=="true" branch and never reaches the actual `gh pr merge`/`gh pr
# merge --auto` calls at all. On a REAL run without --no-merge, a CLEAN,
# MERGEABLE PR with auto_merge_enabled falls straight into the merge-attempt
# branch, which had no fix_pending check whatsoever: immediate merge
# succeeds (or native auto-merge arms) regardless of whether the fix
# executor ever pushed anything.
#
# gastownhall/gascity#6306: the review posted "Nothing for you to do", the
# PR merged 8 seconds later while the fix executor was still cloning, and
# the promised fix never landed. publish-result.json recorded fix_pending:
# true at the exact moment it also recorded merged: true -- the data was
# there, nothing gated on it.
#
# Each case copies the run-dir fixture (auto_merge_enabled:true in
# repo-policy.json, MERGEABLE by fake-gh default -- a CLEAN PR, per the
# bug's own note that an UNSTABLE fixture cannot reproduce this), optionally
# writes fix-executor.json, runs publish-review.sh WITHOUT --no-merge (the
# ordinary, non-clear-hold invocation shape), and asserts whether `gh pr
# merge` was ever invoked.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

make_run_dir() {
    local tmp
    tmp="$(mpr_test_tmpdir rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    printf '%s' "$tmp"
}

with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

# write_fix_executor <run_dir> <status> [commit] — mirrors
# test-fix-pending-ready-to-merge.sh's helper; pass status "" to simulate
# "no executor pass ran at all" (fix_pending's default true state).
write_fix_executor() {
    local run_dir="$1" status="$2" commit="${3:-}"
    if [[ -z "$status" ]]; then
        rm -f "$run_dir/fix-executor.json"
        return
    fi
    jq -n --arg status "$status" --arg commit "$commit" \
        '{status: $status, commit: $commit}' > "$run_dir/fix-executor.json"
}

# Runs publish-review.sh WITHOUT --no-merge -- the real invocation shape for
# an ordinary (non-clear-hold) pass, and the only shape that reaches the
# merge-attempt branch this test targets. FAKE_GH_MERGEABLE is set
# explicitly to MERGEABLE (also fake-gh's own default) to document that this
# is deliberately the CLEAN-PR case the bug report says an UNSTABLE fixture
# cannot reproduce.
run_publish() {
    local run_dir="$1" bin_dir="$2" log="$3" category="${4:-fix-merge}"
    : > "$log"
    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$log" \
    FAKE_GH_PR_STATE="OPEN" \
    FAKE_GH_MERGEABLE="MERGEABLE" \
    FAKE_GH_USER="fake-maintainer" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category "$category" >/dev/null 2>&1
}

# ---- case 1: fix-merge, no executor commit, CLEAN PR -> merge must NOT fire ----

test_fix_pending_blocks_clean_pr_merge() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"
    write_fix_executor "$run_dir" ""
    local log="$run_dir/_gh.log"
    run_publish "$run_dir" "$bin_dir" "$log" fix-merge

    local status merged
    status="$(jq -r '.status' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    merged="$(jq -r '.merged' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if grep -qE -- '^gh pr merge' "$log"; then
        record_fail "fix-pending-blocks-clean-pr-merge" "gh pr merge was invoked on a fix_pending PR — this is gm-kxx5i2 — see $log"; return
    fi
    if [[ "$merged" != "false" ]]; then
        record_fail "fix-pending-blocks-clean-pr-merge" "expected merged=false, got '$merged'"; return
    fi
    if [[ "$status" != "held_fix_pending" ]]; then
        record_fail "fix-pending-blocks-clean-pr-merge" "expected status=held_fix_pending, got '$status'"; return
    fi

    record_pass "fix-pending-blocks-clean-pr-merge"
}

# ---- case 2: cherry-pick shares the same gate ----

test_fix_pending_blocks_clean_pr_merge_cherry_pick() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"
    write_fix_executor "$run_dir" ""
    local log="$run_dir/_gh.log"
    run_publish "$run_dir" "$bin_dir" "$log" cherry-pick

    local status merged
    status="$(jq -r '.status' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    merged="$(jq -r '.merged' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if grep -qE -- '^gh pr merge' "$log"; then
        record_fail "fix-pending-blocks-clean-pr-merge-cherry-pick" "gh pr merge was invoked on a fix_pending PR — see $log"; return
    fi
    if [[ "$merged" != "false" ]]; then
        record_fail "fix-pending-blocks-clean-pr-merge-cherry-pick" "expected merged=false, got '$merged'"; return
    fi
    if [[ "$status" != "held_fix_pending" ]]; then
        record_fail "fix-pending-blocks-clean-pr-merge-cherry-pick" "expected status=held_fix_pending, got '$status'"; return
    fi

    record_pass "fix-pending-blocks-clean-pr-merge-cherry-pick"
}

# ---- case 3: fix-merge, executor applied a real commit -> merge proceeds (regression guard) ----

test_fix_applied_merge_proceeds() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"
    write_fix_executor "$run_dir" "applied" "deadbeef1234"
    local log="$run_dir/_gh.log"
    run_publish "$run_dir" "$bin_dir" "$log" fix-merge

    local status merged
    status="$(jq -r '.status' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    merged="$(jq -r '.merged' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if [[ "$status" == "held_fix_pending" ]]; then
        record_fail "fix-applied-merge-proceeds" "a verified pushed fix was still held as fix_pending — new gate over-fired"; return
    fi
    if ! grep -qE -- '^gh pr merge' "$log"; then
        record_fail "fix-applied-merge-proceeds" "gh pr merge was never invoked after a verified pushed fix — see $log"; return
    fi
    if [[ "$merged" != "true" ]]; then
        record_fail "fix-applied-merge-proceeds" "expected merged=true, got '$merged'"; return
    fi

    record_pass "fix-applied-merge-proceeds"
}

# ---- case 4: plain auto-merge (nothing to fix) is unaffected by the new gate ----

test_auto_merge_category_unaffected() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"
    write_fix_executor "$run_dir" ""
    local log="$run_dir/_gh.log"
    run_publish "$run_dir" "$bin_dir" "$log" auto-merge

    local status merged
    status="$(jq -r '.status' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    merged="$(jq -r '.merged' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if [[ "$status" == "held_fix_pending" ]]; then
        record_fail "auto-merge-category-unaffected" "auto-merge category was held as fix_pending -- fix_pending() must return false for auto-merge"; return
    fi
    if ! grep -qE -- '^gh pr merge' "$log"; then
        record_fail "auto-merge-category-unaffected" "gh pr merge was never invoked for a plain auto-merge PR — see $log"; return
    fi
    if [[ "$merged" != "true" ]]; then
        record_fail "auto-merge-category-unaffected" "expected merged=true, got '$merged'"; return
    fi

    record_pass "auto-merge-category-unaffected"
}

test_fix_pending_blocks_clean_pr_merge
test_fix_pending_blocks_clean_pr_merge_cherry_pick
test_fix_applied_merge_proceeds
test_auto_merge_category_unaffected

echo "[test-fix-pending-blocks-automerge] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
