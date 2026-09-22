#!/usr/bin/env bash
#
# test-queue-prioritization.sh — assert review-requested PRs jump their own
# repo's sweep (gm-hhtva0v) and that the priority is scoped WITHIN a repo so
# one repo can't starve another (gm-6thumk).
#
# Pure-function style: we import scripts/order-review-queue.py via importlib
# and exercise:
#   - is_review_requested(pr, login)            — direct shape + edge cases
#   - maintainer_login()                         — env override resolution
#   - queued_prs() sort + _review_requested flag — via fetch_open_prs
#                                                  monkeypatch (no gh)
#   - cross-repo fairness (gm-6thumk)            — multi-repo fixtures +
#                                                  first_due_pr drain

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected '$expected', got '$actual'"
    fi
}

# ---------------- is_review_requested ----------------
#
# Pure function — feed canned PR objects and assert true/false.

check_irr() {
    local pr_json="$1" login="$2"
    python3 - "$SCRIPT" "$pr_json" "$login" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
pr = json.loads(sys.argv[2])
print("true" if m.is_review_requested(pr, sys.argv[3]) else "false")
PY
}

case_irr_login_in_requests() {
    assert_eq "irr.login_in_requests" "true" \
      "$(check_irr '{"reviewRequests":[{"login":"quad341"}]}' "quad341")"
}

case_irr_login_not_in_requests() {
    assert_eq "irr.login_not_in_requests" "false" \
      "$(check_irr '{"reviewRequests":[{"login":"other"}]}' "quad341")"
}

case_irr_empty_login_is_false() {
    # Defensive: an unknown maintainer login returns False even if PR has
    # someone requested. We never want to silently match "" against
    # team-only requests (where login is missing/empty).
    assert_eq "irr.empty_login_is_false" "false" \
      "$(check_irr '{"reviewRequests":[{"login":"alice"}]}' "")"
}

case_irr_missing_field_is_false() {
    assert_eq "irr.missing_field_is_false" "false" \
      "$(check_irr '{}' "quad341")"
}

case_irr_null_field_is_false() {
    assert_eq "irr.null_field_is_false" "false" \
      "$(check_irr '{"reviewRequests":null}' "quad341")"
}

case_irr_case_insensitive_match() {
    # GitHub treats logins case-insensitively — a request for "Quad341"
    # must match an authenticated "quad341" and vice versa.
    assert_eq "irr.case_insensitive_login" "true" \
      "$(check_irr '{"reviewRequests":[{"login":"Quad341"}]}' "quad341")"
    assert_eq "irr.case_insensitive_target" "true" \
      "$(check_irr '{"reviewRequests":[{"login":"quad341"}]}' "Quad341")"
}

case_irr_team_request_ignored() {
    # Team requests come through with no .login key (or with team-shaped
    # objects). We deliberately do NOT expand team membership — the
    # tier-1 check is "the maintainer was named explicitly."
    assert_eq "irr.team_request_ignored" "false" \
      "$(check_irr '{"reviewRequests":[{"name":"backend-team","slug":"backend-team"}]}' "quad341")"
}

case_irr_mixed_requests() {
    # Multiple requests; one matches. Returns true.
    assert_eq "irr.mixed_requests_match" "true" \
      "$(check_irr '{"reviewRequests":[{"name":"backend-team"},{"login":"alice"},{"login":"quad341"}]}' "quad341")"
}

case_irr_login_with_empty_string_in_entry() {
    # GitHub sometimes returns {"login":""} for non-user entries.
    # An empty entry login MUST NOT match an empty target login (we
    # already reject empty targets, but be belt+suspenders).
    assert_eq "irr.empty_entry_login_no_match" "false" \
      "$(check_irr '{"reviewRequests":[{"login":""}]}' "")"
}

# ---------------- maintainer_login env override ----------------

check_ml() {
    local env_val="$1"
    if [[ "$env_val" == "__UNSET__" ]]; then
        unset MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN
    else
        export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="$env_val"
    fi
    python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, subprocess
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
# Force the `gh api user` branch to fail so the cache fallback isn't shadowing
# the env-resolution we want to verify. We do this by monkeypatching run() to
# raise FileNotFoundError — maintainer_login's except clause catches it.
def fake_run(cmd):
    raise FileNotFoundError("blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()
print(m.maintainer_login())
PY
}

case_ml_env_override_wins() {
    assert_eq "ml.env_override_wins" "quad341" "$(check_ml "quad341")"
}

case_ml_env_whitespace_stripped() {
    assert_eq "ml.env_whitespace_stripped" "quad341" "$(check_ml "  quad341  ")"
}

case_ml_no_env_no_gh_is_empty() {
    # No env override; gh call blocked. Should return "" (callers handle
    # this as "we don't know who we are").
    assert_eq "ml.no_env_no_gh_is_empty" "" "$(check_ml "__UNSET__")"
}

case_ml_empty_env_falls_through_to_gh() {
    # If env is set but empty, treat as unset (still call gh, which we
    # block here, so result is "").
    assert_eq "ml.empty_env_falls_through" "" "$(check_ml "")"
}

# ---------------- queued_prs sort + persist ----------------
#
# Monkeypatch fetch_open_prs + repos_from_env so we don't shell out to gh.
# This exercises the real queued_prs() sort logic against deterministic
# fixtures.

run_queue() {
    local prs_json="$1" login="$2"
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="$login"
    # Allowlist deny: keep default behavior (Octocat denied) — our fixtures
    # use distinct logins so this doesn't interfere.
    #
    # Critically: also block the `gh api user` fallback inside
    # maintainer_login(). Without that, an empty env override falls
    # through to the real gh CLI and picks up whichever account
    # happens to be authenticated on the test host — non-deterministic
    # and a real bug if a CI runner's gh account happens to be in a
    # fixture's reviewRequests.
    python3 - "$SCRIPT" "$prs_json" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prs = json.loads(sys.argv[2])
m.fetch_open_prs = lambda repo: prs
m.repos_from_env = lambda: ["test-org/test-repo"]
def fake_run(cmd):
    raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()
result = m.queued_prs()
print(json.dumps([
    {"number": pr["number"], "review_requested": pr.get("_review_requested", False)}
    for _, pr in result
]))
PY
}

case_queue_review_requested_first() {
    local prs got
    prs='[
      {"number": 100, "isDraft": false, "author": {"login": "alice", "is_bot": false}, "headRefOid": "a", "baseRefName": "main", "headRefName": "feat-a", "reviewRequests": []},
      {"number": 101, "isDraft": false, "author": {"login": "bob",   "is_bot": false}, "headRefOid": "b", "baseRefName": "main", "headRefName": "feat-b", "reviewRequests": [{"login": "quad341"}]},
      {"number": 102, "isDraft": false, "author": {"login": "carol", "is_bot": false}, "headRefOid": "c", "baseRefName": "main", "headRefName": "feat-c", "reviewRequests": []}
    ]'
    got="$(run_queue "$prs" "quad341")"
    # Expect: 101 first (review-requested), then 100, 102 (number-sorted).
    expected='[{"number": 101, "review_requested": true}, {"number": 100, "review_requested": false}, {"number": 102, "review_requested": false}]'
    # Compare normalized JSON.
    g="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$got")"
    w="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$expected")"
    assert_eq "queue.review_requested_first" "$w" "$g"
}

case_queue_multiple_review_requested_stay_sorted() {
    local prs got
    # Two review-requested + one general. Within tier 1, sort by number.
    prs='[
      {"number": 200, "isDraft": false, "author": {"login": "alice", "is_bot": false}, "headRefOid": "a", "baseRefName": "main", "headRefName": "feat-a", "reviewRequests": []},
      {"number": 201, "isDraft": false, "author": {"login": "bob",   "is_bot": false}, "headRefOid": "b", "baseRefName": "main", "headRefName": "feat-b", "reviewRequests": [{"login": "quad341"}]},
      {"number": 202, "isDraft": false, "author": {"login": "carol", "is_bot": false}, "headRefOid": "c", "baseRefName": "main", "headRefName": "feat-c", "reviewRequests": [{"login": "quad341"}]}
    ]'
    got="$(run_queue "$prs" "quad341")"
    expected='[{"number": 201, "review_requested": true}, {"number": 202, "review_requested": true}, {"number": 200, "review_requested": false}]'
    g="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$got")"
    w="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$expected")"
    assert_eq "queue.tier1_internal_sort" "$w" "$g"
}

case_queue_no_login_disables_tiering() {
    local prs got
    # Without a known maintainer login, NO PR should be tier-1. Sort
    # falls back to number-only (existing behavior).
    prs='[
      {"number": 300, "isDraft": false, "author": {"login": "alice", "is_bot": false}, "headRefOid": "a", "baseRefName": "main", "headRefName": "feat-a", "reviewRequests": []},
      {"number": 301, "isDraft": false, "author": {"login": "bob",   "is_bot": false}, "headRefOid": "b", "baseRefName": "main", "headRefName": "feat-b", "reviewRequests": [{"login": "quad341"}]}
    ]'
    got="$(run_queue "$prs" "")"
    expected='[{"number": 300, "review_requested": false}, {"number": 301, "review_requested": false}]'
    g="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$got")"
    w="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$expected")"
    assert_eq "queue.no_login_disables_tiering" "$w" "$g"
}

case_queue_in_scope_filter_still_wins() {
    local prs got
    # Draft + denied author + bot should all be filtered out even when
    # review-requested.
    export MAINTAINER_PR_REVIEW_DENY="Octocat"
    prs='[
      {"number": 400, "isDraft": true,  "author": {"login": "alice",     "is_bot": false}, "headRefOid": "a", "baseRefName": "main", "headRefName": "feat-a", "reviewRequests": [{"login": "quad341"}]},
      {"number": 401, "isDraft": false, "author": {"login": "Octocat",    "is_bot": false}, "headRefOid": "b", "baseRefName": "main", "headRefName": "feat-b", "reviewRequests": [{"login": "quad341"}]},
      {"number": 402, "isDraft": false, "author": {"login": "dependabot","is_bot": true},  "headRefOid": "c", "baseRefName": "main", "headRefName": "feat-c", "reviewRequests": [{"login": "quad341"}]},
      {"number": 403, "isDraft": false, "author": {"login": "carol",     "is_bot": false}, "headRefOid": "d", "baseRefName": "main", "headRefName": "feat-d", "reviewRequests": [{"login": "quad341"}]}
    ]'
    got="$(run_queue "$prs" "quad341")"
    # Only 403 survives the in-scope filter; the others' review-requested
    # status doesn't get to override scoping.
    expected='[{"number": 403, "review_requested": true}]'
    g="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$got")"
    w="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$expected")"
    assert_eq "queue.scope_filter_overrides_tier" "$w" "$g"
    unset MAINTAINER_PR_REVIEW_DENY
}

case_queue_persisted_flag_in_state() {
    # process_one writes review_requested into the per-PR state entry.
    # We monkeypatch subprocess.run so the actual review pipeline doesn't
    # fire, then call process_one directly and inspect the state dict.
    local prs got
    prs='[
      {"number": 500, "isDraft": false, "author": {"login": "alice", "is_bot": false}, "url": "https://example.com/500", "headRefOid": "a", "baseRefName": "main", "headRefName": "feat-a", "reviewRequests": [{"login": "quad341"}]}
    ]'
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341"
    got="$(python3 - "$SCRIPT" "$prs" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json, types
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prs = json.loads(sys.argv[2])
m.fetch_open_prs = lambda repo: prs
m.repos_from_env = lambda: ["test-org/test-repo"]
m._reset_maintainer_login_cache()
items = m.queued_prs()
repo, pr = items[0]
# Stub subprocess.run for process_one's gc dispatch so nothing fires.
fake = types.SimpleNamespace(returncode=0, stdout="", stderr="")
m.subprocess.run = lambda *a, **k: fake
state = {}
m.save_state = lambda s: None  # don't write to disk
rc = m.process_one(repo, pr, state)
key = f"{repo}#{pr['number']}"
print(json.dumps({"rc": rc, "state": state.get("prs", {}).get(key, {})}))
PY
)"
    rc_val="$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['rc'])" "$got")"
    flag_val="$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['state'].get('review_requested'))" "$got")"
    assert_eq "queue.state.rc_zero" "0" "$rc_val"
    assert_eq "queue.state.review_requested_flag" "True" "$flag_val"
}

# ---------------- cross-repo fairness (gm-6thumk) ----------------
#
# queued_prs() must scope the review-requested tier WITHIN each repo, not
# globally. These exercise the real sort against MULTI-repo fixtures, so
# fetch_open_prs must return a different PR set per repo.

run_queue_multirepo() {
    # args: repos_json (ordered list), prs_map_json ({repo: [prs]}), login
    # prints: JSON list of {repo, number, review_requested} in queue order.
    local repos_json="$1" prs_map_json="$2" login="$3"
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="$login"
    python3 - "$SCRIPT" "$repos_json" "$prs_map_json" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
repos = json.loads(sys.argv[2])
prs_map = json.loads(sys.argv[3])
m.repos_from_env = lambda: repos
m.fetch_open_prs = lambda repo: prs_map.get(repo, [])
def fake_run(cmd):
    raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()
print(json.dumps([
    {"repo": repo, "number": pr["number"], "review_requested": pr.get("_review_requested", False)}
    for repo, pr in m.queued_prs()
]))
PY
}

run_first_due_multirepo() {
    # args: repos_json, prs_map_json, state_json, login
    # prints: "repo#number" of the first-due PR, or "none".
    local repos_json="$1" prs_map_json="$2" state_json="$3" login="$4"
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="$login"
    python3 - "$SCRIPT" "$repos_json" "$prs_map_json" "$state_json" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
repos = json.loads(sys.argv[2])
prs_map = json.loads(sys.argv[3])
state = json.loads(sys.argv[4])
m.repos_from_env = lambda: repos
m.fetch_open_prs = lambda repo: prs_map.get(repo, [])
def fake_run(cmd):
    raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()
due = m.first_due_pr(state)
print("none" if due is None else f"{due[0]}#{due[1]['number']}")
PY
}

norm_json() { python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$1"; }

case_queue_tier_does_not_cross_repos() {
    # gm-6thumk: the regression sorted (tier, repo, number) GLOBALLY, so a
    # review-requested PR in ANY repo jumped ahead of every other repo's
    # sweep. Here gascity has a REVIEW-REQUESTED PR (#20) and OFClient has
    # only a SWEEP PR (#10). Under the fixed (repo, tier, number) sort,
    # OFClient's block sorts first (M < g by ASCII), so its sweep #10
    # precedes gascity's review-request #20 — the tier does NOT cross the
    # repo boundary. (Under the old global sort, #20 would have come first.)
    local repos prs got expected
    repos='["OakfernStudios/OFClient","gastownhall/gascity"]'
    prs='{
      "OakfernStudios/OFClient":[{"number":10,"isDraft":false,"author":{"login":"alice","is_bot":false},"headRefOid":"a","baseRefName":"main","headRefName":"m-a","reviewRequests":[]}],
      "gastownhall/gascity":[{"number":20,"isDraft":false,"author":{"login":"bob","is_bot":false},"headRefOid":"b","baseRefName":"main","headRefName":"g-b","reviewRequests":[{"login":"quad341"}]}]
    }'
    got="$(run_queue_multirepo "$repos" "$prs" "quad341")"
    expected='[{"repo": "OakfernStudios/OFClient", "number": 10, "review_requested": false}, {"repo": "gastownhall/gascity", "number": 20, "review_requested": true}]'
    assert_eq "queue.tier_scoped_within_repo" "$(norm_json "$expected")" "$(norm_json "$got")"
}

case_queue_within_repo_tier_still_applies() {
    # The gm-hhtva0v intent is preserved per-repo: a review-requested PR still
    # jumps its OWN repo's sweep. Same repo; #31 is review-requested and must
    # precede the lower-numbered sweep #30.
    local repos prs got expected
    repos='["gastownhall/gascity"]'
    prs='{
      "gastownhall/gascity":[
        {"number":30,"isDraft":false,"author":{"login":"alice","is_bot":false},"headRefOid":"a","baseRefName":"main","headRefName":"g-a","reviewRequests":[]},
        {"number":31,"isDraft":false,"author":{"login":"bob","is_bot":false},"headRefOid":"b","baseRefName":"main","headRefName":"g-b","reviewRequests":[{"login":"quad341"}]}
      ]
    }'
    got="$(run_queue_multirepo "$repos" "$prs" "quad341")"
    expected='[{"repo": "gastownhall/gascity", "number": 31, "review_requested": true}, {"repo": "gastownhall/gascity", "number": 30, "review_requested": false}]'
    assert_eq "queue.within_repo_tier_preserved" "$(norm_json "$expected")" "$(norm_json "$got")"
}

case_first_due_reaches_second_repo_after_first_seen() {
    # Anti-starvation: once OFClient's due PR is recorded as seen, first_due
    # advances to gascity instead of being stuck on OFClient. This per-repo
    # drain is what lets gascity automation run again (gm-6thumk).
    local repos prs got state
    repos='["OakfernStudios/OFClient","gastownhall/gascity"]'
    prs='{
      "OakfernStudios/OFClient":[{"number":10,"isDraft":false,"author":{"login":"alice","is_bot":false},"headRefOid":"mcd-a","baseRefName":"main","headRefName":"m-a","reviewRequests":[{"login":"quad341"}]}],
      "gastownhall/gascity":[{"number":20,"isDraft":false,"author":{"login":"bob","is_bot":false},"headRefOid":"gas-b","baseRefName":"main","headRefName":"g-b","reviewRequests":[]}]
    }'
    # Run A: nothing seen — OFClient sorts first, so it is first-due.
    got="$(run_first_due_multirepo "$repos" "$prs" '{"prs":{}}' "quad341")"
    assert_eq "first_due.run_a_picks_mcd" "OakfernStudios/OFClient#10" "$got"
    # Run B: OFClient#10 recorded as seen at its current head — first_due
    # advances to gascity#20 rather than re-picking OFClient.
    state='{"prs":{"OakfernStudios/OFClient#10":{"head_sha":"mcd-a"}}}'
    got="$(run_first_due_multirepo "$repos" "$prs" "$state" "quad341")"
    assert_eq "first_due.run_b_reaches_gascity" "gastownhall/gascity#20" "$got"
}

# ---------------- regression guard: gh json field list ----------------
# Make sure fetch_open_prs is requesting reviewRequests. Without that
# field gh returns no reviewRequests on each PR and tier-1 detection
# silently fails. Read-the-source assertion.

case_fetch_includes_reviewrequests() {
    if grep -q 'reviewRequests' "$SCRIPT"; then
        record_pass "regression.fetch_includes_reviewrequests"
    else
        record_fail "regression.fetch_includes_reviewrequests" \
            "scripts/order-review-queue.py no longer asks gh for reviewRequests"
    fi
}

# ---------------- run all ----------------

case_irr_login_in_requests
case_irr_login_not_in_requests
case_irr_empty_login_is_false
case_irr_missing_field_is_false
case_irr_null_field_is_false
case_irr_case_insensitive_match
case_irr_team_request_ignored
case_irr_mixed_requests
case_irr_login_with_empty_string_in_entry

case_ml_env_override_wins
case_ml_env_whitespace_stripped
case_ml_no_env_no_gh_is_empty
case_ml_empty_env_falls_through_to_gh

case_queue_review_requested_first
case_queue_multiple_review_requested_stay_sorted
case_queue_no_login_disables_tiering
case_queue_in_scope_filter_still_wins
case_queue_persisted_flag_in_state

case_queue_tier_does_not_cross_repos
case_queue_within_repo_tier_still_applies
case_first_due_reaches_second_repo_after_first_seen

case_fetch_includes_reviewrequests

echo
echo "queue-prioritization: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
