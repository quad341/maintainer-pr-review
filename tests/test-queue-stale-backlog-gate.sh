#!/usr/bin/env bash
#
# test-queue-stale-backlog-gate.sh — gm-fkovj part 2: making the old tail
# VISIBLE must not put it in front of active work.
#
# WHAT WENT WRONG (self-inflicted, same day)
#   Raising the fetch limit fixed the blind spot but had a consequence I did not
#   flag: queued_prs sorts by PR NUMBER ASCENDING within a tier. While the fetch
#   was capped at 100 the set started at #4394, so "lowest number" meant "oldest
#   of the recent". With the full set visible it starts at #27 — so the general
#   sweep would have worked through ~195 stale, mostly-CONFLICTING PRs BEFORE
#   touching anything current. Visibility inverted the priority order.
#
# OPERATOR (2026-07-28): "the correct fix is not pagination but to add a separate
# job to cheaper triage and confirm old prs knowing they might not be valid at
# all. Separately we can almost promise they will need a merge/rebase."
#
# THE RULE
#   Stale PRs stay VISIBLE (a separate cheap triage job needs to enumerate them,
#   and silent invisibility is the original bug) but are excluded from the
#   EXPENSIVE sweep, and the exclusion is COUNTED AND LOGGED — never silent.
#   An explicitly-requested or in-discussion PR is never stale-gated: a human is
#   already waiting on it, whatever its age.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

probe() { python3 "$TEST_DIR/lib/queue_stale_probe.py" "$SCRIPT" "$1" 2>/dev/null; }

echo "updatedAt must be IGNORED (our own labelling bumps it):"
# Every fixture below carries a fresh updatedAt. A gate that reads it would
# call all of them fresh — that is exactly the self-erosion being removed.
assert_eq "old PR with fresh updatedAt is still stale" "$(probe stale)" "false"

echo "stale PRs are excluded from the expensive sweep:"
assert_eq "fresh PR is swept"                 "$(probe fresh)"        "true"
assert_eq "stale PR is NOT swept"             "$(probe stale)"        "false"

echo "a human already waiting always wins over staleness:"
assert_eq "stale + review-requested is swept" "$(probe stale_rr)"     "true"
assert_eq "stale + discussion is swept"       "$(probe stale_disc)"   "true"

echo "the exclusion must be disclosed, not silent:"
assert_eq "skipped count is logged"           "$(probe logs_count)"   "true"

echo "ordering: current work must not sit behind the old tail:"
assert_eq "recent PR precedes old stale one"  "$(probe order)"        "true"
echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
