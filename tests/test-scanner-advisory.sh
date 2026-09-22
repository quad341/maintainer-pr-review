#!/usr/bin/env bash
#
# test-scanner-advisory.sh — exercise scanner-advisory-lib.sh (gm-qq561t):
# the four-property vulnerability-scanner advisory exception plus its
# mandatory paired emergency-fix-routing arm. Stubs gh/gc, asserts function
# output/return codes and fake-log content, the same way test-ci-gate.sh
# asserts the merge branch taken by attempt_merge_with_ci_gate.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
FAKE_GC_BIN="$TEST_DIR/lib/fake-gc.sh"
source "$TEST_DIR/lib/tmp.sh"

# gastownhall/gascity is the one repo in repo-policy.py with real
# scanner_advisory_checks declared (govulncheck.yml/container-scan.yml/
# scorecard.yml) and a real branch_protection_ruleset_id (14017226).
# Defaulting to it here means the declared-check and required-ruleset
# tests below exercise real production policy data instead of a fictional
# test-only repo, while gh/gc are still the fakes.
GASCITY="gastownhall/gascity"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 -- $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected '$expected', got '$actual'"
    fi
}

assert_branch() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" =~ $expected ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected /$expected/, got '$actual'"
    fi
}

with_fake_bins() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir sa)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    ln -s "$FAKE_GC_BIN" "$bin_dir/gc"
    mkdir -p "$bin_dir/artifacts"
    printf '%s' "$bin_dir"
}

# run_sa DIR CODE [KEY=VALUE...]: eval CODE with ci-gate-lib.sh (which
# sources scanner-advisory-lib.sh) in scope, gh/gc pointed at the fakes,
# REPO_FULL defaulted to $GASCITY. Unlike test-ci-gate.sh's run_case, which
# hardcodes REPO_FULL AFTER the caller-override loop so it can never be
# changed, some tests here need an off-gascity repo specifically to prove
# the undeclared-repo/no-ruleset paths -- so the default is applied BEFORE
# caller overrides, deliberately inverted from that precedent.
run_sa() {
    local d="$1" code="$2"; shift 2
    (
        set +e
        export PATH="$d:$PATH"
        export FAKE_GH_LOG="$d/_gh.log"; : > "$FAKE_GH_LOG"
        export FAKE_GC_LOG="$d/_gc.log"; : > "$FAKE_GC_LOG"
        export ARTIFACT_ROOT="$d/artifacts"
        export REPO_FULL="$GASCITY"
        export PR_NUMBER=9999
        export CI_POLL_INTERVAL=1
        export GC_MPR_SA_TRIGGER_TIMEOUT=3
        export GC_MPR_SA_CACHE_TTL=3600

        local kv
        for kv in "$@"; do
            export "$kv"
        done

        . "$PACK_DIR/scripts/ci-gate-lib.sh"
        eval "$code"
    )
}

# ---------------- mpr_sa_slug ----------------

test_slug_basic() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_slug "Go module vulnerabilities"')"
    assert_eq "slug-basic" "go-module-vulnerabilities" "$out"
}

test_slug_repo_slash() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_slug "gastownhall/gascity"')"
    assert_eq "slug-repo-slash" "gastownhall-gascity" "$out"
}

test_slug_weird_chars() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_slug "  Scorecard analysis!! (v2)  "')"
    assert_eq "slug-weird-chars" "scorecard-analysis-v2" "$out"
}

test_slug_noop() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_slug "already-a-slug"')"
    assert_eq "slug-noop" "already-a-slug" "$out"
}

# ---------------- mpr_sa_cache_path ----------------

test_cache_path_shape() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        got="$(mpr_sa_cache_path "$ARTIFACT_ROOT" "gastownhall" "gascity" "Go module vulnerabilities" "main")"
        want_dir="$(cd "$ARTIFACT_ROOT/gastownhall-gascity/scanner-advisory/go-module-vulnerabilities" && pwd)"
        if [[ "$got" == "$want_dir/main.json" ]]; then
            echo MATCH
        else
            echo "MISMATCH got=$got want=$want_dir/main.json"
        fi
    ')"
    assert_eq "cache-path-shape" "MATCH" "$out"
}

# ---------------- mpr_sa_workflow_for_check (real repo-policy.py data) ----------------

test_workflow_for_check_declared() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_workflow_for_check "Go module vulnerabilities"')"
    assert_eq "workflow-for-check-declared" "govulncheck.yml" "$out"
}

test_workflow_for_check_undeclared_check() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_workflow_for_check "Some Random Check"')"
    assert_eq "workflow-for-check-undeclared-check" "" "$out"
}

test_workflow_for_check_undeclared_repo() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_workflow_for_check "Go module vulnerabilities"' \
        'REPO_FULL=someorg/somerepo')"
    assert_eq "workflow-for-check-undeclared-repo" "" "$out"
}

# ---------------- mpr_sa_check_is_required ----------------

test_check_is_required_no_ruleset_id_fails_closed() {
    # someorg/somerepo has no POLICIES entry -> branch_protection_ruleset_id
    # is DEFAULT_POLICY's None -> fails closed (required) WITHOUT ever
    # calling the rulesets API at all.
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_check_is_required "Go module vulnerabilities"; then
            echo REQUIRED
        else
            echo NOT_REQUIRED
        fi
    ' 'REPO_FULL=someorg/somerepo')"
    assert_eq "check-is-required-no-ruleset-id-verdict" "REQUIRED" "$out"
    if grep -q "rulesets" "$d/_gh.log" 2>/dev/null; then
        record_fail "check-is-required-no-ruleset-id-no-api-call" "expected no rulesets API call; log: $(cat "$d/_gh.log")"
    else
        record_pass "check-is-required-no-ruleset-id-no-api-call"
    fi
}

test_check_is_required_not_listed() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_check_is_required "Go module vulnerabilities"; then
            echo REQUIRED
        else
            echo NOT_REQUIRED
        fi
    ' 'FAKE_GH_RULESET_JSON={"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"Image vulnerabilities"}]}}]}')"
    assert_eq "check-is-required-not-listed" "NOT_REQUIRED" "$out"
}

test_check_is_required_listed() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_check_is_required "Go module vulnerabilities"; then
            echo REQUIRED
        else
            echo NOT_REQUIRED
        fi
    ' 'FAKE_GH_RULESET_JSON={"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"Go module vulnerabilities"}]}}]}')"
    assert_eq "check-is-required-listed" "REQUIRED" "$out"
}

test_check_is_required_api_failure_fails_closed() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_check_is_required "Go module vulnerabilities"; then
            echo REQUIRED
        else
            echo NOT_REQUIRED
        fi
    ' 'FAKE_GH_RULESET_RC=1')"
    assert_eq "check-is-required-api-failure-fails-closed" "REQUIRED" "$out"
}

test_check_is_required_malformed_rules_fails_closed() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_check_is_required "Go module vulnerabilities"; then
            echo REQUIRED
        else
            echo NOT_REQUIRED
        fi
    ' 'FAKE_GH_RULESET_JSON={"rules":"not-an-array"}')"
    assert_eq "check-is-required-malformed-rules-fails-closed" "REQUIRED" "$out"
}

# ---------------- mpr_sa_trigger_and_wait ----------------

test_trigger_and_wait_dispatch_failure() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_trigger_and_wait "govulncheck.yml" "main"' \
        'FAKE_GH_WORKFLOW_RUN_RC=1')"
    assert_eq "trigger-and-wait-dispatch-failure" "unknown" "$out"
}

test_trigger_and_wait_times_out_when_no_new_run() {
    # FAKE_GH_SA_RUN_ID_SEQ=100 has no comma, so it is STICKY (fake-gh.sh's
    # seq_pop never advances a single-element remainder) -- every run-list
    # call sees the same id as prior_id forever, so the "new run appeared"
    # check never fires and this deterministically times out.
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_trigger_and_wait "govulncheck.yml" "main"' \
        'FAKE_GH_SA_RUN_ID_SEQ=100' \
        'GC_MPR_SA_TRIGGER_TIMEOUT=2' \
        'CI_POLL_INTERVAL=1')"
    assert_eq "trigger-and-wait-times-out-when-no-new-run" "unknown" "$out"
}

test_trigger_and_wait_reaches_completion() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_trigger_and_wait "govulncheck.yml" "main"' \
        'FAKE_GH_SA_RUN_ID_SEQ=100,200' \
        'FAKE_GH_SA_RUN_STATUS=completed' \
        'FAKE_GH_SA_RUN_CONCLUSION=failure')"
    assert_eq "trigger-and-wait-reaches-completion" "failure" "$out"
}

# ---------------- mpr_sa_reproduces_on_base ----------------

test_reproduces_on_base_behind_short_circuits() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_reproduces_on_base "Go module vulnerabilities" "govulncheck.yml"; then
            echo REPRODUCES
        else
            echo DOES_NOT
        fi
    ' 'FAKE_GH_AHEAD_BY=2')"
    assert_eq "reproduces-on-base-behind-short-circuits-verdict" "DOES_NOT" "$out"
    if grep -q "workflow run" "$d/_gh.log" 2>/dev/null; then
        record_fail "reproduces-on-base-behind-short-circuits-no-dispatch" "expected no dispatch; log: $(cat "$d/_gh.log")"
    else
        record_pass "reproduces-on-base-behind-short-circuits-no-dispatch"
    fi
}

test_reproduces_on_base_fresh_reproduces() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_reproduces_on_base "Go module vulnerabilities" "govulncheck.yml"; then
            echo REPRODUCES
        else
            echo DOES_NOT
        fi
    ' 'FAKE_GH_AHEAD_BY=0' 'FAKE_GH_SA_RUN_ID_SEQ=100,200' \
      'FAKE_GH_SA_RUN_STATUS=completed' 'FAKE_GH_SA_RUN_CONCLUSION=failure')"
    assert_eq "reproduces-on-base-fresh-reproduces" "REPRODUCES" "$out"
}

test_reproduces_on_base_fresh_does_not_reproduce() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_reproduces_on_base "Go module vulnerabilities" "govulncheck.yml"; then
            echo REPRODUCES
        else
            echo DOES_NOT
        fi
    ' 'FAKE_GH_AHEAD_BY=0' 'FAKE_GH_SA_RUN_ID_SEQ=100,200' \
      'FAKE_GH_SA_RUN_STATUS=completed' 'FAKE_GH_SA_RUN_CONCLUSION=success')"
    assert_eq "reproduces-on-base-fresh-does-not-reproduce" "DOES_NOT" "$out"
}

test_reproduces_on_base_dispatch_failure_does_not_reproduce() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_reproduces_on_base "Go module vulnerabilities" "govulncheck.yml"; then
            echo REPRODUCES
        else
            echo DOES_NOT
        fi
    ' 'FAKE_GH_AHEAD_BY=0' 'FAKE_GH_WORKFLOW_RUN_RC=1')"
    assert_eq "reproduces-on-base-dispatch-failure-does-not-reproduce" "DOES_NOT" "$out"
}

test_reproduces_on_base_cache_hit_skips_dispatch() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        cache_file="$(mpr_sa_cache_path "$ARTIFACT_ROOT" "gastownhall" "gascity" "Go module vulnerabilities" "main")"
        printf "{\"conclusion\":\"failure\",\"checked_at\":%s}" "$(date +%s)" > "$cache_file"
        if mpr_sa_reproduces_on_base "Go module vulnerabilities" "govulncheck.yml"; then
            echo REPRODUCES
        else
            echo DOES_NOT
        fi
    ' 'FAKE_GH_AHEAD_BY=0')"
    assert_eq "reproduces-on-base-cache-hit-skips-dispatch-verdict" "REPRODUCES" "$out"
    if grep -q "workflow run" "$d/_gh.log" 2>/dev/null; then
        record_fail "reproduces-on-base-cache-hit-skips-dispatch-no-dispatch" "expected no dispatch; log: $(cat "$d/_gh.log")"
    else
        record_pass "reproduces-on-base-cache-hit-skips-dispatch-no-dispatch"
    fi
}

test_reproduces_on_base_cache_expired_redispatches() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        cache_file="$(mpr_sa_cache_path "$ARTIFACT_ROOT" "gastownhall" "gascity" "Go module vulnerabilities" "main")"
        stale_ts=$(( $(date +%s) - 999999 ))
        printf "{\"conclusion\":\"failure\",\"checked_at\":%s}" "$stale_ts" > "$cache_file"
        if mpr_sa_reproduces_on_base "Go module vulnerabilities" "govulncheck.yml"; then
            echo REPRODUCES
        else
            echo DOES_NOT
        fi
    ' 'FAKE_GH_AHEAD_BY=0' 'GC_MPR_SA_CACHE_TTL=60' \
      'FAKE_GH_SA_RUN_ID_SEQ=100,200' \
      'FAKE_GH_SA_RUN_STATUS=completed' 'FAKE_GH_SA_RUN_CONCLUSION=success')"
    assert_eq "reproduces-on-base-cache-expired-redispatches" "DOES_NOT" "$out"
}

# ---------------- mpr_sa_existing_fix_bead / mpr_sa_ensure_fix_bead ----------------

test_existing_fix_bead_dedup_hit() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_existing_fix_bead "gascity" "Go module vulnerabilities"' \
        'FAKE_GC_LIST_JSON=[{"id":"gm-oldfix1","title":"Scanner advisory fix: Go module vulnerabilities red on gastownhall/gascity (repo-wide, gm-qq561t)"}]')"
    assert_eq "existing-fix-bead-dedup-hit" "gm-oldfix1" "$out"
}

test_existing_fix_bead_no_match_fails_open() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_existing_fix_bead "gascity" "Go module vulnerabilities"')"
    assert_eq "existing-fix-bead-no-match-fails-open" "" "$out"
}

test_ensure_fix_bead_dedup_reuses_existing() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_ensure_fix_bead "Go module vulnerabilities"' \
        'FAKE_GC_LIST_JSON=[{"id":"gm-oldfix1","title":"Scanner advisory fix: Go module vulnerabilities red on gastownhall/gascity (repo-wide, gm-qq561t)"}]')"
    assert_eq "ensure-fix-bead-dedup-reuses-existing-verdict" "gm-oldfix1" "$out"
    if grep -q "bd --rig gascity create" "$d/_gc.log" 2>/dev/null; then
        record_fail "ensure-fix-bead-dedup-reuses-existing-no-create" "expected no create call; log: $(cat "$d/_gc.log")"
    else
        record_pass "ensure-fix-bead-dedup-reuses-existing-no-create"
    fi
}

test_ensure_fix_bead_creates_and_routes() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_ensure_fix_bead "Go module vulnerabilities"' \
        'FAKE_GC_BEAD_ID=gm-newfix1')"
    assert_eq "ensure-fix-bead-creates-and-routes-verdict" "gm-newfix1" "$out"
    if grep -Fq "bd --rig gascity create --title Scanner advisory fix: Go module vulnerabilities red on gastownhall/gascity (repo-wide, gm-qq561t)" "$d/_gc.log" 2>/dev/null \
       && grep -Fq "sling gascity/builder gm-newfix1" "$d/_gc.log" 2>/dev/null \
       && grep -Fq "bd --rig gascity update gm-newfix1 --assignee=" "$d/_gc.log" 2>/dev/null; then
        record_pass "ensure-fix-bead-creates-and-routes-side-effects"
    else
        record_fail "ensure-fix-bead-creates-and-routes-side-effects" "gc_log: $(cat "$d/_gc.log")"
    fi
}

test_ensure_fix_bead_create_failure() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_ensure_fix_bead "Go module vulnerabilities"; then
            echo UNEXPECTED_SUCCESS
        else
            echo FAILED
        fi
    ' 'FAKE_GC_CREATE_FAIL=1')"
    assert_eq "ensure-fix-bead-create-failure" "FAILED" "$out"
}

test_ensure_fix_bead_no_rig_mapping() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_ensure_fix_bead "Go module vulnerabilities"; then
            echo UNEXPECTED_SUCCESS
        else
            echo FAILED
        fi
    ' 'REPO_FULL=someorg/somerepo')"
    assert_eq "ensure-fix-bead-no-rig-mapping-verdict" "FAILED" "$out"
    if [[ -s "$d/_gc.log" ]]; then
        record_fail "ensure-fix-bead-no-rig-mapping-no-gc-calls" "expected no gc calls at all; log: $(cat "$d/_gc.log")"
    else
        record_pass "ensure-fix-bead-no-rig-mapping-no-gc-calls"
    fi
}

# ---------------- mpr_sa_post_advisory_comment ----------------

test_post_advisory_comment_fresh() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_post_advisory_comment "Go module vulnerabilities" "gm-newfix1"; echo DONE')"
    assert_eq "post-advisory-comment-fresh-verdict" "DONE" "$out"
    if grep -q "pr comment" "$d/_gh.log" 2>/dev/null; then
        record_pass "post-advisory-comment-fresh-posts"
    else
        record_fail "post-advisory-comment-fresh-posts" "expected pr comment; log: $(cat "$d/_gh.log")"
    fi
}

test_post_advisory_comment_dedup_skip() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" 'mpr_sa_post_advisory_comment "Go module vulnerabilities" "gm-newfix1"; echo DONE' \
        'FAKE_GH_COMMENTS=[{"body":"blah <!-- mpr-scanner-advisory check=go-module-vulnerabilities --> blah"}]')"
    assert_eq "post-advisory-comment-dedup-skip-verdict" "DONE" "$out"
    if grep -q "pr comment" "$d/_gh.log" 2>/dev/null; then
        record_fail "post-advisory-comment-dedup-skip-no-post" "expected no pr comment; log: $(cat "$d/_gh.log")"
    else
        record_pass "post-advisory-comment-dedup-skip-no-post"
    fi
}

# ---------------- mpr_sa_all_failures_exempt (orchestrator) ----------------

test_orchestrator_no_failures_refuses() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_all_failures_exempt; then echo EXEMPT; else echo NOT_EXEMPT; fi
    ' 'FAKE_GH_CI_STATE=passing')"
    assert_eq "orchestrator-no-failures-refuses" "NOT_EXEMPT" "$out"
}

test_orchestrator_check_not_declared_refuses() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_all_failures_exempt; then echo EXEMPT; else echo NOT_EXEMPT; fi
    ' 'FAKE_GH_CI_STATE=failing')"
    assert_eq "orchestrator-check-not-declared-refuses-verdict" "NOT_EXEMPT" "$out"
    if [[ -s "$d/_gc.log" ]]; then
        record_fail "orchestrator-check-not-declared-refuses-no-gc-activity" "expected no gc calls; log: $(cat "$d/_gc.log")"
    else
        record_pass "orchestrator-check-not-declared-refuses-no-gc-activity"
    fi
}

test_orchestrator_check_required_refuses() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_all_failures_exempt; then echo EXEMPT; else echo NOT_EXEMPT; fi
    ' 'FAKE_GH_CI_STATE={"statusCheckRollup":[{"name":"Go module vulnerabilities","conclusion":"FAILURE"}]}' \
      'FAKE_GH_RULESET_JSON={"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"Go module vulnerabilities"}]}}]}')"
    assert_eq "orchestrator-check-required-refuses" "NOT_EXEMPT" "$out"
}

test_orchestrator_check_does_not_reproduce_refuses() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_all_failures_exempt; then echo EXEMPT; else echo NOT_EXEMPT; fi
    ' 'FAKE_GH_CI_STATE={"statusCheckRollup":[{"name":"Go module vulnerabilities","conclusion":"FAILURE"}]}' \
      'FAKE_GH_AHEAD_BY=0' 'FAKE_GH_SA_RUN_ID_SEQ=100,200' \
      'FAKE_GH_SA_RUN_STATUS=completed' 'FAKE_GH_SA_RUN_CONCLUSION=success')"
    assert_eq "orchestrator-check-does-not-reproduce-refuses" "NOT_EXEMPT" "$out"
}

test_orchestrator_single_exempt_succeeds() {
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_all_failures_exempt; then echo EXEMPT; else echo NOT_EXEMPT; fi
    ' 'FAKE_GH_CI_STATE={"statusCheckRollup":[{"name":"Go module vulnerabilities","conclusion":"FAILURE"}]}' \
      'FAKE_GH_AHEAD_BY=0' 'FAKE_GH_SA_RUN_ID_SEQ=100,200' \
      'FAKE_GH_SA_RUN_STATUS=completed' 'FAKE_GH_SA_RUN_CONCLUSION=failure' \
      'FAKE_GC_BEAD_ID=gm-newfix2')"
    assert_eq "orchestrator-single-exempt-succeeds-verdict" "EXEMPT" "$out"
    if grep -Fq "bd --rig gascity create --title Scanner advisory fix: Go module vulnerabilities red on gastownhall/gascity (repo-wide, gm-qq561t)" "$d/_gc.log" 2>/dev/null; then
        record_pass "orchestrator-single-exempt-succeeds-files-bead"
    else
        record_fail "orchestrator-single-exempt-succeeds-files-bead" "gc_log: $(cat "$d/_gc.log")"
    fi
    if grep -q "pr comment" "$d/_gh.log" 2>/dev/null; then
        record_pass "orchestrator-single-exempt-succeeds-posts-comment"
    else
        record_fail "orchestrator-single-exempt-succeeds-posts-comment" "gh_log: $(cat "$d/_gh.log")"
    fi
}

test_orchestrator_exempt_first_disqualified_second_refuses_all() {
    # The two-pass guarantee (mpr_sa_all_failures_exempt's header comment):
    # verify-all before act-any. "Go module vulnerabilities" individually
    # passes every pass-1 gate (declared, not required, reproduces) and
    # would be added to exempt_checks -- but "Image vulnerabilities" (also
    # declared for gascity) fails the is-required gate and triggers an
    # immediate whole-function return 1. Pass 2 (file bead + comment) must
    # never run for EITHER check, including the one that individually
    # qualified -- assert zero gc activity and no PR comment.
    local d out
    d="$(with_fake_bins)"
    out="$(run_sa "$d" '
        if mpr_sa_all_failures_exempt; then echo EXEMPT; else echo NOT_EXEMPT; fi
    ' 'FAKE_GH_CI_STATE={"statusCheckRollup":[{"name":"Go module vulnerabilities","conclusion":"FAILURE"},{"name":"Image vulnerabilities","conclusion":"FAILURE"}]}' \
      'FAKE_GH_RULESET_JSON={"rules":[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"Image vulnerabilities"}]}}]}' \
      'FAKE_GH_AHEAD_BY=0' 'FAKE_GH_SA_RUN_ID_SEQ=100,200' \
      'FAKE_GH_SA_RUN_STATUS=completed' 'FAKE_GH_SA_RUN_CONCLUSION=failure')"
    assert_eq "orchestrator-exempt-first-disqualified-second-verdict" "NOT_EXEMPT" "$out"
    if [[ -s "$d/_gc.log" ]]; then
        record_fail "orchestrator-exempt-first-disqualified-second-no-gc-activity" "expected no gc calls; log: $(cat "$d/_gc.log")"
    else
        record_pass "orchestrator-exempt-first-disqualified-second-no-gc-activity"
    fi
    if grep -q "pr comment" "$d/_gh.log" 2>/dev/null; then
        record_fail "orchestrator-exempt-first-disqualified-second-no-comment" "expected no pr comment; log: $(cat "$d/_gh.log")"
    else
        record_pass "orchestrator-exempt-first-disqualified-second-no-comment"
    fi
}

# ---------------- integration: attempt_merge_with_ci_gate ----------------

make_sa_run_dir() {
    local synth_ci="$1"
    local tmp
    tmp="$(mpr_test_tmpdir sa-rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    jq --arg ci "$synth_ci" '
        .pr_state.ci_status = $ci
        | .repo_policy.auto_merge_enabled = true
    ' "$tmp/review-decision.json" > "$tmp/review-decision.json.tmp"
    mv "$tmp/review-decision.json.tmp" "$tmp/review-decision.json"
    printf '%s' "$tmp"
}

run_sa_gate_case() {
    local run_dir="$1" d="$2"; shift 2
    local result_file="$run_dir/_branch.txt"
    (
        set +e
        export PATH="$d:$PATH"
        export FAKE_GH_LOG="$d/_gh.log"; : > "$FAKE_GH_LOG"
        export FAKE_GC_LOG="$d/_gc.log"; : > "$FAKE_GC_LOG"
        export ARTIFACT_ROOT="$d/artifacts"
        export REPO_FULL="$GASCITY"
        export PR_NUMBER=9999
        export RUN_DIR="$run_dir"
        export CATEGORY="fix-merge"
        export NO_MERGE="false"
        : "${CI_WAIT_TIMEOUT:=2}"; : "${CI_RERUN_TIMEOUT:=2}"
        : "${CI_POLL_INTERVAL:=1}"; : "${CI_RERUN_SETTLE_TIMEOUT:=2}"
        : "${GC_MPR_SA_TRIGGER_TIMEOUT:=3}"
        export CI_WAIT_TIMEOUT CI_RERUN_TIMEOUT CI_POLL_INTERVAL CI_RERUN_SETTLE_TIMEOUT GC_MPR_SA_TRIGGER_TIMEOUT

        local kv
        for kv in "$@"; do
            export "$kv"
        done

        publish() { echo "PUBLISH" > "$result_file"; }
        escalate_to_human_hold() { printf 'ESCALATE: %s\n' "$1" > "$result_file"; }
        mpr_merge_block_path() { :; }; mpr_merge_block_active() { return 1; }
        mpr_arch_hold_path() { :; }; mpr_arch_hold_active() { return 1; }

        . "$PACK_DIR/scripts/ci-gate-lib.sh"
        attempt_merge_with_ci_gate
    )
    local got=""
    [[ -f "$result_file" ]] && got="$(cat "$result_file")"
    printf '%s\n' "$got"
}

test_integration_exempt_check_publishes() {
    local d rd out
    d="$(with_fake_bins)"
    rd="$(make_sa_run_dir "failing")"
    out="$(run_sa_gate_case "$rd" "$d" \
        'FAKE_GH_CI_STATE={"statusCheckRollup":[{"name":"Go module vulnerabilities","conclusion":"FAILURE"}]}' \
        'FAKE_GH_AHEAD_BY=0' 'FAKE_GH_SA_RUN_ID_SEQ=100,200' \
        'FAKE_GH_SA_RUN_STATUS=completed' 'FAKE_GH_SA_RUN_CONCLUSION=failure')"
    assert_branch "integration-exempt-check-publishes" "^PUBLISH$" "$out"
}

test_integration_non_exempt_check_still_escalates() {
    # "build" (fake-gh.sh's FAKE_GH_CI_STATE=failing shorthand check name) is
    # not a declared gascity scanner-advisory check, so mpr_sa_all_failures_
    # exempt refuses fast (fails the declared-check gate) and the gate falls
    # through to its pre-existing flake-rerun/escalate path -- same fixture
    # and assertion shape as test-ci-gate.sh's no-runs-to-rerun precedent.
    local d rd out
    d="$(with_fake_bins)"
    rd="$(make_sa_run_dir "failing")"
    out="$(run_sa_gate_case "$rd" "$d" \
        'FAKE_GH_CI_STATE=failing' 'FAKE_GH_RUN_IDS=')"
    assert_branch "integration-non-exempt-check-still-escalates" "^ESCALATE:.*no failed workflow runs" "$out"
}

test_slug_basic
test_slug_repo_slash
test_slug_weird_chars
test_slug_noop
test_cache_path_shape
test_workflow_for_check_declared
test_workflow_for_check_undeclared_check
test_workflow_for_check_undeclared_repo
test_check_is_required_no_ruleset_id_fails_closed
test_check_is_required_not_listed
test_check_is_required_listed
test_check_is_required_api_failure_fails_closed
test_check_is_required_malformed_rules_fails_closed
test_trigger_and_wait_dispatch_failure
test_trigger_and_wait_times_out_when_no_new_run
test_trigger_and_wait_reaches_completion
test_reproduces_on_base_behind_short_circuits
test_reproduces_on_base_fresh_reproduces
test_reproduces_on_base_fresh_does_not_reproduce
test_reproduces_on_base_dispatch_failure_does_not_reproduce
test_reproduces_on_base_cache_hit_skips_dispatch
test_reproduces_on_base_cache_expired_redispatches
test_existing_fix_bead_dedup_hit
test_existing_fix_bead_no_match_fails_open
test_ensure_fix_bead_dedup_reuses_existing
test_ensure_fix_bead_creates_and_routes
test_ensure_fix_bead_create_failure
test_ensure_fix_bead_no_rig_mapping
test_post_advisory_comment_fresh
test_post_advisory_comment_dedup_skip
test_orchestrator_no_failures_refuses
test_orchestrator_check_not_declared_refuses
test_orchestrator_check_required_refuses
test_orchestrator_check_does_not_reproduce_refuses
test_orchestrator_single_exempt_succeeds
test_orchestrator_exempt_first_disqualified_second_refuses_all
test_integration_exempt_check_publishes
test_integration_non_exempt_check_still_escalates

echo "[test-scanner-advisory] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
