#!/usr/bin/env bash
#
# test-dead-letter-recovery.sh — gm-cyzfs3: a review that RAN TO COMPLETION must
# never be thrown away, and a review that did NOT must never be adopted.
#
# THE INCIDENT
#
# review-pr.sh is `set -euo pipefail` and its final statement is `echo "$RUN_DIR"`
# — the only channel by which a finished review reaches run-pr. run-pr captured
# that stdout with `tail -n 1` and never inspected review-pr's exit status, so a
# non-zero exit ANYWHERE after synthesis lost the handoff: run-pr reported
# "review-pr did not return a run directory", exited 1, and the order queue booked
# a failed attempt against a review that had actually succeeded. Five of those and
# order-review-queue.py dead-letters the PR permanently — re-picked only if its
# head SHA changes, i.e. only if a contributor pushes for unrelated reasons.
#
# Measured on the live queue 2026-08-20: 19 dead-lettered PRs, 12 carrying a
# COMPLETE review on disk (contributor-draft.md + gh-review-body.md +
# publish-instructions.md all written), one of them category=auto-merge.
#
# THE TWO HALVES THIS GUARDS, AND WHY THE SECOND IS THE DANGEROUS ONE
#
#   RECOVERY  — a phase=completed run whose decision matches this PR is adopted.
#   REFUSAL   — anything else stays a failure.
#
# The refusal half is load-bearing for correctness, not tidiness. Two gates MUTATE
# `category` in review-decision.json AFTER synthesis writes it — the CodeQL veto
# and the human-review hold, both in review-pr.sh well before its
# write_runner_status "completed". Adopting a run that stopped before them would
# act on a PRE-VETO category and could merge something the veto held. And the
# pr_number/repo cross-check matters because `runs/latest` is a rewritten symlink:
# adopting the wrong run dir would publish one contributor's review onto another's
# PR.
#
# The lib is sourced directly. No orchestrator run, no network, no model call.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/review-failure-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/review-failure-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

# Status-only wrapper: the function prints the run dir by design, so an
# unwrapped assertion would leak the payload into the test log.
salvage_quiet() { mpr_salvage_completed_run "$@" >/dev/null 2>&1; }
assert_salvages() {
    local n="$1"; shift
    if salvage_quiet "$@"; then record_pass "$n"; else record_fail "$n" "expected salvage, got refusal"; fi
}
assert_refuses() {
    local n="$1"; shift
    if salvage_quiet "$@"; then record_fail "$n" "expected REFUSAL, but the run was adopted"; else record_pass "$n"; fi
}

ROOT="$(mpr_test_tmpdir dead-letter-recovery)"
# The head every fixture review is "of", unless a case overrides it.
HEAD="1111111111111111111111111111111111111111"

# make_run ROOT OWNER REPO PR STAMP PHASE [DECISION_PR] [DECISION_REPO] [CATEGORY] [HEAD]
#   Build a run dir. A DECISION_PR of "-" omits review-decision.json entirely.
make_run() {
    local root="$1" owner="$2" repo="$3" pr="$4" stamp="$5" phase="$6"
    # ${9-...} not ${9:-...}: an intentionally EMPTY category must stay empty,
    # or the empty-category refusal case can never fire.
    local dpr="${7:-$pr}" drepo="${8:-$owner/$repo}" dcat="${9-fix-merge}"
    local dhead="${10:-$HEAD}"
    local rd="$root/${owner}-${repo}/pr-${pr}/runs/${stamp}"
    mkdir -p "$rd"
    printf '{"headRefOid":"%s","number":"%s"}\n' "$dhead" "$pr" > "$rd/metadata.json"
    printf '{"phase":"%s","qwen":"completed","claude":"completed","codex":"completed"}\n' \
        "$phase" > "$rd/runner-status.json"
    if [[ "$dpr" != "-" ]]; then
        printf '{"repo":"%s","pr_number":"%s","category":"%s","has_fix_plan":true,"author_login":"someone"}\n' \
            "$drepo" "$dpr" "$dcat" > "$rd/review-decision.json"
    fi
    ln -sfn "$stamp" "$root/${owner}-${repo}/pr-${pr}/runs/latest"
    printf '%s' "$rd"
}

echo "== 1. RECOVERY: a completed run is adopted =="

RD="$(make_run "$ROOT" acme widget 100 20260820T010000Z completed)"
assert_salvages "completed run with matching decision is salvaged" \
    "$ROOT" acme widget 100 "$HEAD"
assert_eq "salvage echoes the run dir it adopted" \
    "$(mpr_salvage_completed_run "$ROOT" acme widget 100 "$HEAD" 2>/dev/null)" "$RD"

# Every decision category a completed run can carry is recoverable: the category
# is what run-pr acts on DOWNSTREAM, not a filter on whether the run is usable.
# auto-merge is called out because it is the costliest verdict to discard — one
# was sitting in the live dead-letter queue.
pr_n=100
for cat in auto-merge fix-merge cherry-pick request-changes close-superseded \
           needs-architectural-review; do
    pr_n=$((pr_n + 1))
    make_run "$ROOT" acme widget "$pr_n" 20260820T010000Z completed "$pr_n" acme/widget "$cat" >/dev/null
    assert_salvages "a completed '$cat' verdict is recoverable" "$ROOT" acme widget "$pr_n" "$HEAD"
done

echo
echo "== 2. REFUSAL: an incomplete run is never adopted =="

# Both of these were observed live in the same sweep and must stay failures.
make_run "$ROOT" acme widget 200 20260820T010000Z intake-only >/dev/null
assert_refuses "phase=intake-only is refused (live case: gascity#4901)" \
    "$ROOT" acme widget 200 "$HEAD"

make_run "$ROOT" acme widget 201 20260820T010000Z failed - >/dev/null
assert_refuses "phase=failed with no decision is refused (live case: gascity#3825)" \
    "$ROOT" acme widget 201 "$HEAD"

make_run "$ROOT" acme widget 202 20260820T010000Z synthesizing >/dev/null
assert_refuses "phase=synthesizing is refused — the veto gate has not run yet" \
    "$ROOT" acme widget 202 "$HEAD"

make_run "$ROOT" acme widget 203 20260820T010000Z completed - >/dev/null
assert_refuses "completed but review-decision.json ABSENT is refused" \
    "$ROOT" acme widget 203 "$HEAD"

echo
echo "== 3. REFUSAL: a decision belonging to a DIFFERENT PR is never adopted =="

# runs/latest is a symlink the pipeline rewrites; adopting the wrong run dir
# would publish one contributor's review onto another contributor's PR.
make_run "$ROOT" acme widget 300 20260820T010000Z completed 999 >/dev/null
assert_refuses "decision pr_number mismatch is refused" \
    "$ROOT" acme widget 300 "$HEAD"

make_run "$ROOT" acme widget 301 20260820T010000Z completed 301 other/repo >/dev/null
assert_refuses "decision repo mismatch is refused" \
    "$ROOT" acme widget 301 "$HEAD"

make_run "$ROOT" acme widget 302 20260820T010000Z completed 302 acme/widget "" >/dev/null
assert_refuses "empty category is refused — run-pr has nothing to act on" \
    "$ROOT" acme widget 302 "$HEAD"

echo
echo "== 3b. REFUSAL: a review of a DIFFERENT head is never adopted =="

# A verdict describes the code it read. This is the same invariant --use-verdict
# enforces (gm-vg294) — except that there a human may override it with
# --pin-stale-ok, and here nobody is watching, so there is no override.
OLD_HEAD="9999999999999999999999999999999999999999"

make_run "$ROOT" acme widget 350 20260820T010000Z completed 350 acme/widget fix-merge "$OLD_HEAD" >/dev/null
assert_refuses "a completed review of a STALE head is refused" \
    "$ROOT" acme widget 350 "$HEAD"

# THE CASE THIS GATE ACTUALLY EXISTS FOR, and the one a phase/pr check alone
# misses entirely: the contributor force-pushes, review-pr then fails EARLY and
# leaves no new run dir, so `runs/latest` still points at the COMPLETED run from
# the previous head. Every other condition passes — completed, right PR, real
# category — and adopting it would apply a review of one diff to another.
# Caught live: gascity#3657's on-disk review is of head bb1e3dce0 while its queue
# entry is stuck on 1f5b6991f.
make_run "$ROOT" acme widget 351 20260819T010000Z completed 351 acme/widget fix-merge "$OLD_HEAD" >/dev/null
assert_refuses "a completed run left over from BEFORE a force-push is refused" \
    "$ROOT" acme widget 351 "$HEAD"
assert_salvages "...and the same run IS adopted for the head it actually reviewed" \
    "$ROOT" acme widget 351 "$OLD_HEAD"

# Fail closed rather than skipping the check when the head cannot be established.
make_run "$ROOT" acme widget 352 20260820T010000Z completed >/dev/null
assert_refuses "an UNRESOLVABLE live head is refused, never waved through" \
    "$ROOT" acme widget 352 ""

rm -f "$ROOT/acme-widget/pr-352/runs/20260820T010000Z/metadata.json"
assert_refuses "a run dir with no metadata.json is refused" \
    "$ROOT" acme widget 352 "$HEAD"

echo
echo "== 4. REFUSAL: nothing on disk at all =="

assert_refuses "a PR with no run dir at all is refused" "$ROOT" acme widget 404 "$HEAD"
assert_refuses "a nonexistent artifact root is refused" "$ROOT/nope" acme widget 100 "$HEAD"
assert_refuses "missing arguments are refused rather than guessed at" "$ROOT" "" "" ""

echo
echo "== 5. NEWEST RUN WINS =="

# An older failed attempt must not mask a newer completed one, and — more
# importantly — a newer FAILED run must not be masked by an older completed one.
make_run "$ROOT" acme widget 500 20260819T010000Z failed - >/dev/null
make_run "$ROOT" acme widget 500 20260820T010000Z completed >/dev/null
assert_salvages "newer completed run wins over an older failed one" \
    "$ROOT" acme widget 500 "$HEAD"

make_run "$ROOT" acme widget 501 20260819T010000Z completed >/dev/null
make_run "$ROOT" acme widget 501 20260820T010000Z failed - >/dev/null
assert_refuses "newer FAILED run is not masked by an older completed one" \
    "$ROOT" acme widget 501 "$HEAD"

echo
echo "== 6. CONTRACT: run-pr wires the salvage in before it gives up =="

if grep -q 'mpr_salvage_completed_run' "$RUN_PR"; then
    record_pass "run-pr.sh calls mpr_salvage_completed_run"
else
    record_fail "run-pr.sh calls mpr_salvage_completed_run" "no call site found"
fi

# The salvage must be ATTEMPTED BEFORE the give-up message, or it is decoration.
salvage_line="$(grep -n 'mpr_salvage_completed_run' "$RUN_PR" | head -n 1 | cut -d: -f1)"
giveup_line="$(grep -n 'review-pr did not return a run directory' "$RUN_PR" | head -n 1 | cut -d: -f1)"
if [[ -n "$salvage_line" && -n "$giveup_line" && "$salvage_line" -lt "$giveup_line" ]]; then
    record_pass "salvage is attempted before run-pr reports failure"
else
    record_fail "salvage is attempted before run-pr reports failure" \
        "salvage at line ${salvage_line:-none}, give-up at line ${giveup_line:-none}"
fi

# The give-up path must survive: a salvage that silently swallowed a genuine
# failure would be worse than the bug it fixes.
if grep -q 'mpr_review_failure_report' "$RUN_PR"; then
    record_pass "the genuine-failure diagnosis path is still reachable"
else
    record_fail "the genuine-failure diagnosis path is still reachable" "mpr_review_failure_report call gone"
fi

echo
echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
