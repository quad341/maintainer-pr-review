"""Probe for test-queue-incomplete-run.sh (gm-26ajk).

Drives order-review-queue.py::process_one with a stubbed subprocess so we can
observe what last_status the queue records for a run that exited 0 but produced
no review-decision.json — the shape a synthesis death leaves behind.

argv: <order-review-queue.py> <decision-json-or-"EMPTY">
prints: the recorded last_status
"""
import atexit
import importlib.util
import pathlib
import shutil
import sys
import tempfile
import types

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

run_dir = tempfile.mkdtemp()
# atexit, not a bare rmtree at the end: process_one below can raise, and this
# probe is invoked once per case, so an escaping exception would leak a dir per
# failing case exactly when someone is debugging. Python's mkdtemp names are
# tmpXXXXXXXX (no dot), so these do NOT match the /tmp/tmp.* sweep the shell
# side uses and would accumulate unnoticed.
atexit.register(shutil.rmtree, run_dir, True)
if sys.argv[2] != "EMPTY":
    (pathlib.Path(run_dir) / "review-decision.json").write_text(sys.argv[2])


class _Result:
    returncode = 0
    stdout = run_dir + "\n"
    stderr = ""


# process_one takes the last non-empty stdout line as the run dir.
m.subprocess = types.SimpleNamespace(run=lambda *a, **k: _Result())
m.save_state = lambda *a, **k: None

state: dict = {}
pr = {
    "number": 42,
    "headRefOid": "abc123",
    "mergeable": "MERGEABLE",
    "url": "https://github.com/o/r/pull/42",
}
m.process_one("o/r", pr, state)
entry = (state.get("prs") or {}).get("o/r#42") or {}
print(entry.get("last_status", "<none>"))
