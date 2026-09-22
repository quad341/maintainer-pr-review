#!/usr/bin/env python3
"""Relevance triage for the old PR tail — "should this land", not "can this land".

WHY THIS EXISTS

stale-pr-triage.py answers a mechanical question: is this PR mergeable? That is
necessary but it is the wrong question to ask FIRST. Operator, 2026-07-28:

    "I would feel terrible to have a contributor spend the time to merge or
     rebase something to immediately reject it as unneeded."

Asking a contributor to rebase before we have decided we want the change spends
THEIR time to reach a decision that was ours to make. Relevance comes before
engagement; engagement comes before any rebase request.

Founding evidence: PRs #27, #53, #78, #132 and #763 all propose a quality-gate
fallback to the repo instruction file. Main implemented it in 45431f580 on
2026-05-28. Five contributors, four months, two months open past the moment they
became moot — and nobody told them.

WHAT IT COSTS

Zero model calls. Every signal comes from PR metadata plus local git history.

DESIGN NOTES (each earned by a false positive in v1)

- A PR that ADDS files is not "moot because its files are missing from main".
  They are missing because the PR never merged. Only files it MODIFIES/DELETES/
  RENAMES carry the signal, because only those must already exist.
- Supersede matching uses CONTAINMENT, not Jaccard. A main commit that solved
  the problem more generally has extra words in its subject, which dilutes
  Jaccard below any useful threshold. Containment asks the right question: are
  most of THIS PR's distinctive words present in that commit?
- Hyphenated tokens are split. "quality-gate" as one token cannot match a
  subject saying "quality" and "gate" separately. This alone cost 3 of the 5
  ground-truth hits in v1.
- Evidence propagates within a topic cluster. If five PRs propose the same
  thing and one is provably superseded, all five are — and title wording varies
  too much for direct matching to find them all.
- Churn is an ATTRIBUTE, not a class. "217 commits touched this file" means the
  file is popular, not that the PR is irrelevant.

WHAT IT DELIBERATELY DOES NOT DO

- No mutation. Nothing is labelled, commented, or closed. It prints.
- No auto-close. Every row is a LEAD carrying its evidence. A PR's idea can
  outlive the code it touched; a human reads the evidence and decides.
- No verdict on quality. "Still relevant" is not "good"; that is review's job.
"""

import argparse
import json
import re
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timezone

STOP = set("""
feat fix docs test chore refactor perf build ci style revert wip
add adds added the a an to for of in on with and or not use using make into
new when from that this it is are be by via so if then than only just also
support allow enable ensure avoid prevent handle set get put run
""".split())

CLOSES_RE = re.compile(r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s+#(\d+)\b", re.I)

# Files that exist in every PR and carry no topical signal.
NOISE_PATHS = ("worktrees/",)

SUPERSEDE_MIN = 0.60   # containment of the PR's tokens in a main commit subject
CLUSTER_MIN = 0.55     # symmetric containment between two PR titles


def sh(args, cwd=None):
    return subprocess.run(args, capture_output=True, text=True, cwd=cwd).stdout


def stem(w):
    for suf in ("ing", "ed", "es", "s"):
        if len(w) > 4 and w.endswith(suf):
            return w[: -len(suf)]
    return w


def toks(text):
    """Distinctive stemmed tokens. Hyphens split — 'quality-gate' -> quality, gate."""
    text = re.sub(r"^\w+(\([^)]*\))?:", "", text or "").lower()
    text = text.replace("-", " ").replace("_", " ").replace(".", " ").replace("/", " ")
    return {stem(w) for w in re.findall(r"[a-z][a-z0-9]{2,}", text) if w not in STOP}


def containment(a, b):
    """Fraction of a present in b. Asymmetric on purpose."""
    return (len(a & b) / len(a)) if a else 0.0


def main():
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo", required=True)
    ap.add_argument("--clone", required=True)
    ap.add_argument("--stale-json", required=True)
    ap.add_argument("--ref", default="origin/main")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    stale = {p["number"]: p for p in json.load(open(args.stale_json))}
    raw = sh(["gh", "pr", "list", "--repo", args.repo, "--state", "open",
              "--limit", "400", "--json",
              "number,title,body,createdAt,files,author,mergeable"])
    prs = [p for p in json.loads(raw or "[]") if p["number"] in stale]

    log = sh(["git", "log", args.ref, "--format=%H%x1f%cI%x1f%s"], cwd=args.clone)
    commits = []
    for line in log.splitlines():
        parts = line.split("\x1f")
        if len(parts) == 3:
            commits.append({"sha": parts[0], "date": parts[1], "subj": parts[2],
                            "tok": toks(parts[2])})

    tree = set(sh(["git", "ls-tree", "-r", "--name-only", args.ref],
                  cwd=args.clone).splitlines())

    _fcache = {}

    def commit_files(sha):
        if sha not in _fcache:
            _fcache[sha] = set(sh(["git", "show", "--name-only", "--format=",
                                   sha], cwd=args.clone).split())
        return _fcache[sha]

    wanted = set()
    for p in prs:
        wanted.update(int(n) for n in CLOSES_RE.findall(p.get("body") or ""))
    issue_state = {}
    for num in sorted(wanted):
        try:
            issue_state[num] = json.loads(sh(
                ["gh", "issue", "view", str(num), "--repo", args.repo,
                 "--json", "number,state,title"]))
        except Exception:
            pass  # a #N that names a PR, not an issue

    rec = {}
    for p in prs:
        num, created = p["number"], p["createdAt"]
        files = [f for f in (p.get("files") or [])
                 if not f["path"].startswith(NOISE_PATHS)]
        # Only pre-existing files carry the "is it still there" signal.
        edits = [f["path"] for f in files if f.get("changeType") != "ADDED"]
        adds = [f["path"] for f in files if f.get("changeType") == "ADDED"]
        gone = [x for x in edits if x not in tree]
        gone_pct = (len(gone) / len(edits) * 100) if edits else None

        churn = 0
        for path in [x for x in edits if x in tree]:
            churn += len([l for l in sh(
                ["git", "log", args.ref, "--oneline", f"--since={created}",
                 "--", path], cwd=args.clone).splitlines() if l.strip()])

        # --- supersede candidates by title containment, then the FILE GUARD ---
        # A title match alone is not enough. A returning contributor opened seven "reduce <agent>
        # prompt tokens" PRs; we merged deacon (#1322) and approval (#1317) and
        # left five open. Their titles are near-identical to the merged ones, but
        # witness/crew/propulsion are DIFFERENT FILES. Those PRs are not
        # superseded — they are the unmerged remainder of work we accepted. A
        # supersede claim therefore requires the commit to have touched at least
        # one file this PR touches.
        pr_paths = {f["path"] for f in files}
        ptok = toks(p["title"])
        cands = []
        if len(ptok) >= 3:
            for c in commits:
                if c["date"] <= created:
                    continue
                shared = ptok & c["tok"]
                if len(shared) < 3:
                    continue
                score = containment(ptok, c["tok"])
                if score >= SUPERSEDE_MIN:
                    cands.append((score, shared, c))
        cands.sort(key=lambda t: -t[0])
        best = None
        for score, shared, c in cands[:6]:
            overlap = pr_paths & commit_files(c["sha"])
            if not overlap:
                continue
            best = {"score": round(score, 2), "sha": c["sha"][:9],
                    "date": c["date"][:10], "subj": c["subj"],
                    "shared": sorted(shared), "files": sorted(overlap)[:4],
                    "n_files": len(overlap)}
            break

        closed_issue = None
        for n in CLOSES_RE.findall(p.get("body") or ""):
            d = issue_state.get(int(n))
            if d and d.get("state") == "CLOSED":
                closed_issue = {"number": int(n), "title": d.get("title", "")}
                break

        rec[num] = {"number": num, "author": p["author"]["login"],
                    "title": p["title"], "tok": ptok, "created": created,
                    "age_days": (datetime.now(timezone.utc) -
                                 datetime.fromisoformat(created.replace("Z", "+00:00"))).days,
                    "mergeable": p.get("mergeable"), "edits": len(edits),
                    "adds": len(adds), "gone": len(gone), "gone_pct": gone_pct,
                    "churn": churn, "supersede": best, "closed_issue": closed_issue,
                    "paths": pr_paths,
                    "stale_class": stale[num]["class"],
                    "url": f"https://github.com/{args.repo}/pull/{num}"}

    # ---- topic clusters over the stale set (duplicates + evidence relay) ----
    nums = sorted(rec)
    parent = {n: n for n in nums}

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    for i, a in enumerate(nums):
        for b in nums[i + 1:]:
            ta, tb = rec[a]["tok"], rec[b]["tok"]
            if len(ta) < 3 or len(tb) < 3:
                continue
            if max(containment(ta, tb), containment(tb, ta)) >= CLUSTER_MIN:
                parent[find(a)] = find(b)

    clusters = defaultdict(list)
    for n in nums:
        clusters[find(n)].append(n)

    # Relay supersede evidence across a topic cluster — but only to members that
    # ALSO touch a file the superseding commit touched. Sharing a topic is not
    # sharing a fate: #552 (headless Docker provider) and #555 (per-agent
    # provider override) cluster together, yet a commit that moots one may not
    # even reach the other's code.
    for members in clusters.values():
        src = next((m for m in members if rec[m]["supersede"]), None)
        rel = rec[src]["supersede"] if src else None
        for m in members:
            rec[m]["cluster"] = sorted(members)
            rec[m]["cluster_supersede"] = None
            if rel and m != src:
                # report THIS member's overlap, not the source PR's
                ov = rec[m]["paths"] & commit_files(rel["sha"])
                if ov:
                    rec[m]["cluster_supersede"] = dict(
                        rel, via=src, files=sorted(ov)[:4], n_files=len(ov))

    # ---- classify -----------------------------------------------------------
    for r in rec.values():
        sib = len(r["cluster"]) > 1
        if r["closed_issue"]:
            r["class"] = "superseded"
            r["why"] = (f"closes #{r['closed_issue']['number']} — that issue is "
                        f"already CLOSED")
        elif r["supersede"]:
            b = r["supersede"]
            r["class"] = "superseded"
            r["why"] = f"{b['sha']} ({b['date']}) {b['subj'][:64]}"
        elif r["cluster_supersede"]:
            b = r["cluster_supersede"]
            r["class"] = "cluster-superseded"
            r["why"] = (f"same topic as #{b['via']}, and {b['sha']} ({b['date']}) "
                        f"touched {b['n_files']} of its file(s)")
        elif r["edits"] and r["gone_pct"] == 100:
            r["class"] = "target-gone"
            r["why"] = (f"all {r['edits']} pre-existing file(s) it edits are gone "
                        f"from main")
        elif r["edits"] and r["gone_pct"] and r["gone_pct"] >= 50:
            r["class"] = "target-mostly-gone"
            r["why"] = f"{r['gone_pct']:.0f}% of the files it edits are gone from main"
        elif sib:
            r["class"] = "duplicate-cluster"
            others = [m for m in r["cluster"] if m != r["number"]]
            r["why"] = f"same topic as {', '.join('#'+str(m) for m in others)}"
        else:
            r["class"] = "needs-judgment"
            r["why"] = "no mechanical signal — a human must decide"

    results = sorted(rec.values(), key=lambda r: -r["age_days"])
    for r in results:
        r.pop("tok", None)
        r.pop("paths", None)  # a set — not JSON-serialisable

    if args.json:
        print(json.dumps(results, indent=2))
        return

    ORDER = ["superseded", "cluster-superseded", "target-gone",
             "target-mostly-gone", "duplicate-cluster", "needs-judgment"]
    CONF = {"superseded": "HIGH", "cluster-superseded": "HIGH",
            "target-gone": "HIGH", "target-mostly-gone": "MEDIUM",
            "duplicate-cluster": "MEDIUM", "needs-judgment": "-"}
    by = defaultdict(list)
    for r in results:
        by[r["class"]].append(r)

    print(f"relevance-triage: {len(results)} stale PR(s), zero model calls\n")
    for cls in ORDER:
        rows = by.get(cls, [])
        if not rows:
            continue
        print(f"{cls}: {len(rows)}   [confidence: {CONF[cls]}]")
        for r in rows:
            ch = f" churn={r['churn']}" if r["churn"] else ""
            print(f"  #{r['number']:<5} age={r['age_days']:>3}d {r['author']:<18} "
                  f"{r['title'][:52]}{ch}")
            print(f"         -> {r['why']}")
        print()

    high = sum(len(by.get(c, [])) for c in ORDER[:3])
    med = sum(len(by.get(c, [])) for c in ORDER[3:5])
    print(f"{high} HIGH-confidence, {med} MEDIUM, {len(by.get('needs-judgment', []))} "
          f"need a human call.")
    print("Every row is a LEAD with its evidence, not a decision. A PR's idea can")
    print("outlive the code it touched — read the evidence before acting.")


if __name__ == "__main__":
    sys.exit(main())
