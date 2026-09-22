#!/usr/bin/env bash
#
# test-ci-settled-synthesis.sh — guard the synthesis-time half of gm-1vci5a:
# summarize_ci_settled() in commands/review-pr.sh, and the .pr_state.ci_settled
# field it writes into review-decision.json.
#
# THE BUG: the gate's delta-check (attempt_merge_with_ci_gate in
# ci-gate-lib.sh) calls ANY disagreement between synthesis's ci_status read
# and its own later read a "regression". But nothing guaranteed synthesis's
# read was taken against a settled CI board — a read taken mid-population is
# not a baseline, so a later delta against it proves nothing. Mayor's fix
# (gm-wisp-m8elm): record settledness as a sibling field at synthesis time
# (summarize_ci_settled -> .pr_state.ci_settled), so the gate can tell "no
# comparable baseline yet" apart from a genuine regression. The gate side of
# this (falling through to the flake-rerun path instead of escalating) is
# covered by tests/test-ci-gate.sh; this file covers only the write side.
#
# WHY THIS IS ITS OWN FILE, NOT ADDED TO test-ci-gate.sh
# -------------------------------------------------------
# test-ci-gate.sh is scoped (per its own header) to attempt_merge_with_ci_gate
# in isolation. summarize_ci_settled() lives in commands/review-pr.sh — a
# different script, a different contract (synthesis-time write, not
# gate-time read) — so it gets its own file, matching how
# test-synthesis-parse.sh is split from test-ci-gate.sh for the same reason.
#
# WHY summarize_ci_settled() IS MIRRORED HERE, BUT mpr_ci_runs_settled() IS NOT
# -------------------------------------------------------------------------
# review-pr.sh is a top-level command script, not a function library —
# sourcing it here would run the whole synthesis pipeline. So, following the
# idiom in test-synthesis-parse.sh, summarize_ci_settled() (a thin wrapper
# defined IN review-pr.sh) is mirrored verbatim below; keep it in sync with
# the original. mpr_ci_runs_settled() itself, which it calls, lives in its
# own small function-only file (scripts/ci-run-settledness-lib.sh, gm-1vci5a)
# specifically so it CAN be sourced directly — here, in ci-gate-lib.sh, and in
# review-pr.sh — with no risk of drift between the mirror and the real thing,
# so this file sources the real one rather than mirroring it too.
#
# Bead: gm-1vci5a.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

# The REAL shared file (not a mirror) — see header. Function-only; sourcing
# produces no output and mutates no state, same contract its other two
# consumers rely on.
# shellcheck source=../scripts/ci-run-settledness-lib.sh
. "$PACK_DIR/scripts/ci-run-settledness-lib.sh"

# ---------------------------------------------------------------------------
# summarize_ci_settled() mirrored VERBATIM from commands/review-pr.sh (keep in
# sync). If the original changes, copy the new version here.
# ---------------------------------------------------------------------------
summarize_ci_settled() {
    local sha
    sha="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json" 2>/dev/null)"
    if [[ -z "$sha" ]]; then
        printf 'false\n'
        return 0
    fi
    case "$(mpr_ci_runs_settled "$sha")" in
        settled) printf 'true\n' ;;
        *)       printf 'false\n' ;;
    esac
}

# Direct unit-test harness for the mirrored summarize_ci_settled(), same
# subshell-isolation idiom as test-ci-gate.sh's run_classify_case: each case
# gets a fresh RUN_DIR/metadata.json and a fresh fake-gh, and env knobs are
# caller-supplied key=value pairs.
run_summarize_ci_settled_case() {
    local sha="$1"; shift
    local run_dir bin_dir
    run_dir="$(mpr_test_tmpdir rundir)"
    if [[ "$sha" == "__missing__" ]]; then
        printf '{}\n' > "$run_dir/metadata.json"
    else
        printf '{"headRefOid":"%s"}\n' "$sha" > "$run_dir/metadata.json"
    fi
    bin_dir="$(with_fake_gh)"
    (
        set +e
        export PATH="$bin_dir:$PATH"
        export FAKE_GH_LOG="$bin_dir/_gh.log"
        local kv
        for kv in "$@"; do
            export "$kv"
        done
        export REPO_FULL="test-owner/test-repo"
        export RUN_DIR="$run_dir"
        summarize_ci_settled
    )
}

assert_settled() {
    # $1 case name, $2 expected ("true"|"false"), $3 actual
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected '$expected', got '$actual'"
    fi
}

# ===========================================================================
# Behavior: summarize_ci_settled() itself
# ===========================================================================

test_settled_runs_yield_true() {
    local out
    out="$(run_summarize_ci_settled_case headsha-1 FAKE_GH_RUN_STATUSES=completed)"
    assert_settled "settled-runs-yield-true" "true" "$out"
}

test_unsettled_runs_yield_false() {
    local out
    out="$(run_summarize_ci_settled_case headsha-2 FAKE_GH_RUN_STATUSES=in_progress)"
    assert_settled "unsettled-runs-yield-false" "false" "$out"
}

test_no_runs_reported_yields_true() {
    # Vacuous settledness — no workflow run exists yet for this SHA at all.
    # Same contract mpr_ci_runs_settled documents for its own "settled"
    # default on an empty list (see ci-run-settledness-lib.sh).
    local out
    out="$(run_summarize_ci_settled_case headsha-3)"
    assert_settled "no-runs-reported-yields-true" "true" "$out"
}

test_settledness_check_failure_yields_false() {
    # The live `gh api` call itself failing (rate-limit, network) must not be
    # silently trusted as settled — mpr_ci_runs_settled returns "unknown",
    # which summarize_ci_settled must collapse to false like "unsettled".
    local out
    out="$(run_summarize_ci_settled_case headsha-4 FAKE_GH_RUN_STATUSES_RC=1)"
    assert_settled "settledness-check-failure-yields-false" "false" "$out"
}

test_missing_sha_yields_false() {
    # metadata.json without .headRefOid at all. Shouldn't happen in practice
    # (review-pr.sh already requires it for summarize_ci_status's rollup
    # read), but summarize_ci_settled must degrade safely, not default true.
    local out
    out="$(run_summarize_ci_settled_case __missing__)"
    assert_settled "missing-sha-yields-false" "false" "$out"
}

# ===========================================================================
# Contract checks against the REAL review-pr.sh — catch drift between the
# mirror above and the live function, and confirm the field is actually wired
# end to end (computed once alongside CI_STATUS, then threaded into every
# pr_state: construction site, not just some of them).
# ===========================================================================

case_contract_summarize_defined() {
    if ! grep -qF 'summarize_ci_settled()' "$REVIEW_PR"; then
        record_fail "contract_summarize_defined" \
            "review-pr.sh no longer defines summarize_ci_settled() (gm-1vci5a fix removed?)"
        return
    fi
    record_pass "contract_summarize_defined"
}

case_contract_sources_shared_settledness_lib() {
    if ! grep -qF 'ci-run-settledness-lib.sh' "$REVIEW_PR"; then
        record_fail "contract_sources_shared_settledness_lib" \
            "review-pr.sh no longer sources scripts/ci-run-settledness-lib.sh — synthesis and gate reads can drift apart again"
        return
    fi
    record_pass "contract_sources_shared_settledness_lib"
}

case_contract_ci_settled_computed_alongside_ci_status() {
    local missing=()
    grep -qF 'CI_STATUS="$(summarize_ci_status)"' "$REVIEW_PR" \
        || missing+=('CI_STATUS="$(summarize_ci_status)"')
    grep -qF 'CI_SETTLED="$(summarize_ci_settled)"' "$REVIEW_PR" \
        || missing+=('CI_SETTLED="$(summarize_ci_settled)"')
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "contract_ci_settled_computed_alongside_ci_status" \
            "missing in review-pr.sh: ${missing[*]}"
        return
    fi
    record_pass "contract_ci_settled_computed_alongside_ci_status"
}

case_contract_ci_settled_threaded_into_every_pr_state_site() {
    # There must be exactly as many `ci_settled: (...)` field sites as
    # `pr_state: {` construction sites — one per terminal exit path — or a
    # new exit added later silently omits the field. A missing field reads
    # back as jq's "null", which the gate's fall-through guard treats the
    # SAME as an explicit "true" (preserve old escalate-as-regression
    # behavior) — a quiet but real loss of this fix's coverage on whatever
    # exit path forgot it.
    local pr_state_sites field_sites
    pr_state_sites="$(grep -cF 'pr_state: {' "$REVIEW_PR")"
    field_sites="$(grep -cF 'ci_settled: ($ci_settled == "true")' "$REVIEW_PR")"
    if [[ "$pr_state_sites" -eq 0 ]]; then
        record_fail "contract_ci_settled_threaded_into_every_pr_state_site" \
            "found zero 'pr_state: {' construction sites in review-pr.sh — grep pattern stale?"
        return
    fi
    if [[ "$pr_state_sites" != "$field_sites" ]]; then
        record_fail "contract_ci_settled_threaded_into_every_pr_state_site" \
            "$pr_state_sites pr_state: { site(s) but only $field_sites carry ci_settled — at least one exit path omits it"
        return
    fi
    record_pass "contract_ci_settled_threaded_into_every_pr_state_site"
}

test_settled_runs_yield_true
test_unsettled_runs_yield_false
test_no_runs_reported_yields_true
test_settledness_check_failure_yields_false
test_missing_sha_yields_false
case_contract_summarize_defined
case_contract_sources_shared_settledness_lib
case_contract_ci_settled_computed_alongside_ci_status
case_contract_ci_settled_threaded_into_every_pr_state_site

echo "[test-ci-settled-synthesis] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
