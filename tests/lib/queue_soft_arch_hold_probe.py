"""Probe for test-queue-soft-arch-hold.sh (gm-r9avmr).

Drives order-review-queue.py's soft-arch-hold helpers
(_soft_arch_hold_start_ts / soft_arch_hold_window_elapsed / _pr_due_for_review,
via hold_notice_marker) and, for the two decision-category modes, process_one()
itself -- against a synthetic single-PR candidate and real-filesystem fixtures
(a hold-notice.json marker, a run dir). Never a live gh call: every helper
under test here is a pure filesystem read.

argv: <order-review-queue.py> <mode>

modes (each prints one line):
  due_window_open
      seen=soft_arch_hold, a FRESH hold-notice.json (first_flagged_ts = now)
      -> NOT_DUE (still inside the window, nothing spent)
  due_window_elapsed
      same, but first_flagged_ts far enough in the past -> DUE
  due_dead_lettered
      elapsed window but dead_lettered=True -> NOT_DUE (never re-spends a
      dead-lettered PR, same shape as held_for_deploy_gate's own check)
  missing_marker_fails_open
      no hold-notice.json AND no run_dir recorded at all -> DUE (elapsed=True;
      mayor, 2026-09-14: "a missing or unreadable hold-notice marker must not
      park the PR forever")
  run_dir_name_fallback
      no hold-notice.json; seen["run_dir"]'s own NAME is a parseable UTC
      stamp (the mpr_latest_run_dir convention) -> elapsed tracks THAT stamp
      (prints two words: due-just-after-stamp due-past-window, proving the
      tier is actually consulted rather than immediately fail-open)
  publish_result_mtime_fallback
      no hold-notice.json; run_dir's name does NOT parse; the run dir's own
      publish-result.json mtime is used instead (same two-word shape)
  auto_merge_not_failed
      process_one() with decision=auto-merge, publish status=soft_arch_hold
      -> confirms last_status stays "processed", not "failed" (gm-1mzotl's
      guard -- "decision in _SHIP_WITH_FIX_CATEGORIES and not fix_commit and
      not publish_status" -- does not misfire; auto-merge is outside that
      category tuple anyway, this pins it explicitly rather than by omission)
  fix_merge_not_failed
      same, decision=fix-merge -- the category gm-1mzotl's guard actually
      targets, and the plan's flagged gap: an *empty* publish_status is what
      trips that guard, and "soft_arch_hold" is never empty
"""
import contextlib
import io
import json
import os
import importlib.util
import pathlib
import sys
import tempfile
import types
from datetime import datetime, timezone

mode = sys.argv[2]

ARTIFACT_ROOT = tempfile.mkdtemp()
# Read at module-load time by order-review-queue.py's own ARTIFACT_ROOT
# assignment -- must be set before exec_module.
os.environ["ARTIFACT_ROOT"] = ARTIFACT_ROOT
os.environ["MPR_QUEUE_REDERIVE"] = "0"

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

REPO = "o/r"
HEAD_SHA = "deadbeef00"
PR = {
    "number": 42,
    "headRefOid": HEAD_SHA,
    "mergeable": "MERGEABLE",
    "url": "https://github.com/o/r/pull/42",
    "author": {"login": "fake-contributor"},
}
PR_KEY = f"{REPO}#{PR['number']}"

WINDOW = m.SOFT_ARCH_HOLD_WINDOW_SECONDS  # the real default (2700s), unstubbed
NOW = 1_800_000_000.0  # fixed, arbitrary reference instant


def iso(epoch):
    return datetime.fromtimestamp(epoch, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def write_marker(first_flagged_ts, signature="arch-topic-flag-fyi", head_sha=HEAD_SHA):
    marker = m.hold_notice_marker(REPO, PR["number"])
    marker.parent.mkdir(parents=True, exist_ok=True)
    marker.write_text(json.dumps({
        "signature": signature,
        "head_sha": head_sha,
        "first_flagged_ts": first_flagged_ts,
    }))
    return marker


def due_word(due):
    return "DUE" if due else "NOT_DUE"


if mode == "due_window_open":
    write_marker(iso(NOW))
    seen = {"publish_status": "soft_arch_hold", "head_sha": HEAD_SHA}
    print(due_word(m._pr_due_for_review(REPO, PR, seen, NOW)))

elif mode == "due_window_elapsed":
    write_marker(iso(NOW - WINDOW - 1))
    seen = {"publish_status": "soft_arch_hold", "head_sha": HEAD_SHA}
    print(due_word(m._pr_due_for_review(REPO, PR, seen, NOW)))

elif mode == "due_dead_lettered":
    write_marker(iso(NOW - WINDOW - 1))
    seen = {
        "publish_status": "soft_arch_hold",
        "head_sha": HEAD_SHA,
        "dead_lettered": True,
    }
    print(due_word(m._pr_due_for_review(REPO, PR, seen, NOW)))

elif mode == "missing_marker_fails_open":
    seen = {"publish_status": "soft_arch_hold", "head_sha": HEAD_SHA}
    print(due_word(m._pr_due_for_review(REPO, PR, seen, NOW)))

elif mode == "run_dir_name_fallback":
    run_dir = pathlib.Path(tempfile.mkdtemp()) / "20260101T000000Z"
    run_dir.mkdir()
    seen = {
        "publish_status": "soft_arch_hold",
        "head_sha": HEAD_SHA,
        "run_dir": str(run_dir),
    }
    stamp_epoch = datetime(2026, 1, 1, tzinfo=timezone.utc).timestamp()
    just_after = stamp_epoch + 10
    past_window = stamp_epoch + WINDOW + 10
    print(
        due_word(m._pr_due_for_review(REPO, PR, seen, just_after)),
        due_word(m._pr_due_for_review(REPO, PR, seen, past_window)),
    )

elif mode == "publish_result_mtime_fallback":
    run_dir = pathlib.Path(tempfile.mkdtemp()) / "not-a-parseable-stamp"
    run_dir.mkdir()
    pr_file = run_dir / "publish-result.json"
    pr_file.write_text('{"status":"soft_arch_hold"}')
    mtime = pr_file.stat().st_mtime
    seen = {
        "publish_status": "soft_arch_hold",
        "head_sha": HEAD_SHA,
        "run_dir": str(run_dir),
    }
    print(
        due_word(m._pr_due_for_review(REPO, PR, seen, mtime + 10)),
        due_word(m._pr_due_for_review(REPO, PR, seen, mtime + WINDOW + 10)),
    )

elif mode in ("auto_merge_not_failed", "fix_merge_not_failed"):
    category = "auto-merge" if mode == "auto_merge_not_failed" else "fix-merge"
    run_dir = tempfile.mkdtemp()
    (pathlib.Path(run_dir) / "review-decision.json").write_text(
        json.dumps({"category": category, "escalation_topic_flag": True})
    )
    (pathlib.Path(run_dir) / "publish-result.json").write_text(json.dumps({
        "status": "soft_arch_hold",
        "merged": False,
        "mergeable": "",
        "reason": "ensemble escalation topic (soft, timed hold — up to 45m)",
        "run_dir": run_dir,
    }))

    def _run(*a, **k):
        return types.SimpleNamespace(returncode=0, stdout=run_dir + "\n", stderr="")

    m.subprocess = types.SimpleNamespace(run=_run)
    m.save_state = lambda *a, **k: None
    state: dict = {}
    with contextlib.redirect_stdout(io.StringIO()):
        m.process_one(REPO, PR, state)
    entry = state.get("prs", {}).get(PR_KEY, {})
    print(
        f"last_status={entry.get('last_status', '<none>')} "
        f"publish_status={entry.get('publish_status', '<none>')}"
    )

else:
    print(f"unknown mode: {mode}", file=sys.stderr)
    sys.exit(2)
