#!/usr/bin/env bash
#
# ci-gate-lib.sh — CI-gated merge helpers for the maintainer-pr-review pack.
#
# Sourced by commands/run-pr.sh (production) and tests/test-ci-gate.sh (tests).
# This file only defines functions; sourcing it must not produce output or
# mutate state.
#
# Required environment when calling these functions:
#   REPO_FULL, PR_NUMBER, RUN_DIR, CATEGORY, NO_MERGE
#
# Required external functions (caller defines):
#   publish                 — post the review (and per-repo policy maybe merge)
#   escalate_to_human_hold  — hold the run for a human; writes artifacts + mails mayor
#
# Tunables (env, with defaults):
#   CI_WAIT_TIMEOUT   max seconds to wait for an initially-pending CI to settle
#   CI_RERUN_TIMEOUT  max seconds to wait for a triggered rerun to complete
#   CI_POLL_INTERVAL  seconds between polls in wait_for_ci_completion
#   CI_RERUN_SETTLE_TIMEOUT  max seconds rerun_failed_checks will wait for a
#                     workflow run whose jobs already failed to reach
#                     run-level completion (needed to select it) before
#                     concluding there is genuinely nothing rerunnable
#                     (gm-jbsrrr — observed real-world settle time ~1200s)

: "${CI_WAIT_TIMEOUT:=600}"
: "${CI_RERUN_TIMEOUT:=900}"
: "${CI_POLL_INTERVAL:=20}"
: "${CI_RERUN_SETTLE_TIMEOUT:=1800}"
# After approving first-time-contributor workflow runs, briefly pause so
# GitHub propagates the approval into statusCheckRollup before we
# re-classify CI state. Tunable for tests.
: "${CI_FTC_PICKUP_WAIT:=10}"

# The statusCheckRollup -> verdict rule lives in ci-state-lib.sh, shared with
# review-pr.sh's synthesis-time read. Sourcing is idempotent (function
# redefinition only), so consumers that source both files are fine.
if ! declare -F mpr_classify_rollup >/dev/null 2>&1; then
    . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ci-state-lib.sh"
fi

# gm-qq561t: the vulnerability-scanner advisory exception. Same idempotent-
# sourcing guard as ci-state-lib.sh above.
if ! declare -F mpr_sa_all_failures_exempt >/dev/null 2>&1; then
    . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scanner-advisory-lib.sh"
fi

classify_ci_state() {
    # Returns one of: passing | failing | pending | none | unknown
    # Pulled fresh — synthesis snapshot is too stale by the time we get here.
    #
    # The RULE itself lives in ci-state-lib.sh (mpr_classify_rollup) and is
    # shared with review-pr.sh's synthesis-time read ON PURPOSE: this gate calls
    # any DELTA between the two reads a regression, so two copies of the rule
    # are a false-regression generator, not a tidiness issue (gm-zon4pj).
    #
    # A failed fetch must yield "unknown", never "none" — "none" means "this
    # repo has no CI to gate on" and proceeds to merge, so degrading an API
    # error into it would merge on absent evidence.
    local rollup out
    rollup="$(fetch_ci_rollup)" || { printf 'unknown\n'; return 0; }
    [[ -z "$rollup" ]] && { printf 'unknown\n'; return 0; }
    out="$(printf '%s' "$rollup" | mpr_classify_rollup)"
    out="${out:-unknown}"

    # A "passing" or "failing" verdict looks terminal, but GitHub clears a
    # rerun's old conclusions before it enqueues the replacement jobs — so a
    # rollup read taken in that gap can reflect only whatever was already
    # green (misread as terminal "passing", gm-1vci5a) or a board whose
    # needs:-gated jobs don't exist yet (misread as terminal "failing",
    # gm-jvo3pu-class). Confirm every workflow run for this head SHA has
    # actually reached run-level completion before trusting either verdict;
    # downgrade otherwise so the caller's existing pending/unknown handling
    # (wait_for_ci_completion's poll loop, or the line-496 initial read in
    # attempt_merge_with_ci_gate) takes over instead of acting on a board
    # that hasn't settled yet. Scoped to only passing/failing reads — pending,
    # none, and unknown are left alone — so this adds no extra API call to
    # the common polling case.
    if [[ "$out" == "passing" || "$out" == "failing" ]]; then
        local sha settled
        sha="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null)"
        if [[ -z "$sha" || "$sha" == "null" ]]; then
            printf 'unknown\n'
            return 0
        fi
        settled="$(mpr_ci_runs_settled "$sha")"
        case "$settled" in
            unsettled) out="pending" ;;
            unknown) out="unknown" ;;
        esac
    fi

    printf '%s\n' "$out"
}

fetch_ci_rollup() {
    # Raw statusCheckRollup JSON for the PR. Nonzero on fetch failure so callers
    # can distinguish "could not read" from "read, and it was empty".
    gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json statusCheckRollup 2>/dev/null
}

# mpr_ci_runs_settled — live run-board settledness check (gm-1vci5a). Not a
# pure function (calls `gh api`), so it lives in its own file rather than
# ci-state-lib.sh; sourcing is idempotent, mirroring the guard above. Also
# sourced by review-pr.sh's synthesis-time read, so the two stay identical.
if ! declare -F mpr_ci_runs_settled >/dev/null 2>&1; then
    . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ci-run-settledness-lib.sh"
fi

ci_state_census() {
    # One-line census of the PR's current checks, plus the names of the checks
    # that are genuinely failing. Attached to every CI hold so a hold can never
    # again say "CI is failing now" and name nothing (gm-zon4pj).
    local rollup counts names
    rollup="$(fetch_ci_rollup)" || { printf 'CI census unavailable (rollup fetch failed)'; return 0; }
    [[ -z "$rollup" ]] && { printf 'CI census unavailable (empty rollup)'; return 0; }
    counts="$(printf '%s' "$rollup" | mpr_rollup_counts)"
    names="$(printf '%s' "$rollup" | mpr_rollup_failing_names)"
    if [[ -n "$names" ]]; then
        printf '%s; failing: %s' "$counts" "$names"
    else
        printf '%s; no check reports FAILURE' "$counts"
    fi
}

wait_for_ci_completion() {
    local max_wait="$1"
    local elapsed=0
    local state
    while [[ $elapsed -lt $max_wait ]]; do
        state="$(classify_ci_state)"
        case "$state" in
            passing|failing|none)
                echo "$state"
                return 0
                ;;
            pending|unknown)
                # "unknown" right after ensure_ci_running approved gated runs is
                # a transient GitHub settling state (re-queued runs not yet in
                # the rollup), not a terminal verdict — keep polling so it
                # resolves to passing/failing instead of bailing (bead gm-24k8).
                # If it persists to the deadline we return it below and the
                # caller hands off to GitHub native auto-merge.
                sleep "$CI_POLL_INTERVAL"
                elapsed=$((elapsed + CI_POLL_INTERVAL))
                ;;
        esac
    done
    classify_ci_state
}

rerun_failed_checks() {
    # Reruns failed workflow runs for the PR's current HEAD SHA. Returns 0 if
    # at least one rerun was successfully triggered, 1 if none could be triggered.
    local sha
    sha="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null)"
    if [[ -z "$sha" || "$sha" == "null" ]]; then
        return 1
    fi

    local run_ids
    run_ids="$(gh api "repos/$REPO_FULL/actions/runs?head_sha=$sha&per_page=100" \
        --jq '.workflow_runs[]? | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out") | .id' \
        2>/dev/null)"

    # A run whose jobs already failed is only visible to the query above once
    # its own top-level status flips to "completed" — .conclusion is null
    # until then. An empty result on a board that isn't fully settled yet is
    # NOT proof there's nothing to rerun; it may just be too early
    # (gm-jbsrrr — observed real-world settle time ~1200s). Poll until the
    # board settles — or CI_RERUN_SETTLE_TIMEOUT elapses — before concluding
    # there is genuinely nothing rerunnable. A settled-but-still-empty board
    # exits this loop on the first check, with no sleep, so the existing
    # genuinely-nothing-to-rerun case escalates exactly as fast as before.
    local elapsed=0
    while [[ -z "$run_ids" ]] && [[ $elapsed -lt $CI_RERUN_SETTLE_TIMEOUT ]]; do
        [[ "$(mpr_ci_runs_settled "$sha")" != "unsettled" ]] && break
        sleep "$CI_POLL_INTERVAL"
        elapsed=$((elapsed + CI_POLL_INTERVAL))
        # Re-read the head SHA too, not just re-query runs for the one we
        # started with — mpr's own fix-executor can push a new commit mid-wait
        # (mayor's gm-1vci5a refinement, measured on gastownhall/gascity#5559:
        # a new head landed 5s after a rerun trigger). Polling the stale SHA
        # for the rest of CI_RERUN_SETTLE_TIMEOUT would silently wait out the
        # budget against a commit nothing is testing anymore.
        local new_sha
        new_sha="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null)"
        [[ -n "$new_sha" && "$new_sha" != "null" ]] && sha="$new_sha"
        run_ids="$(gh api "repos/$REPO_FULL/actions/runs?head_sha=$sha&per_page=100" \
            --jq '.workflow_runs[]? | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out") | .id' \
            2>/dev/null)"
    done

    if [[ -z "$run_ids" ]]; then
        return 1
    fi

    local count=0 id
    while IFS= read -r id; do
        [[ -z "$id" ]] && continue
        if gh run rerun "$id" --failed -R "$REPO_FULL" >/dev/null 2>&1; then
            count=$((count + 1))
        fi
    done <<<"$run_ids"

    [[ $count -gt 0 ]]
}

failing_check_names() {
    # Emit one line per failing/cancelled/timed-out check_run on the PR's
    # current head SHA. Used by is_flake_eligible to apply both the
    # known-flake allowlist and the sibling-shard heuristic.
    local sha
    sha="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null)"
    [[ -z "$sha" || "$sha" == "null" ]] && return 0
    gh api "repos/$REPO_FULL/commits/$sha/check-runs?per_page=100" \
        --jq '.check_runs[]? | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out") | .name' \
        2>/dev/null
}

all_check_names_with_conclusion() {
    # Emit "<name>\t<conclusion>" lines for all check_runs on the PR's head.
    # Drives the sibling-shard heuristic.
    local sha
    sha="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null)"
    [[ -z "$sha" || "$sha" == "null" ]] && return 0
    gh api "repos/$REPO_FULL/commits/$sha/check-runs?per_page=100" \
        --jq '.check_runs[]? | "\(.name)\t\(.conclusion // .status // "unknown")"' \
        2>/dev/null
}

sibling_prefix() {
    # Strip the trailing shard / matrix suffix from a check name to derive
    # the sibling group key. Examples:
    #   "Integration / review-formulas (basic-1-of-2)" → "Integration / review-formulas"
    #   "cmd/gc process / shard 1 of 12"               → "cmd/gc process / shard"
    #   "CI / required"                                → "CI / required"  (no change)
    local name="$1"
    # ' (anything)' at end → trim.
    name="${name% \(*\)}"
    # ' N of M' at end → trim down to the 'shard' or 'matrix-N' boundary.
    name="$(printf '%s' "$name" | sed -E 's/[[:space:]]+[0-9]+[[:space:]]+of[[:space:]]+[0-9]+$//')"
    printf '%s' "$name"
}

is_flake_eligible() {
    # Returns 0 (eligible) when:
    #   - synthesis confidence is "high", AND
    #   - at least one failing check classifies as "flake" (known-flake
    #     prefix or ≥75% sibling-shard green).
    # Returns 1 otherwise.
    #
    # Reads RUN_DIR/review-decision.json (confidence, repo_policy) and
    # RUN_DIR/codeql-alerts.json. Bead: gm-azd1ly (original); gm-zjhi5l6
    # extracted the bucket logic into the shared ci-failure-classifier
    # Python module so main-ci-watcher reuses the same semantics.
    local pack_dir
    pack_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    local classifier="$pack_dir/scripts/ci-failure-classifier.py"

    local confidence repo_policy_json codeql_json failing_json all_json
    confidence="$(jq -r '.confidence // "unknown"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "unknown")"
    repo_policy_json="$(jq -c '.repo_policy // {}' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "{}")"
    if [[ -s "$RUN_DIR/codeql-alerts.json" ]]; then
        codeql_json="$(cat "$RUN_DIR/codeql-alerts.json")"
    else
        codeql_json="null"
    fi
    # Build failing_checks and all_checks arrays in the shape the
    # classifier expects (each entry has {name, conclusion}).
    failing_json="$(failing_check_names \
        | jq -R 'select(length > 0) | {name: ., conclusion: "failure"}' \
        | jq -sc '.')"
    all_json="$(all_check_names_with_conclusion \
        | awk -F'\t' 'NF>=1 && $1 != "" {printf "{\"name\":\"%s\",\"conclusion\":\"%s\"}\n", $1, $2}' \
        | jq -sc '.')"
    [[ -z "$failing_json" || "$failing_json" == "null" ]] && failing_json="[]"
    [[ -z "$all_json" || "$all_json" == "null" ]] && all_json="[]"

    local request eligible
    request="$(jq -nc \
        --argjson failing "$failing_json" \
        --argjson all "$all_json" \
        --argjson policy "$repo_policy_json" \
        --argjson codeql "$codeql_json" \
        --arg confidence "$confidence" \
        '{
            failing_checks: $failing,
            all_checks: $all,
            repo_policy: $policy,
            codeql_alerts: $codeql,
            confidence: $confidence
        }')"
    local response
    response="$(printf '%s' "$request" | python3 "$classifier" overall 2>/dev/null)"

    # PERSIST THE VERDICT (gm-jhd7dl). The classifier already computes a bucket
    # and matched_rule for EVERY failing check, and until now all of that was
    # discarded the moment `.eligible` was read off it. Measured 2026-09-20:
    # across every run dir this city has ever produced, there is not one
    # recorded classifier verdict — so nobody can answer "how often do we fall
    # through to `unknown`?", which is exactly the question that decides whether
    # this decision point needs a classifier behind it at all.
    #
    # Writing it costs one jq and answers that from real traffic. Best-effort by
    # design, in the same style as log_rerun_attempt below: a logging failure
    # must never change a gate outcome.
    if [[ -n "$response" ]]; then
        printf '%s' "$response" \
            | jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
                   --arg repo "${REPO_FULL:-}" --arg pr "${PR_NUMBER:-0}" \
                   '{ts: $ts, repo: $repo, pr: $pr, eligible: .eligible,
                     reason: .reason, per_check: (.per_check // [])}' \
            >> "$RUN_DIR/ci-classification.jsonl" 2>/dev/null || true
    fi

    eligible="$(printf '%s' "$response" | jq -r '.eligible // false' 2>/dev/null)"
    [[ "$eligible" == "true" ]]
}

log_rerun_attempt() {
    # Append a JSON line to flake-rerun-log.jsonl. Audit trail for the
    # autonomous rerun budget. Best-effort; logging failure must not abort
    # the gate.
    local attempt="$1" outcome="$2" reason="$3"
    local ts
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    jq -nc \
        --arg ts "$ts" \
        --arg pr "$PR_NUMBER" \
        --arg repo "$REPO_FULL" \
        --argjson attempt "$attempt" \
        --arg outcome "$outcome" \
        --arg reason "$reason" \
        '{ts: $ts, repo: $repo, pr: ($pr | tonumber), attempt: $attempt, outcome: $outcome, reason: $reason}' \
        >> "$RUN_DIR/flake-rerun-log.jsonl" 2>/dev/null || true
}

# ---------------- gated-CI kickoff (gm-y06y6i0; broadened gm-o5grs1) ----------------
#
# GitHub queues a PR's workflow runs in `action_required` state — pending a
# maintainer "Approve and run" — for authors it doesn't yet trust. That is
# NOT only FIRST_TIME_CONTRIBUTOR/FIRST_TIMER: when a repo requires approval
# for outside collaborators, returning contributors (association CONTRIBUTOR
# or NONE) are gated too. The original gm-y06y6i0 kickoff only fired for FTC,
# so CONTRIBUTOR/NONE PRs had their action_required runs left un-approved;
# classify_ci_state maps ACTION_REQUIRED to "failing", so they escalated to
# "held for human review" and rotted (gascity #1591 / #1314 / #1321, author
# a returning contributor = CONTRIBUTOR). gm-o5grs1 broadens the kickoff to ANY PR that
# reaches this gate — i.e. one the ensemble already approved for merge.
#
# Operator framing 2026-05-19/05-22: "verify the change is decent, then
# manually kick off the CI"; "trigger the CIs ourselves; do NOT change trust
# levels." Approving a vetted PR's gated CI is exactly that — not a trust
# change. Best-effort throughout — a repo with no PR-triggered workflows still
# sees `current_ci=none`, which the gate treats as "no CI to gate on."
#
# is_first_time_contributor() is retained as a tested classifier (used for
# kickoff logging), but is no longer the gate.

pr_author_association() {
    # Returns the PR author's association string (FIRST_TIME_CONTRIBUTOR,
    # FIRST_TIMER, CONTRIBUTOR, MEMBER, OWNER, COLLABORATOR, NONE,
    # MANNEQUIN). Empty string on lookup failure (treated as not-FTC by
    # is_first_time_contributor — fail-open to the normal flow).
    gh api "repos/$REPO_FULL/pulls/$PR_NUMBER" --jq '.author_association' 2>/dev/null || true
}

is_first_time_contributor() {
    # Returns 0 (true) if the PR author is a first-time contributor whose
    # workflow runs require maintainer approval before CI executes.
    #
    # FIRST_TIMER: brand new to GitHub.
    # FIRST_TIME_CONTRIBUTOR: brand new to this repo.
    # These are the two associations GitHub uses to gate CI approval. NONE
    # is intentionally NOT treated as FTC: it's a noisy bucket (returning
    # visitors without prior merged contributions in this repo can show
    # NONE), and the existing CI gate's `current_ci=none` → publish path
    # handles the no-CI-configured tail fine.
    local assoc
    assoc="$(pr_author_association)"
    case "$assoc" in
        FIRST_TIME_CONTRIBUTOR|FIRST_TIMER) return 0 ;;
    esac
    return 1
}

approve_pending_action_required_runs() {
    # List workflow runs in action_required state for the PR's head SHA and
    # approve each. Returns 0 if at least one was approved, 1 otherwise
    # (no SHA, no pending runs, or every approve call failed).
    local sha
    sha="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null)"
    if [[ -z "$sha" || "$sha" == "null" ]]; then
        return 1
    fi

    local run_ids
    run_ids="$(gh api \
        "repos/$REPO_FULL/actions/runs?head_sha=$sha&status=action_required&per_page=100" \
        --jq '.workflow_runs[]? | .id' 2>/dev/null)"

    if [[ -z "$run_ids" ]]; then
        return 1
    fi

    local count=0 id
    while IFS= read -r id; do
        [[ -z "$id" ]] && continue
        if gh api -X POST "repos/$REPO_FULL/actions/runs/$id/approve" >/dev/null 2>&1; then
            count=$((count + 1))
        fi
    done <<<"$run_ids"

    [[ $count -gt 0 ]]
}

log_ftc_kickoff() {
    # Audit trail entry on RUN_DIR/ftc-kickoff.json. Best-effort; logging
    # failure must not abort the gate.
    local outcome="$1" reason="$2"
    local ts
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    jq -nc \
        --arg ts "$ts" \
        --arg pr "$PR_NUMBER" \
        --arg repo "$REPO_FULL" \
        --arg outcome "$outcome" \
        --arg reason "$reason" \
        '{ts: $ts, repo: $repo, pr: ($pr | tonumber), outcome: $outcome, reason: $reason}' \
        > "$RUN_DIR/ftc-kickoff.json" 2>/dev/null || true
}

ensure_ci_running() {
    # Approve any action_required workflow runs on this PR so CI actually
    # executes before the gate evaluates state. We only reach here for a PR
    # the ensemble already approved for merge (auto-merge/fix-merge/cherry-pick
    # + auto_merge_enabled, enforced by attempt_merge_with_ci_gate), so this is
    # the maintainer "kick off CI on a vetted change" step for ANY gated
    # author — not just FTC (gm-o5grs1). Best-effort: returns 0 regardless;
    # the caller's classify_ci_state + pending-wait handles the rest.
    local assoc ftc="no"
    assoc="$(pr_author_association)"
    case "$assoc" in FIRST_TIME_CONTRIBUTOR|FIRST_TIMER) ftc="yes" ;; esac

    if approve_pending_action_required_runs; then
        echo "[ci-gate] PR #$PR_NUMBER (association=${assoc:-unknown}, ftc=$ftc): approved gated action_required CI run(s); pausing ${CI_FTC_PICKUP_WAIT}s for GitHub to propagate" >&2
        log_ftc_kickoff "approved" "approved action_required runs (association=${assoc:-unknown} ftc=$ftc)"
        sleep "$CI_FTC_PICKUP_WAIT"
    else
        echo "[ci-gate] PR #$PR_NUMBER (association=${assoc:-unknown}, ftc=$ftc): no action_required CI runs to approve (already running, or repo has no PR-triggered workflows)" >&2
        log_ftc_kickoff "no_runs" "no action_required runs (association=${assoc:-unknown} ftc=$ftc)"
    fi
    return 0
}

# ---------------- our-own-PR CI-hold routing (gm-wisp-pn2ok3 / gm-qkman) ------
#
# A red-CI human-hold on one of OUR OWN PRs is not a maintainer judgement call —
# the build just needs to go green. These were escalating to the mayor as noise.
# is_our_own_pr + mpr_repo_to_rig let escalate_ci_failure_hold route such holds to
# the owning rig's builder instead. A wrong "is it ours" answer NEVER merges
# anything — it only changes who is pinged — so the predicate can be cheap.

# is_our_own_pr: true (0) only when the PR's author is in the allowlist of
# our own GitHub identities -- our rig builders' and pipeline's own logins
# (quad341 plus any bot logins it pushes as). "Ours" means our pipeline
# pushed it, and authorship is the only signal that actually answers that
# question.
#
# ALLOWLIST SOURCE: GC_MPR_OWN_AUTHORS (comma/space separated) when it is
# set and non-empty; otherwise own_authors from repo-policy.py for
# $REPO_FULL (gm-li7zdq). The env var used to be the ONLY source, set on
# exactly one order's check/exec lines (maintainer-pr-review-queue.toml) --
# every other entry point (run-pr.sh run by hand, including a maintainer's
# own E4 runner; clear-hold re-runs; a direct publish-review) never set it,
# so this predicate answered "not ours" on every one of those paths and
# deploy_gate_clearance silently cleared our own deploy PRs everywhere but
# that one order -- found re-reviewing gm-8pbn9s before merge. An unset env
# var must default to enforcing, not to "nobody is us"; repo-policy.py's
# own_authors is that default, read fresh here so there is exactly one place
# to change it (mirrored in order-review-queue.py's is_our_own_pr). The env
# var remains a live override -- e.g. a throwaway fork identity in a test
# rig -- and REPLACES the default for that run rather than gating whether
# the default applies.
#
# gm-8pbn9s: this used to OR the allowlist with isCrossRepository == false
# ("same-repo branch, so it must be ours"). That assumed only our pipeline
# pushes branches straight to the repo -- false on gastownhall/gascity, where
# upstream maintainers (e.g. reese-holt) do too, so every one of their
# same-repo PRs read as ours and sat behind our internal deploy gate for days,
# with a misleading blocked-on-deploy-gate label added on an otherwise-approved
# PR. Same-repo-ness is now irrelevant to this predicate in both directions: a
# fork PR from an allowlisted identity is still ours (nothing here assumes a
# bot can only push same-repo), and a same-repo PR from anyone else is not.
# mpr_own_authors_allowlist: print the space-separated allowlist of our own
# GitHub identities for $REPO_FULL. Source: GC_MPR_OWN_AUTHORS (comma/space
# separated) when set and non-empty; otherwise own_authors from
# repo-policy.py (gm-li7zdq).
#
# Extracted out of is_our_own_pr (gm-h5kb9g) so a caller that has a login in
# hand but no review-decision.json yet can still resolve the allowlist —
# out-of-diff-lib.sh's defer-human gate runs PRE-ensemble, before that file
# exists, and needs this same list to stop treating a CHANGES_REQUESTED from
# our own pipeline account as a human review to defer to (#1195/gm-ah9f5l).
# Kept here rather than duplicated there: no lib in this pack sources
# another, so the caller (review-pr.sh) sources this file itself and passes
# the result in, exactly like it already threads PR_AUTHOR_LOGIN.
mpr_own_authors_allowlist() {
    local allow pack_dir policy_json
    allow="${GC_MPR_OWN_AUTHORS:-}"
    if [[ -z "$allow" ]]; then
        pack_dir="${PACK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
        policy_json="$(python3 "$pack_dir/scripts/repo-policy.py" "${REPO_FULL:-}" 2>/dev/null)" || policy_json='{}'
        allow="$(jq -r '(.own_authors // []) | join(" ")' <<<"$policy_json" 2>/dev/null)"
    fi
    printf '%s' "$allow"
}

# is_own_author LOGIN: true (0) iff LOGIN appears in mpr_own_authors_allowlist.
# Membership test factored out of is_our_own_pr (gm-h5kb9g) so callers that
# already have a login in hand (a review author, not necessarily the PR
# author) can test it directly.
is_own_author() {
    local login="${1:-}" allow a
    [[ -n "$login" ]] || return 1
    allow="$(mpr_own_authors_allowlist)"
    [[ -n "$allow" ]] || return 1
    for a in ${allow//,/ }; do
        [[ "$login" == "$a" ]] && return 0
    done
    return 1
}

is_our_own_pr() {
    local author
    author="$(jq -r '.author_login // ""' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    [[ -n "$author" ]] || return 1
    is_own_author "$author"
}

# mpr_operator_accounts_allowlist: print the space-separated allowlist of
# operator (human principal) GitHub accounts -- gm-8mmefn. Source:
# GC_OPERATOR_GITHUB_LOGINS (comma/space separated) when set and non-empty;
# otherwise operator_accounts from repo-policy.py (OPERATOR_GITHUB_LOGINS,
# default rowan-ashcombe). Same shape as mpr_own_authors_allowlist, and kept
# just as separate a question: own_authors answers "is this our pipeline's
# identity" (gm-h5kb9g's push-denial and defer-human gates key off THAT, not
# this), while this answers "is this the human operator" -- an operator's PR
# still gets full normal mpr review; only escalate_ci_failure_hold below reads
# this one, so a red-CI hold after an operator's own auto-merge does not
# strand silently in the mayor queue the way a stranger's would be expected to.
mpr_operator_accounts_allowlist() {
    local allow pack_dir policy_json
    allow="${GC_OPERATOR_GITHUB_LOGINS:-}"
    if [[ -z "$allow" ]]; then
        pack_dir="${PACK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
        policy_json="$(python3 "$pack_dir/scripts/repo-policy.py" "${REPO_FULL:-}" 2>/dev/null)" || policy_json='{}'
        allow="$(jq -r '(.operator_accounts // []) | join(" ")' <<<"$policy_json" 2>/dev/null)"
    fi
    printf '%s' "$allow"
}

# is_operator_author LOGIN: true (0) iff LOGIN appears in
# mpr_operator_accounts_allowlist. Mirrors is_own_author.
is_operator_author() {
    local login="${1:-}" allow a
    [[ -n "$login" ]] || return 1
    allow="$(mpr_operator_accounts_allowlist)"
    [[ -n "$allow" ]] || return 1
    for a in ${allow//,/ }; do
        [[ "$login" == "$a" ]] && return 0
    done
    return 1
}

# is_operator_pr: true (0) iff the PR under review's author is an operator
# account. Mirrors is_our_own_pr. Deliberately NOT ORed into is_our_own_pr
# itself -- the two predicates must stay distinguishable so a caller that
# means "our own pipeline pushed this" (push-denial hold text, the
# pre-ensemble defer-human gate) never silently starts treating a human
# operator's PR as if there were no human on the other end of it.
is_operator_pr() {
    local author
    author="$(jq -r '.author_login // ""' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    [[ -n "$author" ]] || return 1
    is_operator_author "$author"
}

# mpr_repo_to_rig <owner/repo>: map a GitHub repo to the gc rig whose builder owns
# it, or empty if unknown. Explicit map (config-in-one-place, like repo-policy.py)
# plus a GC_MPR_REPO_RIG_MAP override ("owner/repo=rig,owner2/repo2=rig2"). Unknown
# repos return empty so the caller falls back to the mayor — nothing is ever lost.
# Extend as rigs are added (rig names per `gc rig list`).
mpr_repo_to_rig() {
    local repo="$1" pair k v
    if [[ -n "${GC_MPR_REPO_RIG_MAP:-}" ]]; then
        for pair in ${GC_MPR_REPO_RIG_MAP//,/ }; do
            k="${pair%%=*}"; v="${pair#*=}"
            [[ "$repo" == "$k" && -n "$v" ]] && { printf '%s' "$v"; return 0; }
        done
    fi
    case "$repo" in
        gastownhall/beads)         printf 'beads' ;;
        gastownhall/gascity)       printf 'gascity' ;;
        OakfernStudios/OFClient) printf 'OFClient' ;;
        *)                         printf '' ;;
    esac
}

# ---------------- unconditional auto-merge disarm (gm-y4gs6z) ----------------
#
# Distinct from the merge-block MARKER (mpr_merge_block_set, gm-nua2l,
# hold-notice-lib.sh) and from is_our_own_pr's CI-hold routing above. That
# marker deliberately blocks only OUR OWN pipeline's merge chokepoints, never
# a contributor's (operator: "from us; other reviewers can do what they want"
# — README.md's human-hold-blocks-merge section). This function is not that
# kind of block. It only retracts one specific action mpr's OWN pipeline took
# earlier: enabling GitHub-native auto-merge (`gh pr merge --auto`, armed by
# publish-review.sh's approve/fix-merge path or cherry-pick-pr.sh) and the
# merge-queued label that came with it. Undoing our own prior action isn't
# "blocking a contributor's merge" in the sense the operator scoped — it
# applies no matter who authored the PR. Before this fix it only fired for
# is_our_own_pr PRs, so a contributor PR we'd approved and queued, then later
# held / sent back for changes / closed as superseded, could still land on
# green out from under that decision.
#
# mpr_disarm_pending_merge <owner/repo> <pr-number> [label]: best-effort /
# idempotent both ways — --disable-auto is a harmless no-op when nothing is
# armed, and removing an absent (or already-removed) label is swallowed too.
# Safe to call on every run regardless of prior state, which is the point:
# callers place this ahead of any notify-dedup early-return so a re-affirmed
# hold/request-changes/close-superseded re-checks it every time, not just the
# first time the PR crosses into that state.
mpr_disarm_pending_merge() {
    local repo="$1" pr="$2" label="${3:-}"
    gh pr merge -R "$repo" "$pr" --disable-auto >/dev/null 2>&1 || true
    if [[ -n "$label" ]]; then
        gh pr edit -R "$repo" "$pr" --remove-label "$label" >/dev/null 2>&1 || true
    fi
}

# escalate_ci_failure_hold <reason>: hold caused specifically by failing/red CI
# (not ambiguity, not a veto). For OUR OWN PRs, or a PR authored by an operator
# account (gm-8mmefn), on a repo we can map to a rig, route the hold to that
# rig's builder instead of the mayor (gm-wisp-pn2ok3). An operator's own PR still
# gets normal mpr review up to this point (is_operator_pr is read nowhere else in
# this pack's hold logic) -- this widening only means a red-CI hold after their
# own auto-merge armed does not strand silently in the mayor queue, the same
# courtesy our own pipeline's PRs already get. Contributor PRs and unmapped repos
# fall through to the normal mayor hold — unchanged. Toggle with
# GC_MPR_CI_HOLD_ROUTE_BUILDER (default 1; 0 = always mayor, the old behavior).
escalate_ci_failure_hold() {
    local reason="$1"
    # Every CI hold carries the census (gm-zon4pj). The hold that held
    # gastownhall/gascity#5003 said only "CI is failing now but synthesis saw
    # 'passing'" and named nothing — so discovering that the run had recorded
    # ZERO failures and had not finished took a human reading the API by hand.
    # Appended at the END of the reason so existing substring assertions on the
    # reason prefix keep matching.
    local census
    census="$(ci_state_census 2>/dev/null)"
    [[ -n "$census" ]] && reason="$reason [CI: $census]"
    if [[ "${GC_MPR_CI_HOLD_ROUTE_BUILDER:-1}" == "1" ]] && { is_our_own_pr || is_operator_pr; }; then
        local rig; rig="$(mpr_repo_to_rig "$REPO_FULL")"
        if [[ -n "$rig" ]]; then
            echo "[ci-gate] red-CI hold on our-own/operator PR $REPO_FULL#$PR_NUMBER -> routing to $rig/builder (not mayor)" >&2
            escalate_to_human_hold "$reason" "builder:$rig"
            return
        fi
        echo "[ci-gate] red-CI hold on our-own/operator PR $REPO_FULL#$PR_NUMBER but no rig mapping for $REPO_FULL; escalating to mayor" >&2
    fi
    escalate_to_human_hold "$reason"
}

attempt_merge_with_ci_gate() {
    # Merge-block (gm-nua2l): an unresolved human-hold on one of OUR OWN PRs blocks
    # merge. The marker is written ONLY for our-own holds (escalate_to_human_hold),
    # so its mere existence means "ours + held" — no gh call needed here. Re-assert
    # the hold and refuse to merge until operator/mayor clears it. This wins over
    # synthesis=auto-merge/fix-merge AND a docs-render fix-merge directive (every
    # merge-intent category funnels through here). Kill-switch GC_MPR_HOLD_BLOCKS_MERGE=0.
    if [[ "${GC_MPR_HOLD_BLOCKS_MERGE:-1}" == "1" ]]; then
        local _mb_marker
        _mb_marker="$(mpr_merge_block_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "${REPO_FULL%%/*}" "${REPO_FULL#*/}" "$PR_NUMBER")"
        if mpr_merge_block_active "$_mb_marker"; then
            # gm-givwkh: quote the marker's own origin_reason/origin_code inline
            # instead of restating the block's own existence as the cause — "an
            # unresolved human-hold stands on this PR" is unfalsifiable on its
            # own, since it names no cause a reader (or a future clear-hold)
            # could ever evaluate. origin_reason/origin_code survive every prior
            # re-assertion untouched (mpr_merge_block_set), so this always
            # quotes the TRUE original even after many re-checks — reading
            # plain .reason instead would let each re-assertion's own derived
            # text feed the next one and compound without bound.
            local _mb_reason _mb_code _mb_msg _mb_sig
            _mb_reason="$(mpr_merge_block_origin_reason "$_mb_marker")"
            _mb_code="$(mpr_merge_block_origin_code "$_mb_marker")"
            # gm-3vt6bq: derive the signature the SAME way the origin hold did (its
            # code if it had one, else its raw reason) and pass it through
            # explicitly. Without this, a code-less origin (the common mechanical
            # case, e.g. "publish-retry: ...") would dedup on THIS call's own
            # freshly-wrapped _mb_msg instead — which differs from run-pr.sh's
            # differently-worded re-assertion text, so the two call sites would
            # each file their own duplicate hold.
            _mb_sig="${_mb_code:-$_mb_reason}"
            if [[ -n "$_mb_reason" ]]; then
                _mb_msg="Merge blocked: an unresolved human-hold stands on this PR (one of OURS). Original cause: \"$_mb_reason\"${_mb_code:+ [$_mb_code]}. The autonomous pipeline will not merge until operator/mayor clears it — gc maintainer-pr-review clear-hold --repo $REPO_FULL --pr $PR_NUMBER."
            else
                _mb_msg="Merge blocked: an unresolved human-hold stands on this PR (one of OURS), but the merge-block marker has no recorded cause. The autonomous pipeline will not merge until operator/mayor clears it — gc maintainer-pr-review clear-hold --repo $REPO_FULL --pr $PR_NUMBER."
            fi
            echo "[ci-gate] $REPO_FULL#$PR_NUMBER under an unresolved human-hold (merge-block marker present) — refusing to merge; re-asserting hold" >&2
            escalate_to_human_hold "$_mb_msg" "" "$_mb_code" "$_mb_sig"
            return
        fi
    fi

    # Arch-hold (gm-5d2m3): an architectural-significance hold blocks merge for ANY
    # author, with NO kill-switch — belt-and-suspenders behind the action gate,
    # which already exits before dispatch. Wins over any merge-intent category
    # (proves un-overridable-by-ensemble at the chokepoint too). Cleared only by
    # operator/mayor clear-hold.
    local _ah_marker
    _ah_marker="$(mpr_arch_hold_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "${REPO_FULL%%/*}" "${REPO_FULL#*/}" "$PR_NUMBER")"
    if mpr_arch_hold_active "$_ah_marker"; then
        local _ah_summary _ah_metrics _ah_msg
        _ah_summary="$(mpr_arch_hold_summary "$_ah_marker")"
        _ah_metrics="$(mpr_arch_hold_metric_ids "$_ah_marker")"
        if [[ -n "$_ah_summary" ]]; then
            _ah_msg="Architectural-significance hold stands on this PR. Original cause: \"$_ah_summary\"${_ah_metrics:+ [$_ah_metrics]}. The autonomous pipeline will not merge until operator/mayor clears it — gc maintainer-pr-review clear-hold --repo $REPO_FULL --pr $PR_NUMBER."
        else
            _ah_msg="Architectural-significance hold stands on this PR, but the marker has no recorded summary. The autonomous pipeline will not merge until operator/mayor clears it — gc maintainer-pr-review clear-hold --repo $REPO_FULL --pr $PR_NUMBER."
        fi
        echo "[ci-gate] gm-5d2m3: $REPO_FULL#$PR_NUMBER under an architectural-significance hold — refusing to merge; re-asserting hold" >&2
        escalate_to_human_hold "$_ah_msg"
        return
    fi

    # Bypass 0: only merge-intent categories go through the CI gate. After
    # deep-review may have reassigned CATEGORY to request-changes or
    # close-superseded, the caller still routes through this helper for
    # uniformity — short-circuit to publish without polling CI.
    case "$CATEGORY" in
        auto-merge|fix-merge|cherry-pick) ;;
        *) publish; return ;;
    esac

    # Bypass 1: caller forced --no-merge. Publish the review without merging;
    # publish-review applies the ready-to-merge stopgap label.
    if [[ "$NO_MERGE" == "true" ]]; then
        publish
        return
    fi

    # Bypass 2: the repo policy disallows auto-merge entirely. publish-review's
    # human_merge_stopgap path handles this. Do not waste a CI poll cycle.
    local auto_merge_enabled
    auto_merge_enabled="$(jq -r '.repo_policy.auto_merge_enabled // false' "$RUN_DIR/review-decision.json" 2>/dev/null)"
    if [[ "$auto_merge_enabled" != "true" ]]; then
        publish
        return
    fi

    # Gated-CI kickoff (gm-y06y6i0; broadened gm-o5grs1): GitHub queues
    # action_required workflow runs for not-yet-trusted authors. Approve
    # before classifying CI state so the gate evaluates a real run, not a
    # placeholder — for any vetted PR, not just first-time contributors.
    ensure_ci_running

    local current_ci synth_ci
    current_ci="$(classify_ci_state)"
    synth_ci="$(jq -r '.pr_state.ci_status // "unknown"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "unknown")"

    # Pending or a transient "unknown" (e.g. right after ensure_ci_running
    # approved gated runs and GitHub hasn't settled the re-queued state): give
    # the checks a bounded window to settle/finish before deciding.
    if [[ "$current_ci" == "pending" || "$current_ci" == "unknown" ]]; then
        echo "[ci-gate] PR #$PR_NUMBER CI=$current_ci; waiting up to ${CI_WAIT_TIMEOUT}s for completion" >&2
        current_ci="$(wait_for_ci_completion "$CI_WAIT_TIMEOUT")"
    fi

    case "$current_ci" in
        passing|none)
            echo "[ci-gate] PR #$PR_NUMBER CI=$current_ci; proceeding to merge" >&2
            publish
            return
            ;;
        pending|unknown)
            # CI did not resolve to a verdict within our synchronous window.
            # Operator decision 2026-06-02 (bead gm-24k8): do NOT human-hold a
            # vetted PR on slow/settling CI. Hand off to GitHub NATIVE
            # auto-merge via publish — publish-review.sh enables `gh pr merge
            # --auto` when the immediate merge is blocked, and GitHub then lands
            # the PR only when required checks pass and NEVER on red. So a
            # vetted PR can't be merged on a failing promise; this collapses the
            # ci-classify human-holds into async auto-merge. (A genuinely
            # FAILING verdict does NOT reach here — it falls through to the
            # flake-rerun / regression logic below.)
            echo "[ci-gate] PR #$PR_NUMBER CI=$current_ci after wait; handing off to GitHub native auto-merge (lands on green)" >&2
            publish
            return
            ;;
    esac

    # current_ci is "failing" from here on.
    if [[ "$synth_ci" != "failing" ]]; then
        # A delta here is only evidence of a REGRESSION if synthesis's read
        # was taken against a settled board — otherwise synthesis may simply
        # have read mid-population (gm-1vci5a part 2). .pr_state.ci_settled
        # is written by summarize_ci_settled() at synthesis time; read it as
        # exact text, NOT via jq's `//` default, which treats a stored
        # `false` the same as absent and would silently discard it.
        # "true" or "null" (older artifacts predating this field, or a
        # failed read) preserve the original escalate-as-regression
        # behavior; only an explicit "false" takes the new path.
        local synth_settled
        synth_settled="$(jq -r '.pr_state.ci_settled' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "null")"
        if [[ "$synth_settled" == "false" ]]; then
            echo "[ci-gate] PR #$PR_NUMBER CI=failing but synthesis's read was unsettled (saw '$synth_ci', ci_settled=false) — no comparable baseline, not a regression; falling through to flake-rerun path" >&2
        else
            escalate_ci_failure_hold "CI is failing now but synthesis saw '$synth_ci'; treating as regression rather than known-flake"
            return
        fi
    fi

    # gm-qq561t: before spending any flake-rerun budget or escalating, check
    # whether every currently-failing check is a declared vulnerability-
    # scanner advisory (not required live, reproduces on base without the
    # diff, repo-wide fix filed/routed here). If so this is not a PR-fixable
    # failure at all -- publish now rather than burning reruns on a check
    # that cannot go green from this branch.
    if mpr_sa_all_failures_exempt; then
        echo "[ci-gate] PR #$PR_NUMBER CI=failing but every failing check is a scanner advisory (gm-qq561t) — publishing" >&2
        publish
        return
    fi

    # Synthesis pre-classified as non-blocking (saw failing CI, still picked a
    # merge category). Determine the autonomous rerun budget.
    #
    # Defaults to 1 rerun (legacy). When the failure looks like a flake
    # under is_flake_eligible (synthesis confidence=high AND failing-check
    # name matches the repo's known-flake allowlist OR has ≥75% of its
    # sibling shards green), bump to the per-repo flake_rerun_budget.
    # Bead: gm-azd1ly.
    local rerun_budget=1
    local flake_eligible="false"
    if is_flake_eligible; then
        flake_eligible="true"
        local policy_budget
        policy_budget="$(jq -r '.repo_policy.flake_rerun_budget // 1' "$RUN_DIR/review-decision.json" 2>/dev/null || echo 1)"
        # Defensive clamp: never allow more than 5 reruns, even if a policy
        # misconfiguration sets a higher number. The intent is bounded
        # autonomy, not unlimited retry.
        if [[ "$policy_budget" =~ ^[0-9]+$ ]] && [[ "$policy_budget" -gt 1 ]]; then
            rerun_budget="$policy_budget"
            (( rerun_budget > 5 )) && rerun_budget=5
        fi
    fi

    echo "[ci-gate] PR #$PR_NUMBER CI failing; synthesis pre-classified as non-blocking" \
        "(flake_eligible=$flake_eligible, budget=$rerun_budget)" >&2

    local attempt=0
    while (( attempt < rerun_budget )); do
        attempt=$((attempt + 1))
        if ! rerun_failed_checks; then
            log_rerun_attempt "$attempt" "no_runs_to_rerun" "no failed workflow runs available"
            escalate_ci_failure_hold "CI failing and no failed workflow runs could be rerun"
            return
        fi
        log_rerun_attempt "$attempt" "triggered" "flake_eligible=$flake_eligible budget=$rerun_budget"

        echo "[ci-gate] Attempt $attempt/$rerun_budget — waiting up to ${CI_RERUN_TIMEOUT}s for rerun to complete" >&2
        local post_rerun
        post_rerun="$(wait_for_ci_completion "$CI_RERUN_TIMEOUT")"
        case "$post_rerun" in
            passing|none)
                log_rerun_attempt "$attempt" "passed" "post-rerun state=$post_rerun"
                echo "[ci-gate] Rerun is green; proceeding to merge" >&2
                publish
                return
                ;;
            failing)
                log_rerun_attempt "$attempt" "still_failing" ""
                # Loop to next attempt if budget allows.
                continue
                ;;
            pending)
                log_rerun_attempt "$attempt" "timed_out" "did not complete within ${CI_RERUN_TIMEOUT}s"
                escalate_ci_failure_hold "CI rerun did not complete within ${CI_RERUN_TIMEOUT}s (attempt $attempt/$rerun_budget)"
                return
                ;;
            *)
                log_rerun_attempt "$attempt" "unknown_state" "post-rerun state=$post_rerun"
                escalate_ci_failure_hold "CI in unrecognized state ($post_rerun) after rerun (attempt $attempt/$rerun_budget)"
                return
                ;;
        esac
    done

    # Budget exhausted with CI still red.
    escalate_ci_failure_hold "CI still failing after $rerun_budget rerun(s) of the flaky check(s)"
}
