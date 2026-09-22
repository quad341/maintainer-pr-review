#!/usr/bin/env bash
#
# test-out-of-diff-escalate.sh — tests for the out-of-diff "detect-and-escalate"
# trigger and the shared mayor-escalation seam (bead gm-a73w).
#
#   A. UNIT     — the real out_of_diff_signals_json() from scripts/out-of-diff-lib.sh
#                 (signal d: unresolved non-bot CHANGES_REQUESTED), pure, fixture-driven.
#   B. SEAM     — the shared escalation-lib.sh: reason-code registry +
#                 mpr_escalation_dossier_json envelope shape.
#   C. CONTRACT — the wiring in the real scripts (review-pr detects pre-ensemble +
#                 yields defer-human; run-pr holds + escalates through the SAME
#                 shared composer as the ambiguity trigger). Fails if a refactor
#                 unwires it.
#
# Fully self-contained: sources the libs, builds JSON fixtures, asserts. No
# network, no model calls. Exits 0 only if every assertion passes.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
OOD_LIB="$PACK_DIR/scripts/out-of-diff-lib.sh"
ESC_LIB="$PACK_DIR/scripts/escalation-lib.sh"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

for f in "$OOD_LIB" "$ESC_LIB" "$REVIEW_PR" "$RUN_PR"; do
    [[ -f "$f" ]] || { echo "FATAL: missing $f" >&2; exit 2; }
done

# shellcheck source=../scripts/out-of-diff-lib.sh
. "$OOD_LIB"
# shellcheck source=../scripts/escalation-lib.sh
. "$ESC_LIB"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-ood-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
record_pass() { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
record_fail() { fail=$((fail + 1)); printf 'FAIL: %s — %s\n' "$1" "${2:-}"; }
assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected [$2] got [$3]"; fi
}

# ---------------------------------------------------------------------------
# A. UNIT — out_of_diff_signals_json (signal d)
# ---------------------------------------------------------------------------
# ood FIELD REVIEWS_JSON [AUTHOR] -> jq field of the signals object.
ood() {
    local field="$1" reviews="$2" me="${3:-contributor}"
    printf '%s' "$reviews" > "$TMP/reviews.json"
    out_of_diff_signals_json "$TMP/reviews.json" "$me" | jq -r "$field"
}

# ood_head FIELD REVIEWS HEAD_OID [AUTHOR] -> staleness-aware variant (3rd arg).
ood_head() {
    local field="$1" reviews="$2" head="$3" me="${4:-contributor}"
    printf '%s' "$reviews" > "$TMP/reviews.json"
    out_of_diff_signals_json "$TMP/reviews.json" "$me" "$head" | jq -r "$field"
}

# ood_own FIELD REVIEWS OWN_AUTHORS [AUTHOR] -> own-authors-aware variant (4th arg).
ood_own() {
    local field="$1" reviews="$2" own="$3" me="${4:-contributor}"
    printf '%s' "$reviews" > "$TMP/reviews.json"
    out_of_diff_signals_json "$TMP/reviews.json" "$me" "" "$own" | jq -r "$field"
}

# ood_head_date FIELD REVIEWS HEAD_OID HEAD_DATE [AUTHOR] -> empty-commit-id
# timestamp-fallback variant (5th arg, gm-u4n7k).
ood_head_date() {
    local field="$1" reviews="$2" head="$3" headdate="$4" me="${5:-contributor}"
    printf '%s' "$reviews" > "$TMP/reviews.json"
    out_of_diff_signals_json "$TMP/reviews.json" "$me" "$head" "" "$headdate" | jq -r "$field"
}

REV_NONE='{"reviews":[]}'
REV_HUMAN_CR='{"reviews":[{"author":{"login":"alice"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T10:00:00Z"}]}'
REV_BOT_CR='{"reviews":[{"author":{"login":"some-app[bot]"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T10:00:00Z"}]}'
REV_AUTHOR_CR='{"reviews":[{"author":{"login":"contributor"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T10:00:00Z"}]}'
REV_CR_THEN_APPROVE='{"reviews":[{"author":{"login":"alice"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T10:00:00Z"},{"author":{"login":"alice"},"state":"APPROVED","submittedAt":"2026-06-02T10:00:00Z"}]}'
REV_CR_THEN_DISMISS='{"reviews":[{"author":{"login":"alice"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T10:00:00Z"},{"author":{"login":"alice"},"state":"DISMISSED","submittedAt":"2026-06-02T10:00:00Z"}]}'
REV_TWO_ONE_CR='{"reviews":[{"author":{"login":"alice"},"state":"APPROVED","submittedAt":"2026-06-01T10:00:00Z"},{"author":{"login":"bob"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T11:00:00Z"}]}'
REV_COMMENTED='{"reviews":[{"author":{"login":"alice"},"state":"COMMENTED","submittedAt":"2026-06-01T10:00:00Z"}]}'
REV_APPROVED='{"reviews":[{"author":{"login":"alice"},"state":"APPROVED","submittedAt":"2026-06-01T10:00:00Z"}]}'

assert_eq "none_no_escalate"           "false" "$(ood '.escalate' "$REV_NONE")"
assert_eq "human_cr_escalates"         "true"  "$(ood '.escalate' "$REV_HUMAN_CR")"
assert_eq "human_cr_trigger"           "unresolved-human-review" "$(ood '.triggers[0]' "$REV_HUMAN_CR")"
assert_eq "human_cr_names_reviewer"    "alice" "$(ood '.unresolved_reviews[0].author' "$REV_HUMAN_CR")"
assert_eq "human_cr_reason_mentions"   "alice" "$(ood '.reason' "$REV_HUMAN_CR" | grep -o 'alice' | head -n1)"
assert_eq "bot_cr_no_escalate"         "false" "$(ood '.escalate' "$REV_BOT_CR")"
assert_eq "author_self_cr_no_escalate" "false" "$(ood '.escalate' "$REV_AUTHOR_CR" "contributor")"
assert_eq "cr_then_approve_resolved"   "false" "$(ood '.escalate' "$REV_CR_THEN_APPROVE")"
assert_eq "cr_then_dismiss_resolved"   "false" "$(ood '.escalate' "$REV_CR_THEN_DISMISS")"
assert_eq "two_reviewers_one_cr"       "true"  "$(ood '.escalate' "$REV_TWO_ONE_CR")"
assert_eq "two_reviewers_cr_is_bob"    "bob"   "$(ood '.unresolved_reviews[0].author' "$REV_TWO_ONE_CR")"
assert_eq "commented_only_no_escalate" "false" "$(ood '.escalate' "$REV_COMMENTED")"
assert_eq "approved_no_escalate"       "false" "$(ood '.escalate' "$REV_APPROVED")"
assert_eq "checked_records_signal_d"   "unresolved-human-review" "$(ood '.checked[0]' "$REV_NONE")"

# Staleness (2026-06-04): a CHANGES_REQUESTED review whose reviewed commit != the
# current head means the contributor pushed since — do NOT hard-yield (the
# permanent-hold-on-addressed-review bug behind PRs #3003/#3033).
REV_CR_WITH_COMMIT='{"reviews":[{"author":{"login":"alice"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T10:00:00Z","commit":{"oid":"aaa111"}}]}'
assert_eq "cr_at_head_escalates"           "true"  "$(ood_head '.escalate' "$REV_CR_WITH_COMMIT" "aaa111")"
assert_eq "cr_stale_no_escalate"           "false" "$(ood_head '.escalate' "$REV_CR_WITH_COMMIT" "bbb222")"
assert_eq "cr_stale_recorded"              "alice" "$(ood_head '.stale_reviews[0].author' "$REV_CR_WITH_COMMIT" "bbb222")"
assert_eq "cr_stale_empties_unresolved"    "0"     "$(ood_head '.unresolved_reviews | length' "$REV_CR_WITH_COMMIT" "bbb222")"
assert_eq "cr_stale_no_head_keeps_yield"   "true"  "$(ood_head '.escalate' "$REV_CR_WITH_COMMIT" "")"
assert_eq "cr_missing_commit_conservative" "true"  "$(ood_head '.escalate' "$REV_HUMAN_CR" "anyhead")"
assert_eq "checked_records_staleness"      "stale-human-review" "$(ood '.checked[1]' "$REV_NONE")"

# gm-u4n7k: GitHub frequently returns NO commit oid for a review at all (real
# case: gascity#3313, vashtimoor on 07-01, contributor pushed 07-27 -- 26 days
# unresolved, un-clearable, because an empty oid can never equal a real head
# oid). REV_HUMAN_CR above already has no "commit" key, i.e. IS that case;
# cr_missing_commit_conservative just confirmed the pre-fix behavior (no 5th
# arg -> stays conservative) is untouched. These assert the new 5th-arg
# fallback itself, using the SAME fixture.
assert_eq "empty_commit_stale_when_pushed_after"  "false" "$(ood_head_date '.escalate' "$REV_HUMAN_CR" "anyhead" "2026-07-01T00:00:00Z")"
assert_eq "empty_commit_stale_author_recorded"    "alice" "$(ood_head_date '.stale_reviews[0].author' "$REV_HUMAN_CR" "anyhead" "2026-07-01T00:00:00Z")"
assert_eq "empty_commit_stale_empties_unresolved" "0"     "$(ood_head_date '.unresolved_reviews | length' "$REV_HUMAN_CR" "anyhead" "2026-07-01T00:00:00Z")"
# Pushed BEFORE the review (contributor has not answered it yet) -> still
# unresolved, still hard-yields.
assert_eq "empty_commit_unresolved_when_pushed_before" "true" "$(ood_head_date '.escalate' "$REV_HUMAN_CR" "anyhead" "2026-05-01T00:00:00Z")"
# Exactly equal timestamps do not prove a push happened SINCE the review --
# "before or equal, stay fail-closed" (mayor's spec on gm-u4n7k).
assert_eq "empty_commit_unresolved_when_equal_timestamps" "true" "$(ood_head_date '.escalate' "$REV_HUMAN_CR" "anyhead" "2026-06-01T10:00:00Z")"
# A commit oid, once present, is ALWAYS judged by oid proof, never by the
# timestamp fallback -- an unfavorable head date must not rescue a review
# already proven stale by oid, and a favorable one must not promote a still-
# live (commit == head) review to stale. REV_CR_WITH_COMMIT: submittedAt
# 2026-06-01T10:00:00Z, commit oid aaa111.
assert_eq "commit_oid_proof_not_overridden_by_unfavorable_date" "false" \
    "$(ood_head_date '.escalate' "$REV_CR_WITH_COMMIT" "bbb222" "2026-01-01T00:00:00Z")"
assert_eq "commit_match_not_promoted_by_favorable_date" "true" \
    "$(ood_head_date '.escalate' "$REV_CR_WITH_COMMIT" "aaa111" "2026-12-01T00:00:00Z")"

# OWN_AUTHORS exclusion (gm-h5kb9g, #1195/gm-ah9f5l): a CHANGES_REQUESTED from
# OUR OWN reviewing identity (quad341) is not a human review to defer to. The
# PR's contributor author is "contributor" here, distinct from the reviewer
# quad341 -- this is not the existing self-review exclusion (REV_AUTHOR_CR,
# which excludes the PR AUTHOR's own review), it is a SEPARATE identity that
# happens to also be one of ours.
REV_OWN_CR='{"reviews":[{"author":{"login":"quad341"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T10:00:00Z"}]}'
REV_OWN_AND_HUMAN_CR='{"reviews":[{"author":{"login":"quad341"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T10:00:00Z"},{"author":{"login":"bob"},"state":"CHANGES_REQUESTED","submittedAt":"2026-06-01T11:00:00Z"}]}'

# Without the 4th arg (every existing 2-/3-arg call), nothing changes -- the
# bug reproduces exactly, which is what makes it a bug: quad341's own CR still
# hard-yields with nobody to defer to.
assert_eq "own_cr_escalates_without_allowlist" "true" "$(ood '.escalate' "$REV_OWN_CR")"

# With OWN_AUTHORS passed, quad341's own CR no longer counts.
assert_eq "own_cr_excluded_with_allowlist" "false" "$(ood_own '.escalate' "$REV_OWN_CR" "quad341")"
# Comma-separated form (GC_MPR_OWN_AUTHORS' native shape) works too, not just
# the space-joined form mpr_own_authors_allowlist emits for repo-policy.py.
assert_eq "own_cr_excluded_with_comma_allowlist" "false" "$(ood_own '.escalate' "$REV_OWN_CR" "otherbot,quad341")"

# A real human's CR alongside our own must still hard-yield -- exclusion is
# per-author, not a blanket suppression once any own-author review exists.
assert_eq "own_and_human_cr_still_escalates"    "true" "$(ood_own '.escalate' "$REV_OWN_AND_HUMAN_CR" "quad341")"
assert_eq "own_and_human_cr_names_human_only"   "bob"  "$(ood_own '.unresolved_reviews[0].author' "$REV_OWN_AND_HUMAN_CR" "quad341")"
assert_eq "own_and_human_cr_excludes_own_entry" "1"    "$(ood_own '.unresolved_reviews | length' "$REV_OWN_AND_HUMAN_CR" "quad341")"

# enable=0 master switch suppresses even a real CHANGES_REQUESTED.
assert_eq "enable_0_suppresses" "false" \
    "$(GC_MPR_DEFER_HUMAN_ENABLE=0 bash -c '. "$1"; printf "%s" "$2" > "$3/reviews.json"; out_of_diff_signals_json "$3/reviews.json" contributor | jq -r .escalate' _ "$OOD_LIB" "$REV_HUMAN_CR" "$TMP")"
assert_eq "enable_0_reports_disabled" "false" \
    "$(GC_MPR_DEFER_HUMAN_ENABLE=0 bash -c '. "$1"; printf "%s" "$2" > "$3/reviews.json"; out_of_diff_signals_json "$3/reviews.json" contributor | jq -r .enabled' _ "$OOD_LIB" "$REV_HUMAN_CR" "$TMP")"

# extra-bots knob excludes a non-[bot]-suffixed login.
assert_eq "extra_bots_knob_excludes" "false" \
    "$(GC_MPR_DEFER_HUMAN_BOTS='Alice,renovate' bash -c '. "$1"; printf "%s" "$2" > "$3/reviews.json"; out_of_diff_signals_json "$3/reviews.json" contributor | jq -r .escalate' _ "$OOD_LIB" "$REV_HUMAN_CR" "$TMP")"

# ---------------------------------------------------------------------------
# B. SEAM — escalation-lib.sh registry + dossier envelope
# ---------------------------------------------------------------------------
if mpr_is_escalation_code "defer-human"; then record_pass "registry_knows_defer_human"; else record_fail "registry_knows_defer_human" "rejected a valid code"; fi
if mpr_is_escalation_code "ambiguous-needs-discussion"; then record_pass "registry_knows_ambiguity"; else record_fail "registry_knows_ambiguity" "rejected a valid code"; fi
if mpr_is_escalation_code "totally-made-up"; then record_fail "registry_rejects_unknown" "accepted a bogus code"; else record_pass "registry_rejects_unknown"; fi
[[ -n "$(mpr_escalation_label defer-human)" ]] && record_pass "label_nonempty_defer_human" || record_fail "label_nonempty_defer_human" "empty label"
assert_eq "label_unknown_is_verbatim" "x-unknown-code" "$(mpr_escalation_label "x-unknown-code")"

# Dossier envelope: fixture RUN_DIR with metadata + decision, assert shared shape.
RUN="$TMP/run"
mkdir -p "$RUN"
printf '%s' '{"title":"Add a feature","changedFiles":4,"additions":120,"deletions":7}' > "$RUN/metadata.json"
printf '%s' '{"category":"defer-human","out_of_diff":{"escalate":true,"triggers":["unresolved-human-review"]}}' > "$RUN/review-decision.json"
SIGNALS="$(jq -c '.out_of_diff' "$RUN/review-decision.json")"
DOSSIER="$(mpr_escalation_dossier_json "$RUN" "owner/repo" 4242 "defer-human" "$SIGNALS")"
assert_eq "dossier_valid_json"      "ok"           "$(printf '%s' "$DOSSIER" | jq -e . >/dev/null 2>&1 && echo ok || echo bad)"
assert_eq "dossier_status_is_code"  "defer-human"  "$(printf '%s' "$DOSSIER" | jq -r .status)"
assert_eq "dossier_pr_url"          "https://github.com/owner/repo/pull/4242" "$(printf '%s' "$DOSSIER" | jq -r .pr_url)"
assert_eq "dossier_pr_number_int"   "4242"         "$(printf '%s' "$DOSSIER" | jq -r '.pr_number|tostring')"
assert_eq "dossier_diff_changed"    "4"            "$(printf '%s' "$DOSSIER" | jq -r '.diff.changed_files|tostring')"
assert_eq "dossier_diff_additions"  "120"          "$(printf '%s' "$DOSSIER" | jq -r '.diff.additions|tostring')"
assert_eq "dossier_signals_nested"  "unresolved-human-review" "$(printf '%s' "$DOSSIER" | jq -r '.signals.triggers[0]')"
assert_eq "dossier_synthesis_blank" ""             "$(printf '%s' "$DOSSIER" | jq -r '.synthesis_category')"

# The ambiguity dossier must come out byte-for-byte the SAME envelope shape
# (only status + signals differ) — that is the "shared dossier shape".
printf '%s' '{"category":"fix-merge","synthesis_category":"fix-merge","ambiguity":{"escalate":true,"reason":"scope creep"}}' > "$RUN/review-decision.json"
AMB_SIG="$(jq -c '.ambiguity' "$RUN/review-decision.json")"
AMB_DOSSIER="$(mpr_escalation_dossier_json "$RUN" "owner/repo" 4242 "ambiguous-needs-discussion" "$AMB_SIG")"
KEYS_OOD="$(printf '%s' "$DOSSIER" | jq -rS 'keys|join(",")')"
KEYS_AMB="$(printf '%s' "$AMB_DOSSIER" | jq -rS 'keys|join(",")')"
assert_eq "shared_envelope_same_keys" "$KEYS_OOD" "$KEYS_AMB"
assert_eq "amb_dossier_status"        "ambiguous-needs-discussion" "$(printf '%s' "$AMB_DOSSIER" | jq -r .status)"
assert_eq "amb_dossier_synthesis"     "fix-merge" "$(printf '%s' "$AMB_DOSSIER" | jq -r .synthesis_category)"

# ---------------------------------------------------------------------------
# C. CONTRACT — the real wiring (grep-based; fails if a refactor unwires it)
# ---------------------------------------------------------------------------
case_review_pr_detects_pre_ensemble() {
    local missing=()
    grep -q 'out-of-diff-lib.sh' "$REVIEW_PR"        || missing+=("source out-of-diff-lib.sh")
    grep -q 'out_of_diff_signals_json' "$REVIEW_PR"  || missing+=("out_of_diff_signals_json call")
    grep -q 'category "defer-human"' "$REVIEW_PR"    || missing+=("emit category=defer-human")
    grep -q 'out_of_diff: \$out_of_diff\[0\]' "$REVIEW_PR" || missing+=(".out_of_diff in decision json")
    # gm-h5kb9g: the defer-human gate must exclude our OWN reviewing identity
    # too (#1195/gm-ah9f5l) -- review-pr.sh has to source ci-gate-lib.sh for
    # mpr_own_authors_allowlist and thread its result into the 4th arg.
    grep -q 'ci-gate-lib.sh' "$REVIEW_PR"            || missing+=("source ci-gate-lib.sh")
    grep -q 'mpr_own_authors_allowlist' "$REVIEW_PR" || missing+=("mpr_own_authors_allowlist call")
    grep -q 'out_of_diff_signals_json "\$RUN_DIR/reviews.json" "\$DEFER_AUTHOR_LOGIN" "\$DEFER_HEAD_OID" "\$DEFER_OWN_AUTHORS" "\$DEFER_HEAD_COMMITTED_DATE"' "$REVIEW_PR" \
        || missing+=("out_of_diff_signals_json call passes OWN_AUTHORS as 4th arg and HEAD_COMMITTED_DATE as 5th (gm-u4n7k)")
    # gm-u4n7k: the empty-commit-id staleness fallback needs the head commit's
    # OWN committedDate, fetched and matched by oid -- not assumed positionally.
    grep -q 'json commits' "$REVIEW_PR"                         || missing+=("fetch commits.json for HEAD_COMMITTED_DATE")
    grep -q 'select(.oid == \$oid)' "$REVIEW_PR"                || missing+=("match head commit by oid, not by array position")
    # the gate must short-circuit BEFORE the ensemble (zero model spend): its
    # exit must precede the intake-input build.
    local ln_gate ln_intake
    ln_gate="$(grep -n 'out-of-diff yield gate' "$REVIEW_PR" | head -n1 | cut -d: -f1)"
    ln_intake="$(grep -n 'build intake model input' "$REVIEW_PR" | head -n1 | cut -d: -f1)"
    [[ -n "$ln_gate" && -n "$ln_intake" && "$ln_gate" -lt "$ln_intake" ]] \
        || missing+=("gate before ensemble (gate=$ln_gate intake=$ln_intake)")
    if ((${#missing[@]})); then record_fail "review_pr_detects_pre_ensemble" "${missing[*]}"; else record_pass "review_pr_detects_pre_ensemble"; fi
}
case_run_pr_holds_via_shared_seam() {
    local missing=()
    grep -q 'escalation-lib.sh' "$RUN_PR"                 || missing+=("source escalation-lib.sh")
    grep -q 'mpr_escalate_to_mayor()' "$RUN_PR"           || missing+=("mpr_escalate_to_mayor composer def")
    grep -q 'escalate_deferred_to_mayor()' "$RUN_PR"      || missing+=("escalate_deferred_to_mayor def")
    grep -q 'CATEGORY" == "defer-human"' "$RUN_PR"        || missing+=("defer-human gate")
    grep -q 'mpr_escalate_to_mayor "defer-human"' "$RUN_PR" || missing+=("defer-human routes through shared composer")
    # BOTH triggers must hand off to the ONE composer (the whole point of gm-a73w).
    grep -q 'mpr_escalate_to_mayor "ambiguous-needs-discussion"' "$RUN_PR" \
        || missing+=("ambiguity routes through shared composer too")
    if ((${#missing[@]})); then record_fail "run_pr_holds_via_shared_seam" "${missing[*]}"; else record_pass "run_pr_holds_via_shared_seam"; fi
}
case_defer_gate_before_rebase() {
    # The defer-human hold must sit BEFORE maybe_rebase_on_conflict so we never
    # touch the contributor's branch on a PR we are yielding to a human.
    local ln_defer ln_rebase
    ln_defer="$(grep -n 'CATEGORY" == "defer-human"' "$RUN_PR" | head -n1 | cut -d: -f1)"
    ln_rebase="$(grep -n '^maybe_rebase_on_conflict$' "$RUN_PR" | head -n1 | cut -d: -f1)"
    if [[ -n "$ln_defer" && -n "$ln_rebase" && "$ln_defer" -lt "$ln_rebase" ]]; then
        record_pass "defer_gate_before_rebase"
    else
        record_fail "defer_gate_before_rebase" "ordering defer=$ln_defer rebase=$ln_rebase"
    fi
}
case_review_pr_detects_pre_ensemble
case_run_pr_holds_via_shared_seam
case_defer_gate_before_rebase

echo
echo "out-of-diff-escalate tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
