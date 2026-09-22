#!/usr/bin/env bash
#
# arch-hold-lib.sh — architectural-significance HARD-HOLD gate (gm-5d2m3).
#
# WHY THIS EXISTS
#   The mpr review ensemble measures code CORRECTNESS. It has no concept of
#   architectural SIGNIFICANCE — whether a change introduces a NEW CONTRACT the
#   maintainer must bless (a new CLI/route surface). gascity#3055 added a
#   `gc.model` metadata contract; the code was clean, so the ensemble auto-merged
#   it — unreviewed architecture. Significance and correctness are independent
#   axes; the ensemble only measures one. This gate adds the other, as a SEPARATE,
#   UN-OVERRIDABLE axis.
#
# WHAT THE OPERATOR RULINGS OF 2026-07-29 CHANGED (gm-zodvo, gm-bs7lq; implemented
# in gm-3ktt7). READ THIS BEFORE TRUSTING ANYTHING ABOVE. This gate was holding
# ~120 open PRs, and both rulings found it was measuring the wrong thing:
#
#   gm-zodvo — a new gc.<field> is NOT a hold. "there is no answer for who we
#     don't check and there is no one who is not allowed. good changes are going
#     to be approved from anyone." So the #3055 lesson does NOT license an
#     authorship gate on metadata fields. M1 is now a SCOPE metric and cannot
#     hold. (24 PRs, 12 mergeable, were held on this alone.)
#
#   gm-bs7lq — touching a critical path is NOT a hold. "dropping M4 and just
#     judging this is fair. maybe be a little more careful, but that's all." M4
#     was already scope-role; now the scope path itself cannot hold either. (96
#     PRs, 52 mergeable.)
#
#   WHAT IS LEFT. The hold axis still exists, but only for M3 (a new CLI/route
#   contract surface), the operator's own needs-architectural-review label, and a
#   standing marker from one of those. Everything else routes to ordinary review.
#   The one thing a scope metric still buys is a RE-RUN when the ensemble is
#   degraded or never answered — "grounds to re-run, not to ship" — which is a
#   third gate outcome, not a hold. See mpr_arch_scope_scrutiny and outcome 2 of
#   mpr_arch_significance_hold.
#
#   NOT RULED ON: M3. It holds for the very reason gm-zodvo dissolved for M1 —
#   "a new contract only the maintainer may bless" — so it is the obvious next
#   domino, but no ruling names it and it is not the implementer's to remove.
#
# THE UN-OVERRIDABLE PROPERTY (three independent layers)
#   1. DETERMINISTIC, ENSEMBLE-INDEPENDENT: the decision comes from the pure
#      detector (packs/arch-surfaces/arch_surfaces.py) run over the diff at action
#      time — NOT from review-decision.json.category. So an ensemble verdict of
#      auto-merge cannot suppress the hold (test: ensemble=auto-merge + arch-signal
#      -> still held).
#   2. PERSISTENT MARKER: a hit writes arch-hold.json (hold-notice-lib.sh
#      mpr_arch_hold_*). Every later cycle re-checks the marker FIRST, so a later
#      cycle whose ensemble agrees on auto-merge (the #3055 failure mode) re-holds
#      regardless. The marker survives force-pushes; only an operator/mayor
#      `clear-hold` removes it.
#   3. NO KILL-SWITCH: unlike the gm-nua2l our-own merge-block, there is no env
#      flag to disable this. It is governed only by which metrics are enabled in
#      arch-surfaces.toml. (A disable-flag would re-open the #3055 hole.)
#
# SCOPE: ANY author (contributor PRs included — #3055 was a contributor PR),
#   unlike the our-own-only merge-block.
#
# TWO DETECTION LAYERS (operator 2026-06-08, "both layers"). The gate holds on the
#   OR of: (a) a standing marker, (b) the needs-architectural-review label, (c) the
#   DETERMINISTIC detector above (the un-overridable backstop, now M3-only), and
#   (d) the ensemble SEMANTIC layer — a .escalation_topic_flag that mayor's
#   intake/synthesis sets when any ensemble agent flags a topic no regex can catch
#   (e.g. M2 "only to support a 3rd-party pack"). (d)'s PRODUCER is mayor's; this
#   gate is the CONSUMER that ORs it in. An absent flag is a safe no-op, so the two
#   layers ship independently. (d) has since been downgraded to a soft one-per-head
#   FYI (gm-4l3z6) and no longer holds.
#
#   Interleaved with those, and NOT hold layers: (c2)/(c4), the scope path — it can
#   only proceed or ask for a re-run — and (c3), stale-marker resolution.
#
# PLACEMENT: run-pr.sh calls mpr_arch_significance_hold as the FIRST action gate —
#   before deps/CI/rebase — so we never touch a held PR's branch (mirrors the
#   defer-human placement) and the hold precedes every other disposition.
#
# RELEASE VALVE: `gc maintainer-pr-review clear-hold` drops the marker AND removes
#   the needs-architectural-review label ("architecture reviewed, proceed").
#
# Sourced by commands/run-pr.sh (after hold-notice-lib.sh, whose marker helpers
# this uses). Depends on escalate_to_human_hold (run-pr.sh) at call time. Pure on
# source. Unit-tested by tests/test-arch-significance-hold.sh.

# mpr_arch_surfaces_dir — resolve the shared arch-surfaces pack dir. Ladder, most
# specific first, robust to source-tree vs materialized layouts:
#   $GC_ARCH_SURFACES_DIR  ->  sibling packs/arch-surfaces  ->  $GC_CITY_ROOT/packs/arch-surfaces
# Prints the dir on success (it contains arch_surfaces.py); returns 1 if none found.
mpr_arch_surfaces_dir() {
    if [[ -n "${GC_ARCH_SURFACES_DIR:-}" && -f "${GC_ARCH_SURFACES_DIR}/arch_surfaces.py" ]]; then
        printf '%s\n' "$GC_ARCH_SURFACES_DIR"; return 0
    fi
    local sib=""
    if [[ -n "${PACK_DIR:-}" ]]; then
        sib="$(cd "$PACK_DIR/../arch-surfaces" 2>/dev/null && pwd || echo "")"
        if [[ -n "$sib" && -f "$sib/arch_surfaces.py" ]]; then printf '%s\n' "$sib"; return 0; fi
    fi
    local cr="${GC_CITY_ROOT:-$PWD}/packs/arch-surfaces"
    if [[ -f "$cr/arch_surfaces.py" ]]; then printf '%s\n' "$cr"; return 0; fi
    return 1
}

# mpr_arch_detect RUN_DIR REPO_FULL — run the deterministic detector over the run
# dir's diff.patch + files.txt for REPO_FULL; echo the verdict JSON on stdout.
# Returns non-zero (and echoes nothing) when the pack can't be found or python
# errors — the caller treats absent/false as "no detector signal".
mpr_arch_detect() {
    local run_dir="$1" repo="$2" dir
    dir="$(mpr_arch_surfaces_dir)" || return 1
    local args=(classify --repo "$repo" --config "$dir/arch-surfaces.toml")
    [[ -f "$run_dir/diff.patch" ]] && args+=(--diff "$run_dir/diff.patch")
    [[ -f "$run_dir/files.txt" ]] && args+=(--paths "$run_dir/files.txt")
    # M1 registry mode (gm-wtob0): review-pr.sh extracts the registered gc.<field>
    # keys from the registry file (keys.go) at the PR base and head into these two
    # files. Passing --head-gc-fields switches M1 from the noisy diff-token scan to
    # the precise net-new set-diff (head - base). Absent (older run dirs, repos with
    # no registry) => M1 stays in legacy diff-token mode.
    [[ -f "$run_dir/base-gc-fields.txt" ]] && args+=(--base-gc-fields "$run_dir/base-gc-fields.txt")
    [[ -f "$run_dir/head-gc-fields.txt" ]] && args+=(--head-gc-fields "$run_dir/head-gc-fields.txt")
    python3 "$dir/arch_surfaces.py" "${args[@]}" 2>/dev/null || return 1
}

# mpr_decision_ran_ensemble RUN_DIR — did a review ensemble actually RUN for this
# decision? (gm-z7bfq.) Returns 0 when it did, 1 for a terminal PRE-ENSEMBLE yield.
#
#   WHY THIS EXISTS. mpr_arch_scope_scrutiny treats an empty critical_path_change
#   as "the ensemble did not answer the question it was asked", and prescribes a
#   re-run — asking again. That is right when a model was asked and went silent.
#   It is WRONG, and unbounded, when the question was never put to anyone: the
#   re-run replays the identical path and produces the identical non-answer, up to
#   MPR_QUEUE_MAX_FAIL_ATTEMPTS, and then dead-letters. Nothing about the second
#   attempt differs from the first, because the absence is STRUCTURAL.
#
#   review-pr.sh has terminal categories it emits BEFORE any model runs:
#     defer-human     — an unresolved out-of-diff fact; yielded to a human at
#                       deliberately zero model spend (review-pr.sh, `status:
#                       "deferred"`).
#     skip-too-large  — the diff exceeded the GitHub diff API ceiling or came back
#                       empty; there was nothing to review.
#     intake-only     — the GC_MPR_INTAKE_ONLY=1 stub written for a stack member.
#                       Normally stack-review.sh overwrites `category` with the
#                       stack sub-verdict, so seeing this value here means that
#                       patch never landed.
#   None of these can carry a critical_path_change, and no number of retries will
#   conjure one.
#
#   MEASURED, not assumed (2558 runs on disk, 2026-08-03): every live "absent"
#   critical_path_change was one of these terminal yields or a stack member — and
#   ZERO were a synthesis that ran and dropped the section. The retry arm was
#   therefore firing only on runs it could never fix.
#
#   THIS IS NOT A MERGE BYPASS. It cannot make anything land: each of these
#   categories has its own terminal handler in run-pr.sh that holds, escalates, or
#   stops, and letting the gate fall through is what allows that handler to be
#   REACHED. For defer-human specifically the ordering was actively harmful — the
#   arch gate runs at run-pr.sh's first action gate, ~90 lines ahead of the
#   defer-human handler, so exiting 69 there skipped the escalation entirely and
#   the operator got a generic queue dead-letter hours later instead of the
#   out-of-diff dossier the yield exists to produce.
#
#   Pure read, no side effects.
mpr_decision_ran_ensemble() {
    # Named decision_cat, not cat: `local cat` would shadow the cat(1) builtin
    # lookup for the rest of this function and for anything it calls.
    local decision="$1/review-decision.json" decision_cat
    decision_cat="$(jq -r '(.category // "") | ascii_downcase' "$decision" 2>/dev/null || echo "")"
    decision_cat="$(printf '%s' "$decision_cat" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "$decision_cat" in
        defer-human|skip-too-large|intake-only) return 1 ;;
        *) return 0 ;;
    esac
}

# mpr_arch_scope_scrutiny RUN_DIR — the CRITICAL-PATH EXTRA-SCRUTINY decision
# (gm-21ld6, rewritten for the gm-bs7lq ruling in gm-3ktt7).
#
#   THIS FUNCTION CANNOT HOLD. It replaced mpr_arch_scope_hold_reason, whose two
#   axes (fundamental / ship-line conflict) the operator ruled out on 2026-07-29:
#
#       "your proposal about dropping M4 and just judging this is fair. maybe be
#        a little more careful, but that's all"
#
#   96 PRs (52 mergeable) were held on M4, and the measurement showed the backlog
#   did not decompose into per-surface rulings — the best possible 14 rulings
#   freed only 23 of 92, because a PR is freed only when EVERY surface it touches
#   is ruled and 60 of 92 touch two or more. So the class was released whole: a
#   scope hit means ordinary review, judged on merits + tests like anything else.
#
#   WHAT SURVIVES is the caveat, and only the part of it that is mechanical. "Be
#   a little more careful" buys exactly one guarantee at this gate — that the
#   judgement we merge on is a REAL judgement:
#
#     RE-RUN (return 0, prints the reason) when the ensemble cannot be trusted:
#       - ensemble_state == "degraded": at least one intake head failed. Named
#         directly by the ruling — "a degraded ensemble is grounds to re-run, not
#         to ship". Precedent: #4670 carried a clean verdict off an ensemble where
#         BOTH qwen and codex had failed.
#       - critical_path_change absent, or set to a value the producer never emits.
#         The ensemble did not answer the question it was asked. That is a GAP,
#         not a judgement — there is nothing to defer to — and the honest response
#         to a gap is to ask again, NOT to hold the PR on a human who has no
#         decision to review. (This is also what finally empties the `absent`
#         bucket honestly rather than parking it: see gm-z7bfq, which chases why
#         the producer drops the section in the first place.)
#
#     PROCEED (return 1, prints nothing) otherwise — ordinary review:
#       - fundamental: PROCEEDS. This is the ruling's substance. It used to be
#         "the real signal" and the single largest source of the 96.
#       - behavior-preserving / n/a: PROCEED, as before. Both are AFFIRMATIVE
#         ensemble answers, n/a being its canonical reply for a diff with no
#         production behaviour to classify (docs, tests, fixtures).
#       - reviewer verdicts conflicting across the ship line: PROCEEDS. Synthesis
#         exists to reconcile disagreeing reviewers into one category, and
#         run-pr acts on that category; this axis was the gate second-guessing
#         synthesis, which "judge it like any other PR" removes. Disagreement is
#         an input to the ensemble, not a verdict about it.
#
#   RE-RUN IS NOT A SOFTENED HOLD. The caller turns it into a retryable run-pr
#   failure, so the queue re-runs it under exponential backoff and dead-letters
#   it to mayor after MPR_QUEUE_MAX_FAIL_ATTEMPTS attempts. It never merges on a
#   degraded ensemble, it never parks the PR on a human who cannot act, and it is
#   bounded. See the caller in mpr_arch_significance_hold.
#
#   A missing/unreadable review-decision.json yields cpc="" => RE-RUN, which is
#   the right default: no decision file means no decision.
#
#   AN ABSENT ensemble_state IS TREATED AS NOT-DEGRADED, deliberately, even though
#   this function otherwise fails toward re-running. review-pr.sh writes
#   ensemble_state and critical_path_change in the SAME jq call, so a decision file
#   carrying one but not the other is not a state the producer can reach — the only
#   realistic source of a missing ensemble_state is a run dir predating that field.
#   Failing toward re-run on it would buy no safety (cpc still has to be present and
#   valid) and would re-run every legacy run dir once, for nothing.
#
#   Pure read, no side effects.
mpr_arch_scope_scrutiny() {
    local decision="$1/review-decision.json"
    local cpc ens
    cpc="$(jq -r '(.critical_path_change // "") | ascii_downcase' "$decision" 2>/dev/null || echo "")"
    cpc="$(printf '%s' "$cpc" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    ens="$(jq -r '(.ensemble_state // "") | ascii_downcase' "$decision" 2>/dev/null || echo "")"
    ens="$(printf '%s' "$ens" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    # A failed intake head first: it explains an absent/odd cpc as well, and it is
    # the reason the ruling names, so it should be the reason we print.
    if [[ "$ens" == "degraded" ]]; then
        printf '%s' "the review ensemble was DEGRADED (ensemble_state=degraded — at least one intake head failed), and a critical-path change may not be merged on a thin ensemble"
        return 0
    fi

    case "$cpc" in
        behavior-preserving|n/a|fundamental)
            return 1 ;;
        "")
            printf '%s' "the ensemble recorded NO critical_path_change judgement (field absent) — the question was never answered, so there is no judgement to merge a critical-path change on"
            return 0 ;;
        *)
            printf '%s' "the ensemble recorded an unrecognised critical_path_change value '${cpc}' — not an answer the producer emits, so it cannot be read as a judgement"
            return 0 ;;
    esac
}

# mpr_arch_significance_hold — THE GATE. THREE outcomes (the third added by
# gm-3ktt7), so callers MUST switch on the exit status rather than test it as a
# boolean — a plain `if mpr_arch_significance_hold; then` silently treats a
# required re-run as "no signal, ship it":
#
#   0  HELD.     A hold-role signal fired. The caller does `echo "$RUN_DIR"; exit 0`.
#   1  PROCEED.  No arch signal (or only soft ones). The caller continues the
#                normal pipeline and acts on the ensemble's verdict.
#   2  RE-RUN.   A high-scrutiny surface was touched AND the ensemble is not
#                trustworthy for it — degraded, or it recorded no
#                critical_path_change judgement at all. NOT a hold: no marker is
#                written, no label is added, nothing is posted, and the PR is not
#                parked on a human. The caller must abandon this run with a
#                RETRYABLE failure so the queue re-runs the review later under
#                backoff. The reason is printed on stdout for the caller to log.
#
# WHY RE-RUN IS A SEPARATE OUTCOME AND NOT A HOLD. Operator ruling gm-bs7lq
# released the M4 class from holding, with the caveat that a degraded ensemble is
# "grounds to re-run, not to ship". Those are the only two things it can be: we
# may not merge a critical-path change on a thin or missing judgement, and we may
# not hold it either, because a hold parks it on a human who has no decision to
# review and no way to fix a model outage. Re-running is the only honest response,
# and the queue's existing attempt_count/backoff/dead-letter machinery makes it
# bounded rather than a loop.
#
# Consumes run-scoped globals already set by run-pr.sh: RUN_DIR, REPO_FULL,
# PR_NUMBER, ARTIFACT_ROOT (defaulted). Side effects ONLY on a hold (outcome 0):
# writes the arch-hold marker, best-effort adds the needs-architectural-review
# label, records provenance into review-decision.json, and calls
# escalate_to_human_hold (terminal human-hold artifacts + mayor notice). Outcome 2
# has NO side effects at all — deliberately, so a re-run leaves no residue that a
# later cycle could mistake for a decision.
mpr_arch_significance_hold() {
    local owner repo_name head_sha marker label="needs-architectural-review"
    local hit="false" via="" summary="" metrics="" verdict orig_cat
    local label_add_failed="false" label_err
    local topic="" notice_sig="" notice_marker=""
    local scope_detail="" scope_reason="" stale_marker="false" scope_rerun="false"
    owner="${REPO_FULL%%/*}"; repo_name="${REPO_FULL#*/}"
    head_sha="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
    marker="$(mpr_arch_hold_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$owner" "$repo_name" "$PR_NUMBER")"

    # (a0) DURABLE HUMAN BLESSING (gm-vhy1v). Checked BEFORE every detector layer,
    #      because the thing being suppressed is the re-derivation itself. A human
    #      ran clear-hold on this PR and it has not moved since; re-running the same
    #      detectors over the same diff can only reach the same conclusion and
    #      re-hold, which is the loop gascity#4682 demonstrated twice with an
    #      operator blessing on record. Clearing alone could never end it: on a
    #      fix-merge verdict clear-hold does not merge, so the fixups need a run-pr
    #      pass, and that pass re-armed this gate.
    #
    #      Scoped strictly to head_sha — a new head is new code and faces the gate
    #      again. That bound is what keeps this from being a permanent per-PR
    #      disarm. The ensemble still cannot bless itself; only a human clear-hold
    #      writes the record, so the "un-overridable by the review ensemble"
    #      property is intact.
    local bless_file=""
    bless_file="$(mpr_arch_bless_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$owner" "$repo_name" "$PR_NUMBER")"
    if [[ -n "$head_sha" ]] && mpr_arch_bless_active "$bless_file" "$head_sha"; then
        echo "[run-pr] gm-vhy1v: ${REPO_FULL}#${PR_NUMBER} — arch gate SUPPRESSED by a human blessing recorded at this head ($(jq -r '.by // "unknown"' "$bless_file" 2>/dev/null || echo unknown), $(jq -r '.blessed_at // "?"' "$bless_file" 2>/dev/null || echo '?')). Not re-arming. The blessing expires automatically if the head moves." >&2
        return 1
    fi

    # (a1) NON-SHIP VERDICT (gm-5gvxd). An arch-hold is a MERGE gate: its whole
    #      purpose is "do not let this land without a human blessing". When the
    #      ensemble has already decided the PR is not landing, there is nothing to
    #      gate, and the hold only parks the PR on a human who cannot act on it —
    #      the contributor has to change code first. Operator 2026-07-28: "For
    #      those holds that are wrong (request changes, superseded) why is this
    #      waiting for human intervention? ... We should be moving things forward
    #      and posting/acting on it." 15 open gascity PRs were parked this way.
    #
    #      Placed BEFORE (a) deliberately: a standing marker from a prior cycle
    #      would otherwise re-hold before this layer is ever consulted, which is
    #      exactly how these PRs stayed parked across cycles.
    #
    #      NOT A BYPASS, on three counts:
    #        - It cannot let anything MERGE. It only applies where the verdict is
    #          already "do not merge"; every ship verdict falls through to the
    #          normal gate untouched.
    #        - defer-human is excluded. That verdict is literally "ask a human",
    #          so honoring it IS acting on the ensemble.
    #        - Any existing marker is left in place. The arch signal is still
    #          true, merely not yet actionable; dropping it here would lose the
    #          hold for the fixed head, which is when it actually matters. The
    #          detector is per-head, so a corrected PR returning as a ship verdict
    #          re-arms this gate normally.
    #
    #      Surfaced once per (PR, head) through the same dedup'd notice machinery
    #      the soft escalation-topic path uses, so declining to hold is visible
    #      rather than silent.
    local nonship_verdict=""
    nonship_verdict="$(jq -r '(.synthesis_category // .category // "") | ascii_downcase' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    case "$nonship_verdict" in
        request-changes|close-superseded)
            notice_sig="arch-hold-skipped-nonship"
            notice_marker="$(mpr_hold_notice_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$owner" "$repo_name" "$PR_NUMBER")"
            if mpr_hold_notice_should_emit "$notice_marker" "$notice_sig" "$head_sha"; then
                gc mail send mayor "[mpr] FYI (soft): arch gate declined on ${REPO_FULL}#${PR_NUMBER} — verdict is ${nonship_verdict}" \
                    "NOT a hold — surfacing once per head. The arch signal fired, but the ensemble verdict is '${nonship_verdict}', so this PR is not merging and a merge gate has nothing to gate. Posting the review and acting on the verdict instead of parking it on a human (gm-5gvxd). Any existing arch-hold marker is left in place: if a corrected head comes back with a ship verdict, the gate re-arms normally. Run dir: ${RUN_DIR}." >/dev/null 2>&1 || true
                mpr_hold_notice_write "$notice_marker" "$notice_sig" "$head_sha" "arch gate declined: non-ship verdict ${nonship_verdict}" "arch-hold-skipped-nonship" 1
            fi
            echo "[run-pr] gm-5gvxd: ${REPO_FULL}#${PR_NUMBER} — arch signal present, but the ensemble verdict is '${nonship_verdict}' (non-ship), so there is nothing for a merge gate to hold. Acting on the verdict; marker left intact so the gate re-arms on a shippable head." >&2
            return 1
            ;;
    esac

    # (a) standing marker from a prior cycle — un-overridable ACROSS cycles, but
    #     only while it STILL BINDS (gm-ehl3j Finding D). mpr_arch_hold_binding is
    #     the shared class rule: an M1/M3 human-gated marker binds unconditionally;
    #     an M4-only marker binds only while the gate that stamped it is the gate we
    #     run. Re-holding from a superseded M4 marker here is what made Finding A
    #     inert — the run-pr skip correctly fell through to a real ensemble run, and
    #     then THIS layer handed back the stale verdict anyway, so the fixed gate was
    #     never consulted. When it does not bind we fall through to (c)/(c2) and the
    #     CURRENT gate decides; the hold stands unless that gate clears it.
    if mpr_arch_hold_active "$marker"; then
        if mpr_arch_hold_binding "$marker"; then
            hit="true"; via="standing-marker"
            summary="$(jq -r '.summary // ""' "$marker" 2>/dev/null || echo "")"
            metrics="$(jq -r '(.metric_ids // []) | join(",")' "$marker" 2>/dev/null || echo "")"
        else
            stale_marker="true"
            echo "[run-pr] gm-ehl3j: ${REPO_FULL}#${PR_NUMBER} has an arch-hold marker stamped by a superseded gate (marker gate_version='$(jq -r '.gate_version // "<none>"' "$marker" 2>/dev/null || echo "<none>")', current='$(mpr_arch_gate_version)'); NOT re-holding from it — re-deriving through the current gate." >&2
        fi
    fi

    # (b) operator manual push: the needs-architectural-review label is on the PR.
    if [[ "$hit" != "true" ]] \
       && jq -e --arg L "$label" '((.labels // []) | map(.name) | index($L)) != null' \
            "$RUN_DIR/metadata.json" >/dev/null 2>&1; then
        hit="true"; via="operator-label"; summary="operator applied the ${label} label"
    fi

    # (c) the deterministic detector over the diff / changed paths / repo.
    if [[ "$hit" != "true" ]]; then
        verdict="$(mpr_arch_detect "$RUN_DIR" "$REPO_FULL" 2>/dev/null || echo "")"
        if [[ -n "$verdict" && "$(jq -r '.hit // false' <<<"$verdict" 2>/dev/null || echo false)" == "true" ]]; then
            hit="true"; via="detector"
            summary="$(jq -r '.summary // ""' <<<"$verdict" 2>/dev/null || echo "")"
            metrics="$(jq -r '(.metric_ids // []) | join(",")' <<<"$verdict" 2>/dev/null || echo "")"
        fi
    fi

    # (c2) CRITICAL-PATH EXTRA SCRUTINY (gm-21ld6, rewritten for the gm-bs7lq
    #      ruling in gm-3ktt7). A scope-role metric matched: the PR touched a
    #      high-scrutiny surface — M4 a high-blast-radius core path, or M1 a
    #      net-new gc.<field> (M1 became scope-role under gm-zodvo).
    #
    #      THIS LAYER CAN NO LONGER HOLD. The operator released the class whole:
    #      "dropping M4 and just judging this is fair. maybe be a little more
    #      careful, but that's all". A scope hit therefore sends the PR to ordinary
    #      review on its merits + tests. The single mechanical thing "more careful"
    #      buys is that the judgement be a REAL one, so the only other outcome is a
    #      RE-RUN — not a hold, and explicitly not a ship. See
    #      mpr_arch_scope_scrutiny for the two triggers.
    #
    #      The re-run outcome is only RECORDED here; it is applied in (c4) below,
    #      after (c3) and before (d). It must not pre-empt a real M1/M3 hold, and
    #      it must not be skippable by layer (d)'s early return.
    #
    #      Only reached when (a)/(b)/(c) did not already hold, so `verdict` still
    #      holds the detector JSON from (c) (it is "" when a prior layer
    #      short-circuited (c) — then the length check is skipped).
    if [[ "$hit" != "true" && -n "$verdict" ]] \
       && [[ "$(jq -r '(.scopes // []) | length' <<<"$verdict" 2>/dev/null || echo 0)" -gt 0 ]]; then
        scope_detail="$(jq -r '(.scopes // []) | map("\(.metric_id) \(.name) (\(.evidence | join(", ")))") | join("; ")' <<<"$verdict" 2>/dev/null || echo "")"
        if ! mpr_decision_ran_ensemble "$RUN_DIR"; then
            # gm-z7bfq: a terminal PRE-ENSEMBLE yield. No ensemble was asked, so
            # there is no silence to interpret and nothing a re-run could change.
            # Fall through so this decision reaches its OWN handler in run-pr.sh
            # — which is the whole point: for defer-human that handler is the
            # escalation that hands the operator the out-of-diff dossier, and it
            # sits BEHIND this gate.
            echo "[run-pr] gm-z7bfq: ${REPO_FULL}#${PR_NUMBER} touched a high-scrutiny surface [${scope_detail:-core path}], but the decision is a terminal pre-ensemble yield (category=$(jq -r '.category // "?"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo '?')) — no ensemble was ever asked the critical-path question, so re-running would replay the same path to the same non-answer. NOT re-running and NOT holding; letting this decision reach its own terminal handler." >&2
        elif scope_reason="$(mpr_arch_scope_scrutiny "$RUN_DIR")"; then
            scope_rerun="true"
        else
            echo "[run-pr] gm-bs7lq: ${REPO_FULL}#${PR_NUMBER} touched a high-scrutiny surface [${scope_detail:-core path}] and the ensemble returned a real judgement — NOT holding. Ordinary review on merits + tests, at the elevated (green-CI) bar. No arch-hold marker." >&2
        fi
    fi

    # (c3) STALE-MARKER RESOLUTION (gm-ehl3j Finding D). We reach here having
    #      ignored a superseded M4 marker in (a) and re-derived through (c)/(c2)
    #      with the CURRENT gate. If the gate still holds, the marker is re-stamped
    #      below with today's gate_version and the PR drains out of the re-derive
    #      population. If it does NOT hold, the stale marker must be REMOVED: the
    #      current gate has affirmatively decided this PR is not held, and leaving
    #      the marker would (1) re-hold the PR on the very next cycle through layer
    #      (a) and (2) keep it permanently stale, so the queue's re-derive tier
    #      would re-run the ensemble on it forever. Placed BEFORE (d) so the soft
    #      escalation-topic early-return cannot skip it.
    #
    #      This is the only code path that removes an arch-hold marker outside the
    #      operator's clear-hold, and it is not a bypass: the marker is dropped
    #      BECAUSE the gate ran and declined, never to avoid running it. There is
    #      still no way to drop a hold without a review (gm-ehl3j Finding A's "no
    #      wipe tool" property is preserved).
    #
    #      NOT cleared when the outcome is a RE-RUN (gm-3ktt7). The clear is
    #      justified by the gate having DECIDED; on a re-run it has done the
    #      opposite — declined to decide, because the ensemble it would defer to
    #      was degraded or silent. Dropping the marker on the strength of a
    #      non-decision would be the marker wipe this comment promises never to do.
    #      Leaving it costs nothing: it no longer binds (its gate_version is
    #      superseded), so it cannot re-hold the PR through layer (a) — it just
    #      keeps the PR in the re-derive population until a real ensemble runs.
    #
    #      SURFACED, not silent (gm-9uybmh). A dropped marker here means "the gate
    #      implementation changed since this was set", never "the original finding
    #      was re-checked and cleared" — those are different facts, and until now
    #      only the first one was acted on while the second was never announced.
    #      For a marker with no human-gated metric (i.e. every class but M3), the
    #      hold's only persistence is gate_version; a real, still-open defect can
    #      lapse on any unrelated gate-logic change with nothing to say so — the
    #      PR simply becomes mergeable again. This does not decide gm-9uybmh's
    #      larger question (a binding mode keyed to a cited fix bead's open/closed
    #      status): that needs an architect ruling on the questions the bead itself
    #      lists as unsettled. It only makes the release visible: a one-time FYI to
    #      mayor, dedup'd through the same standing-notice machinery (a1)/(d) use
    #      above, naming what was actually released — read from the marker BEFORE
    #      it is cleared, since the file is gone once mpr_arch_hold_clear returns.
    if [[ "$hit" != "true" && "$stale_marker" == "true" && "$scope_rerun" != "true" ]]; then
        local released_summary released_metrics
        released_summary="$(jq -r '.summary // ""' "$marker" 2>/dev/null || echo "")"
        released_metrics="$(jq -r '(.metric_ids // []) | join(",")' "$marker" 2>/dev/null || echo "")"
        mpr_arch_hold_clear "$marker" >/dev/null 2>&1 || true
        echo "[run-pr] gm-ehl3j: ${REPO_FULL}#${PR_NUMBER} — re-derived under the current gate, which does NOT hold it; dropping the superseded arch-hold marker. This PR is released by a gate decision, not by a marker wipe." >&2
        notice_sig="arch-hold-released-stale-gate"
        notice_marker="$(mpr_hold_notice_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$owner" "$repo_name" "$PR_NUMBER")"
        if mpr_hold_notice_should_emit "$notice_marker" "$notice_sig" "$head_sha"; then
            gc mail send mayor "[mpr] FYI (soft): arch-hold released on ${REPO_FULL}#${PR_NUMBER} — gate changed, not the defect (gm-9uybmh)" \
                "NOT proof the original finding was fixed. This PR carried an arch-hold marker (${released_metrics:-unclassed}: ${released_summary:-<no summary recorded>}) stamped by a superseded gate version; the current gate re-derived this PR from scratch and found nothing to hold, so the marker was dropped (gm-ehl3j Finding D). Releasing the marker only means the gate's implementation changed since it was set — it is not evidence the underlying concern was re-checked and cleared. If it may still be live, that needs a human look at the original finding (gm-9uybmh). Run dir: ${RUN_DIR}." >/dev/null 2>&1 || true
            mpr_hold_notice_write "$notice_marker" "$notice_sig" "$head_sha" "stale arch-hold marker released by gate re-derivation (${released_metrics:-unclassed})" "arch-hold-released-stale-gate" 1
        fi
    fi

    # (c4) RE-RUN REQUIRED (gm-3ktt7, implementing the gm-bs7lq caveat). A
    #      high-scrutiny surface was touched and (c2) found the ensemble unfit to
    #      judge it. Return 2 so the caller abandons this run retryably.
    #
    #      Placed BEFORE (d) on purpose. (d) is a courtesy FYI that returns 1
    #      ("proceed on the ensemble verdict"), and proceeding on a degraded
    #      ensemble is the exact thing the ruling forbids — so a pending re-run
    #      must out-rank it. Placed AFTER the `hit` layers for the mirror-image
    #      reason: a real M1/M3 hold out-ranks a re-run, since holding is a
    #      stronger statement than "ask again" and the marker should be written.
    #
    #      No side effects, by design: no marker, no label, no mail, no category
    #      override. A re-run must leave nothing behind that a later cycle could
    #      read as a decision.
    #
    #      The reason goes to BOTH stdout (machine-readable, for a caller that
    #      wants it) and stderr (the operator-facing log). Deliberately both: the
    #      caller must NOT have to capture stdout to log this, because capturing it
    #      would mean running this whole function in a `$(...)` subshell — and on
    #      the HOLD path this function writes the marker, mails mayor and calls
    #      escalate_to_human_hold. A logging convenience is not worth putting those
    #      side effects in a subshell.
    if [[ "$hit" != "true" && "$scope_rerun" == "true" ]]; then
        local rerun_msg="critical-path scrutiny [${scope_detail:-touched a high-scrutiny surface}] — ${scope_reason}"
        printf '%s' "$rerun_msg"
        echo "[run-pr] gm-bs7lq: ${REPO_FULL}#${PR_NUMBER} — RE-RUN REQUIRED, not a hold: ${rerun_msg}" >&2
        return 2
    fi

    # (d) ensemble escalation-topic flag — the SEMANTIC layer, now a SHORT,
    #     TIMED hold (gm-r9avmr; was pure notification under gm-4l3z6).
    #     PRODUCER (mayor's intake/synthesis) sets .escalation_topic_flag for a BROAD
    #     range of "a maintainer should glance at this" topics — INCLUDING soft FYIs
    #     it explicitly marks non-blocking (OakfernStudios/OFClient#1943: "introduces
    #     a new editor primitive ... DOES NOT change the fix-merge category"). The
    #     original consumer (operator 2026-06-08 "both layers") treated EVERY such flag
    #     as a HARD, un-overridable, PERSISTENT hold; in practice that turned courtesy
    #     notes into multi-day blocks and re-ran the full ensemble every cycle
    #     (gm-zgdcz). Operator 2026-06-26 walked that back to a ONE-TIME surfacing,
    #     not a recurring hard block. Genuine significance is STILL encoded only
    #     deterministically (M1/M3/M4 detector, layer c) or by the
    #     needs-architectural-review label (layer b) — THAT axis, and the #3055
    #     closure it guarantees, is entirely unchanged by this block.
    #
    #     What gm-r9avmr changes: pure notification measured out at "fires ~7 min
    #     before merge" (mayor, 2026-09-08: 6m50s / 7m51s on the two same-day PRs it
    #     flagged) — not an intervention window. The FYI's own text said "add the
    #     needs-architectural-review label" to escalate, but by the time a human read
    #     it the PR was usually already merged. So: hold it, briefly. This layer still
    #     never writes the persistent arch-hold marker and never overrides the
    #     category, but the PR is now actually PARKED (auto-merge disarmed, a
    #     queue-terminal publish-result.json written) for
    #     MPR_SOFT_ARCH_HOLD_WINDOW_SECONDS (default 2700s/45min: above mayor's own
    #     ~15-min diligence pass on a comparable PR, and above the queue's 30-min
    #     cooldown so the very next sweep can't instantly release it) measured from
    #     the FIRST time this (PR, head) was flagged — a real window to add the label
    #     before the ensemble's verdict executes.
    #
    #     Once the window elapses, the PR proceeds exactly as it always has: the
    #     queue's next due-check (order-review-queue.py's mirror-image
    #     soft_arch_hold_window_elapsed) re-invokes run-pr.sh, which (same head)
    #     adopts the ALREADY-COMPLETED review via attempt_review_reuse() /
    #     mpr_salvage_completed_run() instead of paying for a second ensemble pass,
    #     re-reaches this same layer past-window, and falls through to the unchanged
    #     `return 1` below — no new mail, since the original notice already said this
    #     would happen.
    #
    #     Absent flag -> no-op (falls through to the return 1 below).
    if [[ "$hit" != "true" ]] \
       && [[ "$(jq -r '.escalation_topic_flag // false' "$RUN_DIR/review-decision.json" 2>/dev/null || echo false)" == "true" ]]; then
        topic="$(jq -r '.escalation_topic // "an ensemble agent flagged an architectural/escalation topic"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "an ensemble flagged an escalation topic")"
        orig_cat="$(jq -r '.synthesis_category // .category // ""' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
        notice_sig="arch-topic-flag-fyi"
        notice_marker="$(mpr_hold_notice_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$owner" "$repo_name" "$PR_NUMBER")"

        # Elapsed time since the FIRST flag on this exact (signature, head).
        # first_flagged_ts empty (no marker yet, or a different prior
        # signature/head) reads as elapsed=0 — correctly within-window for a
        # genuinely fresh flag. A marker whose timestamp fails to parse
        # (corrupt/foreign file) also reads as elapsed=0: unlike the queue's
        # read of this same marker, THIS block is self-healing — it
        # unconditionally rewrites a fresh, valid marker every time it holds
        # (below), so a bad read here merely restarts this one window; nothing
        # is left permanently stuck the way an unreadable marker would strand
        # the queue's own check (order-review-queue.py's
        # soft_arch_hold_window_elapsed fails the OPPOSITE direction —
        # elapsed=True on read failure — because it is the sole gate deciding
        # whether run-pr.sh ever runs again at all; see its own comment).
        local soft_window="${MPR_SOFT_ARCH_HOLD_WINDOW_SECONDS:-2700}"
        local soft_first_ts soft_first_epoch="" soft_elapsed=0
        soft_first_ts="$(mpr_hold_notice_first_flagged_ts "$notice_marker" "$notice_sig" "$head_sha")"
        if [[ -n "$soft_first_ts" ]]; then
            soft_first_epoch="$(date -d "$soft_first_ts" +%s 2>/dev/null || true)"
            [[ -n "$soft_first_epoch" ]] && soft_elapsed=$(( $(date +%s) - soft_first_epoch ))
        fi
        [[ "$soft_elapsed" -ge 0 ]] || soft_elapsed=0

        if [[ "$soft_elapsed" -lt "$soft_window" ]]; then
            # WITHIN WINDOW — park it.

            # 1. Disarm any auto-merge a PRIOR run on this head already armed —
            #    the identical race escalate_to_human_hold guards against; a
            #    GitHub-native auto-merge from an earlier pass would otherwise
            #    land the PR out-of-band while we believe it's held. Best-effort,
            #    runs on every within-window pass (not just the first), same as
            #    escalate_to_human_hold's own placement ahead of the dedup check.
            mpr_disarm_pending_merge "$REPO_FULL" "$PR_NUMBER" "${MERGE_QUEUED_LABEL:-}"

            # 2. Queue-terminal artifact — status is DELIBERATELY DISTINCT from
            #    "human_hold" so mayor's real-hold accounting (dashboards, the
            #    OBE sweep, anything counting human_hold) is never polluted by a
            #    self-expiring soft hold nobody needs to triage by hand. This is
            #    what makes process_one() treat the PR as terminal-for-this-pass
            #    (bypassing the gm-1mzotl bare-publish_status check) without any
            #    change to process_one() itself.
            jq -n --arg reason "ensemble escalation topic (soft, timed hold — up to $((soft_window / 60))m): ${topic}" \
                  --arg run_dir "$RUN_DIR" \
                  '{
                     status: "soft_arch_hold",
                     merged: false,
                     mergeable: "",
                     reason: $reason,
                     run_dir: $run_dir
                   }' > "$RUN_DIR/publish-result.json"

            # 3. Notice — dedup'd once per (signature, head), same machinery the
            #    old pure-FYI used. Wording now says what's actually happening:
            #    parked, not just noted, with an honest description of both exits
            #    (label -> permanent hold; window elapses -> proceeds quietly).
            if mpr_hold_notice_should_emit "$notice_marker" "$notice_sig" "$head_sha"; then
                gc mail send mayor "[mpr] SOFT HOLD (timed, ${soft_window}s): ensemble flagged an escalation topic on ${REPO_FULL}#${PR_NUMBER}" \
                    "PARKED, not merged — auto-merge disarmed. Synthesis flagged: ${topic}. Ensemble verdict on file: ${orig_cat:-see run dir}. Add the needs-architectural-review label within the window to convert this to a permanent architectural hold; otherwise it proceeds on the ensemble verdict once the window elapses, with no further mail (gm-r9avmr). Run dir: ${RUN_DIR}." >/dev/null 2>&1 || true
                mpr_hold_notice_write "$notice_marker" "$notice_sig" "$head_sha" "ensemble escalation topic: ${topic}" "arch-topic-flag-fyi" 1
            else
                mpr_hold_notice_write "$notice_marker" "$notice_sig" "$head_sha" "ensemble escalation topic: ${topic}" "arch-topic-flag-fyi" 0
            fi
            echo "[run-pr] gm-r9avmr: ${REPO_FULL}#${PR_NUMBER} — ensemble escalation-topic flag: SOFT TIMED hold, ${soft_elapsed}s/${soft_window}s elapsed — parked pending the needs-architectural-review label or window expiry. Topic: ${topic}" >&2
            return 0   # HELD (soft, self-expiring — NOT a persistent arch-hold)
        fi

        echo "[run-pr] gm-4l3z6: ${REPO_FULL}#${PR_NUMBER} — ensemble escalation-topic flag window elapsed (${soft_elapsed}s/${soft_window}s), proceeding on the ensemble verdict. Topic: ${topic}" >&2
        return 1   # window elapsed: proceed — byte-identical to the pre-gm-r9avmr default
    fi

    [[ "$hit" == "true" ]] || return 1   # no arch signal — continue the normal flow

    # ─────────────────────── HOLD ───────────────────────
    orig_cat="$(jq -r '.category // ""' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"

    # 1. persistent marker (any author; un-overridable across cycles).
    mpr_arch_hold_set "$marker" "$head_sha" "$summary" "$metrics"

    # 2. best-effort label (visibility + the operator's release handle). Never
    #    fatal: a repo without the label, or labels-disabled, simply skips it —
    #    the marker + escalate are the enforcement, not the label. A failure IS
    #    now recorded rather than swallowed outright (gm-i21sb0): this same
    #    label is also detector input for a later run's operator-label check
    #    (b, above), so a repo where this silently fails is a repo where that
    #    read path can never fire either — worth knowing, not worth blocking on.
    if ! label_err="$(gh pr edit -R "$REPO_FULL" "$PR_NUMBER" --add-label "$label" 2>&1 >/dev/null)"; then
        label_add_failed="true"
        echo "[run-pr] gm-i21sb0: failed to add label '${label}' on ${REPO_FULL}#${PR_NUMBER}: ${label_err}" >&2
    fi

    # 3. terminal human-hold + mayor notice. Capitalized, deterministic mechanical
    #    reason (like "CodeQL veto: …") so the standing-notice dedup keys on stable
    #    text — NOT routed through the mayor judgement-call composer.
    #
    #    There used to be a second, via-aware message here for scope-gate holds.
    #    gm-3ktt7 deleted it with the branch that produced it: a scope metric can no
    #    longer hold, so every hold reaching this point is the un-overridable
    #    new-contract kind (detector M3, a standing marker, or the operator label)
    #    and the single message below is accurate for all of them.
    local hold_msg
    hold_msg="Architectural-significance hold (${via}): ${summary:-significant change}. This PR introduces a new contract the maintainer must bless (gm-5d2m3); held for human review and NOT overridable by the review ensemble. Clear with: gc maintainer-pr-review clear-hold --repo ${REPO_FULL} --pr ${PR_NUMBER}."
    escalate_to_human_hold "$hold_msg" || true

    # 4. provenance into review-decision.json AFTER escalate (escalate captured the
    #    original synthesis category first). The action dispatch is never reached —
    #    we exit right after — so this is purely the human-facing override record.
    #    The scope_reason / scope_detail fields were dropped with the scope-gate
    #    hold (gm-3ktt7): they recorded which hold axis fired, and there is no
    #    longer a hold axis a scope metric can fire. A scope metric's reason is now
    #    only ever a re-run reason, which returns from (c4) above without writing
    #    anything here.
    local tmp="$RUN_DIR/review-decision.json.archtmp.$$"
    if jq --arg sum "$summary" --arg via "$via" --arg metrics "$metrics" --arg orig "$orig_cat" \
        --argjson label_add_failed "$label_add_failed" \
        '. + {
            category: "needs-architectural-review",
            arch_significance: {
                hit: true, via: $via, summary: $sum,
                metric_ids: ($metrics | split(",") | map(select(. != ""))),
                ensemble_category: $orig,
                label_add_failed: $label_add_failed
            }
        }' "$RUN_DIR/review-decision.json" > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$RUN_DIR/review-decision.json" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
    else
        rm -f "$tmp" 2>/dev/null || true
    fi

    echo "[run-pr] gm-5d2m3: arch-significance HOLD on ${REPO_FULL}#${PR_NUMBER} (via=${via}; ${summary:-n/a}). Marker: ${marker}" >&2
    return 0
}
