#!/usr/bin/env bash
#
# hold-revalidate.sh — re-run the check that produced a hold, and clear it when
# the condition no longer holds.
#
# WHY THIS EXISTS
#
# A merge-block marker records a VERDICT but never re-checks the MEASUREMENT that
# produced it. So a hold outlives the condition it was minted for, and the only
# thing that ever clears it is a human noticing. Measured 2026-08-20: 147 live
# markers, of which 38 were CodeQL vetoes minted by a gate that has since been
# fixed, and 9 were on PRs that had already MERGED.
#
# The CodeQL case is the worked example and the reason for the whole script.
# Those 38 holds all cite the same four alerts:
#
#     GO-2026-5841 / 5932 / 6179 / 6180   severity=note   path=go.mod   2026-08-14
#
# All four are OPEN ON main. None is in any of those PRs' changed files. Under the
# gate's current default scope (net-new, ga-nlpq9q + gm-k79i1u) the veto count is
# net_new_alert_count, which is 0 for every one of them — so none of these holds
# would be minted today. They were minted when the artifact carried no in_scope /
# net_new fields at all and the veto fired on the raw open count.
#
# The gate was repaired. The verdicts it had already issued were not revisited.
# That gap is what this script closes, and it generalises past CodeQL: a hold that
# cannot re-derive its own precondition is a hold that can only be cleared by
# hand, which is how 30 mergeable PRs come to be blocked by four note-severity
# advisories on the base branch.
#
# WHAT IT WILL AND WILL NOT DECIDE
#
#   REAP      the PR is MERGED or CLOSED. The marker blocks nothing and only
#             pollutes the inventory. Removed outright.
#   CLEAR     the marker's own check, re-run now, does not fire. Only implemented
#             for CodeQL vetoes, because that check is mechanical and cheap. Uses
#             clear-hold so the blessed review still gets published.
#   KEEP      everything else, WITH THE REASON PRINTED. Architectural-significance
#             holds want a maintainer's blessing; ambiguous-needs-discussion wants
#             a judgement; push-denied means a guard rejected a fix on its merits.
#             None of those is a stale measurement and none is this script's to
#             overrule.
#
# It NEVER decides that a hold whose check still fires is wrong. It only observes
# that some holds are answers to questions that no longer have the same answer.
#
# Usage:
#   hold-revalidate.sh --repo owner/repo [--apply] [--automerge]
#
#   default is a DRY RUN: it prints the disposition and changes nothing.
#   --apply      perform the reaps and clears.
#   --automerge  let clear-hold re-enable native auto-merge on an `auto-merge`
#                verdict. OFF by default: un-holding restores the PR to the
#                pipeline, which then decides with CURRENT checks. Clearing a
#                stale block and landing the PR are different acts and a sweep
#                should only do the first.
#
# Bead: gm-iv92na's sibling class. See also gm-qc7ai (the same staleness in
# human CHANGES_REQUESTED verdicts) and gm-9hkg42 (banked fixes nobody retries).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ARTIFACT_ROOT="${GC_MPR_ARTIFACT_ROOT:-${ARTIFACT_ROOT:-.gc/maintainer-pr-review}}"

REPO=""
APPLY=false
AUTOMERGE=false
while (( $# )); do
    case "$1" in
        --repo)      REPO="${2:-}"; shift 2 ;;
        --apply)     APPLY=true; shift ;;
        --automerge) AUTOMERGE=true; shift ;;
        -h|--help)   sed -n '2,50p' "$0"; exit 0 ;;
        *) echo "hold-revalidate: unknown argument '$1'" >&2; exit 2 ;;
    esac
done
[[ -n "$REPO" ]] || { echo "hold-revalidate: --repo owner/repo is required" >&2; exit 2; }

OWNER="${REPO%%/*}"; NAME="${REPO##*/}"
ROOT="$ARTIFACT_ROOT/${OWNER}-${NAME}"
[[ -d "$ROOT" ]] || { echo "hold-revalidate: no artifacts at $ROOT" >&2; exit 2; }

reap=0; clear=0; keep=0; err=0

for marker in "$ROOT"/pr-*/merge-block.json; do
    [[ -f "$marker" ]] || continue
    pr="$(basename "$(dirname "$marker")")"; pr="${pr#pr-}"
    reason="$(jq -r '.reason // ""' "$marker" 2>/dev/null)"
    verdict="$(jq -r '.verdict // "?"' "$marker" 2>/dev/null)"
    blocked="$(jq -r '.blocked // false' "$marker" 2>/dev/null)"
    [[ "$blocked" == "true" ]] || continue

    state="$(gh pr view "$pr" --repo "$REPO" --json state -q '.state' 2>/dev/null || echo "")"
    if [[ -z "$state" ]]; then
        printf '  %-6s ERR    could not read PR state\n' "$pr"; err=$((err+1)); continue
    fi

    # --- REAP: the PR is gone, the marker is inventory noise -----------------
    if [[ "$state" != "OPEN" ]]; then
        printf '  %-6s REAP   PR is %s; marker blocks nothing\n' "$pr" "$state"
        reap=$((reap+1))
        if [[ "$APPLY" == "true" ]]; then
            rm -f "$marker" "$(dirname "$marker")/hold-notice.json"
        fi
        continue
    fi

    # --- CLEAR: re-run the check that minted this hold -----------------------
    if [[ "$reason" == CodeQL\ veto* ]]; then
        # Ask the CURRENT gate, not the recorded verdict. Scope must match
        # review-pr.sh's default so this cannot clear a hold the live gate would
        # still apply.
        scope="${GC_MPR_CODEQL_VETO_SCOPE:-net-new}"
        pc="$(bash "$PACK_DIR/scripts/codeql-precheck.sh" "$REPO" "$pr" 2>/dev/null)"
        if [[ -z "$pc" ]]; then
            printf '  %-6s KEEP   CodeQL veto — precheck unavailable, failing closed\n' "$pr"
            keep=$((keep+1)); continue
        fi
        st="$(jq -r '.status // "?"' <<<"$pc")"
        case "$scope" in
            net-new)       n="$(jq -r '.net_new_alert_count  // -1' <<<"$pc")" ;;
            changed-files) n="$(jq -r '.in_scope_alert_count // -1' <<<"$pc")" ;;
            *)             n="$(jq -r '.open_alert_count     // -1' <<<"$pc")" ;;
        esac
        open="$(jq -r '.open_alert_count // -1' <<<"$pc")"
        if [[ "$st" != "ok" || ! "$n" =~ ^[0-9]+$ ]]; then
            printf '  %-6s KEEP   CodeQL veto — status=%s count=%s, failing closed\n' "$pr" "$st" "$n"
            keep=$((keep+1)); continue
        fi
        if (( n > 0 )); then
            printf '  %-6s KEEP   CodeQL veto STILL FIRES: %s alert(s) at scope=%s\n' "$pr" "$n" "$scope"
            keep=$((keep+1)); continue
        fi
        printf '  %-6s CLEAR  CodeQL veto no longer fires (%s open on ref, %s at scope=%s) verdict=%s\n' \
            "$pr" "$open" "$n" "$scope" "$verdict"
        clear=$((clear+1))
        if [[ "$APPLY" == "true" ]]; then
            if [[ "$AUTOMERGE" == "true" ]]; then
                bash "$PACK_DIR/commands/clear-hold.sh" --repo "$REPO" --pr "$pr" >/dev/null 2>&1 \
                    || printf '  %-6s ERR    clear-hold failed\n' "$pr"
            else
                GC_MPR_CLEAR_HOLD_AUTOMERGE=0 \
                bash "$PACK_DIR/commands/clear-hold.sh" --repo "$REPO" --pr "$pr" >/dev/null 2>&1 \
                    || printf '  %-6s ERR    clear-hold failed\n' "$pr"
            fi
        fi
        continue
    fi

    # --- KEEP: not a stale measurement ---------------------------------------
    printf '  %-6s KEEP   %s\n' "$pr" "${reason%%:*}"
    keep=$((keep+1))
done

echo
printf 'reap=%d  clear=%d  keep=%d  err=%d   (%s)\n' \
    "$reap" "$clear" "$keep" "$err" \
    "$([[ "$APPLY" == "true" ]] && echo APPLIED || echo 'DRY RUN — pass --apply')"
