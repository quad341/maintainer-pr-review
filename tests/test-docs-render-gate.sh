#!/usr/bin/env bash
#
# test-docs-render-gate.sh — exercise the deterministic post-synthesis
# docs-render veto (records docs_render.veto_applied when the PR-head docs tree
# has NET-NEW Mintlify render breakage; does NOT rewrite the category) and the
# run-pr.sh routing that turns that recorded veto into a HUMAN-HOLD. Mirrors
# test-codeql-veto.sh — same no-silent-override principle (gm-jqhba5). gm-mk95b.
#
# As with the CodeQL test, we don't run the full review-pr.sh pipeline; we
# contract-check the real scripts for the expected shape. The guard itself
# (mpr_docs_render_veto) used to be hand-mirrored here as a literal copy
# inside a `bash -c` string — gm-moc1cj replaced that with sourcing the real
# post-synthesis-veto-lib.sh directly, the same file review-pr.sh and
# stack-review.sh both call. There is nothing left to keep in sync by hand.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
STACK_REVIEW="$PACK_DIR/commands/stack-review.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
SYNTH_PROMPT="$PACK_DIR/scripts/synthesis-prompt.txt"
VETO_LIB="$PACK_DIR/scripts/post-synthesis-veto-lib.sh"
source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/post-synthesis-veto-lib.sh
. "$VETO_LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass+1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail+1)); }

# --- contract: review-pr.sh wires the precheck + sources the shared guard ---
case_review_pr_wires_gate() {
    local missing=()
    grep -q 'docs-render-precheck.sh'      "$REVIEW_PR" || missing+=("docs-render-precheck.sh call")
    grep -q 'docs_render:'                 "$REVIEW_PR" || missing+=("docs_render: decision key")
    grep -q 'post-synthesis-veto-lib.sh'   "$REVIEW_PR" || missing+=("review-pr.sh sources the veto lib")
    grep -q 'mpr_docs_render_veto'         "$REVIEW_PR" || missing+=("review-pr.sh calls mpr_docs_render_veto")
    # gm-moc1cj: the guard fields themselves now live in the shared lib.
    grep -q 'DOCS_RENDER_STATUS'           "$VETO_LIB" || missing+=("DOCS_RENDER_STATUS")
    grep -q 'DOCS_RENDER_VETO_APPLIED'     "$VETO_LIB" || missing+=("DOCS_RENDER_VETO_APPLIED")
    grep -q 'DOCS_RENDER_VETO_REASON'      "$VETO_LIB" || missing+=("DOCS_RENDER_VETO_REASON")
    grep -q 'docs_render_in_scope'         "$VETO_LIB" || missing+=("docs_render_in_scope")
    if [[ ${#missing[@]} -gt 0 ]]; then record_fail "review_pr_wires_gate" "missing: ${missing[*]}"; return; fi
    record_pass "review_pr_wires_gate"
}

# --- gm-moc1cj: stack-review.sh must call the SAME guard, per member --------
# Before this fix, stack-review.sh's per-member patch loop never touched
# .docs_render at all — every stack-reviewed PR's docs_render.veto_applied
# read false unconditionally, regardless of that PR's own already-on-disk
# docs-render.json, because the intake-only short-circuit every stack member
# takes exits long before review-pr.sh's own guard call site.
case_stack_review_calls_the_guard() {
    local missing=()
    grep -q 'post-synthesis-veto-lib.sh' "$STACK_REVIEW" || missing+=("stack-review.sh sources the veto lib")
    grep -q 'mpr_docs_render_veto'  "$STACK_REVIEW" || missing+=("stack-review.sh calls mpr_docs_render_veto")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "stack_review_calls_the_guard" "gm-moc1cj regression: ${missing[*]}"
        return
    fi
    record_pass "stack_review_calls_the_guard"
}

# --- the harness itself: the guard is SOURCED, never mirrored ---------------
# If mpr_docs_render_veto is missing or renamed, every expect() case below
# becomes vacuous (DOCS_RENDER_VETO_APPLIED would just stay unset/empty and
# every "|false" expectation would pass for the wrong reason). Assert the
# sourced function is real, load-bearing code.
case_guard_is_sourced_not_mirrored() {
    local missing=() body
    body="$(declare -f mpr_docs_render_veto 2>/dev/null)"
    [[ -n "$body" ]] || missing+=("mpr_docs_render_veto defined after sourcing $VETO_LIB")
    grep -q 'DOCS_RENDER_VETO_APPLIED' <<<"$body" || missing+=("the veto flag")
    grep -q 'DOCS_RENDER_STATUS'       <<<"$body" || missing+=("the status read")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "guard_is_sourced_not_mirrored" \
            "sourced lib is missing: ${missing[*]} — the expect() cases below are vacuous until this passes"
        return
    fi
    record_pass "guard_is_sourced_not_mirrored"
}

# --- regression guard: the docs veto must NOT silently flip the category ---
# Only sanctioned non-merge path is run-pr.sh's human-hold (besides synthesis
# itself). Neither review-pr.sh nor the shared lib may assign
# CATEGORY="request-changes".
case_review_pr_does_not_flip_category() {
    local f
    for f in "$REVIEW_PR" "$VETO_LIB"; do
        if grep -q 'CATEGORY="request-changes"' "$f"; then
            record_fail "review_pr_does_not_flip_category" "$f assigns CATEGORY=\"request-changes\" — silent override (gm-jqhba5)"
            return
        fi
    done
    record_pass "review_pr_does_not_flip_category"
}

# --- contract: run-pr.sh routes a recorded docs veto to human-hold ---
case_run_pr_routes_veto_to_human_hold() {
    local missing=()
    grep -q '\.docs_render\.veto_applied' "$RUN_PR" || missing+=("read of .docs_render.veto_applied")
    grep -Eq 'escalate_to_human_hold "Docs-render veto' "$RUN_PR" || missing+=("escalate_to_human_hold \"Docs-render veto ...\"")
    if [[ ${#missing[@]} -gt 0 ]]; then record_fail "run_pr_routes_veto_to_human_hold" "missing: ${missing[*]}"; return; fi
    record_pass "run_pr_routes_veto_to_human_hold"
}

# --- contract: synthesis prompt teaches the docs-render ground-truth fact ---
case_synthesis_prompt_mentions_docs_render() {
    grep -q 'docs-render.json' "$SYNTH_PROMPT" \
        && record_pass "synthesis_prompt_mentions_docs_render" \
        || record_fail "synthesis_prompt_mentions_docs_render" "synthesis-prompt.txt does not reference docs-render.json"
}

# --- guard simulation: call the real, sourced mpr_docs_render_veto ---
# Output "CATEGORY|DOCS_RENDER_VETO_APPLIED": category PRESERVED, flag reflects
# whether the recorded veto fires under (status, scope, strict). gm-moc1cj:
# this used to spawn a `bash -c` containing a hand-typed copy of the veto
# logic (including its own re-typed docs_render_in_scope). Now it writes a
# fixture docs-render.json and calls the real sourced function — same file,
# same code path review-pr.sh and stack-review.sh both use.
run_guard() { # category status [scope] [strict]
    local category="$1" status="$2" run_dir
    run_dir="$(mpr_test_tmpdir docs-render-guard-run)"
    jq -n --arg status "$status" '{status: $status, failed_checks: []}' > "$run_dir/docs-render.json"
    # Default scope mirrors review-pr.sh's LIVE default: auto-merge-only
    # (operator-blessed 2026-06-07, gm-xhc25; merge-classes is the rollback).
    GC_MPR_DOCS_RENDER_VETO_SCOPE="${3:-auto-merge-only}" GC_MPR_DOCS_RENDER_STRICT="${4:-0}" \
        mpr_docs_render_veto "$run_dir" "$category" 2>>"${GUARD_STDERR_LOG:-/dev/null}"
    printf '%s|%s\n' "$category" "$DOCS_RENDER_VETO_APPLIED"
}

expect() { # label expected actual
    [[ "$3" == "$2" ]] && record_pass "$1" || record_fail "$1" "expected '$2' got '$3'"
}

# merge-classes scope (explicit; the pre-gm-eo3rj behavior, still a supported
# knob + the rollback): fail vetoes all three merge classes, category preserved.
expect "fail_vetoes_auto_merge"   "auto-merge|true"   "$(run_guard auto-merge fail merge-classes)"
expect "fail_vetoes_fix_merge"    "fix-merge|true"    "$(run_guard fix-merge fail merge-classes)"
expect "fail_vetoes_cherry_pick"  "cherry-pick|true"  "$(run_guard cherry-pick fail merge-classes)"
# request-changes / close-superseded already don't merge -> no veto (any scope)
expect "no_veto_request_changes"  "request-changes|false" "$(run_guard request-changes fail merge-classes)"
expect "no_veto_close_superseded" "close-superseded|false" "$(run_guard close-superseded fail merge-classes)"
# pass / not-applicable / unavailable (non-strict) -> no veto
expect "no_veto_on_pass"          "auto-merge|false"  "$(run_guard auto-merge pass)"
expect "no_veto_on_not_applicable" "auto-merge|false" "$(run_guard auto-merge not-applicable)"
expect "no_veto_on_unavailable"   "auto-merge|false"  "$(run_guard auto-merge unavailable)"
# DEFAULT scope is now auto-merge-only (operator-blessed 2026-06-07, gm-xhc25): a
# broken-render fix-merge is NOT pre-held — it flows to the fix executor + post-fix
# re-validation (test-docs-render-revalidate.sh). auto-merge (no fix step) is still
# pre-held under the default.
expect "default_no_veto_fix_merge" "fix-merge|false"  "$(run_guard fix-merge fail)"
expect "default_vetoes_auto_merge" "auto-merge|true"  "$(run_guard auto-merge fail)"
# Explicit auto-merge-only == the default (belt-and-suspenders on the scope logic).
expect "scope_amo_fix_merge"      "fix-merge|false"   "$(run_guard fix-merge fail auto-merge-only)"
expect "scope_amo_auto_merge"     "auto-merge|true"   "$(run_guard auto-merge fail auto-merge-only)"
# ROLLBACK: explicit merge-classes restores pre-hold-everything — a broken-render
# fix-merge is held again (same as fail_vetoes_fix_merge above, asserted here as
# the documented rollback contract).
expect "rollback_merge_classes_holds_fix_merge" "fix-merge|true" "$(run_guard fix-merge fail merge-classes)"
# scope=none -> shadow mode: never veto, even auto-merge on a hard fail
expect "scope_none_shadow"        "auto-merge|false"  "$(run_guard auto-merge fail none)"
# strict=1: an UNVERIFIED render (unavailable/error) vetoes merge classes
expect "strict_vetoes_unavailable" "auto-merge|true"  "$(run_guard auto-merge unavailable merge-classes 1)"
expect "strict_vetoes_error"       "fix-merge|true"   "$(run_guard fix-merge error merge-classes 1)"
expect "strict_still_no_veto_pass" "auto-merge|false" "$(run_guard auto-merge pass merge-classes 1)"

case_review_pr_wires_gate
case_stack_review_calls_the_guard
case_guard_is_sourced_not_mirrored
case_review_pr_does_not_flip_category
case_run_pr_routes_veto_to_human_hold
case_synthesis_prompt_mentions_docs_render

echo
echo "docs-render-gate tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
