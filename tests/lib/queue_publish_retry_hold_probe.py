"""Probe for test-queue-publish-retry-hold.sh (gm-8a6h0t).

Drives order-review-queue.py::process_one with a stubbed subprocess to observe
how the queue records a human-hold whose reason is stamped by
push-denial-lib.sh's mpr_push_denial_hold_reason() with a "publish-retry: ..."
prefix (its stale_lease and default/transient cases) versus a genuine,
non-retry-promising human-hold such as a CodeQL veto.

Deliberately a SEPARATE harness from queue_infra_hold_probe.py rather than an
extra mode on it: "publish-retry: " is not "infra-failure: " and must not be
filed under CAUSE_FX_INFRA / read as an infra-shaped hold by a future
reader — see order-review-queue.py's CAUSE_PUBLISH_RETRY comment.

argv: <order-review-queue.py> <mode>

modes:
  stale-lease-hold    - a human_hold whose reason is stale_lease's
                         "publish-retry: ... the push was refused because the
                         contributor pushed since our checkout" text must be
                         recorded as a FAILED attempt (cause publish_retry),
                         not "processed" — so backoff retries it instead of
                         stranding it until a human runs clear-hold.
  transient-hold      - same, for the default/transient catch-all's
                         "publish-retry: ... failed (transient
                         network/publish)" text.
  genuine-hold        - a human_hold WITHOUT the publish-retry prefix (e.g. a
                         CodeQL veto) is a real, completed verdict and must
                         stay "processed", unaffected by this block.
  dead-letter-climb   - repeated publish-retry holds on the SAME head
                         accumulate through the ordinary attempt counter and
                         cross MAX_FAIL_ATTEMPTS like any other failure
                         (CAUSE_PUBLISH_RETRY gets no §7-style exemption,
                         unlike CAUSE_CAPACITY).

prints: for stale-lease-hold/transient-hold/genuine-hold, one
        "last_status=... fail_cause=..." line; for dead-letter-climb, one
        "attempt_count dead_lettered notify_calls" line per tick.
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

# Real text from push-denial-lib.sh's mpr_push_denial_hold_reason(), not a
# paraphrase — a probe that invents its own prefix proves nothing about
# whether the queue actually recognizes what that function emits.
STALE_LEASE_REASON = (
    "publish-retry: fix-merge applied + verified (commit abc123def456); the "
    "push was refused because the contributor pushed since our checkout. A "
    "fresh run re-checks out and can succeed — NOT a contributor change "
    "request."
)
TRANSIENT_REASON = (
    "publish-retry: fix-merge applied + verified (commit abc123def456); the "
    "push of the maintainer commit to the contributor branch failed "
    "(transient network/publish). Held for a maintainer-side merge retry — "
    "NOT a contributor change request."
)
GENUINE_REASON = (
    "CodeQL veto: new high-severity finding introduced. Synthesis category "
    "preserved; held for human review rather than auto-merging past open "
    "code-scanning alerts (see codeql-alerts.json in the run dir)."
)


def _make_run_dir(publish_reason: str) -> str:
    d = tempfile.mkdtemp()
    (pathlib.Path(d) / "review-decision.json").write_text('{"category":"fix-merge"}')
    (pathlib.Path(d) / "publish-result.json").write_text(
        json.dumps({"status": "human_hold", "reason": publish_reason})
    )
    return d


if mode in ("stale-lease-hold", "transient-hold", "genuine-hold"):
    m.save_state = lambda *a, **k: None
    reason = {
        "stale-lease-hold": STALE_LEASE_REASON,
        "transient-hold": TRANSIENT_REASON,
        "genuine-hold": GENUINE_REASON,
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
        d = _make_run_dir(STALE_LEASE_REASON)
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
