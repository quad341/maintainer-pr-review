"""Probe for test-stale-pr-triage.sh (gm-fkovj, gm-ouzmyt)."""
import importlib.util
import json
import os
import pathlib
import sys
import tempfile

spec = importlib.util.spec_from_file_location("triage", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
mode = sys.argv[2]

NOW = 1785283200.0  # 2026-07-28T00:00:00Z, fixed
OLD = "2026-03-01T00:00:00Z"
RECENT = "2026-07-20T00:00:00Z"
ANCIENT = "2026-03-05T00:00:00Z"
ME = "quad341"


def pr(mergeable="MERGEABLE", created=OLD, comments=None, rr=None):
    return {"number": 1, "mergeable": mergeable, "createdAt": created,
            "comments": comments or [], "reviewRequests": rr or [],
            "author": {"login": "alice", "is_bot": False},
            "title": "t", "url": "u"}


def c(at, login="alice"):
    return {"author": {"login": login, "is_bot": False}, "createdAt": at}


CASES = {
    "conflicting": pr(mergeable="CONFLICTING"),
    "conflicting_active": pr(mergeable="CONFLICTING", comments=[c(RECENT)]),
    "abandoned": pr(comments=[c(ANCIENT)]),
    "never_engaged": pr(comments=[]),
    "viable": pr(comments=[c(RECENT)]),
    "requested": pr(rr=[{"login": ME}]),
    "unknown": pr(mergeable="UNKNOWN"),
}

# gm-ouzmyt: a live hold is a completed verdict, checked before everything
# else in classify() — these cases pass a hold doc directly (the same shape
# escalate_to_human_hold() writes to human-hold.json) to prove HOLD wins over
# every other signal, including ones that would otherwise dominate.
HOLD_DOC = {
    "status": "human_hold",
    "reason": "ambiguous-needs-discussion",
    "synthesis_category": "fix-merge",
    "pr_url": "https://github.com/o/r/pull/1",
    "run_dir": "/unused",
    "timestamp": "2026-07-20T00:00:00Z",  # 9d before NOW (NOW is 2026-07-29T00:00:00Z)
}
HELD_CASES = {
    "held": pr(),
    "held_conflicting": pr(mergeable="CONFLICTING"),
    "held_requested": pr(rr=[{"login": ME}]),
    "held_active_discussion": pr(comments=[c(RECENT)]),
}

if mode in CASES:
    print(m.classify(CASES[mode], NOW, ME))
elif mode in HELD_CASES:
    print(m.classify(HELD_CASES[mode], NOW, ME, hold=HOLD_DOC))
elif mode == "held_row_fields":
    row = m.triage_one(pr(mergeable="CONFLICTING"), NOW, ME, hold=HOLD_DOC)
    ok = (row["class"] == "hold" and row["hold_verdict"] == "fix-merge"
          and row["hold_days"] == 9)
    print("true" if ok else f"false:{row}")
elif mode == "live_hold_symlink":
    # The common case: runs/latest is a real symlink to the run that wrote
    # human-hold.json — mirrors latest_run_dir_for()'s preferred path.
    with tempfile.TemporaryDirectory() as root:
        runs = pathlib.Path(root) / "o-r" / "pr-9" / "runs"
        (runs / "r1").mkdir(parents=True)
        (runs / "r1" / "human-hold.json").write_text(json.dumps(HOLD_DOC))
        os.symlink("r1", runs / "latest")
        m.ARTIFACT_ROOT = pathlib.Path(root)
        doc = m.live_hold("o/r", 9)
        ok = bool(doc) and doc.get("synthesis_category") == "fix-merge"
        print("true" if ok else f"false:{doc}")
elif mode == "live_hold_lexical_fallback":
    # No runs/latest symlink (the gm-2x4t4n tree shape) — falls back to the
    # lexically-newest run dir, exactly like latest_run_dir_for().
    with tempfile.TemporaryDirectory() as root:
        runs = pathlib.Path(root) / "o-r" / "pr-9" / "runs"
        (runs / "2026-01-01T00-00-00Z").mkdir(parents=True)
        (runs / "2026-02-01T00-00-00Z").mkdir(parents=True)
        (runs / "2026-02-01T00-00-00Z" / "human-hold.json").write_text(
            json.dumps(HOLD_DOC))
        m.ARTIFACT_ROOT = pathlib.Path(root)
        doc = m.live_hold("o/r", 9)
        ok = bool(doc) and doc.get("synthesis_category") == "fix-merge"
        print("true" if ok else f"false:{doc}")
elif mode == "live_hold_none":
    # A run dir exists but was never held (no human-hold.json at all).
    with tempfile.TemporaryDirectory() as root:
        runs = pathlib.Path(root) / "o-r" / "pr-9" / "runs"
        (runs / "r1").mkdir(parents=True)
        os.symlink("r1", runs / "latest")
        m.ARTIFACT_ROOT = pathlib.Path(root)
        doc = m.live_hold("o/r", 9)
        print("true" if doc is None else f"false:{doc}")
elif mode == "live_hold_no_pr_dir":
    # The PR has never had a single run at all -> not held, no crash.
    with tempfile.TemporaryDirectory() as root:
        m.ARTIFACT_ROOT = pathlib.Path(root)
        doc = m.live_hold("o/r", 9)
        print("true" if doc is None else f"false:{doc}")
elif mode == "live_hold_corrupt":
    # A torn/partial write must not raise — treated as not held.
    with tempfile.TemporaryDirectory() as root:
        runs = pathlib.Path(root) / "o-r" / "pr-9" / "runs"
        (runs / "r1").mkdir(parents=True)
        (runs / "r1" / "human-hold.json").write_text("{not valid json")
        os.symlink("r1", runs / "latest")
        m.ARTIFACT_ROOT = pathlib.Path(root)
        doc = m.live_hold("o/r", 9)
        print("true" if doc is None else f"false:{doc}")
elif mode == "no_model":
    # Assert what it CALLS, not what it mentions. An earlier version of this
    # grepped for the words "ensemble"/"review-pr" and failed on the docstring
    # that explains why they are avoided — the same substring-vs-claim mistake
    # as asserting on the word "verified" in a message that says NOT verified.
    # gm-ouzmyt: ARTIFACT_ROOT's own directory segment is literally named
    # "maintainer-pr-review" (Path(...) / "maintainer-pr-review"), so a bare
    # substring match now also has to tell a Path-join segment apart from a
    # subprocess argv — skip a match immediately preceded by "/", which is
    # the join operator, never how this file (or fetch()'s own subprocess.run
    # argv) spells a command-line argument.
    src = pathlib.Path(sys.argv[1]).read_text()
    calls = []
    for line in src.splitlines():
        code = line.split("#", 1)[0]
        if '"""' in code or code.strip().startswith(("'", '"')):
            continue
        for probe in ("run-pr", "review-pr", "maintainer-pr-review", "synthesis"):
            for q in ('"', "'"):
                idx = code.find(f"{q}{probe}{q}")
                if idx == -1:
                    continue
                if code[:idx].rstrip().endswith("/"):
                    continue
                calls.append(line.strip())
    print("true" if not calls else "false:" + calls[0][:60])
elif mode == "report_shape":
    rows = [m.triage_one(p, NOW, ME) for p in CASES.values()]
    rows.append(m.triage_one(pr(), NOW, ME, hold=HOLD_DOC))
    rep = m.render_report(rows)
    ok = all(k in rep for k in
             ("hold", "needs-rebase", "went-quiet", "never-engaged", "still-viable", "unknown"))
    print("true" if ok else "false")
elif mode == "json_requery":
    # gm-65vnsn: the re-query guard was gated `and not args.json`, but the only
    # production caller (stale-triage-report.py) always passes --json, so the
    # guard never ran for real. Drive main() itself (not classify()) with
    # --json and a fake fetch() that returns UNKNOWN on pass 1, MERGEABLE on
    # pass 2 — the fix must re-query and the final --json output must reflect
    # the settled second pass, not the stale first one.
    import contextlib
    import io
    from datetime import datetime, timedelta, timezone

    real_now = datetime.now(timezone.utc)
    old_created = (real_now - timedelta(days=100)).strftime("%Y-%m-%dT%H:%M:%SZ")
    recent_comment = (real_now - timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%SZ")

    first_pass_pr = {
        "number": 1, "mergeable": "UNKNOWN", "createdAt": old_created,
        "comments": [], "reviewRequests": [],
        "author": {"login": "alice", "is_bot": False}, "title": "t", "url": "u",
    }
    second_pass_pr = dict(first_pass_pr, mergeable="MERGEABLE", comments=[
        {"author": {"login": "alice", "is_bot": False}, "createdAt": recent_comment}
    ])

    calls = {"n": 0}

    def fake_fetch(repo, limit):
        calls["n"] += 1
        return [first_pass_pr] if calls["n"] == 1 else [second_pass_pr]

    m.fetch = fake_fetch
    m.time.sleep = lambda _seconds: None
    sys.argv = ["stale-pr-triage.py", "--repo", "o/r", "--json", "--maintainer", ME]

    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rc = m.main()
    try:
        out = json.loads(buf.getvalue())
    except json.JSONDecodeError:
        out = None

    ok = (rc == 0 and calls["n"] == 2 and isinstance(out, list)
          and len(out) == 1 and out[0]["class"] == "still-viable")
    print("true" if ok else f"false:calls={calls['n']} out={out}")
