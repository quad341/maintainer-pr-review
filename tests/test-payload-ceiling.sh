#!/usr/bin/env bash
#
# test-payload-ceiling.sh — a PR too large to review must be decided BEFORE we
# spend, and the contributor must be told something true.
#
# WHAT WENT WRONG. skip-too-large fired only on GitHub's own refusal (HTTP 406,
# >20k lines). gascity#4878's diff was well under that, fetched fine, and its
# assembled payload came to 1,225,448 characters against codex's 1,048,576
# limit. No gate existed for that, so it went to the ensemble, failed, burned
# five attempts, dead-lettered a MERGEABLE PR — and its author was told nothing.
#
# THE MESSAGE IS THE RISKY PART, so most of this file asserts wording. Three
# claims have each been wrong in a shipped version at some point:
#
#   "it'll get a human summary review"  — promises a quality nobody delivers.
#                                          Too big for our models is too big for
#                                          a person: it gets a skim, not a read.
#   "No action needed from you"          — tells them to sit still when action is
#                                          the only thing that unblocks them.
#   "we'll work out how to take it"      — offers a fallback we cannot perform.
#                                          We cannot split what we cannot read.
#
# And no apology for latency (standing operator rule), and no day-of-week gate
# (the weekend rule was retired 2026-08-23 — defining a weekend across societies
# and timezones is a fool's errand).

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
export PACK_DIR
source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/payload-ceiling-lib.sh
. "$PACK_DIR/scripts/payload-ceiling-lib.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass+1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail+1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_has() { if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "missing: $3"; fi; }
assert_lacks() { if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "MUST NOT contain: $3"; fi; }

# ---- 1. the ceiling ---------------------------------------------------------

assert_eq "ceiling.default" "$(mpr_payload_ceiling)" "1000000"
assert_eq "ceiling.env_override" "$(GC_MPR_MAX_PAYLOAD_CHARS=42 mpr_payload_ceiling)" "42"

mpr_payload_over_ceiling 1200000 1000000 && record_pass "over.above" || record_fail "over.above" "1.2M not flagged"
mpr_payload_over_ceiling  900000 1000000 && record_fail "over.below" "900k wrongly flagged" || record_pass "over.below"
# Exactly at the ceiling is fine — the limit is what we can read, not a warning.
mpr_payload_over_ceiling 1000000 1000000 && record_fail "over.exact" "exact ceiling wrongly flagged" || record_pass "over.exact"

# An unmeasurable payload must NOT eject a PR. Failing closed here would mean a
# stat error silently telling a contributor to split their work.
mpr_payload_over_ceiling ""     1000000 && record_fail "over.empty_is_not_over"   "empty size ejected a PR" || record_pass "over.empty_is_not_over"
mpr_payload_over_ceiling "abc"  1000000 && record_fail "over.garbage_is_not_over" "garbage size ejected a PR" || record_pass "over.garbage_is_not_over"

# Real numbers from gascity#4878.
mpr_payload_over_ceiling 1225448 1000000 && record_pass "over.pr4878_before_exclusion" \
    || record_fail "over.pr4878_before_exclusion" "the actual failing payload was not flagged"
mpr_payload_over_ceiling  164400 1000000 && record_fail "over.pr4878_after_exclusion" \
    "post-exclusion payload wrongly flagged — the PR would be ejected despite being reviewable" \
    || record_pass "over.pr4878_after_exclusion"

# ---- 2. the message: what it MUST say --------------------------------------

BODY="$(mpr_too_large_comment_body payload_over_model_limit octocat 41000 120 29)"

assert_has "body.thanks"            "$BODY" "Thanks for this, @octocat"
assert_has "body.credits_the_work"  "$BODY" "clearly a lot of work"
assert_has "body.states_the_scale"  "$BODY" "41,000 changed lines across 120 files"
assert_has "body.names_exclusions"  "$BODY" "29 generated file(s) your own CI verifies"
assert_has "body.asks_for_split"    "$BODY" "reopen it as a few smaller PRs"
assert_has "body.split_is_theirs"   "$BODY" "The split would have to come from you"
assert_has "body.says_why_not_us"   "$BODY" "We cannot do it for you"
assert_has "body.honest_about_humans" "$BODY" "does not get a good review from a person either"
assert_has "body.leaves_a_door_open" "$BODY" "cannot be divided"

# ---- 3. the message: what it MUST NOT say ----------------------------------

assert_lacks "body.no_human_review_promise" "$BODY" "human summary review"
assert_lacks "body.no_sit_still"            "$BODY" "No action needed"
assert_lacks "body.no_false_fallback"       "$BODY" "how to take it as it stands"
assert_lacks "body.no_apology_sorry"        "$BODY" "sorry"
assert_lacks "body.no_apology_apolog"       "$BODY" "apolog"
assert_lacks "body.not_punitive_bloated"    "$BODY" "bloated"
assert_lacks "body.not_punitive_should_have" "$BODY" "should have"
# No day-of-week reasoning may leak into contributor-facing text.
for w in weekend Monday Saturday Sunday; do
    assert_lacks "body.no_dayofweek_$w" "$BODY" "$w"
done

# ---- 4. the API-ceiling variant says the same thing -------------------------

API="$(mpr_too_large_comment_body diff_over_api_ceiling octocat "" "" 0)"
assert_has   "api.states_the_limit"   "$API" "20,000-line ceiling"
assert_has   "api.asks_for_split"     "$API" "reopen it as a few smaller PRs"
assert_has   "api.split_is_theirs"    "$API" "The split would have to come from you"
assert_lacks "api.no_human_promise"   "$API" "human summary review"
assert_lacks "api.no_sit_still"       "$API" "No action needed"
# It must NOT invent a line/file count it was never given.
assert_lacks "api.no_phantom_counts"  "$API" "changed lines across"

# gm-itqdzn: a diff_over_api_ceiling report used to ALWAYS name "the 20,000-line
# ceiling", even when it was the BYTE ceiling that tripped (a committed
# dashboard dist bundle: ~1,549 lines, 1.59MB — nowhere near 20k lines). When
# the caller supplies a pre-computed ceiling_desc (the 6th arg), it must
# replace the hardcoded line-ceiling sentence with the real one.
BYTE_DESC="$(mpr_diff_ceiling_desc 1582830 1441 1000000 20000)"
API_BYTES="$(mpr_too_large_comment_body diff_over_api_ceiling octocat "" "" 0 "$BYTE_DESC")"
assert_has   "api.ceiling_desc_names_bytes"     "$API_BYTES" "1.58MB"
assert_has   "api.ceiling_desc_names_byte_ceiling" "$API_BYTES" "1MB byte ceiling"
assert_lacks "api.ceiling_desc_no_bare_20k"     "$API_BYTES" "20,000-line ceiling GitHub"

# Omitting ceiling_desc (existing/older callers) must still fall back to the
# prior generic text — backward compatible.
assert_has   "api.no_ceiling_desc_keeps_fallback" "$API" "20,000-line ceiling GitHub"

# ---- 5. degraded inputs still produce a sane message ------------------------

ANON="$(mpr_too_large_comment_body payload_over_model_limit "" "" "" 0)"
assert_has   "anon.still_thanks"      "$ANON" "Thanks for this —"
assert_lacks "anon.no_empty_handle"   "$ANON" "@ "
assert_lacks "anon.no_zero_excluded"  "$ANON" "0 generated file(s)"
assert_has   "anon.graceful_scale"    "$ANON" "a great many changed lines"

# A leading @ on the handle must not double up.
AT="$(mpr_too_large_comment_body payload_over_model_limit "@octocat" 10 2 0)"
assert_has   "handle.single_at"       "$AT" "@octocat"
assert_lacks "handle.no_double_at"    "$AT" "@@"

# ---- 6. the gate is actually wired into review-pr.sh ------------------------
#
# The lib can be perfect and never called. These are static assertions because
# nothing in this suite executes review-pr.sh (102KB, and it fetches).
RP="$PACK_DIR/commands/review-pr.sh"
grep -q 'mpr_payload_ceiling' "$RP" \
    && record_pass "wired.uses_shared_ceiling" || record_fail "wired.uses_shared_ceiling" "review-pr.sh does not use the shared ceiling"
grep -q 'payload_over_model_limit' "$RP" \
    && record_pass "wired.emits_kind" || record_fail "wired.emits_kind" "review-pr.sh does not tag the too_large kind"
grep -q 'WITHOUT spending a model call' "$RP" \
    && record_pass "wired.before_spend" || record_fail "wired.before_spend" "the gate does not announce it skipped before spending"

# The gate must sit BEFORE the first reviewer launch, or it saves nothing.
gate_line="$(grep -n 'payload ceiling pre-flight' "$RP" | head -1 | cut -d: -f1)"
first_call="$(grep -n 'run_qwen "\$QWEN_OUT"' "$RP" | head -1 | cut -d: -f1)"
if [[ -n "$gate_line" && -n "$first_call" ]] && (( gate_line < first_call )); then
    record_pass "wired.gate_precedes_first_model_call"
else
    record_fail "wired.gate_precedes_first_model_call" "gate=$gate_line first_model_call=$first_call"
fi

# And it must run AFTER the generated-artifact exclusion, or a PR gets called
# too large on the strength of files nobody needed to read.
excl_line="$(grep -n 'mpr_apply_generated_exclusions' "$RP" | head -1 | cut -d: -f1)"
if [[ -n "$excl_line" && -n "$gate_line" ]] && (( excl_line < gate_line )); then
    record_pass "wired.exclusion_precedes_gate"
else
    record_fail "wired.exclusion_precedes_gate" "exclusion=$excl_line gate=$gate_line"
fi

# gm-itqdzn: the LOCAL size ceiling (gate A, gm-l0q35u) used to run BEFORE the
# generated-artifact exclusion — a committed dashboard dist bundle (~1,549
# lines, 1.59MB) tripped the byte ceiling on the strength of a file the repo's
# own CI proves current and excludable. Gate A must now also run AFTER the
# exclusion, exactly like gate B above.
gate_a_line="$(grep -n 'local size ceiling on the final diff' "$RP" | head -1 | cut -d: -f1)"
if [[ -n "$excl_line" && -n "$gate_a_line" ]] && (( excl_line < gate_a_line )); then
    record_pass "wired.exclusion_precedes_gate_a"
else
    record_fail "wired.exclusion_precedes_gate_a" "exclusion=$excl_line gate_a=$gate_a_line"
fi

# ---- 7. no weekend gate anywhere -------------------------------------------
#
# Retired 2026-08-23. A reintroduced day-of-week branch would silently withhold
# contributor messages depending on OUR clock, which is not theirs.
if grep -rInE 'date \+%u|dayofweek|day_of_week' "$PACK_DIR/commands" "$PACK_DIR/scripts" 2>/dev/null | grep -v Binary | head -1 | grep -q .; then
    record_fail "no_weekend_gate.code" "a day-of-week branch is back in commands/ or scripts/"
else
    record_pass "no_weekend_gate.code"
fi
if grep -rIn "weekend" "$PACK_DIR/../../skills/maintainer-pr-review/SKILL.md" 2>/dev/null | grep -q .; then
    record_fail "no_weekend_gate.skill" "SKILL.md still carries the weekend rule"
else
    record_pass "no_weekend_gate.skill"
fi

# ---- 8. mpr_diff_ceiling_desc: names the ceiling that actually tripped -----
#
# gm-z642kx: the skip-too-large mayor mail said "PR diff exceeds the 20k-line
# automated-review ceiling (too_large, ~1441 lines)" — 1441 is nowhere near
# 20k, because it was the 1MB BYTE ceiling that tripped (a renamed minified
# bundle: few lines, hundreds of KB). Real numbers from that run and from
# gm-bypei9's independent repro, both pinned so a regression is caught exactly.

D1="$(mpr_diff_ceiling_desc 1582830 1441 1000000 20000)"   # gm-z642kx
assert_has   "desc.gm_z642kx_names_bytes"    "$D1" "1.58MB"
assert_has   "desc.gm_z642kx_byte_ceiling"   "$D1" "1MB byte ceiling"
assert_has   "desc.gm_z642kx_shows_lines_too" "$D1" "1,441"
assert_lacks "desc.gm_z642kx_no_bare_20k"    "$D1" "20,000-line ceiling GitHub"

D2="$(mpr_diff_ceiling_desc 1656378 2603 1000000 20000)"   # gm-bypei9
assert_has   "desc.gm_bypei9_names_bytes"    "$D2" "1.66MB"
assert_has   "desc.gm_bypei9_shows_lines_too" "$D2" "2,603"

# A genuinely large diff still correctly blames the LINE ceiling, not bytes.
LINES_ONLY="$(mpr_diff_ceiling_desc 500000 59021 1000000 20000)"
assert_has   "desc.lines_only_names_lines"   "$LINES_ONLY" "59,021 lines"
assert_has   "desc.lines_only_names_ceiling" "$LINES_ONLY" "20,000 line ceiling"
assert_lacks "desc.lines_only_no_byte_claim" "$LINES_ONLY" "byte ceiling"

# Both dimensions over: name both, not just one.
BOTH="$(mpr_diff_ceiling_desc 4099169 59021 1000000 20000)"
assert_has "desc.both_names_bytes" "$BOTH" "4.10MB"
assert_has "desc.both_names_lines" "$BOTH" "59,021"

# A disabled dimension (ceiling=0, this pack's convention) is never "tripped".
DISABLED="$(mpr_diff_ceiling_desc 1582830 1441 0 20000)"
assert_lacks "desc.disabled_ceiling_not_tripped" "$DISABLED" "byte ceiling"

# Unmeasurable input (diff fetch failed before any size was known) must not
# fabricate a number — same fail-safe posture as mpr_payload_over_ceiling.
FALLBACK="$(mpr_diff_ceiling_desc "" "" 1000000 20000)"
assert_eq "desc.unmeasurable_is_generic" "$FALLBACK" "diff exceeds the automated-review size ceiling"

# ---- 9. handle_skip_too_large is wired to the new function ------------------
#
# The lib can be perfect and never called. run-pr.sh (large — not executed by
# this suite) must actually read size-stats.json and use mpr_diff_ceiling_desc
# instead of the retired hardcoded "20k-line" / "human summary review" text.
RUN_PR="$PACK_DIR/commands/run-pr.sh"
grep -q 'mpr_diff_ceiling_desc' "$RUN_PR" \
    && record_pass "wired.run_pr_uses_ceiling_desc" || record_fail "wired.run_pr_uses_ceiling_desc" "run-pr.sh does not call mpr_diff_ceiling_desc"
grep -q 'size-stats.json' "$RUN_PR" \
    && record_pass "wired.run_pr_reads_size_stats" || record_fail "wired.run_pr_reads_size_stats" "run-pr.sh does not read size-stats.json"
grep -q '20k-line automated-review ceiling' "$RUN_PR" \
    && record_fail "wired.no_hardcoded_20k_mail" "the old hardcoded mail text is still present" || record_pass "wired.no_hardcoded_20k_mail"
grep -q 'needs a human summary review' "$RUN_PR" \
    && record_fail "wired.no_retired_human_review_text" "retired 'needs a human summary review' text is still present" || record_pass "wired.no_retired_human_review_text"

# ---- 10. handle_skip_too_large does not self-address our own PRs -----------
#
# gm-itqdzn: gastownhall/gascity#6151 — a split-ask comment addressed to
# "@quad341" landed on quad341's own PR. An own-PR skip has no external
# contributor to ask for a split, so the function must check is_our_own_pr
# (scripts/ci-gate-lib.sh) and suppress the contributor-facing comment
# entirely rather than post one addressed to ourselves. Scoped to the
# function body (not grep'd file-wide) the same way
# test-hold-notice-dedup.sh's case_contributor_marker_distinct_from_mayor
# scopes its own checks — is_our_own_pr is also called elsewhere in this file
# for an unrelated merge-block decision.
SKIP_BODY="$(sed -n '/^handle_skip_too_large() {/,/^}/p' "$RUN_PR")"
if [[ -n "$SKIP_BODY" ]] && grep -q 'is_our_own_pr' <<<"$SKIP_BODY"; then
    record_pass "wired.skip_too_large_checks_own_pr"
else
    record_fail "wired.skip_too_large_checks_own_pr" "handle_skip_too_large does not call is_our_own_pr"
fi
# The own-PR result must actually gate the contributor comment post, not just
# be computed and discarded.
if [[ -n "$SKIP_BODY" ]] && grep -q 'is_own_pr' <<<"$SKIP_BODY" \
    && grep -qE 'if \[\[.*is_own_pr.*\]\]; then' <<<"$SKIP_BODY"; then
    record_pass "wired.skip_too_large_own_pr_gates_post"
else
    record_fail "wired.skip_too_large_own_pr_gates_post" "is_own_pr is computed but never used in a post-gating condition"
fi

echo
echo "payload-ceiling: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
