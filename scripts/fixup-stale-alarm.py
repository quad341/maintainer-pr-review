#!/usr/bin/env python3
"""fixup-stale-alarm — alarm when a published fix-merge review's promised
fixup goes stale (gm-qgc5yg, follow-up to gm-dfvz4j).

WHY THIS EXISTS
    gm-dfvz4j's fix_pending() gate stops publish-review.sh from ever claiming
    "ready to merge" when a fix-merge/cherry-pick run's fix-executor never
    recorded a pushed commit — but that gate is purely reactive within a
    single run. If a review publishes with fix_pending=true and no later run
    ever re-publishes with the fix applied, nothing notices the PR sits
    indefinitely with its promised commit never delivered. This let
    gastownhall/gascity#5010 sit 11 days; three more live instances (#5341,
    #5614, #3181) prompted this sweep. publish-review.sh now writes a durable
    per-PR marker (fixup-pending.json, via hold-notice-lib.sh's
    mpr_fixup_pending_* functions) every time it publishes fix-merge/
    cherry-pick with the fix still unpushed; this script is the periodic
    sweep that watches those markers and alarms once one goes stale.

MARKER LOCATION AND SHAPE
    <artifact_root>/<owner>-<repo>/pr-<N>/fixup-pending.json, written by
    mpr_fixup_pending_set (hold-notice-lib.sh). Read directly here — same
    cross-language convention order-review-queue.py already uses for
    arch-hold.json — rather than shelling out to the bash library:
        {pending, repo, pr_number, head_sha, category,
         first_flagged_ts, last_seen_ts, alarmed_at}
    Episode identity is (repo, pr_number, head_sha): a new head means the OLD
    promised fixup target is gone and a fresh promise took its place, so
    publish-review.sh resets first_flagged_ts/alarmed_at when head_sha
    changes. That reset is also what makes "re-arm after clearing" free here
    — a fresh episode always starts with alarmed_at="".

TWO INDEPENDENT SELF-CLEAR CHECKS, CHEAPEST FIRST
    A marker must never become a permanent false-positive generator (part c
    of gm-qgc5yg). Two ground truths can make one stale, checked in order:
      1. fix_applied() — a purely local scan of this PR's own run
         directories for any fix-executor.json with status=="applied" and a
         real commit. Zero network cost, so it runs BEFORE the upstream
         check (the bead's own posted design sketch, gm-qgc5yg notes, listed
         upstream first; swapping the order here is a pure efficiency
         improvement with identical externally-observed behavior — both
         checks converge on "clear, no alarm" — and it means a PR whose fix
         already landed doesn't burn a gh api call it doesn't need). This
         also self-heals a crash window where fix-executor recorded success
         but publish-review.sh died before clearing the marker itself.
      2. upstream_state() — one gh api call, only reached if (1) found
         nothing. Not open (closed/merged/superseded) clears with no alarm,
         same as obe-hold-sweep.py's own resolved-PR handling. A failed
         lookup skips this marker for this run (fail-closed, retried next
         run) rather than guessing.

ALARM: ONCE PER STALE EPISODE, MIRRORING gm-vi6tow's LOOP-GUARD SHAPE
    Below the 48h threshold: quiet, no write. At/above it: mail mayor once,
    then stamp alarmed_at onto the marker so the same episode never
    re-alarms. Clearing (either self-clear check) deletes the marker
    entirely; a later fresh episode (new marker, or same file with a new
    head_sha) starts with alarmed_at="" again, so it will independently
    alarm again once IT goes stale — "re-arms after clearing" needs no
    special-case code.

WHAT IT NEVER DOES
    Never mails mayor on an ordinary clear (fix landed, or PR resolved) —
    same operator ruling this pack's other sweeps already follow (gm-cu1ig8:
    "I want the triager to raise nothing to you ... when something goes
    wrong I guess"). The one exception is maybe_alert_blind: every upstream
    lookup failing in one run reads as GitHub itself being unreachable, not
    as every flagged PR coincidentally being unresolvable — ported from
    obe-hold-sweep.py verbatim.

Usage:
    fixup-stale-alarm.py                             # normal run
    MPR_FIXUP_ALARM_DRY_RUN=1 fixup-stale-alarm.py   # log only, no writes/mail

Env:
    GC_CITY_ROOT              — city directory (default: cwd)
    ARTIFACT_ROOT             — same default + resolution as run-pr.sh /
                                order-review-queue.py (default:
                                <city>/.gc/maintainer-pr-review)
    MPR_FIXUP_ALARM_DRY_RUN=1 — log only, no marker writes / mayor mail
"""
from __future__ import annotations

import datetime as dt
import json
import os
import subprocess
import sys
from pathlib import Path

CITY = Path(os.environ.get("GC_CITY_ROOT", os.getcwd()))

# Mirrors run-pr.sh's / order-review-queue.py's ARTIFACT_ROOT resolution
# (default .gc/maintainer-pr-review, CWD-relative; every automated spawn
# shares cwd=CITY).
ARTIFACT_ROOT = Path(os.environ.get("ARTIFACT_ROOT", "")) if os.environ.get(
    "ARTIFACT_ROOT"
) else CITY / ".gc" / "maintainer-pr-review"
if not ARTIFACT_ROOT.is_absolute():
    ARTIFACT_ROOT = CITY / ARTIFACT_ROOT

STATE_DIR = CITY / ".gc" / "state" / "mpr-fixup-stale-sweep"
BLIND_STATE_PATH = STATE_DIR / "blind-alert.json"
BLIND_ALERT_COOLDOWN = dt.timedelta(hours=24)
STALE_THRESHOLD = dt.timedelta(hours=48)
DRY_RUN = os.environ.get("MPR_FIXUP_ALARM_DRY_RUN") == "1"


def _ts(raw: str | None) -> float:
    """Epoch seconds for a marker's ISO-8601 UTC timestamp; 0.0 (maximally
    stale) if absent/unparseable — same fallback convention as
    stale-pr-triage.py/order-review-queue.py's own _ts/_parse_gh_ts."""
    raw = (raw or "").strip()
    if not raw:
        return 0.0
    try:
        return dt.datetime.strptime(raw, "%Y-%m-%dT%H:%M:%SZ").replace(
            tzinfo=dt.timezone.utc).timestamp()
    except Exception:
        return 0.0


def fixup_markers() -> list[Path]:
    """Every fixup-pending.json under ARTIFACT_ROOT, oldest-path-sorted only
    for stable/deterministic output — no meaning beyond that."""
    if not ARTIFACT_ROOT.is_dir():
        return []
    return sorted(ARTIFACT_ROOT.glob("*/pr-*/fixup-pending.json"))


def read_marker(path: Path) -> dict | None:
    """None on any read/parse failure — caller must skip, not crash."""
    try:
        data = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return None
    return data if isinstance(data, dict) else None


def fix_applied(pr_dir: Path) -> bool:
    """True iff any of this PR's run directories recorded a verifiably
    pushed fix (fix-executor.json status=="applied" with a non-empty
    commit), regardless of which head it was applied at. Deliberately NOT
    gated on the CURRENT head matching (unlike order-review-queue.py's
    adoptable_run_for, which answers a different question — "which run is
    adoptable for reviewing the current head") — this just asks "has a fix
    EVER landed for this PR," which is exactly what should retire an
    outstanding-fixup marker regardless of what happened to the head since.
    A single corrupt fix-executor.json is skipped, not fatal to the scan.
    """
    runs_dir = pr_dir / "runs"
    if not runs_dir.is_dir():
        return False
    for run_dir in runs_dir.iterdir():
        if run_dir.name == "latest" or not run_dir.is_dir():
            continue
        fx = run_dir / "fix-executor.json"
        if not fx.is_file():
            continue
        try:
            data = json.loads(fx.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        if isinstance(data, dict) and data.get("status") == "applied" and data.get("commit"):
            return True
    return False


def upstream_state(repo: str, number: str) -> dict | None:
    """One gh api call. None on any error — caller must fail closed (skip,
    retry next run), never guess at upstream state. Duplicated from
    obe-hold-sweep.py's helper of the same name/contract rather than shared,
    matching this pack's standalone-script convention."""
    out = subprocess.run(
        ["gh", "api", f"repos/{repo}/issues/{number}",
         "--jq", '{state, merged: (.pull_request.merged_at != null)}'],
        capture_output=True, text=True, check=False,
    )
    if out.returncode != 0:
        sys.stderr.write(f"[fixup-stale-alarm] gh api {repo}#{number} failed: {out.stderr.strip()}\n")
        return None
    try:
        return json.loads(out.stdout)
    except json.JSONDecodeError:
        sys.stderr.write(f"[fixup-stale-alarm] gh api {repo}#{number}: unparseable JSON\n")
        return None


def clear_marker(path: Path) -> None:
    if DRY_RUN:
        sys.stderr.write(f"[fixup-stale-alarm] DRY: would clear {path}\n")
        return
    try:
        path.unlink(missing_ok=True)
    except OSError as exc:
        sys.stderr.write(f"[fixup-stale-alarm] failed to clear {path}: {exc}\n")


def stamp_alarmed(path: Path, marker: dict) -> None:
    """Atomic write (tmp + os.replace), mirroring mpr_fixup_pending_set's
    tmp+mv idiom on the bash side. Best-effort: a failed stamp means the next
    sweep may re-mail for the same episode, which is a nuisance, not a
    correctness problem (never worse than the pre-gm-qgc5yg silence)."""
    if DRY_RUN:
        sys.stderr.write(f"[fixup-stale-alarm] DRY: would stamp alarmed_at on {path}\n")
        return
    updated = dict(marker)
    updated["alarmed_at"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    tmp = path.with_suffix(path.suffix + f".tmp.{os.getpid()}")
    try:
        tmp.write_text(json.dumps(updated))
        os.replace(tmp, path)
    except OSError as exc:
        sys.stderr.write(f"[fixup-stale-alarm] failed to stamp alarmed_at on {path}: {exc}\n")
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass


def alarm(repo: str, number: str, head_sha: str, category: str, age: dt.timedelta) -> None:
    hours = age.total_seconds() / 3600
    subject = f"fixup-stale-alarm: {repo}#{number} fixup still unpushed after {hours:.0f}h"
    body = (
        f"{repo}#{number} was published as a {category} review with no "
        f"pushed fix (fix_pending, gm-dfvz4j) and has had an outstanding "
        f"fixup-pending marker for {hours:.0f}h (threshold "
        f"{STALE_THRESHOLD.total_seconds() / 3600:.0f}h) with no applied "
        f"fix-executor run found and the PR still open upstream. Promised "
        f"head: {head_sha or '(unknown)'}. This is the gm-qgc5yg sweep "
        f"(follow-up to gm-dfvz4j, which stopped a single run from claiming "
        f"ready-to-merge here but could not by itself notice the PR then "
        f"sitting indefinitely — see gastownhall/gascity#5010, #5341, "
        f"#5614, #3181). One mail per stale episode; will not repeat for "
        f"this same head unless the marker clears and a fresh episode later "
        f"goes stale too."
    )
    if DRY_RUN:
        sys.stderr.write(f"[fixup-stale-alarm] DRY: would mail mayor: {subject}\n")
        return
    subprocess.run(
        ["gc", "mail", "send", "mayor", "-s", subject, "-m", body],
        capture_output=True, text=True, check=False,
    )


def maybe_alert_blind(checked: int, errors: int) -> None:
    """Every gh lookup failing this run looks like GitHub itself is
    unreachable, not that every flagged PR coincidentally can't be resolved.
    Say so — but at most once per cooldown window (gm-cu1ig8: no mail on
    ordinary outcomes; this is the one exception). Ported from
    obe-hold-sweep.py's helper of the same name/contract."""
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
         "-s", "fixup-stale-alarm: blind this run",
         "-m",
         f"All {checked} gh api lookup(s) failed this run — GitHub looks "
         f"unreachable (rate limit, auth, or network), not just a few bad "
         f"repos. No markers were cleared or alarmed on based on upstream "
         f"state this run; this is a report, not an error the sweep can "
         f"fix. Will retry next run; this alert repeats at most once per "
         f"{BLIND_ALERT_COOLDOWN} until a run succeeds."],
        capture_output=True, text=True, check=False,
    )
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    BLIND_STATE_PATH.write_text(json.dumps({"alerted_at": now.isoformat()}))


def main() -> int:
    markers = fixup_markers()
    corrupt = 0
    cleared_applied = 0
    cleared_closed = 0
    fresh = 0
    already_alarmed = 0
    alarmed = 0
    checked = 0
    errors = 0

    for path in markers:
        marker = read_marker(path)
        if marker is None:
            corrupt += 1
            sys.stderr.write(f"[fixup-stale-alarm] unreadable/corrupt marker: {path}\n")
            continue

        repo = str(marker.get("repo", ""))
        number = str(marker.get("pr_number", ""))
        head_sha = str(marker.get("head_sha", ""))
        category = str(marker.get("category", ""))
        pr_dir = path.parent

        if fix_applied(pr_dir):
            clear_marker(path)
            cleared_applied += 1
            continue

        if not repo or not number:
            # Structurally incomplete marker (pre-dates this field shape, or
            # hand-edited) — cannot check upstream state without a PR ref.
            # Treated as corrupt rather than guessed at.
            corrupt += 1
            sys.stderr.write(f"[fixup-stale-alarm] marker missing repo/pr_number: {path}\n")
            continue

        checked += 1
        upstream = upstream_state(repo, number)
        if upstream is None:
            errors += 1
            continue
        if upstream.get("state") != "open":
            clear_marker(path)
            cleared_closed += 1
            continue

        age = dt.datetime.now(dt.timezone.utc) - dt.datetime.fromtimestamp(
            _ts(marker.get("first_flagged_ts")), tz=dt.timezone.utc)
        if age < STALE_THRESHOLD:
            fresh += 1
            continue
        if marker.get("alarmed_at"):
            already_alarmed += 1
            continue

        alarm(repo, number, head_sha, category, age)
        stamp_alarmed(path, marker)
        alarmed += 1

    sys.stderr.write(
        f"[fixup-stale-alarm] markers={len(markers)} corrupt={corrupt} "
        f"cleared_applied={cleared_applied} cleared_closed={cleared_closed} "
        f"fresh={fresh} already_alarmed={already_alarmed} alarmed={alarmed} "
        f"checked={checked} errors={errors}\n"
    )

    # No mayor mail on ordinary clears/fresh markers — see module docstring.
    maybe_alert_blind(checked, errors)
    return 0


if __name__ == "__main__":
    sys.exit(main())
