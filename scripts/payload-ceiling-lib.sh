#!/usr/bin/env bash
# payload-ceiling-lib.sh — when a PR is too large to review, decide that BEFORE
# spending anything, and tell the contributor something true.
#
# THE GAP THIS CLOSES
#
# skip-too-large fired only when GitHub itself refused the diff (HTTP 406, the
# 20k-line ceiling) or returned it empty. A PR under that ceiling whose assembled
# payload still overflowed the MODEL limit had no gate: it went to the ensemble,
# codex refused with input_too_large, and the attempt burned. gascity#4878 was
# 1,225,448 characters against codex's 1,048,576 limit on a diff well under 20k
# lines, so nothing fired. Three failed intakes dead-lettered a MERGEABLE PR and
# its author was told nothing at all.
#
# WHAT THE MESSAGE IS ALLOWED TO SAY — this is the part that keeps being got wrong
#
# The previous wording was: "it'll get a human summary review rather than the
# usual ensemble pass. No action needed from you."
#
# Both halves are false. Operator, 2026-08-23: "if it's too big for our models to
# review, it's too big for a human to do a good job at too." An oversized diff
# does not get a real read from anyone — it gets a skim and a rubber stamp — so
# promising a human summary review promises a quality nobody delivers, and "no
# action needed" tells the contributor to sit still when the only thing that can
# unblock them is action.
#
# The second thing that keeps being got wrong is offering to split it ourselves,
# or to "work out how to take it as it stands". Operator again: "we _cannot_
# split their work if we cannot read it." Deciding which parts stand alone
# requires understanding the change, which is exactly what we failed to do. The
# ask has to go to the author, and the message must not imply a fallback we
# cannot actually perform.
#
# NO APOLOGY FOR LATENCY. Standing operator rule: "we don't need to apologize if
# we just haven't responded. we are not the only reviewer." An unsolicited
# apology implies a service level we never promised.
#
# NO DAY-OF-WEEK GATE. The weekend rule was retired 2026-08-23: "depending on
# society and timezone of the person, defining a weekend is a fool's errand."
# Our clock is not the contributor's, and the weekend is Fri/Sat across much of
# the world. Do not reintroduce it.
#
# Unit-tested by tests/test-payload-ceiling.sh.

# mpr_payload_ceiling
#   Characters the assembled intake payload may reach before we decline to read
#   it. Default sits just under codex's observed 1,048,576 hard limit, leaving
#   room for the provider's own framing.
mpr_payload_ceiling() {
    echo "${GC_MPR_MAX_PAYLOAD_CHARS:-1000000}"
}

# mpr_payload_over_ceiling BYTES [CEILING]
#   Return 0 when the payload is too large to review. Non-numeric input returns
#   1 (do not skip) — an unmeasurable payload must not silently eject a PR.
mpr_payload_over_ceiling() {
    local bytes="${1:-}" ceiling="${2:-$(mpr_payload_ceiling)}"
    [[ "$bytes" =~ ^[0-9]+$ ]] || return 1
    [[ "$ceiling" =~ ^[0-9]+$ ]] || return 1
    (( bytes > ceiling ))
}

# _mpr_group_digits N — 41000 -> 41,000. Contributor-facing prose, so the
# number should read like a number. Portable sed rather than printf "%'"'"'d",
# which depends on LC_NUMERIC being set to something that groups.
_mpr_group_digits() {
    local n="${1:-}"
    [[ "$n" =~ ^[0-9]+$ ]] || { printf '%s' "$n"; return 0; }
    printf '%s' "$n" | sed -E ':a;s/([0-9])([0-9]{3})($|,)/\1,\2\3/;ta'
}

# _mpr_format_mb BYTES — 1582830 -> "1.58MB". Trims a trailing ".00" so a round
# ceiling reads "1MB" rather than "1.00MB". Non-numeric input passes through.
_mpr_format_mb() {
    local bytes="${1:-}"
    [[ "$bytes" =~ ^[0-9]+$ ]] || { printf '%s' "$bytes"; return 0; }
    awk -v b="$bytes" 'BEGIN { printf "%.2fMB", b/1000000 }' | sed -E 's/\.00MB$/MB/'
}

# mpr_diff_ceiling_desc BYTES LINES BYTE_CEILING LINE_CEILING
#   gm-z642kx / gm-bypei9: the skip-too-large notice used to unconditionally
#   name "the 20,000-line ceiling" — self-contradictory when a diff of a few
#   hundred lines still trips the 1MB BYTE ceiling (renamed minified bundles:
#   few lines, hundreds of KB each). This names whichever ceiling the measured
#   numbers actually show tripped, with its real value, instead of assuming.
#   A ceiling of 0 means that dimension is disabled (this pack's convention —
#   see review-pr.sh) and is never reported as tripped. Non-numeric/zero
#   measurements (the diff genuinely could not be fetched at all, e.g. a
#   transient error before any size was known) fall back to a generic phrase
#   rather than fabricating a number.
mpr_diff_ceiling_desc() {
    local bytes="${1:-0}" lines="${2:-0}" byte_ceiling="${3:-0}" line_ceiling="${4:-0}"
    local byte_over="" line_over=""

    [[ "$line_ceiling" =~ ^[0-9]+$ ]] && (( line_ceiling > 0 )) \
        && [[ "$lines" =~ ^[0-9]+$ ]] && (( lines > line_ceiling )) && line_over="1"
    [[ "$byte_ceiling" =~ ^[0-9]+$ ]] && (( byte_ceiling > 0 )) \
        && [[ "$bytes" =~ ^[0-9]+$ ]] && (( bytes > byte_ceiling )) && byte_over="1"

    if [[ -n "$byte_over" && -n "$line_over" ]]; then
        printf 'diff is %s (exceeds the %s byte ceiling) and ~%s lines (exceeds the %s line ceiling)' \
            "$(_mpr_format_mb "$bytes")" "$(_mpr_format_mb "$byte_ceiling")" \
            "$(_mpr_group_digits "$lines")" "$(_mpr_group_digits "$line_ceiling")"
    elif [[ -n "$byte_over" ]]; then
        printf 'diff is %s, exceeds the %s byte ceiling (line estimate ~%s, under the %s line ceiling)' \
            "$(_mpr_format_mb "$bytes")" "$(_mpr_format_mb "$byte_ceiling")" \
            "$(_mpr_group_digits "$lines")" "$(_mpr_group_digits "$line_ceiling")"
    elif [[ -n "$line_over" ]]; then
        printf 'diff is ~%s lines, exceeds the %s line ceiling' \
            "$(_mpr_group_digits "$lines")" "$(_mpr_group_digits "$line_ceiling")"
    else
        printf 'diff exceeds the automated-review size ceiling'
    fi
}

# mpr_too_large_marker HEAD_SHA
#   Echo the hidden marker line appended as the LAST line of a too-large
#   comment, so a later run can recognize its own prior post. Deliberately
#   NOT read back scoped to one head by the caller (see
#   mpr_too_large_prior_state) — a maintainer withdrawing a split-ask on an
#   older head means "stop asking for a split", not "ask again once the head
#   changes".
mpr_too_large_marker() {
    local head_sha="${1:-}"
    echo "<!-- mpr-too-large:v1 head=${head_sha} -->"
}

# mpr_too_large_prior_state COMMENTS_JSON SELF_LOGIN
#   gm-70khbi / gastownhall/gascity#5417: mpr posted a too-large split-ask,
#   a maintainer withdrew it (hid the comment), and a re-run 44 minutes later
#   hit skip-too-large again and posted a SECOND split-ask over the
#   withdrawal — the only dedup that existed was a local per-head marker
#   file, which cannot see what happened to the comment it already posted.
#
#   Reads a run's comments.json (gh's `--json comments` shape, as written by
#   review-pr.sh: {"comments":[{author:{login}, body, isMinimized,
#   createdAt, ...}, ...]}). Considers only comments authored by SELF_LOGIN
#   whose body contains the literal marker prefix "<!-- mpr-too-large:v1"
#   (prefix match, not scoped to the current head — see above). Among
#   matches, the most recent by createdAt wins.
#
#   Echoes:
#     none      — no prior post of ours found, or comments.json
#                 unavailable/malformed (FAILS OPEN: a broken read must never
#                 block the pre-existing behavior — worst case is a duplicate
#                 post, exactly today's status quo, not a new way to never
#                 post at all).
#     standing  — found, not minimized: a live split-ask is already posted.
#     withdrawn — found, isMinimized=true: a maintainer hid it; do not repost.
#
#   Safe against contributor forgery: a contributor pasting the marker text
#   into their own comment does not match, because author.login must equal
#   SELF_LOGIN (our own identity), and only a maintainer/collaborator can
#   minimize another user's comment on GitHub in the first place.
mpr_too_large_prior_state() {
    local comments_json="${1:-}" self_login="${2:-}"
    [[ -s "$comments_json" && -n "$self_login" ]] || { echo "none"; return 0; }

    local found
    found="$(jq -r --arg login "$self_login" '
        [ .comments[]?
          | select((.author.login // "") == $login)
          | select((.body // "") | contains("<!-- mpr-too-large:v1"))
        ]
        | sort_by(.createdAt)
        | last
        | if . == null then "none"
          elif (.isMinimized // false) then "withdrawn"
          else "standing"
          end
    ' "$comments_json" 2>/dev/null)" || { echo "none"; return 0; }
    [[ -n "$found" ]] || found="none"
    echo "$found"
}

# mpr_too_large_comment_body KIND AUTHOR LINES FILES EXCLUDED [CEILING_DESC] [HEAD_SHA] [GEN_CHECK_NAME]
#   The contributor-facing message. KIND is payload_over_model_limit (we could
#   not read it), diff_over_api_ceiling (GitHub would not serve it), or
#   diff_over_ceiling_needs_refresh (gm-70khbi: looks oversized only because a
#   generated-artifacts check has not reported success on this exact head —
#   see generated-artifacts-lib.sh's mpr_generated_hypothetical_fit). The
#   first two ask for the same remedy, because both mean the same thing to
#   the author; the third explicitly does NOT ask for a split.
#
#   gm-itqdzn: the diff_over_api_ceiling branch used to unconditionally name
#   "the 20,000-line ceiling" even when it was the BYTE ceiling that tripped
#   (a committed dashboard bundle: ~1,549 lines, 1.59MB) — the same
#   assume-the-line-ceiling bug mpr_diff_ceiling_desc above already fixed for
#   the mayor-facing notice, just never threaded through to this one. CEILING_DESC
#   is the optional pre-computed mpr_diff_ceiling_desc output; when supplied it
#   replaces the hardcoded sentence, naming whichever ceiling actually tripped.
#   Omitted (existing callers), it falls back to the prior generic text.
#
#   HEAD_SHA, when non-empty, appends mpr_too_large_marker's hidden marker
#   line (and a short withdrawal-instructions line) so a later run can tell
#   whether this exact comment still stands — see mpr_too_large_prior_state.
#   GEN_CHECK_NAME names the generated-artifacts check in the
#   diff_over_ceiling_needs_refresh body; unused by the other two kinds.
mpr_too_large_comment_body() {
    local kind="${1:-diff_over_api_ceiling}" author="${2:-}"
    local lines="${3:-}" files="${4:-}" excluded="${5:-0}" ceiling_desc="${6:-}"
    local head_sha="${7:-}" gen_check_name="${8:-}"
    local greeting scale excl_note
    lines="$(_mpr_group_digits "$lines")"
    files="$(_mpr_group_digits "$files")"

    greeting="Thanks for this"
    [[ -n "$author" ]] && greeting="$greeting, @${author#@}"
    greeting="$greeting — there is clearly a lot of work here."

    excl_note=""
    [[ "${excluded:-0}" =~ ^[0-9]+$ ]] && (( excluded > 0 )) && \
        excl_note=" — already after setting aside ${excluded} generated file(s) your own CI verifies"

    if [[ "$kind" == "diff_over_ceiling_needs_refresh" ]]; then
        # NOT a split-ask. This head measured over ceiling, but the
        # generated-artifacts check that would shrink it below that ceiling
        # has not reported success yet (stale head, or still running) — the
        # fix is a rebase/refresh, not dividing the PR, and telling someone
        # whose real problem is a stale branch to split their work is wrong.
        local refresh_check="${gen_check_name:-the generated-artifacts check}"
        cat <<EOF
${greeting}

I have not been able to review it yet, but this looks like a stale copy of your branch rather than a change that is genuinely too large. The diff as measured is past our size ceiling${ceiling_desc:+ (${ceiling_desc})}, but it would very likely fit once ${refresh_check} has reported success on this exact commit and its verified-generated files are set aside — that check has not concluded success here yet.

I am not asking you to split this. A rebase, or even an empty push, to bring this PR's head up to date should let ${refresh_check} re-run, and if it reports success the way it usually does this should clear on its own next time.

If it still looks too large once that check has run fresh on the new head, I will say so then, and a split can be a real conversation at that point.
EOF
    else
        if [[ "$kind" == "payload_over_model_limit" ]]; then
            scale="The change comes to roughly ${lines:-a great many} changed lines across ${files:-several} files, which is past the point where our review process can read it in one pass${excl_note}."
        elif [[ -n "$ceiling_desc" ]]; then
            scale="The ${ceiling_desc}, so our review process cannot read it as a single change."
        else
            scale="The diff is past the 20,000-line ceiling GitHub will serve us in one pass, so our review process cannot read it as a single change."
        fi

        cat <<EOF
${greeting}

I have not been able to review it, and I would rather say so than leave you waiting. ${scale}

That is not only a tooling limit. A diff this size does not get a good review from a person either: it gets a skim rather than a real read, which is not a fair return on the work you have put in.

The split would have to come from you. We cannot do it for you — working out which parts stand alone means understanding the change, and that is exactly what we have not managed. You know which pieces are independent; we do not.

If you are willing to reopen it as a few smaller PRs that can land on their own, we will review those properly. If you believe it genuinely cannot be divided, say so and we will take that seriously — but merging it would mean merging something nobody has really read, so it is worth being sure.
EOF
    fi

    if [[ -n "$head_sha" ]]; then
        echo
        echo "If this no longer applies, a maintainer can withdraw it by hiding this comment."
        mpr_too_large_marker "$head_sha"
    fi
}
