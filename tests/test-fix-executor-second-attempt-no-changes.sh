#!/usr/bin/env bash
#
# test-fix-executor-second-attempt-no-changes.sh — gm-u6sast: a second, honest
# "no_changes" from run_fix_executor was escalated as a fabricated failure.
#
# THE BUG (confirmed on pr-5153 and pr-5446, both runs): after a FIRST
# run_fix_executor call, deep-review proposes a new plan and a SECOND
# run_fix_executor call is made. In both real-world runs, that second call
# also produced status "no_changes" (exit 3, return 1 — the correct, honest
# outcome per test-fix-executor-noop-status.sh's own exit3_maps_no_changes_
# return1 assertion, which this file does NOT change). But the two call sites
# that handle "the second run_fix_executor call failed" never re-read
# fix-executor.json's status for that second attempt — they escalated
# unconditionally, via mpr_fx_infra_hold_reason, with generic death text
# ("...second fix-executor failed" / "executor failed twice..."). A correct,
# non-failure "nothing left to change" outcome was indistinguishable from a
# genuine second crash.
#
# THE FIX: at both sites, read fix-executor.json's status fresh for the
# second attempt. If it is "no_changes", route to attempt_merge_with_ci_gate
# — the same safe, idempotent, already-used-elsewhere-in-this-file chokepoint
# for "deep review decided nothing more needs fixing" (see the plain
# attempt_merge_with_ci_gate calls a few lines above each site, for the
# request-changes/close-superseded categories). Any OTHER second-attempt
# status (model_failed, unresolved_conflicts, commit_failed, or genuinely
# empty/unknown) still escalates via the ORIGINAL, unchanged hold-reason text
# — this file asserts that text survives verbatim, so a real second failure
# is never silently swallowed by this fix.
#
# gm-31onxy (test-fix-executor-noop-status.sh) fixed a NARROWER, model-
# vocabulary-level case of the same failure shape: it requires the model to
# literally emit `plan_complete_no_edits`. This bug is broader — it covers
# the ordinary, much more common "no_changes" outcome that a second attempt
# can legitimately produce, and it lives one level up, in the ORCHESTRATION
# dispatch that decides how to escalate a second run_fix_executor failure —
# not inside run_fix_executor's own exit-code mapping (unaffected, still
# tested by test-fix-executor-noop-status.sh).
#
# This is a CONTRACT-style test (grep/awk wiring assertions against the real
# source, with line-number ordering checks), matching the established
# convention in this pack for top-level case-dispatch code that has no clean
# function boundary to extract and drive behaviorally (see
# test-fix-executor-death-retry.sh's CONTRACT section and test-fix-executor-
# noop-status.sh's section B for the same choice on the same file).
#
# Exits 0 only if every assertion passes.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

[[ -f "$RUN_PR" ]] || { echo "FATAL: missing $RUN_PR" >&2; exit 2; }

pass=0
fail=0
record_pass() { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
record_fail() { fail=$((fail + 1)); printf 'FAIL: %s — %s\n' "$1" "${2:-}"; }
assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected [$2] got [$3]"; fi
}

# Fixed-string line lookup (anchors contain regex-special chars like [[ and $).
lnF() { grep -Fn -- "$1" "$RUN_PR" | head -n1 | cut -d: -f1; }

# ---------------------------------------------------------------------------
# Site 1 — the "block" verdict path: first run_fix_executor succeeded, the
# verifier blocked, deep-review proposed a new plan, and THIS second
# run_fix_executor call is the one that can fail.
# ---------------------------------------------------------------------------

ln_site1_status='fx_status2="$(jq -r '"'"'.status // ""'"'"' "$RUN_DIR/fix-executor.json" 2>/dev/null)"'
ln_s1_status="$(lnF "$ln_site1_status")"
if [[ -n "$ln_s1_status" ]]; then
    record_pass "site1_rereads_status_for_second_attempt"
else
    record_fail "site1_rereads_status_for_second_attempt" "fx_status2 read not found verbatim"
fi

ln_s1_pred="$(lnF 'if [[ "$fx_status2" == "no_changes" ]]; then')"
if [[ -n "$ln_s1_pred" ]]; then
    record_pass "site1_checks_no_changes_on_second_attempt"
else
    record_fail "site1_checks_no_changes_on_second_attempt" "fx_status2 no_changes predicate not found verbatim"
fi

# The merge-gate call reachable from the no_changes branch, and the ORIGINAL
# escalate call (unchanged text) still present as the other branch — ordering
# proves both stayed inside the same if/else this fix introduced, not two
# independent unconditional statements.
ln_s1_merge="$(grep -Fn -- 'attempt_merge_with_ci_gate' "$RUN_PR" | awk -F: -v p="${ln_s1_pred:-0}" '$1>p {print $1; exit}')"
ln_s1_escalate="$(lnF 'deep-review proposed a new plan but the second fix-executor failed')"
if [[ -n "$ln_s1_status" && -n "$ln_s1_pred" && -n "$ln_s1_merge" && -n "$ln_s1_escalate" \
      && "$ln_s1_status" -lt "$ln_s1_pred" && "$ln_s1_pred" -lt "$ln_s1_merge" && "$ln_s1_merge" -lt "$ln_s1_escalate" ]]; then
    record_pass "site1_no_changes_routes_to_merge_gate_before_original_escalate"
else
    record_fail "site1_no_changes_routes_to_merge_gate_before_original_escalate" \
        "status=$ln_s1_status pred=$ln_s1_pred merge=$ln_s1_merge escalate=$ln_s1_escalate"
fi

# ---------------------------------------------------------------------------
# Site 2 — the "first run_fix_executor already failed" path: deep-review ran,
# proposed a new plan, and THIS second run_fix_executor call is the one that
# can fail. This is the site BOTH real-world PRs (pr-5153, pr-5446) hit.
# ---------------------------------------------------------------------------

ln_site2_status='fx_status3="$(jq -r '"'"'.status // ""'"'"' "$RUN_DIR/fix-executor.json" 2>/dev/null)"'
ln_s2_status="$(lnF "$ln_site2_status")"
if [[ -n "$ln_s2_status" ]]; then
    record_pass "site2_rereads_status_for_second_attempt"
else
    record_fail "site2_rereads_status_for_second_attempt" "fx_status3 read not found verbatim"
fi

ln_s2_pred="$(lnF 'if [[ "$fx_status3" == "no_changes" ]]; then')"
if [[ -n "$ln_s2_pred" ]]; then
    record_pass "site2_checks_no_changes_on_second_attempt"
else
    record_fail "site2_checks_no_changes_on_second_attempt" "fx_status3 no_changes predicate not found verbatim"
fi

ln_s2_merge="$(grep -Fn -- 'attempt_merge_with_ci_gate' "$RUN_PR" | awk -F: -v p="${ln_s2_pred:-0}" '$1>p {print $1; exit}')"
ln_s2_escalate="$(lnF 'executor failed twice (initial + deep-review retry)')"
if [[ -n "$ln_s2_status" && -n "$ln_s2_pred" && -n "$ln_s2_merge" && -n "$ln_s2_escalate" \
      && "$ln_s2_status" -lt "$ln_s2_pred" && "$ln_s2_pred" -lt "$ln_s2_merge" && "$ln_s2_merge" -lt "$ln_s2_escalate" ]]; then
    record_pass "site2_no_changes_routes_to_merge_gate_before_original_escalate"
else
    record_fail "site2_no_changes_routes_to_merge_gate_before_original_escalate" \
        "status=$ln_s2_status pred=$ln_s2_pred merge=$ln_s2_merge escalate=$ln_s2_escalate"
fi

# ---------------------------------------------------------------------------
# Cross-site: both predicates compare against the identical literal
# "no_changes" — catches a copy-paste drift (e.g. one site typo'd the status
# string and would silently never match).
# ---------------------------------------------------------------------------

assert_eq "both_sites_check_the_same_status_literal" \
    'if [[ "$fx_status2" == "no_changes" ]]; then' \
    "$(sed -n "${ln_s1_pred:-0}p" "$RUN_PR" | sed 's/^[[:space:]]*//')"
assert_eq "both_sites_check_the_same_status_literal_site2" \
    'if [[ "$fx_status3" == "no_changes" ]]; then' \
    "$(sed -n "${ln_s2_pred:-0}p" "$RUN_PR" | sed 's/^[[:space:]]*//')"

# ---------------------------------------------------------------------------
# Non-regression: neither site's fix touched the FIRST-attempt dispatch (both
# still unconditionally call run_deep_review after any first failure — this
# fix is scoped to the second-attempt escalation only, per gm-u6sast's own
# narrower recommendation) — spot check the surrounding run_deep_review calls
# are still unconditional (not newly gated behind anything).
# ---------------------------------------------------------------------------

n_unconditional_deep_review="$(grep -cF 'if run_deep_review; then' "$RUN_PR")"
if [[ "$n_unconditional_deep_review" -ge 2 ]]; then
    record_pass "first_attempt_dispatch_still_unconditionally_tries_deep_review"
else
    record_fail "first_attempt_dispatch_still_unconditionally_tries_deep_review" \
        "expected at least 2 unconditional 'if run_deep_review; then' sites, found $n_unconditional_deep_review"
fi

echo
echo "fix-executor-second-attempt-no-changes tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
