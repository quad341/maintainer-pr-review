#!/usr/bin/env bash
#
# test-review-verdict-reuse.sh — gm-wlghkr: a retry of a run whose PRIOR
# attempt already completed a review (but was killed before the fix-executor
# could push) must reuse that verdict instead of re-buying the whole ensemble.
#
# THE PROBLEM
#   gm-o3yvhx made an order-queue kill between "review completed" and
#   "fix-executor pushed" record as a failed attempt (cause "interrupted")
#   rather than a silent terminal adopt, so the queue correctly retries the
#   PR. But retrying re-runs every reviewer and every model call to reach a
#   verdict that already sits on disk, complete, and still describing the
#   current diff — pure waste on a PR that never even reached the fix step.
#
# THE FIX
#   attempt_review_reuse() in commands/run-pr.sh calls the SAME salvage gate
#   gm-cyzfs3 already uses post-hoc (mpr_salvage_completed_run: phase ==
#   "completed", pr/repo/category cross-check, exact head match) from a
#   second, PRE-FLIGHT call site — before either attempt_stack_aware_review
#   or run_review would spend anything. This file does not re-test that
#   gate's identity/freshness rules (test-dead-letter-recovery.sh already
#   covers those exhaustively); it tests the NEW wrapper: that it only fires
#   for the autonomous queue, that it delegates correctly, and that it wires
#   RUN_DIR / RUN_DIR_ADOPTED the same way the existing salvage call does.
#
# The function is extracted from run-pr.sh with the same awk brace-counting
# technique test-run-pr-stack-aware.sh uses, then sourced alongside the REAL
# review-failure-lib.sh (no fake `gc`, no network — mpr_salvage_completed_run
# only reads files).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR_SH="$PACK_DIR/commands/run-pr.sh"
LIB="$PACK_DIR/scripts/review-failure-lib.sh"

source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/review-failure-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

# Extract attempt_review_reuse() into a sourceable fragment — same
# brace-counting approach as test-run-pr-stack-aware.sh.
FRAGMENT="$(mpr_test_tmpdir frag)/attempt_review_reuse.sh"
awk '
    /^attempt_review_reuse\(\) \{/ {
        in_fn = 1; depth = 1; print; next
    }
    in_fn {
        for (i = 1; i <= length($0); i++) {
            c = substr($0, i, 1)
            if (c == "{") depth++
            else if (c == "}") depth--
        }
        print
        if (depth == 0) { in_fn = 0 }
    }
' "$RUN_PR_SH" > "$FRAGMENT"

if [[ ! -s "$FRAGMENT" ]]; then
    echo "extraction failed: attempt_review_reuse not found in $RUN_PR_SH" >&2
    exit 2
fi

bash -n "$FRAGMENT" || {
    echo "extracted fragment has syntax errors" >&2
    cat "$FRAGMENT" >&2
    exit 2
}

# shellcheck disable=SC1090
source "$FRAGMENT"

ROOT="$(mpr_test_tmpdir artifacts)"
HEAD="1111111111111111111111111111111111111111"

# make_run PR STAMP PHASE [HEAD] — a trimmed fixture builder. The identity/
# freshness matrix itself is test-dead-letter-recovery.sh's job; this only
# needs one good run and a couple of clearly-bad ones to prove delegation.
make_run() {
    local pr="$1" stamp="$2" phase="$3" head="${4:-$HEAD}"
    local rd="$ROOT/acme-widget/pr-${pr}/runs/${stamp}"
    mkdir -p "$rd"
    printf '{"headRefOid":"%s","number":"%s"}\n' "$head" "$pr" > "$rd/metadata.json"
    printf '{"phase":"%s"}\n' "$phase" > "$rd/runner-status.json"
    printf '{"repo":"acme/widget","pr_number":"%s","category":"fix-merge","has_fix_plan":true}\n' \
        "$pr" > "$rd/review-decision.json"
    ln -sfn "$stamp" "$ROOT/acme-widget/pr-${pr}/runs/latest"
    printf '%s' "$rd"
}

# reset_globals PR — set up the globals attempt_review_reuse reads/writes,
# as run-pr.sh itself would have them at the dispatch site.
reset_globals() {
    OWNER=acme
    REPO_NAME=widget
    PR_NUMBER="$1"
    ARTIFACT_ROOT="$ROOT"
    RUN_DIR=""
    RUN_DIR_ADOPTED="false"
}

echo "== 1. queue-gated: refuses outright when GC_MPR_QUEUE_RUN is not set =="

RD100="$(make_run 100 20260820T010000Z completed)"
reset_globals 100
unset GC_MPR_QUEUE_RUN
MPR_LIVE_HEAD="$HEAD"
attempt_review_reuse
assert_eq "unset GC_MPR_QUEUE_RUN: return code" "$?" "1"
assert_eq "unset GC_MPR_QUEUE_RUN: RUN_DIR untouched" "$RUN_DIR" ""
assert_eq "unset GC_MPR_QUEUE_RUN: RUN_DIR_ADOPTED untouched" "$RUN_DIR_ADOPTED" "false"

reset_globals 100
GC_MPR_QUEUE_RUN=0
MPR_LIVE_HEAD="$HEAD"
attempt_review_reuse
assert_eq "GC_MPR_QUEUE_RUN=0: return code" "$?" "1"
assert_eq "GC_MPR_QUEUE_RUN=0: RUN_DIR untouched" "$RUN_DIR" ""

echo
echo "== 2. a manual operator re-run never gets silent reuse, even with a perfect run on disk =="

# RD100 above is phase=completed, right PR, right head — mpr_salvage_completed_run
# would happily adopt it. The queue gate must refuse before that function is
# ever consulted, because a human asking for a fresh review and silently
# getting an old verdict back would defeat the ask.
reset_globals 100
unset GC_MPR_QUEUE_RUN
MPR_LIVE_HEAD="$HEAD"
attempt_review_reuse
assert_eq "adoptable run + no queue marker: still refused" "$?" "1"

echo
echo "== 3. unresolvable live head: refuses without consulting the salvage gate =="

reset_globals 100
GC_MPR_QUEUE_RUN=1
MPR_LIVE_HEAD=""
attempt_review_reuse
assert_eq "empty MPR_LIVE_HEAD: return code" "$?" "1"
assert_eq "empty MPR_LIVE_HEAD: RUN_DIR untouched" "$RUN_DIR" ""

echo
echo "== 4. RECOVERY: queue + resolvable head + a fresh completed run => reuse =="

reset_globals 100
GC_MPR_QUEUE_RUN=1
MPR_LIVE_HEAD="$HEAD"
attempt_review_reuse
assert_eq "happy path: return code" "$?" "0"
assert_eq "happy path: RUN_DIR set to the adopted run" "$RUN_DIR" "$RD100"
assert_eq "happy path: RUN_DIR_ADOPTED set (gm-tiyk5y staleness recheck applies)" "$RUN_DIR_ADOPTED" "true"

echo
echo "== 5. REFUSAL: delegation to mpr_salvage_completed_run's own gates still holds =="

make_run 200 20260820T010000Z intake-only >/dev/null
reset_globals 200
GC_MPR_QUEUE_RUN=1
MPR_LIVE_HEAD="$HEAD"
attempt_review_reuse
assert_eq "incomplete phase: return code" "$?" "1"
assert_eq "incomplete phase: RUN_DIR untouched" "$RUN_DIR" ""
assert_eq "incomplete phase: RUN_DIR_ADOPTED untouched" "$RUN_DIR_ADOPTED" "false"

OLD_HEAD="9999999999999999999999999999999999999999"
make_run 201 20260820T010000Z completed "$OLD_HEAD" >/dev/null
reset_globals 201
GC_MPR_QUEUE_RUN=1
MPR_LIVE_HEAD="$HEAD"
attempt_review_reuse
assert_eq "stale head (fix-executor already pushed / force-push): return code" "$?" "1"
assert_eq "stale head: RUN_DIR untouched" "$RUN_DIR" ""

reset_globals 404
GC_MPR_QUEUE_RUN=1
MPR_LIVE_HEAD="$HEAD"
attempt_review_reuse
assert_eq "nothing on disk at all: return code" "$?" "1"

echo
echo "== 6. CONTRACT: run-pr wires reuse in before either ensemble path can spend =="

if grep -q 'attempt_review_reuse()' "$RUN_PR_SH"; then
    record_pass "run-pr.sh defines attempt_review_reuse"
else
    record_fail "run-pr.sh defines attempt_review_reuse" "no definition found"
fi

if grep -Eq 'elif[[:space:]]+attempt_review_reuse;[[:space:]]*then' "$RUN_PR_SH"; then
    record_pass "attempt_review_reuse is wired into the main dispatch"
else
    record_fail "attempt_review_reuse is wired into the main dispatch" "no 'elif attempt_review_reuse; then' found"
fi

# Must sit strictly between the USE_VERDICT check and attempt_stack_aware_review
# — pinning still bypasses reuse entirely (it spends nothing, gm-vg294), and
# reuse must pre-empt stack-aware review too, since that path can itself incur
# a full stack-wide synthesis for a stacked PR.
use_verdict_line="$(grep -n '^if \[\[ -n "\$USE_VERDICT" \]\]; then$' "$RUN_PR_SH" | head -n 1 | cut -d: -f1)"
reuse_call_line="$(grep -n 'elif attempt_review_reuse; then' "$RUN_PR_SH" | head -n 1 | cut -d: -f1)"
stack_call_line="$(grep -n 'elif ! attempt_stack_aware_review; then' "$RUN_PR_SH" | head -n 1 | cut -d: -f1)"
if [[ -n "$use_verdict_line" && -n "$reuse_call_line" && -n "$stack_call_line" \
        && "$use_verdict_line" -lt "$reuse_call_line" \
        && "$reuse_call_line" -lt "$stack_call_line" ]]; then
    record_pass "dispatch order is USE_VERDICT, then reuse, then stack-aware/run_review"
else
    record_fail "dispatch order is USE_VERDICT, then reuse, then stack-aware/run_review" \
        "use_verdict=${use_verdict_line:-none} reuse=${reuse_call_line:-none} stack=${stack_call_line:-none}"
fi

# The queue gate must live INSIDE the function, not rely on a caller to check
# it — any future second call site would otherwise silently lose the guard.
if grep -A3 'attempt_review_reuse() {' "$RUN_PR_SH" | grep -q 'GC_MPR_QUEUE_RUN'; then
    record_pass "the queue-only gate is checked inside attempt_review_reuse itself"
else
    record_fail "the queue-only gate is checked inside attempt_review_reuse itself" "GC_MPR_QUEUE_RUN not checked near the function start"
fi

if grep -q 'mpr_salvage_completed_run' "$RUN_PR_SH"; then
    calls="$(grep -c 'mpr_salvage_completed_run \\' "$RUN_PR_SH")"
    if [[ "$calls" -ge 2 ]]; then
        record_pass "mpr_salvage_completed_run now has (at least) the pre-flight + post-hoc call sites"
    else
        record_fail "mpr_salvage_completed_run now has (at least) the pre-flight + post-hoc call sites" "only $calls call site(s) found"
    fi
else
    record_fail "mpr_salvage_completed_run is still called from run-pr.sh" "no call site found"
fi

echo
echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
