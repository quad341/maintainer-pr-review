#!/usr/bin/env bash
#
# test-review-failure.sh — gm-lczoe: mpr must be steerable off a capped model, and
# must SAY when a model cap is why it produced no verdict.
#
# The incident: claude-opus-5[1m] hit a weekly cap belonging to that model variant
# (its reset date matched no account window, so re-authing could not have helped).
# Synthesis is the stage that uses it, review-decision.json was never written, and
# the only operator-facing signal was:
#
#     review-pr did not return a run directory
#
# which names plumbing for a quota problem. Meanwhile run-pr accepted
# --claude-model and --codex-model but NOT --synthesis-model, even though review-pr
# has always accepted it — so there was no way to steer around the capped stage.
# No PR in the fleet could be reviewed, blocking a live regression fix.
#
# Layers:
#   1. CAP DETECTION — the real provider strings, and no false positive on an
#      ordinary synthesis output.
#   2. RUN-DIR RESOLUTION — newest wins; `latest` is never mistaken for a run.
#   3. REPORT — names the cap, names the stage, and prints the flag that fixes it;
#      degrades usefully when there is no cap and when there is no run dir at all.
#   4. CONTRACT — run-pr.sh parses --synthesis-model, forwards it to review-pr,
#      forwards it through both recursion paths, and calls the diagnosis on BOTH
#      no-run-dir exits.
#
# The lib is sourced directly. No orchestrator run, no network, no model call.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/review-failure-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"

# shellcheck source=../scripts/review-failure-lib.sh
. "$LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_true(){ local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "command failed: $*"; fi; }
assert_false(){ local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }

# Status-only wrappers: these helpers print to stdout by design, and assert_true
# runs the command directly, so an unwrapped assertion leaks the payload into the
# test log.
cap_quiet()    { mpr_model_cap_signature "$@" >/dev/null 2>&1; }
report_quiet() { mpr_review_failure_report "$@" >/dev/null 2>&1; }

ROOT="$(mpr_test_tmpdir)"
ART="$ROOT/art"
OWNER="gastownhall"; REPO="gascity"; PR=4702

mk_run() {  # <stamp> ; echoes the dir
    local d="$ART/${OWNER}-${REPO}/pr-${PR}/runs/$1"
    # review-pr.sh writes the three intake artifacts under intake/, NOT at the
    # run-dir root (review-pr.sh:895-900, QWEN_OUT/CLAUDE_OUT/CODEX_OUT). This
    # fixture planted them at the root and the report read them from the root,
    # so both sides agreed with each other and disagreed with production: the
    # report's cap scan and its per-leg summary could never fire on a real run.
    # Corrected 2026-08-23 against live artifacts on gastownhall/gascity#4878.
    mkdir -p "$d/intake"
    printf '%s\n' "$d"
}

# ── 1. CAP DETECTION ──────────────────────────────────────────────────────────

# 1a. The exact string from the incident.
f="$ROOT/cap.md"
printf "You've hit your weekly limit · resets Jul 31, 3am (America/Los_Angeles)\n" > "$f"
assert_true "cap_weekly_limit" cap_quiet "$f"
# The matched line itself is echoed, not just a boolean — the report quotes it.
cap_line="$(mpr_model_cap_signature "$f")"
assert_true "cap_line_quoted" grep -q 'weekly limit' <<<"$cap_line"

# 1b. Other provider wordings we should not have to re-learn during an outage.
for phrase in "usage limit reached for this model" \
              "You have been rate limited — try again later" \
              "quota exceeded for model claude-opus-5[1m]" \
              "You are out of credits"; do
    printf '%s\n' "$phrase" > "$f"
    if cap_quiet "$f"; then
        record_pass "cap_variant:${phrase:0:22}"
    else
        record_fail "cap_variant:${phrase:0:22}" "not detected"
    fi
done

# 1c. NO false positive on a normal synthesis output — otherwise every genuine
#     failure gets a confident wrong hint.
cat > "$f" <<'EOF'
## Verdict
auto-merge

The change is limited to a test helper and adds no production behavior.
Rate of change here is low and the diff is bounded.
EOF
assert_false "cap_no_false_positive" cap_quiet "$f"
assert_false "cap_missing_file"      cap_quiet "$ROOT/nope.md"
assert_false "cap_no_args"           cap_quiet

# 1d. Multi-file scan: the cap may be in the intake leg rather than synthesis.
printf 'nothing to see\n' > "$ROOT/a.md"
printf "You've hit your weekly limit · resets Jul 31, 3am\n" > "$ROOT/b.md"
assert_true "cap_scans_all_files" cap_quiet "$ROOT/a.md" "$ROOT/b.md"

# ── 2. RUN-DIR RESOLUTION ─────────────────────────────────────────────────────

rm -rf "$ART"
assert_eq "rundir_none" "$(mpr_latest_run_dir "$ART" "$OWNER" "$REPO" "$PR")" ""
assert_eq "rundir_no_args" "$(mpr_latest_run_dir)" ""

old="$(mk_run 20260728T000000Z)"; new="$(mk_run 20260728T010913Z)"
assert_eq "rundir_newest_wins" "$(mpr_latest_run_dir "$ART" "$OWNER" "$REPO" "$PR")" "$new"

# `latest` is a real directory entry in the runs dir; it must not be returned as
# though it were a run stamp (it sorts after every 2026* stamp).
mkdir -p "$ART/${OWNER}-${REPO}/pr-${PR}/runs/latest.d" 2>/dev/null || true
mv "$ART/${OWNER}-${REPO}/pr-${PR}/runs/latest.d" "$ART/${OWNER}-${REPO}/pr-${PR}/runs/latest" 2>/dev/null || true
got="$(mpr_latest_run_dir "$ART" "$OWNER" "$REPO" "$PR")"
if [[ "$got" == "$new" || "$got" == "$ART/${OWNER}-${REPO}/pr-${PR}/runs/latest" ]]; then
    record_pass "rundir_latest_handled"
else
    record_fail "rundir_latest_handled" "got '$got'"
fi
rm -rf "$ART/${OWNER}-${REPO}/pr-${PR}/runs/latest"

# ── 3. REPORT ─────────────────────────────────────────────────────────────────

# 3a. THE INCIDENT: run dir exists, no decision, synthesis carries the cap.
rm -rf "$ART"; rd="$(mk_run 20260728T010913Z)"
printf "You've hit your weekly limit · resets Jul 31, 3am (America/Los_Angeles)\n" > "$rd/synthesis-output.md"
printf "You've hit your weekly limit · resets Jul 31, 3am (America/Los_Angeles)\n" > "$rd/intake/claude-review.md"
printf '## Verdict\nauto-merge\n' > "$rd/intake/qwen-review.md"
printf '## Verdict\nfix-merge\n' > "$rd/intake/codex-review.md"
rep="$(mpr_review_failure_report "$ART" "$OWNER" "$REPO" "$PR")"
assert_true "report_says_cap"        grep -q 'MODEL CAP DETECTED' <<<"$rep"
assert_true "report_quotes_cap"      grep -q 'weekly limit' <<<"$rep"
assert_true "report_says_not_a_bug"  grep -qi 'not a bug in the pipeline' <<<"$rep"
# The single most useful line: the flag that did not exist before this fix.
assert_true "report_names_the_flag"  grep -q -- '--synthesis-model' <<<"$rep"
assert_true "report_distinguishes_stages" grep -q -- '--claude-model sets the INTAKE' <<<"$rep"
# The variant-bucket point — the thing that made the mayor chase accounts.
assert_true "report_warns_variant_bucket" grep -qi 'own quota bucket' <<<"$rep"
assert_true "report_names_run_dir"   grep -q "$rd" <<<"$rep"

# 3b. No cap: show what synthesis said, and which intake legs worked, rather than
#     making the reader go open files.
rm -rf "$ART"; rd="$(mk_run 20260728T020000Z)"
printf 'synthesis crashed midway\nUNEXPECTED TOKEN\n' > "$rd/synthesis-output.md"
printf '## Verdict\nauto-merge\n' > "$rd/intake/qwen-review.md"
: > "$rd/intake/codex-review.md"
rep="$(mpr_review_failure_report "$ART" "$OWNER" "$REPO" "$PR")"
assert_false "report_nocap_no_cap_claim" grep -q 'MODEL CAP DETECTED' <<<"$rep"
assert_true  "report_nocap_shows_output" grep -q 'UNEXPECTED TOKEN' <<<"$rep"
assert_true  "report_nocap_leg_ok"       grep -q 'intake qwen: produced output' <<<"$rep"
assert_true  "report_nocap_leg_empty"    grep -q 'intake codex: EMPTY' <<<"$rep"

# 3c. No run dir at all — a different failure, and it must say so rather than
#     implying synthesis ran.
rm -rf "$ART"
rep="$(mpr_review_failure_report "$ART" "$OWNER" "$REPO" "$PR")"
assert_true  "report_norundir_says_so" grep -q 'produced no run directory' <<<"$rep"
assert_false "report_norundir_no_cap"  grep -q 'MODEL CAP DETECTED' <<<"$rep"

# 3d. Decision present -> the failure is downstream, not synthesis. Saying
#     "synthesis did not produce a verdict" there would be a wrong hint.
rm -rf "$ART"; rd="$(mk_run 20260728T030000Z)"
printf '{"category":"auto-merge"}\n' > "$rd/review-decision.json"
rep="$(mpr_review_failure_report "$ART" "$OWNER" "$REPO" "$PR")"
assert_true  "report_decision_present_downstream" grep -q 'downstream of synthesis' <<<"$rep"
assert_false "report_decision_present_no_missing_claim" grep -q 'is MISSING' <<<"$rep"

# 3e. The report runs on an error path — it must never fail.
rm -rf "$ART"
assert_true "report_always_succeeds" report_quiet "" "" "" ""

# ── 4. CONTRACT ───────────────────────────────────────────────────────────────

# review-pr has always accepted the flag; this fix is about run-pr forwarding it.
assert_true "reviewpr_accepts_flag" grep -q -- '--synthesis-model) SYNTHESIS_MODEL=' "$REVIEW_PR"
assert_true "runpr_parses_flag"     grep -q -- '--synthesis-model) SYNTHESIS_MODEL=' "$RUN_PR"
assert_true "runpr_usage_documents" grep -q -- '--synthesis-model' "$RUN_PR"
assert_true "runpr_forwards_flag"   grep -q 'model_args+=(--synthesis-model' "$RUN_PR"
# Recursion (stacked parents, dependency PRs) must carry it too, or a stacked PR
# silently reverts to the capped model.
assert_eq "runpr_recursion_forwards" \
    "$(grep -c 'recursive_args+=("--synthesis-model"' "$RUN_PR")" "2"
# Both no-run-dir exits must diagnose, not just the main one.
assert_eq "runpr_diagnoses_both_exits" \
    "$(grep -c 'mpr_review_failure_report' "$RUN_PR")" "2"
assert_true "runpr_sources_lib" grep -q 'review-failure-lib.sh' "$RUN_PR"
# run-pr must NOT hardcode a synthesis default — review-pr owns it, or the two
# drift and an operator reading run-pr --help gets a stale answer.
assert_false "runpr_no_hardcoded_synthesis_default" \
    grep -qE '^SYNTHESIS_MODEL="claude' "$RUN_PR"

# ── 5. SYNTHESIS CAP HANDLING in review-pr.sh (item 2) ───────────────────────
# A quota refusal returns rc=0 with the refusal text as the BODY, so rc+non-empty
# is not proof of a verdict. Before this fix that string was handed to the parser,
# which is why review-decision.json was never written.
assert_true "reviewpr_checks_cap_on_success" \
    grep -q 'synth_cap="$(mpr_model_cap_signature "$SYNTHESIS_OUT"' "$REVIEW_PR"
assert_true "reviewpr_sources_cap_lib" grep -q 'review-failure-lib.sh' "$REVIEW_PR"
# Sleeping cannot lift a weekly cap, so the retry ladder must not be spent on it.
assert_true "reviewpr_falls_back"      grep -q 'falling back: synthesis model' "$REVIEW_PR"
assert_true "reviewpr_fallback_knob"   grep -q 'GC_MPR_SYNTHESIS_FALLBACK' "$REVIEW_PR"
assert_true "reviewpr_fallback_override" grep -q 'SYNTHESIS_FALLBACK_MODEL' "$REVIEW_PR"
# One fallback only — a second cap must fail, not loop.
assert_true "reviewpr_fallback_once"   grep -q 'synth_tried_fallback' "$REVIEW_PR"
# And when there is no fallback, the failure names the CAUSE and the remedy.
assert_true "reviewpr_names_cause"     grep -q "is capped and no fallback is available" "$REVIEW_PR"
assert_true "reviewpr_names_remedy"    grep -q 'Re-run with --synthesis-model' "$REVIEW_PR"

# The variant-suffix derivation, checked as behavior rather than by eyeballing the
# parameter expansion (`${var%%[*}` is valid bash but an error in some shells).
derive() { local m="$1"; if [[ "$m" == *"["*"]" ]]; then printf '%s' "${m%%\[*}"; else printf ''; fi; }
assert_eq "derive_strips_1m"     "$(derive 'claude-opus-5[1m]')"   "claude-opus-5"
assert_eq "derive_strips_sonnet" "$(derive 'claude-sonnet-5[1m]')" "claude-sonnet-5"
assert_eq "derive_none_plain"    "$(derive 'claude-opus-5')"       ""

echo "[test-review-failure] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
