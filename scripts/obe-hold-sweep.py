#!/usr/bin/env python3
"""obe-hold-sweep — close mpr hold-triage beads whose PR already resolved (gm-n5tp9p piece 2).

WHY THIS EXISTS
    Operator, 2026-09-01: measured the human-hold backlog at 114 PRs, of
    which 49 were already MERGED and 5 CLOSED upstream — the queue never
    acknowledges resolution, so a dead hold's mail buries a live one in the
    same inbox. 93 mails for already-resolved PRs were hand-cleared the same
    morning. This sweep is that hand-clearing, automated and recurring.

SCOPE: bd store directly, not a rig-walk
    mpr hold beads are filed as CITY beads (bare `bd create`, no `--rig`) by
    run-pr.sh's escalate_to_human_hold / handle_skip_too_large. Contrast the
    sibling packs/triager/scripts/triage-stale-sweep.py, which walks every
    rig via `gc rig list` + `gc bd --rig <rig>` because ITS relay beads are
    rig-scoped. Do not port that rig-walk here: there is exactly one city
    store and mpr holds never live anywhere else — a bare `bd` reaches it.

MATCHING: metadata first, title regex for the legacy tail
    Beads filed by today's run-pr.sh carry structured `mpr.repo` /
    `mpr.pr_number` metadata (and, once mail delivery succeeds, `mpr.mail_id`)
    — read that when present. Everything filed before today (393 open beads
    surveyed at the time this was written, across four hold shapes: held-for-
    human-review, too-large, needs-rebase, CI-red-on-own-PR) has no metadata
    at all, only a title of the form `mpr: <owner>/<repo>#<n> ...` — both
    call sites have used that exact prefix since before this metadata
    existed, so one anchored regex recovers the PR ref for the entire legacy
    tail too. This sweep is the main way that tail ever drains, so it is
    deliberately NOT restricted to metadata-bearing beads. mail_id only ever
    comes from metadata; a legacy bead still gets closed, it just has no mail
    to mark read (there is no recorded id to mark it by).

WHAT IT NEVER DOES
    Never touches a PR that is still open upstream — the only signal read is
    GitHub's own state, and any `gh api` error skips that bead for this run
    rather than guessing (fail-closed, retried next run — see upstream_state).
    Never mails on an ordinary close: operator ruling 2026-08-30 (gm-cu1ig8,
    "I want the triager to raise nothing to you ... when something goes
    wrong I guess") applies here the same as it does to the triager. The one
    exception is maybe_alert_blind: every lookup failing in one run reads as
    GitHub itself being unreachable, not hundreds of coincidentally-bad repos.

Usage:
    obe-hold-sweep.py                           # normal run
    MPR_OBE_SWEEP_DRY_RUN=1 obe-hold-sweep.py   # log only, no bd/mail writes

Env:
    GC_CITY_ROOT             — city directory, for state file placement only
                               (default: cwd)
    MPR_OBE_SWEEP_DRY_RUN=1  — log only, no bd close / mail mark-read / mayor mail
"""
from __future__ import annotations

import datetime as dt
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

CITY = Path(os.environ.get("GC_CITY_ROOT", os.getcwd()))
STATE_DIR = CITY / ".gc" / "state" / "mpr-obe-sweep"
BLIND_STATE_PATH = STATE_DIR / "blind-alert.json"
BLIND_ALERT_COOLDOWN = dt.timedelta(hours=24)
DRY_RUN = os.environ.get("MPR_OBE_SWEEP_DRY_RUN") == "1"

HOLD_LABEL = "mpr-hold-triage"
# Legacy tail (pre-dates mpr.* metadata, see module docstring): anchored on
# the literal "mpr: " title prefix every hold-filing call site has used since
# before today. Case-sensitive with a required owner/repo slash before the
# "#", so the one aggregate "MPR: ..." bead seen in the initial survey (no
# slash before its first "#") can never match.
TITLE_RE = re.compile(r"^mpr: ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#(\d+)")


def hold_candidates() -> list[dict]:
    """Every open bead that looks like an mpr hold: the new label OR the
    legacy title shape (see module docstring). A bead can match both (every
    bead filed today does); de-dupe by id so it is only processed once.
    --limit 0 matters here — the default page size is 50 and the legacy tail
    alone was 393 beads at survey time.
    """
    seen: dict[str, dict] = {}
    for extra in (["--label", HOLD_LABEL], ["--title-contains", "mpr: "]):
        out = subprocess.run(
            ["bd", "list", "--status", "open", "--limit", "0", "--json", *extra],
            capture_output=True, text=True, check=False,
        )
        if out.returncode != 0:
            sys.stderr.write(f"[obe-hold-sweep] bd list {extra}: {out.stderr.strip()}\n")
            continue
        try:
            beads = json.loads(out.stdout) or []
        except json.JSONDecodeError:
            sys.stderr.write(f"[obe-hold-sweep] bd list {extra}: unparseable JSON\n")
            continue
        for b in beads:
            if b.get("id"):
                seen[b["id"]] = b
    return list(seen.values())


def bead_pr_ref(bead: dict) -> tuple[str, str] | None:
    """(repo, pr_number) for this bead, or None if it does not name one.

    Metadata first (authoritative, exact — every bead run-pr.sh files today
    carries it); title regex covers the legacy tail metadata never touched.
    """
    meta = bead.get("metadata") or {}
    repo, number = meta.get("mpr.repo"), meta.get("mpr.pr_number")
    if repo and number:
        return str(repo), str(number)
    m = TITLE_RE.match(bead.get("title", ""))
    return (m.group(1), m.group(2)) if m else None


def upstream_state(repo: str, number: str) -> dict | None:
    """One gh api call. None on any error — caller must fail closed (skip,
    retry next run), never guess at upstream state."""
    out = subprocess.run(
        ["gh", "api", f"repos/{repo}/issues/{number}",
         "--jq", '{state, merged: (.pull_request.merged_at != null), '
                 'closed_at: (.closed_at // "-")}'],
        capture_output=True, text=True, check=False,
    )
    if out.returncode != 0:
        sys.stderr.write(f"[obe-hold-sweep] gh api {repo}#{number} failed: {out.stderr.strip()}\n")
        return None
    try:
        return json.loads(out.stdout)
    except json.JSONDecodeError:
        sys.stderr.write(f"[obe-hold-sweep] gh api {repo}#{number}: unparseable JSON\n")
        return None


def mark_mail_read(mail_id: str) -> None:
    """Best-effort, one soft retry: mark-read right after a bead is filed can
    race replication lag on its very first attempt (observed empirically
    this session against the same `gc mail` backend). Never raises — a mail
    staying unread is a nuisance, not a reason to fail a close that already
    succeeded."""
    for attempt in range(2):
        out = subprocess.run(
            ["gc", "mail", "mark-read", mail_id, "--json"],
            capture_output=True, text=True, check=False,
        )
        if out.returncode == 0:
            return
        if attempt == 0:
            time.sleep(2)
    sys.stderr.write(f"[obe-hold-sweep] mark-read failed for mail {mail_id} (both attempts)\n")


def close_hold(bead: dict, repo: str, number: str, upstream: dict) -> bool:
    how = "MERGED" if upstream["merged"] else "CLOSED"
    reason = (
        f"OBE: {repo}#{number} is {how} upstream as of {upstream['closed_at']}. "
        f"Verified {dt.date.today().isoformat()} by obe-hold-sweep against the "
        f"GitHub API (gm-n5tp9p piece 2) — the hold this bead tracked no "
        f"longer has a PR to act on. No local action was taken beyond this close."
    )
    bead_id = bead["id"]
    mail_id = (bead.get("metadata") or {}).get("mpr.mail_id")
    if DRY_RUN:
        sys.stderr.write(
            f"[obe-hold-sweep] DRY: would close {bead_id} ({repo}#{number} {how})"
            + (f", mark mail {mail_id} read" if mail_id else "") + "\n"
        )
        return True
    out = subprocess.run(
        ["bd", "close", bead_id, "--reason", reason],
        capture_output=True, text=True, check=False,
    )
    if out.returncode != 0:
        sys.stderr.write(f"[obe-hold-sweep] close failed for {bead_id}: {out.stderr.strip()}\n")
        return False
    if mail_id:
        mark_mail_read(mail_id)
    return True


def maybe_alert_blind(checked: int, errors: int) -> None:
    """Every lookup failing this run looks like GitHub itself is unreachable,
    not that hundreds of beads coincidentally name a bad repo. Say so — but
    at most once per cooldown window, so a sustained outage does not page
    mayor every run (gm-cu1ig8: no mail on ordinary outcomes; this is the one
    exception, mirroring triage-stale-sweep.py's own carve-out)."""
    if checked == 0 or errors < checked or DRY_RUN:
        return
    now = dt.datetime.now(dt.timezone.utc)
    last = None
    if BLIND_STATE_PATH.exists():
        try:
            last = dt.datetime.fromisoformat(json.loads(BLIND_STATE_PATH.read_text())["alerted_at"])
        except (json.JSONDecodeError, KeyError, ValueError, OSError):
            last = None
    if last is not None and now - last < BLIND_ALERT_COOLDOWN:
        return
    subprocess.run(
        ["gc", "mail", "send", "mayor",
         "-s", "obe-hold-sweep: blind this run",
         "-m",
         f"All {checked} gh api lookup(s) failed this run — GitHub looks "
         f"unreachable (rate limit, auth, or network), not just a few bad "
         f"repos. No holds were closed or touched; this is a report, not an "
         f"error the sweep can fix. Will retry next run; this alert repeats "
         f"at most once per {BLIND_ALERT_COOLDOWN} until a run succeeds."],
        capture_output=True, text=True, check=False,
    )
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    BLIND_STATE_PATH.write_text(json.dumps({"alerted_at": now.isoformat()}))


def main() -> int:
    beads = hold_candidates()
    closed: list[str] = []
    checked = 0
    errors = 0
    unparsed = 0
    for bead in beads:
        ref = bead_pr_ref(bead)
        if ref is None:
            unparsed += 1
            continue
        repo, number = ref
        checked += 1
        upstream = upstream_state(repo, number)
        if upstream is None:
            errors += 1
            continue
        if upstream["state"] != "closed":
            continue
        if close_hold(bead, repo, number, upstream):
            closed.append(f"{bead['id']} ({repo}#{number})")

    sys.stderr.write(
        f"[obe-hold-sweep] candidates={len(beads)} unparsed={unparsed} "
        f"checked={checked} closed={len(closed)} errors={errors}\n"
    )
    if closed:
        sys.stderr.write("[obe-hold-sweep] " + "; ".join(closed) + "\n")

    # No mayor mail on ordinary closes — see module docstring / gm-cu1ig8.
    maybe_alert_blind(checked, errors)
    return 0


if __name__ == "__main__":
    sys.exit(main())
