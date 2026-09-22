#!/usr/bin/env bash
# commit-readback-lib.sh — read the maintainer fix commit back from GitHub for
# verifier context, and tell a propagation LAG apart from a genuinely MISSING
# commit (gm-wujft).
#
# THE BUG THIS EXISTS TO FIX
#
# run_verifier used to fetch the fix commit's file list with a single shot:
#
#     gh api "repos/$REPO/commits/$SHA" --jq '.files' > maintainer-commit-files.json 2>/dev/null || true
#
# The fix executor pushes and we ask for the commit seconds later, so this races
# GitHub's own replication. On a miss the endpoint answers 422/404 and `gh` writes
# the ERROR BODY to the output file:
#
#     {"message":"No commit found for SHA: 474a0b6d26...","status":"422"}
#
# which was then pasted verbatim into the verifier prompt under the heading
# "MAINTAINER COMMIT FILE CHANGES". A verifier reading that reasonably concluded
# the commit was unavailable. On gastownhall/gascity#4490 codex's ONLY concern was
# "commit is unavailable locally and via the supplied GitHub lookup, so its diff
# and test results could not be independently rechecked" — combined verdict
# `concern`, run exited without merging. The commit had been pushed all along:
# 474a0b6d2 was the PR head, and `gh api .../commits/474a0b6d26...` resolved fine
# once asked again later.
#
# Impact is a delay, not permanent stranding: the queue re-picks the PR on a
# changed head, and the fix executor changes the head whenever it commits. What it
# costs is a wasted full ensemble + verification pass and at least one queue
# cooldown — and, worse, it teaches `concern` to mean "our plumbing hiccuped",
# which is exactly the signal a maintainer cannot act on. (The one shape that
# COULD strand is a fix-merge whose executor applies NO commit and which exits on
# this same concern: no head change, so nothing triggers a re-pick. Not observed —
# recorded as the case to watch.)
#
# THE APPROACH
#
# 1. Retry the read with a bounded doubling backoff, matching the stack-rebase and
#    docs-revalidate lag ladders already in run-pr.sh.
# 2. When it still fails, do not guess. The push either landed or it did not, and
#    a DIFFERENT endpoint can answer that: if the PR head is this commit, the push
#    demonstrably landed and the miss is replication lag. Preferring an
#    independent authority over a retry of the same failing read is the point —
#    widening the timeout alone would not distinguish the two cases.
# 3. Give the verifier a plain-language note instead of an error blob, and tell it
#    explicitly not to spend a verdict on the race.
#
# What this deliberately does NOT do: discount a verdict after the fact because
# the read-back missed. That would also discount a substantive concern that merely
# co-occurred with a lag. The cure is to stop feeding the verifier something
# misleading (here) and to rule the inference out in verifier-prompt.txt.
#
# Sourced by commands/run-pr.sh; unit-tested directly by
# tests/test-commit-readback.sh (no orchestrator run, no network, no model call).
#
# Knobs:
#   MPR_COMMIT_FETCH_ATTEMPTS  retries AFTER the first try (default 3)
#   MPR_COMMIT_FETCH_SLEEP     initial backoff seconds, doubling (default 2; 0 = no sleep)

# mpr_commit_files_readback REPO_FULL PR_NUMBER SHA OUT_JSON
#   Echoes a classification on stdout:
#     ok      — got the file list; OUT_JSON holds a JSON array
#     lag     — no file list, but the commit is CONFIRMED present (it is the PR head)
#     absent  — no file list, and we could not confirm the commit exists
#   OUT_JSON is written ONLY in the `ok` case; on any other outcome it is removed,
#   so no later reader can mistake a leftover error body for a file list.
#   Always returns 0 — the classification is the result, and a read-back problem
#   must never abort a run.
mpr_commit_files_readback() {
    local repo="${1:-}" pr="${2:-}" sha="${3:-}" out="${4:-}"
    if [[ -z "$repo" || -z "$sha" || -z "$out" ]]; then
        echo absent
        return 0
    fi

    local attempts=0
    local max_attempts="${MPR_COMMIT_FETCH_ATTEMPTS:-3}"
    local sleep_seconds="${MPR_COMMIT_FETCH_SLEEP:-2}"

    while :; do
        # `gh api` writes an error body to stdout on a failed request, so a
        # non-zero exit is not the only failure mode: require the result to
        # actually BE the array we asked for.
        if gh api "repos/$repo/commits/$sha" --jq '.files' > "$out" 2>/dev/null \
           && [[ -s "$out" ]] \
           && jq -e 'type == "array"' "$out" >/dev/null 2>&1; then
            echo ok
            return 0
        fi
        if (( attempts >= max_attempts )); then
            break
        fi
        if (( sleep_seconds > 0 )); then
            sleep "$sleep_seconds"
        fi
        sleep_seconds=$(( sleep_seconds * 2 ))
        attempts=$(( attempts + 1 ))
    done

    rm -f "$out"

    # Independent authority: a different endpoint that can prove the push landed.
    local head_oid=""
    if [[ -n "$pr" ]]; then
        head_oid="$(gh pr view -R "$repo" "$pr" --json headRefOid --jq '.headRefOid // empty' 2>/dev/null || echo "")"
    fi
    if [[ -n "$head_oid" && "$head_oid" == "$sha" ]]; then
        echo lag
        return 0
    fi

    echo absent
    return 0
}

# mpr_commit_files_note STATUS SHA PR_NUMBER FILES_JSON
#   Emit the "MAINTAINER COMMIT FILE CHANGES" section for the verifier prompt.
#   The wording is load-bearing, which is why it is here and covered by tests: a
#   verifier told only "unavailable" reaches for `concern` on principle, so the
#   lag case has to state that the commit is confirmed to exist AND rule out the
#   inference explicitly.
mpr_commit_files_note() {
    local status="${1:-}" sha="${2:-}" pr="${3:-}" files_json="${4:-}"
    echo
    echo "MAINTAINER COMMIT FILE CHANGES"
    case "$status" in
        ok)
            echo '```json'
            cat "$files_json"
            echo '```'
            ;;
        lag)
            echo "(Not available in this run.)"
            echo
            echo "GitHub had not yet propagated this commit to its commits API when we asked."
            echo "The commit EXISTS and the push SUCCEEDED: $sha is the current head of"
            echo "PR #$pr, confirmed through a separate endpoint. This is a read-after-write"
            echo "race inside GitHub — it is NOT a missing, unreachable, or unverifiable commit."
            echo
            echo "Judge the fix from the PLAN APPLIED and EXECUTOR REPORT below. Do NOT return"
            echo "'concern' or 'block' because this file list was unavailable: it carries no"
            echo "information about the quality of the fix."
            ;;
        *)
            echo "(Not available in this run.)"
            echo
            echo "The commit could not be read from GitHub, AND it could not be confirmed as the"
            echo "current PR head. Unlike a propagation lag this is not explained away, so treat"
            echo "the maintainer commit as unconfirmed and say so in your reasoning. Still judge"
            echo "the fix itself from the PLAN APPLIED and EXECUTOR REPORT below."
            ;;
    esac
}
