#!/usr/bin/env bash
#
# retention-report.sh — read-only run-dir retention report for
# .gc/maintainer-pr-review (gm-lrj42p, follow-up to gm-0uok4q).
#
# WHAT THIS IS THE SAFE FIRST CUT OF
#
# gm-lrj42p asked for "a general run-dir retention policy": which of the
# 4776 run dirs (1615 PRs, 2026-09-19 measurement) are safe to reclaim.
# Unlike gm-0uok4q's golangci-lint-cache reaper (which only ever touches a
# regenerable cache dir NESTED inside a run dir), this is about the run dirs
# themselves — materially higher risk, since a run dir can be the only copy
# of hold-ruling evidence or an unlanded fixup commit. Per the standing
# report-before-reaping pattern (validated on gm-0uok4q and gm-xeux45),
# this ships ONLY the read-only report: no --execute, no deletion path at
# all. Actual reaping is a follow-up bead once a human has looked at real
# report output and confirmed the retention rule below is the one they want.
#
# THE THREE HAZARDS gm-lrj42p CARRIED FORWARD FROM gm-0uok4q, AND HOW THIS
# REPORT HANDLES EACH
#
# 1. A LIVE open hold bead can cite a run dir by absolute path as evidence
#    for a human ruling. Both call sites that file these beads
#    (run-pr.sh's mpr_hold_notice / skip-too-large paths) always set
#    metadata "mpr.run_dir" to the run dir's absolute path, and both always
#    apply the mpr-human-hold label — the pack's OWN existing production
#    code already keys off exactly that label (run-pr.sh's
#    `bd list --status open --label mpr-human-hold --json --limit 0`) to
#    find live holds, so this script reuses that query rather than
#    re-deriving a parallel definition. Belt-and-braces: on top of the
#    structured metadata field, this also regex-scrapes every
#    `.gc/maintainer-pr-review` path out of the bead's raw JSON (title,
#    description, notes, metadata values alike) and pins whatever run dir
#    each one normalizes to — catching any hold whose metadata field is
#    missing, stale-schema, or simply wrong, at negligible extra cost.
#    On-disk marker files (human-hold.json etc., ~2192 of them, mostly
#    stale leftovers per gm-lrj42p's own measurement) are NOT consulted —
#    only live bd query results count as pins.
#
# 2. An unlanded fix-executor-commit.bundle can be THE ONLY copy of a
#    fixup commit ("the bare SHA exists in no repository" until landed —
#    gm-eripg6's own words). Verifying "landed" needs either a durable
#    local repo mirror (this pack keeps none — every clone site in
#    run-pr.sh is `git clone --filter=blob:none` into a throwaway
#    $tmpdir, confirmed by grep, nothing cached) or a live network call
#    (`git ls-remote` / `gh api`) per bundle. A read-only report has no
#    business making network calls to compute a number a human is about
#    to read, so THIS SCRIPT PINS UNCONDITIONALLY: any run dir containing
#    a fix-executor-commit.bundle is never reclaimable, regardless of its
#    hold bead's status. That is strictly more conservative than "pinned
#    only while a hold bead is open" — a hold can be closed for reasons
#    unrelated to the bundle actually landing, and this report does not
#    trust that inference. A live landed-check, if wanted later, is a
#    separate opt-in follow-up, not a default behavior here.
#
# 3. runs/latest is load-bearing (referenced in backup logs) and the
#    newest N runs per PR are the ones anyone is likely to still need.
#    This script reads the runs/latest SYMLINK TARGET explicitly (rather
#    than assuming it is always the lexicographically-newest run dir) and
#    always keeps it, on top of keeping the newest --keep-n run dirs per
#    PR by directory name (run dirs are named YYYYMMDDTHHMMSSZ, so a plain
#    lexicographic sort is already a correct chronological sort — no date
#    parsing needed to rank them).
#
# A run dir survives if ANY of the above apply; only a run dir matching
# NONE of them is reported reclaimable. Size (`du -sk`) is computed only
# for reclaimable run dirs, to keep this fast on a large tree — pinned/kept
# counts are reported without sizing every surviving dir.
#
# NEVER SELF-EXECUTED, AND THIS CUT HAS NOTHING TO EXECUTE. Mirroring the
# standing never-self-merge rule and reap-lint-cache.sh's own precedent:
# pack-author builds this, tests it against synthetic fixtures, and
# dry-runs it against the real tree for real numbers, but the actual
# deletion logic does not exist yet in this pack at all — that is
# deliberately deferred to a follow-up bead once a human has read this
# report's real output.
#
# USAGE
#
#   gc maintainer-pr-review retention-report                # human report
#   gc maintainer-pr-review retention-report --root <path>  # override root
#   gc maintainer-pr-review retention-report --json         # machine-readable
#   gc maintainer-pr-review retention-report --keep-n <N>   # default 3
#
# Exit codes: 0 ran (whether or not anything is reclaimable); 1 root does
# not exist, isn't a directory, or fails the root safety check; 2 bad
# arguments; 3 the live hold-bead query failed, was empty, or returned
# invalid JSON -- every run dir is reported pinned (hold-unknown) rather
# than guessing zero live holds (gm-ys91ss).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Same resolution reap-lint-cache.sh / dead-letters.sh use: a run from any
# cwd must name the city root explicitly, or a relative default would
# quietly walk an empty (or wrong) tree and report "0 found" instead of
# failing loudly.
if [[ -z "${GC_CITY_ROOT:-}" ]]; then
    GC_CITY_ROOT="$(cd "$PACK_DIR/../.." && pwd)"
    export GC_CITY_ROOT
fi

usage() {
    awk 'NR<3 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "${BASH_SOURCE[0]}"
}

ROOT="$GC_CITY_ROOT/.gc/maintainer-pr-review"
JSON="false"
KEEP_N=3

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
        --json) JSON="true" ;;
        --root)
            i=$((i + 1))
            if (( i >= ${#args[@]} )); then
                echo "retention-report: --root needs a path" >&2
                exit 2
            fi
            ROOT="${args[$i]}"
            ;;
        --root=*) ROOT="${args[$i]#--root=}" ;;
        --keep-n)
            i=$((i + 1))
            if (( i >= ${#args[@]} )); then
                echo "retention-report: --keep-n needs a number" >&2
                exit 2
            fi
            KEEP_N="${args[$i]}"
            ;;
        --keep-n=*) KEEP_N="${args[$i]#--keep-n=}" ;;
        *)
            echo "retention-report: unrecognized argument: ${args[$i]}" >&2
            exit 2
            ;;
    esac
    i=$((i + 1))
done

if ! [[ "$KEEP_N" =~ ^[0-9]+$ ]]; then
    echo "retention-report: --keep-n must be a non-negative integer, got: $KEEP_N" >&2
    exit 2
fi

if [[ ! -d "$ROOT" ]]; then
    echo "retention-report: root does not exist or is not a directory: $ROOT" >&2
    exit 1
fi
ROOT="$(cd "$ROOT" && pwd)"

# Same root safety check as reap-lint-cache.sh, same reasoning: a
# destructive-adjacent tree-walk (this one only reports, but its output is
# meant to drive a future deletion) is only as safe as its root.
if [[ "$(basename "$ROOT")" != "maintainer-pr-review" ]]; then
    echo "retention-report: refusing root whose last path segment isn't" \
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

# normalize_to_rundir <path> — walk up from any path found inside a run dir
# (the run dir itself, or a file/subdir under it, e.g. a bundle) until the
# current segment's PARENT is literally named "runs" — that segment is the
# run dir. Prints nothing and returns 1 if the path never resolves under a
# "runs/<something>" segment (e.g. garbage input).
normalize_to_rundir() {
    local p="$1"
    while [[ -n "$p" && "$p" != "/" && "$p" != "." ]]; do
        if [[ "$(basename "$(dirname "$p")")" == "runs" ]]; then
            printf '%s\n' "$p"
            return 0
        fi
        p="$(dirname "$p")"
    done
    return 1
}

# ---------------------------------------------------------------------------
# Pin set 1: live open hold beads.
#
# gm-ys91ss: run-pr.sh runs this exact same query for find-or-create DEDUP
# on a new hold bead -- failing open there at worst files a duplicate hold
# + duplicate mail, annoying but not deletion-adjacent. THIS call site's
# answer instead decides what a human is told is safe to reclaim, so it
# must not fail the same way: a failed, empty, or malformed query is never
# indistinguishable from an honest "no live holds" answer. hold_query_ok
# tracks whether this query can be trusted at all; the classify loop below
# force-pins every run dir (reason "hold-unknown") whenever it can't,
# instead of trusting a PIN_HOLD that might just be wrong-but-empty.
# ---------------------------------------------------------------------------
declare -A PIN_HOLD=()
hold_query_ok="true"

if ! hold_json="$(bd list --status open --label mpr-human-hold --json --limit 0 2>/dev/null)"; then
    hold_query_ok="false"
    hold_json='[]'
fi
if [[ -z "$hold_json" ]]; then
    hold_query_ok="false"
    hold_json='[]'
fi
if ! printf '%s' "$hold_json" | jq -e . >/dev/null 2>&1; then
    hold_query_ok="false"
    hold_json='[]'
fi

if [[ "$hold_query_ok" == "false" ]]; then
    echo "retention-report: WARNING: hold-bead query failed, was empty, or" \
         "returned invalid JSON; every run dir is being reported pinned" \
         "(hold-unknown) and reclaimable is forced to 0 for this run --" \
         "rerun once bd is healthy for a real count" >&2
fi

# (a) structured field every hold-filing call site sets.
while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    PIN_HOLD["$p"]=1
done < <(printf '%s' "$hold_json" | jq -r '.[] | .metadata."mpr.run_dir" // empty' 2>/dev/null || true)

# (b) belt-and-braces free-text fallback across the whole bead (title,
# description, notes, metadata values). JSON string content escapes real
# newlines/tabs as literal backslash-n / backslash-t — unescape those to
# real spaces first, or the path match would run on past them into
# following prose (e.g. "...runs/20260919T012523Z\n\nThe orchestrator"
# would otherwise extract a corrupted "run dir" with garbage appended,
# silently failing to pin the real one).
while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    if rd="$(normalize_to_rundir "$p")"; then
        PIN_HOLD["$rd"]=1
    fi
done < <(printf '%s' "$hold_json" \
    | sed -e 's/\\n/ /g' -e 's/\\t/ /g' -e 's/\\r/ /g' \
    | grep -oE '[^"[:space:]]*\.gc/maintainer-pr-review/[^"[:space:]]*' 2>/dev/null || true)

# ---------------------------------------------------------------------------
# Pin set 2: any run dir holding an unlanded-or-unverified fixup bundle.
# ---------------------------------------------------------------------------
declare -A PIN_BUNDLE=()
while IFS= read -r -d '' f; do
    PIN_BUNDLE["$(dirname "$f")"]=1
done < <(find "$ROOT" -type f -name 'fix-executor-commit.bundle' -print0 2>/dev/null)

# ---------------------------------------------------------------------------
# Walk PR dirs, classify every run dir: latest-target, newest-N ("recent"),
# or a candidate for reclaim (pending the two pin sets above).
# ---------------------------------------------------------------------------
declare -A PIN_LATEST=()
declare -A KEEP_RECENT=()
ALL_RUNDIRS=()
total_prs=0

while IFS= read -r -d '' prdir; do
    total_prs=$((total_prs + 1))
    rundirs=()
    while IFS= read -r -d '' rd; do
        rundirs+=("$rd")
    done < <(find "$prdir/runs" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null | sort -z)

    if [[ -L "$prdir/runs/latest" ]]; then
        lt="$(readlink -f "$prdir/runs/latest" 2>/dev/null || true)"
        [[ -n "$lt" ]] && PIN_LATEST["$lt"]=1
    fi

    n_total=${#rundirs[@]}
    keep_from=$(( n_total - KEEP_N ))
    (( keep_from < 0 )) && keep_from=0

    idx=0
    for rd in "${rundirs[@]+"${rundirs[@]}"}"; do
        ALL_RUNDIRS+=("$rd")
        (( idx >= keep_from )) && KEEP_RECENT["$rd"]=1
        idx=$((idx + 1))
    done
done < <(find "$ROOT" -mindepth 2 -maxdepth 2 -type d -name 'pr-*' -print0 2>/dev/null | sort -z)

# ---------------------------------------------------------------------------
# Classify + size. Only reclaimable dirs get du'd, to stay fast on a large
# tree — pinned/kept dirs are counted, not sized.
# ---------------------------------------------------------------------------
n_hold=0 n_bundle=0 n_latest=0 n_recent=0 n_hold_unknown=0 n_reclaim=0 reclaim_kb=0
RECLAIM_LINES=()
JSON_ROWS=()

for rd in "${ALL_RUNDIRS[@]+"${ALL_RUNDIRS[@]}"}"; do
    reasons=()
    [[ -n "${PIN_HOLD[$rd]:-}" ]]    && { reasons+=("hold");   n_hold=$((n_hold + 1)); }
    [[ -n "${PIN_BUNDLE[$rd]:-}" ]]  && { reasons+=("bundle"); n_bundle=$((n_bundle + 1)); }
    [[ -n "${PIN_LATEST[$rd]:-}" ]]  && { reasons+=("latest"); n_latest=$((n_latest + 1)); }
    [[ -n "${KEEP_RECENT[$rd]:-}" ]] && { reasons+=("recent"); n_recent=$((n_recent + 1)); }
    if [[ "$hold_query_ok" == "false" ]]; then
        reasons+=("hold-unknown")
        n_hold_unknown=$((n_hold_unknown + 1))
    fi

    if (( ${#reasons[@]} == 0 )); then
        kb="$(du -sk "$rd" 2>/dev/null | cut -f1)"
        kb="${kb:-0}"
        n_reclaim=$((n_reclaim + 1))
        reclaim_kb=$((reclaim_kb + kb))
        RECLAIM_LINES+=("$kb"$'\t'"$rd")
        JSON_ROWS+=("$rd"$'\t'"true"$'\t'"$kb"$'\t'"")
    else
        reason_csv="$(IFS=,; echo "${reasons[*]}")"
        JSON_ROWS+=("$rd"$'\t'"false"$'\t'""$'\t'"$reason_csv")
    fi
done

if [[ "$JSON" == "true" ]]; then
    rows_stream=""
    if (( ${#JSON_ROWS[@]} > 0 )); then
        rows_stream="$(printf '%s\n' "${JSON_ROWS[@]}")"
    fi
    printf '%s' "$rows_stream" | jq -R -s \
        --arg root "$ROOT" \
        --argjson keep_n "$KEEP_N" \
        --argjson total_prs "$total_prs" \
        --argjson total_run_dirs "${#ALL_RUNDIRS[@]}" \
        --argjson hold_query_ok "$hold_query_ok" \
        --argjson pinned_hold "$n_hold" \
        --argjson pinned_hold_unknown "$n_hold_unknown" \
        --argjson pinned_bundle "$n_bundle" \
        --argjson pinned_latest "$n_latest" \
        --argjson kept_recent "$n_recent" \
        --argjson reclaimable_count "$n_reclaim" \
        --argjson reclaimable_kb "$reclaim_kb" '
        split("\n") | map(select(length > 0)) |
        map(split("\t") | {
            path: .[0],
            reclaimable: (.[1] == "true"),
            kb: (if .[2] == "" then null else (.[2] | tonumber) end),
            reasons: (if .[3] == "" then [] else (.[3] | split(",")) end)
        }) as $rows |
        {root: $root, keep_n: $keep_n, total_prs: $total_prs,
         total_run_dirs: $total_run_dirs, hold_query_ok: $hold_query_ok,
         pinned_hold: $pinned_hold, pinned_hold_unknown: $pinned_hold_unknown,
         pinned_bundle: $pinned_bundle, pinned_latest: $pinned_latest,
         kept_recent: $kept_recent, reclaimable_count: $reclaimable_count,
         reclaimable_kb: $reclaimable_kb, run_dirs: $rows}
    '
else
    echo "retention-report: root=$ROOT (keep-n=$KEEP_N)"
    echo "retention-report: $total_prs PR dir(s), ${#ALL_RUNDIRS[@]} run dir(s) total"
    echo "retention-report: pinned — hold=$n_hold hold-unknown=$n_hold_unknown" \
         "bundle=$n_bundle latest=$n_latest" \
         "(a run dir can match more than one reason)"
    echo "retention-report: kept — newest $KEEP_N per PR = $n_recent run dir(s)"
    echo "retention-report: reclaimable — $n_reclaim run dir(s)," \
         "$(human_kb "$reclaim_kb")"
    if (( ${#RECLAIM_LINES[@]} > 0 )); then
        echo "retention-report: reclaimable dirs:"
        for line in "${RECLAIM_LINES[@]}"; do
            kb="${line%%$'\t'*}"
            dir="${line#*$'\t'}"
            printf '  %8s  %s\n' "$(human_kb "$kb")" "$dir"
        done
    fi
    echo "retention-report: read-only — no deletion logic exists for this" \
         "scope yet; this report is evidence for a follow-up bead."
fi

# gm-ys91ss: the report above still runs to completion on a broken hold
# query (every run dir forced-pinned, so there is something useful to show
# a human either way) but the exit code must say so, distinctly from a
# clean 0, so a caller scripting on top of this can tell "reclaimable: 0
# dirs, verified" apart from "reclaimable: 0 dirs, because the query that
# would have found more was broken."
if [[ "$hold_query_ok" == "false" ]]; then
    exit 3
fi
