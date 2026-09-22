#!/usr/bin/env bash
#
# test-first-time-contributor.sh — exercise the FTC kickoff helpers added
# to scripts/ci-gate-lib.sh (gm-y06y6i0).
#
# These tests source ci-gate-lib.sh and stub the gh CLI via tests/lib/fake-gh.sh.
# Each case isolates state under its own tmpdir so FAKE_GH_* env doesn't leak
# across cases.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/ci-gate-lib.sh"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected $expected, got '$actual'"
    fi
}

assert_truthy() {
    local name="$1" actual="$2"
    if [[ -n "$actual" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected non-empty, got empty"
    fi
}

# Stage a working RUN_DIR with the standard fixture; auto_merge_enabled=true.
fresh_run_dir() {
    local tmp
    tmp="$(mpr_test_tmpdir rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    jq '.repo_policy.auto_merge_enabled = true' "$tmp/review-decision.json" \
        > "$tmp/review-decision.json.tmp" && mv "$tmp/review-decision.json.tmp" "$tmp/review-decision.json"
    printf '%s' "$tmp"
}

# Stage a fake gh on PATH for the duration of a subshell.
with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

# ---------------- is_first_time_contributor ----------------

case_assoc_first_time_contributor_is_ftc() {
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local out
    out="$(
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="FIRST_TIME_CONTRIBUTOR"
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        if is_first_time_contributor; then echo yes; else echo no; fi
    )"
    assert_eq "FIRST_TIME_CONTRIBUTOR → is_ftc=yes" "yes" "$out"
}

case_assoc_first_timer_is_ftc() {
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local out
    out="$(
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="FIRST_TIMER"
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        if is_first_time_contributor; then echo yes; else echo no; fi
    )"
    assert_eq "FIRST_TIMER → is_ftc=yes" "yes" "$out"
}

case_assoc_contributor_not_ftc() {
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local out
    out="$(
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="CONTRIBUTOR"
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        if is_first_time_contributor; then echo yes; else echo no; fi
    )"
    assert_eq "CONTRIBUTOR → is_ftc=no" "no" "$out"
}

case_assoc_member_not_ftc() {
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local out
    out="$(
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="MEMBER"
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        if is_first_time_contributor; then echo yes; else echo no; fi
    )"
    assert_eq "MEMBER → is_ftc=no" "no" "$out"
}

case_assoc_none_not_ftc() {
    # Conservative: NONE is intentionally NOT treated as FTC. The bead noted
    # this association is sometimes used for first PR but is too noisy to
    # gate on; only FIRST_TIME_CONTRIBUTOR / FIRST_TIMER are definitive.
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local out
    out="$(
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="NONE"
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        if is_first_time_contributor; then echo yes; else echo no; fi
    )"
    assert_eq "NONE → is_ftc=no (conservative)" "no" "$out"
}

case_assoc_empty_not_ftc() {
    # Empty (gh api lookup failure) → fail-open to "not FTC", normal flow.
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local out
    out="$(
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        unset FAKE_GH_AUTHOR_ASSOC
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        if is_first_time_contributor; then echo yes; else echo no; fi
    )"
    assert_eq "empty author_association → is_ftc=no (fail-open)" "no" "$out"
}

# ---------------- approve_pending_action_required_runs ----------------

case_approve_action_required_runs() {
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local out approve_log
    approve_log="$run_dir/.approves.log"
    out="$(
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_SHA="abc123"
        export FAKE_GH_AR_RUN_IDS=$'1001\n1002\n1003'
        export FAKE_GH_APPROVE_LOG="$approve_log"
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        if approve_pending_action_required_runs; then echo approved; else echo skipped; fi
    )"
    assert_eq "approve-action-required-runs/result" "approved" "$out"
    # Check that all three IDs were approved.
    local approved_ids; approved_ids="$(sort "$approve_log" 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
    assert_eq "approve-action-required-runs/ids" "1001,1002,1003" "$approved_ids"
}

case_approve_no_runs_to_approve() {
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local out
    out="$(
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_SHA="abc123"
        unset FAKE_GH_AR_RUN_IDS
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        if approve_pending_action_required_runs; then echo approved; else echo skipped; fi
    )"
    assert_eq "approve-no-runs/result" "skipped" "$out"
}

# ---------------- ensure_ci_running ----------------

case_ensure_ci_non_ftc_now_approves() {
    # gm-o5grs1: a non-FTC author (CONTRIBUTOR) with gated action_required
    # runs MUST now have them approved — the kickoff is no longer FTC-gated.
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local approve_log="$run_dir/.approves.log"
    (
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="CONTRIBUTOR"
        export FAKE_GH_SHA="abc123"
        export FAKE_GH_AR_RUN_IDS=$'1001'
        export FAKE_GH_APPROVE_LOG="$approve_log"
        export CI_FTC_PICKUP_WAIT=0
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        ensure_ci_running
    ) 2>&1 >/dev/null
    # Non-FTC now approves the gated run.
    local approved; approved="$(sort "$approve_log" 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
    assert_eq "ensure-ci/non-ftc-now-approves" "1001" "$approved"
    # And records the kickoff artifact with outcome=approved.
    local outcome; outcome="$(jq -r '.outcome' "$run_dir/ftc-kickoff.json" 2>/dev/null)"
    assert_eq "ensure-ci/non-ftc-now-approves/outcome" "approved" "$outcome"
}

case_ensure_ci_ftc_with_runs_approves() {
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local approve_log="$run_dir/.approves.log"
    (
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="FIRST_TIME_CONTRIBUTOR"
        export FAKE_GH_SHA="abc123"
        export FAKE_GH_AR_RUN_IDS=$'2001\n2002'
        export FAKE_GH_APPROVE_LOG="$approve_log"
        export CI_FTC_PICKUP_WAIT=0
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        ensure_ci_running
    ) 2>&1 >/dev/null
    local approved; approved="$(sort "$approve_log" 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
    assert_eq "ensure-ci/ftc-with-runs/approved-ids" "2001,2002" "$approved"
    # Audit artifact should record outcome=approved.
    local outcome; outcome="$(jq -r '.outcome' "$run_dir/ftc-kickoff.json" 2>/dev/null)"
    assert_eq "ensure-ci/ftc-with-runs/outcome" "approved" "$outcome"
}

case_ensure_ci_ftc_no_runs_records_no_runs() {
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local approve_log="$run_dir/.approves.log"
    (
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="FIRST_TIMER"
        export FAKE_GH_SHA="abc123"
        unset FAKE_GH_AR_RUN_IDS
        export FAKE_GH_APPROVE_LOG="$approve_log"
        export CI_FTC_PICKUP_WAIT=0
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        # shellcheck source=/dev/null
        source "$LIB"
        ensure_ci_running
    ) 2>&1 >/dev/null
    # No approves expected.
    if [[ ! -s "$approve_log" ]]; then
        record_pass "ensure-ci/ftc-no-runs/no-approves"
    else
        record_fail "ensure-ci/ftc-no-runs/no-approves" "approves happened"
    fi
    local outcome; outcome="$(jq -r '.outcome' "$run_dir/ftc-kickoff.json" 2>/dev/null)"
    assert_eq "ensure-ci/ftc-no-runs/outcome" "no_runs" "$outcome"
}

# ---------------- attempt_merge_with_ci_gate integration ----------------

case_attempt_merge_runs_ftc_kickoff_before_classify() {
    # End-to-end: FTC PR, CI initially "none" because the runs are in
    # action_required state. After ensure_ci_running fires, the
    # second CI classify call should reflect "pending" → wait → "passing".
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local approve_log="$run_dir/.approves.log"
    local result_file="$run_dir/_branch.txt"
    (
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="FIRST_TIME_CONTRIBUTOR"
        export FAKE_GH_SHA="abc123"
        export FAKE_GH_AR_RUN_IDS=$'3001'
        export FAKE_GH_APPROVE_LOG="$approve_log"
        # After approval, CI flips to pending then passing.
        export FAKE_GH_CI_STATE_SEQ="pending,passing"
        export CI_FTC_PICKUP_WAIT=0 CI_WAIT_TIMEOUT=2 CI_POLL_INTERVAL=1
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        export CATEGORY="auto-merge" NO_MERGE="false"
        # Stub the publish/escalate hooks.
        publish() { echo "publish" >> "$result_file"; }
        escalate_to_human_hold() { echo "escalate:$*" >> "$result_file"; }
        # No hold markers here — stub the marker helpers (hold-notice-lib not sourced)
        # so the merge-block (gm-nua2l) and arch-hold (gm-5d2m3) checks are clean no-ops.
        mpr_merge_block_path() { :; }; mpr_merge_block_active() { return 1; }
        mpr_arch_hold_path() { :; }; mpr_arch_hold_active() { return 1; }
        # shellcheck source=/dev/null
        source "$LIB"
        attempt_merge_with_ci_gate
    ) 2>&1 >/dev/null
    local approved; approved="$(cat "$approve_log" 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
    assert_eq "attempt-merge-ftc/approved-id" "3001" "$approved"
    local branch; branch="$(cat "$result_file" 2>/dev/null)"
    assert_eq "attempt-merge-ftc/published" "publish" "$branch"
}

case_attempt_merge_non_ftc_now_kicks_off() {
    # gm-o5grs1: a non-FTC PR (CONTRIBUTOR) with auto-merge MUST now have its
    # gated action_required run approved during the kickoff, then publish.
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local approve_log="$run_dir/.approves.log"
    local result_file="$run_dir/_branch.txt"
    (
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="CONTRIBUTOR"
        export FAKE_GH_SHA="abc123"
        export FAKE_GH_AR_RUN_IDS=$'9999'
        export FAKE_GH_APPROVE_LOG="$approve_log"
        export FAKE_GH_CI_STATE="passing"
        export CI_FTC_PICKUP_WAIT=0 CI_WAIT_TIMEOUT=2 CI_POLL_INTERVAL=1
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        export CATEGORY="auto-merge" NO_MERGE="false"
        publish() { echo "publish" >> "$result_file"; }
        escalate_to_human_hold() { echo "escalate:$*" >> "$result_file"; }
        # No hold markers here — stub the marker helpers (hold-notice-lib not sourced)
        # so the merge-block (gm-nua2l) and arch-hold (gm-5d2m3) checks are clean no-ops.
        mpr_merge_block_path() { :; }; mpr_merge_block_active() { return 1; }
        mpr_arch_hold_path() { :; }; mpr_arch_hold_active() { return 1; }
        # shellcheck source=/dev/null
        source "$LIB"
        attempt_merge_with_ci_gate
    ) 2>&1 >/dev/null
    local approved; approved="$(cat "$approve_log" 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
    assert_eq "attempt-merge-non-ftc/now-approves" "9999" "$approved"
    local branch; branch="$(cat "$result_file" 2>/dev/null)"
    assert_eq "attempt-merge-non-ftc/published" "publish" "$branch"
}

case_attempt_merge_request_changes_skips_kickoff() {
    # request-changes is a bypass-0 path — no CI gate, no FTC kickoff.
    # Verifies the kickoff doesn't fire on the "we're not merging" path.
    local run_dir; run_dir="$(fresh_run_dir)"
    local bin_dir; bin_dir="$(with_fake_gh)"
    local approve_log="$run_dir/.approves.log"
    local result_file="$run_dir/_branch.txt"
    (
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        export FAKE_GH_AUTHOR_ASSOC="FIRST_TIME_CONTRIBUTOR"
        export FAKE_GH_AR_RUN_IDS=$'4001'
        export FAKE_GH_APPROVE_LOG="$approve_log"
        export CI_FTC_PICKUP_WAIT=0
        export REPO_FULL="x/y" PR_NUMBER=1 RUN_DIR="$run_dir"
        export CATEGORY="request-changes" NO_MERGE="false"
        publish() { echo "publish" >> "$result_file"; }
        escalate_to_human_hold() { echo "escalate:$*" >> "$result_file"; }
        # No hold markers here — stub the marker helpers (hold-notice-lib not sourced)
        # so the merge-block (gm-nua2l) and arch-hold (gm-5d2m3) checks are clean no-ops.
        mpr_merge_block_path() { :; }; mpr_merge_block_active() { return 1; }
        mpr_arch_hold_path() { :; }; mpr_arch_hold_active() { return 1; }
        # shellcheck source=/dev/null
        source "$LIB"
        attempt_merge_with_ci_gate
    ) 2>&1 >/dev/null
    if [[ ! -s "$approve_log" ]]; then
        record_pass "attempt-merge-request-changes/no-approves"
    else
        record_fail "attempt-merge-request-changes/no-approves" "approves happened on request-changes"
    fi
    local branch; branch="$(cat "$result_file" 2>/dev/null)"
    assert_eq "attempt-merge-request-changes/published" "publish" "$branch"
}

# ---------------- run all ----------------

case_assoc_first_time_contributor_is_ftc
case_assoc_first_timer_is_ftc
case_assoc_contributor_not_ftc
case_assoc_member_not_ftc
case_assoc_none_not_ftc
case_assoc_empty_not_ftc
case_approve_action_required_runs
case_approve_no_runs_to_approve
case_ensure_ci_non_ftc_now_approves
case_ensure_ci_ftc_with_runs_approves
case_ensure_ci_ftc_no_runs_records_no_runs
case_attempt_merge_runs_ftc_kickoff_before_classify
case_attempt_merge_non_ftc_now_kicks_off
case_attempt_merge_request_changes_skips_kickoff

echo
echo "first-time-contributor tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
