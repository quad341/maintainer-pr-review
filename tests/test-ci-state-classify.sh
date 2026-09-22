#!/usr/bin/env bash
#
# test-ci-state-classify.sh — exercise the REAL statusCheckRollup classifier
# (scripts/ci-state-lib.sh) over real payload shapes. No network, no models.
#
# WHY THIS FILE EXISTS (gm-zon4pj)
# --------------------------------
# Until this file, nothing in the suite executed the classification rule at all.
# tests/lib/fake-gh.sh answers `gh pr view --json statusCheckRollup` with the
# ALREADY-CLASSIFIED word ("passing"/"failing"/...) — it ignores the --jq
# program it is handed. So every ci-gate test asserted the branch taken GIVEN a
# verdict, and no test ever asked whether the verdict was right. There was not
# one CANCELLED assertion in 40+ test files.
#
# That hole is how mpr came to hold gastownhall/gascity#5003 — an external
# contributor's PR — as a "regression" against a run that had recorded zero
# failures and had not finished.
#
# These tests feed rollup JSON to the classifier directly, so the rule itself is
# under test rather than the plumbing around it.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
PACKS_ROOT="$(cd "$PACK_DIR/.." && pwd)"

# shellcheck source=../scripts/ci-state-lib.sh
. "$PACK_DIR/scripts/ci-state-lib.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# rollup STATE:count [STATE:count ...] -> rollup JSON on stdout
rollup() {
    local entries=() pair state n i
    for pair in "$@"; do
        state="${pair%%:*}"; n="${pair##*:}"
        for ((i = 0; i < n; i++)); do
            entries+=("$(jq -nc --arg s "$state" --arg nm "$state-$i" '{conclusion:$s, name:$nm}')")
        done
    done
    if ((${#entries[@]} == 0)); then
        printf '{"statusCheckRollup":[]}'
    else
        printf '%s\n' "${entries[@]}" | jq -sc '{statusCheckRollup: .}'
    fi
}

assert_state() {
    # $1 case name, $2 expected state, $3 rollup JSON
    local name="$1" want="$2" json="$3" got
    got="$(printf '%s' "$json" | mpr_classify_rollup)"
    [[ "$got" == "$want" ]] \
        && record_pass "$name" \
        || record_fail "$name" "expected '$want', got '$got'"
}

# ---------------------------------------------------------------- the defect --

echo "=== gm-zon4pj: the two defects, as measured on gascity#5003 ==="

# Defect 1 + 2 together, exactly as the mayor measured it at 04:45 PDT:
# 48 SUCCESS / 28 SKIPPED / 1 CANCELLED / 3 pending / 0 FAILURE.
# The old rule returned "failing" here — the failing branch was evaluated before
# the pending branch, and CANCELLED was listed as a failure conclusion. That
# verdict became "treating as regression" in a hold mail sent to a human, 24
# seconds after the cancelled job's completedAt, with two checks still running.
assert_state "5003 mid-run (1 CANCELLED + 3 pending, 0 FAILURE) -> pending, NOT failing" \
    pending "$(rollup SUCCESS:48 SKIPPED:28 CANCELLED:1 IN_PROGRESS:2 QUEUED:1)"

# Defect 1 in isolation: the pure concurrency-supersede shape. Nothing pending,
# nothing failed, one job cancelled because a newer push superseded the run.
# Must NOT be "failing" (no evidence of failure) and must NOT be "passing"
# (the cancelled job's evidence is MISSING, which is not the same as green).
assert_state "lone CANCELLED, rest green -> unknown (evidence missing, not a failure)" \
    unknown "$(rollup SUCCESS:5 SKIPPED:2 CANCELLED:1)"

# Defect 2 in isolation: a genuine failure alongside still-running checks. The
# run is not final, so no verdict may be frozen from it yet. The caller waits
# and re-classifies; when the run settles this same rule returns "failing".
assert_state "real FAILURE + still-pending checks -> pending (do not freeze a partial read)" \
    pending "$(rollup SUCCESS:3 FAILURE:1 IN_PROGRESS:1)"

# ------------------------------------------------------- verdicts still work --

echo "=== the rule still reaches real verdicts ==="

assert_state "all green -> passing"                passing "$(rollup SUCCESS:4 SKIPPED:2 NEUTRAL:1)"
assert_state "settled genuine FAILURE -> failing"  failing "$(rollup SUCCESS:3 FAILURE:1)"
assert_state "ERROR -> failing"                    failing "$(rollup SUCCESS:3 ERROR:1)"
assert_state "ACTION_REQUIRED -> failing"          failing "$(rollup SUCCESS:3 ACTION_REQUIRED:1)"
assert_state "no checks at all -> none"            none    '{"statusCheckRollup":[]}'

# TIMED_OUT stays a failure on purpose: a hung test is real signal about the
# code, unlike a cancellation. Called out in the bead as the one debatable case.
assert_state "TIMED_OUT -> failing (a hung test IS signal, unlike a cancellation)" \
    failing "$(rollup SUCCESS:3 TIMED_OUT:1)"

# A real failure outranks a cancellation once everything has settled — removing
# CANCELLED from the failure set must not suppress a genuine red.
assert_state "CANCELLED alongside a real FAILURE -> failing" \
    failing "$(rollup SUCCESS:3 CANCELLED:1 FAILURE:1)"

# The 5003 shape as it stands AFTER the run finished: the whole workflow run
# concluded `cancelled`, and `CI / required` — the aggregate gate job — reports
# FAILURE because its dependencies were cancelled. This IS classified failing,
# and that is correct: a required check is red. The census below is what makes
# the hold honest about why.
assert_state "5003 settled (derived CI/required FAILURE) -> failing" \
    failing "$(rollup SUCCESS:54 SKIPPED:28 CANCELLED:1 FAILURE:1)"

# ------------------------------------------------------------- malformed in --

echo "=== malformed input fails safe ==="

# Must be "unknown" (the safe lane), never "none" — "none" means "this repo has
# no CI to gate on" and proceeds to merge.
for bad in 'not json' '' '{}' '{"statusCheckRollup":null}'; do
    got="$(printf '%s' "$bad" | mpr_classify_rollup)"
    case "$got" in
        unknown|none)
            if [[ "$bad" == '{}' || "$bad" == '{"statusCheckRollup":null}' ]] && [[ "$got" == "none" ]]; then
                record_pass "malformed '${bad:-<empty>}' -> none (absent rollup, not a verdict)"
            elif [[ "$got" == "unknown" ]]; then
                record_pass "malformed '${bad:-<empty>}' -> unknown (safe lane)"
            else
                record_fail "malformed '${bad:-<empty>}'" "got '$got'"
            fi
            ;;
        passing|failing)
            record_fail "malformed '${bad:-<empty>}'" "fabricated a verdict: '$got'"
            ;;
        *)
            record_fail "malformed '${bad:-<empty>}'" "unexpected '$got'"
            ;;
    esac
done

# ------------------------------------------------------------------ census --

echo "=== every CI hold must carry a census (bead fix #3) ==="

census_json="$(rollup SUCCESS:54 SKIPPED:28 CANCELLED:1 FAILURE:1)"
counts="$(printf '%s' "$census_json" | mpr_rollup_counts)"
for token in "54 SUCCESS" "1 FAILURE" "1 CANCELLED" "28 SKIPPED" "0 pending"; do
    [[ "$counts" == *"$token"* ]] \
        && record_pass "census reports '$token'" \
        || record_fail "census '$token'" "not in: $counts"
done

names="$(printf '%s' '{"statusCheckRollup":[{"conclusion":"FAILURE","name":"CI / required"},{"conclusion":"CANCELLED","name":"cmd/gc product metrics testhook"}]}' | mpr_rollup_failing_names)"
[[ "$names" == "CI / required" ]] \
    && record_pass "failing-names lists the failing check and EXCLUDES the cancelled one" \
    || record_fail "failing-names" "expected 'CI / required', got '$names'"

# --------------------------------------------------- the anti-drift guards --

echo "=== structural guards ==="

# (A) The rule must exist in exactly ONE place. Two copies is not a tidiness
# issue: the gate calls any delta between the gate-time read and the
# synthesis-time read a REGRESSION, so a drifting second copy manufactures
# false regressions against contributors. That is the mechanism of gm-zon4pj.
# Searches all of packs/, not just this pack — the rule drifting into some
# OTHER pack's copy-paste would be just as dangerous and this guard would
# have missed it under the old narrower scope.
copies="$(grep -rl 'statusCheckRollup\[\]? | rollup_state' \
            "$PACKS_ROOT" 2>/dev/null | sort)"
if [[ "$copies" == "$PACK_DIR/scripts/ci-state-lib.sh" ]]; then
    record_pass "classification rule exists in exactly one file"
else
    record_fail "classification rule duplicated" \
        "expected only ci-state-lib.sh, found: ${copies//$'\n'/ }"
fi

# (A2) The Python FAILED_CONCLUSIONS value-literal (gm-6v84sr) must also exist
# in exactly one file — same mechanism as (A), one layer down: the CI-failure
# BUCKET classifier (ci-failure-classifier.py: infra_outage/flake/dismissable/
# pr_caused/real_failure/unknown), not the state classifier (A) covers.
# main-ci-watcher.py used to hand-copy this exact value and had drifted out of
# sync with it before gm-6v84sr consolidated on classifier().FAILED_CONCLUSIONS.
# Restricted to *.py — the bash state-classifier's own failure set is a
# separate concept, already covered by (B).
py_copies="$(grep -rlF '"failure", "cancelled", "timed_out", "action_required"' \
                --include='*.py' "$PACKS_ROOT" 2>/dev/null | sort)"
if [[ "$py_copies" == "$PACK_DIR/scripts/ci-failure-classifier.py" ]]; then
    record_pass "FAILED_CONCLUSIONS value-literal exists in exactly one Python file"
else
    record_fail "FAILED_CONCLUSIONS value-literal duplicated" \
        "expected only ci-failure-classifier.py, found: ${py_copies//$'\n'/ }"
fi

# (B) CANCELLED must not reappear in the failure bucket.
if grep -q 'def is_failure:.*CANCELLED' "$PACK_DIR/scripts/ci-state-lib.sh"; then
    record_fail "CANCELLED back in is_failure" "a cancellation is not a code failure"
else
    record_pass "CANCELLED is not in the is_failure bucket"
fi

# (C) pending must be evaluated BEFORE failing. If that order ever flips back, a
# partial read can be frozen into a verdict again.
order="$(grep -n 'is_pending\|is_failure' "$PACK_DIR/scripts/ci-state-lib.sh" \
         | grep 'then "' | head -2 | sed 's/.*then "//; s/".*//' | tr '\n' ' ')"
[[ "$order" == "pending failing " ]] \
    && record_pass "pending is evaluated before failing" \
    || record_fail "branch order" "expected 'pending failing ', got '$order'"

# (D) THE REVERSE DIRECTION MUST NOT BE "FIXED". rerun_failed_checks() and
# failing_check_names() deliberately DO include cancelled runs — they answer
# "what is worth re-running", not "is this a failure", and a superseded run is
# exactly what you want to re-run. The two questions look alike and have
# opposite right answers, so a future reader tidying CANCELLED out of them
# would be wrong. Lock it.
for fn in rerun_failed_checks failing_check_names; do
    body="$(awk "/^${fn}\(\) \{/,/^\}/" "$PACK_DIR/scripts/ci-gate-lib.sh")"
    [[ "$body" == *'cancelled'* ]] \
        && record_pass "$fn still selects cancelled runs (rerun scope, not failure scope)" \
        || record_fail "$fn" "cancelled was removed — that is the reverse of the gm-zon4pj fix"
done

# (E) Both call sites must actually delegate to the shared lib.
grep -q 'mpr_classify_rollup' "$PACK_DIR/scripts/ci-gate-lib.sh" \
    && record_pass "ci-gate-lib.sh delegates to the shared classifier" \
    || record_fail "ci-gate-lib.sh" "does not call mpr_classify_rollup"
grep -q 'mpr_classify_rollup' "$PACK_DIR/commands/review-pr.sh" \
    && record_pass "review-pr.sh delegates to the shared classifier" \
    || record_fail "review-pr.sh" "does not call mpr_classify_rollup"

echo
echo "passed: $pass   failed: $fail"
(( fail == 0 ))
