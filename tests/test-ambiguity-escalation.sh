#!/usr/bin/env bash
#
# test-ambiguity-escalation.sh — the ambiguous-intent escalation (bead
# gm-rah973). When a PR's disposition is a genuine judgement call — scope/intent
# mismatch, an ensemble ship/hold straddle, or corroborated low confidence —
# mpr does NOT force a 5-class verdict; it holds the run and escalates to mayor
# for an operator discussion.
#
# Three layers, mirroring test-codeql-veto.sh's proven style:
#   A. UNIT — the real ambiguity_signals_json() from scripts/ambiguity-lib.sh
#      (the decision logic + all three triggers + the env knobs / defaults).
#   B. SHAPE — review-pr's compute→record path reproduced against the real lib:
#      escalate=true ⇒ run-pr's gate predicate (jq -r '.ambiguity.escalate')
#      reads true; a clean PR reads false (would proceed to publish).
#   C. CONTRACT — grep the real scripts so a refactor that unwires any of
#      {review-pr records .ambiguity, run-pr gates on it + escalates without
#      publishing, stack-review patches it} fails this test.
#
# We do NOT run the full review-pr/run-pr pipeline (it needs claude-fallback +
# qwen + codex). The logic that matters is the lib, which is exercised for real.
#
# Beads: gm-rah973 (this feature), gm-jqhba5 (no-silent-override principle it
# reuses), gm-5r46go (the sibling CodeQL human-hold it is modelled on).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/ambiguity-lib.sh"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
STACK_REVIEW="$PACK_DIR/commands/stack-review.sh"
SYN_PROMPT="$PACK_DIR/scripts/synthesis-prompt.txt"
SYN_PROMPT_STACK="$PACK_DIR/scripts/synthesis-prompt-stack.txt"

# shellcheck source=../scripts/ambiguity-lib.sh
. "$LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# esc SYN_AMBIG SYN_LINE SYN_CONF Q C X  ->  echoes the .escalate boolean.
esc() { ambiguity_signals_json "$@" | jq -r '.escalate'; }
# trig ... -> echoes the .triggers array as a compact CSV.
trig() { ambiguity_signals_json "$@" | jq -rc '.triggers | join(",")'; }

assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$2', got '$3'"; fi
}

# ----------------------------------------------------------------------------
# A. UNIT — the real decision logic (default knobs: consensus=family,
#    confidence=corroborated, enable=1). Run INLINE (not in a subshell) so the
#    pass/fail counters aggregate — a subshell would swallow a Section-A
#    failure and report a false green. The knobs default unset here (the test
#    env never sets them; the Section-A2 cases scope them per-command).
# ----------------------------------------------------------------------------
unset GC_MPR_AMBIGUITY_ENABLE GC_MPR_AMBIGUITY_CONSENSUS GC_MPR_AMBIGUITY_CONFIDENCE 2>/dev/null || true

# clean PR: no flag, unanimous auto-merge, high confidence -> no escalate
assert_eq "clean_no_escalate"          "false" "$(esc no '' high auto-merge auto-merge auto-merge)"
assert_eq "clean_no_triggers"          ""       "$(trig no '' high auto-merge auto-merge auto-merge)"

# trigger #1: synthesis self-flag -> escalate (scope-intent-mismatch)
assert_eq "scope_flag_escalates"       "true"  "$(esc yes 'bundles unrelated concerns' medium fix-merge fix-merge auto-merge)"
assert_eq "scope_flag_trigger"         "scope-intent-mismatch" "$(trig yes 'x' medium fix-merge fix-merge auto-merge)"

# within-family disagreement (auto vs fix vs cherry are all SHIP) -> no escalate
assert_eq "within_family_no_escalate"  "false" "$(esc no '' high auto-merge fix-merge cherry-pick)"

# trigger #2: ship/hold straddle (fix-merge vs request-changes) -> escalate
assert_eq "straddle_escalates"         "true"  "$(esc no '' medium fix-merge request-changes auto-merge)"
assert_eq "straddle_trigger"           "ensemble-consensus-straddle" "$(trig no '' medium fix-merge request-changes auto-merge)"

# close-superseded is HOLD-family too -> auto-merge vs close-superseded straddles
assert_eq "straddle_close_superseded"  "true"  "$(esc no '' high auto-merge close-superseded auto-merge)"

# trigger #3: low confidence ALONE under the default (corroborated) -> NO escalate
assert_eq "low_conf_alone_no_escalate" "false" "$(esc no '' low auto-merge auto-merge fix-merge)"

# low confidence + a straddle -> escalate, and the corroborated trigger appears
assert_eq "low_conf_corroborated"      "true"  "$(esc no '' low fix-merge request-changes '')"
assert_eq "low_conf_corroborated_trig" "ensemble-consensus-straddle,low-confidence-corroborated" \
                                                "$(trig no '' low fix-merge request-changes '')"

# only ONE reviewer produced a category (other two failed) -> straddle impossible
assert_eq "single_reviewer_no_straddle" "false" "$(esc no '' medium request-changes '' '')"

# two reviewers, same family -> no straddle
assert_eq "two_same_family_no_straddle" "false" "$(esc no '' high fix-merge auto-merge '')"

# ----------------------------------------------------------------------------
# A2. UNIT — env knobs (the operator's open-question defaults, tunable w/o code).
# ----------------------------------------------------------------------------

# ENABLE=0 master switch suppresses even a hard scope flag.
assert_eq "enable_0_suppresses" "false" \
    "$(GC_MPR_AMBIGUITY_ENABLE=0 esc yes 'scope creep' low fix-merge request-changes close-superseded)"

# CONFIDENCE=alone makes low confidence escalate by itself (the broad form).
assert_eq "confidence_alone_escalates" "true" \
    "$(GC_MPR_AMBIGUITY_CONFIDENCE=alone esc no '' low auto-merge auto-merge auto-merge)"

# CONFIDENCE=off ignores low confidence entirely (even corroborated wording).
assert_eq "confidence_off_ignores_low" "false" \
    "$(GC_MPR_AMBIGUITY_CONFIDENCE=off esc no '' low auto-merge auto-merge fix-merge)"

# CONSENSUS=any-distinct escalates on any two distinct classes (even same family).
assert_eq "consensus_any_distinct" "true" \
    "$(GC_MPR_AMBIGUITY_CONSENSUS=any-distinct esc no '' high auto-merge fix-merge '')"

# ...but family default does NOT escalate on that same within-family split.
assert_eq "consensus_family_default_ignores_within" "false" \
    "$(GC_MPR_AMBIGUITY_CONSENSUS=family esc no '' high auto-merge fix-merge '')"

# CONSENSUS=all-distinct needs all three distinct.
assert_eq "consensus_all_distinct_needs_three" "false" \
    "$(GC_MPR_AMBIGUITY_CONSENSUS=all-distinct esc no '' high auto-merge auto-merge request-changes)"
assert_eq "consensus_all_distinct_three_ok" "true" \
    "$(GC_MPR_AMBIGUITY_CONSENSUS=all-distinct esc no '' high auto-merge fix-merge request-changes)"

# Inline "yes — reason" on the flag line is parsed as a yes by the lib.
assert_eq "inline_yes_parsed" "true" "$(esc 'yes — scope creep' '' high auto-merge auto-merge auto-merge)"
assert_eq "no_value_is_no"   "false" "$(esc no '' high auto-merge auto-merge auto-merge)"

# ----------------------------------------------------------------------------
# B. SHAPE — reproduce review-pr's compute→record path against the real lib and
#    assert run-pr's gate predicate reads the result correctly.
# ----------------------------------------------------------------------------
case_decision_json_shape() {
    local tmp; tmp="$(mpr_test_tmpdir)"
    # escalating case (straddle)
    ambiguity_signals_json no '' medium fix-merge request-changes auto-merge > "$tmp/amb.json"
    jq -n --slurpfile ambiguity "$tmp/amb.json" \
        '{version:2, category:"fix-merge", confidence:"medium", ambiguity:$ambiguity[0]}' \
        > "$tmp/review-decision.json"
    local gate; gate="$(jq -r '.ambiguity.escalate // false' "$tmp/review-decision.json")"
    assert_eq "shape_escalate_true_reads_true" "true" "$gate"
    # the reason + reviewer split are present for the mayor mail
    local r; r="$(jq -r '.ambiguity.reason' "$tmp/review-decision.json")"
    if [[ "$r" == *"ship/hold"* ]]; then record_pass "shape_reason_populated"; else record_fail "shape_reason_populated" "reason was '$r'"; fi
    assert_eq "shape_reviewer_qwen"   "fix-merge"       "$(jq -r '.ambiguity.reviewer_categories.qwen' "$tmp/review-decision.json")"
    assert_eq "shape_reviewer_claude" "request-changes" "$(jq -r '.ambiguity.reviewer_categories.claude' "$tmp/review-decision.json")"
    assert_eq "shape_options_present" "3"               "$(jq -r '.ambiguity.options | length' "$tmp/review-decision.json")"

    # clean case -> gate reads false (run-pr would proceed to publish)
    ambiguity_signals_json no '' high auto-merge auto-merge auto-merge > "$tmp/amb2.json"
    jq -n --slurpfile ambiguity "$tmp/amb2.json" \
        '{version:2, category:"auto-merge", ambiguity:$ambiguity[0]}' > "$tmp/clean.json"
    assert_eq "shape_clean_reads_false" "false" "$(jq -r '.ambiguity.escalate // false' "$tmp/clean.json")"

    # absent .ambiguity (old run dir) -> null-safe false
    jq -n '{version:2, category:"auto-merge"}' > "$tmp/legacy.json"
    assert_eq "shape_absent_null_safe"  "false" "$(jq -r '.ambiguity.escalate // false' "$tmp/legacy.json")"
}
case_decision_json_shape

# ----------------------------------------------------------------------------
# C. CONTRACT — the wiring in the real scripts (fails if a refactor unwires it).
# ----------------------------------------------------------------------------
case_review_pr_records_ambiguity() {
    local missing=()
    grep -q 'ambiguity-lib.sh' "$REVIEW_PR"             || missing+=("source ambiguity-lib.sh")
    grep -q 'ambiguity_signals_json' "$REVIEW_PR"       || missing+=("ambiguity_signals_json call")
    grep -q 'ambiguity: \$ambiguity\[0\]' "$REVIEW_PR"  || missing+=("ambiguity field in decision json")
    grep -q '## Ambiguous' "$REVIEW_PR"                 || missing+=("## Ambiguous parse")
    if ((${#missing[@]})); then record_fail "review_pr_records_ambiguity" "${missing[*]}"; else record_pass "review_pr_records_ambiguity"; fi
}
case_run_pr_gates_and_holds() {
    local missing=()
    grep -q '\.ambiguity\.escalate' "$RUN_PR"           || missing+=("read of .ambiguity.escalate")
    grep -q 'escalate_ambiguous_to_mayor()' "$RUN_PR"   || missing+=("escalate_ambiguous_to_mayor def")
    # the gate must HOLD via the shared no-silent-override plumbing, with the
    # distinct reason code — never publish a manufactured request-changes. Since
    # gm-a73w this routes through the shared mpr_escalate_to_mayor composer, which
    # delegates to escalate_to_human_hold with the reason-code prefix (the SAME
    # seam the out-of-diff defer-human trigger uses — see test-out-of-diff-escalate.sh).
    grep -q 'ambiguous-needs-discussion' "$RUN_PR"      || missing+=("ambiguous-needs-discussion reason code")
    grep -q 'mpr_escalate_to_mayor "ambiguous-needs-discussion' "$RUN_PR" \
        || missing+=("ambiguity routes through shared mpr_escalate_to_mayor")
    grep -q 'escalate_to_human_hold "\$reason_code:' "$RUN_PR" \
        || missing+=("shared composer delegates to escalate_to_human_hold with reason code")
    if ((${#missing[@]})); then record_fail "run_pr_gates_and_holds" "${missing[*]}"; else record_pass "run_pr_gates_and_holds"; fi
}
case_gate_after_codeql_before_publish() {
    # The ambiguity gate must sit AFTER the CodeQL veto and BEFORE the publish
    # dispatch (case "$CATEGORY"). Assert line ordering in run-pr.sh.
    local ln_codeql ln_amb ln_publish
    ln_codeql="$(grep -n 'codeql\.veto_applied' "$RUN_PR" | tail -n1 | cut -d: -f1)"
    ln_amb="$(grep -n 'escalate_ambiguous_to_mayor$' "$RUN_PR" | head -n1 | cut -d: -f1)"
    ln_publish="$(grep -n '^case "\$CATEGORY" in' "$RUN_PR" | head -n1 | cut -d: -f1)"
    if [[ -n "$ln_codeql" && -n "$ln_amb" && -n "$ln_publish" \
          && "$ln_codeql" -lt "$ln_amb" && "$ln_amb" -lt "$ln_publish" ]]; then
        record_pass "gate_after_codeql_before_publish"
    else
        record_fail "gate_after_codeql_before_publish" "ordering codeql=$ln_codeql amb=$ln_amb publish=$ln_publish"
    fi
}
case_stack_review_patches_ambiguity() {
    local missing=()
    grep -q 'ambiguity-lib.sh' "$STACK_REVIEW"          || missing+=("source ambiguity-lib.sh")
    grep -q 'stack-ambiguity.json' "$STACK_REVIEW"      || missing+=("stack-ambiguity.json compute")
    grep -q 'ambiguity: \$ambiguity\[0\]' "$STACK_REVIEW" || missing+=("ambiguity in member patch")
    if ((${#missing[@]})); then record_fail "stack_review_patches_ambiguity" "${missing[*]}"; else record_pass "stack_review_patches_ambiguity"; fi
}
case_prompts_have_ambiguous_field() {
    local missing=()
    grep -q '## Ambiguous' "$SYN_PROMPT"       || missing+=("synthesis-prompt.txt ## Ambiguous")
    grep -q '## Ambiguous' "$SYN_PROMPT_STACK" || missing+=("synthesis-prompt-stack.txt ## Ambiguous")
    if ((${#missing[@]})); then record_fail "prompts_have_ambiguous_field" "${missing[*]}"; else record_pass "prompts_have_ambiguous_field"; fi
}

case_review_pr_records_ambiguity
case_run_pr_gates_and_holds
case_gate_after_codeql_before_publish
case_stack_review_patches_ambiguity
case_prompts_have_ambiguous_field

echo
echo "ambiguity-escalation tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
