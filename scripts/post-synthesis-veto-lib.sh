#!/usr/bin/env bash
#
# post-synthesis-veto-lib.sh — CodeQL and docs-render post-synthesis vetoes,
# factored out of review-pr.sh (gm-moc1cj) so the SAME code computes them for
# (a) review-pr.sh's own per-PR path and (b) stack-review.sh's per-member
# patch loop. Previously only (a) existed, and it was reachable ONLY by
# review-pr.sh running its own ensemble+synthesis to completion. A stack
# member's review always takes the GC_MPR_INTAKE_ONLY=1 short-circuit
# (review-pr.sh ~1376-1432) and exits ~650 lines before this logic used to
# run, so `.codeql.veto_applied` / `.docs_render.veto_applied` silently read
# `false` (jq `// false`) for EVERY stack-reviewed PR, regardless of what that
# PR's own precheck artifacts actually showed. Both prechecks (codeql-alerts.
# json / docs-render.json) DO still run before the short-circuit, so the data
# these functions need is already on disk for every stack member — nothing
# needed to move except the veto-decision code itself.
#
# gm-k79i1u: a past incident where a HAND-COPIED test mirror of this logic
# silently diverged from what shipped (a baseline change edited the real
# guard; six behavioural test cases kept passing against the stale copy).
# The fix then was verbatim sentinel-extraction from review-pr.sh into the
# test. The fix now is stronger: there is no copy anywhere to extract or
# drift from — review-pr.sh, stack-review.sh, and both test suites source
# this file and call the same two functions directly.
#
# Each function takes a run_dir (holding that PR's own codeql-alerts.json /
# docs-render.json precheck artifacts) and the category to evaluate the veto
# against, and sets its result fields as plain globals in the CALLER's shell
# (source this file; do not run it). That mirrors the original guard's own
# contract — self-contained, reads only its own precheck file + the category
# argument, writes only its own *_VETO_* fields — so a caller can inspect
# every intermediate field for logging exactly as review-pr.sh always could.

# mpr_codeql_veto <run_dir> <category>
#
# Sets: CODEQL_STATUS, CODEQL_OPEN_ALERTS, CODEQL_IN_SCOPE_ALERTS,
#       CODEQL_CHANGED_FILES_STATUS, CODEQL_NET_NEW_ALERTS, CODEQL_BASE_STATUS,
#       CODEQL_BASE_REF, CODEQL_NEWEST_ALERT_UPDATE, CODEQL_VETO_SCOPE,
#       CODEQL_VETO_APPLIED, CODEQL_VETO_REASON
mpr_codeql_veto() {
    local run_dir="$1" category="$2" alerts_json="$1/codeql-alerts.json"
    local codeql_veto_count

    CODEQL_STATUS="$(jq -r '.status' "$alerts_json" 2>/dev/null)"
    # ga-nlpq9q: the count that decides the veto is the IN-SCOPE one — alerts
    # whose path is a file THIS PR changed. The total stays available (and is
    # reported alongside) so a human clearing a hold can reconcile it against
    # the repo's alerts tab, which shows the repo-wide figure and will not
    # match. `// -1` also covers a run dir written by a pre-ga-nlpq9q precheck,
    # where the field is absent: -1 fails the guard's numeric test the same
    # way "unavailable" does, so an old artifact degrades to no-veto rather
    # than to a wrong veto.
    CODEQL_OPEN_ALERTS="$(jq -r '.open_alert_count // -1' "$alerts_json" 2>/dev/null)"
    CODEQL_IN_SCOPE_ALERTS="$(jq -r '.in_scope_alert_count // -1' "$alerts_json" 2>/dev/null)"
    CODEQL_CHANGED_FILES_STATUS="$(jq -r '.changed_files_status // "unknown"' "$alerts_json" 2>/dev/null)"
    # gm-k79i1u: scoping said WHICH alerts are about this diff; it could not
    # say whether this diff CAUSED them. The count that decides the veto is
    # now the net-new one — in-scope AND absent from the PR's base ref. Same
    # `// -1` legacy rule as above.
    CODEQL_NET_NEW_ALERTS="$(jq -r '.net_new_alert_count // -1' "$alerts_json" 2>/dev/null)"
    CODEQL_BASE_STATUS="$(jq -r '.base_status // "unknown"' "$alerts_json" 2>/dev/null)"
    CODEQL_BASE_REF="$(jq -r '.base_ref // "unknown"' "$alerts_json" 2>/dev/null)"
    # gm-vqxs0m FIX3: when GitHub last touched the alert data itself (not when
    # this precheck ran). `// ""` covers both a legacy artifact predating this
    # field and a precheck run that genuinely found nothing to date.
    CODEQL_NEWEST_ALERT_UPDATE="$(jq -r '.newest_alert_update // ""' "$alerts_json" 2>/dev/null)"

    CODEQL_VETO_SCOPE="${GC_MPR_CODEQL_VETO_SCOPE:-net-new}"
    CODEQL_VETO_APPLIED="false"
    CODEQL_VETO_REASON=""
    case "$CODEQL_VETO_SCOPE" in
        net-new)       codeql_veto_count="$CODEQL_NET_NEW_ALERTS" ;;
        changed-files) codeql_veto_count="$CODEQL_IN_SCOPE_ALERTS" ;;
        repo-wide)     codeql_veto_count="$CODEQL_OPEN_ALERTS" ;;
        *)
            # An unknown scope must not silently disable the gate, and must
            # not silently restore the outage either. Name it and take the
            # default.
            echo "[mpr] GC_MPR_CODEQL_VETO_SCOPE='$CODEQL_VETO_SCOPE' is not a known scope (net-new|changed-files|repo-wide); using net-new" >&2
            CODEQL_VETO_SCOPE="net-new"
            codeql_veto_count="$CODEQL_NET_NEW_ALERTS"
            ;;
    esac
    case "$category" in
        auto-merge|fix-merge|cherry-pick)
            if [[ "$CODEQL_STATUS" == "ok" && "$codeql_veto_count" =~ ^[0-9]+$ && "$codeql_veto_count" -gt 0 ]]; then
                CODEQL_VETO_APPLIED="true"
                if [[ "$CODEQL_VETO_SCOPE" == "net-new" ]]; then
                    # All three counts, always (ga-nlpq9q FR4, extended by
                    # gm-k79i1u). The repo's alerts tab shows a fourth, larger
                    # number still — the repo-wide total across all refs — so
                    # a reason carrying only one of these leaves the human
                    # clearing the hold reconciling figures that cannot
                    # match. Naming the base ref matters as much: it is what
                    # tells them the alert is NOT on main and so is genuinely
                    # this PR's to answer for.
                    CODEQL_VETO_REASON="$codeql_veto_count of $CODEQL_IN_SCOPE_ALERTS in-diff code-scanning alert(s) ($CODEQL_OPEN_ALERTS open on the merge ref) are absent from $CODEQL_BASE_REF — introduced by this PR, so synthesis category '$category' is unsafe"
                    if [[ "$CODEQL_CHANGED_FILES_STATUS" != "ok" ]]; then
                        CODEQL_VETO_REASON="$CODEQL_VETO_REASON (changed-file scoping unavailable: $CODEQL_CHANGED_FILES_STATUS — every open alert conservatively treated as in scope)"
                    fi
                    if [[ "$CODEQL_BASE_STATUS" != "ok" ]]; then
                        CODEQL_VETO_REASON="$CODEQL_VETO_REASON (baseline comparison unavailable: $CODEQL_BASE_STATUS — every in-scope alert conservatively treated as introduced by this PR)"
                    fi
                elif [[ "$CODEQL_VETO_SCOPE" == "changed-files" ]]; then
                    CODEQL_VETO_REASON="$codeql_veto_count of $CODEQL_OPEN_ALERTS open code-scanning alert(s) on the merge ref are in this PR's changed files — synthesis category '$category' is unsafe (veto scope: changed-files)"
                    if [[ "$CODEQL_CHANGED_FILES_STATUS" != "ok" ]]; then
                        CODEQL_VETO_REASON="$CODEQL_VETO_REASON (changed-file scoping unavailable: $CODEQL_CHANGED_FILES_STATUS — every open alert conservatively treated as in scope)"
                    fi
                else
                    CODEQL_VETO_REASON="$CODEQL_OPEN_ALERTS open code-scanning alert(s) on the merge ref — synthesis category '$category' is unsafe (veto scope: repo-wide)"
                fi
                # gm-vqxs0m FIX2: this count is a direct code-scanning/alerts
                # API query against the merge ref, NOT the PR's own CI check
                # rollup (statusCheckRollup / `gh pr checks`). A repo can show
                # a passing "CodeQL" check here while this still holds —
                # the check judges only the latest analysis run, not the
                # cumulative open-alert set this gate reads. Naming the
                # source is what lets a human reconcile "checks are green"
                # with "held" instead of reading it as a bug.
                CODEQL_VETO_REASON="$CODEQL_VETO_REASON (source: code-scanning/alerts API on the merge ref, independent of this PR's CI check status)"
                if [[ -n "$CODEQL_NEWEST_ALERT_UPDATE" ]]; then
                    # gm-vqxs0m FIX3: the alert DATA's own recency, not this
                    # precheck's — an alert's updated_at only moves when a
                    # fresh analysis re-confirms it. Measured 2026-09-01: this
                    # lags 5-17 days behind "now", and by how much varies per
                    # ref, so a notice that omits it reads as more current
                    # than it is.
                    CODEQL_VETO_REASON="$CODEQL_VETO_REASON (alert data last updated $CODEQL_NEWEST_ALERT_UPDATE — code-scanning may not have re-analyzed this ref since)"
                fi
                echo "[mpr] CodeQL veto recorded: '$category' held for human review ($codeql_veto_count of $CODEQL_OPEN_ALERTS open alert(s) triggered it, scope=$CODEQL_VETO_SCOPE) — NOT flipped to request-changes (gm-5r46go)" >&2
            elif [[ "$CODEQL_STATUS" == "ok" && "$CODEQL_OPEN_ALERTS" =~ ^[0-9]+$ && "$CODEQL_OPEN_ALERTS" -gt 0 ]]; then
                # Alerts exist but none are this PR's. Say so out loud: a
                # silent pass is indistinguishable from a gate that never
                # ran, and this is exactly the transition ga-nlpq9q
                # introduced — and gm-k79i1u widened, so the line names WHICH
                # filter cleared it.
                echo "[mpr] CodeQL veto NOT applied: $CODEQL_OPEN_ALERTS open alert(s) on the merge ref, $CODEQL_IN_SCOPE_ALERTS in this PR's changed files, $CODEQL_NET_NEW_ALERTS introduced by it (scope=$CODEQL_VETO_SCOPE, changed_files_status=$CODEQL_CHANGED_FILES_STATUS, base_status=$CODEQL_BASE_STATUS, base_ref=$CODEQL_BASE_REF)" >&2
            fi
            ;;
    esac
}

# docs_render_in_scope <category> — true iff DOCS_RENDER_VETO_SCOPE (set by
# mpr_docs_render_veto below before this is called) puts this category in
# scope for the docs-render veto. `none`/`off` = shadow mode (record only,
# gm-mk95b); `auto-merge-only` (the live default, operator-blessed
# 2026-06-07, gm-xhc25) = only a PRE-action veto, letting a fix-merge/
# cherry-pick that REPAIRS the link through to the fix executor, which
# run-pr.sh re-validates post-fix; anything else = the merge-classes
# ROLLBACK, vetoing every merge class up front.
docs_render_in_scope() {
    case "$DOCS_RENDER_VETO_SCOPE" in
        none|off)        return 1 ;;
        auto-merge-only) [[ "$1" == "auto-merge" ]] ;;
        *)               [[ "$1" == "auto-merge" || "$1" == "fix-merge" || "$1" == "cherry-pick" ]] ;;
    esac
}

# mpr_docs_render_veto <run_dir> <category>
#
# Sets: DOCS_RENDER_STATUS, DOCS_RENDER_FAILED, DOCS_RENDER_VETO_SCOPE,
#       DOCS_RENDER_VETO_APPLIED, DOCS_RENDER_VETO_REASON
#
# Same shape + principle as mpr_codeql_veto. If the PR-head docs tree has
# NET-NEW Mintlify render breakage (a broken link / invalid build THIS diff
# introduced — the precheck already excludes pre-existing baseline), no merge
# category is safe. We RECORD the veto and leave the category untouched (no
# silent request-changes flip, gm-jqhba5); run-pr.sh routes a recorded veto to
# escalate_to_human_hold. With GC_MPR_DOCS_RENDER_STRICT=1 an UNVERIFIED
# render (unavailable/error) also vetoes.
mpr_docs_render_veto() {
    local run_dir="$1" category="$2" render_json="$1/docs-render.json"

    DOCS_RENDER_STATUS="$(jq -r '.status // "error"' "$render_json" 2>/dev/null || echo error)"
    DOCS_RENDER_FAILED="$(jq -r '(.failed_checks // []) | join(",")' "$render_json" 2>/dev/null || echo "")"

    DOCS_RENDER_VETO_APPLIED="false"
    DOCS_RENDER_VETO_REASON=""
    DOCS_RENDER_VETO_SCOPE="${GC_MPR_DOCS_RENDER_VETO_SCOPE:-auto-merge-only}"
    if docs_render_in_scope "$category"; then
        if [[ "$DOCS_RENDER_STATUS" == "fail" ]]; then
            DOCS_RENDER_VETO_APPLIED="true"
            DOCS_RENDER_VETO_REASON="PR introduces net-new Mintlify render breakage (${DOCS_RENDER_FAILED:-docs-render}) — synthesis category '$category' is unsafe to merge as-is"
            echo "[mpr] docs-render veto recorded: '$category' held for human (${DOCS_RENDER_FAILED:-docs-render}) — NOT flipped to request-changes (gm-mk95b)" >&2
        elif [[ "${GC_MPR_DOCS_RENDER_STRICT:-0}" == "1" && ( "$DOCS_RENDER_STATUS" == "unavailable" || "$DOCS_RENDER_STATUS" == "error" ) ]]; then
            DOCS_RENDER_VETO_APPLIED="true"
            DOCS_RENDER_VETO_REASON="docs render UNVERIFIED ($DOCS_RENDER_STATUS) and GC_MPR_DOCS_RENDER_STRICT=1 — holding '$category' for human"
            echo "[mpr] docs-render strict veto: '$category' held (render unverified: $DOCS_RENDER_STATUS)" >&2
        fi
    fi
}
