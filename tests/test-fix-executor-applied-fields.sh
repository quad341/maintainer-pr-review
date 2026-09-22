#!/usr/bin/env bash
#
# test-fix-executor-applied-fields.sh — regression guard for gm-b2hkrl:
# fix-executor.json's "applied" (exec_status 0) case must record pushed/push_ref,
# not just a bare commit SHA.
#
# THE BUG (gm-b2hkrl): mpr_fx_run_once's push subshell writes fix-executor.json
# on every exec_status. The FAILURE path (exec_status 7, gm-rs9w6) already
# records bundle/held_dir — "where the commit survives" — because a bare SHA
# sent maintainers hunting for an object no repository contained. But the
# SUCCESS path (exec_status 0) recorded strictly less: {status, commit}, no
# indication of where the pushed commit lives. A concrete case: a pushed
# fixup SHA became unfindable after GitHub's own auto-merge rewrote it to a
# different SHA on the base branch (squash/rebase), forcing git archaeology
# (author/committer pattern matching across the whole repo) to confirm the
# original push had actually landed. pushed:true and push_ref:"$head_ref"
# make "did this land, and where do I look" answerable by checking one ref,
# without re-deriving information the function already had at the moment of
# writing the file (the line only runs after `git push` returned 0 above).
#
# THE FIX
#   The exec_status=0 case's jq invocation gains two fields: pushed (always
#   true here — this arm is only reached after a successful push) and
#   push_ref (the exact ref pushed to, $head_ref — in scope for the whole of
#   mpr_fx_run_once, set once near the top of the function and untouched by
#   the push subshell closing). Every OTHER exec_status arm — no_changes,
#   plan_complete_no_edits, model_failed, unresolved_conflicts, commit_failed,
#   push_failed, and the default error catch-all — is deliberately untouched:
#   none of them represents a successful push, so none should claim pushed:
#   true, and no existing key's meaning changes (fix_commit_of() in
#   order-review-queue.py still keys off status=="applied" + commit exactly
#   as before — see gm-b2hkrl's commit for the full downstream-consumer
#   audit).
#
# UPDATE (gm-qzfofd): the exec_status==0 arm's jq invocation was extracted
# into a shared helper, mpr_fx_write_applied_json() (defined once, well
# before the case block), so a resumed fix-executor attempt
# (attempt_fix_executor_reuse(), also gm-qzfofd) writes the identical
# "applied" shape instead of a second, independently-drifting copy. The arm
# itself now just delegates to it. b1/b2/b3/b6 below check the helper's own
# body for the field-shape contract; a separate check (b0) confirms the arm
# actually delegates to it rather than re-inlining the jq call.
#
# CONTRACT-style: grep/awk assertions against commands/run-pr.sh's literal
# source, same approach as test-fix-executor-noop-status.sh's Section B —
# avoids mocking a full git-clone/push subshell just to observe a jq
# invocation. Anchored on `case "$exec_status" in` (confirmed unique in the
# file) and forward-searched from there, NOT on bare case-label patterns like
# `/^        0\)/` in isolation — several OTHER case blocks earlier in
# run-pr.sh reuse the same 8-space-indented `0)`/`3)`/`*)` labels for
# unrelated exit codes (e.g. the stack-rebase and push-decision blocks), so
# an unanchored scan risks locking onto the wrong block.
#
# Exits 0 only if every assertion passes.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

[[ -f "$RUN_PR" ]] || { echo "FATAL: missing $RUN_PR" >&2; exit 2; }

pass=0
fail=0
record_pass() { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
record_fail() { fail=$((fail + 1)); printf 'FAIL: %s — %s\n' "$1" "${2:-}"; }
assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected [$2] got [$3]"; fi
}

lnF() { grep -Fn -- "$1" "$RUN_PR" | head -n1 | cut -d: -f1; }
# first occurrence of a fixed string STRICTLY AFTER line $2
lnF_after() { grep -Fn -- "$1" "$RUN_PR" | awk -F: -v p="$2" '$1>p {print $1; exit}'; }

# mpr_fx_run_once's own exec_status case — confirmed unique in the file, so
# every bound below is forward-anchored from here, never from an unanchored
# case-label pattern that could match an earlier, unrelated case block.
ln_case_open="$(lnF 'case "$exec_status" in')"
if [[ -n "$ln_case_open" ]]; then
    record_pass "exec_status_case_block_located"
else
    record_fail "exec_status_case_block_located" "case \"\$exec_status\" in not found (or no longer unique) in $RUN_PR"
fi
ln_case_open="${ln_case_open:-0}"

ln_arm3="$(lnF_after '        3)' "$ln_case_open")"
ln_case_close="$(lnF_after '    esac' "$ln_case_open")"
if [[ -n "$ln_arm3" && -n "$ln_case_close" && "$ln_case_open" -lt "$ln_arm3" && "$ln_arm3" -lt "$ln_case_close" ]]; then
    record_pass "arm0_and_block_bounds_found"
else
    record_fail "arm0_and_block_bounds_found" "open=$ln_case_open arm3=$ln_arm3 close=$ln_case_close"
fi

# b0: the arm delegates to the shared helper (gm-qzfofd) rather than
# re-inlining the jq call — this is what keeps a fresh pass and a resumed
# one (attempt_fix_executor_reuse) from drifting apart.
ln_delegate="$(lnF_after 'mpr_fx_write_applied_json "$RUN_DIR" "$head_ref"' "$ln_case_open")"
if [[ -n "$ln_delegate" && -n "$ln_arm3" && "$ln_delegate" -lt "$ln_arm3" ]]; then
    record_pass "applied_arm_delegates_to_shared_helper"
else
    record_fail "applied_arm_delegates_to_shared_helper" "line=$ln_delegate arm3=$ln_arm3"
fi

# The field-shape checks below (b1/b2/b3/b6) live in the HELPER's own body,
# not the case arm — same awk brace-slice idiom test-fix-executor-gate-check.sh
# uses for fx_gate_check, applied here to mpr_fx_write_applied_json (defined
# once, well before the case block, at whatever line it currently sits).
helper_body="$(awk '/^mpr_fx_write_applied_json\(\) \{/,/^\}$/' "$RUN_PR")"
if [[ -n "$helper_body" ]]; then
    record_pass "applied_json_helper_located"
else
    record_fail "applied_json_helper_located" "mpr_fx_write_applied_json() { ... } not found in $RUN_PR"
fi

# b1: pushed:true is emitted via --argjson (a real JSON boolean, not the
# string "true" — order-review-queue.py or any other jq consumer reading
# this file must get an actual bool for a field named pushed).
if grep -qF -- '--argjson pushed true' <<<"$helper_body"; then
    record_pass "pushed_is_real_json_bool_in_applied_arm"
else
    record_fail "pushed_is_real_json_bool_in_applied_arm" "not found in mpr_fx_write_applied_json body"
fi

# b2: push_ref is bound to $head_ref specifically (not, say, $base_ref or a
# literal) — the ref the commit actually landed on.
if grep -qF -- '--arg push_ref "$head_ref"' <<<"$helper_body"; then
    record_pass "push_ref_bound_to_head_ref_in_applied_arm"
else
    record_fail "push_ref_bound_to_head_ref_in_applied_arm" "not found in mpr_fx_write_applied_json body"
fi

# b3: both new fields actually reach the emitted JSON object literal, sitting
# alongside (not replacing) the pre-existing status/commit keys.
if grep -qF -- '{status:$status, commit:$commit, pushed:$pushed, push_ref:$push_ref}' <<<"$helper_body"; then
    record_pass "applied_object_literal_has_all_four_keys"
else
    record_fail "applied_object_literal_has_all_four_keys" "not found in mpr_fx_write_applied_json body"
fi

# b4: the gm-b2hkrl rationale comment survives.
ln_rationale="$(lnF_after 'gm-b2hkrl:' "$ln_case_open")"
if [[ -n "$ln_rationale" && -n "$ln_arm3" && "$ln_rationale" -lt "$ln_arm3" ]]; then
    record_pass "rationale_comment_present_in_applied_arm"
else
    record_fail "rationale_comment_present_in_applied_arm" "line=$ln_rationale arm3=$ln_arm3"
fi

# b5: scope containment — no OTHER arm in this case block (no_changes,
# plan_complete_no_edits, model_failed, unresolved_conflicts, commit_failed,
# push_failed, default) claims a "pushed:" key. Matched on "pushed:" (the
# JSON-key shape) rather than the bare word "pushed", since gm-31onxy's
# existing plan_complete_no_edits comment legitimately uses "pushed" in
# prose ("...commit is made or pushed...") without emitting the field —
# a bare-word match would misfire on that comment and prove nothing.
if [[ -n "$ln_arm3" && -n "$ln_case_close" ]]; then
    stray="$(awk -v lo="$ln_arm3" -v hi="$ln_case_close" 'NR>=lo && NR<hi && /pushed:/ {print NR; exit}' "$RUN_PR")"
    assert_eq "pushed_field_confined_to_applied_arm" "" "${stray:-}"
else
    record_fail "pushed_field_confined_to_applied_arm" "arm3=$ln_arm3 close=$ln_case_close (bounds not found, skipped)"
fi

# b6: the pre-existing status/commit keys are unchanged in the applied arm —
# this is additive, not a replacement. (status "applied" + $commit sourced
# from fix-executor-commit.sha, same as before gm-b2hkrl.)
if grep -qF -- '--arg status "applied"' <<<"$helper_body"; then
    record_pass "status_applied_unchanged"
else
    record_fail "status_applied_unchanged" "not found in mpr_fx_write_applied_json body"
fi

# b7: head_ref is genuinely in scope at this point in the function — declared
# `local` (so it survives the push subshell closing) before the case block,
# not something this fix would be reading uninitialized. Guards against a
# future refactor moving the case block, or head_ref's declaration, such
# that push_ref silently starts reading an empty/stale value.
ln_local_decl="$(lnF 'local tmpdir head_ref base_ref current_branch push_target')"
if [[ -n "$ln_local_decl" && -n "$ln_case_open" && "$ln_local_decl" -lt "$ln_case_open" ]]; then
    record_pass "head_ref_declared_local_before_case_block"
else
    record_fail "head_ref_declared_local_before_case_block" "decl=$ln_local_decl case_open=$ln_case_open"
fi

echo
echo "fix-executor-applied-fields tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
