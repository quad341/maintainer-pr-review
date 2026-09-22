#!/usr/bin/env bash
#
# test-fix-executor-noop-status.sh — regression guard for the fix-executor
# no-op status disambiguation (bead gm-5r2s, fixed in 05007b8; extended for
# bead gm-31onxy).
#
# THE BUG (systemic, confirmed on gascity #2949 + #2982): when the executor
# model correctly produces NO committable change — a publish-only or
# CI-flake-rerun fix plan, where the remaining push/rerun/merge is the caller's
# step by design — it honestly reports `## Status: partial`. run_fix_executor
# only accepted the literal `applied` as a successful no-op, so `partial` fell
# through to exit 3 -> no_changes -> return 1 (failure). The fix-merge retry
# ladder then re-ran, got the identical `partial`, and escalated "executor
# failed twice" into a FALSE human-hold. The fix accepts `partial` as a no-op
# success under the SAME safety conditions an `applied` no-op is accepted.
#
# THE FOLLOW-ON BUG (gm-31onxy, confirmed twice on gascity #5347): the same
# false-abort shape recurs for a fix plan whose actionable items are entirely
# off-repo/maintainer-side (e.g. rerun/merge via the UI). The model verified
# the PR was ready and wrote a complete report, but `applied`/`partial`/
# `aborted`/`error` had no accurate slot for "verified complete, zero in-repo
# edits by design" — the model's honest answer fell through as `aborted`,
# scored a failure, and burned the same retry-ladder -> false-human-hold path.
# The fix adds a fifth model-facing status, `plan_complete_no_edits`, accepted
# as a no-op success on its OWN exit code (9, not folded into 0/"applied", so
# fix-executor.json never claims a commit was made or pushed).
#
# This file pins both fixes — neither commit shipped a test on its own:
#
#   A. UNIT     — the REAL `## Status` awk parser, extracted from run-pr.sh and
#                 driven against report fixtures. Catches parser regressions
#                 (section bleed, blank-line handling, case folding) on the
#                 actual code, not a copy.
#   B. CONTRACT — grep-based wiring assertions on commands/run-pr.sh: the
#                 no-op-success accept set is exactly {applied, partial}, PLUS
#                 plan_complete_no_edits accepted separately on exit 9; the
#                 decision sits INSIDE the no-staged-changes branch; the
#                 model-failure (exit 4) and unresolved-conflict (exit 5)
#                 guards precede it so a real abort is never mistaken for a
#                 clean no-op; the fall-through is exit 3; and exit
#                 0/3/9 map to applied(return 0)/no_changes(return
#                 1)/plan_complete_no_edits(return 0). Fails if a refactor
#                 unwires any of it.
#   C. POLICY   — behavioral truth table over the real parser: applied|partial
#                 -> success, aborted|error|empty|garbled -> failure. Section B
#                 guarantees run-pr.sh's source still encodes this exact set.
#
# Hermetic: pure awk/grep/string logic in a tmpdir. No network, clone, model,
# or clock dependence.
#
# Exits 0 only if every assertion passes.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

[[ -f "$RUN_PR" ]] || { echo "FATAL: missing $RUN_PR" >&2; exit 2; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-noopstatus-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
record_pass() { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
record_fail() { fail=$((fail + 1)); printf 'FAIL: %s — %s\n' "$1" "${2:-}"; }
assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected [$2] got [$3]"; fi
}

# ---------------------------------------------------------------------------
# A. UNIT — the REAL `## Status` awk parser, extracted from run-pr.sh
# ---------------------------------------------------------------------------
# Pull the awk program body out of run_fix_executor (the lines between
# `model_status="$(awk '` and `' "$report_file"`) so the test drives the
# ACTUAL parser. If the structure moves and extraction fails, AWK_PROG is empty
# and the parser tests fail loudly — a signal to re-confirm + update this test,
# not to delete it.
AWK_PROG="$(awk '
  /model_status="\$\(awk/ {grab=1; next}
  grab && /"\$report_file"/ {grab=0}
  grab {print}
' "$RUN_PR")"

if [[ -n "$AWK_PROG" ]]; then
    record_pass "parser_extracted_from_source"
else
    record_fail "parser_extracted_from_source" "could not locate the ## Status awk in run-pr.sh"
fi

# Faithful to the source pipeline: `awk ... "$report_file" 2>/dev/null | tr`.
parse_status() { awk "$AWK_PROG" "$1" 2>/dev/null | tr -d '[:space:]'; }

# The executor prompt (scripts/fix-executor-prompt.txt) tells the model to emit
# the header on its own line with the value on the NEXT line:
#     ## Status
#     <applied | partial | aborted | error>
# So fixtures use that own-line shape (NOT a `## Status: x` colon form).

# THE bug case: a publish-only no-op reports partial, with later sections.
cat > "$TMP/partial.md" <<'MD'
## Status
partial

## Changes Made
- nothing to commit; push is the caller's step

## Verification
- branch already in target state
MD
assert_eq "parse.partial"        "partial" "$(parse_status "$TMP/partial.md")"

cat > "$TMP/applied.md" <<'MD'
## Status
applied

## Commit
abc1234
MD
assert_eq "parse.applied"        "applied" "$(parse_status "$TMP/applied.md")"

# gm-31onxy: the plan's actionable items are entirely off-repo/maintainer-side
# (rerun/merge via the UI, coordination elsewhere) — a complete, verified run
# with zero in-repo edits by design, not an abort.
cat > "$TMP/plan_complete_no_edits.md" <<'MD'
## Status
plan_complete_no_edits

## Changes Made
- none; the plan's actionable items are entirely outside this repo

## Verification
- go test ./... (pass, pre-existing)
- go vet ./... (clean)

## Commit
none
MD
assert_eq "parse.plan_complete_no_edits" "plan_complete_no_edits" "$(parse_status "$TMP/plan_complete_no_edits.md")"

cat > "$TMP/aborted.md" <<'MD'
## Status
aborted

## Notes
- nothing safe to do
MD
assert_eq "parse.aborted"        "aborted" "$(parse_status "$TMP/aborted.md")"

cat > "$TMP/error.md" <<'MD'
## Status
error
MD
assert_eq "parse.error"          "error" "$(parse_status "$TMP/error.md")"

# tolower(): an upper/mixed-case value normalizes.
cat > "$TMP/upper.md" <<'MD'
## Status
PARTIAL
MD
assert_eq "parse.uppercase_folds" "partial" "$(parse_status "$TMP/upper.md")"

# tr -d "[:space:]": surrounding whitespace on the value line is stripped.
printf '## Status\n   partial   \n' > "$TMP/ws.md"
assert_eq "parse.whitespace_stripped" "partial" "$(parse_status "$TMP/ws.md")"

# Empty Status section (blank line, then the next header) -> "" (the
# `/^## / && in_section { exit }` rule fires before any value is printed).
cat > "$TMP/emptysec.md" <<'MD'
## Status

## Changes Made
- x
MD
assert_eq "parse.empty_section_blank"  "" "$(parse_status "$TMP/emptysec.md")"

# Status header immediately followed by the next header, no blank line -> "".
cat > "$TMP/emptysec2.md" <<'MD'
## Status
## Changes Made
- x
MD
assert_eq "parse.empty_section_adjacent" "" "$(parse_status "$TMP/emptysec2.md")"

# No Status section at all -> "".
cat > "$TMP/nostatus.md" <<'MD'
## Changes Made
- x

## Verification
- ok
MD
assert_eq "parse.missing_section"  "" "$(parse_status "$TMP/nostatus.md")"

# Status need not be the first section — the parser scans for it anywhere.
cat > "$TMP/notfirst.md" <<'MD'
## Plan
- do the thing

## Status
partial
MD
assert_eq "parse.status_not_first" "partial" "$(parse_status "$TMP/notfirst.md")"

# Only the FIRST value line is taken (then exit) — a second status-like line
# below does not override.
cat > "$TMP/firstwins.md" <<'MD'
## Status
applied
also applied later, ignore me
MD
assert_eq "parse.first_value_wins" "applied" "$(parse_status "$TMP/firstwins.md")"

# Empty report file -> "".
: > "$TMP/blank.md"
assert_eq "parse.blank_file"       "" "$(parse_status "$TMP/blank.md")"

# ---------------------------------------------------------------------------
# B. CONTRACT — run-pr.sh wiring (grep-based; fails if a refactor unwires it)
# ---------------------------------------------------------------------------
# Fixed-string line lookup (anchors contain regex-special chars like [[ and $).
lnF() { grep -Fn -- "$1" "$RUN_PR" | head -n1 | cut -d: -f1; }

# b1: the accept set is EXACTLY {applied, partial} — the heart of gm-5r2s.
PRED='if [[ "$model_status" == "applied" || "$model_status" == "partial" ]]; then'
if [[ -n "$(lnF "$PRED")" ]]; then
    record_pass "accept_set_is_applied_or_partial"
else
    record_fail "accept_set_is_applied_or_partial" "no-op accept predicate not found verbatim (partial dropped?)"
fi

# b2: the decision sits INSIDE the no-staged-changes branch, and its
# fall-through is exit 3. Ordering: cached-quiet guard < accept predicate <
# exit 3. So a no-op success only happens when nothing is staged.
ln_cached="$(lnF 'if git diff --cached --quiet; then')"
ln_pred="$(lnF "$PRED")"
# the exit 3 that follows the predicate (first exit 3 at/after it)
ln_exit3="$(grep -Fn -- 'exit 3' "$RUN_PR" | awk -F: -v p="${ln_pred:-0}" '$1>p {print $1; exit}')"
if [[ -n "$ln_cached" && -n "$ln_pred" && -n "$ln_exit3" \
      && "$ln_cached" -lt "$ln_pred" && "$ln_pred" -lt "$ln_exit3" ]]; then
    record_pass "noop_inside_cached_quiet_then_exit3"
else
    record_fail "noop_inside_cached_quiet_then_exit3" "cached=$ln_cached pred=$ln_pred exit3=$ln_exit3"
fi

# b3: the unresolved-conflict guard (exit 5) precedes the no-op branch, so a
# real abort that left conflict markers fails — never read as a clean no-op.
ln_conflict="$(lnF 'if git diff --name-only --diff-filter=U | grep -q .; then')"
if [[ -n "$ln_conflict" && -n "$ln_pred" && "$ln_conflict" -lt "$ln_pred" ]]; then
    record_pass "conflict_guard_before_noop"
else
    record_fail "conflict_guard_before_noop" "conflict=$ln_conflict pred=$ln_pred"
fi

# b4: the model-call failure guard (exit 4) precedes the no-op branch, so a
# crashed/empty model run fails rather than being scored a no-op success.
ln_exit4="$(grep -Fn -- 'exit 4' "$RUN_PR" | head -n1 | cut -d: -f1)"
if [[ -n "$ln_exit4" && -n "$ln_pred" && "$ln_exit4" -lt "$ln_pred" ]]; then
    record_pass "model_failure_guard_before_noop"
else
    record_fail "model_failure_guard_before_noop" "exit4=$ln_exit4 pred=$ln_pred"
fi

# b5: exit 0 -> status "applied" + return 0 (no-op success is scored success).
#     exit 3 -> status "no_changes" + return 1 (a real abort is scored failure,
#     which is what the retry ladder / human-hold legitimately acts on).
#
# gm-qzfofd: the 0) arm no longer writes `status "applied"` inline — it
# delegates to the shared mpr_fx_write_applied_json() helper (so a resumed
# fix-executor attempt writes the identical shape; see
# test-fix-executor-applied-fields.sh for that helper's own field-shape
# contract). Accept either shape as evidence here: inline text, for the
# arm's other still-inline no-op case below, or the delegation call, so this
# check keeps testing "exit 0 truly maps to an applied result" rather than
# an incidental detail of how that result gets written.
applied_map="$(awk '
  /^        0\)/        {z=1}
  z && (/status "applied"/ || /mpr_fx_write_applied_json/) {seen_applied=1}
  z && /return 0/       {if (seen_applied) {print "ok"; exit}}
  /^        3\)/        {z=0}
' "$RUN_PR")"
assert_eq "exit0_maps_applied_return0" "ok" "${applied_map:-MISSING}"

nochanges_map="$(awk '
  /^        3\)/             {z=1}
  z && /status "no_changes"/ {seen=1}
  z && /return 1/           {if (seen) {print "ok"; exit}}
  /^        4\)/            {z=0}
' "$RUN_PR")"
assert_eq "exit3_maps_no_changes_return1" "ok" "${nochanges_map:-MISSING}"

# b6: the gm-5r2s rationale comment survives — the "why partial is safe here"
# reasoning must not be silently dropped in a future refactor.
if [[ -n "$(lnF 'gm-5r2s:')" ]]; then
    record_pass "rationale_comment_present"
else
    record_fail "rationale_comment_present" "gm-5r2s rationale comment missing from run-pr.sh"
fi

# b7: the plan_complete_no_edits accept branch exists verbatim (gm-31onxy) — a
# THIRD, DISTINCT no-op path. Checked separately from b1's predicate because
# it is deliberately NOT folded into {applied, partial} (see b9/b10 below).
PRED_PCNE='if [[ "$model_status" == "plan_complete_no_edits" ]]; then'
ln_pred_pcne="$(lnF "$PRED_PCNE")"
if [[ -n "$ln_pred_pcne" ]]; then
    record_pass "plan_complete_no_edits_predicate_present"
else
    record_fail "plan_complete_no_edits_predicate_present" "plan_complete_no_edits accept predicate not found verbatim"
fi

# b8: ordering — still inside the same no-staged-changes branch, AFTER the
# applied/partial check (so that check keeps first refusal of the value
# unchanged), with its own exit (9) still preceding the exit 3 fall-through;
# and behind the same conflict/model-failure guards as b3/b4, so a real abort
# is never mistaken for this no-op either.
ln_exit9="$(grep -Fn -- 'exit 9' "$RUN_PR" | awk -F: -v p="${ln_pred_pcne:-0}" '$1>p {print $1; exit}')"
if [[ -n "$ln_cached" && -n "$ln_pred" && -n "$ln_pred_pcne" && -n "$ln_exit9" && -n "$ln_exit3" \
      && "$ln_cached" -lt "$ln_pred" && "$ln_pred" -lt "$ln_pred_pcne" \
      && "$ln_pred_pcne" -lt "$ln_exit9" && "$ln_exit9" -lt "$ln_exit3" ]]; then
    record_pass "plan_complete_no_edits_ordered_before_exit3"
else
    record_fail "plan_complete_no_edits_ordered_before_exit3" "cached=$ln_cached pred=$ln_pred pred_pcne=$ln_pred_pcne exit9=$ln_exit9 exit3=$ln_exit3"
fi

if [[ -n "$ln_conflict" && -n "$ln_pred_pcne" && "$ln_conflict" -lt "$ln_pred_pcne" ]]; then
    record_pass "conflict_guard_before_plan_complete_no_edits"
else
    record_fail "conflict_guard_before_plan_complete_no_edits" "conflict=$ln_conflict pred_pcne=$ln_pred_pcne"
fi

if [[ -n "$ln_exit4" && -n "$ln_pred_pcne" && "$ln_exit4" -lt "$ln_pred_pcne" ]]; then
    record_pass "model_failure_guard_before_plan_complete_no_edits"
else
    record_fail "model_failure_guard_before_plan_complete_no_edits" "exit4=$ln_exit4 pred_pcne=$ln_pred_pcne"
fi

# b9: exit 9 -> status "plan_complete_no_edits" + return 0 (a no-op success,
# same as exit 0, but on its own status string).
pcne_map="$(awk '
  /^        9\)/                          {z=1}
  z && /status "plan_complete_no_edits"/  {seen=1}
  z && /return 0/                         {if (seen) {print "ok"; exit}}
  /^        4\)/                          {z=0}
' "$RUN_PR")"
assert_eq "exit9_maps_plan_complete_no_edits_return0" "ok" "${pcne_map:-MISSING}"

# b10: exit 9's case arm must NEVER also report status "applied". This is
# load-bearing, not cosmetic: order-review-queue.py's fix_commit_of() keys
# specifically off status=="applied" to detect a self-inflicted PR-head move
# (a commit made/pushed by this run). A zero-edit plan_complete_no_edits run
# made no commit, so it must stay off that string even if some future
# "simplification" tries to fold the two success paths back together.
pcne_not_applied="$(awk '
  /^        9\)/           {z=1}
  z && /status "applied"/  {print "BAD"; exit}
  /^        4\)/           {if (z) exit}
' "$RUN_PR")"
assert_eq "exit9_never_reports_applied" "" "${pcne_not_applied:-}"

# b11: the gm-31onxy rationale comment survives.
if [[ -n "$(lnF 'gm-31onxy:')" ]]; then
    record_pass "gm31onxy_rationale_comment_present"
else
    record_fail "gm31onxy_rationale_comment_present" "gm-31onxy rationale comment missing from run-pr.sh"
fi

# ---------------------------------------------------------------------------
# C. POLICY — behavioral truth table over the real parser
# ---------------------------------------------------------------------------
# The orchestrator's no-op decision, expressed once: a parsed status of
# applied|partial|plan_complete_no_edits is a legitimate no-op success (exit 0
# or exit 9 in run_fix_executor); anything else (aborted|error, or
# empty/garbled output) is a real failure (exit 3). Section B
# (accept_set_is_applied_or_partial, plan_complete_no_edits_predicate_present)
# guarantees run-pr.sh's SOURCE still encodes exactly this set, so this table
# tracks the real code. (Whether a success lands on exit 0 vs exit 9 — i.e.
# whether it's allowed to report status "applied" — is a separate, stricter
# question pinned by b9/b10, not this table.)
noop_outcome() {
    local st; st="$(parse_status "$1")"
    case "$st" in
        applied|partial|plan_complete_no_edits) echo success ;;
        *)                                      echo failure ;;
    esac
}

assert_eq "policy.partial_is_success" "success" "$(noop_outcome "$TMP/partial.md")"   # the fix
assert_eq "policy.applied_is_success" "success" "$(noop_outcome "$TMP/applied.md")"
assert_eq "policy.plan_complete_no_edits_is_success" "success" "$(noop_outcome "$TMP/plan_complete_no_edits.md")"   # gm-31onxy
assert_eq "policy.aborted_is_failure" "failure" "$(noop_outcome "$TMP/aborted.md")"
assert_eq "policy.error_is_failure"   "failure" "$(noop_outcome "$TMP/error.md")"
assert_eq "policy.empty_is_failure"   "failure" "$(noop_outcome "$TMP/emptysec.md")"
assert_eq "policy.missing_is_failure" "failure" "$(noop_outcome "$TMP/nostatus.md")"

# A garbled report with no `## Status` section at all -> failure (not a no-op).
cat > "$TMP/garbled.md" <<'MD'
the model produced freeform prose with no status header
and several lines of unrelated text
MD
assert_eq "policy.garbled_is_failure" "failure" "$(noop_outcome "$TMP/garbled.md")"

echo
echo "fix-executor-noop-status tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
