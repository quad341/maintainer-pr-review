#!/usr/bin/env bash
#
# test-escalation-flag.sh — guard the ensemble escalation-topic PRODUCER in
# commands/review-pr.sh (gm-5d2m3 semantic layer). Synthesis emits a
# `## Escalation Topic` section (yes|no); review-pr.sh parses it into a boolean
# .escalation_topic_flag (+ .escalation_topic reason) in review-decision.json,
# which run-pr.sh's arch-significance gate consumes to HARD-HOLD — the semantic
# complement to the deterministic arch-surfaces detector.
#
# Two-part guard (mirrors test-synthesis-parse.sh): (1) contract-grep the real
# script for the parse + leading-yes match + jq emit; (2) mirror the parse
# verbatim and simulate against fixtures. Keep the mirror in sync with
# review-pr.sh.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
ok(){ echo "  ok   $1"; pass=$((pass + 1)); }
no(){ echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
eq(){ [[ "$3" == "$2" ]] && ok "$1" || no "$1" "expected '$2' got '$3'"; }
has(){ grep -qF -- "$2" "$REVIEW_PR" && ok "$1" || no "$1" "review-pr.sh missing: $2"; }

# ---- contract: the producer is wired in the real script ----
has contract_parse_section   'extract_single_line "$SYNTHESIS_OUT" "## Escalation Topic"'
has contract_leading_yes     'yes[^a-z]*'
has contract_jq_arg          '--arg escalation_topic_flag "$ESCALATION_TOPIC_FLAG"'
has contract_jq_emit         'escalation_topic_flag: ($escalation_topic_flag == "true")'

# ---- behavior: mirror the parse VERBATIM from review-pr.sh + simulate ----
extract_section() {
    local file="$1" heading="$2"
    awk -v heading="$heading" '
        $0 == heading { in_section=1; next }
        /^## / && in_section { exit }
        in_section { print }
    ' "$file"
}
extract_single_line() {
    local file="$1" heading="$2"
    extract_section "$file" "$heading" | sed '/^[[:space:]]*$/d' | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}
flag_of() {
    local f="$1" raw lc out
    raw="$(extract_single_line "$f" "## Escalation Topic")"
    lc="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    out=false
    if [[ "$lc" == yes || "$lc" == yes[^a-z]* ]]; then out=true; fi
    echo "$out"
}

W="$(mpr_test_tmpdir)"
printf '## Category\nauto-merge\n\n## Escalation Topic\nyes\n3rd-party pack only\n\n## Contributor Draft\nx\n' > "$W/a"
printf '## Category\nauto-merge\n\n## Escalation Topic\nyes: new gc.model contract\n\n## Contributor Draft\nx\n' > "$W/b"
printf '## Category\nauto-merge\n\n## Escalation Topic\nno\n\n## Contributor Draft\nx\n' > "$W/c"
printf '## Category\nauto-merge\n\n## Contributor Draft\nx\n' > "$W/d"

eq bare_yes_holds      true  "$(flag_of "$W/a")"   # first-line yes, reason on next line
eq inline_yes_holds    true  "$(flag_of "$W/b")"   # "yes: reason" on one line — fail-toward-hold
eq explicit_no_noflag  false "$(flag_of "$W/c")"
eq absent_section_noop false "$(flag_of "$W/d")"   # older prompt without the section -> safe no-op

echo
echo "escalation-flag tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
