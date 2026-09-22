#!/usr/bin/env bash
#
# test-denied-prs.sh — ga-nosd7s: denied-prs.txt entries must be visible, with
# a machine-readable reason, instead of a bare `continue` with zero trace.
#
# Companion to test-dead-letter-queue.sh, which covers the OTHER queue-exit
# mechanism -- deliberately: a denied PR and a dead-lettered PR both stop
# appearing in the sweep, but they are not the same thing (see
# docs/denied-prs.md), and this file never touches dead-letter state.
#
# THREE THINGS THIS COVERS
#
#   PARSING    — denylist_report() recovers the right reason from the
#                comment lines ALREADY written above each entry, never
#                misattributes a generic header, and never guesses.
#   LISTING    — --list-denied (plain + --json) surfaces that report, and
#                needs no queue state to exist (unlike --list-dead-letters).
#   TRACE      — queued_prs() counts and logs a denial, instead of silently
#                dropping the PR with no signal anywhere.
#
# NOTHING HERE TOUCHES LIVE STATE. Every case runs against a fixture city root
# under the suite's temp root, same discipline as test-dead-letter-queue.sh.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
QUEUE="$PACK_DIR/scripts/order-review-queue.py"
CMD="$PACK_DIR/commands/denied-prs.sh"

source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_contains() {
    if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "output missing '$3'"; fi
}
assert_not_contains() {
    if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "output unexpectedly contains '$3'"; fi
}

CITY="$(mpr_test_tmpdir denied-prs)"
STATE_DIR="$CITY/.gc/state/maintainer-pr-review"
mkdir -p "$STATE_DIR"
DENYFILE="$STATE_DIR/denied-prs.txt"

# The queue script resolves BOTH the state file and the denylist from the city
# root, so pointing GC_CITY_ROOT at the fixture is all the isolation needed.
unset ARTIFACT_ROOT
export GC_CITY_ROOT="$CITY"
q() { python3 "$QUEUE" "$@" 2>&1; }

echo "== 1. --list-denied needs no queue state (unlike --list-dead-letters) =="

# No order-queue-state.json anywhere under $STATE_DIR. --list-dead-letters
# would refuse with "no queue state at ..." here (test-dead-letter-queue.sh
# section 1) -- --list-denied reads a completely different file and must not
# inherit that gate.
rm -f "$STATE_DIR/order-queue-state.json"
out="$(q --list-denied)"; rc=$?
assert_eq "runs clean with no state file" "$rc" "0"
assert_not_contains "does not claim a missing queue state" "$out" "no queue state"

echo
echo "== 2. LISTING: empty/missing denylist =="

rm -f "$DENYFILE"
out="$(q --list-denied)"
assert_contains "no file at all reads as an empty list, not an error" "$out" "No denied PRs."

: > "$DENYFILE"
out="$(q --list-denied)"
assert_contains "an empty file also reads as an empty list" "$out" "No denied PRs."

echo
echo "== 3. PARSING: reason attribution =="

cat > "$DENYFILE" <<'FIXTURE'
# denied-prs.txt fixture -- comment lines are '#'; a blank line separates the
# generic header from every entry below. This header never repeats a specific
# ref and must never be misattributed as anyone's reason.
# Generic header continues here.

# alice, 2026-01-01
# acme/widget#20: author requested we hold off pending a security review.
# TO UNDO: once the review lands and this comment is removed.
acme/widget#20

# bob, 2026-01-02 -- this comment never names its own entry's ref
#   (deliberately, to test that a non-mentioning block yields no reason)
acme/widget#21

acme/widget#22
FIXTURE

out="$(q --list-denied)"
assert_contains "well-formed entry: reason present" "$out" "acme/widget#20"
assert_contains "well-formed entry: reason text carried through" "$out" \
    "author requested we hold off pending a security review."
assert_contains "well-formed entry: multi-line comment is joined" "$out" \
    "TO UNDO: once the review lands and this comment is removed."
assert_not_contains "well-formed entry: the ref is not doubled in the reason" "$out" \
    "acme/widget#20: acme/widget#20"
assert_not_contains "the generic header is never misattributed" "$out" \
    "Generic header continues here"

json="$(q --list-denied --json)"
reason20="$(printf '%s' "$json" | python3 -c '
import json,sys
rows = json.load(sys.stdin)
row = next(r for r in rows if r["pr"] == "acme/widget#20")
print(row["reason"] or "")')"
assert_eq "the date-only line ('alice, 2026-01-01') is excluded from the reason" \
    "${reason20:0:6}" "author"

reason21="$(printf '%s' "$json" | python3 -c '
import json,sys
rows = json.load(sys.stdin)
row = next(r for r in rows if r["pr"] == "acme/widget#21")
print(row["reason"])')"
assert_eq "a comment that never mentions its own ref yields no reason" "$reason21" "None"

reason22="$(printf '%s' "$json" | python3 -c '
import json,sys
rows = json.load(sys.stdin)
row = next(r for r in rows if r["pr"] == "acme/widget#22")
print(row["reason"])')"
assert_eq "an entry with no preceding comment at all yields no reason" "$reason22" "None"

assert_contains "the no-reason case is labelled, not left blank" "$out" "(no reason recorded)"

echo
echo "== 4. PARSING: env-var entries carry no file comment =="

MAINTAINER_PR_REVIEW_DENY_PRS="acme/widget#99, acme/widget#100" out="$(
    GC_CITY_ROOT="$CITY" MAINTAINER_PR_REVIEW_DENY_PRS="acme/widget#99, acme/widget#100" \
        python3 "$QUEUE" --list-denied --json 2>&1
)"
env_count="$(printf '%s' "$out" | python3 -c '
import json,sys
rows = json.load(sys.stdin)
print(sum(1 for r in rows if r["source"].startswith("env:")))')"
assert_eq "both env entries are reported" "$env_count" "2"
env_reason="$(printf '%s' "$out" | python3 -c '
import json,sys
rows = json.load(sys.stdin)
row = next(r for r in rows if r["pr"] == "acme/widget#99")
print(row["reason"])')"
assert_eq "an env entry has no reason (no comment to parse)" "$env_reason" "None"

echo
echo "== 5. --json matches the plain-text listing =="

json="$(q --list-denied --json)"
row_count="$(printf '%s' "$json" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
assert_eq "--json emits one row per file entry" "$row_count" "3"

echo
echo "== 6. TRACE: queued_prs() counts and logs a denial =="

probe() { python3 "$TEST_DIR/lib/queue_denied_probe.py" "$QUEUE" "$1" 2>/dev/null; }

assert_eq "a denied PR is excluded from the sweep" "$(probe denied_excluded)" "true"
assert_eq "the exclusion count is logged" "$(probe logs_count)" "true"
assert_eq "the trace names the command to see why" "$(probe logs_names_command)" "true"
assert_eq "a tick that denies nothing stays silent" "$(probe silent_when_none_denied)" "true"
assert_eq "a denied PR is never ALSO counted as stale" "$(probe denial_precedes_stale_check)" "true"

echo
echo "== 7. CONTRACT: the operator command is wired =="

if grep -q 'name = "denied-prs"' "$PACK_DIR/pack.toml"; then
    record_pass "denied-prs is registered in pack.toml"
else
    record_fail "denied-prs is registered in pack.toml" "no [[commands]] entry"
fi
if [[ -x "$CMD" ]]; then record_pass "commands/denied-prs.sh is executable"
else record_fail "commands/denied-prs.sh is executable" "not executable"; fi

out="$(bash "$CMD" --help 2>&1)"
assert_contains "--help documents --json" "$out" "--json"
assert_contains "--help states the command is read-only" "$out" "read-only"

echo
echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
