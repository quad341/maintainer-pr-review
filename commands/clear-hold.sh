#!/usr/bin/env bash
# clear-hold.sh — operator/mayor clears an mpr hold: the human-hold merge-block
# (gm-nua2l) AND the architectural-significance hold (gm-5d2m3).
#
# Two kinds of hold, both cleared here:
#   - merge-block (gm-nua2l): an open human-hold on one of OUR OWN PRs.
#   - arch-hold (gm-5d2m3): an architectural-significance HARD-HOLD on ANY PR
#     (a new contract the maintainer must bless). Clearing it also removes the
#     needs-architectural-review label — i.e. "architecture reviewed, proceed."
#
# An open human-hold on one of OUR OWN PRs blocks the autonomous merge pipeline
# (escalate_to_human_hold writes a per-PR merge-block marker; the merge
# chokepoints refuse to merge while it exists — see docs/human-hold-merge-block.md).
# A hold deliberately PERSISTS across force-pushes — only an explicit operator/mayor
# clear re-enables the autonomous merge. This command is that clear: it removes the
# per-PR merge-block marker (and the standing hold-notice marker, so a genuinely new
# hold re-notifies).
#
# COMPLETING THE MERGE (gm-0yv9h). Clearing the marker alone used to strand the PR
# OPEN forever: escalate_to_human_hold also disabled GitHub-native auto-merge
# (`gh pr merge --disable-auto`), and the order-queue terminal-skips a held head —
# so after a clear NOTHING merged the PR (every bless needed a manual `gh pr merge`).
# clear-hold now finishes the job the human blessed. When the marker recorded an
# `auto-merge` verdict, the PR is OPEN + mergeable on the SAME head the verdict was
# recorded against, and the repo's policy allows auto-merge, it re-enables native
# auto-merge (mirroring publish-review.sh: immediate merge, else `--auto` so GitHub
# lands it on green). It uses the EXISTING recorded verdict — never a fresh review,
# which would re-detect the arch/M-gate and re-hold. fix-merge (and every non
# auto-merge) verdict is NOT merged: fixups must still be applied via a run-pr
# fix-merge pass first. Knob: GC_MPR_CLEAR_HOLD_AUTOMERGE=0 restores marker-only.
#
# POSTING THE REVIEW (gm-7653g, gm-1n9tq). Completing the merge used to post
# NOTHING to the PR — the prepared review (gh-review-body.md) was never published,
# so a cleared + merged PR carried no maintainer feedback (silent squash-merge,
# gastownhall/gascity#3863). clear-hold publishes the blessed review via
# publish-review --no-merge, and does so as soon as the hold is CLEARED rather than
# as the last step of the merge. Publishing is coupled to the CLEAR, not to the
# merge, so a fix-merge verdict — or a moved/conflicting head — surfaces its review
# too instead of clearing silently (gastownhall/gascity#4644). Posting still
# precedes any merge, which is what the post-merge silencer requires. Knob:
# GC_MPR_CLEAR_HOLD_PUBLISH=0 restores the marker-only behavior.
#
# RELEASING THE QUEUE (gm-nbtvc). order-review-queue.py's queue only re-picks
# a terminal, unchanged-head entry when it is a retryable FAILURE — a clear
# is neither, so a blessed PR whose head never moves stayed invisible to the
# autonomous queue forever (nothing else tells it the hold is gone). Unless
# this run just merged or armed native auto-merge (which lands the PR
# out-of-band, or is about to — re-picking in that gap could re-arm the very
# hold just cleared), clear-hold drops the PR's order-queue-state entry so
# it becomes due again, exactly as a fresh push would make it — eligible for
# the next pick, not guaranteed to BE it: first_due_pr returns the first due
# PR in (repo, tier, number) order, so other already-due PRs may sort ahead
# (gm-42792w / ga-65pwn8; the released entry's own message reflects this too).
# This does not skip any downstream gate — arch-hold re-derivation, CodeQL,
# the mergeable guard, publish policy all still run on the re-pick.
#
# CLOSING THE TRIAGE BEAD (gm-86eapw). escalate_to_human_hold's default
# (mayor) route and the skip-too-large path each file a bd tracking bead
# (label mpr-hold-triage) when they hold a PR, and stamp its id onto the
# standing hold-notice marker. Before this fix nothing ever closed that bead
# when the hold cleared while the PR stayed open -- clear-hold only ever
# touched the merge-block/arch-hold markers, never bd -- so 8 of 9 CodeQL-veto
# triage beads sat open forever even after a real clear (flagged on
# gm-vqxs0m). clear-hold now closes the matching bead at the moment
# cleared_any goes true, reading its id off the hold-notice marker before
# removing it (falling back to a label+metadata sweep if the marker predates
# the routing stamp).
#
# Note: an operator running `publish-review` directly already bypasses the
# orchestrator gate (operator authority). Use `clear-hold` to bless a held PR and
# let the autonomous merge complete from the recorded verdict; use it on a
# fix-merge/changed PR to UN-hold and let the pipeline reconsider on its next run.
#
# Exit codes:
#   0 — marker(s) cleared (or none were present — idempotent)
#   2 — usage error
#
# Usage:
#   gc maintainer-pr-review clear-hold --repo owner/repo --pr <number-or-url>
#   GC_MPR_ARTIFACT_ROOT=... gc maintainer-pr-review clear-hold --repo R --pr N

set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# order-review-queue.py resolves its state file relative to GC_CITY_ROOT,
# falling back to cwd when unset — a run from the wrong cwd would silently
# talk to an empty/wrong state file. Mirrors commands/dead-letters.sh.
if [[ -z "${GC_CITY_ROOT:-}" ]]; then
    GC_CITY_ROOT="$(cd "$PACK_DIR/../.." && pwd)"
    export GC_CITY_ROOT
fi

source "$PACK_DIR/scripts/do-not-merge-lib.sh"
# shellcheck source=../scripts/hold-notice-lib.sh
. "$PACK_DIR/scripts/hold-notice-lib.sh"

usage() { sed -n '2,25p' "$0" >&2; }

REPO_ARG=""
PR_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --repo) REPO_ARG="${2:-}"; shift 2 ;;
        --pr)   PR_ARG="${2:-}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown arg: $1" >&2; usage; exit 2 ;;
    esac
done

[[ -n "$REPO_ARG" ]] || { echo "--repo owner/repo is required" >&2; usage; exit 2; }
[[ -n "$PR_ARG" ]]   || { echo "--pr <number-or-url> is required" >&2; usage; exit 2; }

# Accept a bare number or a full PR URL for --pr (mirrors run-pr.sh).
PR_NUMBER=""
if [[ "$PR_ARG" =~ ^https?://github\.com/([^/]+)/([^/]+)/pull/([0-9]+) ]]; then
    PR_NUMBER="${BASH_REMATCH[3]}"
    # A URL carries its own repo — prefer it if --repo was a placeholder match.
    REPO_ARG="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
elif [[ "$PR_ARG" =~ ^[0-9]+$ ]]; then
    PR_NUMBER="$PR_ARG"
else
    echo "--pr must be a PR number or a full PR URL" >&2; exit 2
fi

[[ "$REPO_ARG" == */* ]] || { echo "--repo must be owner/repo" >&2; exit 2; }
OWNER="${REPO_ARG%%/*}"
REPO_NAME="${REPO_ARG#*/}"
ARTIFACT_ROOT="${GC_MPR_ARTIFACT_ROOT:-.gc/maintainer-pr-review}"

MB_MARKER="$(mpr_merge_block_path "$ARTIFACT_ROOT" "$OWNER" "$REPO_NAME" "$PR_NUMBER")"
HN_MARKER="$(mpr_hold_notice_path "$ARTIFACT_ROOT" "$OWNER" "$REPO_NAME" "$PR_NUMBER")"
AH_MARKER="$(mpr_arch_hold_path "$ARTIFACT_ROOT" "$OWNER" "$REPO_NAME" "$PR_NUMBER")"
# Source of truth for this label name: packs/arch-surfaces/arch-surfaces.toml [meta].label
ARCH_LABEL="needs-architectural-review"

cleared_any=0
MB_WAS_ACTIVE=0
AH_WAS_ACTIVE=0
MB_MERGE_COMPLETED=0
MB_VERDICT=""
MB_HEAD=""
if mpr_merge_block_active "$MB_MARKER"; then
    MB_WAS_ACTIVE=1
    # Capture the synthesis verdict + the head it was recorded against BEFORE
    # clearing — clear-hold completes the merge for an auto-merge verdict using
    # this EXISTING verdict, never a fresh review (gm-0yv9h). A merge-block marker
    # exists ONLY for OUR OWN held PRs, so MB_WAS_ACTIVE is also the our-own proof.
    MB_VERDICT="$(jq -r '.verdict // ""' "$MB_MARKER" 2>/dev/null || echo "")"
    MB_HEAD="$(jq -r '.head_sha // ""' "$MB_MARKER" 2>/dev/null || echo "")"
    if mpr_merge_block_clear "$MB_MARKER"; then
        echo "[clear-hold] cleared merge-block for $REPO_ARG#$PR_NUMBER ($MB_MARKER)"
        cleared_any=1
    else
        echo "[clear-hold] WARNING: failed to remove merge-block marker $MB_MARKER" >&2
    fi
else
    echo "[clear-hold] no active merge-block for $REPO_ARG#$PR_NUMBER (nothing to clear)"
fi

# Arch-significance hold (gm-5d2m3): clear the marker AND remove the label
# ("architecture reviewed, proceed"). Un-gated by author/kill-switch, mirroring
# the gate. The label removal is best-effort — the marker is the enforcement.
if mpr_arch_hold_active "$AH_MARKER"; then
    AH_WAS_ACTIVE=1
    # Capture what we are blessing BEFORE the marker is removed — afterwards the
    # provenance is gone.
    AH_VIA="$(jq -r '.via // ""' "$AH_MARKER" 2>/dev/null || echo "")"
    AH_SUMMARY="$(jq -r '.summary // ""' "$AH_MARKER" 2>/dev/null || echo "")"
    AH_HEAD="$(jq -r '.head_sha // ""' "$AH_MARKER" 2>/dev/null || echo "")"
    if mpr_arch_hold_clear "$AH_MARKER"; then
        echo "[clear-hold] cleared arch-significance hold for $REPO_ARG#$PR_NUMBER ($AH_MARKER)"
        cleared_any=1

        # Record the blessing durably (gm-vhy1v). Deleting the marker alone does not
        # survive the next pipeline run: the detectors re-derive the same verdict
        # from the same diff and re-arm, so a fix-merge PR can never land no matter
        # how many times a human clears it. Prefer the LIVE head over the marker's
        # recorded head — if they differ the PR has moved and the blessing should be
        # scoped to what the human is actually looking at.
        bless_head="$(gh pr view -R "$REPO_ARG" "$PR_NUMBER" --json headRefOid --jq '.headRefOid // empty' 2>/dev/null || echo "")"
        [[ -z "$bless_head" ]] && bless_head="$AH_HEAD"
        if [[ -n "$bless_head" ]]; then
            # Use the already-parsed OWNER/REPO_NAME, not REPO_ARG — REPO_ARG may be
            # a URL form, which would build a path that no reader looks at.
            BLESS_FILE="$(mpr_arch_bless_path "$ARTIFACT_ROOT" "$OWNER" "$REPO_NAME" "$PR_NUMBER")"
            if mpr_arch_bless_set "$BLESS_FILE" "$bless_head" "${GC_AGENT:-mayor}" "$AH_VIA" "$AH_SUMMARY"; then
                echo "[clear-hold] recorded a durable arch blessing at head ${bless_head:0:12} — the gate will not re-arm on this head; it expires automatically if the head moves ($BLESS_FILE)"
            else
                echo "[clear-hold] WARNING: could not record the arch blessing; the gate may re-hold this PR on the next pipeline run" >&2
            fi
        else
            echo "[clear-hold] WARNING: could not determine the head SHA — not recording a blessing (an unscoped blessing would never expire); the gate may re-hold on the next run" >&2
        fi
    else
        echo "[clear-hold] WARNING: failed to remove arch-hold marker $AH_MARKER" >&2
    fi
    gh pr edit -R "$REPO_ARG" "$PR_NUMBER" --remove-label "$ARCH_LABEL" >/dev/null 2>&1 \
        && echo "[clear-hold] removed $ARCH_LABEL label from $REPO_ARG#$PR_NUMBER" \
        || true
fi

# ---- bare human-hold, no merge-block/arch-hold marker (gm-42792w addendum) ----
# escalate_to_human_hold (commands/run-pr.sh) is the sole chokepoint every
# human-hold flows through, and it unconditionally writes a hold-notice
# marker ($HN_MARKER) for every hold. A merge-block marker is set ONLY for
# our own PRs (contributor PRs are explicitly out of scope for it — "other
# reviewers can do what they want"); an arch-hold marker is set only when the
# arch-significance gate specifically fired. A contributor PR held via
# escalate_to_human_hold's default mayor-escalation route (ambiguous-intent,
# defer-human) with no arch trigger gets NEITHER marker — only $HN_MARKER —
# so cleared_any stayed 0 for it even though mayor/operator genuinely cleared
# the hold, silently skipping close_triage_bead, the blessed-review publish,
# and release_from_order_queue below while the unconditional HN_MARKER
# removal a few lines down proceeded regardless. Symptom mayor reported while
# executing Hold Court rulings: the notice resets but nothing else happens.
#
# $HN_MARKER is removed ONLY by this script's own unconditional `rm` below —
# nothing else in the codebase ever clears it — so its mere presence here
# reliably means "a hold that has never been cleared". Gated on
# MB_WAS_ACTIVE/AH_WAS_ACTIVE both false so this never double-counts a hold
# the two marker blocks above already handled.
#
# No head-match staleness guard here, deliberately: the existing MB path
# already clears/publishes/releases unconditionally on marker presence and
# gates only the MERGE step on head-match (complete_auto_merge's own MB_HEAD
# check) — mirroring that already-accepted posture is what "exactly as the
# own-PR path does" (mayor's own fix ask) means, not new caution this layer
# doesn't otherwise apply.
if [[ "$MB_WAS_ACTIVE" != "1" && "$AH_WAS_ACTIVE" != "1" && -f "$HN_MARKER" && -r "$HN_MARKER" ]]; then
    cleared_any=1
    echo "[clear-hold] found a standing human-hold notice for $REPO_ARG#$PR_NUMBER with no merge-block/arch-hold marker (a contributor-PR hold, gm-42792w) — treating as cleared ($HN_MARKER)"
fi

# ---- close the bd triage bead this hold's escalation filed (gm-86eapw) ----
# escalate_to_human_hold's default (mayor) route and the skip-too-large path
# each file a bd tracking bead (label mpr-hold-triage) and stamp its id onto
# THIS SAME hold-notice marker via mpr_hold_notice_set_routing (see
# hold-notice-lib.sh), right after their own `bd create` succeeds. Clearing
# the merge-block/arch-hold marker above is the moment the underlying hold
# actually resolves -- before this fix nothing ever told bd, so the triage
# bead sat open forever even after a genuine clear (8 of 9 CodeQL-veto triage
# beads found orphaned this way, flagged on gm-vqxs0m). Lives HERE, not in
# the OBE sweep: obe-hold-sweep.py stays PR-resolution-scoped (it only fires
# once the PR itself resolves merged/closed upstream) -- a hold clearing
# while the PR stays OPEN is a different event that only clear-hold ever
# sees.
#
# Gated on cleared_any, mirroring post_blessed_review/release_from_order_queue
# below: a no-op invocation ("no active merge-block... nothing to clear")
# closes nothing. The reason text deliberately does NOT start with "OBE:" --
# this is a genuine mayor/operator ruling, not upstream housekeeping, and
# mayor-hold-digest.py's own OBE-exclusion filter would otherwise swallow it
# out of the weekly rulings digest.
#
# Direct-from-marker lookup first: read triage_bead_id off $HN_MARKER before
# it is removed below -- precise, no regex, no ambiguity. Only when the
# marker has none (predates the routing stamp, or bd/mail were unavailable
# when the hold was originally filed) fall back to a sweep, mirroring
# obe-hold-sweep.py's own bead_pr_ref() match order (bead metadata first,
# then title) but scoped directly to this repo#PR since clear-hold already
# knows both exactly -- no title regex needed. Closes every match the
# fallback finds: a PR can have accumulated more than one pre-fix orphan
# across repeat holds.
close_triage_bead() {
    [[ "$cleared_any" == "1" ]] || return 0

    local who reason bead_ids id
    who="${GC_AGENT:-mayor}"
    reason="Hold cleared via clear-hold by $who on $(date -u +%Y-%m-%dT%H:%M:%SZ) - $REPO_ARG#$PR_NUMBER (gm-86eapw)."

    bead_ids=""
    if [[ -f "$HN_MARKER" ]]; then
        bead_ids="$(jq -r '.triage_bead_id // empty' "$HN_MARKER" 2>/dev/null || echo "")"
    fi

    if [[ -z "$bead_ids" ]]; then
        local by_label
        by_label="$(bd list --status open --limit 0 --json --label mpr-hold-triage 2>/dev/null || echo '[]')"
        bead_ids="$(jq -r --arg repo "$REPO_ARG" --arg pr "$PR_NUMBER" '
            [ .[] | select(
                (.metadata["mpr.repo"] == $repo and .metadata["mpr.pr_number"] == $pr)
                or ((.title // "") | startswith("mpr: " + $repo + "#" + $pr + " "))
              ) | .id
            ] | .[]' <<<"$by_label" 2>/dev/null || echo "")"
    fi

    [[ -n "$bead_ids" ]] || return 0

    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        if bd close "$id" --reason "$reason" >/dev/null 2>&1; then
            echo "[clear-hold] closed triage bead $id for $REPO_ARG#$PR_NUMBER (gm-86eapw)"
        else
            echo "[clear-hold] WARNING: failed to close triage bead $id — it may still be open; close it by hand" >&2
        fi
    done <<<"$bead_ids"
    return 0
}
close_triage_bead

# Also drop the standing hold-notice marker so a genuinely new hold
# re-notifies. Runs AFTER close_triage_bead, which needs to read
# triage_bead_id off this same marker before it disappears.
if [[ -f "$HN_MARKER" ]]; then
    rm -f "$HN_MARKER" 2>/dev/null \
        && echo "[clear-hold] reset standing hold-notice for $REPO_ARG#$PR_NUMBER" \
        || echo "[clear-hold] WARNING: failed to remove hold-notice marker $HN_MARKER" >&2
fi

# ---- publish the blessed review as soon as the hold is CLEARED (gm-7653g, gm-1n9tq) ----
# clear-hold used to clear the marker and squash-merge an auto-merge verdict with
# NOTHING posted to the PR — the prepared review (gh-review-body.md) was never
# published, so the contributor + team got a silent merge with no maintainer
# feedback (observed on gastownhall/gascity#3863). gm-7653g added the post but put
# it at the END of complete_auto_merge, which coupled publishing to MERGING rather
# than to CLEARING: every non-merge exit (a fix-merge verdict, no recorded verdict,
# head moved since the hold, CONFLICTING, mergeable!=MERGEABLE) returned before it,
# leaving the PR with zero reviews. Observed on gastownhall/gascity#4644 — an
# operator-blessed fix-merge whose complete ensemble review sat on disk until a
# human posted it by hand.
#
# The rule (operator, 2026-07-26): while a PR is HELD, post nothing — surfacing a
# held judgment publicly is questionable. Once it has been CLEARED to move forward,
# THEN post the review and proceed per the verdict. So the ordering is:
#
#     clear the markers  ->  post the blessed review  ->  decide whether to merge
#
# Publishing is GATED ON THE CLEAR (cleared_any) and never unconditional: a PR
# whose hold still stands — or a clear-hold run that found nothing to clear —
# continues to post nothing. Posting still precedes any merge, which is what
# publish-review's post-merge silencer requires (it refuses to post once the PR is
# no longer OPEN); its delta-review dedup avoids a double-post when the ensemble
# already posted this head+verdict. clear-hold still performs the merge itself
# (complete_auto_merge), which now decides only whether to MERGE. Knob:
# GC_MPR_CLEAR_HOLD_PUBLISH=0 restores the marker-only (no-post) behavior.
find_latest_run_dir() {
    local pr_root="$ARTIFACT_ROOT/${OWNER}-${REPO_NAME}/pr-${PR_NUMBER}/runs"
    [[ -d "$pr_root" ]] || { echo ""; return 0; }
    # Newest dir wins (timestamps are lexically sortable).
    ls -1 "$pr_root" 2>/dev/null | sort -r | head -1 | awk -v root="$pr_root" '{print root "/" $0}'
}

# Categories publish-review can actually post from a clear. close-superseded is
# excluded deliberately: it requires --superseded-by, which a clear has no way to
# supply, and it is a close decision rather than a review to surface. skip-too-large
# is a documented upstream no-op. Anything else — including an empty verdict — is
# reported here rather than left to fail as a publish-review usage error behind a
# redirect, which would read as "the post broke" instead of "there was nothing
# postable".
verdict_is_postable() {
    case "${1:-}" in
        auto-merge|fix-merge|cherry-pick|request-changes) return 0 ;;
        *) return 1 ;;
    esac
}

# mpr_clear_hold_resolve_verdict RUN_DIR
#   Resolve the verdict a clear should publish under, from the run's decision.
#
#   THE BUG THIS FIXES (gm-5gvxd). This used to be inline:
#       jq -r '.category // .synthesis_category // ""'
#   with a comment calling .synthesis_category "only a backstop". jq's `//`
#   falls through only on null/false, and on this path .category is ALWAYS a
#   non-null string — the arch gate has just overwritten it with
#   "needs-architectural-review" (see mpr_arch_significance_hold, and
#   test-arch-significance-hold.sh's gate_category_overridden). So the backstop
#   was UNREACHABLE, the verdict always resolved to the override, and
#   verdict_is_postable rejected it.
#
#   Net effect: clearing an arch hold removed the marker and did NOTHING ELSE —
#   no blessed review posted, no merge completed — while reporting success. The
#   PR stayed open and unmerged. That is consistent with 186 open gascity PRs
#   sitting on holds, and it is why a "cleared" hold never seemed to land.
#
#   The arch gate deliberately PRESERVES the real answer, so recovering it is
#   reading the record, not guessing:
#       .arch_significance.ensemble_category  (authoritative — what the ensemble
#                                              actually decided before override)
#       .synthesis_category                   (same answer, kept independently)
#
#   Only the arch-override sentinel triggers the fallback. Any other .category
#   is a genuine decision and still wins, so this cannot promote a
#   request-changes into a merge.
mpr_clear_hold_resolve_verdict() {
    local run_dir="${1:-}" decision="${1:-}/review-decision.json" cat=""
    [[ -r "$decision" ]] || return 0
    cat="$(jq -r '.category // ""' "$decision" 2>/dev/null || echo "")"
    if [[ "$cat" == "needs-architectural-review" ]]; then
        local recovered
        recovered="$(jq -r '(.arch_significance.ensemble_category // .synthesis_category // "")' "$decision" 2>/dev/null || echo "")"
        # Nothing preserved -> keep the override rather than invent a verdict.
        [[ -n "$recovered" ]] && { printf '%s' "$recovered"; return 0; }
    fi
    printf '%s' "$cat"
}

post_blessed_review() {
    [[ "${GC_MPR_CLEAR_HOLD_PUBLISH:-1}" == "1" ]] || return 0
    local verdict="${1:-}" run_dir
    run_dir="$(find_latest_run_dir)"
    if [[ -z "$run_dir" || ! -f "$run_dir/metadata.json" ]]; then
        echo "[clear-hold] no run dir with metadata for $REPO_ARG#$PR_NUMBER — nothing to publish (the hold is cleared regardless)." >&2
        return 0
    fi
    if [[ ! -f "$run_dir/gh-review-body.md" ]]; then
        echo "[clear-hold] latest run $run_dir has no gh-review-body.md — nothing to publish (the hold is cleared regardless)." >&2
        return 0
    fi
    # An arch-hold clear on a PR that is not ours has NO merge-block marker, so
    # there is no recorded verdict to publish under — and the arch-hold path is
    # un-scoped by design (it fires on any PR, and most held PRs are external
    # contributions). Fall back to the run's own decision so those clears surface
    # their review too. See mpr_clear_hold_resolve_verdict for why this cannot
    # just read `.category`: on an arch clear, `.category` is the override.
    if [[ -z "$verdict" ]]; then
        verdict="$(mpr_clear_hold_resolve_verdict "$run_dir")"
        [[ -n "$verdict" ]] && echo "[clear-hold] no verdict recorded on a marker — using the run's decision '$verdict' ($run_dir/review-decision.json)."
    fi
    if ! verdict_is_postable "$verdict"; then
        echo "[clear-hold] verdict '${verdict:-<none>}' is not publishable from a clear — not posting (the hold is cleared regardless)." >&2
        return 0
    fi
    echo "[clear-hold] publishing the blessed review ($verdict) to $REPO_ARG#$PR_NUMBER (run: $run_dir)."
    # Invocation is overridable for tests (MPR_PUBLISH_REVIEW_CMD, word-split);
    # defaults to the pack's publish-review command.
    local pub_cmd
    if [[ -n "${MPR_PUBLISH_REVIEW_CMD:-}" ]]; then
        read -r -a pub_cmd <<< "$MPR_PUBLISH_REVIEW_CMD"
    else
        pub_cmd=(bash "$PACK_DIR/commands/publish-review.sh")
    fi
    if "${pub_cmd[@]}" --run-dir "$run_dir" --category "$verdict" --no-merge >/dev/null 2>&1; then
        echo "[clear-hold] posted the blessed review to $REPO_ARG#$PR_NUMBER."
    else
        echo "[clear-hold] WARNING: publish-review failed for $REPO_ARG#$PR_NUMBER — the review was NOT posted; the hold stays cleared and the rest of the clear proceeds (the human blessed it)." >&2
    fi
}

# The clear has happened — surface the blessed review now, independently of what
# the verdict branches below decide about merging (gm-1n9tq). Gated on cleared_any
# so a run that found nothing to clear stays silent, and placed before
# complete_auto_merge so the post still precedes any merge.
if [[ "$cleared_any" == "1" ]]; then
    post_blessed_review "$MB_VERDICT"
fi

# ---- complete the blessed merge (gm-0yv9h) ----
# clear-hold used to ONLY remove the marker; the PR then sat OPEN forever because
# escalate disabled native auto-merge and the order-queue terminal-skips a held
# head, so nothing re-enabled the merge. Finish the job the human blessed: for an
# auto-merge verdict recorded on the CURRENT head, re-enable native auto-merge
# (mirroring publish-review.sh) using the EXISTING verdict — never a fresh review,
# which would re-detect the arch/M-gate and re-hold. We deliberately do NOT reset
# the order-queue state (its only path is a FULL run-pr review, which would
# re-hold); native auto-merge lands the PR out-of-band and the queue skip is then
# the correct behavior. Scope is OUR OWN PRs by construction (a merge-block marker
# exists only for our holds). Knob: GC_MPR_CLEAR_HOLD_AUTOMERGE=0 = marker-only.
complete_auto_merge() {
    [[ "${GC_MPR_CLEAR_HOLD_AUTOMERGE:-1}" == "1" ]] || return 0
    [[ "$MB_WAS_ACTIVE" == "1" ]] || return 0

    if [[ "$MB_VERDICT" != "auto-merge" ]]; then
        if [[ -n "$MB_VERDICT" ]]; then
            echo "[clear-hold] recorded verdict is '$MB_VERDICT' (not auto-merge) — not merging; a fix-merge still needs its fixups applied via a run-pr fix-merge pass first."
        else
            echo "[clear-hold] no auto-merge verdict recorded on the marker — not merging; the autonomous pipeline will reconsider on its next run."
        fi
        return 0
    fi

    # Repo policy: only re-enable native auto-merge where the repo allows it
    # (e.g. quad341/driftpad is human-merge until promoted).
    local policy_json auto_ok merge_method
    policy_json="$(python3 "$PACK_DIR/scripts/repo-policy.py" "$REPO_ARG" 2>/dev/null || echo '{}')"
    auto_ok="$(jq -r '.auto_merge_enabled // false' <<<"$policy_json" 2>/dev/null || echo false)"
    merge_method="$(jq -r '.merge_method // "squash"' <<<"$policy_json" 2>/dev/null || echo squash)"
    if [[ "$auto_ok" != "true" ]]; then
        echo "[clear-hold] repo $REPO_ARG policy auto_merge_enabled=$auto_ok — hold cleared, leaving the merge to a human."
        return 0
    fi

    # Current PR state. Honor the verdict ONLY on the head it was recorded against:
    # a force-push since the hold changed the blessed diff, so let the queue
    # re-review the new head rather than merge a stale verdict.
    local view state mergeable cur_head title
    view="$(gh pr view -R "$REPO_ARG" "$PR_NUMBER" --json state,mergeable,headRefOid,title 2>/dev/null || echo '{}')"
    state="$(jq -r '.state // ""' <<<"$view" 2>/dev/null || echo "")"
    mergeable="$(jq -r '.mergeable // ""' <<<"$view" 2>/dev/null || echo "")"
    cur_head="$(jq -r '.headRefOid // ""' <<<"$view" 2>/dev/null || echo "")"
    title="$(jq -r '.title // ""' <<<"$view" 2>/dev/null || echo "")"

    # gm-8wm1j: a do-not-merge title outranks a cleared hold. Clearing the
    # hold says "the architectural objection is resolved" — it does not say
    # "the contributor withdrew the do-not-merge marker". Checked FIRST so no
    # later arm can reach the merge.
    if is_do_not_merge_title "$title"; then
        echo "[clear-hold] $REPO_ARG#$PR_NUMBER title marks it do-not-merge — hold cleared, but NOT merging."
        return 0
    fi

    if [[ -n "$state" && "$state" != "OPEN" ]]; then
        echo "[clear-hold] $REPO_ARG#$PR_NUMBER is $state (not OPEN) — nothing to merge."
        return 0
    fi
    if [[ -n "$MB_HEAD" && -n "$cur_head" && "$MB_HEAD" != "$cur_head" ]]; then
        echo "[clear-hold] head moved since the hold (recorded ${MB_HEAD:0:12}, now ${cur_head:0:12}) — not merging a stale verdict; the autonomous queue will re-review the new head."
        return 0
    fi
    if [[ "$mergeable" == "CONFLICTING" ]]; then
        echo "[clear-hold] $REPO_ARG#$PR_NUMBER is CONFLICTING — not merging; it needs a rebase, then the pipeline reconsiders."
        return 0
    fi
    if [[ -n "$mergeable" && "$mergeable" != "MERGEABLE" && "$mergeable" != "UNKNOWN" ]]; then
        echo "[clear-hold] $REPO_ARG#$PR_NUMBER mergeable=$mergeable — not merging."
        return 0
    fi

    # The blessed review was already posted right after the clear (gm-1n9tq). That
    # is still BEFORE this merge — what publish-review's post-merge silencer
    # requires — and no longer conditional on reaching it, so the non-merge exits
    # above surface their review too.

    # Mirror publish-review.sh: try an immediate merge; if it can't fire yet (a
    # required check still pending), fall back to GitHub-native auto-merge so it
    # lands when checks pass instead of stranding OPEN.
    # gm-2ubsph: pin to cur_head (fetched live just above, line ~489) so a push
    # landing between that read and this merge call is refused atomically
    # instead of silently merged — the line-508 comparison above is a
    # check-then-act guard on its own; --match-head-commit closes the window
    # between the check and the act itself. Guarded on non-empty: cur_head can
    # be blank if the `gh pr view` above failed (it degrades to '{}').
    local match_args=()
    [[ -n "$cur_head" ]] && match_args=(--match-head-commit "$cur_head")
    echo "[clear-hold] auto-merge verdict on a current, mergeable head — completing the merge ($merge_method) for $REPO_ARG#$PR_NUMBER."
    if gh pr merge -R "$REPO_ARG" "$PR_NUMBER" "--$merge_method" --delete-branch=false "${match_args[@]}" >/dev/null 2>&1; then
        echo "[clear-hold] merged $REPO_ARG#$PR_NUMBER."
        MB_MERGE_COMPLETED=1
    elif gh pr merge -R "$REPO_ARG" "$PR_NUMBER" --auto "--$merge_method" --delete-branch=false "${match_args[@]}" >/dev/null 2>&1; then
        echo "[clear-hold] immediate merge blocked (checks pending) — enabled GitHub native auto-merge; it lands on green."
        # Armed but not yet landed — the PR is still OPEN, so it stays a queue
        # candidate. Do NOT release the queue entry below: a re-pick before
        # GitHub's auto-merge fires would run a full fresh review and could
        # re-arm the very hold this run just cleared.
        MB_MERGE_COMPLETED=1
    else
        echo "[clear-hold] WARNING: could not merge or enable auto-merge for $REPO_ARG#$PR_NUMBER — a human may need to merge it." >&2
    fi
    return 0
}
complete_auto_merge

# ---- tell the queue a blessed, unchanged head is due again (gm-nbtvc) ----
# order-review-queue.py::first_due_pr only re-picks a terminal entry (an
# unchanged head with last_status="processed") when it happens to also be a
# retryable "failed" attempt — a clear-hold bless is neither: the PR stays
# invisible to the queue forever unless something else moves its head. The
# markers above (and, for arch-hold, the durable bless at gm-vhy1v) already
# carry the "don't re-hold the same thing" memory, so it is safe to just make
# the queue forget its cached position and let the normal run-pr path decide
# again — every downstream gate still runs.
#
# Skipped when complete_auto_merge just merged or armed native auto-merge
# (MB_MERGE_COMPLETED=1): that path already lands the PR out-of-band (or is
# about to), and a queue re-pick in the gap before it lands would risk a
# fresh review re-arming the hold this run just cleared — see the comment at
# complete_auto_merge's definition. Every OTHER outcome of a clear (arch-hold
# alone, a fix-merge/other verdict, a policy-disallowed or do-not-merge PR, a
# moved/conflicting head, or a failed merge attempt) leaves the PR exactly as
# stuck as before this fix, so it is released.
release_from_order_queue() {
    [[ "$cleared_any" == "1" ]] || return 0
    if [[ "$MB_MERGE_COMPLETED" == "1" ]]; then
        # gm-xq7y96: the two callers above (complete_auto_merge's direct-merge
        # and armed-auto-merge branches) already say what happened to the PR
        # itself, but neither says anything about the QUEUE entry — this was a
        # silent skip. State it explicitly so "was it released?" never has to
        # be inferred from the absence of a line.
        echo "[clear-hold] queue entry NOT released — merge already completed or armed native auto-merge for $REPO_ARG#$PR_NUMBER (a re-pick before it lands could re-arm the hold this run just cleared)."
        return 0
    fi
    local queue="$PACK_DIR/scripts/order-review-queue.py" out rc=0
    out="$(python3 "$queue" --release-hold "$REPO_ARG#$PR_NUMBER" 2>&1)" || rc=$?
    if [[ $rc -eq 0 ]]; then
        echo "[clear-hold] $out"
    else
        echo "[clear-hold] WARNING: could not release $REPO_ARG#$PR_NUMBER from the order-queue state (rc=$rc): $out" >&2
        echo "[clear-hold] WARNING: the PR may stay invisible to the autonomous queue until its head next changes." >&2
    fi
    return 0
}
release_from_order_queue

if [[ "$cleared_any" == "1" ]]; then
    echo "[clear-hold] done."
fi
exit 0
