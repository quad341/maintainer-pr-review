#!/usr/bin/env bash
#
# test-push-denial-local-gates.sh — gm-rs9w6: a LOCAL pre-push hook rejection is
# not a transient publish failure.
#
# gm-9m53s taught mpr to tell a permanent 403 from a transient blip. It did not
# cover the other way a push dies: our OWN pre-push hooks rejecting it before a
# packet ever leaves the machine. Both remaining cases fell through to
# `transient`, which promises a retry that cannot help:
#
#   #4760  push-gate-lock tests: 47 passed, 4 failed
#          make: *** [Makefile:423: test-fast-parallel] Error 123
#          -> the FIX ITSELF fails tests. Retrying runs the same code and fails
#             identically. Worse, the hold text called this fix "verified".
#
#   #4727  push-ownership-guard: BLOCKED — bd show ga-kt5hcr unreachable after
#          3 attempts
#          -> infrastructure, not code. A retry genuinely can succeed once the
#             store is reachable, so this stays retryable — but it must not be
#             described as a network/publish problem, because the operator fix
#             is "get bd back", not "push again".
#
# The distinction matters because the two demand opposite responses, and the
# single `transient` bucket recommended the wrong one for both.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
. "$PACK_DIR/scripts/push-denial-lib.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

ROOT="$(mpr_test_tmpdir)"
mk() { printf '%s\n' "$2" > "$ROOT/$1"; echo "$ROOT/$1"; }

echo "local test-gate rejection:"
# Verbatim from #4760's fix-executor.stderr.txt.
F="$(mk gate.txt 'Auto-merging cmd/gc/session_reconciler.go
push-gate-lock tests: 47 passed, 4 failed
One or more fast jobs failed; logs are in /var/tmp/gc-local-tests.HPZN90
make: *** [Makefile:423: test-fast-parallel] Error 123
error: failed to push some refs to '"'"'https://github.com/gastownhall/gascity.git'"'"'')"
assert_eq "classified as local_gate_failed" "$(mpr_push_failure_class "$F")" "local_gate_failed"
if mpr_push_failure_is_permanent "$(mpr_push_failure_class "$F")"; then
    record_pass "a failing test gate is NOT retryable"
else
    record_fail "a failing test gate is NOT retryable" "same code, same tests, same failure — a retry cannot help"
fi
# The load-bearing consequence: this fix must never be described as verified.
if mpr_push_failure_fix_is_unverified "$(mpr_push_failure_class "$F")"; then
    record_pass "test-gate failure marks the fix UNVERIFIED"
else
    record_fail "test-gate failure marks the fix UNVERIFIED" "the hold would keep claiming 'applied + verified'"
fi

echo "local guard block (infrastructure):"
# Verbatim from #4727's fix-executor.stderr.txt.
G="$(mk guard.txt 'warning: account '"'"'james'"'"' home_dir is world-readable
push-ownership-guard: BLOCKED — bd show ga-kt5hcr unreachable after 3 attempts; re-run the push first — if it keeps failing, bd/Dolt needs attention. Last resort: git push --no-verify
error: failed to push some refs to '"'"'https://github.com/gastownhall/gascity.git'"'"'')"
assert_eq "classified as local_guard_blocked" "$(mpr_push_failure_class "$G")" "local_guard_blocked"
if mpr_push_failure_is_permanent "$(mpr_push_failure_class "$G")"; then
    record_fail "a blocked guard stays retryable" "the store can come back; this must not be terminal"
else
    record_pass "a blocked guard stays retryable"
fi
# But the fix itself was never disproven here — only the push was blocked.
if mpr_push_failure_fix_is_unverified "$(mpr_push_failure_class "$G")"; then
    record_fail "guard block does NOT impugn the fix" "nothing about the fix failed; only the guard could not run"
else
    record_pass "guard block does NOT impugn the fix"
fi

echo "existing classes must not regress (gm-9m53s):"
P="$(mk perm.txt 'remote: Permission to Larkspur_Collective/gascity.git denied to quad341.
fatal: unable to access '"'"'https://github.com/Larkspur_Collective/gascity.git/'"'"': The requested URL returned error: 403')"
assert_eq "403 still permanent_denial" "$(mpr_push_failure_class "$P")" "permanent_denial"
S="$(mk stale.txt ' ! [rejected]          HEAD -> feat/x (stale info)
error: failed to push some refs')"
assert_eq "stale lease still stale_lease" "$(mpr_push_failure_class "$S")" "stale_lease"
B="$(mk prot.txt 'remote: error: GH006: Protected branch update failed')"
assert_eq "protected branch unchanged" "$(mpr_push_failure_class "$B")" "protected_branch"
N="$(mk net.txt 'fatal: unable to access: Could not resolve host: github.com')"
assert_eq "genuine network still transient" "$(mpr_push_failure_class "$N")" "transient"
E="$(mk empty.txt '')"
assert_eq "empty stderr still transient" "$(mpr_push_failure_class "$E")" "transient"

echo "ordering: a test-gate failure outranks the trailing generic push error"
# The generic "error: failed to push" line follows EVERY case, so the specific
# local signature must win regardless of line order.
O="$(mk order.txt 'error: failed to push some refs
make: *** [Makefile:423: test-fast-parallel] Error 123')"
assert_eq "specific signature wins over generic" "$(mpr_push_failure_class "$O")" "local_gate_failed"

echo "hold reason must match the cause:"
GR="$(mpr_push_denial_hold_reason local_gate_failed abcdef1234567890)"
case "$GR" in
    *"transient"*) record_fail "gate hold reason drops 'transient'" "still calls a deterministic test failure transient" ;;
    *) record_pass "gate hold reason drops 'transient'" ;;
esac
# Assert the CLAIM, not the substring: "NOT verified" legitimately contains
# "verified". The failure mode we care about is the affirmative claim.
case "$GR" in
    *"applied + verified"*) record_fail "gate hold reason drops the 'verified' claim" "still asserts the fix was verified: $GR" ;;
    *"NOT verified"*) record_pass "gate hold reason drops the 'verified' claim" ;;
    *) record_fail "gate hold reason drops the 'verified' claim" "says nothing about verification either way: $GR" ;;
esac
# Again the claim, not the word: "DO NOT retry" contains "retry".
case "$GR" in
    *"Held for a maintainer-side merge retry"*|*"retry the merge"*|*"can succeed"*)
        record_fail "gate hold reason offers no retry" "invites a retry that reruns the same failing tests: $GR" ;;
    *"DO NOT retry"*) record_pass "gate hold reason offers no retry" ;;
    *) record_fail "gate hold reason offers no retry" "does not explicitly warn against a retry: $GR" ;;
esac

BR="$(mpr_push_denial_hold_reason local_guard_blocked abcdef1234567890)"
case "$BR" in
    *"network"*) record_fail "guard hold reason is not called network" "a blocked guard is not a network problem" ;;
    *) record_pass "guard hold reason is not called network" ;;
esac
case "$BR" in
    *"guard"*|*"Guard"*) record_pass "guard hold reason names the guard" ;;
    *) record_fail "guard hold reason names the guard" "operator cannot tell what to fix: $BR" ;;
esac
# gm-9hkg42: order-review-queue.py only auto-retries a human_hold whose reason
# starts "infra-failure: " (gm-8zz8qa's block) — recording it as "failed"
# instead of "processed" so ordinary backoff re-picks the PR. Without this
# prefix a push-blocked (LOCAL GUARD) hold is text-only and nothing ever
# retries it, which is the whole bug: three fixes banked as bundles and never
# replayed (#4772, #4882, #4976).
case "$BR" in
    "infra-failure: "*) record_pass "guard hold reason carries the infra-failure retry prefix" ;;
    *) record_fail "guard hold reason carries the infra-failure retry prefix" "queue never auto-retries this hold without the 'infra-failure: ' prefix (gm-9hkg42): $BR" ;;
esac

echo "ownership-aware hold text (gm-h5kb9g):"
# gastownhall/gascity#4933: a push denial on OUR OWN PR must not read as a
# contributor-facing event. IS_OWN (8th positional arg) swaps in ownership-
# neutral phrasing; the calls above (7 args, default "false") must keep
# reproducing byte-for-byte identical text.
own_GR="$(mpr_push_denial_hold_reason local_gate_failed abcdef1234567890 "" "" "" "" "" true)"
case "$own_GR" in
    *"contributor"*) record_fail "own gate hold reason drops 'contributor'" "this is our own PR, there is no contributor to misattribute to: $own_GR" ;;
    *) record_pass "own gate hold reason drops 'contributor'" ;;
esac
case "$own_GR" in
    *"our own PR"*) record_pass "own gate hold reason names the PR as our own" ;;
    *) record_fail "own gate hold reason names the PR as our own" "$own_GR" ;;
esac
# The class-invariant hard constraints must hold regardless of IS_OWN.
case "$own_GR" in
    *"DO NOT retry"*) record_pass "own gate hold reason still offers no retry" ;;
    *) record_fail "own gate hold reason still offers no retry" "$own_GR" ;;
esac
case "$own_GR" in
    *"NOT verified"*) record_pass "own gate hold reason still drops the 'verified' claim" ;;
    *) record_fail "own gate hold reason still drops the 'verified' claim" "$own_GR" ;;
esac
explicit_false_GR="$(mpr_push_denial_hold_reason local_gate_failed abcdef1234567890 "" "" "" "" "" false)"
assert_eq "own_false_matches_default_omitted_gate" "$GR" "$explicit_false_GR"

own_BR="$(mpr_push_denial_hold_reason local_guard_blocked abcdef1234567890 "" "" "" "" "" true)"
case "$own_BR" in
    "infra-failure: "*) record_pass "own guard hold reason keeps the infra-failure retry prefix" ;;
    *) record_fail "own guard hold reason keeps the infra-failure retry prefix" "IS_OWN must not disturb gm-9hkg42's auto-retry prefix: $own_BR" ;;
esac
case "$own_BR" in
    *"NOT the fix and NOT the contributor"*) record_fail "own guard hold reason drops the default not-the-fault phrasing" "this phrasing names a contributor that does not exist here: $own_BR" ;;
    *) record_pass "own guard hold reason drops the default not-the-fault phrasing" ;;
esac
case "$own_BR" in
    *"no contributor either way"*) record_pass "own guard hold reason explains there is no contributor" ;;
    *) record_fail "own guard hold reason explains there is no contributor" "$own_BR" ;;
esac
explicit_false_BR="$(mpr_push_denial_hold_reason local_guard_blocked abcdef1234567890 "" "" "" "" "" false)"
assert_eq "own_false_matches_default_omitted_guard" "$BR" "$explicit_false_BR"

echo "contributor note must not misattribute:"
GN="$(mpr_push_denial_contributor_note local_gate_failed)"
case "$GN" in
    *"transient"*) record_fail "gate note drops 'transient'" "tells the contributor a falsehood" ;;
    *) record_pass "gate note drops 'transient'" ;;
esac
case "$GN" in
    *"nothing is wrong with your change"*|*"Nothing is wrong with your change"*|*"not"*"your"*) record_pass "gate note does not blame the contributor" ;;
    *) record_fail "gate note does not blame the contributor" "our own fix failed our own tests; that is on us: $GN" ;;
esac

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
