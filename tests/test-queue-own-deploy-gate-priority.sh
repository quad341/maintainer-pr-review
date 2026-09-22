#!/usr/bin/env bash
#
# test-queue-own-deploy-gate-priority.sh — a deploy-gate PR opened by our own
# deployer automation (gm-lb59ux) jumps straight to the front of its repo's
# queue instead of waiting behind ordinary review work.
#
# WHAT WENT WRONG
#   The deployer cuts an isolated `deploy/<bead-id>-gate` branch and pushes it
#   from a fork (it has no direct push access to origin), which makes the PR
#   isCrossRepository=true — shape-identical to an external contributor's
#   fork PR. pr_in_scope() and first_due_pr() both already admit it
#   (confirmed directly: neither bot-exclusion, the denylist, nor the
#   cross-repo stack-parent guard rejects it), but with no priority signal it
#   sorted as an ordinary general-sweep PR and lost tick after tick to
#   whatever else was due. Measured on gastownhall/gascity#6005 and #6009: PRs
#   already gated PASS by the deployer's own formula sat unmerged for hours
#   until a human ran `run-pr` by hand — the exact manual-trigger dependency
#   this bead exists to remove.
#
# THE FIX
#   is_own_deploy_gate_pr(pr, login) recognizes a PR as ours when BOTH the
#   head branch matches the deployer's `deploy/<bead-id>-gate` naming
#   convention AND the author is our own maintainer login — so an unrelated
#   contributor's similarly-named branch is never mistaken for one of ours.
#   queued_prs() gives a match tier -1, above review-requested (0). This only
#   REORDERS an already-in-scope PR; it never bypasses pr_in_scope,
#   is_pr_denied, draft, or do-not-merge-title (bead requirement: "the goal
#   is pickup, not bypass").
#
# Pure-function style, same shape as test-queue-prioritization.sh: import
# scripts/order-review-queue.py via importlib and exercise
# is_own_deploy_gate_pr directly, then queued_prs()'s sort + stale-backlog
# exemption via a fetch_open_prs monkeypatch (no gh).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

# ---------------- is_own_deploy_gate_pr ----------------
#
# Pure function — feed canned PR objects and assert true/false.

check_iodgp() {
    local pr_json="$1" login="$2"
    python3 - "$SCRIPT" "$pr_json" "$login" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
pr = json.loads(sys.argv[2])
print("true" if m.is_own_deploy_gate_pr(pr, sys.argv[3]) else "false")
PY
}

case_iodgp_matches_own_deploy_branch() {
    assert_eq "iodgp.matches_own_deploy_branch" "true" \
      "$(check_iodgp '{"author":{"login":"quad341"},"headRefName":"deploy/ga-f11syh-gate"}' "quad341")"
}

case_iodgp_author_mismatch_is_false() {
    # An external contributor's fork PR could coincidentally pick the same
    # branch-naming convention. Authorship must ALSO match, or we would
    # fast-track a stranger's PR ahead of the sweep.
    assert_eq "iodgp.author_mismatch_is_false" "false" \
      "$(check_iodgp '{"author":{"login":"someone-else"},"headRefName":"deploy/ga-f11syh-gate"}' "quad341")"
}

case_iodgp_branch_missing_gate_suffix_is_false() {
    assert_eq "iodgp.branch_missing_gate_suffix_is_false" "false" \
      "$(check_iodgp '{"author":{"login":"quad341"},"headRefName":"deploy/ga-f11syh"}' "quad341")"
}

case_iodgp_unrelated_branch_is_false() {
    assert_eq "iodgp.unrelated_branch_is_false" "false" \
      "$(check_iodgp '{"author":{"login":"quad341"},"headRefName":"feature/some-gate-thing"}' "quad341")"
}

case_iodgp_empty_login_is_false() {
    assert_eq "iodgp.empty_login_is_false" "false" \
      "$(check_iodgp '{"author":{"login":"quad341"},"headRefName":"deploy/ga-f11syh-gate"}' "")"
}

case_iodgp_case_insensitive_login() {
    # GitHub logins are case-insensitive — matches is_review_requested's
    # existing handling of the same fact.
    assert_eq "iodgp.case_insensitive_login" "true" \
      "$(check_iodgp '{"author":{"login":"Quad341"},"headRefName":"deploy/ga-f11syh-gate"}' "quad341")"
}

case_iodgp_missing_author_is_false() {
    assert_eq "iodgp.missing_author_is_false" "false" \
      "$(check_iodgp '{"headRefName":"deploy/ga-f11syh-gate"}' "quad341")"
}

case_iodgp_missing_head_ref_is_false() {
    assert_eq "iodgp.missing_head_ref_is_false" "false" \
      "$(check_iodgp '{"author":{"login":"quad341"}}' "quad341")"
}

# ---------------- queued_prs tier -1 ----------------
#
# Monkeypatch fetch_open_prs + repos_from_env so we don't shell out to gh.
# This exercises the real queued_prs() sort logic against deterministic
# fixtures, mirroring test-queue-prioritization.sh's run_queue helper.

run_queue() {
    local prs_json="$1" login="$2"
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="$login"
    python3 - "$SCRIPT" "$prs_json" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prs = json.loads(sys.argv[2])
m.fetch_open_prs = lambda repo: prs
m.repos_from_env = lambda: ["gastownhall/gascity"]
def fake_run(cmd):
    raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()
result = m.queued_prs()
print(json.dumps([
    {"number": pr["number"], "own_deploy_gate": pr.get("_own_deploy_gate", False)}
    for _, pr in result
]))
PY
}

norm_json() { python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$1"; }

case_queue_own_deploy_gate_beats_review_requested_and_sweep() {
    local prs got expected
    # #6005-shaped: our own deployer's fork PR, cross-repo, no review request
    # of its own. It must sort AHEAD of a review-requested PR and a plain
    # sweep PR in the same repo.
    prs='[
      {"number": 100, "isDraft": false, "author": {"login": "alice", "is_bot": false}, "headRefOid": "a", "baseRefName": "main", "headRefName": "feat-a", "isCrossRepository": false, "reviewRequests": []},
      {"number": 101, "isDraft": false, "author": {"login": "bob",   "is_bot": false}, "headRefOid": "b", "baseRefName": "main", "headRefName": "feat-b", "isCrossRepository": false, "reviewRequests": [{"login": "quad341"}]},
      {"number": 102, "isDraft": false, "author": {"login": "quad341", "is_bot": false}, "headRefOid": "c", "baseRefName": "main", "headRefName": "deploy/ga-f11syh-gate", "isCrossRepository": true, "reviewRequests": []}
    ]'
    got="$(run_queue "$prs" "quad341")"
    expected='[{"number": 102, "own_deploy_gate": true}, {"number": 101, "own_deploy_gate": false}, {"number": 100, "own_deploy_gate": false}]'
    assert_eq "queue.own_deploy_gate_beats_review_requested_and_sweep" "$(norm_json "$expected")" "$(norm_json "$got")"
}

case_queue_two_own_deploy_gates_stay_number_sorted() {
    local prs got expected
    prs='[
      {"number": 200, "isDraft": false, "author": {"login": "quad341", "is_bot": false}, "headRefOid": "a", "baseRefName": "main", "headRefName": "deploy/ga-aaaaaa-gate", "isCrossRepository": true, "reviewRequests": []},
      {"number": 199, "isDraft": false, "author": {"login": "quad341", "is_bot": false}, "headRefOid": "b", "baseRefName": "main", "headRefName": "deploy/ga-bbbbbb-gate", "isCrossRepository": true, "reviewRequests": []}
    ]'
    got="$(run_queue "$prs" "quad341")"
    expected='[{"number": 199, "own_deploy_gate": true}, {"number": 200, "own_deploy_gate": true}]'
    assert_eq "queue.two_own_deploy_gates_number_sorted" "$(norm_json "$expected")" "$(norm_json "$got")"
}

case_queue_unrelated_branch_named_deploy_gate_by_stranger_not_boosted() {
    local prs got expected
    # A contributor whose branch happens to match the naming convention but
    # is NOT our maintainer login must not jump the queue.
    prs='[
      {"number": 300, "isDraft": false, "author": {"login": "alice", "is_bot": false}, "headRefOid": "a", "baseRefName": "main", "headRefName": "deploy/alices-experiment-gate", "isCrossRepository": true, "reviewRequests": []},
      {"number": 299, "isDraft": false, "author": {"login": "bob", "is_bot": false}, "headRefOid": "b", "baseRefName": "main", "headRefName": "feat-b", "isCrossRepository": false, "reviewRequests": []}
    ]'
    got="$(run_queue "$prs" "quad341")"
    expected='[{"number": 299, "own_deploy_gate": false}, {"number": 300, "own_deploy_gate": false}]'
    assert_eq "queue.stranger_deploy_gate_branch_not_boosted" "$(norm_json "$expected")" "$(norm_json "$got")"
}

# ---------------- stale-backlog exemption ----------------

case_queue_old_own_deploy_gate_is_never_stale_skipped() {
    # Mirrors test-queue-stale-backlog-gate.sh's stale_rr/stale_disc cases:
    # whatever its age, a PR our own deployer already gated PASS must never
    # silently disappear into the stale-backlog exclusion — that would
    # recreate exactly the manual-trigger dependency this bead removes.
    # createdAt is 2026-01-01, comfortably past STALE_BACKLOG_DAYS (45) as of
    # any date this test will plausibly run.
    local prs got
    prs='[
      {"number": 400, "isDraft": false, "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z", "author": {"login": "quad341", "is_bot": false}, "headRefOid": "a", "baseRefName": "main", "headRefName": "deploy/ga-oldone-gate", "isCrossRepository": true, "reviewRequests": [], "comments": []}
    ]'
    got="$(run_queue "$prs" "quad341")"
    assert_eq "queue.old_own_deploy_gate_not_stale_skipped" '[{"number": 400, "own_deploy_gate": true}]' "$(norm_json "$got")"
}

# ---------------- in-scope filters still apply ----------------

case_queue_deploy_gate_scope_filter_still_wins() {
    # Draft own-deploy-gate PRs must still be filtered out — tiering never
    # overrides pr_in_scope (bead requirement: "the goal is pickup, not
    # bypass").
    local prs got
    prs='[
      {"number": 500, "isDraft": true, "author": {"login": "quad341", "is_bot": false}, "headRefOid": "a", "baseRefName": "main", "headRefName": "deploy/ga-draft-gate", "isCrossRepository": true, "reviewRequests": []}
    ]'
    got="$(run_queue "$prs" "quad341")"
    assert_eq "queue.draft_own_deploy_gate_still_excluded" "[]" "$(norm_json "$got")"
}

# ---------------- run all ----------------

case_iodgp_matches_own_deploy_branch
case_iodgp_author_mismatch_is_false
case_iodgp_branch_missing_gate_suffix_is_false
case_iodgp_unrelated_branch_is_false
case_iodgp_empty_login_is_false
case_iodgp_case_insensitive_login
case_iodgp_missing_author_is_false
case_iodgp_missing_head_ref_is_false

case_queue_own_deploy_gate_beats_review_requested_and_sweep
case_queue_two_own_deploy_gates_stay_number_sorted
case_queue_unrelated_branch_named_deploy_gate_by_stranger_not_boosted
case_queue_old_own_deploy_gate_is_never_stale_skipped
case_queue_deploy_gate_scope_filter_still_wins

echo
echo "queue-own-deploy-gate-priority: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
