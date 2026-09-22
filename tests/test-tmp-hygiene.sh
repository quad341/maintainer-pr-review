#!/usr/bin/env bash
#
# test-tmp-hygiene.sh — the suite must not leak temp directories.
#
# Bead mpr-a8k2j.1. Before lib/tmp.sh, this suite leaked ~100
# /tmp/tmp.* dirs per full run and had accumulated 5029 of them on the host.
# Two layers, because either alone is insufficient:
#
#   1. STATIC  — ban bare `mktemp -d` in tests/. That exact form is what mints
#      anonymous /tmp/tmp.XXXXXXXXXX, and it is unattributable once orphaned.
#      Catches a bad pattern the moment it is written, in files this run never
#      executed.
#   2. DYNAMIC — actually run the files that used to leak and assert /tmp is no
#      dirtier afterwards. Catches real leaks the static rule cannot describe
#      (a templated mktemp with no cleanup, a stray `cp` into /tmp, a helper
#      that grows a new escape hatch).
#
# The static rule is deliberately narrow: templated forms like
# `mktemp -d "${TMPDIR:-/tmp}/foo.XXXXXX"` stay legal, since they are named and
# therefore traceable. If one of those ever leaks, layer 2 is what fails.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# --- layer 1: static — no NEW bare `mktemp -d` (a ratchet) -----------------
# Comments are stripped before scanning: this file and lib/tmp.sh both discuss
# the banned construct in prose, and a scanner that trips over its own
# documentation is worse than no scanner.
#
# The list below is a ratchet, checked in both directions, so it can only ever
# grow via a genuine regression and never quietly regrow:
#
#   * a file NOT listed that uses the bare form  -> FAIL (a new leak risk)
#   * a file listed that no longer uses it       -> FAIL (prune the entry)
#
# gm-uj752 drained the last entry (test-work-root.sh) on 2026-08-28; the list
# is now empty and stays that way.
BARE_MKTEMP_GRANDFATHERED=()

uses_bare_mktemp_d() {
    # Bare form = `mktemp -d` with NO argument after it: the next non-space
    # character closes the command rather than starting one. A quote here means
    # a template follows (`mktemp -d "$TMPDIR/foo.XXXXXX"`), which is legal —
    # so quotes must NOT appear in this alternation.
    #
    # `grep -c`, never `grep -q`, and the count is compared outside the
    # pipeline. Under this file's `set -o pipefail`, `grep -q` exits on its
    # first match, SIGPIPEs the still-writing sed, and the pipeline then reports
    # the sed failure (141) — so a file WOULD have failed the scan precisely
    # because its violation appeared early enough to matter. That fails open,
    # silently. `grep -c` consumes all input, so no SIGPIPE and no false clean.
    local hits
    hits="$(sed 's/^[[:space:]]*#.*$//' "$1" \
        | grep -cE 'mktemp[[:space:]]+-d[[:space:]]*(\)|;|&|\||$)')" || true
    [[ "${hits:-0}" -gt 0 ]]
}

test_no_new_bare_mktemp_d() {
    local new="" stale="" f base g listed
    for f in "$TEST_DIR"/*.sh "$TEST_DIR"/lib/*.sh; do
        [[ -f "$f" ]] || continue
        base="$(basename "$f")"
        # lib/tmp.sh implements the primitive; it is the one legal home for the
        # underlying mktemp calls (both of which are templated regardless).
        [[ "$base" == "tmp.sh" ]] && continue
        listed=0
        for g in "${BARE_MKTEMP_GRANDFATHERED[@]}"; do
            [[ "$base" == "$g" ]] && { listed=1; break; }
        done
        if uses_bare_mktemp_d "$f"; then
            (( listed )) || new+=" $base"
        else
            (( listed )) && stale+=" $base"
        fi
    done

    if [[ -n "$new" ]]; then
        record_fail "no NEW bare 'mktemp -d' in tests/" \
            "use mpr_test_tmpdir from lib/tmp.sh —$new"
    else
        record_pass "no NEW bare 'mktemp -d' in tests/ (${#BARE_MKTEMP_GRANDFATHERED[@]} grandfathered)"
    fi

    if [[ -n "$stale" ]]; then
        record_fail "grandfather list has no stale entries" \
            "converted — remove from BARE_MKTEMP_GRANDFATHERED:$stale"
    else
        record_pass "grandfather list has no stale entries (ratchet is tight)"
    fi
}

# --- layer 2: dynamic — running the suite leaves /tmp no dirtier ------------
# The files below are the ones measured leaking on 2026-08-04. They are the
# regression surface; running all ~60 files here would make this test as slow as
# the suite it guards.
#
# The last three leak from PYTHON, not shell — `tempfile.mkdtemp()` in an inline
# heredoc or a lib/ probe. Those names are tmpXXXXXXXX with NO dot, so they do
# not match the /tmp/tmp.* pattern the shell-side cleanup and the original bug
# report both keyed on, and they went unnoticed even while /tmp was being audited.
# Layer 1 cannot see them at all — which is the reason this dynamic layer exists.
LEAK_PRONE=(
    test-ci-gate.sh                 # was 38 dirs/run  (shell)
    test-first-time-contributor.sh  # was 28           (shell)
    test-rebase-before-hold.sh      # was 10           (shell)
    test-entry-gate.sh              # was  8 dirs + 16 files (shell)
    test-self-review-bead.sh        # was  6           (shell)
    test-publish-silencer.sh        # was  6           (shell)
    test-codeql-precheck.sh         # was  4           (shell)
    test-queue-incomplete-run.sh    # was  4           (python: lib/queue_incomplete_probe.py)
    test-large-diff.sh              # was  1           (python: inline heredoc)
    test-queue-diagnostics.sh       # was  1           (python: inline heredoc)
)

test_files_leave_no_tmp_residue() {
    local sandbox leaked t
    # Hand each child its own TMPDIR rather than diffing the real one. mktemp
    # honours TMPDIR for both the bare and the templated form, so everything a
    # child creates lands here — while concurrent suite runs elsewhere on the
    # host (this fleet runs mpr tests several times a day) cannot make this
    # assertion flap. Whatever survives in here is unambiguously our leak.
    sandbox="$(mktemp -d "${TMPDIR:-/tmp}/mpr-hygiene-sandbox.XXXXXX")"
    trap 'rm -rf "$sandbox"' RETURN

    for t in "${LEAK_PRONE[@]}"; do
        [[ -f "$TEST_DIR/$t" ]] || continue
        # Detached from any inherited root, so we measure each file's own
        # cleanup rather than run-all.sh's.
        ( unset MPR_TEST_TMPROOT MPR_TEST_KEEP_TMP
          export TMPDIR="$sandbox"
          bash "$TEST_DIR/$t" ) >/dev/null 2>&1
    done

    leaked="$(find "$sandbox" -mindepth 1 -maxdepth 1 2>/dev/null)"
    if [[ -n "$leaked" ]]; then
        record_fail "leak-prone test files clean up after themselves" \
            "$(printf '%s\n' "$leaked" | wc -l) entr(y/ies) left behind: $(printf '%s\n' "$leaked" | head -3 | xargs -r -n1 basename | tr '\n' ' ')"
    else
        record_pass "leak-prone test files clean up after themselves (0 left in a private TMPDIR)"
    fi
}

# --- layer 2b: the helper actually removes its root ------------------------
test_tmproot_removed_on_exit() {
    local probe root
    probe="$(mktemp "${TMPDIR:-/tmp}/mpr-hygiene-probe.XXXXXX")"
    trap 'rm -f "$probe"' RETURN
    # A throwaway script that sources the lib, mints a dir, and reports the root.
    ( unset MPR_TEST_TMPROOT MPR_TEST_KEEP_TMP
      bash -c '
        source "$1/lib/tmp.sh"
        d="$(mpr_test_tmpdir probe)"
        [[ -d "$d" ]] || { echo "MINT-FAILED"; exit 1; }
        printf "%s\n" "$MPR_TEST_TMPROOT"
      ' _ "$TEST_DIR" ) > "$probe" 2>/dev/null
    root="$(head -1 "$probe")"

    if [[ -z "$root" || "$root" == "MINT-FAILED" ]]; then
        record_fail "lib/tmp.sh mints a temp dir" "helper did not return a root"
        return
    fi
    if [[ -d "$root" ]]; then
        record_fail "lib/tmp.sh removes its root on EXIT" "$root still present"
        rm -rf "$root"
    else
        record_pass "lib/tmp.sh removes its root on EXIT"
    fi
}

# --- layer 2c: the debug escape hatch actually preserves ------------------
test_keep_tmp_preserves_root() {
    local probe root
    probe="$(mktemp "${TMPDIR:-/tmp}/mpr-hygiene-keep.XXXXXX")"
    trap 'rm -f "$probe"' RETURN
    ( unset MPR_TEST_TMPROOT
      MPR_TEST_KEEP_TMP=1 bash -c '
        source "$1/lib/tmp.sh"
        mpr_test_tmpdir probe >/dev/null
        printf "%s\n" "$MPR_TEST_TMPROOT"
      ' _ "$TEST_DIR" ) > "$probe" 2>/dev/null
    root="$(head -1 "$probe")"

    if [[ -n "$root" && -d "$root" ]]; then
        record_pass "MPR_TEST_KEEP_TMP=1 preserves the root for debugging"
        rm -rf "$root"
    else
        record_fail "MPR_TEST_KEEP_TMP=1 preserves the root" \
            "root was removed despite the keep flag (root=${root:-<empty>})"
    fi
}

echo "=== tmp hygiene ==="
test_no_new_bare_mktemp_d
test_tmproot_removed_on_exit
test_keep_tmp_preserves_root
test_files_leave_no_tmp_residue

echo
echo "passed: $pass  failed: $fail"
(( fail == 0 ))
