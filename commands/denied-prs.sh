#!/usr/bin/env bash
#
# denied-prs.sh — see the per-PR denylist, and why each entry is there
# (ga-nosd7s).
#
# WHAT THE DENYLIST IS
#
# denied-prs.txt is a manual, per-PR "never touch this" list — for skips that
# fit no other rule: author scope, a draft, a repo-policy call, a cost-control
# stopgap. order-review-queue.py's queued_prs() checks it before a PR ever
# enters the sweep; a denied PR gets no attempt, no failure, and no
# dead-letter. That is a DIFFERENT mechanism from the dead-letter queue (see
# `gc maintainer-pr-review dead-letters`), which is about PRs the queue tried
# and gave up on — this command does not touch or report on that queue.
#
# WHY THIS COMMAND EXISTS
#
# The skip used to be a bare `continue` with zero trace: nothing said a PR was
# held back, or why, anywhere but a human-readable comment in the file itself.
# Every current entry already carries that comment, written directly above
# the line it explains — this command parses it out rather than asking for a
# new format, so it works on every entry already in the file today.
#
# USAGE
#
#   gc maintainer-pr-review denied-prs                # list, with each reason
#   gc maintainer-pr-review denied-prs --json          # machine-readable
#
# This command is read-only: it cannot add, remove, or otherwise change a
# denylist entry. Edit denied-prs.txt directly for that.
#
# Exit codes: 0 always (an empty denylist is a normal, healthy state).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
QUEUE="$PACK_DIR/scripts/order-review-queue.py"

# The queue script resolves denied-prs.txt relative to the city root, so a run
# from any cwd must name it explicitly or it will read a nonexistent file and
# cheerfully report "No denied PRs."
if [[ -z "${GC_CITY_ROOT:-}" ]]; then
    GC_CITY_ROOT="$(cd "$PACK_DIR/../.." && pwd)"
    export GC_CITY_ROOT
fi

# Print the leading comment block, whatever length it is. A hardcoded line
# range drifts silently the moment the header is edited.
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

exec python3 "$QUEUE" --list-denied ${args[@]+"${args[@]}"}
