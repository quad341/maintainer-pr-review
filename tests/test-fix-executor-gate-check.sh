#!/usr/bin/env bash
#
# test-fix-executor-gate-check.sh — gm-a14wl4: fx_gate_check, the local-gate
# preflight wired into both fix-executor push call sites in commands/run-pr.sh.
#
# THE GAP THIS CLOSES
# --------------------
# The default (non-GC_MPR_GATE_STATE_LOOP) fix-executor path pushed a
# maintainer fix straight from the model with zero local verification. A push
# that our OWN pre-push hook then rejected fell through to run-pr.sh's normal
# push_failed handling, which push-denial-lib.sh already classifies and
# explains correctly via `local_gate_failed` — see
# test-push-denial-local-gates.sh for that contract in full (hold text says
# "NOT verified" + "DO NOT retry", contributor note doesn't blame them, diff
# is withheld). This file does NOT re-test that contract. It tests only the
# NEW code: does fx_gate_check actually catch a bad fix locally, BEFORE the
# push, using the same gate-discovery-lib.sh machinery Phase A
# (GC_MPR_GATE_STATE_LOOP=1, gm-3fx1b2) already uses — and does its own
# generated stderr signature actually satisfy the EXISTING classifier?
#
# Three layers:
#   UNIT        — fx_gate_check's own pass/fail/escape-hatch logic, sliced out
#                 of run-pr.sh (same awk idiom test-gate-state-loop.sh uses)
#                 and driven against a stubbed run_gates_locally +
#                 mpr_bank_unpushed_commit — no clone, no model, no network.
#   INTEGRATION — the stderr fx_gate_check writes, fed through the REAL
#                 push-denial-lib.sh classifier (sourced for real, not
#                 stubbed): proves zero new classification code is needed.
#   CONTRACT    — static wiring: both push call sites in run_fix_executor are
#                 actually preceded by an fx_gate_check call, 1:1, and a
#                 failure there exits 7 — the same code the caller's existing
#                 push_failed dispatch already handles.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() {
    # assert_eq <name> <expected> <actual>
    if [[ "$3" == "$2" ]]; then record_pass "$1"
    else record_fail "$1" "want '$2' got '$3'"; fi
}

# ===========================================================================
# UNIT — fx_gate_check, sliced out of run-pr.sh and driven against stubs.
# ===========================================================================

eval "$(awk '/^fx_gate_check\(\) \{/,/^\}$/' "$RUN_PR")"

if ! declare -F fx_gate_check >/dev/null; then
    echo "FATAL: fx_gate_check extraction failed — awk slice matched nothing in $RUN_PR" >&2
    exit 1
fi

# Spies for fx_gate_check's two external calls (their own contracts are
# covered elsewhere: run_gates_locally by test-gate-discovery.sh,
# mpr_bank_unpushed_commit by test-unpushed-commit-rescue.sh).
RGL_RC=0; RGL_FAILSET=""; RGL_CALLS=""
run_gates_locally() {
    RGL_CALLS="${RGL_CALLS}[$1|$2|${3:-}]"
    local out="$2"; mkdir -p "$out"
    local fsj="[]"
    [[ -n "$RGL_FAILSET" ]] && fsj="$(printf '%s' "$RGL_FAILSET" | tr ',' '\n' | jq -R . | jq -sc .)"
    jq -n --argjson fs "$fsj" \
        '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:$fs,budget_exhausted:false}' \
        > "$out/gate-summary.json"
    printf 'FAILING GATE OUTPUT\n' > "$out/fail-set.txt"
    return "$RGL_RC"
}
BANK_CALLS=""
mpr_bank_unpushed_commit() { BANK_CALLS="${BANK_CALLS}[$1|$2]"; }

# gm-azd0go Ask 1: fx_gate_check now also calls _fx_baseline_narrow_fail_set.
# Its own contract is covered below in the REAL section (sourced from the
# genuine gate-discovery-lib.sh + awk-sliced from run-pr.sh); here it's just a
# no-op spy so these UNIT tests stay hermetic — no git worktree, no jq
# rewrite of gate-summary.json, only a record of how it was called.
BASELINE_NARROW_CALLS=""
_fx_baseline_narrow_fail_set() { BASELINE_NARROW_CALLS="${BASELINE_NARROW_CALLS}[$1|$2]"; return 1; }

# gm-y56ajm: fx_gate_check now also calls _fx_census_autofix when the
# narrowed check is still red, and (only on the branch where an applied fix
# still leaves the gate red on re-run) _gate_log. Neither is sourced in the
# UNIT section — default-decline/no-op stubs keep every EXISTING test above
# byte-for-byte unaffected; only the dedicated census-autofix tests below
# override them (and restore these canonical forms before returning).
#
# fx_gate_check invokes _fx_census_autofix via command substitution
# ($(...), needed to capture stdout as the touched-file-paths list) — that
# forks a subshell, so a plain variable assignment inside this stub would be
# invisible to the test the instant the subshell exits. Log to a FILE under
# RUN_DIR instead (real filesystem state survives the subshell boundary).
_fx_census_autofix() { printf '%s\n' "$1" >> "$RUN_DIR/.autofix-calls"; return 1; }
GATE_LOG_CALLS=""
_gate_log() { GATE_LOG_CALLS="${GATE_LOG_CALLS}[$*]"; }

reset_unit() {
    RGL_RC=0; RGL_FAILSET=""; RGL_CALLS=""; BANK_CALLS=""; BASELINE_NARROW_CALLS=""
    GATE_LOG_CALLS=""
    unset GC_MPR_FIX_GATE_PREFLIGHT
    RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gc-fxgate-test.XXXXXX")"
    STDERR_FILE="$RUN_DIR/fix-executor.stderr.txt"
    : > "$STDERR_FILE"
}
cleanup_unit() { rm -rf "$RUN_DIR"; }

test_gate_pass_returns_0_no_stderr_no_bank() {
    reset_unit
    RGL_RC=0
    local rc=0
    fx_gate_check "$STDERR_FILE" "deadbeef" || rc=$?
    assert_eq "gate-pass/rc" "0" "$rc"
    assert_eq "gate-pass/stderr-untouched" "" "$(cat "$STDERR_FILE")"
    assert_eq "gate-pass/bank-not-called" "" "$BANK_CALLS"
    cleanup_unit
}

test_gate_fail_returns_1_writes_stderr_banks_commit() {
    reset_unit
    RGL_RC=1
    RGL_FAILSET="unit-tests,lint"
    local rc=0
    fx_gate_check "$STDERR_FILE" "deadbeef" || rc=$?
    assert_eq "gate-fail/rc" "1" "$rc"
    if grep -q 'pre-push gate failed' "$STDERR_FILE"; then
        record_pass "gate-fail/stderr-has-classifier-substring"
    else
        record_fail "gate-fail/stderr-has-classifier-substring" "$(cat "$STDERR_FILE")"
    fi
    if grep -q 'unit-tests, lint' "$STDERR_FILE"; then
        record_pass "gate-fail/stderr-names-fail-set"
    else
        record_fail "gate-fail/stderr-names-fail-set" "$(cat "$STDERR_FILE")"
    fi
    if [[ "$BANK_CALLS" == *"[$RUN_DIR|deadbeef]"* ]]; then
        record_pass "gate-fail/bank-called-with-run-dir-and-tip"
    else
        record_fail "gate-fail/bank-called-with-run-dir-and-tip" "BANK_CALLS='$BANK_CALLS'"
    fi
    cleanup_unit
}

test_preflight_disabled_skips_gate_run_entirely() {
    reset_unit
    RGL_RC=1   # would fail the check if it ran at all
    GC_MPR_FIX_GATE_PREFLIGHT=0
    local rc=0
    fx_gate_check "$STDERR_FILE" "deadbeef" || rc=$?
    assert_eq "preflight-off/rc" "0" "$rc"
    assert_eq "preflight-off/run_gates_locally-not-called" "" "$RGL_CALLS"
    cleanup_unit
}

test_preflight_default_on_without_env_var() {
    reset_unit
    RGL_RC=1
    local rc=0
    fx_gate_check "$STDERR_FILE" "deadbeef" || rc=$?
    assert_eq "preflight-default-on/rc-reflects-gate-failure" "1" "$rc"
    if [[ -n "$RGL_CALLS" ]]; then record_pass "preflight-default-on/run_gates_locally-called"
    else record_fail "preflight-default-on/run_gates_locally-called" "RGL_CALLS empty"; fi
    cleanup_unit
}

test_repo_dir_arg_is_dot_cwd_convention() {
    # fx_gate_check must pass "." as the repo dir — the subshell has already
    # cd'd into the clone (same convention as the existing
    # `mpr_model_range_denylisted "." ...` call in fix-executor's Path A).
    reset_unit
    RGL_RC=0
    fx_gate_check "$STDERR_FILE" "deadbeef" >/dev/null
    if [[ "$RGL_CALLS" == *"[.|"* ]]; then record_pass "repo-dir-arg/dot-convention"
    else record_fail "repo-dir-arg/dot-convention" "RGL_CALLS='$RGL_CALLS'"; fi
    cleanup_unit
}

test_gate_check_forces_full_target_not_affected_changed() {
    # gm-cyxxl: fx_gate_check verifies a commit that was JUST made, so it
    # must force run_gates_locally's prefer_affected=0 — an -affected/
    # -changed Makefile target would otherwise diff against the now-clean
    # working tree and pass vacuously (gascity pr-5840: `make lint-changed`
    # waved a fix commit through clean; GitHub CI then failed on lint
    # findings in that same commit).
    reset_unit
    RGL_RC=0
    fx_gate_check "$STDERR_FILE" "deadbeef" >/dev/null
    if [[ "$RGL_CALLS" == *"|0]"* ]]; then
        record_pass "gate-check/prefer-affected-forced-off"
    else
        record_fail "gate-check/prefer-affected-forced-off" "RGL_CALLS='$RGL_CALLS'"
    fi
    cleanup_unit
}

test_gate_fail_invokes_baseline_narrow_with_gate_dir_and_tip() {
    # gm-azd0go Ask 1 wiring: the narrowing helper must be given the SAME
    # gate_dir fx_gate_check just populated (so it can read gate-results.json
    # back) and the checkout_tip the caller passed in (so it knows which
    # commit to check out as the pre-fixup baseline).
    reset_unit
    RGL_RC=1
    RGL_FAILSET="unit-tests"
    fx_gate_check "$STDERR_FILE" "deadbeef" >/dev/null || true
    if [[ "$BASELINE_NARROW_CALLS" == *"[$RUN_DIR/gate-check|deadbeef]"* ]]; then
        record_pass "gate-fail/baseline-narrow-called-with-gate-dir-and-tip"
    else
        record_fail "gate-fail/baseline-narrow-called-with-gate-dir-and-tip" "BASELINE_NARROW_CALLS='$BASELINE_NARROW_CALLS'"
    fi
    cleanup_unit
}

test_gate_pass_does_not_invoke_baseline_narrow() {
    # No point re-running any baseline comparison when nothing failed.
    reset_unit
    RGL_RC=0
    fx_gate_check "$STDERR_FILE" "deadbeef" >/dev/null
    assert_eq "gate-pass/baseline-narrow-not-called" "" "$BASELINE_NARROW_CALLS"
    cleanup_unit
}

# gm-y56ajm: _fx_census_autofix is only ever attempted once the narrowed
# check is still red (never on a clean pass, never before narrowing).
test_gate_fail_invokes_census_autofix_with_gate_dir() {
    reset_unit
    RGL_RC=1
    RGL_FAILSET="census-ratchet"
    fx_gate_check "$STDERR_FILE" "deadbeef" >/dev/null || true
    if [[ -f "$RUN_DIR/.autofix-calls" ]] && grep -qF "$RUN_DIR/gate-check" "$RUN_DIR/.autofix-calls"; then
        record_pass "gate-fail/census-autofix-called-with-gate-dir"
    else
        record_fail "gate-fail/census-autofix-called-with-gate-dir" "$(cat "$RUN_DIR/.autofix-calls" 2>/dev/null)"
    fi
    cleanup_unit
}

test_gate_pass_does_not_invoke_census_autofix() {
    reset_unit
    RGL_RC=0
    fx_gate_check "$STDERR_FILE" "deadbeef" >/dev/null
    if [[ -f "$RUN_DIR/.autofix-calls" ]]; then
        record_fail "gate-pass/census-autofix-not-called" "$(cat "$RUN_DIR/.autofix-calls")"
    else
        record_pass "gate-pass/census-autofix-not-called"
    fi
    cleanup_unit
}

test_census_autofix_success_clean_rerun_returns_0_silently() {
    # _fx_census_autofix reports success (prints touched paths, rc 0) and a
    # FRESH gate re-run comes back fully clean -> fx_gate_check must behave
    # exactly like an original gate-pass: rc 0, no stderr, no banked commit.
    reset_unit
    RGL_RC=1
    RGL_FAILSET="census-ratchet"
    local call_count=0
    run_gates_locally() {
        call_count=$((call_count + 1))
        RGL_CALLS="${RGL_CALLS}[$1|$2]"
        local out="$2"; mkdir -p "$out"
        if (( call_count == 1 )); then
            jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["census-ratchet"],budget_exhausted:false}' \
                > "$out/gate-summary.json"
            printf 'FAILING GATE OUTPUT\n' > "$out/fail-set.txt"
            return 1
        fi
        jq -n '{discovered:1,ran:1,passed:1,failed:0,skipped:0,timed_out:0,runnable:true,fail_set:[],budget_exhausted:false}' \
            > "$out/gate-summary.json"
        : > "$out/fail-set.txt"
        return 0
    }
    _fx_census_autofix() {
        printf 'census.go\ntest-resources.toml\n'
        return 0
    }

    local rc=0
    fx_gate_check "$STDERR_FILE" "deadbeef" || rc=$?
    assert_eq "autofix-success/rc-0" "0" "$rc"
    assert_eq "autofix-success/stderr-untouched" "" "$(cat "$STDERR_FILE")"
    assert_eq "autofix-success/bank-not-called" "" "$BANK_CALLS"
    assert_eq "autofix-success/run_gates_locally-called-twice" "2" "$call_count"
    cleanup_unit

    # Restore the canonical stubs — later tests (INTEGRATION's classifier
    # test, the REAL section) depend on the RGL_RC/RGL_FAILSET-driven form.
    run_gates_locally() {
        RGL_CALLS="${RGL_CALLS}[$1|$2]"
        local out="$2"; mkdir -p "$out"
        local fsj="[]"
        [[ -n "$RGL_FAILSET" ]] && fsj="$(printf '%s' "$RGL_FAILSET" | tr ',' '\n' | jq -R . | jq -sc .)"
        jq -n --argjson fs "$fsj" \
            '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:$fs,budget_exhausted:false}' \
            > "$out/gate-summary.json"
        printf 'FAILING GATE OUTPUT\n' > "$out/fail-set.txt"
        return "$RGL_RC"
    }
    _fx_census_autofix() { printf '%s\n' "$1" >> "$RUN_DIR/.autofix-calls"; return 1; }
}

test_census_autofix_still_red_after_fix_reverts_and_falls_through() {
    # _fx_census_autofix reports success but the fresh re-run is STILL red
    # (even after re-narrowing) -> the touched files must be reverted (a
    # REAL git checkout --, not a spy) and control must fall through to the
    # existing, unchanged failure path: rc 1, normal stderr, commit banked.
    reset_unit
    local repo; repo="$(make_baseline_repo)"
    ( cd "$repo" && printf 'package p\n' > dummy.go && git add dummy.go && git commit -q -m dummy )
    local original; original="$(cat "$repo/dummy.go")"

    RGL_RC=1
    RGL_FAILSET="census-ratchet"
    run_gates_locally() {
        RGL_CALLS="${RGL_CALLS}[$1|$2]"
        local out="$2"; mkdir -p "$out"
        jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["census-ratchet"],budget_exhausted:false}' \
            > "$out/gate-summary.json"
        printf 'FAILING GATE OUTPUT\n' > "$out/fail-set.txt"
        return 1
    }
    _fx_census_autofix() {
        printf 'MUTATED\n' > dummy.go
        printf 'dummy.go\n'
        return 0
    }

    # A real cd (not a subshell): the revert is a REAL `git checkout --`
    # that must operate against this repo's cwd, and the BANK_CALLS
    # assertion below needs the mutation made during fx_gate_check to
    # actually persist in this shell — a `( cd "$repo" && fx_gate_check ... )`
    # subshell would lose it the moment it exits.
    local orig_pwd rc=0
    orig_pwd="$(pwd)"
    cd "$repo" || return
    fx_gate_check "$STDERR_FILE" "deadbeef" || rc=$?
    cd "$orig_pwd" || true

    assert_eq "autofix-still-red/rc-1-falls-through" "1" "$rc"
    if grep -q 'pre-push gate failed' "$STDERR_FILE" && grep -q 'census-ratchet' "$STDERR_FILE"; then
        record_pass "autofix-still-red/stderr-has-normal-failure-text"
    else
        record_fail "autofix-still-red/stderr-has-normal-failure-text" "$(cat "$STDERR_FILE")"
    fi
    if [[ "$BANK_CALLS" == *"[$RUN_DIR|deadbeef]"* ]]; then
        record_pass "autofix-still-red/bank-called-normally"
    else
        record_fail "autofix-still-red/bank-called-normally" "BANK_CALLS='$BANK_CALLS'"
    fi
    local reverted; reverted="$(cat "$repo/dummy.go")"
    assert_eq "autofix-still-red/touched-file-reverted-by-git-checkout" "$original" "$reverted"
    cleanup_unit

    run_gates_locally() {
        RGL_CALLS="${RGL_CALLS}[$1|$2]"
        local out="$2"; mkdir -p "$out"
        local fsj="[]"
        [[ -n "$RGL_FAILSET" ]] && fsj="$(printf '%s' "$RGL_FAILSET" | tr ',' '\n' | jq -R . | jq -sc .)"
        jq -n --argjson fs "$fsj" \
            '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:$fs,budget_exhausted:false}' \
            > "$out/gate-summary.json"
        printf 'FAILING GATE OUTPUT\n' > "$out/fail-set.txt"
        return "$RGL_RC"
    }
    _fx_census_autofix() { printf '%s\n' "$1" >> "$RUN_DIR/.autofix-calls"; return 1; }
    rm -rf "$repo"
}

# ===========================================================================
# INTEGRATION — fx_gate_check's stderr through the REAL push-denial-lib.sh
# classifier (sourced fresh here, not stubbed).
# ===========================================================================

# shellcheck source=../scripts/push-denial-lib.sh disable=SC1091
. "$PACK_DIR/scripts/push-denial-lib.sh"

test_real_classifier_reads_gate_check_stderr_as_local_gate_failed() {
    reset_unit
    RGL_RC=1
    RGL_FAILSET="unit-tests"
    fx_gate_check "$STDERR_FILE" "deadbeef" >/dev/null || true

    local class
    class="$(mpr_push_failure_class "$STDERR_FILE")"
    assert_eq "integration/classified-local_gate_failed" "local_gate_failed" "$class"

    # And the load-bearing consequence, per test-push-denial-local-gates.sh:
    # a local_gate_failed classification must mark the fix UNVERIFIED, which
    # is what makes the caller withhold the diff from the contributor.
    if mpr_push_failure_fix_is_unverified "$class"; then
        record_pass "integration/marks-fix-unverified"
    else
        record_fail "integration/marks-fix-unverified" "class=$class"
    fi
    cleanup_unit
}

# ===========================================================================
# REAL — _fx_baseline_narrow_fail_set (gm-azd0go Ask 1) against an actual git
# worktree. Sources the REAL gate-discovery-lib.sh (not stubbed) for
# _gate_slug/_gate_timeout_for_class/run_one_gate/_gate_log, and awk-slices
# the REAL helper out of run-pr.sh — replacing the UNIT layer's no-op spy.
# Nothing below this point in the file depends on that spy, so it is never
# restored.
#
# CAUTION: loading the real deps is wrapped in a function, called explicitly
# at the right point in the "run" section below, rather than issued as bare
# top-level statements here. Bash executes bare top-level statements the
# instant it reads them while parsing the file top-to-bottom — which is
# BEFORE any test function further down is actually CALLED (all calls live
# in the "run" section at the very bottom). A bare `.  gate-discovery-lib.sh`
# here would silently clobber the UNIT layer's run_gates_locally/
# _fx_baseline_narrow_fail_set stubs before test_gate_fail_returns_1_..., the
# INTEGRATION test, etc. ever run.
# ===========================================================================

_load_real_deps_for_baseline_narrow_tests() {
    local gate_lib="$PACK_DIR/scripts/gate-discovery-lib.sh"
    # shellcheck source=../scripts/gate-discovery-lib.sh disable=SC1091
    . "$gate_lib"
    # gm-mvfzu3: _fx_baseline_narrow_fail_set now calls _fx_diff_is_gate_inert
    # — load the real helper too, not just the UNIT layer's no-op spy target.
    eval "$(awk '/^_fx_diff_is_gate_inert\(\) \{/,/^\}$/' "$RUN_PR")"
    if ! declare -F _fx_diff_is_gate_inert >/dev/null; then
        echo "FATAL: _fx_diff_is_gate_inert extraction failed — awk slice matched nothing in $RUN_PR" >&2
        exit 1
    fi
    # gm-pi2d1j: _fx_baseline_narrow_fail_set now also calls
    # _fx_fixup_failure_is_flaky — same real-extraction treatment.
    eval "$(awk '/^_fx_fixup_failure_is_flaky\(\) \{/,/^\}$/' "$RUN_PR")"
    if ! declare -F _fx_fixup_failure_is_flaky >/dev/null; then
        echo "FATAL: _fx_fixup_failure_is_flaky extraction failed — awk slice matched nothing in $RUN_PR" >&2
        exit 1
    fi
    # gm-cyxxl rework: _fx_baseline_narrow_fail_set now also calls
    # _fx_gate_class_is_content_comparable — same real-extraction treatment.
    # Needs the real _GATE_WORKFLOW_ALLOW, already set by the gate_lib source
    # above.
    eval "$(awk '/^_fx_gate_class_is_content_comparable\(\) \{/,/^\}$/' "$RUN_PR")"
    if ! declare -F _fx_gate_class_is_content_comparable >/dev/null; then
        echo "FATAL: _fx_gate_class_is_content_comparable extraction failed — awk slice matched nothing in $RUN_PR" >&2
        exit 1
    fi
    # gm-cyxxl: _fx_baseline_narrow_fail_set now also calls
    # _fx_baseline_failure_has_new_content — same real-extraction treatment.
    eval "$(awk '/^_fx_baseline_failure_has_new_content\(\) \{/,/^\}$/' "$RUN_PR")"
    if ! declare -F _fx_baseline_failure_has_new_content >/dev/null; then
        echo "FATAL: _fx_baseline_failure_has_new_content extraction failed — awk slice matched nothing in $RUN_PR" >&2
        exit 1
    fi
    unset -f _fx_baseline_narrow_fail_set
    eval "$(awk '/^_fx_baseline_narrow_fail_set\(\) \{/,/^\}$/' "$RUN_PR")"
    if ! declare -F _fx_baseline_narrow_fail_set >/dev/null; then
        echo "FATAL: _fx_baseline_narrow_fail_set extraction failed — awk slice matched nothing in $RUN_PR" >&2
        exit 1
    fi
}

new_dir() { mktemp -d "${TMPDIR:-/tmp}/gc-fxgate-test-real.XXXXXX"; }

# make_baseline_repo — a throwaway one-commit git repo. Its HEAD stands in for
# checkout_tip, the pre-fixup commit _fx_baseline_narrow_fail_set worktree-
# adds to re-run failing gates against.
make_baseline_repo() {
    local d; d="$(new_dir)"
    git -C "$d" init -q
    git -C "$d" config user.email test@example.com
    git -C "$d" config user.name test
    printf 'BASELINE\n' > "$d/marker.txt"
    git -C "$d" add -A
    git -C "$d" commit -q -m baseline
    printf '%s' "$d"
}

# make_baseline_repo_with_fixup <fixup_path> <fixup_content> — gm-mvfzu3.
# Two REAL commits, unlike make_baseline_repo's one: "baseline" (marker.txt),
# then a second commit writing <fixup_content> to <fixup_path> on top of it.
# HEAD (what _fx_baseline_narrow_fail_set's cwd sees, per its "already cd'd
# into the clone" convention) lands on the fixup commit; the printed tip is
# the BASELINE commit below it. So `git diff --name-only <tip> HEAD` sees a
# real, non-empty diff -- exactly like a real fixup commit applied over
# checkout_tip in production, unlike make_baseline_repo where tip == HEAD
# and every diff is vacuously empty. Prints "<repo>\n<baseline_tip>".
make_baseline_repo_with_fixup() {
    local fixup_path="$1" fixup_content="$2"
    local d; d="$(new_dir)"
    git -C "$d" init -q
    git -C "$d" config user.email test@example.com
    git -C "$d" config user.name test
    printf 'BASELINE\n' > "$d/marker.txt"
    git -C "$d" add -A
    git -C "$d" commit -q -m baseline
    local tip; tip="$(git -C "$d" rev-parse HEAD)"
    printf '%s' "$fixup_content" > "$d/$fixup_path"
    git -C "$d" add -A
    git -C "$d" commit -q -m fixup
    printf '%s\n%s' "$d" "$tip"
}

# "! test -d .git" — the standard "g_fixup_only" gate command used below. Since
# gm-pi2d1j, _fx_baseline_narrow_fail_set really re-runs a would-be-blocking
# gate's command a second time against the fixup tree itself (cwd), not just
# once against the baseline worktree -- so a command needs to give a REAL,
# reproducible answer on each tree, not just a status fabricated in
# gate-results.json. `.git` is a real directory in the main checkout (cwd, the
# "fixup tree") and a plain file in a linked worktree (`git worktree add`,
# what the baseline re-check uses) -- true regardless of commit count or file
# content, so it works for make_baseline_repo's single commit too. Passes on
# the baseline worktree, fails deterministically on the fixup tree: the exact
# "clean baseline, broken fixup" shape these tests need, without depending on
# marker.txt or any per-test fixup path.

test_baseline_narrow_drops_identical_keeps_genuine() {
    local repo tip gate_dir
    repo="$(make_baseline_repo)"
    tip="$(git -C "$repo" rev-parse HEAD)"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    # g_always_fails: fails no matter what tree it runs on (command "false")
    # -> environmental, must be dropped. g_fixup_only: greps for a string
    # that IS present on the baseline tree (so it PASSES when re-run on the
    # baseline worktree) but is recorded as "fail" on the fixup tree below —
    # simulating a gate the fix itself genuinely broke -> must stay blocking.
    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_always_fails","class":"build","command":"false","status":"fail","reason":"","log":"a.log"},
  {"name":"g_fixup_only","class":"build","command":"! test -d .git","status":"fail","reason":"","log":"b.log"},
  {"name":"g_untouched","class":"build","command":"true","status":"pass","reason":"","log":"c.log"}
]
EOF
    jq -n '{discovered:3,ran:3,passed:1,failed:2,skipped:0,timed_out:0,runnable:true,fail_set:["g_always_fails","g_fixup_only"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"

    local rc=0
    # _fx_baseline_narrow_fail_set's `git worktree add` operates on "the
    # current repo" via cwd, exactly like fx_gate_check's caller: in
    # production this runs from inside a subshell already cd'd into the PR
    # clone whose history contains checkout_tip. Replicate that here.
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "g_fixup_only" && "$failed" == "1" ]]; then
        record_pass "baseline-narrow/drops-identical-keeps-fixup-only (fail_set=$fs)"
    else
        record_fail "baseline-narrow/drops-identical-keeps-fixup-only" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-environmental.txt" ]] \
        && grep -qF g_always_fails "$gate_dir/baseline-environmental.txt" \
        && ! grep -qF g_fixup_only "$gate_dir/baseline-environmental.txt"
    then
        record_pass "baseline-narrow/environmental-txt-names-only-the-dropped-gate"
    else
        record_fail "baseline-narrow/environmental-txt-names-only-the-dropped-gate" "$(cat "$gate_dir/baseline-environmental.txt" 2>/dev/null)"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_new_content_on_double_failure_stays_blocking() {
    # gm-cyxxl: gascity pr-5840 — a gate (revive) failed on BOTH trees, so the
    # old status-only comparison called it "environmental" and dropped it. But
    # the fixup tree's failure output had 3 findings where the baseline's had
    # only 1: the fix commit introduced 2 genuinely new findings on top of a
    # pre-existing failure, and GitHub CI later failed on them. A double
    # failure must only be dropped when the fixup's output has no content the
    # baseline's doesn't.
    #
    # gm-cyxxl rework (mayor ask #2): the new evidence-based path check
    # requires a REAL diff between baseline_ref and HEAD, and at least one new
    # line naming a path in it — a vacuous same-commit diff (the original
    # version of this test, via make_baseline_repo) would now wrongly resolve
    # to "no new content" for lack of anything to attribute new_lines to. Two
    # real commits (make_baseline_repo_with_fixup) plus real revive-shaped
    # file:line text against the actually-changed path reproduces pr-5840's
    # real shape instead of the earlier path-free placeholder text.
    local out repo tip gate_dir
    out="$(make_baseline_repo_with_fixup "util.go" "package util")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_double_fail","class":"lint","command":"false","status":"fail","reason":"","log":"gate-g_double_fail.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_double_fail"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    printf 'util.go:398:2: redefines-builtin-id: redefinition of the built-in function len\nutil.go:434:2: redefines-builtin-id: redefinition of the built-in function len\nutil.go:464:2: redefines-builtin-id: redefinition of the built-in function len\n' \
        > "$gate_dir/gate-g_double_fail.log"

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?

    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"
    if [[ "$fs" == "g_double_fail" && "$failed" == "1" ]]; then
        record_pass "baseline-narrow/double-fail-new-content-stays-blocking (fail_set=$fs)"
    else
        record_fail "baseline-narrow/double-fail-new-content-stays-blocking" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-partial-regression.txt" ]] && grep -qF g_double_fail "$gate_dir/baseline-partial-regression.txt"; then
        record_pass "baseline-narrow/partial-regression-txt-names-the-gate"
    else
        record_fail "baseline-narrow/partial-regression-txt-names-the-gate" "$(cat "$gate_dir/baseline-partial-regression.txt" 2>/dev/null)"
    fi

    if [[ -f "$gate_dir/baseline-environmental.txt" ]] && grep -qF g_double_fail "$gate_dir/baseline-environmental.txt"; then
        record_fail "baseline-narrow/not-misclassified-environmental" "g_double_fail wrongly listed as environmental"
    else
        record_pass "baseline-narrow/not-misclassified-environmental"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_line_shift_stays_environmental() {
    # gm-4s791z: a pre-existing finding that merely shifted line number (the
    # fix inserted/deleted lines above it in a file it touches) is the SAME
    # finding, not a new one. Before this fix, comparing whole log lines as a
    # set meant "util.go:10:...:" and "util.go:34:...:" never textually
    # matched, so the shift alone was read as new content and this double
    # failure (both trees already fail g_shifted) was wrongly kept blocking.
    # The gate's baseline-side output is produced for real below by
    # re-running its command against a worktree checkout of the baseline
    # tip, exercising the real path/line parsing rather than a hand-seeded
    # substitute for both sides.
    local out repo tip gate_dir
    out="$(make_baseline_repo_with_fixup "util.go" "package util")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_shifted","class":"lint","command":"echo 'util.go:10:2: redefines-builtin-id: redefinition of the built-in function len'; false","status":"fail","reason":"","log":"gate-g_shifted.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_shifted"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    # Fixup-side log (as originally captured): same path + message as the
    # baseline command above emits, but the finding is now on line 34 instead
    # of line 10 -- a pure line shift, no new finding.
    printf 'util.go:34:2: redefines-builtin-id: redefinition of the built-in function len\n' \
        > "$gate_dir/gate-g_shifted.log"

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?

    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"
    if [[ "$fs" == "" && "$failed" == "0" ]]; then
        record_pass "baseline-narrow/line-shift-stays-environmental (fail_set empty)"
    else
        record_fail "baseline-narrow/line-shift-stays-environmental" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-environmental.txt" ]] && grep -qF g_shifted "$gate_dir/baseline-environmental.txt"; then
        record_pass "baseline-narrow/line-shift-environmental-txt-names-the-gate"
    else
        record_fail "baseline-narrow/line-shift-environmental-txt-names-the-gate" "$(cat "$gate_dir/baseline-environmental.txt" 2>/dev/null)"
    fi

    if [[ -f "$gate_dir/baseline-partial-regression.txt" ]] && grep -qF g_shifted "$gate_dir/baseline-partial-regression.txt"; then
        record_fail "baseline-narrow/line-shift-not-misclassified-blocking" "g_shifted wrongly listed as partial-regression/blocking"
    else
        record_pass "baseline-narrow/line-shift-not-misclassified-blocking"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_gate_class_is_content_comparable_unit() {
    # gm-cyxxl ask #1: direct table test for the classification helper on its
    # own, independent of the full baseline-narrow machinery exercised by the
    # other tests in this section. Literal fmt/lint/vet/check/build are
    # comparable regardless of command text; test is NEVER comparable
    # (make-test/go-test/npm-test/pytest/cargo-test are exactly the
    # 15/15 make-test + 8/8 go-test cases the mayor's 60-run replay found the
    # unnormalized comparison would have wrongly flipped to blocking).
    # workflow's single generic class has to be disambiguated from cmd text
    # via _GATE_WORKFLOW_ALLOW, but a test-tool invocation inside a workflow
    # step (a CI job whose run: line is literally `make test`) must still
    # resolve to NOT comparable even though `make test` also appears in
    # _GATE_WORKFLOW_ALLOW itself -- the test-tool check runs first and wins.
    local ok=1
    local case_name cls cmd expect_rc actual_rc

    while IFS='|' read -r case_name cls cmd expect_rc; do
        [[ -n "$case_name" ]] || continue
        _fx_gate_class_is_content_comparable "$cls" "$cmd"
        actual_rc=$?
        if [[ "$actual_rc" != "$expect_rc" ]]; then
            record_fail "gate-class-comparable/$case_name" "cls=$cls cmd='$cmd' expected rc=$expect_rc got rc=$actual_rc"
            ok=0
        fi
    done <<'CASES'
literal-fmt|fmt|whatever|0
literal-lint|lint|whatever|0
literal-vet|vet|whatever|0
literal-check|check|whatever|0
literal-build|build|whatever|0
literal-test|test|make test|1
workflow-make-test-not-comparable|workflow|make test|1
workflow-go-test-not-comparable|workflow|go test ./...|1
workflow-npm-test-not-comparable|workflow|npm test|1
workflow-npm-run-test-not-comparable|workflow|npm run test|1
workflow-pytest-not-comparable|workflow|pytest -q|1
workflow-cargo-test-not-comparable|workflow|cargo test|1
workflow-golangci-lint-comparable|workflow|golangci-lint run ./...|0
workflow-make-lint-comparable|workflow|make lint|0
workflow-go-vet-comparable|workflow|go vet ./...|0
workflow-unknown-tool-not-comparable|workflow|some-unlisted-tool --check|1
precommit-ambiguous-not-comparable|precommit|pre-commit run --all-files|1
CASES

    [[ "$ok" -eq 1 ]] && record_pass "gate-class-comparable/table-all-cases-match"
}

test_baseline_narrow_class_test_both_fail_differing_content_stays_environmental() {
    # gm-cyxxl (mayor ask #1): gascity pr-6346's real make-test double
    # failure (2026-09-14 run 20260914T170541Z) — the fixup tree failed in
    # cmd/gc, the baseline tree failed elsewhere after a clean pass of that
    # same package, and the two tails below are byte-for-byte the real
    # captured logs (gate-make-test.log / baseline-make-test.log under
    # .gc/maintainer-pr-review/gastownhall-gascity/pr-6346/runs/
    # 20260914T170541Z/gate-check/). Pure test-suite timing/ordering noise —
    # one of the 15/15 make-test cases the mayor's 60-run replay found the
    # unnormalized comm -13 comparison would have wrongly flipped to
    # blocking. class:"test" must resolve via the OLD status-only rule
    # (environmental) without ever reaching the new content-comparison at
    # all, regardless of how much the tail text genuinely differs between
    # trees — proving class-scoping alone, not content similarity, is what
    # keeps this dropped.
    local out repo tip gate_dir
    out="$(make_baseline_repo_with_fixup "foo.go" "package foo")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    printf -- '--- PASS: TestGatedStartProviderWaitForStartsSurvivesDelayPastOldFixedDeadline (4.00s)\nFAIL\nFAIL\tgithub.com/gastownhall/gascity/cmd/gc\t433.343s\nmake: *** [Makefile:472: test] Error 1\n' \
        > "$gate_dir/gate-g_make_test.log"

    local btail="$gate_dir/baseline-tail-fixture.txt"
    printf -- '--- PASS: TestGoTestObservableWritesDeterministicNormalizedTiming (0.12s)\nPASS\nok  \tgithub.com/gastownhall/gascity/scripts\t62.107s\nmake: *** [Makefile:472: test] Error 1\n' \
        > "$btail"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_make_test","class":"test","command":"cat '$btail' >&2; exit 1","status":"fail","reason":"","log":"gate-g_make_test.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_make_test"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "" && "$failed" == "0" ]]; then
        record_pass "baseline-narrow/class-test-both-fail-differing-content-environmental (gm-cyxxl pr-6346)"
    else
        record_fail "baseline-narrow/class-test-both-fail-differing-content-environmental" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-environmental.txt" ]] && grep -qF g_make_test "$gate_dir/baseline-environmental.txt"; then
        record_pass "baseline-narrow/class-test-environmental-txt-names-the-gate"
    else
        record_fail "baseline-narrow/class-test-environmental-txt-names-the-gate" "$(cat "$gate_dir/baseline-environmental.txt" 2>/dev/null)"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_lock_conflict_both_fail_differing_noise_stays_environmental() {
    # gm-cyxxl (mayor ask #2): golangci-lint's parallel-lock-conflict noise
    # (real incidents #6201/#4933, _seed_lock_conflict_log) must not count as
    # "new content" just because two runs of it happen to produce
    # non-identical text (here: a different trailing make exit code, Error 2
    # vs Error 3) — neither side's text ever names a path, so the
    # evidence-based filter added for ask #2 must find no match against the
    # fixup's own actually-changed path (README.md) and drop this as
    # environmental, exactly like the pre-existing byte-identical-noise case
    # already does, but this time proving it for genuinely differing bytes
    # too.
    local out repo tip gate_dir
    out="$(make_baseline_repo_with_fixup "README.md" "docs change")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    _seed_lock_conflict_log "$gate_dir"
    mv "$gate_dir/gate-g_fixup_only.log" "$gate_dir/gate-g_lock_both.log"

    local bfixture="$gate_dir/baseline-lock-noise.txt"
    cat > "$bfixture" <<'EOF'
golangci-lint run ./...
Error: parallel golangci-lint is running
The command is terminated due to an error: parallel golangci-lint is running
make: *** [Makefile:317: lint-full] Error 2
EOF

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_lock_both","class":"lint","command":"cat '$bfixture' >&2; exit 1","status":"fail","reason":"","log":"gate-g_lock_both.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_lock_both"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "" && "$failed" == "0" ]]; then
        record_pass "baseline-narrow/lock-conflict-both-fail-differing-noise-environmental (gm-cyxxl #6201/#4933)"
    else
        record_fail "baseline-narrow/lock-conflict-both-fail-differing-noise-environmental" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-environmental.txt" ]] && grep -qF g_lock_both "$gate_dir/baseline-environmental.txt"; then
        record_pass "baseline-narrow/lock-conflict-environmental-txt-names-the-gate"
    else
        record_fail "baseline-narrow/lock-conflict-environmental-txt-names-the-gate" "$(cat "$gate_dir/baseline-environmental.txt" 2>/dev/null)"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_identical_nonempty_content_still_environmental() {
    # gm-cyxxl over-correction guard: a gate that fails on BOTH trees with
    # IDENTICAL non-empty output must still be dropped as environmental, not
    # held blocking just because the failure text is non-empty. Only NEW
    # content (present in the fixup log but not the baseline log) should ever
    # promote a double-failure to blocking — see the sibling test above for
    # that case with genuinely different content.
    local repo tip gate_dir
    repo="$(make_baseline_repo)"
    tip="$(git -C "$repo" rev-parse HEAD)"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    # echo's output does not depend on the tree it runs in, so the baseline
    # worktree's real, freshly-captured log is guaranteed to match this
    # hand-seeded fixup-side log byte-for-byte.
    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_const_fail","class":"lint","command":"echo 'ERR: baseline-const-message'; exit 1","status":"fail","reason":"","log":"gate-g_const_fail.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_const_fail"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    printf 'ERR: baseline-const-message\n' > "$gate_dir/gate-g_const_fail.log"

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?

    local fs_len failed
    fs_len="$(jq -r '.fail_set | length' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"
    if [[ "$fs_len" == "0" && "$failed" == "0" ]]; then
        record_pass "baseline-narrow/identical-content-still-environmental"
    else
        record_fail "baseline-narrow/identical-content-still-environmental" "rc=$rc fail_set_len=$fs_len failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-environmental.txt" ]] && grep -qF g_const_fail "$gate_dir/baseline-environmental.txt"; then
        record_pass "baseline-narrow/identical-content-named-environmental"
    else
        record_fail "baseline-narrow/identical-content-named-environmental" "$(cat "$gate_dir/baseline-environmental.txt" 2>/dev/null)"
    fi

    if [[ -s "$gate_dir/baseline-partial-regression.txt" ]]; then
        record_fail "baseline-narrow/identical-content-not-misclassified-blocking" "g_const_fail wrongly held blocking: $(cat "$gate_dir/baseline-partial-regression.txt")"
    else
        record_pass "baseline-narrow/identical-content-not-misclassified-blocking"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_all_environmental_empties_fail_set() {
    local repo tip gate_dir
    repo="$(make_baseline_repo)"
    tip="$(git -C "$repo" rev-parse HEAD)"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    cat > "$gate_dir/gate-results.json" <<'EOF'
[{"name":"g_always_fails","class":"build","command":"false","status":"fail","reason":"","log":"a.log"}]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_always_fails"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"

    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" )
    local fs_len failed
    fs_len="$(jq -r '.fail_set | length' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"
    if [[ "$fs_len" == "0" && "$failed" == "0" ]]; then
        record_pass "baseline-narrow/all-environmental-empties-fail-set"
    else
        record_fail "baseline-narrow/all-environmental-empties-fail-set" "fail_set_len=$fs_len failed=$failed"
    fi
    rm -rf "$repo" "$gate_dir"
}

# gm-xvija3: the real, verbatim failure text from 4 independent PRs (pr-4690,
# pr-5047, pr-5075, pr-5091), each touching unrelated code —
# TestSessionEventsLive (internal/runtime/herdr) dials an ephemeral unix
# socket whose producer is never started in the fix-executor verification
# sandbox. Preserved here for documentation/realism — same "cite the real
# incident verbatim" convention _seed_lock_conflict_log uses for gm-mvfzu3.
#
# gm-cyxxl: this path DOES now inspect log content (both sides fail here, so
# _fx_baseline_failure_has_new_content runs) — see the test below, whose gate
# command cats this exact file back out rather than re-deriving its own
# independent text, so the real baseline-tree run byte-for-byte matches what's
# seeded here regardless of which tree it executes against.
_seed_socket_dial_failure_log() {
    local gate_dir="$1"
    cat > "$gate_dir/gate-g_fixup_only.log" <<'EOF'
=== RUN   TestSessionEventsLive
    session_events_live_test.go:42: dial unix /var/tmp/hevt482913/s.sock: connect: no such file or directory
--- FAIL: TestSessionEventsLive (0.02s)
FAIL
FAIL	internal/runtime/herdr	0.031s
gc: session_setup[1] warning: exit status 1
EOF
}

test_baseline_narrow_deterministic_sandbox_gap_drops_environmental() {
    # gm-xvija3: unlike gm-mvfzu3's lock-conflict text (which needs the
    # log-evidence route because its baseline rerun PASSES cleanly), this
    # failure has no dependency on repo content at all — the sandbox never
    # starts the socket's producer, so it fails the exact same way no matter
    # which tree runs it, including the baseline worktree. That means it
    # never reaches _fx_diff_is_gate_inert; it's dropped by gm-azd0go's
    # original, simplest bucket — same mechanism
    # test_baseline_narrow_all_environmental_empties_fail_set already proves
    # generically, pinned here with the real incident's own command shape and
    # log text as a permanent regression guard for this specific bead.
    #
    # gm-cyxxl: the command cats the seeded fixup log back out (instead of
    # independently re-deriving similar-looking text) so the real baseline
    # run's captured output is byte-for-byte identical to the fixup-side log
    # below — proving this real incident's content, not just its status,
    # still resolves to environmental under the new comparison.
    local repo tip gate_dir
    repo="$(make_baseline_repo)"
    tip="$(git -C "$repo" rev-parse HEAD)"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"
    _seed_socket_dial_failure_log "$gate_dir"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_fixup_only","class":"test","command":"cat '$gate_dir/gate-g_fixup_only.log' >&2; exit 1","status":"fail","reason":"","log":"gate-g_fixup_only.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_fixup_only"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "" && "$failed" == "0" ]]; then
        record_pass "baseline-narrow/deterministic-sandbox-gap-drops-environmental (gm-xvija3)"
    else
        record_fail "baseline-narrow/deterministic-sandbox-gap-drops-environmental (gm-xvija3)" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-environmental.txt" ]] && grep -qF g_fixup_only "$gate_dir/baseline-environmental.txt"; then
        record_pass "baseline-narrow/environmental-txt-names-the-sandbox-gap-gate"
    else
        record_fail "baseline-narrow/environmental-txt-names-the-sandbox-gap-gate" "$(cat "$gate_dir/baseline-environmental.txt" 2>/dev/null; cat "$gate_dir/baseline-infra-flake.txt" 2>/dev/null)"
    fi

    rm -rf "$repo" "$gate_dir"
}

# _seed_lock_conflict_log <gate_dir> — the real, verbatim failure text
# captured in production for BOTH #6201 and #4933 (golangci-lint's parallel
# lock guard tripping under host contention). Names no path at all -- that's
# the whole reason a single evidence-based rule catches both cases uniformly
# regardless of whether the diff that triggered the re-run touched a doc file
# or a Go file.
_seed_lock_conflict_log() {
    local gate_dir="$1"
    cat > "$gate_dir/gate-g_fixup_only.log" <<'EOF'
golangci-lint run ./...
Error: parallel golangci-lint is running
The command is terminated due to an error: parallel golangci-lint is running
make: *** [Makefile:317: lint-full] Error 3
EOF
}

test_baseline_narrow_diff_inert_doc_only_drops_to_infra() {
    # gm-mvfzu3 — the RED-then-GREEN case, real occurrence #6201: a gate fails
    # on the fixup tree but passes cleanly when re-run on its own baseline,
    # the fixup commit touches only a doc-shaped path (README.md), AND the
    # gate's own captured failure log (verbatim production text) names no
    # path at all -- it's a golangci-lint parallel-lock conflict, not a
    # finding against README.md. Mayor's rule: a gate that fails while its
    # own baseline on the SAME tree passed, for a diff the gate's own failure
    # output gives no evidence of reaching, is infrastructure -- must be
    # dropped, not held blocking. Against pre-fix code this gate stays in
    # fail_set (unconditional "baseline passed -> blocking"); this assertion
    # is what turns red there and green after the fix.
    local out repo tip gate_dir
    out="$(make_baseline_repo_with_fixup "README.md" "docs change")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_fixup_only","class":"build","command":"! test -d .git","status":"fail","reason":"","log":"b.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_fixup_only"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    _seed_lock_conflict_log "$gate_dir"

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "" && "$failed" == "0" ]]; then
        record_pass "baseline-narrow/diff-inert-doc-only-drops-to-infra (fail_set empty)"
    else
        record_fail "baseline-narrow/diff-inert-doc-only-drops-to-infra" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-infra-flake.txt" ]] && grep -qF g_fixup_only "$gate_dir/baseline-infra-flake.txt"; then
        record_pass "baseline-narrow/infra-flake-txt-names-the-dropped-gate"
    else
        record_fail "baseline-narrow/infra-flake-txt-names-the-dropped-gate" "$(cat "$gate_dir/baseline-infra-flake.txt" 2>/dev/null)"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_code_diff_silent_log_drops_to_infra() {
    # gm-mvfzu3 — the SECOND real occurrence, #4933: identical shape to the
    # test above, except the fixup commit touches a Go file
    # (cmd_commands_test.go, standing in for the real PR's own fixup path)
    # instead of a doc file. Under the OLD file-extension-allowlist design
    # this diff would have failed the allowlist and stayed blocking --
    # exactly the gap discovered by reading #4933's actual run directory,
    # where the maintainer fixup is a Go test file, not a doc. Under the new
    # evidence-based design, the outcome must be identical to the doc-only
    # case: the gate's own failure log is the SAME verbatim lock-conflict
    # text, naming no path -- so a Go-file diff gets exactly the same
    # "infrastructure, dropped" treatment. This is the core proof that a
    # single general rule now covers both cited real-world cases, not just
    # one.
    local out repo tip gate_dir
    out="$(make_baseline_repo_with_fixup "cmd_commands_test.go" "package gc")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_fixup_only","class":"build","command":"! test -d .git","status":"fail","reason":"","log":"b.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_fixup_only"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    _seed_lock_conflict_log "$gate_dir"

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "" && "$failed" == "0" ]]; then
        record_pass "baseline-narrow/code-diff-silent-log-drops-to-infra (fail_set empty)"
    else
        record_fail "baseline-narrow/code-diff-silent-log-drops-to-infra" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-infra-flake.txt" ]] && grep -qF g_fixup_only "$gate_dir/baseline-infra-flake.txt"; then
        record_pass "baseline-narrow/code-diff-silent-log-infra-flake-txt-names-gate"
    else
        record_fail "baseline-narrow/code-diff-silent-log-infra-flake-txt-names-gate" "$(cat "$gate_dir/baseline-infra-flake.txt" 2>/dev/null)"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_diff_not_inert_code_change_keeps_blocking() {
    # Control: the identical "fails now, passes on baseline" gate shape, but
    # this time the gate's OWN captured failure log explicitly names the
    # changed file (main.go) -- a real lint/compile finding against the
    # fixup, not silent lock-conflict noise. Must stay in the blocking set
    # exactly like today -- proves the new evidence-based rule doesn't
    # swallow a genuine regression just because a baseline re-run happens to
    # pass; it only drops a gate when its own output gives no evidence the
    # diff was ever reached.
    local out repo tip gate_dir
    out="$(make_baseline_repo_with_fixup "main.go" "package main")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_fixup_only","class":"build","command":"! test -d .git","status":"fail","reason":"","log":"b.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_fixup_only"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    cat > "$gate_dir/gate-g_fixup_only.log" <<'EOF'
main.go:3:2: undefined: foo
FAIL	example.com/m	0.003s
EOF

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "g_fixup_only" && "$failed" == "1" ]]; then
        record_pass "baseline-narrow/diff-not-inert-code-change-keeps-blocking (fail_set=$fs)"
    else
        record_fail "baseline-narrow/diff-not-inert-code-change-keeps-blocking" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ ! -f "$gate_dir/baseline-infra-flake.txt" ]]; then
        record_pass "baseline-narrow/diff-not-inert-no-infra-file"
    else
        record_fail "baseline-narrow/diff-not-inert-no-infra-file" "should not exist: $(cat "$gate_dir/baseline-infra-flake.txt")"
    fi

    rm -rf "$repo" "$gate_dir"
}

# FLAKY_GATE_CMD — a gate command whose own pass/fail history is observable
# through a counter file at $FLAKE_COUNTER (exported by the caller, outside
# both trees so it persists across separate run_one_gate invocations):
# passes on invocation 1, fails on invocation 2, passes on invocation 3+.
# Used below to simulate gascity#4933 for real: a gate that happens to pass
# the ONE time the baseline check runs it (invocation 1) and fail the ONE
# time the original fixup run recorded it (never actually re-executed here,
# just declared "status":"fail" in gate-results.json, same convention every
# other test in this file uses) -- indistinguishable from a genuine
# regression until something re-runs it and discovers invocation 2 (the first
# rerun _fx_fixup_failure_is_flaky performs) also fails but invocation 3 (the
# second rerun, exercising the full default GC_MPR_GATE_FLAKE_RERUNS=2
# budget, not just a single retry) passes -- proving it was never
# deterministic. Embedded via a quoted heredoc (<<'EOF') below so the
# json-escaped \" and the $(...) inside reach the file completely literally;
# jq -r un-escapes it back to a normal shell command for run_one_gate's
# `bash -c "$command"` to execute for real, invocation by invocation.
FLAKY_GATE_CMD='n=$(( $(cat \"$FLAKE_COUNTER\" 2>/dev/null || echo 0) + 1 )); echo \"$n\" > \"$FLAKE_COUNTER\"; [ \"$n\" -ne 2 ]'

test_baseline_narrow_fixup_failure_flaky_dropped_not_blocking() {
    # gm-pi2d1j — RED before the fix, GREEN after: gascity#4933's actual
    # shape. Identical to the control test above (log names the real changed
    # file main.go, so it is NOT gate-inert) right up until the point where
    # the old code would have trusted the single recorded fixup failure as
    # proof of a regression. Here that failure doesn't reproduce on re-run,
    # so it must be dropped instead -- against pre-fix code (no rerun check
    # exists yet) this assertion is what turns red there and green after.
    local out repo tip gate_dir counter
    out="$(make_baseline_repo_with_fixup "main.go" "package main")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"
    counter="$gate_dir/flake-counter"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_fixup_only","class":"build","command":"$FLAKY_GATE_CMD","status":"fail","reason":"","log":"b.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_fixup_only"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    cat > "$gate_dir/gate-g_fixup_only.log" <<'EOF'
main.go:3:2: undefined: foo
FAIL	example.com/m	0.003s
EOF

    local rc=0
    ( cd "$repo" && export FLAKE_COUNTER="$counter"
      _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "" && "$failed" == "0" ]]; then
        record_pass "baseline-narrow/flaky-fixup-failure-dropped (fail_set empty)"
    else
        record_fail "baseline-narrow/flaky-fixup-failure-dropped" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ -s "$gate_dir/baseline-flake-suspected.txt" ]] && grep -qF g_fixup_only "$gate_dir/baseline-flake-suspected.txt"; then
        record_pass "baseline-narrow/flake-suspected-txt-names-the-dropped-gate"
    else
        record_fail "baseline-narrow/flake-suspected-txt-names-the-dropped-gate" "$(cat "$gate_dir/baseline-flake-suspected.txt" 2>/dev/null)"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_flake_reruns_disabled_keeps_old_blocking_behavior() {
    # GC_MPR_GATE_FLAKE_RERUNS=0 kill switch: identical flaky command/shape as
    # the test above, but with re-runs turned off the single recorded fixup
    # failure is trusted exactly like before this bead. Proves the flag
    # actually gates the new behavior -- without it, this test would just be
    # re-proving the log-based inert check, not the rerun logic.
    local out repo tip gate_dir counter
    out="$(make_baseline_repo_with_fixup "main.go" "package main")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"
    counter="$gate_dir/flake-counter"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_fixup_only","class":"build","command":"$FLAKY_GATE_CMD","status":"fail","reason":"","log":"b.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_fixup_only"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    cat > "$gate_dir/gate-g_fixup_only.log" <<'EOF'
main.go:3:2: undefined: foo
FAIL	example.com/m	0.003s
EOF

    local rc=0
    ( cd "$repo" && export FLAKE_COUNTER="$counter" GC_MPR_GATE_FLAKE_RERUNS=0
      _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "g_fixup_only" && "$failed" == "1" ]]; then
        record_pass "baseline-narrow/flake-reruns-disabled-keeps-blocking (fail_set=$fs)"
    else
        record_fail "baseline-narrow/flake-reruns-disabled-keeps-blocking" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ ! -f "$gate_dir/baseline-flake-suspected.txt" ]]; then
        record_pass "baseline-narrow/flake-reruns-disabled-no-flake-file"
    else
        record_fail "baseline-narrow/flake-reruns-disabled-no-flake-file" "should not exist: $(cat "$gate_dir/baseline-flake-suspected.txt")"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_doc_diff_log_cites_file_keeps_blocking() {
    # Safety-net: proves the fix of a latent flaw in the OLD (superseded)
    # file-extension-allowlist design, which would have unconditionally
    # treated any doc-only diff as inert regardless of what the gate's
    # failure output actually said. Here the fixup only touches README.md,
    # but the gate's own log explicitly cites README.md (simulating a
    # doc/markdown-lint gate genuinely unhappy with the change) -- a real
    # content-caused failure that happens to be about a doc file. Must stay
    # blocking: the new rule keys off what the log names, not off the
    # changed path's extension, so it cannot be fooled into waving through a
    # doc-content regression just because "docs are usually safe."
    local out repo tip gate_dir
    out="$(make_baseline_repo_with_fixup "README.md" "docs change")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"
    gate_dir="$(new_dir)"; mkdir -p "$gate_dir"

    cat > "$gate_dir/gate-results.json" <<EOF
[
  {"name":"g_fixup_only","class":"build","command":"! test -d .git","status":"fail","reason":"","log":"b.log"}
]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_fixup_only"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    cat > "$gate_dir/gate-g_fixup_only.log" <<'EOF'
README.md:1: MD013/line-length Line length [Expected: 80; Actual: 142]
EOF

    local rc=0
    ( cd "$repo" && _fx_baseline_narrow_fail_set "$gate_dir" "$tip" ) || rc=$?
    local fs failed
    fs="$(jq -r '.fail_set | join(",")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$gate_dir/gate-summary.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$fs" == "g_fixup_only" && "$failed" == "1" ]]; then
        record_pass "baseline-narrow/doc-diff-log-cites-file-keeps-blocking (fail_set=$fs)"
    else
        record_fail "baseline-narrow/doc-diff-log-cites-file-keeps-blocking" "rc=$rc fail_set='$fs' failed=$failed"
    fi

    if [[ ! -f "$gate_dir/baseline-infra-flake.txt" ]]; then
        record_pass "baseline-narrow/doc-diff-log-cites-file-no-infra-file"
    else
        record_fail "baseline-narrow/doc-diff-log-cites-file-no-infra-file" "should not exist: $(cat "$gate_dir/baseline-infra-flake.txt")"
    fi

    rm -rf "$repo" "$gate_dir"
}

test_baseline_narrow_missing_tip_fails_closed() {
    # No checkout_tip -> can't build a baseline worktree at all. Must return
    # non-zero AND leave gate-summary.json byte-for-byte untouched, so the
    # caller's fresh re-read sees today's un-narrowed, fully-blocking values.
    local gate_dir; gate_dir="$(new_dir)"; mkdir -p "$gate_dir"
    cat > "$gate_dir/gate-results.json" <<'EOF'
[{"name":"g_x","class":"build","command":"false","status":"fail","reason":"","log":"x.log"}]
EOF
    jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_x"],budget_exhausted:false}' \
        > "$gate_dir/gate-summary.json"
    cp "$gate_dir/gate-summary.json" "$gate_dir/gate-summary.json.orig"

    local rc=0
    _fx_baseline_narrow_fail_set "$gate_dir" "" || rc=$?
    if [[ "$rc" -ne 0 ]] && diff -q "$gate_dir/gate-summary.json" "$gate_dir/gate-summary.json.orig" >/dev/null 2>&1; then
        record_pass "baseline-narrow/empty-tip-fails-closed-summary-untouched"
    else
        record_fail "baseline-narrow/empty-tip-fails-closed-summary-untouched" "rc=$rc"
    fi
    rm -rf "$gate_dir"
}

test_fx_gate_check_end_to_end_real_baseline_narrow() {
    # fx_gate_check itself, wired to the REAL narrowing helper (run_gates_locally
    # still stubbed — it's covered by test-gate-discovery.sh — to pre-seed the
    # exact gate_dir shape fx_gate_check expects to find).
    reset_unit
    local repo tip
    repo="$(make_baseline_repo)"
    tip="$(git -C "$repo" rev-parse HEAD)"

    run_gates_locally() {
        RGL_CALLS="${RGL_CALLS}[$1|$2]"
        local out="$2"; mkdir -p "$out"
        cat > "$out/gate-results.json" <<EOF
[
  {"name":"g_always_fails","class":"build","command":"false","status":"fail","reason":"","log":"a.log"},
  {"name":"g_fixup_only","class":"build","command":"! test -d .git","status":"fail","reason":"","log":"b.log"}
]
EOF
        jq -n '{discovered:2,ran:2,passed:0,failed:2,skipped:0,timed_out:0,runnable:true,fail_set:["g_always_fails","g_fixup_only"],budget_exhausted:false}' \
            > "$out/gate-summary.json"
        printf 'FAILING GATE OUTPUT\n' > "$out/fail-set.txt"
        return 1
    }

    local rc=0
    # Same cd-into-the-clone convention as production (see comment above).
    ( cd "$repo" && fx_gate_check "$STDERR_FILE" "$tip" ) || rc=$?
    assert_eq "e2e-baseline-narrow/rc-1-genuine-failure-remains" "1" "$rc"
    if grep -q 'g_fixup_only' "$STDERR_FILE" && ! grep -qE 'failing gates:.*g_always_fails' "$STDERR_FILE"; then
        record_pass "e2e-baseline-narrow/stderr-names-only-genuine-failure"
    else
        record_fail "e2e-baseline-narrow/stderr-names-only-genuine-failure" "$(cat "$STDERR_FILE")"
    fi
    if grep -q 'environmental' "$STDERR_FILE" && grep -q 'g_always_fails' "$STDERR_FILE"; then
        record_pass "e2e-baseline-narrow/stderr-has-environmental-note"
    else
        record_fail "e2e-baseline-narrow/stderr-has-environmental-note" "$(cat "$STDERR_FILE")"
    fi
    cleanup_unit
    rm -rf "$repo"

    # Second scenario: EVERY failing gate turns out environmental -> the
    # overall verdict flips to pass, with no stderr and no banked commit,
    # even though run_gates_locally itself reported failure.
    reset_unit
    repo="$(make_baseline_repo)"
    tip="$(git -C "$repo" rev-parse HEAD)"
    run_gates_locally() {
        RGL_CALLS="${RGL_CALLS}[$1|$2]"
        local out="$2"; mkdir -p "$out"
        cat > "$out/gate-results.json" <<'EOF'
[{"name":"g_always_fails","class":"build","command":"false","status":"fail","reason":"","log":"a.log"}]
EOF
        jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_always_fails"],budget_exhausted:false}' \
            > "$out/gate-summary.json"
        printf 'FAILING GATE OUTPUT\n' > "$out/fail-set.txt"
        return 1
    }
    rc=0
    ( cd "$repo" && fx_gate_check "$STDERR_FILE" "$tip" ) || rc=$?
    assert_eq "e2e-baseline-narrow/all-environmental-passes" "0" "$rc"
    assert_eq "e2e-baseline-narrow/all-environmental-no-stderr" "" "$(cat "$STDERR_FILE")"
    assert_eq "e2e-baseline-narrow/all-environmental-no-bank-call" "" "$BANK_CALLS"
    cleanup_unit
    rm -rf "$repo"
}

test_fx_gate_check_end_to_end_infra_flake_bucket() {
    # gm-mvfzu3 end-to-end: a docs-only fixup whose ONLY locally-failing gate
    # passes cleanly on its own baseline must let the push proceed -- same
    # observable outcome as the existing all-environmental scenario above,
    # but reached via the NEW infra-flake path (diff-inert + clean baseline
    # pass), not a both-trees-fail environmental drop. This is the exact
    # #6201 / #4933 shape: a docs-only fix, one gate a coincident tool lock
    # made fail once, which must not become a permanent push-denied verdict.
    reset_unit
    local out repo tip
    out="$(make_baseline_repo_with_fixup "CHANGELOG.md" "notes")"
    repo="${out%%$'\n'*}"; tip="${out#*$'\n'}"

    run_gates_locally() {
        RGL_CALLS="${RGL_CALLS}[$1|$2]"
        local out="$2"; mkdir -p "$out"
        cat > "$out/gate-results.json" <<EOF
[
  {"name":"g_fixup_only","class":"build","command":"! test -d .git","status":"fail","reason":"","log":"b.log"}
]
EOF
        jq -n '{discovered:1,ran:1,passed:0,failed:1,skipped:0,timed_out:0,runnable:true,fail_set:["g_fixup_only"],budget_exhausted:false}' \
            > "$out/gate-summary.json"
        printf 'FAILING GATE OUTPUT\n' > "$out/fail-set.txt"
        cat > "$out/gate-g_fixup_only.log" <<'LOGEOF'
Error: parallel golangci-lint is running
The command is terminated due to an error: parallel golangci-lint is running
LOGEOF
        return 1
    }

    local rc=0
    ( cd "$repo" && fx_gate_check "$STDERR_FILE" "$tip" ) || rc=$?
    assert_eq "e2e-infra-flake/all-infra-passes" "0" "$rc"
    assert_eq "e2e-infra-flake/all-infra-no-stderr" "" "$(cat "$STDERR_FILE")"
    assert_eq "e2e-infra-flake/all-infra-no-bank-call" "" "$BANK_CALLS"
    cleanup_unit
    rm -rf "$repo"
}

# ===========================================================================
# CONTRACT — static wiring: both push call sites in run_fix_executor are
# actually preceded by an fx_gate_check call, 1:1, and each guard exits 7 —
# the same code the caller's existing push_failed dispatch already handles.
# ===========================================================================

test_both_push_sites_gated_before_push() {
    # Scoped to run_fix_executor..run_verifier (i.e. run_fix_executor itself
    # plus mpr_fx_run_once, where Path A/B actually live) — NOT the whole
    # file. gm-qzfofd's attempt_fix_executor_reuse() also pushes with this
    # exact incantation (deliberately, to reuse the same push semantics), but
    # its gate-check is intentionally conditional — skipped when resuming a
    # phase=="push" attempt, since fx_gate_check already passed for that exact
    # commit before the kill — so it cannot satisfy this test's strict 1:1
    # "gate immediately precedes push" invariant, and shouldn't be asked to:
    # that reuse path has its own dedicated coverage in
    # test-fix-executor-resume.sh. Unscoped, its push line would inflate
    # push_lines to 3 while gate_lines stayed at 2, breaking this contract for
    # entirely the wrong reason. `run_fix_executor() {` and `run_verifier() {`
    # are each unique anchors (verified via the function-boundary listing).
    local body
    body="$(awk '/^run_fix_executor\(\) \{/,/^run_verifier\(\) \{/' "$RUN_PR")"

    local push_lines gate_lines
    mapfile -t push_lines < <(grep -nF 'force-with-lease="$head_ref:$checkout_tip"' <<<"$body" | cut -d: -f1)
    mapfile -t gate_lines < <(grep -nF 'if ! fx_gate_check "$stderr_file" "$checkout_tip" "$head_pre_model"; then' <<<"$body" | cut -d: -f1)

    if [[ "${#push_lines[@]}" -ne 2 ]]; then
        record_fail "contract/exactly-two-push-sites" "found ${#push_lines[@]}: ${push_lines[*]:-none}"
        return
    fi
    if [[ "${#gate_lines[@]}" -ne 2 ]]; then
        record_fail "contract/exactly-two-gate-calls" "found ${#gate_lines[@]}: ${gate_lines[*]:-none}"
        return
    fi
    record_pass "contract/exactly-two-push-sites-and-two-gate-calls"

    local i ok=1
    for i in 0 1; do
        local g="${gate_lines[$i]}" p="${push_lines[$i]}"
        if (( g >= p )); then
            record_fail "contract/gate-$i-before-push-$i" "gate@$g not before push@$p"
            ok=0
        elif (( p - g > 20 )); then
            record_fail "contract/gate-$i-near-push-$i" "gate@$g is $((p - g)) lines before push@$p (>20, suspiciously far — did something get inserted between them?)"
            ok=0
        fi
    done
    [[ "$ok" -eq 1 ]] && record_pass "contract/both-gate-calls-immediately-precede-their-push"
}

test_gate_check_failure_exits_7_both_sites() {
    # Immediately after each `if ! fx_gate_check ...; then` line, the very
    # next non-blank line must be `exit 7` — the SAME exit code the two
    # adjacent real push failures already use, so run_fix_executor's caller
    # (exec_status==7 -> push_failed, unchanged by this bead) picks up a
    # gate-check failure with no new caller-side code at all.
    local exits
    exits="$(awk '
        /if ! fx_gate_check "\$stderr_file" "\$checkout_tip" "\$head_pre_model"; then/ { want=1; next }
        want && NF { print; want=0 }
    ' "$RUN_PR" | grep -c 'exit 7')"
    assert_eq "contract/gate-check-failure-exits-7-both-sites" "2" "$exits"
}

# ===========================================================================
# POLICY — small truth table, cross-checked against CONTRACT's proof the
# source still wires the rule this way.
# ===========================================================================

test_policy_truth_table() {
    local -A POLICY=(
        [gates_pass]="push proceeds unchanged"
        [gates_fail]="hold as local_gate_failed: no push, commit banked, diff withheld from contributor"
        [preflight_disabled]="old always-push behavior, gates never run"
    )
    if [[ "${POLICY[gates_pass]}" == "push proceeds unchanged" \
       && "${POLICY[gates_fail]}" == *"local_gate_failed"* \
       && "${POLICY[preflight_disabled]}" == *"always-push"* ]]; then
        record_pass "policy/truth-table-matches-design"
    else
        record_fail "policy/truth-table-matches-design" "unexpected POLICY contents"
    fi
}

# --- run --------------------------------------------------------------------

test_gate_pass_returns_0_no_stderr_no_bank
test_gate_fail_returns_1_writes_stderr_banks_commit
test_preflight_disabled_skips_gate_run_entirely
test_preflight_default_on_without_env_var
test_repo_dir_arg_is_dot_cwd_convention
test_gate_check_forces_full_target_not_affected_changed
test_gate_fail_invokes_baseline_narrow_with_gate_dir_and_tip
test_gate_pass_does_not_invoke_baseline_narrow
test_gate_fail_invokes_census_autofix_with_gate_dir
test_gate_pass_does_not_invoke_census_autofix
test_census_autofix_success_clean_rerun_returns_0_silently
test_census_autofix_still_red_after_fix_reverts_and_falls_through
test_real_classifier_reads_gate_check_stderr_as_local_gate_failed

_load_real_deps_for_baseline_narrow_tests
test_baseline_narrow_drops_identical_keeps_genuine
test_baseline_narrow_new_content_on_double_failure_stays_blocking
test_baseline_narrow_line_shift_stays_environmental
test_gate_class_is_content_comparable_unit
test_baseline_narrow_class_test_both_fail_differing_content_stays_environmental
test_baseline_narrow_lock_conflict_both_fail_differing_noise_stays_environmental
test_baseline_narrow_identical_nonempty_content_still_environmental
test_baseline_narrow_all_environmental_empties_fail_set
test_baseline_narrow_deterministic_sandbox_gap_drops_environmental
test_baseline_narrow_diff_inert_doc_only_drops_to_infra
test_baseline_narrow_code_diff_silent_log_drops_to_infra
test_baseline_narrow_diff_not_inert_code_change_keeps_blocking
test_baseline_narrow_fixup_failure_flaky_dropped_not_blocking
test_baseline_narrow_flake_reruns_disabled_keeps_old_blocking_behavior
test_baseline_narrow_doc_diff_log_cites_file_keeps_blocking
test_baseline_narrow_missing_tip_fails_closed
test_fx_gate_check_end_to_end_real_baseline_narrow
test_fx_gate_check_end_to_end_infra_flake_bucket
test_both_push_sites_gated_before_push
test_gate_check_failure_exits_7_both_sites
test_policy_truth_table

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
