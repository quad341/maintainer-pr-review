#!/usr/bin/env bash
#
# test-gate-state-loop.sh — control-flow tests for run_gate_state_loop, the
# gate-STATE fix loop wired into commands/run-pr.sh under GC_MPR_GATE_STATE_LOOP=1
# (bead gm-3fx1b2, Phase A). Plus static guards on the wiring.
#
# We slice run_gate_state_loop out of run-pr.sh (the same awk idiom
# test-rebase-resolve.sh uses) and STUB every gsl_* helper + escalate_to_human_hold
# + attempt_merge_with_ci_gate, so the loop's TERMINAL STATES are exercised with
# zero clones, models, gh, or network. Each gate / executor call pops a
# scripted outcome from per-scenario arrays.
#
# Asserts that the escalation is gate-STATE driven with TYPED holds — never an
# attempt count: green→merge, push_failed, verifier-blocked, named-blocker,
# stalled, gate-cap-hit, oversized-input, no-gates-fallback, prepare/model fail.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# Pull ONLY run_gate_state_loop into scope (helpers are stubbed below).
eval "$(awk '/^run_gate_state_loop\(\) \{/,/^\}$/' "$RUN_PR")"

# --- stub harness -------------------------------------------------------------
# Per-scenario script: GATE_GREEN/GATE_RUNNABLE/GATE_FAILSET arrays drive
# successive gsl_run_gates calls; EXEC_* arrays drive successive gsl_run_executor
# calls. HOLD captures the typed hold reason; OUTCOME captures MERGE/FALLBACK.
GATE_CALL=0; EXEC_CALL=0
HOLD=""; OUTCOME=""
PUSH_RC=0; VERIFY_VERDICT="clean"; PREP_RC=0
declare -a GATE_GREEN GATE_RUNNABLE GATE_FAILSET
declare -a EXEC_RC EXEC_COMMITTED EXEC_OVERSIZED EXEC_BLOCKER
EXEC_LAST_BLOCKER=""

reset_state() {
    # PR identity referenced by some loop hold messages.
    REPO_FULL="test-owner/test-repo"; PR_NUMBER=4242
    GATE_CALL=0; EXEC_CALL=0; HOLD=""; OUTCOME=""
    PUSH_RC=0; VERIFY_VERDICT="clean"; PREP_RC=0; EXEC_LAST_BLOCKER=""
    GATE_GREEN=(); GATE_RUNNABLE=(); GATE_FAILSET=()
    EXEC_RC=(); EXEC_COMMITTED=(); EXEC_OVERSIZED=(); EXEC_BLOCKER=()
    GSL_CLONE=""; GSL_OVERSIZED="0"; GSL_COMMITTED="false"
    GC_MPR_GATE_LOOP_CAP=6
    RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gc-gsl-test.XXXXXX")"
    mkdir -p "$RUN_DIR/gates"
}

gsl_prepare_clone() { GSL_CLONE=""; return "$PREP_RC"; }

gsl_run_gates() {
    local out="$1"; mkdir -p "$out"
    local i=$GATE_CALL; GATE_CALL=$((GATE_CALL + 1))
    local green="${GATE_GREEN[$i]:-1}"
    local runnable="${GATE_RUNNABLE[$i]:-true}"
    local fs="${GATE_FAILSET[$i]:-}"
    local fsj="[]"
    [[ -n "$fs" ]] && fsj="$(printf '%s' "$fs" | tr ',' '\n' | jq -R . | jq -sc .)"
    jq -n --arg r "$runnable" --argjson fs "$fsj" \
        '{runnable:($r=="true"), fail_set:$fs}' > "$out/gate-summary.json"
    printf '%s\n' "$fs" > "$out/fail-set.txt"
    [[ "$green" == "1" ]]
}

gsl_run_executor() {
    local i=$EXEC_CALL; EXEC_CALL=$((EXEC_CALL + 1))
    GSL_OVERSIZED="${EXEC_OVERSIZED[$i]:-0}"
    GSL_COMMITTED="${EXEC_COMMITTED[$i]:-true}"
    EXEC_LAST_BLOCKER="${EXEC_BLOCKER[$i]:-}"
    return "${EXEC_RC[$i]:-0}"
}

gsl_blocker_line() { printf '%s' "$EXEC_LAST_BLOCKER"; }
gsl_file_followups() { :; }
gsl_push() { return "$PUSH_RC"; }
gsl_verify() { printf '%s' "$VERIFY_VERDICT"; }
gsl_no_gates_fallback() { OUTCOME="FALLBACK"; }
escalate_to_human_hold() { HOLD="$1"; }
attempt_merge_with_ci_gate() { OUTCOME="MERGE"; }
# gm-o1h8jv: run_gate_state_loop's own body (extracted for real above) now
# wraps its model-call-death hold reason with mpr_fx_infra_hold_reason before
# calling the escalate_to_human_hold stub above. This file's isolation
# principle is zero clones/models/gh/network -- a passthrough stub (never
# consulting a death marker, since gsl_run_executor is itself stubbed and no
# marker is ever written here) keeps that, and is correct for what THIS file
# checks (hold TEXT PREFIX / control flow), not the helper's own infra-label
# logic -- that is proved for real against hold-notice-lib.sh in
# test-fix-executor-death-retry.sh's INTEGRATION layer and needn't be
# duplicated here.
mpr_fx_infra_hold_reason() { printf '%s' "$1"; }

# assert_hold <name> <prefix>   assert_outcome <name> <expected>
assert_hold() {
    if [[ "$HOLD" == "$2"* ]]; then record_pass "$1 (hold: ${HOLD:0:60})"
    else record_fail "$1" "want hold '$2…' got HOLD='$HOLD' OUTCOME='$OUTCOME'"; fi
    rm -rf "$RUN_DIR"
}
assert_outcome() {
    if [[ "$OUTCOME" == "$2" && -z "$HOLD" ]]; then record_pass "$1 (outcome: $OUTCOME)"
    else record_fail "$1" "want OUTCOME='$2' no-hold, got OUTCOME='$OUTCOME' HOLD='$HOLD'"; fi
    rm -rf "$RUN_DIR"
}

# --- scenarios ----------------------------------------------------------------

test_green_immediately_merges() {
    reset_state
    GATE_GREEN=(1 1); GATE_RUNNABLE=(true true); GATE_FAILSET=("" "")
    VERIFY_VERDICT="clean"
    run_gate_state_loop
    assert_outcome "green-immediately-merges" "MERGE"
}

test_green_push_fail_holds() {
    reset_state
    GATE_GREEN=(1 1); GATE_RUNNABLE=(true true); PUSH_RC=1
    run_gate_state_loop
    assert_hold "green-push-fail" "push_failed:"
}

test_green_verifier_block_holds() {
    reset_state
    GATE_GREEN=(1 1); GATE_RUNNABLE=(true true); PUSH_RC=0; VERIFY_VERDICT="block"
    run_gate_state_loop
    assert_hold "green-verifier-block" "verifier-blocked-after-green-gates"
}

test_red_then_fix_then_green_merges() {
    reset_state
    GATE_GREEN=(0 1 1); GATE_RUNNABLE=(true true true); GATE_FAILSET=("lint" "" "")
    EXEC_RC=(0); EXEC_COMMITTED=(true); EXEC_BLOCKER=(""); EXEC_OVERSIZED=(0)
    VERIFY_VERDICT="clean"
    run_gate_state_loop
    assert_outcome "red-then-fix-then-green-merges" "MERGE"
}

test_named_blocker_holds() {
    reset_state
    GATE_GREEN=(0); GATE_RUNNABLE=(true); GATE_FAILSET=("lint")
    EXEC_RC=(0); EXEC_BLOCKER=("need a product decision on the timeout default")
    run_gate_state_loop
    assert_hold "named-blocker" "named-blocker: need a product decision"
}

test_stalled_holds() {
    reset_state
    GATE_GREEN=(0 0); GATE_RUNNABLE=(true true); GATE_FAILSET=("lint" "lint")
    EXEC_RC=(0); EXEC_BLOCKER=("")
    run_gate_state_loop
    assert_hold "stalled" "stalled: gate 'lint'"
}

test_gate_cap_hit_holds() {
    reset_state
    GC_MPR_GATE_LOOP_CAP=2
    # Two red iterations with DIFFERENT fail sets (so the stall guard doesn't
    # fire), executor never blocks → cap backstop.
    GATE_GREEN=(0 0); GATE_RUNNABLE=(true true); GATE_FAILSET=("lint" "vet")
    EXEC_RC=(0 0); EXEC_BLOCKER=("" "")
    run_gate_state_loop
    assert_hold "gate-cap-hit" "gate-cap-hit:"
}

test_no_runnable_gates_falls_back() {
    reset_state
    GATE_GREEN=(1); GATE_RUNNABLE=(false); GATE_FAILSET=("")
    run_gate_state_loop
    assert_outcome "no-runnable-gates-fallback" "FALLBACK"
}

test_oversized_input_holds() {
    reset_state
    GATE_GREEN=(0); GATE_RUNNABLE=(true); GATE_FAILSET=("lint")
    EXEC_RC=(0); EXEC_OVERSIZED=(1)
    run_gate_state_loop
    assert_hold "oversized-input" "oversized-input:"
}

test_prepare_clone_fail_holds() {
    reset_state
    PREP_RC=1
    run_gate_state_loop
    assert_hold "prepare-clone-fail" "gate-loop: could not prepare checkout"
}

test_executor_model_fail_holds() {
    reset_state
    GATE_GREEN=(0); GATE_RUNNABLE=(true); GATE_FAILSET=("lint")
    EXEC_RC=(1)
    run_gate_state_loop
    assert_hold "executor-model-fail" "gate-loop: fix-executor model call failed"
}

# --- static guards on the wiring ----------------------------------------------

test_static_flag_gated_dispatch() {
    if grep -qE 'GC_MPR_GATE_STATE_LOOP.*==.*"1"' "$RUN_PR" \
       && grep -qE '^[[:space:]]*run_gate_state_loop$' "$RUN_PR"; then
        record_pass "static/flag-gated-dispatch (GC_MPR_GATE_STATE_LOOP guards run_gate_state_loop)"
    else
        record_fail "static/flag-gated-dispatch" "flag guard or run_gate_state_loop call not found"
    fi
}

test_static_lib_sourced() {
    if grep -qE '\. "\$PACK_DIR/scripts/gate-discovery-lib\.sh"' "$RUN_PR"; then
        record_pass "static/lib-sourced (gate-discovery-lib.sh sourced)"
    else
        record_fail "static/lib-sourced" "gate-discovery-lib.sh not sourced"
    fi
}

test_static_gsl_push_explicit_lease() {
    # gsl_push MUST use an explicit-lease force-push (same invariant as
    # run_fix_executor; never plain / bare-lease / --force).
    local body
    body="$(awk '/^gsl_push\(\) \{/,/^\}$/' "$RUN_PR")"
    if grep -qE 'git push --force-with-lease=[^|]*"HEAD:\$head_ref"' <<<"$body" \
       && ! grep -qE 'git push .*--force([^-]|$)' <<<"$(grep -v -- '--force-with-lease' <<<"$body")"; then
        record_pass "static/gsl-push-explicit-lease"
    else
        record_fail "static/gsl-push-explicit-lease" "gsl_push push is not an explicit --force-with-lease=<ref>:<sha>"
    fi
}

test_static_typed_holds_present() {
    local r missing=""
    for r in "named-blocker:" "stalled:" "gate-cap-hit:" "oversized-input:" "verifier-blocked-after-green-gates" "push_failed:"; do
        grep -qF "$r" "$RUN_PR" || missing="$missing $r"
    done
    if [[ -z "$missing" ]]; then
        record_pass "static/typed-holds-present (all typed hold reasons in source)"
    else
        record_fail "static/typed-holds-present" "missing:$missing"
    fi
}

test_static_addendum_referenced() {
    if grep -qF 'fix-executor-gate-addendum.txt' "$RUN_PR" \
       && [[ -f "$PACK_DIR/scripts/fix-executor-gate-addendum.txt" ]] \
       && grep -qF 'BLOCKER:' "$PACK_DIR/scripts/fix-executor-gate-addendum.txt"; then
        record_pass "static/addendum-referenced (gate addendum exists + wired + defines BLOCKER protocol)"
    else
        record_fail "static/addendum-referenced" "addendum missing, not referenced, or lacks BLOCKER protocol"
    fi
}

# ---------------------------------------------------------------------------
run_all() {
    test_green_immediately_merges
    test_green_push_fail_holds
    test_green_verifier_block_holds
    test_red_then_fix_then_green_merges
    test_named_blocker_holds
    test_stalled_holds
    test_gate_cap_hit_holds
    test_no_runnable_gates_falls_back
    test_oversized_input_holds
    test_prepare_clone_fail_holds
    test_executor_model_fail_holds

    test_static_flag_gated_dispatch
    test_static_lib_sourced
    test_static_gsl_push_explicit_lease
    test_static_typed_holds_present
    test_static_addendum_referenced
}

run_all
echo
echo "gate-state-loop tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
