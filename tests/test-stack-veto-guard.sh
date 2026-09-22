#!/usr/bin/env bash
#
# test-stack-veto-guard.sh — the gm-btjtj4 interim guard for gm-moc1cj.
#
# Every stack-reviewed PR's review-decision.json is missing `.codeql` /
# `.docs_render` entirely — stack-review.sh's patch loop never sets them, and
# the only code that does (review-pr.sh's veto guards) never runs for a stack
# member. mpr_stack_veto_unevaluated_hold() is the one thing standing between
# that gap and a stack-sourced auto-merge sailing past an unevaluated
# CodeQL/docs-render gate. The thing worth guarding is the PRESENCE check: it
# must hold on "never computed" (key absent) but stay silent on a genuinely
# evaluated `false` (key present, value false) — get that backwards and this
# either never fires (the bug it exists to catch) or fires forever even after
# gm-moc1cj's real fix lands and starts writing honest verdicts.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/stack-veto-guard-lib.sh"

source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/stack-veto-guard-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_hold() {
    local name="$1" run_dir="$2"
    if mpr_stack_veto_unevaluated_hold "$run_dir"; then record_pass "$name"
    else record_fail "$name" "expected a hold (exit 0), got a pass-through"; fi
}
assert_no_hold() {
    local name="$1" run_dir="$2"
    if mpr_stack_veto_unevaluated_hold "$run_dir"; then record_fail "$name" "expected no hold (exit 1), function held"
    else record_pass "$name"; fi
}

# write_decision RUN_DIR JSON — writes review-decision.json with exactly JSON.
write_decision() {
    printf '%s' "$2" > "$1/review-decision.json"
}

echo "a stack-sourced merge-intent verdict with an unevaluated veto holds:"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "auto-merge", stack_sub_verdict: true}')"
assert_hold "both veto keys fully absent -> hold [mayor's explicit case]" "$RD"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "auto-merge", stack_sub_verdict: true, codeql: {veto_applied: false}}')"
assert_hold "only .codeql present, .docs_render absent -> still hold" "$RD"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "auto-merge", stack_sub_verdict: true, docs_render: {veto_applied: false}}')"
assert_hold "only .docs_render present, .codeql absent -> still hold" "$RD"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "fix-merge", stack_sub_verdict: true}')"
assert_hold "fix-merge is in scope too, same as auto-merge" "$RD"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "cherry-pick", stack_sub_verdict: true}')"
assert_hold "cherry-pick is in scope too, same as auto-merge" "$RD"

echo
echo "both fields genuinely evaluated does not hold, any boolean value:"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "auto-merge", stack_sub_verdict: true, codeql: {veto_applied: false}, docs_render: {veto_applied: false}}')"
assert_no_hold "both present as false [models the post-gm-moc1cj-fix state] -> no hold" "$RD"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "auto-merge", stack_sub_verdict: true, codeql: {veto_applied: true}, docs_render: {veto_applied: true}}')"
assert_no_hold "both present as true -> no hold (this guard defers to the real vetoes)" "$RD"

echo
echo "out of category scope never holds, regardless of veto state:"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "defer-human", stack_sub_verdict: true}')"
assert_no_hold "non-merge-intent category (defer-human) -> no hold" "$RD"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "request-changes", stack_sub_verdict: true}')"
assert_no_hold "non-merge-intent category (request-changes) -> no hold" "$RD"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{stack_sub_verdict: true}')"
assert_no_hold "category field absent entirely -> no hold" "$RD"

echo
echo "not stack-sourced never holds — the ordinary per-PR path is untouched:"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "auto-merge"}')"
assert_no_hold "stack_sub_verdict key absent entirely -> no hold" "$RD"

RD="$(mpr_test_tmpdir case)"
write_decision "$RD" "$(jq -n '{category: "auto-merge", stack_sub_verdict: false}')"
assert_no_hold "stack_sub_verdict explicitly false -> no hold" "$RD"

echo
echo "an unreadable run dir refuses cleanly rather than crashing:"

RD="$(mpr_test_tmpdir case)"
assert_no_hold "no review-decision.json at all -> no hold, not a crash" "$RD"

echo
echo "stack-veto-guard: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
