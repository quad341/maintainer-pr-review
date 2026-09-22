#!/usr/bin/env bash
#
# test-run-lock-orphan-reap.sh — orphan reclamation for the per-PR run lock and
# the global concurrency slots (gm-uapvs).
#
# THE DEFECT. flock(2) belongs to the open file description, not to a process,
# and run-pr's lock FD is inherited by every child (it must be — that is how
# `flock -n $fd` works at all). When run-pr is SIGKILLed (systemd-oomd, #4658)
# a surviving child keeps the PR locked, with nothing bounding how long. Every
# later run on that PR then exits 75 forever.
#
# WHAT IS ACTUALLY TESTED. The reaper's refusals matter more than its kills, so
# §A pins each precondition by building the state that must be REFUSED and
# asserting the holder is still alive afterwards. §B proves the reclaim works,
# including that it takes the whole orphan TREE. §C covers the helpers, §D the
# global slots, §E the wiring in run-pr.sh, and §F rebuilds the two tempting
# wrong implementations and shows what each destroys.
#
# Deterministic: every fixture announces itself on a FIFO, so there is no
# "sleep and hope" anywhere. Ages are forged by stamping the lock file's holder
# line, which is how the real acquirer records them.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/run-lock-lib.sh"
RUNPR="$PACK_DIR/commands/run-pr.sh"

# shellcheck source=../scripts/run-lock-lib.sh
. "$LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then record_pass "$name"
    else record_fail "$name" "got '$got', want '$want'"; fi
}
assert_true()  { if "${@:2}"; then record_pass "$1"; else record_fail "$1" "expected true"; fi; }
assert_false() { if "${@:2}"; then record_fail "$1" "expected false"; else record_pass "$1"; fi; }
assert_contains() {
    local name="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then record_pass "$name"
    else record_fail "$name" "missing '$needle' in: $haystack"; fi
}

WORK="$(mpr_test_tmpdir)"
ROOT="$WORK/artifacts"

# Kill everything we spawned even if an assertion aborts the run or the suite is
# killed mid-way. Pids go to a FILE, not an array: several fixtures are built
# inside command substitutions, and an array assignment there dies with the
# subshell — which is how an earlier version of this test leaked a `sleep`
# holder per run.
PIDFILE="$WORK/spawned.pids"
: > "$PIDFILE"
note_pid() { [[ -n "${1:-}" ]] && printf '%s\n' "$1" >> "$PIDFILE"; }
cleanup() {
    local p
    while read -r p; do [[ -n "$p" ]] && kill -KILL "$p" 2>/dev/null; done < "$PIDFILE"
    # Removes the whole shared tmp.sh root, not just $WORK: this trap is
    # installed AFTER tmp.sh's own (composed at source time, before $WORK
    # existed), so this `trap ... EXIT` replaces it outright rather than
    # chaining. Cleaning $MPR_TEST_TMPROOT here is what keeps that root from
    # being orphaned.
    rm -rf "$MPR_TEST_TMPROOT"
}
trap cleanup EXIT

OLD_STAMP="2020-01-01T00:00:00Z"   # ~forever ago: clears any max_age
NOW_STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# A pid that is definitely dead. Reused by several sections.
make_dead_pid() {
    local p
    bash -c 'exit 0' & p=$!
    wait "$p" 2>/dev/null
    kill -0 "$p" 2>/dev/null && return 1
    printf '%s\n' "$p"
}

# Spawn a process that acquires <lock> and then blocks forever, announcing its
# pid (and its grandchild's, when asked) on a FIFO. Returns "<pid> [<gcpid>]".
#
# The grandchild is a plain `sleep` that inherits the descriptor without ever
# knowing about it — the shape of a `timeout ... codex exec` under a verifier
# subshell, which is what actually survives an OOM kill in production.
spawn_holder() {
    local lock="$1" label="${2:-holder/repo#1}" want_grandchild="${3:-0}"
    local ready="$WORK/ready.$RANDOM.$$"
    mkfifo "$ready"
    bash -c '
        . "$4"
        hfd=""
        if ! mpr_acquire_run_lock "$1" hfd "$3"; then printf "FAIL\n" > "$2"; exit 1; fi
        if [[ "$5" == "1" ]]; then
            sleep 900 &
            printf "%s %s\n" "$$" "$!" > "$2"
        else
            printf "%s\n" "$$" > "$2"
        fi
        # exec, not a plain call: otherwise this shell forks `sleep` as a CHILD
        # that also inherited the lock FD, and killing the pid we just announced
        # would orphan it — still holding the lock, forever. exec keeps one
        # process on the announced pid.
        exec sleep 900
    ' _ "$lock" "$ready" "$label" "$LIB" "$want_grandchild" >/dev/null 2>&1 &
    # >/dev/null matters: spawn_holder is called from a command substitution, and
    # a long-lived child holding that pipe's write end would stop $(...) ever
    # seeing EOF — the test would hang rather than fail.
    note_pid "$!"
    local line p
    read -r line < "$ready"
    rm -f "$ready"
    # Register BOTH the holder and any grandchild for cleanup — the caller only
    # kills what it explicitly names, and a missed one holds the lock forever.
    for p in $line; do [[ "$p" == "FAIL" ]] || note_pid "$p"; done
    printf '%s\n' "$line"
}

alive() { kill -0 "$1" 2>/dev/null; }
held()  { ! flock -n "$1" -c true 2>/dev/null; }

# Wait (bounded) for a pid's cmdline to match. A fixture that rewrites its argv
# with `exec` has to publish its pid BEFORE the exec — there is no "after" — so
# a reader can catch it one instant early and see the pre-exec cmdline. Polling
# closes that window; without it this test fails intermittently.
cmdline_becomes() {
    local pid="$1" needle="$2" tries="${3:-60}"
    while (( tries-- > 0 )); do
        [[ "$(mpr_pid_cmdline "$pid")" == *"$needle"* ]] && return 0
        sleep 0.05
    done
    return 1
}

# Wait (bounded) for a pid to disappear, so "did the reap kill it" is not a race.
gone_within() {
    local pid="$1" tries="${2:-25}"
    while (( tries-- > 0 )); do
        alive "$pid" || return 0
        sleep 0.1
    done
    return 1
}

echo "== A. refusals: every precondition, proven by the holder surviving =="

# --- A1. a free lock has nothing to reclaim ---
A1="$(mpr_run_lock_path "$ROOT" o r 1)"
: > "$A1"
A1_ERR="$(mpr_reap_run_lock_orphans "$A1" 0 0 2>&1 >/dev/null)"; A1_RC=$?
assert_eq       "A1.free_refused_rc"  "$A1_RC" "1"
assert_contains "A1.free_reason"      "$A1_ERR" "not held"

# --- A2. a HEALTHY run: acquirer alive and holding. Must never be reaped. ---
A2="$(mpr_run_lock_path "$ROOT" o r 2)"
A2_PID="$(spawn_holder "$A2" "o/r#2")"
if [[ "$A2_PID" == "FAIL" || -z "$A2_PID" ]]; then
    record_fail "A2.fixture" "holder could not acquire"
else
    record_pass "A2.fixture"
    # age is irrelevant here — force it past any bound to prove the acquirer
    # check alone is what refuses.
    A2_ERR="$(MPR_RUN_LOCK_ORPHAN_MAX_AGE_S=0 mpr_reap_run_lock_orphans "$A2" 0 0 2>&1 >/dev/null)"; A2_RC=$?
    assert_eq       "A2.healthy_refused_rc" "$A2_RC" "1"
    assert_contains "A2.healthy_reason"     "$A2_ERR" "healthy in-flight run"
    assert_true     "A2.holder_survived"    alive "$A2_PID"
    assert_true     "A2.still_held"         held "$A2"
    kill -KILL "$A2_PID" 2>/dev/null
fi

# --- A3. orphaned, but too young ---
A3="$(mpr_run_lock_path "$ROOT" o r 3)"
A3_PID="$(spawn_holder "$A3" "o/r#3")"
A3_DEAD="$(make_dead_pid)"
if [[ -z "$A3_PID" || "$A3_PID" == "FAIL" || -z "$A3_DEAD" ]]; then
    record_fail "A3.fixture" "could not build the young-orphan state"
else
    record_pass "A3.fixture"
    printf '%s %s o/r#3\n' "$A3_DEAD" "$NOW_STAMP" > "$A3"
    A3_ERR="$(mpr_reap_run_lock_orphans "$A3" 5400 0 2>&1 >/dev/null)"; A3_RC=$?
    assert_eq       "A3.young_refused_rc" "$A3_RC" "1"
    assert_contains "A3.young_reason"     "$A3_ERR" "not yet"
    assert_contains "A3.young_names_bound" "$A3_ERR" "5400s"
    assert_true     "A3.holder_survived"  alive "$A3_PID"
    kill -KILL "$A3_PID" 2>/dev/null
fi

# --- A4. no recorded acquirer: healthy and orphaned are indistinguishable ---
A4="$(mpr_run_lock_path "$ROOT" o r 4)"
A4_PID="$(spawn_holder "$A4" "o/r#4")"
if [[ -z "$A4_PID" || "$A4_PID" == "FAIL" ]]; then
    record_fail "A4.fixture" "holder could not acquire"
else
    record_pass "A4.fixture"
    : > "$A4"            # truncate the holder line, keep the inode + the lock
    A4_ERR="$(mpr_reap_run_lock_orphans "$A4" 0 0 2>&1 >/dev/null)"; A4_RC=$?
    assert_eq       "A4.no_acquirer_refused_rc" "$A4_RC" "1"
    assert_contains "A4.no_acquirer_reason"     "$A4_ERR" "records no acquirer"
    assert_true     "A4.holder_survived"        alive "$A4_PID"
    kill -KILL "$A4_PID" 2>/dev/null
fi

# --- A5. a live run-pr holding it: a run for a DIFFERENT PR. Never killable. ---
# This is the case the descriptor-hygiene fix at the recursion sites prevents;
# the refusal is the belt to that braces. The fixture execs a real `bash
# .../run-pr.sh`-shaped argv so the cmdline test sees production's exact shape.
A5="$(mpr_run_lock_path "$ROOT" o r 5)"
A5_READY="$WORK/a5.ready"; mkfifo "$A5_READY"
A5_DEAD="$(make_dead_pid)"
(
    exec {a5fd}<>"$A5"
    flock -n "$a5fd" || exit 1
    printf '%s\n' "$BASHPID" > "$A5_READY"   # BASHPID, not $$: in a ( ) subshell
                                             # $$ is still the PARENT's pid
    # `exec -a` rewrites argv without forking, so this stays ONE process holding
    # the descriptor — nothing to orphan when we kill it — while presenting the
    # cmdline of a real recursive spawn, which is what the reaper inspects. An
    # earlier version ran a helper script that then forked `sleep`, and killing
    # the script left that child alive holding the lock forever.
    exec -a "bash $PACK_DIR/commands/run-pr.sh --pr 999" sleep 900
) &
note_pid "$!"
disown        # else bash prints "Killed ( exec {a5fd}<>... )" when we reap it,
              # which reads like a suite failure in otherwise-clean output
read -r A5_PID < "$A5_READY"
if [[ -z "$A5_PID" ]] || ! alive "$A5_PID"; then
    record_fail "A5.fixture" "fake run-pr holder did not start"
else
    record_pass "A5.fixture"
    assert_true "A5.fixture_looks_like_runpr" cmdline_becomes "$A5_PID" "run-pr.sh"
    printf '%s %s o/r#5\n' "$A5_DEAD" "$OLD_STAMP" > "$A5"
    A5_ERR="$(mpr_reap_run_lock_orphans "$A5" 0 0 2>&1 >/dev/null)"; A5_RC=$?
    assert_eq       "A5.runpr_refused_rc"  "$A5_RC" "1"
    assert_contains "A5.runpr_reason"      "$A5_ERR" "live run-pr"
    assert_contains "A5.runpr_points_at_fix" "$A5_ERR" "mpr_run_without_lock_fds"
    assert_true     "A5.runpr_survived"    alive "$A5_PID"
    assert_true     "A5.still_held"        held "$A5"
    kill -KILL "$A5_PID" 2>/dev/null
fi

# --- A6. a lock file that does not exist ---
A6_ERR="$(mpr_reap_run_lock_orphans "$WORK/nope/run.lock" 0 0 2>&1 >/dev/null)"; A6_RC=$?
assert_eq       "A6.missing_refused_rc" "$A6_RC" "1"
assert_contains "A6.missing_reason"     "$A6_ERR" "no lock file"

echo "== B. the reclaim =="

# --- B1/B2. an orphan tree: the acquirer is dead, a child AND a grandchild
# still hold the descriptor. Both must die and the lock must come free. ---
B1="$(mpr_run_lock_path "$ROOT" o r 6)"
read -r B1_PID B1_GC <<<"$(spawn_holder "$B1" "o/r#6" 1)"
B1_DEAD="$(make_dead_pid)"
if [[ -z "$B1_PID" || "$B1_PID" == "FAIL" || -z "$B1_GC" || -z "$B1_DEAD" ]]; then
    record_fail "B.fixture" "could not build the orphan tree"
else
    record_pass "B.fixture"
    B1_INODE="$(stat -c %i "$B1" 2>/dev/null)"
    mapfile -t B1_HOLDERS < <(mpr_run_lock_holder_pids "$B1")
    assert_contains "B.tree_child_is_holder"      "${B1_HOLDERS[*]}" "$B1_PID"
    assert_contains "B.tree_grandchild_is_holder" "${B1_HOLDERS[*]}" "$B1_GC"

    printf '%s %s o/r#6\n' "$B1_DEAD" "$OLD_STAMP" > "$B1"
    B1_ERR="$(mpr_reap_run_lock_orphans "$B1" 0 0 2>&1 >/dev/null)"; B1_RC=$?

    assert_eq       "B.reclaim_rc"        "$B1_RC" "0"
    assert_contains "B.reclaim_announces" "$B1_ERR" "orphaned child"
    assert_contains "B.reclaim_names_dead_run" "$B1_ERR" "$B1_DEAD"
    assert_contains "B.reclaim_confirms"  "$B1_ERR" "reclaimed"
    assert_true     "B.child_killed"       gone_within "$B1_PID"
    assert_true     "B.grandchild_killed"  gone_within "$B1_GC"
    assert_false    "B.lock_now_free"      held "$B1"

    # The anchor must survive, and be the SAME INODE. Checked BEFORE the
    # re-acquire below, which would re-create a deleted file and hide the very
    # mistake this asserts against — and compared by inode, not existence, since
    # "a fresh file at the same path" is exactly the unsafe outcome: a genuine
    # holder no longer excludes the next run (gascity#1149).
    assert_true "B.anchor_not_removed"    test -e "$B1"
    assert_eq   "B.anchor_same_inode"     "$(stat -c %i "$B1" 2>/dev/null)" "$B1_INODE"

    # The whole point: a fresh run can now take the lock.
    B1_FD=""
    assert_true "B.reacquirable" mpr_acquire_run_lock "$B1" B1_FD "o/r#6"
    [[ -n "$B1_FD" ]] && mpr_release_run_lock "$B1_FD"
fi

# --- B4. a holder that is an ANCESTOR of the reaping process is protected. ---
#
# The holder is a throwaway process, NOT this one, on purpose: if the protection
# is ever dropped, the reaper kills its ancestor, and we want that to fail an
# assertion rather than kill the test runner mid-suite. So the fixture is a shell
# that takes the lock and then has its OWN child run the reaper; the child's
# ancestor is the holder, and the "ANCESTOR_ALIVE" marker only survives if the
# reaper left it alone. This process never opens the lock, so it is not in the
# holder set either way.
B4="$(mpr_run_lock_path "$ROOT" o r 10)"
B4_DEAD="$(make_dead_pid)"
B4_OUT="$(bash -c '
    . "$1"
    hfd=""
    mpr_acquire_run_lock "$2" hfd "o/r#10" || { echo FIXTURE_FAIL; exit 1; }
    printf "%s %s o/r#10\n" "$3" "$4" > "$2"
    bash -c ". \"\$1\"
             if mpr_reap_run_lock_orphans \"\$2\" 0 0; then echo REAPED; else echo REFUSED; fi" \
        _ "$1" "$2"
    echo ANCESTOR_ALIVE
' _ "$LIB" "$B4" "$B4_DEAD" "$OLD_STAMP" 2>&1)"

if [[ "$B4_OUT" == *FIXTURE_FAIL* || -z "$B4_DEAD" ]]; then
    record_fail "B4.fixture" "could not build the ancestor-holder state"
else
    record_pass "B4.fixture"
    assert_contains "B4.ancestor_refused" "$B4_OUT" "REFUSED"
    assert_contains "B4.ancestor_reason"  "$B4_OUT" "ancestors"
    assert_contains "B4.ancestor_survived" "$B4_OUT" "ANCESTOR_ALIVE"
fi

# --- B3. the caller-facing wrapper: reap + re-acquire, FD handed back ---
B3="$(mpr_run_lock_path "$ROOT" o r 7)"
B3_PID="$(spawn_holder "$B3" "o/r#7")"
B3_DEAD="$(make_dead_pid)"
if [[ -z "$B3_PID" || "$B3_PID" == "FAIL" || -z "$B3_DEAD" ]]; then
    record_fail "B3.fixture" "could not build the orphan state"
else
    record_pass "B3.fixture"
    printf '%s %s o/r#7\n' "$B3_DEAD" "$OLD_STAMP" > "$B3"
    B3_FD=""
    if MPR_RUN_LOCK_ORPHAN_GRACE_S=0 mpr_reclaim_orphaned_run_lock "$B3" B3_FD "o/r#7" 2>/dev/null; then
        record_pass "B3.reclaim_rc"
    else
        record_fail "B3.reclaim_rc" "expected 0"
    fi
    assert_true "B3.fd_handed_back" test -n "$B3_FD"
    # We hold it now, so a child must be denied.
    B3_CHILD="$(LIB="$LIB" LF="$B3" bash -c '. "$LIB"; if mpr_acquire_run_lock "$LF" z; then echo ACQUIRED; else echo DENIED; fi')"
    assert_eq "B3.we_really_hold_it" "$B3_CHILD" "DENIED"
    # And the stamp now names US, not the dead run.
    assert_contains "B3.restamped_to_self" "$(mpr_run_lock_describe "$B3")" "$$"
    [[ -n "$B3_FD" ]] && mpr_release_run_lock "$B3_FD"
fi

echo "== C. helpers =="

C1="$WORK/c1.lock"
printf '4242 2026-08-03T10:00:00Z o/r#1\n' > "$C1"
assert_eq "C1.epoch_from_stamp" "$(mpr_run_lock_acquired_epoch "$C1")" "$(date -d '2026-08-03T10:00:00Z' +%s)"

# No timestamp field -> fall back to mtime, never to 0 (which would read as
# 1970 and make every malformed lock instantly reapable).
C2="$WORK/c2.lock"
printf 'garbage-with-no-timestamp\n' > "$C2"
C2_EPOCH="$(mpr_run_lock_acquired_epoch "$C2")"
assert_eq   "C2.epoch_falls_back_to_mtime" "$C2_EPOCH" "$(stat -c %Y "$C2")"
assert_true "C2.epoch_not_zero"            test "$C2_EPOCH" -gt 0

C3_EPOCH="$(mpr_run_lock_acquired_epoch "$WORK/absent.lock")"; C3_RC=$?
assert_eq "C3.missing_rc"    "$C3_RC" "1"
assert_eq "C3.missing_empty" "$C3_EPOCH" ""

# cmdline must be the FULL argv — `run-pr` never appears in argv[0] (which is
# `bash` or `gc`), so a comm-based check would miss every real run-pr.
C4_CL="$(mpr_pid_cmdline $$)"
assert_true "C4.cmdline_nonempty"  test -n "$C4_CL"
C4_OUT="$(bash -c 'sleep 900 >/dev/null 2>&1 & echo $!' )"
if [[ -n "$C4_OUT" ]]; then
    note_pid "$C4_OUT"
    # Bounded poll, not a one-shot read (gm-h55gp3): the pid is echoed the
    # instant it's known, which can race the child's own fork+execve into
    # "sleep" — an empty /proc/<pid>/cmdline read is a startup timing gap,
    # not evidence mpr_pid_cmdline's argv contract is wrong. Same idiom as
    # A5.fixture_looks_like_runpr above, which closes the identical window.
    assert_true "C4.cmdline_has_args" cmdline_becomes "$C4_OUT" "900"
    kill -KILL "$C4_OUT" 2>/dev/null
fi

# A pid that exits mid-sweep is routine during a reap, and the /proc readers must
# stay SILENT about it. Redirections apply left to right, so `read < /proc/N/x
# 2>/dev/null` still prints the shell's own "No such file or directory" — which
# would land in the run's stderr record and read like a real fault.
C4_DEAD="$(make_dead_pid)"
assert_eq "C4.comm_silent_for_dead_pid"    "$(mpr_pid_comm    "$C4_DEAD" 2>&1 >/dev/null)" ""
assert_eq "C4.cmdline_silent_for_dead_pid" "$(mpr_pid_cmdline "$C4_DEAD" 2>&1 >/dev/null)" ""
assert_eq "C4.ppid_silent_for_dead_pid"    "$(mpr_pid_ppid    "$C4_DEAD" 2>&1 >/dev/null)" ""

assert_true  "C5.ppid_matches"        test "$(mpr_pid_ppid $$)" = "$PPID"
assert_true  "C5.self_is_protected"   mpr_pid_is_self_or_ancestor "$$"
assert_true  "C5.parent_is_protected" mpr_pid_is_self_or_ancestor "$PPID"
C5_DEAD="$(make_dead_pid)"
assert_false "C5.dead_pid_not_ancestor" mpr_pid_is_self_or_ancestor "$C5_DEAD"
# An unresolvable chain must report PROTECTED, not "not an ancestor": the reaper
# would otherwise treat "I could not check" as "safe to kill". Starting the walk
# at a dead pid makes that deterministic. (Asserting the walk reaches pid 1 would
# test the ambient process tree instead, and flaps.)
assert_true  "C5.unresolvable_chain_protects" \
    mpr_pid_is_self_or_ancestor 999999 "$C5_DEAD"

# The descriptor-hygiene helper. With a real FD the child must NOT see it; with
# the FD vars EMPTY (GC_MPR_NO_RUN_LOCK=1) the command must still RUN — an
# unguarded `{EMPTY}>&-` is a fatal "ambiguous redirect", which would have
# silently broken stack recursion.
C6="$WORK/c6.lock"; : > "$C6"
exec {C6_FD}<>"$C6"
MPR_RUN_LOCK_FD="$C6_FD" MPR_GLOBAL_SLOT_FD=""
C6_CHILD="$(mpr_run_without_lock_fds bash -c "[[ -e /proc/\$\$/fd/$C6_FD ]] && echo INHERITED || echo CLOSED")"
assert_eq "C6.fd_closed_in_child" "$C6_CHILD" "CLOSED"
C6_STILL="$(bash -c "[[ -e /proc/\$\$/fd/$C6_FD ]] && echo INHERITED || echo CLOSED")"
assert_eq "C6.fd_survives_in_parent" "$C6_STILL" "INHERITED"
MPR_RUN_LOCK_FD="" MPR_GLOBAL_SLOT_FD=""
# stderr discarded, not merged: an "ambiguous redirect" still shows up as empty
# stdout, and merging would capture xtrace noise when the suite is run with -x.
C6_EMPTY="$(mpr_run_without_lock_fds echo RAN 2>/dev/null)"
assert_eq "C6.empty_fd_vars_still_run" "$C6_EMPTY" "RAN"
exec {C6_FD}>&-
unset MPR_RUN_LOCK_FD MPR_GLOBAL_SLOT_FD

echo "== D. global concurrency slots =="

# Both slots held, one of them by an orphan -> the cap must recover instead of
# being permanently lowered.
D_DIR="$WORK/slots"; mkdir -p "$D_DIR"
D_S0="$D_DIR/slot-0.lock"; D_S1="$D_DIR/slot-1.lock"
D_PID0="$(spawn_holder "$D_S0" "slot0")"
D_PID1="$(spawn_holder "$D_S1" "slot1")"
D_DEAD="$(make_dead_pid)"
D_FD=""
if [[ -z "$D_PID0" || -z "$D_PID1" || "$D_PID0" == "FAIL" || "$D_PID1" == "FAIL" ]]; then
    record_fail "D.fixture" "slot holders did not start"
else
    record_pass "D.fixture"
    assert_false "D.cap_reached" mpr_acquire_global_slot "$D_DIR" 2 D_FD
    # slot-1's acquirer is dead; slot-0 stays healthy and must be left alone.
    printf '%s %s slot1\n' "$D_DEAD" "$OLD_STAMP" > "$D_S1"
    if MPR_RUN_LOCK_ORPHAN_GRACE_S=0 mpr_reclaim_orphaned_global_slot "$D_DIR" 2 D_FD 2>/dev/null; then
        record_pass "D.slot_reclaimed"
    else
        record_fail "D.slot_reclaimed" "expected to reclaim the orphaned slot"
    fi
    assert_true  "D.slot_fd_handed_back" test -n "$D_FD"
    assert_true  "D.orphan_slot_holder_killed" gone_within "$D_PID1"
    assert_true  "D.healthy_slot_untouched"    alive "$D_PID0"
    [[ -n "$D_FD" ]] && mpr_release_run_lock "$D_FD"
    kill -KILL "$D_PID0" 2>/dev/null
fi

echo "== E. wiring in run-pr.sh =="

# Join line continuations so a multi-line invocation is examined as ONE statement.
JOINED="$(sed -e :a -e '/\\$/N; s/\\\n//; ta' "$RUNPR")"

# Every recursive run-pr spawn must close the inherited descriptors. Scanning
# for the spawn IDIOM rather than two fixed line numbers means a third site
# added later cannot slip past this test.
SPAWN_TOTAL=0; SPAWN_WRAPPED=0
while IFS= read -r stmt; do
    SPAWN_TOTAL=$((SPAWN_TOTAL + 1))
    [[ "$stmt" == *mpr_run_without_lock_fds* ]] && SPAWN_WRAPPED=$((SPAWN_WRAPPED + 1))
done < <(printf '%s\n' "$JOINED" | grep -F 'gc maintainer-pr-review run-pr "${recursive_args[@]}"')

assert_true "E1.found_recursive_spawns" test "$SPAWN_TOTAL" -ge 2
assert_eq   "E1.every_spawn_closes_fds" "$SPAWN_WRAPPED" "$SPAWN_TOTAL"

# The denial path must try to reclaim before it gives up, and must still exit 75.
assert_true "E2.denial_calls_reclaim" \
    grep -q 'mpr_reclaim_orphaned_run_lock "\$MPR_RUN_LOCK_FILE"' "$RUNPR"
assert_true "E3.has_override" grep -q 'GC_MPR_NO_LOCK_REAP' "$RUNPR"
assert_true "E4.slot_path_calls_reclaim" \
    grep -q 'mpr_reclaim_orphaned_global_slot' "$RUNPR"

# The reclaim attempt must sit INSIDE the acquisition-failure branch and before
# the exit — i.e. between the acquire call and the refusal message.
acq_line="$(grep -n 'mpr_acquire_run_lock "' "$RUNPR" | head -1 | cut -d: -f1)"
reclaim_line="$(grep -n 'mpr_reclaim_orphaned_run_lock "' "$RUNPR" | head -1 | cut -d: -f1)"
deny_line="$(grep -n 'already has an in-flight run' "$RUNPR" | head -1 | cut -d: -f1)"
if [[ -n "$acq_line" && -n "$reclaim_line" && -n "$deny_line" \
      && "$acq_line" -lt "$reclaim_line" && "$reclaim_line" -lt "$deny_line" ]]; then
    record_pass "E5.reclaim_between_acquire_and_refusal"
else
    record_fail "E5.reclaim_between_acquire_and_refusal" \
        "acquire@${acq_line:-none} reclaim@${reclaim_line:-none} refusal@${deny_line:-none}"
fi

echo "== F. defect shapes: what the tempting wrong versions destroy =="

# --- F1. keying the kill set on the RECORDED pid instead of the inode sweep.
# pids get reused. Stamp the lock with the pid of a live, unrelated process and
# assert our reaper leaves it alone while still reclaiming the lock. A
# recorded-pid implementation would signal that bystander instead.
F1="$(mpr_run_lock_path "$ROOT" o r 8)"
F1_PID="$(spawn_holder "$F1" "o/r#8")"
F1_BYSTANDER="$(bash -c 'sleep 900 >/dev/null 2>&1 & echo $!')"
note_pid "$F1_BYSTANDER"
if [[ -z "$F1_PID" || "$F1_PID" == "FAIL" || -z "$F1_BYSTANDER" ]]; then
    record_fail "F1.fixture" "could not build the pid-reuse state"
else
    record_pass "F1.fixture"
    # The bystander is NOT a holder — it just happens to own the recorded pid.
    mapfile -t F1_HOLDERS < <(mpr_run_lock_holder_pids "$F1")
    assert_false "F1.bystander_is_not_a_holder" \
        test "${F1_HOLDERS[*]}" != "${F1_HOLDERS[*]/$F1_BYSTANDER/}"

    printf '%s %s o/r#8\n' "$F1_BYSTANDER" "$OLD_STAMP" > "$F1"
    # NOTE: the recorded pid is ALIVE but not holding, which is exactly the
    # reuse case — precondition 3 only refuses when it is alive AND a holder.
    MPR_RUN_LOCK_ORPHAN_GRACE_S=0 mpr_reap_run_lock_orphans "$F1" 0 0 >/dev/null 2>&1
    assert_true  "F1.real_holder_killed"    gone_within "$F1_PID"
    assert_true  "F1.bystander_survived"    alive "$F1_BYSTANDER"
    assert_false "F1.lock_freed"            held "$F1"

    # And the wrong version, rebuilt: kill what the FILE names.
    F1_VICTIM="$(bash -c 'sleep 900 >/dev/null 2>&1 & echo $!')"
    note_pid "$F1_VICTIM"
    printf '%s %s o/r#8\n' "$F1_VICTIM" "$OLD_STAMP" > "$F1"
    read -r wrong_pid _ < <(mpr_run_lock_describe "$F1")
    kill -TERM "$wrong_pid" 2>/dev/null
    assert_true "F1.wrong_impl_kills_bystander" gone_within "$F1_VICTIM"
    kill -KILL "$F1_BYSTANDER" 2>/dev/null
fi

# --- F2. dropping the acquirer-alive check reaps healthy runs. Prove the check
# is what stands between the reaper and a live review: same lock, same forced
# age, only difference is whether the acquirer holds it.
F2="$(mpr_run_lock_path "$ROOT" o r 9)"
F2_PID="$(spawn_holder "$F2" "o/r#9")"
if [[ -z "$F2_PID" || "$F2_PID" == "FAIL" ]]; then
    record_fail "F2.fixture" "holder could not acquire"
else
    record_pass "F2.fixture"
    # Backdate the healthy holder's own stamp: old AND alive.
    read -r f2_pid _ < <(mpr_run_lock_describe "$F2")
    printf '%s %s o/r#9\n' "$f2_pid" "$OLD_STAMP" > "$F2"
    mpr_reap_run_lock_orphans "$F2" 0 0 >/dev/null 2>&1
    assert_true "F2.healthy_run_survives_an_old_lock" alive "$F2_PID"
    assert_true "F2.still_held"                       held "$F2"

    # The wrong version, rebuilt: age-only, no acquirer check -> it kills a live
    # review that is simply taking a long time.
    mapfile -t F2_HOLDERS < <(mpr_run_lock_holder_pids "$F2")
    kill -TERM "${F2_HOLDERS[@]}" 2>/dev/null
    assert_true "F2.wrong_impl_kills_healthy_run" gone_within "$F2_PID"
fi

echo
echo "run-lock orphan-reap tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
