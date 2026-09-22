#!/usr/bin/env bash
#
# test-synthesis-parse.sh — guard the synthesis-output parse path in
# commands/review-pr.sh against a capture-boundary timestamp prefix.
#
# THE BUG (gm-mq5in): synthesis runs via `claude-fallback ... -p
# --output-format text`. claude-fallback's smart-fallback proxy, in
# CLAUDE_FALLBACK_MODE=local (the DEFAULT), silently falls through to local
# Qwen on a 429/credit/5xx — i.e. exactly during a rate-limit window. That
# fallthrough path prepends a wall-clock "[HH:MM:SS] " prefix to the FIRST
# output line. When synthesis leads with the heading, captured line 1 becomes
# "[14:04:08] ## Category" instead of "## Category". extract_section() matches
# headings with an EXACT `$0 == heading`, so the prefixed heading never matches
# -> CATEGORY='' -> valid_category fails -> review-pr.sh exits 1 and writes NO
# review-decision.json. During a rate-limit window this can drop decisions
# across ALL PRs (not just docs), causing queue re-picks / dead-letters.
#
# THE FIX: sanitize_capture_output() strips the prefix from line 1 at the
# capture boundary (before any parser runs), but only when the timestamp is
# glued to a `## ` heading — so a legitimate line-1 timestamp that is NOT a
# heading-prefix is never altered, and later lines (the artifact lands only on
# line 1) are untouched.
#
# Idiom mirrors test-codeql-veto.sh: contract-grep the real script for the fix
# markers AND in-order placement, then mirror the parse functions verbatim and
# simulate them against fixtures (clean + prefixed) to prove behavior. If the
# parse functions in review-pr.sh change, copy the new versions here.
#
# Bead: gm-mq5in (discovered-from gm-mk95b live acceptance run).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

WORK="$(mpr_test_tmpdir)"

# ---------------------------------------------------------------------------
# Functions mirrored VERBATIM from commands/review-pr.sh (keep in sync).
# If the originals change, copy the new versions here.
# ---------------------------------------------------------------------------
sanitize_capture_output() {
    local file="$1"
    [[ -s "$file" ]] || return 0
    sed -i '1s/^\[[0-9]\{1,2\}:[0-9][0-9]:[0-9][0-9]\][[:space:]]*\(##[[:space:]]\)/\1/' "$file"
}

# Current (hardened) parser — mirrors commands/review-pr.sh after gm-j3zn6.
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

# The HISTORICAL unhardened parser, kept ONLY to characterize the original
# gm-mq5in bug. review-pr.sh no longer contains this shape (gm-j3zn6 hardened
# it), so the bug-reproduction case below must use this copy explicitly rather
# than the mirror above — otherwise it would silently stop testing anything.
extract_section_unhardened() {
    local file="$1"
    local heading="$2"
    awk -v heading="$heading" '
        $0 == heading { in_section=1; next }
        /^## / && in_section { exit }
        in_section { print }
    ' "$file"
}

extract_single_line_unhardened() {
    extract_section_unhardened "$1" "$2" | sed '/^[[:space:]]*$/d' | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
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

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------
# A representative, well-formed synthesis output whose FIRST line is the
# `## Category` heading (the shape that triggers the bug when prefixed).
write_clean_fixture() {
    local f="$1"
    cat >"$f" <<'EOF'
## Category
request-changes

## Confidence
high

## Top Findings
- Broken link introduced in docs/getting-started/quickstart.md
- Missing test for the new path

## Contributor Draft
Thanks for the PR! One small thing before we can merge.
EOF
}

# Same content, but with the capture-boundary artifact glued to line 1 — what
# claude-fallback's local fallthrough actually produces.
write_prefixed_fixture() {
    local f="$1"
    write_clean_fixture "$f"
    # Prepend "[14:04:08] " to line 1 ONLY (the real artifact's scope).
    sed -i '1s/^/[14:04:08] /' "$f"
}

# ===========================================================================
# Contract checks against the REAL script
# ===========================================================================

# The fix function exists in review-pr.sh.
case_contract_sanitize_defined() {
    if ! grep -q 'sanitize_capture_output()' "$REVIEW_PR"; then
        record_fail "contract_sanitize_defined" \
            "review-pr.sh no longer defines sanitize_capture_output() (gm-mq5in fix removed?)"
        return
    fi
    record_pass "contract_sanitize_defined"
}

# It is actually CALLED on the synthesis output, and the sed targets line 1
# with the heading-glued timestamp pattern (not a no-op stub).
case_contract_sanitize_called_with_pattern() {
    local missing=()
    grep -q 'sanitize_capture_output "\$SYNTHESIS_OUT"' "$REVIEW_PR" \
        || missing+=("call sanitize_capture_output \"\$SYNTHESIS_OUT\"")
    grep -Eq "sed -i '1s/\^.*\[0-9\].*##" "$REVIEW_PR" \
        || missing+=("line-1 timestamp-strip sed targeting a ## heading")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "contract_sanitize_called_with_pattern" \
            "missing markers in review-pr.sh: ${missing[*]}"
        return
    fi
    record_pass "contract_sanitize_called_with_pattern"
}

# The sanitize MUST run before the first extraction, or it can't help.
case_contract_sanitize_before_parse() {
    local call_line cat_line
    call_line="$(grep -n 'sanitize_capture_output "\$SYNTHESIS_OUT"' "$REVIEW_PR" | head -n1 | cut -d: -f1)"
    cat_line="$(grep -n 'CATEGORY="\$(extract_single_line "\$SYNTHESIS_OUT" "## Category")"' "$REVIEW_PR" | head -n1 | cut -d: -f1)"
    if [[ -z "$call_line" || -z "$cat_line" ]]; then
        record_fail "contract_sanitize_before_parse" \
            "could not locate sanitize call ($call_line) and/or CATEGORY extraction ($cat_line)"
        return
    fi
    if (( call_line >= cat_line )); then
        record_fail "contract_sanitize_before_parse" \
            "sanitize call (line $call_line) does not precede CATEGORY extraction (line $cat_line)"
        return
    fi
    record_pass "contract_sanitize_before_parse"
}

# ===========================================================================
# Behavior simulation against fixtures
# ===========================================================================

# Characterize the ORIGINAL bug: with the historical unhardened parser and no
# sanitize, a prefixed line-1 heading yields an empty (invalid) category. Uses
# extract_section_unhardened deliberately — the current parser is hardened, so
# running this through the live mirror would assert nothing.
case_bug_reproduces_without_sanitize() {
    local f="$WORK/bug.md"
    write_prefixed_fixture "$f"
    local cat
    cat="$(extract_single_line_unhardened "$f" "## Category")"   # no sanitize, historical parser
    if [[ -n "$cat" ]] && valid_category "$cat"; then
        record_fail "bug_reproduces_without_sanitize" \
            "expected empty/invalid category from the unhardened parser without sanitize, but got '$cat' (fixture stale?)"
        return
    fi
    record_pass "bug_reproduces_without_sanitize"
}

# gm-j3zn6 defense in depth: the CURRENT parser is hardened, so it recovers a
# prefixed heading even if the sanitize never ran. This is what keeps the three
# extract_section copies in the pack from drifting apart again.
case_hardened_parser_recovers_without_sanitize() {
    local f="$WORK/hardened.md"
    write_prefixed_fixture "$f"
    local cat
    cat="$(extract_single_line "$f" "## Category")"   # no sanitize, current parser
    if [[ "$cat" != "request-changes" ]]; then
        record_fail "hardened_parser_recovers_without_sanitize" \
            "hardened extract_section should recover a prefixed heading unaided; got '$cat'"
        return
    fi
    record_pass "hardened_parser_recovers_without_sanitize"
}

# gm-j3zn6 contract: review-pr.sh's extract_section must carry the _strip()
# hardening, keeping it identical to run-pr.sh's copy.
case_contract_extract_section_hardened() {
    if ! grep -q 'function _strip(s)' "$REVIEW_PR"; then
        record_fail "contract_extract_section_hardened" \
            "review-pr.sh's extract_section lost its _strip() hardening (gm-j3zn6) — the three copies have drifted again"
        return
    fi
    record_pass "contract_extract_section_hardened"
}

# gm-j3zn6 contract: the INTAKE capture boundary is sanitized too, not just
# synthesis. This is the whole point of the bead — a prefixed intake heading
# parsed to "" and was misread as a failed reviewer.
case_contract_intake_sanitized() {
    if ! grep -q 'sanitize_capture_output "\$out_file"' "$REVIEW_PR"; then
        record_fail "contract_intake_sanitized" \
            "review-pr.sh no longer sanitizes intake reviewer output in finalize_reviewer (gm-j3zn6)"
        return
    fi
    # And it must run AFTER the reviewer is reaped — sed -i on a file the
    # reviewer is still writing is a race.
    local wait_line san_line
    wait_line="$(grep -n 'wait "\$pid" || rc=\$?' "$REVIEW_PR" | head -n1 | cut -d: -f1)"
    san_line="$(grep -n 'sanitize_capture_output "\$out_file"' "$REVIEW_PR" | head -n1 | cut -d: -f1)"
    if [[ -z "$wait_line" || -z "$san_line" ]]; then
        record_fail "contract_intake_sanitized" \
            "could not locate the reap ($wait_line) and/or the intake sanitize ($san_line)"
        return
    fi
    if (( san_line <= wait_line )); then
        record_fail "contract_intake_sanitized" \
            "intake sanitize (line $san_line) must run AFTER the reviewer is reaped (line $wait_line) — sed -i would race the writer"
        return
    fi
    record_pass "contract_intake_sanitized"
}

# The fix: WITH sanitize, the prefixed fixture parses to the real category.
case_prefixed_parses_after_sanitize() {
    local f="$WORK/fixed.md"
    write_prefixed_fixture "$f"
    sanitize_capture_output "$f"
    local cat
    cat="$(extract_single_line "$f" "## Category")"
    if [[ "$cat" != "request-changes" ]] || ! valid_category "$cat"; then
        record_fail "prefixed_parses_after_sanitize" \
            "expected 'request-changes' after sanitize, got '$cat'"
        return
    fi
    record_pass "prefixed_parses_after_sanitize"
}

# Regression: a clean (un-prefixed) fixture is unchanged by sanitize and still
# parses — the happy path must not break.
case_clean_unaffected() {
    local f="$WORK/clean.md"
    write_clean_fixture "$f"
    local before after cat
    before="$(cat "$f")"
    sanitize_capture_output "$f"
    after="$(cat "$f")"
    cat="$(extract_single_line "$f" "## Category")"
    if [[ "$before" != "$after" ]]; then
        record_fail "clean_unaffected" "sanitize mutated a clean fixture (should be a no-op)"
        return
    fi
    if [[ "$cat" != "request-changes" ]]; then
        record_fail "clean_unaffected" "clean fixture failed to parse, got '$cat'"
        return
    fi
    record_pass "clean_unaffected"
}

# Later sections survive: the artifact only lands on line 1, so Confidence
# (deeper in the doc) must parse correctly in the prefixed-then-sanitized case.
case_later_section_parses() {
    local f="$WORK/later.md"
    write_prefixed_fixture "$f"
    sanitize_capture_output "$f"
    local conf findings
    conf="$(extract_single_line "$f" "## Confidence")"
    findings="$(extract_section "$f" "## Top Findings" | sed '/^[[:space:]]*$/d' | wc -l | tr -d ' ')"
    if [[ "$conf" != "high" ]]; then
        record_fail "later_section_parses" "expected confidence 'high', got '$conf'"
        return
    fi
    if [[ "$findings" != "2" ]]; then
        record_fail "later_section_parses" "expected 2 Top Findings lines, got '$findings'"
        return
    fi
    record_pass "later_section_parses"
}

# Safety: a legitimate line-1 timestamp that is NOT a heading-prefix must be
# left intact — the substitution requires a `## ` heading to follow.
case_non_heading_timestamp_untouched() {
    local f="$WORK/nonheading.md"
    printf '[14:04:08] starting review of the diff\n## Category\nauto-merge\n' >"$f"
    sanitize_capture_output "$f"
    local line1 cat
    line1="$(head -n1 "$f")"
    cat="$(extract_single_line "$f" "## Category")"
    if [[ "$line1" != "[14:04:08] starting review of the diff" ]]; then
        record_fail "non_heading_timestamp_untouched" \
            "sanitize altered a non-heading line-1 timestamp: '$line1'"
        return
    fi
    # And the real heading (on line 2, unprefixed) still parses.
    if [[ "$cat" != "auto-merge" ]]; then
        record_fail "non_heading_timestamp_untouched" "expected 'auto-merge', got '$cat'"
        return
    fi
    record_pass "non_heading_timestamp_untouched"
}

# Variant: the proxy could glue the timestamp with no space ("[..]## Category").
case_no_space_prefix_parses() {
    local f="$WORK/nospace.md"
    write_clean_fixture "$f"
    sed -i '1s/^/[14:04:08]/' "$f"   # no trailing space before "##"
    sanitize_capture_output "$f"
    local cat
    cat="$(extract_single_line "$f" "## Category")"
    if [[ "$cat" != "request-changes" ]]; then
        record_fail "no_space_prefix_parses" "expected 'request-changes', got '$cat'"
        return
    fi
    record_pass "no_space_prefix_parses"
}

# Empty file is a safe no-op (sanitize must not error under set -e).
case_empty_file_noop() {
    local f="$WORK/empty.md"
    : >"$f"
    if sanitize_capture_output "$f"; then
        record_pass "empty_file_noop"
    else
        record_fail "empty_file_noop" "sanitize returned non-zero on an empty file (would abort under set -e)"
    fi
}

# ---------------------------------------------------------------------------
# critical_path_change_parse (gm-z7bfq) — WHY the answer is missing, recorded
# apart from the answer.
#
# `critical_path_change: ""` was carrying four distinct meanings at once: a
# synthesis that ran and dropped the section, one that answered in a spelling the
# case block does not match, a stack member whose prompt never asked, and a
# pre-ensemble yield that had no ensemble. Telling them apart cost a full
# re-derivation across all 2558 runs on disk; the answer was that the middle two
# were 100% of it and the first had never once happened. This field makes the next
# such question a jq one-liner — and makes a REAL producer defect, which is what
# this bead went looking for and did not find, announce itself the first time it
# occurs instead of hiding among the other three.
# ---------------------------------------------------------------------------

# Mirrored from commands/review-pr.sh (keep in sync).
classify_cpc() {  # $1=synthesis-output file -> "<canon>|<parse-status>"
    local out="$1" raw lc canon parse
    raw="$(extract_single_line "$out" "## Critical Path Change")"
    lc="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "$lc" in
        behavior-preserving*) canon="behavior-preserving" ;;
        fundamental*)         canon="fundamental" ;;
        n/a*|na|none)         canon="n/a" ;;
        *)                    canon="" ;;
    esac
    if [[ -n "$canon" ]]; then
        parse="ok"
    elif grep -qE '^[[:space:]]*## Critical Path Change[[:space:]]*$' "$out" 2>/dev/null; then
        parse="unparsed"
    else
        parse="missing-section"
    fi
    printf '%s|%s' "$canon" "$parse"
}

cpc_fixture() {  # $1=name  $2=body -> path
    local f="$WORK/cpc-$1.md"
    printf '%s\n' "$2" > "$f"
    printf '%s' "$f"
}

case_cpc_classification() {
    local got want name

    # A real answer -> ok, and the canonical value is unchanged. Trailing
    # rationale and odd case must not demote a good answer to a parse failure.
    for spec in \
        'plain|fundamental|fundamental|ok' \
        'rationale|behavior-preserving — refactor only|behavior-preserving|ok' \
        'mixedcase|Fundamental|fundamental|ok' \
        'na|n/a|n/a|ok' \
        'na_docs|N/A — docs only|n/a|ok'
    do
        IFS='|' read -r name body wcanon wparse <<<"$spec"
        got="$(classify_cpc "$(cpc_fixture "$name" "## Category
auto-merge

## Critical Path Change
$body

## Dependencies
none")")"
        want="$wcanon|$wparse"
        if [[ "$got" == "$want" ]]; then record_pass "cpc_$name"
        else record_fail "cpc_$name" "got=$got want=$want"; fi
    done

    # THE PRODUCER DEFECT this bead hunted: the heading IS there, the value is not
    # one we accept. Must be distinguishable from a missing section, because the
    # remedy differs — this one is a one-line widening of the case block, and it
    # needs a human to see the real-world spelling.
    got="$(classify_cpc "$(cpc_fixture unparsed "## Category
auto-merge

## Critical Path Change
probably fine, it is only a refactor

## Dependencies
none")")"
    if [[ "$got" == "|unparsed" ]]; then record_pass "cpc_unparsed_distinguished"
    else record_fail "cpc_unparsed_distinguished" "got=$got want=|unparsed"; fi

    # Heading present but the section is EMPTY — still a producer defect, not a
    # missing section: the model emitted the heading and then said nothing.
    got="$(classify_cpc "$(cpc_fixture empty_section "## Category
auto-merge

## Critical Path Change

## Dependencies
none")")"
    if [[ "$got" == "|unparsed" ]]; then record_pass "cpc_empty_section_is_unparsed"
    else record_fail "cpc_empty_section_is_unparsed" "got=$got want=|unparsed"; fi

    # No heading at all -> missing-section. The synthesis ran but never emitted it.
    got="$(classify_cpc "$(cpc_fixture missing "## Category
auto-merge

## Dependencies
none")")"
    if [[ "$got" == "|missing-section" ]]; then record_pass "cpc_missing_section"
    else record_fail "cpc_missing_section" "got=$got want=|missing-section"; fi

    # A heading that merely MENTIONS the phrase is not the section. Without the
    # anchored match this would be misreported as `unparsed`, sending the next
    # investigator to widen a case block that was never the problem.
    got="$(classify_cpc "$(cpc_fixture lookalike "## Category
auto-merge

## Notes on Critical Path Change Policy
we discussed it

## Dependencies
none")")"
    if [[ "$got" == "|missing-section" ]]; then record_pass "cpc_lookalike_heading_not_counted"
    else record_fail "cpc_lookalike_heading_not_counted" "got=$got want=|missing-section"; fi
}

# CONTRACT: review-pr.sh must actually emit both fields, and the gate must NOT
# consult the diagnostic one — it exists to explain a disposition, never to change
# one. A gate that branched on it would make a debugging aid load-bearing.
case_contract_cpc_parse_recorded() {
    local arch_lib="$PACK_DIR/scripts/arch-hold-lib.sh"
    if grep -q 'critical_path_change_parse: \$critical_path_change_parse' "$REVIEW_PR" \
       && grep -q 'critical_path_change_raw: \$critical_path_change_raw' "$REVIEW_PR"; then
        record_pass "contract_cpc_parse_written_to_decision"
    else
        record_fail "contract_cpc_parse_written_to_decision" \
            "review-pr.sh does not write critical_path_change_parse/_raw into review-decision.json"
    fi
    if grep -q 'critical_path_change_parse' "$arch_lib"; then
        record_fail "contract_cpc_parse_is_diagnostic_only" \
            "arch-hold-lib.sh reads critical_path_change_parse — a diagnostic field must not gate a disposition"
    else
        record_pass "contract_cpc_parse_is_diagnostic_only"
    fi
}

case_contract_sanitize_defined
case_contract_sanitize_called_with_pattern
case_contract_sanitize_before_parse
case_contract_extract_section_hardened
case_contract_intake_sanitized
case_bug_reproduces_without_sanitize
case_hardened_parser_recovers_without_sanitize
case_prefixed_parses_after_sanitize
case_clean_unaffected
case_later_section_parses
case_non_heading_timestamp_untouched
case_no_space_prefix_parses
case_empty_file_noop
case_cpc_classification
case_contract_cpc_parse_recorded

echo
echo "synthesis-parse tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
