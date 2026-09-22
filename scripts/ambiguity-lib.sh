#!/usr/bin/env bash
#
# ambiguity-lib.sh — ambiguous-intent escalation signal computation for the
# maintainer-pr-review pack (bead gm-rah973).
#
# Decides whether a PR's disposition is a genuine judgement call the operator
# should weigh in on — rather than something to force into the clean 5-class
# verdict (auto-merge | fix-merge | cherry-pick | request-changes |
# close-superseded). When it is, run-pr.sh escalates to mayor for an operator
# discussion instead of acting. See docs/ambiguity-escalation.md.
#
# Sourced by commands/review-pr.sh (production: computes the signals and
# records them in review-decision.json under `.ambiguity`) and
# tests/test-ambiguity-escalation.sh (unit-tests the pure functions below).
# This file ONLY defines functions; sourcing it must not produce output or
# mutate state.
#
# Three triggers, escalate if ANY fire (broad by design, operator 2026-05-23):
#   1. scope/intent mismatch — synthesis self-flags `## Ambiguous: yes`
#   2. ensemble consensus straddle — the 3 intake reviewers split across the
#      ship/hold boundary
#   3. low synthesis confidence — `## Confidence: low` (corroborated by 1 or 2,
#      so `low` alone stays quiet unless the operator opts into the broad form)
#
# Tuning knobs (env, all optional — defaults follow "broad is good; we can
# always adjust"):
#   GC_MPR_AMBIGUITY_ENABLE      1|0          master switch (default 1)
#   GC_MPR_AMBIGUITY_CONSENSUS   family | any-distinct | all-distinct
#                                              reviewer-split rule (default family,
#                                              the rarest — only a ship/hold straddle)
#   GC_MPR_AMBIGUITY_CONFIDENCE  corroborated | alone | off
#                                              how `## Confidence: low` counts
#                                              (default corroborated)
# The per-repo/day mail throttle (GC_MPR_AMBIGUITY_MAX_PER_DAY) is enforced in
# run-pr.sh, not here, because it needs filesystem state.

# ----- decision families (ship vs hold) -----
# auto-merge / fix-merge / cherry-pick all SHIP (the PR lands, with or without
# maintainer-side fixes). request-changes / close-superseded HOLD (the PR does
# not land as-is). A within-family disagreement (auto-merge vs fix-merge) is
# normal and never escalates; a cross-family straddle is the genuine split.
ambiguity_family_of() {
    case "$1" in
        auto-merge|fix-merge|cherry-pick)   printf 'ship' ;;
        request-changes|close-superseded)   printf 'hold' ;;
        *)                                   printf '' ;;
    esac
}

# Normalize a reviewer category string to one of the 5 valid classes or "".
_amb_norm_cat() {
    local c
    c="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' \
         | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "$c" in
        auto-merge|fix-merge|cherry-pick|request-changes|close-superseded) printf '%s' "$c" ;;
        *) printf '' ;;
    esac
}

# ambiguity_signals_json SYN_AMBIG SYN_AMBIG_LINE SYN_CONF CAT_QWEN CAT_CLAUDE CAT_CODEX
#
# Pure: reads only its args + the GC_MPR_AMBIGUITY_* env knobs, emits a JSON
# object on stdout, mutates nothing. The object is what review-pr.sh stores as
# `.ambiguity` in review-decision.json and what run-pr.sh reads to decide
# whether to escalate:
#
#   {
#     enabled: bool,
#     escalate: bool,
#     reason: "<short human string naming the fired triggers>",
#     triggers: ["scope-intent-mismatch", "ensemble-consensus-straddle",
#                "low-confidence-corroborated"],
#     synthesis: { ambiguous: "yes|no", ambiguity_line: "...",
#                  confidence: "high|medium|low|" },
#     reviewer_categories: { qwen: "...", claude: "...", codex: "..." },
#     consensus: { rule: "family", straddle: bool, ship: [...], hold: [...] },
#     options: ["merge-as-is", "split-into-separate-PRs", "request-changes"]
#   }
ambiguity_signals_json() {
    local syn_ambig="${1:-no}"
    local syn_ambig_line="${2:-}"
    local syn_conf="${3:-}"
    local cat_qwen cat_claude cat_codex

    local enable="${GC_MPR_AMBIGUITY_ENABLE:-1}"
    local consensus_rule="${GC_MPR_AMBIGUITY_CONSENSUS:-family}"
    local confidence_rule="${GC_MPR_AMBIGUITY_CONFIDENCE:-corroborated}"

    # Tolerate an inline reason on the flag line ("yes — bundles ...") by
    # matching a leading "yes"; anything else (including "no"/"none"/"") is no.
    syn_ambig="$(printf '%s' "$syn_ambig" | tr '[:upper:]' '[:lower:]' \
                 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [[ "$syn_ambig" == yes || "$syn_ambig" == yes[^a-z]* ]]; then
        syn_ambig="yes"
    else
        syn_ambig="no"
    fi
    syn_conf="$(printf '%s' "$syn_conf" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    case "$syn_conf" in high|medium|low) ;; *) syn_conf="" ;; esac
    cat_qwen="$(_amb_norm_cat "${4:-}")"
    cat_claude="$(_amb_norm_cat "${5:-}")"
    cat_codex="$(_amb_norm_cat "${6:-}")"

    # ----- trigger #1: synthesis scope/intent self-flag -----
    local t_scope="false"
    [[ "$syn_ambig" == "yes" ]] && t_scope="true"

    # ----- trigger #2: ensemble consensus straddle -----
    # Tally valid categories, the ship/hold families they map to, and how many
    # distinct classes appeared. Failed/empty reviewers are simply dropped.
    local ship_list=() hold_list=() valid_cats=()
    local c fam
    for c in "$cat_qwen" "$cat_claude" "$cat_codex"; do
        [[ -n "$c" ]] || continue
        valid_cats+=("$c")
        fam="$(ambiguity_family_of "$c")"
        case "$fam" in
            ship) ship_list+=("$c") ;;
            hold) hold_list+=("$c") ;;
        esac
    done
    local n_valid=${#valid_cats[@]} n_ship=${#ship_list[@]} n_hold=${#hold_list[@]}
    # distinct count
    local n_distinct=0
    if ((n_valid > 0)); then
        n_distinct="$(printf '%s\n' "${valid_cats[@]}" | sort -u | wc -l | tr -d '[:space:]')"
    fi

    local t_consensus="false"
    case "$consensus_rule" in
        family)
            (( n_valid >= 2 && n_ship >= 1 && n_hold >= 1 )) && t_consensus="true" ;;
        any-distinct)
            (( n_valid >= 2 && n_distinct >= 2 )) && t_consensus="true" ;;
        all-distinct)
            (( n_valid >= 3 && n_distinct >= 3 )) && t_consensus="true" ;;
        *)  # unknown rule -> safest is the rarest (family)
            (( n_valid >= 2 && n_ship >= 1 && n_hold >= 1 )) && t_consensus="true" ;;
    esac

    # ----- trigger #3: low synthesis confidence -----
    local t_confidence="false"
    if [[ "$syn_conf" == "low" ]]; then
        case "$confidence_rule" in
            alone)        t_confidence="true" ;;
            corroborated) [[ "$t_scope" == "true" || "$t_consensus" == "true" ]] && t_confidence="true" ;;
            off|*)        : ;;
        esac
    fi

    # ----- combine -----
    local escalate="false"
    if [[ "$enable" == "1" ]] \
       && { [[ "$t_scope" == "true" ]] || [[ "$t_consensus" == "true" ]] || [[ "$t_confidence" == "true" ]]; }; then
        escalate="true"
    fi

    # triggers array + human reason
    local triggers=() reasons=()
    if [[ "$t_scope" == "true" ]]; then
        triggers+=("scope-intent-mismatch")
        if [[ -n "$syn_ambig_line" ]]; then
            reasons+=("scope/intent: $syn_ambig_line")
        else
            # ga-j8x86i: this fallback is defense in depth, and it must SAY that
            # the reason is missing rather than assert a generic one. The old
            # text ("scope/intent mismatch flagged by synthesis") read as an
            # authoritative finding, so four holds whose real reason had been
            # dropped at parse were later assessed as content-free and nearly
            # cleared as spurious — the reasons existed; only the render was
            # empty. review-pr.sh now names the gap before calling us, so a
            # caller reaching this branch has genuinely produced no line.
            reasons+=("scope/intent mismatch flagged by synthesis, but NO reason line was parsed (mpr parse gap — read synthesis-output.md before acting)")
        fi
    fi
    if [[ "$t_consensus" == "true" ]]; then
        triggers+=("ensemble-consensus-straddle")
        reasons+=("reviewers split across ship/hold (qwen=${cat_qwen:-n/a}, claude=${cat_claude:-n/a}, codex=${cat_codex:-n/a})")
    fi
    if [[ "$t_confidence" == "true" ]]; then
        triggers+=("low-confidence-corroborated")
        reasons+=("synthesis confidence low")
    fi
    local reason
    if ((${#reasons[@]})); then
        reason="$(printf '%s; ' "${reasons[@]}")"
        reason="${reason%; }"
    else
        reason=""
    fi

    # JSON assembly via jq (proper escaping of free-text ambiguity line).
    # NB: the `${arr[@]+"${arr[@]}"}` expansions are deliberately UNquoted on
    # the outside — under `set -u` that idiom expands to zero words for an
    # empty array (and properly-quoted words otherwise). Wrapping it in outer
    # quotes would force a single empty-string argument and yield `[""]`.
    local triggers_json ship_json hold_json
    triggers_json="$(_amb_json_array ${triggers[@]+"${triggers[@]}"})"
    ship_json="$(_amb_json_array ${ship_list[@]+"${ship_list[@]}"})"
    hold_json="$(_amb_json_array ${hold_list[@]+"${hold_list[@]}"})"

    jq -n \
        --argjson enabled "$([[ "$enable" == "1" ]] && echo true || echo false)" \
        --argjson escalate "$escalate" \
        --arg reason "$reason" \
        --argjson triggers "$triggers_json" \
        --arg syn_ambig "$syn_ambig" \
        --arg syn_ambig_line "$syn_ambig_line" \
        --arg syn_conf "$syn_conf" \
        --arg cat_qwen "$cat_qwen" \
        --arg cat_claude "$cat_claude" \
        --arg cat_codex "$cat_codex" \
        --arg rule "$consensus_rule" \
        --arg confidence_rule "$confidence_rule" \
        --argjson straddle "$t_consensus" \
        --argjson ship "$ship_json" \
        --argjson hold "$hold_json" \
        '{
            enabled: $enabled,
            escalate: $escalate,
            reason: $reason,
            triggers: $triggers,
            synthesis: {
                ambiguous: $syn_ambig,
                ambiguity_line: $syn_ambig_line,
                confidence: $syn_conf
            },
            reviewer_categories: {
                qwen: $cat_qwen,
                claude: $cat_claude,
                codex: $cat_codex
            },
            consensus: {
                rule: $rule,
                confidence_rule: $confidence_rule,
                straddle: $straddle,
                ship: $ship,
                hold: $hold
            },
            options: ["merge-as-is", "split-into-separate-PRs", "request-changes"]
        }'
}

# Emit a JSON array of strings from the (possibly empty) argument list.
_amb_json_array() {
    if (($# == 0)); then
        printf '[]'
        return 0
    fi
    printf '%s\n' "$@" | jq -R . | jq -s .
}
