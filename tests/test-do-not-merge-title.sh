#!/usr/bin/env bash
#
# test-do-not-merge-title.sh — assert a PR whose title marks it "do not
# merge" is (a) kept out of the review queue and (b) never merged, per
# operator ask gm-8wm1j (2026-07-28).
#
# Two independent guard points, because they fail differently:
#   queue  — pr_in_scope() in scripts/order-review-queue.py keeps DNM PRs
#            out of review passes entirely.
#   merge  — is_do_not_merge_title in commands/review-pr.sh blocks the
#            merge even when review-pr is invoked directly on the PR,
#            regardless of what the ensemble decided.
#
# Motivating case: gastownhall/gascity#4784
#   "[DO NOT MERGE] feat(beads): migrate gascity to bd proxied-server mode"

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
DNM_LIB="$PACK_DIR/scripts/do-not-merge-lib.sh"
PUBLISH="$PACK_DIR/commands/publish-review.sh"
CLEAR_HOLD="$PACK_DIR/commands/clear-hold.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected $expected, got '$actual'"
    fi
}

# ---------------- queue gate ----------------
# in_scope <title> [isDraft:true|false] -> "true"/"false"
in_scope() {
    local title="$1" draft="${2:-false}"
    python3 - "$title" "$draft" <<PY 2>/dev/null
import importlib.util, pathlib, sys
p = pathlib.Path("$SCRIPT")
spec = importlib.util.spec_from_file_location("order_review_queue", p)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
pr = {
    "title": sys.argv[1],
    "isDraft": sys.argv[2].lower() == "true",
    "author": {"login": "driftkettle", "is_bot": False},
}
print("true" if mod.pr_in_scope(pr) else "false")
PY
}

echo "queue gate (pr_in_scope):"
assert_eq "the real #4784 title is out of scope" false \
    "$(in_scope '[DO NOT MERGE] feat(beads): migrate gascity to bd proxied-server mode')"
assert_eq "bare 'do not merge' is out of scope" false "$(in_scope 'do not merge yet: wip refactor')"
assert_eq "hyphenated DO-NOT-MERGE is out of scope" false "$(in_scope 'DO-NOT-MERGE: spike')"
assert_eq "underscored do_not_merge is out of scope" false "$(in_scope 'do_not_merge: probe')"
assert_eq "mixed case is out of scope" false "$(in_scope 'Do Not Merge - experiment')"
assert_eq "bare DNM token is out of scope" false "$(in_scope 'DNM: benchmark harness')"
# Negative cases — the guard must not swallow ordinary PRs.
assert_eq "ordinary title stays in scope" true "$(in_scope 'fix(dispatch): exclude human-labeled beads')"
assert_eq "'merge' alone stays in scope" true "$(in_scope 'fix(git): merge conflict in rebase path')"
assert_eq "'do not' unrelated to merge stays in scope" true \
    "$(in_scope 'docs: explain why we do not cache the store')"
assert_eq "DNM as a substring of a word stays in scope" true "$(in_scope 'feat: add dnmap parser')"

# ---------------- shell predicate ----------------
# The shell half must agree with the Python half exactly; they guard the
# same rule at different layers and drift between them is a silent hole.
echo "shell predicate (do-not-merge-lib.sh):"
dnm_shell() {
    local title="$1"
    bash -c 'source "$1"; if is_do_not_merge_title "$2"; then echo true; else echo false; fi' \
        _ "$DNM_LIB" "$title" 2>/dev/null
}

assert_eq "shell flags the #4784 title" true \
    "$(dnm_shell '[DO NOT MERGE] feat(beads): migrate gascity to bd proxied-server mode')"
assert_eq "shell flags hyphenated DO-NOT-MERGE" true "$(dnm_shell 'DO-NOT-MERGE: spike')"
assert_eq "shell flags underscored do_not_merge" true "$(dnm_shell 'do_not_merge: probe')"
assert_eq "shell flags mixed case" true "$(dnm_shell 'Do Not Merge - experiment')"
assert_eq "shell flags bare DNM token" true "$(dnm_shell 'DNM: benchmark harness')"
assert_eq "shell passes an ordinary title" false \
    "$(dnm_shell 'fix(dispatch): exclude human-labeled beads')"
assert_eq "shell passes 'merge' alone" false "$(dnm_shell 'fix(git): merge conflict in rebase path')"
assert_eq "shell passes 'do not' unrelated to merge" false \
    "$(dnm_shell 'docs: explain why we do not cache the store')"
assert_eq "shell passes DNM as a substring" false "$(dnm_shell 'feat: add dnmap parser')"
assert_eq "shell passes an empty title" false "$(dnm_shell '')"

# ---------------- merge sites are actually guarded ----------------
# Both `gh pr merge` call sites must be behind the predicate. A predicate
# nothing calls is the failure mode this section exists to catch.
echo "merge sites wired:"
for f in "$PUBLISH" "$CLEAR_HOLD"; do
    name="$(basename "$f")"
    if grep -q 'source .*do-not-merge-lib.sh' "$f"; then
        record_pass "$name sources do-not-merge-lib.sh"
    else
        record_fail "$name sources do-not-merge-lib.sh" "no source line in $f"
    fi
    if grep -q 'is_do_not_merge_title' "$f"; then
        record_pass "$name calls is_do_not_merge_title"
    else
        record_fail "$name calls is_do_not_merge_title" "predicate never called in $f"
    fi
done

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
