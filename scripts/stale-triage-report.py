#!/usr/bin/env python3
"""Deliver the cheap stale-PR triage to someone who will read it (gm-onfe5).

WHY THIS WRAPPER EXISTS
    stale-pr-triage.py was written for gm-fkovj, tested, and then never wired
    to anything. It has never run on its own. The lesson is not "we forgot to
    add an order" — it is that a report with no addressee is indistinguishable
    from no report. So this wrapper's only job is delivery, and it makes two
    choices in service of actually being read:

    1. It mails ONLY the classes a human can act on: hold (an ensemble already
       reached a verdict and escalated it to a human, and it is sitting
       unacted on), never-engaged (we have posted nothing, ever), and
       went-quiet (they engaged, we let them give up). needs-rebase is the
       expected majority — 67 of 90 on the first real run — and dumping it
       every cycle is how a channel becomes noise. The counts for every class
       are always included, so nothing is hidden; only the row-by-row listing
       is filtered.

    2. It mails only on CHANGE. An identical report arriving every cycle
       trains the reader to skip it, which is strictly worse than no report —
       we already learned this from the mail monitor re-announcing the same
       wisp three times in one night. State lives beside pr-audit's, under
       .gc/state/mpr-stale-triage/<repo>.json, so this is idempotent and
       re-running it is free.

       hold is the one deliberate exception to "only on change": it re-enters
       the mail every MPR_HOLD_REASSERT_DAYS even though it never leaves the
       actionable set. A verdict silently waiting on a human for up to 114
       days (gm-ouzmyt) is exactly the failure a change-only diff would
       otherwise reproduce one level up — "no change" and "still nobody told"
       look identical from inside this diff unless hold is carved out.

    A PR LEAVING the actionable set is also a change worth one line: it means
    someone answered, and the silent-drop case is exactly where a bug would
    hide.

DELIVERY TARGET
    Mail to the mayor, because the follow-up is a judgement call about people
    (answer / review / close with thanks) and not something to automate. This
    script NEVER touches a contributor PR — no labels, no comments, no closes.
    stale-pr-triage.py is read-only and this only reads its JSON.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

# Classes a human can act on today. needs-rebase is deliberately excluded from
# the listing (still counted): it is the expected bulk and routing it is a
# separate mechanical job, not a judgement call.
ACTIONABLE = ("hold", "never-engaged", "went-quiet")

# How often a still-open hold re-enters "newly actionable" even though it
# never left the actionable set. Every other class relies on the plain
# previous/current diff — leaving and coming back is the only way into
# `added` — but a hold is not a one-nudge-then-silence case: it is a verdict
# already reached, sitting on a human, and the backlog gm-ouzmyt was filed
# over (up to 114 days) is proof one mention is not enough on its own.
HOLD_REASSERT_DAYS = int(os.environ.get("MPR_HOLD_REASSERT_DAYS", "14"))

HERE = Path(__file__).resolve().parent
TRIAGE = HERE / "stale-pr-triage.py"


def state_path(city_root: Path, repo: str) -> Path:
    return city_root / ".gc" / "state" / "mpr-stale-triage" / (
        repo.replace("/", "__") + ".json"
    )


def run_triage(repo: str) -> list[dict]:
    """Read-only. Non-zero exit or unparseable output is a hard error: a
    silent empty result would look exactly like 'nothing is stale', which is
    the inverse of the truth and the same shape as the original gm-fkovj bug.
    """
    proc = subprocess.run(
        [sys.executable, str(TRIAGE), "--repo", repo, "--json"],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise SystemExit(
            f"stale-triage-report: triage failed for {repo} "
            f"(exit {proc.returncode}): {proc.stderr.strip()[:500]}"
        )
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise SystemExit(
            f"stale-triage-report: triage produced unparseable JSON for "
            f"{repo}: {exc}"
        )


def format_row(r: dict) -> str:
    if r.get("class") == "hold":
        held = r.get("hold_days")
        held_s = "?d" if held is None else f"{held}d"
        verdict = r.get("hold_verdict") or "?"
        return (
            f"  #{r['number']:<6} held {held_s:<6} verdict={verdict:<12} "
            f"{r.get('author', '?'):<20} {r.get('title', '')[:60]}"
        )
    quiet = r.get("quiet_days")
    quiet_s = "never answered by us" if quiet is None else f"quiet {quiet}d"
    return (
        f"  #{r['number']:<6} {r['age_days']:>4}d  {quiet_s:<22} "
        f"{r.get('author', '?'):<20} {r.get('title', '')[:60]}"
    )


def build_body(repo: str, rows: list[dict], added: list[dict],
               removed: list[int]) -> str:
    counts: dict[str, int] = {}
    for r in rows:
        counts[r.get("class", "?")] = counts.get(r.get("class", "?"), 0) + 1

    out = [
        f"{repo}: {len(rows)} stale PR(s) triaged (zero model calls).",
        "",
        "counts by class:",
    ]
    for cls in sorted(counts):
        out.append(f"  {cls:<16} {counts[cls]}")
    out.append("")

    if added:
        out.append(f"NEWLY ACTIONABLE ({len(added)}):")
        for cls in ACTIONABLE:
            sel = [r for r in added if r.get("class") == cls]
            if not sel:
                continue
            out.append(f" [{cls}]")
            out.extend(format_row(r) for r in
                       sorted(sel, key=lambda r: -r.get("age_days", 0)))
        out.append("")

    if removed:
        out.append(
            f"NO LONGER ACTIONABLE ({len(removed)}): "
            + ", ".join(f"#{n}" for n in sorted(removed))
        )
        out.append("(answered, merged, or closed since the last run)")
        out.append("")

    if any(r.get("class") == "hold" for r in added):
        out.append(
            "hold means an ensemble already reached a verdict and escalated "
            "it to a human — the wait is on a decision, not a discussion. "
            f"These re-appear here every {HOLD_REASSERT_DAYS}d while still "
            "open, so a long wait cannot go unmentioned indefinitely "
            "(gm-ouzmyt)."
        )
    out.append(
        "never-engaged means NO comment from us has ever been posted — our "
        "silence, not their abandonment. These need a first response, not a "
        "close. This job never touches a contributor PR; deciding what to say "
        "is a human call (gm-onfe5, gm-xzxqc)."
    )
    return "\n".join(out)


def main() -> int:
    repos = [
        r.strip()
        for r in os.environ.get(
            "MPR_STALE_TRIAGE_REPOS", "gastownhall/gascity"
        ).split(",")
        if r.strip()
    ]
    city_root = Path(
        os.environ.get("GC_CITY_ROOT", os.getcwd())
    )

    for repo in repos:
        rows = run_triage(repo)
        actionable = [r for r in rows if r.get("class") in ACTIONABLE]
        current = {r["number"]: r for r in actionable}

        sp = state_path(city_root, repo)
        try:
            state = json.loads(sp.read_text())
        except (OSError, json.JSONDecodeError):
            state = {}
        previous = set(state.get("actionable", []))
        hold_notified: dict[str, float] = dict(state.get("hold_notified", {}))
        first_run = not sp.exists()

        # A hold re-enters `added` once its last notification is stale enough
        # (HOLD_REASSERT_DAYS above), even though it never left `current`.
        # Every other class is untouched: leaving `current` is still the only
        # way back into `added` for them.
        now = time.time()
        effective_previous = set(previous)
        for n, r in current.items():
            if r.get("class") != "hold":
                continue
            last = hold_notified.get(str(n))
            if last is None or (now - last) >= HOLD_REASSERT_DAYS * 86400:
                effective_previous.discard(n)

        added = [current[n] for n in sorted(current) if n not in effective_previous]
        removed = [n for n in sorted(previous) if n not in current]

        for r in added:
            if r.get("class") == "hold":
                hold_notified[str(r["number"])] = now
        hold_notified = {k: v for k, v in hold_notified.items()
                          if k.isdigit() and int(k) in current}

        sp.parent.mkdir(parents=True, exist_ok=True)
        sp.write_text(json.dumps(
            {"repo": repo, "actionable": sorted(current),
             "hold_notified": hold_notified},
            indent=2
        ) + "\n")

        # On the very first run there is no baseline, so everything looks
        # "new". Report it once — the backlog is the whole point — but say
        # plainly that it is a baseline, so it is not misread as a sudden
        # influx.
        if not added and not removed:
            print(f"stale-triage-report: {repo}: no change "
                  f"({len(actionable)} actionable)")
            continue

        subject = (
            f"[stale-triage] {repo}: {len(actionable)} PR(s) awaiting a human "
            f"response ({len(added)} new)"
        )
        if first_run:
            subject = (
                f"[stale-triage] {repo}: BASELINE — {len(actionable)} PR(s) "
                f"awaiting a human response"
            )

        body = build_body(repo, rows, added, removed)
        if first_run:
            body = (
                "FIRST RUN — this is the existing backlog, not new arrivals.\n"
                "Subsequent runs report only what changes.\n\n" + body
            )

        send = subprocess.run(
            ["gc", "mail", "send", "mayor", "-s", subject, "-m", body],
            capture_output=True, text=True,
        )
        if send.returncode != 0:
            # Do not swallow this: a delivery failure here reproduces the
            # exact bug this script exists to fix.
            print(
                f"stale-triage-report: WARNING mail delivery FAILED for "
                f"{repo}: {send.stderr.strip()[:300]}",
                file=sys.stderr,
            )
        print(f"stale-triage-report: {repo}: {len(actionable)} actionable "
              f"({len(added)} new, {len(removed)} resolved)")

    return 0


if __name__ == "__main__":
    sys.exit(main())
