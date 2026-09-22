"""Probe for test-queue-interrupted-attempt.sh (gm-wim28o).

order-review-queue.py runs each PR's run-pr under an order-level timeout. When
a run is still going at the deadline, the supervisor kills the WHOLE process
tree at once -- this script's own process included -- before process_one can
reach any of its return paths and record an outcome. With no record written,
first_due_pr sees the PR as never-attempted and re-picks it next tick, which
gets killed the same way: 16 kills in 7 days on gastownhall/gascity#6100
before this fix, and city-wide.

THE FIX: stamp an in_flight_since/in_flight_head_sha marker on the entry and
save it BEFORE invoking run-pr (the only write that can survive the kill),
then on the next entry into process_one for that pr_key, treat a marker still
sitting there for the SAME head as proof the previous attempt was killed
mid-run, and book it retroactively as an ordinary failed attempt (cause
"interrupted") before starting the new one -- so it counts toward the same
backoff/dead-letter machinery as any other failure instead of spinning
forever. A marker for a DIFFERENT head (a push landed between the kill and
this tick) is stale and must not be booked -- that head was never attempted.

argv: <order-review-queue.py> <mode>

modes:
  retroactive-booking - a marker left by a killed attempt on the SAME head
                        the PR is still at is booked as an ordinary failed
                        attempt before the new one starts, then cleared by
                        the new attempt's own (successful) outcome. Also
                        guards that the eager stamp lands before run-pr is
                        invoked -- that ordering is what makes the marker
                        durable across the kill in the first place.
  stale-head          - a marker recorded against a DIFFERENT head must NOT
                        be booked -- that head was never attempted.
  dead-letter-climb   - repeated interruptions accumulate through the SAME
                        attempt counter as ordinary failures and cross
                        MAX_FAIL_ATTEMPTS via the existing dead-letter path,
                        with no re-notification once already dead-lettered.

prints: one line per relevant state snapshot; see each mode below for fields.
"""
import contextlib
import copy
import importlib.util
import io
import os
import pathlib
import sys
import tempfile
import types

mode = sys.argv[2]

if mode == "dead-letter-climb":
    # Small and deterministic rather than run-pr's real default of 5 -- must
    # be set before exec_module, since MAX_FAIL_ATTEMPTS is read from the
    # environment once, at module load.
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


def _fmt(entry: dict) -> str:
    in_flight = "yes" if entry.get("in_flight_since") else "no"
    return (
        f"last_status={entry.get('last_status', '<none>')} "
        f"fail_cause={entry.get('fail_cause', '<none>')} "
        f"attempt_count={entry.get('attempt_count', '<none>')} "
        f"in_flight={in_flight}"
    )


if mode in ("retroactive-booking", "stale-head"):
    snapshots = []

    def _save(s):
        snapshots.append(copy.deepcopy(s.get("prs", {}).get(PR_KEY, {})))

    m.save_state = _save

    def _run(*a, **k):
        # The eager stamp must already be visible in `state` by the time
        # run-pr is invoked -- that ordering is the entire fix (gm-wim28o):
        # it is the only write that can land before an order-level kill of
        # this whole tree, run-pr included.
        entry = state.get("prs", {}).get(PR_KEY, {})
        assert entry.get("in_flight_since") is not None, "eager stamp missing before subprocess.run"
        assert entry.get("in_flight_head_sha") == HEAD, "eager stamp recorded the wrong head"
        d = tempfile.mkdtemp()
        (pathlib.Path(d) / "review-decision.json").write_text('{"category":"request-changes"}')
        return types.SimpleNamespace(returncode=0, stdout=d + "\n", stderr="")

    m.subprocess = types.SimpleNamespace(run=_run)

    seed_head = HEAD if mode == "retroactive-booking" else "old999"
    # A marker left by an attempt that was killed long ago -- exactly what an
    # order-level kill of a previous tick leaves behind, since nothing ever
    # ran the cleanup that would otherwise clear it on a normal return path.
    state = {"prs": {PR_KEY: {"in_flight_since": 1e9, "in_flight_head_sha": seed_head}}}
    # process_one echoes the stubbed run's stdout/stderr verbatim (it mirrors a
    # real run-pr's output for a human tailing the order log) — swallow that
    # here so the run_dir path it contains doesn't land as a spurious line
    # ahead of our own snapshot prints below.
    with contextlib.redirect_stdout(io.StringIO()):
        m.process_one(REPO, PR, state)
    for snap in snapshots:
        print(_fmt(snap))

elif mode == "dead-letter-climb":
    m.save_state = lambda *a, **k: None
    notify_calls = []
    m.notify_dead_letter = lambda *a, **k: notify_calls.append(1)

    def _run(*a, **k):
        raise RuntimeError("simulated order-level kill mid-run")

    m.subprocess = types.SimpleNamespace(run=_run)

    state: dict = {}
    for _tick in range(5):
        try:
            m.process_one(REPO, PR, state)
        except RuntimeError:
            pass
        entry = state.get("prs", {}).get(PR_KEY, {})
        print(f"{entry.get('attempt_count', 0)} {entry.get('dead_lettered', False)} {len(notify_calls)}")

else:
    print(f"unknown mode: {mode}", file=sys.stderr)
    sys.exit(2)
