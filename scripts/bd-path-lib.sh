#!/usr/bin/env bash
#
# bd-path-lib.sh — gm-fx5quf: keep `bd` reachable for every subprocess this
# orchestrator spawns, including git's own pre-push hook.
#
# THE FAILURE
# -----------
# The target repo's own pre-push hook (.githooks/pre-push, wired via
# core.hooksPath) sources scripts/push-ownership-guard.sh and calls
# assert_bead_still_claimed before every push. For a deploy/*-gate branch
# that guard resolves ownership SOLELY via this session's live in-progress
# assignment (`bd list --assignee=... --json`) and fails CLOSED — "BLOCKED —
# deploy-gate branch: could not read this session's in-progress assignment
# (bd unreachable or not on PATH)" — if that read can't run, because
# `command -v bd` itself fails inside the hook's subprocess.
#
# Reproduced against gastownhall/gascity #6005 (2026-09-04): the SAME PR, the
# SAME fix-commit lineage, two attempts ~90 minutes apart —
# runs/20260904T183946Z pushed under one account and hit the guard's BLOCKED
# message verbatim; runs/20260904T191428Z pushed the next commit in that same
# lineage under a different account and went straight through. Confirmed
# directly on this host: a bare non-interactive, non-login shell
# (`bash --noprofile --norc`, exactly what a spawned script or git hook
# gets) sees PATH=/usr/local/bin:/usr/bin — bd is NOT on it. It shows up only
# once something sources a login profile. Whether THIS script's own
# top-level process can see bd therefore depends entirely on how it was
# launched, not on anything run-pr.sh does — and when it can't, plain
# `command -v bd` fails here too. A fix that relies on the ambient PATH
# alone is a no-op in exactly the case that needs it.
#
# THE FIX
# -------
# A throwaway clone's `git push`, and the hook subprocess git spawns for it,
# are plain children of this script's own process — they inherit whatever
# PATH we export. Resolving bd HERE, once, before any clone/subshell exists,
# fixes every downstream push site (fix executor, gate-loop, rebase,
# docs-revalidate) at once — provided bd can be located at all. Since
# `command -v` only ever finds what's already on PATH, it's tried first
# (cheap, and correct whenever PATH is already sane) and then backed by a
# direct check of the one install convention this fleet actually uses
# (~/.local/bin/bd) under both the live $HOME and the account's registered
# home from /etc/passwd — the latter because agent sessions commonly run
# with HOME overridden to a per-agent subdirectory (see
# reference_home_override in project memory) while bd is installed once,
# under the base account.
#
# This does not (and cannot, from this pack) change the guard's own
# behavior, or teach it a BD_BIN override — scripts/push-ownership-guard.sh
# lives in the target repo, not here. It only guarantees that if bd is
# reachable at all — on PATH, or at the one place this fleet actually
# installs it — its subprocess tree can see it too.

# _mpr_bd_dir_candidates: directories worth checking for a `bd` binary when
# it isn't already on PATH, most-likely-first. Evidence-based, not a guess:
# ~/.local/bin is the confirmed install location on this fleet (verified
# 2026-09-04 — /home/operator/.local/bin/bd). Checked under both the live
# $HOME and the account's /etc/passwd home since the two commonly differ
# here (agent sessions run with HOME overridden to a per-agent subdir).
_mpr_bd_dir_candidates() {
    local real_home
    real_home="$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f6)"

    local d
    for d in "$HOME/.local/bin" "$real_home/.local/bin"; do
        [[ -n "$d" ]] && printf '%s\n' "$d"
    done
}

# mpr_ensure_bd_on_path: make sure bd's directory is on PATH for every
# subprocess spawned from here on. Tries the ambient PATH first; if that
# doesn't resolve bd, falls back to this fleet's known install location(s).
# A silent no-op — not an error — when bd can't be found anywhere: several
# call sites in run-pr.sh already tolerate bd being unavailable (bd create/
# update calls with "bd may be unavailable" fallbacks), and this function
# must not be stricter than that standing convention.
mpr_ensure_bd_on_path() {
    local bd_path
    bd_path="$(command -v bd 2>/dev/null)"

    local bd_dir=""
    if [[ -n "$bd_path" ]]; then
        bd_dir="$(dirname "$bd_path")"
    else
        local d
        while IFS= read -r d; do
            [[ -x "$d/bd" ]] || continue
            bd_dir="$d"
            break
        done < <(_mpr_bd_dir_candidates)
    fi

    [[ -n "$bd_dir" ]] || return 0

    case ":$PATH:" in
        *":$bd_dir:"*) return 0 ;;
    esac

    export PATH="$bd_dir:$PATH"
}
