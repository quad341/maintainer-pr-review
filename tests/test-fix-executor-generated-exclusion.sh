#!/usr/bin/env bash
#
# test-fix-executor-generated-exclusion.sh — does the fix-executor context-size
# guard (fix-executor-budget-lib.sh, gm-au1pnl) see a diff already stripped of
# verified-generated content, or does it independently re-measure the raw one?
#
# gm-1g9mr / MAYOR 2026-09-14, re-homed here with a binary deliverable: "Check
# whether the fix-executor budget path (fix-executor-budget-lib.sh,
# status=input_too_large) filters them too. If it does, close this with the
# evidence; if not, extend the same filter there."
#
# THE ANSWER, TRACED THROUGH THE CODE: mpr_fx_run_once (commands/run-pr.sh)
# builds its prompt from `cat "$RUN_DIR/diff.patch"` — the SAME file
# review-pr.sh populated earlier in the SAME run-pr.sh invocation (run_review(),
# sourced near the top of run-pr.sh, always precedes run_fix_executor further
# down). review-pr.sh applies mpr_apply_generated_exclusions to that exact
# file, in place, before anything else reads it (commands/review-pr.sh:703-706,
# gm-itqdzn) — see test-payload-ceiling.sh's wired.exclusion_precedes_gate*
# assertions for that ordering. run-pr.sh never rewrites or re-fetches
# diff.patch afterward (every other reference in that 317KB file is a `cat`).
# So the fix-executor budget check inherits the exclusion for free, with no
# code change needed. This test proves that empirically rather than by trace
# alone, and will fail the day that stops being true.
#
# It exercises the two real library functions end to end (generated-artifacts-
# lib + fix-executor-budget-lib) against a synthetic run dir shaped like a real
# incident — gascity's committed dashboardspa/dist bundles, ~1MB in one line
# (this bead's own measurements ranged 674,671 to 1,397,155 bytes for a single
# file), alongside a small hand-written change, the shape of gm-px4yjr (#5417):
# 25 of 39 changed files were dist bundles inflating a ~866-line real diff. It
# does not execute run-pr.sh itself (317KB, and it clones) — section 4 binds
# this to the real orchestrator the same way test-payload-ceiling.sh's section
# 6 does: a scoped, static assertion that mpr_fx_run_once actually reads the
# file this test filters, and never falls back to the preserved unfiltered copy.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
export PACK_DIR

source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/generated-artifacts-lib.sh
. "$PACK_DIR/scripts/generated-artifacts-lib.sh"
# shellcheck source=../scripts/fix-executor-budget-lib.sh
. "$PACK_DIR/scripts/fix-executor-budget-lib.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass+1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail+1)); }

# ---- a fake gh whose rollup we control (mirrors test-generated-artifacts.sh) -
BIN="$(mktemp -d -p "$MPR_TEST_TMPROOT" bin.XXXXXX)"
ROLLUP="$BIN/rollup.json"
cat > "$BIN/gh" <<EOF
#!/usr/bin/env bash
# only implements: gh pr view -R <repo> <pr> --json statusCheckRollup
cat "$ROLLUP"
EOF
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"

GASCITY="gastownhall/gascity"
CHECK="Preflight / generated artifacts"
printf '{"statusCheckRollup":[{"name":"%s","conclusion":"SUCCESS"}]}\n' "$CHECK" > "$ROLLUP"

# ---- a run dir shaped like a real incident ----------------------------------
RD="$(mktemp -d -p "$MPR_TEST_TMPROOT" run.XXXXXX)"
BIGLINE="$(head -c 1000000 /dev/zero | tr '\0' 'x')"

cat > "$RD/files.txt" <<'EOF'
internal/api/handler_sessions.go
internal/api/dashboardspa/dist/assets/index-FAKE123.js
EOF

{
    printf 'diff --git a/internal/api/handler_sessions.go b/internal/api/handler_sessions.go\n'
    printf 'index 111..222 100644\n--- a/internal/api/handler_sessions.go\n+++ b/internal/api/handler_sessions.go\n@@ -1 +1 @@\n-old handler\n+new handler\n'
    printf 'diff --git a/internal/api/dashboardspa/dist/assets/index-FAKE123.js b/internal/api/dashboardspa/dist/assets/index-FAKE123.js\n'
    printf 'index 333..444 100644\n--- a/internal/api/dashboardspa/dist/assets/index-FAKE123.js\n+++ b/internal/api/dashboardspa/dist/assets/index-FAKE123.js\n@@ -1 +1 @@\n-old bundle\n+%s\n' "$BIGLINE"
} > "$RD/diff.patch"

# A real fix-executor prompt is prompt-template + fix plan + review summary +
# this heading + the diff (commands/run-pr.sh:2744-2768). Only the part that
# scales with diff size matters here — the fixed scaffold is a few hundred
# bytes either way and does not change which side of the ~640KB ceiling the
# total lands on.
assemble_prompt_bytes() {
    { printf 'FIX PLAN\n\nfix the thing\n\nREVIEW SUMMARY\n\nlooks fine otherwise\n\nORIGINAL DIFF\n```diff\n'
      cat "$RD/diff.patch"
      printf '```\n'
    } | wc -c | tr -d '[:space:]'
}

# ---- 1. before exclusion: the raw diff trips the fix-executor ceiling -------
RAW_BYTES="$(assemble_prompt_bytes)"
if fix_executor_input_too_large "$RAW_BYTES"; then
    record_pass "raw.trips_fix_executor_ceiling"
else
    record_fail "raw.trips_fix_executor_ceiling" "raw prompt ($RAW_BYTES bytes) fit under the ceiling — fixture too small to be meaningful"
fi

# ---- 2. apply the SAME exclusion review-pr.sh applies (review-pr.sh:704) ----
mpr_apply_generated_exclusions "$RD" "$GASCITY" 1 2>/dev/null

POST_FILTER_DIFF_BYTES="$(wc -c < "$RD/diff.patch" | tr -d '[:space:]')"
if (( POST_FILTER_DIFF_BYTES < 10000 )); then
    record_pass "exclusion.bundle_removed"
else
    record_fail "exclusion.bundle_removed" "diff.patch still $POST_FILTER_DIFF_BYTES bytes after exclusion — fake bundle likely not dropped"
fi
grep -q "new handler" "$RD/diff.patch" \
    && record_pass "exclusion.handwritten_kept" || record_fail "exclusion.handwritten_kept" "hand-written hunk was dropped"

# ---- 3. after exclusion: the SAME shape of prompt now fits ------------------
#
# The actual question mayor asked: does fix-executor's budget check,
# completely unmodified, see the smaller file? It reads $RUN_DIR/diff.patch —
# mpr_apply_generated_exclusions overwrote that file in place, so yes.
FILTERED_BYTES="$(assemble_prompt_bytes)"
if fix_executor_input_too_large "$FILTERED_BYTES"; then
    record_fail "filtered.fits_fix_executor_ceiling" "post-exclusion prompt ($FILTERED_BYTES bytes) STILL too large — the fix-executor budget path does NOT inherit review-pr's exclusion; gm-1g9mr's fix is still needed"
else
    record_pass "filtered.fits_fix_executor_ceiling"
fi

echo "  ($RAW_BYTES raw prompt bytes -> $FILTERED_BYTES filtered prompt bytes; fix-executor ceiling $(fix_executor_max_input_tokens) tokens)"

# ---- 4. static wiring: run-pr.sh's fix-executor reads the SAME shared file --
#
# The library math above can be perfect and still not describe production if
# mpr_fx_run_once ever stops reading $RUN_DIR/diff.patch (e.g. switches to the
# preserved diff.full.patch, or re-fetches its own copy). Line-range scoped to
# the function (not grep'd file-wide) since diff.patch is referenced elsewhere
# in this 317KB file for unrelated reasons — same reasoning test-payload-
# ceiling.sh gives for scoping its handle_skip_too_large checks.
RUNPR="$PACK_DIR/commands/run-pr.sh"
FX_START="$(grep -n '^mpr_fx_run_once() {' "$RUNPR" | head -1 | cut -d: -f1)"
FX_END="$(grep -n '^run_verifier() {' "$RUNPR" | head -1 | cut -d: -f1)"

FX_DIFF_LINE="$(grep -Fn 'cat "$RUN_DIR/diff.patch"' "$RUNPR" \
    | awk -F: -v lo="${FX_START:-0}" -v hi="${FX_END:-0}" '$1+0>lo && $1+0<hi {print $1; exit}')"
if [[ -n "$FX_START" && -n "$FX_END" && -n "$FX_DIFF_LINE" ]]; then
    record_pass "wiring.fx_reads_shared_diff_patch"
else
    record_fail "wiring.fx_reads_shared_diff_patch" "mpr_fx_run_once (lines ${FX_START:-?}-${FX_END:-?}) has no cat \"\$RUN_DIR/diff.patch\""
fi

FX_FULLPATCH_LINE="$(grep -Fn 'diff.full.patch' "$RUNPR" \
    | awk -F: -v lo="${FX_START:-0}" -v hi="${FX_END:-0}" '$1+0>lo && $1+0<hi {print $1; exit}')"
if [[ -z "$FX_FULLPATCH_LINE" ]]; then
    record_pass "wiring.fx_does_not_read_unfiltered_copy"
else
    record_fail "wiring.fx_does_not_read_unfiltered_copy" "mpr_fx_run_once references diff.full.patch at line $FX_FULLPATCH_LINE (the preserved UNFILTERED backup) — would bypass the exclusion"
fi

echo
echo "fix-executor-generated-exclusion: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
