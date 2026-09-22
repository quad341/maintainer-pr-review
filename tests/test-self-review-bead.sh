#!/usr/bin/env bash
#
# test-self-review-bead.sh — verify publish-review.sh files a tracked
# bead when the synthesis verdict is request-changes on a self-authored
# PR in a maintained repo (gm-mig0kf C).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
FAKE_GC_BIN="$TEST_DIR/lib/fake-gc.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

make_run_dir() {
    local tmp
    tmp="$(mpr_test_tmpdir rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    # Add a synthesis-output.md to be referenced in the bead description.
    printf '## Category\nrequest-changes\n\n## Top Findings\n- medium: please add tests for the new code path\n' > "$tmp/synthesis-output.md"
    printf '%s' "$tmp"
}

with_fake_bins() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir bins)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    ln -s "$FAKE_GC_BIN"  "$bin_dir/gc"
    printf '%s' "$bin_dir"
}

# Force the fixture into the configuration the test expects. Each case
# overrides what it needs (author identity, is_maintained_repo, etc.).
configure_run_dir() {
    local run_dir="$1" author="$2" maintained="$3"
    # Set author login on metadata.json
    jq --arg login "$author" '.author.login = $login' \
        "$run_dir/metadata.json" > "$run_dir/metadata.json.tmp"
    mv "$run_dir/metadata.json.tmp" "$run_dir/metadata.json"
    # Toggle is_maintained_repo on repo-policy.json
    jq --argjson maintained "$maintained" '.is_maintained_repo = $maintained' \
        "$run_dir/repo-policy.json" > "$run_dir/repo-policy.json.tmp"
    mv "$run_dir/repo-policy.json.tmp" "$run_dir/repo-policy.json"
}

# ---------------- case 1: maintained + self-author → bead filed ----------------

case_maintained_self_review_files_bead() {
    local run_dir bin_dir gh_log gc_log
    run_dir="$(make_run_dir)"
    bin_dir="$(with_fake_bins)"
    gh_log="$run_dir/_gh.log"; : > "$gh_log"
    gc_log="$run_dir/_gc.log"; : > "$gc_log"

    configure_run_dir "$run_dir" "fake-author-self" "true"

    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$gh_log" \
    FAKE_GC_LOG="$gc_log" \
    FAKE_GH_USER="fake-author-self" \
    FAKE_GC_BEAD_ID="gm-newbd" \
    FAKE_GH_PR_STATE="OPEN" \
    FAKE_GH_MERGEABLE="MERGEABLE" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category request-changes >/dev/null 2>&1
    local rc=$?
    if [[ $rc -ne 0 ]]; then
        record_fail "maintained-self-review/exit-0" "rc=$rc"
        return
    fi
    record_pass "maintained-self-review/exit-0"

    # publish-result.json reflects the filed bead id
    local bead_id
    bead_id="$(jq -r '.self_review_bead_id // ""' "$run_dir/publish-result.json")"
    if [[ "$bead_id" == "gm-newbd" ]]; then
        record_pass "maintained-self-review/result-records-bead-id"
    else
        record_fail "maintained-self-review/result-records-bead-id" "got: $bead_id"
    fi

    # gc bd create was invoked with the expected title
    if grep -Fq "Self-review request-changes: PR #9999 on test-owner/test-repo" "$gc_log"; then
        record_pass "maintained-self-review/bd-create-title"
    else
        record_fail "maintained-self-review/bd-create-title" "$(cat "$gc_log")"
    fi

    # gc sling to <rig>/builder was issued
    if grep -Fq "sling test-repo/builder gm-newbd" "$gc_log"; then
        record_pass "maintained-self-review/slings-to-builder"
    else
        record_fail "maintained-self-review/slings-to-builder" "$(cat "$gc_log")"
    fi

    # Assignee-clear update was issued (sling-leave-assignee-blank workaround)
    if grep -Fq "bd --rig test-repo update gm-newbd --assignee=" "$gc_log"; then
        record_pass "maintained-self-review/clears-assignee"
    else
        record_fail "maintained-self-review/clears-assignee" "$(cat "$gc_log")"
    fi

    # Follow-up PR comment links the bead
    if grep -Fq "Filed self-review action items as \`gm-newbd\`" "$gh_log"; then
        record_pass "maintained-self-review/links-bead-on-pr"
    else
        record_fail "maintained-self-review/links-bead-on-pr" "$(cat "$gh_log")"
    fi

    # Formal review state was NOT requested (gh pr review)
    if grep -Eq "gh pr review .* --request-changes" "$gh_log"; then
        record_fail "maintained-self-review/no-formal-review" "found gh pr review in: $(cat "$gh_log")"
    else
        record_pass "maintained-self-review/no-formal-review"
    fi
}

# ---------------- case 2: non-maintained + self-author → no bead, just comment ----------------

case_non_maintained_self_review_skips_bead() {
    local run_dir bin_dir gh_log gc_log
    run_dir="$(make_run_dir)"
    bin_dir="$(with_fake_bins)"
    gh_log="$run_dir/_gh.log"; : > "$gh_log"
    gc_log="$run_dir/_gc.log"; : > "$gc_log"

    configure_run_dir "$run_dir" "fake-author-self" "false"

    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$gh_log" \
    FAKE_GC_LOG="$gc_log" \
    FAKE_GH_USER="fake-author-self" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category request-changes >/dev/null 2>&1

    # No bd create call expected
    if grep -Fq "bd " "$gc_log" && grep -Fq "create" "$gc_log"; then
        record_fail "non-maintained-self-review/skips-bead" "gc was invoked: $(cat "$gc_log")"
    else
        record_pass "non-maintained-self-review/skips-bead"
    fi

    # Comment was still posted
    if grep -Fq "gh pr comment" "$gh_log"; then
        record_pass "non-maintained-self-review/posts-comment"
    else
        record_fail "non-maintained-self-review/posts-comment" "$(cat "$gh_log")"
    fi

    # publish-result.json shows empty bead id
    local bead_id
    bead_id="$(jq -r '.self_review_bead_id // ""' "$run_dir/publish-result.json")"
    if [[ -z "$bead_id" ]]; then
        record_pass "non-maintained-self-review/no-bead-id-in-result"
    else
        record_fail "non-maintained-self-review/no-bead-id-in-result" "got: $bead_id"
    fi
}

# ---------------- case 3: maintained + NOT self-author → formal review, no bead ----------------

case_maintained_non_self_request_changes() {
    local run_dir bin_dir gh_log gc_log
    run_dir="$(make_run_dir)"
    bin_dir="$(with_fake_bins)"
    gh_log="$run_dir/_gh.log"; : > "$gh_log"
    gc_log="$run_dir/_gc.log"; : > "$gc_log"

    configure_run_dir "$run_dir" "external-contributor" "true"

    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$gh_log" \
    FAKE_GC_LOG="$gc_log" \
    FAKE_GH_USER="fake-maintainer" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category request-changes >/dev/null 2>&1

    # Formal review WAS used
    if grep -Eq "gh pr review .* --request-changes" "$gh_log"; then
        record_pass "external-request-changes/uses-formal-review"
    else
        record_fail "external-request-changes/uses-formal-review" "$(cat "$gh_log")"
    fi

    # No bead was filed for external contributor PRs
    if grep -Eq "bd .* create" "$gc_log"; then
        record_fail "external-request-changes/no-self-review-bead" "$(cat "$gc_log")"
    else
        record_pass "external-request-changes/no-self-review-bead"
    fi
}

# ---------------- run all ----------------

case_maintained_self_review_files_bead
case_non_maintained_self_review_skips_bead
case_maintained_non_self_request_changes

echo
echo "self-review-bead tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
