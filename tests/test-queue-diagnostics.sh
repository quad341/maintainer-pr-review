#!/usr/bin/env bash
#
# test-queue-diagnostics.sh — gm-au8o7
#
# Two strictly-additive order-queue improvements, neither of which changes
# which PRs get reviewed:
#
#   (1) DIAGNOSABILITY: a failed/dead-letter state entry captures a bounded tail
#       of the failed run-pr's stderr (+ the review category it resolved, if
#       any). Before this, a run-pr that "fails early" left no run-dir and only a
#       bare last_returncode — nothing to root-cause from (this is exactly why
#       the gm-3s36l7 dead-letters were unfixable after the fact).
#
#   (2) TRIAGE CLARITY: failure/dead-letter entries for PRs that have since
#       CLOSED are pruned on the real run, so order-queue-state.json doesn't read
#       as a phantom backlog. OPEN-PR entries and "processed" audit history are
#       left untouched, and a gh outage never prunes (fail-safe).
#
# Pure-function style (mirrors test-large-diff.sh §3 and test-queue-
# prioritization.sh): import scripts/order-review-queue.py via importlib and
# monkeypatch fetch_open_prs / repos_from_env / subprocess.run / save_state so
# nothing shells out to gh or gc.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

echo "=== test-queue-diagnostics (gm-au8o7) ==="

python3 - "$SCRIPT" <<'PY'
import importlib.util, pathlib, sys, json, tempfile, contextlib, io, atexit, shutil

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

# ============================================================================
# (1) DIAGNOSABILITY — tail_text + failed-entry stderr/category capture
# ============================================================================

# --- tail_text pure behavior ---
check("tail.empty_is_empty", m.tail_text("", 2048) == "", "empty in -> empty out")
check("tail.short_returned_stripped",
      m.tail_text("  boom: it broke  ", 2048) == "boom: it broke",
      repr(m.tail_text("  boom: it broke  ", 2048)))

_big = "HEAD-NOISE\n" + ("x" * 5000) + "\nValueError: the real cause"
_t = m.tail_text(_big, 2048)
check("tail.long_truncated_to_cap", len(_t.encode("utf-8")) <= 2048 + len(b"[truncated]\n"),
      str(len(_t.encode("utf-8"))))
check("tail.long_keeps_tail_not_head",
      _t.endswith("ValueError: the real cause") and "HEAD-NOISE" not in _t,
      "should keep the final error, drop the head")
check("tail.long_marks_truncation", _t.startswith("[truncated]\n"), _t[:20])

# multibyte safety: a cut through a multi-byte char must not raise / corrupt
_uni = ("é" * 4000) + " END"
_tu = m.tail_text(_uni, 1024)
check("tail.multibyte_safe", _tu.endswith("END") and len(_tu.encode("utf-8")) <= 1024 + 16,
      str(len(_tu.encode("utf-8"))))

# --- record_failed_attempt persists the new diagnostic fields ---
st = {"prs": {}}
pr = {"number": 1655, "url": "u", "headRefOid": "sha-A", "mergeable": "UNKNOWN"}
m.record_failed_attempt(st, "r/x", pr, 2, "",
                        stderr_tail="Traceback ...\nRuntimeError: nope",
                        fail_category="fix-merge", now=1000.0)
e = st["prs"]["r/x#1655"]
check("rfa.stores_stderr_tail", e.get("stderr_tail") == "Traceback ...\nRuntimeError: nope", str(e.get("stderr_tail")))
check("rfa.stores_fail_category", e.get("fail_category") == "fix-merge", str(e.get("fail_category")))
# defaults remain empty when not supplied (back-compat with existing callers)
st2 = {"prs": {}}
m.record_failed_attempt(st2, "r/x", pr, 2, "", now=1000.0)
e2 = st2["prs"]["r/x#1655"]
check("rfa.defaults_empty_stderr", e2.get("stderr_tail") == "", str(e2.get("stderr_tail")))
check("rfa.defaults_empty_category", e2.get("fail_category") == "", str(e2.get("fail_category")))

# --- process_one (early failure, NO run-dir): stderr tail captured, category "" ---
m.save_state = lambda s: None  # don't touch disk; we inspect the in-memory dict
class _R:
    def __init__(self, rc, out="", err=""):
        self.returncode = rc; self.stdout = out; self.stderr = err
m.subprocess.run = lambda *a, **k: _R(2, out="", err="boom: run-pr exited before any run-dir\n")
st3 = {"prs": {}}
pr3 = {"number": 1655, "url": "u", "headRefOid": "sha-A", "mergeable": "UNKNOWN"}
rc = m.process_one("r/x", pr3, st3)
seen = st3["prs"]["r/x#1655"]
check("po.earlyfail.rc_propagated", rc == 2, str(rc))
check("po.earlyfail.captures_stderr", "boom: run-pr exited" in seen.get("stderr_tail", ""), repr(seen.get("stderr_tail")))
check("po.earlyfail.no_run_dir", seen.get("run_dir") == "", repr(seen.get("run_dir")))
check("po.earlyfail.category_empty", seen.get("fail_category") == "", repr(seen.get("fail_category")))

# --- process_one (LATE failure, run-dir WITH a decision): category resolved ---
rd = tempfile.mkdtemp()
atexit.register(shutil.rmtree, rd, True)  # mkdtemp names are tmpXXXX (no dot) and escape the /tmp/tmp.* sweep
(pathlib.Path(rd) / "review-decision.json").write_text(json.dumps({"category": "fix-merge"}))
m.subprocess.run = lambda *a, **k: _R(1, out=f"some log line\n{rd}\n", err="push rejected: non-fast-forward\n")
st4 = {"prs": {}}
pr4 = {"number": 1700, "url": "u", "headRefOid": "sha-Z", "mergeable": "MERGEABLE"}
rc = m.process_one("r/x", pr4, st4)
seen4 = st4["prs"]["r/x#1700"]
check("po.latefail.category_resolved", seen4.get("fail_category") == "fix-merge", repr(seen4.get("fail_category")))
check("po.latefail.captures_stderr", "push rejected" in seen4.get("stderr_tail", ""), repr(seen4.get("stderr_tail")))
check("po.latefail.keeps_run_dir", seen4.get("run_dir") == rd, repr(seen4.get("run_dir")))

# --- success path is unaffected: no stderr_tail/fail_category keys leak in ---
m.subprocess.run = lambda *a, **k: _R(0, out="", err="")
st5 = {"prs": {}}
pr5 = {"number": 1701, "url": "u", "headRefOid": "sha-Y", "mergeable": "MERGEABLE"}
m.process_one("r/x", pr5, st5)
seen5 = st5["prs"]["r/x#1701"]
check("po.success.no_fail_fields", "stderr_tail" not in seen5 and "fail_category" not in seen5,
      "success entry must not carry failure diagnostics")
check("po.success.is_processed", seen5.get("last_status") == "processed", repr(seen5.get("last_status")))

# ============================================================================
# (2) TRIAGE CLARITY — prune_closed_failed_entries
# ============================================================================

m.repos_from_env = lambda: ["r/x"]

def open_set(numbers):
    """Return a fetch_open_prs stub yielding the given OPEN PR numbers."""
    return lambda repo: [{"number": n} for n in numbers]

# dead-letter for a CLOSED PR (#999 absent from the open set) → pruned
m.fetch_open_prs = open_set([1])  # only #1 open
st = {"prs": {"r/x#999": {"last_status": "failed", "dead_lettered": True, "head_sha": "a"}}}
pruned = m.prune_closed_failed_entries(st)
check("prune.dead_closed_pruned", pruned == ["r/x#999"] and "r/x#999" not in st["prs"],
      f"pruned={pruned} remaining={list(st['prs'])}")

# dead-letter for an OPEN PR (#999 still open) → untouched
m.fetch_open_prs = open_set([999])
st = {"prs": {"r/x#999": {"last_status": "failed", "dead_lettered": True, "head_sha": "a"}}}
pruned = m.prune_closed_failed_entries(st)
check("prune.dead_open_untouched", pruned == [] and "r/x#999" in st["prs"],
      f"pruned={pruned} remaining={list(st['prs'])}")

# failed-but-not-yet-dead entry for a CLOSED PR → also pruned (same cruft class)
m.fetch_open_prs = open_set([])  # nothing open → #500 closed
st = {"prs": {"r/x#500": {"last_status": "failed", "attempt_count": 2, "head_sha": "a"}}}
pruned = m.prune_closed_failed_entries(st)
check("prune.failed_closed_pruned", pruned == ["r/x#500"] and "r/x#500" not in st["prs"],
      f"pruned={pruned} remaining={list(st['prs'])}")

# PROCESSED entry for a CLOSED PR → preserved (benign audit history)
m.fetch_open_prs = open_set([])
st = {"prs": {"r/x#42": {"last_status": "processed", "decision": "auto-merge", "head_sha": "a"}}}
pruned = m.prune_closed_failed_entries(st)
check("prune.processed_closed_preserved", pruned == [] and "r/x#42" in st["prs"],
      f"pruned={pruned} remaining={list(st['prs'])}")

# entry for a repo NOT in current scope → untouched, and never fetched
m.repos_from_env = lambda: ["r/x"]
_fetched = []
def _track_fetch(repo):
    _fetched.append(repo); return []
m.fetch_open_prs = _track_fetch
st = {"prs": {"r/y#7": {"last_status": "failed", "dead_lettered": True, "head_sha": "a"}}}
pruned = m.prune_closed_failed_entries(st)
check("prune.out_of_scope_untouched", pruned == [] and "r/y#7" in st["prs"],
      f"pruned={pruned} remaining={list(st['prs'])}")
check("prune.out_of_scope_not_fetched", _fetched == [], f"fetched={_fetched}")

# fail-safe: fetch_open_prs raises (gh down) → nothing pruned, entry kept
def _boom(repo):
    raise RuntimeError("gh unavailable")
m.fetch_open_prs = _boom
st = {"prs": {"r/x#999": {"last_status": "failed", "dead_lettered": True, "head_sha": "a"}}}
pruned = m.prune_closed_failed_entries(st)
check("prune.failsafe_no_prune_on_error", pruned == [] and "r/x#999" in st["prs"],
      f"pruned={pruned} remaining={list(st['prs'])}")

# no failed/dead candidates → returns immediately with ZERO gh calls
_fetched2 = []
def _track2(repo):
    _fetched2.append(repo); return []
m.fetch_open_prs = _track2
st = {"prs": {"r/x#1": {"last_status": "processed", "head_sha": "a"}}}
pruned = m.prune_closed_failed_entries(st)
check("prune.no_candidates_no_fetch", pruned == [] and _fetched2 == [],
      f"pruned={pruned} fetched={_fetched2}")

# mixed: in one repo, prune the closed dead-letter, keep the open one
m.repos_from_env = lambda: ["r/x"]
m.fetch_open_prs = open_set([100])  # #100 open, #200 closed
st = {"prs": {
    "r/x#100": {"last_status": "failed", "dead_lettered": True, "head_sha": "a"},
    "r/x#200": {"last_status": "failed", "dead_lettered": True, "head_sha": "b"},
}}
pruned = m.prune_closed_failed_entries(st)
check("prune.mixed_open_kept_closed_pruned",
      pruned == ["r/x#200"] and "r/x#100" in st["prs"] and "r/x#200" not in st["prs"],
      f"pruned={pruned} remaining={sorted(st['prs'])}")

# ============================================================================
# main() wiring — prune runs on the real tick, NOT under --check
# ============================================================================

_called = {"prune": 0}
def _fake_prune(state):
    _called["prune"] += 1
    return []
m.prune_closed_failed_entries = _fake_prune
m.load_state = lambda: {"prs": {}}
# Tolerant of first_due_pr's real signature: this case is about prune, not
# about how main() asks for work, and a fixed-arity stub turns any future
# kwarg (gm-ct9y7f added adopt=) into a failure of an unrelated test.
m.first_due_pr = lambda state, *a, **kw: None  # no work → main returns cleanly
_argv = sys.argv
with contextlib.redirect_stdout(io.StringIO()):
    sys.argv = ["order-review-queue.py"]; m.main()            # real run → prune
    sys.argv = ["order-review-queue.py", "--check"]; m.main()  # probe → no prune
sys.argv = _argv
check("main.prune_real_run_only", _called["prune"] == 1, f"prune calls={_called['prune']} (expected 1)")

print()
print(f"queue-diagnostics: {'all passed' if not fails else str(fails) + ' FAILED'}")
sys.exit(1 if fails else 0)
PY
rc=$?
echo
[[ "$rc" -eq 0 ]]
