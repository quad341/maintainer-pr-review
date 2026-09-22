#!/usr/bin/env bash
#
# test-ci-gate.sh — exercise attempt_merge_with_ci_gate (scripts/ci-gate-lib.sh)
# in isolation. Stubs publish/escalate_to_human_hold so each test asserts the
# branch taken.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

make_run_dir_with_synth() {
    # $1: synthesis-time ci_status value (passing|failing|pending|none|unknown)
    # $2: auto_merge_enabled (true|false)
    # $3: (optional) confidence    (high|medium|low). default: medium
    # $4: (optional) flake_budget  (integer >= 1).    default: 1
    # $5: (optional) known_flake_prefixes_json. default: []
    local synth_ci="$1" auto_merge="$2"
    local confidence="${3:-medium}"
    local flake_budget="${4:-1}"
    local known_prefixes="${5:-[]}"
    local tmp
    tmp="$(mpr_test_tmpdir rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    jq --arg ci "$synth_ci" \
       --argjson am "$auto_merge" \
       --arg conf "$confidence" \
       --argjson fb "$flake_budget" \
       --argjson kfp "$known_prefixes" '
        .pr_state.ci_status = $ci
        | .repo_policy.auto_merge_enabled = $am
        | .confidence = $conf
        | .repo_policy.flake_rerun_budget = $fb
        | .repo_policy.known_flake_check_prefixes = $kfp
    ' "$tmp/review-decision.json" > "$tmp/review-decision.json.tmp"
    mv "$tmp/review-decision.json.tmp" "$tmp/review-decision.json"
    printf '%s' "$tmp"
}

with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

# Direct unit test of classify_ci_state — bypasses attempt_merge_with_ci_gate
# entirely (no run-dir, no publish/escalate stubs, no merge branch to assert
# on). Used for the gm-1vci5a/gm-jvo3pu-class settledness-guard tests, where
# what matters is classify_ci_state's raw return value.
run_classify_case() {
    local bin_dir
    bin_dir="$(with_fake_gh)"
    (
        set +e
        export PATH="$bin_dir:$PATH"
        # Unique per invocation so seq_pop's sidecar state file (used by
        # FAKE_GH_*_SEQ knobs) can't bleed into the next test — it falls back
        # to a fixed shared path under ${TMPDIR:-/tmp} whenever FAKE_GH_LOG is
        # unset.
        export FAKE_GH_LOG="$bin_dir/_gh.log"
        local kv
        for kv in "$@"; do
            export "$kv"
        done
        export REPO_FULL="test-owner/test-repo"
        export PR_NUMBER=9999
        . "$PACK_DIR/scripts/ci-gate-lib.sh"
        classify_ci_state
    )
}

# Direct unit test of rerun_failed_checks — bypasses attempt_merge_with_ci_gate
# and classify_ci_state entirely, so a test can drive
# FAKE_GH_RUN_STATUSES/FAKE_GH_RUN_IDS_SEQ for the settle-and-retry loop
# (gm-jbsrrr) without also tripping classify_ci_state's OWN settledness guard,
# which reads the very same fake knobs. Echoes RERAN/NO_RERUN rather than the
# function's bare exit code, since $(...) always captures on the happy path.
run_rerun_failed_checks_case() {
    local bin_dir
    bin_dir="$(with_fake_gh)"
    (
        set +e
        export PATH="$bin_dir:$PATH"
        # See run_classify_case: unique FAKE_GH_LOG keeps seq_pop's state file
        # from leaking a prior test's FAKE_GH_RUN_IDS_SEQ into this one.
        export FAKE_GH_LOG="$bin_dir/_gh.log"
        local kv
        for kv in "$@"; do
            export "$kv"
        done
        export REPO_FULL="test-owner/test-repo"
        export PR_NUMBER=9999
        : "${CI_RERUN_SETTLE_TIMEOUT:=2}"
        : "${CI_POLL_INTERVAL:=1}"
        export CI_RERUN_SETTLE_TIMEOUT CI_POLL_INTERVAL
        . "$PACK_DIR/scripts/ci-gate-lib.sh"
        if rerun_failed_checks; then
            echo "RERAN"
        else
            echo "NO_RERUN"
        fi
    )
}

# Each test runs in a subshell so stubs and env don't leak across cases.
run_case() {
    local name="$1"; shift
    local synth_ci="$1"; shift
    local auto_merge="$1"; shift
    local no_merge="$1"; shift
    local category="$1"; shift
    # Optional positional 6/7/8: confidence, flake_budget, known_prefixes_json.
    # If the next arg looks like one of the synth flags (high|medium|low,
    # a bare integer, or a leading `[`), consume it; otherwise leave for env.
    local confidence="medium" flake_budget="1" known_prefixes="[]"
    if [[ "${1:-}" =~ ^(high|medium|low)$ ]]; then
        confidence="$1"; shift
        if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
            flake_budget="$1"; shift
            if [[ "${1:-}" =~ ^\[.*\]$ ]]; then
                known_prefixes="$1"; shift
            fi
        fi
    fi
    # Remaining args are key=value for env (FAKE_GH_*, CI_*), except the
    # reserved CI_SETTLED_FIXTURE=true|false|null token (gm-1vci5a), which
    # patches .pr_state.ci_settled in the fixture's review-decision.json
    # instead of being exported — ci-gate-lib.sh reads that as an on-disk
    # field, not an env var by this name.
    local ci_settled_fixture=""
    local -a env_kv=()
    local kv
    for kv in "$@"; do
        if [[ "$kv" == CI_SETTLED_FIXTURE=* ]]; then
            ci_settled_fixture="${kv#CI_SETTLED_FIXTURE=}"
        else
            env_kv+=("$kv")
        fi
    done
    set -- "${env_kv[@]}"

    local run_dir bin_dir result_file
    run_dir="$(make_run_dir_with_synth "$synth_ci" "$auto_merge" "$confidence" "$flake_budget" "$known_prefixes")"
    if [[ -n "$ci_settled_fixture" ]]; then
        case "$ci_settled_fixture" in
            true|false)
                jq --argjson v "$ci_settled_fixture" '.pr_state.ci_settled = $v' \
                    "$run_dir/review-decision.json" > "$run_dir/review-decision.json.tmp" \
                    && mv "$run_dir/review-decision.json.tmp" "$run_dir/review-decision.json"
                ;;
            null)
                jq 'del(.pr_state.ci_settled)' \
                    "$run_dir/review-decision.json" > "$run_dir/review-decision.json.tmp" \
                    && mv "$run_dir/review-decision.json.tmp" "$run_dir/review-decision.json"
                ;;
        esac
    fi
    bin_dir="$(with_fake_gh)"
    result_file="$run_dir/_branch.txt"

    (
        set +e
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"
        : > "$FAKE_GH_LOG"

        # Caller env overrides.
        local kv
        for kv in "$@"; do
            export "$kv"
        done

        export REPO_FULL="test-owner/test-repo"
        export PR_NUMBER=9999
        export RUN_DIR="$run_dir"
        export CATEGORY="$category"
        export NO_MERGE="$no_merge"
        # Make any wait loops fast.
        : "${CI_WAIT_TIMEOUT:=2}"
        : "${CI_RERUN_TIMEOUT:=2}"
        : "${CI_POLL_INTERVAL:=1}"
        : "${CI_RERUN_SETTLE_TIMEOUT:=2}"
        export CI_WAIT_TIMEOUT CI_RERUN_TIMEOUT CI_POLL_INTERVAL CI_RERUN_SETTLE_TIMEOUT

        # Stubs the gate calls.
        publish() { echo "PUBLISH" > "$result_file"; }
        escalate_to_human_hold() { printf 'ESCALATE: %s\n' "$1" > "$result_file"; }
        # No hold markers in these scenarios — stub the marker helpers (hold-notice-lib
        # is not sourced here) so the merge-block (gm-nua2l) and arch-hold (gm-5d2m3)
        # chokepoint checks are clean no-ops, not "command not found".
        mpr_merge_block_path() { :; }; mpr_merge_block_active() { return 1; }
        mpr_arch_hold_path() { :; }; mpr_arch_hold_active() { return 1; }

        . "$PACK_DIR/scripts/ci-gate-lib.sh"
        attempt_merge_with_ci_gate
    )

    local got=""
    [[ -f "$result_file" ]] && got="$(cat "$result_file")"
    printf '%s\n' "$got"
}

assert_branch() {
    # $1 case name, $2 expected branch pattern (regex), $3 actual
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" =~ $expected ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected /$expected/, got '$actual'"
    fi
}

# ---------------- bypass cases (no gh polled) ----------------

test_no_merge_flag() {
    local out
    out="$(run_case no-merge passing true true fix-merge)"
    assert_branch "bypass-no-merge" '^PUBLISH$' "$out"
}

test_auto_merge_disabled() {
    local out
    out="$(run_case auto-merge-off passing false false fix-merge)"
    assert_branch "bypass-auto-merge-disabled" '^PUBLISH$' "$out"
}

test_non_merge_category() {
    # When category is request-changes / close-superseded the gate short-circuits.
    local out
    out="$(run_case non-merge-cat failing true false request-changes)"
    assert_branch "bypass-non-merge-category" '^PUBLISH$' "$out"
}

# ---------------- CI green cases ----------------

test_green_publishes() {
    local out
    out="$(run_case green-publish passing true false fix-merge \
        FAKE_GH_CI_STATE=passing)"
    assert_branch "ci-green-publishes" '^PUBLISH$' "$out"
}

test_no_checks_publishes() {
    local out
    out="$(run_case none-publish passing true false auto-merge \
        FAKE_GH_CI_STATE=none)"
    assert_branch "ci-none-publishes" '^PUBLISH$' "$out"
}

# ---------------- CI failing cases ----------------

test_failing_without_preclassification() {
    # synth_ci=passing → CI broke since synthesis → escalate (regression).
    local out
    out="$(run_case fail-regression passing true false fix-merge \
        FAKE_GH_CI_STATE=failing)"
    assert_branch "ci-failing-regression-escalates" '^ESCALATE:.*regression' "$out"
}

test_failing_preclassified_no_runs_to_rerun() {
    # synth_ci=failing → pre-classification valid. But no failed runs → escalate.
    local out
    out="$(run_case fail-no-runs failing true false fix-merge \
        FAKE_GH_CI_STATE=failing FAKE_GH_RUN_IDS=)"
    assert_branch "ci-failing-no-runs-escalates" '^ESCALATE:.*no failed workflow runs' "$out"
}

test_failing_preclassified_rerun_then_green() {
    # synth_ci=failing → pre-classification valid. After rerun, CI is green.
    local out
    out="$(run_case fail-then-green failing true false fix-merge \
        FAKE_GH_CI_STATE_SEQ=failing,passing FAKE_GH_RUN_IDS=42)"
    assert_branch "ci-failing-rerun-then-green-publishes" '^PUBLISH$' "$out"
}

test_failing_preclassified_rerun_still_red() {
    # synth_ci=failing. After rerun, still failing → escalate.
    local out
    out="$(run_case fail-then-fail failing true false fix-merge \
        FAKE_GH_CI_STATE_SEQ=failing,failing FAKE_GH_RUN_IDS=42)"
    assert_branch "ci-failing-rerun-still-red-escalates" '^ESCALATE:.*after 1 rerun' "$out"
}

# ---------------- synthesis-settledness delta guard (gm-1vci5a part 2) -----
#
# A delta between synthesis's ci_status read and the gate's later read is only
# trustworthy evidence of a REGRESSION when synthesis's read was taken against
# a SETTLED board. When .pr_state.ci_settled is explicitly false, the gate
# must fall through to the same flake-rerun path used for a pre-classified
# synth_ci=="failing" above, not escalate as a regression — there is no
# comparable baseline yet, so a delta proves nothing. Missing the field
# entirely (pre-existing artifacts predating gm-1vci5a — see
# test_failing_without_preclassification above, which relies on that implicit
# default) or an explicit "true" must both preserve the original
# escalate-as-regression behavior.

test_failing_unsettled_synth_no_runs_to_rerun() {
    # Same setup as test_failing_without_preclassification (synth saw
    # "passing", CI is now "failing"), but ci_settled=false: must NOT escalate
    # as a regression. It still escalates — there is nothing to rerun — but
    # for that reason, not "regression".
    local out
    out="$(run_case fail-unsettled-no-runs passing true false fix-merge \
        FAKE_GH_CI_STATE=failing FAKE_GH_RUN_IDS= CI_SETTLED_FIXTURE=false)"
    assert_branch "ci-failing-unsettled-synth-no-runs-escalates-not-regression" \
        '^ESCALATE:.*no failed workflow runs' "$out"
}

test_failing_unsettled_synth_rerun_then_green() {
    # Same delta as above, but a failed run exists and clears on rerun — the
    # strongest confirmation the regression branch was NOT taken: a real
    # regression-hold would never reach a rerun, let alone publish.
    local out
    out="$(run_case fail-unsettled-then-green passing true false fix-merge \
        FAKE_GH_CI_STATE_SEQ=failing,passing FAKE_GH_RUN_IDS=42 CI_SETTLED_FIXTURE=false)"
    assert_branch "ci-failing-unsettled-synth-rerun-then-green-publishes" '^PUBLISH$' "$out"
}

test_failing_unsettled_synth_rerun_still_red() {
    # Same delta; the rerun does NOT clear. Still escalates — a persistent
    # failure IS eventually acted on — but via the flake-exhaustion message,
    # not the immediate "regression" one: it got the same rerun chance a
    # pre-classified synth_ci=="failing" case gets.
    local out
    out="$(run_case fail-unsettled-still-red passing true false fix-merge \
        FAKE_GH_CI_STATE_SEQ=failing,failing FAKE_GH_RUN_IDS=42 CI_SETTLED_FIXTURE=false)"
    assert_branch "ci-failing-unsettled-synth-rerun-still-red-escalates-after-rerun" \
        '^ESCALATE:.*after 1 rerun' "$out"
}

test_failing_settled_synth_still_escalates_as_regression() {
    # Positive confirmation (not just the missing-field default that every
    # OTHER test in this file relies on): an EXPLICIT ci_settled=true must
    # still escalate as a regression, identically to
    # test_failing_without_preclassification.
    local out
    out="$(run_case fail-settled-regression passing true false fix-merge \
        FAKE_GH_CI_STATE=failing CI_SETTLED_FIXTURE=true)"
    assert_branch "ci-failing-settled-synth-still-escalates-as-regression" \
        '^ESCALATE:.*regression' "$out"
}

# ---------------- CI-runs-settledness guard (gm-1vci5a / gm-jvo3pu-class) ----
#
# classify_ci_state treats a "passing"/"failing" verdict as terminal only once
# every workflow run for the head SHA has reached run-level completion — a
# rollup read taken right after a rerun trigger (or before needs:-gated jobs
# exist) can otherwise misreport a board that hasn't settled yet.

test_classify_downgrades_passing_when_runs_unsettled() {
    local out
    out="$(run_classify_case FAKE_GH_CI_STATE=passing FAKE_GH_RUN_STATUSES=in_progress)"
    assert_branch "classify-passing-downgrades-when-unsettled" '^pending$' "$out"
}

test_classify_downgrades_failing_when_runs_unsettled() {
    local out
    out="$(run_classify_case FAKE_GH_CI_STATE=failing FAKE_GH_RUN_STATUSES=in_progress)"
    assert_branch "classify-failing-downgrades-when-unsettled" '^pending$' "$out"
}

test_classify_trusts_passing_when_runs_settled() {
    local out
    out="$(run_classify_case FAKE_GH_CI_STATE=passing FAKE_GH_RUN_STATUSES=completed)"
    assert_branch "classify-passing-trusted-when-settled" '^passing$' "$out"
}

test_classify_trusts_passing_when_no_runs_reported() {
    # No FAKE_GH_RUN_STATUSES set at all → mpr_ci_runs_settled sees an empty
    # list, reads it as vacuously settled. This is the default-knob-absent
    # contract every pre-existing test in this file relies on.
    local out
    out="$(run_classify_case FAKE_GH_CI_STATE=passing)"
    assert_branch "classify-passing-trusted-by-default" '^passing$' "$out"
}

test_classify_downgrades_to_unknown_when_settledness_check_fails() {
    # A failed/rate-limited settledness check must not be silently read as
    # "settled" — that would trust a verdict this gate never actually
    # confirmed. Must degrade to unknown, same as any other fetch failure in
    # this function.
    local out
    out="$(run_classify_case FAKE_GH_CI_STATE=passing FAKE_GH_RUN_STATUSES_RC=1)"
    assert_branch "classify-downgrades-to-unknown-on-settledness-fetch-failure" '^unknown$' "$out"
}

test_unsettled_runs_fall_through_to_auto_merge() {
    # End-to-end: if the board never settles within the wait window, the
    # downgrade to "pending" must fall through to the SAME existing
    # persistent-pending handling (hand off to GitHub native auto-merge,
    # gm-24k8) rather than hang or misfire some new behavior.
    local out
    out="$(run_case unsettled-stuck passing true false fix-merge \
        FAKE_GH_CI_STATE=passing FAKE_GH_RUN_STATUSES=in_progress)"
    assert_branch "ci-unsettled-runs-fall-through-to-auto-merge" '^PUBLISH$' "$out"
}

# ---------------- rerun settle-and-retry loop (gm-jbsrrr) ----------------
#
# rerun_failed_checks must not conclude "nothing rerunnable" just because a
# run whose jobs already failed hasn't reached run-level completion yet (its
# .conclusion stays null until then, so it's invisible to the conclusion
# filter). Tested directly against rerun_failed_checks (not the full gate) so
# these don't entangle with classify_ci_state's own settledness guard, which
# reads the same fake knobs.

test_rerun_waits_for_unsettled_board_then_finds_run() {
    local out
    out="$(run_rerun_failed_checks_case \
        FAKE_GH_RUN_IDS_SEQ=,42 \
        FAKE_GH_RUN_STATUSES=in_progress)"
    assert_branch "rerun-waits-for-unsettled-then-finds-run" '^RERAN$' "$out"
}

test_rerun_times_out_when_board_never_settles() {
    local out
    out="$(run_rerun_failed_checks_case \
        FAKE_GH_RUN_IDS= \
        FAKE_GH_RUN_STATUSES=in_progress)"
    assert_branch "rerun-times-out-when-board-never-settles" '^NO_RERUN$' "$out"
}

test_rerun_settled_and_empty_escalates_immediately() {
    # A genuinely empty AND settled board (the pre-gm-jbsrrr contract) must
    # still exit on the very first check, with no sleep — confirms the retry
    # loop doesn't turn a real "nothing to rerun" into a manufactured wait.
    local out
    out="$(run_rerun_failed_checks_case \
        FAKE_GH_RUN_IDS= \
        FAKE_GH_RUN_STATUSES=completed)"
    assert_branch "rerun-settled-empty-escalates-immediately" '^NO_RERUN$' "$out"
}

test_rerun_reads_sha_fresh_on_each_poll() {
    # gm-1vci5a refinement: rerun_failed_checks must not cache the head SHA
    # from function entry across its whole settle-retry loop. mpr's own
    # fix-executor can push a new commit mid-wait (measured on
    # gastownhall/gascity#5559: a new head landed 5s after a rerun trigger),
    # and polling the stale SHA for the rest of CI_RERUN_SETTLE_TIMEOUT would
    # silently wait out the budget against a commit nothing is testing
    # anymore.
    #
    # Bypasses run_rerun_failed_checks_case (which only surfaces RERAN/
    # NO_RERUN) because the outcome can't distinguish "matched using the old
    # SHA" from "matched using the new one" — fake-gh's actions/runs response
    # ignores the actual head_sha= query-string value. The invocation log is
    # the only place that distinction is visible, so this test drives the
    # subshell directly, the same way test_flake_rerun_log_appended does.
    local bin_dir
    bin_dir="$(with_fake_gh)"
    (
        set +e
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$bin_dir/_gh.log"; : > "$FAKE_GH_LOG"
        export FAKE_GH_SHA_SEQ="old-sha,new-sha"
        export FAKE_GH_RUN_IDS=
        export FAKE_GH_RUN_STATUSES=in_progress
        export REPO_FULL="test-owner/test-repo"
        export PR_NUMBER=9999
        export CI_RERUN_SETTLE_TIMEOUT=2 CI_POLL_INTERVAL=1
        . "$PACK_DIR/scripts/ci-gate-lib.sh"
        rerun_failed_checks
    ) >/dev/null 2>&1
    local log="$bin_dir/_gh.log"
    if [[ ! -f "$log" ]]; then
        record_fail "rerun-reads-sha-fresh-on-each-poll" "expected $log to exist"
        return
    fi
    if ! grep -q 'head_sha=new-sha' "$log"; then
        record_fail "rerun-reads-sha-fresh-on-each-poll" "no actions/runs query used the post-push SHA; got: $(cat "$log")"
        return
    fi
    record_pass "rerun-reads-sha-fresh-on-each-poll"
}

# ---------------- flake-rerun budget (gm-azd1ly) ----------------
#
# When synthesis confidence is "high" AND the failing check matches the
# repo's known-flake allowlist (or has ≥75% sibling shards green), the
# ci-gate uses the per-repo flake_rerun_budget instead of 1.

test_flake_budget_known_flake_succeeds_on_attempt_3() {
    # confidence=high, budget=3, known-flake prefix matches the failing check name.
    # CI state sequence: fail, fail, fail, pass → publishes on attempt 3.
    local out
    out="$(run_case flake-known-3 failing true false fix-merge high 3 '["cmd/gc process / shard"]' \
        FAKE_GH_CI_STATE_SEQ=failing,failing,failing,passing \
        FAKE_GH_RUN_IDS=42 \
        FAKE_GH_CHECK_RUNS=$'cmd/gc process / shard 1 of 12\tfailure\ncmd/gc process / shard 2 of 12\tsuccess')"
    assert_branch "flake-budget-known-flake-3-attempts-then-publish" '^PUBLISH$' "$out"
}

test_flake_budget_not_eligible_low_confidence_stays_at_1() {
    # confidence=medium → not eligible even with known-flake match → budget=1.
    # CI fail,fail → escalates after 1 rerun.
    local out
    out="$(run_case flake-low-conf failing true false fix-merge medium 3 '["cmd/gc process / shard"]' \
        FAKE_GH_CI_STATE_SEQ=failing,failing,failing,passing \
        FAKE_GH_RUN_IDS=42 \
        FAKE_GH_CHECK_RUNS=$'cmd/gc process / shard 1 of 12\tfailure')"
    assert_branch "flake-budget-low-confidence-not-eligible" '^ESCALATE:.*after 1 rerun' "$out"
}

test_flake_budget_known_flake_exhausts_then_escalates() {
    # confidence=high, budget=3, known-flake match.
    # CI state never recovers — escalate after 3 reruns.
    local out
    out="$(run_case flake-exhaust failing true false fix-merge high 3 '["cmd/gc process / shard"]' \
        FAKE_GH_CI_STATE_SEQ=failing,failing,failing,failing,failing \
        FAKE_GH_RUN_IDS=42 \
        FAKE_GH_CHECK_RUNS=$'cmd/gc process / shard 1 of 12\tfailure')"
    assert_branch "flake-budget-exhausted-3-reruns" '^ESCALATE:.*after 3 rerun' "$out"
}

test_flake_budget_sibling_shard_heuristic() {
    # confidence=high, no known-flake prefix, but the failing check has
    # 3 of 4 sibling shards green → ≥75% green → eligible. Budget=3.
    # Pass on second attempt to assert we got past the legacy budget=1.
    local out
    out="$(run_case sibling-shard failing true false fix-merge high 3 '[]' \
        FAKE_GH_CI_STATE_SEQ=failing,failing,passing \
        FAKE_GH_RUN_IDS=42 \
        FAKE_GH_CHECK_RUNS=$'Integration / packages (1-of-4)\tfailure\nIntegration / packages (2-of-4)\tsuccess\nIntegration / packages (3-of-4)\tsuccess\nIntegration / packages (4-of-4)\tsuccess')"
    assert_branch "flake-budget-sibling-shard-eligible" '^PUBLISH$' "$out"
}

test_flake_budget_no_eligibility_signal() {
    # confidence=high, no known-flake prefix, single non-sharded failing
    # check (so no sibling shard signal). Budget stays at 1.
    local out
    out="$(run_case no-flake-signal failing true false fix-merge high 3 '[]' \
        FAKE_GH_CI_STATE_SEQ=failing,failing,failing \
        FAKE_GH_RUN_IDS=42 \
        FAKE_GH_CHECK_RUNS=$'Lint\tfailure\nBuild\tsuccess')"
    assert_branch "flake-budget-no-eligibility-signal" '^ESCALATE:.*after 1 rerun' "$out"
}

test_flake_rerun_log_appended() {
    # Verify flake-rerun-log.jsonl is written with one line per attempt.
    local run_dir bin_dir
    run_dir="$(make_run_dir_with_synth failing true high 3 '["cmd/gc process / shard"]')"
    bin_dir="$(with_fake_gh)"
    (
        set +e
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$run_dir/_gh.log"; : > "$FAKE_GH_LOG"
        # 4 values, not 3: gm-qq561t's mpr_sa_all_failures_exempt check fires
        # once between the initial classify and the rerun loop and consumes
        # one rollup fetch of its own (to read failing-check names) before
        # falling through as not-exempt ("build" is undeclared) — so the
        # eventual "passing" must sit one slot later than a bare
        # classify-then-poll-per-attempt cadence would suggest.
        export FAKE_GH_CI_STATE_SEQ=failing,failing,failing,passing
        export FAKE_GH_RUN_IDS=42
        export FAKE_GH_CHECK_RUNS=$'cmd/gc process / shard 1 of 12\tfailure'
        export REPO_FULL="test-owner/test-repo"
        export PR_NUMBER=9999
        export RUN_DIR="$run_dir"
        export CATEGORY="fix-merge"
        export NO_MERGE="false"
        export CI_WAIT_TIMEOUT=2 CI_RERUN_TIMEOUT=2 CI_POLL_INTERVAL=1
        publish() { :; }
        escalate_to_human_hold() { :; }
        mpr_merge_block_path() { :; }; mpr_merge_block_active() { return 1; }
        mpr_arch_hold_path() { :; }; mpr_arch_hold_active() { return 1; }
        . "$PACK_DIR/scripts/ci-gate-lib.sh"
        attempt_merge_with_ci_gate >/dev/null 2>&1
    )
    local log="$run_dir/flake-rerun-log.jsonl"
    if [[ ! -f "$log" ]]; then
        record_fail "flake-rerun-log-appended" "expected $log to exist"
        return
    fi
    local lines
    lines="$(wc -l < "$log" | tr -d ' ')"
    if [[ "$lines" -lt 2 ]]; then
        record_fail "flake-rerun-log-appended" "expected ≥2 log lines, got $lines"
        return
    fi
    if ! grep -q '"attempt":1' "$log" || ! grep -q '"attempt":2' "$log"; then
        record_fail "flake-rerun-log-appended" "missing attempt 1 and/or 2 entries"
        return
    fi
    record_pass "flake-rerun-log-appended"
}

# ---------------- merge-block re-assertion quotes the ORIGIN cause (gm-givwkh) ----------------
# Every other scenario in this file stubs mpr_merge_block_active() to return 1,
# so the "marker already active" branch of attempt_merge_with_ci_gate has never
# actually been invoked here. This test sources the REAL hold-notice-lib.sh,
# pre-seeds a marker whose .reason/.reason_code have already been overwritten by
# a prior re-assertion (normal/expected), and proves the gate's re-assertion
# quotes the FROZEN origin_reason/origin_code — not that stale latest text —
# when it calls escalate_to_human_hold.
test_merge_block_active_reasserts_origin_cause() {
    local run_dir art_root marker out
    run_dir="$(make_run_dir_with_synth passing true)"
    art_root="$(mpr_test_tmpdir artifacts)"
    # shellcheck source=../scripts/hold-notice-lib.sh
    . "$PACK_DIR/scripts/hold-notice-lib.sh"
    marker="$(mpr_merge_block_path "$art_root" test-owner test-repo 9999)"
    # First set: the TRUE original cause.
    mpr_merge_block_set "$marker" abc111 "ORIGIN-CAUSE-MARKER scope/bundling concern" origin-marker-code
    # A later re-assertion overwrites .reason/.reason_code with different, unrelated
    # derived text (exactly what a real re-check does) — must NOT be what's quoted.
    mpr_merge_block_set "$marker" abc111 "LATEST-STALE-TEXT unrelated wrapper" latest-stale-code

    out="$(
        set +e
        export ARTIFACT_ROOT="$art_root"
        export REPO_FULL="test-owner/test-repo"
        export PR_NUMBER=9999
        export RUN_DIR="$run_dir"
        export CATEGORY="auto-merge"
        export NO_MERGE="false"
        publish() { echo "PUBLISH"; }
        escalate_to_human_hold() { printf 'MSG=%s\nCODE=%s\n' "$1" "$3"; }
        . "$PACK_DIR/scripts/hold-notice-lib.sh"
        . "$PACK_DIR/scripts/ci-gate-lib.sh"
        attempt_merge_with_ci_gate
    )"

    if grep -q 'ORIGIN-CAUSE-MARKER' <<<"$out" \
       && ! grep -q 'LATEST-STALE-TEXT' <<<"$out" \
       && grep -q '^CODE=origin-marker-code$' <<<"$out"; then
        record_pass "merge-block-active-reasserts-origin-cause"
    else
        record_fail "merge-block-active-reasserts-origin-cause" "got: $out"
    fi
}

# gm-3yl88u: structurally-identical defect, arch-hold branch — the re-assertion
# must quote the marker's real summary/metric_ids instead of a hardcoded
# generic "architectural-significance hold stands" message. Unlike the
# merge-block marker, arch-hold's summary needs no origin-freeze (it is never
# self-referentially overwritten — see hold-notice-lib.sh), so a single _set
# is enough to prove the re-assertion reads the real marker.
test_arch_hold_active_reasserts_summary() {
    local run_dir art_root marker out
    run_dir="$(make_run_dir_with_synth passing true)"
    art_root="$(mpr_test_tmpdir artifacts)"
    # shellcheck source=../scripts/hold-notice-lib.sh
    . "$PACK_DIR/scripts/hold-notice-lib.sh"
    marker="$(mpr_arch_hold_path "$art_root" test-owner test-repo 9999)"
    mpr_arch_hold_set "$marker" abc111 "M3 subprocess-baseline-grew (scope=all)" "M3"

    out="$(
        set +e
        export ARTIFACT_ROOT="$art_root"
        export REPO_FULL="test-owner/test-repo"
        export PR_NUMBER=9999
        export RUN_DIR="$run_dir"
        export CATEGORY="auto-merge"
        export NO_MERGE="false"
        publish() { echo "PUBLISH"; }
        escalate_to_human_hold() { printf 'MSG=%s\nCODE=%s\n' "$1" "${3:-}"; }
        . "$PACK_DIR/scripts/hold-notice-lib.sh"
        . "$PACK_DIR/scripts/ci-gate-lib.sh"
        attempt_merge_with_ci_gate
    )"

    if grep -qF 'M3 subprocess-baseline-grew (scope=all)' <<<"$out" \
       && grep -qF '[M3]' <<<"$out"; then
        record_pass "arch-hold-active-reasserts-summary"
    else
        record_fail "arch-hold-active-reasserts-summary" "got: $out"
    fi
}

# ---------------- CI pending cases ----------------

test_pending_then_green() {
    local out
    out="$(run_case pend-then-green passing true false fix-merge \
        FAKE_GH_CI_STATE_SEQ=pending,passing)"
    assert_branch "ci-pending-then-green-publishes" '^PUBLISH$' "$out"
}

test_pending_persists_auto_merges() {
    # All polls return pending → wait loop exhausts → hand off to GitHub native
    # auto-merge (publish), NOT human-hold (operator decision, bead gm-24k8).
    local out
    out="$(run_case pend-stuck passing true false fix-merge \
        FAKE_GH_CI_STATE=pending)"
    assert_branch "ci-pending-stuck-auto-merges" '^PUBLISH$' "$out"
}

test_unknown_transient_then_green() {
    # A transient "unknown" (GitHub settling re-queued runs) must be polled
    # through, not treated as terminal: unknown then passing → publish.
    local out
    out="$(run_case unknown-then-green passing true false fix-merge \
        FAKE_GH_CI_STATE_SEQ=unknown,passing)"
    assert_branch "ci-unknown-transient-then-green-publishes" '^PUBLISH$' "$out"
}

test_unknown_persists_auto_merges() {
    # Persistent "unknown" (never resolves to a verdict) → hand off to GitHub
    # native auto-merge (publish), NOT human-hold (bead gm-24k8).
    local out
    out="$(run_case unknown-stuck passing true false fix-merge \
        FAKE_GH_CI_STATE=unknown)"
    assert_branch "ci-unknown-stuck-auto-merges" '^PUBLISH$' "$out"
}

test_no_merge_flag
test_auto_merge_disabled
test_non_merge_category
test_green_publishes
test_no_checks_publishes
test_failing_without_preclassification
test_failing_preclassified_no_runs_to_rerun
test_failing_preclassified_rerun_then_green
test_failing_preclassified_rerun_still_red
test_failing_unsettled_synth_no_runs_to_rerun
test_failing_unsettled_synth_rerun_then_green
test_failing_unsettled_synth_rerun_still_red
test_failing_settled_synth_still_escalates_as_regression
test_classify_downgrades_passing_when_runs_unsettled
test_classify_downgrades_failing_when_runs_unsettled
test_classify_trusts_passing_when_runs_settled
test_classify_trusts_passing_when_no_runs_reported
test_classify_downgrades_to_unknown_when_settledness_check_fails
test_unsettled_runs_fall_through_to_auto_merge
test_rerun_waits_for_unsettled_board_then_finds_run
test_rerun_times_out_when_board_never_settles
test_rerun_settled_and_empty_escalates_immediately
test_rerun_reads_sha_fresh_on_each_poll
test_flake_budget_known_flake_succeeds_on_attempt_3
test_flake_budget_not_eligible_low_confidence_stays_at_1
test_flake_budget_known_flake_exhausts_then_escalates
test_flake_budget_sibling_shard_heuristic
test_flake_budget_no_eligibility_signal
test_flake_rerun_log_appended
test_merge_block_active_reasserts_origin_cause
test_arch_hold_active_reasserts_summary
test_pending_then_green
test_pending_persists_auto_merges
test_unknown_transient_then_green
test_unknown_persists_auto_merges

# Static guard (verifier degraded-ensemble fix, gm-24k8 sibling): a both-ERRORED
# verifier ensemble must emit a non-blocking "degraded" and the fix-merge caller
# must route it to publish (not human-hold). Source-level assertion on run-pr.sh.
RUN_PR_SRC="$PACK_DIR/commands/run-pr.sh"
if [[ "$(grep -cF 'combined="degraded"' "$RUN_PR_SRC")" -ge 1 && "$(grep -cF 'clean|concern|degraded)' "$RUN_PR_SRC")" -ge 3 ]]; then
    record_pass "verifier/degraded-ensemble-not-block (both-errored proceeds, not human-hold)"
else
    record_fail "verifier/degraded-ensemble-not-block" "run_verifier must emit combined=degraded on a both-errored ensemble AND all 3 verify-case branches must route clean|concern|degraded"
fi

echo "[test-ci-gate] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
