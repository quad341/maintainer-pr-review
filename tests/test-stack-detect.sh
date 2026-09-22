#!/usr/bin/env bash
#
# test-stack-detect.sh — unit tests for detect_stacks() in
# scripts/order-review-queue.py (gm-b2hf31 phase 1). Pure-function tests:
# we feed synthetic PR lists (base/head ref chains) and assert the
# stack_id / position / size grouping. No gh, no network.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# run_detect <prs-json> [dotted] [excluded-lanes-csv]: loads detect_stacks,
# feeds the PR list, prints the result dict as compact JSON (sorted keys).
# Pass the literal "dotted" as $2 to run with dotted_branch=True (gm-b2hf31);
# omit it for the default base→head-only grouping. $3 is an optional
# comma-separated stack_detection_excluded_lanes list (gm-83eaei), e.g.
# "polecat,bot".
run_detect() {
    local prs_json="$1" dotted="${2:-}" lanes="${3:-}"
    python3 - "$SCRIPT" "$prs_json" "$dotted" "$lanes" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prs = json.loads(sys.argv[2])
dotted = sys.argv[3] == "dotted"
lanes = frozenset(x for x in sys.argv[4].split(",") if x)
res = m.detect_stacks(prs, dotted_branch=dotted, excluded_lanes=lanes)
# normalize keys to str for stable JSON
print(json.dumps({str(k): v for k, v in res.items()}, sort_keys=True))
PY
}

assert_json_eq() {
    local name="$1" got="$2" want="$3"
    # Compare as normalized JSON.
    local g w
    g="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1]),sort_keys=True))" "$got" 2>/dev/null)"
    w="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1]),sort_keys=True))" "$want" 2>/dev/null)"
    if [[ "$g" == "$w" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "got $g want $w"
    fi
}

# ---------- all standalone (base=main) → each its own stack of 1 ----------

case_all_standalone() {
    local prs got
    prs='[
      {"number":1,"baseRefName":"main","headRefName":"feat-a"},
      {"number":2,"baseRefName":"main","headRefName":"feat-b"}
    ]'
    got="$(run_detect "$prs")"
    assert_json_eq "all-standalone" "$got" \
      '{"1":{"stack_id":1,"position":0,"size":1},"2":{"stack_id":2,"position":0,"size":1}}'
}

# ---------- linear stack of 3 ----------

case_linear_stack() {
    local prs got
    # 10 (base main) ← 11 (base 10.head) ← 12 (base 11.head)
    prs='[
      {"number":12,"baseRefName":"branch-11","headRefName":"branch-12"},
      {"number":10,"baseRefName":"main","headRefName":"branch-10"},
      {"number":11,"baseRefName":"branch-10","headRefName":"branch-11"}
    ]'
    got="$(run_detect "$prs")"
    assert_json_eq "linear-stack-of-3" "$got" \
      '{"10":{"stack_id":10,"position":0,"size":3},"11":{"stack_id":10,"position":1,"size":3},"12":{"stack_id":10,"position":2,"size":3}}'
}

# ---------- branching: two PRs both base on the same parent head ----------

case_branching() {
    local prs got
    # 20 (base main) ← 21 (base 20.head), 22 (base 20.head)
    prs='[
      {"number":20,"baseRefName":"main","headRefName":"b20"},
      {"number":21,"baseRefName":"b20","headRefName":"b21"},
      {"number":22,"baseRefName":"b20","headRefName":"b22"}
    ]'
    got="$(run_detect "$prs")"
    # All root at 20; size 3 for the connected component; positions by depth.
    assert_json_eq "branching-shared-root" "$got" \
      '{"20":{"stack_id":20,"position":0,"size":3},"21":{"stack_id":20,"position":1,"size":3},"22":{"stack_id":20,"position":1,"size":3}}'
}

# ---------- cycle guard: A↔B (degenerate, must not hang) ----------

case_cycle_guard() {
    local prs got
    prs='[
      {"number":30,"baseRefName":"b31","headRefName":"b30"},
      {"number":31,"baseRefName":"b30","headRefName":"b31"}
    ]'
    got="$(run_detect "$prs")"
    # Just assert it terminates and returns both numbers with sane fields.
    if [[ -n "$got" ]] && python3 -c "
import json,sys
d=json.loads(sys.argv[1])
assert set(d.keys())=={'30','31'}, d
for v in d.values():
    assert 'stack_id' in v and 'position' in v and 'size' in v, v
print('ok')
" "$got" >/dev/null 2>&1; then
        record_pass "cycle-guard-terminates"
    else
        record_fail "cycle-guard-terminates" "got: $got"
    fi
}

# ---------- mid-stack draft is part of the graph ----------

case_draft_midstack_in_graph() {
    local prs got
    # 40 (base main) ← 41 (DRAFT, base 40.head) ← 42 (base 41.head)
    # detect_stacks ignores draft status — the chain is intact.
    prs='[
      {"number":40,"baseRefName":"main","headRefName":"d40","isDraft":false},
      {"number":41,"baseRefName":"d40","headRefName":"d41","isDraft":true},
      {"number":42,"baseRefName":"d41","headRefName":"d42","isDraft":false}
    ]'
    got="$(run_detect "$prs")"
    assert_json_eq "draft-midstack-in-graph" "$got" \
      '{"40":{"stack_id":40,"position":0,"size":3},"41":{"stack_id":40,"position":1,"size":3},"42":{"stack_id":40,"position":2,"size":3}}'
}

# ---------- empty input ----------

case_empty() {
    local got
    got="$(run_detect '[]')"
    assert_json_eq "empty-input" "$got" '{}'
}

# ---------- pr_in_scope unaffected by stack fields ----------

case_in_scope_still_filters() {
    local out
    out="$(MAINTAINER_PR_REVIEW_DENY="bob" python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
draft = {"number":1,"isDraft":True,"author":{"login":"alice","is_bot":False}}
allowed = {"number":2,"isDraft":False,"author":{"login":"alice","is_bot":False}}
denied = {"number":3,"isDraft":False,"author":{"login":"bob","is_bot":False}}
bot = {"number":4,"isDraft":False,"author":{"login":"dependabot","is_bot":True}}
print(
    int(m.pr_in_scope(draft)),
    int(m.pr_in_scope(allowed)),
    int(m.pr_in_scope(denied)),
    int(m.pr_in_scope(bot)),
)
PY
)"
    # draft → 0 (draft excluded)
    # allowed → 1 (alice not denied, not bot)
    # denied → 0 (bob denied via env)
    # bot → 0 (is_bot excluded)
    if [[ "$out" == "0 1 0 0" ]]; then
        record_pass "pr_in_scope draft/allow/deny/bot"
    else
        record_fail "pr_in_scope draft/allow/deny/bot" "got: $out"
    fi
}

# ========== dotted-branch stack detection (gm-b2hf31) ==========
# quad341's gascity stacks are flattened onto main (base=main on every
# member); the stack lives in positional branch naming "<root>.<N>". These
# cases exercise the dotted_branch=True path (repo opt-in) and prove it is
# strictly additive (off by default; never disturbs base→head stacks).

QUAD='{"login":"quad341","is_bot":false}'

# ---------- dotted naming is IGNORED unless the flag is on (opt-in) ----------

case_dotted_off_by_default() {
    local prs got
    # Real shape: ga-yxnz9x.2 / .3, both base=main. WITHOUT the flag they must
    # stay standalone — proves no behavior change for repos on "base_ref".
    prs='[
      {"number":2774,"baseRefName":"main","headRefName":"builder/ga-yxnz9x.2-server-lifecycle","author":'"$QUAD"'},
      {"number":2778,"baseRefName":"main","headRefName":"builder/ga-yxnz9x.3-stop-teardown","author":'"$QUAD"'}
    ]'
    got="$(run_detect "$prs")"            # no flag → base_ref behavior
    assert_json_eq "dotted-off-by-default" "$got" \
      '{"2774":{"stack_id":2774,"position":0,"size":1},"2778":{"stack_id":2778,"position":0,"size":1}}'
}

# ---------- dotted ON: two-member flattened stack groups ----------

case_dotted_two_member() {
    local prs got
    prs='[
      {"number":2774,"baseRefName":"main","headRefName":"builder/ga-yxnz9x.2-server-lifecycle","author":'"$QUAD"'},
      {"number":2778,"baseRefName":"main","headRefName":"builder/ga-yxnz9x.3-stop-teardown","author":'"$QUAD"'}
    ]'
    got="$(run_detect "$prs" dotted)"
    # bottom = lowest parsed position (.2 → #2774); positions renumbered 0/1.
    assert_json_eq "dotted-two-member" "$got" \
      '{"2774":{"stack_id":2774,"position":0,"size":2},"2778":{"stack_id":2774,"position":1,"size":2}}'
}

# ---------- dotted ON: NON-CONTIGUOUS positions (.1/.3/.4, .2 already merged) ----------

case_dotted_noncontiguous() {
    local prs got
    # The real ga-ihrikr stack: #2762(.1) #2770(.3) #2777(.4); .2 merged out.
    # Gaps in the author's numbering must not break grouping — positions are
    # renumbered to a contiguous 0-indexed order.
    prs='[
      {"number":2777,"baseRefName":"main","headRefName":"builder/ga-ihrikr.4-gates","author":'"$QUAD"'},
      {"number":2762,"baseRefName":"main","headRefName":"builder/ga-ihrikr.1-named-session-doctor","author":'"$QUAD"'},
      {"number":2770,"baseRefName":"main","headRefName":"builder/ga-ihrikr.3-config-comments","author":'"$QUAD"'}
    ]'
    got="$(run_detect "$prs" dotted)"
    assert_json_eq "dotted-noncontiguous" "$got" \
      '{"2762":{"stack_id":2762,"position":0,"size":3},"2770":{"stack_id":2762,"position":1,"size":3},"2777":{"stack_id":2762,"position":2,"size":3}}'
}

# ---------- dotted ON: lane prefix is ignored when grouping by root ----------

case_dotted_lane_prefix_ignored() {
    local prs got
    # Same root "ga-x" across different lanes (builder/ vs deploy/) → one stack.
    prs='[
      {"number":1,"baseRefName":"main","headRefName":"builder/ga-x.1-a","author":'"$QUAD"'},
      {"number":2,"baseRefName":"main","headRefName":"deploy/ga-x.2-b","author":'"$QUAD"'}
    ]'
    got="$(run_detect "$prs" dotted)"
    assert_json_eq "dotted-lane-prefix-ignored" "$got" \
      '{"1":{"stack_id":1,"position":0,"size":2},"2":{"stack_id":1,"position":1,"size":2}}'
}

# ---------- dotted ON: an EXCLUDED lane is skipped, others still merge ----------
#
# gm-83eaei: a bot/tooling lane (e.g. gastown's "polecat") can reuse the same
# dotted "<root>.<N>" branch shape a human's real stack uses, for unrelated,
# independently-mergeable PRs. stack_detection_excluded_lanes denies grouping
# candidates on that lane. Distinct from case_dotted_lane_prefix_ignored
# above, which asserts a lane prefix is IGNORED (not part of the grouping
# key) when it is NOT denied — this test asserts a denied lane is skipped
# from grouping entirely, while non-denied lanes still merge with each other.
case_dotted_excluded_lane_skipped() {
    local prs got
    # #1 is on the denied "polecat" lane and shares root+author with #2/#3,
    # which are on non-denied lanes and must still merge with each other.
    prs='[
      {"number":1,"baseRefName":"main","headRefName":"polecat/ga-x.1-a","author":'"$QUAD"'},
      {"number":2,"baseRefName":"main","headRefName":"builder/ga-x.2-b","author":'"$QUAD"'},
      {"number":3,"baseRefName":"main","headRefName":"deploy/ga-x.3-c","author":'"$QUAD"'}
    ]'
    got="$(run_detect "$prs" dotted "polecat")"
    assert_json_eq "dotted-excluded-lane-skipped" "$got" \
      '{"1":{"stack_id":1,"position":0,"size":1},"2":{"stack_id":2,"position":0,"size":2},"3":{"stack_id":2,"position":1,"size":2}}'
}

# ---------- dotted ON: same root, DIFFERENT authors → NOT grouped ----------

case_dotted_different_authors() {
    local prs got
    prs='[
      {"number":50,"baseRefName":"main","headRefName":"builder/ga-zz.1-a","author":{"login":"quad341","is_bot":false}},
      {"number":51,"baseRefName":"main","headRefName":"builder/ga-zz.2-b","author":{"login":"someone","is_bot":false}}
    ]'
    got="$(run_detect "$prs" dotted)"
    # Same-author guard: a shared root token across authors must NOT merge.
    assert_json_eq "dotted-different-authors-not-grouped" "$got" \
      '{"50":{"stack_id":50,"position":0,"size":1},"51":{"stack_id":51,"position":0,"size":1}}'
}

# ---------- dotted ON: a LONE dotted PR is not a stack ----------

case_dotted_single_member() {
    local prs got
    prs='[
      {"number":7,"baseRefName":"main","headRefName":"builder/ga-solo.1-only","author":'"$QUAD"'},
      {"number":8,"baseRefName":"main","headRefName":"fix/unrelated-branch","author":'"$QUAD"'}
    ]'
    got="$(run_detect "$prs" dotted)"
    # One ".1" with no sibling root, plus a non-dotted branch → both standalone.
    assert_json_eq "dotted-single-member-standalone" "$got" \
      '{"7":{"stack_id":7,"position":0,"size":1},"8":{"stack_id":8,"position":0,"size":1}}'
}

# ---------- dotted ON: a real base→head stack is left intact ----------

case_dotted_preserves_base_head() {
    local prs got
    # A genuine base→head chain (90←91) MUST stay a stack even with dotted ON;
    # a separate flattened dotted pair (60/.1, 61/.2) groups independently.
    prs='[
      {"number":90,"baseRefName":"main","headRefName":"b90","author":'"$QUAD"'},
      {"number":91,"baseRefName":"b90","headRefName":"b91","author":'"$QUAD"'},
      {"number":60,"baseRefName":"main","headRefName":"builder/ga-w.1-a","author":'"$QUAD"'},
      {"number":61,"baseRefName":"main","headRefName":"builder/ga-w.2-b","author":'"$QUAD"'}
    ]'
    got="$(run_detect "$prs" dotted)"
    assert_json_eq "dotted-preserves-base-head-stack" "$got" \
      '{"90":{"stack_id":90,"position":0,"size":2},"91":{"stack_id":90,"position":1,"size":2},"60":{"stack_id":60,"position":0,"size":2},"61":{"stack_id":60,"position":1,"size":2}}'
}

# ========== repo-policy stack_detection flag (gm-b2hf31) ==========

case_policy_stack_detection() {
    local out
    out="$(python3 - "$PACK_DIR/scripts/repo-policy.py" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("rp", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(
    m.policy_for("gastownhall/gascity").get("stack_detection"),
    m.policy_for("OakfernStudios/OFClient").get("stack_detection"),
    m.policy_for("some/unknown-repo").get("stack_detection"),
)
PY
)"
    # gascity opts in; OFClient + unknown stay on the safe default.
    if [[ "$out" == "dotted_branch base_ref base_ref" ]]; then
        record_pass "repo-policy stack_detection (gascity=dotted, others=base_ref)"
    else
        record_fail "repo-policy stack_detection" "got: $out"
    fi
}

case_policy_stack_detection_excluded_lanes() {
    local out
    out="$(python3 - "$PACK_DIR/scripts/repo-policy.py" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("rp", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
def fmt(lanes):
    return ",".join(lanes) if lanes else "-"
print(
    fmt(m.policy_for("gastownhall/gascity").get("stack_detection_excluded_lanes", [])),
    fmt(m.policy_for("OakfernStudios/OFClient").get("stack_detection_excluded_lanes", [])),
    fmt(m.policy_for("some/unknown-repo").get("stack_detection_excluded_lanes", [])),
)
PY
)"
    # gascity denies the polecat lane; OFClient + unknown default to excluding nothing.
    if [[ "$out" == "polecat - -" ]]; then
        record_pass "repo-policy stack_detection_excluded_lanes (gascity=[polecat], others=[])"
    else
        record_fail "repo-policy stack_detection_excluded_lanes" "got: $out"
    fi
}

# ---------- the stack COMMANDS must thread the per-repo dotted mode ----------
# Regression guard (gm-b2hf31): detect_stacks defaults dotted_branch=False, so a
# command that calls detect_stacks(prs) without the flag silently reverts gascity
# to base_ref — exactly the gap this bead fixed in stack-review.sh /
# stack-publish.sh. The other command tests use synthetic base_ref repos and
# would NOT catch a dropped flag, so lock the contract here: both stack commands
# resolve the mode via _stack_detection_mode and pass it through to detect_stacks.
case_commands_thread_dotted_mode() {
    local f ok=1
    for f in "$PACK_DIR/commands/stack-review.sh" "$PACK_DIR/commands/stack-publish.sh"; do
        if ! grep -q "_stack_detection_mode" "$f" \
           || ! grep -q "detect_stacks(prs, dotted_branch=" "$f"; then
            ok=0
            record_fail "commands-thread-dotted-mode" "$(basename "$f") drops the per-repo dotted mode"
        fi
    done
    [[ "$ok" -eq 1 ]] && record_pass "commands-thread-dotted-mode (stack-review + stack-publish)"
}

# ---------- the stack COMMANDS must also thread excluded_lanes ----------
# Regression guard (gm-83eaei): detect_stacks defaults excluded_lanes to an
# empty set, so a command that resolves the per-repo dotted mode but not the
# excluded-lanes policy would silently stop denying gascity's polecat lane
# even though order-review-queue.py's own queue step still denies it —
# exactly the kind of split-brain this bead's dotted-mode guard above
# already exists to catch for the dotted flag. Lock the contract the same
# way for the lane denylist.
case_commands_thread_excluded_lanes() {
    local f ok=1
    for f in "$PACK_DIR/commands/stack-review.sh" "$PACK_DIR/commands/stack-publish.sh"; do
        if ! grep -q "_stack_detection_excluded_lanes" "$f" \
           || ! grep -q "excluded_lanes=excluded_lanes" "$f"; then
            ok=0
            record_fail "commands-thread-excluded-lanes" "$(basename "$f") drops the per-repo lane denylist"
        fi
    done
    [[ "$ok" -eq 1 ]] && record_pass "commands-thread-excluded-lanes (stack-review + stack-publish)"
}

# ---------- INCIDENT 2026-08-22: a fork PR headed at the default branch ----------
#
# gastownhall/gascity#5255 was opened from a contributor fork's `main` -> gastownhall:main.
# by_head is keyed on branch NAME only, so by_head["main"] resolved to #5255 and EVERY
# open PR (base=main) became its child: a 432-member "stack" that was really the whole
# repo. stack-review then refreshed intakes for every member, re-running the
# un-reviewable root forever. That burned a week of Claude quota on three accounts.
#
# A cross-repository PR's head branch lives in the FORK. It can never be the base of an
# upstream PR, so it must never be a parent.

case_fork_head_named_main_is_not_a_parent() {
    local prs got
    prs='[
      {"number":100,"baseRefName":"main","headRefName":"main","isCrossRepository":true},
      {"number":1,"baseRefName":"main","headRefName":"feat-a"},
      {"number":2,"baseRefName":"main","headRefName":"feat-b"}
    ]'
    got="$(run_detect "$prs")"
    assert_json_eq "fork-head-named-main-is-not-a-parent" "$got" \
      '{"1":{"stack_id":1,"position":0,"size":1},"2":{"stack_id":2,"position":0,"size":1},"100":{"stack_id":100,"position":0,"size":1}}'
}

# Belt-and-braces on data we already fetch: head == base is degenerate and can never
# express "B is stacked on A". Catches the same shape even if isCrossRepository is
# absent from the fetch.
case_head_equals_base_is_not_a_parent() {
    local prs got
    prs='[
      {"number":200,"baseRefName":"main","headRefName":"main"},
      {"number":3,"baseRefName":"main","headRefName":"feat-c"}
    ]'
    got="$(run_detect "$prs")"
    assert_json_eq "head-equals-base-is-not-a-parent" "$got" \
      '{"200":{"stack_id":200,"position":0,"size":1},"3":{"stack_id":3,"position":0,"size":1}}'
}

# A SAME-REPO stack must still work — the fix must not disable real stacking.
case_same_repo_stack_still_detected() {
    local prs got
    prs='[
      {"number":20,"baseRefName":"main","headRefName":"branch-20","isCrossRepository":false},
      {"number":21,"baseRefName":"branch-20","headRefName":"branch-21","isCrossRepository":false}
    ]'
    got="$(run_detect "$prs")"
    assert_json_eq "same-repo-stack-still-detected" "$got" \
      '{"20":{"stack_id":20,"position":0,"size":2},"21":{"stack_id":20,"position":1,"size":2}}'
}

# ---------- run all ----------

case_all_standalone
case_linear_stack
case_branching
case_cycle_guard
case_draft_midstack_in_graph
case_empty
case_in_scope_still_filters
case_dotted_off_by_default
case_dotted_two_member
case_dotted_noncontiguous
case_dotted_lane_prefix_ignored
case_dotted_excluded_lane_skipped
case_dotted_different_authors
case_dotted_single_member
case_dotted_preserves_base_head
case_policy_stack_detection
case_policy_stack_detection_excluded_lanes
case_commands_thread_dotted_mode
case_commands_thread_excluded_lanes
case_fork_head_named_main_is_not_a_parent
case_head_equals_base_is_not_a_parent
case_same_repo_stack_still_detected

echo
echo "stack-detect tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
