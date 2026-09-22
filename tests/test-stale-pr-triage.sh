#!/usr/bin/env bash
#
# test-stale-pr-triage.sh — gm-fkovj: cheap triage for the old tail.
#
# Operator 2026-07-28: "the correct fix is not pagination but to add a separate
# job to cheaper triage and confirm old prs knowing they might not be valid at
# all. Separately we can almost promise they will need a merge/rebase."
#
# WHY CHEAP MATTERS. A full ensemble on a CONFLICTING PR buys nothing: the
# verdict cannot be acted on until a rebase lands, so the review has to happen
# AGAIN afterwards. Measured on the ten oldest push_failed PRs — NINE were
# CONFLICTING. This classifies from metadata already in the queue's fetch, so it
# costs zero model calls.
#
# CLASSES (deliberately few — this is triage, not review):
#   hold               a live mpr human-hold — a verdict already reached and
#                       escalated, wins over every other signal (gm-ouzmyt).
#   needs-rebase       CONFLICTING. Assume this is most of them.
#   likely-abandoned   old, no contributor activity, and no reviewer waiting.
#   still-viable       mergeable and someone is still engaged.
#   unknown            metadata insufficient — never guess.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/stale-pr-triage.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

cls() { python3 "$TEST_DIR/lib/stale_triage_probe.py" "$SCRIPT" "$1" 2>/dev/null; }

echo "classification:"
assert_eq "conflicting -> needs-rebase"          "$(cls conflicting)"  "needs-rebase"
assert_eq "conflicting wins even if discussed"   "$(cls conflicting_active)" "needs-rebase"
assert_eq "commented once then went quiet"       "$(cls abandoned)"     "went-quiet"
# NO comment ever is OUR silence, not theirs. Blaming the contributor here
# would make closing these look justified when we owe them a first reply.
assert_eq "never any comment -> never-engaged"   "$(cls never_engaged)" "never-engaged"
assert_eq "mergeable + recent contributor"       "$(cls viable)"       "still-viable"
assert_eq "mergeable + reviewer requested"       "$(cls requested)"    "still-viable"
assert_eq "UNKNOWN mergeability is not guessed"  "$(cls unknown)"      "unknown"

# gm-ouzmyt: 74 held PRs (up to 114d, 42 external with a ship verdict already
# reached) fell behind the stale-backlog filter because a live hold was never
# in rederive_due()'s "a human is already waiting" exemption, AND the cheap
# triage pass that is the ONLY other lane that ever sees them had no concept
# of a hold at all — it just classified them still-viable/needs-rebase/quiet
# like any other PR, and those classes are silently dropped, not reported.
# HOLD must win over every other signal: it is a verdict already reached and
# escalated to a human, strictly stronger than a mergeable/engagement guess.
echo "hold wins over everything else (gm-ouzmyt):"
assert_eq "held -> hold"                         "$(cls held)"          "hold"
assert_eq "held beats CONFLICTING"               "$(cls held_conflicting)" "hold"
assert_eq "held beats review-requested"          "$(cls held_requested)"   "hold"
assert_eq "held beats recent discussion"         "$(cls held_active_discussion)" "hold"
assert_eq "triage row carries verdict + hold age" "$(cls held_row_fields)" "true"

echo "hold is read from the live artifact tree, not guessed or imported:"
assert_eq "runs/latest symlink is preferred"     "$(cls live_hold_symlink)" "true"
assert_eq "no symlink falls back to lexical newest (gm-2x4t4n)" \
                                                  "$(cls live_hold_lexical_fallback)" "true"
assert_eq "a run with no human-hold.json is not held" \
                                                  "$(cls live_hold_none)" "true"
assert_eq "a PR with no runs dir at all is not held, no crash" \
                                                  "$(cls live_hold_no_pr_dir)" "true"
assert_eq "a torn/corrupt hold file is not held, no crash" \
                                                  "$(cls live_hold_corrupt)" "true"

echo "it must cost nothing:"
assert_eq "no model/ensemble invocation"         "$(cls no_model)"     "true"

echo "output is actionable:"
assert_eq "report groups by class with counts"   "$(cls report_shape)" "true"

# gm-65vnsn: the re-query guard was gated `and not args.json`, but the only
# production caller (stale-triage-report.py) always passes --json — so the
# guard silently never fired for real, and every UNKNOWN PR (including
# never-engaged ones the tool exists to surface) stuck at "unknown" instead
# of resolving on the second, settled pass. Drives main() end-to-end.
echo "--json must still re-query lazily-computed mergeability:"
assert_eq "re-query fires and settles under --json" "$(cls json_requery)" "true"
echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
