#!/usr/bin/env bash
#
# test-queue-contributor-discussion.sh — gm-5gvxd: a PR where we are in
# conversation with the contributor outranks the general sweep.
#
# Operator 2026-07-28: "we do need to prioritize anything we have a discussion
# with the contributors on".
#
# A contributor who replied is waiting on US specifically, and the cost of
# leaving them is not a delayed merge — it is a contributor who concludes
# nobody is reading. That is why this outranks the numeric sweep.
#
# Tier order within a repo (repo stays the primary key, per gm-6thumk):
#   0  review-requested        (gm-hhtva0v — explicitly asked for review)
#   1  contributor discussion  (gm-5gvxd — THIS: a human replied to us)
#   2  general sweep
#
# "Discussion" = at least one comment by someone who is NOT our maintainer
# login and is not a bot. Our own review comments must NOT promote a PR —
# otherwise every reviewed PR self-promotes and the tier means nothing.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

norm() { python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$1"; }
assert_json() {
    local name="$1" got="$2" want="$3"
    if [[ "$(norm "$got")" == "$(norm "$want")" ]]; then record_pass "$name"
    else record_fail "$name" "got $(norm "$got") want $(norm "$want")"; fi
}

# ---------------- has_contributor_discussion, directly ----------------
hcd() {  # $1=pr json  $2=maintainer login
    python3 - "$SCRIPT" "$1" "$2" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print("true" if m.has_contributor_discussion(json.loads(sys.argv[2]), sys.argv[3]) else "false")
PY
}

echo "has_contributor_discussion:"
assert_json "contributor comment counts" \
    "\"$(hcd '{"comments":[{"author":{"login":"alice","is_bot":false}}]}' quad341)\"" '"true"'
assert_json "our own comment does NOT count" \
    "\"$(hcd '{"comments":[{"author":{"login":"quad341","is_bot":false}}]}' quad341)\"" '"false"'
assert_json "bot comment does NOT count" \
    "\"$(hcd '{"comments":[{"author":{"login":"github-actions","is_bot":true}}]}' quad341)\"" '"false"'
assert_json "no comments -> false" "\"$(hcd '{"comments":[]}' quad341)\"" '"false"'
assert_json "missing comments key -> false" "\"$(hcd '{}' quad341)\"" '"false"'
assert_json "our comment + a contributor reply -> true" \
    "\"$(hcd '{"comments":[{"author":{"login":"quad341","is_bot":false}},{"author":{"login":"alice","is_bot":false}}]}' quad341)\"" '"true"'
# Case-insensitive: GitHub logins are case-preserving but not case-sensitive.
assert_json "our login matched case-insensitively" \
    "\"$(hcd '{"comments":[{"author":{"login":"QUAD341","is_bot":false}}]}' quad341)\"" '"false"'

# ---------------- queued_prs ordering ----------------
run_queue() {
    python3 - "$SCRIPT" "$1" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prs = json.loads(sys.argv[2])
m.fetch_open_prs = lambda repo: prs
m.repos_from_env = lambda: ["test-org/test-repo"]
def fake_run(cmd): raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()
print(json.dumps([{"number": pr["number"],
                   "rr": pr.get("_review_requested", False),
                   "disc": pr.get("_contributor_discussion", False)}
                  for _, pr in m.queued_prs()]))
PY
}

echo "queue ordering:"
export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN=quad341
B='"isDraft": false, "baseRefName": "main", "reviewRequests": []'
PRS='[
  {"number": 100, '"$B"', "author": {"login":"alice","is_bot":false}, "headRefOid":"a", "headRefName":"f-a", "comments": []},
  {"number": 101, '"$B"', "author": {"login":"bob","is_bot":false},   "headRefOid":"b", "headRefName":"f-b", "comments": [{"author":{"login":"bob","is_bot":false}}]},
  {"number": 102, '"$B"', "author": {"login":"carol","is_bot":false}, "headRefOid":"c", "headRefName":"f-c", "comments": []}
]'
assert_json "discussion PR jumps the sweep" "$(run_queue "$PRS")" \
  '[{"number":101,"rr":false,"disc":true},{"number":100,"rr":false,"disc":false},{"number":102,"rr":false,"disc":false}]'

# review-requested must still outrank discussion.
PRS2='[
  {"number": 200, '"$B"', "author": {"login":"alice","is_bot":false}, "headRefOid":"a", "headRefName":"g-a", "comments": [{"author":{"login":"alice","is_bot":false}}]},
  {"number": 201, "isDraft": false, "baseRefName": "main", "reviewRequests": [{"login":"quad341"}], "author": {"login":"bob","is_bot":false}, "headRefOid":"b", "headRefName":"g-b", "comments": []}
]'
assert_json "review-requested still outranks discussion" "$(run_queue "$PRS2")" \
  '[{"number":201,"rr":true,"disc":false},{"number":200,"rr":false,"disc":true}]'

# Our own review comments must not promote everything.
PRS3='[
  {"number": 300, '"$B"', "author": {"login":"alice","is_bot":false}, "headRefOid":"a", "headRefName":"h-a", "comments": [{"author":{"login":"quad341","is_bot":false}}]},
  {"number": 301, '"$B"', "author": {"login":"bob","is_bot":false},   "headRefOid":"b", "headRefName":"h-b", "comments": []}
]'
assert_json "our own comments do not promote" "$(run_queue "$PRS3")" \
  '[{"number":300,"rr":false,"disc":false},{"number":301,"rr":false,"disc":false}]'

# ---------------- recency (gm-fkovj part 2) ----------------
# The tier's justification is "a contributor is waiting on US". That is only
# true while the reply is fresh. Counting any historical comment promoted
# archaeology to the front of the queue once the fetch limit was raised.
hcd_at() {  # $1=comment createdAt  -> true/false
    python3 - "$SCRIPT" "$1" <<'PY2' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
NOW = 1785283200.0  # 2026-07-28T00:00:00Z, fixed so the test cannot drift
pr = {"comments": [{"author": {"login": "alice", "is_bot": False},
                    "createdAt": sys.argv[2]}]}
print("true" if m.has_contributor_discussion(pr, "quad341", NOW) else "false")
PY2
}

echo "recency:"
assert_json "a comment from yesterday counts" "\"$(hcd_at 2026-07-27T00:00:00Z)\"" '"true"'
assert_json "a comment from 2 months ago does NOT" "\"$(hcd_at 2026-05-27T00:00:00Z)\"" '"false"'
assert_json "missing createdAt fails OPEN (counts)" "\"$(hcd_at '')\"" '"true"'

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
