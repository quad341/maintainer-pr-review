#!/usr/bin/env bash
#
# close-disposition-lib.sh — the durable, machine-readable signal mpr leaves
# behind when it closes a PR WITHOUT merging it (ga-hg59ct; design ga-f64kyv §5).
#
# THE PROBLEM THIS SOLVES
# -----------------------
# The reviewer files a `needs-deploy` bead naming a commit + branch. Independently,
# and possibly days later, mpr may close the PR carrying that commit without
# merging it. The deploy bead is then left pointing at a dead PR with no link to
# whatever replaced it: the deployer's protocol assumes an open PR it can gate,
# and now has neither an open PR nor a pointer to the successor.
#
# Nothing durable connected the two. `publish-result.json` and
# `extract-supersede.json` are local run-directory artifacts — invisible to a
# deployer picking the bead up later — and the only other trace is close-comment
# prose, which is worded differently at each of the three call sites and is not
# safe to parse.
#
# WHY A COMMIT STATUS, AND WHY KEYED ON THE HEAD SHA
# --------------------------------------------------
# mpr has ZERO bd-awareness by design and must never shell out to `bd` (hard
# boundary, reaffirmed by ga-xykek3). So the signal has to be GitHub-native. A
# commit status on the closed PR's head SHA is durable, structured, readable by
# any later out-of-process reconciler, and — being SHA-keyed — cannot be
# mistaken for a statement about some other revision.
#
# This deliberately mirrors the shape of deploy-gate-lib.sh's clearance status,
# which solved the same class of cross-loop coordination problem in the other
# direction. Same reasoning, same mechanism.
#
# state=success ALWAYS, including for docs-noop. The state field is not the
# payload — the description is. classify_ci_state() (ci-gate-lib.sh) aggregates
# commit statuses through statusCheckRollup, so a `pending` or `failure` written
# under our own context would be read as CI trouble on a PR that merely closed
# normally. Only `success` is inert there.
#
# BEST-EFFORT, ALWAYS. Every call is `|| true` and output is discarded. Closing
# a PR must never be blocked or failed by our bookkeeping (design §2, AC3): the
# close is the operator-visible action and the signal is an optimisation for a
# consumer that may never run. A missing status is a case the deployer already
# handles — it holds for mayor rather than guessing (design §6, the AMBIGUOUS
# branch), which is exactly the right failure mode for a best-effort signal.
#
# CONSUMER: packs/actual/deployer/prompts/deployer.md.tmpl, the CLOSED-state arm
# of the evaluate-gate pre-flight. If you change the description grammar here,
# change it there in the same commit — tests/test-close-disposition.sh asserts
# the two agree.
#
# DEFINING-ONLY: sourcing this file must not post anything or mutate state.

# The status context. One constant, referenced by both the producer here and
# the consumer prompt, so the two cannot drift apart silently.
CLOSE_DISPOSITION_CONTEXT="mpr/close-disposition"

# Honour the pack's existing gh override (extract-supersede.sh:32). Tests stub
# the CLI through MPR_GH_BIN; a bare `gh` here would silently bypass the stub
# and either hit the network or fail, depending on the harness. Identical to
# plain `gh` in production, where the variable is unset.
: "${MPR_GH_BIN:=gh}"

# GitHub caps a commit-status description at 140 characters and rejects longer
# ones. The ref is freeform caller-supplied text (documented as
# "<pr-or-commit>"), so it is the part that can overrun; truncate the ref, not
# the prefix, so the disposition word always survives.
CLOSE_DISPOSITION_MAX_REF=120

# post_close_disposition <repo> <pr-number> <head-sha> <disposition> [ref]
#
#   repo         owner/name
#   pr-number    the PR being closed (used only for logging; the status is
#                bound to the SHA, not the PR)
#   head-sha     the PR's head commit — what the status is keyed to
#   disposition  docs-noop | superseded
#   ref          successor reference, REQUIRED for superseded, ignored otherwise.
#                Passed through VERBATIM from the existing --superseded-by value.
#                Do NOT assume it is a clean "#N": it is documented as freeform
#                and is observed in the wild as "#N", "owner/repo#N", a bare
#                SHA, and comma-separated lists of those.
#
# Emits description:
#   docs-noop                       no successor exists; the diff became empty
#   superseded:<ref>                a successor exists; <ref> identifies it
#
# Always returns 0. A caller that treats a non-zero return as fatal would
# reintroduce exactly the coupling this is written to avoid.
post_close_disposition() {
    local repo="${1:-}" pr="${2:-}" sha="${3:-}" disposition="${4:-}" ref="${5:-}"

    # Missing inputs mean the caller could not determine what it closed. Skip
    # rather than post a status that says nothing — the deployer's AMBIGUOUS
    # branch handles absence correctly, but a malformed status would be parsed.
    if [[ -z "$repo" || -z "$sha" || -z "$disposition" ]]; then
        printf '[close-disposition] skipped: missing repo/sha/disposition (pr=%s)\n' "${pr:-?}" >&2
        return 0
    fi

    local desc
    case "$disposition" in
        docs-noop)
            desc="docs-noop"
            ;;
        superseded)
            if [[ -z "$ref" ]]; then
                # "superseded by nothing" is not a statement the consumer can
                # act on; it would resolve to AMBIGUOUS anyway. Say so here.
                printf '[close-disposition] skipped: superseded with no ref (pr=%s)\n' "${pr:-?}" >&2
                return 0
            fi
            desc="superseded:${ref:0:$CLOSE_DISPOSITION_MAX_REF}"
            ;;
        *)
            printf '[close-disposition] skipped: unknown disposition %q (pr=%s)\n' "$disposition" "${pr:-?}" >&2
            return 0
            ;;
    esac

    if "$MPR_GH_BIN" api "repos/$repo/statuses/$sha" \
            -f state=success \
            -f context="$CLOSE_DISPOSITION_CONTEXT" \
            -f description="$desc" \
            >/dev/null 2>&1; then
        printf '[close-disposition] posted %s on %s@%s (pr #%s)\n' \
            "$desc" "$repo" "${sha:0:12}" "${pr:-?}" >&2
    else
        # Non-fatal by contract. Say it happened so a missing signal downstream
        # is attributable to the post rather than looking like mpr never ran.
        printf '[close-disposition] post FAILED (non-fatal) for %s@%s (pr #%s)\n' \
            "$repo" "${sha:0:12}" "${pr:-?}" >&2
    fi
    return 0
}

# pr_head_sha <repo> <pr-number>
#
# Resolve a PR's head SHA for the call above. Prints empty and returns 0 when it
# cannot be determined, so a caller can pass the result straight through and let
# post_close_disposition's own guard skip the post.
pr_head_sha() {
    local repo="${1:-}" pr="${2:-}"
    [[ -n "$repo" && -n "$pr" ]] || return 0
    "$MPR_GH_BIN" pr view "$pr" --repo "$repo" --json headRefOid --jq '.headRefOid' 2>/dev/null || true
}
