#!/usr/bin/env bash
#
# test-queue-publish-retry-hold.sh — gm-8a6h0t: a human-hold whose reason
# promises a "publish-retry" (stale_lease or the default/transient catch-all
# in push-denial-lib.sh's mpr_push_denial_hold_reason()) must be retried on
# backoff, not stranded until a human runs clear-hold.
#
# THE BUG
#   gm-9hkg42 fixed this exact shape of stranding for local_guard_blocked
#   holds (the "infra-failure: " prefix), but deliberately left stale_lease
#   and the default/transient catch-all out of scope: both already emit a
#   "publish-retry: ..." prefix whose own prose promises "a fresh run
#   re-checks out and can succeed" / "held for a maintainer-side merge
#   retry" — but nothing in order-review-queue.py ever consumed that prefix.
#   Recorded as "processed" (first_due_pr's terminal-on-this-head status),
#   these holds sat until a human ran `clear-hold`, exactly like the
#   gm-8zz8qa/gm-9hkg42 cases, for what the hold's own text already says is
#   retryable.
#
# THE FIX
#   When order-review-queue.py sees a human_hold whose reason starts with
#   "publish-retry: ", it records the attempt as "failed" (cause
#   publish_retry) instead of "processed", so the existing backoff retry
#   (1h, 2h, 4h, ...) picks it back up on its own — the same mechanism
#   gm-9hkg42 uses for "infra-failure: ", but under its own distinct cause:
#   neither stale_lease (the contributor moved the branch) nor a generic
#   transient publish failure is "our own execution died" or "a local guard
#   blocked us", so reusing either existing cause would misdiagnose the
#   dead-letter CAUSE column. Every escalate_to_human_hold side effect (mayor
#   mail, triage bead, hold-notice dedup, merge-block) is unchanged; only
#   this queue's own bookkeeping of the outcome changes.
#
#   A human-hold WITHOUT the publish-retry prefix (e.g. a CodeQL veto) is a
#   genuine, completed verdict and must stay "processed", same as before.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
PROBE="$TEST_DIR/lib/queue_publish_retry_hold_probe.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

run_probe() {
    python3 "$PROBE" "$SCRIPT" "$1" 2>/dev/null
}

echo "a stale_lease-shaped publish-retry hold is recorded as failed, not processed:"
assert_eq "stale_lease hold -> failed, cause publish_retry" \
  "$(run_probe stale-lease-hold)" "last_status=failed fail_cause=publish_retry"

echo
echo "a default/transient-shaped publish-retry hold is recorded as failed, not processed:"
assert_eq "transient hold -> failed, cause publish_retry" \
  "$(run_probe transient-hold)" "last_status=failed fail_cause=publish_retry"

echo
echo "a genuine human-hold (no publish-retry prefix) is unaffected:"
assert_eq "codeql veto hold -> stays processed" \
  "$(run_probe genuine-hold)" "last_status=processed fail_cause=<none>"

echo
echo "repeated publish-retry holds on the SAME head accumulate toward MAX_FAIL_ATTEMPTS like any other failure:"
out="$(run_probe dead-letter-climb)"
t1="$(sed -n '1p' <<<"$out")"; t2="$(sed -n '2p' <<<"$out")"; t3="$(sed -n '3p' <<<"$out")"
t4="$(sed -n '4p' <<<"$out")"; t5="$(sed -n '5p' <<<"$out")"
assert_eq "tick 1: first publish-retry hold" "$t1" "1 False 0"
assert_eq "tick 2: second publish-retry hold" "$t2" "2 False 0"
assert_eq "tick 3: third publish-retry hold crosses MAX_FAIL_ATTEMPTS=3, notifies once" "$t3" "3 True 1"
assert_eq "tick 4: stays dead-lettered, does not re-notify" "$t4" "4 True 1"
assert_eq "tick 5: stays dead-lettered, does not re-notify" "$t5" "5 True 1"

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
