#!/usr/bin/env bash
#
# test-docs-render-revalidate.sh — unit tests for the POST-FIX docs-render
# re-validation decision core (gm-eo3rj) + the no-op guardrail (gm-xhc25) plus
# static assertions that both are wired into run-pr.sh / review-pr.sh correctly.
#
# The decision logic lives in scripts/docs-render-revalidate-lib.sh and is tested
# directly here — no orchestrator run, no clone, no model call, no mint. The
# network checkout + precheck invocation (revalidate_docs_render_after_fix in
# run-pr.sh) is checked statically by contract-grep, the same way
# tests/test-docs-render-gate.sh checks the base veto wiring.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/docs-render-revalidate-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
VETO_LIB="$PACK_DIR/scripts/post-synthesis-veto-lib.sh"

# shellcheck source=../scripts/docs-render-revalidate-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { # name got want
    if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi
}

# ---- docs_render_should_revalidate <orig> <enable> <scope> <strict> -> yes/no ----
should() { if docs_render_should_revalidate "$@"; then echo "yes"; else echo "no"; fi; }

# master switch off -> never
assert_eq "disabled_never"            "$(should fail 0 fix-fail 0)"        "no"
assert_eq "disabled_never_docstouch"  "$(should fail 0 docs-touch 1)"      "no"
# scope=off -> never (even on a hard fail)
assert_eq "scope_off_never"           "$(should fail 1 off 0)"             "no"
assert_eq "scope_off_never_strict"    "$(should error 1 off 1)"            "no"
# fix-fail (default): re-validate ONLY when the original FAILED
assert_eq "fixfail_on_fail"           "$(should fail 1 fix-fail 0)"        "yes"
assert_eq "fixfail_skip_pass"         "$(should pass 1 fix-fail 0)"        "no"
assert_eq "fixfail_skip_na"           "$(should not-applicable 1 fix-fail 0)" "no"
assert_eq "fixfail_skip_disabled"     "$(should disabled 1 fix-fail 0)"    "no"
assert_eq "fixfail_skip_empty"        "$(should '' 1 fix-fail 0)"          "no"
# docs-touch (defensive superset): also re-validate a CLEAN docs fix-merge
assert_eq "docstouch_on_fail"         "$(should fail 1 docs-touch 0)"      "yes"
assert_eq "docstouch_on_pass"         "$(should pass 1 docs-touch 0)"      "yes"
assert_eq "docstouch_skip_na"         "$(should not-applicable 1 docs-touch 0)" "no"
# strict: an originally-UNVERIFIED render still warrants a post-fix attempt
assert_eq "strict_attempt_unavailable" "$(should unavailable 1 fix-fail 1)" "yes"
assert_eq "strict_attempt_error"       "$(should error 1 fix-fail 1)"       "yes"
assert_eq "nonstrict_skip_unavailable" "$(should unavailable 1 fix-fail 0)" "no"
assert_eq "nonstrict_skip_error"       "$(should error 1 fix-fail 0)"       "no"
# default args: should default to enable=1, scope=fix-fail, strict=0
assert_eq "default_args_fail"          "$(should fail)"                     "yes"
assert_eq "default_args_pass"          "$(should pass)"                     "no"

# ---- docs_render_postfix_verdict <postfix_status> <strict> -> proceed/hold ----
assert_eq "verdict_pass"              "$(docs_render_postfix_verdict pass 0)"            "proceed"
assert_eq "verdict_pass_strict"      "$(docs_render_postfix_verdict pass 1)"            "proceed"
assert_eq "verdict_na"               "$(docs_render_postfix_verdict not-applicable 0)"  "proceed"
assert_eq "verdict_disabled"         "$(docs_render_postfix_verdict disabled 0)"        "proceed"
assert_eq "verdict_fail"             "$(docs_render_postfix_verdict fail 0)"            "hold"
assert_eq "verdict_fail_strict"      "$(docs_render_postfix_verdict fail 1)"            "hold"
assert_eq "verdict_unavailable_open" "$(docs_render_postfix_verdict unavailable 0)"     "proceed"
assert_eq "verdict_unavailable_strict" "$(docs_render_postfix_verdict unavailable 1)"   "hold"
assert_eq "verdict_error_open"       "$(docs_render_postfix_verdict error 0)"           "proceed"
assert_eq "verdict_error_strict"     "$(docs_render_postfix_verdict error 1)"           "hold"
# default strict arg = 0 (fail-open)
assert_eq "verdict_default_strict"   "$(docs_render_postfix_verdict error)"             "proceed"

# ---- docs_render_noop_verdict <net_change> <guard_mode> -> merge/close/hold ----
# (gm-xhc25) The post-fix no-op guardrail. Runs only after the render RE-validates.
# default mode = close: empty->close, present->merge, unknown->hold
assert_eq "noop_default_empty"     "$(docs_render_noop_verdict empty)"           "close"
assert_eq "noop_default_present"   "$(docs_render_noop_verdict present)"         "merge"
assert_eq "noop_default_unknown"   "$(docs_render_noop_verdict unknown)"         "hold"
assert_eq "noop_default_garbage"   "$(docs_render_noop_verdict '')"             "hold"
# explicit close mode == default
assert_eq "noop_close_empty"       "$(docs_render_noop_verdict empty close)"     "close"
assert_eq "noop_close_present"     "$(docs_render_noop_verdict present close)"   "merge"
assert_eq "noop_close_unknown"     "$(docs_render_noop_verdict unknown close)"   "hold"
# hold mode: detect-only — an empty no-op HOLDS instead of auto-closing
assert_eq "noop_hold_empty"        "$(docs_render_noop_verdict empty hold)"      "hold"
assert_eq "noop_hold_present"      "$(docs_render_noop_verdict present hold)"    "merge"
assert_eq "noop_hold_unknown"      "$(docs_render_noop_verdict unknown hold)"    "hold"
# off mode: guard disabled — always merge (legacy pre-gm-xhc25 path)
assert_eq "noop_off_empty"         "$(docs_render_noop_verdict empty off)"       "merge"
assert_eq "noop_off_present"       "$(docs_render_noop_verdict present off)"     "merge"
assert_eq "noop_off_unknown"       "$(docs_render_noop_verdict unknown off)"     "merge"
# CRITICAL invariant: "close" (the only verdict that ends a contributor's PR) is
# reachable ONLY from a definite "empty" — never from present or unknown.
assert_eq "noop_no_close_on_present" "$(docs_render_noop_verdict present close)" "merge"
assert_eq "noop_no_close_on_unknown" "$(docs_render_noop_verdict unknown close)" "hold"

# ---- contract: the live veto scope default is the BLESSED auto-merge-only ----
# Operator blessed the flip 2026-06-07 (gm-xhc25): the self-repair flow is now the
# live default. merge-classes remains available as the conservative rollback.
# gm-moc1cj moved this assignment out of review-pr.sh and into the shared
# post-synthesis-veto-lib.sh (sourced by review-pr.sh AND stack-review.sh, so
# the blessed default now applies uniformly to both review paths) — check the
# lib, the now-authoritative location, not the old review-pr.sh copy.
case_review_pr_default_scope_blessed() {
    if grep -Eq 'GC_MPR_DOCS_RENDER_VETO_SCOPE:-auto-merge-only' "$VETO_LIB"; then
        record_pass "review_pr_default_scope_auto_merge_only"
    else
        record_fail "review_pr_default_scope_auto_merge_only" \
            "post-synthesis-veto-lib.sh should default GC_MPR_DOCS_RENDER_VETO_SCOPE to auto-merge-only (operator-blessed 2026-06-07, gm-xhc25; merge-classes is the rollback)"
    fi
}

# ---- contract: run-pr.sh wires the post-fix re-validation ----
case_run_pr_wires_revalidation() {
    local missing=()
    grep -q 'docs-render-revalidate-lib.sh'            "$RUN_PR" || missing+=("sources docs-render-revalidate-lib.sh")
    grep -q 'revalidate_docs_render_after_fix()'       "$RUN_PR" || missing+=("revalidate_docs_render_after_fix definition")
    grep -q 'merge_after_fix_with_docs_revalidation()' "$RUN_PR" || missing+=("merge_after_fix_with_docs_revalidation definition")
    grep -q 'docs_render_should_revalidate'            "$RUN_PR" || missing+=("uses docs_render_should_revalidate")
    grep -q 'docs_render_postfix_verdict'              "$RUN_PR" || missing+=("uses docs_render_postfix_verdict")
    grep -q 'docs-render-precheck.sh'                  "$RUN_PR" || missing+=("re-runs docs-render-precheck.sh")
    grep -q 'docs-render-postfix.json'                 "$RUN_PR" || missing+=("writes docs-render-postfix.json")
    grep -q 'refs/pull/\$PR_NUMBER/head'               "$RUN_PR" || missing+=("post-fix checkout of refs/pull/N/head")
    if [[ ${#missing[@]} -gt 0 ]]; then record_fail "run_pr_wires_revalidation" "missing: ${missing[*]}"; return; fi
    record_pass "run_pr_wires_revalidation"
}

# ---- contract: the 3 post-fix MERGE sites go through the re-validation wrapper ----
# (verifier clean|concern|degraded after the 1st fix, after deep-review's retry,
#  and after the executor-failed deep-review retry). auto-merge and the
# deep-review-picked-non-merge short-circuits must stay direct.
case_run_pr_merge_sites_revalidate() {
    local n
    n="$(grep -c 'clean|concern|degraded)[[:space:]]*merge_after_fix_with_docs_revalidation' "$RUN_PR" 2>/dev/null || echo 0)"
    # one of the three is multi-line (case body on its own line); count those too.
    local n_multi
    n_multi="$(awk '/clean\|concern\|degraded\)[[:space:]]*$/{getline nl; if (nl ~ /merge_after_fix_with_docs_revalidation/) c++} END{print c+0}' "$RUN_PR")"
    local total=$(( n + n_multi ))
    if [[ "$total" -eq 3 ]]; then
        record_pass "run_pr_merge_sites_revalidate (3 post-fix merge sites)"
    else
        record_fail "run_pr_merge_sites_revalidate" "expected 3 post-fix merge sites through the wrapper, found $total (inline=$n multiline=$n_multi)"
    fi
}

# ---- contract: a still-failing post-fix render routes to human-hold, not a flip ----
case_run_pr_hold_on_still_failing() {
    if grep -Eq 'escalate_to_human_hold "Docs-render still failing after the maintainer fix' "$RUN_PR"; then
        record_pass "run_pr_hold_on_still_failing"
    else
        record_fail "run_pr_hold_on_still_failing" "wrapper should escalate_to_human_hold when the post-fix render still fails"
    fi
}
# The wrapper must NOT silently rewrite the category (gm-jqhba5) — only hold.
case_run_pr_revalidation_no_category_flip() {
    if awk '/^merge_after_fix_with_docs_revalidation\(\)/{f=1} f&&/CATEGORY="request-changes"/{hit=1} /^}/&&f{f=0} END{exit(hit?0:1)}' "$RUN_PR" >/dev/null 2>&1; then
        record_fail "run_pr_revalidation_no_category_flip" "wrapper assigns CATEGORY=\"request-changes\" — silent override (gm-jqhba5)"
    else
        record_pass "run_pr_revalidation_no_category_flip"
    fi
}

# ---- contract: run-pr.sh wires the no-op guardrail (gm-xhc25) ----
case_run_pr_wires_noop_guard() {
    local missing=()
    grep -q 'docs_render_noop_verdict'        "$RUN_PR" || missing+=("uses docs_render_noop_verdict")
    grep -q '_docs_render_postfix_net_change' "$RUN_PR" || missing+=("_docs_render_postfix_net_change helper")
    grep -q 'close_pr_as_docs_noop'           "$RUN_PR" || missing+=("close_pr_as_docs_noop terminal action")
    grep -q 'GC_MPR_DOCS_RENDER_NOOP_GUARD'   "$RUN_PR" || missing+=("reads GC_MPR_DOCS_RENDER_NOOP_GUARD knob")
    grep -q 'DOCS_REVALIDATION_RAN'           "$RUN_PR" || missing+=("gates no-op on DOCS_REVALIDATION_RAN")
    grep -q 'closed_docs_noop'                "$RUN_PR" || missing+=("records closed_docs_noop terminal status")
    grep -q 'docs-noop.json'                  "$RUN_PR" || missing+=("writes docs-noop.json")
    grep -q 'gh pr close'                     "$RUN_PR" || missing+=("gh pr close on the no-op path")
    if [[ ${#missing[@]} -gt 0 ]]; then record_fail "run_pr_wires_noop_guard" "missing: ${missing[*]}"; return; fi
    record_pass "run_pr_wires_noop_guard"
}

# ---- contract: the no-op CLOSE preserves synthesis's category (gm-jqhba5) ----
# close_pr_as_docs_noop records an audit flag (docs_noop_closed) but must NEVER
# rewrite CATEGORY — same no-silent-override principle as the hold path.
case_run_pr_noop_close_no_category_flip() {
    if awk '/^close_pr_as_docs_noop\(\)/{f=1} f&&/CATEGORY=/{hit=1} /^}/&&f{f=0} END{exit(hit?0:1)}' "$RUN_PR" >/dev/null 2>&1; then
        record_fail "run_pr_noop_close_no_category_flip" "close_pr_as_docs_noop assigns CATEGORY= — silent override (gm-jqhba5)"
    else
        record_pass "run_pr_noop_close_no_category_flip"
    fi
}

case_review_pr_default_scope_blessed
case_run_pr_wires_revalidation
case_run_pr_merge_sites_revalidate
case_run_pr_hold_on_still_failing
case_run_pr_revalidation_no_category_flip
case_run_pr_wires_noop_guard
case_run_pr_noop_close_no_category_flip

echo
echo "docs-render-revalidate tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
