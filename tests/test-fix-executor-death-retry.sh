#!/usr/bin/env bash
#
# test-fix-executor-death-retry.sh — gm-x6r19t: executor-failure holds carry
# zero diagnostics and never retry.
#
# THE GAP THIS CLOSES
# --------------------
# A fix-executor death used to reach mayor as bare text: "executor failed and
# deep-review could not produce a recovery plan." Two banked incidents (PR
# #4812, run 20260807T080310Z; PR #5122, run 20260813T100715Z) both died
# silently mid-run with no error recorded, and in both cases the only ruling
# mayor could make was "run it again" — the retry alone fixed both. This bead
# is three asks: (a) capture exit code/signal + last phase + stderr tail at
# the moment of death and surface them in the hold's own tracking-bead body;
# (b) retry the executor once, automatically, before ever minting a human
# hold, when the death is infra-shaped; (c) label a hold that survives the
# retry as `infra-failure: ...`, distinct from OUR FIXUP UNVERIFIED / ambiguous.
#
# Four layers:
#   UNIT        — mpr_fx_classify_exit_status (pure), mpr_fx_record_death
#                 (mpr_fx_death_path/mpr_fx_death_record STUBBED — their own
#                 contract is proved for real below), and run_fix_executor's
#                 retry wrapper (mpr_fx_run_once STUBBED to simulate each
#                 attempt's outcome with no clone/model/network involved).
#   INTEGRATION — mpr_fx_infra_hold_reason driven against the REAL
#                 hold-notice-lib.sh marker functions (sourced for real, not
#                 stubbed): proves the two files actually agree on the
#                 marker's path and shape, not just that each mocks the other
#                 correctly.
#   CONTRACT    — static wiring: every phase gets its own marker write, both
#                 push call sites carry their own "push" phase marker, all 5
#                 (and only 5) executor-failure hold reasons file-wide are
#                 wrapped with mpr_fx_infra_hold_reason — 3 on this bead's own
#                 run_fix_executor/mpr_fx_run_once path plus 2 more gm-o1h8jv
#                 later added on the gate-state-loop path (push_failed/
#                 oversized-input stay unwrapped on both paths — different
#                 failure shapes, already handled) — and the model-exit-code
#                 subshell relay file matches at both the write and read end.
#   POLICY      — cross-checked against the real case-dispatch source: only
#                 the genuinely zero-diagnostics branches (model_failed, the
#                 unnamed-exit catch-all, plus the pre-dispatch clone site)
#                 call mpr_fx_record_death; unresolved_conflicts/
#                 commit_failed/push_failed/no_changes/applied/
#                 plan_complete_no_edits don't (already self-explanatory or
#                 already have their own richer, separate diagnostics) — and
#                 only clone_failed/model_failed are retry-eligible.
#
# NOTE ON SOURCING ORDER: the UNIT section for mpr_fx_record_death stubs
# mpr_fx_death_path/mpr_fx_death_record and runs its tests INLINE, before
# hold-notice-lib.sh is ever sourced for real — sourcing it later (for
# INTEGRATION) rebinds those two names permanently for the rest of this
# script, so the stubbed tests must complete first or they'd silently start
# hitting the real filesystem-backed implementation instead of the stub.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
HOLD_LIB="$PACK_DIR/scripts/hold-notice-lib.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() {
    # assert_eq <name> <expected> <actual>
    if [[ "$3" == "$2" ]]; then record_pass "$1"
    else record_fail "$1" "want '$2' got '$3'"; fi
}

# ===========================================================================
# UNIT — mpr_fx_classify_exit_status: pure function, no side effects.
# ===========================================================================

eval "$(awk '/^mpr_fx_classify_exit_status\(\) \{/,/^\}$/' "$RUN_PR")"
if ! declare -F mpr_fx_classify_exit_status >/dev/null; then
    echo "FATAL: mpr_fx_classify_exit_status extraction failed — awk slice matched nothing in $RUN_PR" >&2
    exit 1
fi

test_classify_timeout() { assert_eq "classify/124-is-timeout" "timeout" "$(mpr_fx_classify_exit_status 124)"; }
test_classify_signal_9() { assert_eq "classify/137-is-signal-9" "signal:9" "$(mpr_fx_classify_exit_status 137)"; }
test_classify_signal_1() { assert_eq "classify/129-is-signal-1" "signal:1" "$(mpr_fx_classify_exit_status 129)"; }
test_classify_plain_exit() { assert_eq "classify/1-is-exit-1" "exit:1" "$(mpr_fx_classify_exit_status 1)"; }
test_classify_zero() { assert_eq "classify/0-is-exit-0" "exit:0" "$(mpr_fx_classify_exit_status 0)"; }
test_classify_128_boundary() {
    # 128 itself is NOT "signal:0" -- the code is `-gt 128`, so exactly 128
    # (a plain exit code that happens to collide with the signal band's
    # floor) stays a plain exit, and only 129+ maps to signal:N.
    assert_eq "classify/128-boundary-is-plain-exit-not-signal" "exit:128" "$(mpr_fx_classify_exit_status 128)"
}
test_classify_non_numeric() { assert_eq "classify/non-numeric-is-unknown" "exit:unknown" "$(mpr_fx_classify_exit_status abc)"; }
test_classify_empty() { assert_eq "classify/empty-defaults-unknown" "exit:unknown" "$(mpr_fx_classify_exit_status "")"; }

# ===========================================================================
# UNIT — mpr_fx_record_death: classify + tail stderr + upsert onto the
# marker. mpr_fx_death_path/mpr_fx_death_record are STUBBED here so this
# isolates only what mpr_fx_record_death itself owns: reading RUN_DIR's
# metadata.json for the head, tailing+truncating stderr, and calling through
# with the classified code. Run INLINE (see header note) before the real
# hold-notice-lib.sh is sourced below.
# ===========================================================================

eval "$(awk '/^mpr_fx_record_death\(\) \{/,/^\}$/' "$RUN_PR")"
if ! declare -F mpr_fx_record_death >/dev/null; then
    echo "FATAL: mpr_fx_record_death extraction failed — awk slice matched nothing in $RUN_PR" >&2
    exit 1
fi

DEATH_PATH_CALLS_FILE=""; DEATH_RECORD_CALLS=0; DEATH_RECORD_ARGS=()
# mpr_fx_death_path is invoked as `marker="$(mpr_fx_death_path ...)"` inside
# the real mpr_fx_record_death -- that `$(...)` runs this stub in a
# subshell, so a plain global-variable accumulator would be silently
# discarded when the subshell exits (only stdout survives). Spy via a file
# instead. mpr_fx_death_record, by contrast, is called plainly (no command
# substitution), so a global array spy works fine for it.
mpr_fx_death_path() { echo "$1|$2|$3|$4" >> "$DEATH_PATH_CALLS_FILE"; echo "/fake/marker/path.json"; }
mpr_fx_death_record() { DEATH_RECORD_CALLS=$((DEATH_RECORD_CALLS + 1)); DEATH_RECORD_ARGS=("$@"); }

reset_record_death_unit() {
    DEATH_RECORD_CALLS=0; DEATH_RECORD_ARGS=()
    RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gc-fxdeath-test.XXXXXX")"
    # run-all.sh exports ARTIFACT_ROOT (test-isolation root) for the whole
    # suite; unset it locally so this test hermetically exercises
    # mpr_fx_record_death's own "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}"
    # fallback regardless of what the outer runner happens to export.
    unset ARTIFACT_ROOT
    DEATH_PATH_CALLS_FILE="$RUN_DIR/.death-path-calls"
    : > "$DEATH_PATH_CALLS_FILE"
    REPO_FULL="acme/widgets"; PR_NUMBER="42"
    echo '{"headRefOid":"deadbeef01"}' > "$RUN_DIR/metadata.json"
}
cleanup_record_death_unit() { rm -rf "$RUN_DIR"; }

test_record_death_classifies_tails_and_relays_head() {
    reset_record_death_unit
    local sf="$RUN_DIR/stderr.txt"
    printf 'line1\nline2\nfatal: could not read from remote\n' > "$sf"
    mpr_fx_record_death 1 "clone" "clone_failed" 128 "$sf"
    assert_eq "record-death/calls-death-record-exactly-once" "1" "$DEATH_RECORD_CALLS"
    assert_eq "record-death/death-path-called-with-root-owner-repo-pr" \
        ".gc/maintainer-pr-review|acme|widgets|42" "$(cat "$DEATH_PATH_CALLS_FILE")"
    assert_eq "record-death/marker-arg" "/fake/marker/path.json" "${DEATH_RECORD_ARGS[0]}"
    assert_eq "record-death/head-arg-from-metadata" "deadbeef01" "${DEATH_RECORD_ARGS[1]}"
    assert_eq "record-death/attempt-arg" "1" "${DEATH_RECORD_ARGS[2]}"
    assert_eq "record-death/phase-arg" "clone" "${DEATH_RECORD_ARGS[3]}"
    assert_eq "record-death/status-arg" "clone_failed" "${DEATH_RECORD_ARGS[4]}"
    assert_eq "record-death/class-arg-classified" "exit:128" "${DEATH_RECORD_ARGS[5]}"
    if [[ "${DEATH_RECORD_ARGS[6]}" == *"fatal: could not read from remote"* ]]; then
        record_pass "record-death/stderr-tail-included"
    else
        record_fail "record-death/stderr-tail-included" "${DEATH_RECORD_ARGS[6]}"
    fi
    cleanup_record_death_unit
}

test_record_death_missing_stderr_file_is_empty_tail_not_error() {
    reset_record_death_unit
    mpr_fx_record_death 2 "model_call" "model_failed" 124 "/nonexistent/path/does-not-exist"
    assert_eq "record-death/missing-stderr-file-empty-tail" "" "${DEATH_RECORD_ARGS[6]}"
    assert_eq "record-death/missing-stderr-file-still-classifies" "timeout" "${DEATH_RECORD_ARGS[5]}"
    cleanup_record_death_unit
}

test_record_death_truncates_long_stderr_to_500_chars() {
    reset_record_death_unit
    local sf="$RUN_DIR/stderr.txt"
    yes "x" | head -c 2000 | tr -d '\n' > "$sf"
    printf '\n' >> "$sf"
    mpr_fx_record_death 1 "clone" "clone_failed" 1 "$sf"
    local len="${#DEATH_RECORD_ARGS[6]}"
    if [[ "$len" -le 500 ]]; then
        record_pass "record-death/stderr-tail-capped-at-500-chars"
    else
        record_fail "record-death/stderr-tail-capped-at-500-chars" "length=$len"
    fi
    cleanup_record_death_unit
}

test_record_death_always_returns_0_even_on_read_failure() {
    reset_record_death_unit
    # No metadata.json at all -- jq fails, `|| echo ""` catches it. Called
    # from a death path that must still run its own cleanup/return
    # afterward, so a read failure here must never propagate nonzero.
    rm -f "$RUN_DIR/metadata.json"
    local rc=0
    mpr_fx_record_death 1 "clone" "clone_failed" 1 "" || rc=$?
    assert_eq "record-death/always-returns-0" "0" "$rc"
    cleanup_record_death_unit
}

echo "-- unit: mpr_fx_record_death (stubbed marker calls) --"
test_record_death_classifies_tails_and_relays_head
test_record_death_missing_stderr_file_is_empty_tail_not_error
test_record_death_truncates_long_stderr_to_500_chars
test_record_death_always_returns_0_even_on_read_failure

# ===========================================================================
# Load the REAL hold-notice-lib.sh from here on — this permanently rebinds
# mpr_fx_death_path/mpr_fx_death_record away from the stubs above, which is
# exactly why the stubbed tests just ran inline instead of being deferred.
# ===========================================================================

# shellcheck source=../scripts/hold-notice-lib.sh disable=SC1091
. "$HOLD_LIB"

# gm-1mnbf1: mpr_fx_infra_hold_reason's awk-sliced extraction below now also
# calls mpr_model_cap_signature/mpr_model_auth_signature (deep-review's own
# infra-signature check) -- both live in review-failure-lib.sh, side-effect
# free like hold-notice-lib.sh above, so fully sourced rather than sliced.
# shellcheck source=../scripts/review-failure-lib.sh disable=SC1091
. "$PACK_DIR/scripts/review-failure-lib.sh"

# ===========================================================================
# UNIT — run_fix_executor: the retry wrapper. mpr_fx_run_once is STUBBED to
# simulate each attempt's outcome without ever touching git/network/model.
# ===========================================================================

eval "$(awk '/^run_fix_executor\(\) \{/,/^\}$/' "$RUN_PR")"
if ! declare -F run_fix_executor >/dev/null; then
    echo "FATAL: run_fix_executor extraction failed — awk slice matched nothing in $RUN_PR" >&2
    exit 1
fi

ONCE_CALLS=""; ONCE_STATUS_1=""; ONCE_STATUS_2=""
mpr_fx_run_once() {
    ONCE_CALLS="${ONCE_CALLS}[$1]"
    local status
    if [[ "$1" -eq 1 ]]; then status="$ONCE_STATUS_1"; else status="$ONCE_STATUS_2"; fi
    if [[ "$status" == "ok" ]]; then
        jq -n '{status:"applied", commit:"deadbeef"}' > "$RUN_DIR/fix-executor.json"
        return 0
    fi
    jq -n --arg s "$status" '{status:$s, commit:""}' > "$RUN_DIR/fix-executor.json"
    return 1
}

reset_wrapper_unit() {
    ONCE_CALLS=""; ONCE_STATUS_1=""; ONCE_STATUS_2=""
    RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gc-fxwrap-test.XXXXXX")"
}
cleanup_wrapper_unit() { rm -rf "$RUN_DIR"; }

test_wrapper_first_attempt_success_no_retry() {
    reset_wrapper_unit
    ONCE_STATUS_1="ok"
    local rc=0
    run_fix_executor || rc=$?
    assert_eq "wrapper/success-rc-0" "0" "$rc"
    assert_eq "wrapper/success-calls-attempt-1-only" "[1]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

test_wrapper_retries_once_on_clone_failed_then_succeeds() {
    reset_wrapper_unit
    ONCE_STATUS_1="clone_failed"; ONCE_STATUS_2="ok"
    local rc=0
    run_fix_executor || rc=$?
    assert_eq "wrapper/retry-clone-then-ok-rc-0" "0" "$rc"
    assert_eq "wrapper/retry-clone-then-ok-calls-both-attempts" "[1][2]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

test_wrapper_retries_once_on_model_failed_then_succeeds() {
    reset_wrapper_unit
    ONCE_STATUS_1="model_failed"; ONCE_STATUS_2="ok"
    local rc=0
    run_fix_executor || rc=$?
    assert_eq "wrapper/retry-model-then-ok-rc-0" "0" "$rc"
    assert_eq "wrapper/retry-model-then-ok-calls-both-attempts" "[1][2]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

test_wrapper_exhausts_after_one_retry_when_still_infra_failed() {
    reset_wrapper_unit
    ONCE_STATUS_1="clone_failed"; ONCE_STATUS_2="clone_failed"
    local rc=0
    run_fix_executor || rc=$?
    assert_eq "wrapper/exhausted-retry-returns-attempt-2-rc" "1" "$rc"
    assert_eq "wrapper/exhausted-retry-calls-exactly-twice-not-thrice" "[1][2]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

test_wrapper_does_not_retry_push_failed() {
    reset_wrapper_unit
    ONCE_STATUS_1="push_failed"
    local rc=0
    run_fix_executor || rc=$?
    assert_eq "wrapper/push-failed-no-retry-rc" "1" "$rc"
    assert_eq "wrapper/push-failed-no-retry-calls-once" "[1]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

test_wrapper_does_not_retry_unresolved_conflicts() {
    reset_wrapper_unit
    ONCE_STATUS_1="unresolved_conflicts"
    run_fix_executor || true
    assert_eq "wrapper/unresolved-conflicts-no-retry" "[1]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

test_wrapper_does_not_retry_commit_failed() {
    reset_wrapper_unit
    ONCE_STATUS_1="commit_failed"
    run_fix_executor || true
    assert_eq "wrapper/commit-failed-no-retry" "[1]" "$ONCE_CALLS"
    cleanup_wrapper_unit
}

# ===========================================================================
# INTEGRATION — mpr_fx_infra_hold_reason against the REAL hold-notice-lib.sh
# marker functions (sourced above, not stubbed): proves the two files agree
# on the marker's path and shape, not just that each mocks the other
# correctly.
# ===========================================================================

eval "$(awk '/^mpr_fx_infra_hold_reason\(\) \{/,/^\}$/' "$RUN_PR")"
if ! declare -F mpr_fx_infra_hold_reason >/dev/null; then
    echo "FATAL: mpr_fx_infra_hold_reason extraction failed — awk slice matched nothing in $RUN_PR" >&2
    exit 1
fi

reset_infra_reason_it() {
    ARTIFACT_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/gc-fxreason-artroot.XXXXXX")"
    REPO_FULL="acme/widgets"; PR_NUMBER="42"
    RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gc-fxreason-rundir.XXXXXX")"
    echo '{"headRefOid":"deadbeef01"}' > "$RUN_DIR/metadata.json"
}
cleanup_infra_reason_it() { rm -rf "$ARTIFACT_ROOT" "$RUN_DIR"; }

test_infra_reason_no_marker_falls_through_unchanged() {
    reset_infra_reason_it
    local out
    out="$(mpr_fx_infra_hold_reason "base reason text")"
    assert_eq "infra-reason/no-marker-falls-through" "base reason text" "$out"
    cleanup_infra_reason_it
}

test_infra_reason_head_mismatch_falls_through_unchanged() {
    reset_infra_reason_it
    local marker
    marker="$(mpr_fx_death_path "$ARTIFACT_ROOT" "acme" "widgets" "42")"
    mpr_fx_death_record "$marker" "some-other-sha-not-current-head" 1 "clone" "clone_failed" "exit:128" ""
    local out
    out="$(mpr_fx_infra_hold_reason "base reason text")"
    assert_eq "infra-reason/head-mismatch-falls-through" "base reason text" "$out"
    cleanup_infra_reason_it
}

test_infra_reason_clone_failed_on_matching_head_produces_infra_label() {
    reset_infra_reason_it
    local marker
    marker="$(mpr_fx_death_path "$ARTIFACT_ROOT" "acme" "widgets" "42")"
    mpr_fx_death_record "$marker" "deadbeef01" 1 "clone" "clone_failed" "exit:128" "fatal: could not read"
    local out
    out="$(mpr_fx_infra_hold_reason "base reason text")"
    if [[ "$out" == infra-failure:* ]]; then
        record_pass "infra-reason/clone-failed-gets-infra-prefix"
    else
        record_fail "infra-reason/clone-failed-gets-infra-prefix" "$out"
    fi
    if [[ "$out" == *"phase=clone"* && "$out" == *"exit:128"* && "$out" == *"still clone_failed"* ]]; then
        record_pass "infra-reason/clone-failed-mentions-phase-class-status"
    else
        record_fail "infra-reason/clone-failed-mentions-phase-class-status" "$out"
    fi
    cleanup_infra_reason_it
}

test_infra_reason_model_failed_on_matching_head_produces_infra_label() {
    reset_infra_reason_it
    local marker
    marker="$(mpr_fx_death_path "$ARTIFACT_ROOT" "acme" "widgets" "42")"
    mpr_fx_death_record "$marker" "deadbeef01" 1 "clone" "clone_failed" "exit:128" ""
    mpr_fx_death_record "$marker" "deadbeef01" 2 "model_call" "model_failed" "timeout" ""
    local out
    out="$(mpr_fx_infra_hold_reason "base reason text")"
    if [[ "$out" == *"phase=model_call"* && "$out" == *"timeout"* && "$out" == *"still model_failed"* ]]; then
        record_pass "infra-reason/second-attempt-model-failed-is-what-gets-reported"
    else
        record_fail "infra-reason/second-attempt-model-failed-is-what-gets-reported" "$out"
    fi
    cleanup_infra_reason_it
}

test_infra_reason_sorts_by_attempt_field_not_array_position() {
    reset_infra_reason_it
    local marker
    marker="$(mpr_fx_death_path "$ARTIFACT_ROOT" "acme" "widgets" "42")"
    # Deliberately out-of-order ON DISK: attempt 2 (non-infra, push_failed)
    # listed BEFORE attempt 1 (clone_failed) in the array. If the reader
    # trusted array position instead of sort_by(.attempt), it would wrongly
    # treat attempt 1 as "last" and mislabel this a matching-head marker as
    # an ongoing infra-failure when the real last outcome was push_failed.
    jq -n '{head_sha:"deadbeef01", attempts:[
        {attempt:2, phase:"push", status:"push_failed", class:"exit:1", stderr_tail:""},
        {attempt:1, phase:"clone", status:"clone_failed", class:"exit:128", stderr_tail:""}
    ]}' > "$marker"
    local out
    out="$(mpr_fx_infra_hold_reason "base reason text")"
    assert_eq "infra-reason/sorts-by-attempt-field-not-array-position" "base reason text" "$out"
    cleanup_infra_reason_it
}

test_infra_reason_push_failed_last_is_not_infra_shaped() {
    reset_infra_reason_it
    local marker
    marker="$(mpr_fx_death_path "$ARTIFACT_ROOT" "acme" "widgets" "42")"
    mpr_fx_death_record "$marker" "deadbeef01" 1 "push" "push_failed" "exit:1" ""
    local out
    out="$(mpr_fx_infra_hold_reason "base reason text")"
    assert_eq "infra-reason/push-failed-last-falls-through-unchanged" "base reason text" "$out"
    cleanup_infra_reason_it
}

# ===========================================================================
# CONTRACT — static wiring: every named phase gets its own marker write, both
# push call sites carry a "push" phase marker, exactly the 5 executor-failure
# hold reasons are wrapped with mpr_fx_infra_hold_reason (3 on the
# run_fix_executor/mpr_fx_run_once path, gm-x6r19t; 2 more on the gate-state-loop
# path's gsl_no_gates_fallback + run_gate_state_loop, gm-o1h8jv -- push_failed
# and oversized-input stay unwrapped by design on both paths), and the
# model-exit-code relay file matches at both the subshell write and the
# outer-dispatch read.
# ===========================================================================

test_all_five_named_phases_have_a_marker_write() {
    local phase
    for phase in clone checkout fetch_base model_call commit; do
        if grep -qF "printf '%s\n' \"$phase\" > \"\$RUN_DIR/fix-executor.phase\"" "$RUN_PR"; then
            record_pass "contract/phase-marker-present-$phase"
        else
            record_fail "contract/phase-marker-present-$phase" "no printf site found for phase '$phase'"
        fi
    done
}

test_push_phase_marker_appears_at_both_push_sites() {
    # Scoped to run_fix_executor..run_verifier (i.e. run_fix_executor itself
    # plus mpr_fx_run_once, where Path A/B actually live) — NOT the whole
    # file. gm-qzfofd's attempt_fix_executor_reuse() legitimately reuses both
    # this exact push incantation AND the "push" phase-marker write (so that
    # a resume attempt which is itself killed mid-push can, on a later
    # resume, see phase=="push" and skip gate-check a second time) — that's a
    # third, intentional site, covered by its own contract in
    # test-fix-executor-resume.sh, not by this "both sites" test.
    local body
    body="$(awk '/^run_fix_executor\(\) \{/,/^run_verifier\(\) \{/' "$RUN_PR")"

    local marker_count push_count
    marker_count="$(grep -cF 'printf '"'"'%s\n'"'"' "push" > "$RUN_DIR/fix-executor.phase"' <<<"$body")"
    push_count="$(grep -cF 'force-with-lease="$head_ref:$checkout_tip"' <<<"$body")"
    assert_eq "contract/two-push-call-sites" "2" "$push_count"
    assert_eq "contract/push-phase-marker-written-twice" "2" "$marker_count"
}

test_infra_hold_reason_wraps_exactly_five_call_sites() {
    local n
    n="$(grep -cF 'mpr_fx_infra_hold_reason "' "$RUN_PR")"
    assert_eq "contract/infra-hold-reason-wraps-exactly-5-sites" "5" "$n"
}

test_infra_hold_reason_not_applied_to_out_of_scope_sites() {
    # push_failed and oversized-input already have their own richer, separate
    # diagnostic handling (bundle/held_dir; FIX_EXECUTOR_TOO_LARGE_DETAIL) —
    # confirm the wrapper was never (even accidentally) layered onto them.
    if grep -F '"push_failed:' "$RUN_PR" | grep -q 'mpr_fx_infra_hold_reason'; then
        record_fail "contract/push-failed-sites-stay-unwrapped" "found mpr_fx_infra_hold_reason on a push_failed reason"
    else
        record_pass "contract/push-failed-sites-stay-unwrapped"
    fi
    if grep -F 'FIX_EXECUTOR_TOO_LARGE_DETAIL"' "$RUN_PR" | grep -q 'mpr_fx_infra_hold_reason'; then
        record_fail "contract/oversized-input-site-stays-unwrapped" "found mpr_fx_infra_hold_reason wrapping FIX_EXECUTOR_TOO_LARGE_DETAIL"
    else
        record_pass "contract/oversized-input-site-stays-unwrapped"
    fi
}

test_model_exit_code_relay_file_matches_write_and_read() {
    if grep -qF 'echo "$model_rc" > "$RUN_DIR/fix-executor.model-exit-code"' "$RUN_PR" \
       && grep -qF 'cat "$RUN_DIR/fix-executor.model-exit-code"' "$RUN_PR"; then
        record_pass "contract/model-exit-code-relay-file-matches-both-ends"
    else
        record_fail "contract/model-exit-code-relay-file-matches-both-ends" "write or read site not found verbatim"
    fi
}

# ===========================================================================
# POLICY — cross-checked against the real case-dispatch source: which death
# classes get full diagnostic recording, and which are retry-eligible.
# ===========================================================================

extract_case_arm() {
    # Scoped to the `case "$exec_status" in` block specifically — an
    # unrelated `        *)`/`        4)`-shaped arm exists elsewhere in this
    # file (a rebase-fallback case), so an unscoped label match would grab
    # the wrong arm's body.
    local label="$1"
    awk -v label="$label" '
        /^    case "\$exec_status" in$/ { in_case=1 }
        in_case && $0 == label { grab=1; next }
        grab && $0 ~ /^            ;;$/ { exit }
        grab { print }
    ' "$RUN_PR"
}

extract_case_star_arm() {
    awk '
        /^    case "\$exec_status" in$/ { in_case=1 }
        in_case && $0 == "        *)" { grab=1; next }
        grab && /^    esac$/ { exit }
        grab { print }
    ' "$RUN_PR"
}

test_policy_death_recording_matches_source_per_branch() {
    local -A expect_record=([0]="no" [3]="no" [9]="no" [4]="yes" [5]="no" [6]="no" [7]="no")
    local code body got want
    for code in 0 3 9 4 5 6 7; do
        body="$(extract_case_arm "        ${code})")"
        if [[ -z "$body" ]]; then
            record_fail "policy/case-arm-$code-extracted" "no body extracted"
            continue
        fi
        if [[ "$body" == *"mpr_fx_record_death"* ]]; then got="yes"; else got="no"; fi
        want="${expect_record[$code]}"
        assert_eq "policy/case-$code-record-death-is-$want" "$want" "$got"
    done

    local star_body
    star_body="$(extract_case_star_arm)"
    if [[ -n "$star_body" && "$star_body" == *"mpr_fx_record_death"* ]]; then
        record_pass "policy/catch-all-star-arm-records-death"
    else
        record_fail "policy/catch-all-star-arm-records-death" "star arm missing or doesn't call mpr_fx_record_death"
    fi
}

test_policy_clone_site_records_death_before_dispatch_even_exists() {
    # The clone failure return (rc=1) happens before exec_status is even
    # assigned -- it has no case arm at all, so this is checked separately
    # from the dispatch-table test above.
    if grep -qF 'mpr_fx_record_death "$fx_attempt" "clone" "clone_failed" "$clone_rc" "$stderr_file"' "$RUN_PR"; then
        record_pass "policy/clone-site-records-death"
    else
        record_fail "policy/clone-site-records-death" "call not found verbatim at the clone failure site"
    fi
}

test_policy_retry_eligibility_is_clone_and_model_failed_only() {
    # run_fix_executor's own retry condition is the single source of truth;
    # this just confirms it still names exactly these two statuses verbatim,
    # not a reimplementation of the wrapper's logic.
    if grep -qF '[[ "$_fx_status" == "clone_failed" ]] || [[ "$_fx_status" == "model_failed" ]]' "$RUN_PR"; then
        record_pass "policy/retry-eligible-classes-are-clone-and-model-failed-only"
    else
        record_fail "policy/retry-eligible-classes-are-clone-and-model-failed-only" "retry condition text not found verbatim"
    fi
}

# --- run ----------------------------------------------------------------

echo "-- unit: mpr_fx_classify_exit_status --"
test_classify_timeout
test_classify_signal_9
test_classify_signal_1
test_classify_plain_exit
test_classify_zero
test_classify_128_boundary
test_classify_non_numeric
test_classify_empty

echo "-- unit: run_fix_executor retry wrapper (stubbed mpr_fx_run_once) --"
test_wrapper_first_attempt_success_no_retry
test_wrapper_retries_once_on_clone_failed_then_succeeds
test_wrapper_retries_once_on_model_failed_then_succeeds
test_wrapper_exhausts_after_one_retry_when_still_infra_failed
test_wrapper_does_not_retry_push_failed
test_wrapper_does_not_retry_unresolved_conflicts
test_wrapper_does_not_retry_commit_failed

echo "-- integration: mpr_fx_infra_hold_reason (real hold-notice-lib.sh) --"
test_infra_reason_no_marker_falls_through_unchanged
test_infra_reason_head_mismatch_falls_through_unchanged
test_infra_reason_clone_failed_on_matching_head_produces_infra_label
test_infra_reason_model_failed_on_matching_head_produces_infra_label
test_infra_reason_sorts_by_attempt_field_not_array_position
test_infra_reason_push_failed_last_is_not_infra_shaped

echo "-- contract: static wiring in run-pr.sh --"
test_all_five_named_phases_have_a_marker_write
test_push_phase_marker_appears_at_both_push_sites
test_infra_hold_reason_wraps_exactly_five_call_sites
test_infra_hold_reason_not_applied_to_out_of_scope_sites
test_model_exit_code_relay_file_matches_write_and_read

echo "-- policy: death-recording and retry-eligibility truth table --"
test_policy_death_recording_matches_source_per_branch
test_policy_clone_site_records_death_before_dispatch_even_exists
test_policy_retry_eligibility_is_clone_and_model_failed_only

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
