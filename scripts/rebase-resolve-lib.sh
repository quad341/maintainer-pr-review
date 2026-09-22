#!/usr/bin/env bash
#
# rebase-resolve-lib.sh — conservative trivial-conflict auto-resolution for the
# maintainer-pr-review rebase-on-conflict path (bead gm-vs5r954).
#
# This file ONLY defines functions; sourcing it must not produce output or
# mutate state. It is sourced by commands/run-pr.sh (production,
# attempt_rebase_against_base) and by tests/test-rebase-resolve.sh (unit tests
# against temp git repos).
#
# DESIGN — err toward routing, never toward a wrong auto-resolve.
#
# A wrong auto-resolve silently corrupts a contributor's PR, so the bar for
# "trivial" is deliberately high. We resolve a conflicted file ONLY when EVERY
# conflict hunk in it falls into one of three provably-safe shapes:
#
#   1. IDENTICAL  — both sides of the hunk are byte-identical. Take one side.
#                   (Common when the same change was cherry-picked onto both
#                    branches.)
#
#   2. ONE-SIDE-EMPTY — one side of the hunk is empty and the other adds lines.
#                   This is a pure addition on one branch against no change on
#                   the other. Take the non-empty side. (Two PRs appending to
#                   different regions of the same file frequently surface as
#                   one-side-empty hunks after rebase.)
#
#   3. ADDITIVE-BOTH on an ALLOWLISTED additive file — both sides are non-empty
#                   and differ, AND the file path is a test / doc / fixture
#                   file (the only place "just keep both" is provably safe per
#                   the operator: "it's common that a and b both add tests and
#                   we just want both"). We KEEP BOTH sides (ours then theirs),
#                   dropping only the conflict markers. We do NOT do this for
#                   source code — concatenating two divergent code edits can
#                   produce a duplicate-definition or logic corruption. Test
#                   files ARE source, so we additionally verify the whole file
#                   still parses in its own language before accepting ANY
#                   resolution (not only a KEEP-BOTH one — it is cheap, so we
#                   run it after every trivial resolution): gofmt -e for *.go,
#                   bash -n for *.sh, python3 -m py_compile for *.py, tomllib
#                   for *.toml, jq for *.json. Two hunks that are each a
#                   plausible partial edit can still concatenate into an
#                   unbalanced brace or a duplicate declaration (ga-nlvpzq,
#                   ported here as gm-e5w4zo), or — the shape actually seen in
#                   production — a hunk boundary that cuts through a
#                   declaration so the union nests one inside another
#                   (ga-okig8k, ported here as gm-oxpe4c). A syntax check is a
#                   floor, not proof of correctness, but it would have caught
#                   both. gascity's own copy of this lib
#                   (scripts/rebase-resolve-lib.sh) has the same gap as of
#                   this writing; that copy is gascity-rig code and out of
#                   scope here, but don't let the two drift further apart than
#                   they already have.
#
# If a file contains ANY hunk that is none of the above (i.e. both sides are
# non-empty, differ, and the file is NOT an allowlisted additive file), the
# whole file is declared a REAL conflict and resolution fails — the caller
# aborts the rebase and routes to a human/investigator.
#
# Required external commands: git, awk, cmp, mktemp, tr. Additionally, used
# CONDITIONALLY by resolve_conflict_markers_in_file's per-language syntax
# check, only when a resolved file has the matching extension: gofmt (*.go),
# bash (*.sh), python3 (*.py, *.toml), jq (*.json). See that function's
# fail-closed note on what happens when one of these is missing.
#
# PORTABILITY — this file is SOURCED, so it runs in the CALLER's shell.
# Callers include zsh sessions, not just bash. A shebang is inert when a file
# is sourced (no new interpreter is invoked), so bash-only syntax here is a
# runtime fault in the caller's process. Two distinct hazards, both live
# (crn-k1hw), both verified under zsh 5.9:
#
#   1. BASH-ONLY SYNTAX is fatal, not degraded. `${var,,}` and friends raise
#      "bad substitution", which zsh treats as fatal: it tears down the whole
#      calling script, so the caller never reaches its route-to-a-human
#      branch — and the torn-down caller exits 0, so the failure also reads
#      as success to anything checking status. Use `tr` and the POSIX subset.
#
#   2. ZSH SPECIAL PARAMETER NAMES must never be used as locals. zsh ties the
#      scalar `PATH` to an array named `path`; `local path="$1"` therefore
#      OVERWRITES THE COMMAND SEARCH PATH for the body of the function, and
#      every external command in it (tr, mktemp, awk, mv, rm) fails with
#      "command not found". This is why the parameter below is `file_path`
#      and not the obvious `path`. Same trap applies to `status`, `argv`,
#      `cdpath`, `fpath`, `manpath`, `module_path`, `prompt`, and `psvar`.
#
# Keep every construct below POSIX-or-common-subset, and run
# tests/test-shell-portability.sh after editing — it enforces both rules
# statically AND by executing this library under a real zsh.

# is_additive_keepboth_path <path>
#
# Returns 0 when <path> is a test / doc / fixture file for which concatenating
# both sides of an additive conflict ("keep both") is safe. Conservative: an
# unrecognized path returns 1 so the only auto-keep-both behavior is on files
# whose semantics are "a bag of independent entries" (tests, docs, fixtures,
# changelog/news fragments), never on importable source.
is_additive_keepboth_path() {
    # NOT `local path` — see PORTABILITY note 2 in the header. Under zsh that
    # name is tied to $PATH, and assigning it here would blank the command
    # search path for this whole function, breaking the `tr` call below.
    local file_path="$1"
    # Normalize to lowercase for matching.
    #
    # Uses `tr`, NOT bash-4's ${var,,}: this file is SOURCED, and callers run
    # under zsh as well as bash. ${var,,} is a bash-only parameter expansion,
    # and under zsh it raises a FATAL "bad substitution" that aborts the whole
    # calling script — not just this function — so the caller never reaches its
    # route-to-a-human path. That turns a fail-safe into a fail-dead (crn-k1hw).
    # A shebang cannot fix it: sourcing never invokes a new interpreter.
    #
    # LC_ALL=C keeps the mapping to plain ASCII A-Z. Every pattern matched
    # below is ASCII, and it sidesteps locales where I lowercases to a
    # dotless i (tr_TR).
    #
    # The basename is derived from the already-lowercased path — lowercasing
    # then taking the basename is identical to the reverse — so one `tr` call
    # serves both matches.
    local lower lbase
    lower="$(printf '%s' "$file_path" | LC_ALL=C tr 'A-Z' 'a-z')"
    lbase="${lower##*/}"

    # --- documentation ---
    case "$lbase" in
        *.md|*.mdx|*.rst|*.txt|*.adoc) return 0 ;;
    esac
    case "$lower" in
        docs/*|*/docs/*|doc/*|*/doc/*) return 0 ;;
        changelog*|*/changelog*|news/*|*/news/*|changes/*|*/changes/*) return 0 ;;
    esac

    # --- fixtures / golden / testdata ---
    case "$lower" in
        */fixtures/*|fixtures/*) return 0 ;;
        */testdata/*|testdata/*) return 0 ;;
        */__fixtures__/*) return 0 ;;
        */golden/*|golden/*|*.golden) return 0 ;;
        */snapshots/*|__snapshots__/*|*.snap) return 0 ;;
    esac

    # --- test source files (path- or name-based) ---
    case "$lower" in
        */tests/*|tests/*|*/test/*|test/*|*/__tests__/*) return 0 ;;
        spec/*|*/spec/*) return 0 ;;
    esac
    case "$lbase" in
        *_test.go|*_test.py|test_*.py|*.test.js|*.test.ts|*.test.jsx|*.test.tsx) return 0 ;;
        *.spec.js|*.spec.ts|*.spec.jsx|*.spec.tsx) return 0 ;;
        *_spec.rb|*_test.rb) return 0 ;;
        *.bats) return 0 ;;
        test-*.sh|test_*.sh|*-test.sh|*_test.sh) return 0 ;;
    esac

    return 1
}

# resolve_conflict_markers_in_file <path> <allow_additive_keepboth: 0|1>
#
# Reads a single working-tree file containing git conflict markers and writes
# the resolved content back IN PLACE, but ONLY if every hunk is trivially
# resolvable per the rules above. Returns:
#   0  — file fully resolved (no markers left); file rewritten in place.
#   1  — file contains a real (non-trivial) conflict; file left UNTOUCHED.
#   2  — usage / IO error (treated as non-trivial by callers).
#
# <allow_additive_keepboth> is passed by the caller after it has checked
# is_additive_keepboth_path on the file. Keeping the path check in the caller
# (and passing a bare flag) makes this function easy to unit-test with either
# policy independent of path heuristics.
#
# Implementation note: we do the parse/classify/rewrite in a single awk pass so
# the logic is auditable in one place. awk exits 0 (resolved) / 1 (real
# conflict) / 2 (malformed markers); we mirror that exit code, except a file
# in a language we know how to check (*.go/*.sh/*.py/*.toml/*.json) that
# fails its own syntax check after an awk-resolved union is downgraded from 0
# to 1 (ga-nlvpzq, ga-okig8k) — awk only judges markers, not syntax. A file
# extension not in that list gets no syntax check and keeps awk's verdict.
resolve_conflict_markers_in_file() {
    # NOT `local path` — see PORTABILITY note 2 in the header. This function
    # shells out to mktemp/awk/mv/rm, all of which fail with "command not
    # found" under zsh if $PATH is shadowed by a local named `path`.
    local file_path="$1"
    local allow_keepboth="${2:-0}"
    [[ -f "$file_path" ]] || return 2

    local tmp
    tmp="$(mktemp "${TMPDIR:-/tmp}/gc-rebase-resolve.XXXXXX")" || return 2

    # awk state machine over conflict markers.
    #
    #   state 0: outside a conflict — copy lines through.
    #   state 1: inside "ours"  (after `<<<<<<<`, before `=======`).
    #   state 2: inside "theirs" (after `=======`, before `>>>>>>>`).
    #
    # A diff3-style merge can also emit a `|||||||` "base" section between ours
    # and `=======`. We track and discard the base section (it's not part of
    # either resolution). Its presence does not change triviality.
    #
    # For each completed hunk we decide:
    #   identical(ours,theirs)            -> emit ours
    #   ours empty, theirs non-empty      -> emit theirs
    #   theirs empty, ours non-empty      -> emit ours
    #   both empty                        -> emit nothing (degenerate; trivial)
    #   both non-empty & differ:
    #       allow_keepboth==1             -> emit ours then theirs (union)
    #       else                          -> REAL CONFLICT (exit 1)
    if awk -v allow_keepboth="$allow_keepboth" '
        function flush_hunk(   i, ours_n, theirs_n, identical) {
            ours_n = o_count
            theirs_n = t_count
            identical = 0
            if (ours_n == theirs_n) {
                identical = 1
                for (i = 1; i <= ours_n; i++) {
                    if (ours[i] != theirs[i]) { identical = 0; break }
                }
            }
            if (identical) {
                for (i = 1; i <= ours_n; i++) print ours[i]
            } else if (ours_n == 0 && theirs_n == 0) {
                # nothing to emit
            } else if (ours_n == 0) {
                for (i = 1; i <= theirs_n; i++) print theirs[i]
            } else if (theirs_n == 0) {
                for (i = 1; i <= ours_n; i++) print ours[i]
            } else {
                # both sides non-empty and differ.
                if (allow_keepboth == 1) {
                    for (i = 1; i <= ours_n; i++) print ours[i]
                    for (i = 1; i <= theirs_n; i++) print theirs[i]
                } else {
                    real_conflict = 1
                    exit 1
                }
            }
            # reset hunk buffers
            o_count = 0; t_count = 0
        }
        BEGIN { state = 0; o_count = 0; t_count = 0; real_conflict = 0 }
        # Marker detection is anchored at column 1 and requires the canonical
        # 7-character marker so we do not misfire on a "<<<<<<<" that appears
        # mid-content (rare, but be precise).
        /^<<<<<<< / {
            if (state != 0) { malformed = 1; exit 2 }
            state = 1; o_count = 0; t_count = 0; in_base = 0
            next
        }
        /^\|\|\|\|\|\|\|/ {
            if (state != 1) { malformed = 1; exit 2 }
            in_base = 1
            next
        }
        /^=======$/ {
            if (state != 1) { malformed = 1; exit 2 }
            state = 2; in_base = 0
            next
        }
        /^>>>>>>> / {
            if (state != 2) { malformed = 1; exit 2 }
            flush_hunk()
            state = 0
            next
        }
        {
            if (state == 0) { print; next }
            if (state == 1) {
                if (in_base) next            # discard diff3 base section
                ours[++o_count] = $0; next
            }
            if (state == 2) { theirs[++t_count] = $0; next }
        }
        END {
            if (state != 0) { exit 2 }       # unterminated conflict marker
        }
    ' "$file_path" > "$tmp"; then
        # awk exited 0 — fully resolved per the marker/hunk rules. That is
        # necessary but not sufficient: an ADDITIVE-BOTH union of two
        # partial-edit hunks can still be invalid in its own language even
        # with zero markers left — a duplicate declaration, an unbalanced
        # brace, or a hunk boundary that cuts through a declaration and nests
        # one inside another (ga-okig8k / gm-oxpe4c: a KEEP-BOTH union of two
        # _test.go hunks left a func declaration nested inside another).
        # Verify the whole file still parses before accepting the resolution.
        # We run this for every recognized extension unconditionally, not
        # only when THIS file's resolution used KEEP-BOTH: it is cheap, and a
        # file can hold several hunks where only one took the KEEP-BOTH path,
        # so checking the final result once is simpler than threading a
        # per-file "did we keep-both anything" flag out of the awk pass.
        # Fails closed: a missing checker command (e.g. no python3 on a
        # stripped-down rig) makes the check command itself fail, which we
        # treat the same as a failed parse — real conflict, route to a
        # human/investigator, rather than silently accepting an unverified
        # union.
        case "$file_path" in
            *.go)
                if ! gofmt -e "$tmp" >/dev/null 2>&1; then
                    rm -f "$tmp"
                    return 1
                fi
                ;;
            *.sh)
                if ! bash -n "$tmp" >/dev/null 2>&1; then
                    rm -f "$tmp"
                    return 1
                fi
                ;;
            *.py)
                if ! PYTHONDONTWRITEBYTECODE=1 python3 -m py_compile "$tmp" >/dev/null 2>&1; then
                    rm -f "$tmp"
                    return 1
                fi
                ;;
            *.toml)
                if ! python3 -c 'import sys, tomllib; tomllib.load(open(sys.argv[1], "rb"))' "$tmp" >/dev/null 2>&1; then
                    rm -f "$tmp"
                    return 1
                fi
                ;;
            *.json)
                if ! jq empty "$tmp" >/dev/null 2>&1; then
                    rm -f "$tmp"
                    return 1
                fi
                ;;
        esac
        mv -f "$tmp" "$file_path"
        return 0
    else
        local rc=$?
        rm -f "$tmp"
        # rc==1 real conflict, rc==2 malformed; both mean "not trivially
        # resolvable" to the caller.
        return "$rc"
    fi
}

# attempt_trivial_conflict_resolution
#
# Operates on the CURRENT git repo (cwd) that is mid-rebase/merge with
# conflicts. For every unmerged path it tries resolve_conflict_markers_in_file
# (choosing the keep-both policy per is_additive_keepboth_path) and `git add`s
# the file on success. Returns:
#   0  — every unmerged path was trivially resolved and staged. Caller can
#        `git rebase --continue` (or commit the merge).
#   1  — at least one path is a real conflict. Caller MUST abort and route.
#        Already-resolved files are left staged; the caller aborts the whole
#        rebase anyway, so partial staging is harmless.
#
# Conflict types we do NOT touch (always real → return 1): delete/modify,
# rename/rename, add/add of a binary file, submodule conflicts. These show up
# in `git status --porcelain` with codes other than the content-conflict codes
# we handle (UU, AA), or have no parseable text markers; we detect them and
# bail rather than guess.
attempt_trivial_conflict_resolution() {
    local any_real=0
    local resolved_count=0
    local porcelain
    porcelain="$(git status --porcelain 2>/dev/null)" || return 1

    # Unmerged entries have an XY status from this set:
    #   DD, AU, UD, UA, DU, AA, UU
    # We only attempt the two TEXT content-conflict shapes:
    #   UU = both modified, AA = both added.
    # Every other unmerged shape (delete/modify, rename, etc.) is a structural
    # conflict we refuse to auto-resolve.
    local line xy file
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        xy="${line:0:2}"
        file="${line:3}"
        # `git status --porcelain` quotes paths with special chars; strip a
        # surrounding pair of double quotes if present (best-effort — quoted
        # paths are rare in the trees we maintain and a mismatch just routes).
        if [[ "$file" == \"*\" ]]; then
            file="${file#\"}"
            file="${file%\"}"
        fi
        case "$xy" in
            UU|AA)
                local policy=0
                if is_additive_keepboth_path "$file"; then
                    policy=1
                fi
                if resolve_conflict_markers_in_file "$file" "$policy"; then
                    git add -- "$file" >/dev/null 2>&1 || { any_real=1; break; }
                    resolved_count=$((resolved_count + 1))
                else
                    # Real conflict (or unreadable). Stop — caller routes.
                    any_real=1
                    break
                fi
                ;;
            DD|AU|UD|UA|DU)
                # Structural conflict — never auto-resolve.
                any_real=1
                break
                ;;
            *)
                # Not an unmerged entry (e.g. plain modified/added from the
                # rebase replay). Ignore — `git rebase --continue` handles it.
                :
                ;;
        esac
    done <<<"$porcelain"

    if (( any_real )); then
        return 1
    fi

    # Guard: if NOTHING was resolved but git still reports unmerged files, the
    # porcelain parse missed something — treat as real conflict, don't claim
    # success on an unresolved tree.
    if (( resolved_count == 0 )) && git ls-files --unmerged 2>/dev/null | grep -q .; then
        return 1
    fi

    # Final safety net: no conflict markers may remain in any tracked file.
    if git -c core.pager=cat grep -lE '^(<<<<<<< |=======$|>>>>>>> )' -- . >/dev/null 2>&1; then
        if git -c core.pager=cat grep -lE '^(<<<<<<< |=======$|>>>>>>> )' -- . 2>/dev/null | grep -q .; then
            return 1
        fi
    fi

    return 0
}
