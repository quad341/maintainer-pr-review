#!/usr/bin/env bash
#
# test-rebase-before-hold.sh — verify publish-review.sh tries ONE server-side
# rebase to regenerate the merge ref before holding an approved PR for a human
# (bead gm-7yo02r). The clearing attempt slots between the failed immediate
# merge and the native auto-merge fallback, and its outcome is recorded in
# publish-result.json (rebase_clear_attempted / rebase_clear_result).
#
# Each case copies the run-dir fixture (auto_merge_enabled=true, maintained
# repo, author != authed user → normal approve+merge path), runs publish-review
# with a stateful fake gh, and asserts publish-result.json + the gh log.
#
# The fake gh is driven by:
#   FAKE_GH_MERGE_RC_SEQ      exit codes for successive IMMEDIATE merges
#   FAKE_GH_UPDATE_BRANCH_RC  exit code for `gh pr update-branch --rebase`
#   FAKE_GH_MERGE_AUTO_RC     exit code for `gh pr merge --auto`
# MPR_REBASE_CLEAR_POLL_SECS=0 skips the post-rebase mergeable poll (no sleep).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

make_run_dir() {
    local tmp
    tmp="$(mpr_test_tmpdir rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    printf '%s' "$tmp"
}

# bin dir with: fake gh, plus no-op gc + notify-fanout stubs so the
# merge-stuck surfacing path (notify_merge_stuck) cannot send real mail or
# fire a real desktop/Discord notification during the test.
make_bin_dir() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$bin_dir/gc"
    # the fanout stub records its argv so a test can pin WHICH title and urgency fired
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "${FANOUT_LOG:-/dev/null}"\nexit 0\n' > "$bin_dir/notify-fanout"
    chmod +x "$bin_dir/gc" "$bin_dir/notify-fanout"
    printf '%s' "$bin_dir"
}

# field <run_dir> <jq-path>
field() { jq -r "$2" "$1/publish-result.json" 2>/dev/null || echo MISSING; }

# run_publish <run_dir> <bin_dir> <category> [env assignments...]
run_publish() {
    local run_dir="$1" bin_dir="$2" category="$3"; shift 3
    env "$@" \
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$run_dir/_gh.log" \
        FANOUT_LOG="$run_dir/_fanout.log" \
        FAKE_GH_USER="fake-maintainer" \
        MPR_REBASE_CLEAR_POLL_SECS=0 \
        bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category "$category" >/dev/null 2>&1
}

# ---------------- case 1: immediate merge succeeds → no rebase ----------------

test_no_rebase_when_immediate_merges() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    : > "$run_dir/_gh.log"
    run_publish "$run_dir" "$bin_dir" auto-merge \
        FAKE_GH_MERGEABLE=MERGEABLE

    local status merged attempted
    status="$(field "$run_dir" '.status')"
    merged="$(field "$run_dir" '.merged')"
    attempted="$(field "$run_dir" '.rebase_clear_attempted')"

    if [[ "$status" != "published" || "$merged" != "true" ]]; then
        record_fail "no-rebase-happy-path" "expected published/merged, got status=$status merged=$merged"; return
    fi
    if [[ "$attempted" != "false" ]]; then
        record_fail "no-rebase-happy-path" "rebase should not be attempted when immediate merge succeeds (got $attempted)"; return
    fi
    if grep -q '^gh pr update-branch' "$run_dir/_gh.log"; then
        record_fail "no-rebase-happy-path" "update-branch was called despite a clean immediate merge"; return
    fi
    record_pass "no-rebase-happy-path"
}

# ---------------- case 2: rebase clears the block → merges -------------------

test_merged_after_rebase() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    : > "$run_dir/_gh.log"
    # immediate#1 fails, rebase applies, immediate#2 succeeds.
    run_publish "$run_dir" "$bin_dir" auto-merge \
        FAKE_GH_MERGEABLE=MERGEABLE \
        FAKE_GH_MERGE_RC_SEQ="1,0" \
        FAKE_GH_UPDATE_BRANCH_RC=0

    local status merged attempted result
    status="$(field "$run_dir" '.status')"
    merged="$(field "$run_dir" '.merged')"
    attempted="$(field "$run_dir" '.rebase_clear_attempted')"
    result="$(field "$run_dir" '.rebase_clear_result')"

    if [[ "$status" != "published" || "$merged" != "true" ]]; then
        record_fail "merged-after-rebase" "expected published/merged, got status=$status merged=$merged"; return
    fi
    if [[ "$attempted" != "true" || "$result" != "merged_after_rebase" ]]; then
        record_fail "merged-after-rebase" "expected attempted=true result=merged_after_rebase, got attempted=$attempted result=$result"; return
    fi
    if ! grep -q '^gh pr update-branch' "$run_dir/_gh.log"; then
        record_fail "merged-after-rebase" "expected a gh pr update-branch call"; return
    fi
    record_pass "merged-after-rebase"
}

# ---------- case 3: rebase applies, immediate still blocked → auto-merge ------

test_auto_merge_queued_after_rebase() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    : > "$run_dir/_gh.log"
    # both immediates fail, rebase applies, --auto succeeds.
    run_publish "$run_dir" "$bin_dir" auto-merge \
        FAKE_GH_MERGEABLE=MERGEABLE \
        FAKE_GH_MERGE_RC_SEQ="1,1" \
        FAKE_GH_UPDATE_BRANCH_RC=0 \
        FAKE_GH_MERGE_AUTO_RC=0

    local status merged result
    status="$(field "$run_dir" '.status')"
    merged="$(field "$run_dir" '.merged')"
    result="$(field "$run_dir" '.rebase_clear_result')"

    if [[ "$status" != "auto_merge_queued" || "$merged" != "false" ]]; then
        record_fail "auto-after-rebase" "expected auto_merge_queued/not-merged, got status=$status merged=$merged"; return
    fi
    if [[ "$result" != "auto_merge_queued_after_rebase" ]]; then
        record_fail "auto-after-rebase" "expected result=auto_merge_queued_after_rebase, got $result"; return
    fi
    # A queued auto-merge is a normal wait, not a failure: normal urgency, honest title,
    # and never the "merge stuck" title (2026-08-29: #5215/#5227 were mislabelled).
    if ! grep -q -- '--urgency normal MPR auto-merge armed:' "$run_dir/_fanout.log" 2>/dev/null \
       || grep -q 'merge stuck' "$run_dir/_fanout.log" 2>/dev/null; then
        record_fail "auto-after-rebase" "queued auto-merge must notify 'MPR auto-merge armed' at --urgency normal, never 'merge stuck'; fanout log: $(cat "$run_dir/_fanout.log" 2>/dev/null)"; return
    fi
    record_pass "auto-after-rebase"
}

# ---------- case 4: rebase cannot apply (real conflict) → human hold ----------

test_rebase_no_op_then_hold() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    : > "$run_dir/_gh.log"
    # immediate fails, update-branch fails (genuine conflict), --auto fails.
    run_publish "$run_dir" "$bin_dir" auto-merge \
        FAKE_GH_MERGEABLE=MERGEABLE \
        FAKE_GH_MERGE_RC_SEQ="1" \
        FAKE_GH_UPDATE_BRANCH_RC=1 \
        FAKE_GH_MERGE_AUTO_RC=1

    local status attempted result
    status="$(field "$run_dir" '.status')"
    attempted="$(field "$run_dir" '.rebase_clear_attempted')"
    result="$(field "$run_dir" '.rebase_clear_result')"

    if [[ "$status" != "merge_failed" ]]; then
        record_fail "rebase-no-op-hold" "expected status=merge_failed, got $status"; return
    fi
    if [[ "$attempted" != "true" || "$result" != "rebase_no_op" ]]; then
        record_fail "rebase-no-op-hold" "expected attempted=true result=rebase_no_op, got attempted=$attempted result=$result"; return
    fi
    if ! grep -q '^gh pr update-branch' "$run_dir/_gh.log"; then
        record_fail "rebase-no-op-hold" "expected a gh pr update-branch attempt"; return
    fi
    # The genuine failure keeps the loud title, at critical urgency, in the flag form
    # notify-fanout actually parses (a bare leading word becomes the title).
    if ! grep -q -- '--urgency critical MPR merge stuck:' "$run_dir/_fanout.log" 2>/dev/null; then
        record_fail "rebase-no-op-hold" "a merge that cannot be queued must notify 'MPR merge stuck' at --urgency critical; fanout log: $(cat "$run_dir/_fanout.log" 2>/dev/null)"; return
    fi
    record_pass "rebase-no-op-hold"
}

# ---------- case 5: a genuine CONFLICTING PR never triggers a rebase ----------
#
# A CONFLICTING PR is handled by the dedicated blocked_on_rebase branch BEFORE
# the merge ladder — the server-side update-branch clear is only for phantom
# blocks on non-conflicting PRs, so it must NOT fire (and no merge is tried).

test_conflicting_skips_rebase_clear() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    : > "$run_dir/_gh.log"
    run_publish "$run_dir" "$bin_dir" fix-merge \
        FAKE_GH_MERGEABLE=CONFLICTING

    local status attempted
    status="$(field "$run_dir" '.status')"
    attempted="$(field "$run_dir" '.rebase_clear_attempted')"

    if [[ "$status" != "blocked_on_rebase" ]]; then
        record_fail "conflicting-skips-clear" "expected status=blocked_on_rebase, got $status"; return
    fi
    if [[ "$attempted" != "false" ]]; then
        record_fail "conflicting-skips-clear" "rebase clear must not run on a CONFLICTING PR (got $attempted)"; return
    fi
    if grep -qE '^gh pr (update-branch|merge)' "$run_dir/_gh.log"; then
        record_fail "conflicting-skips-clear" "no update-branch/merge should be attempted on a CONFLICTING PR"; return
    fi
    record_pass "conflicting-skips-clear"
}

test_no_rebase_when_immediate_merges
test_merged_after_rebase
test_auto_merge_queued_after_rebase
test_rebase_no_op_then_hold
test_conflicting_skips_rebase_clear

echo "[test-rebase-before-hold] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
