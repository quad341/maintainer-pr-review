#!/usr/bin/env python3
"""deploy-gate-label-sweep — clear blocked-on-deploy-gate off PRs that already resolved (gm-wtpeh1).

WHY THIS EXISTS
    blocked-on-deploy-gate is applied and removed ONLY inside
    commands/publish-review.sh's own per-disposition arms (approve /
    request-changes), driven by deploy_gate_clearance() in
    scripts/deploy-gate-lib.sh. That label-clearing code runs only when mpr
    itself processes a review disposition for that exact PR. A PR that
    resolves via any OTHER path — a direct manual merge, a close without
    merging — is never revisited, so the label survives the PR indefinitely.

    Confirmed live on gastownhall/gascity#6220: MERGED 2026-09-10T15:20:57Z by
    quad341 (a direct, non-bot merge that bypassed mpr's own merge call),
    still carrying the label days later.

    This is the identical bug SHAPE obe-hold-sweep.py already fixed for mpr's
    own bd-side mpr-hold-triage beads (gm-n5tp9p piece 2) — a resolved-
    upstream artifact nothing ever revisits to clean up. This sweep is that
    same fix, ported to the GitHub-label side. See gm-wtpeh1 for the full
    root-cause investigation: this is one of two independent causes found
    there. The other — mayor-granted waivers never causing the GitHub
    release-gate/deploy-clearance status to be posted — is a separate,
    deployer-side fix, split into its own bead, and is NOT touched here.

SCOPE: only repos where the label can exist at all
    blocked_on_deploy_gate_label only ever gets applied where
    deploy_gate_enforcement_enabled=True in repo-policy.py (today: only
    gastownhall/gascity — the only repo that runs the deployer role). Repos
    are discovered by scanning repo-policy.py's own POLICIES dict for that
    flag, not from order-review-queue.py's MAINTAINER_PR_REVIEW_REPOS scope —
    a different axis (which repos the review queue currently walks) that a
    stale-labeled PR must not depend on: a repo could stop being queue-
    reviewed while a PR it already labeled sits unresolved, and this sweep
    must still find it.

WHAT IT NEVER DOES
    Never touches a PR that is still OPEN upstream — removing this label
    from an open PR is a live merge-gate decision (deploy_gate_clearance()'s
    job, re-derived fresh every publish-review.sh run), not a cleanup
    sweep's. Only MERGED/CLOSED PRs are in scope. Any `gh` error skips that
    repo for this run rather than guessing (fail-closed, retried next run —
    mirrors obe-hold-sweep.py's upstream_state contract). Never mails on an
    ordinary run (gm-cu1ig8); the one exception is maybe_alert_blind, when
    every lookup in a run fails.

Usage:
    deploy-gate-label-sweep.py                                        # normal run
    MPR_DEPLOY_GATE_LABEL_SWEEP_DRY_RUN=1 deploy-gate-label-sweep.py  # log only

Env:
    GC_CITY_ROOT                           — city directory, state file placement only (default: cwd)
    MPR_DEPLOY_GATE_LABEL_SWEEP_DRY_RUN=1   — log only, no gh label-removal / mayor mail
    MPR_REPO_POLICY_PATH                    — override path to repo-policy.py (tests only)
"""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

CITY = Path(os.environ.get("GC_CITY_ROOT", os.getcwd()))
STATE_DIR = CITY / ".gc" / "state" / "mpr-deploy-gate-label-sweep"
BLIND_STATE_PATH = STATE_DIR / "blind-alert.json"
BLIND_ALERT_COOLDOWN = dt.timedelta(hours=24)
DRY_RUN = os.environ.get("MPR_DEPLOY_GATE_LABEL_SWEEP_DRY_RUN") == "1"

REPO_POLICY_PATH = Path(
    os.environ.get("MPR_REPO_POLICY_PATH")
    or (Path(__file__).resolve().parent / "repo-policy.py")
)

_REPO_POLICY_MODULE = None


def _repo_policy_module():
    # Cached, loaded once via importlib — repo-policy.py's filename has a
    # hyphen, so it cannot be a plain `import` (same reason
    # order-review-queue.py loads it this way).
    global _REPO_POLICY_MODULE
    if _REPO_POLICY_MODULE is None:
        spec = importlib.util.spec_from_file_location(
            "mpr_repo_policy_dgls", REPO_POLICY_PATH
        )
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _REPO_POLICY_MODULE = module
    return _REPO_POLICY_MODULE


def gate_enforced_repos() -> list[tuple[str, str]]:
    """(repo, label) for every repo-policy.py entry with
    deploy_gate_enforcement_enabled=True and a non-empty configured label."""
    mod = _repo_policy_module()
    out = []
    for repo in mod.POLICIES:
        policy = mod.policy_for(repo)
        label = policy.get("blocked_on_deploy_gate_label") or ""
        if policy.get("deploy_gate_enforcement_enabled") and label:
            out.append((repo, label))
    return out


def stale_labeled_prs(repo: str, label: str) -> list[dict] | None:
    """Every non-open PR in `repo` still carrying `label`. None on any gh
    error — caller must fail closed (skip, retry next run), never guess."""
    out = subprocess.run(
        ["gh", "pr", "list", "--repo", repo, "--label", label, "--state", "all",
         "--limit", "200", "--json", "number,state"],
        capture_output=True, text=True, check=False,
    )
    if out.returncode != 0:
        sys.stderr.write(f"[deploy-gate-label-sweep] gh pr list {repo}: {out.stderr.strip()}\n")
        return None
    try:
        prs = json.loads(out.stdout) or []
    except json.JSONDecodeError:
        sys.stderr.write(f"[deploy-gate-label-sweep] gh pr list {repo}: unparseable JSON\n")
        return None
    return [pr for pr in prs if pr.get("state") != "OPEN"]


def clear_label(repo: str, pr: dict, label: str) -> bool:
    number = pr["number"]
    how = pr.get("state", "RESOLVED")
    if DRY_RUN:
        sys.stderr.write(
            f"[deploy-gate-label-sweep] DRY: would remove {label} from "
            f"{repo}#{number} ({how})\n"
        )
        return True
    out = subprocess.run(
        ["gh", "pr", "edit", str(number), "--repo", repo, "--remove-label", label],
        capture_output=True, text=True, check=False,
    )
    if out.returncode != 0:
        sys.stderr.write(
            f"[deploy-gate-label-sweep] remove-label failed for {repo}#{number}: "
            f"{out.stderr.strip()}\n"
        )
        return False
    return True


def maybe_alert_blind(checked: int, errors: int) -> None:
    """Mirrors obe-hold-sweep.py's carve-out: every lookup failing this run
    reads as GitHub itself being unreachable, not that every repo
    coincidentally broke at once. At most once per cooldown (gm-cu1ig8: no
    mail on ordinary outcomes; this is the one exception)."""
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
         "-s", "deploy-gate-label-sweep: blind this run",
         "-m",
         f"All {checked} gh lookup(s) failed this run — GitHub looks "
         f"unreachable (rate limit, auth, or network), not just a few bad "
         f"repos. No labels were touched; this is a report, not an error the "
         f"sweep can fix. Will retry next run; this alert repeats at most "
         f"once per {BLIND_ALERT_COOLDOWN} until a run succeeds."],
        capture_output=True, text=True, check=False,
    )
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    BLIND_STATE_PATH.write_text(json.dumps({"alerted_at": now.isoformat()}))


def main() -> int:
    repos = gate_enforced_repos()
    cleared: list[str] = []
    checked = 0
    errors = 0
    for repo, label in repos:
        prs = stale_labeled_prs(repo, label)
        checked += 1
        if prs is None:
            errors += 1
            continue
        for pr in prs:
            if clear_label(repo, pr, label):
                cleared.append(f"{repo}#{pr['number']}")

    sys.stderr.write(
        f"[deploy-gate-label-sweep] repos={len(repos)} checked={checked} "
        f"cleared={len(cleared)} errors={errors}\n"
    )
    if cleared:
        sys.stderr.write("[deploy-gate-label-sweep] " + "; ".join(cleared) + "\n")

    # No mayor mail on ordinary runs — see module docstring / gm-cu1ig8.
    maybe_alert_blind(checked, errors)
    return 0


if __name__ == "__main__":
    sys.exit(main())
