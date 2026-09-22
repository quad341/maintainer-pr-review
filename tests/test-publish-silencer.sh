#!/usr/bin/env bash
#
# test-publish-silencer.sh — verify publish-review.sh refuses to publish to
# PRs that are no longer OPEN (bead gm-t2v1ab, fixture: PR #2053).
#
# Each case copies the run-dir fixture to a tmpdir, runs publish-review with
# fake gh on PATH, and asserts both publish-result.json contents and the
# gh invocation log.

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

# ---------------- case 1: PR is MERGED → silencer fires ----------------

test_silencer_merged() {
    local run_dir bin_dir
    run_dir="$(make_run_dir)"
    bin_dir="$(with_fake_gh)"
    local log="$run_dir/_gh.log"
    : > "$log"

    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$log" \
    FAKE_GH_PR_STATE="MERGED" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category fix-merge >/dev/null 2>&1

    local rc=$?
    if [[ $rc -ne 0 ]]; then
        record_fail "merged-silencer" "expected exit 0, got $rc"; return
    fi

    local status
    status="$(jq -r '.status' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if [[ "$status" != "skipped_pr_merged" ]]; then
        record_fail "merged-silencer" "expected status=skipped_pr_merged, got '$status'"; return
    fi

    if grep -qE '^gh pr (review|merge|comment|edit|close)' "$log"; then
        record_fail "merged-silencer" "publish-review hit GitHub despite MERGED state — see $log"; return
    fi

    record_pass "merged-silencer"
}

# ---------------- case 2: PR is CLOSED → silencer fires ----------------

test_silencer_closed() {
    local run_dir bin_dir
    run_dir="$(make_run_dir)"
    bin_dir="$(with_fake_gh)"
    local log="$run_dir/_gh.log"
    : > "$log"

    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$log" \
    FAKE_GH_PR_STATE="CLOSED" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category auto-merge >/dev/null 2>&1

    local status
    status="$(jq -r '.status' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if [[ "$status" != "skipped_pr_closed" ]]; then
        record_fail "closed-silencer" "expected status=skipped_pr_closed, got '$status'"; return
    fi
    if grep -qE '^gh pr (review|merge|comment|edit|close)' "$log"; then
        record_fail "closed-silencer" "publish-review hit GitHub despite CLOSED state"; return
    fi

    record_pass "closed-silencer"
}

# ---------------- case 3: PR is OPEN → publish proceeds ----------------

test_open_proceeds() {
    local run_dir bin_dir
    run_dir="$(make_run_dir)"
    bin_dir="$(with_fake_gh)"
    local log="$run_dir/_gh.log"
    : > "$log"

    # fake gh user returns 'fake-maintainer'; fixture author is 'fake-contributor'
    # — they differ, so the normal `gh pr review --approve` path runs.
    # Category is auto-merge (nothing to fix) — this test is about PR-state
    # silencing, not fix-pending semantics; fix-merge with no fix-executor
    # result would incorrectly trip the gm-kxx5i2 fix_pending gate.
    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$log" \
    FAKE_GH_PR_STATE="OPEN" \
    FAKE_GH_MERGEABLE="MERGEABLE" \
    FAKE_GH_USER="fake-maintainer" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category auto-merge >/dev/null 2>&1

    local status
    status="$(jq -r '.status' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if [[ "$status" != "published" ]]; then
        record_fail "open-proceeds" "expected status=published, got '$status'"; return
    fi
    if ! grep -q '^gh pr review' "$log"; then
        record_fail "open-proceeds" "expected gh pr review invocation — see $log"; return
    fi

    record_pass "open-proceeds"
}

test_silencer_merged
test_silencer_closed
test_open_proceeds

echo "[test-publish-silencer] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
