#!/usr/bin/env bash
#
# test-work-root.sh — mpr_work_root + mpr_sweep_stale_work_dirs
# (bead gm-jfqqz / gm-wisp-y2laps). The throwaway full clones (stack rebase,
# conflict rebase, fix-merge executor) must default to a NON-tmpfs partition so
# a full /tmp can't reap a build mid-flight, honor MPR_WORK_ROOT, and a sweep
# must reap stale gc-maintainer-* clone dirs left by killed runs (a SIGKILL
# can't be trapped, so cleanup-after must be a sweep, not an EXIT trap).
#
# No network, no gh, no models. Pure shell against the two sliced functions.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# Both functions sliced together: mpr_work_root calls mpr_sweep_stale_work_dirs.
SLICE="$(awk '/^mpr_work_root\(\) \{/,/^\}$/' "$RUN_PR"; \
         awk '/^mpr_sweep_stale_work_dirs\(\) \{/,/^\}$/' "$RUN_PR")"

test_default_is_non_tmpfs() {
    # Default (no MPR_WORK_ROOT): prefer /var/tmp (disk) over the tmpfs /tmp.
    # _MPR_WORK_SWEPT=1 neutralizes the lazy sweep so the test never touches
    # real /var/tmp contents.
    local got
    got="$( unset MPR_WORK_ROOT TMPDIR; _MPR_WORK_SWEPT=1; eval "$SLICE"; mpr_work_root )"
    if [[ -d /var/tmp && -w /var/tmp ]]; then
        [[ "$got" == "/var/tmp" ]] \
            && record_pass "mpr_work_root: defaults to /var/tmp (non-tmpfs), not \$TMPDIR/tmp" \
            || record_fail "mpr_work_root default" "expected /var/tmp, got '$got'"
    else
        record_pass "mpr_work_root: /var/tmp unavailable here — default assertion skipped"
    fi
}

test_honors_override() {
    local d; d="$(mpr_test_tmpdir)"
    local got
    got="$( export MPR_WORK_ROOT="$d"; _MPR_WORK_SWEPT=1; eval "$SLICE"; mpr_work_root )"
    [[ "$got" == "$d" ]] \
        && record_pass "mpr_work_root: honors MPR_WORK_ROOT override" \
        || record_fail "mpr_work_root override" "expected '$d', got '$got'"
    rm -rf "$d"
}

test_sweep_reaps_only_stale_maintainer_dirs() {
    local root; root="$(mpr_test_tmpdir)"
    mkdir -p "$root/gc-maintainer-fix.111.AAA" \
             "$root/gc-maintainer-rebase.222.BBB" \
             "$root/gc-maintainer-rebase-conflict.333.CCC" \
             "$root/gc-maintainer-fix.fresh.DDD" \
             "$root/unrelated.EEE"
    # Age the three "stale" dirs well past the TTL; leave the others fresh.
    touch -d '2 days ago' \
        "$root/gc-maintainer-fix.111.AAA" \
        "$root/gc-maintainer-rebase.222.BBB" \
        "$root/gc-maintainer-rebase-conflict.333.CCC" 2>/dev/null \
      || touch -t 202001010000 \
        "$root/gc-maintainer-fix.111.AAA" \
        "$root/gc-maintainer-rebase.222.BBB" \
        "$root/gc-maintainer-rebase-conflict.333.CCC"

    ( eval "$SLICE"; GC_MPR_WORK_TTL_MIN=60 mpr_sweep_stale_work_dirs "$root" ) >/dev/null 2>&1

    local ok=1
    [[ -d "$root/gc-maintainer-fix.111.AAA" ]]              && ok=0   # stale -> must be gone
    [[ -d "$root/gc-maintainer-rebase.222.BBB" ]]           && ok=0   # stale -> gone
    [[ -d "$root/gc-maintainer-rebase-conflict.333.CCC" ]]  && ok=0   # stale -> gone
    [[ -d "$root/gc-maintainer-fix.fresh.DDD" ]]            || ok=0   # fresh -> kept
    [[ -d "$root/unrelated.EEE" ]]                          || ok=0   # non-matching -> kept
    [[ $ok -eq 1 ]] \
        && record_pass "mpr_sweep_stale_work_dirs: reaps only stale gc-maintainer-* dirs, keeps fresh + unrelated" \
        || record_fail "sweep" "fix.111=$([[ -d $root/gc-maintainer-fix.111.AAA ]]&&echo present||echo gone) fresh=$([[ -d $root/gc-maintainer-fix.fresh.DDD ]]&&echo present||echo gone) unrelated=$([[ -d $root/unrelated.EEE ]]&&echo present||echo gone)"
    rm -rf "$root"
}

test_sweep_runs_once_per_process() {
    # The guard makes the sweep a no-op on the second call in the same process.
    local root; root="$(mpr_test_tmpdir)"
    mkdir -p "$root/gc-maintainer-fix.late.XXX"
    touch -d '2 days ago' "$root/gc-maintainer-fix.late.XXX" 2>/dev/null \
      || touch -t 202001010000 "$root/gc-maintainer-fix.late.XXX"
    ( eval "$SLICE"
      GC_MPR_WORK_TTL_MIN=60 mpr_sweep_stale_work_dirs "$root"   # first: real sweep
      # A dir created/aged after the first sweep should survive the second call
      mkdir -p "$root/gc-maintainer-fix.after.YYY"
      touch -d '2 days ago' "$root/gc-maintainer-fix.after.YYY" 2>/dev/null \
        || touch -t 202001010000 "$root/gc-maintainer-fix.after.YYY"
      GC_MPR_WORK_TTL_MIN=60 mpr_sweep_stale_work_dirs "$root"   # second: guarded no-op
    ) >/dev/null 2>&1
    [[ ! -d "$root/gc-maintainer-fix.late.XXX" && -d "$root/gc-maintainer-fix.after.YYY" ]] \
        && record_pass "mpr_sweep_stale_work_dirs: runs at most once per process (guarded)" \
        || record_fail "sweep once" "late=$([[ -d $root/gc-maintainer-fix.late.XXX ]]&&echo present||echo gone) after=$([[ -d $root/gc-maintainer-fix.after.YYY ]]&&echo present||echo gone)"
    rm -rf "$root"
}

run_all() {
    test_default_is_non_tmpfs
    test_honors_override
    test_sweep_reaps_only_stale_maintainer_dirs
    test_sweep_runs_once_per_process
}

run_all
echo
echo "work-root tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
