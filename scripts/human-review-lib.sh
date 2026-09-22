#!/usr/bin/env bash
#
# human-review-lib.sh — make HUMAN review state a first-class, deterministic
# fact the pipeline can read (gm-yobdr).
#
# OPERATOR REQUEST, 2026-08-04: synthesis reports the three ensemble reviewers
# (qwen/claude/codex) and their categories, and says nothing about whether a
# human looked at the PR. A human review is the highest-signal input available
# and should not be invisible next to three model verdicts.
#
# WHY THIS IS NOT COSMETIC. mpr already has a stale-CR problem: a human
# CHANGES_REQUESTED sits unreconciled and the PR is held (gastownhall/gascity
# #4425 was held for exactly that). Two separate code paths — the ambiguity
# straddle escalation and stale-cr-reconcile.sh — each rediscover human review
# state on their own. When they disagree, a straddle gets escalated to the
# operator as though nobody had reviewed, which is the specific harm here.
# One computation, read by both, is the fix.
#
# THE ONE THING THAT MAKES THIS SUBTLE
# ------------------------------------
# mpr PUBLISHES ITS OWN REVIEWS through `gh`, as the authenticated user. Those
# land in the same `reviews` array as everyone else's. Counting them would make
# every PR mpr has already reviewed report "a human reviewed this" — turning the
# signal into a tautology precisely on the PRs where it matters, and telling the
# operator a human had looked when none had.
#
# So the authenticated user is excluded BY DEFAULT and every exclusion is
# reported in `excluded`, never silently dropped: "no human reviewed" and "the
# only reviewer was us" are different facts and the consumer deserves both.
#
# GitHub `[bot]` accounts are excluded on the same grounds. Extra logins can be
# excluded via MPR_HUMAN_REVIEW_EXCLUDE (comma-separated) for review bots that
# post under an ordinary account.
#
# LATEST-PER-REVIEWER. GitHub keeps a reviewer's CHANGES_REQUESTED standing
# until they dismiss it or submit a newer review, so a reviewer's CURRENT
# position is their most recent submission — not their first, and not a tally.
# Reducing to latest-per-login is what makes `has_changes_requested` mean
# "someone is currently blocking" rather than "someone once objected".
#
# Input is the `reviews.json` review-pr.sh already writes
# (`gh pr view --json reviews`), so this adds no API calls.
#
# DEFINING-ONLY: sourcing this file must not call gh, read a file, or emit
# anything.

: "${MPR_HUMAN_REVIEW_EXCLUDE:=}"

# human_review_summary_json <reviews-json-file> [our-login]
#
# Print a summary object. Never fails: an unreadable/absent/garbage file yields
# a well-formed "nobody reviewed" object with available=false, so callers can
# render it without branching on errors. A synthesis input that silently lost
# this block would be worse than one that says the data was unavailable.
#
#   {
#     "available": true,
#     "human_reviewed": true,
#     "count": 1,
#     "has_changes_requested": true,
#     "has_approved": false,
#     "reviewers": [ {"login":"haldrenn","state":"CHANGES_REQUESTED","submitted_at":"..."} ],
#     "excluded": [ {"login":"quad341","reason":"authenticated-user"} ]
#   }
human_review_summary_json() {
    local file="${1:-}" our_login="${2:-}"

    if [[ -z "$file" || ! -r "$file" ]]; then
        jq -nc '{available:false, human_reviewed:false, count:0,
                 has_changes_requested:false, has_approved:false,
                 reviewers:[], excluded:[]}'
        return 0
    fi

    jq -c \
        --arg me "$our_login" \
        --arg extra "$MPR_HUMAN_REVIEW_EXCLUDE" '
        # `gh pr view --json reviews` wraps in {reviews:[...]}; the REST endpoint
        # returns a bare array. Accept both so either capture path works.
        ( if type=="object" then (.reviews // []) else (. // []) end ) as $all

        | ($extra | split(",") | map(gsub("^\\s+|\\s+$";"")) | map(select(length>0))) as $extra_list

        | ( $all
            | map({ login: (.author.login // .user.login // ""),
                    state: (.state // ""),
                    submitted_at: (.submittedAt // .submitted_at // "") })
            | map(select(.login != "")) ) as $norm

        # Classify rather than filter, so exclusions can be reported.
        # `.login as $l` first, deliberately: inside `index(...)` the `.` rebinds
        # to index'"'"'s own input (the array), so a bare `$extra_list | index(.login)`
        # evaluates `.login` against the ARRAY and dies with "Cannot index array
        # with string". It only fires for a login that is neither ours nor a
        # bot, so the single-reviewer cases pass and it looks fine until a real
        # third-party reviewer shows up.
        | ( $norm | map(
              .login as $l
            | if   ($me != "" and $l == $me)     then . + {excluded:"authenticated-user"}
              elif ($l | endswith("[bot]"))      then . + {excluded:"github-bot"}
              elif ($extra_list | index($l))     then . + {excluded:"configured-exclusion"}
              else . + {excluded:null} end) ) as $tagged

        # A reviewer'"'"'s CURRENT position is their most recent submission.
        # PENDING is an unsubmitted draft and is not a position at all.
        | ( $tagged
            | map(select(.excluded == null and .state != "PENDING"))
            | group_by(.login)
            | map(sort_by(.submitted_at) | last)
            | sort_by(.login) ) as $humans

        | { available: true,
            human_reviewed: (($humans|length) > 0),
            count: ($humans|length),
            has_changes_requested: ([$humans[] | select(.state=="CHANGES_REQUESTED")] | length > 0),
            has_approved:          ([$humans[] | select(.state=="APPROVED")]          | length > 0),
            reviewers: ($humans | map({login, state, submitted_at})),
            excluded: ( $tagged | map(select(.excluded != null))
                        | group_by(.login) | map(.[0])
                        | map({login, reason: .excluded}) ) }
    ' "$file" 2>/dev/null \
    || jq -nc '{available:false, human_reviewed:false, count:0,
                has_changes_requested:false, has_approved:false,
                reviewers:[], excluded:[]}'
}

# human_review_prose <summary-json>
#
# One-line rendering for the synthesis ground-truth block and the hold notice.
# Deliberately states the NEGATIVE case explicitly — "no human has reviewed" is
# the fact that makes an ensemble straddle worth escalating, so it must be said
# rather than left as an absent line the reader has to notice is missing.
human_review_prose() {
    local summary="${1:-}"
    [[ -n "$summary" ]] || { printf 'human review: unavailable\n'; return 0; }

    jq -r '
        if (.available | not) then
            "human review: UNAVAILABLE (review data could not be read — do not infer either way)"
        elif (.human_reviewed | not) then
            ( "human review: NONE — no human has reviewed this PR"
              + ( if ((.excluded|length) > 0)
                  then " (excluded: " + ([.excluded[] | .login + " [" + .reason + "]"] | join(", ")) + ")"
                  else "" end ) )
        else
            ( "human review: YES — "
              + ([.reviewers[] | "@" + .login + " " + .state] | join("; "))
              + ( if .has_changes_requested then " [A HUMAN IS CURRENTLY REQUESTING CHANGES]" else "" end ) )
        end
    ' <<<"$summary" 2>/dev/null || printf 'human review: unavailable\n'
}
