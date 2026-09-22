#!/usr/bin/env bash
#
# dep-version-check.sh — enforce "released versions only" on Go dependencies
# (gm-mkijn).
#
# Operator rule (2026-08-04, gastownhall/gascity#4920): never bump a dependency
# to anything but a RELEASED version, and prefer the NEXT released version over
# a jump. We run main and accept that risk for ourselves; a pseudo-version in a
# public module's go.mod exports it to every downstream consumer.
#
# If the fix you need exists only on an upstream main, the correct move is to
# get a release cut upstream — not to pseudo-version around it.
#
# TWO MODES, and the default is the important one:
#
#   (default) DIFF SCOPE — flag only pseudo-versions THIS CHANGE ADDS. A
#             pseudo-version already in go.mod is a backlog item; blocking an
#             unrelated PR on it is how a guard earns a reputation for noise and
#             gets switched off. Pure git + text: no `go`, no network, runs in a
#             bare CI container.
#
#   --all     AUDIT SCOPE — report every direct pseudo-version in go.mod.
#             For a deliberate cleanup pass, not for gating a PR.
#
# Indirect requirements are never reported in either mode: the module graph
# writes those, we do not choose them, and they cannot be fixed without an
# upstream release. See scripts/pseudo-version-lib.sh for the full rationale
# and for why the obvious regex is wrong.
#
# Exit codes (matching commands/pre-pr-check.sh):
#   0 — no blockers (warnings allowed)
#   1 — at least one [BLOCK] fired
#   2 — usage error
#
# Usage:
#   dep-version-check.sh                          # diff vs auto-detected base
#   dep-version-check.sh --base=origin/main       # explicit base
#   dep-version-check.sh --repo=/path/to/checkout
#   dep-version-check.sh --all                    # audit whole go.mod
#   dep-version-check.sh --all --check-releases   # + classify the exempt class
#   dep-version-check.sh --json                   # machine-readable
#
# --check-releases makes ONE network call per finding (`go list -m -versions`)
# to separate a real violation from a module that has never tagged a release at
# all — github.com/google/shlex is the standing example, and for it the rule is
# unsatisfiable rather than violated. Off by default so the gate stays hermetic.
#
# Companion: docs/released-versions-only.md
# Bead: gm-mkijn

set -u
set -o pipefail
# Deliberately no `set -e`: every finding should be reported before we exit, so
# the author sees the whole picture rather than the first line of it.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../scripts/pseudo-version-lib.sh
. "$SCRIPT_DIR/../scripts/pseudo-version-lib.sh"

# --- Arg parsing -------------------------------------------------------------

BASE=""
REPO_DIR=""
MODE="diff"
CHECK_RELEASES=0
JSON=0

usage() {
    sed -n '2,50p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit 2
}

while (( $# )); do
    case "$1" in
        --base=*)        BASE="${1#*=}" ;;
        --repo=*)        REPO_DIR="${1#*=}" ;;
        --all)           MODE="all" ;;
        --check-releases) CHECK_RELEASES=1 ;;
        --json)          JSON=1 ;;
        -h|--help)       usage ;;
        *) printf 'dep-version-check: unknown argument: %s\n' "$1" >&2; usage ;;
    esac
    shift
done

# --- Repo + base resolution --------------------------------------------------

if [[ -z "$REPO_DIR" ]]; then
    REPO_DIR="$(git rev-parse --show-toplevel 2>/dev/null)" || {
        printf 'dep-version-check: not in a git checkout and --repo not given\n' >&2
        exit 2
    }
fi

if [[ ! -r "$REPO_DIR/go.mod" ]]; then
    # Not a Go module: nothing this check governs. Silent success — this is
    # meant to be wired into generic pre-push paths across mixed-language repos.
    (( JSON )) && printf '{"status":"skipped","reason":"no go.mod","findings":[]}\n'
    exit 0
fi

# Auto-detect a base the same way pre-pr-check.sh does: prefer the tracked
# upstream, then origin/HEAD's default branch, then origin/main.
detect_base() {
    local b
    if b="$(git -C "$REPO_DIR" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null)" && [[ -n "$b" ]]; then
        printf '%s\n' "$b"; return 0
    fi
    if b="$(git -C "$REPO_DIR" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)" && [[ -n "$b" ]]; then
        printf '%s\n' "$b"; return 0
    fi
    if git -C "$REPO_DIR" rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
        printf 'origin/main\n'; return 0
    fi
    return 1
}

if [[ "$MODE" == "diff" && -z "$BASE" ]]; then
    BASE="$(detect_base)" || {
        printf 'dep-version-check: could not detect a base ref; pass --base=<ref> or --all\n' >&2
        exit 2
    }
fi

# --- Collect findings --------------------------------------------------------

findings=""   # <path>\t<version>\n

if [[ "$MODE" == "all" ]]; then
    # Prefer the go tool's own parse; fall back to the text scanner when `go`
    # is unavailable (bare container) or the module will not parse.
    findings="$(direct_pseudo_versions_from_go_tool "$REPO_DIR" 2>/dev/null)" \
        || findings="$(direct_pseudo_versions_from_gomod "$REPO_DIR/go.mod")"
else
    findings="$(added_direct_pseudo_versions "$REPO_DIR" "$BASE")"
fi

# --- Classify + report -------------------------------------------------------

blocks=0
warns=0
json_rows=""

emit_row() {
    # $1 verdict, $2 path, $3 version, $4 note
    if (( JSON )); then
        local row
        row="$(jq -nc --arg v "$1" --arg p "$2" --arg ver "$3" --arg n "$4" \
            '{verdict:$v, module:$p, version:$ver, note:$n}')"
        json_rows+="${row}"$'\n'
    else
        printf '[%s] %s %s\n       %s\n' "$1" "$2" "$3" "$4"
    fi
}

while IFS=$'\t' read -r module version; do
    [[ -n "$module" ]] || continue

    verdict="BLOCK"
    note="pseudo-version: pins an untagged upstream commit. Bump to a released tag instead; if the fix you need is only on upstream main, get a release cut upstream."

    if (( CHECK_RELEASES )); then
        status="$(module_release_status "$module")"
        case "$status" in
            none)
                verdict="WARN"
                note="module has NEVER tagged a release, so no released version exists to bump to. Exempt from the rule, but keep it on the list — this is the one class the rule cannot fix."
                ;;
            released\ *)
                note="pseudo-version, and a released version EXISTS (latest ${status#released }). Bump to a tag."
                ;;
            unknown)
                note="pseudo-version. Could not reach the module proxy to check for releases; treating as a violation. Re-run with network to confirm."
                ;;
        esac
    fi

    if [[ "$verdict" == "BLOCK" ]]; then blocks=$(( blocks + 1 )); else warns=$(( warns + 1 )); fi
    emit_row "$verdict" "$module" "$version" "$note"
done <<<"$findings"

if (( JSON )); then
    printf '%s' "$json_rows" | jq -sc \
        --arg mode "$MODE" --arg base "$BASE" \
        '{status:"ok", mode:$mode, base:$base,
          blocks:[.[]|select(.verdict=="BLOCK")]|length,
          warns:[.[]|select(.verdict=="WARN")]|length,
          findings:.}'
elif (( blocks == 0 && warns == 0 )); then
    if [[ "$MODE" == "all" ]]; then
        printf '[OK] no direct dependency is pinned to a pseudo-version.\n'
    else
        printf '[OK] this change adds no pseudo-versioned direct dependency (base: %s).\n' "$BASE"
    fi
fi

(( blocks == 0 )) || exit 1
exit 0
