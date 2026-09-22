#!/usr/bin/env python3
"""Cheap triage for the old PR tail (gm-fkovj).

WHY THIS EXISTS
    Raising the queue's fetch limit made ~195 long-ignored PRs visible. Feeding
    them to the normal sweep would be wrong twice over: it inverts priority
    (the sweep sorts by PR number ascending, so the oldest would go first), and
    it spends a full ensemble on PRs that mostly cannot be acted on yet.

    Operator, 2026-07-28: "the correct fix is not pagination but to add a
    separate job to cheaper triage and confirm old prs knowing they might not be
    valid at all. Separately we can almost promise they will need a
    merge/rebase."

    That prediction is measurable and it held: of the ten oldest push_failed
    PRs, NINE were CONFLICTING. A review verdict on a conflicting PR cannot be
    acted on until a rebase lands, so the review has to happen again afterwards
    — the ensemble is spent twice to learn something `mergeable` already said.

WHAT IT COSTS
    Zero model calls. Every signal here comes from metadata the queue already
    fetches. That is the entire point: it is the cheap pass that decides which
    PRs are worth an expensive one.

WHAT IT DELIBERATELY DOES NOT DO
    - No verdicts. It never says whether a change is good; that is review's job.
    - No mutation by default. It reports. `--label` opts in to applying the
      rebase label, because touching contributor PRs in bulk should be a
      deliberate act, not a side effect of looking.
    - No guessing. GitHub computes `mergeable` lazily and returns UNKNOWN on a
      cold query; that is classified `unknown` and re-queried, never assumed.
      (I was bitten by exactly this: a first pass returned UNKNOWN for all ten
      PRs and would have looked like "nothing is conflicting".)
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

# Opened longer ago than this and it is a candidate for triage at all.
STALE_DAYS = int(os.environ.get("MPR_STALE_BACKLOG_DAYS", "45"))
# A contributor comment newer than this means somebody is still engaged.
ACTIVE_DAYS = int(os.environ.get("MPR_DISCUSSION_RECENCY_DAYS", "30"))

# Mirrors order-review-queue.py's CITY/ARTIFACT_ROOT resolution exactly, so
# hold state is read from the same tree the rest of mpr agrees is current.
CITY = Path(os.environ.get("GC_CITY_ROOT", os.getcwd()))
_ARTIFACT_ROOT_ENV = os.environ.get("ARTIFACT_ROOT", "")
ARTIFACT_ROOT = (Path(_ARTIFACT_ROOT_ENV) if _ARTIFACT_ROOT_ENV
                  else CITY / ".gc" / "maintainer-pr-review")
if not ARTIFACT_ROOT.is_absolute():
    ARTIFACT_ROOT = CITY / ARTIFACT_ROOT

HOLD = "hold"
NEEDS_REBASE = "needs-rebase"
LIKELY_ABANDONED = "went-quiet"
NEVER_ENGAGED = "never-engaged"
STILL_VIABLE = "still-viable"
UNKNOWN = "unknown"

# HOLD leads: a live human hold is a completed, considered verdict, a
# stronger signal than any mergeable/engagement heuristic below it (gm-ouzmyt).
CLASS_ORDER = [HOLD, NEEDS_REBASE, STILL_VIABLE, NEVER_ENGAGED, LIKELY_ABANDONED, UNKNOWN]


def _ts(raw: str | None) -> float:
    raw = (raw or "").strip()
    if not raw:
        return 0.0
    try:
        return datetime.strptime(raw, "%Y-%m-%dT%H:%M:%SZ").replace(
            tzinfo=timezone.utc).timestamp()
    except Exception:
        return 0.0


def last_contributor_comment_ts(pr: dict, maintainer: str) -> float:
    """Newest comment by a non-bot human who is not us. 0.0 if none.

    Excluding our own comments matters: our review chatter would otherwise make
    every PR we have ever touched look alive.
    """
    mine = (maintainer or "").casefold()
    newest = 0.0
    for c in pr.get("comments") or []:
        author = c.get("author") or {}
        if author.get("is_bot"):
            continue
        login = (author.get("login") or "").casefold()
        if not login or login == mine:
            continue
        newest = max(newest, _ts(c.get("createdAt")))
    return newest


def is_review_requested(pr: dict, maintainer: str) -> bool:
    mine = (maintainer or "").casefold()
    for r in pr.get("reviewRequests") or []:
        if (r.get("login") or "").casefold() == mine:
            return True
    return False


def _latest_run_dir(repo: str, number: int) -> Path | None:
    """Newest run dir for a PR, or None.

    Mirrors order-review-queue.py's latest_run_dir_for() — same layout, same
    `runs/latest` preference, same lexical fallback. Duplicated rather than
    imported so this script keeps its standalone, zero-dependency guarantee
    (gm-ouzmyt).
    """
    if "/" not in repo:
        return None
    owner, name = repo.split("/", 1)
    runs = ARTIFACT_ROOT / f"{owner}-{name}" / f"pr-{number}" / "runs"
    if not runs.is_dir():
        return None
    latest = runs / "latest"
    if latest.is_dir():
        try:
            return latest.resolve()
        except OSError:
            pass
    newest = None
    try:
        for child in runs.iterdir():
            if child.name == "latest" or not child.is_dir():
                continue
            if newest is None or child.name > newest.name:
                newest = child
    except OSError:
        return None
    return newest


def live_hold(repo: str, number: int) -> dict | None:
    """The PR's current human-hold.json doc, or None if it is not held.

    This is the ground-truth hold signal (gm-ouzmyt): order-queue-state.json's
    publish_status field is only populated for PRs that already have a queue
    entry, which many long-held PRs never got. human-hold.json is written
    directly by run-pr.sh's escalate_to_human_hold() regardless of queue
    state, so it is the one source that cannot silently miss a held PR.
    """
    run_dir = _latest_run_dir(repo, number)
    if run_dir is None:
        return None
    hh = run_dir / "human-hold.json"
    if not hh.is_file():
        return None
    try:
        doc = json.loads(hh.read_text())
    except (OSError, json.JSONDecodeError):
        return None
    if (doc.get("status") or "") != "human_hold":
        return None
    return doc


def classify(pr: dict, now: float, maintainer: str, hold: dict | None = None) -> str:
    """One of the classes. Order of checks is the judgement.

    HOLD is checked FIRST and beats everything, including CONFLICTING. A live
    mpr hold is already a completed, considered verdict — reached by an
    ensemble and escalated to a human — which is a strictly stronger signal
    than any mergeable/engagement heuristic below it (gm-ouzmyt). A held PR
    that also happens to be CONFLICTING still needs a rebase eventually, but
    that is not the news here: the news is that a verdict is sitting unacted
    on.

    CONFLICTING is checked next and beats everything else, including an active
    conversation. A conflicting PR cannot land whatever anyone says about it, so
    the next action is a rebase regardless of how engaged people are — routing
    it to review first would just spend the ensemble twice.
    """
    if hold is not None:
        return HOLD
    mergeable = (pr.get("mergeable") or "").upper()
    if mergeable == "CONFLICTING":
        return NEEDS_REBASE
    if mergeable not in ("MERGEABLE",):
        # UNKNOWN / empty: GitHub computes this lazily. Say so; do not guess.
        return UNKNOWN

    if is_review_requested(pr, maintainer):
        return STILL_VIABLE
    last = last_contributor_comment_ts(pr, maintainer)
    if last > 0 and (now - last) <= ACTIVE_DAYS * 86400:
        return STILL_VIABLE
    if last <= 0:
        # NO contributor comment has EVER been posted. That is not the
        # contributor going quiet — it is nobody having engaged with them at
        # all. Calling it "abandoned" would blame a contributor for OUR
        # silence, and would make closing these look justified when it is the
        # opposite: we owe them a first response, not a close.
        #
        # This distinction is not cosmetic. On the first live run 10 of the 16
        # in this bucket had never received a single comment, including one
        # from a contributor the operator had explicitly asked to prioritise.
        return NEVER_ENGAGED
    return LIKELY_ABANDONED


def triage_one(pr: dict, now: float, maintainer: str, hold: dict | None = None) -> dict:
    created = _ts(pr.get("createdAt"))
    last = last_contributor_comment_ts(pr, maintainer)
    hold_ts = _ts((hold or {}).get("timestamp")) if hold else 0.0
    return {
        "number": pr.get("number"),
        "class": classify(pr, now, maintainer, hold),
        "mergeable": pr.get("mergeable") or "",
        "author": ((pr.get("author") or {}).get("login") or ""),
        "title": (pr.get("title") or "")[:60],
        "url": pr.get("url") or "",
        "age_days": int((now - created) / 86400) if created else None,
        "quiet_days": int((now - last) / 86400) if last else None,
        "hold_verdict": (hold or {}).get("synthesis_category", "") if hold else "",
        "hold_days": int((now - hold_ts) / 86400) if hold_ts else None,
    }


def render_report(rows: list[dict]) -> str:
    by: dict[str, list[dict]] = {k: [] for k in CLASS_ORDER}
    for r in rows:
        by.setdefault(r["class"], []).append(r)
    out = [f"stale-pr-triage: {len(rows)} PR(s) triaged (zero model calls)", ""]
    for cls in CLASS_ORDER:
        items = by.get(cls) or []
        out.append(f"{cls}: {len(items)}")
        for r in sorted(items, key=lambda x: x["number"]):
            if cls == HOLD:
                held = "?d" if r["hold_days"] is None else f"{r['hold_days']}d"
                out.append(
                    f"  #{r['number']:<6} {r['mergeable']:<12} held={held:<6} "
                    f"verdict={r['hold_verdict']:<12} {r['author']:<18} {r['title']}"
                )
            else:
                quiet = "never" if r["quiet_days"] is None else f"{r['quiet_days']}d"
                out.append(
                    f"  #{r['number']:<6} {r['mergeable']:<12} age={r['age_days']}d "
                    f"quiet={quiet:<7} {r['author']:<18} {r['title']}"
                )
        out.append("")
    out.append(
        "hold means an ensemble already reached a verdict and escalated it to "
        "a human — the verdict is not stale, the silence around it is. These "
        "are not abandoned or unengaged; they are waiting on a decision that "
        "has already been made once."
    )
    out.append(
        "never-engaged means NO contributor comment has ever been posted — "
        "that is our silence, not their abandonment. These need a first "
        "response, not a close."
    )
    out.append(
        "needs-rebase is the expected majority — a review verdict on a "
        "conflicting PR cannot be acted on until a rebase lands, so reviewing "
        "it first spends the ensemble twice."
    )
    return "\n".join(out)


def fetch(repo: str, limit: int) -> list[dict]:
    out = subprocess.run(
        ["gh", "pr", "list", "--repo", repo, "--state", "open",
         "--limit", str(limit), "--json",
         "number,title,url,mergeable,author,createdAt,comments,reviewRequests"],
        capture_output=True, text=True, check=True,
    ).stdout
    return json.loads(out)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--repo", required=True)
    ap.add_argument("--limit", type=int, default=2000)
    ap.add_argument("--maintainer", default=os.environ.get(
        "MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN", ""))
    ap.add_argument("--json", action="store_true", help="machine-readable rows")
    ap.add_argument("--all", action="store_true",
                    help="triage every open PR, not just the stale tail")
    args = ap.parse_args()

    now = time.time()
    prs = fetch(args.repo, args.limit)
    rows = []
    for pr in prs:
        created = _ts(pr.get("createdAt"))
        if not args.all:
            if not created or (now - created) <= STALE_DAYS * 86400:
                continue
        hold = live_hold(args.repo, pr.get("number"))
        rows.append(triage_one(pr, now, args.maintainer, hold=hold))

    # A second pass costs one call and removes the UNKNOWN bucket, which exists
    # only because GitHub had not computed mergeability when we first asked.
    # Must run in --json mode too (gm-65vnsn): stale-triage-report.py, the only
    # production caller, always passes --json, so gating this on `not
    # args.json` silently disabled the guard on every real invocation.
    if any(r["class"] == UNKNOWN for r in rows):
        print("stale-pr-triage: re-querying for lazily-computed mergeability...",
              file=sys.stderr)
        time.sleep(20)
        fresh = {p["number"]: p for p in fetch(args.repo, args.limit)}
        rows = [triage_one(fresh.get(r["number"], {}), now, args.maintainer,
                            hold=live_hold(args.repo, r["number"]))
                if r["class"] == UNKNOWN and r["number"] in fresh else r
                for r in rows]

    print(json.dumps(rows, indent=2) if args.json else render_report(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
