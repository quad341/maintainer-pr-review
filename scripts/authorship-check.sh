#!/usr/bin/env bash
#
# authorship-check.sh — verify a landed PR commit preserves contributor
# authorship (gm-b2hf31 phase 3b). Sourced (not executed) by
# publish-review.sh after a successful immediate merge.
#
# RULE 4 (operator-confirmed): the original contributor stays the commit
# author; maintainer touch-ups fold silently — no `Co-Authored-By: maintainer`
# trailer on the landed commit.
#
# Two layers enforce this:
#   PREVENTION — every commit mpr makes on a contributor branch (run-pr.sh's
#     fix-executor + the two rebase paths) sets BOTH the author and the
#     committer to the contributor via export_contributor_identity
#     (scripts/contributor-identity-lib.sh), so a squash merge has a single
#     identity and GitHub never adds the maintainer as a co-author.
#   DETECTION — this module. It inspects the commit GitHub actually produced
#     and flags any case where the maintainer ended up as the landed author
#     or a co-author. It is ADVISORY: the squash commit only exists *after*
#     the merge, so this cannot gate — it records a verdict and (on a
#     violation) the caller alerts a human to fix-forward.
#
# GitHub squash attribution (the behavior this relies on): the squash commit
# author is the PR creator; every *other* distinct identity among the squashed
# commits is added as a `Co-Authored-By` — and that aggregation draws from BOTH
# the author AND the COMMITTER of each commit, NOT the author alone (gm-v2icm:
# #2902/#3055 leaked the maintainer purely via the committer of an mpr fix/rebase
# commit). So the maintainer appearing as author OR committer of any commit in
# the PR leaks in as a co-author — which prevention avoids (pin both to the
# contributor) and detection catches.
#
# Dependencies: gh, jq (both already required by publish-review.sh).
#
# This file defines functions only; it must not run anything at source time.

# check_landed_authorship <repo> <pr> <pr_author> <maintainer> <merge_method> <out_json>
#
# Writes a verdict JSON to <out_json> and echoes the verdict string on stdout
# (last line). Always returns 0 — authorship checking never fails the publish.
#
# Verdicts:
#   preserved              landed author is the PR creator; maintainer absent
#   preserved_multi_author maintainer is a co-author, but is also the author
#                          of one or more of the PR's underlying commits — so
#                          GitHub's squash attribution stamped them
#                          legitimately, not as a rule-4 leak. Typical cause:
#                          cascade PRs ("Cascade main → release") where the
#                          rolled-up sub-commits include the maintainer's
#                          own work (gm-jfxf1y, MCD #1689).
#   violated               maintainer is the landed author OR a co-author
#                          with zero underlying authorship (rule-4 break)
#   author_mismatch        landed author is neither the PR creator nor the maintainer
#   deferred               no merge commit yet (e.g. GitHub auto-merge still queued)
#   skipped_method         merge_method is not squash (different landed-authorship
#                          semantics). No REPO uses a non-squash method — but the
#                          cherry-pick route (commands/cherry-pick-pr.sh) merges
#                          with merge_method=merge deliberately, and this verdict
#                          would silently blind exactly the route whose entire
#                          purpose is preserving authorship. Use
#                          check_cherry_pick_landed_authorship below for those
#                          runs; it asserts the method-appropriate property
#                          (the contributor's commit is an ancestor of the base
#                          branch, author field intact) instead of squash
#                          semantics that do not apply.
#   error                  the merge commit could not be fetched
check_landed_authorship() {
    local repo="$1" pr="$2" pr_author="$3" maintainer="$4" method="$5" out="$6"
    local verdict="" sha="" landed_login="" landed_email="" note=""
    local maint_lc pra_lc
    maint_lc="$(printf '%s' "$maintainer" | tr 'A-Z' 'a-z')"
    pra_lc="$(printf '%s' "$pr_author" | tr 'A-Z' 'a-z')"

    if [[ "$method" != "squash" ]]; then
        verdict="skipped_method"
        note="non-squash merge_method ($method); landed-authorship semantics differ — verify manually"
    else
        sha="$(gh pr view -R "$repo" "$pr" --json mergeCommit --jq '.mergeCommit.oid // empty' 2>/dev/null || true)"
        if [[ -z "$sha" ]]; then
            verdict="deferred"
            note="no merge commit yet (auto-merge queued?); authorship check deferred"
        else
            local commit_json
            commit_json="$(gh api "repos/$repo/commits/$sha" 2>/dev/null || true)"
            if [[ -z "$commit_json" ]]; then
                verdict="error"
                note="could not fetch commit $sha"
            else
                landed_login="$(jq -r '.author.login // empty' <<<"$commit_json")"
                landed_email="$(jq -r '.commit.author.email // empty' <<<"$commit_json")"
                local message coauthors landed_lc
                message="$(jq -r '.commit.message // empty' <<<"$commit_json")"
                # Lowercased Co-authored-by trailer lines (key match is
                # case-insensitive; the value carries "Name <email>").
                coauthors="$(printf '%s\n' "$message" | grep -iE '^[[:space:]]*Co-authored-by:' | tr 'A-Z' 'a-z' || true)"
                landed_lc="$(printf '%s' "$landed_login" | tr 'A-Z' 'a-z')"

                local maint_is_author="false" maint_is_coauthor="false"
                if [[ -n "$maint_lc" && "$landed_lc" == "$maint_lc" ]]; then
                    maint_is_author="true"
                fi
                # The maintainer's login appears in their GitHub noreply email
                # (login@ or id+login@users.noreply.github.com), so a substring
                # match against the co-author lines catches both name and email.
                if [[ -n "$maint_lc" ]] && printf '%s' "$coauthors" | grep -qF "$maint_lc"; then
                    maint_is_coauthor="true"
                fi

                # gm-fjkcku: when the maintainer submitted their OWN PR
                # (pr_author == maintainer), the maintainer being the landed
                # author — or a co-author — is correct attribution, NOT a
                # rule-4 leak. Rule 4 protects a CONTRIBUTOR's authorship from
                # being overwritten by maintainer touch-ups; a self-authored PR
                # has no contributor to protect. Without this exemption the
                # check fired "violation" on every quad341 auto-merge and
                # paged the mayor (#1661, #1662). So the maintainer-as-author /
                # co-author verdicts only apply to someone else's PR.
                local self_pr="false"
                if [[ -n "$maint_lc" && "$pra_lc" == "$maint_lc" ]]; then
                    self_pr="true"
                fi

                if [[ "$self_pr" != "true" && "$maint_is_author" == "true" ]]; then
                    verdict="violated"
                    note="maintainer ($maintainer) is the landed-commit author of a contributor's PR"
                elif [[ "$self_pr" != "true" && "$maint_is_coauthor" == "true" ]]; then
                    # Author-membership check (gm-jfxf1y, #1689): when the
                    # maintainer is *also* the author of one or more of the
                    # PR's underlying commits, GitHub's squash attribution
                    # correctly stamped them as Co-Authored-By — that is
                    # legitimate attribution, NOT a rule-4 leak. The classic
                    # leak case (maintainer in Co-Authored-By with zero
                    # underlying authorship) still fires "violated". Common
                    # false-positive source: cascade PRs whose rolled-up
                    # sub-commits include the maintainer's own work.
                    local commits_json maint_authored=0
                    commits_json="$(gh api "repos/$repo/pulls/$pr/commits" --paginate 2>/dev/null || true)"
                    if [[ -n "$commits_json" ]]; then
                        # Match by login (.author.login) or by email substring
                        # (login@ ... or id+login@noreply.github.com).
                        maint_authored="$(jq --arg m "$maint_lc" '
                            [.[] |
                             (.author.login // "" | ascii_downcase) as $login |
                             (.commit.author.email // "" | ascii_downcase) as $email |
                             select(
                               $login == $m
                               or ($email | startswith($m + "@"))
                               or ($email | contains("+" + $m + "@"))
                             )
                            ] | length' <<<"$commits_json" 2>/dev/null || echo 0)"
                    fi
                    if [[ "${maint_authored:-0}" -gt 0 ]]; then
                        verdict="preserved_multi_author"
                        note="maintainer ($maintainer) authored $maint_authored of the PR's underlying commits; Co-Authored-By is correct attribution, not a leak"
                    else
                        verdict="violated"
                        note="maintainer ($maintainer) appears as a Co-Authored-By on a contributor's landed commit"
                    fi
                elif [[ -n "$pra_lc" && "$landed_lc" == "$pra_lc" ]]; then
                    verdict="preserved"
                else
                    verdict="author_mismatch"
                    note="landed author '$landed_login' is neither PR creator '$pr_author' nor maintainer"
                fi
            fi
        fi
    fi

    jq -n \
        --arg repo "$repo" \
        --argjson pr "$pr" \
        --arg verdict "$verdict" \
        --arg sha "$sha" \
        --arg pr_author "$pr_author" \
        --arg maintainer "$maintainer" \
        --arg method "$method" \
        --arg landed_login "$landed_login" \
        --arg landed_email "$landed_email" \
        --arg note "$note" \
        --arg checked_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{
          repo: $repo,
          pr_number: $pr,
          verdict: $verdict,
          merge_commit: $sha,
          pr_author: $pr_author,
          maintainer: $maintainer,
          merge_method: $method,
          landed_author_login: $landed_login,
          landed_author_email: $landed_email,
          note: $note,
          checked_at: $checked_at
        }' > "$out"

    printf '%s\n' "$verdict"
    return 0
}

# --------------------------------------------------------------------------- #
# Cherry-pick route (gm-ubcxn) — the method-aware counterpart.
#
# check_landed_authorship above answers a squash-specific question ("did the
# maintainer leak into the aggregated Co-Authored-By list?"). That question is
# meaningless for a merge commit, which is why it returns `skipped_method` —
# and returning it for the cherry-pick route would mean the one path built
# specifically to preserve authorship is the one path whose authorship is never
# verified.
#
# The property that matters here is different and simpler: the contributor's
# own commit must be reachable from the base branch, still carrying the author
# field it had when we replayed it. If it is, `git log`, `git blame` and the
# contribution graph all credit them, which is the entire promise of the route.
#
# Unlike its squash sibling this one is NOT purely advisory: the caller uses it
# to decide whether to close the contributor's PR. A PR closed on the strength
# of a merge that did not actually land is the worst outcome the route has, so a
# non-`preserved_cherry_pick` verdict must leave their PR open.
# --------------------------------------------------------------------------- #

# Depends on mpr_cherry_pick_ancestry_verdict for decoding GitHub's compare
# status (whose direction is easy to invert — see the lib). Source it if the
# caller has not already.
if ! declare -f mpr_cherry_pick_ancestry_verdict >/dev/null 2>&1; then
    # shellcheck source=./cherry-pick-lib.sh
    . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cherry-pick-lib.sh"
fi

# check_cherry_pick_landed_authorship <repo> <our_pr> <contributor_email> <base_branch> <out_json>
#
# Writes a verdict JSON to <out_json> and echoes the verdict on stdout (last
# line). Always returns 0; the CALLER must branch on the verdict.
#
# Verdicts:
#   preserved_cherry_pick      their commit is on the base branch with the
#                              author field intact — the route worked
#   violated_author_rewritten  it landed, but under a different author. Do NOT
#                              "fix" this by rewriting the email: contribution
#                              graph credit depends on it and a rewrite makes
#                              the loss permanent. Investigate first.
#   violated_not_ancestor      it is not reachable from the base branch — the
#                              merge did not land what we think it did
#   unknown                    compare/commits lookup returned nothing usable
#   error                      our PR's commits could not be read
check_cherry_pick_landed_authorship() {
    local repo="$1" our_pr="$2" contrib_email="$3" base="$4" out="$5"
    local verdict="" sha="" landed_email="" landed_login="" status="" note=""
    local contrib_lc
    contrib_lc="$(printf '%s' "$contrib_email" | tr 'A-Z' 'a-z')"

    local commits
    commits="$(gh api "repos/${repo}/pulls/${our_pr}/commits" --paginate 2>/dev/null || true)"
    if [[ -z "$commits" ]]; then
        verdict="error"
        note="could not read the commits of ${repo}#${our_pr}"
    else
        # Their commit is the one authored at their address. Fall back to the
        # first commit on the branch, which is theirs by construction (the route
        # commits their squashed work before any maintainer fix).
        sha="$(jq -r --arg e "$contrib_lc" \
                 '[.[] | select((.commit.author.email // "" | ascii_downcase) == $e)] | first | .sha // empty' \
                 <<<"$commits" 2>/dev/null || true)"
        [[ -n "$sha" ]] || sha="$(jq -r 'first | .sha // empty' <<<"$commits" 2>/dev/null || true)"

        if [[ -z "$sha" ]]; then
            verdict="unknown"
            note="could not identify the contributor's commit among ${repo}#${our_pr}'s commits"
        else
            landed_email="$(jq -r --arg s "$sha" '[.[] | select(.sha == $s)] | first | .commit.author.email // empty' <<<"$commits" 2>/dev/null || true)"
            landed_login="$(jq -r --arg s "$sha" '[.[] | select(.sha == $s)] | first | .author.login // empty'      <<<"$commits" 2>/dev/null || true)"

            status="$(gh api "repos/${repo}/compare/${sha}...${base}" --jq '.status // empty' 2>/dev/null || true)"
            case "$(mpr_cherry_pick_ancestry_verdict "$status")" in
                landed)
                    if [[ -n "$landed_email" ]] && \
                       [[ "$(printf '%s' "$landed_email" | tr 'A-Z' 'a-z')" != "$contrib_lc" ]]; then
                        verdict="violated_author_rewritten"
                        note="landed author '$landed_email' is not the contributor '$contrib_email'; contribution-graph credit is likely lost. Do NOT rewrite the author email to compensate."
                    else
                        verdict="preserved_cherry_pick"
                        note="${sha:0:12} is an ancestor of ${base}, authored by ${landed_login:-?} <${landed_email}>"
                    fi
                    ;;
                not_ancestor)
                    verdict="violated_not_ancestor"
                    note="${sha:0:12} is NOT reachable from ${base} (compare status: ${status})"
                    ;;
                *)
                    verdict="unknown"
                    note="could not determine whether ${sha:0:12} landed (compare status: '${status:-<empty>}')"
                    ;;
            esac
        fi
    fi

    jq -n \
        --arg repo "$repo" \
        --argjson our_pr "$our_pr" \
        --arg verdict "$verdict" \
        --arg contributor_sha "$sha" \
        --arg contributor_email "$contrib_email" \
        --arg landed_author_email "$landed_email" \
        --arg landed_author_login "$landed_login" \
        --arg base "$base" \
        --arg compare_status "$status" \
        --arg merge_method "merge" \
        --arg note "$note" \
        --arg checked_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{
          repo: $repo,
          maintainer_pr: $our_pr,
          verdict: $verdict,
          contributor_sha: $contributor_sha,
          contributor_email: $contributor_email,
          landed_author_email: $landed_author_email,
          landed_author_login: $landed_author_login,
          base: $base,
          compare_status: $compare_status,
          merge_method: $merge_method,
          note: $note,
          checked_at: $checked_at
        }' > "$out"

    printf '%s\n' "$verdict"
    return 0
}
