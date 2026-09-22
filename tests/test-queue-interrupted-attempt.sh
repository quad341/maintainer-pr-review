#!/usr/bin/env bash
#
# test-queue-interrupted-attempt.sh — gm-wim28o: a PR killed mid-run-pr by the
# order-level timeout must be recorded as a failed attempt on the NEXT tick,
# not silently re-run forever.
#
# THE BUG
#   order-review-queue.py runs each PR's run-pr under an order-level timeout.
#   When the deadline hits mid-run, the supervisor kills the WHOLE process
#   tree at once — this queue script included — before process_one can reach
#   any of its return paths and persist an outcome. No record means
#   first_due_pr treats the PR as never-attempted and re-picks it next tick,
#   which gets killed the same way. Measured 16 kills in 7 days on
#   gastownhall/gascity#6100 alone, and fleet-wide.
#
# THE FIX
#   Stamp in_flight_since/in_flight_head_sha on the entry and save it BEFORE
#   invoking run-pr — the only write that can land before the kill takes the
#   whole tree. On the next entry into process_one for that PR, a marker
#   still sitting there for the SAME head is retroactive proof the previous
#   attempt was killed mid-run: book it as an ordinary failed attempt (cause
#   "interrupted") before starting the new one, so it counts toward the same
#   backoff/dead-letter machinery as any other failure instead of spinning
#   forever. A marker for a DIFFERENT head (a push landed between the kill
#   and this tick) is stale and must not be booked — that head was never
#   attempted.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
PROBE="$TEST_DIR/lib/queue_interrupted_probe.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

run_probe() {
    python3 "$PROBE" "$SCRIPT" "$1" 2>/dev/null
}

echo "a marker left by a killed attempt on the SAME head is booked, then cleared:"
out="$(run_probe retroactive-booking)"
line1="$(sed -n '1p' <<<"$out")"
line2="$(sed -n '2p' <<<"$out")"
line3="$(sed -n '3p' <<<"$out")"
nlines="$(grep -c . <<<"$out" || true)"
assert_eq "exactly 3 state saves (booking, eager stamp, terminal outcome)" "$nlines" "3"
assert_eq "booked as an ordinary failed attempt, cause interrupted" \
  "$line1" "last_status=failed fail_cause=interrupted attempt_count=1 in_flight=no"
assert_eq "eager stamp lands on top without disturbing the booking" \
  "$line2" "last_status=failed fail_cause=interrupted attempt_count=1 in_flight=yes"
assert_eq "the new attempt's own outcome clears the marker" \
  "$line3" "last_status=processed fail_cause=<none> attempt_count=<none> in_flight=no"

echo
echo "a marker for a DIFFERENT head (a push landed since the kill) is not booked:"
out="$(run_probe stale-head)"
line1="$(sed -n '1p' <<<"$out")"
line2="$(sed -n '2p' <<<"$out")"
nlines="$(grep -c . <<<"$out" || true)"
assert_eq "only 2 state saves (eager stamp, terminal outcome) — no phantom booking" "$nlines" "2"
assert_eq "no phantom failure recorded against the stale head" \
  "$line1" "last_status=<none> fail_cause=<none> attempt_count=<none> in_flight=yes"
assert_eq "the new attempt (on the real current head) completes normally" \
  "$line2" "last_status=processed fail_cause=<none> attempt_count=<none> in_flight=no"

echo
echo "repeated interruptions accumulate toward MAX_FAIL_ATTEMPTS like any other failure:"
out="$(run_probe dead-letter-climb)"
t1="$(sed -n '1p' <<<"$out")"; t2="$(sed -n '2p' <<<"$out")"; t3="$(sed -n '3p' <<<"$out")"
t4="$(sed -n '4p' <<<"$out")"; t5="$(sed -n '5p' <<<"$out")"
assert_eq "tick 1: first kill just leaves the eager stamp, nothing to book yet" "$t1" "0 False 0"
assert_eq "tick 2: first interruption booked" "$t2" "1 False 0"
assert_eq "tick 3: second interruption booked" "$t3" "2 False 0"
assert_eq "tick 4: third interruption crosses MAX_FAIL_ATTEMPTS=3, notifies once" "$t4" "3 True 1"
assert_eq "tick 5: stays dead-lettered, does not re-notify" "$t5" "4 True 1"

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
