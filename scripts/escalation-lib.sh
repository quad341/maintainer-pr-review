#!/usr/bin/env bash
#
# escalation-lib.sh — the shared mayor-escalation seam for maintainer-pr-review
# (bead gm-a73w).
#
# mpr escalates a PR to mayor (for an operator discussion, BEFORE acting) from
# two distinct triggers that share one mechanism:
#
#   1. ambiguous-intent     (in-diff): scope/intent mismatch, ensemble ship/hold
#                           straddle, or corroborated low confidence. Detected
#                           POST-ensemble in review-pr.sh (`.ambiguity`), escalated
#                           by run-pr.sh's escalate_ambiguous_to_mayor().
#                           See docs/ambiguity-escalation.md.
#   2. out-of-diff facts    (defer-human): an unresolved non-bot review (e.g. a
#                           human CHANGES_REQUESTED), supersession, a relocated
#                           tree. Detected PRE-ensemble in review-pr.sh
#                           (`.out_of_diff`, zero model spend), escalated by
#                           run-pr.sh's escalate_deferred_to_mayor().
#                           See docs/detect-and-escalate.md.
#
# Before gm-a73w these diverged: the ambiguity trigger baked the reason code,
# the dossier shape, and the throttle+mail composer into one ambiguity-only
# function. This lib is the ONE seam both triggers now share:
#
#   * reason-code registry  — mpr_escalation_label / mpr_is_escalation_code
#   * dossier envelope       — mpr_escalation_dossier_json (one greppable shape;
#                              each trigger keeps its own *-signals.json filename)
#
# The throttle+mail composer (mpr_escalate_to_mayor) lives in run-pr.sh, not
# here, because — like escalate_to_human_hold and escalate_ambiguous_to_mayor —
# it depends on run-pr.sh's run-scoped globals ($RUN_DIR, $REPO_FULL, $OWNER…)
# and on escalate_to_human_hold itself. This file holds ONLY pure/portable
# functions: sourcing it must produce no output and mutate no state, so it is
# unit-testable standalone (tests/test-out-of-diff-escalate.sh) exactly like
# scripts/ambiguity-lib.sh.

# ----- reason-code registry -----
#
# One canonical home for the mayor-escalation reason codes. Both the per-trigger
# wrappers and the tests consult this, so a code can never drift between the
# wrapper, the hold reason string, and the dossier `status`. These are the
# NON-acting escalation codes (the run holds; synthesis's 5-class space is never
# rewritten). CI/mechanical human-holds (CodeQL veto, executor-too-large) pass
# free-text straight to escalate_to_human_hold and are deliberately NOT codes
# here — they never route through the mayor composer.

# mpr_escalation_label CODE — human-readable label for a reason code (or the
# code verbatim if unknown). Used in mail subjects / dossiers.
mpr_escalation_label() {
    case "$1" in
        ambiguous-needs-discussion) printf 'ambiguous intent — operator discussion' ;;
        defer-human)                printf 'out-of-diff facts — yield to a human' ;;
        *)                          printf '%s' "$1" ;;
    esac
}

# mpr_is_escalation_code CODE — return 0 iff CODE is a registered mayor-escalation
# reason code. Lets callers/tests assert the code is known before composing.
mpr_is_escalation_code() {
    case "$1" in
        ambiguous-needs-discussion|defer-human) return 0 ;;
        *)                                       return 1 ;;
    esac
}

# ----- shared dossier envelope -----
#
# mpr_escalation_dossier_json RUN_DIR REPO PR_NUMBER REASON_CODE SIGNALS_JSON
#
# Emit the ONE dossier envelope shared by every mayor escalation (greppable,
# human-facing). Each trigger writes it to its own filename for greppability
# (ambiguity-signals.json / out-of-diff-signals.json) but the SHAPE is identical:
#
#   {
#     status:             "<reason-code>",        # == REASON_CODE
#     reason_label:       "<human label>",
#     pr_url, repo, pr_number, pr_title,
#     run_dir, timestamp,
#     synthesis_category: "<…|'' for pre-ensemble defer-human>",
#     diff: { changed_files, additions, deletions },
#     signals:            <SIGNALS_JSON>           # the trigger-specific payload
#   }
#
# Envelope scalars (title/diff/synthesis_category) are read uniformly from
# RUN_DIR/metadata.json + RUN_DIR/review-decision.json, so both triggers produce
# byte-identical envelopes. SIGNALS_JSON is the per-trigger body verbatim
# (ambiguity → the `.ambiguity` object; defer-human → the `.out_of_diff` object).
# Stdout only; writes nothing. The timestamp is the sole non-deterministic field
# (tests assert shape, not the clock).
mpr_escalation_dossier_json() {
    local run_dir="$1" repo="$2" pr_number="$3" reason_code="$4" signals_json="${5:-}"
    # NB: do NOT collapse to `${5:-{}}` — bash parses that as `${5:-{}` + literal
    # `}`, which appends a stray brace to a set $5 (and only yields `{}` for the
    # unset case by accident). Default explicitly instead.
    [[ -n "$signals_json" ]] || signals_json='{}'
    local meta="$run_dir/metadata.json" decision="$run_dir/review-decision.json"
    local pr_title changed_files additions deletions syn_cat pr_url run_dir_abs ts label

    pr_title="$(jq -r '.title // ""' "$meta" 2>/dev/null || echo "")"
    changed_files="$(jq -r '.changedFiles // 0' "$meta" 2>/dev/null || echo 0)"
    additions="$(jq -r '.additions // 0' "$meta" 2>/dev/null || echo 0)"
    deletions="$(jq -r '.deletions // 0' "$meta" 2>/dev/null || echo 0)"
    # `.synthesis_category` is set by review-pr's POST-ensemble decision (the
    # ambiguity path); for a PRE-ensemble defer-human there is no synthesis, so
    # this is honestly "" rather than the .category yield marker. Deliberately NO
    # fallback to .category.
    syn_cat="$(jq -r '.synthesis_category // ""' "$decision" 2>/dev/null || echo "")"
    [[ "$changed_files" =~ ^[0-9]+$ ]] || changed_files=0
    [[ "$additions" =~ ^[0-9]+$ ]] || additions=0
    [[ "$deletions" =~ ^[0-9]+$ ]] || deletions=0

    run_dir_abs="$(cd "$run_dir" 2>/dev/null && pwd)"; [[ -n "$run_dir_abs" ]] || run_dir_abs="$run_dir"
    pr_url="https://github.com/$repo/pull/$pr_number"
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    label="$(mpr_escalation_label "$reason_code")"

    jq -n \
        --arg status "$reason_code" \
        --arg reason_label "$label" \
        --arg pr_url "$pr_url" \
        --arg repo "$repo" \
        --argjson pr_number "$pr_number" \
        --arg pr_title "$pr_title" \
        --arg run_dir "$run_dir_abs" \
        --arg ts "$ts" \
        --arg synthesis_category "$syn_cat" \
        --argjson changed_files "$changed_files" \
        --argjson additions "$additions" \
        --argjson deletions "$deletions" \
        --argjson signals "$signals_json" \
        '{
            status: $status,
            reason_label: $reason_label,
            pr_url: $pr_url,
            repo: $repo,
            pr_number: $pr_number,
            pr_title: $pr_title,
            run_dir: $run_dir,
            timestamp: $ts,
            synthesis_category: $synthesis_category,
            diff: {changed_files: $changed_files, additions: $additions, deletions: $deletions},
            signals: $signals
        }'
}
