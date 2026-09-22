#!/usr/bin/env bash
#
# test-delta-review.sh — unit tests for the delta re-review posting policy
# (gm-h1g5y FIX #1) in commands/publish-review.sh.
#
# The fix replaces a full synthesis re-post on every push with:
#   full  — first review / verdict change → post the whole body (+ marker)
#   delta — re-push, same verdict → concise note, single standing approval
#   skip  — exact same head already reviewed at this verdict → post nothing
# State lives ON GitHub as an invisible marker `<!-- mpr-review head=.. verdict=.. -->`
# that a later run reads back from the PR's reviews + comments.
#
# Hermetic: fake gh on PATH (tests/lib/fake-gh.sh) drives reviews/comments/head
# and captures posted bodies via FAKE_GH_BODY_LOG. The fixture metadata has no
# headRefOid, so the "current head" is FAKE_GH_SHA. Every case passes --no-merge
# to isolate POSTING from the (separately tested) merge ladder.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
# Per-case guard: snapshot fail count, run asserts, ok only if nothing failed.
F0=0
begin() { F0=$fail; }
end()   { [[ "$fail" -eq "$F0" ]] && ok "$1" || true; }

ROOT="$(mpr_test_tmpdir)"

# Build a marker-bearing review object. $1=head $2=verdict $3=state $4=login $5=ts
review_json() {
    jq -nc --arg h "$1" --arg v "$2" --arg s "$3" --arg u "$4" --arg ts "$5" \
        '{submitted_at:$ts, state:$s, user:{login:$u},
          body:("review body\n\n<!-- mpr-review head=\($h) verdict=\($v) -->")}'
}

# run_publish CATEGORY  (reads CASE_* env vars) -> sets RC/RUN_DIR/LOG/BODYLOG
run_publish() {
    local category="$1"
    RUN_DIR="$(mktemp -d "$ROOT/run.XXXXXX")"
    cp -r "$FIXTURE/." "$RUN_DIR/"
    local bin_dir; bin_dir="$(mktemp -d "$ROOT/bin.XXXXXX")"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    LOG="$RUN_DIR/_gh.log"; : > "$LOG"
    BODYLOG="$RUN_DIR/_gh-body.log"; : > "$BODYLOG"
    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$LOG" FAKE_GH_BODY_LOG="$BODYLOG" \
    FAKE_GH_USER="${CASE_USER:-fake-maintainer}" \
    FAKE_GH_PR_STATE="OPEN" FAKE_GH_MERGEABLE="MERGEABLE" \
    FAKE_GH_SHA="${CASE_HEAD:-beef0002}" \
    FAKE_GH_REVIEWS="${CASE_REVIEWS:-[]}" \
    FAKE_GH_COMMENTS="${CASE_COMMENTS:-[]}" \
    FAKE_GH_AHEAD_BY="${CASE_AHEAD:-3}" \
    GC_MPR_DELTA_REVIEW_ENABLE="${CASE_ENABLE:-1}" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$RUN_DIR" --category "$category" --no-merge >"$RUN_DIR/_out.txt" 2>&1
    RC=$?
}

pm()      { jq -r '.post_mode' "$RUN_DIR/publish-result.json" 2>/dev/null; }
posted()  { jq -r '.posted'    "$RUN_DIR/publish-result.json" 2>/dev/null; }
log_has() { grep -qE "$1" "$LOG"; }
reset_case() { CASE_USER=""; CASE_HEAD=""; CASE_REVIEWS=""; CASE_COMMENTS=""; CASE_AHEAD=""; CASE_ENABLE=""; }

# ---------------- A: first review → full ----------------
reset_case; begin
run_publish auto-merge
[[ "$RC" -eq 0 ]] || bad "A-full-firstreview" "exit $RC: $(tail -1 "$RUN_DIR/_out.txt")"
[[ "$(pm)" == "full" ]] || bad "A-full-firstreview" "post_mode=$(pm) want full"
[[ "$(posted)" == "true" ]] || bad "A-full-firstreview" "posted=$(posted) want true"
log_has '^gh pr review .*--approve' || bad "A-full-firstreview" "no approve review posted"
grep -q '<!-- mpr-review head=beef0002 verdict=auto-merge -->' "$BODYLOG" \
    || bad "A-full-firstreview" "marker missing from posted body"
grep -q 'thanks for the test fixture' "$BODYLOG" || bad "A-full-firstreview" "full body not posted"
end "A-full-firstreview"

# ---------------- B: re-push, standing approval → delta as COMMENT only ----------------
reset_case; begin
CASE_REVIEWS="[$(review_json abcd0001 auto-merge APPROVED fake-maintainer 2026-06-01T00:00:00Z)]"
run_publish auto-merge
[[ "$RC" -eq 0 ]] || bad "B-delta-standing-approval" "exit $RC: $(tail -1 "$RUN_DIR/_out.txt")"
[[ "$(pm)" == "delta" ]] || bad "B-delta-standing-approval" "post_mode=$(pm) want delta"
log_has '^gh pr comment' || bad "B-delta-standing-approval" "delta should post a comment"
! log_has '^gh pr review .*--approve' || bad "B-delta-standing-approval" "must NOT stack a new approval when one stands"
grep -q 'Re-reviewed' "$BODYLOG" || bad "B-delta-standing-approval" "delta note missing"
grep -q '3 new commits' "$BODYLOG" || bad "B-delta-standing-approval" "commit count missing"
! grep -q 'thanks for the test fixture' "$BODYLOG" || bad "B-delta-standing-approval" "delta re-posted the full body"
end "B-delta-standing-approval"

# ---------------- C: re-push, NO standing approval → ONE concise approval ----------------
reset_case; begin
CASE_REVIEWS="[$(review_json abcd0001 auto-merge DISMISSED fake-maintainer 2026-06-01T00:00:00Z)]"
run_publish auto-merge
[[ "$(pm)" == "delta" ]] || bad "C-delta-reapprove" "post_mode=$(pm) want delta"
log_has '^gh pr review .*--approve' || bad "C-delta-reapprove" "should re-establish one approval"
grep -q 'Re-reviewed' "$BODYLOG" || bad "C-delta-reapprove" "approval body should be the concise delta note"
! grep -q 'thanks for the test fixture' "$BODYLOG" || bad "C-delta-reapprove" "should not post full body"
end "C-delta-reapprove"

# ---------------- D: same head, same verdict → skip (post nothing) ----------------
reset_case; begin
CASE_REVIEWS="[$(review_json beef0002 auto-merge APPROVED fake-maintainer 2026-06-01T00:00:00Z)]"
run_publish auto-merge
[[ "$(pm)" == "skip" ]] || bad "D-skip-samehead" "post_mode=$(pm) want skip"
[[ "$(posted)" == "false" ]] || bad "D-skip-samehead" "posted=$(posted) want false"
! log_has '^gh pr (review|comment)' || bad "D-skip-samehead" "skip must post nothing"
end "D-skip-samehead"

# ---------------- E: verdict changed (request-changes → auto-merge) → full ----------------
reset_case; begin
CASE_REVIEWS="[$(review_json abcd0001 request-changes CHANGES_REQUESTED fake-maintainer 2026-06-01T00:00:00Z)]"
run_publish auto-merge
[[ "$(pm)" == "full" ]] || bad "E-full-verdictchange" "post_mode=$(pm) want full (verdict changed)"
log_has '^gh pr review .*--approve' || bad "E-full-verdictchange" "verdict change should post full approve"
grep -q 'thanks for the test fixture' "$BODYLOG" || bad "E-full-verdictchange" "full body expected on verdict change"
grep -q '<!-- mpr-review head=beef0002 verdict=auto-merge -->' "$BODYLOG" || bad "E-full-verdictchange" "new marker missing"
end "E-full-verdictchange"

# ---------------- F: re-push, still request-changes → delta comment, no formal RC ----------------
reset_case; begin
CASE_REVIEWS="[$(review_json abcd0001 request-changes CHANGES_REQUESTED fake-maintainer 2026-06-01T00:00:00Z)]"
run_publish request-changes
[[ "$(pm)" == "delta" ]] || bad "F-delta-requestchanges" "post_mode=$(pm) want delta"
log_has '^gh pr comment' || bad "F-delta-requestchanges" "delta RC should be a comment"
! log_has '^gh pr review .*--request-changes' || bad "F-delta-requestchanges" "must not re-submit a formal request-changes"
grep -q 'previously-requested changes still apply' "$BODYLOG" || bad "F-delta-requestchanges" "RC delta phrasing missing"
end "F-delta-requestchanges"

# ---------------- G: kill switch GC_MPR_DELTA_REVIEW_ENABLE=0 → always full ----------------
reset_case; begin
CASE_ENABLE="0"
CASE_REVIEWS="[$(review_json abcd0001 auto-merge APPROVED fake-maintainer 2026-06-01T00:00:00Z)]"
run_publish auto-merge
[[ "$(pm)" == "full" ]] || bad "G-killswitch" "post_mode=$(pm) want full when disabled"
log_has '^gh pr review .*--approve' || bad "G-killswitch" "disabled → full approve expected"
grep -q 'thanks for the test fixture' "$BODYLOG" || bad "G-killswitch" "disabled → full body expected"
end "G-killswitch"

# ---------------- H: malformed reviews payload → safe default to full ----------------
reset_case; begin
CASE_REVIEWS="not valid json"
run_publish auto-merge
[[ "$(pm)" == "full" ]] || bad "H-malformed-safe-full" "post_mode=$(pm) want full on bad payload"
log_has '^gh pr review .*--approve' || bad "H-malformed-safe-full" "should still post (full) on bad payload"
end "H-malformed-safe-full"

echo "[test-delta-review] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
