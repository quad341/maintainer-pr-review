#!/usr/bin/env bash
#
# hold-notice-lib.sh — single standing human-hold notice (gm-i3ou0).
#
# WHY THIS EXISTS
#   escalate_to_human_hold() is the chokepoint EVERY human-hold flows through:
#   the mechanical vetoes (CI red, CodeQL, docs-render, executor-too-large) AND
#   the two mayor-escalation triggers (ambiguous-intent, out-of-diff defer-human).
#   On each hold it (re)writes the queue-terminal artifacts AND notifies — it
#   mails mayor + files a tracking bead, and for the escalation triggers
#   mpr_escalate_to_mayor sends a rich follow-up mail too.
#
#   The order-queue re-checks parked PRs on a 30m cooldown. On every re-check of
#   a PR whose hold-state has NOT changed, the SAME mail(s) + bead were
#   re-emitted, spamming mayor/operator. Observed on OakfernStudios/OFClient
#   #1825 and #1838: the human-hold mail + the "ambiguous PR — operator
#   discussion" mail each looping ~2/cycle (mail gm-wisp-mrrqro).
#
#   This is the human-hold analog of the re-review DELTA fix (gm-h1g5y FIX #1):
#   flag a hold ONCE, then stay quiet until the hold-STATE changes (a different
#   hold reason, or the head moved) or it's resolved.
#
# WHY AN ON-DISK MARKER (not a GitHub comment, unlike FIX #1)
#   FIX #1 anchored its delta marker on a GitHub PR comment because it was
#   already POSTING a review comment — the marker rode along for free. A
#   human-hold posts NOTHING to GitHub by invariant (docs/re-review-policy.md;
#   escalate_to_human_hold never invokes publish-review): posting on a HELD
#   contributor PR is the exact over-reach that has burned the operator
#   publicly. So the standing-notice marker is anchored ON DISK in the per-PR
#   artifact dir — <artifact_root>/<owner>-<repo>/pr-<N>/hold-notice.json —
#   beside run.lock (run-lock-lib.sh) and the escalation-throttle counter
#   (run-pr.sh:mpr_escalate_to_mayor). Those already trust this cross-run
#   location to dedup mayor mail, so it survives ephemeral run dirs + queue
#   restarts exactly the way FIX #1 wanted a durable anchor to.
#
# MATCH KEY = (signature, head_sha)
#   "head_sha" is the PR's headRefOid: a new head is a new state worth one fresh
#   notice. "signature" is the STABLE identity of the hold reason:
#     - For the two registered mayor-escalation triggers the signature is the
#       reason CODE (ambiguous-needs-discussion / defer-human). The escalation
#       reason TEXT is synthesis/model-generated and is NOT byte-stable across
#       re-runs on the same head, so keying on the text would dedup nothing —
#       precisely the case the operator flagged. The CODE is stable, and "this
#       PR@head is ambiguous, operator please decide" is one notice regardless of
#       how synthesis phrases the ambiguity line that run.
#     - For mechanical holds there is no code, so the signature is the reason
#       TEXT, which IS deterministic for a given head (CodeQL veto reason, the
#       docs-render veto reason, the fixed orchestrator failure strings).
#   The caller computes the signature; this lib just compares it.
#
# FAIL-OPEN
#   Any unreadable/corrupt marker, or an empty head_sha (can't dedup safely),
#   yields EMIT. A redundant notice is harmless; a wrongly-suppressed first
#   notice is not — the same stance as FIX #1 defaulting to a full post on any
#   read failure.
#
# PURE / PORTABLE
#   Like run-lock-lib.sh / escalation-lib.sh / ambiguity-lib.sh: sourcing this
#   file produces no output and mutates no state. The ONLY side effect is the
#   explicit marker write in mpr_hold_notice_write (one file, atomic), so the
#   whole decision is unit-testable in a tmpdir by tests/test-hold-notice-dedup.sh.
#   Sourced by commands/run-pr.sh.

# mpr_hold_notice_path ARTIFACT_ROOT OWNER REPO PR
#   Print the per-PR hold-notice marker path, co-located with run.lock under
#   <artifact_root>/<owner>-<repo>/pr-<N>/. Creates the parent dir (mirrors
#   mpr_run_lock_path) so the caller can write immediately. Prints an absolute
#   path when the parent is creatable, else the path as given.
mpr_hold_notice_path() {
    local artifact_root="$1" owner="$2" repo="$3" pr="$4"
    local dir="${artifact_root}/${owner}-${repo}/pr-${pr}"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/hold-notice.json\n' "$abs"
}

# mpr_hold_notice_should_emit MARKER_FILE SIGNATURE HEAD_SHA
#   Pure read. Return 0 (EMIT) when there is no standing notice for this exact
#   (signature, head_sha): missing/unreadable/corrupt marker, an empty head_sha,
#   or a stored signature/head that differs. Return 1 (SUPPRESS) iff a readable
#   marker records the SAME signature AND the SAME non-empty head_sha.
mpr_hold_notice_should_emit() {
    local marker="$1" signature="$2" head="$3"
    # Can't dedup without a head to key on — emit.
    [[ -n "$head" ]] || return 0
    [[ -f "$marker" && -r "$marker" ]] || return 0
    local prev_sig prev_head
    # NB: declare-then-assign so `|| return 0` sees jq's exit status, not the
    # always-0 status of `local` (the classic bash masking gotcha). A parse
    # error on a corrupt marker therefore fails OPEN here.
    prev_sig="$(jq -r '.signature // empty' "$marker" 2>/dev/null)" || return 0
    prev_head="$(jq -r '.head_sha // empty' "$marker" 2>/dev/null)" || return 0
    # A valid-JSON marker missing the key fields (older/foreign file) -> emit.
    [[ -n "$prev_head" ]] || return 0
    if [[ "$prev_sig" == "$signature" && "$prev_head" == "$head" ]]; then
        return 1   # standing notice already covers this exact state -> suppress
    fi
    return 0
}

# mpr_hold_notice_write MARKER_FILE SIGNATURE HEAD_SHA REASON REASON_CODE EMITTED
#   Side-effecting (writes MARKER_FILE only, atomically). Records/refreshes the
#   standing notice for (signature, head_sha):
#     - SAME (signature, head_sha) as the existing marker: same standing state —
#       bump seen_count (+ last_seen_ts); when EMITTED=1 also bump notify_count
#       (+ last_notified_ts), so a forced re-emit (dedup knob off) keeps counts
#       honest.
#     - NEW or CHANGED state: fresh marker — first_flagged_ts=now, seen_count=1,
#       notify_count=(EMITTED?1:0).
#   REASON (the full hold reason text) and REASON_CODE are recorded for
#   human/grep diagnostics only; they are NOT part of the match key. Always
#   returns 0 (a marker-write failure must never abort the hold).
mpr_hold_notice_write() {
    local marker="$1" signature="$2" head="$3" reason="${4:-}" code="${5:-}" emitted="${6:-1}"
    [[ -n "$marker" ]] || return 0
    local now prev_sig="" prev_head="" first_ts="" notify_count=0 seen_count=0 last_notified=""
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -f "$marker" && -r "$marker" ]]; then
        prev_sig="$(jq -r '.signature // empty' "$marker" 2>/dev/null || echo "")"
        prev_head="$(jq -r '.head_sha // empty' "$marker" 2>/dev/null || echo "")"
    fi
    if [[ -n "$prev_head" && "$prev_sig" == "$signature" && "$prev_head" == "$head" ]]; then
        # Same standing state — accumulate onto the existing marker.
        first_ts="$(jq -r '.first_flagged_ts // empty' "$marker" 2>/dev/null || echo "")"
        notify_count="$(jq -r '.notify_count // 0' "$marker" 2>/dev/null || echo 0)"
        seen_count="$(jq -r '.seen_count // 0' "$marker" 2>/dev/null || echo 0)"
        last_notified="$(jq -r '.last_notified_ts // empty' "$marker" 2>/dev/null || echo "")"
    fi
    [[ "$notify_count" =~ ^[0-9]+$ ]] || notify_count=0
    [[ "$seen_count" =~ ^[0-9]+$ ]] || seen_count=0
    [[ -n "$first_ts" ]] || first_ts="$now"
    seen_count=$((seen_count + 1))
    if [[ "$emitted" == "1" ]]; then
        notify_count=$((notify_count + 1))
        last_notified="$now"
    fi

    local tmp="${marker}.tmp.$$"
    if jq -n \
        --arg signature "$signature" \
        --arg reason "$reason" \
        --arg code "$code" \
        --arg head "$head" \
        --arg first "$first_ts" \
        --arg last_notified "$last_notified" \
        --arg last_seen "$now" \
        --argjson notify_count "$notify_count" \
        --argjson seen_count "$seen_count" \
        '{
            signature: $signature,
            reason: $reason,
            reason_code: $code,
            head_sha: $head,
            first_flagged_ts: $first,
            last_notified_ts: $last_notified,
            last_seen_ts: $last_seen,
            notify_count: $notify_count,
            seen_count: $seen_count
        }' > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$marker" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
    else
        rm -f "$tmp" 2>/dev/null || true
    fi
    return 0
}

# mpr_hold_notice_first_flagged_ts MARKER_FILE SIGNATURE HEAD_SHA
#   Pure read. Print the marker's first_flagged_ts (ISO8601) iff a readable
#   marker records this EXACT (signature, head_sha) — empty otherwise
#   (missing/unreadable marker, or a stored signature/head that differs).
#   Mirrors the match-key logic in mpr_hold_notice_should_emit: a caller
#   measuring a timed window's start must use the SAME (signature, head_sha)
#   gate that dedup uses, or it could read a stale timestamp left over from an
#   unrelated prior hold reason on this PR. Callers should treat empty as "no
#   window has started yet" (i.e. this is the first flag) — NOT as epoch zero.
mpr_hold_notice_first_flagged_ts() {
    local marker="$1" signature="$2" head="$3"
    [[ -n "$marker" && -f "$marker" && -r "$marker" && -n "$head" ]] || return 0
    local prev_sig prev_head
    prev_sig="$(jq -r '.signature // empty' "$marker" 2>/dev/null)" || return 0
    prev_head="$(jq -r '.head_sha // empty' "$marker" 2>/dev/null)" || return 0
    [[ -n "$prev_head" && "$prev_sig" == "$signature" && "$prev_head" == "$head" ]] || return 0
    jq -r '.first_flagged_ts // empty' "$marker" 2>/dev/null || true
}

# mpr_hold_notice_set_routing MARKER_FILE BEAD_ID MAIL_ID
#   Side-effecting (atomic write). Stamps the triage-bead + mail ids created
#   for the CURRENT standing notice onto the marker (gm-n5tp9p piece 1/2), so a
#   reader — the OBE sweep — can resolve "which bead/mail does this hold's
#   mayor escalation correspond to" straight off the marker instead of
#   re-deriving it from a title search. Call AFTER mpr_hold_notice_write, once
#   the caller actually has the ids (bd create / gc mail send happen after the
#   write). Filters the existing marker in place (rather than reconstructing it
#   field-by-field like mpr_hold_notice_write does) so every other field —
#   signature, head_sha, counts, timestamps — passes through untouched with no
#   risk of drifting from that function's shape.
#   A missing/unreadable marker or an empty BEAD_ID is a no-op: nothing to
#   stamp onto, or nothing worth recording (bd create failing is not this
#   function's problem to paper over). Always returns 0 — a stamp failure must
#   never abort the hold.
mpr_hold_notice_set_routing() {
    local marker="$1" bead_id="${2:-}" mail_id="${3:-}"
    [[ -n "$marker" && -f "$marker" && -r "$marker" && -n "$bead_id" ]] || return 0
    local tmp="${marker}.tmp.$$"
    if jq --arg bead "$bead_id" --arg mail "$mail_id" \
        '.triage_bead_id = $bead | .triage_mail_id = $mail' \
        "$marker" > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$marker" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
    else
        rm -f "$tmp" 2>/dev/null || true
    fi
    return 0
}

# mpr_hold_notice_contributor_path ARTIFACT_ROOT OWNER REPO PR
#   Print the per-PR CONTRIBUTOR-facing hold-notice marker path, co-located
#   with hold-notice.json under <artifact_root>/<owner>-<repo>/pr-<N>/. A
#   SEPARATE FILE, not a second signature written into hold-notice.json
#   (gm-nms1uh): mpr_hold_notice_write stores one flat (signature, head_sha)
#   state per file, and a changed signature resets it (see
#   test-hold-notice-dedup.sh's new_signature_emits) — so two independent
#   audiences sharing one file would each reset the other's dedup on every
#   run, reintroducing the mayor-mail-spam bug gm-djqght fixed. Mirrors
#   mpr_merge_block_path's shape, which established this same "separate file,
#   same directory" pattern for the merge-block marker.
mpr_hold_notice_contributor_path() {
    local artifact_root="$1" owner="$2" repo="$3" pr="$4"
    local dir="${artifact_root}/${owner}-${repo}/pr-${pr}"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/hold-notice-contributor.json\n' "$abs"
}

# ============================================================================
# merge-block marker (gm-nua2l) — an open human-hold on one of OUR OWN PRs must
# BLOCK merge, not just notify.
#
# WHY THIS IS SEPARATE FROM hold-notice.json
#   hold-notice.json is a NOTICE-dedup record (write-every-hold, keyed by
#   signature+head, never cleared). The merge-block marker is a GATE with an
#   explicit lifecycle: SET when escalate_to_human_hold fires on one of OUR PRs,
#   CHECKED at the autonomous merge chokepoints (attempt_merge_with_ci_gate /
#   merge_after_fix_with_docs_revalidation), and CLEARED only by operator/mayor
#   (`gc maintainer-pr-review clear-hold`). Mixing the two would entangle the
#   dedup semantics with the gate and break test-hold-notice-dedup.sh.
#
# SCOPE BY CONSTRUCTION
#   The marker is written ONLY for our-own PRs (escalate gates the _set on
#   is_our_own_pr). So the gate is just "does the marker exist" — no gh call, and
#   contributor PRs never have one, so their merge is never blocked (operator:
#   "from us; other reviewers can do what they want"). It persists across head
#   changes (a force-push does NOT clear a hold — only an operator/mayor clear
#   does), which is the whole safety property: once flagged, a mere re-push can't
#   silently re-enable the autonomous merge.
#
# PURE / PORTABLE: same contract as the notice helpers — sourcing produces no
# output; the only side effects are the explicit _set (atomic write) and _clear
# (rm). Unit-tested in a tmpdir by tests/test-human-hold-blocks-merge.sh.

# mpr_merge_block_path ARTIFACT_ROOT OWNER REPO PR
#   Print the per-PR merge-block marker path, co-located with hold-notice.json
#   under <artifact_root>/<owner>-<repo>/pr-<N>/. Creates the parent dir.
mpr_merge_block_path() {
    local artifact_root="$1" owner="$2" repo="$3" pr="$4"
    local dir="${artifact_root}/${owner}-${repo}/pr-${pr}"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/merge-block.json\n' "$abs"
}

# mpr_merge_block_active MARKER_FILE
#   Pure read. Return 0 (BLOCKED) iff a readable marker file exists. Return 1
#   (not blocked) otherwise. Existence ⟹ ours+held (markers are written only for
#   our-own holds), so callers need no gh call.
mpr_merge_block_active() {
    local marker="$1"
    [[ -n "$marker" && -f "$marker" && -r "$marker" ]]
}

# mpr_merge_block_set MARKER_FILE HEAD_SHA REASON REASON_CODE [VERDICT]
#   Side-effecting (atomic write). Records/refreshes the block. Preserves an
#   existing first_blocked_ts so the marker shows how long the PR has been held.
#   Always returns 0 (a marker-write failure must never abort the hold).
#
#   VERDICT (gm-0yv9h) is the synthesis category in play when the hold fired
#   (auto-merge | fix-merge | cherry-pick | request-changes | close-superseded).
#   It is recorded so `clear-hold` can COMPLETE the blessed merge from the
#   EXISTING verdict instead of re-running run-pr (which would re-detect the
#   arch/M-gate and re-hold). An empty VERDICT arg PRESERVES any verdict already
#   on the marker, so a secondary/older _set on the same head can't wipe it; a
#   pre-gm-0yv9h marker simply has verdict="" (clear-hold then declines to merge,
#   the safe default).
#
#   origin_reason/origin_code (gm-givwkh) capture REASON/CODE only the FIRST
#   time this hold-lineage's marker is set, then never change again, unlike
#   reason/reason_code which always reflect the latest call. A re-assertion (a
#   merge attempt while the marker is already active) reads origin_reason back
#   to quote the TRUE original cause inline instead of restating the block's
#   own existence as its own justification — deriving from plain `reason`
#   instead would let each re-assertion's own derived text feed the next one
#   and compound without bound. A marker written before this field existed has
#   no origin_reason yet, so it adopts whatever `reason`/`reason_code` already
#   held the first time it is re-set under this version.
mpr_merge_block_set() {
    local marker="$1" head="${2:-}" reason="${3:-}" code="${4:-}" verdict="${5:-}"
    [[ -n "$marker" ]] || return 0
    local now first_ts="" prev_verdict="" prev_origin_reason="" prev_origin_code=""
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -f "$marker" && -r "$marker" ]]; then
        first_ts="$(jq -r '.first_blocked_ts // empty' "$marker" 2>/dev/null || echo "")"
        prev_verdict="$(jq -r '.verdict // empty' "$marker" 2>/dev/null || echo "")"
        prev_origin_reason="$(jq -r '.origin_reason // .reason // empty' "$marker" 2>/dev/null || echo "")"
        prev_origin_code="$(jq -r '.origin_code // .reason_code // empty' "$marker" 2>/dev/null || echo "")"
    fi
    [[ -n "$first_ts" ]] || first_ts="$now"
    [[ -n "$verdict" ]] || verdict="$prev_verdict"
    local origin_reason="$prev_origin_reason" origin_code="$prev_origin_code"
    [[ -n "$origin_reason" ]] || origin_reason="$reason"
    [[ -n "$origin_code" ]] || origin_code="$code"
    local tmp="${marker}.tmp.$$"
    if jq -n \
        --arg head "$head" --arg reason "$reason" --arg code "$code" \
        --arg verdict "$verdict" \
        --arg origin_reason "$origin_reason" --arg origin_code "$origin_code" \
        --arg first "$first_ts" --arg last "$now" \
        '{
            blocked: true,
            head_sha: $head,
            reason: $reason,
            reason_code: $code,
            verdict: $verdict,
            origin_reason: $origin_reason,
            origin_code: $origin_code,
            first_blocked_ts: $first,
            last_blocked_ts: $last
        }' > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$marker" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
    else
        rm -f "$tmp" 2>/dev/null || true
    fi
    return 0
}

# mpr_merge_block_origin_reason MARKER_FILE
#   Pure read. Print the marker's origin_reason (the TRUE original cause, set
#   once and preserved across every later _set) — empty if the marker is
#   missing, unreadable, or predates this field. See mpr_merge_block_set.
mpr_merge_block_origin_reason() {
    local marker="$1"
    [[ -n "$marker" && -f "$marker" && -r "$marker" ]] || return 0
    jq -r '.origin_reason // empty' "$marker" 2>/dev/null || true
}

# mpr_merge_block_origin_code MARKER_FILE
#   Pure read. Companion to mpr_merge_block_origin_reason: the original cause's
#   machine-readable code, if one was recorded.
mpr_merge_block_origin_code() {
    local marker="$1"
    [[ -n "$marker" && -f "$marker" && -r "$marker" ]] || return 0
    jq -r '.origin_code // empty' "$marker" 2>/dev/null || true
}

# mpr_merge_block_clear MARKER_FILE
#   Side-effecting. Remove the marker (operator/mayor clear). Idempotent — a
#   missing marker is success. Returns 0 iff no marker remains.
mpr_merge_block_clear() {
    local marker="$1"
    [[ -n "$marker" ]] || return 0
    rm -f "$marker" 2>/dev/null || true
    [[ ! -e "$marker" ]]
}

# ============================================================================
# arch-hold marker (gm-5d2m3) — an architecturally-significant PR is HARD-HELD
# for human review, UN-OVERRIDABLE by the review ensemble.
#
# WHY THIS IS SEPARATE FROM merge-block.json
#   merge-block (gm-nua2l) is scoped to OUR OWN held PRs and is gated behind the
#   GC_MPR_HOLD_BLOCKS_MERGE kill-switch — it is a courtesy block on our own
#   pipeline. The arch-hold is a DIFFERENT contract:
#     - ANY author (contributor PRs included — gascity#3055 was a contributor PR).
#     - NO kill-switch. Architectural significance is the operator's
#       un-overridable axis (gm-5d2m3); a flag that disables it would re-open the
#       #3055 hole. It is governed only by which metrics are enabled in
#       arch-surfaces.toml.
#     - Set when apply_arch_significance_gate fires (detector hit, a standing
#       arch-hold marker, or the needs-architectural-review label), CHECKED at the
#       action gate (so a later ensemble agreeing on auto-merge can't override it)
#       and at the merge chokepoints (belt-and-suspenders), and CLEARED only by an
#       operator/mayor `gc maintainer-pr-review clear-hold` ("architecture
#       reviewed, proceed").
#   It persists across head changes: once a PR is flagged significant, a mere
#   re-push (or a later cycle whose diff no longer carries the signal) cannot
#   silently re-enable the merge — only an explicit human clear does. That
#   persistence is the un-overridable property.
#
# PURE / PORTABLE: same contract as the markers above — sourcing produces no
# output; the only side effects are the explicit _set (atomic write) and _clear
# (rm). Unit-tested in a tmpdir by tests/test-arch-significance-hold.sh.

# mpr_arch_hold_path ARTIFACT_ROOT OWNER REPO PR
#   Print the per-PR arch-hold marker path, co-located with the other per-PR
#   markers under <artifact_root>/<owner>-<repo>/pr-<N>/. Creates the parent dir.
mpr_arch_hold_path() {
    local artifact_root="$1" owner="$2" repo="$3" pr="$4"
    local dir="${artifact_root}/${owner}-${repo}/pr-${pr}"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/arch-hold.json\n' "$abs"
}

# mpr_arch_hold_active MARKER_FILE
#   Pure read. Return 0 (HELD) iff a readable marker file exists, else 1.
mpr_arch_hold_active() {
    local marker="$1"
    [[ -n "$marker" && -f "$marker" && -r "$marker" ]]
}

# mpr_arch_gate_version
#   Pure read (gm-ehl3j Finding A). Print a short content hash of the GATE LOGIC —
#   arch-hold-lib.sh, which owns mpr_arch_scope_hold_reason and
#   mpr_arch_significance_hold. Stamped into every marker by mpr_arch_hold_set so
#   mpr_arch_hold_skip_ensemble can tell "held by the CURRENT gate" from "held by a
#   gate we have since fixed". Hashing the file (rather than a hand-bumped constant)
#   is deliberate: it makes every future gate change self-propagating instead of
#   depending on someone remembering to bump a number. Prints empty when the file or
#   a hasher is unavailable — callers must treat empty as "cannot prove unchanged".
mpr_arch_gate_version() {
    local lib="${MPR_ARCH_GATE_LIB:-}"
    if [[ -z "$lib" ]]; then
        lib="$(dirname "${BASH_SOURCE[0]}")/arch-hold-lib.sh"
    fi
    [[ -f "$lib" && -r "$lib" ]] || return 0
    local h=""
    if command -v sha256sum >/dev/null 2>&1; then
        h="$(sha256sum "$lib" 2>/dev/null | cut -d' ' -f1)"
    elif command -v shasum >/dev/null 2>&1; then
        h="$(shasum -a 256 "$lib" 2>/dev/null | cut -d' ' -f1)"
    fi
    [[ -n "$h" ]] || return 0
    printf '%s' "${h:0:16}"
}

# mpr_arch_hold_set MARKER_FILE HEAD_SHA SUMMARY METRIC_IDS_CSV
#   Side-effecting (atomic write). Records/refreshes the arch-hold. Preserves an
#   existing first_held_ts so the marker shows how long the PR has been held, and
#   stamps the gate version that produced this hold (gm-ehl3j Finding A).
#   Always returns 0 (a marker-write failure must never abort the hold).
mpr_arch_hold_set() {
    local marker="$1" head="${2:-}" summary="${3:-}" metrics="${4:-}"
    [[ -n "$marker" ]] || return 0
    local now first_ts="" gate_ver
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    gate_ver="$(mpr_arch_gate_version)"
    if [[ -f "$marker" && -r "$marker" ]]; then
        first_ts="$(jq -r '.first_held_ts // empty' "$marker" 2>/dev/null || echo "")"
    fi
    [[ -n "$first_ts" ]] || first_ts="$now"
    local tmp="${marker}.tmp.$$"
    if jq -n \
        --arg head "$head" --arg summary "$summary" --arg metrics "$metrics" \
        --arg first "$first_ts" --arg last "$now" --arg gate "$gate_ver" \
        '{
            arch_hold: true,
            head_sha: $head,
            summary: $summary,
            metric_ids: ($metrics | split(",") | map(select(. != ""))),
            gate_version: $gate,
            first_held_ts: $first,
            last_held_ts: $last
        }' > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$marker" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
    else
        rm -f "$tmp" 2>/dev/null || true
    fi
    return 0
}

# mpr_arch_hold_summary MARKER_FILE
#   Pure read. Print the marker's summary (the held cause). Unlike
#   mpr_merge_block_origin_reason, this needs no freeze-on-first-write: unlike
#   merge-block's plain .reason (which a re-assertion could self-referentially
#   overwrite with its own derived text), arch-hold's summary is never
#   fabricated from the hold's own existence — mpr_arch_significance_hold's
#   standing-marker branch reads it back unchanged, and every other branch
#   derives it freshly and honestly from the actual detector signal. A plain
#   latest-value read is therefore always the true original cause. Empty if
#   the marker is missing, unreadable, or predates this field (gm-3yl88u).
mpr_arch_hold_summary() {
    local marker="$1"
    [[ -n "$marker" && -f "$marker" && -r "$marker" ]] || return 0
    jq -r '.summary // empty' "$marker" 2>/dev/null || true
}

# mpr_arch_hold_metric_ids MARKER_FILE
#   Pure read. Companion to mpr_arch_hold_summary: the held metric IDs, joined
#   with commas (mirrors mpr_arch_hold_set's own CSV input format). Empty if
#   the marker is missing, unreadable, or has no metric_ids (gm-3yl88u).
mpr_arch_hold_metric_ids() {
    local marker="$1"
    [[ -n "$marker" && -f "$marker" && -r "$marker" ]] || return 0
    jq -r '(.metric_ids // []) | join(",")' "$marker" 2>/dev/null || true
}

# mpr_arch_hold_clear MARKER_FILE
#   Side-effecting. Remove the marker (operator/mayor clear). Idempotent — a
#   missing marker is success. Returns 0 iff no marker remains.
mpr_arch_hold_clear() {
    local marker="$1"
    [[ -n "$marker" ]] || return 0
    rm -f "$marker" 2>/dev/null || true
    [[ ! -e "$marker" ]]
}

# ---- DURABLE BLESSING (gm-vhy1v) --------------------------------------------
# Clearing an arch hold used to be expressed ONLY as deletion of arch-hold.json.
# Nothing recorded that a human had blessed the PR, so the next pipeline run
# re-derived the same conclusion from the same diff and re-held it. For an
# auto-merge verdict that was survivable — clear-hold completes the merge from
# the recorded verdict without a fresh review. For a fix-merge verdict it was a
# closed loop: clear-hold cannot merge a fix-merge, the fixups need a run-pr
# pass, and that pass re-armed the gate. gascity#4682 went round it twice with an
# operator blessing on record and could not land (2026-07-27).
#
# The blessing is deliberately keyed to HEAD_SHA and nothing else. A new head is
# new code and MUST face the gate again — otherwise one bless would disarm the
# critical-path gate for that PR forever, which is a far worse failure than the
# loop it fixes. This preserves the "no wipe tool" property: the ensemble still
# cannot bless itself; only a human clear-hold writes one of these.

# mpr_arch_bless_path ARTIFACT_ROOT OWNER REPO PR
#   Print the per-PR arch-bless record path, co-located with the other per-PR
#   markers. Creates the parent dir. Mirrors mpr_arch_hold_path.
mpr_arch_bless_path() {
    local artifact_root="$1" owner="$2" repo="$3" pr="$4"
    local dir="${artifact_root}/${owner}-${repo}/pr-${pr}"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/arch-bless.json\n' "$abs"
}

# mpr_arch_bless_set BLESS_FILE HEAD_SHA BY VIA SUMMARY
#   Side-effecting. Record that a human blessed this PR at HEAD_SHA. Idempotent —
#   re-blessing the same head just refreshes the record. An empty HEAD_SHA is
#   refused: a blessing that cannot be scoped to a head would never expire.
mpr_arch_bless_set() {
    local bless="$1" head_sha="$2" by="${3:-unknown}" via="${4:-}" summary="${5:-}"
    [[ -n "$bless" && -n "$head_sha" ]] || return 1
    jq -n --arg h "$head_sha" --arg b "$by" --arg v "$via" --arg s "$summary" \
          --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
       '{blessed:true, head_sha:$h, by:$b, via:$v, summary:$s, blessed_at:$t}' \
       >"$bless" 2>/dev/null || return 1
    [[ -s "$bless" ]]
}

# mpr_arch_bless_active BLESS_FILE LIVE_HEAD_SHA
#   Pure read. Return 0 (BLESSED — do not re-arm the arch hold) iff a readable
#   bless record exists AND its head_sha equals LIVE_HEAD_SHA. Any head movement
#   makes it inactive, so the gate re-applies to new code.
mpr_arch_bless_active() {
    local bless="$1" live="$2" recorded=""
    [[ -n "$bless" && -f "$bless" && -r "$bless" && -n "$live" ]] || return 1
    recorded="$(jq -r '.head_sha // empty' "$bless" 2>/dev/null || echo "")"
    [[ -n "$recorded" && "$recorded" == "$live" ]]
}

# mpr_arch_hold_skip_ensemble MARKER_FILE LIVE_HEAD_SHA
#   Pure read (gm-zgdcz). Return 0 (SKIP the expensive review ensemble) iff a
#   standing arch-hold marker is active AND its recorded head_sha == LIVE_HEAD_SHA
#   — i.e. the PR has NOT changed since it was held, so a fresh qwen+opus+codex+
#   synthesis pass would only re-derive a verdict the un-overridable marker
#   overrides at the action gate anyway (OakfernStudios/OFClient#1943 burned 8
#   full ensembles in ~27h on one unchanged head this way). Return 1 (do the real
#   review) when there is NO active marker, the head MOVED (a new head deserves a
#   fresh look — the action-step gate re-holds via the same marker), or
#   LIVE_HEAD_SHA is empty (can't prove the PR is unchanged -> fail toward review).
#   The caller (run-pr.sh) re-affirms the hold and reuses the prior run dir on skip.
#
#   MARKER CLASS + GATE VERSION (gm-ehl3j Finding A, reconciling gm-tiinr).
#   An unchanged head is necessary but NOT sufficient, and the reason differs by
#   which metric held the PR:
#
#     A HUMAN-GATED metric (see scripts/arch-hold-classes.env; M3 today, and M1
#       until gm-zodvo) — a hold explicitly not overridable by the ensemble.
#       Re-running it genuinely cannot change the outcome, so the skip is sound
#       unconditionally. This is gm-tiinr's quota saving, preserved intact.
#
#     Everything else (scope metrics) — NOT human-gated, so a fixed gate CAN change
#       the outcome. Skipping on an unchanged head would mean a gate fix is
#       structurally unable to reach the idle PRs that most need it — they re-affirm
#       the stale verdict forever and only ever re-derive when the CONTRIBUTOR
#       happens to push. Skip only while the gate that produced the hold is the gate
#       we still run; on any mismatch, fall through to a real review.
#
#       DO NOT read this as "M4 holds when the ensemble calls the change
#       fundamental" — that was bd7aaf600's ensemble-INFORMED M4 and it has been
#       false since 729de2d6f (gm-bs7lq), which released the class outright. In the
#       gate we run today M4 CANNOT HOLD AT ALL: fundamental, behavior-preserving
#       and n/a all PROCEED through the same arm of mpr_arch_scope_scrutiny, and the
#       only non-proceed outcome is RE-RUN, on an absent/unrecognised
#       critical_path_change or a degraded ensemble. The skip rule above is
#       unchanged by that — if anything it matters more, since a stale M4 marker now
#       pins a PR the current gate would let through. (gm-w3e9h burned an
#       investigation on the stale claim; it is called out here so the next reader
#       doesn't.)
#
#   Note what this deliberately does NOT do: it never deletes a marker to force a
#   re-look. Re-evaluation happens by running the ensemble and letting the gate decide
#   again — so there is no code path here that drops a hold without review. Markers
#   written before this change carry no gate_version, so the M4-only ones re-derive on
#   their next run automatically; that is the one-shot migration, and it costs a real
#   ensemble run per PR by construction rather than by choice.
# mpr_arch_hold_binding MARKER_FILE
#   Pure read (gm-ehl3j Finding D). Return 0 when this marker STILL BINDS on its
#   own — i.e. it may be re-affirmed without re-deriving the decision — and 1 when
#   it must be re-derived through the ensemble before it can hold again.
#
#   This is the single home of the marker-class rule. It has TWO consumers that
#   must never disagree:
#     - mpr_arch_hold_skip_ensemble (run-pr.sh's "can we skip the whole review?")
#     - layer (a) of mpr_arch_significance_hold (the gate's "is there a standing
#       marker?")
#   They were originally independent, and that is precisely how Finding A shipped
#   broken: versioning the SKIP made a stale M4 marker re-run the ensemble, but
#   layer (a) still read the same marker through the version-blind
#   mpr_arch_hold_active and re-held from it anyway. The PR therefore paid for a
#   full ensemble run and got the stale verdict back, with the fixed gate never
#   consulted — inert AND expensive. One predicate, two callers, so a future
#   change cannot re-open that gap on one side only.
#
#   A HUMAN-GATED metric present -> BINDS. Not ensemble-overridable, so re-running
#                     genuinely cannot change it (gm-tiinr's quota saving).
#   Otherwise, or an unrecorded class (fails toward review) -> binds ONLY while the
#                     stamped gate_version equals the gate we run. bd7aaf600 made
#                     M4 ensemble-informed, so a fixed gate CAN change the answer.
#   Unreadable version on either side -> does NOT bind (cannot prove unchanged).
#
#   WHICH IDS ARE HUMAN-GATED is NOT hardcoded here (gm-3ktt7). It was, as the
#   negation `any metric != "M4"`, and that form was silently wrong the moment a
#   ruling changed a metric's class: when gm-zodvo removed the M1 hold, `!= "M4"`
#   still classified all ~24 M1 markers as human-gated, so they could never
#   re-derive and would each have needed clearing by hand. The rule now lives
#   POSITIVELY in scripts/arch-hold-classes.env, shared with the python side
#   (order-review-queue.py arch_hold_stale), so the two cannot drift.
mpr_arch_hold_binding() {
    local marker="$1" gated stamped current m
    mpr_arch_hold_active "$marker" || return 1

    # Shared class rule. The fallback must match the file's current value: an
    # unreadable file degrades to today's behaviour, never to "nothing is
    # human-gated" (which would re-derive every marker in the fleet at once).
    local classes_file="${MPR_ARCH_CLASSES_FILE:-$(dirname "${BASH_SOURCE[0]}")/arch-hold-classes.env}"
    local MPR_ARCH_HUMAN_GATED_METRICS="M3"
    # shellcheck source=./arch-hold-classes.env
    [[ -f "$classes_file" && -r "$classes_file" ]] && . "$classes_file"

    # Any human-gated metric on the marker means it binds unconditionally.
    for m in $MPR_ARCH_HUMAN_GATED_METRICS; do
        gated="$(jq -r --arg m "$m" '[(.metric_ids // [])[] | select(. == $m)] | length' "$marker" 2>/dev/null || echo 0)"
        [[ "$gated" =~ ^[0-9]+$ ]] || gated=0
        [[ "$gated" -gt 0 ]] && return 0
    done

    # Ensemble-informed (or an unrecorded class — fail toward re-review): the hold
    # may only be re-affirmed by the same gate that made it.
    current="$(mpr_arch_gate_version)"
    stamped="$(jq -r '.gate_version // empty' "$marker" 2>/dev/null || echo "")"
    [[ -n "$current" && -n "$stamped" && "$current" == "$stamped" ]]
}

mpr_arch_hold_skip_ensemble() {
    local marker="$1" live="${2:-}" prev
    [[ -n "$live" ]] || return 1
    mpr_arch_hold_active "$marker" || return 1
    prev="$(jq -r '.head_sha // empty' "$marker" 2>/dev/null || echo "")"
    [[ -n "$prev" && "$prev" == "$live" ]] || return 1
    # An unchanged head is necessary but not sufficient — the marker must also
    # still bind. See mpr_arch_hold_binding for the class rule.
    mpr_arch_hold_binding "$marker"
}

# ============================================================================
# executor-death marker (gm-x6r19t) — capture WHY run_fix_executor died so a
# human-hold has something to weigh in on.
#
# WHY THIS EXISTS
#   Every fix-executor death used to fall through to
#   escalate_to_human_hold "executor failed and deep-review could not produce
#   a recovery plan" with zero diagnostics attached: no exit code, no phase, no
#   stderr. Two banked cases (PR #4812, #5122) were both fine PRs where the
#   only fix was a bare re-run — the operator had nothing to weigh in on but
#   "try again", and the process had in fact retried nothing on its own.
#   run_fix_executor now retries once automatically on an infra-shaped death
#   (see the wrapper in run-pr.sh) and records EVERY attempt here — including
#   the one that succeeded on retry, so a hold that still fires after both
#   attempts fail shows the full sequence, not just the last gasp.
#
# ONE MARKER PER (PR, HEAD): each attempt is upserted into an `attempts`
# array keyed by attempt number, so attempt 1's record survives attempt 2's
# write. A new head_sha resets the array (a fix-executor death on an OLD head
# is not relevant to a fresh run on a new commit).
#
# PURE / PORTABLE: same contract as every marker above — sourcing is a no-op;
# the only side effect is the explicit atomic write in mpr_fx_death_record.

# mpr_fx_death_path ARTIFACT_ROOT OWNER REPO PR
#   Print the per-PR executor-death marker path, co-located with the other
#   per-PR markers under <artifact_root>/<owner>-<repo>/pr-<N>/. Creates the
#   parent dir.
mpr_fx_death_path() {
    local artifact_root="$1" owner="$2" repo="$3" pr="$4"
    local dir="${artifact_root}/${owner}-${repo}/pr-${pr}"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/executor-death.json\n' "$abs"
}

# mpr_fx_death_record MARKER_FILE HEAD_SHA ATTEMPT PHASE STATUS CLASS STDERR_TAIL
#   Side-effecting (atomic write). Upsert one attempt-keyed entry into the
#   marker's `attempts` array. A different HEAD_SHA than what's stored resets
#   the array to just this entry (stale attempts from an old commit are noise,
#   not history). Always returns 0 (a marker-write failure must never abort
#   the hold path). STDERR_TAIL should already be pre-truncated by the caller
#   (a handful of lines) — this function does not clip it further.
mpr_fx_death_record() {
    local marker="$1" head="${2:-}" attempt="${3:-1}" phase="${4:-}" \
          status="${5:-}" class="${6:-}" stderr_tail="${7:-}"
    [[ -n "$marker" ]] || return 0
    local now prev_head="" prev_attempts="[]"
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -f "$marker" && -r "$marker" ]]; then
        prev_head="$(jq -r '.head_sha // empty' "$marker" 2>/dev/null || echo "")"
        if [[ -n "$prev_head" && "$prev_head" == "$head" ]]; then
            prev_attempts="$(jq -c '.attempts // []' "$marker" 2>/dev/null || echo "[]")"
        fi
    fi
    local tmp="${marker}.tmp.$$"
    if jq -n \
        --argjson prev "$prev_attempts" \
        --argjson attempt "$attempt" \
        --arg phase "$phase" --arg status "$status" --arg class "$class" \
        --arg stderr_tail "$stderr_tail" --arg head "$head" \
        --arg last "$now" \
        '{
            head_sha: $head,
            last_updated_ts: $last,
            attempts: (
                ([$prev[] | select(.attempt != $attempt)])
                + [{attempt:$attempt, phase:$phase, status:$status,
                    class:$class, stderr_tail:$stderr_tail, ts:$last}]
                | sort_by(.attempt)
            )
        }' > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$marker" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
    else
        rm -f "$tmp" 2>/dev/null || true
    fi
    return 0
}

# mpr_fx_death_summary MARKER_FILE
#   Pure read. Print a human-readable "Executor death diagnostics" block
#   (one line per recorded attempt) for embedding in the human-hold bead body,
#   or print nothing when there's no marker / no attempts recorded — callers
#   should skip the whole section on empty output rather than print a
#   header with no rows under it.
mpr_fx_death_summary() {
    local marker="$1"
    [[ -n "$marker" && -f "$marker" && -r "$marker" ]] || return 0
    local n
    n="$(jq -r '(.attempts // []) | length' "$marker" 2>/dev/null || echo 0)"
    [[ "$n" =~ ^[0-9]+$ && "$n" -gt 0 ]] || return 0
    echo "Executor death diagnostics (gm-x6r19t):"
    echo
    jq -r '.attempts[] | "  attempt \(.attempt): phase=\(.phase) status=\(.status) class=\(.class)" + (if (.stderr_tail // "") != "" then "\n    stderr: \(.stderr_tail)" else "" end)' \
        "$marker" 2>/dev/null
    return 0
}

# ============================================================================
# fixup-pending marker (gm-qgc5yg) — a PUBLISHED fix-merge/cherry-pick review
# that promised a fix but has no pushed commit yet must be tracked PAST the
# run that published it, so a later, unrelated sweep can notice the promise
# went stale and alarm.
#
# WHY THIS IS SEPARATE FROM merge-block.json / hold-notice.json
#   Those two are about a hold on merging (an operator/mayor decision, or an
#   architectural gate). This marker is about an outstanding PROMISE — "the
#   review said fix-merge/cherry-pick, but no commit has landed yet" — with
#   no blocking semantics of its own. gm-dfvz4j's fix_pending() gate already
#   stops publish-review.sh from claiming ready-to-merge THAT run; this marker
#   is what lets a run days later (fixup-stale-alarm.py) notice the same PR is
#   STILL in that state and nobody ever came back to it (gastownhall/gascity
#   #5010 sat 11 days with nothing noticing).
#
# EPISODE IDENTITY IS (PR, head_sha), NOT JUST PR — UNLIKE merge-block
#   merge-block persists across head changes on purpose (a force-push must
#   not silently clear an operator hold). This marker does the OPPOSITE on
#   purpose: a new head_sha means the OLD promised fixup target is gone and a
#   fresh promise has taken its place, so first_flagged_ts/alarmed_at reset.
#   That reset is also what makes "re-arm after clearing" free — see
#   mpr_fixup_pending_set.
#
# SCOPE BY CONSTRUCTION
#   Written only from the fix-merge/cherry-pick arm of publish-review.sh, only
#   when fix_pending() is true; cleared unconditionally otherwise (mirrors the
#   gm-8pbn9s clear-then-reset idiom already used twice in that file). repo
#   and pr_number are stored as explicit fields rather than recovered by
#   parsing the <owner>-<repo> directory name, which is ambiguous when either
#   name itself contains a hyphen.
#
# NO _active GETTER
#   Nothing gates a merge decision on this marker (unlike merge-block), so no
#   bash caller needs to ask "is this active" — a bare `[[ -f "$marker" ]]`
#   suffices wherever a test needs to check existence. fixup-stale-alarm.py
#   reads/writes the JSON directly (same cross-language convention
#   order-review-queue.py already uses for arch-hold.json), so the only bash
#   API surface this needs is _path / _set / _clear.
#
# PURE / PORTABLE: same contract as the other marker helpers — sourcing
# produces no output; the only side effects are the explicit _set (atomic
# write) and _clear (rm). Unit-tested in a tmpdir by
# tests/test-fixup-pending-marker.sh.

# mpr_fixup_pending_path ARTIFACT_ROOT OWNER REPO PR
#   Print the per-PR fixup-pending marker path, co-located with the other
#   per-PR markers under <artifact_root>/<owner>-<repo>/pr-<N>/. Creates the
#   parent dir.
mpr_fixup_pending_path() {
    local artifact_root="$1" owner="$2" repo="$3" pr="$4"
    local dir="${artifact_root}/${owner}-${repo}/pr-${pr}"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/fixup-pending.json\n' "$abs"
}

# mpr_fixup_pending_set MARKER_FILE HEAD_SHA CATEGORY REPO_FULL PR_NUMBER
#   Side-effecting (atomic write). Records/refreshes the outstanding-fixup
#   marker. If the marker already exists AND its head_sha equals HEAD_SHA,
#   this is the SAME outstanding promise being re-observed: first_flagged_ts
#   and alarmed_at are preserved, only last_seen_ts advances. If head_sha
#   differs (or there is no prior marker), this is a NEW episode:
#   first_flagged_ts resets to now and alarmed_at resets to "" — see the
#   file-header note on why episode identity is (PR, head_sha). Always
#   returns 0 (a marker-write failure must never abort the publish).
mpr_fixup_pending_set() {
    local marker="$1" head="${2:-}" category="${3:-}" repo_full="${4:-}" \
          pr_number="${5:-}"
    [[ -n "$marker" ]] || return 0
    local now first_ts="" alarmed_at="" prev_head=""
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -f "$marker" && -r "$marker" ]]; then
        prev_head="$(jq -r '.head_sha // empty' "$marker" 2>/dev/null || echo "")"
        if [[ -n "$prev_head" && "$prev_head" == "$head" ]]; then
            first_ts="$(jq -r '.first_flagged_ts // empty' "$marker" 2>/dev/null || echo "")"
            alarmed_at="$(jq -r '.alarmed_at // empty' "$marker" 2>/dev/null || echo "")"
        fi
    fi
    [[ -n "$first_ts" ]] || first_ts="$now"
    local tmp="${marker}.tmp.$$"
    if jq -n \
        --arg repo "$repo_full" --arg pr "$pr_number" --arg head "$head" \
        --arg category "$category" --arg first "$first_ts" --arg last "$now" \
        --arg alarmed "$alarmed_at" \
        '{
            pending: true,
            repo: $repo,
            pr_number: $pr,
            head_sha: $head,
            category: $category,
            first_flagged_ts: $first,
            last_seen_ts: $last,
            alarmed_at: $alarmed
        }' > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$marker" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
    else
        rm -f "$tmp" 2>/dev/null || true
    fi
    return 0
}

# mpr_fixup_pending_clear MARKER_FILE
#   Side-effecting. Remove the marker — called unconditionally whenever
#   publish-review.sh reaches a non-(fix-merge/cherry-pick-with-fix_pending)
#   outcome, and by fixup-stale-alarm.py once it independently confirms the
#   fix landed or the PR closed/merged. Idempotent — a missing marker is
#   success. Returns 0 iff no marker remains.
mpr_fixup_pending_clear() {
    local marker="$1"
    [[ -n "$marker" ]] || return 0
    rm -f "$marker" 2>/dev/null || true
    [[ ! -e "$marker" ]]
}
