#!/usr/bin/env python3
"""
Queue-driven order adapter for maintainer-pr-review.

This runs the maintainer PR workflow directly from an exec order, without a
mayor/bead hop. It watches GitHub for open non-draft PRs on maintained repos
and invokes `gc maintainer-pr-review run-pr` for the first queued head SHA
that has not already been processed.

PR scope is gated by AUTHOR, not by label. The previous `status/needs-review-auto`
label gate was retired 2026-05-15 because the label was only being applied
manually by one contributor (reese-holt) to his own PRs — it never functioned
as a maintained queue signal.

Author scope (gm-y06y6i0, 2026-05-19): the historical AUTHOR ALLOWLIST
(`MAINTAINER_PR_REVIEW_AUTHORS`, hard-coded set of 3) is retired. mpr now
reviews every non-bot, non-draft PR on a maintained repo by default. The
only override is `MAINTAINER_PR_REVIEW_DENY` (comma-separated GitHub logins)
which opts specific authors OUT of the queue — a denied author's PR never
enters the review pipeline. Default deny is `Octocat` (operator-set,
2026-05-19); set MAINTAINER_PR_REVIEW_DENY to add or replace.

See gm-y06y6i0 for the rationale (81% publish rate on gascity over ~91 PRs,
reviews are specific/appreciative/architecturally thoughtful).
"""

from __future__ import annotations

import argparse
import atexit
import contextlib
import fcntl
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path


CITY = Path(os.environ.get("GC_CITY_ROOT", os.getcwd()))
STATE_DIR = CITY / ".gc" / "state" / "maintainer-pr-review"

# This adapter IS the autonomous review queue. Export a marker so run-pr's
# caller-authority gate (commands/run-pr.sh, operator directive 2026-06-16)
# recognizes the run-pr children we spawn as queue-driven (allowed) — distinct
# from a rig agent invoking mpr by hand, which is refused. mpr = mayor/queue only.
os.environ["GC_MPR_QUEUE_RUN"] = "1"

# Issue cross-reference step (gm-tkpor.7): the AUTONOMOUS queue ships in SHADOW —
# it deep-confirms candidates and records eval beads (label mpr-issue-ref, parent
# gm-tkpor) but does NOT post the "Related to #N" block to contributor PRs
# unattended, so the operator can review match quality before the queue writes
# live. The ORDER (orders/maintainer-pr-review-queue.toml) sets this explicitly on
# its exec line and is the authoritative knob — flip it to `write` THERE to go
# live. This setdefault is only the belt-and-suspenders fallback for a DIRECT run
# of this script outside the order: it fills the value when the env is unset, and
# the order's explicit value always wins (setdefault never overrides it). A human
# running `run-pr` / `issue-xref` by hand defaults to write regardless — this
# shadow default is the queue path only.
os.environ.setdefault("GC_MPR_ISSUE_XREF_MODE", "shadow")

STATE_FILE = STATE_DIR / "order-queue-state.json"
DENIED_PRS_FILE = STATE_DIR / "denied-prs.txt"
# gm-ub41r0: two DIFFERENT locks, deliberately not one. STATE_LOCK_FILE guards
# only the reload-merge-write critical section inside save_state() itself —
# held for milliseconds, taken by every process (a tick, a --release-hold, a
# --recover) potentially many times over its life. TICK_LOCK_FILE guards an
# entire real tick's dispatch work — held for as long as process_one's
# subprocess runs (measured 1-1.7 hours) — taken ONCE, only by a plain
# no-flag invocation. Sharing one lock between them would make a
# --release-hold block for the full length of a running tick, which is
# exactly the workflow (clear a hold WHILE a tick runs) this fix exists to
# keep working.
STATE_LOCK_FILE = STATE_DIR / "order-queue-state.lock"
TICK_LOCK_FILE = STATE_DIR / "order-queue-tick.lock"
# OakfernStudios/OFClient is deliberately ABSENT (operator, 2026-08-05).
# It is in DENY_REPOS (repo-policy.py) since 2026-07-14, so gm-7ro78's scope
# filter dropped it every cycle — correctly, but it announced the drop on
# stderr ("dropping denied repos from scope: ...") on EVERY queue run, forever,
# for a repo that is permanently off-limits. That recurring line reads as a
# fault and kept getting reported as a bug. A permanent deny should never enter
# scope in the first place, so it is removed here rather than dropped later.
# DENY_REPOS remains the hard backstop for an explicit --repo invocation; this
# only stops the queue from enumerating it. Re-add here if mpr is ever
# un-paused on OFClient — removing it from DENY_REPOS alone would NOT put it
# back in the queue's default scope.
DEFAULT_REPOS = "gastownhall/gascity,quad341/driftpad"
# Author denylist — a denied author's PR never enters the review pipeline.
#   - Octocat: operator-set 2026-05-19.
#   - devondocs: operator-set 2026-06-08 — characteristically detailed docs changes,
#     which need human judgment over autonomous fix-merge.
#   - quillhaven: operator-set 2026-06-08.
# (thornbury-oss was briefly denied 2026-06-07 after #3055; removed 2026-06-08 —
#  the arch-significance hold-gate handles that class regardless of author.)
DEFAULT_DENY = "Octocat,devondocs,quillhaven"
DEFAULT_LABEL = "status/needs-review-auto"
REPO_POLICY_PATH = Path(__file__).resolve().parent / "repo-policy.py"

# run-pr.sh exits this when another run-pr is already in flight for the same PR
# (per-PR flock in scripts/run-lock-lib.sh, gm-68f0gw). It is neither a failure
# nor a completed review: the WINNING run owns this PR's outcome, so we leave
# this PR's state completely untouched (no dead-letter, no processed marker) and
# report a clean order tick. Keep this in sync with the `exit` in run-pr.sh's
# duplicate-run guard. EX_TEMPFAIL (sysexits.h) — "try again later".
SKIP_DUPLICATE_RUN = 75

# run-pr.sh exits this when it refuses a draft PR before intake (gm-5o725f,
# operator ruling 2026-09-12: "we should not be reviewing drafts in general").
# pr_in_scope() below already excludes drafts from queued_prs(), so this can
# only fire on a narrow TOCTOU race (ready when fetched, drafted before run-pr
# re-checks a moment later) — never a defect of the PR or of us. Same
# treatment as SKIP_DUPLICATE_RUN: leave state untouched, no dead-letter. Keep
# in sync with the `exit 14` in run-pr.sh's draft gate.
SKIP_DRAFT_PR = 14

# Failure backoff + dead-letter (gm-ck1a6n). Before this, process_one returned
# the run-pr exit code on ANY failure WITHOUT recording state, so first_due_pr
# kept returning the same PR every cycle (PR #1655 looped 21x, ~every 33 min,
# with no decision and no artifact). Now a failed run-pr attempt records
# attempt_count + last_attempt_ts against the current head; first_due_pr skips
# the PR until an exponential backoff window elapses, and after
# MAX_FAIL_ATTEMPTS consecutive failures on the same head it is dead-lettered
# (never re-picked until the head SHA changes). A new head resets everything —
# a contributor force-push is always retried immediately. These are overridable
# for tests via the MPR_QUEUE_* env vars.
MAX_FAIL_ATTEMPTS = int(os.environ.get("MPR_QUEUE_MAX_FAIL_ATTEMPTS", "5"))

# ---------------- failure CAUSE (INCIDENT 2026-08-22 §7/§10) ----------------
#
# MAX_FAIL_ATTEMPTS above counts attempts and knows nothing about WHY they
# failed. That is how gastownhall/gascity#4878 — MERGEABLE, no conflicts, no
# failing checks — was permanently ejected on 2026-08-23: five attempts, every
# one of which failed because OUR OWN capacity was down.
#
#     claude: [model-router] all accounts at weight 0 (rate-limited)   OURS
#     codex:  input_too_large                                       partly ours
#     qwen:   400 from our local server at 127.0.0.1:8080           OURS
#
# A dead-letter is a statement about a PULL REQUEST. When every signal we have
# is a statement about US, we have learned nothing about the PR and must not
# make one. The operator ruling in §7 is the rule encoded here: if ANY leg
# failed for a reason of ours, the whole attempt is upstream_capacity and is
# NOT terminal — it backs off and retries when capacity returns.
CAUSE_CAPACITY = "upstream_capacity"
CAUSE_TOO_LARGE = "too_large"
CAUSE_UNKNOWN = "unknown"
# gm-vz8mfa: an intake-only stub is not a mystery to classify the way a crash
# is — we already know exactly why it isn't a verdict — so this is a fixed
# cause, never derived from classify_failure_cause's stderr sniffing.
CAUSE_INTAKE_ONLY_STUB = "intake_only_stub"
# gm-fd2pxd: a PR GitHub itself reports as CONFLICTING has no computable
# diff-against-base to review — no verdict was possible, and no amount of
# retrying changes that until the contributor rebases. That is a statement
# about the PR's mergeable state, not about review quality, so like
# CAUSE_CAPACITY it gets the §7 exemption from dead-lettering (see
# record_failed_attempt) instead of burning 5 attempts into an unknown
# dead-letter. See the ground-truth check at the top of
# classify_failure_cause() below.
CAUSE_CONFLICTING = "conflicting"
# gm-42792w: not a real failure at all — release_queue_entry stamps this onto
# the retryable entry it constructs when a human-hold or arch-hold clears, so
# the attempt_count/backoff bookkeeping that entry needs (to survive
# reconcile_out_of_band's re-adoption on an unchanged head — see that
# function's rewritten docstring below) doesn't masquerade as an unexplained
# crash if anything reads the entry before the next real run-pr attempt
# overwrites it. Like CAUSE_INTAKE_ONLY_STUB, fixed and never derived from
# classify_failure_cause's stderr sniffing.
CAUSE_HOLD_RELEASED = "hold_released"

# gm-wim28o: an order-level kill (the whole process tree, including THIS
# process, taken down by the order supervisor's own timeout) takes process_one
# down at the same instant as the subprocess.run call below — no return, no
# exception, no finally, nothing left to record the attempt from inside that
# same call. Discovered retroactively instead: an in_flight_since marker
# (stamped just before subprocess.run, see process_one) that is still sitting
# on the entry the NEXT time process_one is entered for the same pr_key AND
# the same head is proof the previous attempt never returned. Like
# CAUSE_HOLD_RELEASED, fixed and never derived from classify_failure_cause's
# stderr sniffing — there is no stderr, because nothing ever exited.
CAUSE_INTERRUPTED = "interrupted"

# gm-8zz8qa: a human-hold whose reason is run-pr.sh's own
# mpr_fx_infra_hold_reason() "infra-failure: ..." text — the fix-executor died
# clone_failed/model_failed (e.g. an empty model response), was already
# retried once in-process (gm-x6r19t), and still died the same way. That hold
# is real and correctly filed (escalate_to_human_hold's mayor mail + triage
# bead + hold-notice + merge-block all still fire, unchanged) but recording it
# as "processed" — first_due_pr's terminal state — strands the PR: only an
# explicit `clear-hold` would ever re-queue it, for what is often a transient
# provider hiccup that would clear on its own. Unlike CAUSE_CAPACITY this gets
# NO dead-letter exemption: mpr_fx_infra_hold_reason's clone_failed/
# model_failed check is a status string, not CAUSE_CAPACITY's self-attributed
# provider regex, so it is not hard evidence the failure is entirely ours —
# gm-8zz8qa's own ask wants eventual dead-lettering if this PR keeps dying
# this way after backoff gives it several hours to clear.
CAUSE_FX_INFRA = "fx_infra_failure"

# gm-8a6h0t: a human-hold whose reason is push-denial-lib.sh's
# mpr_push_denial_hold_reason() "publish-retry: ..." text (its stale_lease
# and default/transient catch-all cases) — a maintainer fixup that was
# applied and verified, but whose push failed for a reason its own prose
# already diagnoses as retryable (the contributor moved the branch since our
# checkout, or a generic network/publish hiccup). Deliberately its own
# constant, not CAUSE_FX_INFRA: neither stale_lease nor a generic transient
# publish failure is "our own execution died" — reusing that cause would
# misdiagnose the dead-letter CAUSE column to a future reader even though the
# retry MECHANICS below are the same. Same no-exemption backoff/dead-letter
# treatment as CAUSE_FX_INFRA.
CAUSE_PUBLISH_RETRY = "publish_retry"

# gm-9hkg42: a specific sub-case of the infra-shaped hold above — the reason is
# push-denial-lib.sh's local_guard_blocked case, i.e. a maintainer fix that was
# APPLIED AND VERIFIED and only failed to push because the local
# push-ownership-guard couldn't reach bd/Dolt (not the fix-executor dying, and
# not a judgement on the fix). It shares CAUSE_FX_INFRA's retry/dead-letter
# treatment exactly — same no-exemption policy, same backoff — but is recorded
# under its own constant so the dead-letter listing (format_dead_letter_table's
# CAUSE column) and `bd list --label mpr-hold-recoverable` can tell "our
# execution died" apart from "a verified fix banked as a bundle nobody
# replayed" without a human re-reading the stored reason string.
CAUSE_PUSH_GUARD_INFRA = "push_guard_infra_failure"

# Kept deliberately in step with mpr_classify_intake_failure() in
# scripts/review-failure-lib.sh. Both read the same artifacts; the shell side
# gates SPEND (the negative cache) and this side gates TERMINALITY (the
# dead-letter). tests/test-dead-letter-cause.sh asserts they agree.
# FALSE POSITIVES ARE THE DANGEROUS DIRECTION HERE, so these patterns are
# deliberately narrow. A spurious upstream_capacity makes a PR permanently
# un-dead-letterable — it fails OPEN, forever, silently.
#
# The vector is real, not theoretical. codex's stderr contains the entire bundle
# it tried to send, i.e. the PR's own diff. Measured on gascity#3657: the string
# "503 Service Unavailable" matched out of a MARKDOWN TABLE in the PR
# documenting its own API error codes. A generic 5xx or a bare "rate limit"
# match is therefore a match on the CONTENT UNDER REVIEW, not on our health —
# and a PR about rate limiting would classify its own review failure as our
# outage.
#
# So: no generic 5xx, no bare "429", no bare "rate limit". Only wordings a
# provider or our own router emits about itself.
_CAPACITY_RE = re.compile(
    r"all accounts at weight 0"
    r"|hit your (weekly|usage|\d+-hour) limit"
    r"|usage limit reached"
    r"|quota (exceeded|exhausted)"
    r"|out of (credits|quota)"
    r"|429 Too Many Requests"
    r"|rate.?limited"
    r"|Bad Request for url: https?://(127\.0\.0\.1|localhost)"
    r"|Connection refused"
    r"|Failed to connect to (127\.0\.0\.1|localhost)",
    re.IGNORECASE,
)
_TOO_LARGE_RE = re.compile(
    r"input_too_large|Input exceeds the maximum length"
    r"|context_length_exceeded|prompt is too long|maximum context length",
    re.IGNORECASE,
)

# Read only the TAIL of each artifact, and keep it small. Two reasons, both
# measured: the provider states its reason on the LAST line (codex's 1.2MB
# stderr on #4878 ends with input_error_code), and everything before that is the
# bundle — the PR's own content — which is exactly what must not be scanned.
# 4KB comfortably covers a provider error block while excluding the payload.
_CAUSE_SCAN_BYTES = 4096


def _tail_bytes(path: Path, limit: int = _CAUSE_SCAN_BYTES) -> str:
    try:
        size = path.stat().st_size
        with path.open("rb") as fh:
            if size > limit:
                fh.seek(size - limit)
            return fh.read(limit).decode("utf-8", "replace")
    except OSError:
        return ""


def newest_run_dir_for(repo: str, number: int | str) -> Path | None:
    """Newest run dir by LEXICAL sort, ignoring the `runs/latest` symlink.

    latest_run_dir_for() prefers that symlink on purpose, so it agrees with
    mpr_latest_run_dir() for the salvage path. It must not be used to classify a
    FAILURE: gm-2x4t4n is the live bug that the symlink is not always newest.
    Measured 2026-08-23 on #4878 — it resolved to a 08-22T04:17 run while
    08-23T02:01 and 08-23T10:37 both existed. Classifying from that would
    attribute a stale cause to a fresh failure.
    """
    if "/" not in repo:
        return None
    owner, name = repo.split("/", 1)
    runs = ARTIFACT_ROOT / f"{owner}-{name}" / f"pr-{number}" / "runs"
    if not runs.is_dir():
        return None
    names = sorted(
        (d.name for d in runs.iterdir() if d.is_dir() and d.name != "latest"),
        reverse=True,
    )
    return (runs / names[0]) if names else None


def classify_failure_cause(repo: str, number: int | str, stderr_tail: str = "") -> str:
    """upstream_capacity | too_large | conflicting | unknown for one failed attempt.

    Mergeable ground truth outranks everything else: checked first, before
    size ground truth or either regex ever runs — see the rationale below.
    Capacity wins over too_large in the regex scan below — see the precedence
    rationale above. Size ground truth outranks BOTH regexes: checked before
    either one ever runs.
    """
    run_dir = newest_run_dir_for(repo, number)
    # gm-fd2pxd: MERGEABLE GROUND TRUTH BEATS EVERYTHING BELOW. review-pr.sh
    # writes metadata.json early in every run — straight from `gh pr view
    # --json`, before intake or ensemble work starts — so .mergeable is on
    # disk whether this run finished, stubbed intake-only, or crashed
    # outright. A CONFLICTING PR has no computable diff-against-base to
    # review: that is not unknown and not too_large, it is a statement about
    # the PR's merge state that no attempt count or size measurement changes.
    # Takes precedence over size ground truth too — a PR that is both
    # conflicting and oversized is blocked on the rebase first; its size may
    # be entirely different once that lands, so calling it too_large here
    # would point the contributor at the wrong fix.
    if run_dir is not None:
        metadata = load_json_file(run_dir / "metadata.json")
        if metadata.get("mergeable") == "CONFLICTING":
            return CAUSE_CONFLICTING
    # ga-8kmwxs: SIZE GROUND TRUTH BEATS REGEX. review-pr.sh writes
    # size-stats.json on every run with the numbers it already computed
    # against its own ceilings (write_size_stats in review-pr.sh). If THIS
    # run's diff or assembled payload was at/over the ceiling review-pr.sh
    # applied, the failure is structurally too_large no matter what a
    # provider's error text says. This is what closes the ambiguity where the
    # LOCAL Qwen server's generic "Bad Request for url: http://127.0.0.1..."
    # (its rejection of an oversized request) matches _CAPACITY_RE below —
    # llama.cpp's local server never emits the polished
    # context_length_exceeded-style body _TOO_LARGE_RE looks for — which
    # would otherwise hand a structurally-unfixable PR the §7 CAUSE_CAPACITY
    # exemption and retry it forever. A pre-ga-8kmwxs run directory has no
    # size-stats.json; load_json_file degrades that to {}, every .get() below
    # is 0, and every ceiling comparison is False — falls through to the
    # regex scan unchanged.
    if run_dir is not None:
        stats = load_json_file(run_dir / "size-stats.json")
        diff_bytes = stats.get("diff_bytes") or 0
        diff_byte_ceiling = stats.get("diff_byte_ceiling") or 0
        diff_line_estimate = stats.get("diff_line_estimate") or 0
        diff_line_ceiling = stats.get("diff_line_ceiling") or 0
        intake_bytes = stats.get("intake_bytes") or 0
        payload_ceiling = stats.get("payload_ceiling") or 0
        if (
            (diff_byte_ceiling > 0 and diff_bytes >= diff_byte_ceiling)
            or (diff_line_ceiling > 0 and diff_line_estimate >= diff_line_ceiling)
            or (payload_ceiling > 0 and intake_bytes >= payload_ceiling)
        ):
            return CAUSE_TOO_LARGE

    blobs: list[str] = [stderr_tail or ""]
    if run_dir is not None:
        intake = run_dir / "intake"
        for leg in ("qwen", "claude", "codex"):
            blobs.append(_tail_bytes(intake / f"{leg}-review.md"))
            blobs.append(_tail_bytes(intake / f"{leg}-review.stderr.txt"))
        blobs.append(_tail_bytes(run_dir / "synthesis-output.md"))
    haystack = "\n".join(b for b in blobs if b)
    if not haystack:
        return CAUSE_UNKNOWN
    if _CAPACITY_RE.search(haystack):
        return CAUSE_CAPACITY
    if _TOO_LARGE_RE.search(haystack):
        return CAUSE_TOO_LARGE
    return CAUSE_UNKNOWN

# ---------------- open-PR fetch limit (gm-fkovj) ----------------
#
# Was a hardcoded 100. `gh pr list` returns the N MOST RECENT, so with 295 open
# PRs on gastownhall/gascity every PR below #4394 was invisible to the ENTIRE
# queue — pr_in_scope, the review-requested tier, the contributor-discussion
# tier, the re-derive tier, dead-lettering and stack detection all operate on
# whatever this returns. That is why contributor PRs sat untouched since May and
# nine of ten had gone CONFLICTING by the time anyone looked.
#
# The ordering is what made it permanent rather than merely slow: newest-first
# means the tail is unreachable on EVERY tick, not just the current one. No
# amount of patience would have drained it.
#
# gh pages internally, so a high limit is one call's worth of pagination, not
# N calls. Set well above any plausible open-PR count and warn on contact with
# the cap (see fetch_open_prs) so this can never go silent again.
OPEN_PR_FETCH_LIMIT = int(os.environ.get("MPR_OPEN_PR_FETCH_LIMIT", "2000"))

# ---------------- stale backlog gate (gm-fkovj part 2) ----------------
#
# Raising OPEN_PR_FETCH_LIMIT fixed the blind spot and introduced a NEW hazard:
# queued_prs sorts by PR NUMBER ASCENDING within a tier. While the fetch was
# capped at 100 the visible set started at #4394, so "lowest number" meant
# "oldest of the RECENT". With the full set visible it starts at #27 — so the
# general sweep would work through ~195 stale, mostly-CONFLICTING PRs BEFORE
# touching current work. Visibility inverted the priority order.
#
# Operator 2026-07-28: "the correct fix is not pagination but to add a separate
# job to cheaper triage and confirm old prs knowing they might not be valid at
# all. Separately we can almost promise they will need a merge/rebase."
#
# So: keep them VISIBLE (a cheap triage job must be able to enumerate them, and
# silent invisibility was the original bug) but keep them OUT of the expensive
# sweep, and COUNT AND LOG the exclusion so it can never go silent the way the
# --limit truncation did.
#
# A PR someone is actively waiting on is never stale-gated, whatever its age —
# an explicit review request or a live contributor conversation means a human is
# already blocked on us, which is exactly the starvation we are trying to avoid.
STALE_BACKLOG_DAYS = int(os.environ.get("MPR_STALE_BACKLOG_DAYS", "45"))


# How recent a contributor comment must be to count as a LIVE conversation
# rather than archaeology. See has_contributor_discussion.
DISCUSSION_RECENCY_DAYS = int(os.environ.get("MPR_DISCUSSION_RECENCY_DAYS", "30"))


def _parse_gh_ts(raw: str | None) -> float:
    """Epoch seconds for a GitHub ISO-8601 timestamp; 0.0 if absent/unparseable."""
    raw = (raw or "").strip()
    if not raw:
        return 0.0
    try:
        from datetime import datetime, timezone
        return datetime.strptime(raw, "%Y-%m-%dT%H:%M:%SZ").replace(
            tzinfo=timezone.utc).timestamp()
    except Exception:
        return 0.0


def last_contributor_comment_ts(pr: dict, maintainer: str) -> float:
    """Newest comment by a non-bot human who is not us; 0.0 if there is none.

    Deliberately excludes our own comments AND bots: the question this answers
    is "when did someone outside the maintainer side last engage", and counting
    our own review chatter would make every reviewed PR look alive.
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
        newest = max(newest, _parse_gh_ts(c.get("createdAt")))
    return newest


def is_stale_backlog_pr(pr: dict, now: float, maintainer: str = "") -> bool:
    """True when a PR belongs to cheap triage rather than the expensive sweep.

    DELIBERATELY IGNORES updatedAt. The first version of this gate keyed on it
    and eroded itself: applying our own `status/reviewing` label bumps
    updatedAt, so a PR swept ONCE looked fresh forever and could never be stale
    again. Measured on gascity#2600 — created 2026-05-25, CONFLICTING, last
    human comment 2026-07-19, no review that day, yet updatedAt was that day
    because mpr had just labelled it. The gate would have decayed silently
    every time the queue touched something.

    The two signals here are immune to our own writes:
      createdAt                  — never changes at all.
      last CONTRIBUTOR comment   — excludes us and bots by construction.

    Stale means BOTH: old enough, and nobody outside the maintainer side has
    said anything recently. Either one alone is wrong — an old PR with a reply
    last week is live, and a new PR with no comments is simply new.

    Missing/unparseable createdAt is NOT stale: failing toward the normal path
    keeps a metadata gap from silently hiding a live PR, which is the failure
    class this whole bead exists to remove.
    """
    if STALE_BACKLOG_DAYS <= 0:
        return False
    created = _parse_gh_ts(pr.get("createdAt"))
    if created <= 0:
        return False
    if (now - created) <= STALE_BACKLOG_DAYS * 86400:
        return False
    last = last_contributor_comment_ts(pr, maintainer)
    if last > 0 and (now - last) <= DISCUSSION_RECENCY_DAYS * 86400:
        return False
    return True
BACKOFF_BASE_SECONDS = int(os.environ.get("MPR_QUEUE_BACKOFF_BASE_SECONDS", "3600"))
BACKOFF_CAP_SECONDS = int(os.environ.get("MPR_QUEUE_BACKOFF_CAP_SECONDS", "86400"))

# Bounded stderr tail captured into a failed/dead-letter state entry (gm-au8o7).
# When run-pr "fails early" it leaves no run-dir, so last_returncode is the only
# breadcrumb — a bare exit code with nothing to root-cause from (exactly why the
# gm-3s36l7 dead-letters were unfixable after the fact). Keeping the last ~2KB of
# the failed run's stderr in state makes a dead-letter diagnosable on its own.
# Small enough to keep order-queue-state.json compact; overridable for tests.
STDERR_TAIL_BYTES = int(os.environ.get("MPR_QUEUE_STDERR_TAIL_BYTES", "2048"))

# ── ARCH-HOLD RE-DERIVE TIER (gm-ehl3j Finding C) ────────────────────────────
#
# WHY THIS EXISTS
#   There are TWO independent "do not re-look" caches in front of an arch-held
#   PR, and fixing only one leaves the PR stuck:
#     1. the arch-hold MARKER (arch-hold.json). Finding A versioned it, so a
#        marker held by a superseded gate now re-derives through the ensemble.
#     2. THIS dispatcher. first_due_pr skips any PR whose head is unchanged and
#        whose last_status is terminal. An arch-hold run exits 0 with a run dir,
#        so it records "processed" — terminal. Cache 2 sits strictly in FRONT of
#        cache 1, so Finding A alone changes nothing in production: measured
#        2026-07-25, 80 of the 82 open PRs carrying a stale M4-only marker were
#        terminal-never-re-picked. The gate fix could not reach a single one of
#        the PRs it was written for.
#   This tier is cache 2's version check — the same rule as Finding A, one layer
#   up: a terminal arch-hold whose stamped gate_version is not the gate we run
#   is due again, because the CURRENT gate may decide differently.
#
# WHY IT IS THE LOWEST TIER, NOT A RATE LIMIT
#   The mayor's concern was a migration spike starving ordinary work (notably
#   gascity#4628, the fix for the supervisor CPU burn, which had already been
#   deferred three times behind the global mpr concurrency cap of 2). A rate
#   limit would only bound that starvation; making re-derives strictly
#   lowest-priority removes it BY CONSTRUCTION — a re-derive is picked only on a
#   tick where NOTHING else is due, so it can never displace real work no matter
#   how the bound is tuned. The interval below is therefore not a starvation
#   guard; it is a quota on IDLE burn, so a quiet weekend cannot spend 82
#   ensemble runs back-to-back.
#
# ORDERING (mayor's "prefer open + mergeable first")
#   MERGEABLE (0) -> UNKNOWN (1) -> CONFLICTING (2), then repo/number for
#   determinism. UNKNOWN outranks CONFLICTING deliberately: GitHub computes
#   mergeability lazily, so UNKNOWN means "not computed yet", NOT "not
#   mergeable" — 24 of the 82 were UNKNOWN and penalising them as conflicts
#   would have back-of-the-queued PRs that are very likely fine.
#   Closed PRs cost nothing: queued_prs() only ever yields OPEN PRs, so the 131
#   stale markers sitting on closed/merged PRs are excluded for free and no
#   explicit state filter is needed.
#
# KNOBS
#   MPR_QUEUE_REDERIVE=0                     disable the tier entirely
#   MPR_QUEUE_REDERIVE_MIN_INTERVAL_SECONDS  min seconds between re-derive
#                                            dispatches (default 3600 = 1/hour;
#                                            drains ~82 PRs in ~3.5 idle days)
REDERIVE_ENABLED = os.environ.get("MPR_QUEUE_REDERIVE", "1") != "0"
REDERIVE_MIN_INTERVAL_SECONDS = int(
    os.environ.get("MPR_QUEUE_REDERIVE_MIN_INTERVAL_SECONDS", "3600")
)
# Mirrors run-pr.sh's ARTIFACT_ROOT resolution (default .gc/maintainer-pr-review,
# CWD-relative; every automated spawn shares cwd=CITY).
ARTIFACT_ROOT = Path(os.environ.get("ARTIFACT_ROOT", "")) if os.environ.get(
    "ARTIFACT_ROOT"
) else CITY / ".gc" / "maintainer-pr-review"
if not ARTIFACT_ROOT.is_absolute():
    ARTIFACT_ROOT = CITY / ARTIFACT_ROOT
# The gate logic whose content hash is stamped into every marker. Must stay the
# same file mpr_arch_gate_version() hashes in hold-notice-lib.sh — pinned by
# test-queue-rederive.sh's cross-language agreement case.
ARCH_GATE_LIB = Path(__file__).resolve().parent / "arch-hold-lib.sh"
# The MARKER CLASS RULE, shared with hold-notice-lib.sh's mpr_arch_hold_binding so
# the two languages cannot disagree about which holds are human-gated (gm-3ktt7).
# Pinned by test-arch-hold-class-lockstep.sh.
ARCH_CLASSES_FILE = Path(__file__).resolve().parent / "arch-hold-classes.env"

# ── CODEQL-HOLD RE-DERIVE (gm-ackexu) ────────────────────────────────────────
#
# The arch-hold tier above exists because a version fix one layer down could not
# reach the PRs it was written for — 80 of 82 were terminal-never-re-picked. The
# CodeQL veto is the SAME shape and never got the same treatment: a vetoed run
# exits 0 with a run dir, so it records "processed" (terminal), and the only
# re-entry tier needs an arch-hold marker a CodeQL-held PR never has. Measured
# 2026-08-19 on the live queue state: 17 open PRs carry a terminal entry whose
# run recorded a CodeQL veto, and nothing re-queues any of them.
#
# TWO CONDITIONS INVALIDATE A CODEQL HOLD, AND BOTH ARE NEEDED. gm-ackexu's spec
# offered them as alternatives ("either acceptable — the author should pick");
# measured against the live backlog, neither alone drains it:
#
#   the ALERTS were fixed/dismissed    9 of the 17   (condition-addressed)
#   the VETO RULE itself changed       8 of the 17   (version-stamped)
#
# The two sets are disjoint by construction — an alert that is still open cannot
# be cleared by the first test, and a rule that has not changed cannot be caught
# by the second — so implementing one leaves the other half trapped exactly as
# they are today. Both are cheap and share one filter, so this does both.
#
# The version stamp is SELF-LIMITING, which is what keeps it from being churn: a
# version change makes every recorded hold stale exactly once, each re-derive
# re-stamps at the current version, and the tier then goes quiet until the next
# change. It is one drain pass per version, not a continuous re-review.
#
# BOTH veto sources are hashed. The veto is split across two files —
# codeql-precheck.sh decides WHICH alerts count, review-pr.sh's guard decides
# WHETHER they veto — so a change to either can change the verdict, and
# ga-nlpq9q changed both. Hashing only one would leave the other's fixes inert,
# which is the precise failure this whole tier exists to prevent.
CODEQL_VETO_SOURCES = (
    Path(__file__).resolve().parent / "codeql-precheck.sh",
    Path(__file__).resolve().parent.parent / "commands" / "review-pr.sh",
)

# ── STUB-RESYNTH TIER (gm-vz8mfa) ────────────────────────────────────────────
#
# WHY THIS EXISTS
#   stack-review.sh's per-member loop can buy a member's intake and never reach
#   stack-wide synthesis for it (a blocked sibling, an incomplete cache, or
#   synthesis simply not yet invoked for the stack) and write that member's
#   review-decision.json with category "intake-only". Before this fix,
#   process_one recorded that as "processed" — the SAME shape of bug as the
#   gm-26ajk incomplete-run case just above process_one's fix for it, just with
#   a non-empty (so previously unguarded) category string. "processed" is
#   terminal on this head, so the queue never re-picked the PR: 118 open PRs
#   were found holding a paid intake with no verdict, permanently invisible.
#
# WHY IT IS THE LOWEST TIER (BELOW EVEN RE-DERIVE), NOT A RATE LIMIT
#   Same reasoning as the re-derive tier above, one notch further down: a stub
#   sitting on intake-only for days is not urgent enough to preempt a single PR
#   of real waiting review work, OR a re-derive of a mechanical hold that might
#   itself resolve a stack member. first_due_pr (ordinary due, then failed-retry,
#   then re-derive) is tried in full, on every tick, before this tier is even
#   consulted — so however this tier is tuned, it can never starve the tiers
#   above it.
#
# WHY A COUNT CAP, NOT re-derive's TIME-BASED RATE LIMIT
#   A re-derive dispatch is never free — it always re-runs the ensemble. A
#   stub-resynth dispatch reuses stack-review.sh's own per-member intake cache
#   whenever the member heads have not moved (the common case — the PR sat idle
#   BECAUSE synthesis, not intake, was what never ran), so several can complete
#   in one idle tick without re-buying intake. The mayor's spec asks for this
#   explicitly: cap it per tick so the backlog "drains at a bounded rate", not
#   "drains one PR per hour of idle time" — a count is the right knob for a
#   mostly-cache-hit operation; a clock is the right knob for one that never is.
#
# WHY EACH DISPATCH FORCES stack-review.sh's CACHE (GC_MPR_STACK_REVIEW_FORCE)
#   stack-review.sh's whole-stack synthesis result is cached by (members,
#   head_oids) alone. A resynthesis attempt changes neither — that is the whole
#   point, the PR is being retried BECAUSE nothing moved — so an unforced retry
#   would hit the cache and hand back the exact same stale stub, forever. See
#   process_one's `_stub_resynth` handling for the forcing mechanism itself.
#
# ORDERING
#   Oldest recorded run first (see stub_resynth_batch's docstring for what
#   "oldest" means absent a per-entry timestamp field) — the PRs that have been
#   sitting the longest drain first, mirroring the mayor's "oldest first"
#   wording in the spec.
#
# KNOBS
#   GC_MPR_STUB_RESYNTH_PER_TICK   max stub re-syntheses dispatched per script
#                                  invocation (default 3; 0 disables the tier)
STUB_RESYNTH_PER_TICK = int(os.environ.get("GC_MPR_STUB_RESYNTH_PER_TICK", "3"))

# Cached repo-policy module (loaded once via importlib — the filename has a
# hyphen so it can't be imported normally).
_REPO_POLICY_MODULE = None


def _repo_policy_module():
    global _REPO_POLICY_MODULE
    if _REPO_POLICY_MODULE is None:
        spec = importlib.util.spec_from_file_location(
            "mpr_repo_policy", REPO_POLICY_PATH
        )
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _REPO_POLICY_MODULE = module
    return _REPO_POLICY_MODULE


def is_maintained_repo(repo: str) -> bool:
    """Whether `repo` is one we maintain (is_maintained_repo=true in
    repo-policy.py). gm-ar1hboe: mpr does not review non-maintained repos
    at all — not even queue listing.

    Fails CLOSED: if the policy can't be loaded, treat the repo as
    non-maintained. Erring toward not-reviewing is the correct direction
    for this gate — better to skip than to review a repo we shouldn't.
    """
    try:
        return bool(_repo_policy_module().policy_for(repo).get("is_maintained_repo"))
    except Exception as exc:  # noqa: BLE001 — fail closed on any load error
        sys.stderr.write(
            f"order-review-queue: could not load repo policy for {repo!r} "
            f"({exc}); treating as non-maintained\n"
        )
        return False


def is_denied_repo(repo: str) -> bool:
    """Whether `repo` is on the hard DENY_REPOS list (repo-policy.py).

    gm-7ro78: maintained and denied are INDEPENDENT. OakfernStudios/OFClient
    is both — is_maintained_repo=True, is_denied_repo=True. Filtering scope on
    is_maintained_repo alone therefore let denied PRs into the queue, where
    run-pr.sh's hard entry gate refused each with exit 4 and the PR
    dead-lettered after 5 attempts. Every one of those spawns cost quota to
    reach a refusal that was knowable before the first.

    Fails CLOSED in the same direction as is_maintained_repo: if the policy
    can't be loaded, treat the repo as DENIED. For a scope filter, skipping too
    much is recoverable; reviewing a repo we are forbidden to touch is not.
    """
    try:
        return bool(_repo_policy_module().policy_for(repo).get("is_denied_repo"))
    except Exception as exc:  # noqa: BLE001 — fail closed on any load error
        sys.stderr.write(
            f"order-review-queue: could not load repo policy for {repo!r} "
            f"({exc}); treating as denied\n"
        )
        return True


def _stack_detection_mode(repo: str) -> str:
    """Per-repo stack-detection mode from repo-policy (gm-b2hf31).

    "base_ref" (default) groups by base->head ref chains only. "dotted_branch"
    ALSO reconstructs stacks flattened onto the default branch via positional
    branch naming "<root>.<N>" — needed for authors (quad341 on gascity) whose
    stacks all carry base=main.

    Fails SAFE to "base_ref": an unloadable policy or an unrecognized value
    degrades to the historical base->head-only behavior. Unlike
    is_maintained_repo this never blocks work — dotted detection is purely
    additive, so the conservative default is simply "detect fewer stacks."
    """
    try:
        mode = _repo_policy_module().policy_for(repo).get("stack_detection", "base_ref")
    except Exception as exc:  # noqa: BLE001 — degrade to base_ref on any load error
        sys.stderr.write(
            f"order-review-queue: could not load stack_detection policy for "
            f"{repo!r} ({exc}); using base_ref\n"
        )
        return "base_ref"
    return mode if mode in ("base_ref", "dotted_branch") else "base_ref"


def _stack_detection_excluded_lanes(repo: str) -> frozenset[str]:
    """Per-repo denylist of head_ref lane prefixes that dotted-branch stack
    detection must not group into a stack (gm-83eaei). See
    stack_detection_excluded_lanes in repo-policy.py for the why — a bot- or
    tooling-owned lane (e.g. gastown's "polecat") can incidentally reuse the
    same "<root>.<N>" branch shape a human's real stack uses, for unrelated,
    independently-mergeable PRs.

    Fails SAFE to an empty set on any load error or a malformed value,
    matching _stack_detection_mode's fail-safe posture: dotted detection is
    purely additive, so degrading to "exclude nothing" just means detecting
    stacks the way this repo already did before this knob existed.
    """
    try:
        lanes = _repo_policy_module().policy_for(repo).get(
            "stack_detection_excluded_lanes", []
        )
    except Exception as exc:  # noqa: BLE001 — degrade to empty on any load error
        sys.stderr.write(
            f"order-review-queue: could not load stack_detection_excluded_lanes "
            f"policy for {repo!r} ({exc}); excluding nothing\n"
        )
        return frozenset()
    if not isinstance(lanes, list):
        return frozenset()
    return frozenset(str(lane).lower() for lane in lanes)


# gm-ub41r0: the baseline snapshot load_state() hands back, so a later
# save_state() call in THIS process can diff its current `state` against what
# this process last knew to be on disk, and merge in only the keys that
# differ -- never the untouched rest. Safe as a bare module global because
# every call that can observe or mutate it -- load_state() (full reset) and
# save_state() (incremental advance after each write, gm-au128r Bug #1) --
# runs in the same single-threaded process and always keeps it in sync with
# what THIS process most recently loaded or wrote; nothing reads or writes
# the state file behind its back. load_state() is NOT called exactly once
# per process anymore (main() reloads after winning the tick lock, to avoid
# diffing against a pre-lock stale snapshot -- gm-au128r Bug #2): each call
# just replaces the baseline wholesale, which is correct -- a reload means
# "forget what we thought was on disk, this is the new truth to diff future
# saves against". Deep-copy via a JSON round-trip -- state is JSON-shaped
# throughout (it IS the decoded state file), so this is cheap and exact, and
# avoids import-ordering games with copy.deepcopy on a module still executing
# its own top level.
_STATE_BASELINE: dict = {"prs": {}}


def _read_state_file() -> dict:
    """Raw read, no baseline side effect -- used both by load_state() (which
    DOES set the baseline) and by save_state()'s internal reload (which must
    NOT reset it: that reload is mid-save housekeeping, not a fresh process
    load, and clobbering the baseline there would make every subsequent diff
    in this same process compare against the wrong snapshot."""
    if not STATE_FILE.exists():
        return {"prs": {}}
    try:
        return json.loads(STATE_FILE.read_text())
    except json.JSONDecodeError:
        return {"prs": {}}


def load_state() -> dict:
    global _STATE_BASELINE
    state = _read_state_file()
    _STATE_BASELINE = json.loads(json.dumps(state))
    return state


@contextlib.contextmanager
def _locked(path: Path):
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with open(path, "a+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            yield fh
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)


def save_state(state: dict) -> None:
    """Locked read-modify-write: reload the on-disk file fresh under
    STATE_LOCK_FILE, merge in only the top-level keys (and, within "prs",
    only the individual pr_keys) that differ from `_STATE_BASELINE` -- i.e.
    only what THIS PROCESS has actually changed since its own load_state()
    call -- then write the merged result back atomically (temp file + rename).

    gm-ub41r0: the previous implementation was an unconditional whole-file
    overwrite of this process's in-memory snapshot. A real tick's own
    process_one can run for 1-1.7 hours between its load_state() and a later
    save_state() call; anything another process wrote to the file in that
    window (a --release-hold, a --recover, another tick's own save) was
    silently reverted the instant this process finally saved -- measured live
    2026-09-11: 17 mayor releases undone by one tick's save 90+ minutes later.
    Merging by key instead of overwriting the whole document means a save can
    only ever clobber a key THIS process is itself actively writing, never a
    key it never touched -- regardless of what else changed on disk while it
    was busy. Generic over top-level keys (not just today's "last_rederive_ts")
    so a future addition (e.g. a "scheduler_cursor" key) gets the same
    protection with no change needed here.

    gm-au128r Bug #1: after a successful write, _STATE_BASELINE is advanced
    for exactly the keys just written (top-level and, within "prs", per
    pr_key) -- never a blanket replacement with the full merged disk_state,
    which would wrongly adopt OTHER processes' concurrent changes to keys
    this process never touched as if they were this process's own baseline,
    and clobber them right back on the next save. Without this advance at
    all, a key saved once stays permanently "changed" against the
    process-start baseline, so every LATER save in the same long-lived
    process (a real tick's process_one can run 1-1.7h between saves) keeps
    rewriting it and silently reverts anything another process wrote to that
    key in between -- measured live: 17 mayor `--release-hold` calls undone
    by one tick's final save 90+ minutes later.
    """
    global _STATE_BASELINE
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with _locked(STATE_LOCK_FILE):
        disk_state = _read_state_file()
        for key in set(state) | set(_STATE_BASELINE):
            if key == "prs":
                continue  # nested dict, merged by pr_key below
            if state.get(key) == _STATE_BASELINE.get(key):
                continue  # not touched by this process since load -- leave disk's value
            if key in state:
                disk_state[key] = state[key]
                _STATE_BASELINE[key] = json.loads(json.dumps(state[key]))
            else:
                disk_state.pop(key, None)
                _STATE_BASELINE.pop(key, None)
        disk_prs = disk_state.setdefault("prs", {})
        baseline_prs = _STATE_BASELINE.setdefault("prs", {})
        current_prs = state.get("prs", {})
        for pr_key in set(current_prs) | set(baseline_prs):
            if current_prs.get(pr_key) == baseline_prs.get(pr_key):
                continue
            if pr_key in current_prs:
                disk_prs[pr_key] = current_prs[pr_key]
                baseline_prs[pr_key] = json.loads(json.dumps(current_prs[pr_key]))
            else:
                disk_prs.pop(pr_key, None)
                baseline_prs.pop(pr_key, None)
        tmp_path = STATE_FILE.with_name(STATE_FILE.name + f".tmp{os.getpid()}")
        tmp_path.write_text(json.dumps(disk_state, indent=2, sort_keys=True) + "\n")
        os.replace(tmp_path, STATE_FILE)


def repos_from_env() -> list[str]:
    raw = os.environ.get("MAINTAINER_PR_REVIEW_REPOS", DEFAULT_REPOS)
    repos = [item.strip() for item in raw.split(",") if item.strip()]
    if not repos:
        repos = [DEFAULT_REPOS]
    # gm-ar1hboe: drop any repo we don't maintain, even if the env override
    # (MAINTAINER_PR_REVIEW_REPOS) added it. mpr does not review
    # non-maintained repos — this is the layer-2 defense; run-pr.sh and
    # review-pr.sh carry the hard entry gate. If the filter empties the list
    # (every configured repo is non-maintained), return [] so the order is a
    # no-op rather than silently falling back to the default maintained repo.
    maintained = [r for r in repos if is_maintained_repo(r)]
    dropped = [r for r in repos if r not in maintained]
    if dropped:
        sys.stderr.write(
            "order-review-queue: dropping non-maintained repos from scope: "
            + ", ".join(dropped) + "\n"
        )
    # gm-7ro78: ALSO drop denied repos. maintained and denied are independent —
    # a repo can be both (OakfernStudios/OFClient is), and testing only
    # is_maintained_repo let denied PRs into the queue, where run-pr.sh refused
    # each with exit 4 and the PR dead-lettered after 5 wasted spawns.
    in_scope = [r for r in maintained if not is_denied_repo(r)]
    denied = [r for r in maintained if r not in in_scope]
    if denied:
        sys.stderr.write(
            "order-review-queue: dropping denied repos from scope: "
            + ", ".join(denied) + "\n"
        )
    return in_scope


def queue_label() -> str:
    """Resolve the configured queue label.

    Preserved for a possible future opt-in label flow. Not consumed by the
    PR-listing path — the queue is currently scoped by author deny, not by
    label. See `denied_from_env` and the module docstring.
    """
    return os.environ.get("MAINTAINER_PR_REVIEW_QUEUE_LABEL", DEFAULT_LABEL).strip() or DEFAULT_LABEL


def denied_from_env() -> set[str]:
    """Return the configured author denylist as a set of GitHub logins.

    Override via MAINTAINER_PR_REVIEW_DENY (comma-separated). Default is
    DEFAULT_DENY (currently "Octocat"). Setting the env var REPLACES the
    default — to keep Octocat denied while adding others, include Octocat
    explicitly in the override. See gm-y06y6i0.
    """
    raw = os.environ.get("MAINTAINER_PR_REVIEW_DENY", DEFAULT_DENY)
    return {token.strip() for token in raw.split(",") if token.strip()}


def is_author_in_scope(login: str, is_bot: bool = False) -> bool:
    """Whether a PR by `login` (with author.is_bot == `is_bot`) is in
    mpr's review scope.

    Evaluation order:
      1. Empty login → out.
      2. Bots are out (author.is_bot == true in gh's JSON).
      3. Anyone in MAINTAINER_PR_REVIEW_DENY is out (case-insensitive).
      4. Otherwise → in scope.
    """
    if not login:
        return False
    if is_bot:
        return False
    denied = {d.casefold() for d in denied_from_env()}
    return login.casefold() not in denied


def denied_prs() -> set[str]:
    """Per-PR denylist: specific PRs mpr must never act on — for skips that fit
    no other rule (author scope, draft, repo-policy). A denied PR never enters
    the review pipeline.

    Union of two sources, so a one-off deny is trivial to add:
      - lines in DENIED_PRS_FILE, one "owner/repo#number" per line (blank lines
        and lines beginning with '#' are ignored). Easiest add:
            echo 'gastownhall/gascity#1234' >> \\
                 <city>/.gc/state/maintainer-pr-review/denied-prs.txt
      - the env override MAINTAINER_PR_REVIEW_DENY_PRS (comma-separated), for
        config-managed denies.
    """
    entries: set[str] = set()
    raw = os.environ.get("MAINTAINER_PR_REVIEW_DENY_PRS", "")
    entries.update(token.strip() for token in raw.split(",") if token.strip())
    if DENIED_PRS_FILE.exists():
        for line in DENIED_PRS_FILE.read_text().splitlines():
            entry = line.strip()
            # A PR ref is "owner/repo#number" (never starts with '#'), so a
            # leading '#' unambiguously marks a comment line.
            if entry and not entry.startswith("#"):
                entries.add(entry)
    return entries


def is_pr_denied(repo: str, number: int) -> bool:
    """Whether `repo#number` is in the per-PR denylist (case-insensitive)."""
    key = f"{repo}#{number}".casefold()
    return key in {entry.casefold() for entry in denied_prs()}


def denylist_report() -> list[dict]:
    """Every denylist entry, paired with its reason (ga-nosd7s).

    denied_prs() stays a bare set — the hot path (is_pr_denied(), called once
    per PR per tick) doesn't need more. This is the separate, reporting-only
    read: it re-parses DENIED_PRS_FILE to recover the human-written reason
    that already sits in the '#' comment lines directly above each entry —
    the existing, already-100%-followed convention (every current entry has
    one) — so surfacing a reason needs no new file format and no rewrite of
    the entries already there.

    A comment block is attributed to an entry only if some line in the
    CONTIGUOUS run of '#' lines immediately above it mentions that entry's
    own "owner/repo#N" — the block is trimmed to start at that line, so a
    generic file header (which never repeats a specific PR ref) is never
    misattributed as somebody's reason. No mention found -> reason is None;
    never guess whose comment belongs to whom.
    """
    rows: list[dict] = []
    raw_env = os.environ.get("MAINTAINER_PR_REVIEW_DENY_PRS", "")
    for token in raw_env.split(","):
        entry = token.strip()
        if entry:
            rows.append({
                "pr": entry,
                "reason": None,
                "source": "env:MAINTAINER_PR_REVIEW_DENY_PRS",
            })

    if DENIED_PRS_FILE.exists():
        comment_run: list[str] = []
        for raw_line in DENIED_PRS_FILE.read_text().splitlines():
            line = raw_line.strip()
            if line.startswith("#"):
                comment_run.append(line)
                continue
            if line:
                reason = None
                start = next(
                    (i for i, c in enumerate(comment_run) if line in c), None
                )
                if start is not None:
                    reason_lines = [re.sub(r"^#\s?", "", c) for c in comment_run[start:]]
                    joined = " ".join(l for l in reason_lines if l)
                    reason = re.sub(r"\s+", " ", joined).strip() or None
                    if reason and reason.startswith(line):
                        # The mention-line usually opens with the ref itself
                        # ("owner/repo#N: ..." or "owner/repo#N ..."); the `pr`
                        # column already shows it, so drop the repeat.
                        reason = reason[len(line):].lstrip(" :").strip() or None
                rows.append({"pr": line, "reason": reason, "source": "file"})
            comment_run = []
    return rows


def format_denylist_table(rows: list[dict]) -> str:
    if not rows:
        return "No denied PRs.\n"
    out = [
        f"{len(rows)} denied PR(s) — filtered before the review pipeline ever "
        f"sees them (source: {DENIED_PRS_FILE}).\n"
    ]
    width = max(len(r["pr"]) for r in rows)
    for r in rows:
        reason = r["reason"] or "(no reason recorded)"
        out.append(f"  {r['pr'].ljust(width)}  {reason}")
    out.append("")
    out.append(
        "  A denied PR never reaches the queue — no attempt, no failure, no\n"
        "  dead-letter. This is a separate mechanism from both: edit the file to\n"
        "  change the list, mpr never adds or removes an entry on its own."
    )
    return "\n".join(out) + "\n"


def run(cmd: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, capture_output=True, text=True, check=True)


def fetch_open_prs(repo: str) -> list[dict]:
    """All open PRs in `repo` with the fields we need. No author/draft
    filter — the full set is required to build the stack graph (a stack
    can include a draft or another author's PR mid-chain). The in-scope
    filter is applied later by `pr_in_scope`.

    `reviewRequests` lets `is_review_requested` see whether our
    maintainer account is explicitly requested as reviewer; the queue
    sort uses that to prioritize requested PRs over the general sweep
    (gm-hhtva0v).
    """
    out = run(
        [
            "gh",
            "pr",
            "list",
            "--repo",
            repo,
            "--state",
            "open",
            "--limit",
            str(OPEN_PR_FETCH_LIMIT),
            "--json",
            "number,title,url,headRefOid,mergeable,isDraft,author,"
            "baseRefName,headRefName,isCrossRepository,reviewRequests,comments,createdAt,updatedAt",
        ]
    ).stdout
    prs = json.loads(out)
    # gm-fkovj: disclose a truncation instead of silently losing the tail.
    # Returning exactly the cap is indistinguishable from "there are more", so
    # it must warn. The original bug was silent by construction: the 100 rows it
    # DID return were the active recent PRs — exactly what a spot-check samples
    # — while the invisible remainder was old contributor work.
    if len(prs) >= OPEN_PR_FETCH_LIMIT:
        print(
            f"order-review-queue: WARNING {repo}: fetched {len(prs)} open PRs, "
            f"which is the --limit cap ({OPEN_PR_FETCH_LIMIT}). There may be more "
            f"that this tick CANNOT SEE, and gh returns newest-first, so any "
            f"unseen tail is unreachable on every future tick too. Raise "
            f"MPR_OPEN_PR_FETCH_LIMIT (gm-fkovj).",
            file=sys.stderr,
        )
    return prs


# ---------------- do-not-merge titles (gm-8wm1j) ----------------
#
# A contributor who marks a PR "do not merge" in the title is stating an
# intent no ensemble verdict may override. Keeping these out of the queue
# means we never spend a review pass on them; commands/review-pr.sh carries
# the paired merge-time guard for direct invocations.
#
# Matched case-insensitively: "do not merge" with any run of space/underscore/
# hyphen between the words (covers "[DO NOT MERGE]", "DO-NOT-MERGE",
# "do_not_merge"), plus a bare DNM token. DNM requires word boundaries so
# ordinary words containing it (e.g. "dnmap") are unaffected.
_DO_NOT_MERGE_RE = re.compile(r"do[\s_-]*not[\s_-]*merge|\bdnm\b", re.IGNORECASE)


def is_do_not_merge_title(title: str) -> bool:
    """True when a PR title marks it as do-not-merge."""
    return bool(_DO_NOT_MERGE_RE.search(title or ""))


# ---------------- contributor discussion priority (gm-5gvxd) ----------------
#
# Operator 2026-07-28: "we do need to prioritize anything we have a discussion
# with the contributors on".
#
# A contributor who has replied is waiting on US specifically. The cost of
# leaving them queued is not a delayed merge — it is a contributor who concludes
# nobody is reading, which is the one failure this pipeline cannot undo. So a PR
# with a live human conversation outranks the numeric sweep.
#
# "Discussion" deliberately means a comment by someone who is NEITHER our
# maintainer login NOR a bot. Counting our own review comments would promote
# every reviewed PR and the tier would carry no information at all; counting
# bots would promote every PR with CI chatter.
def has_contributor_discussion(
    pr: dict, maintainer: str, now: float | None = None
) -> bool:
    """True when a non-bot human other than us has commented RECENTLY.

    RECENCY IS LOAD-BEARING (gm-fkovj part 2). The tier's whole justification is
    "a contributor who has replied is waiting on US specifically" — which is only
    true while the reply is fresh. Counting any historical comment made this
    actively harmful once the fetch limit was raised: gascity#27, untouched for
    62 days with two comments from months earlier, was exempted from the stale
    gate AND promoted to tier 1, so archaeology sat in front of current work.

    Unknown/unparseable createdAt counts as recent: failing toward the normal
    path keeps a metadata gap from silently dropping a live conversation, which
    is the class of silent loss this bead exists to remove.
    """
    mine = (maintainer or "").casefold()
    clock = time.time() if now is None else now
    window = DISCUSSION_RECENCY_DAYS * 86400
    for c in pr.get("comments") or []:
        author = c.get("author") or {}
        if author.get("is_bot"):
            continue
        login = (author.get("login") or "").casefold()
        if not login or login == mine:
            continue
        if DISCUSSION_RECENCY_DAYS > 0:
            ts = _parse_gh_ts(c.get("createdAt"))
            if ts > 0 and (clock - ts) > window:
                continue
        return True
    return False


def pr_in_scope(pr: dict) -> bool:
    """Draft + do-not-merge + author-scope gate for the review queue.
    (Stack detection runs on the full set; only processing is scoped.)"""
    if pr.get("isDraft"):
        return False
    if is_do_not_merge_title(pr.get("title", "")):
        return False
    author = pr.get("author") or {}
    return is_author_in_scope(author.get("login", ""), bool(author.get("is_bot", False)))


# ---------------- review-requested priority (gm-hhtva0v) ----------------
#
# Tier 1 of the queue is "the maintainer was explicitly asked for review on
# this PR" — either by the contributor adding the maintainer as a reviewer,
# or by GitHub auto-requesting on CODEOWNERS hits. These must not be
# starved behind the general sweep.
#
# The maintainer login resolves from MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN
# (env override) first so tests + multi-account setups don't need to round-
# trip through `gh api user`. When unset we call `gh api user` once per
# process and cache the result. An empty/unresolvable login causes
# is_review_requested to return False for every PR (graceful no-op:
# everything stays tier 2, matching the pre-gm-hhtva0v behavior).

_MAINTAINER_LOGIN_CACHE: str | None = None
_MAINTAINER_LOGIN_SENTINEL = "__unset__"


def maintainer_login() -> str:
    """Resolve and memoize the authenticated GitHub login for the
    maintainer running this queue. Returns "" when neither the env
    override nor `gh api user` can supply one — callers must treat the
    empty string as "we don't know who we are, so nothing is review-
    requested for us."""
    global _MAINTAINER_LOGIN_CACHE
    if _MAINTAINER_LOGIN_CACHE is not None and _MAINTAINER_LOGIN_CACHE != _MAINTAINER_LOGIN_SENTINEL:
        return _MAINTAINER_LOGIN_CACHE
    env_val = os.environ.get("MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN", "").strip()
    if env_val:
        _MAINTAINER_LOGIN_CACHE = env_val
        return _MAINTAINER_LOGIN_CACHE
    try:
        out = run(["gh", "api", "user", "--jq", ".login"]).stdout.strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        out = ""
    _MAINTAINER_LOGIN_CACHE = out
    return out


def _reset_maintainer_login_cache() -> None:
    """Test hook — drop the memoized login so a subsequent call re-resolves.
    Production code never calls this; tests use it to permute the env var
    between assertions."""
    global _MAINTAINER_LOGIN_CACHE
    _MAINTAINER_LOGIN_CACHE = None


def is_review_requested(pr: dict, login: str) -> bool:
    """Whether `login` is an explicitly-requested reviewer on `pr`.

    `reviewRequests` is a list of user objects (`{"login": "..."}`) for
    user requests and team objects (no `login` key) for team requests.
    We match on user login only; team-level CODEOWNERS expansion is out
    of scope for tier-1 detection (the relevant case is whether the
    maintainer themselves was named).

    Login matching is case-insensitive: GitHub treats logins
    case-insensitively, so requests for "Quad341" must match an
    authenticated user "quad341".

    Defensive: an empty `login` argument or a PR with no
    `reviewRequests` field returns False.
    """
    if not login:
        return False
    requests = pr.get("reviewRequests") or []
    target = login.lower()
    for entry in requests:
        if not isinstance(entry, dict):
            continue
        entry_login = (entry.get("login") or "").lower()
        if entry_login and entry_login == target:
            return True
    return False


_DEPLOY_GATE_BRANCH_RE = re.compile(r"^deploy/.+-gate$")


def is_own_deploy_gate_pr(pr: dict, login: str) -> bool:
    """True for a deploy-gate PR opened by our own deployer automation
    (gm-lb59ux).

    The deployer (packs/actual/deployer) cuts an isolated `deploy/<bead-id>-gate`
    branch off origin/main, already gated PASS by its own formula step, and
    opens the PR from a fork -- it has no direct push access to origin -- purely
    to hand the mechanical merge to a human or mpr. That makes it
    shape-identical to an external contributor's fork PR (isCrossRepository is
    true) with nothing left to review: the gate already vetted it, so every
    tick it loses to the general sweep is pure latency with no compensating
    benefit (measured: gascity#6005/#6009 sat for hours until a human ran
    `run-pr` by hand).

    Require BOTH the branch-naming convention AND authorship by our own
    maintainer login (case-insensitive, matching is_review_requested's
    GitHub-login handling) so an unrelated contributor's similarly-named
    branch is never mistaken for one of ours -- this only reorders an
    already-in-scope PR, it never widens scope or skips a gate.
    """
    if not login:
        return False
    author = pr.get("author") or {}
    author_login = (author.get("login") or "").lower()
    if author_login != login.lower():
        return False
    return bool(_DEPLOY_GATE_BRANCH_RE.match(pr.get("headRefName") or ""))


def gh_pr_list(repo: str) -> list[dict]:
    """In-scope open PRs (non-draft, in-scope author). Kept as a thin
    wrapper for callers that just want the reviewable subset."""
    return [pr for pr in fetch_open_prs(repo) if pr_in_scope(pr)]


# Positional stack branch name: "<root>.<N>", optionally preceded by a
# "<lane>/" prefix and followed by a "-<slug>". E.g.
# "builder/ga-ihrikr.3-config-comments" → root "ga-ihrikr", position 3.
# The root is non-greedy so the FIRST ".<digits>" is the position marker.
_DOTTED_STACK_RE = re.compile(r"^(?P<root>.+?)\.(?P<pos>\d+)(?:-.*)?$")


def _dotted_stack_key(head_ref: str | None) -> tuple[str, int] | None:
    """Parse a positional stack branch name into (root, position), or None
    when the final path segment carries no ".<integer>" position marker.

    Only the last "/"-separated segment is considered, so the lane prefix
    ("builder/", "deploy/", …) is ignored: "builder/ga-yxnz9x.2-foo" →
    ("ga-yxnz9x", 2); "fix/some-branch" → None.
    """
    if not head_ref:
        return None
    segment = head_ref.rsplit("/", 1)[-1]
    m = _DOTTED_STACK_RE.match(segment)
    if not m:
        return None
    return m.group("root"), int(m.group("pos"))


def _lane_prefix(head_ref: str | None) -> str:
    """First "/"-separated segment of a branch name, or "" when the branch
    has no "/" (lives at the top level). This is the "lane"
    stack_detection_excluded_lanes denies, e.g. "polecat" in
    "polecat/ga-x.2-foo". Mirrors _dotted_stack_key's use of the LAST
    segment for the root/position — this is deliberately the complementary
    first segment.
    """
    if not head_ref or "/" not in head_ref:
        return ""
    return head_ref.split("/", 1)[0]


def _apply_dotted_branch_stacks(
    prs: list[dict],
    result: dict[int, dict],
    *,
    excluded_lanes: frozenset[str] = frozenset(),
) -> dict[int, dict]:
    """Augment base→head grouping with positional-branch-name stacks
    (gm-b2hf31). See detect_stacks for the why. Returns a new dict; the input
    is not mutated.

    Only PRs currently classified STANDALONE (size==1) are candidates, so a
    stack the base→head pass already found is never disturbed. Candidates
    whose head_ref lane prefix (_lane_prefix) is in excluded_lanes are
    skipped entirely (gm-83eaei) — a bot/tooling lane can reuse the dotted
    naming shape for unrelated PRs that just happen to share it. Remaining
    candidates are grouped by (author_login, root) — same author is
    required, so two unrelated PRs that merely share a root token but differ
    in author never merge. A group needs ≥2 members to be a stack; members
    order by their parsed position (then PR number as a stable tiebreak),
    the lowest becomes the bottom (stack_id), and positions are renumbered
    0-indexed so the metadata matches the base→head convention exactly.
    """
    by_num = {pr["number"]: pr for pr in prs}
    groups: dict[tuple[str, str], list[tuple[int, int]]] = {}  # key -> [(pos, num)]
    for num, meta in result.items():
        if meta["size"] != 1:
            continue  # already part of a base→head stack — leave it untouched
        pr = by_num.get(num)
        if pr is None:
            continue
        head_ref = pr.get("headRefName")
        if _lane_prefix(head_ref).lower() in excluded_lanes:
            continue
        parsed = _dotted_stack_key(head_ref)
        if parsed is None:
            continue
        root, pos = parsed
        login = ((pr.get("author") or {}).get("login") or "").lower()
        groups.setdefault((login, root), []).append((pos, num))

    out = dict(result)
    for members in groups.values():
        if len(members) < 2:
            continue  # a lone dotted PR is not a stack
        members.sort()  # by (parsed position, number) — bottom (lowest) first
        stack_id = members[0][1]
        size = len(members)
        for rank, (_pos, num) in enumerate(members):
            out[num] = {"stack_id": stack_id, "position": rank, "size": size}
    return out


def detect_stacks(
    prs: list[dict],
    *,
    dotted_branch: bool = False,
    excluded_lanes: frozenset[str] = frozenset(),
) -> dict[int, dict]:
    """Group PRs into stacks by walking base→head ref chains.

    A PR is "stacked on" another when its baseRefName equals that PR's
    headRefName (PR B's base branch is PR A's head branch). The bottom of
    a stack is a PR whose base is NOT any open PR's head (typically the
    repo default branch). gm-b2hf31 phase 1.

    Returns {pr_number: {stack_id, position, size}}:
      - stack_id : the bottom PR's number (the chain root). A standalone
                   PR is its own stack of size 1, stack_id == its number.
      - position : 0-indexed depth from the bottom (0 = bottom PR).
      - size     : number of PRs sharing this stack_id (the connected
                   component rooted at the bottom; handles branching).

    When `dotted_branch` is True (repo opt-in via repo-policy
    stack_detection="dotted_branch"), PRs the base→head pass left STANDALONE
    are additionally grouped by positional branch naming "<root>.<N>": members
    that share a root AND author, with ≥2 PRs, form a stack ordered by N.
    This recovers stacks whose members were all flattened onto the default
    branch (base=main) — e.g. quad341's gascity stacks — which base→head
    walking cannot see (every member's base is `main`, so no chain exists).
    It is strictly ADDITIVE: only size==1 entries are reconsidered, so a stack
    the base→head pass already found is never altered, and a repo left on the
    "base_ref" default behaves exactly as before. Single-author by design — a
    flattened stack with a mid-chain PR by another author won't fully merge
    (a documented limit; quad341's stacks are single-author).

    excluded_lanes (gm-83eaei) denies specific head_ref lane prefixes (e.g.
    "polecat") from dotted-branch grouping — see
    _apply_dotted_branch_stacks and stack_detection_excluded_lanes in
    repo-policy.py. No effect when dotted_branch is False.

    No behavior change to the queue — this is metadata only. The caller
    annotates each queued PR and persists it in state for phases 2-3.
    """
    # INCIDENT 2026-08-22 — a PR is a PARENT only if its head branch could actually be
    # another PR's base. That requires the head to live in THIS repo, and to differ
    # from its own base. gascity#5255 was opened from a CONTRIBUTOR FORK's `main` into
    # gastownhall/gascity:main; keyed on branch NAME alone, by_head["main"] resolved to
    # it and every open PR (base=main) became its child — a 432-member "stack" that was
    # really the whole repository. stack-review then refreshed intakes for every member
    # on every tick, re-running an un-reviewable root forever, and burned a week of
    # Claude quota across three accounts. The docstring above states the assumption this
    # violates: "the bottom of a stack is a PR whose base is NOT any open PR's head".
    def _can_parent(pr: dict) -> bool:
        head = pr.get("headRefName")
        if not head:
            return False
        # A fork's branch is in the fork; an upstream PR can never be based on it.
        if pr.get("isCrossRepository"):
            return False
        # Degenerate: head == base cannot express "B is stacked on A". Belt-and-braces
        # on fields we already fetch, so this still holds if isCrossRepository is absent.
        if head == pr.get("baseRefName"):
            return False
        return True

    by_head = {pr["headRefName"]: pr for pr in prs if _can_parent(pr)}
    by_num = {pr["number"]: pr for pr in prs}

    def parent_num(pr: dict) -> int | None:
        parent = by_head.get(pr.get("baseRefName"))
        if parent is None or parent["number"] == pr["number"]:
            return None
        return parent["number"]

    def root_and_depth(pr: dict) -> tuple[int, int]:
        depth = 0
        cur = pr
        seen: set[int] = set()
        while True:
            seen.add(cur["number"])
            pn = parent_num(cur)
            if pn is None or pn in seen:  # top reached or cycle guard
                break
            cur = by_num[pn]
            depth += 1
        return cur["number"], depth

    roots: dict[int, int] = {}
    depths: dict[int, int] = {}
    for pr in prs:
        root, depth = root_and_depth(pr)
        roots[pr["number"]] = root
        depths[pr["number"]] = depth

    size_by_root: dict[int, int] = {}
    for root in roots.values():
        size_by_root[root] = size_by_root.get(root, 0) + 1

    result = {
        num: {
            "stack_id": roots[num],
            "position": depths[num],
            "size": size_by_root[roots[num]],
        }
        for num in roots
    }
    if dotted_branch:
        result = _apply_dotted_branch_stacks(prs, result, excluded_lanes=excluded_lanes)
    return result


def pr_tier(pr: dict) -> int:
    """-1 our own already-gated-PASS deploy PR (gm-lb59ux) > 0
    review-requested (gm-hhtva0v) > 1 live contributor discussion (gm-5gvxd)
    > 2 general sweep. All priority tiers stay scoped WITHIN a repo -- repo
    remains the primary sort key per gm-6thumk, so none of them can starve
    another repo's sweep.

    Module-level (not queued_prs()-local) so first_due_pr() can partition its
    candidates by the SAME tier boundaries queued_prs() sorted by, instead of
    duplicating the tier rule and risking the two drifting apart (gm-au128r
    follow-up on gm-gi8kie: tiers -1 and 0 need strict precedence in
    first_due_pr(), not just first-in-sort-order).
    """
    if pr.get("_own_deploy_gate"):
        return -1
    if pr.get("_review_requested"):
        return 0
    if pr.get("_contributor_discussion"):
        return 1
    return 2


def _scoped_open_prs(now: float | None = None) -> tuple[list[tuple[str, dict]], list[int]]:
    """Every in-scope, non-denied open PR, annotated but NOT stale-filtered.

    Split out of queued_prs() (gm-ouzmyt) so a caller that must see PAST the
    stale-backlog exemption -- rederive_due(), specifically -- has a way to
    reach these PRs at all. queued_prs() calls this and then applies its own
    stale filter on top; rederive_due() calls this directly and applies its
    own (unrelated) mechanical-hold-staleness filter instead, so a held PR
    excluded from the expensive sweep is still reachable for a re-derive
    check. Returns (items, denied_skipped) -- denied PRs are excluded here,
    once, so both callers agree on what "denied" means without recomputing it.
    """
    login = maintainer_login()
    clock = time.time() if now is None else now
    items: list[tuple[str, dict]] = []
    denied_skipped: list[int] = []
    for repo in repos_from_env():
        all_prs = fetch_open_prs(repo)
        stacks = detect_stacks(
            all_prs,
            dotted_branch=_stack_detection_mode(repo) == "dotted_branch",
            excluded_lanes=_stack_detection_excluded_lanes(repo),
        )
        for pr in all_prs:
            if not pr_in_scope(pr):
                continue
            if is_pr_denied(repo, pr["number"]):
                # ga-nosd7s: this used to be a bare skip with zero trace. Full
                # per-entry reasons are `--list-denied`; this is just enough
                # that an ordinary tick's stderr says a denial fired at all.
                denied_skipped.append(pr["number"])
                continue
            annotated = dict(pr)
            annotated["_stack"] = stacks.get(
                pr["number"],
                {"stack_id": pr["number"], "position": 0, "size": 1},
            )
            annotated["_review_requested"] = is_review_requested(pr, login)
            annotated["_contributor_discussion"] = has_contributor_discussion(pr, login, clock)
            annotated["_own_deploy_gate"] = is_own_deploy_gate_pr(pr, login)
            items.append((repo, annotated))
    return items, denied_skipped


def queued_prs(now: float | None = None) -> list[tuple[str, dict]]:
    """In-scope PRs sorted (repo, review_requested_tier, number).

    Two goals, in tension:
      - gm-hhtva0v: a review-requested PR (our maintainer login is in the
        PR's reviewRequests — a contributor or CODEOWNERS request) must not be
        starved behind its repo's general sweep.
      - gm-6thumk: that priority must be scoped WITHIN a repo. An earlier
        version sorted (review_requested_tier, repo, number) GLOBALLY, which
        let one repo's review-requests preempt EVERY other repo's work:
        because 'OakfernStudios/OFClient' ASCII-sorts before
        'gastownhall/gascity', an actively-pushed OFClient review-request
        starved gascity's entire sweep. Making repo the PRIMARY key scopes the
        tier within each repo and restores the per-repo ordering that worked
        before gm-hhtva0v, while keeping its within-repo priority.

    So the key is (repo, review_requested_tier, number): repo groups first,
    review-requested PRs jump their OWN repo's sweep, and number stays a
    deterministic tiebreak. Cross-repo turn-taking comes from first_due_pr
    draining each repo's already-processed PRs (head_sha tracking) — NOT from
    the tier; a review-request in one repo never preempts another repo's work.

    Each PR's annotation carries `_review_requested: bool` so downstream
    consumers (state file, logs, dashboards) can see why a PR sorted ahead of
    its repo's sweep without re-running the helper.

    A third tier, above both of these, is `_own_deploy_gate` (gm-lb59ux): a
    deploy-gate PR opened by our own deployer automation from its fork. It is
    already gated PASS with nothing left to review, so it jumps straight to
    the front of its repo's queue instead of waiting behind ordinary review
    work -- see is_own_deploy_gate_pr for why this cannot be mistaken for an
    external contributor's PR.

    Stale-backlog exclusion happens HERE, on top of _scoped_open_prs(), not
    inside it -- rederive_due() needs the same in-scope set MINUS this filter
    (gm-ouzmyt), so the filter cannot live upstream of both callers.
    """
    clock = time.time() if now is None else now
    scoped, denied_skipped = _scoped_open_prs(clock)
    items: list[tuple[str, dict]] = []
    stale_skipped: list[int] = []
    for repo, annotated in scoped:
        # gm-fkovj part 2: keep the old tail visible but out of the
        # expensive sweep. Never gate a PR a human is already waiting on
        # -- or, per gm-lb59ux, one our own deployer already gated PASS.
        if (
            not annotated["_review_requested"]
            and not annotated["_contributor_discussion"]
            and not annotated["_own_deploy_gate"]
            and is_stale_backlog_pr(annotated, clock, maintainer_login())
        ):
            stale_skipped.append(annotated["number"])
            continue
        items.append((repo, annotated))

    items.sort(key=lambda item: (
        item[0],                # repo (primary — gm-6thumk)
        pr_tier(item[1]),       # requested > in-discussion > sweep, within repo
        item[1]["number"],      # deterministic tiebreak
    ))
    if stale_skipped:
        print(
            f"order-review-queue: {len(stale_skipped)} stale PR(s) held out of "
            f"the sweep (opened > {STALE_BACKLOG_DAYS}d ago, no contributor comment in {DISCUSSION_RECENCY_DAYS}d, "
            f"not review-requested or in live discussion): "
            f"{', '.join('#' + str(n) for n in sorted(stale_skipped)[:10])}"
            f"{' ...' if len(stale_skipped) > 10 else ''}. They are VISIBLE to "
            f"the fetch and belong to cheap triage, not a full ensemble — most "
            f"will need a rebase before any review is worth spending (gm-fkovj). "
            f"This does not mean nobody is waiting on them: a PR parked on a "
            f"human-hold decision can land in this list too, and still reaches "
            f"the separate mechanical re-derive tier (gm-ouzmyt).",
            file=sys.stderr,
        )
    if denied_skipped:
        print(
            f"order-review-queue: {len(denied_skipped)} denied PR(s) held out of "
            f"the sweep: "
            f"{', '.join('#' + str(n) for n in sorted(denied_skipped)[:10])}"
            f"{' ...' if len(denied_skipped) > 10 else ''}. "
            f"Reasons: gc maintainer-pr-review denied-prs",
            file=sys.stderr,
        )
    return items


def pr_is_conflicting(pr: dict) -> bool:
    """True only for GitHub's definite CONFLICTING mergeable state.

    UNKNOWN (not yet computed) and MERGEABLE both stay spendable — only a
    confirmed conflict short-circuits a pick, BEFORE any run-pr spend
    (gm-hz4tn9: gastownhall/gascity#4801 burned 5 spends on a head that could
    never complete, a state knowable from this one field with zero API calls
    beyond the fetch the queue already does). Supersedes the narrower
    conflict_block_still_applies(seen, pr) — seen.publish_status ==
    "blocked_on_rebase" AND seen.publish_mergeable == "CONFLICTING" AND
    pr.mergeable == "CONFLICTING" can never fire once this check, placed
    ahead of it, has already skipped every PR with pr.mergeable ==
    "CONFLICTING".
    """
    return pr.get("mergeable") == "CONFLICTING"


def is_our_own_pr(repo: str, pr: dict) -> bool:
    """Python twin of is_our_own_pr() in ci-gate-lib.sh (gm-8pbn9s / gm-li7zdq):
    true only when the PR's author login is in the allowlist of our own
    GitHub identities.

    ALLOWLIST SOURCE: GC_MPR_OWN_AUTHORS (comma/space separated), read fresh
    from this process's environment on every call, when set and non-empty;
    otherwise own_authors from repo-policy.py for `repo`. The env var used
    to be the ONLY source, set on exactly one order's check/exec lines
    (maintainer-pr-review-queue.toml) -- every other entry point (run-pr.sh
    run by hand, clear-hold re-runs, a direct publish-review) never set it,
    so this predicate returned False on every one of those paths and
    deploy_gate_cleared silently cleared our own deploy PRs everywhere but
    that one order -- found re-reviewing gm-8pbn9s before merge. An unset
    env var must default to enforcing, not to "nobody is us"; repo-policy.py's
    own_authors is that default, read fresh here so there is exactly one
    place to change it (mirrored in ci-gate-lib.sh's is_our_own_pr). The env
    var remains a live override -- e.g. a throwaway fork identity in a test
    rig -- and REPLACES the default for that run rather than gating whether
    the default applies.

    Case-sensitive and split the same way as the bash side (`${allow//,/ }`
    then word-splitting) so the two can never disagree about which PRs are
    ours -- deliberately NOT an isCrossRepository fallback; see the bash
    function's comment for why same-repo-ness alone is the wrong signal
    (upstream maintainers can push same-repo branches too, e.g. reese-holt
    on gastownhall/gascity).
    """
    allow = os.environ.get("GC_MPR_OWN_AUTHORS", "")
    if not allow:
        try:
            own_authors = _repo_policy_module().policy_for(repo).get("own_authors", [])
        except Exception as exc:  # noqa: BLE001 — degrade to no-default on any load error
            sys.stderr.write(
                f"order-review-queue: could not load repo policy for {repo!r} "
                f"({exc}); is_our_own_pr default allowlist unavailable\n"
            )
            own_authors = []
        allow = " ".join(str(a) for a in own_authors if a)
    if not allow:
        return False
    author = ((pr.get("author") or {}).get("login")) or ""
    if not author:
        return False
    return author in {a for a in allow.replace(",", " ").split() if a}


def deploy_gate_cleared(repo: str, pr: dict) -> bool:
    """True when `deploy_gate_status_context` (repo-policy.py; default
    "release-gate/deploy-clearance") is a "success" status on the PR's
    current head commit -- the deployer's SHA-keyed clearance signal. This is
    the Python-side twin of deploy_gate_clearance() in deploy-gate-lib.sh:
    same endpoint, same context lookup, same "first match on this context
    wins" read (the combined-status endpoint already dedupes to one entry
    per context), same live-predicate-not-a-persisted-verdict design -- read
    fresh on every pass rather than trusting a stored verdict that could go
    stale, same is_our_own_pr() short-circuit (gm-8pbn9s) -- a PR that isn't
    ours needs no deploy-gate clearance at all, so it reads as cleared
    without an API call.

    Fails CLOSED on any error (missing head SHA, API failure, malformed
    JSON, unloadable policy): a held PR stays held. A wrongly-cleared PR
    would fix-merge or auto-merge something the deploy pipeline hasn't
    cleared; a wrongly-held PR costs one more queue pass and self-heals on
    the next (ga-7c7fxy).
    """
    if not is_our_own_pr(repo, pr):
        return True
    head_sha = pr.get("headRefOid")
    if not head_sha:
        return False
    try:
        context = _repo_policy_module().policy_for(repo).get(
            "deploy_gate_status_context", "release-gate/deploy-clearance"
        )
        raw = run(["gh", "api", f"repos/{repo}/commits/{head_sha}/status"]).stdout
        statuses = json.loads(raw).get("statuses") or []
        for entry in statuses:
            if entry.get("context") == context:
                return entry.get("state") == "success"
        return False
    except Exception as exc:  # noqa: BLE001 — fail closed on any load/API error
        sys.stderr.write(
            f"order-review-queue: deploy-gate status lookup failed for "
            f"{repo!r}@{head_sha!r} ({exc}); treating as held\n"
        )
        return False


def backoff_seconds(attempts: int) -> int:
    """Exponential backoff for retrying a failed PR: 1h, 2h, 4h, ... capped.

    `attempts` is the number of failures already recorded (>=1). Returns the
    minimum seconds that must elapse after the last attempt before the PR is
    eligible again.
    """
    if attempts < 1:
        return 0
    return min(BACKOFF_BASE_SECONDS * (2 ** (attempts - 1)), BACKOFF_CAP_SECONDS)


def retry_due(seen: dict, now: float) -> bool:
    """Whether a failed PR (same head) has waited out its backoff window."""
    attempts = int(seen.get("attempt_count", 0) or 0)
    last = float(seen.get("last_attempt_ts", 0) or 0)
    return (now - last) >= backoff_seconds(attempts)


def arch_gate_version() -> str:
    """Short content hash of the arch-hold gate logic (gm-ehl3j Finding C).

    MUST agree with mpr_arch_gate_version() in hold-notice-lib.sh, which stamps
    this value into every marker it writes: sha256 of arch-hold-lib.sh, first 16
    hex chars. Returns "" when the file is missing or unreadable — callers must
    read empty as "cannot prove anything", i.e. no re-derive (the bash side
    treats an unknowable version the same way).
    """
    try:
        digest = hashlib.sha256(ARCH_GATE_LIB.read_bytes()).hexdigest()
    except OSError:
        return ""
    return digest[:16]


def arch_hold_marker(repo: str, number: int) -> Path:
    """Path of a PR's arch-hold marker. Mirrors mpr_arch_hold_path()'s layout:
    <artifact_root>/<owner>-<repo>/pr-<N>/arch-hold.json. Pure — unlike the bash
    helper it never creates the directory (we only ever read here)."""
    owner, _, repo_name = repo.partition("/")
    return ARTIFACT_ROOT / f"{owner}-{repo_name}" / f"pr-{number}" / "arch-hold.json"


def human_gated_metrics() -> set[str]:
    """The metric ids whose arch-hold is HUMAN-gated, from the shared class file.

    THE SAME RULE the bash side reads (hold-notice-lib.sh mpr_arch_hold_binding);
    scripts/arch-hold-classes.env is the single source so the two cannot drift.
    See that file for why the rule is stated positively and what is in it.

    The fallback must match the file's current value: an unreadable file degrades
    to today's behaviour, never to the empty set (which would mark every marker in
    the fleet re-derivable at once).
    """
    fallback = {"M3"}
    try:
        text = ARCH_CLASSES_FILE.read_text()
    except OSError:
        return fallback
    m = re.search(
        r'^\s*MPR_ARCH_HUMAN_GATED_METRICS\s*=\s*"?([^"\n#]*)"?', text, re.MULTILINE
    )
    if not m:
        return fallback
    return {tok for tok in m.group(1).split() if tok}


def arch_hold_stale(repo: str, pr: dict, gate_version: str) -> bool:
    """Whether this PR is held by a SUPERSEDED gate and so is due for a re-derive.

    The negation of mpr_arch_hold_skip_ensemble's non-human-gated branch, and it
    must stay in lockstep with it (tests/test-arch-hold-class-lockstep.sh asserts
    the two agree over a vector of metric sets):
      - no marker, or unreadable          -> False (nothing is held)
      - head has moved                    -> False (the ordinary head-change path
                                             in first_due_pr already picks it up;
                                             this tier is only for IDLE PRs)
      - any HUMAN-GATED metric present     -> False. That hold is explicitly not
                                             ensemble-overridable, so re-running
                                             genuinely cannot change it. Skipping
                                             these is gm-tiinr's quota saving.
      - otherwise (including an unrecorded class, which fails toward review) and
        the stamped gate_version differs from ours -> True.

    gm-3ktt7: this used to hardcode `any(m != "M4")`. That negation made every M1
    marker permanently human-gated, so when gm-zodvo removed the M1 hold the ~24
    PRs held on it could never re-derive and would each have needed a manual
    clear. The membership now comes from the shared file.
    """
    if not gate_version:
        return False
    marker = arch_hold_marker(repo, pr["number"])
    try:
        doc = json.loads(marker.read_text())
    except (OSError, json.JSONDecodeError):
        return False
    if not isinstance(doc, dict):
        return False
    if doc.get("head_sha", "") != pr.get("headRefOid", ""):
        return False
    metric_ids = doc.get("metric_ids") or []
    if not isinstance(metric_ids, list):
        return False
    if set(metric_ids) & human_gated_metrics():
        return False
    return doc.get("gate_version", "") != gate_version


# ── SOFT ARCH-HOLD (gm-r9avmr) ───────────────────────────────────────────────
#
# arch-hold-lib.sh layer (d) turns an ensemble escalation-topic flag into a
# SHORT, TIMED hold (park the PR, disarm auto-merge, write publish-result.json
# status="soft_arch_hold") instead of the old unconditional-proceed FYI. The
# three helpers below are this queue's mirror of that window:
# _pr_due_for_review() needs to know when it has elapsed so the PR is
# revisited instead of sitting "processed"-terminal forever — the same shape
# as the held_for_deploy_gate condition just below it.
#
# MPR_SOFT_ARCH_HOLD_WINDOW_SECONDS must agree with arch-hold-lib.sh's default
# on the bash side; there is no single source of truth across the language
# boundary, so the two literals are checked in lockstep by a dedicated test
# instead (mirrors test-arch-hold-class-lockstep.sh's existing precedent).
SOFT_ARCH_HOLD_WINDOW_SECONDS = int(
    os.environ.get("MPR_SOFT_ARCH_HOLD_WINDOW_SECONDS", "2700")
)


def hold_notice_marker(repo: str, number: int) -> Path:
    """Path of a PR's hold-notice marker. Mirrors mpr_hold_notice_path()'s
    layout: <artifact_root>/<owner>-<repo>/pr-<N>/hold-notice.json. Pure —
    like arch_hold_marker, never creates the directory; we only ever read
    here."""
    owner, _, repo_name = repo.partition("/")
    return ARTIFACT_ROOT / f"{owner}-{repo_name}" / f"pr-{number}" / "hold-notice.json"


def _soft_arch_hold_start_ts(repo: str, pr: dict, seen: dict) -> float | None:
    """Best-effort epoch seconds for when the PR's current soft-arch-hold
    window started. Three sources, tried in order, all best-effort. Returns
    None — never _parse_gh_ts's 0.0-on-failure sentinel — when none is
    readable, so the caller can tell "cannot determine" apart from
    "genuinely epoch zero":

      1. hold-notice.json's own first_flagged_ts — exact: the same marker
         arch-hold-lib.sh layer (d) writes/refreshes on every soft hold,
         keyed to signature "arch-topic-flag-fyi" and this PR's live
         head_sha. Only trusted when BOTH match — a marker left by a
         different signature, or a stale head, must not anchor this window.
      2. The run dir's own name (seen["run_dir"]), a UTC stamp in the
         mpr_latest_run_dir convention (YYYYMMDDTHHMMSSZ) — parsed with NO
         filesystem access. Inherently a little EARLY (synthesis takes real
         wall-clock time between run-dir creation and the hold decision),
         which biases the window toward elapsing sooner — the safe
         direction for an advisory hold.
      3. <run_dir>/publish-result.json's own mtime — needs the file to
         still exist on disk, but is written at essentially the same
         instant as first_flagged_ts.
    """
    marker = hold_notice_marker(repo, pr["number"])
    doc = load_json_file(marker)
    if (
        doc.get("signature") == "arch-topic-flag-fyi"
        and doc.get("head_sha")
        and doc.get("head_sha") == pr.get("headRefOid")
    ):
        ts = _parse_gh_ts(doc.get("first_flagged_ts"))
        if ts:
            return ts

    run_dir = seen.get("run_dir") or ""
    if run_dir:
        name = Path(run_dir).name
        if re.fullmatch(r"\d{8}T\d{6}Z", name):
            try:
                from datetime import datetime, timezone
                return datetime.strptime(name, "%Y%m%dT%H%M%SZ").replace(
                    tzinfo=timezone.utc
                ).timestamp()
            except ValueError:
                pass
        try:
            return (Path(run_dir) / "publish-result.json").stat().st_mtime
        except OSError:
            pass
    return None


def soft_arch_hold_window_elapsed(repo: str, pr: dict, seen: dict, now: float) -> bool:
    """Whether a PR's soft-arch-hold (gm-r9avmr) window has elapsed and it is
    due to be revisited.

    FAILS OPEN: an unreadable/missing start time reads as elapsed=True. This
    is the opposite direction from deploy_gate_cleared/arch_hold_stale, and
    deliberately so — those gate a REAL, tracked hold (human_hold, a
    persistent arch-hold marker) where failing closed is safe because a
    human already knows to look. A soft-arch-hold is advisory: it carries no
    persistent marker and no human_hold accounting, and absent this feature
    entirely the PR would simply proceed unconditionally. An
    unreadable/missing marker must decay to that same default, never to an
    invisible hold nothing is watching (mayor, 2026-09-14: "a missing or
    unreadable hold-notice marker must not park the PR forever ... that no
    hold accounting counts").
    """
    start = _soft_arch_hold_start_ts(repo, pr, seen)
    if start is None:
        return True
    return (now - start) >= SOFT_ARCH_HOLD_WINDOW_SECONDS


def codeql_veto_version() -> str:
    """Content hash of the CodeQL veto logic, stamped into every recorded hold.

    The analogue of arch_gate_version(), with one difference that matters: the
    arch gate is one file, the CodeQL veto is two (see CODEQL_VETO_SOURCES).
    Both are hashed in a fixed order so the value is stable across processes.

    Degrades to "" if any source is unreadable — the same posture as
    arch_gate_version(), and the callers below treat "" as "cannot version, skip
    the version test" rather than as a version that differs from everything.
    """
    digest = hashlib.sha256()
    for src in CODEQL_VETO_SOURCES:
        try:
            digest.update(src.read_bytes())
        except OSError:
            return ""
    return digest.hexdigest()[:16]


_OPEN_ALERT_IDS_CACHE: dict[str, set[int] | None] = {}


def open_alert_ids(repo: str) -> set[int] | None:
    """The repo's currently-OPEN code-scanning alert ids, or None if unknown.

    One API call per repo per process, memoized — the tier dispatches at most
    one PR per REDERIVE_MIN_INTERVAL_SECONDS, so this is not a per-PR cost.
    Deliberately REPO-wide and not per-merge-ref: we are asking "was this alert
    resolved?", and an alert that has been fixed or dismissed leaves state=open
    entirely. A per-ref query would be one call per PR for a strictly narrower
    question.

    None (the fetch failed) means UNKNOWN, and callers must not read it as "no
    alerts are open" — that would mark every recorded hold stale at once and
    re-derive the whole held population off a single rate-limit blip.
    """
    if repo in _OPEN_ALERT_IDS_CACHE:
        return _OPEN_ALERT_IDS_CACHE[repo]
    ids: set[int] | None
    try:
        out = run(
            [
                "gh", "api", "--paginate",
                f"repos/{repo}/code-scanning/alerts?state=open&per_page=100",
                "--jq", ".[].number",
            ]
        ).stdout
        ids = {int(line) for line in out.split() if line.strip().isdigit()}
    except (subprocess.CalledProcessError, FileNotFoundError, ValueError):
        ids = None
    _OPEN_ALERT_IDS_CACHE[repo] = ids
    return ids


def _reset_open_alert_ids_cache() -> None:
    """Test hook — drop the memoized alert sets. Production never calls this."""
    _OPEN_ALERT_IDS_CACHE.clear()


def recorded_codeql_hold(seen: dict) -> dict | None:
    """The CodeQL veto recorded for this PR's last processed run, or None.

    Prefers the `codeql_hold` written into state by process_one. Falls back to
    reading the run's own review-decision.json via the `run_dir` the entry
    already carries — that is what lets the 17 PRs already trapped when this
    shipped drain without a migration script, since their entries predate the
    field. The fallback is a read of a file the state entry already points at,
    using the loader the queue already uses for the same file.
    """
    hold = seen.get("codeql_hold")
    if isinstance(hold, dict):
        return hold
    run_dir = seen.get("run_dir") or ""
    if not run_dir:
        return None
    doc = load_json_file(Path(run_dir) / "review-decision.json")
    # veto_version="" on purpose. A run that predates this field was decided by
    # a rule we cannot identify, and UNKNOWN must not be spelled as "the version
    # I am running now" — that would compare equal to the current rule and make
    # the version test silently unable to fire, stranding exactly the PRs the
    # backfill exists to reach. "" differs from any real version, so a legacy
    # hold re-derives once and is then stamped for real. Same one-shot migration
    # as arch_hold_stale's unversioned marker.
    return codeql_hold_from_decision(doc, "")


def codeql_hold_from_decision(decision_doc: dict, veto_version: str) -> dict | None:
    """Extract the hold condition from a review-decision.json, or None if the
    run recorded no veto. The single place that knows the decision's shape, so
    process_one (writing) and recorded_codeql_hold (backfilling) cannot drift.

    `veto_version` is passed in rather than resolved here because the two
    callers legitimately know different things: process_one is recording a run
    it just made under the current rule, while the backfill is reading a run
    decided under a rule it cannot name. See recorded_codeql_hold.
    """
    codeql = decision_doc.get("codeql")
    if not isinstance(codeql, dict) or not codeql.get("veto_applied"):
        return None
    precheck = codeql.get("precheck")
    alerts = precheck.get("alerts") if isinstance(precheck, dict) else None
    ids = []
    if isinstance(alerts, list):
        ids = [a["number"] for a in alerts
               if isinstance(a, dict) and isinstance(a.get("number"), int)]
    return {"alert_ids": sorted(set(ids)), "veto_version": veto_version}


def codeql_hold_stale(repo: str, pr: dict, seen: dict, veto_version: str) -> bool:
    """Whether a CodeQL-vetoed PR is due again on an UNCHANGED head.

    The sibling of arch_hold_stale, and it answers the same question for the
    other mechanical hold class. escalation-lib.sh already names these two
    together as mechanical (as against human-judgement) holds, so the
    distinction is the codebase's, not this function's.

      - no recorded veto (incl. no run dir)  -> False (nothing is held here)
      - head has moved                       -> False (first_due_pr's ordinary
                                                path already returns it; this
                                                tier is only for IDLE PRs)
      - stamped veto_version differs          -> True  (the RULE changed, so the
                                                current rule may decide
                                                differently — this is what
                                                drains the backlog when a veto
                                                fix like ga-nlpq9q lands)
      - a recorded alert is no longer open    -> True  (the CONDITION cleared)
      - alert ids unrecorded/empty            -> True  (fails toward review: a
                                                hold whose condition cannot be
                                                verified must not become
                                                permanent, which is the whole
                                                defect class here)
      - otherwise                             -> False (every vetoing alert is
                                                still open under an unchanged
                                                rule — no churn, preserving
                                                gm-tiinr's quota saving)
    """
    hold = recorded_codeql_hold(seen)
    if hold is None:
        return False
    if seen.get("head_sha", "") != pr.get("headRefOid", ""):
        return False
    if veto_version and hold.get("veto_version", "") != veto_version:
        return True
    alert_ids = hold.get("alert_ids")
    if not isinstance(alert_ids, list) or not alert_ids:
        return True
    current = open_alert_ids(repo)
    if current is None:
        # Unknown alert state. The version test above already ran; do not guess
        # at the condition, and above all do not read "unknown" as "resolved".
        return False
    return any(aid not in current for aid in alert_ids)


def rederive_rank(pr: dict) -> int:
    """Sort key within the re-derive tier: MERGEABLE first, CONFLICTING last.

    UNKNOWN sits in the middle on purpose — GitHub computes mergeability lazily,
    so it means "not computed yet", not "not mergeable".
    """
    return {"MERGEABLE": 0, "CONFLICTING": 2}.get(pr.get("mergeable", ""), 1)


def rederive_due(state: dict, now: float) -> tuple[str, dict] | None:
    """The lowest-priority tier: one idle MECHANICAL-hold re-derive, rate-limited.

    Two hold classes qualify — an arch-hold held by a superseded gate
    (gm-ehl3j Finding C) and a CodeQL veto whose rule or alerts have moved
    (gm-ackexu). Both are mechanical: re-running can genuinely change the
    outcome, which is exactly what makes them safe to re-derive and is the line
    escalation-lib.sh already draws against human-judgement holds.

    Only ever called by first_due_pr AFTER every ordinary candidate has been
    exhausted, so this cannot displace real work. Returns the annotated PR
    (_rederive=True) or None. Does not mutate state — the dispatch timestamp is
    stamped by process_one, so `--check` stays side-effect-free. It may now make
    ONE read-only API call per repo (open_alert_ids), memoized, and only when a
    candidate actually carries a recorded CodeQL hold.

    Deliberately sources candidates from _scoped_open_prs(), NOT queued_prs()
    (gm-ouzmyt): queued_prs()'s stale-backlog exemption exists to keep an old,
    quiet PR out of the EXPENSIVE review sweep, but a mechanical hold (arch or
    CodeQL) is exactly the case where re-deriving IS cheap and can retire the
    hold outright -- e.g. old-and-quiet plus arch-hold-on-a-superseded-gate is
    the common shape, and inheriting the stale filter here made every one of
    those PRs permanently unreachable for the one check that could clear them.
    """
    if not REDERIVE_ENABLED:
        return None
    last = float(state.get("last_rederive_ts", 0) or 0)
    if (now - last) < REDERIVE_MIN_INTERVAL_SECONDS:
        return None
    gate_version = arch_gate_version()
    veto_version = codeql_veto_version()
    # Either version alone is enough to run the tier. Bailing on a missing arch
    # gate would have silently disabled the CodeQL half too — the same
    # one-fix-masked-by-another-cache shape this tier exists to prevent.
    if not gate_version and not veto_version:
        return None
    candidates: list[tuple[int, str, int, dict]] = []
    scoped, _denied_skipped = _scoped_open_prs(now)
    for repo, pr in scoped:
        seen = state.get("prs", {}).get(f"{repo}#{pr['number']}", {})
        # Honour the SAME failure discipline as the ordinary path. Without this a
        # permanently-failing PR would win the tier every window and wedge the
        # whole migration behind itself.
        if seen.get("dead_lettered"):
            continue
        if seen.get("last_status") == "failed" and not retry_due(seen, now):
            continue
        if pr_is_conflicting(pr):
            continue
        arch_stale = bool(gate_version) and arch_hold_stale(repo, pr, gate_version)
        # `or` short-circuits, so the CodeQL predicate (and its API call) is only
        # reached for PRs the arch check did not already claim.
        if not (arch_stale or codeql_hold_stale(repo, pr, seen, veto_version)):
            continue
        candidates.append((rederive_rank(pr), repo, pr["number"], pr))
    if not candidates:
        return None
    candidates.sort(key=lambda item: (item[0], item[1], item[2]))
    rank, repo, _, pr = candidates[0]
    annotated = dict(pr)
    annotated["_rederive"] = True
    return repo, annotated


def adoptable_run_for(repo: str, pr: dict) -> tuple[Path, dict, dict] | None:
    """The newest run dir holding a COMPLETE verdict of this PR's CURRENT head.

    Returns (run_dir, decision_doc, publish_doc) or None. Pure read — the caller
    decides what to do with it.

    THE GATE IS runner-status.json phase == "completed", NOT the decision's own
    "status" field. Two post-synthesis gates MUTATE `category` in
    review-decision.json after synthesis first writes it: the CodeQL veto and
    the human-review hold. `write_runner_status "completed"` (review-pr.sh) is
    the LAST status written, after both — so "completed" is the only signal that
    means "every gate that can change this verdict has already run". Adopting a
    run that stopped earlier would record a PRE-VETO category AND mark the PR
    not-due, so nothing would ever revisit it. That is strictly worse than the
    duplicate review adoption exists to prevent.

    This is deliberately the same gate mpr_salvage_completed_run()
    (scripts/review-failure-lib.sh) and classify_dead_letter() already apply,
    including the pr_number/repo cross-check: `runs/latest` is a symlink the
    pipeline rewrites, and adopting another PR's run dir would record one
    contributor's review against another's PR. A fourth, weaker predicate for
    "is this run adoptable" would drift from the other three.

    WHY IT SCANS BACK INSTEAD OF READING ONLY THE NEWEST RUN. latest_run_dir_for
    answers "the newest run that exists", which is the right question for
    dead-letter recovery and the wrong one here. When a retry dies before
    writing a verdict — the gm-iv92na quota class, where synthesis accepts an
    exhausted account's 76-byte refusal as its output — `runs/latest` points at
    the FAILURE while a complete review of the SAME head sits one stamp back.
    Measured 2026-08-22: gascity #5384, #5387 and #5398 are in exactly that
    shape. Newest-only would throw all three paid-for verdicts away and
    re-review forever, which is this bead's own bug wearing a different hat.

    The head match is what keeps the scan safe: an older run on a different head
    reviewed a different diff and is never adopted, however complete it is.
    """
    head = str(pr.get("headRefOid") or "")
    if not head or "/" not in repo:
        return None
    owner, name = repo.split("/", 1)
    number = pr.get("number")
    runs = ARTIFACT_ROOT / f"{owner}-{name}" / f"pr-{number}" / "runs"
    if not runs.is_dir():
        return None
    try:
        # Skip `latest` — it is a symlink to one of the stamps and would make
        # that run appear twice. Stamps are UTC and sort lexically.
        stamps = sorted(
            (c for c in runs.iterdir() if c.is_dir() and c.name != "latest"),
            key=lambda c: c.name, reverse=True,
        )
    except OSError:
        return None
    for run_dir in stamps:
        if str(_read_json(run_dir / "metadata.json").get("headRefOid", "") or "") != head:
            continue
        if _read_json(run_dir / "runner-status.json").get("phase") != "completed":
            continue
        decision = _read_json(run_dir / "review-decision.json")
        if not decision:
            continue
        if str(decision.get("pr_number", "")) != str(number):
            continue
        d_repo = str(decision.get("repo", "") or "")
        if d_repo and d_repo != repo:
            continue
        # Accept the same two key spellings process_one does; an empty category
        # is not a verdict, and an intake-only stub is a paid intake with no
        # synthesis behind it (118 of those on the fleet on 2026-08-22).
        category = decision.get("category") or decision.get("decision", "")
        if not category or category == "intake-only":
            continue
        return run_dir, decision, _read_json(run_dir / "publish-result.json")
    return None


# gm-o3yvhx: categories whose synthesis verdict is not actually actionable
# until the fix-executor pushes a commit. auto-merge is deliberately excluded:
# it never has a fix_commit even when the run finishes cleanly (there is
# nothing to fix), so an empty fix_commit tells us nothing there. Only for
# these two does "no fix_commit" mean anything — see the check in
# adopt_completed_run below.
_SHIP_WITH_FIX_CATEGORIES = ("fix-merge", "cherry-pick")


def adopt_completed_run(
    state: dict, repo: str, pr: dict, found: tuple[Path, dict, dict] | None = None
) -> dict | None:
    """Record an out-of-band review as the queue entry process_one would have written.

    Returns a "failed" entry instead of a "processed" one when the review
    completed but the run never reached a terminal disposition downstream —
    see the gm-o3yvhx check below. Callers must check `last_status` on the
    returned entry rather than assuming a non-None return means "adopted".

    order-queue-state.json has exactly ONE writer — process_one, the dispatcher
    wrapper. The programs that actually review (run-pr.sh, review-pr.sh,
    stack-review.sh) write a full run dir and never touch queue state, so a
    review spawned by any path other than an order tick leaves no entry at all:
    a manual `gc maintainer-pr-review run-pr`, the mpr skill, a stack-review
    member intake, or the winner of a run-lock race whose loser was the tick.
    first_due_pr reads an absent entry as a new PR, so those PRs are due on
    every pass forever. Measured 2026-08-22: 342 PRs with run dirs and no queue
    entry, 199 of them carrying a complete verdict on disk; against the live
    candidate list a first pass adopts 32 and drops the due count 161 -> 129.

    Reconciling here keeps the single-writer invariant that made save_state safe
    to leave as a non-atomic whole-file write. Making the reviewers write queue
    state instead would need locking and an atomic rename in four programs.

    `found` lets a caller that already ran adoptable_run_for pass the result
    through instead of scanning disk twice — reconcile_out_of_band does this
    when checking whether a previously-adopted entry has a newer run to
    re-adopt (gm-a9xewo). Defaults to None: look it up here, same as every
    caller before that.

    Returns the entry written, or None if nothing on disk was adoptable.
    """
    if found is None:
        found = adoptable_run_for(repo, pr)
    if found is None:
        return None
    run_dir, decision, publish = found
    category = decision.get("category") or decision.get("decision", "")
    fix_commit = fix_commit_of(run_dir)

    # gm-o3yvhx: review-pr.sh's "completed" (the gate adoptable_run_for scans
    # for) means synthesis and its two post-hoc gates ran — it says NOTHING
    # about the separate fix-executor/publish stage run-pr.sh drives
    # afterward. A fix-merge/cherry-pick verdict with no fix_commit AND no
    # publish-result.json at all (publish == {}, not merely merged=False)
    # means that stage never reached any disposition of its own — the run
    # was killed/interrupted somewhere between the verdict and a fix commit.
    # _SHIP_WITH_FIX_CATEGORIES already excludes auto-merge, which never has
    # a fix_commit even clean. Any run that DID reach a disposition — merged,
    # or held (human_hold), or any other publish status — writes a non-empty
    # publish["status"] and is correctly left alone below as "processed": the
    # PR is genuinely done, same as process_one's own human_hold handling
    # (see the infra-shaped-hold block above, gm-8zz8qa, for why a *held* PR
    # is deliberately NOT this case).
    #
    # Recording the interrupted case as "processed" is the gm-26ajk/gm-vz8mfa/
    # gm-8zz8qa bug wearing another hat: "processed" is terminal-on-this-head,
    # so first_due_pr never revisits it and a real, actionable verdict sits
    # invisible forever (live instance: gastownhall/gascity#6135). Recording
    # it as a "failed" attempt instead hands it to the SAME ordinary
    # backoff/retry (and eventual dead-letter) every sibling shape above
    # already gets — no new scheduler mechanism. save_state() stays with the
    # CALLER (reconcile_out_of_band batches one per pass), same as every
    # other path through this function; record_failed_attempt never calls it.
    if category in _SHIP_WITH_FIX_CATEGORIES and not fix_commit and not publish.get("status"):
        crossed = record_failed_attempt(
            state, repo, pr, -1, str(run_dir),
            fail_category=category, fail_cause=CAUSE_INTERRUPTED, status="failed",
        )
        if crossed:
            notify_dead_letter(repo, pr, MAX_FAIL_ATTEMPTS, -1, "", state=state)
        return state["prs"][f"{repo}#{pr['number']}"]

    stack = pr.get("_stack") or {"stack_id": pr["number"], "position": 0, "size": 1}
    entry = {
        "head_sha": pr.get("headRefOid", ""),
        "last_status": "processed",
        "run_dir": str(run_dir),
        "decision": category,
        "fix_commit": fix_commit,
        "skipped_reason": decision.get("skipped_reason", ""),
        "mergeable": pr.get("mergeable", ""),
        "publish_status": publish.get("status", ""),
        "publish_mergeable": publish.get("mergeable", ""),
        "publish_merged": bool(publish.get("merged", False)),
        "stack_id": stack.get("stack_id"),
        "stack_position": stack.get("position"),
        "stack_size": stack.get("size"),
        "review_requested": bool(pr.get("_review_requested", False)),
        # The one key process_one does NOT write. An audit has to be able to
        # separate "the dispatcher saw this run" from "the queue inferred it
        # from artifacts", because only the latter can be wrong about a run it
        # did not supervise.
        "adopted": True,
    }
    # gm-ackexu's re-derive tier can only unstick a CodeQL-vetoed PR if the entry
    # records WHAT it is held on. An adopted entry without this is terminal on
    # this head with no way back — which would permanently strand exactly the
    # PRs the net-new veto scope (gm-k79i1u) was built to release. Omitted when
    # no veto was recorded, matching process_one, so ordinary entries keep their
    # shape and the 767KB state file does not grow a null per PR.
    hold = codeql_hold_from_decision(decision, codeql_veto_version())
    if hold is not None:
        entry["codeql_hold"] = hold
    state.setdefault("prs", {})[f"{repo}#{pr['number']}"] = entry
    return entry


def reconcile_out_of_band(state: dict, candidates: list[tuple[str, dict]]) -> int:
    """Adopt every out-of-band verdict on disk, for every candidate. Returns the count.

    THIS IS A FULL PASS, AND THAT IS THE WHOLE POINT. The obvious shape — check
    for an adoptable run inside first_due_pr's selection loop, just before
    returning a PR as due — reconciles nothing, because that loop RETURNS at the
    first due PR. Everything behind it is never examined.

    Measured against live state 2026-08-22 before this was split out: the first
    due PR is gascity#5003, which has no adoptable run, and the recoverable
    verdicts are almost all numbered above it (the queue is ordered by PR
    number). An in-loop adoption therefore adopted exactly ZERO of the 32 this
    pass now recovers, and would keep adopting zero on every 30-minute tick for
    as long as #5003 stayed unreviewed — a fix that runs forever and never fixes
    anything, which is the same silent-no-op shape as the defect it closes.
    tests/test-queue-out-of-band-run.sh::fullpass.adopts_behind_the_blocker is
    the guard, confirmed to fail against an in-loop build.

    Reconciling first, then selecting, also gives the selection loop accurate
    input: a PR adopted this pass is no longer due, so the tick dispatches the
    genuinely-unreviewed PR instead of one it already has a verdict for.

    A MATCHING HEAD DOES NOT MEAN NOTHING CHANGED (gm-a9xewo). The original
    shape of this guard treated "recorded head_sha == live head" as terminal —
    right for a dispatcher-written entry (process_one never sets "adopted", and
    that entry is authoritative forever on this head), wrong for an entry THIS
    function wrote: an out-of-band caller can run again on the same still-open
    head after the first adoption, and that run's artifacts landed on disk
    unseen forever. Measured live 2026-08-30: gascity#5746 alone had accumulated
    7 completed runs behind a single frozen adoption; a fleet-wide sweep the
    same day found 33 adopted entries with more than one completed run on disk
    for their recorded head, i.e. one more repeat run away from freezing the
    same way. This does not change any due/not-due decision — first_due_pr's
    answer for an adopted head was and stays "not due" either way — it only
    fixes the historical record adopt_completed_run's own "adopted" flag exists
    to make auditable in the first place.

    COST. Measured at 47ms for the whole pass over this fleet's candidate list,
    against a ~16s GitHub fetch the tick already pays. It is disk-only: the
    candidate list is already fetched, and adopt_completed_run reads a handful
    of small JSON files per candidate. A PR whose recorded head differs from the
    live head is always scanned, same as before. A PR whose head is unchanged
    and was never adopted (a dispatcher entry) is still skipped with no disk
    touch at all — that is most of a mature queue. Only a PR whose head is
    unchanged AND already adopted now costs one more adoptable_run_for() scan to
    check for a newer run; that scan IS what adopt_completed_run would otherwise
    repeat on the next head change, just paid one tick earlier. The residue that
    never becomes adoptable (intake-only stubs, failed runs) is rescanned each
    tick and is bounded by the number of open PRs, same as before.
    """
    adopted = 0
    for repo, pr in candidates:
        seen = state.get("prs", {}).get(f"{repo}#{pr['number']}", {})
        found = None
        if seen.get("head_sha") == pr.get("headRefOid"):
            # A dispatcher-written entry (no "adopted" key) is authoritative on
            # an unchanged head and is never overwritten or re-marked as
            # adopted — unchanged from before gm-a9xewo. An entry THIS function
            # wrote can still be stale: re-scan for a run newer than the one
            # already recorded, and only fall through to re-adopt when one
            # exists. adoptable_run_for always returns the newest adoptable run,
            # so "found's run_dir == the recorded run_dir" means nothing new
            # landed since the last adoption — leave it untouched, no rewrite.
            if not seen.get("adopted"):
                continue
            found = adoptable_run_for(repo, pr)
            if found is None or str(found[0]) == seen.get("run_dir"):
                continue
        entry = adopt_completed_run(state, repo, pr, found=found)
        if entry is None:
            continue
        adopted += 1
        # gm-o3yvhx: adopt_completed_run returns a "failed" entry, not a
        # "processed" one, when the review completed but the run was
        # interrupted before any fix commit or publish disposition. That is
        # NOT an adoption in the sense the rest of this block describes (there
        # is no verdict to cite, and it WILL be re-reviewed on backoff) — say
        # so plainly instead of falling into the "not re-reviewing" message
        # below, which would be wrong on both counts.
        if entry.get("last_status") == "failed":
            print(
                f"order-review-queue: out-of-band review for {repo}#{pr['number']} "
                f"completed ({entry.get('fail_category') or '?'}) but never reached "
                f"a fix commit or any publish disposition on head "
                f"{str(pr.get('headRefOid'))[:9]} from {entry.get('run_dir')} — "
                f"recording as a failed attempt "
                f"({entry.get('attempt_count')}/{MAX_FAIL_ATTEMPTS}) instead of "
                f"'processed' (gm-o3yvhx); WILL be re-reviewed on backoff",
                file=sys.stderr,
            )
            continue
        if seen.get("adopted"):
            action = "re-adopted a newer"
            cite = f"gm-a9xewo, supersedes {seen.get('run_dir')}"
        else:
            action = "adopted an"
            cite = "gm-ct9y7f"
        print(
            f"order-review-queue: {action} out-of-band review for "
            f"{repo}#{pr['number']} — {entry['decision']} on head "
            f"{str(pr.get('headRefOid'))[:9]} from {entry['run_dir']} "
            f"({cite}); not re-reviewing",
            file=sys.stderr,
        )
    if adopted:
        # Once for the whole pass: save_state is a non-atomic whole-file write of
        # a ~767KB document, and the first tick after this ships has 32
        # adoptions to persist.
        save_state(state)
    return adopted


def _pr_due_for_review(repo: str, pr: dict, seen: dict, now: float) -> bool:
    """True if `pr` (whose previously-recorded state entry is `seen`) is due
    for review right now. Shared by first_due_pr()'s priority scan (tiers -1
    and 0, unconditional every tick) and its sweep scan (tiers 1 and 2,
    cursor-rotated) so the due-ness rules can never drift between the two
    paths. Callers are still responsible for skipping pr_is_conflicting()
    PRs themselves before calling this -- that's an exclusion, not a
    due/not-due answer, and applies identically to both scans.
    """
    if seen.get("head_sha") != pr.get("headRefOid"):
        # New or changed head: due, and any prior failure backoff is reset
        # (a contributor force-push is always retried immediately).
        #
        # EXCEPT when the new head is our own fix-executor's push
        # (gm-tgymm4, 2026-08-29). The run that pushed it already verified
        # and published against it; treating it as a contributor push
        # re-bought the three-model ensemble per fix and usually minted yet
        # another fix — gastownhall/gascity#5153 went four rounds in 30
        # hours and ended in human-hold. A self-pushed head is the SAME
        # head for scheduling: terminal if that run completed, retryable
        # after backoff if it failed, exactly like the branch below. A
        # later contributor push moves the head off fix_commit and is due.
        if not (seen.get("fix_commit") and seen.get("fix_commit") == pr.get("headRefOid")):
            return True
    # A held_for_deploy_gate publish is NOT terminal (ga-7c7fxy): process_one()
    # records last_status="processed" for this outcome even though nothing
    # merged, so without this check the PR is unreachable forever once held.
    # Re-entry requires the gate to have actually cleared since -- checked
    # fresh on every pass -- and this path never dead-letters: a still-held
    # PR has done nothing wrong, so it must not burn attempts.
    if (seen.get("publish_status") == "held_for_deploy_gate"
            and not seen.get("dead_lettered")
            and deploy_gate_cleared(repo, pr)):
        return True
    # A soft_arch_hold publish (gm-r9avmr) is likewise not terminal: layer (d)
    # parks the PR for a short, timed window instead of proceeding, and this
    # is the re-entry once that window elapses. Same non-dead-lettering shape
    # as held_for_deploy_gate just above — a still-held PR has done nothing
    # wrong, so it must not burn attempts either.
    if (seen.get("publish_status") == "soft_arch_hold"
            and not seen.get("dead_lettered")
            and soft_arch_hold_window_elapsed(repo, pr, seen, now)):
        return True
    # Same head as the last processing attempt. A terminal outcome
    # (a recorded decision, human_hold, skip-too-large) is done — skip.
    # A FAILED attempt (gm-ck1a6n) is retryable: skip while dead-lettered or
    # still inside the backoff window; otherwise it's due again.
    if seen.get("last_status") == "failed" and not seen.get("dead_lettered"):
        if retry_due(seen, now):
            return True
    return False


def first_due_pr(
    state: dict, now: float | None = None, adopt: bool = False,
) -> tuple[str, dict] | None:
    """The next PR due for review, or None.

    `adopt` reconciles queue state from the artifacts on disk before declaring a
    PR due (gm-ct9y7f). It defaults to OFF so that `--check` — the cheap "is
    work due?" probe — stays side-effect-free by construction rather than by a
    caller remembering to ask for it. main() turns it on for a real tick.
    """
    now = time.time() if now is None else now
    # ONE fetch, shared by the reconcile pass and the selection loop below.
    # queued_prs() is not memoized and hits the GitHub API per maintained repo.
    candidates = queued_prs()
    if adopt:
        reconcile_out_of_band(state, candidates)

    # gm-au128r follow-up (mayor's rejection of gm-gi8kie, 2026-09-11): tiers
    # -1 (our own already-gated-PASS deploy PR) and 0 (review-requested) must
    # have STRICT precedence over the general sweep, in EVERY repo, on EVERY
    # tick -- scanned here in full, unconditionally, with no cursor involved
    # at all, so the round-robin rotation below can never delay them behind a
    # merely-also-due tier-2 PR. Only tiers 1 (contributor discussion) and 2
    # (general sweep) rotate. Without this split, a single global cursor
    # resting anywhere in a repo's tier-2 region -- entirely plausible after
    # a normal tick -- pushes that repo's OWN tier -1/0 PRs to the very end
    # of the rotated scan (queued_prs() sorts repo primary, tier secondary,
    # so "past this repo's tier-2 block" wraps past its tier -1/0 block too):
    # concretely, PRs #6271/#6274 (tier -1) could wait behind 9 re-released
    # tier-2 fix-merge PRs. See gm-gi8kie's rejection notes for the full
    # trace; test-queue-scheduler-fairness.sh's
    # case_priority_deploy_gate_beats_due_sweep_pr_regardless_of_cursor and
    # case_priority_review_requested_beats_due_sweep_pr_regardless_of_cursor
    # cover this.
    priority = [(r, pr) for r, pr in candidates if pr_tier(pr) <= 0]
    sweep = [(r, pr) for r, pr in candidates if pr_tier(pr) >= 1]

    for repo, pr in priority:
        pr_key = f"{repo}#{pr['number']}"
        seen = state.get("prs", {}).get(pr_key, {})
        if pr_is_conflicting(pr):
            continue
        if _pr_due_for_review(repo, pr, seen, now):
            # No scheduler_cursor update: this scan is fixed and unconditional
            # every tick, never rotated, so there is no "last returned
            # position" to track — and a priority hit must never perturb the
            # sweep's own rotation state either.
            return repo, pr

    # gm-kzri0k: a soft_arch_hold PR (gm-r9avmr) whose window has elapsed is
    # due again per _pr_due_for_review, but it lives in `sweep` (general tier
    # 2, ordinarily) and would otherwise wait for the cursor-rotated scan
    # below to lap all the way back around to it -- one due PR released per
    # tick, and a busy tick has ~26 other due candidates ahead of it in
    # rotation order. Observed live 2026-09-15: PRs parked at
    # 11:26Z/12:01Z/12:50Z still open at 13:36Z, many hours past their
    # 45-minute window, while the queue kept processing other due PRs each
    # tick. These PRs already carry a review verdict (auto-merge or
    # fix-merge) -- releasing one re-uses that verdict
    # (attempt_review_reuse), not a fresh ensemble, so scanning them
    # unconditionally here does not become the "second full ensemble every
    # tick" cost the tier -1/0 split above is also careful to avoid.
    #
    # Scoped to publish_status == "soft_arch_hold" specifically, checked
    # BEFORE calling _pr_due_for_review, not after: _pr_due_for_review()
    # also returns True for an ordinary head-changed or retry-due PR that
    # happens to sit in `sweep`, and scanning THOSE unconditionally here
    # would silently reintroduce the exact starvation bug (gm-voos0) the
    # cursor rotation below exists to fix. Only the soft-arch-hold release
    # itself is exempted from the rotation, nothing else in the general
    # sweep.
    #
    # No scheduler_cursor read or write, matching the priority scan above:
    # this pass is fixed and unconditional every tick, so it has no "last
    # returned position" to track, and a hit here must not perturb the
    # sweep rotation's own state.
    for repo, pr in sweep:
        pr_key = f"{repo}#{pr['number']}"
        seen = state.get("prs", {}).get(pr_key, {})
        if seen.get("publish_status") != "soft_arch_hold" or seen.get("dead_lettered"):
            continue
        if pr_is_conflicting(pr):
            continue
        if _pr_due_for_review(repo, pr, seen, now):
            return repo, pr

    # gm-voos0 Bug B: queued_prs() returns the SAME fixed (repo, tier, number)
    # order every tick, and this loop used to always scan it from the start.
    # A late-sorted PR that keeps becoming due again (failed+retry-due, or a
    # contributor force-push) can then be starved indefinitely by
    # earlier-sorted PRs that keep freshly becoming due themselves in the
    # meantime -- live 2026-09-11: PR 5828 starved 10 days, and 26 of 197
    # candidates ahead of it were themselves due on the probed tick alone.
    # Fix: rotate the scan's start point to just past the last PR actually
    # returned (a round-robin "clock hand"), so any due candidate is reached
    # within one lap instead of being preemptable forever by later arrivals.
    # state["scheduler_cursor"] rides save_state()'s existing generic
    # top-level-key merge protection with no extra plumbing needed -- its own
    # docstring anticipated exactly this key by name.
    #
    # Scoped to `sweep` (tiers 1 and 2) only, per the split above -- the
    # cursor now only ever rotates within the general sweep, never priority.
    cursor = state.get("scheduler_cursor")
    start = 0
    if cursor:
        keys = [f"{c_repo}#{c_pr['number']}" for c_repo, c_pr in sweep]
        if cursor in keys:
            start = keys.index(cursor) + 1
        # else: the cursor's PR left the candidate set since it was set
        # (closed/merged/filtered out/promoted into priority) -- falls
        # through with start=0, i.e. this ONE tick scans the sweep from the
        # top. Not a starvation regression: the cursor re-anchors to a
        # fresh, valid identity the moment any sweep PR is next returned
        # below, so this costs at most a single tick, never a repeat of the
        # unbounded-deferral bug this rotation fixes.
    ordered = sweep[start:] + sweep[:start]
    for repo, pr in ordered:
        pr_key = f"{repo}#{pr['number']}"
        seen = state.get("prs", {}).get(pr_key, {})
        if pr_is_conflicting(pr):
            continue
        if _pr_due_for_review(repo, pr, seen, now):
            state["scheduler_cursor"] = pr_key
            return repo, pr
    # gm-ehl3j Finding C: nothing ordinary is due. ONLY now consider an arch-hold
    # whose gate has since been fixed — see the tier's rationale at the top of the
    # file. Strictly last, so it can never starve the work above it.
    return rederive_due(state, now)


def fix_commit_of(run_dir) -> str:
    """The commit the fix-executor pushed in this run, or ''.

    gm-tgymm4 (2026-08-29): the executor's own push moves the PR head, and the
    queue re-reviewed every head move as if a contributor had pushed — a full
    ensemble re-buy per fix, often minting another fix. Recording the pushed
    commit on the entry is what lets first_due_pr tell the two apart.
    """
    if not run_dir:
        return ""
    doc = load_json_file(Path(str(run_dir)) / "fix-executor.json")
    if doc.get("status") == "applied":
        return str(doc.get("commit") or "")
    return ""


def stub_resynth_due(seen: dict, now: float) -> bool:
    """Whether a recorded queue entry (gm-vz8mfa) is due for stub re-synthesis.

    Two cases:
      - last_status == "processed" with an empty or "intake-only" category: the
        PRE-FIX bug recorded a stub as though it were a real verdict, so it has
        never actually been retried. Always due — there is no backoff clock to
        consult yet, since this will be its first resynthesis attempt.
      - last_status == "incomplete": a PRIOR resynthesis attempt landed on
        another stub. Backed off on the SAME schedule as an ordinary failure
        (retry_due) — counted independently of any ordinary "failed" streak on
        the same PR, since record_failed_attempt keys the streak off the status
        it is called with.

    A dead-lettered entry is never due, in either case.
    """
    if seen.get("dead_lettered"):
        return False
    status = seen.get("last_status")
    if status == "processed":
        category = seen.get("decision", "")
        return not category or category == "intake-only"
    if status == "incomplete":
        return retry_due(seen, now)
    return False


def stub_resynth_batch(
    state: dict, now: float | None = None, limit: int = 1,
) -> list[tuple[str, dict]]:
    """Up to `limit` PRs due for stub re-synthesis (gm-vz8mfa), oldest first.

    ONLY EVER CALLED BY main(), AFTER first_due_pr — ordinary due work, the
    failed-retry backoff, AND the re-derive tier, in that priority order — has
    found NOTHING due. See the STUB-RESYNTH TIER header comment near the top of
    this file for why that makes this strictly the lowest tier, and why it caps
    on a per-tick COUNT rather than re-derive's time-based rate limit.

    Does its own queued_prs() fetch — a SECOND one on this tick, after
    first_due_pr's own — rather than threading first_due_pr's internal
    candidate list out through its return contract. rederive_due already pays
    this same second-fetch cost in the same idle-tick circumstance, so this is
    the existing, accepted shape here, not a new inefficiency.

    Oldest first by the recorded run_dir's path: this pack's run dirs are named
    by UTC timestamp (.../runs/<stamp>/), so lexical order is chronological
    order — there is no dedicated per-entry timestamp field to sort on instead.
    An entry with no run_dir on record sorts first (empty string sorts lowest),
    which only happens for a stub recorded before run_dir bookkeeping existed.
    """
    now = time.time() if now is None else now
    due: list[tuple[str, str, dict]] = []
    for repo, pr in queued_prs():
        pr_key = f"{repo}#{pr['number']}"
        seen = state.get("prs", {}).get(pr_key, {})
        if seen.get("head_sha") != pr.get("headRefOid"):
            # A moved head is already due via first_due_pr's own head_sha
            # branch, tried before this tier is ever reached on the same tick.
            continue
        if not stub_resynth_due(seen, now):
            continue
        due.append((seen.get("run_dir", "") or "", repo, pr))
    due.sort(key=lambda item: item[0])
    picked = due[: max(limit, 0)]
    result: list[tuple[str, dict]] = []
    for _, repo, pr in picked:
        annotated = dict(pr)
        annotated["_stub_resynth"] = True
        result.append((repo, annotated))
    return result


def load_json_file(path: Path) -> dict:
    if not path.exists():
        return {}
    try:
        doc = json.loads(path.read_text())
    except json.JSONDecodeError:
        return {}
    return doc if isinstance(doc, dict) else {}


def tail_text(text: str, max_bytes: int) -> str:
    """Return at most the last `max_bytes` of `text`, UTF-8-safe.

    Captures a bounded tail of a failed run-pr's stderr into the queue state
    (gm-au8o7) so an early failure — which produces no run-dir — is still
    root-causable from order-queue-state.json alone. Truncation is measured in
    UTF-8 bytes (so "~2KB" means bytes) but never splits a multibyte character;
    the head is dropped (the final error/traceback is the most diagnostic part)
    and a truncated result is prefixed with a marker so a reader knows the head
    was elided.
    """
    if not text:
        return ""
    text = text.strip()
    encoded = text.encode("utf-8")
    if len(encoded) <= max_bytes:
        return text
    tail = encoded[-max_bytes:].decode("utf-8", errors="ignore").lstrip()
    return "[truncated]\n" + tail


def notify_dead_letter(
    repo: str, pr: dict, attempts: int, returncode: int, stderr_tail: str = "",
    state: dict | None = None,
) -> None:
    """Best-effort mayor notification when a PR is dead-lettered. The queue runs
    as an order (no mayor/bead hop), so we shell out to `gc mail` and swallow any
    failure — a missing recipient must never abort the queue.

    gm-cyzfs3 asked for two things this notice used not to do.

    ESCALATE ON A MERGEABLE PR. A dead-lettered CONFLICTING PR could not have
    landed anyway; a dead-lettered MERGEABLE one is work that was ready and is now
    invisible — not in the human-hold queue, not failing checks, not blocked, just
    gone. That is the case where the cost is highest and the signal was lowest, so
    it gets its own subject line rather than being one more identical mail.

    SAY WHETHER THE REVIEW IS STILL THERE, AND HOW TO GET IT BACK. Most of these
    are dead-lettered holding a COMPLETE, already-paid-for verdict; the old notice
    said only "it will NOT be re-picked until its head SHA changes", which reads
    as "nothing can be done" and is why 19 accumulated.
    """
    pr_url = pr.get("url") or f"https://github.com/{repo}/pull/{pr['number']}"
    pr_key = f"{repo}#{pr['number']}"
    mergeable = (pr.get("mergeable") or "").upper()

    info = None
    entry = None
    if state is not None:
        entry = state.get("prs", {}).get(pr_key)
        if entry is not None:
            try:
                info = classify_dead_letter(pr_key, entry)
            except Exception:  # noqa: BLE001 — a notice must never abort the queue
                info = None
    if info and not mergeable:
        mergeable = info["mergeable"]

    # gm-vz8mfa: a stub-resynth dead-letter never "failed" in the crash sense —
    # every attempt exited 0 and reached a well-defined intake-only stopping
    # point. Say that, not "failed run-pr attempts", so the mail doesn't read as
    # a mystery to whoever triages it.
    attempt_desc = (
        "attempts that never got past an intake-only stub"
        if entry is not None and entry.get("last_status") == "incomplete"
        else "failed run-pr attempts"
    )
    msg = (
        f"mpr queue dead-lettered {pr_key} after {attempts} {attempt_desc} "
        f"(last exit={returncode}). It will NOT be re-picked until "
        f"its head SHA changes. PR: {pr_url}"
    )
    if mergeable:
        msg += f"\n\nmergeable: {mergeable}"
    if mergeable == "MERGEABLE":
        msg += (
            "\n\nThis PR was MERGEABLE. Nothing was wrong with it — no conflicts, "
            "not failing checks, not held for a human — and it has now been removed "
            "from the review pipeline entirely."
        )
    if info is not None:
        if info["recoverable"]:
            msg += (
                f"\n\nRECOVERABLE: a COMPLETE review is already on disk "
                f"(category={info['category']}). The ensemble cost was paid and the "
                f"verdict is sitting in {info['run_dir']}.\n"
                f"Re-queue it with:\n"
                f"    gc maintainer-pr-review dead-letters --recover {pr_key}"
            )
        else:
            msg += f"\n\nNo reusable review on disk: {info['reason']}."
    msg += (
        "\n\nSee every dead-lettered PR, with recoverability:\n"
        "    gc maintainer-pr-review dead-letters"
    )
    # gm-au8o7: inline the failed run's stderr tail so the first human to read
    # the mail can root-cause without digging into state or run-dirs.
    if stderr_tail:
        msg += f"\n\nLast stderr (tail):\n{stderr_tail}"
    sys.stderr.write(f"order-review-queue: {msg}\n")
    try:
        subject = (
            f"[mpr] ALERT: dead-lettered a MERGEABLE PR — {pr_key}"
            if mergeable == "MERGEABLE"
            else f"[mpr] queue dead-letter {pr_key}"
        )
        subprocess.run(
            ["gc", "mail", "send", "mayor", subject, msg],
            capture_output=True, text=True, cwd=str(CITY), timeout=30,
        )
    except Exception:  # noqa: BLE001 — notification is best-effort
        pass


def record_deferred_attempt(state: dict, repo: str, pr: dict,
                            now: float | None = None) -> None:
    """Book a run-pr exit 8 (DEFERRED — the intake negative cache declined to
    spend) without counting it as a failure.

    run-pr exits 8 when it refuses to buy an intake it already knows is bad at
    this head. That is a saving we chose, not a defect of the PR, so it must not
    move the PR toward a dead-letter — otherwise thrift ejects PRs, which is the
    §10 bug wearing a different hat.

    The last-attempt clock IS refreshed. Without that, the backoff window stays
    expired and every subsequent tick re-picks the PR and re-spawns run-pr just
    to be told 'no' again — cheap per tick, but a loop.
    """
    now = time.time() if now is None else now
    pr_key = f"{repo}#{pr['number']}"
    entry = state.setdefault("prs", {}).get(pr_key)
    if not entry:
        return
    entry["last_attempt_ts"] = now
    entry["last_deferred_ts"] = now


def record_failed_attempt(
    state: dict, repo: str, pr: dict, returncode: int, run_dir: str,
    stderr_tail: str = "", fail_category: str = "", fail_cause: str = "",
    now: float | None = None, status: str = "failed",
) -> bool:
    """Record a failed (or, per `status`, otherwise non-terminal) run-pr
    attempt with backoff/dead-letter bookkeeping and return True if this
    attempt crossed the dead-letter threshold.

    A new head resets the attempt counter; consecutive attempts on the SAME
    head with the SAME `status` increment it. Before gm-ck1a6n a failure left
    no state at all, so the PR was re-picked on every cycle.

    gm-vz8mfa: `status` lets a caller record a non-terminal outcome under a
    label other than "failed" (e.g. "incomplete" for an intake-only stub) so
    its consecutive-attempt streak, backoff, and dead-letter crossing are
    counted independently of any ordinary "failed" streak on the same PR —
    a crash and a well-understood stub are different situations and neither
    should reset or inherit the other's count. Every mechanic below (backoff
    schedule, MAX_FAIL_ATTEMPTS, the §7 capacity exemption) applies identically
    regardless of which status is passed.
    """
    now = time.time() if now is None else now
    pr_key = f"{repo}#{pr['number']}"
    prs = state.setdefault("prs", {})
    seen = prs.get(pr_key, {})
    head = pr.get("headRefOid", "")
    if seen.get("head_sha") == head and seen.get("last_status") == status:
        attempts = int(seen.get("attempt_count", 0) or 0) + 1
    else:
        attempts = 1
    # THE §7 RULE. A dead-letter asserts something about the PULL REQUEST. When
    # the failure was our own capacity, we hold no such evidence — so count the
    # attempt (the backoff still grows, and it is capped) but never make the
    # assertion. Capacity comes back; the PR is picked up again by itself.
    #
    # gm-fd2pxd: CONFLICTING gets the same exemption for the opposite reason —
    # here we DO have evidence, and it says "not yet reviewable", not
    # "unknown". A dead-letter only clears by hand (see clear-hold below); a
    # conflicting PR clears itself the moment the contributor rebases (a new
    # head_sha resets attempts to 1 above, same as any other force-push).
    # Dead-lettering it would trade a self-healing wait for a stuck one.
    dead = attempts >= MAX_FAIL_ATTEMPTS and fail_cause not in (CAUSE_CAPACITY, CAUSE_CONFLICTING)
    if attempts >= MAX_FAIL_ATTEMPTS and fail_cause == CAUSE_CAPACITY:
        print(
            f"order-review-queue: {pr_key} has failed {attempts}x but every"
            f" signal is OURS (cause={fail_cause}) — NOT dead-lettering."
            f" It will retry on backoff until our capacity returns (INCIDENT §7/§10).",
            file=sys.stderr,
        )
    elif attempts >= MAX_FAIL_ATTEMPTS and fail_cause == CAUSE_CONFLICTING:
        print(
            f"order-review-queue: {pr_key} has failed {attempts}x but GitHub"
            f" reports it CONFLICTING (cause={fail_cause}) — NOT dead-lettering."
            f" It will retry on backoff until the contributor rebases (gm-fd2pxd).",
            file=sys.stderr,
        )
    stack = pr.get("_stack") or {"stack_id": pr["number"], "position": 0, "size": 1}
    prs[pr_key] = {
        "head_sha": head,
        "last_status": status,
        "attempt_count": attempts,
        "last_attempt_ts": now,
        "last_returncode": returncode,
        # gm-au8o7: diagnosability breadcrumbs so a dead-letter can be
        # root-caused from state alone. stderr_tail is the bounded tail of the
        # failed run-pr's stderr — the ONLY artifact when run-pr fails early,
        # before it creates a run-dir. fail_category is the review category
        # run-pr had resolved if it got as far as writing review-decision.json
        # before failing (e.g. decided fix-merge, then the push failed); "" when
        # it never reached a decision.
        "stderr_tail": stderr_tail,
        "fail_category": fail_category,
        # WHY it failed, as opposed to fail_category's "what verdict had it
        # reached". Persisted so a dead-letter can be audited without re-reading
        # the run dir, and so the listing can show whether it was ever the PR's
        # fault at all.
        "fail_cause": fail_cause or CAUSE_UNKNOWN,
        "dead_lettered": dead,
        "run_dir": run_dir,
        "decision": "",
        "mergeable": pr.get("mergeable", ""),
        "stack_id": stack.get("stack_id"),
        "stack_position": stack.get("position"),
        "stack_size": stack.get("size"),
        "review_requested": bool(pr.get("_review_requested", False)),
    }
    return dead and not seen.get("dead_lettered")


def process_one(repo: str, pr: dict, state: dict) -> int:
    pr_key = f"{repo}#{pr['number']}"
    head = pr.get("headRefOid", "")

    # gm-wim28o: an in_flight_since marker still sitting on this entry, for
    # THIS SAME head, means the previous attempt was stamped (see the eager
    # stamp before subprocess.run below) but never reached any of this
    # function's normal return paths — an order-level kill took the whole
    # tree, including this process, before it could record anything. Book it
    # retroactively as an ordinary failed attempt before starting the new one.
    #
    # Guard on the RECORDED head, not just presence: first_due_pr returns a PR
    # as due on a head change regardless of in-flight markers, so a push that
    # landed after the crash would otherwise get a phantom failure recorded
    # against a head it was never attempted against. A mismatched (or absent)
    # in_flight_head_sha means the marker is stale — drop through to normal
    # processing, same as any other head change starting a clean slate.
    prior = state.get("prs", {}).get(pr_key, {})
    if prior.get("in_flight_since") and prior.get("in_flight_head_sha") == head:
        crossed = record_failed_attempt(
            state, repo, pr, -1, "",
            fail_cause=CAUSE_INTERRUPTED, status="failed",
        )
        save_state(state)
        if crossed:
            notify_dead_letter(repo, pr, MAX_FAIL_ATTEMPTS, -1, "", state=state)

    # gm-ehl3j Finding C: stamp the re-derive clock BEFORE the run, not after.
    # The bound is on re-derives STARTED, so a run that fails or hangs still
    # spends its slot — otherwise a PR that dies mid-ensemble would let the next
    # tick start another immediately and the "one per window" bound would only
    # hold for runs that succeed. Saved eagerly so the stamp survives a crash in
    # the subprocess below.
    if pr.get("_rederive"):
        state["last_rederive_ts"] = time.time()
        save_state(state)
        print(
            f"re-deriving arch-hold on {pr_key}: held by a superseded gate "
            f"(mergeable={pr.get('mergeable', '?')}); the ensemble decides again "
            f"and the hold stands unless the current gate clears it"
        )
    cmd = [
        "gc",
        "maintainer-pr-review",
        "run-pr",
        "--pr",
        pr["url"],
    ]
    # gc passes the global --city flag through to pack-defined command scripts,
    # which fail their argv parser. Use cwd instead so gc walks up to find the city.
    env = None
    if pr.get("_stub_resynth"):
        # gm-vz8mfa: without this, run-pr's stack-aware path hits
        # stack-review.sh's whole-stack synthesis cache — keyed only on member
        # PR numbers + head_oids, which this resynthesis attempt does not
        # change — and hands back the SAME stale intake-only stub untouched.
        # This is the only way this script can force that cache bypass through
        # run-pr's normal dispatch; see attempt_stack_aware_review in
        # commands/run-pr.sh for the consuming side.
        env = {**os.environ, "GC_MPR_STACK_REVIEW_FORCE": "1"}
    # gm-wim28o: stamp and save BEFORE the subprocess call, same reasoning as
    # the _rederive stamp above — this is the only write that can survive an
    # order-level kill of this process. setdefault preserves whatever the
    # entry already carries (head_sha/last_status/attempt_count from the last
    # COMPLETED attempt) so the retroactive booking above sees accurate prior
    # state if THIS attempt is also interrupted.
    in_flight = state.setdefault("prs", {}).setdefault(pr_key, {})
    in_flight["in_flight_since"] = time.time()
    in_flight["in_flight_head_sha"] = head
    save_state(state)
    result = subprocess.run(cmd, capture_output=True, text=True, cwd=str(CITY), env=env)
    sys.stdout.write(result.stdout)
    sys.stderr.write(result.stderr)

    if result.returncode == SKIP_DUPLICATE_RUN:
        # gm-68f0gw: a concurrent run-pr already holds this PR's lock. Not a
        # failure and not a completed review — leave this PR's state untouched
        # and do NOT dead-letter it. Returning 0 keeps the order tick green.
        #
        # This used to say "the winning run records the real outcome", which was
        # false and is the defect gm-ct9y7f was filed for: the winning run
        # records ARTIFACTS, and only process_one writes queue state. Unless the
        # winner was itself an order tick, nothing recorded anything and this PR
        # stayed due forever. What actually closes the loop now is adoption —
        # first_due_pr(adopt=True) picks the winner's completed verdict up off
        # disk on a later tick.
        #
        # gm-wim28o: this run never happened (the lock loss is detected before
        # run-pr does any real work), so the in_flight marker this attempt
        # stamped must go — left in place it would misread as an interrupted
        # attempt on the next entry for this pr_key.
        state["prs"][pr_key].pop("in_flight_since", None)
        state["prs"][pr_key].pop("in_flight_head_sha", None)
        save_state(state)
        return 0

    if result.returncode == SKIP_DRAFT_PR:
        # gm-5o725f: run-pr refused before intake because the PR is a draft.
        # pr_in_scope() already excludes drafts from queued_prs(), so this only
        # fires on the narrow TOCTOU race described above SKIP_DRAFT_PR's
        # definition. Not a failure of ours or a defect of the PR — leave state
        # untouched and do NOT dead-letter: the PR re-enters normally, through
        # the SAME pr_in_scope() filter, once it is marked ready again.
        print(
            f"order-review-queue: {pr_key} is a draft (run-pr exit {SKIP_DRAFT_PR}) — "
            f"refused before intake, no model calls spent, not counted as a failure",
            file=sys.stderr,
        )
        state["prs"][pr_key].pop("in_flight_since", None)
        state["prs"][pr_key].pop("in_flight_head_sha", None)
        save_state(state)
        return 0

    run_dir = ""
    for line in reversed(result.stdout.splitlines()):
        stripped = line.strip()
        if stripped:
            run_dir = stripped
            break

    if result.returncode == 8:
        # DEFERRED, not failed: run-pr's intake negative cache declined to spend
        # on a head it already knows is bad. Booking this as a failed attempt
        # would march the PR toward a dead-letter for a cost WE avoided.
        print(
            f"order-review-queue: {pr_key} deferred by the intake negative cache "
            f"(run-pr exit 8) — no model calls spent, not counted as a failure",
            file=sys.stderr,
        )
        record_deferred_attempt(state, repo, pr)
        # gm-wim28o: record_deferred_attempt mutates the entry in place rather
        # than replacing it (unlike the failure/success paths below), so the
        # in_flight marker this attempt stamped needs an explicit pop here too.
        state["prs"][pr_key].pop("in_flight_since", None)
        state["prs"][pr_key].pop("in_flight_head_sha", None)
        save_state(state)
        return 0

    if result.returncode != 0:
        # Record the failure with backoff/dead-letter bookkeeping and PERSIST it,
        # so first_due_pr stops re-picking this PR every cycle (gm-ck1a6n). Keep
        # run_dir only if it's a real directory — a failed run's last stdout line
        # may be an error message rather than a path.
        fail_run_dir = run_dir if (run_dir and Path(run_dir).is_dir()) else ""
        # gm-au8o7: capture diagnostics so the dead-letter is root-causable from
        # state alone. The stderr tail is the only breadcrumb when run-pr fails
        # early (no run-dir). If run-pr DID get as far as writing a decision
        # before failing, record the category it resolved.
        stderr_tail = tail_text(result.stderr, STDERR_TAIL_BYTES)
        fail_category = ""
        if fail_run_dir:
            decision_doc = load_json_file(Path(fail_run_dir) / "review-decision.json")
            fail_category = decision_doc.get("category") or decision_doc.get("decision", "")
        fail_cause = classify_failure_cause(repo, pr["number"], stderr_tail)
        crossed = record_failed_attempt(
            state, repo, pr, result.returncode, fail_run_dir,
            stderr_tail=stderr_tail, fail_category=fail_category,
            fail_cause=fail_cause,
        )
        save_state(state)
        if crossed:
            notify_dead_letter(repo, pr, MAX_FAIL_ATTEMPTS, result.returncode, stderr_tail,
                               state=state)
        return result.returncode

    decision = ""
    skipped_reason = ""
    publish_status = ""
    publish_mergeable = ""
    publish_merged = False
    publish_reason = ""
    codeql_hold = None
    if run_dir:
        run_path = Path(run_dir)
        decision_doc = load_json_file(run_path / "review-decision.json")
        # review-decision.json uses "category" (auto-merge | fix-merge |
        # cherry-pick | request-changes | close-superseded | skip-too-large).
        # Older runs may have stored a "decision" key — accept either.
        decision = decision_doc.get("category") or decision_doc.get("decision", "")
        # gm-ck1a6n: surface why a terminal skip happened (e.g. "too-large").
        skipped_reason = decision_doc.get("skipped_reason", "")

        publish_doc = load_json_file(run_path / "publish-result.json")
        publish_status = publish_doc.get("status", "")
        publish_mergeable = publish_doc.get("mergeable", "")
        publish_merged = bool(publish_doc.get("merged", False))
        # gm-8zz8qa: escalate_to_human_hold() (run-pr.sh) writes the exact
        # reason string it was called with into this file's "reason" field —
        # the only place that text reaches this side of the pipeline. Used
        # below to tell an infra-shaped hold apart from a genuine one.
        publish_reason = publish_doc.get("reason", "")

        # gm-ackexu: persist WHAT this PR is mechanically held on, so the
        # re-derive tier can tell later whether the hold still applies. Absent
        # for every run that recorded no veto, which is the common case.
        codeql_hold = codeql_hold_from_decision(decision_doc, codeql_veto_version())

    # ---------- incomplete run (gm-26ajk) / intake-only stub (gm-vz8mfa) ----------
    #
    # run-pr can exit 0 with a run dir but WITHOUT review-decision.json: the
    # ensemble degrades, then synthesis dies because every Claude account is
    # rate-limited. Observed verbatim on gascity#4783 and #4614:
    #   "[model-router] all accounts at weight 0 (all rate-limited?);
    #    picking first enabled and letting upstream handle failure"
    #
    # Recording that as "processed" is the bug. "processed" is TERMINAL ON THIS
    # HEAD by design, so the queue never re-picks the PR — it sits with no
    # verdict, no hold, and no category, which is indistinguishable from
    # "reviewed and awaiting a human". #4783 sat three days that way; when it was
    # finally re-run it merged ITSELF with zero human input.
    #
    # That is the engine of the hold backlog, not a side effect of it: quota
    # kills synthesis -> the PR is marked done -> it looks blocked on a human ->
    # builders re-verify it every cycle -> more quota burned -> more synthesis
    # deaths.
    #
    # gm-vz8mfa: an "intake-only" decision is the same shape of bug wearing a
    # different cause. stack-review.sh's per-member loop writes exactly that
    # category when it buys a member's intake but stack-wide synthesis never
    # produces a verdict for it (a blocked sibling, an incomplete cache, or
    # synthesis simply not invoked for the stack yet) — a well-defined stopping
    # point, not a crash, but just as terminal-looking and just as wrong to
    # record as "processed": order-review-queue.py treated it as such, so 118
    # PRs sat holding a paid intake with no verdict, permanently invisible to
    # the queue.
    #
    # Neither case completed, so both are recorded non-terminally and retried,
    # but kept as DISTINCT statuses ("failed" vs "incomplete") rather than
    # folded into one: a retry of a stub must force stack-review.sh's
    # whole-stack cache to bypass a stale hit (see the _stub_resynth env=
    # above), an ordinary retry must not, and a human triaging dead-letters
    # benefits from knowing which bucket a PR is stuck in. Each status backs
    # off and dead-letters on its OWN attempt count — record_failed_attempt
    # keys the consecutive-attempt streak off the status it is called with —
    # so a crash on a PR previously stuck at intake-only does not inherit or
    # reset that PR's stub count, and vice versa.
    #
    # Deliberately keyed on the DECISION FILE for the no-decision case, and
    # additionally on the literal "intake-only" category for the stub case:
    # every OTHER category — including a terminal skip like skip-too-large —
    # is a real, completed verdict and must stay processed, or the queue would
    # re-review it forever.
    is_stub = decision == "intake-only"
    if run_dir and (not decision or is_stub):
        stderr_tail = tail_text(result.stderr, STDERR_TAIL_BYTES)
        status = "incomplete" if is_stub else "failed"
        reason = (
            "landed on an intake-only stub — no stack-wide synthesis has run "
            "for it yet"
            if is_stub else
            "produced NO review-decision.json"
        )
        print(
            f"order-review-queue: {pr_key} run {reason} ({run_dir}) — recording "
            f"as {status!r}, not 'processed', so it is retried instead of "
            f"stranded (gm-26ajk, gm-vz8mfa)",
            file=sys.stderr,
        )
        crossed = record_failed_attempt(
            state, repo, pr, 0, run_dir,
            stderr_tail=stderr_tail, fail_category=decision,
            fail_cause=(
                CAUSE_INTAKE_ONLY_STUB if is_stub
                else classify_failure_cause(repo, pr["number"], stderr_tail)
            ),
            status=status,
        )
        save_state(state)
        if crossed:
            notify_dead_letter(repo, pr, MAX_FAIL_ATTEMPTS, 0, stderr_tail, state=state)
        return 0

    # ---------- infra-shaped human-hold (gm-8zz8qa) ----------
    #
    # A human-hold is ordinarily a genuine, completed verdict (synthesis chose
    # fix-merge/cherry-pick, then a mechanical or judgement veto held it) and
    # "processed" — terminal-on-this-head — is the right recording for that:
    # the PR is done, a human decides what happens next.
    #
    # But 10 catalogued cases (gm-8zz8qa) are a DIFFERENT shape: the
    # fix-executor itself died infra-style (clone_failed, or a model call
    # returning empty output) on both its initial attempt AND run_fix_executor's
    # own single in-process retry (gm-x6r19t), and deep-review's follow-up
    # attempt(s) fared no better. escalate_to_human_hold() is still the right
    # call for that — see run-pr.sh's mpr_fx_infra_hold_reason(), which is
    # exactly what stamps the low-cardinality "infra-failure: ..." prefix onto
    # the reason text in this case, in place of a generic hold reason. Every
    # one of its side effects (mayor mail, mpr-hold-triage bead, hold-notice
    # dedup, merge-block on our own PRs) is unchanged and still fires here —
    # this block only changes how THIS QUEUE'S OWN bookkeeping treats the
    # outcome afterward.
    #
    # Recording it as "processed" strands the PR exactly like the gm-26ajk
    # case above: first_due_pr treats "processed" as terminal-on-this-head, so
    # only a human running `clear-hold` would ever re-queue it — for what is
    # often a transient provider hiccup with nothing wrong with the PR at all.
    # Recording it as a "failed" attempt instead means first_due_pr's ordinary
    # backoff retry (1h, 2h, 4h, ... — see backoff_seconds) picks it back up on
    # its own, and it only actually dead-letters (CAUSE_FX_INFRA — see its
    # definition for why this gets no §7-style exemption) if it keeps dying
    # the same way after hours of retries, at which point the standing mayor
    # notice already covers the human side and dead-lettering just stops the
    # queue from re-spending on it forever.
    #
    # gm-9hkg42: one sub-case of "infra-failure: " is push-denial-lib.sh's
    # local_guard_blocked text, marked by its own literal "push-blocked (LOCAL
    # GUARD)" substring — a fix that was applied AND VERIFIED, where only the
    # local push-ownership-guard couldn't reach bd/Dolt. That is a materially
    # better outcome than the fix-executor dying outright (CAUSE_FX_INFRA's
    # original case): the work is done and banked as a bundle, not lost. Both
    # get the identical retry/backoff/dead-letter treatment below — the split
    # is purely so the dead-letter listing and hold-bead labels (see
    # escalate_to_human_hold's mpr-hold-recoverable label) can tell them apart
    # without a human re-reading the stored reason string.
    if run_dir and publish_status == "human_hold" and publish_reason.startswith("infra-failure: "):
        stderr_tail = tail_text(result.stderr, STDERR_TAIL_BYTES)
        fail_cause = (
            CAUSE_PUSH_GUARD_INFRA
            if "push-blocked (LOCAL GUARD)" in publish_reason
            else CAUSE_FX_INFRA
        )
        print(
            f"order-review-queue: {pr_key} human-hold is infra-shaped "
            f"({publish_reason!r}) — recording as 'failed', not 'processed', "
            f"so it is retried on backoff instead of stranded until a human "
            f"runs clear-hold (gm-8zz8qa); the mayor notice/triage bead "
            f"escalate_to_human_hold already filed stand unchanged",
            file=sys.stderr,
        )
        crossed = record_failed_attempt(
            state, repo, pr, 0, run_dir,
            stderr_tail=stderr_tail, fail_category=decision,
            fail_cause=fail_cause,
            status="failed",
        )
        save_state(state)
        if crossed:
            notify_dead_letter(repo, pr, MAX_FAIL_ATTEMPTS, 0, stderr_tail, state=state)
        return 0

    # ---------- publish-retry human-hold (gm-8a6h0t) ----------
    #
    # A sibling shape to the infra-shaped block above, but NOT infra.
    # push-denial-lib.sh's mpr_push_denial_hold_reason() stamps a
    # "publish-retry: ..." prefix on two classes: stale_lease (the
    # contributor pushed since our checkout — a fresh run re-checks out and
    # can succeed) and the default/transient catch-all (a generic
    # network/publish hiccup). Both already promise a retry in their own
    # prose; until this block, nothing in the queue ever consumed that
    # promise, so these holds were recorded as "processed" — first_due_pr's
    # terminal-on-this-head status — and sat until a human ran `clear-hold`,
    # exactly the gm-8zz8qa/gm-9hkg42 stranding shape, for what the hold text
    # itself already says is retryable.
    #
    # Recording it as a "failed" attempt instead means first_due_pr's
    # ordinary backoff retry (1h, 2h, 4h, ... — see backoff_seconds) picks it
    # back up on its own, and it only actually dead-letters
    # (CAUSE_PUBLISH_RETRY — see its definition for why this gets no
    # §7-style exemption) if it keeps dying the same way after hours of
    # retries, at which point the standing mayor notice already covers the
    # human side and dead-lettering just stops the queue from re-spending on
    # it forever.
    #
    # Deliberately ONE cause for both stale_lease and default/transient
    # rather than splitting them: the "publish-retry: " prefix text is
    # identical for both (mpr_push_denial_hold_reason has no other
    # distinguishing marker to key on without fragile prose-matching), and
    # their queue-side NEED is identical too — every future run-pr.sh
    # invocation does its own fresh checkout regardless of when the queue
    # re-picks the PR, so standard backoff serves stale_lease's
    # "re-checkout and retry" just as well as an immediate re-run would.
    # Revisit only if evidence shows otherwise.
    if run_dir and publish_status == "human_hold" and publish_reason.startswith("publish-retry: "):
        stderr_tail = tail_text(result.stderr, STDERR_TAIL_BYTES)
        print(
            f"order-review-queue: {pr_key} human-hold promises a "
            f"publish-retry ({publish_reason!r}) — recording as 'failed', "
            f"not 'processed', so it is retried on backoff instead of "
            f"stranded until a human runs clear-hold (gm-8a6h0t); the mayor "
            f"notice/triage bead escalate_to_human_hold already filed stand "
            f"unchanged",
            file=sys.stderr,
        )
        crossed = record_failed_attempt(
            state, repo, pr, 0, run_dir,
            stderr_tail=stderr_tail, fail_category=decision,
            fail_cause=CAUSE_PUBLISH_RETRY,
            status="failed",
        )
        save_state(state)
        if crossed:
            notify_dead_letter(repo, pr, MAX_FAIL_ATTEMPTS, 0, stderr_tail, state=state)
        return 0

    # ---------- ship-with-fix verdict, no fix commit, no publish disposition
    # at all (gm-1mzotl) ----------
    #
    # Sibling gap to adopt_completed_run's gm-o3yvhx check, but for THIS
    # QUEUE'S OWN processing path rather than out-of-band adoption. A
    # fix-merge/cherry-pick verdict reaches here with a real decision (so the
    # gm-26ajk/gm-vz8mfa block above didn't fire) and a publish_status that is
    # not "human_hold" — not because it was resolved, but because
    # publish-result.json was never written at all (the fix-executor died,
    # e.g. a gc restart mid model-call, before reaching ANY disposition). The
    # two human-hold blocks above don't fire either, since both require
    # publish_status == "human_hold". Nothing stops the fall-through to the
    # default "processed" write below, which is terminal-on-this-head:
    # first_due_pr never revisits it and a real, actionable verdict sits
    # invisible forever. Live instances: #5413, #5586 (recorded by THIS path,
    # not adoption — confirming the 09-08 fix below only covered
    # reconcile_out_of_band). Same remedy as gm-o3yvhx: record as a "failed"
    # attempt so ordinary backoff/retry/dead-letter picks it up, no new
    # scheduler mechanism.
    fix_commit = fix_commit_of(run_dir) if run_dir else ""
    if decision in _SHIP_WITH_FIX_CATEGORIES and not fix_commit and not publish_status:
        stderr_tail = tail_text(result.stderr, STDERR_TAIL_BYTES)
        print(
            f"order-review-queue: {pr_key} run produced a {decision!r} verdict "
            f"but no fix commit and no publish disposition ({run_dir}) — "
            f"recording as 'failed', not 'processed', so it is retried instead "
            f"of stranded (gm-1mzotl, sibling to gm-o3yvhx)",
            file=sys.stderr,
        )
        crossed = record_failed_attempt(
            state, repo, pr, 0, run_dir,
            stderr_tail=stderr_tail, fail_category=decision,
            fail_cause=CAUSE_INTERRUPTED,
            status="failed",
        )
        save_state(state)
        if crossed:
            notify_dead_letter(repo, pr, MAX_FAIL_ATTEMPTS, 0, stderr_tail, state=state)
        return 0

    # gm-b2hf31 phase 1: persist the stack grouping for this PR. Metadata
    # only — phases 2-3 (stack-aware synthesis + bottom-to-top publish)
    # will consume stack_id / position / size. Defaults to a stack-of-one
    # for PRs queued before the annotation existed.
    stack = pr.get("_stack") or {"stack_id": pr["number"], "position": 0, "size": 1}

    state.setdefault("prs", {})[pr_key] = {
        "head_sha": pr.get("headRefOid", ""),
        # gm-ck1a6n: a successful run is terminal-on-this-head. The explicit
        # marker distinguishes it from a "failed" entry (which first_due_pr
        # retries after backoff) and clears any prior failure bookkeeping.
        "last_status": "processed",
        "run_dir": run_dir,
        "decision": decision,
        # gm-tgymm4: the executor's pushed commit, so a head that moved only
        # because WE pushed is not re-reviewed as a contributor push.
        "fix_commit": fix_commit,
        "skipped_reason": skipped_reason,
        "mergeable": pr.get("mergeable", ""),
        "publish_status": publish_status,
        "publish_mergeable": publish_mergeable,
        "publish_merged": publish_merged,
        "stack_id": stack.get("stack_id"),
        "stack_position": stack.get("position"),
        "stack_size": stack.get("size"),
        # gm-hhtva0v: persist the tier-1 flag so a subsequent audit can
        # confirm a review-requested PR was actually picked ahead of the
        # general sweep on this run.
        "review_requested": bool(pr.get("_review_requested", False)),
    }
    # ga-8kmwxs: skip-too-large is a DETERMINISTIC, STRUCTURAL verdict — the
    # diff or assembled payload is over a hard ceiling — not a transient
    # ensemble failure, so nothing about retrying it changes the outcome
    # unless the head SHA moves, which already resets this entry from
    # scratch. It dead-letters on the FIRST occurrence rather than waiting on
    # record_failed_attempt's 5-strike gate (which this "processed" branch
    # never calls at all), and carries CAUSE_TOO_LARGE so `dead-letters`
    # explains why instead of the entry being invisible to it entirely.
    # Written only for this one category, so every other decision's entry
    # keeps its existing shape.
    if decision == "skip-too-large":
        state["prs"][pr_key]["dead_lettered"] = True
        state["prs"][pr_key]["fail_cause"] = CAUSE_TOO_LARGE
    # Written only when a veto was recorded, so an ordinary entry keeps its
    # existing shape and order-queue-state.json does not grow a null per PR.
    if codeql_hold is not None:
        state["prs"][pr_key]["codeql_hold"] = codeql_hold
    save_state(state)
    return 0


def prune_closed_failed_entries(state: dict) -> list[str]:
    """Drop never-resolving failure/dead-letter entries for PRs that have since
    CLOSED (gm-au8o7), so order-queue-state.json doesn't read as a phantom
    backlog.

    A failed/dead-lettered entry only clears when its PR's head SHA moves (a
    force-push is retried; MAX_FAIL_ATTEMPTS on one head dead-letters it). A PR
    that is CLOSED or MERGED never moves its head, so its entry sticks forever.
    first_due_pr only iterates OPEN PRs, so these entries are never actually
    consulted — they are pure cruft that misleads a human reading the state file
    into seeing a live backlog that isn't there.

    Deliberately narrow:
      - Only FAILED/INCOMPLETE/dead-lettered entries are eligible ("incomplete"
        is the gm-vz8mfa stub-resynth status — the same never-resolves-once-
        closed shape as "failed", just a different label). A "processed" entry
        for a closed PR is benign audit history (it records the decision
        reached), so it is left in place.
      - Only repos in the CURRENT scope (repos_from_env) are checked; an entry
        for a repo we no longer maintain is left untouched — we can't confirm it.
      - An entry is pruned only when its PR is confirmably ABSENT from its repo's
        OPEN-PR set, built from fetch_open_prs (UNFILTERED: a still-open PR that
        merely went draft or out-of-author-scope is in the set, so it is kept).

    Fail-safe: this is cosmetic and must never change which PRs get reviewed. If
    listing a repo's open PRs fails (e.g. gh down), that repo is skipped and
    nothing in it is pruned — a transient outage can never clear a live
    dead-letter. Returns the pruned pr_keys (for logging/tests).

    Cheap by default: returns immediately with NO gh calls when there are no
    failed/dead entries (the common case), and only lists repos that actually
    carry such an entry.
    """
    prs = state.get("prs", {})
    candidates = [
        key for key, entry in prs.items()
        if entry.get("last_status") in ("failed", "incomplete") or entry.get("dead_lettered")
    ]
    if not candidates:
        return []
    scoped = set(repos_from_env())
    repos_to_check = sorted({
        key.rsplit("#", 1)[0]
        for key in candidates
        if "#" in key and key.rsplit("#", 1)[0] in scoped
    })
    open_keys: set[str] = set()
    checked: set[str] = set()
    for repo in repos_to_check:
        try:
            for pr in fetch_open_prs(repo):
                open_keys.add(f"{repo}#{pr['number']}")
            checked.add(repo)
        except Exception as exc:  # noqa: BLE001 — cosmetic cleanup is best-effort
            sys.stderr.write(
                f"order-review-queue: skipping closed-PR cleanup for {repo!r} "
                f"(could not list open PRs: {exc})\n"
            )
    pruned: list[str] = []
    for key in candidates:
        repo = key.rsplit("#", 1)[0] if "#" in key else ""
        if repo in checked and key not in open_keys:
            del prs[key]
            pruned.append(key)
    if pruned:
        sys.stderr.write(
            f"order-review-queue: pruned {len(pruned)} closed-PR "
            f"failure/dead-letter entr{'y' if len(pruned) == 1 else 'ies'} "
            f"({', '.join(sorted(pruned))})\n"
        )
        save_state(state)
    return pruned


# ---------------------------------------------------------------------------
# Dead-letter visibility + operator recovery (gm-cyzfs3)
# ---------------------------------------------------------------------------
#
# A dead-lettered PR used to leave exactly ONE trace: a single mail, once, at the
# moment it was dropped. After that it was gone from the pipeline with no listing
# that showed it, and the only documented escape was "its head SHA changes" —
# i.e. waiting for a contributor to push for unrelated reasons. On 2026-08-20 the
# live queue held 19 of them; the mayor, watching closely, could see 2.
#
# Twelve of those 19 had a COMPLETE review sitting on disk, thrown away by the
# handoff bug that mpr_salvage_completed_run now fixes in run-pr. One was
# category=auto-merge. So the queue was holding finished, paid-for verdicts it
# would never look at again.
#
# Three things close that, and all three are needed — the recovery fix alone only
# prevents the 20th, because a dead_lettered entry is skipped by BOTH first_due_pr
# and rederive_due and so is never re-picked to run the fixed code path:
#
#   list_dead_letters()  — the count, on demand and in every tick's stderr.
#   recover_dead_letter()— clear the flag so the queue picks it up again.
#   The tick warning     — loud on a NON-EMPTY queue, not merely correct when
#                          queried. Every failure this fleet lost a day to was
#                          invisible because its output was silence.


def latest_run_dir_for(repo: str, number: int | str) -> Path | None:
    """Newest run dir for a PR, or None.

    Deliberately mirrors mpr_latest_run_dir() in scripts/review-failure-lib.sh —
    same layout, same `runs/latest` preference, same lexical fallback (the stamps
    are UTC and sort correctly). tests/test-dead-letter-recovery.sh asserts the
    two implementations agree on the same fixture tree, because a drift here
    would mean the listing calls a PR recoverable that run-pr then refuses.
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


def _read_json(path: Path) -> dict:
    try:
        doc = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return {}
    return doc if isinstance(doc, dict) else {}


def classify_dead_letter(key: str, entry: dict) -> dict:
    """Describe one dead-lettered PR, and say whether its review is recoverable.

    RECOVERABLE means: the newest run reached phase == "completed" AND left a
    review-decision.json whose pr_number/repo match this PR and whose category is
    non-empty and is not "intake-only". That is exactly the gate
    mpr_salvage_completed_run applies, and it is a correctness gate rather than a
    cheap heuristic — the CodeQL veto and the human-review hold both MUTATE
    category after synthesis writes it, so a run that stopped earlier could carry
    a pre-veto verdict. "completed" is written after both.

    gm-vz8mfa: "intake-only" is a real, non-empty category, but stack-review.sh
    writes it for a member whose intake it bought and whose stack-wide synthesis
    never ran — a paid intake, not a verdict, and phase can legitimately be
    "completed" for it (review-pr.sh treats a stub as its own terminal phase).
    Without excluding it, a stub-resynth dead-letter would report "recoverable"
    from the very same stale stub the whole stub-resynth tier exists to move
    past, and `--recover all-recoverable` would re-adopt it unchanged, forever.
    Same exclusion adoptable_run_for already applies, for the same reason.
    """
    repo, _, number = key.rpartition("#")
    info = {
        "pr": key,
        "repo": repo,
        "number": number,
        "mergeable": entry.get("mergeable", "") or "UNKNOWN",
        "attempts": int(entry.get("attempt_count", 0) or 0),
        "last_returncode": entry.get("last_returncode", None),
        "last_attempt_ts": entry.get("last_attempt_ts", None),
        # WHY it failed. An entry whose cause is upstream_capacity should not
        # exist after 2026-08-23 (record_failed_attempt refuses to create one),
        # so seeing one here means it predates the fix — and it was ejected for
        # OUR outage, not for anything about the PR.
        "cause": entry.get("fail_cause", "") or CAUSE_UNKNOWN,
        "run_dir": None,
        "phase": None,
        "category": None,
        "recoverable": False,
        "reason": "",
    }
    run_dir = latest_run_dir_for(repo, number)
    if run_dir is None:
        info["reason"] = "no run dir on disk — the review never got far enough to leave one"
        return info
    info["run_dir"] = str(run_dir)
    status = _read_json(run_dir / "runner-status.json")
    decision = _read_json(run_dir / "review-decision.json")
    info["phase"] = status.get("phase") or None
    info["category"] = decision.get("category") or None
    if info["phase"] != "completed":
        info["reason"] = f"newest run is phase={info['phase'] or 'unknown'}, not completed"
        return info
    if not decision:
        info["reason"] = "completed, but review-decision.json is missing"
        return info
    if str(decision.get("pr_number", "")) != str(number):
        info["reason"] = (
            f"decision on disk is for PR {decision.get('pr_number')!r}, not {number}"
        )
        return info
    d_repo = str(decision.get("repo", "") or "")
    if d_repo and d_repo != repo:
        info["reason"] = f"decision on disk is for repo {d_repo!r}, not {repo!r}"
        return info
    if not info["category"]:
        info["reason"] = "completed, but the decision carries no category"
        return info
    if info["category"] == "intake-only":
        info["reason"] = "on disk is an intake-only stub, not a synthesized verdict"
        return info
    # The verdict must be OF the head this dead-letter is about. `runs/latest` is
    # simply the newest run that exists, which — when a later attempt failed
    # before creating one — is the run from a PREVIOUS head. Recovering that
    # would apply a review of one diff to another. Compared against the entry's
    # own head_sha rather than a live API call: a dead-lettered PR is only ever
    # re-picked when its head moves, so head_sha IS the head this entry is stuck
    # on. mpr_salvage_completed_run enforces the same invariant in run-pr.
    entry_head = str(entry.get("head_sha", "") or "")
    run_head = str(_read_json(run_dir / "metadata.json").get("headRefOid", "") or "")
    if not entry_head or not run_head:
        info["reason"] = "cannot confirm the review is of this PR's current head"
        return info
    if entry_head != run_head:
        info["reason"] = (
            f"the review on disk is of head {run_head[:9]}, but this entry is "
            f"stuck on {entry_head[:9]} — it predates a force-push"
        )
        return info
    info["recoverable"] = True
    info["reason"] = "complete review on disk — run-pr can act on it as-is"
    return info


def dead_letter_report(state: dict) -> list[dict]:
    """Every dead-lettered PR, classified, worst-loss-first.

    Ordered so the entries whose loss costs most are read first: recoverable
    before unrecoverable (we are throwing away finished work), then MERGEABLE
    before CONFLICTING (a mergeable PR is one nobody can see is stuck), then by
    PR key for a stable listing.
    """
    prs = state.get("prs", {})
    rows = [
        classify_dead_letter(key, entry)
        for key, entry in prs.items()
        if entry.get("dead_lettered")
    ]
    rank = {"MERGEABLE": 0, "CONFLICTING": 2}
    rows.sort(key=lambda r: (not r["recoverable"], rank.get(r["mergeable"], 1), r["pr"]))
    return rows


def dead_letter_warning(state: dict) -> str:
    """One-line summary for a NON-EMPTY dead-letter queue, else "".

    Printed to stderr on every ordinary tick. The mayor's note on gm-cyzfs3 is
    the requirement: "whatever surfaces this dead-letter should be loud on a
    NON-EMPTY queue, not merely correct when queried" — every failure-by-absence
    this fleet surfaced in a day was invisible precisely because its output was
    silence and the system reported normal.
    """
    rows = dead_letter_report(state)
    if not rows:
        return ""
    rec = sum(1 for r in rows if r["recoverable"])
    merge_rec = sum(1 for r in rows if r["recoverable"] and r["mergeable"] == "MERGEABLE")
    msg = (
        f"order-review-queue: WARNING — {len(rows)} PR(s) are DEAD-LETTERED and will "
        f"never be re-picked until their head SHA changes"
    )
    if rec:
        msg += (
            f"; {rec} of them have a COMPLETE review already on disk"
            f"{f' ({merge_rec} of those were MERGEABLE when dropped)' if merge_rec else ''}"
        )
    msg += ".\n  Recover with: gc maintainer-pr-review dead-letters --recover all-recoverable\n"
    return msg



def format_dead_letter_table(rows: list[dict]) -> str:
    if not rows:
        return "No dead-lettered PRs.\n"
    out = []
    rec = [r for r in rows if r["recoverable"]]
    out.append(
        f"{len(rows)} dead-lettered PR(s); {len(rec)} recoverable "
        f"(a complete review is already on disk).\n"
    )
    width = max(len(r["pr"]) for r in rows)
    ours = [r for r in rows if r.get("cause") == CAUSE_CAPACITY]
    cw = max([len(r.get("cause") or "") for r in rows] + [len("CAUSE")])
    out.append(
        f"  {'PR'.ljust(width)}  {'WAS-MERGEABLE'.ljust(13)}  {'CAUSE'.ljust(cw)}  "
        f"{'RECOVER'.ljust(7)}  DETAIL"
    )
    for r in rows:
        mark = "YES" if r["recoverable"] else "no"
        detail = f"{r['category']} — {r['reason']}" if r["recoverable"] else r["reason"]
        out.append(
            f"  {r['pr'].ljust(width)}  {r['mergeable'].ljust(13)}  "
            f"{(r.get('cause') or '').ljust(cw)}  {mark.ljust(7)}  {detail}"
        )
    out.append("")
    if ours:
        out.append(
            f"  {len(ours)} of these were ejected for OUR OWN capacity "
            f"(cause={CAUSE_CAPACITY}) — provider quota exhausted, or our local model\n"
            "  server down. Nothing about those PRs failed review; we never got a verdict\n"
            "  at all. They are recoverable regardless of the RECOVER column, which only\n"
            "  reports whether a finished review happens to be on disk. Since 2026-08-23\n"
            "  the queue no longer creates these, so any listed here predate that fix."
        )
        out.append("")
    out.append(
        "  WAS-MERGEABLE is the state RECORDED when the PR was dropped, not live — these\n"
        "  entries are weeks old and a PR can have gone conflicting since. Check with gh\n"
        "  before treating one as ready."
    )
    if rec:
        out.append("")
        out.append(
            "  These carry a finished, already-paid-for verdict. Recovering re-queues them\n"
            "  for the NORMAL run-pr path — every downstream gate (CodeQL escalation,\n"
            "  mergeable guard, publish policy) still runs. Nothing is merged by recovery."
        )
        out.append("")
        out.append("    gc maintainer-pr-review dead-letters --recover all-recoverable")
    return "\n".join(out) + "\n"


def recover_dead_letter(state: dict, target: str, dry_run: bool = False) -> tuple[int, str]:
    """Clear the dead-letter flag so the queue will pick the PR up again.

    `target` is a PR key ("owner/repo#123") or the literal "all-recoverable".

    This does NOT merge, publish, or re-run anything. It clears `dead_lettered`
    and resets `attempt_count`, which is the whole of what first_due_pr needs to
    consider the PR again: it skips a dead-lettered entry outright, and otherwise
    gates a failed entry on retry_due()'s exponential backoff, which is computed
    from attempt_count. Leaving the count at 5 would re-queue the PR into a
    24h-capped backoff — technically recovered, invisibly still stuck.

    Returns (count, message). Refuses an unknown or not-dead-lettered target
    rather than silently doing nothing.
    """
    prs = state.get("prs", {})
    if target == "all-recoverable":
        keys = [r["pr"] for r in dead_letter_report(state) if r["recoverable"]]
        if not keys:
            return 0, "Nothing to recover: no dead-lettered PR has a complete review on disk."
    else:
        entry = prs.get(target)
        if entry is None:
            return 0, f"No queue entry for {target!r}. Run without --recover to see the listing."
        if not entry.get("dead_lettered"):
            return 0, f"{target} is not dead-lettered — nothing to recover."
        keys = [target]
        # Recovering a PR whose review is NOT salvageable is a legitimate
        # operator action — it is the "re-drive one without asking the
        # contributor" escape hatch. But it buys a FRESH ensemble run rather than
        # reusing a finished one, and mpr already burns real money re-reviewing
        # unmergeable PRs (gm-l0q35u). Say which one the operator is getting.
        info = classify_dead_letter(target, entry)
        if not info["recoverable"]:
            note = (
                f"NOTE: {target} has no reusable review ({info['reason']}).\n"
                f"      Recovering re-queues it for a FRESH ensemble run"
            )
            if info["mergeable"] == "CONFLICTING":
                note += " — and it is CONFLICTING, so that run may not be actionable"
            note += ".\n"
            sys.stderr.write(note)
    if dry_run:
        return len(keys), (
            f"[dry-run] would recover {len(keys)} PR(s):\n  " + "\n  ".join(keys)
        )
    for key in keys:
        entry = prs.get(key)
        if entry is None:
            continue
        entry["dead_lettered"] = False
        entry["attempt_count"] = 0
        entry["recovered_ts"] = time.time()
    save_state(state)
    return len(keys), (
        f"Recovered {len(keys)} PR(s) — the queue will re-pick them on its next tick:\n  "
        + "\n  ".join(keys)
    )


def release_queue_entry(
    state: dict, target: str, dry_run: bool = False, now: float | None = None,
) -> tuple[int, str]:
    """Requeue a held PR's entry as an immediately-retryable failure.

    `target` is a PR key ("owner/repo#123"). gm-nbtvc: a human-hold or
    arch-hold clear (`commands/clear-hold.sh`) blesses a PR out-of-band —
    the merge-block/arch-hold markers and any durable arch-bless
    (`mpr_arch_bless_set`, gm-vhy1v) all live entirely outside this state
    file.

    gm-42792w: the original implementation just `del`eted the entry, on the
    theory that a missing entry routes through first_due_pr's head_sha-
    mismatch branch the same way a fresh push would. It doesn't: main()
    calls first_due_pr(..., adopt=True), which runs reconcile_out_of_band
    BEFORE selection on every tick. For the common case a hold clear is
    releasing — a completed held run at a head that hasn't moved since —
    adopt_completed_run re-derives the SAME entry straight back from the
    still-on-disk runner-status.json, undoing the release within one tick
    with no error and no signal that anything happened.
    Constructing a retryable last_status="failed" entry instead survives
    that pass: reconcile_out_of_band only re-adopts on an unchanged head
    when the existing entry carries an "adopted" key (gm-a9xewo) — the
    entry built below deliberately omits one, so it reads as a normal
    dispatcher-written entry and is left untouched — and first_due_pr's own
    failed-retry branch, with attempt_count/last_attempt_ts pre-set so
    retry_due() is already satisfied, picks it up on the very next tick.

    This does NOT merge, publish, or re-run anything — it only rewrites
    bookkeeping so the PR is reconsidered by the normal run-pr path, where
    every downstream gate (arch-hold re-derivation, CodeQL, mergeable
    guard, publish policy) still runs exactly as it would for any other
    queue pick. A durable arch-bless at the current head (gm-vhy1v) is what
    keeps a fresh review from re-arming the SAME hold; this function does
    not touch that mechanism at all.

    A missing entry is a harmless no-op success, not an error: clear-hold
    calls this unconditionally whenever it clears a hold, and the queue may
    never have recorded the PR at all (e.g. cleared before its first
    autonomous run).

    Returns (count, message).
    """
    prs = state.get("prs", {})
    if target not in prs:
        return 0, f"No queue entry for {target!r} — nothing to release."
    if dry_run:
        return 1, f"[dry-run] would release {target} from the queue state."
    existing = prs[target]
    now = time.time() if now is None else now
    prs[target] = {
        "head_sha": existing.get("head_sha", ""),
        "last_status": "failed",
        "attempt_count": 1,
        # One attempt's backoff already elapsed, so retry_due() is satisfied
        # immediately — due on the next tick, not a fresh hour-long wait.
        "last_attempt_ts": now - backoff_seconds(1) - 1,
        "last_returncode": None,
        "stderr_tail": "",
        "fail_category": "",
        "fail_cause": CAUSE_HOLD_RELEASED,
        "dead_lettered": False,
        "run_dir": existing.get("run_dir", ""),
        "decision": "",
        "mergeable": existing.get("mergeable", ""),
        "stack_id": existing.get("stack_id"),
        "stack_position": existing.get("stack_position"),
        "stack_size": existing.get("stack_size"),
        "review_requested": bool(existing.get("review_requested", False)),
        # No "adopted" key — see the docstring: this is what keeps
        # reconcile_out_of_band from re-deriving over this entry on the next
        # tick while the head is still unchanged.
    }
    save_state(state)
    return 1, (
        f"Released {target} — it is due again and will be picked when the "
        "queue reaches it; other due PRs may sort ahead."
    )


def _try_acquire_tick_lock():
    """Non-blocking exclusive lock so at most one real tick is ever dispatching
    process_one/stub_resynth_batch at a time (gm-ub41r0) -- whatever the order
    engine's own notion of a tick's lifetime turns out to be in practice
    (measured live: it closed a tracking wisp for one tick 85 minutes before
    that tick's process actually exited, and exec'd two more in between).

    Returns an open file handle on success -- keep a reference; do not close
    it. The flock releases when this process exits and the fd closes, which
    is deliberately the ONLY release path: main()'s real-tick branch already
    has several `return` points below, and tying release to process exit
    means none of them need a matching unlock. atexit is belt-and-suspenders
    for the same fd-close-releases-the-lock behavior, in case a future edit
    adds a path that returns control to a long-lived caller without the
    interpreter exiting (e.g. an import-and-call test harness).

    Returns None if another process already holds it -- the caller's job, not
    this function's, to decide what that means (main() prints "tick already
    running" and exits 0 without touching state at all).
    """
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    fh = open(TICK_LOCK_FILE, "a+")
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        fh.close()
        return None
    atexit.register(fh.close)
    return fh


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true", help="exit 0 if queued review work is due")
    # gm-cyzfs3: dead-letter visibility + operator recovery. A dead-lettered PR
    # left ONE mail, once, and was then invisible; the only documented escape was
    # a contributor pushing a new head for unrelated reasons.
    parser.add_argument("--list-dead-letters", action="store_true",
                        help="list dead-lettered PRs and whether each one's review is recoverable")
    parser.add_argument("--recover", metavar="PR_KEY_OR_ALL",
                        help="clear the dead-letter flag for 'owner/repo#123' or 'all-recoverable' "
                             "so the queue picks it up again (never merges or publishes anything)")
    parser.add_argument("--dry-run", action="store_true",
                        help="with --recover/--release-hold: show what would change, change nothing")
    parser.add_argument("--json", action="store_true",
                        help="with --list-dead-letters/--list-denied: machine-readable output")
    # ga-nosd7s: the per-PR denylist (denied-prs.txt) filtered PRs out of the
    # sweep via a bare `continue` with zero trace — no listing, no reason, no
    # way to ask. Reads the file directly; independent of queue state.
    parser.add_argument("--list-denied", action="store_true",
                        help="list per-PR denylist entries (denied-prs.txt) with each one's "
                             "reason, parsed from the comment lines already written above it")
    # gm-nbtvc: clear-hold blesses a PR out-of-band (markers + durable
    # arch-bless live outside this file) but never told the queue, so a
    # blessed PR whose head doesn't move stayed terminal-at-head forever.
    parser.add_argument("--release-hold", metavar="PR_KEY",
                        help="drop the queue-state entry for 'owner/repo#123' so it is "
                             "due again and picked when the queue reaches it, other due "
                             "PRs may sort ahead (never merges or publishes anything; "
                             "a PR the queue never recorded is a no-op)")
    args = parser.parse_args()

    if args.list_denied:
        # Pure file read (denied-prs.txt + env) — no queue state involved, so
        # this needs neither STATE_FILE nor the existence gate below.
        rows = denylist_report()
        if args.json:
            print(json.dumps(rows, indent=2, sort_keys=True))
        else:
            sys.stdout.write(format_denylist_table(rows))
        return 0

    state = load_state()

    if args.list_dead_letters or args.recover or args.release_hold:
        # Refuse to answer from a state file that does not exist. Pointed at the
        # wrong city root, an empty state reads as "No dead-lettered PRs." — a
        # confident, wrong, reassuring answer, which is the exact failure shape
        # this whole feature exists to remove. Say where we looked instead.
        if not STATE_FILE.exists():
            sys.stderr.write(
                f"order-review-queue: no queue state at {STATE_FILE}\n"
                f"  (city root resolved to {CITY}; set GC_CITY_ROOT to the city "
                f"whose queue you mean).\n"
                f"  Refusing to report an empty dead-letter list from a state "
                f"file that is not there.\n"
            )
            return 2

    if args.list_dead_letters:
        rows = dead_letter_report(state)
        if args.json:
            print(json.dumps(rows, indent=2, sort_keys=True))
        else:
            sys.stdout.write(format_dead_letter_table(rows))
        return 0

    if args.recover:
        count, message = recover_dead_letter(state, args.recover, dry_run=args.dry_run)
        print(message)
        # Exit 1 when a targeted recovery matched nothing, so a script or an
        # operator typo does not read as success. "all-recoverable" finding an
        # empty queue is a legitimate no-op and stays exit 0.
        return 0 if (count or args.recover == "all-recoverable") else 1

    if args.release_hold:
        _, message = release_queue_entry(state, args.release_hold, dry_run=args.dry_run)
        print(message)
        # Always exit 0: unlike --recover, this is called unconditionally by
        # clear-hold after every successful clear, and "the queue never even
        # knew about this PR" is an expected, harmless outcome, not an error.
        return 0
    # gm-au8o7: cosmetic state hygiene — drop never-resolving failure/dead-letter
    # entries for PRs that have since CLOSED, so order-queue-state.json doesn't
    # read as a phantom backlog. Best-effort; never gates which PRs get reviewed.
    # Skipped under --check so the cheap "is work due?" probe stays fast and
    # side-effect-free (no gh calls, no state write).
    if not args.check:
        # gm-ub41r0: this is the real-tick branch (every flag above already
        # returned) — the one that can spend 1-1.7 hours inside process_one's
        # subprocess. Serialize with any other real tick BEFORE doing any
        # work at all, so two overlapping ticks can never both dispatch a
        # review and revert each other's results. --check, --list-dead-letters,
        # --recover, and --release-hold all stay lock-free and are meant to
        # keep working while a tick holds this — that concurrency is exactly
        # what save_state()'s own locked merge-write (above) makes safe now.
        if _try_acquire_tick_lock() is None:
            print("order-review-queue: tick already running (lock held) — exiting", file=sys.stderr)
            return 0
        # gm-au128r Bug #2: `state` above was loaded before this lock was
        # taken, and the lock-free branches (--check/--list-dead-letters/
        # --recover/--release-hold) all needed it available without waiting
        # on a possibly-long-held tick lock, so that first load can't simply
        # move down here. If an earlier tick ran its final save_state() and
        # exited in the window between this process's first load_state() and
        # winning this lock, that snapshot is stale: this process would see
        # a PR's in-flight stamp from a run that already completed, book a
        # phantom interrupted attempt, and re-review it -- a full ensemble
        # plus executor for nothing. Reload now, immediately after winning
        # the lock and before any real-tick work, so the real-tick path
        # always starts from state as of THIS process's turn. load_state()
        # also resets _STATE_BASELINE to match, which is required, not
        # incidental -- diffing against the stale first-load baseline after
        # a reload could either skip a save this fresh state actually needs
        # or (worse) treat an unrelated key as changed and rewrite it.
        state = load_state()
        prune_closed_failed_entries(state)
        # gm-cyzfs3: be LOUD on a non-empty dead-letter queue. Correct-when-queried
        # is what let 19 of these accumulate while the mayor could see 2. Skipped
        # under --check so the cheap "is work due?" probe stays side-effect-free.
        warning = dead_letter_warning(state)
        if warning:
            sys.stderr.write(warning)
    # Reconcile out-of-band reviews on a real tick only: --check must stay
    # side-effect-free and disk-cheap, exactly as prune_closed_failed_entries is
    # skipped above (gm-ct9y7f).
    due = first_due_pr(state, adopt=not args.check)

    if due is None:
        # gm-vz8mfa: nothing ordinary/failed-retry/rederive is due. Before
        # giving up, check the stub-resynthesis tier — see the STUB-RESYNTH
        # TIER header comment near the top of this file for why it is
        # strictly lower priority than everything first_due_pr already tried,
        # and why it drains as a bounded batch within this one tick rather
        # than a single pick like the tiers above it. Must be probed here too,
        # under --check, or the order's cooldown gate (which only ever `exec`s
        # the real tick when `check` exits 0) would never fire for this tier
        # no matter how large the stub backlog gets.
        limit = 1 if args.check else STUB_RESYNTH_PER_TICK
        batch = stub_resynth_batch(state, limit=limit)
        if not batch:
            if args.check:
                return 1
            print("no queued maintainer PR reviews")
            return 0
        if args.check:
            repo, pr = batch[0]
            print(f"{repo}#{pr['number']} (stub re-synthesis)")
            return 0
        rc = 0
        for repo, pr in batch:
            print(f"STUB-RESYNTH {repo}#{pr['number']}: {pr['title']}")
            rc = process_one(repo, pr, state) or rc
        return rc

    if args.check:
        repo, pr = due
        print(f"{repo}#{pr['number']}")
        return 0

    repo, pr = due
    print(f"processing queued maintainer PR review for {repo}#{pr['number']}: {pr['title']}")
    return process_one(repo, pr, state)


if __name__ == "__main__":
    sys.exit(main())
