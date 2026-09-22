"""Probe for test-queue-stale-backlog-gate.sh (gm-fkovj part 2)."""
import contextlib
import importlib.util
import os

# Pin the maintainer login INSIDE the probe. Relying on the caller's env made
# this test pass interactively and fail inside run-all.sh — the exact
# environment-dependence that makes a suite untrustworthy.
os.environ["MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN"] = "quad341"
import io
import json
import pathlib
import sys

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
mode = sys.argv[2]

FRESH = "2026-07-27T00:00:00Z"
OLD = "2026-05-27T00:00:00Z"
NOW = 1785283200.0  # 2026-07-28T00:00:00Z, fixed so the test cannot drift


def pr(n, created, rr=None, comments=None, updated="2026-07-28T00:00:00Z"):
    # updatedAt is deliberately ALWAYS fresh here: our own labelling bumps it,
    # so a correct gate must ignore it entirely (gm-fkovj).
    return {
        "number": n, "isDraft": False, "createdAt": created, "updatedAt": updated,
        "author": {"login": "alice", "is_bot": False},
        "headRefOid": f"h{n}", "baseRefName": "main", "headRefName": f"f{n}",
        "reviewRequests": rr or [], "comments": comments or [],
    }


def run(prs):
    m.fetch_open_prs = lambda repo: prs
    m.repos_from_env = lambda: ["o/r"]
    m.run = lambda cmd: (_ for _ in ()).throw(FileNotFoundError("gh blocked"))
    m._reset_maintainer_login_cache()
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        got = m.queued_prs(now=NOW)
    return [p["number"] for _, p in got], err.getvalue()


if mode == "fresh":
    nums, _ = run([pr(4700, FRESH)]);            print("true" if 4700 in nums else "false")
elif mode == "stale":
    nums, _ = run([pr(1310, OLD)]);              print("true" if 1310 in nums else "false")
elif mode == "stale_rr":
    nums, _ = run([pr(1310, OLD, rr=[{"login": "quad341"}])])
    print("true" if 1310 in nums else "false")
elif mode == "stale_disc":
    nums, _ = run([pr(1310, OLD, comments=[{"author": {"login": "bob", "is_bot": False}}])])
    print("true" if 1310 in nums else "false")
elif mode == "logs_count":
    _, err = run([pr(1310, OLD), pr(1311, OLD), pr(4700, FRESH)])
    print("true" if ("2" in err and "stale" in err.lower()) else "false")
elif mode == "order":
    nums, _ = run([pr(1310, OLD), pr(4700, FRESH)])
    print("true" if nums and nums[0] == 4700 else "false")
