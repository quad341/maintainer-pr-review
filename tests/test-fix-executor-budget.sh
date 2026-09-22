#!/usr/bin/env bash
#
# test-fix-executor-budget.sh — unit tests for the fix-executor context-size
# guard (gm-au1pnl) plus static assertions that it's wired into run-pr.sh
# correctly (fails fast BEFORE the model call, escalates instead of retrying).
#
# The threshold math lives in scripts/fix-executor-budget-lib.sh and is tested
# directly here — no orchestrator run, no clone, no model call needed. The
# wiring (guard placement + caller escalation) is checked statically against
# commands/run-pr.sh.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/fix-executor-budget-lib.sh"
RUNPR="$PACK_DIR/commands/run-pr.sh"

# shellcheck source=../scripts/fix-executor-budget-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "got '$got', want '$want'"
    fi
}

# assert a predicate command (true=0) holds / does not hold
assert_true()  { if "${@:2}"; then record_pass "$1"; else record_fail "$1" "expected true"; fi; }
assert_false() { if "${@:2}"; then record_fail "$1" "expected false"; else record_pass "$1"; fi; }

assert_contains() {
    local name="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        record_pass "$name"
    else
        record_fail "$name" "missing '$needle' in: $haystack"
    fi
}

# ---------------- 1. defaults (the binding local-fallback ctx) ----------------

# ctx 262144 − headroom 49152 = 212992 input ceiling.
assert_eq "default.max_input_tokens" "$(fix_executor_max_input_tokens)" "212992"
assert_eq "default.bytes_per_token"  "$(fix_executor_bytes_per_token)"  "3"
assert_eq "default.est_tokens.30000B" "$(fix_executor_est_tokens 30000)" "10000"

# Boundary: exactly at the ceiling fits; one token over does not.
# 212992 tokens * 3 B/tok = 638976 bytes.
assert_false "boundary.at_ceiling_fits"   fix_executor_input_too_large 638976
assert_true  "boundary.one_over_too_large" fix_executor_input_too_large 638979

# Small input clearly fits; pr-2102-scale input (the real 2026-05-20 incident,
# 278536 tokens > 262144) clearly does not.
assert_false "small_input_fits"            fix_executor_input_too_large 30000
assert_true  "pr2102_scale_too_large"      fix_executor_input_too_large 835000

# ---------------- 2. env overrides ----------------

# Explicit input ceiling override (skips the ctx/headroom math).
assert_eq "override.max_input_tokens" \
    "$(export GC_MPR_FIX_EXECUTOR_MAX_INPUT_TOKENS=1000; fix_executor_max_input_tokens)" "1000"
assert_true "override.tiny_budget_trips" \
    bash -c '. "'"$LIB"'"; GC_MPR_FIX_EXECUTOR_MAX_INPUT_TOKENS=1000 fix_executor_input_too_large 6000'
assert_false "override.tiny_budget_fits_small" \
    bash -c '. "'"$LIB"'"; GC_MPR_FIX_EXECUTOR_MAX_INPUT_TOKENS=1000 fix_executor_input_too_large 1500'

# bytes-per-token override changes the estimate.
assert_eq "override.bytes_per_token.est" \
    "$(export GC_MPR_FIX_EXECUTOR_BYTES_PER_TOKEN=4; fix_executor_est_tokens 4000)" "1000"

# ctx + headroom override changes the derived ceiling.
assert_eq "override.ctx_and_headroom" \
    "$(export GC_MPR_FIX_EXECUTOR_CTX_TOKENS=100000 GC_MPR_FIX_EXECUTOR_OUTPUT_HEADROOM_TOKENS=20000; fix_executor_max_input_tokens)" \
    "80000"

# A zero / blank bytes-per-token must not divide-by-zero — falls back to 3.
assert_eq "guard.bpt_zero_falls_back" \
    "$(export GC_MPR_FIX_EXECUTOR_BYTES_PER_TOKEN=0; fix_executor_est_tokens 3000)" "1000"
assert_eq "guard.bpt_blank_falls_back" \
    "$(export GC_MPR_FIX_EXECUTOR_BYTES_PER_TOKEN=''; fix_executor_est_tokens 3000)" "1000"

# ---------------- 3. escalation detail string ----------------

DETAIL="$(fix_executor_too_large_detail 835000)"
assert_contains "detail.reason"   "$DETAIL" "too large for the model context"
assert_contains "detail.bytes"    "$DETAIL" "835000 bytes"
assert_contains "detail.est"      "$DETAIL" "278333 tokens"
assert_contains "detail.budget"   "$DETAIL" "212992 tokens"
assert_contains "detail.bead_ref" "$DETAIL" "gm-au1pnl"

# ---------------- 4. static wiring assertions on run-pr.sh ----------------

# The lib is sourced.
if grep -q 'fix-executor-budget-lib.sh' "$RUNPR"; then
    record_pass "wiring.lib_sourced"
else
    record_fail "wiring.lib_sourced" "run-pr.sh does not source the budget lib"
fi

# The guard predicate is used, and run_fix_executor returns the distinct
# too-large code (2) — used nowhere else in run-pr.sh.
if grep -q 'fix_executor_input_too_large' "$RUNPR"; then
    record_pass "wiring.guard_called"
else
    record_fail "wiring.guard_called" "fix_executor_input_too_large not called"
fi
if grep -q 'return 2' "$RUNPR"; then
    record_pass "wiring.return_code_2"
else
    record_fail "wiring.return_code_2" "no 'return 2' (the too-large signal)"
fi

# Fail-fast ordering: the guard must run BEFORE the (network) clone, so a
# too-large PR never pays for the clone or the model call.
guard_line="$(grep -n 'fix_executor_input_too_large' "$RUNPR" | head -1 | cut -d: -f1)"
clone_line="$(grep -n 'git clone --filter=blob:none' "$RUNPR" | head -1 | cut -d: -f1)"
if [[ -n "$guard_line" && -n "$clone_line" && "$guard_line" -lt "$clone_line" ]]; then
    record_pass "wiring.guard_before_clone"
else
    record_fail "wiring.guard_before_clone" "guard@${guard_line:-none} clone@${clone_line:-none}"
fi

# The caller escalates to a human hold on the too-large signal (fx_rc == 2)
# using the detail string — and does so on its OWN branch (not the generic
# deep-review/retry ladder).
if grep -q 'fx_rc" -eq 2' "$RUNPR" \
   && grep -q 'escalate_to_human_hold "\$FIX_EXECUTOR_TOO_LARGE_DETAIL"' "$RUNPR"; then
    record_pass "wiring.caller_escalates_on_too_large"
else
    record_fail "wiring.caller_escalates_on_too_large" "no fx_rc==2 escalate branch"
fi

echo
echo "fix-executor-budget tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
