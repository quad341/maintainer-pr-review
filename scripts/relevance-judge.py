#!/usr/bin/env python3
"""Stage 2 of relevance triage — one cheap model call per PR the cheap pass missed.

WHY THIS EXISTS

relevance-triage.py reaches a verdict on roughly one stale PR in seven. The rest
land in `needs-judgment` precisely because no mechanical signal reaches them:
deciding whether they are still a good idea means reading the change against
where the codebase actually went. That is judgment, and judgment costs a model
call — but it does NOT cost a review ensemble.

This is the middle rung the pack was missing:

    stale-pr-triage   ->  can it land?            metadata,  zero model calls
    relevance-triage  ->  is it provably moot?    git,       zero model calls
    relevance-judge   ->  is it still a good idea? ONE cheap call per PR   <- here
    review / ensemble ->  is it good work?        expensive, only on survivors

WHAT IT DELIBERATELY DOES NOT DO

- No mutation. It prints and writes JSON. Nothing is labelled, commented, closed.
- No merge verdict. "Still relevant" is not "correct" or "well written"; that is
  review's job, and this deliberately refuses to pre-empt it.
- No guessing. The model sees metadata, file paths and where main took those
  files — NOT the full diff. It is told to answer `unclear` when the evidence is
  thin, and the rubric is asymmetric on purpose: wrongly calling live work dead
  costs a contributor their evening, wrongly calling dead work live costs one
  more cheap call later.
"""

import argparse
import json
import os
import re
import subprocess
import sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

VERDICTS = ("still-relevant", "superseded", "obsolete", "unclear")

RUBRIC = """You are triaging one old pull request in the `gastownhall/gascity` repository \
to decide whether it is STILL A GOOD IDEA — not whether it is well written, and not \
whether it merges cleanly. Someone else judges those.

You are given the PR's metadata, the files it touches, and — critically — the commits \
that landed on main in those same files AFTER the PR was opened. That history is your \
main evidence for where the code actually went.

Answer with ONE json object and nothing else:

{"verdict": "<still-relevant|superseded|obsolete|unclear>",
 "confidence": "<high|medium|low>",
 "reason": "<one sentence, citing specific evidence such as a commit or a path>"}

Verdict meanings:
  still-relevant - the problem it solves still exists and main has not solved it
  superseded     - main already does this, by another route; cite what
  obsolete       - the thing it targets is gone or the design moved past it
  unclear        - the evidence shown is not enough to tell

RULES, in order of importance:

1. Default to "unclear". You are seeing metadata, not the diff. If you cannot point
   at concrete evidence in what you were given, the answer is "unclear" with low
   confidence. Do not reason from the title alone — titles drift from their diffs.
2. Asymmetry is deliberate. Wrongly marking live work dead wastes a real
   contributor's effort and is the expensive error. Wrongly marking dead work live
   costs one more cheap call. When torn between "still-relevant" and anything else,
   choose "still-relevant".
3. A similar commit is NOT automatically supersession. Contributors open series of
   near-identical PRs across different files. If the commits you were shown touch a
   DIFFERENT subject than this PR (a different agent, command, or subsystem), this
   PR is probably the unmerged remainder of accepted work — that is "still-relevant".
4. Heavy churn in a file does not mean the PR is stale. Popular files churn.
5. Say "obsolete" only when the target is provably gone, not merely refactored.
6. NEVER reason "the files this PR touches are not on main, so it is obsolete"
   about files the PR ADDS. Unmerged PRs always look like that. Only a file the
   PR EDITS — one that had to exist already — tells you anything by being gone,
   and the two lists are labelled separately below."""


def sh(args, cwd=None, timeout=120):
    try:
        return subprocess.run(args, capture_output=True, text=True,
                              cwd=cwd, timeout=timeout).stdout
    except subprocess.TimeoutExpired:
        return ""


def build_prompt(pr, clone, ref):
    """Assemble the evidence packet for one PR."""
    out = [RUBRIC, "", "=" * 70,
           f"PR #{pr['number']}: {pr['title']}",
           f"author: {pr['author']}   opened: {pr['age_days']} days ago   "
           f"mergeable: {pr.get('mergeable')}"]

    body = (pr.get("body") or "").strip()
    if body:
        out += ["", "--- PR description (truncated) ---", body[:900]]

    # A file this PR ADDS is absent from main because the PR never merged — that
    # is not evidence of anything. Only files it expects to already exist can be
    # "gone". Presenting both the same way invites exactly the wrong inference,
    # and did: a first run rated #3304 (mergeable, active last week) "obsolete —
    # all its core files no longer exist on main". They are new files.
    files = pr.get("all_files") or []
    adds = [f["path"] for f in files if f.get("changeType") == "ADDED"]
    edits = [f["path"] for f in files if f.get("changeType") != "ADDED"]
    tree_missing = []
    if edits:
        out += ["", f"--- pre-existing files it EDITS ({len(edits)}) ---"]
        for p in edits[:20]:
            rc = subprocess.run(["git", "cat-file", "-e", f"{ref}:{p}"],
                                cwd=clone, capture_output=True).returncode
            if rc != 0:
                tree_missing.append(p)
            out.append(f"  {p}{'   <-- GONE FROM MAIN' if rc else ''}")
        if len(edits) > 20:
            out.append(f"  ... and {len(edits)-20} more")
    if adds:
        out += ["", f"--- NEW files this PR would add ({len(adds)}) ---",
                "  (these are absent from main because the PR is unmerged."
                " That is expected and is NOT evidence of obsolescence.)"]
        out += [f"  {p}" for p in adds[:15]]
        if len(adds) > 15:
            out.append(f"  ... and {len(adds)-15} more")
    paths = edits + adds

    # The decisive evidence: where main took these files after the PR opened.
    out += ["", "--- commits that landed on main in those files AFTER this PR "
                "was opened ---"]
    seen, lines = set(), []
    for p in [x for x in paths if x not in tree_missing][:12]:
        log = sh(["git", "log", ref, "--format=%h %cs %s", "-n", "6",
                  f"--since={pr['created']}", "--", p], cwd=clone)
        for line in log.splitlines():
            if line and line not in seen:
                seen.add(line)
                lines.append(f"  {line[:120]}")
    out += lines[:28] or ["  (none — main has not touched these files since)"]

    if pr.get("supersede") or pr.get("cluster_supersede"):
        b = pr.get("supersede") or pr.get("cluster_supersede")
        out += ["", "--- a mechanically-similar commit (may or may not be related) ---",
                f"  {b['sha']} {b['date']} {b['subj'][:110]}"]

    if len(pr.get("cluster", [])) > 1:
        others = [m for m in pr["cluster"] if m != pr["number"]]
        out += ["", f"--- other open PRs on the same topic: "
                    f"{', '.join('#'+str(m) for m in others)} ---"]

    out += ["", "=" * 70, "Answer with the json object only."]
    return "\n".join(out)


def call_model(prompt, model, timeout_s):
    env = dict(os.environ, CLAUDE_FALLBACK_MODE=os.environ.get(
        "CLAUDE_FALLBACK_MODE", "local"))
    try:
        r = subprocess.run(
            ["claude-fallback", "--dangerously-skip-permissions", "-p",
             "--output-format", "text", "--model", model],
            input=prompt, capture_output=True, text=True,
            timeout=timeout_s, env=env)
        return r.stdout
    except subprocess.TimeoutExpired:
        return ""


def parse_verdict(text):
    if not text:
        return None
    m = re.search(r"\{.*?\}", text, re.S)
    if not m:
        return None
    try:
        d = json.loads(m.group(0))
    except Exception:
        return None
    v = str(d.get("verdict", "")).strip().lower()
    if v not in VERDICTS:
        return None
    return {"verdict": v,
            "confidence": str(d.get("confidence", "low")).strip().lower(),
            "reason": str(d.get("reason", ""))[:300]}


def judge(pr, args):
    prompt = build_prompt(pr, args.clone, args.ref)
    for attempt in (1, 2):
        got = parse_verdict(call_model(prompt, args.model, args.timeout))
        if got:
            return dict(pr, **{"judge": got})
        prompt += "\n\nYour previous reply was not parseable. Reply with the json object ONLY."
    # A model that will not answer is not evidence of anything.
    return dict(pr, judge={"verdict": "unclear", "confidence": "low",
                           "reason": "model gave no parseable verdict"})


def main():
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo", required=True)
    ap.add_argument("--clone", required=True)
    ap.add_argument("--triage-json", required=True,
                    help="output of relevance-triage.py --json")
    ap.add_argument("--ref", default="origin/main")
    ap.add_argument("--model", default="claude-haiku-4-5-20251001")
    ap.add_argument("--classes", default="needs-judgment,duplicate-cluster,"
                                         "target-mostly-gone",
                    help="which relevance-triage classes to judge")
    ap.add_argument("--jobs", type=int, default=6)
    ap.add_argument("--timeout", type=int, default=180)
    ap.add_argument("--limit", type=int)
    ap.add_argument("--out", help="write full JSON results here")
    args = ap.parse_args()

    rows = json.load(open(args.triage_json))
    want = {c.strip() for c in args.classes.split(",") if c.strip()}
    todo = [r for r in rows if r["class"] in want]
    if args.limit:
        todo = todo[: args.limit]

    # relevance-triage drops the raw path list; re-fetch it for the packet.
    raw = sh(["gh", "pr", "list", "--repo", args.repo, "--state", "open",
              "--limit", "400", "--json", "number,body,files"], timeout=180)
    extra = {p["number"]: p for p in json.loads(raw or "[]")}
    for r in todo:
        p = extra.get(r["number"], {})
        r["body"] = p.get("body", "")
        r["all_files"] = [f for f in (p.get("files") or [])
                          if not f["path"].startswith("worktrees/")]

    print(f"relevance-judge: {len(todo)} PR(s), model={args.model}, "
          f"jobs={args.jobs}", file=sys.stderr)

    done = []
    with ThreadPoolExecutor(max_workers=args.jobs) as ex:
        for i, res in enumerate(ex.map(lambda p: judge(p, args), todo), 1):
            done.append(res)
            if i % 10 == 0:
                print(f"  ... {i}/{len(todo)}", file=sys.stderr)

    for r in done:
        r.pop("body", None)
        r.pop("all_files", None)

    if args.out:
        json.dump(done, open(args.out, "w"), indent=2)

    order = ["superseded", "obsolete", "still-relevant", "unclear"]
    by = {v: [r for r in done if r["judge"]["verdict"] == v] for v in order}
    counts = Counter(r["judge"]["verdict"] for r in done)

    print(f"\nrelevance-judge: {len(done)} PR(s) judged "
          f"({args.model}, 1 call each)\n")
    for v in order:
        rs = by[v]
        if not rs:
            continue
        hi = sum(1 for r in rs if r["judge"]["confidence"] == "high")
        print(f"{v}: {len(rs)}   ({hi} high-confidence)")
        for r in sorted(rs, key=lambda r: -r["age_days"]):
            c = r["judge"]["confidence"]
            print(f"  #{r['number']:<5} age={r['age_days']:>3}d [{c:<6}] "
                  f"{r['author']:<18} {r['title'][:46]}")
            print(f"         -> {r['judge']['reason'][:150]}")
        print()

    actionable = [r for r in done
                  if r["judge"]["verdict"] in ("superseded", "obsolete")
                  and r["judge"]["confidence"] == "high"]
    print(f"{len(actionable)} rated superseded/obsolete at HIGH confidence.")
    print("These are LEADS. A cheap model saw metadata, not the diff — confirm")
    print("before telling any contributor their work is not wanted.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
