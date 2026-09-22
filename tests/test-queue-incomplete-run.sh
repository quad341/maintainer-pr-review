#!/usr/bin/env bash
#
# test-queue-incomplete-run.sh — gm-26ajk: a run that produced NO verdict must
# not be recorded as "processed".
#
# THE BUG
#   run-pr can exit 0 with a run dir but WITHOUT review-decision.json — e.g. the
#   ensemble degrades and synthesis then dies because every Claude account is
#   rate-limited (observed on gascity#4783 and #4614:
#   "[model-router] all accounts at weight 0 ... letting upstream handle failure").
#
#   process_one recorded last_status="processed" regardless, with decision="".
#   "processed" is TERMINAL ON THIS HEAD by design, so the queue never re-picked
#   the PR. #4783 sat three days looking exactly like "blocked on mayor" while
#   carrying no verdict at all — and when finally re-run, it merged itself with
#   zero human input.
#
#   This is the engine of the reported backlog: quota kills synthesis, the PR is
#   marked done, it looks like it is waiting on a human, builders re-verify it
#   every cycle, which burns more quota.
#
# THE RULE
#   No review-decision.json => the run did not complete => record it as a FAILED
#   attempt, so the existing backoff + dead-letter path retries it. Never
#   "processed".
#
#   A run WITH a decision is unaffected, including terminal skips like
#   skip-too-large, which legitimately carry a category and must stay processed.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

# run_status <decision-json-or-EMPTY> -> the last_status the queue records
run_status() {
    python3 "$TEST_DIR/lib/queue_incomplete_probe.py" "$SCRIPT" "$1" 2>/dev/null | tail -1
}

echo "a run with NO decision must not be 'processed':"
assert_eq "empty run dir -> not processed" "$(run_status EMPTY)" "failed"

echo "a run WITH a decision is unaffected:"
assert_eq "auto-merge -> processed" "$(run_status '{"category":"auto-merge"}')" "processed"
assert_eq "request-changes -> processed" "$(run_status '{"category":"request-changes"}')" "processed"
# A terminal skip legitimately carries a category and must stay terminal,
# otherwise the queue re-reviews an oversized diff forever.
assert_eq "skip-too-large stays processed" \
  "$(run_status '{"category":"skip-too-large","skipped_reason":"too-large"}')" "processed"

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
