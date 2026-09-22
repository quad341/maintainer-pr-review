#!/usr/bin/env bash
#
# test-queue-soft-arch-hold.sh — gm-r9avmr: a soft_arch_hold publish must not
# be terminal forever (same shape as ga-7c7fxy's held_for_deploy_gate fix),
# and the window-elapsed re-entry must land on a review that is still
# salvageable via mpr_salvage_completed_run rather than paying for a second
# ensemble pass.
#
# BACKGROUND
#   arch-hold-lib.sh layer (d) now parks a PR for up to
#   MPR_SOFT_ARCH_HOLD_WINDOW_SECONDS (default 2700s/45min) instead of the old
#   unconditional-proceed FYI: auto-merge disarmed, publish-result.json written
#   with status="soft_arch_hold", the notice mailed/dedup'd. Left unhandled,
#   the queue's first_due_pr() would treat that exactly like a landed PR
#   (last_status="processed", head unchanged -> never revisited) and the PR
#   would sit parked forever once its window elapsed, same trap
#   held_for_deploy_gate was in before ga-7c7fxy. See
#   tests/test-queue-deploy-gate-retry.sh for that precedent and
#   tests/lib/queue_deploy_gate_probe.py for the probe technique this file
#   mirrors.
#
# THIS FILE
#   §1 (via tests/lib/queue_soft_arch_hold_probe.py) drives
#      _pr_due_for_review()/soft_arch_hold_window_elapsed() directly against
#      real hold-notice.json / run-dir fixtures on disk — no gh call, every
#      helper under test is a pure filesystem read:
#        - due-ness before and after the window, and that a dead-lettered
#          entry is never re-spent regardless of elapsed time
#        - the mayor-mandated fail-open case: a missing marker AND no run_dir
#          at all must not park the PR forever
#        - the two intermediate start-time fallbacks (run-dir name, then
#          publish-result.json mtime) are actually consulted, not skipped
#          straight to fail-open
#        - process_one() itself, for BOTH an auto-merge and a fix-merge
#          decision (the flagged gap: gm-1mzotl's failure-conversion guard —
#          "decision in _SHIP_WITH_FIX_CATEGORIES and not fix_commit and not
#          publish_status" — must not misfire on either, since a non-empty
#          publish_status already bypasses it for both)
#   §2 sources scripts/review-failure-lib.sh directly and asserts
#      mpr_salvage_completed_run accepts a run dir shaped exactly like a
#      soft-held run — the queue-side half of the "window-elapsed re-entry
#      reuses the completed review, it does not re-run the ensemble" claim
#      (the bash-side half — that layer (d)'s soft-hold branch never mutates
#      the fields this function checks — is pinned in
#      test-arch-significance-hold.sh's topic_flag_salvageable_* assertions).
#   §3 a lightweight lockstep check: the bash and python
#      MPR_SOFT_ARCH_HOLD_WINDOW_SECONDS default literals must agree (mirrors
#      test-arch-hold-class-lockstep.sh's existing bash/python precedent, at
#      the scale this one knob actually needs).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
REVIEW_FAILURE_LIB="$PACK_DIR/scripts/review-failure-lib.sh"
ARCH_HOLD_LIB="$PACK_DIR/scripts/arch-hold-lib.sh"

# shellcheck source=../scripts/review-failure-lib.sh
. "$REVIEW_FAILURE_LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

run_probe() {
    python3 "$TEST_DIR/lib/queue_soft_arch_hold_probe.py" "$SCRIPT" "$1" 2>/dev/null
}

echo "§1: _pr_due_for_review() / soft_arch_hold_window_elapsed() re-entry"

assert_eq "soft_arch_hold_due_window_open" \
    "$(run_probe due_window_open)" "NOT_DUE"

assert_eq "soft_arch_hold_due_window_elapsed" \
    "$(run_probe due_window_elapsed)" "DUE"

assert_eq "soft_arch_hold_dead_lettered_not_due" \
    "$(run_probe due_dead_lettered)" "NOT_DUE"

# gm-r9avmr / mayor 2026-09-14: "a missing or unreadable hold-notice marker
# must not park the PR forever ... that no hold accounting counts."
assert_eq "soft_arch_hold_missing_marker_fails_open" \
    "$(run_probe missing_marker_fails_open)" "DUE"

RUN_DIR_NAME_OUT="$(run_probe run_dir_name_fallback)"
assert_eq "soft_arch_hold_run_dir_name_fallback_within_window" \
    "${RUN_DIR_NAME_OUT%% *}" "NOT_DUE"
assert_eq "soft_arch_hold_run_dir_name_fallback_past_window" \
    "${RUN_DIR_NAME_OUT#* }" "DUE"

MTIME_FALLBACK_OUT="$(run_probe publish_result_mtime_fallback)"
assert_eq "soft_arch_hold_publish_result_mtime_fallback_within_window" \
    "${MTIME_FALLBACK_OUT%% *}" "NOT_DUE"
assert_eq "soft_arch_hold_publish_result_mtime_fallback_past_window" \
    "${MTIME_FALLBACK_OUT#* }" "DUE"

echo
echo "§1b: process_one() does not mis-record a soft_arch_hold as a failure"

AUTO_MERGE_OUT="$(run_probe auto_merge_not_failed)"
assert_eq "soft_arch_hold_auto_merge_last_status_processed" \
    "$(grep -o 'last_status=[a-z]*' <<<"$AUTO_MERGE_OUT")" "last_status=processed"
assert_eq "soft_arch_hold_auto_merge_publish_status_recorded" \
    "$(grep -o 'publish_status=[a-z_]*' <<<"$AUTO_MERGE_OUT")" "publish_status=soft_arch_hold"

FIX_MERGE_OUT="$(run_probe fix_merge_not_failed)"
assert_eq "soft_arch_hold_fix_merge_last_status_processed" \
    "$(grep -o 'last_status=[a-z]*' <<<"$FIX_MERGE_OUT")" "last_status=processed"
assert_eq "soft_arch_hold_fix_merge_publish_status_recorded" \
    "$(grep -o 'publish_status=[a-z_]*' <<<"$FIX_MERGE_OUT")" "publish_status=soft_arch_hold"

echo
echo "§2: window-elapsed re-entry lands on a salvageable review"

SALVAGE_ROOT="$(mpr_test_tmpdir art)"
SALVAGE_OWNER="thornbury-oss"; SALVAGE_REPO="gascity"; SALVAGE_PR="42"
SALVAGE_HEAD="soft-hold-head-sha"
SALVAGE_RUN_DIR="$SALVAGE_ROOT/${SALVAGE_OWNER}-${SALVAGE_REPO}/pr-${SALVAGE_PR}/runs/20260915T000000Z"
mkdir -p "$SALVAGE_RUN_DIR"
echo '{"phase":"completed"}' > "$SALVAGE_RUN_DIR/runner-status.json"
jq -n --arg repo "${SALVAGE_OWNER}/${SALVAGE_REPO}" '
    {
        pr_number: 42,
        repo: $repo,
        category: "auto-merge",
        escalation_topic_flag: true,
        escalation_topic: "new auth contract — reader-judged"
    }' > "$SALVAGE_RUN_DIR/review-decision.json"
jq -n --arg head "$SALVAGE_HEAD" '{headRefOid: $head}' > "$SALVAGE_RUN_DIR/metadata.json"
cat > "$SALVAGE_RUN_DIR/publish-result.json" <<EOF
{"status":"soft_arch_hold","merged":false,"mergeable":"","reason":"ensemble escalation topic (soft, timed hold)","run_dir":"$SALVAGE_RUN_DIR"}
EOF

SALVAGED="$(mpr_salvage_completed_run "$SALVAGE_ROOT" "$SALVAGE_OWNER" "$SALVAGE_REPO" "$SALVAGE_PR" "$SALVAGE_HEAD")"
SALVAGE_RC=$?
if [[ "$SALVAGE_RC" -eq 0 ]]; then record_pass "soft_arch_hold_reuse_fixture_salvageable"; else record_fail "soft_arch_hold_reuse_fixture_salvageable" "mpr_salvage_completed_run returned $SALVAGE_RC"; fi
assert_eq "soft_arch_hold_reuse_fixture_salvage_returns_run_dir" "$SALVAGED" "$SALVAGE_RUN_DIR"

# A live head that has MOVED since the soft hold must be refused — the same
# invariant test-arch-significance-hold.sh's topic_flag_salvageable_* checks
# pin from the writer's side; this checks the reader's side agrees.
if mpr_salvage_completed_run "$SALVAGE_ROOT" "$SALVAGE_OWNER" "$SALVAGE_REPO" "$SALVAGE_PR" "a-different-head-entirely" >/dev/null 2>&1; then
    record_fail "soft_arch_hold_reuse_refuses_moved_head" "salvage accepted a live head that does not match the run's metadata.json"
else
    record_pass "soft_arch_hold_reuse_refuses_moved_head"
fi

echo
echo "§3: MPR_SOFT_ARCH_HOLD_WINDOW_SECONDS default lockstep (bash <-> python)"

BASH_DEFAULT="$(grep -oE 'MPR_SOFT_ARCH_HOLD_WINDOW_SECONDS:-[0-9]+' "$ARCH_HOLD_LIB" | head -n1 | grep -oE '[0-9]+$')"
PY_DEFAULT="$(grep -oE 'MPR_SOFT_ARCH_HOLD_WINDOW_SECONDS", "[0-9]+"' "$SCRIPT" | head -n1 | grep -oE '[0-9]+')"
if [[ -n "$BASH_DEFAULT" && -n "$PY_DEFAULT" ]]; then
    assert_eq "soft_arch_hold_window_seconds_lockstep" "$BASH_DEFAULT" "$PY_DEFAULT"
else
    record_fail "soft_arch_hold_window_seconds_lockstep" "could not extract both literals (bash='$BASH_DEFAULT' python='$PY_DEFAULT')"
fi

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
