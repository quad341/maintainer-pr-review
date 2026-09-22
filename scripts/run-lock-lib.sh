#!/usr/bin/env bash
#
# run-lock-lib.sh — per-PR run lock for the maintainer-pr-review orchestrator
# (gm-68f0gw).
#
# WHY THIS EXISTS
#   mpr can spawn TWO concurrent run-pr processes for the SAME PR. Observed on
#   gastownhall/gascity#1149 (2026-05-22): run-dirs 20260522T161240Z and
#   ...161257Z, 17s apart — one enabled GitHub auto-merge (PR merged cleanly),
#   the other's executor failed and recommended a human-hold. Net: mpr held a
#   PR that had already merged.
#
#   Root cause is a time-of-check/time-of-use race in the queue dispatcher with
#   NO run-level backstop:
#     - orders/maintainer-pr-review-queue.toml runs on a cooldown trigger with
#       interval=30m but timeout=45m. timeout > interval is a structural
#       overlap window.
#     - scripts/order-review-queue.py picks ONE due PR per tick and records
#       last_attempt_ts only AFTER `gc maintainer-pr-review run-pr` RETURNS
#       (a blocking subprocess that takes minutes). Any second tick that fires
#       inside that window re-picks the same PR as "due" and spawns a second
#       run. Manual `gc maintainer-pr-review run-pr` and stack recursion are
#       additional spawn paths the dispatcher can't see at all.
#
#   This lib is the authoritative backstop: at most one live run-pr per PR,
#   regardless of how the run was spawned.
#
# MECHANISM
#   flock(2) advisory lock on a per-PR lock file, held for the lifetime of the
#   run-pr process via an open file descriptor. The kernel releases the lock
#   automatically when the process (and any children that inherited the FD)
#   exits, so a crashed or `timeout`-killed run NEVER leaves a stale lock —
#   the reason we use flock rather than a mkdir/PID-file lock that would need
#   liveness probing. Acquisition is non-blocking (flock -n): a second
#   concurrent run is denied INSTANTLY and bows out (run-pr.sh exits
#   EX_TEMPFAIL 75; see the dispatcher's SKIP_DUPLICATE_RUN handling) rather
#   than blocking for the order's 45m timeout.
#
# CONTRACT
#   - One lock per (owner, repo, PR), co-located with the run artifacts at
#     <artifact_root>/<owner>-<repo>/pr-<N>/run.lock. run-pr.sh and
#     review-pr.sh resolve ARTIFACT_ROOT identically (default
#     .gc/maintainer-pr-review, CWD-relative); every automated spawn shares
#     cwd=CITY (the dispatcher's subprocess cwd), so both ticks compute the
#     same lock path.
#   - The lock guards CONCURRENCY only — one LIVE run per PR. It is NOT an
#     idempotency/seen marker: a fresh run after this one exits is expected
#     and correct (the dispatcher's per-head `last_status=processed` state is
#     what prevents needless re-review across time, not this lock).
#   - A cross-CWD manual invocation (different ARTIFACT_ROOT) computes a
#     different lock path and is intentionally NOT serialized against the
#     queue — same boundary as GC_MPR_ALLOW_UNMAINTAINED's "local
#     experimentation" escape hatch. The automated paths that caused the
#     incident all share cwd=CITY and ARE serialized.
#
# FUNCTIONS
#   mpr_run_lock_path <artifact_root> <owner> <repo> <pr>
#       Print the lock file path (absolute when the parent dir is creatable).
#       Creates the per-PR parent directory as a side effect.
#   mpr_acquire_run_lock <lock_file> <fd_out_var> [holder_label]
#       Open <lock_file> on a fresh FD and flock -n it. On success: assign the
#       FD number to the caller's <fd_out_var> (keep it open to hold the
#       lock), stamp "<pid> <iso8601-utc> <holder_label>" into the file for
#       diagnostics, return 0. If the lock is already held: close the FD,
#       leave the file untouched, return 1. Return 2 on open failure.
#   mpr_run_lock_describe <lock_file>
#       Best-effort: print the recorded holder line (pid/started/label), or
#       empty if unreadable. NOT AUTHORITATIVE — it reports the process that
#       last ACQUIRED the lock, which is not always the one holding it now
#       (gm-9b1ej; see "WHO ACTUALLY HOLDS IT" below). Never build a refusal
#       message from this alone; use mpr_describe_run_lock_denial.
#   mpr_run_lock_holder_pids <lock_file> [self_pid]
#       Print the pid of every LIVE process that currently has the lock file's
#       inode open, one per line. Return 0 if any were found, 1 if none.
#   mpr_describe_run_lock_denial <lock_file>
#       Human-facing "held by ..." phrase for a denied acquisition, built only
#       from VERIFIED holders. Never prints an unverified pid.
#   mpr_release_run_lock <fd>
#       Explicitly release + close the FD. Normally unnecessary — process exit
#       releases the lock — but useful in tests and tight loops.
#   mpr_run_without_lock_fds <cmd...>
#       Run <cmd...> with this run's inherited lock descriptors CLOSED. Use for
#       any spawn that is NOT working on this PR (see "ORPHAN RECLAMATION").
#   mpr_reap_run_lock_orphans <lock_file> [max_age_s] [grace_s]
#       Reclaim a lock held only by orphaned children of a dead run. Returns 0
#       only when the lock is VERIFIED free afterwards; 1 (with a reason on
#       stderr) in every other case, including every refusal.
#
# ORPHAN RECLAMATION (gm-uapvs)
#   The inheritance described above has a second consequence beyond a confusing
#   diagnostic: it is UNBOUNDED. When run-pr is SIGKILLed (systemd-oomd, #4658)
#   any surviving child keeps the PR locked with nothing to bound how long, and
#   every later run on that PR exits 75 forever. The lock is doing exactly what
#   it was asked to; nobody is left to release it.
#
#   The judgement call, and it is not obvious: while a child is still executing,
#   the PR arguably IS still being worked on, so holding the lock is CORRECT.
#   What makes an orphan different is that its acquirer is dead — no decision
#   file will be written, nothing will publish, the dispatcher has moved on — so
#   the work is unclaimable by construction. We reclaim it, but only after
#   max_age_s, to step around the "acquirer just died, child is mid-write"
#   window rather than killing on sight.
#
#   Two spawn classes inherit the descriptor, and they need OPPOSITE treatment:
#     - Backgrounded verifiers (run_qwen_verifier &, run_codex_verifier &) are
#       the #4658 shape. These are what the reaper reclaims.
#     - The recursive `gc maintainer-pr-review run-pr` for a stack PARENT is a
#       full, legitimate run for a DIFFERENT PR that would otherwise hold this
#       PR's lock for its entire lifetime. Reaping must never kill that, so it
#       is fixed at the source with mpr_run_without_lock_fds instead.
#   Closing it there buys the reaper a clean invariant — a run-pr process is
#   never a holder of another PR's lock — which is why "never kill a run-pr" is
#   an absolute rule below rather than a heuristic. (A run-pr for the SAME PR
#   cannot be a holder either: it would have been denied at acquisition.)
#
#   Two safety properties of the implementation, both load-bearing:
#     - The kill set comes from the /proc inode sweep, NEVER from the pid
#       recorded in the file, so pid reuse cannot make us kill a bystander.
#     - Killing every holder covers the whole orphan TREE without walking it: a
#       grandchild that inherited the FD is itself a holder, so it is in the set.
#
#   ACCEPTED TRADEOFF: the sweep finds every process with the inode OPEN, which
#   is not quite the same set as "holds the flock" — /proc cannot distinguish
#   them. A human reading the file at the exact moment of a reap would be in the
#   kill set too. That window is one sweep wide, it can only be reached when the
#   lock is genuinely held by a dead run's orphan (precondition 1), and both
#   documented ways to inspect a lock — `flock -n <file> -c true` and
#   `fuser -v <file>` — exit immediately. Narrowing it further would mean
#   guessing from comm/cmdline, which is exactly the kind of heuristic this
#   library avoids. If a kill is refused (EPERM) the final probe still shows the
#   lock held and the reap reports failure rather than claiming success.
#
# WHO ACTUALLY HOLDS IT (gm-9b1ej)
#   flock(2) belongs to the OPEN FILE DESCRIPTION, not to a process. A child
#   that inherited $MPR_RUN_LOCK_FD keeps the lock alive after its parent dies.
#   On gastownhall/gascity#4658 the parent was OOM-killed mid
#   `make test-fast-parallel`, a child survived holding the descriptor, and the
#   refusal message named the dead parent's pid — which read as a stale lock
#   and led to the anchor file being deleted by hand. That is UNSAFE: the next
#   run creates a fresh file and flocks THAT, so two runs can then execute on
#   the same PR — the exact race this lock exists to prevent (gascity#1149).
#   Never `rm` a run.lock; probe it with `flock -n <file> -c true` instead.
#
#   /proc/locks CANNOT answer "who holds it" here, and this is a trap worth
#   spelling out because it is the obvious-looking approach. We acquire via
#   flock(1) on an inherited FD, so the kernel records fl_pid = the TRANSIENT
#   flock(1) helper, which has already exited. Measured 2026-08-03 on a
#   healthy, live lock: real holder pid 631513 (alive), /proc/locks fl_pid
#   631516 (dead). A /proc/locks-based diagnostic would report a dead pid 100%
#   of the time, including for perfectly healthy locks.
#
#   The answerable question is "which live processes have this inode open" —
#   what fuser(1) does. mpr_run_lock_holder_pids does it as a pure-bash
#   /proc/<pid>/fd sweep: no psmisc dependency, no subprocess per descriptor,
#   and it matches on dev+inode rather than path so a REPLACED anchor file is
#   never mis-attributed to the holder of the old inode.
#
# Sourced by commands/run-pr.sh and directly by tests/test-run-lock.sh.

# Compute the per-PR lock file path. Creates the parent dir so the caller can
# open the file immediately.
mpr_run_lock_path() {
    local artifact_root="$1" owner="$2" repo="$3" pr="$4"
    local dir="${artifact_root}/${owner}-${repo}/pr-${pr}"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/run.lock\n' "$abs"
}

# Acquire the per-PR lock non-blocking. See header for the return contract.
mpr_acquire_run_lock() {
    local lock_file="$1"
    # nameref to the caller's FD variable. Internal locals are prefixed _mpr_
    # so a caller variable named e.g. `fd` cannot collide with the nameref
    # (bash would otherwise resolve it as a circular reference).
    local -n _mpr_fd_out="$2"
    local _mpr_holder_label="${3:-}"
    local _mpr_fd

    # Open read-write WITHOUT truncation (<>): a losing acquirer must not clobber
    # the winner's holder line. Creates the file if absent.
    exec {_mpr_fd}<>"$lock_file" || return 2

    if flock -n "$_mpr_fd"; then
        # We hold it. Stamp diagnostics via a separate truncating write so a
        # previous dead holder's line is replaced. flock is on the inode, so a
        # second FD here doesn't affect the lock we hold on $_mpr_fd.
        printf '%s %s %s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_mpr_holder_label" >"$lock_file" 2>/dev/null || true
        _mpr_fd_out="$_mpr_fd"
        return 0
    fi

    # Held by someone else — drop our FD and report denied.
    exec {_mpr_fd}>&- || true
    return 1
}

# Print the recorded holder line, best-effort. This is what the ACQUIRER
# stamped; see "WHO ACTUALLY HOLDS IT" in the header before using it as a
# diagnostic — it can name a process that is long dead while the lock is
# genuinely held.
mpr_run_lock_describe() {
    local lock_file="$1"
    [[ -r "$lock_file" ]] || { printf '\n'; return 0; }
    local line=""
    IFS= read -r line <"$lock_file" 2>/dev/null || true
    printf '%s\n' "$line"
}

# Print the pid of every live process holding the lock file's inode open, one
# per line. Returns 0 if at least one was found, 1 if none. Excludes the
# caller (or <self_pid>) so a transient self-open is never reported as the
# holder.
mpr_run_lock_holder_pids() {
    local _mpr_lock="$1" _mpr_self="${2:-$$}"
    [[ -e "$_mpr_lock" ]] || return 1
    local _mpr_pd _mpr_pid _mpr_fd _mpr_hit=1
    for _mpr_pd in /proc/[0-9]*; do
        _mpr_pid="${_mpr_pd#/proc/}"
        [[ "$_mpr_pid" == "$_mpr_self" ]] && continue
        for _mpr_fd in "$_mpr_pd"/fd/*; do
            # -ef is a bash BUILTIN (same dev+inode, symlinks resolved), so the
            # whole sweep costs zero subprocesses. Unreadable /proc entries
            # (other users, or a pid that exited mid-scan) and the unmatched
            # glob itself simply compare false.
            [[ "$_mpr_fd" -ef "$_mpr_lock" ]] || continue
            printf '%s\n' "$_mpr_pid"
            _mpr_hit=0
            break
        done
    done
    return "$_mpr_hit"
}

# Read a pid's comm, best-effort. Builtin read — no subprocess.
#
# The braces are load-bearing. Redirections apply left to right, so with
# `read < /proc/N/comm 2>/dev/null` the INPUT redirect is attempted before
# stderr is silenced, and a pid that exited mid-sweep prints a raw
# "No such file or directory" from the shell itself. Wrapping the command in a
# group whose stderr is already redirected suppresses it with no subprocess.
mpr_pid_comm() {
    local _mpr_c=""
    { read -r _mpr_c <"/proc/$1/comm"; } 2>/dev/null || _mpr_c=""
    printf '%s\n' "${_mpr_c:-?}"
}

# Build the human-facing "held by ..." phrase for a DENIED acquisition.
#
# Contract: never emit a pid we have not verified is alive and holding the
# inode. The recorded line contributes only context (when the run started,
# which PR it was for) and is always attributed to the run that TOOK the lock,
# never asserted to be the current holder.
mpr_describe_run_lock_denial() {
    local _mpr_lock="$1"
    local _mpr_rpid="" _mpr_rstart="" _mpr_rlabel=""
    read -r _mpr_rpid _mpr_rstart _mpr_rlabel \
        < <(mpr_run_lock_describe "$_mpr_lock") 2>/dev/null || true

    # Context clause describing the run that stamped the file, if it said anything.
    local _mpr_origin=""
    [[ -n "$_mpr_rstart" ]] && _mpr_origin="started $_mpr_rstart"
    if [[ -n "$_mpr_rlabel" ]]; then
        [[ -n "$_mpr_origin" ]] && _mpr_origin="$_mpr_origin, "
        _mpr_origin="${_mpr_origin}${_mpr_rlabel}"
    fi

    local -a _mpr_holders=()
    mapfile -t _mpr_holders < <(mpr_run_lock_holder_pids "$_mpr_lock") 2>/dev/null || true

    if (( ${#_mpr_holders[@]} == 0 )); then
        # Nothing live has it open. Either the holder is invisible to us
        # (different uid) or it exited between the denial and this diagnostic.
        # Distinguish those, because the first may be a real leak and the
        # second is a benign race. Probing by path is non-destructive.
        if flock -n "$_mpr_lock" -c true 2>/dev/null; then
            printf 'another process — already released; this denial raced its exit\n'
        elif [[ -n "$_mpr_rpid" ]]; then
            printf 'another process — holder not identifiable via /proc (the run that took the lock, pid %s%s, is not alive)\n' \
                "$_mpr_rpid" "${_mpr_origin:+, $_mpr_origin}"
        else
            printf 'another process — holder not identifiable via /proc\n'
        fi
        return 0
    fi

    # Is the process that stamped the file among the live holders?
    local _mpr_p _mpr_recorded_holds=0
    for _mpr_p in "${_mpr_holders[@]}"; do
        [[ "$_mpr_p" == "$_mpr_rpid" ]] && { _mpr_recorded_holds=1; break; }
    done

    if (( _mpr_recorded_holds )); then
        # Normal, healthy case: the run that took the lock still holds it.
        printf 'pid %s (%s)%s\n' \
            "$_mpr_rpid" "$(mpr_pid_comm "$_mpr_rpid")" "${_mpr_origin:+, $_mpr_origin}"
        return 0
    fi

    # Inherited-descriptor case: the acquirer is gone, a survivor holds the FD.
    local _mpr_list="" _mpr_shown=0
    for _mpr_p in "${_mpr_holders[@]}"; do
        (( _mpr_shown >= 4 )) && { _mpr_list="$_mpr_list, +$(( ${#_mpr_holders[@]} - _mpr_shown )) more"; break; }
        [[ -n "$_mpr_list" ]] && _mpr_list="$_mpr_list, "
        _mpr_list="${_mpr_list}pid ${_mpr_p} ($(mpr_pid_comm "$_mpr_p"))"
        _mpr_shown=$(( _mpr_shown + 1 ))
    done
    if [[ -n "$_mpr_rpid" ]]; then
        printf '%s — inherited descriptor: the run that took the lock (pid %s%s) is gone, but a surviving child still holds it open\n' \
            "$_mpr_list" "$_mpr_rpid" "${_mpr_origin:+, $_mpr_origin}"
    else
        printf '%s\n' "$_mpr_list"
    fi
}

# Explicitly release + close the lock FD.
mpr_release_run_lock() {
    local _mpr_fd="$1"
    [[ -n "$_mpr_fd" ]] || return 0
    flock -u "$_mpr_fd" 2>/dev/null || true
    exec {_mpr_fd}>&- 2>/dev/null || true
}

# ---------------- orphan reclamation (gm-uapvs) ----------------

# Run <cmd...> with this run's lock descriptors CLOSED, so the child cannot keep
# them alive after we die. Use it for any spawn that is NOT work on this PR —
# above all the recursive run-pr for a stack parent, which is a full run for a
# DIFFERENT PR and would otherwise hold this PR's lock for its whole lifetime.
#
# Why a function rather than an inline `cmd {MPR_RUN_LOCK_FD}>&-` at each call
# site: when the lock is disabled (GC_MPR_NO_RUN_LOCK=1) the FD variable is
# EMPTY, and `{EMPTY}>&-` is a fatal "ambiguous redirect" that would stop the
# command running at all. Verified on bash 5.3.9. The branches below are that
# guard, in one place.
mpr_run_without_lock_fds() {
    if [[ -n "${MPR_RUN_LOCK_FD:-}" && -n "${MPR_GLOBAL_SLOT_FD:-}" ]]; then
        "$@" {MPR_RUN_LOCK_FD}>&- {MPR_GLOBAL_SLOT_FD}>&-
    elif [[ -n "${MPR_RUN_LOCK_FD:-}" ]]; then
        "$@" {MPR_RUN_LOCK_FD}>&-
    elif [[ -n "${MPR_GLOBAL_SLOT_FD:-}" ]]; then
        "$@" {MPR_GLOBAL_SLOT_FD}>&-
    else
        "$@"
    fi
}

# Epoch seconds at which the lock was ACQUIRED. Prefers the ISO8601 field the
# acquirer stamped; falls back to the file's mtime, which the same truncating
# write sets. Prints nothing and returns 1 when neither is readable — callers
# MUST treat that as "unknown" and refuse, never as 0 (which would read as
# 1970 and make every lock instantly reapable).
mpr_run_lock_acquired_epoch() {
    local _mpr_lock="$1" _mpr_rpid="" _mpr_rstart="" _mpr_epoch=""
    [[ -e "$_mpr_lock" ]] || return 1
    read -r _mpr_rpid _mpr_rstart _ \
        < <(mpr_run_lock_describe "$_mpr_lock") 2>/dev/null || true
    [[ -n "$_mpr_rstart" ]] && _mpr_epoch="$(date -d "$_mpr_rstart" +%s 2>/dev/null || true)"
    [[ -n "$_mpr_epoch" ]] || _mpr_epoch="$(stat -c %Y "$_mpr_lock" 2>/dev/null || true)"
    [[ -n "$_mpr_epoch" ]] || return 1
    printf '%s\n' "$_mpr_epoch"
}

# Full argv of a pid as a space-joined string, best-effort. mapfile -d '' splits
# on the NULs /proc uses, so this costs no subprocess and — unlike reading
# comm — sees the whole command line, which is the only place `run-pr` appears.
# (Braces as in mpr_pid_comm: silence the redirect failure for a pid that
# exited mid-sweep, which is routine during a reap.)
mpr_pid_cmdline() {
    local -a _mpr_argv=()
    { mapfile -d '' -t _mpr_argv < "/proc/$1/cmdline"; } 2>/dev/null || true
    printf '%s\n' "${_mpr_argv[*]:-}"
}

# Parent pid of <pid>, from /proc/<pid>/status. Read the PPid: line rather than
# field 4 of /proc/<pid>/stat: comm is embedded there in parentheses and may
# itself contain spaces or parens, which silently shifts the field offsets.
#
# Retried, because a bare read here is not reliable: this library forks
# constantly, and a `read` interrupted by SIGCHLD fails without the process
# having gone anywhere. Measured at ~1% of walks on a live ancestor chain, which
# is more than enough to make a protection check flap. The retry loop stops
# early if the pid really did exit.
mpr_pid_ppid() {
    local _mpr_k _mpr_v _mpr_try
    for (( _mpr_try = 0; _mpr_try < 3; _mpr_try++ )); do
        {
            while read -r _mpr_k _mpr_v _; do
                if [[ "$_mpr_k" == "PPid:" ]]; then printf '%s\n' "$_mpr_v"; return 0; fi
            done < "/proc/$1/status"
        } 2>/dev/null
        [[ -e "/proc/$1/status" ]] || return 1
    done
    return 1
}

# True when <pid> is this process or one of its ancestors — i.e. must not be
# killed. Start the walk at <from_pid> instead of self if given.
#
# FAILS SAFE: if the ancestor chain cannot be resolved, this reports PROTECTED.
# We cannot then prove the pid is NOT an ancestor, and refusing a reap merely
# leaves a lock held until the next tick, whereas a wrong answer here kills our
# own supervisor.
mpr_pid_is_self_or_ancestor() {
    local _mpr_target="$1" _mpr_cur="${2:-$$}" _mpr_hops=0
    while [[ -n "$_mpr_cur" && "$_mpr_cur" != "0" ]]; do
        [[ "$_mpr_cur" == "$_mpr_target" ]] && return 0
        (( ++_mpr_hops > 64 )) && return 0   # /proc cannot loop; if it somehow
                                             # does, protect rather than kill
        _mpr_cur="$(mpr_pid_ppid "$_mpr_cur")" || return 0
    done
    return 1
}

# Reclaim a lock held only by orphaned children of a dead run.
#
# Returns 0 ONLY when the lock is verified free afterwards. Every other path
# returns 1 and prints why on stderr — a refusal is a normal outcome here, not
# an error, and the caller simply proceeds with its existing denial handling.
#
# All five preconditions must hold; they are checked cheapest-first:
#   1. the file exists and is genuinely held (probed by path — never rm it)
#   2. at least one holder is visible in /proc
#   3. the recorded acquirer is NOT among the live holders, i.e. it is dead
#   4. the lock is at least <max_age_s> old
#   5. no holder is protected (self, an ancestor of self, or a live run-pr)
mpr_reap_run_lock_orphans() {
    local _mpr_lock="$1"
    local _mpr_max_age="${2:-${MPR_RUN_LOCK_ORPHAN_MAX_AGE_S:-5400}}"
    local _mpr_grace="${3:-${MPR_RUN_LOCK_ORPHAN_GRACE_S:-5}}"

    [[ -e "$_mpr_lock" ]] || {
        printf 'mpr-reap: no lock file at %s\n' "$_mpr_lock" >&2; return 1; }

    # 1. Held at all? Probing BY PATH is non-destructive. Deleting the anchor
    #    would let the next run flock a fresh inode and two runs execute on the
    #    same PR — the race the lock exists to prevent (gascity#1149).
    if flock -n "$_mpr_lock" -c true 2>/dev/null; then
        printf 'mpr-reap: %s is not held; nothing to reclaim\n' "$_mpr_lock" >&2
        return 1
    fi

    # 2. Verified holders only.
    local -a _mpr_holders=()
    mapfile -t _mpr_holders < <(mpr_run_lock_holder_pids "$_mpr_lock") 2>/dev/null || true
    if (( ${#_mpr_holders[@]} == 0 )); then
        printf 'mpr-reap: refusing — %s is held but no holder is visible in /proc (another uid, or it exited mid-probe). Nothing to kill, and the anchor must not be removed.\n' \
            "$_mpr_lock" >&2
        return 1
    fi

    # 3. Orphan state: the run that took the lock must be gone. Note this reads
    #    the recorded pid ONLY to decide healthy-vs-orphaned; it never enters
    #    the kill set, so pid reuse cannot redirect a kill onto a bystander.
    local _mpr_rpid="" _mpr_rstart="" _mpr_rlabel="" _mpr_p
    read -r _mpr_rpid _mpr_rstart _mpr_rlabel \
        < <(mpr_run_lock_describe "$_mpr_lock") 2>/dev/null || true
    if [[ -z "$_mpr_rpid" ]]; then
        printf 'mpr-reap: refusing — %s records no acquirer, so a healthy run and an orphan are indistinguishable\n' \
            "$_mpr_lock" >&2
        return 1
    fi
    for _mpr_p in "${_mpr_holders[@]}"; do
        if [[ "$_mpr_p" == "$_mpr_rpid" ]]; then
            printf 'mpr-reap: refusing — the run that took %s (pid %s%s) is alive and still holds it: a healthy in-flight run\n' \
                "$_mpr_lock" "$_mpr_rpid" "${_mpr_rlabel:+, $_mpr_rlabel}" >&2
            return 1
        fi
    done

    # 4. Age bound. Default 5400s = 2x the queue order's 45m timeout, so a run
    #    that merely died late is well clear of it.
    local _mpr_acq _mpr_age
    if ! _mpr_acq="$(mpr_run_lock_acquired_epoch "$_mpr_lock")" || [[ -z "$_mpr_acq" ]]; then
        printf 'mpr-reap: refusing — cannot determine when %s was acquired\n' "$_mpr_lock" >&2
        return 1
    fi
    _mpr_age=$(( ${EPOCHSECONDS:-$(date +%s)} - _mpr_acq ))
    if (( _mpr_age < _mpr_max_age )); then
        printf 'mpr-reap: not yet — %s is orphaned (acquirer pid %s is dead) but only %ds old; reclaiming at %ds\n' \
            "$_mpr_lock" "$_mpr_rpid" "$_mpr_age" "$_mpr_max_age" >&2
        return 1
    fi

    # 5. Protected holders. A protected holder refuses the WHOLE reap: skipping
    #    it and killing the rest would leave the lock held anyway, so a partial
    #    kill is pure downside.
    local -a _mpr_kill=()
    local _mpr_cl
    for _mpr_p in "${_mpr_holders[@]}"; do
        if mpr_pid_is_self_or_ancestor "$_mpr_p"; then
            printf 'mpr-reap: refusing — pid %s holds %s and is this process or one of its ancestors\n' \
                "$_mpr_p" "$_mpr_lock" >&2
            return 1
        fi
        _mpr_cl="$(mpr_pid_cmdline "$_mpr_p")"
        if [[ "$_mpr_cl" == *run-pr.sh* || "$_mpr_cl" == *" run-pr "* || "$_mpr_cl" == *" run-pr" ]]; then
            printf 'mpr-reap: refusing — pid %s is a live run-pr holding %s (%s). It can only be a run for a DIFFERENT PR, since a same-PR run would have been denied at acquisition, so killing it would destroy legitimate work. Close the descriptor at that spawn site with mpr_run_without_lock_fds instead.\n' \
                "$_mpr_p" "$_mpr_lock" "$_mpr_cl" >&2
            return 1
        fi
        _mpr_kill+=("$_mpr_p")
    done

    # Reclaim. Killing every holder covers the whole orphan tree without walking
    # it: a grandchild that inherited the FD is itself a holder.
    local _mpr_desc=""
    for _mpr_p in "${_mpr_kill[@]}"; do
        _mpr_desc="${_mpr_desc:+$_mpr_desc, }pid ${_mpr_p} ($(mpr_pid_comm "$_mpr_p"))"
    done
    printf 'mpr-reap: %s has been held for %ds by %d orphaned child(ren) of dead run pid %s%s — the run is over and nothing will consume their output. Terminating: %s\n' \
        "$_mpr_lock" "$_mpr_age" "${#_mpr_kill[@]}" "$_mpr_rpid" \
        "${_mpr_rlabel:+, $_mpr_rlabel}" "$_mpr_desc" >&2

    kill -TERM "${_mpr_kill[@]}" 2>/dev/null || true
    local _mpr_i
    for (( _mpr_i = 0; _mpr_i <= _mpr_grace; _mpr_i++ )); do
        if flock -n "$_mpr_lock" -c true 2>/dev/null; then
            printf 'mpr-reap: reclaimed %s (SIGTERM)\n' "$_mpr_lock" >&2
            return 0
        fi
        (( _mpr_i < _mpr_grace )) && sleep 1
    done

    kill -KILL "${_mpr_kill[@]}" 2>/dev/null || true
    for (( _mpr_i = 0; _mpr_i < 10; _mpr_i++ )); do
        if flock -n "$_mpr_lock" -c true 2>/dev/null; then
            printf 'mpr-reap: reclaimed %s (SIGKILL)\n' "$_mpr_lock" >&2
            return 0
        fi
        sleep 0.2
    done

    printf 'mpr-reap: %s is STILL held after killing every visible holder — a holder we cannot see or cannot signal is keeping it open. Leaving the lock alone.\n' \
        "$_mpr_lock" >&2
    return 1
}

# Reap orphans off <lock_file> and, if that succeeded, take the lock. Returns 0
# only when this process now HOLDS it, with the FD in <fd_out_var>.
#
# The re-acquire is deliberately a single attempt, not a loop: if another run
# takes the lock in the gap, that run is alive and we are the duplicate — which
# is exactly the case the lock exists to decide, so we defer to it.
mpr_reclaim_orphaned_run_lock() {
    local _mpr_rl_lock="$1" _mpr_rl_out="$2" _mpr_rl_label="${3:-}"
    mpr_reap_run_lock_orphans "$_mpr_rl_lock" || return 1
    if ! mpr_acquire_run_lock "$_mpr_rl_lock" "$_mpr_rl_out" "$_mpr_rl_label"; then
        printf 'mpr-reap: reclaimed %s but another run took it first; deferring to that run\n' \
            "$_mpr_rl_lock" >&2
        return 1
    fi
    printf 'mpr-reap: reclaimed and re-acquired %s%s\n' \
        "$_mpr_rl_lock" "${_mpr_rl_label:+ for $_mpr_rl_label}" >&2
    return 0
}

# Acquire one of <max> global concurrency slots (citywide mpr run cap),
# non-blocking. The per-PR lock above only stops SAME-PR doubles; this bounds
# the TOTAL number of concurrent run-pr processes so a burst of distinct-PR runs
# can't (a) overload cloud rate limits -> 429 cascades, or (b) on a shared
# CPU/GPU power-budget APU (Strix Halo), peg the CPU and starve the local-qwen
# GPU of the boost headroom it needs. Slots live at <slot_dir>/slot-<i>.lock;
# flock(2) on the held FD releases automatically on exit (crash/timeout-safe,
# same as the per-PR lock). Returns 0 with the held FD in <fd_out_var> on
# success; 1 if all <max> slots are currently held (caller should EX_TEMPFAIL).
mpr_acquire_global_slot() {
    local _mpr_slot_dir="$1"
    local _mpr_max="$2"
    local -n _mpr_slot_fd_out="$3"
    local _mpr_i _mpr_slot _mpr_sfd
    mkdir -p "$_mpr_slot_dir" 2>/dev/null || return 1
    for (( _mpr_i = 0; _mpr_i < _mpr_max; _mpr_i++ )); do
        _mpr_slot="$_mpr_slot_dir/slot-${_mpr_i}.lock"
        exec {_mpr_sfd}<>"$_mpr_slot" || continue
        if flock -n "$_mpr_sfd"; then
            printf '%s %s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$_mpr_slot" 2>/dev/null || true
            _mpr_slot_fd_out="$_mpr_sfd"
            return 0
        fi
        exec {_mpr_sfd}>&- || true
    done
    return 1
}

# Same orphan problem, worse failure mode (gm-uapvs). A slot is held by the same
# kind of inheritable descriptor, so an orphaned child leaks one PERMANENTLY —
# and a leaked slot lowers MPR_MAX_CONCURRENT for the whole city until enough of
# them accumulate that no run can start at all. Sweep every slot for orphans,
# then retry the acquisition once. Returns 0 with the held FD in <fd_out_var>.
#
# Reaping a slot is safe for the same reason as a per-PR lock, in both
# directions: a healthy run's own slot is refused at precondition 3 (its
# acquirer is alive and holding), and a surviving stack-child run-pr is refused
# at precondition 5.
mpr_reclaim_orphaned_global_slot() {
    local _mpr_gs_dir="$1" _mpr_gs_max="$2" _mpr_gs_out="$3"
    local _mpr_gs_i _mpr_gs_slot _mpr_gs_freed=1
    for (( _mpr_gs_i = 0; _mpr_gs_i < _mpr_gs_max; _mpr_gs_i++ )); do
        _mpr_gs_slot="$_mpr_gs_dir/slot-${_mpr_gs_i}.lock"
        [[ -e "$_mpr_gs_slot" ]] || continue
        mpr_reap_run_lock_orphans "$_mpr_gs_slot" && _mpr_gs_freed=0
    done
    (( _mpr_gs_freed == 0 )) || return 1
    mpr_acquire_global_slot "$_mpr_gs_dir" "$_mpr_gs_max" "$_mpr_gs_out"
}
