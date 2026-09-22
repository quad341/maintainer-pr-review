#!/usr/bin/env bash
#
# reap-lint-cache.sh — reclaim disk space from golangci-lint-cache directories
# under .gc/maintainer-pr-review (gm-0uok4q).
#
# WHAT THIS IS THE SAFE FIRST CUT OF
#
# gm-0uok4q asked for a reaper for the whole .gc/maintainer-pr-review state
# tree (27G, 6370 run dirs, 1614 PRs, oldest run ~3.5 months old at filing).
# The general problem is hard: 82 open hold beads cite run dirs by absolute
# path as evidence for a human ruling (deleting a cited dir destroys the
# evidence), and fix-executor-commit.bundle files can be the ONLY copy of an
# unlanded fixup commit — the bead's own words are "the bare SHA exists in no
# repository" until landed, so reaping an unlanded bundle is permanent data
# loss, not cache cleanup. Solving that safely needs a hold-bead
# cross-reference and a landed-commit check that this script does NOT
# attempt — it is scoped to the cheap, safe cut the bead calls out explicitly
# as worth doing first.
#
# The golangci-lint-cache subdirectories under gate-check/ are pure
# regenerable build cache (golangci-lint repopulates one from scratch on a
# cache miss) with NO evidentiary value — a hold is about a PR's diff and
# review verdict, never about its lint tool's cache. Measured 2026-09-19: 169
# such directories, 15G of the tree's 27G (~55%).
#
# Because this only ever removes a golangci-lint-cache directory NESTED
# inside a run dir — never the run dir itself, never runs/latest, never a
# fix-executor-commit.bundle or any other artifact — none of the three "must
# NOT do" hazards in gm-0uok4q apply here: the run dir a hold cites still
# exists afterward with every one of its evidentiary artifacts intact, and
# runs/latest and "newest N runs per PR" retention are about which RUN dirs
# survive, not what is regenerable cache inside a surviving one. That is why
# this script deliberately does not cross-reference open hold beads or
# run-dir age/retention at all: every golangci-lint-cache directory under the
# root is eligible, unconditionally.
#
# This is unrelated to the OTHER things this pack calls "reap":
# mpr_timeout_reap / mpr_reap_tagged_descendants (gm-7fad27) reap OS process
# trees from timed-out model invocations, and mpr_reap_run_lock_orphans
# (gm-uapvs) reaps abandoned flock(2) locks — both reclaim live resources
# held by dead processes. This script reclaims disk space from finished
# runs: a different resource, a different failure mode, no shared code.
#
# NEVER SELF-EXECUTED AGAINST REAL DATA. This defaults to a dry run (report
# only) and requires --execute to delete anything. Mirroring the standing
# never-self-merge rule (agents/mayor/prompt.template.md's Standing Merge-Request Exemption):
# pack-author builds this, tests it against synthetic fixtures, and dry-runs
# it against the real tree for real numbers, but does not invoke --execute
# against the real tree itself — that is the mayor/operator's call. Same
# second-party-verification reasoning as the merge exemption: an author that
# both writes the deletion logic and pulls the trigger on real data removes
# the only check on its own mistake.
#
# USAGE
#
#   gc maintainer-pr-review reap-lint-cache                 # dry run (default)
#   gc maintainer-pr-review reap-lint-cache --execute        # actually delete
#   gc maintainer-pr-review reap-lint-cache --root <path>    # override root
#   gc maintainer-pr-review reap-lint-cache --json           # machine-readable
#
# Exit codes: 0 ran (dry run or execute, whether or not anything was found);
# 1 root does not exist, isn't a directory, or fails the root safety check;
# 2 bad arguments; 3 internal safety check tripped (should never happen —
# see the pre-delete basename re-check below).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Same resolution dead-letters.sh uses: a run from any cwd must name the city
# root explicitly, or a relative default would quietly walk an empty (or
# wrong) tree and report "0 found" instead of failing loudly.
if [[ -z "${GC_CITY_ROOT:-}" ]]; then
    GC_CITY_ROOT="$(cd "$PACK_DIR/../.." && pwd)"
    export GC_CITY_ROOT
fi

usage() {
    awk 'NR<3 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "${BASH_SOURCE[0]}"
}

ROOT="$GC_CITY_ROOT/.gc/maintainer-pr-review"
EXECUTE="false"
JSON="false"

args=()
for a in "$@"; do
    case "$a" in
        -h|--help) usage; exit 0 ;;
        *) args+=("$a") ;;
    esac
done

i=0
while (( i < ${#args[@]} )); do
    case "${args[$i]}" in
        --execute) EXECUTE="true" ;;
        --json) JSON="true" ;;
        --root)
            i=$((i + 1))
            if (( i >= ${#args[@]} )); then
                echo "reap-lint-cache: --root needs a path" >&2
                exit 2
            fi
            ROOT="${args[$i]}"
            ;;
        --root=*) ROOT="${args[$i]#--root=}" ;;
        *)
            echo "reap-lint-cache: unrecognized argument: ${args[$i]}" >&2
            exit 2
            ;;
    esac
    i=$((i + 1))
done

if [[ ! -d "$ROOT" ]]; then
    echo "reap-lint-cache: root does not exist or is not a directory: $ROOT" >&2
    exit 1
fi
ROOT="$(cd "$ROOT" && pwd)"

# A destructive tree-walk is only as safe as its root. This tool exists to
# clean exactly one kind of tree, so refuse anything whose last path segment
# isn't its name — that turns a typo'd --root, or GC_CITY_ROOT resolving
# somewhere unexpected, into a loud refusal instead of a silent "0 found" (a
# wrong-but-existing root) or, worse, a walk of an unintended tree that
# happens to contain a directory with this name.
if [[ "$(basename "$ROOT")" != "maintainer-pr-review" ]]; then
    echo "reap-lint-cache: refusing root whose last path segment isn't" \
         "'maintainer-pr-review': $ROOT" >&2
    exit 1
fi

human_kb() {
    local kb="$1"
    if (( kb >= 1073741824 )); then awk -v k="$kb" 'BEGIN{printf "%.1fT", k/1073741824}'
    elif (( kb >= 1048576 )); then awk -v k="$kb" 'BEGIN{printf "%.1fG", k/1048576}'
    elif (( kb >= 1024 )); then awk -v k="$kb" 'BEGIN{printf "%.1fM", k/1024}'
    else printf '%dK' "$kb"
    fi
}

# -prune stops find from descending into a matched directory's contents —
# we only need the name, and skipping the walk avoids stat'ing everything
# inside potentially large cache dirs. Plain -type d never matches a
# symlink (even one pointing at a directory), so a symlink named
# golangci-lint-cache — which nothing in this tree creates, but a future
# change might — is never a delete target here.
CACHE_DIRS=()
while IFS= read -r -d '' dir; do
    CACHE_DIRS+=("$dir")
done < <(find "$ROOT" -type d -name 'golangci-lint-cache' -prune -print0 | sort -z)

total_kb=0
REPORT_LINES=()
for dir in "${CACHE_DIRS[@]}"; do
    kb="$(du -sk "$dir" 2>/dev/null | cut -f1)"
    kb="${kb:-0}"
    total_kb=$(( total_kb + kb ))
    REPORT_LINES+=("$kb"$'\t'"$dir")
done

if [[ "$JSON" == "true" ]]; then
    dirs_stream=""
    if (( ${#REPORT_LINES[@]} > 0 )); then
        dirs_stream="$(printf '%s\n' "${REPORT_LINES[@]}")"
    fi
    printf '%s' "$dirs_stream" | jq -R -s \
        --arg root "$ROOT" \
        --argjson execute "$EXECUTE" \
        --argjson total_kb "$total_kb" '
        split("\n") | map(select(length > 0)) |
        map(split("\t") | {path: .[1], kb: (.[0] | tonumber)}) as $dirs |
        {root: $root, dry_run: ($execute | not), count: ($dirs | length),
         total_kb: $total_kb, dirs: $dirs}
    '
else
    echo "reap-lint-cache: root=$ROOT"
    echo "reap-lint-cache: found ${#CACHE_DIRS[@]} golangci-lint-cache dir(s)," \
         "$(human_kb "$total_kb") reclaimable"
    for line in "${REPORT_LINES[@]+"${REPORT_LINES[@]}"}"; do
        kb="${line%%$'\t'*}"
        dir="${line#*$'\t'}"
        printf '  %8s  %s\n' "$(human_kb "$kb")" "$dir"
    done
fi

if [[ "$EXECUTE" == "true" ]]; then
    for dir in "${CACHE_DIRS[@]+"${CACHE_DIRS[@]}"}"; do
        # Belt-and-suspenders: never trust a stale or tampered array over the
        # one invariant that makes this whole tool safe. set -e turns this
        # into a hard abort, not a skip, if it ever fires.
        if [[ "$(basename "$dir")" != "golangci-lint-cache" ]]; then
            echo "reap-lint-cache: BUG: refusing to delete unexpected path:" \
                 "$dir" >&2
            exit 3
        fi
        rm -rf -- "$dir"
    done
    if [[ "$JSON" != "true" ]]; then
        echo "reap-lint-cache: deleted ${#CACHE_DIRS[@]} dir(s)," \
             "reclaimed $(human_kb "$total_kb")"
    fi
elif [[ "$JSON" != "true" ]]; then
    echo "reap-lint-cache: dry run — nothing deleted. Re-run with --execute" \
         "to delete."
fi
