#!/usr/bin/env bash
#
# test-run-lock.sh — unit tests for the per-PR run lock (gm-68f0gw) plus static
# assertions that it's wired into run-pr.sh correctly (acquired AFTER the
# maintained-repo gate and BEFORE the review call; a losing acquirer exits 0
# so the dispatcher's dead-letter path is not tripped).
#
# The lock mechanics live in scripts/run-lock-lib.sh and are exercised directly
# here — no orchestrator run, no clone, no model call. Cross-process denial is
# tested deterministically with flock(1) / a child bash holding (or being
# denied) the lock, so there are NO sleeps and no timing flakiness.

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

# ---------------- path keying ----------------
P1="$(mpr_run_lock_path "$ROOT" gastownhall gascity 1149)"
P1b="$(mpr_run_lock_path "$ROOT" gastownhall gascity 1149)"
P_PR="$(mpr_run_lock_path "$ROOT" gastownhall gascity 1150)"
P_REPO="$(mpr_run_lock_path "$ROOT" someowner otherrepo 1149)"

assert_eq       "path.stable_same_key" "$P1" "$P1b"
assert_contains "path.suffix"          "$P1" "/gastownhall-gascity/pr-1149/run.lock"
assert_true     "path.distinct_per_pr"   test "$P1" != "$P_PR"
assert_true     "path.distinct_per_repo" test "$P1" != "$P_REPO"
assert_true     "path.parent_created"    test -d "$(dirname "$P1")"

# ---------------- acquire / hold ----------------
LOCK_FD=""
if mpr_acquire_run_lock "$P1" LOCK_FD "gastownhall/gascity#1149"; then
    record_pass "acquire.first_succeeds"
else
    record_fail "acquire.first_succeeds" "expected return 0"
fi
assert_true "acquire.fd_var_set" test -n "$LOCK_FD"

HOLDER="$(mpr_run_lock_describe "$P1")"
assert_contains "describe.has_pid"   "$HOLDER" "$$"
assert_contains "describe.has_label" "$HOLDER" "gastownhall/gascity#1149"

# ---------------- denial while held (cross-process, deterministic) ----------------
# A fresh flock(1) on the same path, from a child process, must be denied while
# THIS process holds the lock via $LOCK_FD.
if flock -n "$P1" -c 'exit 0'; then
    record_fail "deny.flock_probe" "child acquired a lock we hold"
else
    record_pass "deny.flock_probe"
fi
# And the lib itself, called from a child process, must report denied.
CHILD_HELD="$(LIB="$LIB" LF="$P1" bash -c '. "$LIB"; if mpr_acquire_run_lock "$LF" z; then echo ACQUIRED; else echo DENIED; fi')"
assert_eq "deny.lib_from_child" "$CHILD_HELD" "DENIED"

# A denied acquirer must NOT clobber the winner's holder line.
BEFORE="$(mpr_run_lock_describe "$P1")"
LIB="$LIB" LF="$P1" bash -c '. "$LIB"; mpr_acquire_run_lock "$LF" z "holder-B" >/dev/null 2>&1 || true'
AFTER="$(mpr_run_lock_describe "$P1")"
assert_eq "deny.no_clobber" "$AFTER" "$BEFORE"

# ---------------- release -> reacquire ----------------
mpr_release_run_lock "$LOCK_FD"
if flock -n "$P1" -c 'exit 0'; then
    record_pass "release.flock_probe_succeeds"
else
    record_fail "release.flock_probe_succeeds" "could not acquire after release"
fi
CHILD_FREE="$(LIB="$LIB" LF="$P1" bash -c '. "$LIB"; if mpr_acquire_run_lock "$LF" z; then echo ACQUIRED; else echo DENIED; fi')"
assert_eq "release.lib_from_child" "$CHILD_FREE" "ACQUIRED"

# ---------------- describe on a never-locked path is empty + rc 0 ----------------
MISSING="$WORK/never/pr-7/run.lock"
MISS_OUT="$(mpr_run_lock_describe "$MISSING")"; MISS_RC=$?
assert_eq "describe.missing_rc"    "$MISS_RC" "0"
assert_eq "describe.missing_empty" "$MISS_OUT" ""

# ---------------- verified holder identification (gm-9b1ej) ----------------
# The lock FILE records whoever last ACQUIRED the lock. flock(2) belongs to the
# open file description, so a child that inherited the descriptor keeps the lock
# after its parent dies — the recorded pid is then dead while the lock is
# genuinely held. That is the gastownhall/gascity#4658 signature, and the
# refusal message used to report that dead pid as the holder, which read as a
# stale lock and got the anchor file deleted by hand. These tests pin the
# diagnostic to VERIFIED holders only.
#
# Deterministic, no sleeps: the holder announces itself on a FIFO (our read
# blocks until it is up) and exits only when we write to a second FIFO.

P_H="$(mpr_run_lock_path "$ROOT" holderowner holderrepo 4658)"
READY="$WORK/ready.fifo"; RELEASE="$WORK/release.fifo"
mkfifo "$READY" "$RELEASE"

bash -c '
    . "$4"
    hfd=""
    if mpr_acquire_run_lock "$1" hfd "holderowner/holderrepo#4658"; then
        printf "%s\n" "$$" > "$2"
    else
        printf "FAIL\n" > "$2"; exit 1
    fi
    read -r _ < "$3"
' _ "$P_H" "$READY" "$RELEASE" "$LIB" &
HOLDER_JOB=$!
read -r HOLDER_PID < "$READY"

if [[ "$HOLDER_PID" == "FAIL" || -z "$HOLDER_PID" ]]; then
    record_fail "holders.fixture" "holder process could not acquire the lock"
else
    record_pass "holders.fixture"

    # --- the live holder is found, and self is excluded ---
    mapfile -t HPIDS < <(mpr_run_lock_holder_pids "$P_H")
    assert_contains "holders.finds_live_holder" "${HPIDS[*]}" "$HOLDER_PID"
    mapfile -t HPIDS_SELF < <(mpr_run_lock_holder_pids "$P_H" "$HOLDER_PID")
    assert_eq "holders.excludes_self_pid" "${HPIDS_SELF[*]}" ""

    # --- case A: the run that took the lock still holds it ---
    DESC_A="$(mpr_describe_run_lock_denial "$P_H")"
    assert_contains "denial.live_holder_named" "$DESC_A" "pid $HOLDER_PID"
    assert_contains "denial.live_holder_label" "$DESC_A" "holderowner/holderrepo#4658"
    assert_true     "denial.live_not_flagged_inherited" \
        test "${DESC_A#*inherited descriptor}" = "$DESC_A"

    # --- case B: recorded pid is dead, a survivor holds the descriptor ---
    # Manufacture a definitely-dead pid, then stamp it over the holder line
    # while the real holder stays alive. That is exactly the #4658 state.
    bash -c 'exit 0' & DEAD_PID=$!
    wait "$DEAD_PID" 2>/dev/null
    if kill -0 "$DEAD_PID" 2>/dev/null; then
        record_fail "denial.inherited_fixture" "pid $DEAD_PID was reused; rerun"
    else
        record_pass "denial.inherited_fixture"
        printf '%s 2026-07-25T23:30:10Z holderowner/holderrepo#4658\n' "$DEAD_PID" > "$P_H"
        DESC_B="$(mpr_describe_run_lock_denial "$P_H")"

        assert_contains "denial.inherited_flagged"      "$DESC_B" "inherited descriptor"
        assert_contains "denial.inherited_names_live"   "$DESC_B" "pid $HOLDER_PID"
        assert_contains "denial.inherited_keeps_origin" "$DESC_B" "$DEAD_PID"

        # THE REGRESSION THIS BEAD IS ABOUT: the dead pid must never be
        # presented as the holder. The phrase is interpolated into
        # "... already has an in-flight run (held by <DESC>)", so DESC must not
        # lead with the dead pid.
        assert_true "denial.dead_pid_is_not_the_holder" \
            test "${DESC_B#pid $DEAD_PID}" = "$DESC_B"
        # And it must differ from the raw recorded line, which is what the old
        # message printed verbatim.
        assert_true "denial.differs_from_recorded_line" \
            test "$DESC_B" != "$(mpr_run_lock_describe "$P_H")"
    fi

    # --- release the holder deterministically ---
    printf 'go\n' > "$RELEASE"
    wait "$HOLDER_JOB" 2>/dev/null
fi

# --- case D: nothing holds it — a denial that raced the holder's exit ---
if mpr_run_lock_holder_pids "$P_H" >/dev/null; then
    record_fail "holders.none_when_free" "reported a holder for a free lock"
else
    record_pass "holders.none_when_free"
fi
DESC_D="$(mpr_describe_run_lock_denial "$P_H")"
assert_contains "denial.free_reports_race" "$DESC_D" "already released"

# --- a lock file that was never created has no holders ---
if mpr_run_lock_holder_pids "$WORK/never/pr-7/run.lock" >/dev/null; then
    record_fail "holders.none_when_absent" "reported a holder for a missing file"
else
    record_pass "holders.none_when_absent"
fi

# NOT COVERED: the "held but holder not identifiable via /proc" branch. It needs
# a holder owned by a different uid, which a unit test cannot create. It is a
# defensive fallback — it prints no pid at all, so it cannot regress into the
# bug this section guards.

# ---------------- static wiring assertions against run-pr.sh ----------------
assert_true "wiring.sources_lib"   grep -q 'scripts/run-lock-lib.sh' "$RUNPR"
assert_true "wiring.calls_acquire" grep -q 'mpr_acquire_run_lock'     "$RUNPR"
assert_true "wiring.has_override"  grep -q 'GC_MPR_NO_RUN_LOCK'       "$RUNPR"

# The refusal must be built from the VERIFIED holder, never straight from the
# recorded line (gm-9b1ej).
assert_true  "wiring.refusal_uses_verified_holder" \
    grep -q 'mpr_describe_run_lock_denial "\$MPR_RUN_LOCK_FILE"' "$RUNPR"
assert_false "wiring.refusal_not_raw_recorded_line" \
    grep -q 'held by \$(mpr_run_lock_describe' "$RUNPR"

# Match the CALL (function name followed by a quoted arg), not the comment that
# merely lists the lib's function names.
acq_line="$(grep -n 'mpr_acquire_run_lock "' "$RUNPR" | head -1 | cut -d: -f1)"
gate_line="$(grep -n 'not in maintained scope' "$RUNPR" | head -1 | cut -d: -f1)"
rev_line="$(grep -nE 'attempt_stack_aware_review|RUN_DIR="\$\(run_review\)"' "$RUNPR" | head -1 | cut -d: -f1)"

# Acquire must sit AFTER the maintained-repo entry gate ...
if [[ -n "$gate_line" && -n "$acq_line" && "$gate_line" -lt "$acq_line" ]]; then
    record_pass "wiring.acquire_after_gate"
else
    record_fail "wiring.acquire_after_gate" "gate@${gate_line:-none} acquire@${acq_line:-none}"
fi
# ... and BEFORE any review / fetch / clone work.
if [[ -n "$acq_line" && -n "$rev_line" && "$acq_line" -lt "$rev_line" ]]; then
    record_pass "wiring.acquire_before_review"
else
    record_fail "wiring.acquire_before_review" "acquire@${acq_line:-none} review@${rev_line:-none}"
fi
# The losing acquirer must exit 75 (EX_TEMPFAIL), the dispatcher's
# SKIP_DUPLICATE_RUN code — NOT a generic non-zero (would dead-letter) and NOT
# 0 (would let a stale processed/empty marker stick). Check the branch right
# after the acquire call contains `exit 75`.
if [[ -n "$acq_line" ]]; then
    # The window is the acquisition block itself — from the acquire call to the
    # start of the next section — rather than a fixed line count. A count has to
    # clear the refusal message, the inherited-descriptor note, the explanatory
    # comment AND the orphan-reclaim attempt (gm-uapvs), and it silently stopped
    # covering `exit 75` when that last one was added. Bounding on the next
    # section header cannot drift that way, and it still cannot reach the global
    # concurrency cap's own `exit 75` below.
    next_section="$(awk -v s="$acq_line" 'NR > s && /^# -+ global concurrency cap/ { print NR; exit }' "$RUNPR")"
    LOSER_BLOCK="$(sed -n "${acq_line},${next_section:-$((acq_line + 40))}p" "$RUNPR")"
    assert_contains "wiring.loser_exits_skip_code" "$LOSER_BLOCK" "exit 75"
else
    record_fail "wiring.loser_exits_skip_code" "no acquire call found"
fi

# ---------------- cross-file skip-code contract ----------------
# run-pr.sh's loser exit code and the dispatcher's SKIP_DUPLICATE_RUN must agree,
# or a duplicate run would be silently dead-lettered.
DISP="$PACK_DIR/scripts/order-review-queue.py"
SKIP_CONST="$(grep -E '^SKIP_DUPLICATE_RUN[[:space:]]*=' "$DISP" | grep -oE '[0-9]+' | head -1)"
# Match the exit STATEMENT (leading whitespace, then `exit N`), not the word
# "exit 0" that appears inside the explanatory comment.
LOSER_EXIT="$(printf '%s\n' "${LOSER_BLOCK:-}" | grep -E '^[[:space:]]*exit [0-9]+' | grep -oE '[0-9]+' | head -1)"
assert_eq "contract.skip_code_is_75"  "$SKIP_CONST"  "75"
assert_eq "contract.exit_matches_const" "$LOSER_EXIT" "$SKIP_CONST"

# ---------------- dispatcher honors the skip code ----------------
# Monkeypatch subprocess.run to return SKIP_DUPLICATE_RUN and assert process_one
# leaves PR state untouched, never persists, and reports a clean (0) tick.
SKIP_BEHAVIOR="$(python3 - "$DISP" <<'PY' 2>&1
import importlib.util, pathlib, sys, types
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

called = {"save": False}
m.save_state = lambda *a, **k: called.__setitem__("save", True)
m.subprocess.run = lambda *a, **k: types.SimpleNamespace(
    returncode=m.SKIP_DUPLICATE_RUN, stdout="", stderr="")

state = {}
pr = {"number": 1149, "url": "https://github.com/o/r/pull/1149", "headRefOid": "deadbeef"}
rc = m.process_one("o/r", pr, state)
entry = state.get("prs", {}).get("o/r#1149", {})
print("rc", rc)
print("save_called", called["save"])
print("in_flight_cleared", "in_flight_since" not in entry and "in_flight_head_sha" not in entry)
print("no_phantom_failure", "fail_cause" not in entry and "last_status" not in entry)
PY
)"
assert_contains "dispatcher.skip_returns_0"          "$SKIP_BEHAVIOR" "rc 0"
# gm-wim28o: process_one now eagerly stamps in_flight_since/in_flight_head_sha
# and saves BEFORE invoking run-pr, unconditionally -- that stamp is the only
# write that can survive an order-level kill mid-run (see the retroactive-
# booking coverage in test-queue-interrupted-attempt.sh). A duplicate-lock
# skip is only detected AFTER that stamp already landed, so a save is now
# expected here too; the two in-flight keys are popped back out and saved
# again once the skip is seen. What must actually hold is that the skip
# leaves no trace of a real attempt behind -- no lingering in-flight marker
# and no phantom failure -- not that state was never touched.
assert_contains "dispatcher.skip_saves_state"        "$SKIP_BEHAVIOR" "save_called True"
assert_contains "dispatcher.skip_clears_in_flight"   "$SKIP_BEHAVIOR" "in_flight_cleared True"
assert_contains "dispatcher.skip_no_phantom_failure" "$SKIP_BEHAVIOR" "no_phantom_failure True"

echo
echo "run-lock tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
