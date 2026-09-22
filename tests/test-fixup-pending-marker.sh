#!/usr/bin/env bash
#
# test-fixup-pending-marker.sh — gm-qgc5yg part (a)/(c): publish-review.sh
# must leave a durable outstanding-fixup marker (fixup-pending.json) whenever
# it publishes a fix-merge/cherry-pick review with the promised fix still
# unpushed (fix_pending() true, gm-dfvz4j), and must clear it the moment that
# stops being true — otherwise a later, unrelated sweep (fixup-stale-alarm.py,
# see test-fixup-stale-alarm.sh) has nothing to watch, or watches a marker
# that outlives its own promise and becomes a permanent false-positive
# generator.
#
# THE INCIDENT THIS GUARDS: gm-dfvz4j's fix_pending() gate stops a SINGLE run
# from claiming ready-to-merge with no pushed fix, but is purely reactive — if
# nothing ever re-publishes with the fix applied, nothing notices the PR sits
# indefinitely (gastownhall/gascity#5010 sat 11 days; #5341, #5614, #3181 are
# three more live instances). The marker this file tests is what makes that
# state observable past the run that created it.
#
# Each case copies the run-dir fixture (same one test-fix-pending-ready-to-
# merge.sh uses; REPO_FULL=test-owner/test-repo, PR_NUMBER=9999) to a tmpdir,
# points ARTIFACT_ROOT at a private per-test tmpdir (never the real
# .gc/maintainer-pr-review — see tmp.sh's GC_CITY_ROOT isolation note for why
# ambient defaults are dangerous here), runs publish-review.sh --no-merge with
# fake gh on PATH, and inspects the marker file directly.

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

# write_fix_executor <run_dir> <status> [commit] — same helper as
# test-fix-pending-ready-to-merge.sh; pass status "" to remove any
# fix-executor.json (the "no executor pass ran at all" shape).
write_fix_executor() {
    local run_dir="$1" status="$2" commit="${3:-}"
    if [[ -z "$status" ]]; then
        rm -f "$run_dir/fix-executor.json"
        return
    fi
    jq -n --arg status "$status" --arg commit "$commit" \
        '{status: $status, commit: $commit}' > "$run_dir/fix-executor.json"
}

# marker_path <artifact_root> — the exact path mpr_fixup_pending_path builds
# for this fixture's fixed (owner, repo, pr) = (test-owner, test-repo, 9999).
marker_path() {
    printf '%s/test-owner-test-repo/pr-9999/fixup-pending.json' "$1"
}

# seed_marker <artifact_root> <head_sha> <first_ts> <alarmed_at> — hand-write
# a marker as if a prior run had already flagged this PR, so a test can
# observe what the NEXT publish does to it without needing two real
# publish-review.sh invocations to build up history.
seed_marker() {
    local artifact_root="$1" head="$2" first_ts="$3" alarmed_at="$4"
    local dir; dir="$(dirname "$(marker_path "$artifact_root")")"
    mkdir -p "$dir"
    jq -n --arg repo "test-owner/test-repo" --arg pr "9999" --arg head "$head" \
        --arg category "fix-merge" --arg first "$first_ts" --arg last "$first_ts" \
        --arg alarmed "$alarmed_at" \
        '{pending: true, repo: $repo, pr_number: $pr, head_sha: $head,
          category: $category, first_flagged_ts: $first, last_seen_ts: $last,
          alarmed_at: $alarmed}' \
        > "$dir/fixup-pending.json"
}

# run_publish <run_dir> <bin_dir> <artifact_root> <category> <pr_state> [extra args...]
run_publish() {
    local run_dir="$1" bin_dir="$2" artifact_root="$3" category="$4" pr_state="$5"
    shift 5
    PATH="$bin_dir:$PATH" \
    ARTIFACT_ROOT="$artifact_root" \
    FAKE_GH_PR_STATE="$pr_state" \
    FAKE_GH_MERGEABLE="MERGEABLE" \
    FAKE_GH_USER="fake-maintainer" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category "$category" --no-merge "$@" >/dev/null 2>&1
}

# ---- case 1: fix-merge, no executor at all → marker written, pending=true ----

test_marker_written_on_fix_pending() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    write_fix_executor "$run_dir" ""
    run_publish "$run_dir" "$bin_dir" "$artifact_root" fix-merge OPEN

    local marker; marker="$(marker_path "$artifact_root")"
    if [[ ! -f "$marker" ]]; then
        record_fail "marker-written-on-fix-pending" "no marker at $marker"; return
    fi
    local pending head category repo pr first alarmed
    pending="$(jq -r '.pending' "$marker")"
    head="$(jq -r '.head_sha' "$marker")"
    category="$(jq -r '.category' "$marker")"
    repo="$(jq -r '.repo' "$marker")"
    pr="$(jq -r '.pr_number' "$marker")"
    first="$(jq -r '.first_flagged_ts' "$marker")"
    alarmed="$(jq -r '.alarmed_at' "$marker")"
    [[ "$pending" == "true" ]] || { record_fail "marker-written-on-fix-pending" "pending='$pending'"; return; }
    [[ "$head" == "deadbeefcafe" ]] || { record_fail "marker-written-on-fix-pending" "head_sha='$head'"; return; }
    [[ "$category" == "fix-merge" ]] || { record_fail "marker-written-on-fix-pending" "category='$category'"; return; }
    [[ "$repo" == "test-owner/test-repo" ]] || { record_fail "marker-written-on-fix-pending" "repo='$repo'"; return; }
    [[ "$pr" == "9999" ]] || { record_fail "marker-written-on-fix-pending" "pr_number='$pr'"; return; }
    [[ -n "$first" ]] || { record_fail "marker-written-on-fix-pending" "first_flagged_ts empty"; return; }
    [[ "$alarmed" == "" ]] || { record_fail "marker-written-on-fix-pending" "alarmed_at='$alarmed', expected empty"; return; }

    record_pass "marker-written-on-fix-pending"
}

# ---- case 2: cherry-pick shares the same arm ----

test_marker_written_on_cherry_pick_pending() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    write_fix_executor "$run_dir" ""
    run_publish "$run_dir" "$bin_dir" "$artifact_root" cherry-pick OPEN

    local marker; marker="$(marker_path "$artifact_root")"
    if [[ ! -f "$marker" ]]; then
        record_fail "marker-written-on-cherry-pick-pending" "no marker at $marker"; return
    fi
    local category; category="$(jq -r '.category' "$marker")"
    [[ "$category" == "cherry-pick" ]] || { record_fail "marker-written-on-cherry-pick-pending" "category='$category'"; return; }

    record_pass "marker-written-on-cherry-pick-pending"
}

# ---- case 3: auto-merge never writes a marker ----

test_marker_not_written_on_auto_merge() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    run_publish "$run_dir" "$bin_dir" "$artifact_root" auto-merge OPEN

    local marker; marker="$(marker_path "$artifact_root")"
    if [[ -f "$marker" ]]; then
        record_fail "marker-not-written-on-auto-merge" "unexpected marker at $marker"; return
    fi
    record_pass "marker-not-written-on-auto-merge"
}

# ---- case 4: --dry-run exits before the marker hook ever runs ----

test_marker_not_written_on_dry_run() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    write_fix_executor "$run_dir" ""
    run_publish "$run_dir" "$bin_dir" "$artifact_root" fix-merge OPEN --dry-run

    local marker; marker="$(marker_path "$artifact_root")"
    if [[ -f "$marker" ]]; then
        record_fail "marker-not-written-on-dry-run" "unexpected marker at $marker"; return
    fi
    record_pass "marker-not-written-on-dry-run"
}

# ---- case 5: PR already not-OPEN upstream → skip-silencer exits first ----

test_marker_not_written_on_skipped_pr_state() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    write_fix_executor "$run_dir" ""
    run_publish "$run_dir" "$bin_dir" "$artifact_root" fix-merge MERGED

    local marker; marker="$(marker_path "$artifact_root")"
    if [[ -f "$marker" ]]; then
        record_fail "marker-not-written-on-skipped-pr-state" "unexpected marker at $marker"; return
    fi
    record_pass "marker-not-written-on-skipped-pr-state"
}

# ---- case 6: a pre-existing marker clears on request-changes ----

test_marker_clears_on_request_changes() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    write_fix_executor "$run_dir" ""
    run_publish "$run_dir" "$bin_dir" "$artifact_root" fix-merge OPEN
    local marker; marker="$(marker_path "$artifact_root")"
    [[ -f "$marker" ]] || { record_fail "marker-clears-on-request-changes" "setup failed: no marker created"; return; }

    local run_dir2; run_dir2="$(make_run_dir)"
    run_publish "$run_dir2" "$bin_dir" "$artifact_root" request-changes OPEN

    if [[ -f "$marker" ]]; then
        record_fail "marker-clears-on-request-changes" "marker survived a request-changes publish"; return
    fi
    record_pass "marker-clears-on-request-changes"
}

# ---- case 7: a pre-existing marker clears on close-superseded ----

test_marker_clears_on_close_superseded() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    write_fix_executor "$run_dir" ""
    run_publish "$run_dir" "$bin_dir" "$artifact_root" fix-merge OPEN
    local marker; marker="$(marker_path "$artifact_root")"
    [[ -f "$marker" ]] || { record_fail "marker-clears-on-close-superseded" "setup failed: no marker created"; return; }

    local run_dir2; run_dir2="$(make_run_dir)"
    run_publish "$run_dir2" "$bin_dir" "$artifact_root" close-superseded OPEN --superseded-by '#999'

    if [[ -f "$marker" ]]; then
        record_fail "marker-clears-on-close-superseded" "marker survived a close-superseded publish"; return
    fi
    record_pass "marker-clears-on-close-superseded"
}

# ---- case 8: a later run with an applied fix clears the marker ----

test_marker_clears_on_applied_fix() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    write_fix_executor "$run_dir" ""
    run_publish "$run_dir" "$bin_dir" "$artifact_root" fix-merge OPEN
    local marker; marker="$(marker_path "$artifact_root")"
    [[ -f "$marker" ]] || { record_fail "marker-clears-on-applied-fix" "setup failed: no marker created"; return; }

    local run_dir2; run_dir2="$(make_run_dir)"
    write_fix_executor "$run_dir2" "applied" "deadbeef1234"
    run_publish "$run_dir2" "$bin_dir" "$artifact_root" fix-merge OPEN

    if [[ -f "$marker" ]]; then
        record_fail "marker-clears-on-applied-fix" "marker survived a run with an applied fix-executor commit"; return
    fi
    record_pass "marker-clears-on-applied-fix"
}

# ---- case 9: same head re-observed → first_flagged_ts/alarmed_at preserved ----

test_first_flagged_ts_preserved_same_head() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    local marker; marker="$(marker_path "$artifact_root")"
    seed_marker "$artifact_root" "deadbeefcafe" "2020-01-01T00:00:00Z" "2020-06-01T00:00:00Z"

    write_fix_executor "$run_dir" ""
    run_publish "$run_dir" "$bin_dir" "$artifact_root" fix-merge OPEN

    local first last alarmed
    first="$(jq -r '.first_flagged_ts' "$marker")"
    last="$(jq -r '.last_seen_ts' "$marker")"
    alarmed="$(jq -r '.alarmed_at' "$marker")"
    if [[ "$first" != "2020-01-01T00:00:00Z" ]]; then
        record_fail "first-flagged-ts-preserved-same-head" "first_flagged_ts changed to '$first'"; return
    fi
    if [[ "$alarmed" != "2020-06-01T00:00:00Z" ]]; then
        record_fail "first-flagged-ts-preserved-same-head" "alarmed_at changed to '$alarmed'"; return
    fi
    if [[ "$last" == "2020-01-01T00:00:00Z" ]]; then
        record_fail "first-flagged-ts-preserved-same-head" "last_seen_ts did not advance"; return
    fi
    record_pass "first-flagged-ts-preserved-same-head"
}

# ---- case 10: different head observed → first_flagged_ts/alarmed_at reset ----

test_first_flagged_ts_resets_on_different_head() {
    local run_dir bin_dir artifact_root
    run_dir="$(make_run_dir)"; bin_dir="$(with_fake_gh)"; artifact_root="$(mpr_test_tmpdir artifacts)"
    local marker; marker="$(marker_path "$artifact_root")"
    seed_marker "$artifact_root" "oldhead000000" "2020-01-01T00:00:00Z" "2020-06-01T00:00:00Z"

    write_fix_executor "$run_dir" ""
    run_publish "$run_dir" "$bin_dir" "$artifact_root" fix-merge OPEN

    local head first alarmed
    head="$(jq -r '.head_sha' "$marker")"
    first="$(jq -r '.first_flagged_ts' "$marker")"
    alarmed="$(jq -r '.alarmed_at' "$marker")"
    if [[ "$head" != "deadbeefcafe" ]]; then
        record_fail "first-flagged-ts-resets-on-different-head" "head_sha='$head'"; return
    fi
    if [[ "$first" == "2020-01-01T00:00:00Z" ]]; then
        record_fail "first-flagged-ts-resets-on-different-head" "first_flagged_ts was not reset"; return
    fi
    if [[ "$alarmed" != "" ]]; then
        record_fail "first-flagged-ts-resets-on-different-head" "alarmed_at was not reset, still '$alarmed'"; return
    fi
    record_pass "first-flagged-ts-resets-on-different-head"
}

test_marker_written_on_fix_pending
test_marker_written_on_cherry_pick_pending
test_marker_not_written_on_auto_merge
test_marker_not_written_on_dry_run
test_marker_not_written_on_skipped_pr_state
test_marker_clears_on_request_changes
test_marker_clears_on_close_superseded
test_marker_clears_on_applied_fix
test_first_flagged_ts_preserved_same_head
test_first_flagged_ts_resets_on_different_head

echo "[test-fixup-pending-marker] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
