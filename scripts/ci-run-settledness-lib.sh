#!/usr/bin/env bash
#
# ci-run-settledness-lib.sh — is every GitHub Actions run for a head SHA
# run-level "completed"?
#
# Sourced by:
#   scripts/ci-gate-lib.sh   (gate-time — classify_ci_state, rerun_failed_checks)
#   commands/review-pr.sh    (synthesis-time — summarize_ci_settled)
#   tests/test-ci-gate.sh
#
# This file only defines functions; sourcing it must not produce output or
# mutate state.
#
# WHY THIS IS NOT IN ci-state-lib.sh (gm-1vci5a)
# -----------------------------------------------
# ci-state-lib.sh's contract, stated in its own header, is pure functions
# over rollup JSON already on STDIN — no live `gh` calls, and sourcing it
# mutates nothing. mpr_ci_runs_settled() below calls `gh api` itself: given a
# head SHA, it asks GitHub directly whether every workflow run against that
# SHA has reached run-level completion. That is a live check, not a
# classification of data the caller already fetched, so it cannot live next
# to mpr_classify_rollup without breaking the guarantee every consumer of
# THAT file relies on. Two files, two contracts, one topic.
#
# WHY RUN-LEVEL .status, NOT CHECK-LEVEL pending==0
# ---------------------------------------------------
# A statusCheckRollup can look terminal (0 pending) while GitHub is still
# populating `needs:`-gated jobs that don't exist in the rollup yet, or a
# rerun has cleared old conclusions before enqueuing the replacement jobs —
# both produce a stale but confident-looking passing/failing verdict.
# Requiring every workflow_runs[].status for the SHA to equal "completed" is
# immune to both: a job that doesn't exist yet, or a run mid-requeue, shows
# up as a non-"completed" run, not as an empty rollup slot. Mayor's ruling on
# gm-1vci5a.
#
# Requires REPO_FULL in the caller's environment (both ci-gate-lib.sh and
# review-pr.sh already require/export it).

mpr_ci_runs_settled() {
    # Returns: settled | unsettled | unknown
    #
    # "settled" means every GitHub Actions workflow run for the given head SHA
    # has reached run-level completion (status=="completed"). Gate on
    # run-level .status, never on check-level pending==0 or timestamps — a
    # check rollup can look terminal while GitHub is still mid-update on the
    # runs backing it.
    #
    # An empty run list reads as settled, not unsettled: no workflow run
    # exists yet for this SHA at all, which is a different, vacuous case from
    # "a run exists and hasn't completed" — there's nothing here to wait on,
    # so callers with a genuinely-empty board (e.g. rerun_failed_checks
    # finding no matching runs on a fully-settled board) still escalate
    # immediately rather than waiting out a timeout for nothing.
    local sha="$1"
    local statuses
    statuses="$(gh api "repos/$REPO_FULL/actions/runs?head_sha=$sha&per_page=100" \
        --jq '.workflow_runs[]?.status' 2>/dev/null)" || { printf 'unknown\n'; return 0; }
    if [[ -z "$statuses" ]]; then
        printf 'settled\n'
        return 0
    fi
    if grep -qv '^completed$' <<<"$statuses"; then
        printf 'unsettled\n'
    else
        printf 'settled\n'
    fi
}
