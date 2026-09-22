#!/usr/bin/env bash
#
# do-not-merge-lib.sh — the "do not merge" title guard (gm-8wm1j).
#
# Operator rule (2026-07-28): a PR whose title marks it do-not-merge must
# never be merged by mpr, whatever the ensemble decided. A contributor
# writing "[DO NOT MERGE]" is stating an intent no verdict may override,
# and the cost of honoring it wrongly (a review pass skipped) is far below
# the cost of ignoring it once.
#
# Two guard points, because they fail differently:
#   queue — scripts/order-review-queue.py::pr_in_scope keeps these PRs out
#           of review passes entirely (they never get picked up).
#   merge — this predicate, called immediately before every `gh pr merge`
#           site (publish-review.sh, clear-hold.sh), so a DIRECT invocation
#           on an already-reviewed PR still cannot merge it.
#
# The queue gate alone is not sufficient: run-pr/review-pr can be pointed at
# a specific PR number by hand, bypassing the queue entirely. The merge gate
# alone is not sufficient either: without it we would still burn a full
# ensemble on a PR that can never land.
#
# Motivating case: gastownhall/gascity#4784
#   "[DO NOT MERGE] feat(beads): migrate gascity to bd proxied-server mode"
#
# Match semantics are kept identical to the Python side
# (order-review-queue.py::is_do_not_merge_title) — if you change one,
# change both and update tests/test-do-not-merge-title.sh.

# is_do_not_merge_title <title>
#
# Returns 0 (true) when the title marks the PR do-not-merge.
#
# Matches case-insensitively:
#   - "do not merge" with any run of space / underscore / hyphen between
#     words: "[DO NOT MERGE]", "DO-NOT-MERGE", "do_not_merge"
#   - a bare "DNM" token, word-bounded so "dnmap" and friends are untouched.
is_do_not_merge_title() {
    local title="${1:-}"
    local lowered
    lowered="$(printf '%s' "$title" | tr '[:upper:]' '[:lower:]')"

    # "do not merge" with arbitrary separators between the three words.
    if [[ "$lowered" =~ do[[:space:]_-]*not[[:space:]_-]*merge ]]; then
        return 0
    fi

    # Bare DNM token. Bracket the string with spaces and require non-word
    # neighbours so a substring hit (e.g. "dnmap") does not trigger.
    if [[ " ${lowered//[^a-z0-9]/ } " == *" dnm "* ]]; then
        return 0
    fi

    return 1
}

# pr_title_from_run_dir <run_dir>
#
# Best-effort title lookup for the merge sites, which have a run dir but no
# title variable of their own. Prints the empty string when metadata.json is
# absent or unparseable — callers treat "no title" as "not do-not-merge",
# matching the pre-guard behavior rather than failing a merge on missing data.
pr_title_from_run_dir() {
    local run_dir="${1:-}"
    [[ -n "$run_dir" && -r "$run_dir/metadata.json" ]] || return 0
    jq -r '.title // ""' "$run_dir/metadata.json" 2>/dev/null || true
}
