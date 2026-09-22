#!/usr/bin/env bash
#
# deploy-gate-lib.sh — SHA-keyed deploy-gate clearance for internally-authored
# pipeline PRs. Design ga-xykek3 §3-4; implementation bead ga-6z76y6.2.
#
# WHY THIS EXISTS
# ---------------
# mpr and the deploy pipeline are two independent autonomous loops with no
# ordering relationship between them. The reviewer creates a `needs-deploy`
# bead (a bd side-effect, invisible to GitHub); mpr polls PR/CI state on its
# own schedule and merges (a GitHub side-effect, invisible to bd). Nothing
# serialized the two, so on 2026-08-03 mpr fix-merged gastownhall/gascity
# #4943 at 14:43Z — eleven minutes after the deploy bead was filed and one
# minute before the deployer claimed the gate. main took the squash plus a
# maintainer correction, the deploy bead still named the reviewed SHA, and the
# deployer could no longer produce the isolated gated PR its protocol requires.
# The release gate was bypassed and the bead stranded.
#
# THE SIGNAL, AND WHY IT IS SHAPED THIS WAY
# -----------------------------------------
# A GitHub commit status in a dedicated context, written once by the deployer
# at gate-PASS. Three properties do the work:
#
#   * SHA-keyed, not PR- or label-keyed. Any new push — including one of mpr's
#     own fix-merge correction commits — moves HEAD_OID, and a status bound to
#     the old SHA no longer describes the new one. Clearance therefore resets
#     itself on every push; nothing has to remember to strip a label.
#   * success-only. classify_ci_state() (ci-gate-lib.sh) aggregates the Checks
#     API *and* the legacy commit-status API through statusCheckRollup. A
#     `pending` or `failure` posted under our own context would enter that
#     rollup and could flip mpr's CI verdict for the whole PR for reasons that
#     have nothing to do with its CI jobs. Posting only `success`, and reading
#     ABSENCE as "held", keeps this gate orthogonal to CI classification.
#   * opt-in per repo. The pack is shared across repos, most of which have no
#     deployer and will never post the status; gating them unconditionally
#     would strand every internal PR they have. Default off.
#
# NO BD AWARENESS. mpr's ensemble reasons purely from GitHub signals, and this
# file keeps it that way — the commit status is the only new surface it reads.
# It also deliberately does NOT extend hold-notice-lib.sh's marker-file system
# (merge-block.json / arch-hold.json). That system needs a `clear-hold` command
# to complete a recorded verdict, and a bare-delete clear stranded PRs open
# forever in bug class gm-0yv9h. This is a live predicate instead — re-read
# fresh on every publish-review pass, in the style of human_review_required_label
# — so there is no persisted verdict to go stale and clearing is implicit in the
# next successful lookup rather than a separate step that can be done
# incompletely.
#
# Functions only. Nothing may run at source time (same convention as
# do-not-merge-lib.sh / authorship-check.sh).

# deploy_gate_clearance: prints "clear" or "held" on stdout. Always exits 0 —
# the verdict is the stdout string, so a caller can use it in a `$( )` under
# `set -e` without an `|| true`.
#
# Ambient inputs (no positional args, matching is_our_own_pr's convention):
#   DEPLOY_GATE_ENFORCEMENT_ENABLED  "true" to enforce; anything else disables
#   DEPLOY_GATE_STATUS_CONTEXT       status context (default below)
#   REPO_FULL, PR_NUMBER, HEAD_OID   the PR under consideration
#   RUN_DIR                          read by is_our_own_pr
#
# Verdicts:
#   enforcement disabled            -> clear
#   external / community PR         -> clear   (never in the internal pipeline)
#   internal PR, success on HEAD    -> clear
#   anything else                   -> held
#
# FAIL-CLOSED, deliberately inverting this pack's other preflight convention.
# push-denial-lib.sh's mpr_maintainer_push_available fails OPEN on an errored
# API call, by explicit design comment — it exists to save ensemble cost, so
# "unknown -> proceed" is right there. This is a safety gate, and the same
# default would silently reintroduce the race the bead exists to close. A
# transient hold costs one cycle and self-heals on mpr's next pass, the same
# way held_do_not_merge_title and held_for_human_review already do.
deploy_gate_clearance() {
    if [[ "${DEPLOY_GATE_ENFORCEMENT_ENABLED:-false}" != "true" ]]; then
        echo "clear"
        return 0
    fi

    # is_our_own_pr lives in ci-gate-lib.sh; every caller must source it too.
    # Without this guard a missing dependency would return 127, `! ` would
    # invert it to "not ours", and the gate would answer "clear" for every PR
    # on an enforcing repo — silently off, which is the one failure mode this
    # file must not have.
    if ! declare -F is_our_own_pr >/dev/null 2>&1; then
        echo "[deploy-gate] is_our_own_pr is not defined (source ci-gate-lib.sh alongside this file); holding" >&2
        echo "held"
        return 0
    fi

    if ! is_our_own_pr; then
        echo "clear"
        return 0
    fi

    # No head SHA means there is nothing to key clearance to. A status posted
    # for some other commit must never satisfy this PR.
    if [[ -z "${HEAD_OID:-}" ]]; then
        echo "[deploy-gate] no HEAD_OID for $REPO_FULL#${PR_NUMBER:-?}; holding" >&2
        echo "held"
        return 0
    fi

    local context="${DEPLOY_GATE_STATUS_CONTEXT:-release-gate/deploy-clearance}"
    local raw state

    # The combined-status endpoint returns the most recent status per context,
    # so a plain "first match wins" read is correct. Capture the body and the
    # exit status separately rather than piping straight into --jq: that keeps
    # an API failure distinguishable from a well-formed "no such context", and
    # both are worth different words in the log when someone asks why a PR is
    # sitting held.
    if ! raw="$(gh api "repos/$REPO_FULL/commits/$HEAD_OID/status" 2>/dev/null)"; then
        echo "[deploy-gate] status lookup failed for $REPO_FULL@$HEAD_OID; holding (fail-closed)" >&2
        echo "held"
        return 0
    fi

    # --arg, not string interpolation into the filter: the context is
    # policy-supplied, and a quote or backslash in it would otherwise break the
    # jq program and read back as "no clearance" for reasons no one could see.
    state="$(jq -r --arg ctx "$context" \
        '[.statuses[]? | select(.context == $ctx) | .state] | first // ""' \
        <<<"$raw" 2>/dev/null || true)"

    if [[ "$state" == "success" ]]; then
        echo "clear"
        return 0
    fi

    echo "[deploy-gate] $REPO_FULL#${PR_NUMBER:-?}@${HEAD_OID:0:12} has no '$context' success (state='${state:-none}'); holding" >&2
    echo "held"
    return 0
}
