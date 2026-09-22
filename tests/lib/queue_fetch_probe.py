"""Probe for test-queue-fetch-completeness.sh (gm-fkovj).

argv: <order-review-queue.py> <mode>
modes: limit | at_cap_warns | under_cap_quiet | passthrough
"""
import importlib.util
import io
import contextlib
import json
import pathlib
import sys

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
mode = sys.argv[2]

captured = {}


def fake_run(cmd):
    captured["cmd"] = cmd
    n = captured.get("rows", 3)

    class R:
        stdout = json.dumps([{"number": 1000 + i} for i in range(n)])
    return R()


m.run = fake_run

if mode == "limit":
    m.fetch_open_prs("o/r")
    cmd = captured["cmd"]
    print(cmd[cmd.index("--limit") + 1] if "--limit" in cmd else "")
    raise SystemExit(0)

# Resolve the configured limit so the cap cases can hit it exactly.
m.fetch_open_prs("o/r")
cmd = captured["cmd"]
limit = int(cmd[cmd.index("--limit") + 1])

if mode == "at_cap_warns":
    captured["rows"] = limit
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        m.fetch_open_prs("o/r")
    print("true" if err.getvalue().strip() else "false")
elif mode == "under_cap_quiet":
    captured["rows"] = 3
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        m.fetch_open_prs("o/r")
    print("true" if not err.getvalue().strip() else "false")
elif mode == "passthrough":
    captured["rows"] = 250
    with contextlib.redirect_stderr(io.StringIO()):
        got = m.fetch_open_prs("o/r")
    print("true" if len(got) == 250 else "false")
