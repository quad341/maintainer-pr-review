#!/usr/bin/env bash
#
# test-ci-classification-recorded.sh — the CI classifier's verdict must be
# PERSISTED, not computed and thrown away. (gm-jhd7dl)
#
# WHY THIS EXISTS
#
# ci-failure-classifier computes a bucket and matched_rule for EVERY failing
# check. Until 2026-09-20 the gate read `.eligible` off the response and
# discarded the rest. Measured that day: across every run dir this city has
# ever produced there was NOT ONE recorded classifier verdict — the only files
# on disk containing a bucket string were copies of the classifier's own source
# in worktrees.
#
# That is a measurement gap with a decision attached. "Should a probabilistic
# classifier sit behind this decision point?" is answerable only from the rate
# at which the deterministic rules fall through to `unknown` — and that rate was
# unobservable. The same argument the jev substrate was built on applies here
# and is why this is worth a guard: THE LOG IS THE DELIVERABLE.
#
# The two properties pinned below are the ones that decay under later edits:
#   1. the verdict is written at all, with the per_check buckets intact — a
#      record of only `.eligible` would answer nothing;
#   2. writing it is BEST-EFFORT and can never change a gate outcome. A logging
#      failure that flipped a merge decision would be far worse than the gap
#      this closes.

set -uo pipefail

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/ci-gate-lib.sh"
if [[ ! -r "$LIB" ]]; then
    echo "  FAIL lib-present — not readable: $LIB"
    echo; echo "ci-classification recording: 0 passed, 1 failed"; exit 1
fi

echo "=== the verdict is persisted, with per_check intact ==="

if grep -q 'ci-classification.jsonl' "$LIB"; then
    record_pass "verdict is written to ci-classification.jsonl"
else
    record_fail "verdict is written to ci-classification.jsonl" "no write found in $LIB"
fi

# per_check is the whole point: .eligible alone cannot tell you which rule fired
# or how often nothing did.
if grep -q 'per_check' "$LIB"; then
    record_pass "per_check buckets are retained, not just .eligible"
else
    record_fail "per_check buckets are retained, not just .eligible" "record would not answer the unknown-rate question"
fi

echo "=== logging can never change a gate outcome ==="

# The write must be best-effort. Without the guard a jq/permission failure under
# `set -e` would abort the gate — turning an observability addition into an
# availability risk.
if grep -A12 'ci-classification.jsonl' "$LIB" | grep -q '|| true'; then
    record_pass "the write is best-effort (|| true)"
else
    record_fail "the write is best-effort (|| true)" "a logging failure could abort the gate"
fi

# The response must be captured ONCE and reused; re-running the classifier to
# log it would double the work and could log a different verdict than the one
# the gate acted on.
if grep -cE 'python3 "\$classifier" overall' "$LIB" | grep -qx '1'; then
    record_pass "classifier is invoked once, and the logged verdict is the one acted on"
else
    record_fail "classifier is invoked once, and the logged verdict is the one acted on" \
        "found $(grep -cE 'python3 "\$classifier" overall' "$LIB") invocations"
fi

# And the gate's own verdict must still be derived from that same response.
if grep -q 'eligible="$(printf .%s. "\$response"' "$LIB" || grep -q 'eligible=.*\$response' "$LIB"; then
    record_pass "the gate reads .eligible from the captured response"
else
    record_fail "the gate reads .eligible from the captured response" "eligible no longer derives from \$response"
fi

echo
echo "ci-classification recording: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
