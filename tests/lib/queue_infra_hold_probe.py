"""Probe for test-queue-infra-hold-retry.sh (gm-8zz8qa).

Drives order-review-queue.py::process_one with a stubbed subprocess to observe
how the queue records a human-hold whose reason is stamped by run-pr.sh's
mpr_fx_infra_hold_reason() (an "infra-failure: ..." prefix) versus a genuine,
non-infra human-hold such as a CodeQL veto.

argv: <order-review-queue.py> <mode>

modes:
  infra-hold        - a human_hold with an "infra-failure: " reason must be
                       recorded as a FAILED attempt (cause fx_infra_failure),
                       not "processed" — so backoff retries it instead of
                       stranding it until a human runs clear-hold.
  genuine-hold       - a human_hold WITHOUT the infra-failure prefix (e.g. a
                       CodeQL veto) is a real, completed verdict and must stay
                       "processed", unaffected by this block.
  push-guard-hold    - gm-9hkg42: a human_hold whose "infra-failure: " reason
                       is specifically a push-blocked (LOCAL GUARD) hold (fix
                       applied + verified, only the local push-ownership-guard
                       couldn't reach bd/Dolt) must be recorded with cause
                       push_guard_infra_failure, not the generic
                       fx_infra_failure — so it is retried like any other infra
                       hold AND distinguishable from an executor-death infra
                       hold in the dead-letter listing (scope #4).
  dead-letter-climb  - repeated infra-failure holds on the SAME head accumulate
                       through the ordinary attempt counter and cross
                       MAX_FAIL_ATTEMPTS like any other failure (CAUSE_FX_INFRA
                       gets no §7-style exemption, unlike CAUSE_CAPACITY).

prints: for infra-hold/genuine-hold, one "last_status=... fail_cause=..." line;
        for dead-letter-climb, one "attempt_count dead_lettered notify_calls"
        line per tick.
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

INFRA_REASON = "infra-failure: model call returned empty output (clone_failed)"
GENUINE_REASON = (
    "CodeQL veto: new high-severity finding introduced. Synthesis category "
    "preserved; held for human review rather than auto-merging past open "
    "code-scanning alerts (see codeql-alerts.json in the run dir)."
)
PUSH_GUARD_REASON = (
    "infra-failure: push-blocked (LOCAL GUARD): fix-merge applied + verified "
    "(commit abcdef123456), but a local pre-push guard blocked the push "
    "before it left the machine — typically the push-ownership-guard unable "
    "to reach bd/Dolt. This is infrastructure, NOT the fix and NOT the "
    "contributor. A retry CAN succeed once the dependency is reachable "
    "again, so the action is to restore bd/Dolt and re-run — not to push "
    "harder. See fix-executor.stderr.txt for the guard's own message."
)


def _make_run_dir(publish_reason: str) -> str:
    d = tempfile.mkdtemp()
    (pathlib.Path(d) / "review-decision.json").write_text('{"category":"fix-merge"}')
    (pathlib.Path(d) / "publish-result.json").write_text(
        json.dumps({"status": "human_hold", "reason": publish_reason})
    )
    return d


if mode in ("infra-hold", "genuine-hold", "push-guard-hold"):
    m.save_state = lambda *a, **k: None
    reason = {
        "infra-hold": INFRA_REASON,
        "genuine-hold": GENUINE_REASON,
        "push-guard-hold": PUSH_GUARD_REASON,
    }[mode]

    def _run(*a, **k):
        d = _make_run_dir(reason)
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
        d = _make_run_dir(INFRA_REASON)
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
