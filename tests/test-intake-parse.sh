#!/usr/bin/env bash
#
# test-intake-parse.sh — guard the INTAKE reviewer parse path in
# commands/review-pr.sh (bead gm-j3zn6).
#
# THE BUG: gm-mq5in sanitized the capture-boundary timestamp prefix
# ("[16:11:20] ## Category") on the SYNTHESIS output only. Intake has its own
# capture boundary — $QWEN_OUT / $CLAUDE_OUT / $CODEX_OUT — and it was never
# sanitized. A prefixed intake heading therefore parsed to "", and "" is the
# FAILED-REVIEWER sentinel, so a reviewer that RAN AND VOTED was silently
# reclassified as one that never ran. It was dropped from BOTH consumers:
#
#   1. the ambiguity consensus (.ambiguity.reviewer_categories)
#   2. REVIEWER_CATEGORIES_JSON, which feeds the M4 arch-hold SCOPE gate
#
# and then rendered to the operator as "n/a" — which reads as a reviewer
# abstention rather than as our own parse failure. Observed 16 times across 11
# PRs (all claude; clustered in rate-limit windows, since the prefix comes from
# claude-fallback's local-Qwen fallthrough). Amplified because a human_hold is
# QUEUE-TERMINAL: a held PR at an unchanged head is never re-queued, so an
# intermittent formatting artifact became a permanent stall.
#
# Layers mirror test-ambiguity-escalation.sh:
#   A. UNIT     — classify_intake_category's three-way outcome, mirrored.
#   B. SHAPE    — a prefixed intake verdict reaches the real ambiguity_signals_json
#                 consensus AND the M4 scope-gate array.
#   C. CONTRACT — grep the real script so unwiring any half fails this test.
#
# NOTE ON SCOPE (bead correction, do not "fix" these expectations):
# recovering the dropped verdict does NOT make #4628 land. The straddle rule is
# NOT a majority — ambiguity-lib.sh escalates on ANY cross-family split, so one
# request-changes against any ship vote always escalates. The value of this fix
# is that the hold reason becomes TRUE (claude=fix-merge, not claude=n/a), not
# that the hold disappears. Section B encodes that corrected expectation.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/ambiguity-lib.sh"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

# shellcheck source=../scripts/ambiguity-lib.sh
. "$LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$2', got '$3'"; fi
}

WORK="$(mpr_test_tmpdir)"

# ---------------------------------------------------------------------------
# Functions mirrored VERBATIM from commands/review-pr.sh (keep in sync).
# ---------------------------------------------------------------------------
sanitize_capture_output() {
    local file="$1"
    [[ -s "$file" ]] || return 0
    sed -i '1s/^\[[0-9]\{1,2\}:[0-9][0-9]:[0-9][0-9]\][[:space:]]*\(##[[:space:]]\)/\1/' "$file"
}

extract_section() {
    local file="$1"
    local heading="$2"
    awk -v heading="$heading" '
        function _strip(s) { sub(/^\[[0-9:]+\][[:space:]]*/, "", s); return s }
        _strip($0) == heading { in_section=1; next }
        _strip($0) ~ /^## / && in_section { exit }
        in_section { print }
    ' "$file"
}

extract_single_line() {
    local file="$1"
    local heading="$2"
    extract_section "$file" "$heading" | sed '/^[[:space:]]*$/d' | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

valid_category() {
    case "$1" in
        auto-merge|fix-merge|cherry-pick|request-changes|close-superseded) return 0 ;;
        *) return 1 ;;
    esac
}

classify_intake_category() {
    local file="$1" reviewer_status="$2" label="$3" cat_var="$4" parse_var="$5"
    local cat=""
    if [[ "$reviewer_status" != "completed" ]]; then
        printf -v "$cat_var" '%s' ""
        printf -v "$parse_var" '%s' "reviewer-failed"
        return 0
    fi
    [[ -s "$file" ]] && cat="$(extract_single_line "$file" "## Category")"
    if [[ -z "$cat" ]]; then
        printf -v "$cat_var" '%s' ""
        printf -v "$parse_var" '%s' "unparseable"
        return 0
    fi
    if ! valid_category "$cat"; then
        printf -v "$cat_var" '%s' ""
        printf -v "$parse_var" '%s' "invalid"
        return 0
    fi
    printf -v "$cat_var" '%s' "$cat"
    printf -v "$parse_var" '%s' "ok"
}

# ---------------------------------------------------------------------------
# Fixtures — a real intake reviewer file, leading with the heading.
# ---------------------------------------------------------------------------
write_intake() {  # file category
    local f="$1" cat="$2"
    cat >"$f" <<EOF
## Category
${cat}

## Confidence
high

## Top Findings
- something worth noting
EOF
}

write_intake_prefixed() {  # file category — the claude-fallback artifact
    write_intake "$1" "$2"
    sed -i '1s/^/[16:11:20] /' "$1"
}

# The failed-reviewer stub review-pr.sh writes via mark_reviewer_failed().
write_failed_stub() {
    local f="$1"
    cat >"$f" <<'EOF'
# Claude Intake Review

Status: failed

See stderr:
/dev/null
EOF
}

echo "A. UNIT — classify_intake_category three-way outcome"

case_a_clean_ok() {
    local f="$WORK/a1.md" c="" p=""
    write_intake "$f" "fix-merge"
    classify_intake_category "$f" "completed" "Claude" c p
    assert_eq "a_clean_category" "fix-merge" "$c"
    assert_eq "a_clean_parse"    "ok"        "$p"
}

# THE BEAD: a prefixed heading on a COMPLETED reviewer must still yield the
# verdict — not "" — once the capture boundary is sanitized.
case_a_prefixed_recovered() {
    local f="$WORK/a2.md" c="" p=""
    write_intake_prefixed "$f" "fix-merge"
    sanitize_capture_output "$f"
    classify_intake_category "$f" "completed" "Claude" c p
    assert_eq "a_prefixed_category" "fix-merge" "$c"
    assert_eq "a_prefixed_parse"    "ok"        "$p"
}

# Defense in depth: even with NO sanitize, the hardened parser recovers it.
case_a_prefixed_recovered_unsanitized() {
    local f="$WORK/a3.md" c="" p=""
    write_intake_prefixed "$f" "request-changes"
    classify_intake_category "$f" "completed" "Codex" c p
    assert_eq "a_prefixed_unsanitized_category" "request-changes" "$c"
    assert_eq "a_prefixed_unsanitized_parse"    "ok"              "$p"
}

# A reviewer that genuinely failed is 'reviewer-failed', NOT 'unparseable'.
case_a_failed_distinguished() {
    local f="$WORK/a4.md" c="" p=""
    write_failed_stub "$f"
    classify_intake_category "$f" "failed" "Claude" c p
    assert_eq "a_failed_category" "" "$c"
    assert_eq "a_failed_parse"    "reviewer-failed" "$p"
}

# A reviewer that COMPLETED but whose category cannot be parsed is
# 'unparseable' — the distinction the bead exists to restore. Conflating these
# is what told the operator "n/a" for a reviewer that had voted.
case_a_unparseable_distinguished() {
    local f="$WORK/a5.md" c="" p=""
    printf 'I could not review this diff.\n' >"$f"
    classify_intake_category "$f" "completed" "Claude" c p
    assert_eq "a_unparseable_category" "" "$c"
    assert_eq "a_unparseable_parse"    "unparseable" "$p"
}

# A recognised-shape-but-not-a-real-category value is 'invalid', also distinct.
case_a_invalid_distinguished() {
    local f="$WORK/a6.md" c="" p=""
    write_intake "$f" "looks-plausible-but-isnt"
    classify_intake_category "$f" "completed" "Qwen" c p
    assert_eq "a_invalid_category" "" "$c"
    assert_eq "a_invalid_parse"    "invalid" "$p"
}

case_a_clean_ok
case_a_prefixed_recovered
case_a_prefixed_recovered_unsanitized
case_a_failed_distinguished
case_a_unparseable_distinguished
case_a_invalid_distinguished

echo
echo "B. SHAPE — the recovered verdict reaches BOTH consumers"

# Reproduce review-pr.sh's compute path for the real #4628 ensemble:
#   qwen auto-merge | claude fix-merge (PREFIXED) | codex request-changes
b_categories() {  # -> "qwen|claude|codex" after classification
    local q="$WORK/bq.md" c="$WORK/bc.md" x="$WORK/bx.md"
    local cq="" cc="" cx="" pq="" pc="" px=""
    write_intake "$q" "auto-merge"
    write_intake_prefixed "$c" "fix-merge"     # the artifact, on claude
    write_intake "$x" "request-changes"
    sanitize_capture_output "$q"; sanitize_capture_output "$c"; sanitize_capture_output "$x"
    classify_intake_category "$q" "completed" "Qwen"   cq pq
    classify_intake_category "$c" "completed" "Claude" cc pc
    classify_intake_category "$x" "completed" "Codex"  cx px
    printf '%s|%s|%s' "$cq" "$cc" "$cx"
}

case_b_all_three_parse() {
    assert_eq "b_all_three_parse" "auto-merge|fix-merge|request-changes" "$(b_categories)"
}

# Consumer 1 — the ambiguity consensus (the REAL lib). claude must appear in
# reviewer_categories, and the recorded reason must name its true vote.
case_b_reaches_ambiguity_consensus() {
    local cats q c x json
    cats="$(b_categories)"; q="${cats%%|*}"; x="${cats##*|}"; c="${cats#*|}"; c="${c%|*}"
    json="$(ambiguity_signals_json "no" "" "high" "$q" "$c" "$x")"
    assert_eq "b_amb_claude_recorded" "fix-merge" \
        "$(printf '%s' "$json" | jq -r '.reviewer_categories.claude')"
    # CORRECTED EXPECTATION (see header): the straddle is cross-family, so this
    # still escalates. The fix makes the reason TRUE, not the hold vanish.
    assert_eq "b_amb_still_escalates" "true" \
        "$(printf '%s' "$json" | jq -r '.escalate')"
}

# Consumer 2 — REVIEWER_CATEGORIES_JSON, which feeds the M4 arch-hold SCOPE
# gate. Before the fix this array had 2 entries; it must now have all 3.
case_b_reaches_m4_scope_gate() {
    local cats q c x arr
    cats="$(b_categories)"; q="${cats%%|*}"; x="${cats##*|}"; c="${cats#*|}"; c="${c%|*}"
    arr="$(printf '%s\n%s\n%s\n' "$q" "$c" "$x" | jq -R . | jq -sc '[.[] | select(. != "")]')"
    assert_eq "b_m4_array" '["auto-merge","fix-merge","request-changes"]' "$arr"
    assert_eq "b_m4_count" "3" "$(printf '%s' "$arr" | jq 'length')"
}

# Characterize what the bug did: WITHOUT sanitize and with the historical
# unhardened parser, claude drops out and the M4 gate sees only 2 votes.
case_b_bug_dropped_one() {
    local f="$WORK/bbug.md" cat arr
    write_intake_prefixed "$f" "fix-merge"
    cat="$(awk '$0 == "## Category" { getline; print; exit }' "$f")"   # historical exact match
    arr="$(printf '%s\n%s\n%s\n' "auto-merge" "$cat" "request-changes" | jq -R . | jq -sc '[.[] | select(. != "")]')"
    assert_eq "b_bug_claude_dropped" "" "$cat"
    assert_eq "b_bug_m4_count" "2" "$(printf '%s' "$arr" | jq 'length')"
}

case_b_all_three_parse
case_b_reaches_ambiguity_consensus
case_b_reaches_m4_scope_gate
case_b_bug_dropped_one

echo
echo "C. CONTRACT — the real scripts stay wired"

case_c_intake_sanitized() {
    if grep -q 'sanitize_capture_output "\$out_file"' "$REVIEW_PR"; then
        record_pass "c_intake_sanitized"
    else
        record_fail "c_intake_sanitized" \
            "review-pr.sh no longer sanitizes intake output in finalize_reviewer (gm-j3zn6)"
    fi
}

case_c_classify_used() {
    local missing=()
    grep -q 'classify_intake_category "\$QWEN_OUT"'   "$REVIEW_PR" || missing+=("qwen")
    grep -q 'classify_intake_category "\$CLAUDE_OUT"' "$REVIEW_PR" || missing+=("claude")
    grep -q 'classify_intake_category "\$CODEX_OUT"'  "$REVIEW_PR" || missing+=("codex")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "c_classify_used" "review-pr.sh no longer classifies: ${missing[*]}"
        return
    fi
    record_pass "c_classify_used"
}

# The parse status must reach review-decision.json, or run-pr.sh cannot tell
# "did not run" from "we failed to parse it" and reverts to lying with "n/a".
case_c_parse_status_recorded() {
    local missing=()
    grep -q 'REVIEWER_PARSE_STATUS_JSON=' "$REVIEW_PR" || missing+=("build")
    grep -q 'reviewer_parse_status: \$reviewer_parse_status' "$REVIEW_PR" || missing+=("emit")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "c_parse_status_recorded" "review-pr.sh missing reviewer_parse_status: ${missing[*]}"
        return
    fi
    record_pass "c_parse_status_recorded"
}

case_c_run_pr_renders_reason() {
    local missing=()
    grep -q '_amb_cat_render' "$RUN_PR" || missing+=("render helper")
    grep -q 'reviewer_parse_status' "$RUN_PR" || missing+=("reads parse status")
    grep -q 'UNPARSEABLE' "$RUN_PR" || missing+=("distinguishes unparseable")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "c_run_pr_renders_reason" \
            "run-pr.sh no longer distinguishes a parse failure from an absent opinion: ${missing[*]}"
        return
    fi
    record_pass "c_run_pr_renders_reason"
}

# The escalation-topic sibling defect: flag=true with an empty topic must never
# reach the operator as "Synthesis flagged: .".
case_c_escalation_topic_never_empty() {
    if grep -q 'supplied no topic text' "$REVIEW_PR"; then
        record_pass "c_escalation_topic_never_empty"
    else
        record_fail "c_escalation_topic_never_empty" \
            "review-pr.sh no longer backfills an empty escalation_topic (gm-j3zn6)"
    fi
}

case_c_intake_sanitized
case_c_classify_used
case_c_parse_status_recorded
case_c_run_pr_renders_reason
case_c_escalation_topic_never_empty

echo
echo "intake-parse tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
