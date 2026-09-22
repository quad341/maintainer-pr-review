#!/usr/bin/env python3
"""mayor-hold-digest — weekly mail of mayor's own hold rulings (gm-n5tp9p piece 3).

WHY THIS EXISTS
    Operator, 2026-09-01, closing out the mayor-hold-rubric piece: "Every
    mayor ruling gets a PR comment naming the disposition and a closed
    triage bead with work record. Weekly digest mail to operator listing
    rulings (auditability; trust ladder)." Piece 3
    (docs/mayor-hold-rubric.md) is what lets mayor rule on a hold alone
    instead of relaying every one to the operator; this digest is the
    accountability half of that trade — the operator sees what mayor
    decided without having to watch the queue in real time.

WHAT COUNTS AS "A RULING" HERE (a disclosed limitation, not a hidden one)
    Beads carry no `closed_by` field — bd's own schema doesn't record who
    closed a bead, only `close_reason` and `closed_at`. So this cannot
    cryptographically prove "mayor personally decided this." What it CAN
    do: list every `mpr-hold-triage` bead closed in the window whose
    `close_reason` was NOT written by scripts/obe-hold-sweep.py (piece 2) —
    that script's closes always start with the literal prefix "OBE:", the
    one automated close path in this flow. Excluding that prefix is exactly
    the operational definition of "a ruling" that the available data
    supports, and matches how the rubric doc itself distinguishes the two
    (docs/mayor-hold-rubric.md, "Weekly digest" section).

SCOPE: same candidate universe as obe-hold-sweep.py, status=closed instead
    of open. Both the `mpr-hold-triage` label and the legacy
    `mpr: <owner>/<repo>#<n> ...` title shape are queried and de-duped by
    id, for the same reason obe-hold-sweep.py does it: a bead can carry
    both, and the legacy tail (filed before mpr.* metadata existed) only
    has the title to go on.

WHAT IT NEVER DOES
    Never mails on a quiet week: zero non-OBE closes in the window means no
    mail at all, the same convention scripts/stale-triage-report.py already
    uses for its own zero-delta case. A digest that always fires, empty or
    not, is exactly the "dead holds bury live ones" problem gm-n5tp9p opened
    with, one level up — a standing weekly mail nobody reads because it is
    usually empty is worse than no mail.

Usage:
    mayor-hold-digest.py                          # normal run

Env:
    MPR_HOLD_DIGEST_DAYS=7   — window size in days (default 7)
"""
from __future__ import annotations

import datetime as dt
import json
import os
import re
import subprocess
import sys

HOLD_LABEL = "mpr-hold-triage"
OBE_PREFIX = "OBE:"
# Same anchor as obe-hold-sweep.py's TITLE_RE — see that module's docstring
# for why it is safe against the one non-conforming "MPR: ..." outlier bead.
TITLE_RE = re.compile(r"^mpr: ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#(\d+)")


def closed_hold_candidates() -> list[dict]:
    """Every closed bead that looks like an mpr hold: the label OR the
    legacy title shape. De-duped by id — see obe-hold-sweep.py's
    hold_candidates() for why a bead can appear in both queries."""
    seen: dict[str, dict] = {}
    for extra in (["--label", HOLD_LABEL], ["--title-contains", "mpr: "]):
        out = subprocess.run(
            ["bd", "list", "--status", "closed", "--limit", "0", "--json", *extra],
            capture_output=True, text=True, check=False,
        )
        if out.returncode != 0:
            sys.stderr.write(f"[mayor-hold-digest] bd list {extra}: {out.stderr.strip()}\n")
            continue
        try:
            beads = json.loads(out.stdout) or []
        except json.JSONDecodeError:
            sys.stderr.write(f"[mayor-hold-digest] bd list {extra}: unparseable JSON\n")
            continue
        for b in beads:
            if b.get("id"):
                seen[b["id"]] = b
    return list(seen.values())


def pr_link(bead: dict) -> str | None:
    """Best-effort PR URL: metadata first, legacy title regex fallback.
    None (not a placeholder) when neither resolves — the bead is still
    listed in the digest, just without a link."""
    meta = bead.get("metadata") or {}
    repo, number = meta.get("mpr.repo"), meta.get("mpr.pr_number")
    if not (repo and number):
        m = TITLE_RE.match(bead.get("title", ""))
        if m:
            repo, number = m.group(1), m.group(2)
    return f"https://github.com/{repo}/pull/{number}" if repo and number else None


def parse_closed_at(bead: dict) -> dt.datetime | None:
    raw = bead.get("closed_at")
    if not raw:
        return None
    try:
        return dt.datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except ValueError:
        return None


def is_ruling(bead: dict) -> bool:
    """Closed, and not one of obe-hold-sweep.py's own automated closes."""
    reason = bead.get("close_reason") or ""
    return not reason.startswith(OBE_PREFIX)


def format_entry(bead: dict) -> str:
    lines = [f"{bead['id']} — {bead.get('title', '(no title)')}"]
    link = pr_link(bead)
    if link:
        lines.append(f"  PR:     {link}")
    closed_at = bead.get("closed_at", "unknown")
    lines.append(f"  Closed: {closed_at}")
    reason = (bead.get("close_reason") or "").strip()
    if reason:
        lines.append(f"  Ruling: {reason}")
    return "\n".join(lines)


def main() -> int:
    days = int(os.environ.get("MPR_HOLD_DIGEST_DAYS", "7") or "7")
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days)

    beads = closed_hold_candidates()
    in_window = []
    for bead in beads:
        closed_at = parse_closed_at(bead)
        if closed_at is None or closed_at < cutoff:
            continue
        if not is_ruling(bead):
            continue
        in_window.append((closed_at, bead))
    in_window.sort(key=lambda pair: pair[0])

    if not in_window:
        print(f"mayor-hold-digest: no rulings in the last {days}d, staying quiet")
        return 0

    subject = f"mayor-hold-digest: {len(in_window)} ruling(s) in the last {days}d"
    body = (
        f"{len(in_window)} mpr-hold-triage bead(s) closed in the last {days} "
        f"day(s), excluding scripts/obe-hold-sweep.py's automated OBE closes "
        f"(gm-n5tp9p piece 3 — see docs/mayor-hold-rubric.md).\n\n"
        + "\n\n".join(format_entry(bead) for _, bead in in_window)
    )
    send = subprocess.run(
        ["gc", "mail", "send", "mayor", "-s", subject, "-m", body],
        capture_output=True, text=True, check=False,
    )
    if send.returncode != 0:
        sys.stderr.write(
            f"[mayor-hold-digest] WARNING mail delivery FAILED: {send.stderr.strip()[:300]}\n"
        )
    print(f"mayor-hold-digest: {len(in_window)} ruling(s) reported")
    return 0


if __name__ == "__main__":
    sys.exit(main())
