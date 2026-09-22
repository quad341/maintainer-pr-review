#!/usr/bin/env bash
#
# test-queue-fetch-completeness.sh — gm-fkovj: the queue must see EVERY open PR,
# not the 100 most recent.
#
# THE BUG
#   fetch_open_prs issued `gh pr list --state open --limit 100`. gh returns the
#   100 MOST RECENT. gastownhall/gascity has 295 open PRs, so measured live:
#       fetched 100, range #4394-#4787, 295 open
#       #2215 / #1310 / #2724 all ABSENT
#   Every open PR below #4394 was invisible to pr_in_scope, the review-requested
#   tier, the contributor-discussion tier, the re-derive tier, dead-lettering and
#   stack detection. Not a backlog — a blind spot. It is why contributor PRs sat
#   untouched since May, and why nine of the ten had gone CONFLICTING by the time
#   anyone looked.
#
#   The failure was SILENT: the 100 it could see were the active recent ones,
#   exactly what a spot-check samples. The invisible tail was old contributor
#   work — the population least likely to complain.
#
# THE RULES
#   1. The fetch limit must be well above any plausible open-PR count.
#   2. If a cap is ever hit, say so. A silent truncation is what caused this.
#   3. A cap must never be recency-ordered without disclosure: with newest-first
#      ordering the tail is unreachable FOREVER, no matter how many ticks run.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

probe() { python3 "$TEST_DIR/lib/queue_fetch_probe.py" "$SCRIPT" "$1" 2>/dev/null; }

echo "fetch limit:"
LIMIT="$(probe limit)"
if [[ -n "$LIMIT" ]] && (( LIMIT >= 1000 )); then
    record_pass "limit is >= 1000 (was 100, against 295 open)"
else
    record_fail "limit is >= 1000 (was 100, against 295 open)" "got '${LIMIT:-<none>}'"
fi

echo "truncation must be disclosed:"
# Return exactly `limit` rows: indistinguishable from "there are more", so it
# must warn rather than silently proceed.
assert_eq "warns when the returned count equals the cap" "$(probe at_cap_warns)" "true"
assert_eq "silent when comfortably under the cap"        "$(probe under_cap_quiet)" "true"

echo "every returned PR is kept (no client-side truncation):"
assert_eq "all fetched rows are returned" "$(probe passthrough)" "true"

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
