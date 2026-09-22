"""Probe for test-queue-interrupted-fix-retry.sh (gm-1mzotl).

Drives order-review-queue.py::process_one with a stubbed subprocess to observe
how the queue records a fix-merge/cherry-pick verdict whose fix-executor died
before writing EITHER fix-executor.json (a fix_commit) OR publish-result.json
(a publish disposition) — the shape live on #5413 and #5586. This is the
QUEUE'S OWN processing path, distinct from queue_out_of_band_probe's coverage
of adopt_completed_run (gm-o3yvhx) — see order-review-queue.py's gm-1mzotl
comment for why the two paths needed separate checks.

Deliberately a SEPARATE harness from queue_publish_retry_hold_probe.py /
queue_infra_hold_probe.py rather than an extra mode on either: those two cover
a human_hold DECISION that already exists but is mis-shaped for retry; this
one covers NO decision having been reached on the publish side at all, keyed
off (fix_commit, publish_status) rather than a hold reason prefix.

argv: <order-review-queue.py> <mode>

modes:
  fix-merge-stranded    - category=fix-merge, no fix-executor.json, no
                           publish-result.json: must record as a FAILED
                           attempt (cause interrupted), not "processed" — so
                           backoff retries it instead of stranding it forever
                           (first_due_pr treats "processed" as
                           terminal-on-this-head).
  cherry-pick-stranded  - same shape, the other _SHIP_WITH_FIX_CATEGORIES
                           member.
  fix-commit-present    - category=fix-merge WITH a fix-executor.json
                           (status=applied, a real commit) but still no
                           publish-result.json. NOT this block's case — a
                           pushed commit is a real, banked outcome — must stay
                           "processed", unaffected.
  auto-merge-no-disposition - category=auto-merge, no fix-executor.json, no
                           publish-result.json. auto-merge legitimately never
                           has a fix commit (nothing to push), so this must
                           stay "processed", unaffected — proves the guard is
                           scoped to _SHIP_WITH_FIX_CATEGORIES and does not
                           over-fire on every missing-publish-result run.
  dead-letter-climb     - repeated stranded fix-merge runs on the SAME head
                           accumulate through the ordinary attempt counter and
                           cross MAX_FAIL_ATTEMPTS like any other failure.

prints: for the four single-shot modes, one "last_status=... fail_cause=..."
        line; for dead-letter-climb, one "attempt_count dead_lettered
        notify_calls" line per tick.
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

mode = sys.argv[2]

if mode == "dead-letter-climb":
    # Small and deterministic rather than the real default of 5 — must be set
    # before exec_module, since MAX_FAIL_ATTEMPTS is read from the environment
    # once, at module load.
    os.environ["MPR_QUEUE_MAX_FAIL_ATTEMPTS"] = "3"

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

REPO = "o/r"
HEAD = "abc123"
PR = {
    "number": 42,
    "headRefOid": HEAD,
    "mergeable": "MERGEABLE",
    "url": "https://github.com/o/r/pull/42",
}
PR_KEY = f"{REPO}#{PR['number']}"


def _make_run_dir(category: str, *, fix_applied: bool, publish_written: bool) -> str:
    d = tempfile.mkdtemp()
    (pathlib.Path(d) / "review-decision.json").write_text(
        json.dumps({"category": category})
    )
    if fix_applied:
        (pathlib.Path(d) / "fix-executor.json").write_text(
            json.dumps({"status": "applied", "commit": "deadbeef1234"})
        )
    if publish_written:
        (pathlib.Path(d) / "publish-result.json").write_text(
            json.dumps({"status": "merged", "merged": True})
        )
    return d


if mode in (
    "fix-merge-stranded",
    "cherry-pick-stranded",
    "fix-commit-present",
    "auto-merge-no-disposition",
):
    m.save_state = lambda *a, **k: None
    category, fix_applied = {
        "fix-merge-stranded": ("fix-merge", False),
        "cherry-pick-stranded": ("cherry-pick", False),
        "fix-commit-present": ("fix-merge", True),
        "auto-merge-no-disposition": ("auto-merge", False),
    }[mode]

    def _run(*a, **k):
        d = _make_run_dir(category, fix_applied=fix_applied, publish_written=False)
        return types.SimpleNamespace(returncode=0, stdout=d + "\n", stderr="")

    m.subprocess = types.SimpleNamespace(run=_run)
    state: dict = {}
    # process_one echoes the stubbed run's stdout/stderr verbatim (it mirrors a
    # real run-pr's output for a human tailing the order log) — swallow that
    # here so the run_dir path it contains doesn't land as a spurious line
    # ahead of our own snapshot print below.
    with contextlib.redirect_stdout(io.StringIO()):
        m.process_one(REPO, PR, state)
    entry = state.get("prs", {}).get(PR_KEY, {})
    print(f"last_status={entry.get('last_status', '<none>')} fail_cause={entry.get('fail_cause', '<none>')}")

elif mode == "dead-letter-climb":
    m.save_state = lambda *a, **k: None
    notify_calls = []
    m.notify_dead_letter = lambda *a, **k: notify_calls.append(1)

    def _run(*a, **k):
        d = _make_run_dir("fix-merge", fix_applied=False, publish_written=False)
        return types.SimpleNamespace(returncode=0, stdout=d + "\n", stderr="")

    m.subprocess = types.SimpleNamespace(run=_run)
    state: dict = {}
    for _tick in range(5):
        with contextlib.redirect_stdout(io.StringIO()):
            m.process_one(REPO, PR, state)
        entry = state.get("prs", {}).get(PR_KEY, {})
        print(f"{entry.get('attempt_count', 0)} {entry.get('dead_lettered', False)} {len(notify_calls)}")

else:
    print(f"unknown mode: {mode}", file=sys.stderr)
    sys.exit(2)
