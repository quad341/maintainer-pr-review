#!/usr/bin/env bash
# commitment-debt-lib.sh — did this review PROMISE something we then failed to
# deliver? (gm-kxx5i2, gm-jhd7dl)
#
# Source it; do not execute it.
#
# WHY THIS EXISTS
#
# On 2026-09-20, mpr posted an APPROVED review on gastownhall/gascity#6306
# saying, publicly and verbatim: "Merging with two small things on my side: the
# probe's Type: "message" becomes messageBeadType, and I'll add two cases to the
# existing TestSpawnStormDetect* suite ... Nothing for you to do."
#
# The PR merged 8 seconds later. NEITHER change landed. A contributor was told
# to stand down about a gap that then shipped with nobody assigned to it. That
# is a trust cost against outside contributors, which is the one thing the
# vibe-maintainer posture exists to protect.
#
# TWO DIFFERENT FAILURES, AND THEY NEED DIFFERENT MECHANISMS
#
# 1. THE CODE PROMISE had a deterministic tell that was ALREADY CORRECT at the
#    moment of publish: publish-result.json recorded fix_pending=true and
#    fix_commit="". The system KNEW. Nothing gated on it.
#    => Never put a probabilistic classifier in front of a fact you already
#       have. This half reads the field.
#
# 2. THE FILING PROMISE ("I'll file two follow-ups") has NO structured
#    counterpart anywhere. It is free prose, so there is no field to read, and
#    it was invisible. A backfill over all 690 posted review bodies found 123
#    such promises, including 49 on auto-merge reviews, which run no fix
#    executor and so have no fix_pending to set at all.
#    => This half asks jev, because there is nothing else to ask.
#
# WHY THE TWO HALVES HAVE DIFFERENT AUTHORITY
#
# The deterministic half BLOCKS: it is exact, always available, and cheap.
# The jev half is RECORDED but does not block, for now. That split is not
# timidity, it is an availability argument: if a jev outage could block every
# publish, the gate becomes the outage. Degrading to "filing debt undetermined"
# keeps the deterministic guarantee intact while the classifier earns its
# promotion from the recorded data.
#
# WHAT MUST NEVER HAPPEN: a FAILED jev call reading as "no debt". Absence of
# evidence is recorded as `undetermined`, never as `none`. The underlying caller
# (lib/jev.sh) fails closed for the same reason.

# Resolve THIS file's directory portably.
#
# ${BASH_SOURCE[0]} IS EMPTY IN ZSH. This file is SOURCED, and agents in this
# city run zsh, so a bare BASH_SOURCE makes dirname return "." and the whole
# path resolve against the CALLER'S CWD. Measured, not theorised: the first
# version of this file resolved lib/jev.sh to
# <cwd>/../../actual/all/scripts/lib/jev.sh, silently failed to find it, and
# every filing verdict came back "undetermined" while the tests stayed green —
# because run-all.sh invokes tests with `bash`, where it works.
#
# The zsh form is hidden behind `eval` so bash never parses it.
if [ -n "${ZSH_VERSION:-}" ]; then
    eval 'MPR_CD__SRC=${(%):-%x}'
else
    MPR_CD__SRC="${BASH_SOURCE[0]:-$0}"
fi
MPR_CD__HERE="$(cd "$(dirname "$MPR_CD__SRC")" && pwd)"
# lib/jev.sh lives in the shared actual pack; resolve it relative to the city.
MPR_CD__JEV_LIB="${MPR_COMMITMENT_JEV_LIB:-$MPR_CD__HERE/../../actual/all/scripts/lib/jev.sh}"

mpr_cd__die() { printf 'commitment-debt: %s\n' "$*" >&2; }

# The question set. Kept here, next to its call site and version-controlled,
# because a changed question set invalidates prior calibration records.
mpr_commitment_questions() {
    cat <<'JSON'
{
  "owes_code_change": {
    "type": "noul",
    "instructions": "In this code review, the reviewer commits to making a code change themselves, such as editing a file, fixing something, or adding a test. They state an intention to act, not merely an observation or a suggestion to someone else."
  },
  "owes_filing": {
    "type": "noul",
    "instructions": "The reviewer commits to filing, opening, or creating a follow-up issue, ticket, or bead."
  },
  "told_contributor_nothing_to_do": {
    "type": "noul",
    "instructions": "The reviewer tells the contributor that no further action is required from the contributor."
  }
}
JSON
}

# mpr_commitment_debt <run_dir>
# Emits one JSON debt record on stdout.
# Exit: 0 = no undischarged debt
#       3 = UNDISCHARGED DEBT (deterministic half) -- a blocking condition
#       2 = usage/input error
#       1 = internal failure
# A jev failure does NOT change the exit code; it sets filing_debt to
# "undetermined" so the record stays honest without taking publishing offline.
mpr_commitment_debt() {
    local run_dir="${1:-}"
    [ -n "$run_dir" ] || { mpr_cd__die "run_dir required"; return 2; }

    local pub="$run_dir/publish-result.json"
    local body="$run_dir/gh-review-body.md"
    [ -r "$pub" ]  || { mpr_cd__die "no publish-result.json in $run_dir"; return 2; }

    local category merged posted fix_pending fix_commit pr repo pub_status
    pub_status="$(jq -r '.status // "none"' "$pub")"
    category="$(jq -r '.category // "unknown"' "$pub")"
    merged="$(jq -r '.merged // false' "$pub")"
    posted="$(jq -r '.posted // false' "$pub")"
    fix_pending="$(jq -r '.fix_pending // false' "$pub")"
    fix_commit="$(jq -r '.fix_commit // ""' "$pub")"
    pr="$(jq -r '.pr_number // 0' "$pub")"
    repo="$(jq -r '.repo // ""' "$pub")"

    # --- DETERMINISTIC HALF: AUDIT THE GATE, DO NOT RE-IMPLEMENT IT ---------
    #
    # publish-review.sh now refuses the merge when fix_pending, and records
    # PUBLISH_STATUS="held_fix_pending" (gm-kxx5i2, commit 4f80c11f0). THAT is
    # the enforcement point. This library is deliberately NOT a second copy of
    # its predicate: two implementations of "should this have been held?" would
    # drift, and the gate is better placed anyway -- it sits ahead of every path
    # that can reach `gh pr merge`.
    #
    # What this asks instead is an AUDIT question the gate cannot ask about
    # itself: does the recorded publish STATUS agree with the recorded FIX
    # STATE? Three outcomes:
    #
    #   held          the gate fired and held the merge. The system worked.
    #                 Reporting that as debt would train people to ignore the
    #                 signal, so it is named distinctly and is not a failure.
    #   none          nothing was owed, or the fix landed (a commit exists).
    #   undischarged  the run MERGED while its own record said the fix was still
    #                 pending and no fix commit existed. The #6306 signature.
    #                 The gate should now make this unreachable, so a FRESH
    #                 occurrence means the gate was bypassed or has regressed --
    #                 which is why this check still earns its place after the
    #                 gate shipped. It is also the query for auditing HISTORY,
    #                 where the gate did not yet exist: a backfill over all 690
    #                 posted reviews found exactly one (#6306).
    local code_debt="none"
    if [ "$pub_status" = "held_fix_pending" ]; then
        code_debt="held"
    elif [ "$merged" = "true" ] && [ "$fix_pending" = "true" ] && [ -z "$fix_commit" ]; then
        code_debt="undischarged"
    fi

    # --- JEV HALF (recorded, non-blocking for now) --------------------------
    local filing_debt="undetermined" owes_filing="null" owes_code="null" nothing_to_do="null" jev_model="null"
    if [ -r "$body" ] && [ -r "$MPR_CD__JEV_LIB" ]; then
        # shellcheck source=/dev/null
        . "$MPR_CD__JEV_LIB"
        local qf ans
        qf="$(mktemp "${TMPDIR:-/tmp}/mpr-commitment-q.XXXXXX")" || { mpr_cd__die "mktemp failed"; return 1; }
        mpr_commitment_questions > "$qf"
        if ans="$(jev_ask "mpr.commitment_detector" "$body" "$qf" 2>/dev/null)"; then
            owes_filing="$(jq -r '.owes_filing.noul // "null"' <<<"$ans")"
            owes_code="$(jq -r '.owes_code_change.noul // "null"' <<<"$ans")"
            nothing_to_do="$(jq -r '.told_contributor_nothing_to_do.noul // "null"' <<<"$ans")"
            # 0.5 is the midpoint of the noul range, not a tuned threshold. It
            # is deliberately NOT presented as calibrated: measured on this city,
            # confidence did not separate true from false positives on a
            # different signal, so any threshold here is provisional until the
            # recorded outcomes say otherwise.
            if [ "$owes_filing" != "null" ] && awk "BEGIN{exit !($owes_filing > 0.5)}"; then
                filing_debt="promised"
            else
                filing_debt="none"
            fi
        else
            # jev failed. Leave filing_debt as "undetermined" -- NEVER "none".
            mpr_cd__die "jev call failed for $run_dir; filing debt UNDETERMINED (not 'none')"
        fi
        rm -f "$qf"
    fi

    jq -c -n \
        --arg run_dir "$run_dir" --arg repo "$repo" --argjson pr "$pr" \
        --arg category "$category" --argjson merged "$merged" --argjson posted "$posted" \
        --arg status "$pub_status" \
        --argjson fix_pending "$fix_pending" --arg fix_commit "$fix_commit" \
        --arg code_debt "$code_debt" --arg filing_debt "$filing_debt" \
        --argjson owes_filing "$owes_filing" --argjson owes_code "$owes_code" \
        --argjson nothing_to_do "$nothing_to_do" \
        '{run_dir:$run_dir, repo:$repo, pr:$pr, category:$category,
          posted:$posted, merged:$merged, publish_status:$status,
          code_debt:$code_debt, filing_debt:$filing_debt,
          evidence:{fix_pending:$fix_pending, fix_commit:$fix_commit,
                    owes_code:$owes_code, owes_filing:$owes_filing,
                    told_contributor_nothing_to_do:$nothing_to_do}}'

    [ "$code_debt" = "undischarged" ] && return 3
    return 0
}
