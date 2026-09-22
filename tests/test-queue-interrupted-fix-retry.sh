#!/usr/bin/env bash
#
# test-queue-interrupted-fix-retry.sh — gm-1mzotl: a fix-merge/cherry-pick
# verdict with NO fix commit and NO publish disposition at all must be
# retried, not stranded as "processed" forever.
#
# THE BUG
#   gm-o3yvhx fixed this exact shape for adopt_completed_run — the OUT-OF-BAND
#   adoption path that reconcile_out_of_band uses to pick up a run this queue
#   didn't itself dispatch. It left the queue's OWN processing path,
#   process_one, unfixed: when run-pr's fix-executor dies before writing
#   EITHER fix-executor.json OR publish-result.json (e.g. a gc restart mid
#   model-call), the run reaches process_one with a real decision (category
#   fix-merge/cherry-pick, so the gm-26ajk/gm-vz8mfa "no decision" guard
#   doesn't fire) but nothing more — no fix_commit, no publish_status, so
#   neither human-hold guard (gm-8zz8qa, gm-8a6h0t) fires either, since both
#   require publish_status == "human_hold". Nothing stopped the fall-through
#   to the default "processed" write, which is terminal-on-this-head:
#   first_due_pr never revisits it. 19 PRs were stranded this way, including
#   #5413 and #5586.
#
# THE FIX
#   When process_one sees decision in (fix-merge, cherry-pick) with an empty
#   fix_commit AND an empty publish_status, it records the attempt as
#   "failed" (cause interrupted) instead of "processed", so the existing
#   backoff retry picks it back up — the same remedy gm-o3yvhx uses, applied
#   to the sibling code path.
#
#   A run that DID push a fix commit (fix-commit-present) or reached a
#   publish disposition (human_hold, merged, etc. — covered by the other
#   process_one tests) is a real, completed outcome and stays "processed".
#   auto-merge legitimately never has a fix commit, so it's excluded by
#   category and also stays "processed", unaffected.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
PROBE="$TEST_DIR/lib/queue_interrupted_fix_probe.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

run_probe() {
    python3 "$PROBE" "$SCRIPT" "$1" 2>/dev/null
}

echo "a stranded fix-merge verdict (no fix commit, no publish disposition) is recorded as failed, not processed:"
assert_eq "fix-merge stranded -> failed, cause interrupted" \
  "$(run_probe fix-merge-stranded)" "last_status=failed fail_cause=interrupted"

echo
echo "a stranded cherry-pick verdict is recorded as failed, not processed:"
assert_eq "cherry-pick stranded -> failed, cause interrupted" \
  "$(run_probe cherry-pick-stranded)" "last_status=failed fail_cause=interrupted"

echo
echo "a fix-merge verdict with a real pushed commit is unaffected:"
assert_eq "fix commit present -> stays processed" \
  "$(run_probe fix-commit-present)" "last_status=processed fail_cause=<none>"

echo
echo "an auto-merge verdict with no publish result is unaffected (never has a fix commit):"
assert_eq "auto-merge, no disposition -> stays processed" \
  "$(run_probe auto-merge-no-disposition)" "last_status=processed fail_cause=<none>"

echo
echo "repeated stranded fix-merge runs on the SAME head accumulate toward MAX_FAIL_ATTEMPTS like any other failure:"
out="$(run_probe dead-letter-climb)"
t1="$(sed -n '1p' <<<"$out")"; t2="$(sed -n '2p' <<<"$out")"; t3="$(sed -n '3p' <<<"$out")"
t4="$(sed -n '4p' <<<"$out")"; t5="$(sed -n '5p' <<<"$out")"
assert_eq "tick 1: first stranded fix-merge" "$t1" "1 False 0"
assert_eq "tick 2: second stranded fix-merge" "$t2" "2 False 0"
assert_eq "tick 3: third stranded fix-merge crosses MAX_FAIL_ATTEMPTS=3, notifies once" "$t3" "3 True 1"
assert_eq "tick 4: stays dead-lettered, does not re-notify" "$t4" "4 True 1"
assert_eq "tick 5: stays dead-lettered, does not re-notify" "$t5" "5 True 1"

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
