#!/usr/bin/env python3
"""ci-failure-classifier — classify a CI check failure into actionable buckets.

Shared by:
- main-ci-watcher: skips bead-filing on "dismissable" failures
- maintainer-pr-review publish-review (ci-gate-lib.sh): determines whether
  a PR-level failure is flake-eligible (replaces the inline bash
  is_flake_eligible)

Buckets:
    infra_outage   — the platform never ran the job at all (hosted-runner
                     acquisition timeout: GitHub cancelled the check before
                     a runner picked it up). Evaluated first, ahead of
                     every other bucket — see classify_check's ordering
                     note. Distinct from dismissable: main-ci-watcher
                     suppresses it the same way, but unlike dismissable it
                     is a legitimate rerun candidate at gate time, since
                     the code was never exercised.

    job_budget_exhausted — a runner WAS acquired and the job ran for a
                     while, but was cancelled mid-step with zero step
                     failures — consistent with the job hitting its own
                     timeout-minutes budget rather than a real test
                     failure (be-op6c1). Evaluated immediately after
                     infra_outage; mutually exclusive with it on
                     steps_count (==0 vs >0). Like infra_outage, a
                     legitimate rerun/budget-fix candidate, not a real
                     failure signal.

    flake          — sibling-shard heuristic match, or repo-policy
                     known_flake_check_prefixes match. Autonomous rerun
                     is appropriate; not a real failure signal.

    dismissable    — failure that should NOT generate operator-visible
                     work. v1 surfaces:
                       (a) CodeQL aggregate red with 0 OPEN alerts (the
                           scan ran, found nothing actionable; the red
                           aggregate is infrastructure noise)
                       (b) check name matches the repo policy's
                           dismissable_check_prefixes (placeholder; no
                           repo populates this yet)

    pr_caused     — failure introduced by the PR's own diff. Only
                     emitted when pr_changed_files is supplied (PR
                     context only — main-ci-watcher never gets this).
                     v1 detection heuristic: the check name references
                     a file path that is in pr_changed_files. Conservative
                     by design — false negatives ("missed pr_caused")
                     degrade to "real_failure", which is the safe side.

    real_failure  — terminal failure not in any of the above. The PR
                     should be blocked / the main bead should be filed.

    unknown       — we lack the signal to classify. Empty failing
                     checks list, missing repo policy, etc. Callers
                     treat as "do not act autonomously" (no rerun, no
                     auto-merge, no auto-skip).

The module is a pure function — no I/O, no subprocesses. Consumers
gather the inputs (gh API calls, repo-policy.py lookup, etc.) and pass
them in, which keeps testing deterministic and the import graph
trivial.

CLI: ``python3 ci-failure-classifier.py classify`` reads a JSON request
from stdin and writes a JSON response to stdout, so bash consumers
(ci-gate-lib.sh) can invoke without the loadable-module dance.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from typing import Iterable

BUCKETS = (
    "infra_outage", "job_budget_exhausted", "flake", "dismissable",
    "pr_caused", "real_failure", "unknown",
)

# Conclusion values that count as terminal failure. Single-sourced here —
# main-ci-watcher.py reads this via classifier().FAILED_CONCLUSIONS rather
# than keeping its own copy (gm-6v84sr; a prior duplicate had drifted
# silently out of sync). action_required is included because it's a
# non-success terminal state under branch protections, so we treat it
# like the rest. Guarded against reintroduced duplicates by
# test-ci-state-classify.sh Guard A2.
FAILED_CONCLUSIONS = {"failure", "cancelled", "timed_out", "action_required"}

# Sibling-shard heuristic threshold: ≥75% of sibling-prefix peers must be
# SUCCESS for the failing shard to count as a flake candidate, AND there
# must be ≥3 siblings total (so a "1 of 2" doesn't qualify as flake on the
# strength of one passing peer).
SIBLING_GREEN_PERCENT = 75
SIBLING_MIN_TOTAL = 3

# Regex stripping the trailing shard/matrix suffix to derive sibling-group
# keys. Mirrors ci-gate-lib.sh's `sibling_prefix` logic — keep in sync if
# the bash function changes.
_TRAILING_PAREN = re.compile(r"\s+\([^()]*\)$")
_TRAILING_N_OF_M = re.compile(r"\s+\d+\s+of\s+\d+$")


def sibling_prefix(name: str) -> str:
    """Derive the sibling-group key for a check name.

    Strips trailing ``(suffix)`` and ``N of M`` patterns. Returns the
    name unchanged when no shard structure is present (which means the
    check has no siblings and the sibling-shard heuristic doesn't apply).
    """
    trimmed = _TRAILING_PAREN.sub("", name)
    trimmed = _TRAILING_N_OF_M.sub("", trimmed)
    return trimmed


def _matches_known_flake(name: str, prefixes: Iterable[str]) -> str | None:
    """Return the first known-flake prefix that matches ``name``, else None.

    Match semantics mirror ci-gate-lib.sh's ``grep -F``: any substring
    match qualifies, since check names sometimes embed extra qualifiers
    (e.g. ``cmd/gc process / shard 3 of 12`` contains
    ``cmd/gc process / shard``).
    """
    for prefix in prefixes or []:
        if prefix and prefix in name:
            return prefix
    return None


def _sibling_shard_green(name: str, all_checks: list[dict]) -> tuple[bool, dict]:
    """Apply the sibling-shard heuristic to ``name``.

    Returns ``(qualifies, detail)`` where detail is ``{prefix, total, green}``
    so the caller can surface "why" in logs / bead reasons.
    """
    prefix = sibling_prefix(name)
    if prefix == name:
        return False, {"prefix": prefix, "total": 0, "green": 0}
    total = 0
    green = 0
    for entry in all_checks or []:
        peer_name = entry.get("name", "")
        if not peer_name.startswith(prefix):
            continue
        total += 1
        conclusion = (entry.get("conclusion") or "").lower()
        if conclusion == "success":
            green += 1
    detail = {"prefix": prefix, "total": total, "green": green}
    if total < SIBLING_MIN_TOTAL:
        return False, detail
    if green * 100 >= total * SIBLING_GREEN_PERCENT:
        return True, detail
    return False, detail


def _codeql_dismissable(name: str, codeql_alerts: dict | None) -> tuple[bool, str | None]:
    """Decide if ``name`` is dismissable via CodeQL precheck.

    The CodeQL aggregate goes red whenever there are open code-scanning
    alerts on the merge ref. When the precheck reports
    ``open_alert_count == 0`` with ``status == "ok"`` and the failing
    check name is recognisably a CodeQL surface, the red aggregate is
    infrastructure noise (a transient scan-side hiccup or a stale
    aggregate). When ``open_alert_count > 0`` the failure reflects real
    findings — NOT dismissable.

    We require the precheck to be in the ``ok`` state. ``unavailable``
    or ``error`` is "unknown" — be conservative; treat as not dismissable.
    """
    if not codeql_alerts:
        return False, None
    if codeql_alerts.get("status") != "ok":
        return False, None
    open_count = codeql_alerts.get("open_alert_count")
    if not isinstance(open_count, int):
        return False, None
    if open_count > 0:
        return False, None
    lowered = name.lower()
    if "codeql" not in lowered and "code-scanning" not in lowered and "code scanning" not in lowered:
        return False, None
    return True, "codeql aggregate red with 0 open alerts"


def _pr_caused(name: str, pr_changed_files: list[str] | None) -> tuple[bool, str | None]:
    """Heuristic: name references a path the PR touched → pr_caused.

    v1 keeps the rule conservative by design — false negatives degrade
    to real_failure (safe), not to a wrong auto-merge.

    A path in ``pr_changed_files`` is considered referenced when any of
    its forward-slash-separated path segments appears in the check
    name (split on whitespace + a few common separators). Plain
    extension matches like ``.go`` or ``.py`` don't qualify — those
    would over-fire on any check whose name contains a file extension
    by coincidence.
    """
    if not pr_changed_files:
        return False, None
    # Tokenise the name on whitespace, slashes, parens, commas — anything
    # that delimits path-like fragments from prose.
    tokens = {tok for tok in re.split(r"[\s/()\[\],]+", name) if tok}
    for path in pr_changed_files:
        # Path segments: each `/`-separated component.
        parts = [p for p in path.split("/") if p]
        # The full filename (last segment) is the most precise; require
        # it to appear verbatim as a token. Without this rule, "cmd/gc"
        # would match a check named "cmd ..." that has nothing to do
        # with the PR.
        if parts and parts[-1] in tokens:
            return True, f"check name references PR-touched file {path}"
        # Also accept multi-segment substring matches: if "cmd/gc" is in
        # the changed paths and "cmd/gc" appears verbatim in the name,
        # call it referenced. Useful for shard-style names that embed
        # the directory.
        if len(parts) >= 2:
            multi = "/".join(parts)
            if multi in name:
                return True, f"check name references PR-touched path {path}"
    return False, None


def _acquisition_timeout(
    conclusion: str,
    steps_count: int | None,
    annotations: list[str] | None,
) -> tuple[bool, str | None]:
    """Detect a hosted-runner acquisition timeout.

    GitHub cancels the check when no runner of the requested type was
    acquired in time — the workflow's code never ran at all. Distinct
    from an ordinary cancellation (e.g. concurrency-group supersession):
    those also carry conclusion=="cancelled" but have executed some
    steps, or lack the annotation. All three signals are required so we
    never fire on steps_count alone.
    """
    if (conclusion or "").lower() != "cancelled":
        return False, None
    if steps_count != 0:
        return False, None
    if not annotations:
        return False, None
    for ann in annotations:
        if ann and "not acquired by runner of type" in ann.lower():
            return True, f"cancelled with 0 steps and acquisition-timeout annotation: {ann[:120]!r}"
    return False, None


def _job_budget_exhausted_cancel(
    conclusion: str,
    steps_count: int | None,
    step_conclusions: list[str | None] | None,
) -> tuple[bool, str | None]:
    """Detect a job killed by its own job-level timeout-minutes budget
    after a runner was acquired and steps ran (be-op6c1).

    Distinct from _acquisition_timeout: that rule fires when GitHub never
    hands the job a runner at all (steps_count==0); this one fires when a
    runner WAS acquired and the job ran for a while before being cut off
    mid-step. The two are mutually exclusive on steps_count (==0 vs >0),
    so neither can shadow the other.

    Signature — be-op6c1's weaker three-signal fallback, deliberately
    without an elapsed-vs-workflow-timeout-minutes comparison (that would
    need the workflow YAML at the run's head SHA plus matrix-name
    resolution; the bead's own text permits skipping it at lower
    confidence):
      - conclusion == "cancelled"
      - steps_count > 0 (a runner was acquired and the job ran)
      - no step has conclusion == "failure"
      - at least one step has conclusion == "cancelled" (loosened from
        the bead's "exactly one": a post-cancel cleanup/post-step can
        still complete as "success" after the cancelled step, so the
        exact count is not a stable invariant across job shapes)
    """
    if (conclusion or "").lower() != "cancelled":
        return False, None
    if not steps_count:
        return False, None
    if not step_conclusions:
        return False, None
    lowered = [(c or "").lower() for c in step_conclusions]
    if any(c == "failure" for c in lowered):
        return False, None
    cancelled_steps = sum(1 for c in lowered if c == "cancelled")
    if cancelled_steps < 1:
        return False, None
    return True, (
        f"cancelled with {steps_count} steps run and 0 step failures "
        f"({cancelled_steps} step(s) cancelled mid-run) -- consistent "
        f"with the job hitting its own timeout-minutes budget, not an "
        f"ordinary step failure"
    )


def classify_check(
    *,
    name: str,
    conclusion: str,
    all_checks: list[dict] | None = None,
    repo_policy: dict | None = None,
    codeql_alerts: dict | None = None,
    pr_changed_files: list[str] | None = None,
    steps_count: int | None = None,
    annotations: list[str] | None = None,
    step_conclusions: list[str | None] | None = None,
) -> dict:
    """Classify one failing check into a bucket.

    Order of evaluation matters. The acquisition-timeout check runs
    first: it is a narrow, mechanical, three-signal match (conclusion +
    steps_count + annotation substring) that must not be shadowed by the
    softer heuristics below it — any of known-flake-prefix, sibling-shard,
    or pr_caused could spuriously match a cancelled-for-infra-reasons
    check on name/context alone, which would misreport an outage as
    something the PR or the suite did. The job-budget-exhausted check runs
    immediately after it, for the same reason and mutually exclusive on
    steps_count. dismissable is checked next, before
    flake, because a CodeQL aggregate with 0 open alerts is dismissable
    regardless of its sibling-shard arithmetic. pr_caused is checked
    before flake too — if the PR diff touched the failing path, that's
    the more useful classification even when the check looks shardy.

    The function never raises; missing inputs degrade to "unknown" or
    fall through to "real_failure" with a noted-missing-signal reason.
    """
    if (conclusion or "").lower() not in FAILED_CONCLUSIONS:
        return {
            "bucket": "unknown",
            "reason": f"conclusion '{conclusion}' is not in FAILED_CONCLUSIONS — not a terminal failure",
            "matched_rule": None,
        }

    if not name:
        return {
            "bucket": "unknown",
            "reason": "check name is empty",
            "matched_rule": None,
        }

    # 1. Hosted-runner acquisition timeout — GitHub never ran the job.
    # Checked first: see the ordering note in the docstring above.
    is_timeout, timeout_reason = _acquisition_timeout(conclusion, steps_count, annotations)
    if is_timeout:
        return {
            "bucket": "infra_outage",
            "reason": timeout_reason,
            "matched_rule": "hosted_runner_acquisition_timeout",
        }

    # 1b. Job-budget-exhausted cancel — a runner ran the job but its own
    # timeout-minutes budget killed it. Checked right after the
    # acquisition timeout: same rationale, mutually exclusive on
    # steps_count (be-op6c1).
    is_budget_exhausted, budget_reason = _job_budget_exhausted_cancel(
        conclusion, steps_count, step_conclusions
    )
    if is_budget_exhausted:
        return {
            "bucket": "job_budget_exhausted",
            "reason": budget_reason,
            "matched_rule": "job_budget_exhausted_cancel",
        }

    # 2. CodeQL dismissable
    is_dismissable, codeql_reason = _codeql_dismissable(name, codeql_alerts)
    if is_dismissable:
        return {
            "bucket": "dismissable",
            "reason": codeql_reason or "codeql precheck says no open alerts",
            "matched_rule": "codeql_zero_open_alerts",
        }

    # 3. PR-caused (only when context provided)
    is_pr_caused, pr_reason = _pr_caused(name, pr_changed_files)
    if is_pr_caused:
        return {
            "bucket": "pr_caused",
            "reason": pr_reason or "check name references a PR-touched file",
            "matched_rule": "pr_diff_path_in_name",
        }

    # 4. Known-flake prefix
    policy = repo_policy or {}
    known_flake_prefixes = policy.get("known_flake_check_prefixes") or []
    match = _matches_known_flake(name, known_flake_prefixes)
    if match:
        return {
            "bucket": "flake",
            "reason": f"name matches known-flake prefix '{match}'",
            "matched_rule": "known_flake_prefix",
        }

    # 5. Sibling-shard heuristic
    qualifies, detail = _sibling_shard_green(name, all_checks or [])
    if qualifies:
        return {
            "bucket": "flake",
            "reason": (
                f"{detail['green']}/{detail['total']} sibling-shards "
                f"of '{detail['prefix']}' are green "
                f"(≥{SIBLING_GREEN_PERCENT}% threshold)"
            ),
            "matched_rule": "sibling_shard_green",
        }

    # 6. Otherwise: real failure if we had enough signal to look at sibling
    # shards (i.e. all_checks was non-empty); unknown if not.
    if not all_checks:
        return {
            "bucket": "unknown",
            "reason": "no sibling-check context provided — cannot apply flake heuristic",
            "matched_rule": None,
        }
    return {
        "bucket": "real_failure",
        "reason": (
            "no known-flake prefix match, no PR-diff signal, "
            f"sibling-shards inconclusive ({detail['green']}/{detail['total']} green, "
            f"prefix='{detail['prefix']}')"
        ),
        "matched_rule": None,
    }


def overall_flake_eligible(
    *,
    failing_checks: list[dict],
    all_checks: list[dict] | None = None,
    repo_policy: dict | None = None,
    codeql_alerts: dict | None = None,
    pr_changed_files: list[str] | None = None,
    confidence: str | None = None,
) -> dict:
    """Mirror of ci-gate-lib.sh's is_flake_eligible, with explicit details.

    Returns ``{"eligible": bool, "reason": str, "per_check": [...]}``.

    Eligible when:
      - ``confidence == "high"`` (matches ci-gate-lib.sh's guard), AND
      - at least one failing check classifies as ``flake``.

    The current is_flake_eligible doesn't require ALL failing checks to
    be flake — a single match is sufficient. We keep that contract so
    the wiring is a drop-in replacement.
    """
    per_check: list[dict] = []
    for entry in failing_checks or []:
        name = entry.get("name", "")
        conclusion = entry.get("conclusion", "")
        result = classify_check(
            name=name,
            conclusion=conclusion,
            all_checks=all_checks,
            repo_policy=repo_policy,
            codeql_alerts=codeql_alerts,
            pr_changed_files=pr_changed_files,
        )
        result["name"] = name
        per_check.append(result)

    if not failing_checks:
        return {
            "eligible": False,
            "reason": "no failing checks — flake-eligibility moot",
            "per_check": per_check,
        }

    if (confidence or "").lower() != "high":
        return {
            "eligible": False,
            "reason": f"confidence '{confidence}' != 'high'; flake reruns require high confidence",
            "per_check": per_check,
        }

    flake_hits = [c for c in per_check if c["bucket"] == "flake"]
    if not flake_hits:
        return {
            "eligible": False,
            "reason": "no failing check classifies as flake (known_flake_prefix or sibling-shard)",
            "per_check": per_check,
        }

    matched = flake_hits[0]
    return {
        "eligible": True,
        "reason": f"flake match on '{matched['name']}': {matched['reason']}",
        "per_check": per_check,
    }


# ---------------- CLI ----------------

def _cli_classify(request: dict) -> dict:
    """Classify one failing check from a JSON request.

    Request shape:
        {
            "name": "...",
            "conclusion": "failure",
            "all_checks": [...],      # optional
            "repo_policy": {...},     # optional
            "codeql_alerts": {...},   # optional
            "pr_changed_files": [...],# optional
            "steps_count": 0,         # optional — for infra_outage detection
            "annotations": [...],     # optional — for infra_outage detection
            "step_conclusions": [...] # optional — for job_budget_exhausted detection
        }
    """
    return classify_check(
        name=request.get("name", ""),
        conclusion=request.get("conclusion", ""),
        all_checks=request.get("all_checks"),
        repo_policy=request.get("repo_policy"),
        codeql_alerts=request.get("codeql_alerts"),
        pr_changed_files=request.get("pr_changed_files"),
        steps_count=request.get("steps_count"),
        annotations=request.get("annotations"),
        step_conclusions=request.get("step_conclusions"),
    )


def _cli_overall(request: dict) -> dict:
    """Apply ``overall_flake_eligible`` from a JSON request.

    Request shape:
        {
            "failing_checks": [{name, conclusion}, ...],
            "all_checks": [...],
            "repo_policy": {...},
            "codeql_alerts": {...},
            "pr_changed_files": [...],
            "confidence": "high"
        }
    """
    return overall_flake_eligible(
        failing_checks=request.get("failing_checks") or [],
        all_checks=request.get("all_checks"),
        repo_policy=request.get("repo_policy"),
        codeql_alerts=request.get("codeql_alerts"),
        pr_changed_files=request.get("pr_changed_files"),
        confidence=request.get("confidence"),
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Classify CI failures into infra_outage/flake/dismissable/pr_caused/real_failure/unknown."
    )
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser(
        "classify",
        help="Classify one failing check (read JSON request from stdin).",
    )
    sub.add_parser(
        "overall",
        help="Decide overall flake-eligibility for a set of failing checks (stdin).",
    )
    args = parser.parse_args(argv)

    try:
        request = json.load(sys.stdin)
    except json.JSONDecodeError as exc:
        sys.stderr.write(f"ci-failure-classifier: invalid JSON on stdin: {exc}\n")
        return 2

    if args.cmd == "classify":
        result = _cli_classify(request)
    else:
        result = _cli_overall(request)

    json.dump(result, sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
