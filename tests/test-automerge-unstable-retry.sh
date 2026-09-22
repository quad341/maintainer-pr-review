#!/usr/bin/env bash
#
# test-automerge-unstable-retry.sh — verify publish-review.sh's
# arm_auto_merge_with_retry (bead gm-kb7t02): arming native auto-merge right
# after a same-run rebase races that head's OWN checks. GitHub reports
# mergeStateStatus=UNSTABLE the instant a push starts new check-suites and
# flatly refuses the enablePullRequestAutoMerge mutation ("... is in unstable
# status") while it does — a transient race of our own making, not a real
# block (measured: gastownhall/gascity#4857 cleared to CLEAN about a minute
# after the first refusal). The pre-fix code treated that refusal identically
# to a genuine failure and escalated "MPR merge stuck" to a human for nothing.
#
# Three cases:
#   A. the refusal clears within the retry budget -> auto_merge_queued, no
#      human paged, automerge_retry_attempts records how many tries it took.
#   B. the refusal never clears (budget exhausted) -> unchanged escalation
#      path (merge_failed / "MPR merge stuck"), proving this is a bounded
#      retry, not a suppression of a genuinely stuck merge.
#   C. any OTHER `--auto` failure (not the unstable-status text) escalates on
#      the very FIRST attempt, no retry at all -- proving the narrow match
#      (both the mutation name and "unstable status" must appear) can't turn
#      into a general "wait and hope" that masks a different real failure.
#
# Reuses the same run-dir fixture and fake-gh/gc/notify-fanout stub pattern as
# test-rebase-before-hold.sh (auto_merge_enabled=true, maintained repo, author
# != authed user -> normal approve+merge path); both immediate merges fail so
# the ladder reaches the auto-merge-arm call this file targets.
#
# MPR_REBASE_CLEAR_POLL_SECS=0 and MPR_AUTOMERGE_UNSTABLE_RETRY_INTERVAL_SECS=0
# keep every case instant regardless of how many retries it drives.

set -uo pipefail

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

make_bin_dir() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$bin_dir/gc"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "${FANOUT_LOG:-/dev/null}"\nexit 0\n' > "$bin_dir/notify-fanout"
    chmod +x "$bin_dir/gc" "$bin_dir/notify-fanout"
    printf '%s' "$bin_dir"
}

field() { jq -r "$2" "$1/publish-result.json" 2>/dev/null || echo MISSING; }

run_publish() {
    local run_dir="$1" bin_dir="$2" category="$3"; shift 3
    env "$@" \
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$run_dir/_gh.log" \
        FANOUT_LOG="$run_dir/_fanout.log" \
        FAKE_GH_USER="fake-maintainer" \
        MPR_REBASE_CLEAR_POLL_SECS=0 \
        MPR_AUTOMERGE_UNSTABLE_RETRY_INTERVAL_SECS=0 \
        bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category "$category" >/dev/null 2>&1
}

UNSTABLE_ERR='GraphQL: Pull request Update-2058-oidc is in unstable status (enablePullRequestAutoMerge)'
OTHER_ERR='GraphQL: protected branch update failed for refs/heads/main (enablePullRequestAutoMerge)'

# ---------- case A: refused-while-unstable twice, then clears -> queued ------

test_retry_then_succeeds() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    : > "$run_dir/_gh.log"
    # both immediates fail, rebase applies, --auto refused twice (unstable),
    # then armed on the third attempt.
    run_publish "$run_dir" "$bin_dir" auto-merge \
        FAKE_GH_MERGEABLE=MERGEABLE \
        FAKE_GH_MERGE_RC_SEQ="1,1" \
        FAKE_GH_UPDATE_BRANCH_RC=0 \
        FAKE_GH_MERGE_AUTO_RC_SEQ="1,1,0" \
        FAKE_GH_MERGE_AUTO_STDERR="$UNSTABLE_ERR"

    local status merged attempts
    status="$(field "$run_dir" '.status')"
    merged="$(field "$run_dir" '.merged')"
    attempts="$(field "$run_dir" '.automerge_retry_attempts')"

    if [[ "$status" != "auto_merge_queued" || "$merged" != "false" ]]; then
        record_fail "retry-then-succeeds" "expected auto_merge_queued/not-merged, got status=$status merged=$merged"; return
    fi
    if [[ "$attempts" != "3" ]]; then
        record_fail "retry-then-succeeds" "expected automerge_retry_attempts=3 (2 refusals + 1 success), got $attempts"; return
    fi
    # An unstable-status refusal that clears is a normal wait, never a page.
    if ! grep -q -- '--urgency normal MPR auto-merge armed:' "$run_dir/_fanout.log" 2>/dev/null \
       || grep -q 'merge stuck' "$run_dir/_fanout.log" 2>/dev/null; then
        record_fail "retry-then-succeeds" "must notify 'MPR auto-merge armed' at --urgency normal, never 'merge stuck'; fanout log: $(cat "$run_dir/_fanout.log" 2>/dev/null)"; return
    fi
    record_pass "retry-then-succeeds (attempts=$attempts)"
}

# ---------- case B: unstable-status refusal never clears -> still escalates -

test_retry_exhausted_then_escalates() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    : > "$run_dir/_gh.log"
    run_publish "$run_dir" "$bin_dir" auto-merge \
        FAKE_GH_MERGEABLE=MERGEABLE \
        FAKE_GH_MERGE_RC_SEQ="1,1" \
        FAKE_GH_UPDATE_BRANCH_RC=0 \
        FAKE_GH_MERGE_AUTO_RC=1 \
        FAKE_GH_MERGE_AUTO_STDERR="$UNSTABLE_ERR" \
        MPR_AUTOMERGE_UNSTABLE_RETRY_ATTEMPTS=3

    local status attempts
    status="$(field "$run_dir" '.status')"
    attempts="$(field "$run_dir" '.automerge_retry_attempts')"

    if [[ "$status" != "merge_failed" ]]; then
        record_fail "retry-exhausted-escalates" "expected status=merge_failed, got $status"; return
    fi
    if [[ "$attempts" != "3" ]]; then
        record_fail "retry-exhausted-escalates" "expected automerge_retry_attempts=3 (the configured cap), got $attempts"; return
    fi
    # A genuinely-unresolved block still pages loudly, and now says HOW LONG
    # it waited so a human doesn't mistake the bounded retry for a naive
    # single-shot failure.
    if ! grep -q -- '--urgency critical MPR merge stuck:' "$run_dir/_fanout.log" 2>/dev/null; then
        record_fail "retry-exhausted-escalates" "a merge still stuck after exhausting the retry budget must notify 'MPR merge stuck' at --urgency critical; fanout log: $(cat "$run_dir/_fanout.log" 2>/dev/null)"; return
    fi
    if ! grep -qF "3 attempts waiting out an unstable-status refusal" "$run_dir/_fanout.log" 2>/dev/null; then
        record_fail "retry-exhausted-escalates" "escalation detail should name the retry count; fanout log: $(cat "$run_dir/_fanout.log" 2>/dev/null)"; return
    fi
    record_pass "retry-exhausted-escalates (attempts=$attempts)"
}

# ---------- case C: a DIFFERENT --auto failure never retries at all ---------

test_other_failure_escalates_immediately() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    : > "$run_dir/_gh.log"
    run_publish "$run_dir" "$bin_dir" auto-merge \
        FAKE_GH_MERGEABLE=MERGEABLE \
        FAKE_GH_MERGE_RC_SEQ="1,1" \
        FAKE_GH_UPDATE_BRANCH_RC=0 \
        FAKE_GH_MERGE_AUTO_RC=1 \
        FAKE_GH_MERGE_AUTO_STDERR="$OTHER_ERR"

    local status attempts
    status="$(field "$run_dir" '.status')"
    attempts="$(field "$run_dir" '.automerge_retry_attempts')"

    if [[ "$status" != "merge_failed" ]]; then
        record_fail "other-failure-no-retry" "expected status=merge_failed, got $status"; return
    fi
    if [[ "$attempts" != "1" ]]; then
        record_fail "other-failure-no-retry" "a non-unstable refusal must not retry at all (expected automerge_retry_attempts=1, got $attempts)"; return
    fi
    if grep -qF "attempts waiting out an unstable-status refusal" "$run_dir/_fanout.log" 2>/dev/null; then
        record_fail "other-failure-no-retry" "must not claim an unstable-status retry happened for an unrelated failure; fanout log: $(cat "$run_dir/_fanout.log" 2>/dev/null)"; return
    fi
    if ! grep -q -- '--urgency critical MPR merge stuck:' "$run_dir/_fanout.log" 2>/dev/null; then
        record_fail "other-failure-no-retry" "a genuinely different --auto failure must still page immediately; fanout log: $(cat "$run_dir/_fanout.log" 2>/dev/null)"; return
    fi
    record_pass "other-failure-no-retry (attempts=$attempts)"
}

test_retry_then_succeeds
test_retry_exhausted_then_escalates
test_other_failure_escalates_immediately

echo "[test-automerge-unstable-retry] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
