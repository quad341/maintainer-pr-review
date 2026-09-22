#!/usr/bin/env bash
#
# test-queue-out-of-band-run.sh — gm-ct9y7f: a review that ran by any path other
# than an order tick leaves NO queue entry, and is therefore re-queued forever.
#
# THE BUG
#   order-queue-state.json has exactly one writer: process_one() in
#   order-review-queue.py — the DISPATCHER WRAPPER, not the reviewer. The
#   programs that actually perform a review (run-pr.sh, review-pr.sh,
#   stack-review.sh) write a complete run dir under
#   ARTIFACT_ROOT/<owner>-<repo>/pr-<N>/runs/<stamp>/ and never touch queue state.
#
#   So a manual `gc maintainer-pr-review run-pr`, the mpr skill, a stack-review
#   member intake, or the winner of a run-lock race whose loser was the order
#   tick, all leave no entry. In first_due_pr:
#
#       seen = state.get("prs", {}).get(pr_key, {})   # -> {} when absent
#       if seen.get("head_sha") != pr.get("headRefOid"):  # None != sha -> DUE
#
#   "no entry" is indistinguishable from "new PR", so the PR is due on every
#   pass forever. Measured 2026-08-22 on this fleet: 342 PRs have run dirs and
#   no queue entry, 199 of those carrying a COMPLETE verdict on disk. Against
#   the live queue, a first reconcile pass adopts 32 and drops the due count
#   161 -> 129. Re-reviewing one duplicates a finished 3-model ensemble exactly.
#
# THE FIX UNDER TEST
#   first_due_pr(state, adopt=True) reconciles from the artifacts before
#   declaring a PR due: if a run dir on disk holds a completed verdict FOR THE
#   PR'S CURRENT HEAD, adopt it into queue state as the entry process_one would
#   have written, marked "adopted": true. Single-writer stays — the reviewers
#   are not made to write queue state.
#
# WHY THE GATE IS runner-status.json phase, NOT review-decision.json status
#   Two post-synthesis gates MUTATE `category` in review-decision.json after
#   synthesis first writes it: the CodeQL veto and the human-review hold.
#   `write_runner_status "completed"` (review-pr.sh:2111) is the LAST status
#   written, after both. A run interrupted between synthesis and the veto has a
#   decision that says "completed" while carrying a PRE-VETO category — adopting
#   that would record a verdict the veto would have held, AND mark the PR
#   not-due, so nothing would ever revisit it. This is the same gate
#   mpr_salvage_completed_run() (scripts/review-failure-lib.sh:99-110) and
#   classify_dead_letter() already apply; a fourth, weaker one would drift.
#   Cases 4 and 8 are what hold that line.
#
# THE NEGATIVE CONTROLS ARE THE POINT
#   Adoption suppresses future review, so a wrong adoption is strictly worse
#   than the bug it fixes: a duplicate review costs money, a wrong adoption
#   loses a verdict silently. Every "must stay due" case below is load-bearing.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
# ORQ_SCRIPT lets this suite be pointed at a variant build — used to prove the
# fullpass.* checks actually fail on the in-loop design they guard against.
SCRIPT="${ORQ_SCRIPT:-$PACK_DIR/scripts/order-review-queue.py}"
source "$TEST_DIR/lib/tmp.sh"

echo "=== test-queue-out-of-band (gm-ct9y7f) ==="

MPR_OOB_ROOT="$(mpr_test_tmpdir queue-oob)" python3 - "$SCRIPT" <<'PY'
import importlib.util, json, os, pathlib, sys

# Point the module's CITY (and therefore STATE_DIR/STATE_FILE) and ARTIFACT_ROOT
# at a throwaway tree BEFORE exec_module: both are resolved at import time, and
# adoption CALLS save_state(). Without this the test would write the live
# .gc/state/maintainer-pr-review/order-queue-state.json of whatever tree it ran
# in. The root comes from mpr_test_tmpdir, so the shell side's single EXIT trap
# cleans it — no atexit/mkdtemp leak of the kind test-tmp-hygiene.sh tracks.
ROOT = pathlib.Path(os.environ["MPR_OOB_ROOT"])
os.environ["GC_CITY_ROOT"] = str(ROOT)
os.environ["ARTIFACT_ROOT"] = str(ROOT / "artifacts")
# Keep the idle re-derive tier out of the way: it is strictly last in
# first_due_pr and would answer "due" for reasons unrelated to adoption.
os.environ["MPR_QUEUE_REDERIVE"] = "0"

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

fails = 0
def check(name, cond, detail=""):
    global fails
    if cond:
        print(f"  ok   {name}")
    else:
        print(f"  FAIL {name} — {detail}")
        fails += 1

REPO = "gastownhall/gascity"
NOW = 1_800_000_000.0

def make_run(pr_num, stamp, head, *, phase="completed", decision=None,
             publish=None, latest=True):
    """One run dir, shaped like a real one. `phase` writes runner-status.json."""
    d = m.ARTIFACT_ROOT / "gastownhall-gascity" / f"pr-{pr_num}" / "runs" / stamp
    d.mkdir(parents=True, exist_ok=True)
    (d / "metadata.json").write_text(json.dumps(
        {"number": pr_num, "headRefOid": head, "headRefName": "b", "state": "OPEN"}))
    (d / "ensemble-status.json").write_text(json.dumps(
        {"qwen": "completed", "claude": "completed", "codex": "completed",
         "completed_count": 3, "ensemble_state": "full"}))
    if phase is not None:
        (d / "runner-status.json").write_text(json.dumps({"phase": phase}))
    if decision is not None:
        (d / "review-decision.json").write_text(json.dumps(decision))
    if publish is not None:
        (d / "publish-result.json").write_text(json.dumps(publish))
    if latest:
        link = d.parent / "latest"
        link.unlink(missing_ok=True)
        link.symlink_to(stamp)
    return d

def verdict(pr_num, category="fix-merge", **extra):
    doc = {"version": 2, "status": "completed", "category": category,
           "repo": REPO, "pr_number": pr_num}
    doc.update(extra)
    return doc

def only_pr(num, head):
    pr = {"number": num, "url": f"https://github.com/{REPO}/pull/{num}",
          "headRefOid": head, "mergeable": "MERGEABLE", "isDraft": False,
          "title": "t", "author": {"login": "someone", "is_bot": False},
          "createdAt": "2026-08-18T00:00:00Z", "reviewRequests": []}
    m.queued_prs = lambda now=None: [(REPO, pr)]
    return pr

def due_with(state, adopt=True):
    # Degrade instead of raising while the kwarg does not exist yet, so the RED
    # baseline is a countable list of failing checks rather than a traceback on
    # the first case.
    try:
        return m.first_due_pr(state, now=NOW, adopt=adopt)
    except TypeError as exc:
        if "adopt" not in str(exc):
            raise
        return m.first_due_pr(state, now=NOW)

def entry(state, num):
    return state.get("prs", {}).get(f"{REPO}#{num}", {})

# ============================================================================
# 1. THE DEFECT — a completed out-of-band verdict on the CURRENT head
# ============================================================================
print("a completed out-of-band run on the current head is adopted, not re-reviewed:")
only_pr(4976, "sha-CURRENT")
make_run(4976, "20260804T090148Z", "sha-CURRENT",
         decision=verdict(4976, "fix-merge", skipped_reason=""),
         publish={"status": "human_hold", "merged": False, "mergeable": "MERGEABLE"})
st = {"prs": {}}
check("oob.completed_current_head_not_due", due_with(st) is None,
      f"first_due_pr returned {due_with(st)}")
e = entry(st, 4976)
check("oob.outcome_recorded_in_state", bool(e), "no entry written for a completed verdict")
check("oob.records_head", e.get("head_sha") == "sha-CURRENT", repr(e.get("head_sha")))
check("oob.records_decision", e.get("decision") == "fix-merge", repr(e.get("decision")))
check("oob.records_publish_status", e.get("publish_status") == "human_hold",
      repr(e.get("publish_status")))
check("oob.last_status_processed", e.get("last_status") == "processed",
      repr(e.get("last_status")))
check("oob.marked_adopted", e.get("adopted") is True, repr(e.get("adopted")))
check("oob.records_run_dir", bool(e.get("run_dir")), "run_dir must be traceable")
# The entry must survive the tick, or the next one re-adopts from scratch and
# --check/-tick disagree about what is due.
check("oob.state_persisted_to_disk",
      m.STATE_FILE.exists()
      and f"{REPO}#4976" in json.loads(m.STATE_FILE.read_text()).get("prs", {}),
      "adoption must save_state()")

# ============================================================================
# 2. CONTROL — an intake-only stub is NOT a verdict (118 of these on the fleet)
# ============================================================================
print("negative controls — these must STAY due:")
only_pr(5203, "sha-STACK")
make_run(5203, "20260815T020341Z", "sha-STACK", phase="intake-only",
         decision=verdict(5203, "intake-only", status="intake-only", intake_only=True))
st2 = {"prs": {}}
d2 = due_with(st2)
check("stub.intake_only_still_due", d2 is not None and d2[1]["number"] == 5203,
      "an intake-only stub must not be adopted — synthesis never ran")
check("stub.no_entry_written", not entry(st2, 5203), "a refused adoption must write nothing")

# ============================================================================
# 3. CONTROL — a verdict of a SUPERSEDED head must not suppress review
# ============================================================================
only_pr(4977, "sha-NEW")
make_run(4977, "20260804T090148Z", "sha-OLD", decision=verdict(4977, "fix-merge"),
         publish={"status": "human_hold", "merged": False})
st3 = {"prs": {}}
d3 = due_with(st3)
check("stale.old_head_verdict_still_due", d3 is not None and d3[1]["number"] == 4977,
      "a review describes the code it read; a force-push invalidates it")
check("stale.no_entry_written", not entry(st3, 4977), "must not record a stale verdict")

# ============================================================================
# 4. CONTROL — the phase gate. Synthesis wrote a category; the veto never ran.
# ============================================================================
only_pr(4978, "sha-CURRENT")
make_run(4978, "20260804T090148Z", "sha-CURRENT", phase="synthesizing",
         decision=verdict(4978, "auto-merge"))
st4 = {"prs": {}}
d4 = due_with(st4)
check("phase.pre_veto_category_still_due", d4 is not None and d4[1]["number"] == 4978,
      "phase!=completed means a post-synthesis gate may not have run yet")
check("phase.no_entry_written", not entry(st4, 4978), "must not adopt a pre-veto category")

# A run that never wrote runner-status.json at all is equally unadoptable.
only_pr(4979, "sha-CURRENT")
make_run(4979, "20260804T090148Z", "sha-CURRENT", phase=None,
         decision=verdict(4979, "auto-merge"))
st5 = {"prs": {}}
d5 = due_with(st5)
check("phase.missing_runner_status_still_due", d5 is not None and d5[1]["number"] == 4979,
      "no runner-status.json -> cannot prove every gate ran")

# ============================================================================
# 5. CONTROL — completed, but carrying no verdict to adopt (4 real cases)
# ============================================================================
only_pr(4980, "sha-CURRENT")
make_run(4980, "20260804T090148Z", "sha-CURRENT",
         decision={"version": 2, "status": "completed", "category": "",
                   "repo": REPO, "pr_number": 4980})
st6 = {"prs": {}}
d6 = due_with(st6)
check("empty.no_category_still_due", d6 is not None and d6[1]["number"] == 4980,
      "an empty category is not a verdict")

# ============================================================================
# 6. CONTROL — the run dir belongs to a DIFFERENT PR
# ============================================================================
# runs/latest is a symlink the pipeline rewrites; adopting another PR's decision
# would record one contributor's review against another's PR. Same cross-check
# mpr_salvage_completed_run applies.
only_pr(4981, "sha-CURRENT")
make_run(4981, "20260804T090148Z", "sha-CURRENT", decision=verdict(9999, "auto-merge"))
st7 = {"prs": {}}
d7 = due_with(st7)
check("crosspr.foreign_decision_still_due", d7 is not None and d7[1]["number"] == 4981,
      "decision.pr_number must match the PR being adopted")

# ============================================================================
# 7. THE QUOTA CLASS — newest run FAILED, an earlier run on the SAME head is complete
# ============================================================================
print("a same-head verdict behind a failed retry is still adopted (gm-iv92na class):")
# Live shape on 2026-08-22 for gascity #5384, #5387, #5398: a complete review,
# then a retry that died on an exhausted Claude account leaving phase=failed.
# runs/latest points at the FAILURE, so newest-run-only adoption throws the
# paid-for verdict away and re-reviews forever.
only_pr(5384, "sha-CURRENT")
make_run(5384, "20260818T185742Z", "sha-CURRENT", decision=verdict(5384, "auto-merge"),
         publish={"status": "published", "merged": False}, latest=False)
make_run(5384, "20260821T002855Z", "sha-CURRENT", phase="failed", latest=True)
st8 = {"prs": {}}
check("quota.completed_behind_failed_retry_adopted", due_with(st8) is None,
      f"first_due_pr returned {due_with(st8)}")
check("quota.adopts_the_completed_run",
      entry(st8, 5384).get("decision") == "auto-merge",
      repr(entry(st8, 5384).get("decision")))
check("quota.run_dir_points_at_the_completed_run",
      "20260818T185742Z" in str(entry(st8, 5384).get("run_dir", "")),
      repr(entry(st8, 5384).get("run_dir")))

# ...but scanning back must NOT cross a head boundary.
only_pr(5385, "sha-NEW")
make_run(5385, "20260818T185742Z", "sha-OLD", decision=verdict(5385, "auto-merge"),
         latest=False)
make_run(5385, "20260821T002855Z", "sha-NEW", phase="failed", latest=True)
st9 = {"prs": {}}
d9 = due_with(st9)
check("quota.scanback_respects_head_boundary", d9 is not None and d9[1]["number"] == 5385,
      "an older run on a DIFFERENT head is not this head's verdict")

# ============================================================================
# 8. THE VETO HOLD MUST RIDE ALONG
# ============================================================================
print("an adopted entry carries what the re-derive tier needs:")
# gm-ackexu's re-derive tier unsticks a CodeQL-vetoed PR once the rule or the
# alerts move — but only if the entry records WHAT it is held on. An adopted
# entry without codeql_hold is terminal-on-this-head with no way back, which
# would permanently strand exactly the PRs the net-new veto fix (gm-k79i1u) was
# meant to release.
only_pr(5405, "sha-CURRENT")
make_run(5405, "20260819T101010Z", "sha-CURRENT",
         decision=verdict(5405, "request-changes",
                          codeql={"veto_applied": True,
                                  "precheck": {"alerts": [{"number": 41}, {"number": 7}]}}),
         publish={"status": "human_hold", "merged": False})
st10 = {"prs": {}}
check("veto.adopted_and_not_due", due_with(st10) is None, f"returned {due_with(st10)}")
hold = entry(st10, 5405).get("codeql_hold")
check("veto.codeql_hold_recorded", isinstance(hold, dict), repr(hold))
check("veto.codeql_hold_alert_ids", (hold or {}).get("alert_ids") == [7, 41],
      repr((hold or {}).get("alert_ids")))
# An ordinary entry must NOT grow a null key — order-queue-state.json is 767KB
# and process_one deliberately omits it.
check("veto.absent_when_no_veto", "codeql_hold" not in entry(st, 4976),
      "no veto -> key omitted, matching process_one")

# ============================================================================
# 9. --check MUST STAY SIDE-EFFECT-FREE
# ============================================================================
print("--check performs no adoption and no state write:")
only_pr(4982, "sha-CURRENT")
make_run(4982, "20260804T090148Z", "sha-CURRENT", decision=verdict(4982, "fix-merge"))
m.STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
m.STATE_FILE.write_text(json.dumps({"prs": {}}))
before_mtime = m.STATE_FILE.stat().st_mtime_ns
before_text = m.STATE_FILE.read_text()
st11 = {"prs": {}}
d11 = due_with(st11, adopt=False)
check("check.reports_due_without_adopting", d11 is not None and d11[1]["number"] == 4982,
      "--check must still answer the 'is work due?' question")
check("check.writes_no_entry", not entry(st11, 4982), "adopt=False must not mutate state")
check("check.state_file_untouched",
      m.STATE_FILE.stat().st_mtime_ns == before_mtime
      and m.STATE_FILE.read_text() == before_text,
      "adopt=False must not write order-queue-state.json")
# Default must be the safe one: a caller that forgets the kwarg gets no writes.
st12 = {"prs": {}}
m.first_due_pr(st12, now=NOW)
check("check.adopt_defaults_off", not entry(st12, 4982),
      "first_due_pr must default adopt=False so --check cannot regress")

# ============================================================================
# 10. AN EXISTING ENTRY IS AUTHORITATIVE — adoption only fills ABSENCES
# ============================================================================
print("adoption never overwrites what the dispatcher already recorded:")
only_pr(4983, "sha-CURRENT")
make_run(4983, "20260804T090148Z", "sha-CURRENT", decision=verdict(4983, "auto-merge"))
st13 = {"prs": {f"{REPO}#4983": {"head_sha": "sha-CURRENT", "last_status": "processed",
                                 "decision": "request-changes"}}}
check("existing.same_head_entry_wins", due_with(st13) is None, "already terminal on this head")
check("existing.not_overwritten", entry(st13, 4983).get("decision") == "request-changes",
      repr(entry(st13, 4983).get("decision")))
check("existing.not_marked_adopted", "adopted" not in entry(st13, 4983),
      "a dispatcher-written entry must stay distinguishable from an adopted one")

# ============================================================================
# 11. A DUE PR AHEAD OF AN ADOPTABLE ONE MUST NOT BLOCK THE DRAIN
# ============================================================================
print("reconciliation is a full pass, not opportunistic-until-first-due:")
# THIS IS THE ONE THAT CAUGHT A REAL NO-OP. The obvious implementation adopts
# inside first_due_pr's selection loop, just before returning a PR as due — but
# that loop RETURNS at the first due PR, so everything behind it is never
# examined. Measured against live state 2026-08-22: the first due PR was
# gascity#5003, which has no adoptable run, and the recoverable verdicts are
# almost all numbered above it. In-loop adoption adopted exactly ZERO of the 32,
# and would have gone on adopting zero every 30 minutes forever. Proven, not
# argued: ORQ_SCRIPT=<in-loop build> fails exactly this check.
#
# The queue is ordered by PR number, so a LOWER-numbered unadoptable PR is the
# blocker. #5100 is due and has nothing on disk; #5200 has a complete verdict.
prs = []
for num, head in ((5100, "sha-A"), (5200, "sha-B")):
    prs.append((REPO, {"number": num, "url": f"https://github.com/{REPO}/pull/{num}",
                       "headRefOid": head, "mergeable": "MERGEABLE", "isDraft": False,
                       "title": "t", "author": {"login": "someone", "is_bot": False},
                       "createdAt": "2026-08-18T00:00:00Z", "reviewRequests": []}))
m.queued_prs = lambda now=None: list(prs)
make_run(5200, "20260819T120000Z", "sha-B", decision=verdict(5200, "auto-merge"))
st14 = {"prs": {}}
d14 = due_with(st14)
check("fullpass.blocker_still_dispatched", d14 is not None and d14[1]["number"] == 5100,
      "the genuinely-unreviewed PR is still what the tick dispatches")
check("fullpass.adopts_behind_the_blocker", entry(st14, 5200).get("adopted") is True,
      "an unadoptable due PR must not stop the drain behind it")
check("fullpass.blocker_not_adopted", not entry(st14, 5100),
      "nothing on disk for #5100 — it must stay unrecorded and due")

# ============================================================================
# 12. A REPEAT OUT-OF-BAND RUN ON AN UNCHANGED HEAD MUST NOT FREEZE (gm-a9xewo)
# ============================================================================
print("a second out-of-band run on the SAME already-adopted head is re-adopted:")
# Live shape 2026-08-30: gascity#5746 was adopted once, then 7 more out-of-band
# runs landed on disk for the identical head. reconcile_out_of_band's guard
# compared only head_sha, so none of the 7 were ever seen — the entry stayed
# frozen at the first adoption forever. A fleet sweep the same day found 33
# adopted entries one repeat run away from the same freeze.
only_pr(5600, "sha-REPEAT")
make_run(5600, "20260830T010000Z", "sha-REPEAT",
         decision=verdict(5600, "fix-merge"),
         publish={"status": "held_for_deploy_gate", "merged": False})
st15 = {"prs": {}}
n15a = m.reconcile_out_of_band(st15, m.queued_prs())
check("repeat.first_pass_adopts", n15a == 1 and entry(st15, 5600).get("decision") == "fix-merge",
      f"adopted={n15a} entry={entry(st15, 5600)}")
first_run_dir = entry(st15, 5600).get("run_dir")
# A second, later out-of-band run completes on the SAME head with a DIFFERENT
# verdict — e.g. a re-review after the gate gm-0ckio's fix targets re-ran on
# purpose, or any other out-of-band caller from gm-ct9y7f's own unresolved
# list of spawn paths.
make_run(5600, "20260830T173716Z", "sha-REPEAT",
         decision=verdict(5600, "auto-merge"),
         publish={"status": "published", "merged": True})
n15b = m.reconcile_out_of_band(st15, m.queued_prs())
check("repeat.second_pass_re_adopts", n15b == 1,
      f"a repeat run on an unchanged already-adopted head must be counted, got {n15b}")
e15 = entry(st15, 5600)
check("repeat.run_dir_advances", e15.get("run_dir") != first_run_dir
      and "20260830T173716Z" in str(e15.get("run_dir", "")), repr(e15.get("run_dir")))
check("repeat.decision_advances", e15.get("decision") == "auto-merge", repr(e15.get("decision")))
check("repeat.publish_status_advances", e15.get("publish_status") == "published",
      repr(e15.get("publish_status")))
check("repeat.still_marked_adopted", e15.get("adopted") is True, repr(e15.get("adopted")))
check("repeat.head_unchanged_throughout", e15.get("head_sha") == "sha-REPEAT",
      repr(e15.get("head_sha")))

print("...but an unchanged head with nothing NEW on disk is left untouched:")
only_pr(5601, "sha-ONE")
make_run(5601, "20260830T010000Z", "sha-ONE", decision=verdict(5601, "fix-merge"),
         publish={"status": "held_for_deploy_gate", "merged": False})
st16 = {"prs": {}}
m.reconcile_out_of_band(st16, m.queued_prs())
before16 = dict(entry(st16, 5601))
saved16 = []
_real_save16 = m.save_state
m.save_state = lambda st: saved16.append(1)
try:
    n16 = m.reconcile_out_of_band(st16, m.queued_prs())
finally:
    m.save_state = _real_save16
check("repeat.noop_when_nothing_new", n16 == 0, f"a stable single run must not re-count, got {n16}")
check("repeat.noop_not_rewritten", entry(st16, 5601) == before16,
      f"before={before16} after={entry(st16, 5601)}")
check("repeat.noop_does_not_save", not saved16,
      "no new run on disk means no state write, same as any other declined pass")

print("...and a DISPATCHER entry on that same unchanged, multi-run head is still never touched:")
# The sharpest version of the existing.* invariant above (section 10), now with
# more than one completed run sitting on disk for the head — proof that only an
# entry THIS module marked "adopted" is ever eligible for re-scan, never a
# process_one entry, no matter how many out-of-band runs accumulate behind it.
only_pr(5602, "sha-DISPATCH")
make_run(5602, "20260830T010000Z", "sha-DISPATCH", decision=verdict(5602, "fix-merge"))
make_run(5602, "20260830T173716Z", "sha-DISPATCH", decision=verdict(5602, "auto-merge"))
st17 = {"prs": {f"{REPO}#5602": {"head_sha": "sha-DISPATCH", "last_status": "processed",
                                  "decision": "request-changes"}}}
n17 = m.reconcile_out_of_band(st17, m.queued_prs())
check("repeat.dispatcher_entry_ignored_even_with_multiple_runs", n17 == 0,
      f"a dispatcher entry must never be re-scanned, got adopted={n17}")
check("repeat.dispatcher_decision_untouched", entry(st17, 5602).get("decision") == "request-changes",
      repr(entry(st17, 5602).get("decision")))
check("repeat.dispatcher_still_not_marked_adopted", "adopted" not in entry(st17, 5602),
      "a dispatcher-written entry must never gain the adopted key")

# ============================================================================
# 13. THE WIRING — main() must actually turn adoption on
# ============================================================================
print("main() passes adopt=not args.check:")
# Everything above tests first_due_pr. None of it would notice if main() simply
# never passed adopt=True: the default is False, so the whole feature would be
# dead in production with a green suite. Capture the kwarg rather than running a
# real tick, which would shell out to gh and dispatch run-pr.
#
# This check and the save_state call-count assertions below are carried over
# from the prior session's draft of this file (found untracked in the city root,
# preserved at refs/rescue/gm-ct9y7f-prior-session-test); they cover a seam the
# rest of this suite does not reach.
seen_adopt = []
_real_fdp = m.first_due_pr
m.first_due_pr = lambda state, now=None, adopt=False: (seen_adopt.append(adopt), None)[1]
m.load_state = lambda: {"prs": {}}
m.prune_closed_failed_entries = lambda state: []
m.dead_letter_warning = lambda state: ""
_argv = sys.argv
try:
    sys.argv = ["order-review-queue.py", "--check"]; m.main()
    sys.argv = ["order-review-queue.py"]; m.main()
finally:
    sys.argv = _argv
    m.first_due_pr = _real_fdp
check("main.adopt_off_under_check_on_for_real_run", seen_adopt == [False, True],
      f"adopt kwargs seen: {seen_adopt}")

# ============================================================================
# 14. A DECLINED PASS MUST NOT REWRITE THE STATE FILE
# ============================================================================
print("a pass that adopts nothing writes nothing:")
# save_state is an unconditional whole-file write of a ~767KB document. A tick
# that adopts nothing must not pay it, and must not churn the file's mtime —
# which is also what makes the --check assertion above meaningful.
saved = []
_real_save = m.save_state
m.save_state = lambda st: saved.append(1)
try:
    only_pr(5501, "sha-NONE")            # no run dir on disk at all
    m.reconcile_out_of_band({"prs": {}}, m.queued_prs())
    check("nowrite.decline_does_not_save", not saved, f"save_state calls={len(saved)}")
    saved.clear()
    only_pr(5502, "sha-YES")
    make_run(5502, "20260819T130000Z", "sha-YES", decision=verdict(5502, "auto-merge"))
    n = m.reconcile_out_of_band({"prs": {}}, m.queued_prs())
    check("nowrite.adoption_saves_once", n == 1 and len(saved) == 1,
          f"adopted={n} save_state calls={len(saved)}")
finally:
    m.save_state = _real_save

# ============================================================================
# 15. RELEASE-HOLD ON A COMPLETED HELD RUN MUST SURVIVE ONE RECONCILE TICK
#     (gm-42792w)
# ============================================================================
print("release_queue_entry on a completed held run survives reconcile and goes due:")
# THE BUG: release_queue_entry used to `del prs[target]`, on the theory that a
# missing entry is picked up by first_due_pr's head_sha-mismatch branch like a
# fresh push. It never reaches that branch: main() always calls
# first_due_pr(adopt=True), which runs reconcile_out_of_band FIRST on every
# tick — and for exactly the case a hold release is clearing (a completed run
# sitting on disk at a head that has not moved), adopt_completed_run re-derives
# the SAME held entry from runner-status.json before the selection loop ever
# sees "missing". The release was silently undone within one tick, no error.
only_pr(5700, "sha-HELD")
make_run(5700, "20260825T090000Z", "sha-HELD",
         decision=verdict(5700, "fix-merge"),
         publish={"status": "human_hold", "merged": False})
st18 = {"prs": {}}
# Seed the held entry the way a real dispatcher tick would have (adopted once).
n18 = m.reconcile_out_of_band(st18, m.queued_prs())
check("release.seed_adopts_held_entry",
      n18 == 1 and entry(st18, 5700).get("publish_status") == "human_hold",
      f"adopted={n18} entry={entry(st18, 5700)}")

count, msg = m.release_queue_entry(st18, f"{REPO}#5700", now=NOW)
check("release.reports_one_released", count == 1, f"count={count} msg={msg!r}")
released_entry = entry(st18, 5700)
check("release.records_retryable_failed", released_entry.get("last_status") == "failed",
      repr(released_entry.get("last_status")))
check("release.attempt_count_one", released_entry.get("attempt_count") == 1,
      repr(released_entry.get("attempt_count")))
check("release.not_dead_lettered", released_entry.get("dead_lettered") is False,
      repr(released_entry.get("dead_lettered")))
check("release.fail_cause_is_hold_released", released_entry.get("fail_cause") == m.CAUSE_HOLD_RELEASED,
      repr(released_entry.get("fail_cause")))
check("release.head_sha_carried_over", released_entry.get("head_sha") == "sha-HELD",
      repr(released_entry.get("head_sha")))
check("release.no_adopted_key", "adopted" not in released_entry,
      "an 'adopted' key would make reconcile_out_of_band re-scan and re-derive over this entry")
check("release.retry_already_due", m.retry_due(released_entry, NOW),
      "backoff must already be satisfied so the very next tick picks it up")

# THE ASSERTION THAT WOULD HAVE CAUGHT gm-42792w: a full adopt=True tick, the
# same one main() runs every cycle, must not silently re-freeze the release.
n18b = m.reconcile_out_of_band(st18, m.queued_prs())
check("release.reconcile_does_not_reclobber", n18b == 0,
      f"a dispatcher-shaped entry (no 'adopted' key) must be left untouched, got adopted={n18b}")
check("release.survives_reconcile_still_failed", entry(st18, 5700).get("last_status") == "failed",
      repr(entry(st18, 5700)))
d18 = due_with(st18)
check("release.due_on_next_tick", d18 is not None and d18[1]["number"] == 5700,
      f"first_due_pr(adopt=True) must return the released PR as due, got {d18}")

# A missing entry is still a harmless no-op — clear-hold calls this
# unconditionally even when the queue never recorded the PR at all.
st19 = {"prs": {}}
count19, msg19 = m.release_queue_entry(st19, f"{REPO}#9999", now=NOW)
check("release.missing_entry_is_noop_success", count19 == 0 and "9999" in msg19,
      f"count={count19} msg={msg19!r}")

# dry-run must not mutate state.
only_pr(5701, "sha-HELD2")
make_run(5701, "20260825T090000Z", "sha-HELD2", decision=verdict(5701, "fix-merge"),
         publish={"status": "human_hold", "merged": False})
st20 = {"prs": {}}
m.reconcile_out_of_band(st20, m.queued_prs())
before20 = dict(entry(st20, 5701))
count20, msg20 = m.release_queue_entry(st20, f"{REPO}#5701", dry_run=True, now=NOW)
check("release.dry_run_reports_would", count20 == 1 and "dry-run" in msg20, f"msg={msg20!r}")
check("release.dry_run_does_not_mutate", entry(st20, 5701) == before20,
      f"before={before20} after={entry(st20, 5701)}")

# ============================================================================
# 16. A REVIEW-COMPLETE, FIX-NEVER-PUSHED RUN MUST NOT BE TERMINAL (gm-o3yvhx)
# ============================================================================
print("a fix-merge/cherry-pick verdict with no fix commit and no publish outcome is retried, not stranded:")
# THE BUG (live instance: gastownhall/gascity#6135). review-pr.sh's
# "completed" — the gate adoptable_run_for scans for — only means synthesis
# and its two post-hoc gates ran. It says nothing about the SEPARATE
# fix-executor/publish stage run-pr.sh drives afterward. An order-level kill
# between the verdict and the fix-executor's push leaves review-decision.json
# holding a real fix-merge/cherry-pick category, but no fix-executor.json and
# no publish-result.json at all. Before this fix, adopt_completed_run recorded
# that as "processed" — terminal-on-this-head — so first_due_pr never
# revisited it and a real, actionable verdict sat invisible forever: the same
# shape as gm-26ajk/gm-vz8mfa/gm-8zz8qa wearing another hat.
only_pr(6135, "sha-KILLED")
make_run(6135, "20260905T000000Z", "sha-KILLED", decision=verdict(6135, "fix-merge"))
st21 = {"prs": {}}
n21 = m.reconcile_out_of_band(st21, m.queued_prs())
check("interrupted.counted_as_a_reconcile_change", n21 == 1, f"adopted={n21}")
e21 = entry(st21, 6135)
check("interrupted.not_terminal_processed", e21.get("last_status") == "failed",
      repr(e21.get("last_status")))
check("interrupted.fail_cause_is_interrupted", e21.get("fail_cause") == m.CAUSE_INTERRUPTED,
      repr(e21.get("fail_cause")))
check("interrupted.fail_category_records_verdict", e21.get("fail_category") == "fix-merge",
      repr(e21.get("fail_category")))
check("interrupted.attempt_count_one", e21.get("attempt_count") == 1, repr(e21.get("attempt_count")))
check("interrupted.not_dead_lettered", e21.get("dead_lettered") is False, repr(e21.get("dead_lettered")))
check("interrupted.head_sha_recorded", e21.get("head_sha") == "sha-KILLED", repr(e21.get("head_sha")))
check("interrupted.run_dir_traceable", "20260905T000000Z" in str(e21.get("run_dir", "")),
      repr(e21.get("run_dir")))
check("interrupted.no_adopted_key", "adopted" not in e21,
      "an 'adopted' key would make reconcile_out_of_band re-scan this instead of "
      "deferring to first_due_pr's ordinary retry/backoff")

# Backoff, not an immediate re-pick — and it must be REACHABLE, not stranded a
# second way by never becoming due. Read the real last_attempt_ts back rather
# than assuming a fixed clock: this path threads no `now`, same as the
# gm-wim28o in_flight_since precedent it mirrors, so record_failed_attempt
# stamps real wall-clock time here.
last_ts = float(e21.get("last_attempt_ts", 0) or 0)
check("interrupted.not_immediately_due", not m.retry_due(e21, last_ts),
      "attempt 1 must still serve its 1h backoff, not re-fire on the very next tick")
check("interrupted.due_once_backoff_elapses",
      m.retry_due(e21, last_ts + m.backoff_seconds(1) + 1),
      "backoff must actually end — an entry that never becomes due is stranded a different way")

# A second reconcile pass on the SAME unchanged head must leave this alone: no
# "adopted" key means the skip-guard (section 12, gm-a9xewo) never calls
# adopt_completed_run again — first_due_pr's ordinary failed/backoff path owns
# it from here, with no separate scheduler mechanism for this shape.
snapshot21 = dict(e21)
n21b = m.reconcile_out_of_band(st21, m.queued_prs())
check("interrupted.second_pass_leaves_it_alone", n21b == 0, f"adopted={n21b}")
check("interrupted.state_unchanged_by_second_pass", entry(st21, 6135) == snapshot21,
      f"before={snapshot21} after={entry(st21, 6135)}")

print("...cherry-pick gets the same treatment as fix-merge:")
only_pr(6136, "sha-KILLED2")
make_run(6136, "20260905T000000Z", "sha-KILLED2", decision=verdict(6136, "cherry-pick"))
st22 = {"prs": {}}
m.reconcile_out_of_band(st22, m.queued_prs())
e22 = entry(st22, 6136)
check("interrupted.cherry_pick_also_failed", e22.get("last_status") == "failed",
      repr(e22.get("last_status")))
check("interrupted.cherry_pick_fail_category", e22.get("fail_category") == "cherry-pick",
      repr(e22.get("fail_category")))

print("...but auto-merge is unaffected — it never has a fix_commit even clean:")
only_pr(6137, "sha-CLEAN")
make_run(6137, "20260905T000000Z", "sha-CLEAN", decision=verdict(6137, "auto-merge"))
st23 = {"prs": {}}
n23 = m.reconcile_out_of_band(st23, m.queued_prs())
e23 = entry(st23, 6137)
check("interrupted.auto_merge_still_processed", n23 == 1 and e23.get("last_status") == "processed",
      repr(e23.get("last_status")))
check("interrupted.auto_merge_marked_adopted", e23.get("adopted") is True, repr(e23.get("adopted")))

print("...and a genuine human-hold on the SAME empty-fix_commit shape stays terminal:")
# The interaction this fix must not break: a fix-merge verdict that reached
# escalate_to_human_hold (any reason) has ALSO not pushed a fix and is ALSO
# not merged, but it is a deliberate, completed disposition, not an
# interrupted one — process_one treats a non-infra hold as "processed" on
# purpose (see the gm-8zz8qa block above) and adoption must agree. The
# distinguishing signal is publish["status"] being non-empty, NOT fix_commit
# or merged — section 1/3/8/12/15 above already exercise this shape; this one
# names the interaction explicitly so a future edit here trips over it.
only_pr(6138, "sha-HELD3")
make_run(6138, "20260905T000000Z", "sha-HELD3", decision=verdict(6138, "fix-merge"),
         publish={"status": "human_hold", "merged": False})
st24 = {"prs": {}}
n24 = m.reconcile_out_of_band(st24, m.queued_prs())
e24 = entry(st24, 6138)
check("interrupted.human_hold_stays_processed", n24 == 1 and e24.get("last_status") == "processed",
      repr(e24.get("last_status")))
check("interrupted.human_hold_publish_status_recorded", e24.get("publish_status") == "human_hold",
      repr(e24.get("publish_status")))

print("...and a fix that WAS pushed but never reached a publish outcome stays processed:")
# The narrower sibling gap this bead deliberately leaves alone (see the bead
# notes): fix-executor did push, so the work is not invisible — it is live on
# the PR's branch — even though publish never ran. Only an EMPTY fix_commit is
# this bug's signature; a real one is left as "processed", same as today.
only_pr(6139, "sha-PUSHED")
run6139 = make_run(6139, "20260905T000000Z", "sha-PUSHED", decision=verdict(6139, "fix-merge"))
(run6139 / "fix-executor.json").write_text(json.dumps({"status": "applied", "commit": "deadbeef"}))
st25 = {"prs": {}}
n25 = m.reconcile_out_of_band(st25, m.queued_prs())
e25 = entry(st25, 6139)
check("interrupted.pushed_fix_stays_processed", n25 == 1 and e25.get("last_status") == "processed",
      repr(e25.get("last_status")))
check("interrupted.pushed_fix_commit_recorded", e25.get("fix_commit") == "deadbeef",
      repr(e25.get("fix_commit")))

print()
print(f"queue-out-of-band: {'all passed' if not fails else str(fails) + ' FAILED'}")
sys.exit(1 if fails else 0)
PY
rc=$?
echo
[[ "$rc" -eq 0 ]]
