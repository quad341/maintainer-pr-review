#!/usr/bin/env bash
#
# test-gate-state-loop-death-retry.sh — gm-o1h8jv: the gate-state-loop path
# (GC_MPR_GATE_STATE_LOOP=1) had the same zero-diagnostics/no-retry gap
# gm-x6r19t already closed on the default run_fix_executor path: a model-call
# death inside gsl_run_executor reached mayor as bare text, with no exit
# code/stderr tail recorded and no automatic retry before escalating.
#
# THE FIX, mirrored from gm-x6r19t
# ---------------------------------
# gsl_run_executor's original body (build prompt, run model, stage/commit) was
# renamed to gsl_run_once (2nd param: gsl_attempt, default 1) and
# gsl_run_executor became a thin retry wrapper around it, structurally
# identical to run_fix_executor/mpr_fx_run_once. Only ONE retry-eligible
# status exists on this path -- "model_failed" -- because gsl_prepare_clone
# (the clone step) runs ONCE, up-front, OUTSIDE this function, on a PERSISTENT
# clone reused across the whole gate-state loop; there is no clone_failed
# equivalent reachable from inside gsl_run_once at all. A model-call death
# happens strictly before any git-mutating step, so retrying it can never
# double-commit or double-push. This file does NOT re-test:
#   - mpr_fx_classify_exit_status / mpr_fx_record_death / mpr_fx_infra_hold_reason
#     themselves: fully generic, untouched by this bead, and already proved
#     correct (UNIT + INTEGRATION) by test-fix-executor-death-retry.sh.
#   - the B5b/B8b guard-refusal-returns-1 assertions on gsl_run_once's body:
#     those live in test-nested-repo-guard.sh / test-agent-config-guard.sh
#     and were repointed from gsl_run_executor to gsl_run_once as part of
#     this same bead.
#   - test-gate-state-loop.sh's own run_gate_state_loop tests: that file fully
#     stubs gsl_run_executor by name and never touches its real body, so the
#     rename inside it is invisible there and required no changes.
#
# Three layers:
#   UNIT     — gsl_run_executor's retry wrapper (gsl_run_once STUBBED to
#              simulate each attempt's outcome, exactly like
#              test-fix-executor-death-retry.sh's run_fix_executor unit tests).
#   CONTRACT — static wiring: exactly the two named gate-loop escalation sites
#              are wrapped with mpr_fx_infra_hold_reason; the gate-loop's own
#              push_failed/oversized-input sites (2 each -- no-gates fallback
#              + main iteration) stay unwrapped; gsl_run_once writes
#              gsl-executor.json and calls mpr_fx_quarantine_dead_report with
#              the real numeric attempt at exactly one site.
#   POLICY   — regression guards: the original `if ! ( subshell )` exit-code-
#              loss bug (fixed as part of this bead) does not reappear, and
#              only the model-call-death site inside gsl_run_once calls
#              mpr_fx_record_death -- the other four return-1 sites
#              (unresolved conflict markers, both mpr_unstage_* refusals, the
#              orchestrator's own commit failing) are real outcomes a bare
#              retry cannot fix and must stay un-retried.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() {
    # assert_eq <name> <expected> <actual>
    if [[ "$3" == "$2" ]]; then record_pass "$1"
    else record_fail "$1" "want '$2' got '$3'"; fi
}

extract_gsl_run_executor() { awk '/^gsl_run_executor\(\) \{/,/^\}$/' "$RUN_PR"; }
extract_gsl_run_once() { awk '/^gsl_run_once\(\) \{/,/^\}$/' "$RUN_PR"; }

# ===========================================================================
# UNIT — gsl_run_executor: the retry wrapper. gsl_run_once is STUBBED to
# simulate each attempt's outcome without ever touching git/network/model.
# ===========================================================================

eval "$(extract_gsl_run_executor)"
if ! declare -F gsl_run_executor >/dev/null; then
    echo "FATAL: gsl_run_executor extraction failed — awk slice matched nothing in $RUN_PR" >&2
    exit 1
fi

ONCE_CALLS=""; ONCE_STATUS_1=""; ONCE_STATUS_2=""
gsl_run_once() {
    ONCE_CALLS="${ONCE_CALLS}[$1:$2]"
    local status
    if [[ "$2" -eq 1 ]]; then status="$ONCE_STATUS_1"; else status="$ONCE_STATUS_2"; fi
    if [[ "$status" == "ok" ]]; then
        rm -f "$RUN_DIR/gsl-executor.json"
        return 0
    fi
    if [[ "$status" == "model_failed" ]]; then
        jq -n '{status:"model_failed"}' > "$RUN_DIR/gsl-executor.json"
    else
        # Non-model-call failure (e.g. unresolved conflict markers, a guard
        # refusal): no status file at all, exactly like the real function.
        rm -f "$RUN_DIR/gsl-executor.json"
    fi
    return 1
}

reset_wrapper_unit() {
    ONCE_CALLS=""; ONCE_STATUS_1=""; ONCE_STATUS_2=""
    RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gc-gslwrap-test.XXXXXX")"
}
cleanup_wrapper_unit() { rm -rf "$RUN_DIR"; }

test_wrapper_first_attempt_success_no_retry() {
    reset_wrapper_unit
    ONCE_STATUS_1="ok"
    local rc=0
    gsl_run_executor "/fake/fail-set.txt" || rc=$?
    assert_eq "wrapper/success-rc-0" "0" "$rc"
    assert_eq "wrapper/success-calls-attempt-1-only" "[/fake/fail-set.txt:1]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

test_wrapper_retries_once_on_model_failed_then_succeeds() {
    reset_wrapper_unit
    ONCE_STATUS_1="model_failed"; ONCE_STATUS_2="ok"
    local rc=0
    gsl_run_executor "" || rc=$?
    assert_eq "wrapper/retry-model-then-ok-rc-0" "0" "$rc"
    assert_eq "wrapper/retry-model-then-ok-calls-both-attempts" "[:1][:2]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

test_wrapper_exhausts_after_one_retry_when_still_model_failed() {
    reset_wrapper_unit
    ONCE_STATUS_1="model_failed"; ONCE_STATUS_2="model_failed"
    local rc=0
    gsl_run_executor "" || rc=$?
    assert_eq "wrapper/exhausted-retry-returns-attempt-2-rc" "1" "$rc"
    assert_eq "wrapper/exhausted-retry-calls-exactly-twice-not-thrice" "[:1][:2]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

test_wrapper_does_not_retry_non_model_call_failure() {
    # Simulates unresolved conflict markers / a guard refusal / commit failing
    # -- gsl_run_once returns 1 with NO gsl-executor.json written at all
    # (only the model-call-death site ever writes it). The wrapper must not
    # mistake this for a retry-eligible death.
    reset_wrapper_unit
    ONCE_STATUS_1="unresolved_conflicts"
    local rc=0
    gsl_run_executor "" || rc=$?
    assert_eq "wrapper/non-model-failure-no-retry-rc" "1" "$rc"
    assert_eq "wrapper/non-model-failure-no-retry-calls-once" "[:1]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

# ===========================================================================
# CONTRACT — static wiring in run-pr.sh.
# ===========================================================================

test_infra_hold_reason_wraps_exactly_the_two_gate_loop_sites() {
    if grep -qF 'mpr_fx_infra_hold_reason "gate-loop(no-gates): fix-executor model call failed (see fix-executor.stderr.txt)"' "$RUN_PR"; then
        record_pass "contract/no-gates-fallback-site-wrapped"
    else
        record_fail "contract/no-gates-fallback-site-wrapped" "call not found verbatim in gsl_no_gates_fallback"
    fi
    if grep -qF 'mpr_fx_infra_hold_reason "gate-loop: fix-executor model call failed at iteration $iter (see fix-executor.stderr.txt)"' "$RUN_PR"; then
        record_pass "contract/main-iteration-site-wrapped"
    else
        record_fail "contract/main-iteration-site-wrapped" "call not found verbatim in run_gate_state_loop"
    fi
}

test_infra_hold_reason_not_applied_to_gate_loop_out_of_scope_sites() {
    # The gate-loop's own push_failed (2: no-gates fallback + main iteration)
    # and oversized-input (2: same two callers) escalations use a literal
    # "oversized-input:"/"push_failed:" prefix directly, not the
    # FIX_EXECUTOR_TOO_LARGE_DETAIL variable the default path's equivalent
    # test already checks -- that check does not cover these sites, so this
    # is not a duplicate.
    local bad
    bad="$(grep -F '"push_failed:' "$RUN_PR" | grep -F 'mpr_fx_infra_hold_reason')"
    if [[ -z "$bad" ]]; then
        record_pass "contract/gate-loop-push-failed-sites-stay-unwrapped"
    else
        record_fail "contract/gate-loop-push-failed-sites-stay-unwrapped" "$bad"
    fi
    bad="$(grep -F '"oversized-input:' "$RUN_PR" | grep -F 'mpr_fx_infra_hold_reason')"
    if [[ -z "$bad" ]]; then
        record_pass "contract/gate-loop-oversized-input-sites-stay-unwrapped"
    else
        record_fail "contract/gate-loop-oversized-input-sites-stay-unwrapped" "$bad"
    fi
    local push_n oversized_n
    push_n="$(grep -cF '"push_failed:' "$RUN_PR")"
    oversized_n="$(grep -cF '"oversized-input:' "$RUN_PR")"
    assert_eq "contract/gate-loop-push-failed-site-count" "2" "$push_n"
    assert_eq "contract/gate-loop-oversized-input-site-count" "2" "$oversized_n"
}

test_gsl_run_once_writes_status_file_at_exactly_one_site() {
    local body n
    body="$(extract_gsl_run_once)"
    if [[ -z "$body" ]]; then
        record_fail "contract/gsl-run-once-extracted" "awk slice matched nothing"
        return
    fi
    n="$(grep -cF '> "$RUN_DIR/gsl-executor.json"' <<<"$body")"
    assert_eq "contract/gsl-executor-json-written-once" "1" "$n"
}

test_gsl_run_once_quarantines_with_real_attempt_not_literal_string() {
    # Regression guard: the pre-fix code passed the literal string "gate-loop"
    # here (no per-attempt counter was in scope yet). Post-fix it must be the
    # real numeric gsl_attempt, since mpr_fx_record_death's own downstream
    # `jq --argjson attempt` call requires a JSON-valid integer -- the
    # quarantine helper's ATTEMPT param is string-safe either way, but this
    # confirms the call site was actually updated, not left stale.
    if grep -qF 'mpr_fx_quarantine_dead_report "$RUN_DIR" "model_call" "$gsl_attempt"' "$RUN_PR"; then
        record_pass "contract/quarantine-uses-real-attempt-variable"
    else
        record_fail "contract/quarantine-uses-real-attempt-variable" "expected call not found verbatim"
    fi
    if grep -qF 'mpr_fx_quarantine_dead_report "$RUN_DIR" "model_call" "gate-loop"' "$RUN_PR"; then
        record_fail "contract/no-leftover-literal-gate-loop-tag" "old literal-string call site still present"
    else
        record_pass "contract/no-leftover-literal-gate-loop-tag"
    fi
}

# ===========================================================================
# POLICY — regression guards on gsl_run_once's internal shape.
# ===========================================================================

test_policy_exit_code_loss_bug_does_not_reappear() {
    # The original bug: `if ! ( cd "$GSL_CLONE" && mpr_timeout_reap ... ); then`
    # collapses mpr_timeout_reap's real exit code to a bare 0/1 inside the
    # then-branch before anything can classify or record it. Fixed by running
    # the subshell unnegated and capturing $? on the next line.
    if grep -qF 'if ! ( cd "$GSL_CLONE" && mpr_timeout_reap' "$RUN_PR"; then
        record_fail "policy/exit-code-loss-bug-absent" "the old negated-subshell pattern is back"
    else
        record_pass "policy/exit-code-loss-bug-absent"
    fi
    local body
    body="$(extract_gsl_run_once)"
    if grep -qF 'model_rc=$?' <<<"$body"; then
        record_pass "policy/model-rc-captured-directly"
    else
        record_fail "policy/model-rc-captured-directly" "model_rc=\$? not found in gsl_run_once"
    fi
}

test_policy_only_model_call_death_site_records_death() {
    # gsl_run_once has five return-1 sites: model-call death, unresolved
    # conflict markers, two mpr_unstage_* guard refusals, and the
    # orchestrator's own commit failing. Only the first is a death worth
    # recording/retrying -- the rest are real outcomes a retry cannot fix.
    # Comment-stripped: gsl_run_once's own explanatory comments legitimately
    # mention mpr_fx_record_death by name in prose (once, above the real
    # call), which a plain grep would double-count against the real call.
    local body n
    body="$(extract_gsl_run_once)"
    n="$(awk '
        function is_comment(l) { sub(/^[[:space:]]+/, "", l); return substr(l, 1, 1) == "#" }
        is_comment($0) { next }
        /mpr_fx_record_death/ { n++ }
        END { print n + 0 }
    ' <<<"$body")"
    assert_eq "policy/gsl-run-once-records-death-exactly-once" "1" "$n"
}

# --- run ----------------------------------------------------------------

echo "-- unit: gsl_run_executor retry wrapper (stubbed gsl_run_once) --"
test_wrapper_first_attempt_success_no_retry
test_wrapper_retries_once_on_model_failed_then_succeeds
test_wrapper_exhausts_after_one_retry_when_still_model_failed
test_wrapper_does_not_retry_non_model_call_failure

echo "-- contract: static wiring in run-pr.sh --"
test_infra_hold_reason_wraps_exactly_the_two_gate_loop_sites
test_infra_hold_reason_not_applied_to_gate_loop_out_of_scope_sites
test_gsl_run_once_writes_status_file_at_exactly_one_site
test_gsl_run_once_quarantines_with_real_attempt_not_literal_string

echo "-- policy: regression guards on gsl_run_once --"
test_policy_exit_code_loss_bug_does_not_reappear
test_policy_only_model_call_death_site_records_death

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
