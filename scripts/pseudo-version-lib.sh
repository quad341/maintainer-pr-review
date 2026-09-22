#!/usr/bin/env bash
#
# pseudo-version-lib.sh — the "released versions only" dependency guard (gm-mkijn).
#
# Operator rule (2026-08-04, verbatim, on gastownhall/gascity#4920):
#
#   "we should *never* upgrade to anything other than a released version. unless
#    there's a very good reason which I am unsure exists, we should not be
#    upgrading unless it's the next released version. we run main. that's our
#    problem. for the love of god don't inflict that on others"
#
# gascity is a PUBLIC module. A Go pseudo-version in its go.mod propagates to
# every downstream consumer, who then transitively pins an untagged upstream
# commit they never chose and cannot reason about. We accept main-tracking risk
# for ourselves deliberately; exporting it to others is a different act.
#
# DEFINING-ONLY: sourcing this file must not run a check, emit output, or mutate
# state. Same contract as gate-discovery-lib.sh.
#
# ---------------------------------------------------------------------------
# Three things here are counter-intuitive. Each one is why this is a library
# and not a one-line grep.
# ---------------------------------------------------------------------------
#
# 1. THE OBVIOUS REGEX MISSES THE CASE THAT PRODUCED THE RULE.
#
#    Go has three pseudo-version forms, differing by what the base version was:
#
#      no base tag        v0.0.0-20191202100458-e7afc7fbc510
#      base is prerelease v1.2.3-pre.0.20260802141721-eada50a0290b
#      base is a release  v1.1.1-0.20260802141721-eada50a0290b
#
#    Only the first matches the pattern people reach for first,
#    `vX.Y.Z-<14 digits>-<12 hex>`. Forms 2 and 3 put a `.` before the
#    timestamp, not a `-`. #4920 — the PR that caused this rule to be written —
#    was form 3. A guard built the obvious way would not have caught it.
#
#    So IS_PSEUDO_VERSION_RE below is transcribed verbatim from
#    golang.org/x/mod/module/pseudo.go (pseudoVersionRE), with Go's `\d`
#    rewritten as `[0-9]` for POSIX ERE. Do not "simplify" it. If it ever needs
#    to change, change it to whatever x/mod says, not to something that reads
#    nicer.
#
# 2. INDIRECT REQUIREMENTS ARE NOT GOVERNED BY THE RULE.
#
#    gascity's go.mod carried 43 pseudo-versions when this was written and 40
#    were `// indirect` — written by the module graph, not chosen by us, and not
#    fixable without upstream cutting releases. Flagging all 43 produces a guard
#    that is switched off within a week. Only DIRECT requirements are reported.
#
# 3. SOME MODULES CAN NEVER SATISFY THE RULE.
#
#    github.com/google/shlex has never tagged a release, so a pseudo-version is
#    the only form that exists for it. "Bump to a released version" is
#    unsatisfiable. module_release_status() exists so callers can separate this
#    class from a real violation instead of crying wolf on a dep nobody can fix.
#
# Consumers:
#   commands/dep-version-check.sh   (the runnable check)
#   tests/test-pseudo-version.sh    (the tests)
#
# Portability note: this box's `grep` is ugrep, which parses a leading `-` in a
# pattern as an option. Every grep here therefore uses `-- "$pattern"`, and the
# hot predicate uses bash's own `[[ =~ ]]` rather than grep at all.

# Verbatim from golang.org/x/mod/module/pseudo.go:
#   ^v[0-9]+\.(0\.0-|\d+\.\d+-([^+]*\.)?0\.)\d{14}-[A-Za-z0-9]+(\+[0-9A-Za-z-]+)?$
# with \d -> [0-9] for POSIX ERE.
IS_PSEUDO_VERSION_RE='^v[0-9]+\.(0\.0-|[0-9]+\.[0-9]+-([^+]*\.)?0\.)[0-9]{14}-[A-Za-z0-9]+(\+[0-9A-Za-z-]+)?$'

# is_pseudo_version <version>
#
# Returns 0 (true) when <version> is a Go pseudo-version in any of the three
# forms. Empty input is false, not an error — callers routinely pass a field
# that may be absent.
is_pseudo_version() {
    local version="${1:-}"
    [[ -n "$version" ]] || return 1
    [[ "$version" =~ $IS_PSEUDO_VERSION_RE ]]
}

# parse_gomod_require_line <line>
#
# Parse one go.mod requirement line into "<path><TAB><version><TAB><direct|indirect>".
# Prints nothing and returns 1 when the line is not a requirement (block
# delimiters, `module`/`go`/`toolchain` directives, comments, blank lines).
#
# Accepts an optional leading `+` so diff hunks can be fed in directly, and an
# optional leading `require ` so single-line `require x v1` form works.
#
# Directness is read from the line's own `// indirect` marker, which is how the
# go tool records it. That makes this usable on a diff, where the surrounding
# file is not available.
parse_gomod_require_line() {
    local line="${1:-}"

    line="${line#+}"                       # tolerate a diff-added line
    line="${line%%$'\r'}"                  # tolerate CRLF
    line="${line#"${line%%[![:space:]]*}"}"  # ltrim
    line="${line%"${line##*[![:space:]]}"}"  # rtrim

    [[ -n "$line" ]]        || return 1
    [[ "$line" != //* ]]    || return 1
    line="${line#require }"
    line="${line#"${line%%[![:space:]]*}"}"

    # Directives and block delimiters are not requirements. The `require `
    # prefix was already stripped above, so a `require (` block opener has
    # become a bare `(` by the time it reaches here.
    case "$line" in
        module\ *|go\ *|toolchain\ *|retract\ *|exclude\ *|replace\ *) return 1 ;;
        \(|\)) return 1 ;;
    esac

    local path version rest
    read -r path version rest <<<"$line"
    [[ -n "$path" && -n "$version" ]] || return 1
    # A requirement path is always a module path; a version always starts `v`.
    [[ "$version" == v* ]] || return 1

    local directness="direct"
    [[ "$rest" == *"// indirect"* ]] && directness="indirect"

    printf '%s\t%s\t%s\n' "$path" "$version" "$directness"
}

# direct_pseudo_versions_from_gomod <go.mod path>
#
# Emit "<path><TAB><version>" for every DIRECT requirement pinned to a
# pseudo-version. Text-only: needs no `go` binary and no network, so it works in
# a bare CI container and on a diff-extracted file.
direct_pseudo_versions_from_gomod() {
    local gomod="${1:-}"
    [[ -r "$gomod" ]] || return 0

    local line parsed path version directness
    while IFS= read -r line || [[ -n "$line" ]]; do
        parsed="$(parse_gomod_require_line "$line")" || continue
        IFS=$'\t' read -r path version directness <<<"$parsed"
        [[ "$directness" == "direct" ]] || continue
        is_pseudo_version "$version" || continue
        printf '%s\t%s\n' "$path" "$version"
    done <"$gomod"
}

# direct_pseudo_versions_from_go_tool <repo_dir>
#
# Same output as the text scanner, but sourced from `go mod edit -json`, which
# reports Indirect as a structured field rather than a comment. Preferred when
# `go` is available: it is the go tool's own parse, so it cannot disagree with
# it about block syntax, line continuations, or an unusual `// indirect`
# placement.
#
# Returns 1 (and prints nothing) when `go` or jq is unavailable, or the module
# cannot be parsed — callers fall back to the text scanner.
direct_pseudo_versions_from_go_tool() {
    local repo_dir="${1:-}"
    [[ -d "$repo_dir" ]] || return 1
    command -v go >/dev/null 2>&1 || return 1
    command -v jq >/dev/null 2>&1 || return 1

    local json
    json="$(cd "$repo_dir" && go mod edit -json 2>/dev/null)" || return 1
    [[ -n "$json" ]] || return 1

    printf '%s' "$json" | jq -r --arg re "$IS_PSEUDO_VERSION_RE" '
        (.Require // [])
        | map(select((.Indirect | not) and (.Version | test($re))))
        | .[] | "\(.Path)\t\(.Version)"
    ' 2>/dev/null || return 1
}

# added_direct_pseudo_versions <repo_dir> <base_ref>
#
# Emit "<path><TAB><version>" for direct pseudo-versions the diff ADDS, i.e.
# what this change is responsible for. A pseudo-version that was already in
# go.mod is a backlog item; blocking an unrelated PR on it is how a guard earns
# a reputation for noise.
#
# Reads `+` lines from the go.mod diff only, so a requirement that merely moved
# is not re-reported.
added_direct_pseudo_versions() {
    local repo_dir="${1:-}" base_ref="${2:-}"
    [[ -d "$repo_dir" && -n "$base_ref" ]] || return 0

    local diff
    diff="$(git -C "$repo_dir" diff --unified=0 "$base_ref"...HEAD -- go.mod 2>/dev/null)" || return 0
    [[ -n "$diff" ]] || return 0

    local line parsed path version directness
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == +* ]]    || continue
        [[ "$line" != +++* ]]  || continue
        parsed="$(parse_gomod_require_line "$line")" || continue
        IFS=$'\t' read -r path version directness <<<"$parsed"
        [[ "$directness" == "direct" ]] || continue
        is_pseudo_version "$version" || continue
        printf '%s\t%s\n' "$path" "$version"
    done <<<"$diff"
}

# module_release_status <module-path>
#
# Classify whether the rule is even satisfiable for a module. NETWORK CALL —
# best-effort by design, and never fatal.
#
# Prints one of:
#   released <latest-tag>   at least one tagged release exists
#   none                    the module has never tagged a release (rule is
#                           unsatisfiable; a pseudo-version is the only form)
#   unknown                 could not tell (no `go`, offline, proxy error)
#
# `none` is the github.com/google/shlex class. Treat it as an exemption to
# report, not a violation to block.
module_release_status() {
    local module="${1:-}"
    [[ -n "$module" ]] || { printf 'unknown\n'; return 0; }
    command -v go >/dev/null 2>&1 || { printf 'unknown\n'; return 0; }

    local out
    if ! out="$(GOFLAGS=-mod=mod go list -m -versions -- "$module" 2>/dev/null)"; then
        printf 'unknown\n'
        return 0
    fi
    [[ -n "$out" ]] || { printf 'unknown\n'; return 0; }

    # Output is "<module> <v1> <v2> ...". No versions => never tagged.
    local -a fields
    read -r -a fields <<<"$out"
    if (( ${#fields[@]} < 2 )); then
        printf 'none\n'
    else
        printf 'released %s\n' "${fields[-1]}"
    fi
}
