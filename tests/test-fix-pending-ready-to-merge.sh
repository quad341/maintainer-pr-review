#!/usr/bin/env bash
#
# test-fix-pending-ready-to-merge.sh — regression guard for gm-dfvz4j:
# a fix-merge/cherry-pick run must not tell anyone it's "ready to merge"
# (neither the body tail nor READY_TO_MERGE_LABEL) unless THIS run's
# fix-executor.json actually recorded a pushed commit.
#
# THE BUG: build_final_body's "ready to merge" tail and the
# READY_TO_MERGE_LABEL add fired for fix-merge/cherry-pick exactly as they do
# for auto-merge, with no check that a promised fixup commit was ever pushed.
# clear-hold.sh's post_blessed_review always calls publish-review.sh with
# --no-merge, which satisfied the old (buggy) condition unconditionally — so
# every clear of a fix-merge verdict claimed "Ready to merge" even when the
# run's fix-executor had failed, or no executor pass ran at all.
# gastownhall/gascity#5010 sat 11 days "merge-ready" with its promised fix
# never applied.
#
# Each case copies the run-dir fixture (category=fix-merge) to a tmpdir,
# optionally overrides repo-policy.json (to make labels observable) and
# fix-executor.json, runs publish-review.sh --no-merge (clear-hold's own
# invocation shape) with fake gh on PATH, and asserts publish-result.json's
# fix_pending/fix_commit fields, the posted body text, and the label gh calls.

set -euo pipefail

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

with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

# Make the label add/remove actually reach `gh` (the fixture ships with
# labels_enabled:false and an empty ready_to_merge_label, under which
# label_add/label_remove no-op before ever calling gh — see publish-review.sh's
# label helpers). Without this override the label half of the bug would be
# invisible to this test regardless of whether the fix is present.
enable_ready_to_merge_label() {
    local run_dir="$1" tmp
    tmp="$(mktemp "$run_dir/repo-policy.json.XXXXXX")"
    jq '.labels_enabled = true | .ready_to_merge_label = "ready-to-merge"' \
        "$run_dir/repo-policy.json" > "$tmp"
    mv "$tmp" "$run_dir/repo-policy.json"
}

# write_fix_executor <run_dir> <status> [commit] — write a fix-executor.json;
# pass status "" to instead remove any fix-executor.json (the "no executor
# pass ran at all" shape from the #5010 incident).
write_fix_executor() {
    local run_dir="$1" status="$2" commit="${3:-}"
    if [[ -z "$status" ]]; then
        rm -f "$run_dir/fix-executor.json"
        return
    fi
    jq -n --arg status "$status" --arg commit "$commit" \
        '{status: $status, commit: $commit}' > "$run_dir/fix-executor.json"
}

run_publish() {
    local run_dir="$1" bin_dir="$2" log="$3" body_log="$4" category="${5:-fix-merge}"
    : > "$log"; : > "$body_log"
    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$log" \
    FAKE_GH_BODY_LOG="$body_log" \
    FAKE_GH_PR_STATE="OPEN" \
    FAKE_GH_MERGEABLE="MERGEABLE" \
    FAKE_GH_USER="fake-maintainer" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category "$category" --no-merge >/dev/null 2>&1
}

# ---- case 1: no fix-executor.json at all → withhold tail + label ----

test_no_executor_file_withholds() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"
    enable_ready_to_merge_label "$run_dir"
    write_fix_executor "$run_dir" ""
    local log="$run_dir/_gh.log" body_log="$run_dir/_gh_body.log"
    run_publish "$run_dir" "$bin_dir" "$log" "$body_log" fix-merge

    local fix_pending fix_commit
    fix_pending="$(jq -r '.fix_pending' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    fix_commit="$(jq -r '.fix_commit' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if [[ "$fix_pending" != "true" ]]; then
        record_fail "no-executor-file-withholds" "expected fix_pending=true, got '$fix_pending'"; return
    fi
    if [[ "$fix_commit" != "" ]]; then
        record_fail "no-executor-file-withholds" "expected empty fix_commit, got '$fix_commit'"; return
    fi
    if grep -Fq "only step left" "$body_log"; then
        record_fail "no-executor-file-withholds" "posted body claimed ready-to-merge with no fix ever executed — see $body_log"; return
    fi
    if ! grep -Fq "follow-up commit is still pending" "$body_log"; then
        record_fail "no-executor-file-withholds" "posted body missing the pending-fix notice — see $body_log"; return
    fi
    if grep -qE -- '--add-label ready-to-merge' "$log"; then
        record_fail "no-executor-file-withholds" "READY_TO_MERGE_LABEL was added with no fix ever executed — see $log"; return
    fi

    record_pass "no-executor-file-withholds"
}

# ---- case 2: fix-executor.json present but not applied → withhold ----

test_executor_not_applied_withholds() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"
    enable_ready_to_merge_label "$run_dir"
    write_fix_executor "$run_dir" "push_failed"
    local log="$run_dir/_gh.log" body_log="$run_dir/_gh_body.log"
    run_publish "$run_dir" "$bin_dir" "$log" "$body_log" fix-merge

    local fix_pending
    fix_pending="$(jq -r '.fix_pending' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if [[ "$fix_pending" != "true" ]]; then
        record_fail "executor-not-applied-withholds" "expected fix_pending=true, got '$fix_pending'"; return
    fi
    if grep -Fq "only step left" "$body_log"; then
        record_fail "executor-not-applied-withholds" "posted body claimed ready-to-merge after a push_failed executor run — see $body_log"; return
    fi
    if grep -qE -- '--add-label ready-to-merge' "$log"; then
        record_fail "executor-not-applied-withholds" "READY_TO_MERGE_LABEL was added after a push_failed executor run — see $log"; return
    fi
    if ! grep -qE -- '--remove-label ready-to-merge' "$log"; then
        record_fail "executor-not-applied-withholds" "expected a stale label to be actively removed — see $log"; return
    fi

    record_pass "executor-not-applied-withholds"
}

# ---- case 3: fix-executor.json applied with a real commit → tail + label ----

test_executor_applied_proceeds() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"
    enable_ready_to_merge_label "$run_dir"
    write_fix_executor "$run_dir" "applied" "deadbeef1234"
    local log="$run_dir/_gh.log" body_log="$run_dir/_gh_body.log"
    run_publish "$run_dir" "$bin_dir" "$log" "$body_log" fix-merge

    local fix_pending fix_commit
    fix_pending="$(jq -r '.fix_pending' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    fix_commit="$(jq -r '.fix_commit' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if [[ "$fix_pending" != "false" ]]; then
        record_fail "executor-applied-proceeds" "expected fix_pending=false, got '$fix_pending'"; return
    fi
    if [[ "$fix_commit" != "deadbeef1234" ]]; then
        record_fail "executor-applied-proceeds" "expected fix_commit=deadbeef1234, got '$fix_commit'"; return
    fi
    if grep -Fq "follow-up commit is still pending" "$body_log"; then
        record_fail "executor-applied-proceeds" "posted body still claimed a pending fix after a verified push — see $body_log"; return
    fi
    if ! grep -Fq "only step left" "$body_log"; then
        record_fail "executor-applied-proceeds" "posted body missing the ready-to-merge tail after a verified push — see $body_log"; return
    fi
    if ! grep -qE -- '--add-label ready-to-merge' "$log"; then
        record_fail "executor-applied-proceeds" "READY_TO_MERGE_LABEL was not added after a verified push — see $log"; return
    fi

    record_pass "executor-applied-proceeds"
}

# ---- case 4: cherry-pick shares the same fix_pending arm ----

test_cherry_pick_no_executor_withholds() {
    local run_dir bin_dir; run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"
    enable_ready_to_merge_label "$run_dir"
    write_fix_executor "$run_dir" ""
    local log="$run_dir/_gh.log" body_log="$run_dir/_gh_body.log"
    run_publish "$run_dir" "$bin_dir" "$log" "$body_log" cherry-pick

    local fix_pending
    fix_pending="$(jq -r '.fix_pending' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    if [[ "$fix_pending" != "true" ]]; then
        record_fail "cherry-pick-no-executor-withholds" "expected fix_pending=true, got '$fix_pending'"; return
    fi
    if grep -Fq "only step left" "$body_log"; then
        record_fail "cherry-pick-no-executor-withholds" "posted body claimed ready-to-merge with no fix ever executed — see $body_log"; return
    fi
    if grep -qE -- '--add-label ready-to-merge' "$log"; then
        record_fail "cherry-pick-no-executor-withholds" "READY_TO_MERGE_LABEL was added with no fix ever executed — see $log"; return
    fi

    record_pass "cherry-pick-no-executor-withholds"
}

test_no_executor_file_withholds
test_executor_not_applied_withholds
test_executor_applied_proceeds
test_cherry_pick_no_executor_withholds

echo "[test-fix-pending-ready-to-merge] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
