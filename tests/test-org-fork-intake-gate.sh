#!/usr/bin/env bash
#
# test-org-fork-intake-gate.sh — gm-6tmhd: the org-fork check must gate the
# ENSEMBLE, not just the fix executor.
#
# THE BUG THIS PINS
#
# gm-9m53s correctly identified that GitHub refuses maintainer pushes to
# ORGANIZATION-owned forks while still reporting maintainerCanModify=true, and
# added a preflight. But it placed that preflight inside
#
#     case "$CATEGORY" in fix-merge|cherry-pick)
#
# and CATEGORY is read from review-decision.json — synthesis OUTPUT. So the full
# ensemble (qwen + claude + codex + synthesis) had already been spent by the time
# the check ran; it saved the executor pass and nothing before it.
#
# Measured on gastownhall/gascity#3961: two COMPLETE ensembles on the identical
# head 07905067c8, 57 minutes apart, each ending in the same "push-denied
# (PERMANENT, preflight)" hold. Nobody retried anything — that is just what the
# queue does with a live contributor PR.
#
# Layers:
#   1. MARKER      — lifecycle of push-hold.json: set / active / clear, and the
#                    first_held_ts preservation that makes the marker a record of
#                    how long the PR has been unmergeable-by-fix-merge.
#   2. SKIP        — the truth table for mpr_push_hold_skip_ensemble. The two
#                    NEGATIVE cases carry the design: a moved head still gets a
#                    real review, and a changed fork owner invalidates the hold.
#   3. GUIDANCE    — the synthesis steer withdraws fix-merge AND obliges the draft
#                    to carry the fix, which is the only thing that reaches a
#                    contributor whose fork we cannot push to.
#   4. ORDERING    — the regression that actually matters: the gate must appear
#                    BEFORE run_review in run-pr.sh. This is the assertion that
#                    would have failed against the pre-gm-6tmhd tree.
#
# The lib is sourced directly. No orchestrator run, no network, no `gh`.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/push-denial-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
SYNTH_PROMPT="$PACK_DIR/scripts/synthesis-prompt.txt"

# shellcheck source=./lib/tmp.sh
. "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/push-denial-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_true(){ local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "command failed: $*"; fi; }
assert_false(){ local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }
assert_contains() {
    if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "missing '$3'"; fi
}

ROOT="$(mpr_test_tmpdir orgfork)"

HEAD_A="07905067c8430f40df817b96f88d04ce6089c1c9"   # #3961's real head
HEAD_B="deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
ORG="Larkspur_Collective"                                        # #3961's real fork owner

# ── 1. MARKER ─────────────────────────────────────────────────────────────────

MARKER="$(mpr_push_hold_path "$ROOT" gastownhall gascity 3961)"
assert_eq "path_layout" "${MARKER#"$ROOT"/}" "gastownhall-gascity/pr-3961/push-hold.json"
assert_true "path_creates_parent" test -d "$(dirname "$MARKER")"
assert_false "absent_marker_is_not_active" mpr_push_hold_active "$MARKER"

mpr_push_hold_set "$MARKER" "$HEAD_A" "$ORG"
assert_true "set_creates_marker" mpr_push_hold_active "$MARKER"
assert_eq "records_head"  "$(jq -r '.head_sha'    "$MARKER")" "$HEAD_A"
assert_eq "records_owner" "$(jq -r '.fork_owner'  "$MARKER")" "$ORG"
assert_eq "records_code"  "$(jq -r '.reason_code' "$MARKER")" "org_fork"
assert_eq "flag_is_true"  "$(jq -r '.push_hold'   "$MARKER")" "true"

# first_held_ts must survive a re-affirm — the marker is the record of HOW LONG
# this PR has been structurally unmergeable, which is the number that tells an
# operator when to reach for the cherry-pick route (docs/cherry-pick-route.md
# says roughly a week of contributor silence).
FIRST="$(jq -r '.first_held_ts' "$MARKER")"
mpr_push_hold_set "$MARKER" "$HEAD_B" "$ORG"
assert_eq "first_held_ts_preserved" "$(jq -r '.first_held_ts' "$MARKER")" "$FIRST"
assert_eq "head_refreshed_on_reaffirm" "$(jq -r '.head_sha' "$MARKER")" "$HEAD_B"

assert_true  "clear_removes"       mpr_push_hold_clear "$MARKER"
assert_false "cleared_not_active"  mpr_push_hold_active "$MARKER"
assert_true  "clear_is_idempotent" mpr_push_hold_clear "$MARKER"

# A marker-write failure must never abort the hold it only describes.
assert_true "set_survives_unwritable_path" \
    mpr_push_hold_set "$ROOT/no/such/dir/push-hold.json" "$HEAD_A" "$ORG"

# ── 2. SKIP ───────────────────────────────────────────────────────────────────

mpr_push_hold_set "$MARKER" "$HEAD_A" "$ORG"

# THE #3961 CASE: same head, same org fork. Two full ensembles ran here.
assert_true "skip_same_head_same_owner" \
    mpr_push_hold_skip_ensemble "$MARKER" "$HEAD_A" "$ORG"

# THE CLAUSE THAT KEEPS THIS GATE HONEST. A contributor push is new code and
# deserves a real review even on a fork we cannot push to. If this ever returns
# 0, the gate has become a mute button for org-fork contributors.
assert_false "no_skip_when_head_moved" \
    mpr_push_hold_skip_ensemble "$MARKER" "$HEAD_B" "$ORG"

# The hold's entire cause is the fork's ownership. If the PR is re-pointed at a
# personal fork, or the org transfers the repo, fix-merge becomes available and
# a surviving hold would suppress it forever.
assert_false "no_skip_when_fork_owner_changed" \
    mpr_push_hold_skip_ensemble "$MARKER" "$HEAD_A" "someuser"

# Fail toward the expensive-but-correct path: a flaky lookup must never be able
# to silence a PR. Same discipline as mpr_maintainer_push_available's `unknown`.
assert_false "no_skip_on_empty_live_sha"   mpr_push_hold_skip_ensemble "$MARKER" "" "$ORG"
assert_false "no_skip_on_empty_live_owner" mpr_push_hold_skip_ensemble "$MARKER" "$HEAD_A" ""
mpr_push_hold_clear "$MARKER"
assert_false "no_skip_without_marker" \
    mpr_push_hold_skip_ensemble "$MARKER" "$HEAD_A" "$ORG"

# A marker with no recorded owner (hand-written, or from a future/older schema)
# must not skip — an unprovable hold is not a hold.
printf '{"push_hold":true,"head_sha":"%s"}\n' "$HEAD_A" > "$MARKER"
assert_false "no_skip_when_marker_lacks_owner" \
    mpr_push_hold_skip_ensemble "$MARKER" "$HEAD_A" "$ORG"

# ── 2b. ADOPTION BRIDGE ───────────────────────────────────────────────────────
#
# Every PR already in a push-denied hold when this gate shipped has no marker,
# and without adoption would pay one more full ensemble before the skip path
# could engage — the exact cost this whole change removes. Fixtures below mirror
# #3961's real run dir (runs/20260804T200023Z).

mpr_push_hold_clear "$MARKER"
PREV="$(mpr_test_tmpdir prevrun)"
printf '{"head_sha":"%s"}\n' "$HEAD_A" > "$PREV/metadata.json"
cat > "$PREV/human-hold.json" <<EOF
{"status":"human_hold",
 "reason":"push-denied (PERMANENT, preflight): the head fork is owned by '$ORG', an ORGANIZATION.",
 "synthesis_category":"fix-merge"}
EOF

assert_true "adopt_prior_push_denied_hold" \
    mpr_push_hold_adopt_prior_run "$MARKER" "$PREV" "$HEAD_A" "$ORG"
assert_true "adoption_wrote_marker" mpr_push_hold_active "$MARKER"
assert_eq "adopted_marker_owner" "$(jq -r '.fork_owner' "$MARKER")" "$ORG"
# The whole point: after adoption the very next run skips instead of re-deriving.
assert_true "adopted_marker_enables_skip" \
    mpr_push_hold_skip_ensemble "$MARKER" "$HEAD_A" "$ORG"

# Fails closed on anything unproven.
mpr_push_hold_clear "$MARKER"
assert_false "no_adopt_when_head_differs" \
    mpr_push_hold_adopt_prior_run "$MARKER" "$PREV" "$HEAD_B" "$ORG"

printf '{"status":"human_hold","reason":"arch-hold: M4 significance"}\n' > "$PREV/human-hold.json"
assert_false "no_adopt_when_hold_is_not_push_denial" \
    mpr_push_hold_adopt_prior_run "$MARKER" "$PREV" "$HEAD_A" "$ORG"

rm -f "$PREV/human-hold.json"
assert_false "no_adopt_without_hold_file" \
    mpr_push_hold_adopt_prior_run "$MARKER" "$PREV" "$HEAD_A" "$ORG"
assert_false "no_adopt_from_missing_run_dir" \
    mpr_push_hold_adopt_prior_run "$MARKER" "$PREV/nope" "$HEAD_A" "$ORG"
assert_false "adoption_never_wrote_marker_on_failure" mpr_push_hold_active "$MARKER"

assert_true "run_pr_uses_adoption_bridge" \
    grep -q 'mpr_push_hold_adopt_prior_run' "$RUN_PR"

# ── 3. GUIDANCE ───────────────────────────────────────────────────────────────

G="$(mpr_fix_merge_unavailable_guidance "$ORG")"
assert_contains "guidance_names_owner"          "$G" "$ORG"
assert_contains "guidance_says_organization"    "$G" "ORGANIZATION"
assert_contains "guidance_withdraws_fix_merge"  "$G" "do NOT choose fix-merge or cherry-pick"
assert_contains "guidance_keeps_auto_merge"     "$G" "auto-merge"
# The obligation is the point. Withdrawing fix-merge without demanding the fix be
# written out would just convert a held PR into a bare "changes requested", which
# is worse for the contributor than what we had.
assert_contains "guidance_demands_written_fix"  "$G" "WRITE THE FIX OUT IN FULL"
# maintainerCanModify is the trap that made this bug expensive to diagnose; the
# guidance must inoculate synthesis against trusting it.
assert_contains "guidance_disarms_canmodify"    "$G" "maintainerCanModify"
# Never let the model read this as the contributor's fault.
assert_contains "guidance_absolves_contributor" "$G" "not a problem with their work"
assert_eq "guidance_defaults_owner" \
    "$(mpr_fix_merge_unavailable_guidance | grep -c "the head fork")" "1"

# The synthesis prompt must carry the matching exception, or the GROUND-TRUTH
# block argues against a category list the prompt still offers.
SP="$(cat "$SYNTH_PROMPT")"
assert_contains "prompt_has_exception" "$SP" "FIX-MERGE IS UNAVAILABLE ON THIS PR"

# ── 4. ORDERING (the regression that matters) ─────────────────────────────────

# review-pr.sh must source the lib it now calls, or the guidance line is a
# runtime "command not found" that fails the whole synthesis input.
assert_true "review_pr_sources_lib" \
    grep -q 'scripts/push-denial-lib.sh' "$REVIEW_PR"
assert_true "review_pr_emits_guidance" \
    grep -q 'mpr_fix_merge_unavailable_guidance' "$REVIEW_PR"
assert_true "review_pr_gates_on_env" \
    grep -q 'MPR_FIX_MERGE_UNAVAILABLE' "$REVIEW_PR"

# run-pr.sh must consult the gate, set the marker, and export the steer.
assert_true "run_pr_uses_skip_gate" \
    grep -q 'mpr_push_hold_skip_ensemble' "$RUN_PR"
assert_true "run_pr_exports_steer" \
    grep -q 'export MPR_FIX_MERGE_UNAVAILABLE=1' "$RUN_PR"
assert_true "run_pr_clears_stale_hold" \
    grep -q 'mpr_push_hold_clear' "$RUN_PR"

# THE ASSERTION THIS FILE EXISTS FOR.
#
# The whole gm-6tmhd defect was a correct check in the wrong PLACE. Asserting the
# check "exists" would have passed against the broken tree — gm-9m53s's preflight
# was present and working, just 2,350 lines below the ensemble it needed to
# prevent. Only relative position distinguishes fixed from broken, so pin it.
gate_line="$(grep -n 'mpr_push_hold_skip_ensemble' "$RUN_PR" | head -1 | cut -d: -f1)"
review_line="$(grep -n 'RUN_DIR="\$(run_review)"' "$RUN_PR" | head -1 | cut -d: -f1)"
if [[ -n "$gate_line" && -n "$review_line" && "$gate_line" -lt "$review_line" ]]; then
    record_pass "gate_precedes_ensemble (gate:$gate_line < run_review:$review_line)"
else
    record_fail "gate_precedes_ensemble" \
        "org-fork gate must run BEFORE run_review, else the ensemble is already spent (gate:${gate_line:-none} run_review:${review_line:-none})"
fi

# The executor-level preflight stays as a backstop, and must now bank the marker
# so a run that reaches it teaches the intake gate to skip next time.
preflight_line="$(grep -n 'mpr_push_denial_preflight_reason' "$RUN_PR" | head -1 | cut -d: -f1)"
if [[ -n "$preflight_line" && -n "$review_line" && "$preflight_line" -gt "$review_line" ]]; then
    record_pass "executor_preflight_retained_below (line:$preflight_line)"
else
    record_fail "executor_preflight_retained_below" \
        "the fix-executor preflight should still exist below run_review as a backstop (found:${preflight_line:-none})"
fi
assert_true "backstop_banks_marker" \
    grep -q 'mpr_push_hold_set' "$RUN_PR"

# ── summary ───────────────────────────────────────────────────────────────────

echo
echo "test-org-fork-intake-gate: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
