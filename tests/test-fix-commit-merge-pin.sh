#!/usr/bin/env bash
#
# test-fix-commit-merge-pin.sh — regression guard for gm-kaltk3: once mpr's own
# fix-executor has verifiably pushed a commit in THIS run, every downstream
# consumer of $HEAD_OID must treat that pushed commit as the head we
# reviewed -- not the metadata.json snapshot taken when the run started.
#
# THE BUG (measured: gastownhall/gascity#4800, #4924): a fix-merge/cherry-pick
# run that pushes a fixup kept pinning --match-head-commit to the PRE-push
# head. GitHub's real head had already moved to the pushed commit, so the
# immediate merge failed with "expected head oid does not match"; the
# server-side rebase-clear was a no-op (main hasn't moved -- there is nothing
# for update-branch to pull in, which is the ordinary case right after a
# same-repo fixup push); and the auto-merge fallback then failed for the
# identical stale-pin reason. That made this the MODAL failure shape for a
# fix-carrying run, not a corner case.
#
# A SECOND symptom (PR #5010, mayor note on gm-kaltk3): the delta-review
# POST_MODE decision compared the same stale pre-push head against GitHub's
# posted-review marker. When a prior marker already sat at that pre-push
# head, the stale comparison read as "exact head already reviewed" and
# resolved to POST_MODE=skip -- silently shipping an approved,
# auto-merge-armed PR with the pushed fix commit never reviewed at all.
#
# The fix reassigns $HEAD_OID to $FIX_COMMIT immediately after FIX_COMMIT is
# computed, before either consumer reads it. These tests drive both consumers
# against a fake gh.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

PREPUSH_HEAD="aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111"
FIX_HEAD="bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222"

make_run_dir() {
    local tmp
    tmp="$(mpr_test_tmpdir rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    printf '%s' "$tmp"
}

# bin dir with: fake gh, plus no-op gc + notify-fanout stubs so the
# merge-queued/merge-stuck notify paths cannot send real mail or fire a real
# desktop/Discord notification during the test (mirrors test-rebase-before-hold.sh).
make_bin_dir() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$bin_dir/gc"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "${FANOUT_LOG:-/dev/null}"\nexit 0\n' > "$bin_dir/notify-fanout"
    chmod +x "$bin_dir/gc" "$bin_dir/notify-fanout"
    printf '%s' "$bin_dir"
}

write_fix_executor() {
    local run_dir="$1" status="$2" commit="$3"
    jq -n --arg status "$status" --arg commit "$commit" \
        '{status: $status, commit: $commit}' > "$run_dir/fix-executor.json"
}

field() { jq -r "$2" "$1/publish-result.json" 2>/dev/null || echo MISSING; }

# ---- case 1: blocked immediate merge + no-op rebase -> auto-merge armed, ----
# ---- pinned to the pushed fix commit, never the pre-push snapshot ----------
#
# Whether GitHub would actually refuse a third party's push against this pin
# is not something a local fake can exercise -- --match-head-commit is
# GitHub's own atomic guarantee. What publish-review.sh controls, and what
# this asserts, is that the value it hands GitHub is the pushed fix commit.

test_auto_merge_pinned_to_fix_commit_after_no_op_rebase() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    write_fix_executor "$run_dir" "applied" "$FIX_HEAD"
    : > "$run_dir/_gh.log"
    env PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$run_dir/_gh.log" \
        FANOUT_LOG="$run_dir/_fanout.log" \
        FAKE_GH_USER="fake-maintainer" \
        FAKE_GH_PR_STATE="OPEN" \
        FAKE_GH_MERGEABLE="MERGEABLE" \
        FAKE_GH_SHA="$PREPUSH_HEAD" \
        FAKE_GH_MERGE_RC_SEQ="1" \
        FAKE_GH_UPDATE_BRANCH_RC=1 \
        FAKE_GH_MERGE_AUTO_RC=0 \
        MPR_REBASE_CLEAR_POLL_SECS=0 \
        bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category fix-merge >/dev/null 2>&1

    local status merged attempted result fix_commit
    status="$(field "$run_dir" '.status')"
    merged="$(field "$run_dir" '.merged')"
    attempted="$(field "$run_dir" '.rebase_clear_attempted')"
    result="$(field "$run_dir" '.rebase_clear_result')"
    fix_commit="$(field "$run_dir" '.fix_commit')"

    if [[ "$status" != "auto_merge_queued" || "$merged" != "false" ]]; then
        record_fail "auto-merge-pinned-to-fix-commit" "expected auto_merge_queued/not-merged, got status=$status merged=$merged"; return
    fi
    if [[ "$attempted" != "true" || "$result" != "rebase_no_op" ]]; then
        record_fail "auto-merge-pinned-to-fix-commit" "expected a no-op rebase (attempted=true result=rebase_no_op), got attempted=$attempted result=$result"; return
    fi
    if [[ "$fix_commit" != "$FIX_HEAD" ]]; then
        record_fail "auto-merge-pinned-to-fix-commit" "expected fix_commit=$FIX_HEAD, got $fix_commit"; return
    fi
    if ! grep -q '^gh pr update-branch' "$run_dir/_gh.log"; then
        record_fail "auto-merge-pinned-to-fix-commit" "expected a gh pr update-branch attempt"; return
    fi

    local immediate_line auto_line
    immediate_line="$(grep -E '^gh pr merge ' "$run_dir/_gh.log" | grep -v -- ' --auto ' | head -n1)"
    auto_line="$(grep -E '^gh pr merge ' "$run_dir/_gh.log" | grep -- ' --auto ' | head -n1)"

    if [[ "$immediate_line" != *"--match-head-commit $FIX_HEAD"* ]]; then
        record_fail "auto-merge-pinned-to-fix-commit" "immediate merge attempt not pinned to the pushed fix commit: '$immediate_line'"; return
    fi
    if [[ "$auto_line" != *"--match-head-commit $FIX_HEAD"* ]]; then
        record_fail "auto-merge-pinned-to-fix-commit" "auto-merge fallback not pinned to the pushed fix commit: '$auto_line'"; return
    fi
    if grep -q -- "--match-head-commit $PREPUSH_HEAD" "$run_dir/_gh.log"; then
        record_fail "auto-merge-pinned-to-fix-commit" "a merge call pinned to the stale pre-push head instead of the pushed fix commit — gh log: $(cat "$run_dir/_gh.log")"; return
    fi
    record_pass "auto-merge-pinned-to-fix-commit"
}

# ---- case 2: a fix-carrying push must never resolve POST_MODE=skip --------

test_post_mode_never_skips_after_fix_push() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(make_bin_dir)"
    write_fix_executor "$run_dir" "applied" "$FIX_HEAD"
    local log="$run_dir/_gh.log" body_log="$run_dir/_gh-body.log"
    : > "$log"; : > "$body_log"
    # A standing marker already sits at the PRE-push head, same verdict as
    # this run's category -- the exact GitHub state behind #5010's silent skip.
    local reviews
    reviews="$(jq -nc --arg h "$PREPUSH_HEAD" \
        '[{submitted_at:"2026-06-01T00:00:00Z", state:"APPROVED", user:{login:"fake-maintainer"},
           body:("prior review\n\n<!-- mpr-review head=\($h) verdict=fix-merge -->")}]')"
    env PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$log" \
        FAKE_GH_BODY_LOG="$body_log" \
        FAKE_GH_USER="fake-maintainer" \
        FAKE_GH_PR_STATE="OPEN" \
        FAKE_GH_MERGEABLE="MERGEABLE" \
        FAKE_GH_SHA="$PREPUSH_HEAD" \
        FAKE_GH_REVIEWS="$reviews" \
        GC_MPR_DELTA_REVIEW_ENABLE=1 \
        bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category fix-merge --no-merge >/dev/null 2>&1

    local post_mode posted
    post_mode="$(field "$run_dir" '.post_mode')"
    posted="$(field "$run_dir" '.posted')"

    if [[ "$post_mode" == "skip" ]]; then
        record_fail "post-mode-never-skips-after-fix-push" "resolved to skip — the pushed fix commit was never reviewed (silent #5010 repeat)"; return
    fi
    if [[ "$post_mode" != "full" && "$post_mode" != "delta" ]]; then
        record_fail "post-mode-never-skips-after-fix-push" "expected post_mode full or delta, got $post_mode"; return
    fi
    if [[ "$posted" != "true" ]]; then
        record_fail "post-mode-never-skips-after-fix-push" "post_mode=$post_mode but posted=$posted — nothing actually reached GitHub"; return
    fi
    if ! grep -q -- "<!-- mpr-review head=$FIX_HEAD verdict=fix-merge -->" "$body_log"; then
        record_fail "post-mode-never-skips-after-fix-push" "posted marker did not record the pushed fix commit as the reviewed head — body log: $(cat "$body_log")"; return
    fi
    record_pass "post-mode-never-skips-after-fix-push"
}

test_auto_merge_pinned_to_fix_commit_after_no_op_rebase
test_post_mode_never_skips_after_fix_push

echo "[test-fix-commit-merge-pin] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
