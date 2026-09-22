#!/usr/bin/env bash
#
# out-of-diff-lib.sh — out-of-diff "detect-and-escalate" signal computation for
# the maintainer-pr-review pack (bead gm-a73w; spec docs/detect-and-escalate.md).
#
# Some PRs have a correct disposition that is INEXPRESSIBLE as a single in-diff
# verdict because it depends on facts OUTSIDE the diff. The strongest, cheapest,
# lowest-false-positive such fact is an UNRESOLVED non-bot review — most sharply
# a human CHANGES_REQUESTED. Naive automation can "win the race" against a live
# human and act wrongly (the gastownhall/gascity#2332 failure mode). The yield
# rule: if a non-bot reviewer's latest review is CHANGES_REQUESTED, mpr takes NO
# mutating action and hands the PR to a human with the gathered context.
#
# This is the DETECTOR (the "intake half"). It is computed PRE-ensemble in
# review-pr.sh (zero model spend) and recorded as `.out_of_diff` in
# review-decision.json with category=defer-human; run-pr.sh's defer-human arm
# reads it and escalates to mayor via the shared seam (scripts/escalation-lib.sh).
# The EXECUTOR half a human runs afterward is commands/extract-supersede.sh.
#
# Sourced by commands/review-pr.sh (production) and
# tests/test-out-of-diff-escalate.sh (unit). Like scripts/ambiguity-lib.sh, this
# file ONLY defines functions; sourcing it must produce no output or state change.
#
# SCOPE (gm-a73w, smallest first increment per the spec): signal (d) ONLY —
# unresolved non-bot CHANGES_REQUESTED, the hard gate. The sibling soft signals
# from the spec — (a) base far behind, (b) since-merged file overlap, (c)
# relocated/migrated tree (needs a path map in repo-policy.py), (e) age +
# CONFLICTING — are documented follow-ups; the `checked` array records exactly
# which signals THIS version computes so a later increment can extend it
# truthfully rather than silently.
#
# Tuning knobs (env, optional):
#   GC_MPR_DEFER_HUMAN_ENABLE   1|0    master switch (default 1). Safe-by-design:
#                                      a fired signal only ever ADDS a human-hold,
#                                      never causes an automated action.
#   GC_MPR_DEFER_HUMAN_BOTS     csv    extra reviewer logins to treat as bots, on
#                                      top of the automatic `*[bot]` suffix match
#                                      (case-insensitive). e.g. "renovate,my-ci-acct".

# out_of_diff_signals_json REVIEWS_JSON_PATH PR_AUTHOR_LOGIN [HEAD_OID] [OWN_AUTHORS] [HEAD_COMMITTED_DATE]
#
# Pure: reads only the reviews file at REVIEWS_JSON_PATH (the `gh pr view --json
# reviews` shape: {"reviews":[{author:{login}, state, submittedAt}, …]}) plus the
# GC_MPR_DEFER_HUMAN_* env knobs; emits a JSON object on stdout, mutates nothing:
#
#   {
#     enabled:  bool,                       # master switch
#     escalate: bool,                       # any signal fired AND enabled
#     reason:   "<short human string>",     # for the hold reason + mail
#     triggers: ["unresolved-human-review"],# which fired
#     unresolved_reviews: [{author,state,submittedAt}],
#     checked:  ["unresolved-human-review"] # which signals this version computes
#   }
#
# Bot reviews, the PR author's own reviews, and reviews from OWN_AUTHORS are
# excluded; only the LATEST review per remaining author counts (a
# CHANGES_REQUESTED later superseded by an APPROVED/DISMISSED from the same
# person does NOT fire).
#
# OWN_AUTHORS (gm-h5kb9g) is a space/comma-separated allowlist of our own
# GitHub identities — the same shape ci-gate-lib.sh's
# mpr_own_authors_allowlist returns, and the caller (review-pr.sh) is expected
# to source that file and pass its output straight through. Not resolved in
# here: this file stays pure/standalone-sourceable and no lib in this pack
# sources another. Without it, a CHANGES_REQUESTED from our OWN pipeline
# account (e.g. quad341) reads as an unresolved HUMAN review with nobody to
# defer to — #1195/gm-ah9f5l held forever on exactly that CR, which the
# contributor had not even touched since 04-25. Optional; omitting it (every
# existing 2- or 3-arg call) applies no exclusion and reproduces today's
# output exactly.
#
# HEAD_COMMITTED_DATE (gm-u4n7k) is the CURRENT head commit's committedDate
# (ISO8601, e.g. from `gh pr view --json commits`, matched to HEAD_OID by the
# caller) — the fallback proof of staleness for a review GitHub returned with
# no commit oid at all (frequent; see the staleness comment below). Optional;
# omitting it (every existing 2-/3-/4-arg call) applies no fallback and
# reproduces today's output exactly, same convention as OWN_AUTHORS above.
out_of_diff_signals_json() {
    local reviews_path="${1:-}" me="${2:-}" head_oid="${3:-}" own_authors="${4:-}" head_committed_date="${5:-}"
    local enable="${GC_MPR_DEFER_HUMAN_ENABLE:-1}"
    local bots_csv="${GC_MPR_DEFER_HUMAN_BOTS:-}"

    # Extra-bots list, lowercased + trimmed, from the CSV knob.
    local bots_json=""
    if [[ -n "$bots_csv" ]]; then
        bots_json="$(printf '%s' "$bots_csv" \
            | jq -R 'split(",") | map(ascii_downcase | gsub("^\\s+|\\s+$";"")) | map(select(length > 0))' \
            2>/dev/null || echo '[]')"
    fi
    [[ -n "$bots_json" ]] || bots_json='[]'

    # Our own reviewing identities, comma-or-space separated (see OWN_AUTHORS
    # above). Case-sensitive on purpose, matching is_own_author's comparison.
    local own_json=""
    if [[ -n "$own_authors" ]]; then
        own_json="$(printf '%s' "$own_authors" \
            | jq -R 'gsub(",";" ") | split(" ") | map(select(length > 0))' \
            2>/dev/null || echo '[]')"
    fi
    [[ -n "$own_json" ]] || own_json='[]'

    # Latest-per-author, non-bot, non-PR-author, non-our-own reviews whose
    # latest state is CHANGES_REQUESTED, carrying the reviewed commit oid so
    # we can tell live reviews from stale ones below.
    local cr='[]'
    if [[ -s "$reviews_path" ]]; then
        cr="$(jq -c --arg me "$me" --argjson bots "$bots_json" --argjson own "$own_json" '
            (.reviews // [])
            | map(select((.author.login // "") != ""))
            | map(select(((.author.login | ascii_downcase) as $l | ($bots | index($l))) | not))
            | map(select((.author.login | test("\\[bot\\]$"; "i")) | not))
            | map(select(.author.login != $me))
            | map(select((.author.login as $l | ($own | index($l))) | not))
            | group_by(.author.login)
            | map(sort_by(.submittedAt // "") | last)
            | map(select(.state == "CHANGES_REQUESTED"))
            | map({author: .author.login, state: .state, submittedAt: (.submittedAt // ""), commit: (.commit.oid // "")})
        ' "$reviews_path" 2>/dev/null || echo '[]')"
        [[ -n "$cr" ]] || cr='[]'
    fi

    # Staleness split. A CHANGES_REQUESTED review is STALE — the contributor has
    # pushed commits since it was made, so GitHub's never-auto-dismissed review no
    # longer reflects the current head — when we can PROVE it, one of two ways:
    #   1. oid proof: head_oid is known AND the review carries a commit oid AND
    #      they differ.
    #   2. gm-u4n7k timestamp proof: the review carries NO commit oid (GitHub
    #      frequently omits it — an empty oid can never equal a real head_oid,
    #      so oid proof is permanently unavailable for that review) AND both
    #      HEAD_COMMITTED_DATE and the review's submittedAt are known AND the
    #      head commit landed AFTER the review was submitted. Strictly after:
    #      equal timestamps do not prove a push happened since. This is the
    #      ONLY fallback path — a review WITH a commit oid is always judged by
    #      oid proof, never by timestamp, even if a timestamp is also present.
    # Anything neither proves stale (no head_oid, no usable timestamp pair, or
    # commit == head) stays LIVE and still hard-yields. Conservative by
    # construction: never auto-clear a hold we cannot prove was addressed.
    # This kills the "permanent hold on an already-addressed review" failure
    # (PRs #3003/#3033, and the empty-commit-id variant of it, gm-u4n7k):
    # GitHub does not auto-dismiss CHANGES_REQUESTED on push, so a
    # long-resolved review would otherwise re-hold the PR every cycle forever
    # — and an empty-commit one would re-hold it EVERY cycle FOREVER, since no
    # future push can ever make an empty oid match a real head_oid.
    local unresolved stale
    unresolved="$(printf '%s' "$cr" | jq -c --arg head "$head_oid" --arg headdate "$head_committed_date" '
        map(select(
            ($head == "")
            or (.commit == $head)
            or (.commit == "" and (($headdate == "") or (.submittedAt == "") or ($headdate <= .submittedAt)))
        ))
        | map({author, state, submittedAt})' 2>/dev/null || echo '[]')"
    [[ -n "$unresolved" ]] || unresolved='[]'
    stale="$(printf '%s' "$cr" | jq -c --arg head "$head_oid" --arg headdate "$head_committed_date" '
        map(select(
            ($head != "") and (
                (.commit != "" and .commit != $head)
                or (.commit == "" and $headdate != "" and .submittedAt != "" and $headdate > .submittedAt)
            )
        ))
        | map({author, state, submittedAt, commit})' 2>/dev/null || echo '[]')"
    [[ -n "$stale" ]] || stale='[]'

    local n
    n="$(printf '%s' "$unresolved" | jq 'length' 2>/dev/null || echo 0)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0

    local escalate="false" reason="" triggers='[]'
    if [[ "$enable" == "1" && "$n" -gt 0 ]]; then
        escalate="true"
        triggers='["unresolved-human-review"]'
        local who extra
        who="$(printf '%s' "$unresolved" | jq -r '.[0].author // "a reviewer"' 2>/dev/null || echo "a reviewer")"
        if (( n > 1 )); then extra=" (and $((n - 1)) more)"; else extra=""; fi
        reason="unresolved human review: @${who} requested changes${extra} — yielding to a human before any automated action"
    fi

    jq -n \
        --argjson enabled "$([[ "$enable" == "1" ]] && echo true || echo false)" \
        --argjson escalate "$escalate" \
        --arg reason "$reason" \
        --argjson triggers "$triggers" \
        --argjson unresolved "$unresolved" \
        --argjson stale "$stale" \
        '{
            enabled: $enabled,
            escalate: $escalate,
            reason: $reason,
            triggers: $triggers,
            unresolved_reviews: $unresolved,
            stale_reviews: $stale,
            checked: ["unresolved-human-review", "stale-human-review"]
        }'
}
