#!/usr/bin/env bash
#
# cherry-pick-lib.sh — the guards and the operator/contributor-facing text for
# the cherry-pick route (gm-ubcxn).
#
# WHY THE ROUTE EXISTS
#
# GitHub does not grant maintainers write access to ORGANIZATION-owned forks —
# whatever `maintainerCanModify` reports (it reports true on exactly the failing
# PRs). gm-9m53s taught mpr to DETECT that up front and stop burning a full
# ensemble pass on a guaranteed 403. It did not give those PRs a way to land.
# gastownhall/gascity#3961 and #4695 sat reviewed, fix prepared, and
# structurally unpushable.
#
# The route: fetch `refs/pull/N/head` (read-only — this works on an org-owned
# fork, and it is the whole reason the route is possible), replay the
# contributor's work onto a branch WE own in the UPSTREAM repo, and merge that.
#
# THE ONE THING THAT MUST NOT GO WRONG
#
# Verified by live probe, not by documentation (four probe PRs on
# quad341/gascity, 2026-07-27):
#
#   A SQUASH MERGE TAKES ITS AUTHOR FROM THE PR CREATOR, NOT FROM THE COMMITS.
#
# Probe 1 is the decisive one: one commit, every identity field on the branch
# was the contributor's, we touched nothing — and the landed commit was still
# authored by the PR creator (us), with the contributor demoted to a
# `Co-authored-by` trailer. So the obvious shape of this route (we open a PR
# from a branch we own; the repo squashes it) DESTROYS contributor authorship BY
# CONSTRUCTION. Operator constraint, 2026-07-27: "we CANNOT lose the
# contributor's authorship."
#
#   merge_method=merge PRESERVES it outright (probe 4: landed commit's author
#   AND committer were the contributor; only the merge bubble is ours).
#
# And `scripts/repo-policy.py` returns `merge_method: "squash"` for EVERY repo,
# including the default. So the failure mode is not hypothetical or future — it
# is what this route does if anyone ever wires it to the per-repo policy the
# rest of the pack correctly obeys. That is why the merge method here is PINNED
# (mpr_cherry_pick_merge_method) rather than looked up, and why
# mpr_cherry_pick_method_is_safe refuses at two independent points in
# commands/cherry-pick-pr.sh: preflight, and immediately before `gh pr merge`.
# A squash is a hard exit, never a downgrade.
#
# Rebase-merge — the textbook answer — is not available: gastownhall/gascity has
# allow_rebase_merge=false and we are not admin, so we cannot enable it.
#
# WHY THE FIX COMMIT IS OURS (a deliberate departure from rule-4-literal)
#
# Elsewhere in the pack, every commit mpr makes on a contributor branch is
# pinned to the CONTRIBUTOR for both author and committer
# (scripts/contributor-identity-lib.sh). That exists for one reason: GitHub's
# squash aggregates `Co-Authored-By` from the author AND the committer of every
# squashed commit, so a maintainer identity anywhere in the PR leaks onto the
# contributor's landed commit (gm-v2icm, #2902, #3055).
#
# This route never squashes at GitHub. There is no aggregation to leak into, so
# the reason for folding the maintainer in disappears — and blame then credits
# each line to whoever actually wrote it. Operator call, 2026-07-27: their
# commit is theirs, our fix commit is ours. See scripts/maintainer-identity-lib.sh.
#
# This file defines functions only; it must not run anything at source time.
# Pure — no network, no git. Unit-tested by tests/test-cherry-pick-route.sh.

# --------------------------------------------------------------------------- #
# G1 — the squash refusal. The single highest-value guard in the feature.
# --------------------------------------------------------------------------- #

# mpr_cherry_pick_merge_method
#   The ONLY merge method this route may use. Deliberately a constant and NOT a
#   repo-policy lookup: repo-policy.py answers "squash" for every repo, and a
#   squash here re-attributes the contributor's entire PR to us (probe 1).
mpr_cherry_pick_merge_method() {
    printf 'merge'
}

# mpr_cherry_pick_method_is_safe METHOD
#   True (0) only for a real merge commit. Everything else — squash, rebase,
#   empty, unset, a typo — is unsafe. Fail-closed on purpose: an unrecognized
#   method is not a reason to guess, and the cost of guessing wrong is a
#   contributor's authorship.
mpr_cherry_pick_method_is_safe() {
    [[ "${1:-}" == "merge" ]]
}

# mpr_cherry_pick_method_refusal METHOD
#   The refusal text. It must name the probe, because the natural reaction to a
#   guard that blocks a merge is to look for the flag that turns it off.
mpr_cherry_pick_method_refusal() {
    local method="${1:-<empty>}"
    printf '%s' "REFUSING TO MERGE: the cherry-pick route requires merge_method='merge' but got '${method}'. This is not a tunable. A SQUASH merge takes its author from the PR CREATOR (us), not from the commits — verified by live probe 2026-07-27: a branch whose every identity field was the contributor's still landed authored by the PR creator, with the contributor demoted to a Co-authored-by trailer. Squashing here would destroy the exact thing this route exists to preserve. Note that scripts/repo-policy.py returns 'squash' for every repo, so this guard is what stands between the route and its own worst outcome; if you are here because you wired the route to the per-repo policy, that is the bug."
}

# --------------------------------------------------------------------------- #
# G2 — pre-publish authorship. The contributor's commit must be theirs on BOTH
# halves before we open a PR. The committer half is the one that has actually
# leaked in production (gm-v2icm), so it is checked, not assumed.
# --------------------------------------------------------------------------- #

# mpr_cherry_pick_export_contributor_identity NAME EMAIL
#   Pin all four GIT_AUTHOR_*/GIT_COMMITTER_* to an identity given EXPLICITLY.
#
#   WHY NOT export_contributor_identity (scripts/contributor-identity-lib.sh)?
#   That helper derives the identity from `git log -1 HEAD`, and its contract
#   says so: "call AFTER `gh pr checkout`, so HEAD is the PR head." On this
#   route HEAD is the MAINTAINER BRANCH, freshly created off the base branch —
#   so HEAD's author is whoever last committed to the base branch, and the
#   helper silently pins the contributor's commit to a stranger. That is not
#   hypothetical: it is what happened on the first run of this code, and G2 is
#   what caught it.
#
#   Here the identity comes from `refs/pull/N/head` — the contributor's actual
#   branch tip, read before we start building anything. Same "pin all four"
#   guarantee as its HEAD-probing sibling (a committer is aggregated by
#   GitHub exactly like an author), just sourced from the right place.
mpr_cherry_pick_export_contributor_identity() {
    local name="${1:-}" email="${2:-}"
    export GIT_AUTHOR_NAME="${name:-contributor}"
    export GIT_AUTHOR_EMAIL="${email:-contributor@users.noreply.github.com}"
    # The committer is the load-bearing half (gm-v2icm).
    export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
    export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
}

# _mpr_cp_lc STRING — lowercase helper (emails compare case-insensitively).
_mpr_cp_lc() { printf '%s' "${1:-}" | tr 'A-Z' 'a-z'; }

# mpr_cherry_pick_identity_verdict WANT_NAME WANT_EMAIL AUTHOR_NAME AUTHOR_EMAIL COMMITTER_NAME COMMITTER_EMAIL
#   Echoes one of:
#     ok                            both halves are the contributor
#     author_mismatch               author is not the contributor
#     committer_mismatch            committer is not the contributor (the gm-v2icm half)
#     author_and_committer_mismatch neither half is
#     unknown                       we could not read an identity to compare
#
#   Names compare exactly (we pinned them from the same source we compare
#   against); emails compare case-insensitively, since git preserves the case a
#   contributor typed and GitHub does not treat it as significant.
mpr_cherry_pick_identity_verdict() {
    local want_n="${1:-}" want_e="${2:-}"
    local an="${3:-}" ae="${4:-}" cn="${5:-}" ce="${6:-}"

    if [[ -z "$want_e" || -z "$ae" || -z "$ce" ]]; then
        printf 'unknown'
        return 0
    fi

    local want_e_lc ae_lc ce_lc
    want_e_lc="$(_mpr_cp_lc "$want_e")"
    ae_lc="$(_mpr_cp_lc "$ae")"
    ce_lc="$(_mpr_cp_lc "$ce")"

    local author_ok=1 committer_ok=1
    [[ "$ae_lc" == "$want_e_lc" && "$an" == "$want_n" ]] || author_ok=0
    [[ "$ce_lc" == "$want_e_lc" && "$cn" == "$want_n" ]] || committer_ok=0

    if   (( author_ok && committer_ok )); then printf 'ok'
    elif (( author_ok ));                 then printf 'committer_mismatch'
    elif (( committer_ok ));              then printf 'author_mismatch'
    else                                       printf 'author_and_committer_mismatch'
    fi
}

# mpr_cherry_pick_identity_refusal VERDICT WANT_NAME WANT_EMAIL AUTHOR_NAME AUTHOR_EMAIL COMMITTER_NAME COMMITTER_EMAIL
mpr_cherry_pick_identity_refusal() {
    local verdict="${1:-}" want_n="${2:-}" want_e="${3:-}"
    local an="${4:-}" ae="${5:-}" cn="${6:-}" ce="${7:-}"
    printf '%s' "REFUSING TO PUBLISH: the contributor commit on the cherry-pick branch is not attributed to the contributor (${verdict}). Expected author AND committer to be '${want_n} <${want_e}>'; got author '${an} <${ae}>', committer '${cn} <${ce}>'. Both halves matter — GitHub reads the committer too, and the committer is the half that leaked the maintainer onto contributors' landed commits in #2902 and #3055. Publishing now would take custody of this work under the wrong name."
}

# --------------------------------------------------------------------------- #
# G3 — post-merge. Their commit really is on the default branch, with the author
# field we promised to preserve.
# --------------------------------------------------------------------------- #

# mpr_cherry_pick_ancestry_verdict COMPARE_STATUS
#   Interprets GitHub's `GET /repos/{repo}/compare/{sha}...{base}` status field,
#   where BASE=the contributor's commit and HEAD=the default branch. So:
#     ahead      — the default branch has commits the contributor's does not,
#                  i.e. their commit IS an ancestor. This is the success case,
#                  and the name reads backwards unless you hold the direction of
#                  the comparison in mind, which is why it is decoded here once.
#     identical  — the default branch IS their commit. Also success.
#     behind     — their commit has commits the branch does not: not landed.
#     diverged   — both sides have unique commits: not landed.
mpr_cherry_pick_ancestry_verdict() {
    case "${1:-}" in
        ahead|identical) printf 'landed' ;;
        behind|diverged) printf 'not_ancestor' ;;
        *)               printf 'unknown' ;;
    esac
}

# --------------------------------------------------------------------------- #
# Naming
# --------------------------------------------------------------------------- #

# mpr_cherry_pick_branch PR
#   Deterministic, derived solely from the PR number — no timestamps, no
#   randomness, so a re-run is idempotent and a human can find the branch from
#   the PR number alone (same convention as extract-supersede.sh).
mpr_cherry_pick_branch() {
    printf 'mpr/pr-%s-cherry-pick' "${1:-0}"
}

# mpr_cherry_pick_commit_subject TITLE PR
#   Their commit's subject. The trailing "(#N)" is what makes GitHub render a
#   backlink from the landed commit to their PR — the visible half of the credit
#   we are promising, and the thing a reader follows to find their discussion.
mpr_cherry_pick_commit_subject() {
    local title="${1:-}" pr="${2:-}"
    if [[ -z "$title" ]]; then
        printf 'Contributor work from #%s' "$pr"
        return 0
    fi
    # Idempotent: never stamp "(#N)" twice if the title already carries it.
    case "$title" in
        *"(#${pr})") printf '%s' "$title"; return 0 ;;
    esac
    printf '%s (#%s)' "$title" "$pr"
}

# --------------------------------------------------------------------------- #
# Operator- and contributor-facing text. These are the API of the route as much
# as the flags are: the contributor reads the close comment, and it has to
# explain an outcome GitHub's own UI will describe misleadingly.
# --------------------------------------------------------------------------- #

# mpr_cherry_pick_pr_body CONTRIBUTOR REPO SOURCE_PR TITLE [FIX_NOTE]
#   Line 1 credits the contributor by handle, per the pack's standing
#   appreciative posture and the spec. Everything else is provenance.
mpr_cherry_pick_pr_body() {
    local who="${1:-}" repo="${2:-}" pr="${3:-}" title="${4:-}" fix_note="${5:-}"
    printf 'This is @%s'"'"'s work from #%s, landed on a maintainer-owned branch. Full credit to @%s — the commit below is theirs, authored and committed under their identity.\n' \
        "$who" "$pr" "$who"
    printf '\n'
    printf 'Original PR: %s#%s — %s\n' "$repo" "$pr" "$title"
    printf '\n'
    printf '**Why this PR exists instead of merging theirs directly.** Their fork is owned by an organization, and GitHub does not grant maintainers write access to organization-owned forks (`maintainerCanModify` reports true on exactly these PRs, which is why it took a while to diagnose). We could not push to their branch, so the PR could not be brought up to date or merged in place. Fetching `refs/pull/%s/head` is read-only and does work, so their commits were replayed here.\n' "$pr"
    printf '\n'
    printf '**This PR must be merged with a MERGE COMMIT, never a squash.** A squash merge takes its author from the PR creator — me — which would re-attribute @%s'"'"'s work to a maintainer who wrote none of it. `commands/cherry-pick-pr.sh` refuses to merge under any other method; if you are landing this by hand, use "Create a merge commit".\n' "$who"
    if [[ -n "$fix_note" ]]; then
        printf '\n'
        printf '**Maintainer follow-up.** %s It is a separate commit under my own identity, so `git blame` credits each line to whoever wrote it.\n' "$fix_note"
    fi
}

# mpr_cherry_pick_close_comment CONTRIBUTOR OUR_PR MERGE_SHA
#   The comment on THEIR PR. It has one hard job: GitHub will show their PR as
#   "closed", not "merged", because the commits landed via our branch — and to a
#   contributor "closed" reads as rejection. Say plainly that their authorship
#   survived and where to see it, before saying anything else.
mpr_cherry_pick_close_comment() {
    local who="${1:-}" our_pr="${2:-}" sha="${3:-}"
    local short="${sha:0:12}"
    printf 'Thank you @%s — this is merged. It landed in %s.\n' "$who" "${our_pr:-the maintainer branch}"
    printf '\n'
    printf 'GitHub is about to mark this PR **closed** rather than **merged**, and I want to be clear about why, because "closed" is a misleading word for what happened here: your commits landed through a maintainer-owned branch, and GitHub only shows "merged" when the PR'"'"'s own branch is the one merged.\n'
    printf '\n'
    printf 'Your authorship is fully intact%s:\n' "${short:+ (commit \`$short\`)}"
    printf '\n'
    printf -- '- `git log` and `git blame` on main show you as the author\n'
    printf -- '- the commit counts toward your GitHub contribution graph\n'
    printf -- '- the landed commit links back to this PR\n'
    printf '\n'
    printf 'The detour was necessary because your fork is owned by an organization, and GitHub does not give maintainers write access to organization-owned forks — so we could not push to your branch to bring it up to date. Nothing about your change caused this, and there is nothing you need to do differently next time.\n'
    printf '\n'
    printf 'Thanks again for the contribution.\n'
}
