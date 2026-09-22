"""Probe for test-denied-prs.sh (ga-nosd7s): the queued_prs() denial trace.

Mirrors queue_stale_probe.py's shape (same module-load + monkeypatch
approach) -- fetch_open_prs/repos_from_env/run are stubbed so the probe never
touches GitHub, and denied_prs() is stubbed directly so a case can name which
PRs are denied without needing a real denied-prs.txt on disk. denylist_report()
/format_denylist_table() (the file-parsing half of ga-nosd7s) are covered
separately in test-denied-prs.sh via the CLI against a real fixture file --
this probe is only for queued_prs()'s stderr trace and its filtering.
"""
import contextlib
import importlib.util
import os

# Pin the maintainer login INSIDE the probe -- see queue_stale_probe.py for
# why this must not come from the caller's environment.
os.environ["MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN"] = "quad341"
import io
import pathlib
import sys

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
mode = sys.argv[2]

NOW = 1785283200.0  # 2026-07-28T00:00:00Z, fixed so the test cannot drift


def pr(n, created="2026-07-27T00:00:00Z"):
    return {
        "number": n, "isDraft": False, "createdAt": created,
        "updatedAt": "2026-07-28T00:00:00Z",
        "author": {"login": "alice", "is_bot": False},
        "headRefOid": f"h{n}", "baseRefName": "main", "headRefName": f"f{n}",
        "reviewRequests": [], "comments": [],
    }


def run(prs, denied):
    m.fetch_open_prs = lambda repo: prs
    m.repos_from_env = lambda: ["o/r"]
    m.run = lambda cmd: (_ for _ in ()).throw(FileNotFoundError("gh blocked"))
    m.denied_prs = lambda: denied
    m._reset_maintainer_login_cache()
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        got = m.queued_prs(now=NOW)
    return [p["number"] for _, p in got], err.getvalue()


if mode == "denied_excluded":
    nums, _ = run([pr(10), pr(11)], {"o/r#10"})
    print("true" if (11 in nums and 10 not in nums) else "false")
elif mode == "logs_count":
    _, err = run([pr(10), pr(11), pr(12)], {"o/r#10", "o/r#11"})
    print("true" if ("2" in err and "denied" in err.lower()) else "false")
elif mode == "logs_names_command":
    _, err = run([pr(10)], {"o/r#10"})
    print("true" if "denied-prs" in err else "false")
elif mode == "silent_when_none_denied":
    _, err = run([pr(10)], set())
    print("true" if "denied" not in err.lower() else "false")
elif mode == "denial_precedes_stale_check":
    # A denied PR must not ALSO be evaluated for staleness -- the denial
    # `continue` fires before the PR is ever annotated or stale-checked, so an
    # old denied PR must be counted under "denied", never under "stale".
    _, err = run([pr(10, created="2026-01-01T00:00:00Z")], {"o/r#10"})
    print("true" if ("denied" in err.lower() and "stale" not in err.lower()) else "false")
