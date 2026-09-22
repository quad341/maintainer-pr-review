#!/usr/bin/env bash
#
# stack-veto-guard-lib.sh — fail-closed hold for a stack-sourced verdict whose
# CodeQL/docs-render post-synthesis veto was never evaluated (gm-btjtj4,
# interim guard for gm-moc1cj).
#
# THE GAP
# -------
# review-pr.sh's intake-only short-circuit (GC_MPR_INTAKE_ONLY=1, ~1376-1432)
# is the path every stack member's review takes. It writes a stub
# review-decision.json and exits long before review-pr.sh's own CodeQL veto
# guard (2071-2154) or docs-render veto block (~2156-2201) ever run — those
# are the ONLY code in this pack that compute `.codeql.veto_applied` /
# `.docs_render.veto_applied`. stack-review.sh's per-member patch loop
# (735-841) overwrites that stub with the real stack-derived verdict
# (category, stack_sub_verdict, etc.) but never touches `.codeql` or
# `.docs_render` either. So today, for every stack-reviewed PR, both fields
# are simply ABSENT — and run-pr.sh's existing consult
# (`jq '.codeql.veto_applied // false'`) can't tell "genuinely evaluated
# false" from "never evaluated at all"; both read as false. Full mechanism
# and blast radius: gm-moc1cj.
#
# THE FIX (this bead only — NOT gm-moc1cj's full fix)
# ----------------------------------------------------
# gm-moc1cj's full fix teaches stack-review.sh's patch loop to actually
# compute both vetoes per member, using that member's own on-disk precheck
# artifacts — real work, not yet built. This is a much smaller, purely
# defensive change requested by mayor (mail gm-wisp-5xx5f) to ship first, on
# its own: detect the specific unsafe state — a stack-sourced merge-intent
# verdict whose veto fields were never computed at all — and hold rather
# than let it proceed. It uses a `!= null` PRESENCE check, not a truthiness
# check, specifically so it keeps working unmodified once gm-moc1cj's real
# fix lands and starts writing genuine `false` values: at that point this
# guard simply stops firing on its own. It is meant to stay in place
# permanently, as defense-in-depth — not be ripped out afterward.

# mpr_stack_veto_unevaluated_hold: true (exit 0, HOLD) iff run_dir holds a
# stack-sourced (`stack_sub_verdict == true`) merge-intent verdict
# (auto-merge|fix-merge|cherry-pick — the same scope the real CodeQL/
# docs-render veto guards use, gm-5r46go/gm-mk95b) for which EITHER
# `.codeql.veto_applied` or `.docs_render.veto_applied` is not demonstrably
# present (a `!= null` check, not a truthiness check — see THE FIX above).
# Category and stack-sourcing are read fresh via jq from review-decision.json,
# not trusted from any shell variable that might be stale relative to it,
# matching how the real veto-consult blocks in run-pr.sh already read fresh.
#
# Returns 1 (PROCEED, no new hold) for every out-of-scope case — non-merge-
# intent category, or not stack-sourced — checked first, cheaply, via
# `2>/dev/null` jq reads that default to empty/false on a missing file. Any
# OTHER read failure past that point falls through to HOLD, same as a
# confirmed-absent field: this guard cannot tell "never computed" apart from
# "unreadable," and both are exactly the unsafe state it exists to catch.
mpr_stack_veto_unevaluated_hold() {
    local run_dir="$1"
    local category codeql_evaluated docs_render_evaluated

    category="$(jq -r '.category // ""' "$run_dir/review-decision.json" 2>/dev/null)"
    [[ "$category" =~ ^(auto-merge|fix-merge|cherry-pick)$ ]] || return 1

    [[ "$(jq -r '.stack_sub_verdict // false' "$run_dir/review-decision.json" 2>/dev/null)" == "true" ]] || return 1

    codeql_evaluated="$(jq -r '(.codeql.veto_applied != null)' "$run_dir/review-decision.json" 2>/dev/null)"
    docs_render_evaluated="$(jq -r '(.docs_render.veto_applied != null)' "$run_dir/review-decision.json" 2>/dev/null)"

    [[ "$codeql_evaluated" == "true" && "$docs_render_evaluated" == "true" ]] && return 1
    return 0
}
