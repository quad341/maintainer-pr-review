#!/usr/bin/env bash
#
# test-flag-reason-parse.sh — guard extract_flag_reason in commands/review-pr.sh
# (ga-j8x86i), the shared REASON parser for every synthesis section specified as
# "one of: no | yes / If yes, add one line naming the ..." — today
# `## Ambiguous` and `## Escalation Topic`.
#
# THE DEFECT THIS LOCKS DOWN. Synthesis writes the reason in either of two
# forms, and both are legal because every flag parser matches a LEADING yes
# (`yes[^a-z]*`) precisely so an inline rationale is tolerated:
#
#     ## Ambiguous                      ## Ambiguous
#     yes                               yes — bundled unrelated concerns
#     bundled unrelated concerns
#     ^ two-line                        ^ inline
#
# The old parse read "everything after line 1", which is right for the two-line
# form and discards the WHOLE reason for the inline form. Four operator holds
# (#3885 #4063 #4690 #4736) therefore rendered as the content-free boilerplate
# "scope/intent mismatch flagged by synthesis" while synthesis had written a
# specific, well-argued line — #3885's was verbatim the design call the operator
# independently judged a legitimate hold. The holds were never spurious; the
# reasons were dropped at parse. Any regression here silently strips an operator
# notice back to boilerplate, so this file is the tripwire.
#
# Two-part guard (mirrors test-escalation-flag.sh): (1) contract-grep the real
# script for the wiring; (2) LIFT the function from review-pr.sh and simulate.
# Lifted, not mirrored, deliberately — a copy of this parser is exactly how the
# `## Escalation Topic` fix (gm-j3zn6) came to be applied to one of two
# identical call sites and not the other.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
source "$TEST_DIR/lib/tmp.sh"   # leak-free temp root; bare mktemp -d is banned here

pass=0; fail=0
ok(){ echo "  ok   $1"; pass=$((pass + 1)); }
no(){ echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
eq(){ [[ "$3" == "$2" ]] && ok "$1" || no "$1" "expected '$2' got '$3'"; }
has(){ grep -qF -- "$2" "$REVIEW_PR" && ok "$1" || no "$1" "review-pr.sh missing: $2"; }
hasnt(){ grep -qF -- "$2" "$REVIEW_PR" && no "$1" "review-pr.sh still contains: $2" || ok "$1"; }

# ---- contract: BOTH flag+reason sections go through the shared parser ----
has contract_ambiguity_uses_shared  'AMBIGUITY_LINE="$(extract_flag_reason "$SYNTHESIS_OUT" "## Ambiguous")"'
has contract_escalation_uses_shared 'ESCALATION_REASON="$(extract_flag_reason "$SYNTHESIS_OUT" "## Escalation Topic")"'
has contract_ambiguity_gap_named    '(synthesis raised the ambiguity flag but supplied no reason text'
has contract_escalation_gap_named   '(synthesis raised the escalation flag but supplied no topic text'
# The regression itself: neither section may go back to "everything after line 1".
hasnt contract_no_tail_plus_2       '| sed '\''/^[[:space:]]*$/d'\'' | tail -n +2 \'

# ---- behavior: lift the real functions and simulate ----
extract_section() {
    local file="$1" heading="$2"
    awk -v heading="$heading" '
        function _strip(s) { sub(/^\[[0-9:]+\][[:space:]]*/, "", s); return s }
        _strip($0) == heading { in_section=1; next }
        _strip($0) ~ /^## / && in_section { exit }
        in_section { print }
    ' "$file"
}
lifted="$(awk '/^extract_flag_reason\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$REVIEW_PR")"
if [[ -z "$lifted" ]]; then
    echo "  FAIL lift_extract_flag_reason — not found in review-pr.sh"
    exit 1
fi
eval "$lifted"

W="$(mpr_test_tmpdir flagreason)"
mk(){ printf '%s\n' "$2" > "$W/$1"; }
amb(){ extract_flag_reason "$W/$1" '## Ambiguous'; }

R='bundled unrelated concerns: a deps bump and a GC sweep'

# The two shapes that matter most, both from real #4498 / #4736 output.
mk two_line "## Ambiguous
yes
$R

## Next"
mk inline_em "## Ambiguous
yes — $R

## Next"
eq two_line_form   "$R" "$(amb two_line)"    # regression guard: must keep working
eq inline_em_dash  "$R" "$(amb inline_em)"   # ga-j8x86i: was ""

# Every separator synthesis has been observed to use after the flag token.
for sep_name in colon hyphen en_dash comma space; do
    case "$sep_name" in
        colon)   sep=':' ;;
        hyphen)  sep='-' ;;
        en_dash) sep='–' ;;
        comma)   sep=',' ;;
        space)   sep='' ;;
    esac
    mk "sep_$sep_name" "## Ambiguous
yes${sep} $R

## Next"
    eq "inline_sep_$sep_name" "$R" "$(amb "sep_$sep_name")"
done

# Inline headline PLUS elaboration lines — keep both, in order.
mk both "## Ambiguous
yes — $R
The operator should decide whether to split.

## Next"
eq inline_plus_continuation "$R The operator should decide whether to split." "$(amb both)"

# Multiple continuation lines join with single spaces (two-line form).
mk multi "## Ambiguous
yes
first clause.
second clause.

## Next"
eq two_line_multiline "first clause. second clause." "$(amb multi)"

# Empty results — these are what make the "named gap" fallback fire rather than
# letting a consumer render "" as nothing.
mk bare_yes "## Ambiguous
yes

## Next"
mk plain_no "## Ambiguous
no

## Next"
mk absent "## Category
auto-merge

## Next"
eq bare_yes_is_empty "" "$(amb bare_yes)"
eq plain_no_is_empty "" "$(amb plain_no)"
eq absent_is_empty   "" "$(amb absent)"

# A `no` carrying trailing prose must not leak that prose as a reason... but it
# also must not crash. Reason text is only ever consumed when the flag is yes.
mk no_with_text "## Ambiguous
no — single coherent change

## Next"
eq no_with_inline_text "single coherent change" "$(amb no_with_text)"

# extract_section strips [HH:MM:SS] log prefixes; the reason parser must survive
# a timestamped transcript (that is why the lift keeps the real extract_section).
mk stamped "[10:22:31] ## Ambiguous
[10:22:31] yes — $R

[10:22:32] ## Next"
eq timestamped_transcript "$R" "$(amb stamped)"

# Same parser, other section — proves the two cannot drift apart again.
mk esc "## Escalation Topic
yes: new gc.model contract surface

## Next"
eq escalation_inline_colon "new gc.model contract surface" \
   "$(extract_flag_reason "$W/esc" '## Escalation Topic')"

echo "  ---- $pass passed, $fail failed"
[[ $fail -eq 0 ]]
