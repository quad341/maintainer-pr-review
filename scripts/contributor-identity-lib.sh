#!/usr/bin/env bash
#
# contributor-identity-lib.sh — make BOTH the author and the committer of every
# commit mpr makes on a contributor's branch the CONTRIBUTOR, not the maintainer
# (rule 4 / gm-v2icm).
#
# WHY (the bug this fixes)
#   GitHub's squash-merge aggregates `Co-Authored-By` trailers from the AUTHOR
#   **and the COMMITTER** of every squashed commit — NOT the author alone. The
#   earlier authorship-preservation set only GIT_AUTHOR_*=contributor and left
#   GIT_COMMITTER_*=maintainer (run-pr.sh's top-level default), on the wrong
#   assumption that "a squash discards the committer." It does not: #2902
#   (holloway-kry) and #3055 (thornbury-oss) both landed
#   `Co-Authored-By: quad341` on the contributor's squash commit purely via the
#   COMMITTER of an mpr fix/rebase commit (e.g. #3055 fix commit 232df435 —
#   author=Nadia Kessler, committer=quad341, clean message). Every mpr path that
#   commits/rebases on a contributor branch then force-pushes is a leak vector:
#   the fix executor, the rebase-against-base resolver, and the stack `--onto`
#   rebase.
#
# THE FIX
#   Source the contributor's identity from their branch tip (HEAD, AFTER
#   `gh pr checkout`) and export ALL FOUR GIT_AUTHOR_*/GIT_COMMITTER_* to it. Then
#   every commit we make has a SINGLE identity (the contributor), so the squash
#   has no distinct maintainer to co-author. The maintainer's involvement is still
#   recorded in the run-dir artifacts + the fix commit message; rule 4 (contributor
#   keeps credit, maintainer touch-ups fold silently) wins on the LANDED commit,
#   which scripts/authorship-check.sh verifies post-merge as the safety net.
#
# CONTRACT
#   Call INSIDE the tmpdir subshell, AFTER `gh pr checkout` (so HEAD is the PR
#   head) and BEFORE any merge/rebase/commit. Reads HEAD via `git log`; falls back
#   to the AUTHOR_LOGIN/AUTHOR_EMAIL globals (and a final literal) when HEAD has no
#   readable identity. Pure except for the four `export`s — unit-tested directly by
#   tests/test-contributor-identity.sh in a throwaway git repo.

# export_contributor_identity
#   Override GIT_AUTHOR_* and GIT_COMMITTER_* in the current shell with the
#   contributor's identity (HEAD's author), so author == committer == contributor
#   for every commit made afterwards.
export_contributor_identity() {
    local n e
    n="$(git log -1 --format='%an' HEAD 2>/dev/null || true)"
    e="$(git log -1 --format='%ae' HEAD 2>/dev/null || true)"
    export GIT_AUTHOR_NAME="${n:-${AUTHOR_LOGIN:-contributor}}"
    export GIT_AUTHOR_EMAIL="${e:-${AUTHOR_EMAIL:-contributor@users.noreply.github.com}}"
    # The committer is the load-bearing half (gm-v2icm): a squash co-authors it too.
    export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
    export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
}
