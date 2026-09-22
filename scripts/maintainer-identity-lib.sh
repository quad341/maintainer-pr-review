#!/usr/bin/env bash
#
# maintainer-identity-lib.sh — make both the author and the committer of a
# commit the MAINTAINER. The exact inverse of
# scripts/contributor-identity-lib.sh (gm-ubcxn).
#
# WHY THIS IS A SEPARATE FILE
#
# contributor-identity-lib.sh has exactly one contract, stated in its header and
# relied on by three subshells in run-pr.sh: "pin everything to the
# contributor." Adding its opposite to that file would make the filename lie,
# and the next reader auditing an authorship leak would be reading a module that
# does both things.
#
# WHY THE INVERSE IS EVER CORRECT
#
# Everywhere else in mpr, a maintainer identity on a contributor-branch commit
# is a BUG — GitHub's squash merge aggregates `Co-Authored-By` from the author
# AND the committer of every squashed commit, so any maintainer identity in the
# PR leaks onto the contributor's landed commit (gm-v2icm: #2902, #3055 both
# leaked purely via the COMMITTER of an mpr fix commit).
#
# The cherry-pick route (commands/cherry-pick-pr.sh) is the one path that never
# squashes at GitHub — it is pinned to merge_method=merge precisely because a
# squash there would re-attribute the contributor's whole PR to us. With no
# squash there is no aggregation, so there is nothing for a maintainer identity
# to leak INTO, and the reason to fold the maintainer away disappears.
#
# What replaces it is better: the contributor's work is one commit under their
# identity, our fix is a second commit under ours, and `git blame` credits each
# line to whoever actually wrote it. Operator call, 2026-07-27: "our fix commit
# is OURS." That is a deliberate departure from rule-4-literal and is safe ONLY
# on this route — see docs/cherry-pick-route.md and docs/authorship-preservation.md.
#
# CONTRACT
#   Call INSIDE a subshell that wraps a single commit, the same way
#   export_contributor_identity is used. It exports the four GIT_AUTHOR_* /
#   GIT_COMMITTER_* variables into the current shell, so a caller that needs
#   both identities in one run MUST scope each in its own subshell — otherwise
#   whichever ran last wins and the mistake is silent.
#
# Resolution order for the maintainer identity, first hit wins:
#   1. MPR_MAINTAINER_NAME / MPR_MAINTAINER_EMAIL   (explicit override; tests)
#   2. git config user.name / user.email            (the ambient maintainer)
#   3. gh api user                                  (login + id -> noreply email)
#   4. a neutral literal                            (never fails the commit)
#
# Step 3 is the only one that touches the network and it is failure-tolerant:
# an identity we cannot resolve must degrade to a working commit, not abort a
# merge halfway. Unit-tested by tests/test-cherry-pick-route.sh.

# export_maintainer_identity
#   Override GIT_AUTHOR_* and GIT_COMMITTER_* in the current shell with the
#   maintainer's identity, so author == committer == maintainer for every commit
#   made afterwards in this subshell.
export_maintainer_identity() {
    local n="" e=""

    # 1. Explicit override.
    n="${MPR_MAINTAINER_NAME:-}"
    e="${MPR_MAINTAINER_EMAIL:-}"

    # 2. Ambient git config. Read with `|| true`: in a fresh clone with no
    #    global config this is empty rather than an error, and an empty answer
    #    must fall through rather than abort under `set -e`.
    if [[ -z "$n" ]]; then n="$(git config user.name  2>/dev/null || true)"; fi
    if [[ -z "$e" ]]; then e="$(git config user.email 2>/dev/null || true)"; fi

    # 3. GitHub. The id+login noreply form is what GitHub maps back to the
    #    account for contribution-graph credit; the bare login@ form does not
    #    always resolve. Skipped entirely when MPR_MAINTAINER_NO_NETWORK=1 (the
    #    tests set this so a missing/authenticated gh cannot make them flaky).
    if [[ -z "$e" && "${MPR_MAINTAINER_NO_NETWORK:-0}" != "1" ]]; then
        local login id
        login="$(gh api user --jq '.login // empty' 2>/dev/null || true)"
        id="$(gh api user --jq '.id // empty' 2>/dev/null || true)"
        if [[ -n "$login" ]]; then
            [[ -n "$n" ]] || n="$login"
            if [[ -n "$id" ]]; then
                e="${id}+${login}@users.noreply.github.com"
            else
                e="${login}@users.noreply.github.com"
            fi
        fi
    fi

    # 4. Neutral literal. A commit that cannot be attributed is still better
    #    than a half-finished merge, and this identity is unmistakably a bot
    #    rather than a person we have misnamed.
    export GIT_AUTHOR_NAME="${n:-maintainer-pr-review}"
    export GIT_AUTHOR_EMAIL="${e:-maintainer-pr-review@users.noreply.github.com}"
    export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
    export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
}
