#!/usr/bin/env bash
#
# test-gate-discovery.sh — unit tests for scripts/gate-discovery-lib.sh
# (bead gm-3fx1b2, Phase A: the gate-STATE fix loop's discovery + local-run
# substrate). Two layers, both fully hermetic — no network, no gh, no models,
# no `make`/`go` required:
#
#   1. discover_repo_gates — parsing fixtures (Makefile / go.mod / pre-commit /
#      workflow / empty). Pure file inspection; nothing is executed.
#   2. run_gates_locally / run_one_gate / _gate_skip_reason — the COMPLETE
#      failure-set guarantee, per-gate timeout, total-budget cap, and the
#      skip-on-secrets/network rule with NO silent caps (mayor gm-wisp-pxfrmn).
#      These override discover_repo_gates to feed controlled `sh <script>`
#      gates, so only `sh`, `timeout`, `jq`, and `date` are needed.
#
# NB on ordering: the run-tests REDEFINE discover_repo_gates (a global), so all
# real-discovery tests run FIRST, before any override is installed.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/gate-discovery-lib.sh"

# shellcheck source=../scripts/gate-discovery-lib.sh disable=SC1091
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# Build a throwaway repo dir; print its path.
new_dir() { mktemp -d "${TMPDIR:-/tmp}/gc-gate-test.XXXXXX"; }

# Write a Makefile with the given `target:` rules (recipes are no-ops; discovery
# only reads rule lines). Args: <dir> <target>...
write_makefile() {
    local d="$1"; shift
    local t
    : > "$d/Makefile"
    for t in "$@"; do
        printf '%s:\n\t@echo %s\n' "$t" "$t" >> "$d/Makefile"
    done
}

# ===========================================================================
# Layer 1 — discover_repo_gates (pure parsing; runs nothing)
# ===========================================================================

test_discover_makefile_safe_targets() {
    local d; d="$(new_dir)"
    write_makefile "$d" lint test vet deploy release clean
    local out; out="$(discover_repo_gates "$d")"
    # Safe targets discovered; destructive/secret targets NEVER discovered.
    if grep -q $'make-lint\t' <<<"$out" \
       && grep -q $'make-test\t' <<<"$out" \
       && grep -q $'make-vet\t' <<<"$out" \
       && ! grep -q 'make-deploy' <<<"$out" \
       && ! grep -q 'make-release' <<<"$out" \
       && ! grep -q 'make-clean' <<<"$out"; then
        record_pass "discover/makefile-safe-targets (lint+test+vet yes; deploy/release/clean no)"
    else
        record_fail "discover/makefile-safe-targets" "got: $(tr '\n' '|' <<<"$out")"
    fi
    rm -rf "$d"
}

test_discover_makefile_order_cheap_first() {
    local d; d="$(new_dir)"
    write_makefile "$d" test lint vet
    # Regardless of Makefile order, discovery emits cheap-signal-first:
    # vet/lint before test.
    local out vet_line test_line
    out="$(discover_repo_gates "$d")"
    vet_line="$(grep -n 'make-vet' <<<"$out" | head -1 | cut -d: -f1)"
    test_line="$(grep -n 'make-test' <<<"$out" | head -1 | cut -d: -f1)"
    if [[ -n "$vet_line" && -n "$test_line" && "$vet_line" -lt "$test_line" ]]; then
        record_pass "discover/order-cheap-first (vet@$vet_line before test@$test_line)"
    else
        record_fail "discover/order-cheap-first" "vet_line=$vet_line test_line=$test_line"
    fi
    rm -rf "$d"
}

test_discover_makefile_prefers_affected_target() {
    # gm-azd0go Ask 3: a repo exposing lint-affected (real prior art:
    # gascity) must have its full `lint` target suppressed, not merely
    # reordered — we don't want to pay for both.
    local d; d="$(new_dir)"
    write_makefile "$d" lint lint-affected test
    local out; out="$(discover_repo_gates "$d")"
    if grep -q $'make-lint-affected\t' <<<"$out" && ! grep -q $'make-lint\t' <<<"$out"; then
        record_pass "discover/prefers-lint-affected (full lint suppressed)"
    else
        record_fail "discover/prefers-lint-affected" "got: $(tr '\n' '|' <<<"$out")"
    fi
    rm -rf "$d"
}

test_discover_makefile_prefer_affected_off_forces_full_target() {
    # gm-cyxxl: fx_gate_check re-verifies a commit that was JUST made, so an
    # -affected/-changed target (scoped to a diff against the current tree,
    # now empty) would pass vacuously instead of actually re-checking
    # anything (gascity pr-5840). prefer_affected=0 must force the full
    # target even on a repo that exposes an -affected variant.
    local d; d="$(new_dir)"
    write_makefile "$d" lint lint-affected test
    local out; out="$(discover_repo_gates "$d" 0)"
    if grep -q $'make-lint\t' <<<"$out" && ! grep -q $'make-lint-affected\t' <<<"$out"; then
        record_pass "discover/prefer-affected-off-forces-full-lint"
    else
        record_fail "discover/prefer-affected-off-forces-full-lint" "got: $(tr '\n' '|' <<<"$out")"
    fi
    rm -rf "$d"
}

test_discover_makefile_no_affected_keeps_full_target() {
    # No *-affected/*-changed variant present → the full target is discovered
    # as before (suppression must not fire on a repo that never offered one).
    local d; d="$(new_dir)"
    write_makefile "$d" lint test
    local out; out="$(discover_repo_gates "$d")"
    if grep -q $'make-lint\t' <<<"$out"; then
        record_pass "discover/no-affected-keeps-full-lint"
    else
        record_fail "discover/no-affected-keeps-full-lint" "got: $(tr '\n' '|' <<<"$out")"
    fi
    rm -rf "$d"
}

test_discover_native_go() {
    local d; d="$(new_dir)"
    printf 'module example.com/x\n\ngo 1.22\n' > "$d/go.mod"
    local out; out="$(discover_repo_gates "$d")"
    if grep -q $'go-vet\t' <<<"$out" && grep -q $'go-build\t' <<<"$out" && grep -q $'go-test\t' <<<"$out"; then
        record_pass "discover/native-go (vet+build+test)"
    else
        record_fail "discover/native-go" "got: $(tr '\n' '|' <<<"$out")"
    fi
    rm -rf "$d"
}

test_discover_precommit() {
    local d; d="$(new_dir)"
    printf 'repos: []\n' > "$d/.pre-commit-config.yaml"
    local out; out="$(discover_repo_gates "$d")"
    if grep -q $'pre-commit\tprecommit\tpre-commit run --all-files' <<<"$out"; then
        record_pass "discover/pre-commit"
    else
        record_fail "discover/pre-commit" "got: $(tr '\n' '|' <<<"$out")"
    fi
    rm -rf "$d"
}

test_discover_empty_repo() {
    local d; d="$(new_dir)"
    local out; out="$(discover_repo_gates "$d")"
    if [[ -z "$(grep -c . <<<"$out" | grep -v '^0$')" ]]; then
        record_pass "discover/empty-repo (no gates)"
    else
        record_fail "discover/empty-repo" "expected none, got: $(tr '\n' '|' <<<"$out")"
    fi
    rm -rf "$d"
}

test_discover_dedup_by_command() {
    # Makefile `test:` plus a workflow step `run: make test` → the command
    # `make test` is discovered exactly ONCE (dedup by command).
    local d; d="$(new_dir)"
    write_makefile "$d" test
    mkdir -p "$d/.github/workflows"
    printf 'jobs:\n  ci:\n    steps:\n      - run: make test\n' > "$d/.github/workflows/ci.yml"
    local out count
    out="$(discover_repo_gates "$d")"
    count="$(grep -c $'\tmake test$' <<<"$out" || true)"
    if [[ "$count" == "1" ]]; then
        record_pass "discover/dedup-by-command (make test appears once)"
    else
        record_fail "discover/dedup-by-command" "count=$count got: $(tr '\n' '|' <<<"$out")"
    fi
    rm -rf "$d"
}

# Regression (real-repo demo, 2026-05-31): a repo with only `.yml` workflows and
# NO `.yaml` (e.g. gastownhall/beads) must not abort discovery. The old glob
# `"$wfdir"/*.yaml` was a FATAL expansion error under zsh `nomatch` / bash
# `failglob`, and this lib is *sourced* into the caller's shell (e.g. an
# interactive zsh). We reproduce the class under bash via `shopt -s failglob`
# and lock the `find`-based fix. The probe gate (`golangci-lint run`) is emitted
# ONLY by the workflow scan — not the Makefile/native discovery — so its
# presence proves the workflow scan actually ran instead of aborting.
test_discover_workflow_yml_only_failglob() {
    local d; d="$(new_dir)"
    write_makefile "$d" test
    mkdir -p "$d/.github/workflows"
    printf 'jobs:\n  ci:\n    steps:\n      - run: golangci-lint run\n' > "$d/.github/workflows/ci.yml"
    local out rc
    out="$( shopt -s failglob; discover_repo_gates "$d" 2>/dev/null )"; rc=$?
    if [[ "$rc" -eq 0 ]] && grep -q 'golangci-lint run' <<<"$out"; then
        record_pass "discover/workflow-yml-only-under-failglob (no abort; workflow gate found)"
    else
        record_fail "discover/workflow-yml-only-under-failglob" "rc=$rc out='$(tr '\n' '|' <<<"$out")'"
    fi
    rm -rf "$d"
}

# ===========================================================================
# Layer 1b — _gate_skip_reason (pure classifier)
# ===========================================================================

test_skip_reason_network() {
    local r; r="$(_gate_skip_reason "make-deploy" "build" "make deploy-prod")"
    if [[ "$r" == needs-secrets-or-network:* ]]; then
        record_pass "skip-reason/network ($r)"
    else
        record_fail "skip-reason/network" "got '$r'"
    fi
}

test_skip_reason_tool_missing() {
    local r; r="$(_gate_skip_reason "frob" "test" "definitelynotarealtool_zzz run")"
    if [[ "$r" == tool-missing:definitelynotarealtool_zzz ]]; then
        record_pass "skip-reason/tool-missing ($r)"
    else
        record_fail "skip-reason/tool-missing" "got '$r'"
    fi
}

test_skip_reason_operator_pattern() {
    local r; r="$(GC_MPR_GATE_SKIP_PATTERNS="frobnicate" _gate_skip_reason "g" "test" "sh /tmp/frobnicate.sh")"
    if [[ "$r" == skip-pattern:frobnicate ]]; then
        record_pass "skip-reason/operator-pattern ($r)"
    else
        record_fail "skip-reason/operator-pattern" "got '$r'"
    fi
}

test_skip_reason_runnable_empty() {
    # `sh` is present, no network match, no skip pattern → empty (should run).
    local r; r="$(_gate_skip_reason "g_ok" "test" "sh /tmp/whatever.sh")"
    if [[ -z "$r" ]]; then
        record_pass "skip-reason/runnable-empty (sh gate not skipped)"
    else
        record_fail "skip-reason/runnable-empty" "expected empty, got '$r'"
    fi
}

test_skip_reason_unexpanded_matrix() {
    # gm-azd0go Finding D (gascity#6100 third probe): a workflow `run:` step
    # lifted verbatim from CI YAML keeps its literal "${{ matrix.shard }}" —
    # we never run it through Actions' own templating — so it fails on EVERY
    # tree it's run against. Reproduces the exact command shape that made
    # workflow-12 the entire fail_set on an otherwise-clean fixup.
    local r
    r="$(_gate_skip_reason "workflow-12" "workflow" 'make test-cover-cmdgc-shard CMD_GC_COVER_SHARD=${{ matrix.shard }} CMD_GC_COVER_TOTAL=6')"
    if [[ "$r" == 'unexpanded-matrix:${{ matrix.shard }}' ]]; then
        record_pass "skip-reason/unexpanded-matrix ($r)"
    else
        record_fail "skip-reason/unexpanded-matrix" "got '$r'"
    fi
}

# ===========================================================================
# Layer 1c — golangci-lint toolchain isolation (gm-azd0go Ask 2, mayor
# redirect): _golangci_lint_pinned_version, _golangci_lint_toolchain_gopath,
# _gate_toolchain_env, _gate_log_toolchain_used. Every test pins
# MPR_WORK_ROOT to its own throwaway dir, so _mpr_toolchain_root (and thus
# every GOPATH these functions compute) never touches the real /var/tmp.
# ===========================================================================

# write_fake_golangci_lint <path> <version_output> — an executable shim whose
# `version` subcommand echoes the given text (stands in for golangci-lint's
# own `golangci-lint version` output well enough for a substring match).
write_fake_golangci_lint() {
    local p="$1" out="$2"
    printf '#!/bin/sh\nif [ "$1" = version ]; then echo "%s"; fi\n' "$out" > "$p"
    chmod +x "$p"
}

test_golangci_lint_pinned_version_extracts_pin() {
    local d; d="$(new_dir)"
    write_makefile "$d" test
    printf 'GOLANGCI_LINT_VERSION := 2.12.0\n' >> "$d/Makefile"
    local v; v="$(_golangci_lint_pinned_version "$d")"
    if [[ "$v" == "2.12.0" ]]; then
        record_pass "pinned-version/extracts-pin ($v)"
    else
        record_fail "pinned-version/extracts-pin" "got '$v'"
    fi
    rm -rf "$d"
}

test_golangci_lint_pinned_version_empty_without_pin() {
    local d; d="$(new_dir)"
    write_makefile "$d" test
    local v; v="$(_golangci_lint_pinned_version "$d")"
    if [[ -z "$v" ]]; then
        record_pass "pinned-version/empty-without-pin"
    else
        record_fail "pinned-version/empty-without-pin" "got '$v'"
    fi
    rm -rf "$d"
}

test_golangci_lint_toolchain_gopath_isolated_by_pin() {
    local d; d="$(new_dir)"
    local g1 g2 g1again
    g1="$(MPR_WORK_ROOT="$d" _golangci_lint_toolchain_gopath "2.12.0")"
    g2="$(MPR_WORK_ROOT="$d" _golangci_lint_toolchain_gopath "2.13.2")"
    g1again="$(MPR_WORK_ROOT="$d" _golangci_lint_toolchain_gopath "2.12.0")"
    if [[ "$g1" != "$g2" && "$g1" == "$g1again" \
        && "$g1" == "$d/mpr-toolchains/golangci-lint-2.12.0/gopath" ]]; then
        record_pass "toolchain-gopath/isolated-by-pin-deterministic"
    else
        record_fail "toolchain-gopath/isolated-by-pin-deterministic" "g1='$g1' g2='$g2' g1again='$g1again'"
    fi
    rm -rf "$d"
}

test_gate_toolchain_env_noop_when_unpinned_and_no_cache_dir() {
    local d; d="$(new_dir)"
    write_makefile "$d" test
    local out; out="$(MPR_WORK_ROOT="$d" _gate_toolchain_env "$d" "")"
    if [[ -z "$out" ]]; then
        record_pass "toolchain-env/noop-when-unpinned-no-cache-dir"
    else
        record_fail "toolchain-env/noop-when-unpinned-no-cache-dir" "got '$out'"
    fi
    rm -rf "$d"
}

test_gate_toolchain_env_cache_dir_only_when_unpinned() {
    local d cache; d="$(new_dir)"; cache="$d/lint-cache"
    write_makefile "$d" test
    local out; out="$(MPR_WORK_ROOT="$d" _gate_toolchain_env "$d" "$cache")"
    if [[ "$out" == "GOLANGCI_LINT_CACHE=$cache" && -d "$cache" ]]; then
        record_pass "toolchain-env/cache-dir-only-when-unpinned (mkdir'd too)"
    else
        record_fail "toolchain-env/cache-dir-only-when-unpinned" "out='$out'"
    fi
    rm -rf "$d"
}

test_gate_toolchain_env_pinned_sets_gopath_modcache_gocache_and_cache() {
    local d cache; d="$(new_dir)"; cache="$d/lint-cache"
    write_makefile "$d" test
    printf 'GOLANGCI_LINT_VERSION := 2.12.0\n' >> "$d/Makefile"
    local out; out="$(MPR_WORK_ROOT="$d" _gate_toolchain_env "$d" "$cache")"
    local want_gopath="$d/mpr-toolchains/golangci-lint-2.12.0/gopath"
    if [[ "$out" == *"GOPATH=$want_gopath"* && "$out" == *" GOMODCACHE="* && "$out" == *" GOCACHE="* \
        && "$out" == *"GOLANGCI_LINT_CACHE=$cache"* && -d "$want_gopath" && -d "$cache" ]]; then
        record_pass "toolchain-env/pinned-sets-gopath-modcache-gocache-and-cache"
    else
        record_fail "toolchain-env/pinned-sets-gopath-modcache-gocache-and-cache" "out='$out'"
    fi
    rm -rf "$d"
}

test_gate_toolchain_env_isolates_different_pins() {
    local d1 d2 root
    d1="$(new_dir)"; d2="$(new_dir)"; root="$(new_dir)"
    write_makefile "$d1" test; printf 'GOLANGCI_LINT_VERSION := 2.12.0\n' >> "$d1/Makefile"
    write_makefile "$d2" test; printf 'GOLANGCI_LINT_VERSION := 2.13.2\n' >> "$d2/Makefile"
    # Same MPR_WORK_ROOT for both -- what differs is each repo's OWN pin.
    local out1 out2
    out1="$(MPR_WORK_ROOT="$root" _gate_toolchain_env "$d1" "")"
    out2="$(MPR_WORK_ROOT="$root" _gate_toolchain_env "$d2" "")"
    if [[ "$out1" == *"golangci-lint-2.12.0/gopath"* && "$out2" == *"golangci-lint-2.13.2/gopath"* \
        && "$out1" != "$out2" ]]; then
        record_pass "toolchain-env/isolates-different-pins"
    else
        record_fail "toolchain-env/isolates-different-pins" "out1='$out1' out2='$out2'"
    fi
    rm -rf "$d1" "$d2" "$root"
}

test_gate_log_toolchain_used_noop_without_pin() {
    local d; d="$(new_dir)"
    write_makefile "$d" test
    local err; err="$(MPR_WORK_ROOT="$d" _gate_log_toolchain_used "$d" 2>&1 1>/dev/null)"
    if [[ -z "$err" ]]; then
        record_pass "toolchain-log/noop-without-pin"
    else
        record_fail "toolchain-log/noop-without-pin" "got stderr: '$err'"
    fi
    rm -rf "$d"
}

test_gate_log_toolchain_used_binary_absent() {
    local d; d="$(new_dir)"
    write_makefile "$d" test
    printf 'GOLANGCI_LINT_VERSION := 2.12.0\n' >> "$d/Makefile"
    local err; err="$(MPR_WORK_ROOT="$d" _gate_log_toolchain_used "$d" 2>&1 1>/dev/null)"
    if [[ "$err" == *'[gate] toolchain: golangci-lint pin=2.12.0'* && "$err" == *'binary not installed this run'* ]]; then
        record_pass "toolchain-log/binary-absent-reports-not-installed"
    else
        record_fail "toolchain-log/binary-absent-reports-not-installed" "got '$err'"
    fi
    rm -rf "$d"
}

test_gate_log_toolchain_used_binary_present() {
    local d gopath bin; d="$(new_dir)"
    write_makefile "$d" test
    printf 'GOLANGCI_LINT_VERSION := 2.12.0\n' >> "$d/Makefile"
    gopath="$(MPR_WORK_ROOT="$d" _golangci_lint_toolchain_gopath "2.12.0")"
    mkdir -p "$gopath/bin"
    bin="$gopath/bin/golangci-lint"
    write_fake_golangci_lint "$bin" "golangci-lint has version 2.12.0 built from ..."
    local err; err="$(MPR_WORK_ROOT="$d" _gate_log_toolchain_used "$d" 2>&1 1>/dev/null)"
    if [[ "$err" == *'[gate] toolchain: golangci-lint pin=2.12.0'* && "$err" == *"2.12.0 built from"* ]]; then
        record_pass "toolchain-log/binary-present-reports-actual-version"
    else
        record_fail "toolchain-log/binary-present-reports-actual-version" "got '$err'"
    fi
    rm -rf "$d"
}

# ===========================================================================
# Layer 2 — run_one_gate (single gate, arbitrary command)
# ===========================================================================

test_run_one_gate_pass_fail_timeout() {
    local d; d="$(new_dir)"
    local lf="$d/log"
    local s_pass s_fail s_to
    s_pass="$(run_one_gate "$d" "true" 10 "$lf")"
    s_fail="$(run_one_gate "$d" "false" 10 "$lf")"
    s_to="$(run_one_gate "$d" "sleep 5" 1 "$lf")"
    if [[ "$s_pass" == pass && "$s_fail" == fail && "$s_to" == timeout ]]; then
        record_pass "run-one-gate (pass/fail/timeout = $s_pass/$s_fail/$s_to)"
    else
        record_fail "run-one-gate" "pass=$s_pass fail=$s_fail timeout=$s_to (want pass/fail/timeout)"
    fi
    rm -rf "$d"
}

# gm-am9mg0: a gate command must never see the caller's live BEADS_*/
# GC_BEADS_SCOPE_ROOT env vars — that's how a beads-rig PR's own `go test
# ./...` fell back into the LIVE local beads workspace and corrupted its
# version marker (gm-m3n37s). Exports all five in the subshell running
# run_one_gate itself, so if run_one_gate did NOT strip them, the gate
# command would inherit them same as any other child process would.
test_run_one_gate_strips_beads_env() {
    local d; d="$(new_dir)"
    local lf="$d/log"
    local status
    status="$(
        export BEADS_DIR="/fake/live/beads" BEADS_DOLT_SERVER_PORT="1234" \
               BEADS_DOLT_SERVER_HOST="localhost" BEADS_DOLT_AUTO_START="1" \
               GC_BEADS_SCOPE_ROOT="/fake/scope"
        run_one_gate "$d" '[[ -z "${BEADS_DIR:-}" && -z "${BEADS_DOLT_SERVER_PORT:-}" && -z "${BEADS_DOLT_SERVER_HOST:-}" && -z "${BEADS_DOLT_AUTO_START:-}" && -z "${GC_BEADS_SCOPE_ROOT:-}" ]]' 10 "$lf"
    )"
    if [[ "$status" == pass ]]; then
        record_pass "run-one-gate strips BEADS_*/GC_BEADS_SCOPE_ROOT env"
    else
        record_fail "run-one-gate strips BEADS_*/GC_BEADS_SCOPE_ROOT env" "status=$status (want pass); log: $(cat "$lf" 2>/dev/null)"
    fi
    rm -rf "$d"
}

# ===========================================================================
# Layer 2a — mpr_timeout_reap / mpr_reap_tagged_descendants (gm-m55h8u: a
# grandchild must not outlive the timeout). In the style of the bug's own
# reproduction demo:
#   ( timeout --foreground 2 bash -c 'sleep 30 & wait' )  -> the sleep SURVIVES
#   ( mpr_timeout_reap      2 "" -- bash -c 'sleep 30 & wait' ) -> it is killed
# Root cause: --foreground (gm-l8u7vy) keeps CMD in the CALLER's process
# group instead of a new one, so timeout's own internal expiry can only
# signal CMD's single PID, not a group -- any grandchild CMD forks is
# invisible to it and survives. mpr_timeout_reap tag-reaps by /proc/*/environ
# instead, at any depth, without touching process groups -- so it must ALSO
# never regress gm-l8u7vy's own property (an external, group-scoped kill
# still reaches CMD). All PIDs here are captured exactly (via a pidfile a
# background job writes its own $!/$$ into) and killed/checked by that exact
# PID only, per feedback_shared_host_process_commands -- never a name/pgrep
# match, which would collide with sibling sessions on this shared host.
#
# gm-7fad27 added the case below these: the reap now fires on ANY exit, not
# just rc=124, because the real incident's CMD returned success (rc=0) after
# backgrounding its own orphans -- timeout's internal expiry never entered
# the picture at all. That test mirrors the incident shape directly instead
# of going through timeout's own expiry.
# ===========================================================================

test_bare_timeout_foreground_lets_grandchild_survive_baseline() {
    # Pins the regression baseline: a BARE `timeout --foreground` (no reap)
    # really does let an orphaned grandchild survive its own internal
    # timeout. This is coreutils' own documented behavior, not our code --
    # if a future coreutils release ever changes this, this test (not the
    # one below) is the one that should start failing.
    local pidfile; pidfile="$(mktemp "${TMPDIR:-/tmp}/gc-gate-test.orphan-pid.XXXXXX")"
    timeout --foreground 2 bash -c "sleep 30 & echo \$! > '$pidfile'; wait" 2>/dev/null
    local gc_pid; gc_pid="$(cat "$pidfile" 2>/dev/null || echo '')"
    rm -f "$pidfile"
    if [[ -z "$gc_pid" ]]; then
        record_fail "mpr-timeout-reap/baseline-captured-grandchild-pid" "pidfile empty"
        return
    fi
    if kill -0 "$gc_pid" 2>/dev/null; then
        record_pass "mpr-timeout-reap/baseline-bare-foreground-orphan-survives (pid=$gc_pid)"
        kill -KILL "$gc_pid" 2>/dev/null || true
    else
        record_fail "mpr-timeout-reap/baseline-bare-foreground-orphan-survives" "pid=$gc_pid already gone -- baseline assumption no longer holds"
    fi
}

test_mpr_timeout_reap_kills_orphaned_grandchild() {
    local pidfile; pidfile="$(mktemp "${TMPDIR:-/tmp}/gc-gate-test.reaped-pid.XXXXXX")"
    local rc=0
    mpr_timeout_reap 2 "" -- bash -c "sleep 30 & echo \$! > '$pidfile'; wait" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 124 ]]; then
        record_fail "mpr-timeout-reap/returns-124-on-timeout" "rc=$rc"
    else
        record_pass "mpr-timeout-reap/returns-124-on-timeout"
    fi
    local gc_pid; gc_pid="$(cat "$pidfile" 2>/dev/null || echo '')"
    rm -f "$pidfile"
    if [[ -z "$gc_pid" ]]; then
        record_fail "mpr-timeout-reap/captured-grandchild-pid" "pidfile empty"
        return
    fi
    if kill -0 "$gc_pid" 2>/dev/null; then
        record_fail "mpr-timeout-reap/grandchild-does-not-outlive-timeout" "pid=$gc_pid still alive"
        kill -KILL "$gc_pid" 2>/dev/null || true
    else
        record_pass "mpr-timeout-reap/grandchild-does-not-outlive-timeout (pid=$gc_pid reaped)"
    fi
}

test_mpr_timeout_reap_reaps_on_success_not_just_timeout() {
    # gm-7fad27 incident shape, reproduced directly: CMD backgrounds a
    # grandchild of its own and then returns SUCCESS well inside its timeout
    # budget -- timeout's internal expiry never fires, rc is 0, not 124.
    # Before this bead, mpr_reap_tagged_descendants only ran on rc==124, so
    # this exact shape sailed straight through unreaped; the real incident's
    # review step backgrounded 8 busy-loops this same way and exited clean.
    local pidfile; pidfile="$(mktemp "${TMPDIR:-/tmp}/gc-gate-test.success-orphan-pid.XXXXXX")"
    local rc=0
    mpr_timeout_reap 30 "" -- bash -c "sleep 20 & echo \$! > '$pidfile'; exit 0" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        record_fail "mpr-timeout-reap/success-path-returns-0" "rc=$rc"
    else
        record_pass "mpr-timeout-reap/success-path-returns-0"
    fi
    local gc_pid; gc_pid="$(cat "$pidfile" 2>/dev/null || echo '')"
    rm -f "$pidfile"
    if [[ -z "$gc_pid" ]]; then
        record_fail "mpr-timeout-reap/success-path-captured-grandchild-pid" "pidfile empty"
        return
    fi
    if kill -0 "$gc_pid" 2>/dev/null; then
        record_fail "mpr-timeout-reap/success-path-grandchild-does-not-outlive-step" "pid=$gc_pid still alive after CMD returned rc=0"
        kill -KILL "$gc_pid" 2>/dev/null || true
    else
        record_pass "mpr-timeout-reap/success-path-grandchild-does-not-outlive-step (pid=$gc_pid reaped)"
    fi
}

test_mpr_reap_tagged_descendants_escalates_to_sigkill_when_term_ignored() {
    # Unit-tests the escalation branch directly (bypassing mpr_timeout_reap /
    # timeout entirely): a process that traps SIGTERM to a no-op must still
    # die to mpr_reap_tagged_descendants' own follow-up SIGKILL, not linger.
    #
    # MPR_KILL_TAG must be threaded in via a real `env`/exec boundary, not a
    # bash `export` builtin mutating an already-running process's in-memory
    # environment: /proc/PID/environ reflects the environment as of that
    # process's LAST execve() only -- a setenv()/putenv() done afterward
    # (which is all `export` does to an already-running shell) typically
    # reallocates the environ block on the heap and is invisible to it. This
    # bit a first version of this test: the target process's tag was never
    # visible to mpr_reap_tagged_descendants' /proc scan, so it was never
    # found, never signaled, and its `while` loop ran forever, hanging the
    # whole suite. `env VAR=val CMD` avoids this the same way
    # mpr_timeout_reap itself does: VAR is already present at CMD's own
    # execve(), not added after the fact.
    local tag="mpr_kt_esctest_$$_${RANDOM}${RANDOM}"
    local pidfile; pidfile="$(mktemp "${TMPDIR:-/tmp}/gc-gate-test.ignore-term-pid.XXXXXX")"
    env MPR_KILL_TAG="$tag" bash -c 'trap "" TERM; echo $$ > "$1"; while :; do sleep 1; done' _ "$pidfile" &
    local tries=0
    while [[ ! -s "$pidfile" ]] && (( tries < 50 )); do sleep 0.1; tries=$((tries + 1)); done
    local target_pid; target_pid="$(cat "$pidfile" 2>/dev/null || echo '')"
    rm -f "$pidfile"
    if [[ -z "$target_pid" ]] || ! kill -0 "$target_pid" 2>/dev/null; then
        record_fail "mpr-reap/escalation-target-spawned" "pidfile='$target_pid'"
        return
    fi
    mpr_reap_tagged_descendants "$tag" 2>/dev/null
    if kill -0 "$target_pid" 2>/dev/null; then
        record_fail "mpr-reap/escalates-to-sigkill-when-term-ignored" "pid=$target_pid still alive after reap"
        kill -KILL "$target_pid" 2>/dev/null || true
    else
        record_pass "mpr-reap/escalates-to-sigkill-when-term-ignored (pid=$target_pid)"
    fi
}

test_mpr_timeout_reap_preserves_gm_l8u7vy_process_group() {
    # gm-l8u7vy non-regression: mpr_timeout_reap must keep CMD in the SAME
    # process group as the caller, exactly like a bare `timeout --foreground`
    # would -- so an EXTERNAL order-level group-kill still reaches it. If a
    # future change wraps this call in setsid/job-control backgrounding "to
    # simplify the reap," this is what catches it before it ships.
    local d; d="$(new_dir)"
    local pgid_file="$d/pgid"
    local our_pgid child_pgid
    our_pgid="$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')"
    mpr_timeout_reap 5 "" -- bash -c "ps -o pgid= -p \$\$ 2>/dev/null | tr -d ' ' > '$pgid_file'"
    child_pgid="$(cat "$pgid_file" 2>/dev/null || echo '')"
    if [[ -n "$our_pgid" && "$child_pgid" == "$our_pgid" ]]; then
        record_pass "mpr-timeout-reap/preserves-process-group (pgid=$our_pgid)"
    else
        record_fail "mpr-timeout-reap/preserves-process-group" "our_pgid=$our_pgid child_pgid=$child_pgid (want equal)"
    fi
    rm -rf "$d"
}

# ===========================================================================
# Layer 2b — run_gates_locally (override discover_repo_gates from here on)
# ===========================================================================

# write_gate_script <dir> <name> <body...> — make an executable-ish sh script;
# the gate command is "sh <abspath>" (so the tool is always `sh`, present).
gate_cmd() {
    local d="$1" name="$2"; shift 2
    local p="$d/$name.sh"
    { printf '#!/bin/sh\n'; printf '%s\n' "$@"; } > "$p"
    printf 'sh %s' "$p"
}

test_run_gates_complete_failure_set() {
    # THE core requirement: capture the COMPLETE failure set, not first-fail.
    local d out; d="$(new_dir)"; out="$d/out"
    local c_lint c_test c_vet
    c_lint="$(gate_cmd "$d" lint 'echo LINT_BROKEN' 'exit 1')"
    c_test="$(gate_cmd "$d" test 'echo TEST_OK' 'exit 0')"
    c_vet="$(gate_cmd "$d" vet 'echo VET_BROKEN' 'exit 1')"
    discover_repo_gates() {
        printf 'g_lint\tlint\t%s\n' "$c_lint"
        printf 'g_test\ttest\t%s\n' "$c_test"
        printf 'g_vet\tvet\t%s\n'  "$c_vet"
    }

    local rc=0
    run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?

    local fs failed passed
    fs="$(jq -r '.fail_set | sort | join(",")' "$out/gate-summary.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$out/gate-summary.json" 2>/dev/null)"
    passed="$(jq -r '.passed' "$out/gate-summary.json" 2>/dev/null)"

    # COMPLETE set = both failing gates present (not just the first), the
    # passing one excluded, non-zero return, and both failures captured in
    # fail-set.txt with their output.
    if [[ "$rc" -ne 0 && "$fs" == "g_lint,g_vet" && "$failed" == "2" && "$passed" == "1" ]] \
       && grep -q LINT_BROKEN "$out/fail-set.txt" && grep -q VET_BROKEN "$out/fail-set.txt"; then
        record_pass "run-gates/complete-failure-set (both g_lint+g_vet captured, g_test passed, rc=$rc)"
    else
        record_fail "run-gates/complete-failure-set" "rc=$rc fail_set='$fs' failed=$failed passed=$passed"
    fi
    rm -rf "$d"
}

test_run_gates_skip_logged_not_passed() {
    # A network/secret-suspected gate is SKIPPED + recorded with its reason —
    # never silently treated as passed (no silent caps). Run still returns 0
    # (no real failures), but the skip is visible in the artifacts.
    local d out; d="$(new_dir)"; out="$d/out"
    local c_ok c_deploy
    c_ok="$(gate_cmd "$d" ok 'exit 0')"
    c_deploy="$(gate_cmd "$d" deploy 'exit 0')"   # name carries 'deploy'
    discover_repo_gates() {
        printf 'g_ok\ttest\t%s\n' "$c_ok"
        printf 'g_deploy\tbuild\t%s\n' "$c_deploy"
    }
    local rc=0
    run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?

    local skipped reason notpassed
    skipped="$(jq -r '.skipped' "$out/gate-summary.json" 2>/dev/null)"
    reason="$(jq -r '.[] | select(.name=="g_deploy") | .reason' "$out/gate-results.json" 2>/dev/null)"
    # The skipped gate must NOT appear in the fail_set and must NOT be counted passed.
    notpassed="$(jq -r '[.[] | select(.name=="g_deploy" and .status=="pass")] | length' "$out/gate-results.json" 2>/dev/null)"

    if [[ "$rc" -eq 0 && "$skipped" == "1" && "$reason" == needs-secrets-or-network:* && "$notpassed" == "0" ]]; then
        record_pass "run-gates/skip-logged-not-passed (g_deploy skipped: $reason)"
    else
        record_fail "run-gates/skip-logged-not-passed" "rc=$rc skipped=$skipped reason='$reason' notpassed=$notpassed"
    fi
    rm -rf "$d"
}

test_run_gates_unexpanded_matrix_skipped_not_failed() {
    # gm-azd0go Finding D regression: reproduces the #6100 third-probe shape
    # (workflow-12/workflow-18 were the ENTIRE fail_set on an otherwise-clean
    # fixup) — a workflow gate whose command still carries a literal
    # "${{ matrix.shard }}" must be skipped (visible, reasoned), never run
    # and counted as a failure.
    local d out; d="$(new_dir)"; out="$d/out"
    discover_repo_gates() {
        printf 'workflow-12\tworkflow\tmake test-cover-cmdgc-shard CMD_GC_COVER_SHARD=${{ matrix.shard }} CMD_GC_COVER_TOTAL=6\n'
    }
    local rc=0
    run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?
    local skipped reason failed
    skipped="$(jq -r '.skipped' "$out/gate-summary.json" 2>/dev/null)"
    reason="$(jq -r '.[] | select(.name=="workflow-12") | .reason' "$out/gate-results.json" 2>/dev/null)"
    failed="$(jq -r '.failed' "$out/gate-summary.json" 2>/dev/null)"
    if [[ "$rc" -eq 0 && "$skipped" == "1" && "$reason" == unexpanded-matrix:* && "$failed" == "0" ]]; then
        record_pass "run-gates/unexpanded-matrix-skipped-not-failed (reason=$reason)"
    else
        record_fail "run-gates/unexpanded-matrix-skipped-not-failed" "rc=$rc skipped=$skipped reason='$reason' failed=$failed"
    fi
    rm -rf "$d"
}

test_run_gates_per_gate_timeout() {
    # Non-test class: governed by GC_MPR_GATE_PER_TIMEOUT.
    local d out; d="$(new_dir)"; out="$d/out"
    local c_slow
    c_slow="$(gate_cmd "$d" slow 'sleep 5')"
    discover_repo_gates() { printf 'g_slow\tbuild\t%s\n' "$c_slow"; }
    local rc=0
    GC_MPR_GATE_PER_TIMEOUT=1 run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?
    local timed_out fs
    timed_out="$(jq -r '.timed_out' "$out/gate-summary.json" 2>/dev/null)"
    fs="$(jq -r '.fail_set | join(",")' "$out/gate-summary.json" 2>/dev/null)"
    if [[ "$rc" -ne 0 && "$timed_out" == "1" && "$fs" == "g_slow" ]]; then
        record_pass "run-gates/per-gate-timeout (g_slow timed out, rc=$rc)"
    else
        record_fail "run-gates/per-gate-timeout" "rc=$rc timed_out=$timed_out fail_set='$fs'"
    fi
    rm -rf "$d"
}

# gm-azd0go Ask 3: class=="test" gates must NOT share the fast-signal classes'
# budget — they get their own, larger, GC_MPR_GATE_TEST_TIMEOUT instead. Two
# tests, each pinning ONE of the two timeout vars small to prove the routing
# actually depends on class, not just on whichever var happens to be set.
test_run_gates_test_class_ignores_per_timeout() {
    local d out; d="$(new_dir)"; out="$d/out"
    local c_ok
    c_ok="$(gate_cmd "$d" ok 'sleep 2')"
    discover_repo_gates() { printf 'g_slow2s\ttest\t%s\n' "$c_ok"; }
    local rc=0
    GC_MPR_GATE_PER_TIMEOUT=1 run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?
    local timed_out
    timed_out="$(jq -r '.timed_out' "$out/gate-summary.json" 2>/dev/null)"
    if [[ "$rc" -eq 0 && "$timed_out" == "0" ]]; then
        record_pass "run-gates/test-class-ignores-per-timeout (2s sleep survives GC_MPR_GATE_PER_TIMEOUT=1)"
    else
        record_fail "run-gates/test-class-ignores-per-timeout" "rc=$rc timed_out=$timed_out"
    fi
    rm -rf "$d"
}

test_run_gates_test_class_uses_test_timeout() {
    local d out; d="$(new_dir)"; out="$d/out"
    local c_slow
    c_slow="$(gate_cmd "$d" slow 'sleep 5')"
    discover_repo_gates() { printf 'g_slow\ttest\t%s\n' "$c_slow"; }
    local rc=0
    GC_MPR_GATE_TEST_TIMEOUT=1 run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?
    local timed_out fs
    timed_out="$(jq -r '.timed_out' "$out/gate-summary.json" 2>/dev/null)"
    fs="$(jq -r '.fail_set | join(",")' "$out/gate-summary.json" 2>/dev/null)"
    if [[ "$rc" -ne 0 && "$timed_out" == "1" && "$fs" == "g_slow" ]]; then
        record_pass "run-gates/test-class-uses-test-timeout (g_slow timed out under GC_MPR_GATE_TEST_TIMEOUT=1, rc=$rc)"
    else
        record_fail "run-gates/test-class-uses-test-timeout" "rc=$rc timed_out=$timed_out fail_set='$fs'"
    fi
    rm -rf "$d"
}

# gm-7z2cnx: same two-sided proof as the test-class pair above, but for
# class=="check" — a `make check` style aggregate that legitimately runs long
# (because it depends on the repo's test target) must survive a tight
# GC_MPR_GATE_PER_TIMEOUT, and a genuinely-hung one must still be caught by
# GC_MPR_GATE_TEST_TIMEOUT rather than running forever.
test_run_gates_check_class_ignores_per_timeout() {
    local d out; d="$(new_dir)"; out="$d/out"
    local c_ok
    c_ok="$(gate_cmd "$d" ok 'sleep 2')"
    discover_repo_gates() { printf 'g_slow2s\tcheck\t%s\n' "$c_ok"; }
    local rc=0
    GC_MPR_GATE_PER_TIMEOUT=1 run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?
    local timed_out
    timed_out="$(jq -r '.timed_out' "$out/gate-summary.json" 2>/dev/null)"
    if [[ "$rc" -eq 0 && "$timed_out" == "0" ]]; then
        record_pass "run-gates/check-class-ignores-per-timeout (2s sleep survives GC_MPR_GATE_PER_TIMEOUT=1)"
    else
        record_fail "run-gates/check-class-ignores-per-timeout" "rc=$rc timed_out=$timed_out"
    fi
    rm -rf "$d"
}

test_run_gates_check_class_uses_test_timeout() {
    local d out; d="$(new_dir)"; out="$d/out"
    local c_slow
    c_slow="$(gate_cmd "$d" slow 'sleep 5')"
    discover_repo_gates() { printf 'g_slow\tcheck\t%s\n' "$c_slow"; }
    local rc=0
    GC_MPR_GATE_TEST_TIMEOUT=1 run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?
    local timed_out fs
    timed_out="$(jq -r '.timed_out' "$out/gate-summary.json" 2>/dev/null)"
    fs="$(jq -r '.fail_set | join(",")' "$out/gate-summary.json" 2>/dev/null)"
    if [[ "$rc" -ne 0 && "$timed_out" == "1" && "$fs" == "g_slow" ]]; then
        record_pass "run-gates/check-class-uses-test-timeout (g_slow timed out under GC_MPR_GATE_TEST_TIMEOUT=1, rc=$rc)"
    else
        record_fail "run-gates/check-class-uses-test-timeout" "rc=$rc timed_out=$timed_out fail_set='$fs'"
    fi
    rm -rf "$d"
}

test_gate_timeout_for_class_routing() {
    local t_test t_other
    t_test="$(GC_MPR_GATE_TEST_TIMEOUT=999 GC_MPR_GATE_PER_TIMEOUT=111 _gate_timeout_for_class test)"
    t_other="$(GC_MPR_GATE_TEST_TIMEOUT=999 GC_MPR_GATE_PER_TIMEOUT=111 _gate_timeout_for_class build)"
    if [[ "$t_test" == "999" && "$t_other" == "111" ]]; then
        record_pass "gate-timeout-for-class/routes-by-class (test=$t_test other=$t_other)"
    else
        record_fail "gate-timeout-for-class/routes-by-class" "test=$t_test other=$t_other"
    fi
}

# gm-7z2cnx: class=="check" (the Makefile `check:` aggregate, e.g. gascity's
# `make check` which depends on `test`) must route to the test-sized budget
# just like class=="test" — a flat 300s cap guarantees a timeout on any repo
# whose check aggregate is at least as expensive as its test target.
test_gate_timeout_for_class_check_routes_like_test() {
    local t_check
    t_check="$(GC_MPR_GATE_TEST_TIMEOUT=999 GC_MPR_GATE_PER_TIMEOUT=111 _gate_timeout_for_class check)"
    if [[ "$t_check" == "999" ]]; then
        record_pass "gate-timeout-for-class/check-routes-like-test (check=$t_check)"
    else
        record_fail "gate-timeout-for-class/check-routes-like-test" "check=$t_check (want 999)"
    fi
}

test_run_gates_no_gates_runnable_false() {
    # No discovered gates → runnable=false, rc=0. The loop uses runnable=false to
    # fall back to verifier-only judgement.
    local d out; d="$(new_dir)"; out="$d/out"
    discover_repo_gates() { return 0; }
    local rc=0
    run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?
    local runnable discovered
    runnable="$(jq -r '.runnable' "$out/gate-summary.json" 2>/dev/null)"
    discovered="$(jq -r '.discovered' "$out/gate-summary.json" 2>/dev/null)"
    if [[ "$rc" -eq 0 && "$runnable" == "false" && "$discovered" == "0" ]]; then
        record_pass "run-gates/no-gates-runnable-false (rc=0, runnable=false)"
    else
        record_fail "run-gates/no-gates-runnable-false" "rc=$rc runnable=$runnable discovered=$discovered"
    fi
    rm -rf "$d"
}

test_run_gates_budget_exhausted_recorded() {
    # Total budget 0 → every gate is recorded skipped:budget-exhausted (NOT
    # silently dropped), summary.budget_exhausted=true, rc=0 (no failures ran).
    local d out; d="$(new_dir)"; out="$d/out"
    local c1 c2
    c1="$(gate_cmd "$d" a 'exit 0')"
    c2="$(gate_cmd "$d" b 'exit 1')"
    discover_repo_gates() {
        printf 'g_a\ttest\t%s\n' "$c1"
        printf 'g_b\ttest\t%s\n' "$c2"
    }
    local rc=0
    GC_MPR_GATE_TOTAL_BUDGET=0 run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?
    local be skipped reason_a
    be="$(jq -r '.budget_exhausted' "$out/gate-summary.json" 2>/dev/null)"
    skipped="$(jq -r '.skipped' "$out/gate-summary.json" 2>/dev/null)"
    reason_a="$(jq -r '.[] | select(.name=="g_a") | .reason' "$out/gate-results.json" 2>/dev/null)"
    if [[ "$rc" -eq 0 && "$be" == "true" && "$skipped" == "2" && "$reason_a" == budget-exhausted:* ]]; then
        record_pass "run-gates/budget-exhausted-recorded (both gates skipped+logged, not dropped)"
    else
        record_fail "run-gates/budget-exhausted-recorded" "rc=$rc budget_exhausted=$be skipped=$skipped reason_a='$reason_a'"
    fi
    rm -rf "$d"
}

# ===========================================================================
# Layer 2c — _gate_strip_leaked_node_modules (gm-houl0t)
# ===========================================================================
# These need a real git repo (check-ignore / ls-files need real git state),
# unlike every fixture above.

# init_git_repo <dir> — turn a new_dir() tmpdir into a minimal git repo, so
# _gate_strip_leaked_node_modules's check-ignore/ls-files guards have real
# git state to query. Each test makes its own first commit.
init_git_repo() {
    git init -q "$1"
    git -C "$1" config user.email t@example.invalid
    git -C "$1" config user.name  t
}

test_run_gates_strips_leaked_nested_node_modules() {
    # THE bug: an npm install nested under the repo (e.g. a dashboard SPA
    # rebuild) leaves a gitignored, untracked node_modules containing files a
    # lint-class gate would otherwise walk into and fail on. It must be gone
    # before any gate runs, and a gate that fails on its presence must pass.
    local d out; d="$(new_dir)"
    init_git_repo "$d"
    echo "node_modules/" > "$d/.gitignore"
    git -C "$d" add .gitignore
    git -C "$d" commit -q -m base
    local leaked="$d/web/node_modules/flatted/golang/pkg/flatted/flatted.go"
    mkdir -p "$(dirname "$leaked")"
    echo "package flatted" > "$leaked"
    out="$d/out"

    local c_lint
    c_lint="$(gate_cmd "$d" lint "test -e '$leaked' && echo LEAKED_GO_FILE_SEEN && exit 1" 'exit 0')"
    discover_repo_gates() {
        printf 'g_lint\tlint\t%s\n' "$c_lint"
    }
    local rc=0
    run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?

    local passed
    passed="$(jq -r '.passed' "$out/gate-summary.json" 2>/dev/null)"
    if [[ "$rc" -eq 0 && "$passed" == "1" && ! -e "$d/web/node_modules" ]]; then
        record_pass "run-gates/strips-leaked-nested-node-modules (removed before gates ran, lint gate passed)"
    else
        record_fail "run-gates/strips-leaked-nested-node-modules" "rc=$rc passed=$passed still_present=$([[ -e "$d/web/node_modules" ]] && echo true || echo false)"
    fi
    rm -rf "$d"
}

test_run_gates_strip_node_modules_spares_repo_root() {
    # repo_dir/node_modules ITSELF (mindepth 1) must never be touched, even
    # though it is just as gitignored+untracked as the nested case above — a
    # root npm-native gate (npm-lint/npm-build/npm-test) can depend on it
    # already being installed. Only NESTED node_modules are the leak this
    # fixes; the repo's own top-level one is never the problem.
    local d out; d="$(new_dir)"
    init_git_repo "$d"
    echo "node_modules/" > "$d/.gitignore"
    git -C "$d" add .gitignore
    git -C "$d" commit -q -m base
    local root_pkg="$d/node_modules/somepkg/index.js"
    mkdir -p "$(dirname "$root_pkg")"
    echo "console.log(1)" > "$root_pkg"
    out="$d/out"

    local c_ok
    c_ok="$(gate_cmd "$d" ok 'exit 0')"
    discover_repo_gates() {
        printf 'g_ok\ttest\t%s\n' "$c_ok"
    }
    local rc=0
    run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?

    if [[ "$rc" -eq 0 && -e "$root_pkg" ]]; then
        record_pass "run-gates/strip-node-modules-spares-repo-root (depth-1 node_modules untouched)"
    else
        record_fail "run-gates/strip-node-modules-spares-repo-root" "rc=$rc root_pkg_survived=$([[ -e "$root_pkg" ]] && echo true || echo false)"
    fi
    rm -rf "$d"
}

test_run_gates_strip_node_modules_spares_tracked_content() {
    # A nested node_modules that is gitignored by pattern but carries
    # force-added, COMMITTED content underneath (a deliberate, if unusual,
    # repo choice) must be spared — check-ignore alone says "delete me", but
    # the ls-files guard vetoes it. Proves the two guards are independently
    # load-bearing, not redundant.
    local d out; d="$(new_dir)"
    init_git_repo "$d"
    echo "node_modules/" > "$d/.gitignore"
    git -C "$d" add .gitignore
    git -C "$d" commit -q -m base
    local kept="$d/web/node_modules/vendored/keep.js"
    mkdir -p "$(dirname "$kept")"
    echo "intentionally committed" > "$kept"
    git -C "$d" add -f "$kept"
    git -C "$d" commit -q -m "force-add tracked nested node_modules despite gitignore"
    out="$d/out"

    local c_ok
    c_ok="$(gate_cmd "$d" ok 'exit 0')"
    discover_repo_gates() {
        printf 'g_ok\ttest\t%s\n' "$c_ok"
    }
    local rc=0
    run_gates_locally "$d" "$out" >/dev/null 2>&1 || rc=$?

    if [[ "$rc" -eq 0 && -e "$kept" ]]; then
        record_pass "run-gates/strip-node-modules-spares-tracked-content (tracked nested node_modules untouched)"
    else
        record_fail "run-gates/strip-node-modules-spares-tracked-content" "rc=$rc tracked_survived=$([[ -e "$kept" ]] && echo true || echo false)"
    fi
    rm -rf "$d"
}

# ---------------------------------------------------------------------------
run_all() {
    # Real-discovery tests FIRST (before any override of discover_repo_gates).
    test_discover_makefile_safe_targets
    test_discover_makefile_order_cheap_first
    test_discover_makefile_prefers_affected_target
    test_discover_makefile_prefer_affected_off_forces_full_target
    test_discover_makefile_no_affected_keeps_full_target
    test_discover_native_go
    test_discover_precommit
    test_discover_empty_repo
    test_discover_dedup_by_command
    test_discover_workflow_yml_only_failglob

    test_skip_reason_network
    test_skip_reason_tool_missing
    test_skip_reason_operator_pattern
    test_skip_reason_runnable_empty
    test_skip_reason_unexpanded_matrix

    test_golangci_lint_pinned_version_extracts_pin
    test_golangci_lint_pinned_version_empty_without_pin
    test_golangci_lint_toolchain_gopath_isolated_by_pin
    test_gate_toolchain_env_noop_when_unpinned_and_no_cache_dir
    test_gate_toolchain_env_cache_dir_only_when_unpinned
    test_gate_toolchain_env_pinned_sets_gopath_modcache_gocache_and_cache
    test_gate_toolchain_env_isolates_different_pins
    test_gate_log_toolchain_used_noop_without_pin
    test_gate_log_toolchain_used_binary_absent
    test_gate_log_toolchain_used_binary_present

    test_run_one_gate_pass_fail_timeout
    test_run_one_gate_strips_beads_env
    test_gate_timeout_for_class_routing
    test_gate_timeout_for_class_check_routes_like_test

    test_bare_timeout_foreground_lets_grandchild_survive_baseline
    test_mpr_timeout_reap_kills_orphaned_grandchild
    test_mpr_timeout_reap_reaps_on_success_not_just_timeout
    test_mpr_reap_tagged_descendants_escalates_to_sigkill_when_term_ignored
    test_mpr_timeout_reap_preserves_gm_l8u7vy_process_group

    # Override tests (these REDEFINE discover_repo_gates).
    test_run_gates_complete_failure_set
    test_run_gates_skip_logged_not_passed
    test_run_gates_unexpanded_matrix_skipped_not_failed
    test_run_gates_per_gate_timeout
    test_run_gates_test_class_ignores_per_timeout
    test_run_gates_test_class_uses_test_timeout
    test_run_gates_check_class_ignores_per_timeout
    test_run_gates_check_class_uses_test_timeout
    test_run_gates_no_gates_runnable_false
    test_run_gates_budget_exhausted_recorded

    test_run_gates_strips_leaked_nested_node_modules
    test_run_gates_strip_node_modules_spares_repo_root
    test_run_gates_strip_node_modules_spares_tracked_content
}

run_all
echo
echo "gate-discovery tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
