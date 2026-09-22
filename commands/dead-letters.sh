#!/usr/bin/env bash
#
# dead-letters.sh — see, and un-stick, the PRs mpr has permanently given up on
# (gm-cyzfs3).
#
# WHAT A DEAD-LETTER IS
#
# order-review-queue.py retries a failing PR with exponential backoff and, after
# MPR_QUEUE_MAX_FAIL_ATTEMPTS (default 5) failures on the SAME head, marks it
# `dead_lettered`. From then on BOTH first_due_pr() and rederive_due() skip it.
# The only documented escape is "its head SHA changes" — which means the PR is
# waiting on a contributor to push, for unrelated reasons, forever.
#
# WHY THIS COMMAND EXISTS
#
# That state used to be invisible. It left exactly ONE trace: a single mail, at
# the moment of the drop, into an inbox with hundreds unread. No listing showed
# it, no tick mentioned it, and `gc` had no way to ask. On 2026-08-20 the live
# queue held 19 dead-lettered PRs; the mayor, actively watching for them, could
# account for 2.
#
# Worse, 12 of the 19 were dead-lettered by a BUG rather than by a bad PR:
# review-pr's only handoff channel is its final `echo "$RUN_DIR"`, so a non-zero
# exit after synthesis discarded reviews that had run to completion — every
# artifact written, every gate applied. The queue booked each of those as a
# failed attempt. Five and the PR was gone. One of the twelve was an auto-merge.
#
# run-pr now adopts such a run instead of discarding it
# (mpr_salvage_completed_run, scripts/review-failure-lib.sh) — but that only
# prevents the NEXT one. A dead_lettered entry is never re-picked, so it can
# never reach the fixed code path on its own. Draining the ones already stuck is
# what this command is for.
#
# WHAT RECOVERY DOES AND DOES NOT DO
#
# It clears `dead_lettered` and resets `attempt_count`, and nothing else.
# Recovery does NOT merge, publish, comment, or re-run a review by itself. The PR
# simply becomes eligible for the queue again and takes the NORMAL run-pr path on
# the next tick, with
# every downstream gate — CodeQL escalation, the mergeable-category guard, the
# repo merge policy, the human-hold stopgap — running exactly as it always does.
#
# The attempt_count reset is not cosmetic: retry_due()'s backoff is computed from
# it, so recovering with the count left at 5 would re-queue the PR straight into a
# 24h-capped backoff window — technically recovered, invisibly still stuck.
#
# USAGE
#
#   gc maintainer-pr-review dead-letters                      # list, with recoverability
#   gc maintainer-pr-review dead-letters --json               # machine-readable
#   gc maintainer-pr-review dead-letters --recover all-recoverable
#   gc maintainer-pr-review dead-letters --recover gastownhall/gascity#4933
#   gc maintainer-pr-review dead-letters --recover all-recoverable --dry-run
#
# Exit codes: 0 listed / recovered (or nothing to recover), 1 a targeted
# --recover matched no dead-lettered entry.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
QUEUE="$PACK_DIR/scripts/order-review-queue.py"

# The queue script resolves STATE_FILE and ARTIFACT_ROOT relative to the city
# root, so a run from any cwd must name it explicitly or it will read an empty
# state file and cheerfully report "No dead-lettered PRs."
if [[ -z "${GC_CITY_ROOT:-}" ]]; then
    GC_CITY_ROOT="$(cd "$PACK_DIR/../.." && pwd)"
    export GC_CITY_ROOT
fi

# Print the leading comment block, whatever length it is. A hardcoded line range
# drifts silently the moment the header is edited — truncating the help, or worse,
# spilling shell source into it.
usage() {
    awk 'NR<3 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "${BASH_SOURCE[0]}"
}

args=()
for a in "$@"; do
    case "$a" in
        -h|--help) usage; exit 0 ;;
        *) args+=("$a") ;;
    esac
done

recover=""
passthru=()
i=0
while (( i < ${#args[@]} )); do
    case "${args[$i]}" in
        --recover)
            i=$((i + 1))
            if (( i >= ${#args[@]} )); then
                echo "dead-letters: --recover needs a PR key or 'all-recoverable'" >&2
                exit 2
            fi
            recover="${args[$i]}"
            ;;
        --recover=*) recover="${args[$i]#--recover=}" ;;
        *) passthru+=("${args[$i]}") ;;
    esac
    i=$((i + 1))
done

if [[ -n "$recover" ]]; then
    exec python3 "$QUEUE" --recover "$recover" ${passthru[@]+"${passthru[@]}"}
fi

exec python3 "$QUEUE" --list-dead-letters ${passthru[@]+"${passthru[@]}"}
