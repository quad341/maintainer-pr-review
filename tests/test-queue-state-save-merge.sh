#!/usr/bin/env bash
#
# test-queue-state-save-merge.sh — gm-ub41r0: order-queue-state.json regression
# test. save_state() used to be an unconditional whole-file overwrite of
# whatever `state` a process happened to be holding in memory. A real tick's
# own process_one can run 1-1.7 hours between its load_state() and its own
# later save_state() call; anything ANOTHER process wrote to the file in that
# window (a --release-hold, a --recover, another tick's own save) was
# silently reverted the instant this process finally saved. Measured live
# 2026-09-11: one tick's save, 90+ minutes after it started, undid 17 mayor
# releases that had all completed and returned success in the interim.
#
# THE FIX (see save_state()'s own docstring in order-review-queue.py): a
# locked, key-scoped read-modify-write. load_state() snapshots what it read
# into a module-level baseline; save_state() diffs the CURRENT in-memory
# state against that baseline to find exactly which top-level keys, and which
# "prs" sub-keys, THIS process has touched since it loaded — then merges only
# those into a freshly-reloaded copy of the on-disk file, leaving everything
# else untouched. Plus a separate, non-blocking tick-level flock in main() so
# two real ticks can never overlap and both dispatch/save at once.
#
# THIS FILE tests both halves:
#   (1) the merge-write itself, simulating exactly the measured race: two
#       independent process instances sharing one on-disk file, one long-
#       running (a "tick") and one short (a "--release-hold"), interleaved so
#       the tick's own final save happens AFTER the release already landed.
#   (2) generic-over-top-level-keys: a non-"prs" key (last_rederive_ts)
#       survives the same interleaving, not just individual PR entries.
#   (3) the tick lock itself, function level: mutual exclusion, and release
#       on close.
#   (4) the tick lock wired into main(): a real CLI invocation is denied
#       while another holds the lock (prints the operator-facing message,
#       exits 0, touches no state), and --check is never gated by it at all.
#   (5) gm-au128r Bug #1 (a follow-up on this same save_state()): a SECOND
#       save_state() call in the SAME process -- one module instance, like a
#       real tick's process_one loop moving from one PR to the next -- with
#       an external writer's change to an untouched key landing in between.
#       The external write must survive the second save. This is what
#       "advance _STATE_BASELINE after every write" is actually for: without
#       it, a key saved once looks permanently "changed" against the
#       load-time baseline and gets blindly rewritten by every later save
#       from that same long-lived process, no matter how many ticks-worth of
#       other keys it saves in between.
#
# TWO SEPARATELY-LOADED MODULE INSTANCES ARE NOT A CONVENIENCE HERE — THEY ARE
# THE POINT. `_STATE_BASELINE` is a module-level global, exactly as it would
# be a process-level global in real life (each CLI invocation is a fresh
# Python interpreter with a fresh import). Calling load_state() twice in ONE
# module/process would silently clobber the first call's baseline — which a
# real second OS process could never do to a first process's memory. Loading
# the same file under two independent module objects via importlib gives each
# its own top-level namespace (own _STATE_BASELINE), sharing nothing but the
# on-disk file — the same isolation two real processes have, without the
# overhead of actually forking one.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="${ORQ_SCRIPT:-$PACK_DIR/scripts/order-review-queue.py}"
source "$TEST_DIR/lib/tmp.sh"

echo "=== test-queue-state-save-merge (gm-ub41r0) ==="
pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# --- (1) + (2): merge-write, function level, two independent module loads ----
MERGE_ROOT="$(mpr_test_tmpdir queue-state-merge)" python3 - "$SCRIPT" <<'PY'
import importlib.util, json, os, pathlib, sys

ROOT = pathlib.Path(os.environ["MERGE_ROOT"])
os.environ["GC_CITY_ROOT"] = str(ROOT)
SCRIPT_PATH = pathlib.Path(sys.argv[1])

def load_module(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

fails = 0
def check(name, cond, detail=""):
    global fails
    if cond:
        print(f"  ok   {name}")
    else:
        print(f"  FAIL {name} — {detail}")
        fails += 1

REPO = "gastownhall/gascity"
HELD_KEY = f"{REPO}#9101"
OTHER_KEY = f"{REPO}#9102"
STATE_DIR = ROOT / ".gc" / "state" / "maintainer-pr-review"
STATE_DIR.mkdir(parents=True, exist_ok=True)
STATE_FILE = STATE_DIR / "order-queue-state.json"

# Seed on-disk state as it would look right before a long tick starts: a held
# PR (about to be released mid-tick) and an unrelated PR the tick itself will
# process. Also seed last_rederive_ts (case 2's non-"prs" key).
STATE_FILE.write_text(json.dumps({
    "last_rederive_ts": 1000.0,
    "prs": {
        HELD_KEY: {"head_sha": "held-sha", "last_status": "held_for_deploy_gate"},
        OTHER_KEY: {"head_sha": "other-sha-v0", "last_status": "queued"},
    },
}))

# --- the tick loads first, and gets to work (in memory only, not saved yet) --
m_tick = load_module("orq_tick")
state_tick = m_tick.load_state()
check("setup.tick_sees_seeded_prs", set(state_tick["prs"]) == {HELD_KEY, OTHER_KEY})

# Simulate the tick's own long-running work on the UNRELATED pr: mutates
# state_tick in memory only. The real save (below) does not happen until
# AFTER the release below has completed, mirroring the measured 90+ minute gap.
state_tick["prs"][OTHER_KEY] = {
    "head_sha": "other-sha-v0", "last_status": "processed", "decision": "merge",
}

# --- MEANWHILE: a separate --release-hold process runs start-to-finish -------
# Its own load_state() call captures its OWN baseline — a fresh module load,
# exactly as a second `python3 order-review-queue.py --release-hold ...`
# process invocation would have.
m_release = load_module("orq_release")
state_release = m_release.load_state()
count, msg = m_release.release_queue_entry(state_release, HELD_KEY, now=2000.0)
check("setup.release_reports_success", count == 1, msg)
# release_queue_entry() calls save_state() itself — confirm it actually
# landed on disk before the tick's own save happens below.
mid_disk = json.loads(STATE_FILE.read_text())
check("setup.release_landed_before_tick_saves",
      mid_disk["prs"][HELD_KEY].get("fail_cause") == m_release.CAUSE_HOLD_RELEASED,
      mid_disk["prs"].get(HELD_KEY))

# Also stamp last_rederive_ts from a THIRD, independent instance — an
# unrelated concurrent writer touching a non-"prs" top-level key while the
# tick is still holding its own stale in-memory snapshot.
m_rederive = load_module("orq_rederive")
state_rederive = m_rederive.load_state()
state_rederive["last_rederive_ts"] = 3000.0
m_rederive.save_state(state_rederive)

# --- FINALLY: the tick finishes its (simulated) 90-minute run and saves ------
# state_tick's baseline was captured back at the top, BEFORE either the
# release or the rederive stamp happened — this is the exact stale-snapshot
# shape of the measured bug.
m_tick.save_state(state_tick)

final = json.loads(STATE_FILE.read_text())

# THE REGRESSION: the release must survive the tick's later save.
check("merge.release_survives_tick_save",
      final["prs"][HELD_KEY].get("fail_cause") == m_release.CAUSE_HOLD_RELEASED,
      final["prs"].get(HELD_KEY))
# THE FIX MUST NOT OVER-CORRECT: the tick's own legitimate write must ALSO
# survive — this is a MERGE, not "whichever process saves last wins nothing".
check("merge.ticks_own_write_survives",
      final["prs"][OTHER_KEY].get("last_status") == "processed",
      final["prs"].get(OTHER_KEY))
# Generic-over-top-level-keys: the concurrent rederive stamp (a key the tick
# itself never touched) must also survive the tick's save.
check("merge.unrelated_top_level_key_survives",
      final.get("last_rederive_ts") == 3000.0,
      final.get("last_rederive_ts"))

print()
print(f"queue-state-save-merge(function): {'all passed' if not fails else str(fails) + ' FAILED'}")
sys.exit(1 if fails else 0)
PY
if [[ $? -eq 0 ]]; then
    record_pass "state-save-merge-function"
else
    record_fail "state-save-merge-function" "see python assertions above"
fi

# --- (5): gm-au128r Bug #1 -- same-process double save must not clobber an --
# --- external write on a key the process left untouched on its second save -
DOUBLE_SAVE_ROOT="$(mpr_test_tmpdir queue-state-double-save)" python3 - "$SCRIPT" <<'PY'
import importlib.util, json, os, pathlib, sys

ROOT = pathlib.Path(os.environ["DOUBLE_SAVE_ROOT"])
os.environ["GC_CITY_ROOT"] = str(ROOT)
SCRIPT_PATH = pathlib.Path(sys.argv[1])

def load_module(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

fails = 0
def check(name, cond, detail=""):
    global fails
    if cond:
        print(f"  ok   {name}")
    else:
        print(f"  FAIL {name} — {detail}")
        fails += 1

REPO = "gastownhall/gascity"
K_KEY = f"{REPO}#9201"  # process A saves this once, then never touches it again
J_KEY = f"{REPO}#9202"  # A touches this only on its SECOND save
STATE_DIR = ROOT / ".gc" / "state" / "maintainer-pr-review"
STATE_DIR.mkdir(parents=True, exist_ok=True)
STATE_FILE = STATE_DIR / "order-queue-state.json"

STATE_FILE.write_text(json.dumps({
    "prs": {
        K_KEY: {"head_sha": "k-v0", "last_status": "queued"},
        J_KEY: {"head_sha": "j-v0", "last_status": "queued"},
    },
}))

# Process A: ONE long-lived module instance, exactly like a real tick that
# calls save_state() more than once as process_one() works through the queue.
m_a = load_module("orq_a")
state_a = m_a.load_state()

# A's FIRST save: touches K only.
state_a["prs"][K_KEY] = {"head_sha": "k-v0", "last_status": "processed"}
m_a.save_state(state_a)

after_first = json.loads(STATE_FILE.read_text())
check("double_save.first_save_writes_k",
      after_first["prs"][K_KEY].get("last_status") == "processed",
      after_first["prs"].get(K_KEY))

# MEANWHILE: an independent external process (mayor's --release-hold, or
# another tick) loads fresh -- its own baseline is set from what A's first
# save just wrote -- changes K again, and saves cleanly.
m_ext = load_module("orq_ext")
state_ext = m_ext.load_state()
state_ext["prs"][K_KEY] = {"head_sha": "k-v0", "last_status": "released_by_mayor"}
m_ext.save_state(state_ext)

mid_disk = json.loads(STATE_FILE.read_text())
check("double_save.external_writer_lands",
      mid_disk["prs"][K_KEY].get("last_status") == "released_by_mayor",
      mid_disk["prs"].get(K_KEY))

# A's SECOND save: touches J only. state_a["prs"][K_KEY] in memory is still
# A's own first-save value ("processed") -- A never re-read or re-touched K
# between its two saves, exactly like a tick's process_one loop moving on to
# the next PR without looping back.
state_a["prs"][J_KEY] = {"head_sha": "j-v0", "last_status": "processed"}
m_a.save_state(state_a)

final = json.loads(STATE_FILE.read_text())
# THE REGRESSION (gm-au128r Bug #1): without advancing _STATE_BASELINE after
# the first save, K stays "changed vs the load-time baseline" forever in A's
# eyes, so A's second save blindly rewrites its own stale "processed" value
# over the external writer's "released_by_mayor" -- even though A itself
# never touched K again.
check("double_save.external_write_survives_second_save",
      final["prs"][K_KEY].get("last_status") == "released_by_mayor",
      final["prs"].get(K_KEY))
# A's own second-save write (J) must still land -- this is a merge, not a
# blanket "process A can never write anything on a second save".
check("double_save.second_save_own_write_lands",
      final["prs"][J_KEY].get("last_status") == "processed",
      final["prs"].get(J_KEY))

print()
print(f"queue-state-double-save: {'all passed' if not fails else str(fails) + ' FAILED'}")
sys.exit(1 if fails else 0)
PY
if [[ $? -eq 0 ]]; then
    record_pass "state-save-double-save-baseline-advance"
else
    record_fail "state-save-double-save-baseline-advance" "see python assertions above"
fi

# --- (3): tick lock mutual exclusion + release-on-close, function level ------
LOCK_ROOT="$(mpr_test_tmpdir queue-tick-lock)" python3 - "$SCRIPT" <<'PY'
import importlib.util, os, pathlib, sys

ROOT = pathlib.Path(os.environ["LOCK_ROOT"])
os.environ["GC_CITY_ROOT"] = str(ROOT)

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

fails = 0
def check(name, cond, detail=""):
    global fails
    if cond:
        print(f"  ok   {name}")
    else:
        print(f"  FAIL {name} — {detail}")
        fails += 1

fh1 = m._try_acquire_tick_lock()
check("lock.first_acquire_succeeds", fh1 is not None)

fh2 = m._try_acquire_tick_lock()
check("lock.second_acquire_denied_while_held", fh2 is None)

fh1.close()
fh3 = m._try_acquire_tick_lock()
check("lock.reacquire_after_close_succeeds", fh3 is not None)
if fh3 is not None:
    fh3.close()

print()
print(f"queue-tick-lock(function): {'all passed' if not fails else str(fails) + ' FAILED'}")
sys.exit(1 if fails else 0)
PY
if [[ $? -eq 0 ]]; then
    record_pass "tick-lock-function"
else
    record_fail "tick-lock-function" "see python assertions above"
fi

# --- (4): tick lock wired into main(), CLI level ------------------------------
# Deterministic cross-process contention via flock(1) + a FIFO handshake (the
# same idiom test-run-lock.sh uses) — no sleeps, no timing flakiness.
CLI_ROOT="$(mpr_test_tmpdir queue-tick-lock-cli)"
CLI_STATE_DIR="$CLI_ROOT/.gc/state/maintainer-pr-review"
mkdir -p "$CLI_STATE_DIR"
TICK_LOCK_FILE="$CLI_STATE_DIR/order-queue-tick.lock"
STATE_FILE_CLI="$CLI_STATE_DIR/order-queue-state.json"
cat > "$STATE_FILE_CLI" <<'JSON'
{"prs": {}}
JSON
BEFORE_SHA="$(sha256sum "$STATE_FILE_CLI" | cut -d' ' -f1)"

READY="$CLI_ROOT/ready.fifo"; RELEASE="$CLI_ROOT/release.fifo"
mkfifo "$READY" "$RELEASE"

# Env below keeps the CLI invocations fully hermetic/offline: an unmaintained
# repo scope means queued_prs()'s per-repo loop body never runs (no gh calls
# at all), and a forced maintainer login skips the `gh api user` fallback
# maintainer_login() would otherwise attempt.
( exec 200>"$TICK_LOCK_FILE"; flock -x 200; echo up > "$READY"; read -r _ < "$RELEASE" ) &
HOLDER_JOB=$!
read -r _ < "$READY"

CONTENDED_OUT="$(GC_CITY_ROOT="$CLI_ROOT" \
    MAINTAINER_PR_REVIEW_REPOS="nonexistent-owner/nonexistent-repo-gm-ub41r0" \
    MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="test-bot" \
    python3 "$SCRIPT" 2>&1)"
CONTENDED_RC=$?

printf 'go\n' > "$RELEASE"
wait "$HOLDER_JOB" 2>/dev/null

if [[ "$CONTENDED_RC" -eq 0 ]] && grep -q "tick already running" <<<"$CONTENDED_OUT"; then
    record_pass "tick-lock-cli-denied-message"
else
    record_fail "tick-lock-cli-denied-message" "rc=$CONTENDED_RC out=$CONTENDED_OUT"
fi

AFTER_SHA="$(sha256sum "$STATE_FILE_CLI" | cut -d' ' -f1)"
if [[ "$AFTER_SHA" == "$BEFORE_SHA" ]]; then
    record_pass "tick-lock-cli-denied-touches-no-state"
else
    record_fail "tick-lock-cli-denied-touches-no-state" "state file changed while lock was denied"
fi

# --check must stay completely ungated by the tick lock — held or not.
( exec 200>"$TICK_LOCK_FILE"; flock -x 200; echo up > "$READY"; read -r _ < "$RELEASE" ) &
HOLDER_JOB2=$!
read -r _ < "$READY"

CHECK_OUT="$(GC_CITY_ROOT="$CLI_ROOT" \
    MAINTAINER_PR_REVIEW_REPOS="nonexistent-owner/nonexistent-repo-gm-ub41r0" \
    MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="test-bot" \
    python3 "$SCRIPT" --check 2>&1)"

printf 'go\n' > "$RELEASE"
wait "$HOLDER_JOB2" 2>/dev/null

if ! grep -q "tick already running" <<<"$CHECK_OUT"; then
    record_pass "tick-lock-does-not-gate-check"
else
    record_fail "tick-lock-does-not-gate-check" "out=$CHECK_OUT"
fi

echo
echo "queue-state-save-merge: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
