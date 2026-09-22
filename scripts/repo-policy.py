#!/usr/bin/env python3
"""
Repo policy for maintainer-pr-review.

Returns a JSON object describing how to handle a given owner/repo:
  - whether to apply status/* labels
  - whether auto-merge is allowed (and the merge method)
  - the label names used (so the rest of the pack can reference one place)

Usage:
  repo-policy.py <owner/repo>

The output is JSON on stdout. Adding a new repo is a config edit here.
"""

from __future__ import annotations

import json
import os
import sys


# Default policy applied when a repo isn't explicitly known. Conservative:
# no labels, no auto-merge, NOT a maintained repo (the publish step must NOT
# post formal `gh pr review` calls; comment-only feedback is allowed).
# Safe for any new repo until we configure it.
DEFAULT_POLICY = {
    "labels_enabled": False,
    "queue_label": "",
    "reviewing_label": "",
    "blocked_on_rebase_label": "",
    "merge_queued_label": "",
    "ready_to_merge_label": "",
    # Per-PR human-review opt-out: when this label is present on a PR, the
    # publish step posts its synthesis as a comment (audit trail) but does
    # NOT attempt to merge. Used when the maintainer wants another human's
    # eyes on a specific self-authored or otherwise sensitive PR before it
    # lands. Empty string disables the feature for this repo.
    "human_review_required_label": "",
    "auto_merge_enabled": False,
    "merge_method": "squash",
    "human_merge_stopgap": True,
    # is_maintained_repo: when False, the publish step MUST NOT post formal
    # GitHub reviews (APPROVE / REQUEST_CHANGES). Synthesis output may be
    # posted as a regular `gh pr comment` framed as fellow-contributor
    # feedback, never with a maintainer-tier review state. See gm-mig0kf for
    # the incident that motivated this gate (2026-05-17, gastownhall/beads).
    "is_maintained_repo": False,
    # flake_rerun_budget: how many autonomous `gh run rerun --failed`
    # attempts the ci-gate may issue when synthesis pre-classified a CI
    # failure as non-blocking AND the failing checks look like flakes
    # (see known_flake_check_prefixes + sibling-shard heuristic in
    # scripts/ci-gate-lib.sh). Default 1 — one defensive rerun, the
    # historical behavior. Maintained repos with known-flake CI shapes can
    # raise this (gascity uses 3). Bead: gm-azd1ly.
    "flake_rerun_budget": 1,
    # known_flake_check_prefixes: per-repo allowlist of check-name
    # prefixes whose failures are pre-approved as flakes for autonomous
    # rerun (provided synthesis confidence=high). The match is a `*`-free
    # prefix; e.g. "cmd/gc process / shard" matches any
    # "cmd/gc process / shard N of M" check name. The sibling-shard
    # heuristic still applies; this allowlist is the per-repo escape
    # hatch when sibling-shard signal is unavailable. Bead: gm-azd1ly.
    "known_flake_check_prefixes": [],
    # stack_detection: how detect_stacks (order-review-queue.py) groups PRs
    # into stacks for stack-aware review (gm-b2hf31). One of:
    #   "base_ref"      — (default) walk base->head ref chains only: PR B is
    #                     stacked on PR A when B.baseRefName == A.headRefName.
    #                     Correct for stacks submitted with chained bases.
    #   "dotted_branch" — ALSO reconstruct stacks whose members were all
    #                     flattened onto the default branch (base=main) but
    #                     carry positional branch names "<root>.<N>"
    #                     (e.g. ga-ihrikr.1 / .3 / .4). Same-author-guarded and
    #                     strictly ADDITIVE: it only regroups PRs the base->head
    #                     pass left standalone, so it never alters a genuine
    #                     base->head stack. Opt in per repo for authors who
    #                     submit stacks this way (quad341 on gascity).
    # An unknown value degrades to "base_ref". Bead: gm-b2hf31.
    "stack_detection": "base_ref",
    # stack_detection_excluded_lanes: denylist of head_ref lane prefixes
    # (the text before the first "/", e.g. "deploy" in "deploy/ga-x.2-b")
    # that "dotted_branch" detection must NOT group into a stack, even when
    # the dotted "<root>.<N>" suffix matches. Same shape/spirit as
    # known_flake_check_prefixes above: empty denylist is the safe default
    # (exclude nothing) rather than an allowlist that silently misses new
    # lanes. Added because a bot- or tooling-owned lane can legitimately
    # reuse a contributor's dotted-branch naming convention for unrelated,
    # independently-mergeable PRs; grouping those into one stack blocks them
    # on each other for no reason. Bead: gm-83eaei.
    "stack_detection_excluded_lanes": [],
    # branch_protection_ruleset_id: GitHub ruleset ID whose
    # required_status_checks define the mandatory CI surface for this
    # repo's default branch. main-ci-watcher reads this to filter its
    # alerts to only branch-protection-required checks (ga-zzogfj). None
    # means "unknown / not applicable"; the watcher falls back to filing
    # for all failing checks (old behavior).
    "branch_protection_ruleset_id": None,
    # alert_only_enrolled_checks: repo-level, declarative, defaults empty.
    # main-ci-watcher unions this with the LIVE required contexts it
    # fetches from branch_protection_ruleset_id (ga-glwaz5.3.1) — it does
    # not replace or widen the required surface, it only adds specific,
    # exact-named non-required checks to the alert-only watch list.
    "alert_only_enrolled_checks": [],
    # scanner_advisory_checks: repo-level, declarative map of check name ->
    # its GitHub Actions workflow file (relative to .github/workflows/).
    # Empty by default. A check name here is ELIGIBLE to be treated as
    # advisory-only (gm-qq561t) rather than merge-blocking when, at gate
    # time, it ALSO satisfies: not required by branch_protection_ruleset_id
    # (read live, never cached), and a fresh re-scan of the base branch
    # (same workflow, same pinned scanner version) also fails -- meaning the
    # PR's diff did not cause the failure and there is nothing an individual
    # PR can do about it. Declared, not name-matched, for the same reason
    # evidence_check_prefixes/opt_in_check_prefixes are (ci-state-lib.sh):
    # real check names rarely self-describe, and three prior hand-maintained
    # required-check lists already drifted from the truth silently.
    "scanner_advisory_checks": {},
    # scanner_advisory_alert_tools: repo-level, declarative map of a
    # code-scanning alert's `tool.name` (as codeql-precheck.sh normalizes it)
    # to the scanner_advisory_checks key naming that same scanner's CI rollup
    # check. Needed because the two features read different GitHub surfaces
    # that name the same scanner differently: code-scanning/alerts reports
    # the raw tool name ("govulncheck", "Trivy", "Scorecard"), while
    # statusCheckRollup reports the workflow's own check name ("Go module
    # vulnerabilities"). Without this bridge, codeql-precheck.sh's alert-level
    # exemption (gm-p6pkzr) could not call mpr_sa_check_is_required /
    # mpr_sa_workflow_for_check at all -- both key off the rollup name, never
    # the tool name, and the two are not string-equal for any scanner. Empty
    # by default, same as scanner_advisory_checks itself: a tool with no
    # entry here is simply never eligible for the exemption.
    "scanner_advisory_alert_tools": {},
    # own_authors: GitHub login(s) that count as "us" for is_our_own_pr()
    # (ci-gate-lib.sh) and its Python twin (order-review-queue.py). Gates
    # deploy_gate_clearance's enforcement, run-pr.sh's hold-blocks-merge
    # check, and the is_own_pr split-routing flag — every one of them must
    # answer the same question the same way.
    #
    # DEFAULT, NOT OPT-IN, AND WHY. GC_MPR_OWN_AUTHORS started as the only
    # source of truth, set on exactly one order's check/exec lines
    # (maintainer-pr-review-queue.toml). Every other entry point --
    # run-pr.sh run by hand (including a maintainer's own E4 runner),
    # clear-hold re-runs, direct publish-review -- never set that variable,
    # so is_our_own_pr() answered "not ours" on all of them and the deploy
    # gate silently failed OPEN for our own PRs on every path but the one
    # order (gm-li7zdq, found while re-reviewing gm-8pbn9s before merge).
    # An unset env var must not mean "nobody is us"; it must mean "use the
    # default we already know". This key IS that default, read fresh by
    # every entry point via policy_for(repo) so there is exactly one place
    # to change it. GC_MPR_OWN_AUTHORS remains a live override (e.g. a
    # throwaway fork identity in a test rig) -- set it to replace this
    # list for that run, not to enable a feature that is otherwise off.
    "own_authors": ["quad341"],
    # deploy_gate_enforcement_enabled: refuse merge-intent dispositions on
    # internally-authored PRs until the PR's CURRENT head carries a success
    # status in deploy_gate_status_context (ga-xykek3 / ga-6z76y6.2). OFF by
    # default and deliberately so: most repos here have no deployer role and
    # will never post that status, so enforcing unconditionally would stick
    # every internal PR on them in held_for_deploy_gate forever. Flip on only
    # for repos that actually run the Gas City deploy-gate pipeline.
    "deploy_gate_enforcement_enabled": False,
    # deploy_gate_status_context: the commit-status context the deployer
    # writes at gate-PASS and scripts/deploy-gate-lib.sh reads back. Producer
    # and consumer MUST agree on this string — packs/actual/tests/
    # test-deploy-clearance-publication.sh asserts they do, because a mismatch
    # leaves both halves individually correct and the gate silently dead.
    "deploy_gate_status_context": "release-gate/deploy-clearance",
    # blocked_on_deploy_gate_label: applied (and ready-to-merge removed) when
    # clearance is missing, so a held PR is legible in the PR list rather than
    # just quietly unmerged. Empty string disables the label op for this repo,
    # same as every other label here.
    "blocked_on_deploy_gate_label": "blocked-on-deploy-gate",
    # generated_artifacts: which committed-but-generated files may be dropped
    # from the model payload, and THE EVIDENCE THAT LICENSES DROPPING THEM.
    #
    # WHY THIS IS PER-REPO AND DEFAULTS TO EMPTY. Skipping a file because it
    # "looks generated" is a published smuggling channel: anyone who learns the
    # pattern can put unreviewed code behind it. What makes an exclusion
    # legitimate is not the filename — it is that THIS repository regenerates
    # the file and diffs the result, in GitHub's sandbox, on a read-only token,
    # on this exact head, and says so in a check we can read. gastownhall/gascity
    # happens to run such a job. Most repos do not, and for them the correct
    # behavior is to exclude nothing and review everything, which is what an
    # empty declaration here produces.
    #
    #   verify_check — the check NAME, exactly as statusCheckRollup reports it.
    #   paths        — EXACTLY what that check diffs, no wider. A path listed
    #                  here that the check does not actually verify is the
    #                  smuggling channel, just with extra steps. Derive this
    #                  list from the check's own source, not from intuition.
    #
    # Exclusion happens ONLY when the named check concluded SUCCESS on the head
    # under review. Failure, pending, absent, unreadable, or an undeclared repo
    # all mean: change nothing, review everything (scripts/generated-artifacts-lib.sh).
    "generated_artifacts": {
        "verify_check": "",
        "paths": [],
    },
    # test_evidence: which of THIS repo's checks constitute real evidence that
    # the code was evaluated, and which of those are opt-in suites that only run
    # when somebody asks. Read by mpr_test_evidence (scripts/ci-state-lib.sh),
    # which answers "was this code actually tested?" — a question deliberately
    # ORTHOGONAL to mpr_classify_rollup's "is anything red?".
    #
    # WHY THIS IS DECLARED PER-REPO AND NOT A NAME HEURISTIC. The obvious
    # implementation matches check names against /test|spec|suite|e2e/. Measured
    # against this repo's real check names, it does not survive: gascity's test
    # checks are named "Integration / packages-core-1-of-4",
    # "Contract / acceptance A (bd current)", "cmd/gc process / shard 7 of 12",
    # "Worker core phase 2 summary" — almost none contain the word "test". A
    # name heuristic reports "tests: not run" on a fully-tested PR, i.e. a false
    # alarm on essentially every PR, and a signal that cries wolf is worse than
    # no signal at all. What makes a check real evidence is not its name; it is
    # that THIS repository runs it as a suite that evaluates the code. Same
    # shape as generated_artifacts above: per-repo, derived from the repo's own
    # CI, empty by default, consequence stated honestly rather than guessed.
    #
    #   evidence_check_prefixes — checks that evaluate the code. `*`-free
    #                             prefixes, matching known_flake_check_prefixes'
    #                             convention, so one entry covers a sharded
    #                             family ("... N of 12").
    #   opt_in_check_prefixes   — the subset that only runs when requested (a
    #                             label, a manual dispatch). MUST also appear in
    #                             evidence_check_prefixes to have any effect;
    #                             it selects among evidence checks, it does not
    #                             add any.
    #
    # DO NOT declare aggregates ("Check", "CI / required") as evidence. They can
    # conclude SUCCESS while every job beneath them skipped, which is precisely
    # the vacuous green this axis exists to expose.
    #
    # An empty declaration yields "undeclared", which is explicitly NOT "passed"
    # and not silence — the caller says the question is unanswerable here rather
    # than implying tests ran (ga-4gm3g5 NFR-2: ambiguity is untrusted, not green).
    "test_evidence": {
        "evidence_check_prefixes": [],
        "opt_in_check_prefixes": [],
    },
}


# OPERATOR_GITHUB_LOGINS: the GitHub account(s) that ARE the operator (a
# human principal, not our pipeline identity) for gm-8mmefn's operator-item
# intake. Deliberately global, NOT a policy key inside DEFAULT_POLICY/POLICIES:
# own_authors above answers "is this us" and is legitimately repo-scoped (a
# fork could need a different bot login per repo); the operator is the same
# person on every repo, so a per-repo override would only invite drift between
# triager-poll's watch and mpr's CI-hold routing -- the two consumers gm-8mmefn
# requires to agree. One list, read by both via this module.
#
# ENV OVERRIDE: GC_OPERATOR_GITHUB_LOGINS (comma/space separated) REPLACES this
# list for the run when set and non-empty; unset or empty falls back to the
# default here. Same shape as GC_MPR_OWN_AUTHORS/own_authors (gm-li7zdq) and
# for the same reason: an unset env var must mean "use the known default", not
# "nobody is the operator".
OPERATOR_GITHUB_LOGINS = ["rowan-ashcombe"]


def operator_github_logins() -> list[str]:
    """Resolve the operator-accounts allowlist (gm-8mmefn): GC_OPERATOR_GITHUB_LOGINS
    (comma/space separated) when set and non-empty, else OPERATOR_GITHUB_LOGINS."""
    raw = os.environ.get("GC_OPERATOR_GITHUB_LOGINS", "").strip()
    if raw:
        return [tok for tok in raw.replace(",", " ").split() if tok]
    return list(OPERATOR_GITHUB_LOGINS)


POLICIES: dict[str, dict] = {
    "gastownhall/gascity": {
        # Verified 2026-08-23 against .github/workflows/ci.yml:449 and the three
        # things that job actually runs. Every path below is quoted from the
        # `git diff` line of the check that regenerates it — nothing inferred:
        #
        #   make dashboard-ci  (Makefile: dashboard-ci)
        #       internal/api/dashboardspa/web/shared/src/generated/gc-supervisor-client
        #       internal/api/dashboardspa/dist
        #   make spec-ci  (Makefile: spec-ci)
        #       internal/api/openapi.json, docs/reference/schema/openapi.{json,txt},
        #       docs/reference/schema/events.{json,txt},
        #       internal/api/genclient/client_gen.go
        #   scripts/check-generated-docs-drift.sh  (GEN_PATHS)
        #       docs/reference/cli.md, docs/reference/config.md,
        #       docs/reference/schema/{city,pack}-schema.{json,txt}
        #
        # If that job's coverage changes, THIS LIST MUST CHANGE WITH IT. A path
        # left here after the check stops verifying it is unreviewed code with a
        # citation that no longer means anything.
        "generated_artifacts": {
            "verify_check": "Preflight / generated artifacts",
            "paths": [
                "internal/api/dashboardspa/web/shared/src/generated/gc-supervisor-client/**",
                "internal/api/dashboardspa/dist/**",
                "internal/api/openapi.json",
                "internal/api/genclient/client_gen.go",
                "docs/reference/schema/openapi.json",
                "docs/reference/schema/openapi.txt",
                "docs/reference/schema/events.json",
                "docs/reference/schema/events.txt",
                "docs/reference/cli.md",
                "docs/reference/config.md",
                "docs/reference/schema/city-schema.json",
                "docs/reference/schema/city-schema.txt",
                "docs/reference/schema/pack-schema.json",
                "docs/reference/schema/pack-schema.txt",
            ],
        },
        "labels_enabled": True,
        "queue_label": "status/needs-review-auto",
        "reviewing_label": "status/reviewing",
        "blocked_on_rebase_label": "status/blocked-on-rebase",
        "merge_queued_label": "status/merge-queued",
        "ready_to_merge_label": "status/ready-to-merge",
        "human_review_required_label": "status/human-review-required",
        # Maintainer merge perms fixed 2026-05-11 — auto-merge enabled on
        # approved / verified-fix-merge categories.
        "auto_merge_enabled": True,
        "merge_method": "squash",
        "human_merge_stopgap": False,
        # We are maintainers here — formal `gh pr review` is appropriate.
        "is_maintained_repo": True,
        # Sharded test suites with sibling shard rerun history. Three
        # autonomous reruns are well within the wall-clock budget of a
        # single shard, and the sibling-shard heuristic in ci-gate-lib.sh
        # keeps us from rerunning a structural failure as if it were a flake.
        "flake_rerun_budget": 3,
        "known_flake_check_prefixes": [
            "cmd/gc process / shard",
            "Integration / packages-cmd-gc",
            # root-fix: ga-jtjaiy — remove when WP-A (GC_BD_PROBE_TIMEOUT env var in
            # cmd/gc/pool.go) or WP-B (bd ready --limit=1 default in
            # build_desired_state.go) lands on main. Flake root cause: scale_check
            # bd-ready calls time out under busy CI runners, causing 12-minute gaps
            # between parallel persona-review fan-out steps (4 × bdProbeTimeout=180s).
            "Integration / review-formulas",
        ],
        # quad341 submits stacks here with every member flattened onto main
        # (the stack lives in positional branch naming ga-<id>.<N> + PR body,
        # not chained base refs). Opt into dotted-branch reconstruction so
        # stack-aware review actually sees them. Bead: gm-b2hf31.
        "stack_detection": "dotted_branch",
        # polecat (gastown's PR-opening worker role, mol-polecat-pr/-work)
        # also pushes to branches under a "polecat/" lane prefix, and its
        # per-bead branch names can incidentally collide with the
        # "<root>.<N>" dotted-branch shape quad341 uses for real stacks.
        # Those are independent, unrelated single-PR pieces of work, not a
        # stack — grouping them would block each on the others for no
        # reason. Exclude the lane rather than tighten the dotted-branch
        # regex, since the regex match is correct; the lane just isn't a
        # human authoring a stack. Bead: gm-83eaei.
        "stack_detection_excluded_lanes": ["polecat"],
        # Ruleset 14017226 guards the main branch. Required contexts are read
        # live from the ruleset API so changes take effect without a policy
        # edit (ga-zzogfj / ga-m133uw). Currently: Check (or CI / required
        # after the migration in ga-m133uw) + four Analyze (*) checks.
        "branch_protection_ruleset_id": 14017226,
        # Preflight / unit cover (noncmdgc): push-only job (.github/workflows/
        # ci.yml, `if: github.event_name == 'push'`), absent from ci-preflight,
        # ci-integration, and ci-required's needs: — never PR-gated, never
        # main-ci-watcher-visible before this enrollment (ga-glwaz5.3.1).
        "alert_only_enrolled_checks": ["Preflight / unit cover (noncmdgc)"],
        # gm-qq561t: these three are the vulnerability-scanner checks that go
        # red across every open PR at once when the Go vuln DB (or an image
        # base layer, or Scorecard's own heuristics) publishes/changes with
        # nothing any individual PR can do about it. None of the three is in
        # ruleset 14017226's required contexts today -- confirmed live, not
        # assumed -- but that is re-checked at gate time regardless; this map
        # only says WHICH checks are eligible to be considered, never that
        # they currently are exempt. Workflow files confirmed against
        # .github/workflows/ on 2026-09-15: govulncheck.yml has no `paths:`
        # filter and is workflow_dispatch-able; container-scan.yml and
        # scorecard.yml likewise (scorecard.yml has no pull_request trigger
        # at all, dispatch is its only PR-triggerable path).
        "scanner_advisory_checks": {
            "Go module vulnerabilities": "govulncheck.yml",
            "Image vulnerabilities": "container-scan.yml",
            "Scorecard analysis": "scorecard.yml",
        },
        # gm-p6pkzr: bridges code-scanning alerts' tool.name to the three
        # rollup check names immediately above, so codeql-precheck.sh's
        # per-alert exemption can reuse the same eligibility/required/
        # reproduces-on-base machinery scanner_advisory_checks already
        # drives for the CI-polling path. CodeQL is deliberately absent:
        # it has no scanner_advisory_checks entry here, so a CodeQL finding
        # can never become eligible -- it is real source-code-analysis
        # output, not a scanner-DB-drift false alarm, and gm-4als58 (this
        # script's original motivation) must keep blocking on it.
        "scanner_advisory_alert_tools": {
            "govulncheck": "Go module vulnerabilities",
            "Trivy": "Image vulnerabilities",
            "Scorecard": "Scorecard analysis",
        },
        # The only repo that runs the deployer role, so the only one where a
        # missing clearance status means "the gate has not run yet" rather
        # than "no gate exists" (ga-xykek3). External PRs here are unaffected —
        # deploy_gate_clearance() clears them before it ever looks at a status.
        "deploy_gate_enforcement_enabled": True,
        # Derived 2026-08-25 from .github/workflows/ci.yml + mac-regression.yml
        # + review-formulas.yml job names, then VALIDATED against four real
        # rollups rather than trusted: PR 4967 (the incident — fork PR, ci.yml
        # never ran) matches 0 of 16 checks -> not-run-absent, while PRs 5003 /
        # 5576 / 5580 match 62 of 86-88 -> passed. That pair of results is the
        # whole point: the signal must fire on 4967 and stay silent everywhere
        # else, or it gets ignored within a day.
        #
        # Concrete evaluators only. Deliberately EXCLUDED, each for a reason:
        #   Check, CI / required, CI / preflight, CI / integration
        #                       — aggregates; can go green over an all-skipped
        #                         graph, which is the vacuous green we are hunting.
        #   Analyze, CodeQL, Go module vulnerabilities, Scorecard
        #                       — security scanning; mpr already has a CodeQL
        #                         axis, and "the scanner ran" is not "the code
        #                         was tested".
        #   Dispatch requested suite
        #                       — a label dispatcher that skips on nearly every
        #                         label event on every PR (six such skips on
        #                         4967 alone). Declaring it would fire this
        #                         signal constantly.
        #   Detect changes, Runner policy, Release config,
        #   review-formulas routing, Mac regression / gate, Mac regression summary
        #                       — routing/infrastructure, not evaluation.
        #   remove-label, remove-triage-label, request-docs-review, [code]smith
        #                       — label/docs bots. On 4967 these ARE the seven
        #                         "successes" that produced `ci status: passing`.
        #
        # If ci.yml's job names change, THIS LIST MUST CHANGE WITH IT. A prefix
        # left here after a rename silently stops matching, and the state decays
        # to not-run-absent — which reads exactly like a real 4967. That is why
        # mpr_test_evidence_detail names the checks it counted: a stale
        # declaration is then visible as a stale declaration.
        "test_evidence": {
            "evidence_check_prefixes": [
                "Preflight / static checks",
                "Preflight / unit cover",
                "Preflight / acceptance",
                "Preflight / generated artifacts",
                "Contract / ",
                "Contract radar",
                "cmd/gc process / shard",
                "cmd/gc product metrics testhook",
                "Credential provider / ",
                "Integration / ",
                "Worker core",
                "Pack compatibility gate",
                "Dashboard SPA",
                "openclaw-bridge Node tests",
                "MCP mail conformance",
                "Docker session",
                "K8s session",
                # Opt-in; see below. Listed here too because opt_in_check_prefixes
                # selects among evidence checks rather than adding any.
                "Mac / ",
            ],
            # Dispatched only by the `needs-mac` label (dispatch-labeled-pr-suite.yml),
            # so all 10 `Mac / *` checks are SKIPPED on every ordinary PR.
            "opt_in_check_prefixes": [
                "Mac / ",
            ],
        },
    },
    "OakfernStudios/OFClient": {
        # No status/* label scheme exists in this repo. All label ops are
        # skipped silently — labels_enabled=False means we don't even try.
        "labels_enabled": False,
        "queue_label": "",
        "reviewing_label": "",
        "blocked_on_rebase_label": "",
        "merge_queued_label": "",
        "ready_to_merge_label": "",
        # Maintainer has merge perms here. Auto-merge is allowed for
        # auto-merge / verified fix-merge categories.
        "auto_merge_enabled": True,
        "merge_method": "squash",
        "human_merge_stopgap": False,
        # We are maintainers here — formal `gh pr review` is appropriate.
        "is_maintained_repo": True,
        # No known-flake patterns surveyed yet; stick with the 1-rerun
        # default until we have a documented flake to add. The sibling-shard
        # heuristic still gives autonomous reruns when shards diverge.
        "flake_rerun_budget": 1,
        "known_flake_check_prefixes": [],
    },
    "quad341/driftpad": {
        # Added 2026-06-03 (operator) — quad341's own repo; mpr checks its PRs.
        # No status/* label scheme assumed; label ops skipped silently.
        "labels_enabled": False,
        "queue_label": "",
        "reviewing_label": "",
        "blocked_on_rebase_label": "",
        "merge_queued_label": "",
        "ready_to_merge_label": "",
        "human_review_required_label": "",
        # Conservative default for a freshly-added repo: full review (we are the
        # maintainer — it's the operator's repo, so formal gh reviews are OK) but
        # HUMAN merge, NOT auto-merge, until the operator promotes it. Flip
        # auto_merge_enabled=True to match gascity/OFClient.
        "auto_merge_enabled": False,
        "merge_method": "squash",
        "human_merge_stopgap": True,
        "is_maintained_repo": True,
        "flake_rerun_budget": 1,
        "known_flake_check_prefixes": [],
    },
}


# Hard deny-list — these repos are off-limits to mpr entirely, no matter what
# the policy says or what GC_MPR_ALLOW_UNMAINTAINED is set to. This goes
# beyond is_maintained_repo: even fellow-contributor `gh pr comment` posts
# are forbidden here. The entry-point gates (run-pr.sh / review-pr.sh /
# stack-review.sh / stack-publish.sh) check is_denied_repo BEFORE the
# is_maintained_repo gate; the override env var does NOT apply to deny.
# Operator 2026-05-26: stop bothering the beads maintainers.
# Operator 2026-07-14: pause mpr on OFClient (checking in too much); the
# OFClient factory keeps running — this only stops mpr from reviewing/merging
# OakfernStudios/OFClient PRs. Revisit when the operator has more time.
DENY_REPOS = frozenset({
    "gastownhall/beads",
    "OakfernStudios/OFClient",
})


def policy_for(repo: str) -> dict:
    # Repo entries LAYER OVER DEFAULT_POLICY: an entry need only specify the
    # keys it overrides, and a new DEFAULT_POLICY key applies to every repo
    # without editing each entry. (Entries historically re-specified every
    # key; this merge keeps that working — the entry wins for every key it
    # defines — and removes the footgun where a key missing from an explicit
    # entry read back as None instead of its documented default.)
    policy = {**DEFAULT_POLICY, **POLICIES.get(repo, {})}
    policy["repo"] = repo
    policy["is_denied_repo"] = repo in DENY_REPOS
    # Spliced in unconditionally, after the per-repo layering above, so no
    # POLICIES entry can override it: operator_accounts is global (see
    # OPERATOR_GITHUB_LOGINS), not a per-repo policy value.
    policy["operator_accounts"] = operator_github_logins()
    return policy


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: repo-policy.py <owner/repo>", file=sys.stderr)
        return 2
    json.dump(policy_for(sys.argv[1]), sys.stdout, indent=2, sort_keys=True)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
