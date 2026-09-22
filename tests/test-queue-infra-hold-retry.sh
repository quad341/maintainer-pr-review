#!/usr/bin/env bash
#
# test-queue-infra-hold-retry.sh — gm-8zz8qa: a human-hold caused by the
# fix-executor dying infra-style (empty model output, clone failure) must be
# retried on backoff, not stranded until a human runs clear-hold.
#
# THE BUG
#   W1's stranded-holds sweep catalogued 10 holds whose root cause is a model
#   step returning EMPTY output. escalate_to_human_hold() (run-pr.sh) is the
#   right call when the fix-executor dies infra-style even after its own
#   in-process retry (gm-x6r19t) — but order-review-queue.py recorded EVERY
#   human-hold as last_status="processed", which first_due_pr treats as
#   TERMINAL ON THIS HEAD. That strands an infra-shaped hold exactly like a
#   genuine one: only a human running `clear-hold` would ever re-queue it, for
#   what is often a transient provider hiccup with nothing wrong with the PR.
#
# THE FIX
#   run-pr.sh's mpr_fx_infra_hold_reason() (gm-x6r19t, already shipped) stamps
#   a low-cardinality "infra-failure: ..." prefix onto the hold reason exactly
#   in this case, in place of a generic hold reason. When order-review-queue.py
#   sees that prefix on a human_hold, it records the attempt as "failed" (cause
#   fx_infra_failure) instead of "processed", so the existing backoff retry
#   (1h, 2h, 4h, ...) picks it back up on its own. Unlike CAUSE_CAPACITY this
#   cause gets NO dead-letter exemption — a status string is not hard evidence
#   the failure is entirely ours — so it still dead-letters like any ordinary
#   failure if it keeps dying the same way after hours of retries. Every
#   escalate_to_human_hold side effect (mayor mail, triage bead, hold-notice
#   dedup, merge-block) is unchanged; only this queue's own bookkeeping of the
#   outcome changes.
#
#   A human-hold WITHOUT the infra-failure prefix (e.g. a CodeQL veto) is a
#   genuine, completed verdict and must stay "processed", same as before.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
PROBE="$TEST_DIR/lib/queue_infra_hold_probe.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

run_probe() {
    python3 "$PROBE" "$SCRIPT" "$1" 2>/dev/null
}

echo "an infra-shaped human-hold is recorded as failed, not processed:"
assert_eq "infra-failure hold -> failed, cause fx_infra_failure" \
  "$(run_probe infra-hold)" "last_status=failed fail_cause=fx_infra_failure"

echo
echo "a genuine human-hold (no infra-failure prefix) is unaffected:"
assert_eq "codeql veto hold -> stays processed" \
  "$(run_probe genuine-hold)" "last_status=processed fail_cause=<none>"

echo
echo "gm-9hkg42: a push-blocked (LOCAL GUARD) infra-hold gets its own cause, not the generic one:"
assert_eq "push-guard hold -> failed, cause push_guard_infra_failure" \
  "$(run_probe push-guard-hold)" "last_status=failed fail_cause=push_guard_infra_failure"

echo
echo "repeated infra-holds on the SAME head accumulate toward MAX_FAIL_ATTEMPTS like any other failure:"
out="$(run_probe dead-letter-climb)"
t1="$(sed -n '1p' <<<"$out")"; t2="$(sed -n '2p' <<<"$out")"; t3="$(sed -n '3p' <<<"$out")"
t4="$(sed -n '4p' <<<"$out")"; t5="$(sed -n '5p' <<<"$out")"
assert_eq "tick 1: first infra-hold" "$t1" "1 False 0"
assert_eq "tick 2: second infra-hold" "$t2" "2 False 0"
assert_eq "tick 3: third infra-hold crosses MAX_FAIL_ATTEMPTS=3, notifies once" "$t3" "3 True 1"
assert_eq "tick 4: stays dead-lettered, does not re-notify" "$t4" "4 True 1"
assert_eq "tick 5: stays dead-lettered, does not re-notify" "$t5" "5 True 1"

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
