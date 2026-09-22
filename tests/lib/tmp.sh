#!/usr/bin/env bash
#
# tmp.sh — leak-free temp directories for the maintainer-pr-review test suite.
#
# WHY THIS EXISTS
# ---------------
# The suite used to call bare `mktemp -d`, which creates /tmp/tmp.XXXXXXXXXX and
# never removes it. That leaked ~100 dirs per full run; by 2026-08-04 there were
# 5029 orphaned /tmp/tmp.* dirs on the host (2752 fake-`gh` stub dirs, 2200
# fixture run-dirs), the residue of ~7 suite runs a day for weeks. It was
# originally misdiagnosed as leaked Go build caches (bead mpr-a8k2j),
# but GOCACHE already lives in ~/.cache/go-build — every one of those dirs came
# from this test suite.
#
# WHY A SHELL-VARIABLE REGISTRY CANNOT WORK
# -----------------------------------------
# The natural fix — push each dir onto an array and rm -rf it in an EXIT trap —
# is broken here by the suite's dominant idiom: temp dirs are minted by *factory
# functions that return the path on stdout*:
#
#     with_fake_gh() { local d; d="$(mktemp -d)"; ln -s "$FAKE_GH" "$d/gh"; printf '%s' "$d"; }
#     bin_dir="$(with_fake_gh)"
#
# That call runs inside a `$( )` command substitution — a subshell. Any array
# appended there dies with the subshell, so the parent's EXIT trap never learns
# about the directory. The dir must also outlive the function that made it, so
# a RETURN trap or an in-function `rm -rf` is equally wrong.
#
# THE SHAPE THAT DOES WORK: one root, cleaned once
# ------------------------------------------------
# Sourcing this file mints a single per-script root ($MPR_TEST_TMPROOT) and
# installs one EXIT trap for it. Every temp dir is created *inside* that root, so
# registration is implicit in the path — it survives command substitution,
# subshells, and nesting, because the filesystem is the registry. Cleaning the
# root cleans everything, whoever made it.
#
# Bash resets traps in subshells, so a `( ... )` test case exiting does NOT fire
# the trap and cannot delete dirs its parent still needs.
#
# USAGE
#     source "$TEST_DIR/lib/tmp.sh"
#     d="$(mpr_test_tmpdir)"          # -> $MPR_TEST_TMPROOT/t.XXXXXX
#     d="$(mpr_test_tmpdir gh)"       # -> $MPR_TEST_TMPROOT/gh.XXXXXX, self-labelling
#
# Pass a label whenever you can. Anything that escapes cleanup (SIGKILL, a hard
# `exit` from a trap-less context) is then greppable back to the site that made
# it, instead of being one more anonymous /tmp/tmp.*.
#
# DEBUGGING
#     MPR_TEST_KEEP_TMP=1 bash tests/test-ci-gate.sh
# keeps the root and prints its path to stderr, for inspecting fixtures after a
# failure.
#
# The root itself is named mpr-test.XXXXXX (never tmp.*), so any residue from a
# hard kill is attributable at a glance and is swept by tests/run-all.sh.
# The hygiene guard is tests/test-tmp-hygiene.sh.
#
# ALSO ISOLATES GC_CITY_ROOT (gm-knv7ig)
# ---------------------------------------
# order-review-queue.py resolves its scheduler STATE_FILE from GC_CITY_ROOT
# (falling back to CWD if unset) — a different root than ARTIFACT_ROOT, and
# one this file didn't use to touch. A test that drives real
# save_state/load_state therefore wrote to whatever city the invoking shell's
# own environment already pointed at. That happened once: a suite run with
# GC_CITY_ROOT ambiently set to the live primary clone zeroed 146 production
# PR scheduler-state entries. Sourcing this file now unconditionally exports
# GC_CITY_ROOT to a fresh dir under $MPR_TEST_TMPROOT, every time, regardless
# of any inherited or ambient value — deliberately NOT "inherit if already
# set" like MPR_TEST_TMPROOT above, since an already-set value is exactly the
# dangerous case. A test that needs a specific city sets its own GC_CITY_ROOT
# afterward (every one that cares already does this) and always wins.

# Idempotent: several test files source this, directly or transitively.
if [[ -z "${_MPR_TEST_TMP_SH_LOADED:-}" ]]; then
    _MPR_TEST_TMP_SH_LOADED=1

    # Inherit the root when a parent test script already made one (nested
    # `bash test-foo.sh` invocations share one root and one cleanup).
    if [[ -z "${MPR_TEST_TMPROOT:-}" || ! -d "${MPR_TEST_TMPROOT:-}" ]]; then
        MPR_TEST_TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/mpr-test.XXXXXX")" || {
            echo "tmp.sh: FATAL: could not create temp root" >&2
            exit 1
        }
        export MPR_TEST_TMPROOT
        _MPR_TEST_TMPROOT_OWNER=$$

        _mpr_test_tmp_cleanup() {
            # Only the shell that created the root removes it. A child that
            # inherited MPR_TEST_TMPROOT must not delete its parent's fixtures.
            [[ "${_MPR_TEST_TMPROOT_OWNER:-}" == "$$" ]] || return 0
            if [[ -n "${MPR_TEST_KEEP_TMP:-}" ]]; then
                echo "tmp.sh: MPR_TEST_KEEP_TMP set — keeping $MPR_TEST_TMPROOT" >&2
                return 0
            fi
            [[ -n "${MPR_TEST_TMPROOT:-}" && -d "$MPR_TEST_TMPROOT" ]] \
                && rm -rf "$MPR_TEST_TMPROOT"
            return 0
        }

        # Compose with any EXIT trap already installed, rather than clobbering
        # it. `trap -p EXIT` prints  trap -- 'CMD' EXIT ; peel out CMD.
        _mpr_existing_exit_trap="$(trap -p EXIT 2>/dev/null \
            | sed -n "s/^trap -- '\(.*\)' EXIT$/\1/p")"
        if [[ -n "$_mpr_existing_exit_trap" ]]; then
            trap "$_mpr_existing_exit_trap; _mpr_test_tmp_cleanup" EXIT
        else
            trap '_mpr_test_tmp_cleanup' EXIT
        fi
        unset _mpr_existing_exit_trap
    fi

    # mpr_test_tmpdir [label] — print the path to a fresh temp dir inside the
    # per-script root. Use in place of `mktemp -d`.
    mpr_test_tmpdir() {
        local label="${1:-t}"
        # Keep labels to one path segment so the root stays flat and sweepable.
        label="${label//\//_}"
        mktemp -d "${MPR_TEST_TMPROOT}/${label}.XXXXXX"
    }

    # mpr_test_tmpfile [label] — same, for a file. Use in place of bare `mktemp`.
    # Bare `mktemp` leaks exactly like bare `mktemp -d`, just less visibly: it
    # left 843 orphaned /tmp/tmp.* files alongside the 5029 directories.
    mpr_test_tmpfile() {
        local label="${1:-f}"
        label="${label//\//_}"
        mktemp "${MPR_TEST_TMPROOT}/${label}.XXXXXX"
    }

    # See "ALSO ISOLATES GC_CITY_ROOT" above. Unconditional on purpose.
    export GC_CITY_ROOT="$(mpr_test_tmpdir gc-city)"
fi
