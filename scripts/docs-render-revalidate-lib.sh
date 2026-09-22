#!/usr/bin/env bash
#
# docs-render-revalidate-lib.sh — pure decision helpers for the POST-FIX
# docs-render re-validation (gm-eo3rj). Follow-up to the docs-render gate
# (gm-mk95b).
#
# WHY THIS EXISTS
#   The base gate (scripts/docs-render-precheck.sh + the post-synthesis veto)
#   runs ONCE, on the contributor's PR-head tree, BEFORE the fix executor. So a
#   fix-merge that synthesis picked to REPAIR a broken Mintlify link was held
#   for a human anyway: the verifier (qwen+codex on the diff) never re-runs
#   `mint`, so a claimed link fix could not be render-verified, and the original
#   default veto scope (`merge-classes`) therefore bounced EVERY broken-render
#   fix-merge to a human. That defeats the point of a fix-merge.
#
#   gm-eo3rj closes the gap in two coupled moves:
#     A. Narrow the veto scope to `auto-merge-only` so a broken-render
#        fix-merge/cherry-pick is no longer PRE-vetoed — it flows to the fix
#        executor (commands/review-pr.sh). This is now the LIVE DEFAULT
#        (operator-blessed 2026-06-07, gm-xhc25); `merge-classes` (pre-hold
#        every broken-render merge class) remains the conservative rollback.
#     B. After the executor + verifier clear, re-run the SAME precheck against a
#        fresh POST-FIX checkout (commands/run-pr.sh:revalidate_docs_render_after_fix).
#        If the fix repaired the render we merge; if it's still broken we hold.
#
#   B is the safety net that makes A safe: narrowing the scope lets the fix-merge
#   through the pre-veto, and the post-fix re-check guarantees the invariant
#   "a fix-merge never merges net-new broken docs" still holds. The two pure
#   decisions below — should we re-validate at all, and what does the post-fix
#   status mean — are the whole testable core. The network checkout + precheck
#   invocation live in run-pr.sh; these helpers have no side effects, so
#   tests/test-docs-render-revalidate.sh sources this file directly (no
#   orchestrator run, no clone, no model call).
#
# CONFIG (env, all with defaults — same GC_MPR_DOCS_RENDER_* family as the gate):
#   GC_MPR_DOCS_RENDER_ENABLE      1|0   master switch (default 1; shared w/ gate)
#   GC_MPR_DOCS_RENDER_REVALIDATE  scope which post-fix renders to re-validate:
#                                    fix-fail (default) — only when the ORIGINAL
#                                      precheck FAILED (the bead-literal case: the
#                                      fix is supposed to repair a broken render).
#                                    docs-touch — defensive superset: also re-check
#                                      a CLEAN docs fix-merge, so render breakage the
#                                      EXECUTOR introduces on a previously-green docs
#                                      PR is caught too (costs a checkout+mint on
#                                      every docs fix-merge).
#                                    off — never re-validate (fix-merges merge
#                                      without a post-fix render check).
#   GC_MPR_DOCS_RENDER_STRICT      1|0   default 0 (fail-open). When 1, an
#                                    UNVERIFIED post-fix render (unavailable/error)
#                                    HOLDS instead of merging — and an original
#                                    unavailable/error still triggers a post-fix
#                                    verification ATTEMPT. Mirrors the base gate.
#   GC_MPR_DOCS_RENDER_NOOP_GUARD  close(default) | hold | off — the post-fix
#                                    NO-OP guardrail (gm-xhc25, operator-blessed
#                                    2026-06-07). Once the render RE-validates as
#                                    OK, check whether the fix left the PR with any
#                                    net change vs base. If the render-breaking edit
#                                    was the contributor's ONLY change, repairing it
#                                    empties the PR — merging would be a no-op.
#                                    close: empty -> CLOSE the PR with a kind,
#                                      appreciative note (do NOT merge an empty diff,
#                                      do NOT human-hold a no-op).
#                                    hold:  empty -> human-hold instead of
#                                      auto-closing (detect-only; softer rollback).
#                                    off:   disable the check (legacy — an empty
#                                      post-fix diff flows to the CI-gated merge).

# docs_render_should_revalidate <orig_status> [enable] [revalidate_scope] [strict]
#
# Decide whether to do the (expensive) post-fix checkout + mint at all, given the
# ORIGINAL precheck status recorded in docs-render.json. Returns 0 (yes) / 1 (no).
#
#   - enable != 1                -> no (gate off).
#   - revalidate_scope == off    -> no.
#   - orig == fail               -> yes  (both scopes; the bead-literal case).
#   - orig == pass               -> yes IFF scope == docs-touch (defensive).
#   - orig == unavailable|error  -> yes IFF strict == 1 (so strict can still HOLD
#                                   an unverifiable post-fix render; non-strict
#                                   fails open without paying for a checkout).
#   - orig == not-applicable|disabled|"" -> no (not a docs PR / gate off).
docs_render_should_revalidate() {
    local orig="${1:-}" enable="${2:-1}" scope="${3:-fix-fail}" strict="${4:-0}"
    [[ "$enable" == "1" ]] || return 1
    [[ "$scope" == "off" ]] && return 1
    case "$orig" in
        fail) return 0 ;;
        pass) [[ "$scope" == "docs-touch" ]] && return 0 ;;
    esac
    # strict: an originally-unverified render still warrants a post-fix attempt —
    # if it stays unverified, the verdict below HOLDS under strict.
    [[ "$strict" == "1" && ( "$orig" == "unavailable" || "$orig" == "error" ) ]] && return 0
    return 1
}

# docs_render_postfix_verdict <postfix_status> [strict] -> echoes "proceed" | "hold"
#
# Map the POST-FIX precheck status to a merge decision. Mirrors the base gate's
# fail-open posture: only a concrete net-new FAIL hard-holds; an unverifiable
# render holds only under strict.
#
#   pass | not-applicable | disabled -> proceed (render OK, or no longer a docs PR)
#   fail                             -> hold    (fix didn't repair it / broke it)
#   unavailable | error | *          -> strict ? hold : proceed (couldn't verify)
docs_render_postfix_verdict() {
    local s="${1:-error}" strict="${2:-0}"
    case "$s" in
        pass|not-applicable|disabled) echo "proceed" ;;
        fail)                         echo "hold" ;;
        *)                            [[ "$strict" == "1" ]] && echo "hold" || echo "proceed" ;;
    esac
}

# docs_render_noop_verdict <net_change> [guard_mode] -> echoes "merge" | "close" | "hold"
#
# The NO-OP guardrail (gm-xhc25, operator-blessed 2026-06-07). Runs ONLY after the
# post-fix render has already RE-validated as `proceed` — i.e. the fix repaired the
# render. The remaining question is whether anything is left to merge: if the
# render-breaking edit was the contributor's only change, repairing it empties the
# PR and merging would be a no-op.
#
#   net_change (the PR's net diff vs base, AFTER the fix commit):
#     present  — substantive change survives the fix.
#     empty    — zero net change (the fix undid the contributor's only change).
#     unknown  — could not be determined (diff/API error). Treated as ambiguous.
#
#   guard_mode (GC_MPR_DOCS_RENDER_NOOP_GUARD):
#     close (default) — empty -> close (kind note); present -> merge; unknown -> hold.
#     hold            — empty -> hold (detect-only, never auto-close); present -> merge;
#                       unknown -> hold.
#     off             — guard disabled: always "merge" (legacy pre-gm-xhc25 path; an
#                       empty post-fix diff just flows to the CI-gated merge).
#
# Risk asymmetry (deliberate): a FALSE "empty" would wrongly CLOSE a real
# contributor PR — the worst outcome — so "empty" must be a hard, certain signal
# upstream; everything uncertain maps to `unknown` -> hold, and every non-empty
# diff merges. "close" is the only verdict that ends a contributor's PR, and it is
# reachable only from a definite `empty` under the default mode.
docs_render_noop_verdict() {
    local net="${1:-unknown}" mode="${2:-close}"
    [[ "$mode" == "off" ]] && { echo "merge"; return; }
    case "$net" in
        present) echo "merge" ;;
        empty)   [[ "$mode" == "hold" ]] && echo "hold" || echo "close" ;;
        *)       echo "hold" ;;
    esac
}
