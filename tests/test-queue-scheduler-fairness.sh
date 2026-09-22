#!/usr/bin/env bash
#
# test-queue-scheduler-fairness.sh — gm-voos0 Bug B: first_due_pr() used to
# always re-scan queued_prs()'s fixed (repo, tier, number) order from the
# start on every tick. A late-sorted PR that is due can then be starved
# indefinitely by earlier-sorted PRs that keep becoming freshly due again
# (contributor force-pushes, failed-retry backoff) before the scan ever
# reaches it -- live 2026-09-11: PR 5828 starved 10 days; 26 of 197
# candidates ahead of it were themselves due on the probed tick alone.
#
# The fix is a persisted state["scheduler_cursor"]: a round-robin "clock
# hand" that resumes the scan just past the last PR actually returned, so
# any due candidate is reached within one lap (bounded by its position in
# the fixed order at the time), not deferred forever. These tests exercise
# the real first_due_pr() via importlib against deterministic fixtures (no
# gh calls) -- no different in spirit from test-queue-prioritization.sh's
# run_first_due_multirepo helper, just driven across multiple simulated
# ticks instead of one.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="${ORQ_SCRIPT:-$PACK_DIR/scripts/order-review-queue.py}"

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

# ---------------- adversarial round-robin: a perpetually-due early PR set
# ---------------- must not starve a late-sorted, also-perpetually-due PR

run_starvation_sim() {
    # Single repo, 5 PRs (numbers 1..5, so sort order == number order).
    # PRs 1-4 get a BRAND NEW headRefOid every simulated tick -- exactly like
    # a contributor force-push landing again right before each tick -- so
    # they are due on literally every tick, forever, regardless of having
    # been picked (and marked "seen" at their then-current head) on a prior
    # tick. PR 5's head never changes and it is never marked seen until it is
    # actually picked, so it too is due on every tick from the start.
    #
    # Prints one JSON object: {"picks": [...pr numbers returned, in order...],
    # "found_tick": <1-based tick #5 was returned on, or null if never within
    # MAX_TICKS}.
    local max_ticks="$1"
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341"
    python3 - "$SCRIPT" "$max_ticks" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
max_ticks = int(sys.argv[2])

REPO = "test-org/test-repo"

def make_pr(n, head):
    return {
        "number": n, "isDraft": False,
        "author": {"login": "alice", "is_bot": False},
        "headRefOid": head, "baseRefName": "main", "headRefName": f"b{n}",
        "reviewRequests": [],
    }

m.repos_from_env = lambda: [REPO]
def fake_run(cmd):
    raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()

state = {"prs": {}}
now = 1_000_000.0
picks = []
found_tick = None
for tick in range(1, max_ticks + 1):
    prs = [make_pr(i, f"h{i}-tick{tick}") for i in range(1, 5)]
    prs.append(make_pr(5, "h5-const"))
    m.fetch_open_prs = lambda repo, _prs=prs: _prs
    due = m.first_due_pr(state, now=now)
    if due is None:
        picks.append(None)
        now += 60
        continue
    repo_got, pr_got = due
    key = f"{repo_got}#{pr_got['number']}"
    picks.append(pr_got["number"])
    # Simulate process_one() recording this pick as seen at its current head.
    state.setdefault("prs", {})[key] = {"head_sha": pr_got["headRefOid"]}
    if pr_got["number"] == 5:
        found_tick = tick
        break
    now += 60

print(json.dumps({"picks": picks, "found_tick": found_tick}))
PY
}

case_rotation_reaches_starved_pr_within_bounded_ticks() {
    local got found_tick
    got="$(run_starvation_sim 8)"
    found_tick="$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['found_tick'])" "$got")"
    # Bound is <= 5: PR 5 is 5th in the fixed sort order, so the rotating
    # cursor must reach it within 5 laps of the loop regardless of how many
    # times 1-4 keep re-becoming due in between.
    if [[ "$found_tick" =~ ^[0-9]+$ ]] && (( found_tick >= 1 && found_tick <= 5 )); then
        record_pass "fairness.rotation_reaches_starved_pr (tick $found_tick)"
    else
        record_fail "fairness.rotation_reaches_starved_pr" \
            "expected PR 5 found within 5 ticks, found_tick='$found_tick' (got=$got)"
    fi
}

case_rotation_visits_each_pr_exactly_once_in_order() {
    # Stronger than "eventually found": with every earlier PR re-due on
    # every tick, a true round-robin must visit 1,2,3,4,5 in that EXACT
    # order -- one full lap, no repeats, no skips. Anything looser (e.g. a
    # fix that only remembers "don't re-pick the literal last one") would
    # fail this even if it happened to pass the bounded-ticks check above.
    local got picks
    got="$(run_starvation_sim 8)"
    picks="$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['picks']))" "$got")"
    assert_eq "fairness.exact_round_robin_order" "[1, 2, 3, 4, 5]" "$picks"
}

# ---------------- stale cursor fallback ----------------

case_stale_cursor_falls_back_without_crashing() {
    # scheduler_cursor points at a PR identity that is no longer in this
    # tick's candidate list (closed/merged/filtered out since it was set).
    # Must not raise, and must behave as a plain from-the-top scan this one
    # tick (i.e. still finds the lowest-sorted due PR) rather than wedging.
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341"
    local got
    got="$(python3 - "$SCRIPT" <<'PY' 2>&1
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
REPO = "test-org/test-repo"
def make_pr(n, head):
    return {"number": n, "isDraft": False, "author": {"login": "alice", "is_bot": False},
            "headRefOid": head, "baseRefName": "main", "headRefName": f"b{n}",
            "reviewRequests": []}
m.repos_from_env = lambda: [REPO]
m.fetch_open_prs = lambda repo: [make_pr(1, "h1"), make_pr(2, "h2")]
def fake_run(cmd):
    raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()
state = {"prs": {}, "scheduler_cursor": "test-org/test-repo#999"}
due = m.first_due_pr(state, now=1_000_000.0)
print("none" if due is None else f"{due[0]}#{due[1]['number']}")
PY
)"
    assert_eq "fairness.stale_cursor_falls_back" "test-org/test-repo#1" "$got"
}

case_cursor_advances_to_returned_pr() {
    # The returned candidate's identity must land in state["scheduler_cursor"]
    # so the NEXT call resumes past it, not that it's merely unchanged/unset.
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341"
    local got
    got="$(python3 - "$SCRIPT" <<'PY' 2>&1
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
REPO = "test-org/test-repo"
def make_pr(n, head):
    return {"number": n, "isDraft": False, "author": {"login": "alice", "is_bot": False},
            "headRefOid": head, "baseRefName": "main", "headRefName": f"b{n}",
            "reviewRequests": []}
m.repos_from_env = lambda: [REPO]
m.fetch_open_prs = lambda repo: [make_pr(1, "h1"), make_pr(2, "h2")]
def fake_run(cmd):
    raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()
state = {"prs": {}}
m.first_due_pr(state, now=1_000_000.0)
print(state.get("scheduler_cursor"))
PY
)"
    assert_eq "fairness.cursor_advances_to_returned_pr" "test-org/test-repo#1" "$got"
}

# ---------------- priority tiers (-1, 0) beat the rotating sweep (1, 2), ----
# ---------------- regardless of cursor position (gm-au128r follow-up) -------
#
# gm-au128r follow-up (mayor's rejection of gm-gi8kie, 2026-09-11): the OLD
# single global cursor rotated across ALL tiers in one fixed (repo, tier,
# number) order. Once the cursor happened to land inside a repo's tier-2
# region -- an entirely ordinary outcome after any real tick -- a NEWLY due
# tier -1 or tier 0 PR in that SAME repo (which sorts BEFORE the cursor)
# got pushed to the very END of the rotated scan
# (candidates[start:] + candidates[:start]), behind every other due tier-2
# PR in between. Concretely: PRs #6271/#6274 (tier -1) could wait behind 9
# re-released tier-2 fix-merge PRs. The fix scans priority (tier <= 0) in
# full, unconditionally, before the sweep's rotation is even consulted.
# These tests plant the cursor at the single most adversarial position for
# the OLD code (just past a due tier-2 PR that sorts immediately before the
# priority PR in the old unsplit order) and confirm the priority PR still
# wins for BOTH priority tiers mayor named.

run_priority_precedence_sim() {
    # $1: "deploy_gate" (tier -1) or "review_requested" (tier 0) -- which
    # priority shape PR #6271 takes. #100/#101 are ordinary tier-2 PRs, both
    # freshly due (never-before-seen head), same as the rest of this file.
    local shape="$1"
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341"
    python3 - "$SCRIPT" "$shape" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
shape = sys.argv[2]

REPO = "gastownhall/gascity"
LOGIN = "quad341"

def make_sweep_pr(n):
    return {
        "number": n, "isDraft": False,
        "author": {"login": "alice", "is_bot": False},
        "headRefOid": f"h{n}-v1", "baseRefName": "main", "headRefName": f"b{n}",
        "reviewRequests": [],
    }

def make_priority_pr(n):
    if shape == "deploy_gate":
        return {
            "number": n, "isDraft": False,
            "author": {"login": LOGIN, "is_bot": False},
            "headRefOid": f"h{n}-v1", "baseRefName": "main",
            "headRefName": "deploy/gm-xyz-gate", "reviewRequests": [],
        }
    return {  # review_requested
        "number": n, "isDraft": False,
        "author": {"login": "alice", "is_bot": False},
        "headRefOid": f"h{n}-v1", "baseRefName": "main", "headRefName": f"b{n}",
        "reviewRequests": [{"login": LOGIN}],
    }

# queued_prs() sorts (repo, tier, number): the priority PR (#6271, tier -1 or
# 0) sorts FIRST within this repo's block, ahead of the tier-2 sweep PRs
# (#100, #101), regardless of shape.
prs = [make_sweep_pr(100), make_sweep_pr(101), make_priority_pr(6271)]
m.repos_from_env = lambda: [REPO]
m.fetch_open_prs = lambda repo: prs
def fake_run(cmd):
    raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()

# Adversarial cursor: pointing at #100 resumes the OLD unsplit scan at #101
# first -- [#101, #6271, #100] -- so #101 (due, tier 2) would be checked and
# returned BEFORE #6271 ever gets a look, under the pre-fix code.
state = {"prs": {}, "scheduler_cursor": f"{REPO}#100"}
due = m.first_due_pr(state, now=1_000_000.0)
print("none" if due is None else f"{due[0]}#{due[1]['number']}")
PY
}

case_priority_deploy_gate_beats_due_sweep_pr_regardless_of_cursor() {
    local got
    got="$(run_priority_precedence_sim deploy_gate)"
    assert_eq "fairness.priority_deploy_gate_beats_sweep_regardless_of_cursor" \
        "gastownhall/gascity#6271" "$got"
}

case_priority_review_requested_beats_due_sweep_pr_regardless_of_cursor() {
    local got
    got="$(run_priority_precedence_sim review_requested)"
    assert_eq "fairness.priority_review_requested_beats_sweep_regardless_of_cursor" \
        "gastownhall/gascity#6271" "$got"
}

# ---------------- soft-arch-hold release (gm-kzri0k) beats cursor ----------
# ---------------- position, but ONLY once its window has elapsed -----------
#
# gm-kzri0k: a soft_arch_hold PR (gm-r9avmr) whose window has elapsed is due
# again per _pr_due_for_review(), but it is an ordinary tier-2 sweep PR, so
# the OLD code only reached it once the cursor-rotated scan lapped all the
# way back around -- one due PR released per tick. Live 2026-09-15: PRs
# parked 11:26Z/12:01Z/12:50Z were still open at 13:36Z, many hours past
# their 45-minute window, while the queue kept processing other due PRs
# each tick. The fix scans elapsed soft-arch-hold PRs unconditionally,
# before the cursor-rotated scan is even consulted -- same shape as the
# tier -1/0 priority split above, for a different tier.

run_soft_arch_hold_release_sim() {
    # $1: "elapsed" or "open" -- whether PR #5802's soft-arch-hold window has
    # passed SOFT_ARCH_HOLD_WINDOW_SECONDS relative to `now`. #5812/#5828 are
    # ordinary tier-2 PRs, freshly due (never-before-seen head), numbered to
    # match the real incident (gastownhall/gascity#5802/5812/5828) and to
    # sort AFTER 5802 in candidate order, same as the live queue.
    local window="$1"
    export MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341"
    python3 - "$SCRIPT" "$window" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
from datetime import datetime, timezone

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
window = sys.argv[2]

REPO = "gastownhall/gascity"
NOW = 1_000_000.0
WINDOW = m.SOFT_ARCH_HOLD_WINDOW_SECONDS

def make_pr(n, head):
    return {
        "number": n, "isDraft": False,
        "author": {"login": "alice", "is_bot": False},
        "headRefOid": head, "baseRefName": "main", "headRefName": f"b{n}",
        "reviewRequests": [],
    }

# #5802's head is UNCHANGED since it was last seen -- the only possible
# reason it is due is the elapsed-window re-entry path, isolating the
# mechanism under test from the ordinary head-changed due-ness check.
held_pr = make_pr(5802, "h5802-const")
prs = [held_pr, make_pr(5812, "h5812-v1"), make_pr(5828, "h5828-v1")]
m.repos_from_env = lambda: [REPO]
m.fetch_open_prs = lambda repo: prs
def fake_run(cmd):
    raise FileNotFoundError("gh blocked in test")
m.run = fake_run
m._reset_maintainer_login_cache()

# run-dir-name-derived start time (_soft_arch_hold_start_ts fallback #2),
# parsed with NO filesystem access -- well past the window, or 60s within
# it. hold_notice_marker() resolves under an ARTIFACT_ROOT that does not
# exist in this sandbox, so load_json_file() falls through to this fallback
# for both cases, same as the missing-marker path test-queue-soft-arch-hold.sh
# already covers.
offset = (WINDOW + 60) if window == "elapsed" else 60
run_dir_ts = datetime.fromtimestamp(NOW - offset, tz=timezone.utc).strftime("%Y%m%dT%H%M%SZ")

seen_key = f"{REPO}#5802"
state = {
    "prs": {
        seen_key: {
            "head_sha": "h5802-const",
            "publish_status": "soft_arch_hold",
            "run_dir": f"/tmp/does-not-exist/{run_dir_ts}",
        },
    },
    # Cursor already past #5802 -- exactly the live incident's "5802 -> 5812
    # -> 5828 -> 5840" rotation history. Under the OLD code this resumes the
    # sweep scan at #5812, so #5802 could not be reached this tick no matter
    # how overdue its window was.
    "scheduler_cursor": seen_key,
}
due = m.first_due_pr(state, now=NOW)
print("none" if due is None else f"{due[0]}#{due[1]['number']}")
PY
}

case_soft_arch_hold_elapsed_beats_due_sweep_pr_regardless_of_cursor() {
    local got
    got="$(run_soft_arch_hold_release_sim elapsed)"
    assert_eq "fairness.soft_arch_hold_elapsed_beats_sweep_regardless_of_cursor" \
        "gastownhall/gascity#5802" "$got"
}

case_soft_arch_hold_open_window_does_not_bypass_cursor() {
    # Negative control: if the window has NOT elapsed, #5802 must NOT be
    # forced through by this new pass -- the ordinary cursor-rotated scan
    # runs as before and picks the next due sweep PR after the cursor
    # (#5812), proving the new scan is conditioned on the window actually
    # having elapsed, not a blanket bypass for every soft_arch_hold entry.
    local got
    got="$(run_soft_arch_hold_release_sim open)"
    assert_eq "fairness.soft_arch_hold_open_window_falls_through_to_cursor" \
        "gastownhall/gascity#5812" "$got"
}

# ---------------- run all ----------------

case_rotation_reaches_starved_pr_within_bounded_ticks
case_rotation_visits_each_pr_exactly_once_in_order
case_stale_cursor_falls_back_without_crashing
case_cursor_advances_to_returned_pr
case_priority_deploy_gate_beats_due_sweep_pr_regardless_of_cursor
case_priority_review_requested_beats_due_sweep_pr_regardless_of_cursor
case_soft_arch_hold_elapsed_beats_due_sweep_pr_regardless_of_cursor
case_soft_arch_hold_open_window_does_not_bypass_cursor

echo
echo "queue-scheduler-fairness: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
