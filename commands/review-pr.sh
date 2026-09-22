#!/usr/bin/env bash
#
# review-pr.sh — vibe-maintainer review for one PR.
#
# Flow:
#   1. Fetch PR data (metadata, files, reviews, comments, diff).
#   2. Apply repo-policy reviewing label if the repo uses one.
#   3. Run three intake reviewers in parallel: Qwen + Claude(Opus 5) + Codex.
#      Each produces a category recommendation + reasoning + a contributor draft.
#   4. Run a synthesis pass with Opus 5 that reads the three reviews and the
#      PR context, and produces the FINAL decision plus the actual contributor
#      message.
#   5. Persist artifacts; do not publish; do not merge.
#
# Output: prints the run directory path on stdout.
#
# Failure model:
#   - Any single reviewer may fail; we proceed degraded.
#   - If ALL THREE reviewers fail, the run errors out.
#   - If synthesis itself fails, the run errors out.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# mpr_timeout_reap / mpr_reap_tagged_descendants (gm-7fad27): every shell-
# capable model call below (Claude intake, Codex intake, synthesis) is wrapped
# in this instead of a bare `timeout`, so a subprocess the model backgrounds
# and does not join cannot outlive the step — see gate-discovery-lib.sh for
# the full mechanism and why a bare `timeout --foreground` alone is not
# enough. Pure function definitions; sourcing produces no output.
# shellcheck source=../scripts/gate-discovery-lib.sh
. "$PACK_DIR/scripts/gate-discovery-lib.sh"

# The statusCheckRollup -> verdict rule (bead gm-zon4pj). Shared with
# scripts/ci-gate-lib.sh so the synthesis-time read and the gate-time read
# cannot drift — the gate calls any delta between them a regression. Pure
# function definitions; sourcing produces no output.
# shellcheck source=../scripts/ci-state-lib.sh
. "$PACK_DIR/scripts/ci-state-lib.sh"

# Live run-board settledness check (gm-1vci5a) — shared with ci-gate-lib.sh
# so both reads agree on what "settled" means. Not a pure function (calls
# `gh api`), so it lives apart from ci-state-lib.sh's pure/no-live-call
# contract. Idempotent sourcing, matching the guard ci-gate-lib.sh uses.
# shellcheck source=../scripts/ci-run-settledness-lib.sh
if ! declare -F mpr_ci_runs_settled >/dev/null 2>&1; then
    . "$PACK_DIR/scripts/ci-run-settledness-lib.sh"
fi

# Ambiguous-intent escalation signals (bead gm-rah973). Pure helpers; sourcing
# produces no output. Used below to record `.ambiguity` in review-decision.json
# so run-pr.sh can escalate genuine judgement-call PRs to mayor. Also sourced by
# tests/test-ambiguity-escalation.sh.
# shellcheck source=../scripts/ambiguity-lib.sh
. "$PACK_DIR/scripts/ambiguity-lib.sh"

# Out-of-diff "detect-and-escalate" signals (bead gm-a73w). Pure helpers; sourcing
# produces no output. Used below (PRE-ensemble, zero model spend) to record
# `.out_of_diff` + category=defer-human in review-decision.json so run-pr.sh can
# yield a PR carrying an unresolved human review to a human. Sibling trigger to
# `.ambiguity`, routed through the same shared seam (scripts/escalation-lib.sh).
# Also sourced by tests/test-out-of-diff-escalate.sh. See docs/detect-and-escalate.md.
# shellcheck source=../scripts/out-of-diff-lib.sh
. "$PACK_DIR/scripts/out-of-diff-lib.sh"

# Needed here ONLY for mpr_own_authors_allowlist (gm-h5kb9g): the out-of-diff
# gate below must exclude our own reviewing identity (quad341) from "unresolved
# human review", or a CHANGES_REQUESTED we left on our own PR reads as a human
# to defer to forever (#1195/gm-ah9f5l — the contributor hadn't touched the PR
# since 04-25). is_our_own_pr itself needs review-decision.json, which does not
# exist at this PRE-ensemble point, so only the allowlist helper is used here.
# Pure helpers; sourcing produces no output.
# shellcheck source=../scripts/ci-gate-lib.sh
. "$PACK_DIR/scripts/ci-gate-lib.sh"

# Provider cap detection (gm-lczoe). A quota refusal comes back as a SUCCESSFUL
# call whose body is the refusal text, so synthesis cannot tell it from a verdict
# without looking. Pure helpers; sourcing is defining-only.
# shellcheck source=../scripts/review-failure-lib.sh
. "$PACK_DIR/scripts/review-failure-lib.sh"

# shellcheck source=../scripts/payload-ceiling-lib.sh
# One definition of the ceiling, shared with run-pr.sh's contributor message.
. "$PACK_DIR/scripts/payload-ceiling-lib.sh"

# shellcheck source=../scripts/generated-artifacts-lib.sh
# Evidence-gated exclusion of committed-but-generated files from the payload.
# Excludes NOTHING unless the repo declares a verifying check AND that check
# concluded SUCCESS on this head. See INCIDENT-2026-08-22 §8.
. "$PACK_DIR/scripts/generated-artifacts-lib.sh"

# Org-fork push availability (gm-6tmhd). Needed here only for
# mpr_fix_merge_unavailable_guidance, the GROUND-TRUTH block that withdraws
# fix-merge/cherry-pick from synthesis when the head fork is organization-owned.
# Pure helpers; sourcing is defining-only.
# shellcheck source=../scripts/push-denial-lib.sh
. "$PACK_DIR/scripts/push-denial-lib.sh"

# Human review state as a first-class deterministic fact (gm-yobdr). Synthesis
# reported three MODEL verdicts and said nothing about whether a human had
# looked. Pure helpers; sourcing calls nothing.
# shellcheck source=../scripts/human-review-lib.sh
. "$PACK_DIR/scripts/human-review-lib.sh"

# CodeQL / docs-render post-synthesis vetoes (gm-moc1cj). Pure per-run-dir
# functions — read only <run_dir>/codeql-alerts.json or docs-render.json plus
# the category argument, write only their own CODEQL_*/DOCS_RENDER_* globals.
# Called below at this file's own call site, AND by stack-review.sh's
# per-member patch loop (the stack-aware path used to skip both vetoes
# entirely — see gm-moc1cj). tests/test-codeql-veto.sh and
# tests/test-docs-render-gate.sh source this file directly rather than
# mirroring or extracting its logic (gm-k79i1u).
# shellcheck source=../scripts/post-synthesis-veto-lib.sh
. "$PACK_DIR/scripts/post-synthesis-veto-lib.sh"

usage() {
    cat <<'EOF'
Usage:
  gc maintainer-pr-review review-pr --pr <number-or-url> [--repo owner/repo]
                                    [--codex-model gpt-5.6-sol]
                                    [--claude-model 'claude-opus-5[1m]']

Runs the vibe-maintainer intake + synthesis review for one PR. Produces durable
artifacts under .gc/maintainer-pr-review/<owner>-<repo>/pr-<number>/runs/<ts>/
and prints that run directory on stdout. Nothing is posted to GitHub and
nothing is merged.
EOF
}

# ---------------- args ----------------

PR_ARG=""
REPO_ARG="gastownhall/gascity"
CODEX_MODEL="gpt-5.6-sol"
CLAUDE_MODEL="claude-opus-5[1m]"
SYNTHESIS_MODEL="claude-opus-5[1m]"
# Honor an ARTIFACT_ROOT override (gm-vrjoxd) so tests can redirect run-dirs to
# a throwaway path instead of polluting the LIVE pack state tree. stack-publish
# and stack-review already do this; review-pr was the lone hardcoder, which let
# test invocations with a sentinel PR (e.g. --pr 9999) leak pr-9999 run-dirs
# into .gc/maintainer-pr-review.
ARTIFACT_ROOT="${ARTIFACT_ROOT:-.gc/maintainer-pr-review}"

QWEN_TIMEOUT_SECONDS="${QWEN_TIMEOUT_SECONDS:-1200}"
CLAUDE_TIMEOUT_SECONDS="${CLAUDE_TIMEOUT_SECONDS:-600}"
CODEX_TIMEOUT_SECONDS="${CODEX_TIMEOUT_SECONDS:-300}"
SYNTHESIS_TIMEOUT_SECONDS="${SYNTHESIS_TIMEOUT_SECONDS:-600}"

# Minimum size for a synthesis body to count as a verdict. A provider QUOTA
# REFUSAL arrives as a SUCCESSFUL call (rc=0) whose body is one line of refusal
# text, so "rc=0 and non-empty" is not proof of a verdict — that is precisely
# what handed a refusal string to the parser and took the fleet's PR pipeline
# down on 2026-07-28 (gm-lczoe). mpr_model_cap_signature stays the PRIMARY
# detector because it names the cause; this floor is the backstop for a refusal
# whose wording it does not yet match.
#
# Calibrated against the live artifact tree, not guessed: the two refusal bodies
# captured 2026-08-20 are 73B and 76B, and the smallest synthesis output that has
# ever parsed is 1624B across 2622 recorded runs. 512 sits an order of magnitude
# clear of both sides. Guarded WITH ITS NEGATIVE CONTROL (a real-sized body must
# still be accepted) by tests/test-synthesis-retry-ladder.sh.
SYNTHESIS_MIN_BYTES="${SYNTHESIS_MIN_BYTES:-512}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pr) PR_ARG="${2:-}"; shift 2 ;;
        --repo) REPO_ARG="${2:-}"; shift 2 ;;
        --codex-model) CODEX_MODEL="${2:-}"; shift 2 ;;
        --claude-model) CLAUDE_MODEL="${2:-}"; shift 2 ;;
        --synthesis-model) SYNTHESIS_MODEL="${2:-}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ -z "$PR_ARG" ]]; then
    echo "--pr is required" >&2
    exit 2
fi

# ---------------- resolve PR target ----------------

OWNER=""
REPO_NAME=""
PR_NUMBER=""

if [[ "$PR_ARG" =~ ^https://github\.com/([^/]+)/([^/]+)/pull/([0-9]+)$ ]]; then
    OWNER="${BASH_REMATCH[1]}"
    REPO_NAME="${BASH_REMATCH[2]}"
    PR_NUMBER="${BASH_REMATCH[3]}"
else
    [[ "$PR_ARG" =~ ^[0-9]+$ ]] || { echo "--pr must be a PR number or full PR URL" >&2; exit 2; }
    PR_NUMBER="$PR_ARG"
    OWNER="${REPO_ARG%%/*}"
    REPO_NAME="${REPO_ARG#*/}"
fi

REPO_FULL="$OWNER/$REPO_NAME"

# ---------------- maintained-repo entry gate (gm-ar1hboe) ----------------
# Hard stop BEFORE any run-dir, gh fetch, or ensemble. review-pr is the
# stage that actually burns qwen+claude+codex tokens, so the gate matters
# most here. We only review repos we MAINTAIN; on a non-maintained repo
# (is_maintained_repo=false) inserting ourselves into their review process
# isn't our place. Operator 2026-05-19: "it's not our place to review beads
# code at all." run-pr.sh has the same gate as a first line of defense; this
# one backstops direct review-pr invocations (e.g. a rig agent calling the
# intake stage straight). Override for local experimentation only:
# GC_MPR_ALLOW_UNMAINTAINED=1.
POLICY_JSON="$(python3 "$PACK_DIR/scripts/repo-policy.py" "$REPO_FULL")"
IS_DENIED_REPO="$(jq -r '.is_denied_repo // false' <<<"$POLICY_JSON")"
if [[ "$IS_DENIED_REPO" == "true" ]]; then
    echo "[review-pr] $REPO_FULL is in the mpr DENY_REPOS list — refusing entirely (GC_MPR_ALLOW_UNMAINTAINED does NOT bypass deny)." >&2
    exit 4
fi
IS_MAINTAINED_REPO="$(jq -r '.is_maintained_repo // false' <<<"$POLICY_JSON")"
if [[ "$IS_MAINTAINED_REPO" != "true" && "${GC_MPR_ALLOW_UNMAINTAINED:-0}" != "1" ]]; then
    echo "[review-pr] $REPO_FULL is not in maintained scope; mpr does not review here (set GC_MPR_ALLOW_UNMAINTAINED=1 to override). Refusing before any network call." >&2
    exit 3
fi

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_DIR="$ARTIFACT_ROOT/${OWNER}-${REPO_NAME}/pr-${PR_NUMBER}/runs/${STAMP}"
mkdir -p "$RUN_DIR/intake"
RUN_DIR="$(cd "$RUN_DIR" && pwd)"

# Out-of-diff PR-head checkout (decision B, gm-mbo71 sibling). A shallow working
# tree of the PR head that the agentic reviewers (Claude, Codex) and synthesis
# can grep/read to trace symbols, callers, and sibling code BEYOND the diff —
# the out-of-diff context the #3086 miss needed. Best-effort: populated by
# checkout_pr_head() AFTER the defer gate (so a yielded run never fetches it),
# torn down by the EXIT trap. READY flips true only on a clean checkout.
PR_CHECKOUT_DIR="$RUN_DIR/pr-checkout"
PR_CHECKOUT_READY="false"

# ---------------- repo policy ----------------

echo "$POLICY_JSON" > "$RUN_DIR/repo-policy.json"

LABELS_ENABLED="$(jq -r '.labels_enabled' <<<"$POLICY_JSON")"
QUEUE_LABEL="$(jq -r '.queue_label // ""' <<<"$POLICY_JSON")"
REVIEWING_LABEL="$(jq -r '.reviewing_label // ""' <<<"$POLICY_JSON")"

# Test-evidence declaration (ga-4twfqq). Newline-separated prefix lists, empty
# for any repo that has not declared one — which yields `undeclared`, not a
# green. See the long note in scripts/repo-policy.py for why this is per-repo
# declared rather than a name heuristic.
TEST_EVIDENCE_PREFIXES="$(jq -r '.test_evidence.evidence_check_prefixes[]? // empty' <<<"$POLICY_JSON")"
TEST_EVIDENCE_OPTIN_PREFIXES="$(jq -r '.test_evidence.opt_in_check_prefixes[]? // empty' <<<"$POLICY_JSON")"

# ---------------- reviewing-label management ----------------

LABEL_STATUS_FILE="$RUN_DIR/label-status.json"
REVIEWING_LABEL_APPLIED="false"

clear_reviewing_label() {
    if [[ "$LABELS_ENABLED" == "true" && -n "$REVIEWING_LABEL" ]]; then
        gh pr edit -R "$REPO_FULL" "$PR_NUMBER" --remove-label "$REVIEWING_LABEL" >/dev/null 2>&1 || true
    fi
}

cleanup_failed_review() {
    local status="$1"
    if [[ "$status" -ne 0 && "$REVIEWING_LABEL_APPLIED" == "true" ]]; then
        clear_reviewing_label
    fi
}

trap 'status=$?; trap - EXIT; cleanup_failed_review "$status"; rm -rf "$PR_CHECKOUT_DIR" 2>/dev/null || true; exit "$status"' EXIT

apply_reviewing_label() {
    if [[ "$LABELS_ENABLED" != "true" || -z "$REVIEWING_LABEL" ]]; then
        cat > "$LABEL_STATUS_FILE" <<EOF
{"reviewing_applied":false,"merge_queue_applied":false,"warning":"","reason":"labels_disabled_for_repo"}
EOF
        return 0
    fi

    if [[ -n "$QUEUE_LABEL" ]] && \
       gh pr edit -R "$REPO_FULL" "$PR_NUMBER" --remove-label "$QUEUE_LABEL" --add-label "$REVIEWING_LABEL" >/dev/null 2>&1; then
        REVIEWING_LABEL_APPLIED="true"
    elif gh pr edit -R "$REPO_FULL" "$PR_NUMBER" --add-label "$REVIEWING_LABEL" >/dev/null 2>&1; then
        REVIEWING_LABEL_APPLIED="true"
    fi

    if [[ "$REVIEWING_LABEL_APPLIED" == "true" ]]; then
        cat > "$LABEL_STATUS_FILE" <<EOF
{"reviewing_applied":true,"merge_queue_applied":false,"warning":"","reason":""}
EOF
    else
        cat > "$LABEL_STATUS_FILE" <<EOF
{"reviewing_applied":false,"merge_queue_applied":false,"warning":"unable to apply $REVIEWING_LABEL","reason":""}
EOF
    fi
}

apply_reviewing_label

# Unified short-circuit artifact (gm-ck1a6n + sibling gm-vnoucw). When a run
# ends WITHOUT a normal ensemble decision, it writes runner-status.json with an
# `outcome` object so the MPR health sweep can see it directly instead of having
# to count empty run dirs. outcome.kind is the convention both bugs share:
#   - "skipped" → a legitimate terminal no-review (e.g. diff too large for the
#                 GitHub diff API); the run ALSO writes a real
#                 review-decision.json (category=skip-too-large), so the queue
#                 records head_sha and stops re-picking the PR.
#   - "blocked" → a degraded run that produced NO decision (transient diff-fetch
#                 error here; missing intake packet for gm-vnoucw). The sweep
#                 should surface these; the queue backs off + dead-letters.
write_outcome_status() {
    # $1=kind  $2=stage  $3=status  $4=reason  [$5=http_code]
    jq -n \
      --arg phase "$1" \
      --arg kind "$1" \
      --arg stage "$2" \
      --arg status "$3" \
      --arg reason "$4" \
      --arg http_code "${5:-}" \
      --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{phase: $phase,
        outcome: {kind: $kind, stage: $stage, status: $status,
                  reason: $reason, http_code: $http_code, at: $at}}' \
      > "$RUN_DIR/runner-status.json"
}

write_diff_fetch_status() {
    # $1: optional raw byte count to record, overriding a re-read from disk.
    # gm-itqdzn: by the time this is called, diff.patch may already have been
    # rewritten in place by the generated-artifact exclusion, so a disk re-read
    # would record the filtered size here instead of what GitHub actually sent.
    local bytes="${1:-}"
    if [[ -z "$bytes" ]]; then
        bytes="0"
        if [[ -f "$RUN_DIR/diff.patch" ]]; then
            bytes="$(wc -c < "$RUN_DIR/diff.patch" | tr -d '[:space:]')"
        fi
    fi
    jq -n \
      --arg status "$DIFF_FETCH_STATUS" \
      --arg source "$DIFF_FETCH_SOURCE" \
      --arg fallback_trigger "$DIFF_FALLBACK_TRIGGER" \
      --arg http_code "$DIFF_HTTP_CODE" \
      --arg reason "$DIFF_FAIL_REASON" \
      --argjson bytes "${bytes:-0}" \
      '{status: $status,
        source: $source,
        fallback_trigger: $fallback_trigger,
        http_code: $http_code,
        reason: $reason,
        bytes: $bytes}' \
      > "$RUN_DIR/diff-fetch.json"
}

write_size_stats() {
    # $1=diff_bytes  $2=diff_line_estimate  $3=diff_byte_ceiling  $4=diff_line_ceiling
    # [$5=intake_bytes]  [$6=payload_ceiling]
    #
    # ga-8kmwxs: breadcrumb written on EVERY run — both skip-too-large exits and
    # the full ensemble path — so order-review-queue.py's classify_failure_cause()
    # has size ground truth to check before it falls back to regex-matching a
    # provider's error text. $5/$6 are unavailable at the diff-ceiling call site
    # (the payload isn't assembled yet); "0" there means "not measured here", and
    # a 0 ceiling already means "disabled" by this file's own convention (see
    # gm-l0q35u above), so the reader-side over-ceiling check treats both the same
    # way: skip that dimension.
    jq -n \
      --argjson diff_bytes "${1:-0}" \
      --argjson diff_line_estimate "${2:-0}" \
      --argjson diff_byte_ceiling "${3:-0}" \
      --argjson diff_line_ceiling "${4:-0}" \
      --argjson intake_bytes "${5:-0}" \
      --argjson payload_ceiling "${6:-0}" \
      '{diff_bytes: $diff_bytes,
        diff_line_estimate: $diff_line_estimate,
        diff_byte_ceiling: $diff_byte_ceiling,
        diff_line_ceiling: $diff_line_ceiling,
        intake_bytes: $intake_bytes,
        payload_ceiling: $payload_ceiling}' \
      > "$RUN_DIR/size-stats.json"
}

fetch_local_git_diff() {
    local trigger="$1"
    local base_ref worktree stderr_file stdout_file
    base_ref="$(jq -r '.baseRefName // empty' "$RUN_DIR/metadata.json" 2>/dev/null || true)"
    if [[ -z "$base_ref" || "$base_ref" == "null" ]]; then
        printf 'metadata missing baseRefName; cannot fetch local git diff for trigger=%s\n' "$trigger" \
            > "$RUN_DIR/local-diff.stderr.txt"
        return 1
    fi

    worktree="$RUN_DIR/local-diff-repo"
    stderr_file="$RUN_DIR/local-diff.stderr.txt"
    stdout_file="$RUN_DIR/local-diff.stdout.txt"
    rm -rf "$worktree"

    if {
        git init -q "$worktree"
        git -C "$worktree" remote add origin "https://github.com/$REPO_FULL.git"
        git -C "$worktree" fetch --no-tags origin \
            "+refs/heads/${base_ref}:refs/remotes/origin/__mpr_base" \
            "+refs/pull/${PR_NUMBER}/head:refs/remotes/origin/__mpr_pr"
        git -C "$worktree" diff --no-ext-diff --full-index --binary \
            "refs/remotes/origin/__mpr_base...refs/remotes/origin/__mpr_pr" \
            > "$RUN_DIR/diff.patch"
    } >"$stdout_file" 2>"$stderr_file"; then
        if [[ ! -s "$RUN_DIR/diff.patch" ]]; then
            printf 'local git diff fallback produced 0 bytes for trigger=%s\n' "$trigger" >> "$stderr_file"
            return 1
        fi
        rm -rf "$worktree"
        return 0
    fi
    return 1
}

# Shallow checkout of the PR head into a working tree the agentic reviewers and
# synthesis can grep/read (decision B). Mirrors fetch_local_git_diff's
# git-init + remote-add + +refs/pull/<n>/head fetch pattern, but checks out a
# real tree instead of computing a diff. Best-effort and NON-FATAL: any failure
# logs to pr-checkout.stderr.txt, leaves no tree behind, and returns 1 so the
# review proceeds on the diff alone. Caller must invoke it so `set -e` cannot
# abort on a nonzero return (see the `if checkout_pr_head; then ...` call site).
checkout_pr_head() {
    local stderr_file="$RUN_DIR/pr-checkout.stderr.txt"
    rm -rf "$PR_CHECKOUT_DIR"
    if {
        git init -q "$PR_CHECKOUT_DIR"
        git -C "$PR_CHECKOUT_DIR" remote add origin "https://github.com/$REPO_FULL.git"
        git -C "$PR_CHECKOUT_DIR" fetch --depth 1 --no-tags origin \
            "+refs/pull/${PR_NUMBER}/head:refs/remotes/origin/__mpr_head"
        git -C "$PR_CHECKOUT_DIR" checkout -q --detach refs/remotes/origin/__mpr_head
    } >"$stderr_file" 2>&1; then
        return 0
    fi
    rm -rf "$PR_CHECKOUT_DIR"
    return 1
}

# ---------------- fetch PR data ----------------

# Guard the metadata fetch (gm-vnoucw). A transient gh failure (rate-limit,
# network blip) or a bogus PR number (a sentinel/garbage queue entry) yields an
# empty metadata packet. An intake model handed emptiness can HALLUCINATE a
# substantive verdict and mis-decide a LIVE PR (request-changes on good work, or
# worse close-superseded) — the contributor-starvation failure this pack exists
# to prevent. Capture the failure so the empty-packet gate below can refuse.
METADATA_FETCH_OK="true"
if ! gh pr view -R "$REPO_FULL" "$PR_NUMBER" \
      --json number,title,url,author,body,baseRefName,headRefName,headRefOid,changedFiles,additions,deletions,files,labels,reviewDecision,mergeable,state,isDraft,createdAt,closedAt,mergedAt,statusCheckRollup \
      > "$RUN_DIR/metadata.json" 2> "$RUN_DIR/metadata.stderr.txt"; then
    METADATA_FETCH_OK="false"
fi

# Empty-packet gate (gm-vnoucw): if metadata failed to fetch or carries no PR
# number, this is an INFRASTRUCTURE signal, not a review signal. Short-circuit
# to blocked-on-data BEFORE the remaining fetches and the ensemble, so no model
# is ever handed an empty packet (the hallucination surface) and no substantive
# verdict can be fabricated from emptiness. Reuses the shared runner-status
# `outcome` convention (kind=blocked) from gm-ck1a6n; exit 75 so the queue backs
# off + retries a transient failure and dead-letters a truly bogus entry.
PR_META_NUMBER="$(jq -r '.number // empty' "$RUN_DIR/metadata.json" 2>/dev/null || true)"
if [[ "$METADATA_FETCH_OK" != "true" || -z "$PR_META_NUMBER" ]]; then
    META_REASON="$(head -c 300 "$RUN_DIR/metadata.stderr.txt" 2>/dev/null | tr -d '\r' | tr '\n' ' ' || true)"
    : "${META_REASON:=PR metadata is empty or missing its number; refusing to review on an empty packet}"
    write_outcome_status "blocked" "packet" "empty_packet" "$META_REASON" ""
    ln -sfn "$STAMP" "$(dirname "$RUN_DIR")/latest"
    echo "[review-pr] empty/missing PR metadata — blocked-on-data, skipping ensemble (gm-vnoucw): $META_REASON" >&2
    echo "$RUN_DIR"
    exit 75
fi

gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json files > "$RUN_DIR/files.json"
gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json reviews > "$RUN_DIR/reviews.json"
# gm-u4n7k: head commit dates, for the out-of-diff gate's empty-commit-id
# staleness fallback below (out-of-diff-lib.sh's HEAD_COMMITTED_DATE arg).
gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json commits > "$RUN_DIR/commits.json"
gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json comments > "$RUN_DIR/comments.json"
# Guard the diff fetch (gm-ck1a6n). On a >20k-line PR, `gh pr diff` returns
# HTTP 406 ("diff exceeded the maximum number of lines"); a bare redirect would
# zero diff.patch and — under `set -e` + the EXIT trap — abort the run with no
# decision and no artifact, so the queue re-picks the PR forever (PR #1655
# looped 21x). Capture the exit code + stderr and classify the failure; the
# short-circuit below turns it into a real outcome instead of a silent abort.
DIFF_FETCH_STATUS="ok"
DIFF_FETCH_SOURCE="github_api"
DIFF_FALLBACK_TRIGGER=""
DIFF_HTTP_CODE=""
DIFF_FAIL_REASON=""
if ! gh pr diff -R "$REPO_FULL" "$PR_NUMBER" \
        > "$RUN_DIR/diff.patch" 2> "$RUN_DIR/diff.stderr.txt"; then
    DIFF_FAIL_REASON="$(head -c 400 "$RUN_DIR/diff.stderr.txt" | tr -d '\r' | tr '\n' ' ' || true)"
    if grep -qiE 'exceeded the maximum number of lines|too_large|diff is too large|HTTP 406' "$RUN_DIR/diff.stderr.txt"; then
        DIFF_FETCH_STATUS="too_large"
        DIFF_HTTP_CODE="406"
    else
        DIFF_FETCH_STATUS="fetch_error"
        DIFF_HTTP_CODE="$(grep -oiE 'HTTP [0-9]{3}' "$RUN_DIR/diff.stderr.txt" | head -n1 | grep -oE '[0-9]{3}' || true)"
    fi
    : "${DIFF_FAIL_REASON:=gh pr diff failed with no stderr output}"
fi
gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json files --jq '.files[].path' > "$RUN_DIR/files.txt"

# Fetch the repo's default branch so the model can correctly detect stacked PRs.
gh api "repos/$REPO_FULL" --jq '{default_branch, private, archived}' > "$RUN_DIR/repo-info.json" 2>/dev/null || echo '{}' > "$RUN_DIR/repo-info.json"

# ---------------- M1 registered-key extraction (gm-wtob0) ----------------
# The arch-significance M1 detector fires on genuinely NET-NEW gc.<field> keys —
# keys the registry file (internal/beadmeta/keys.go) declares at HEAD but not at
# BASE — instead of scanning added diff lines for any gc.X token (which
# false-positived on every mention of a pre-existing key: gc.routed_to in a test,
# a `gc.log` string literal). We extract the registered keys at both refs into
# base-gc-fields.txt / head-gc-fields.txt; run-pr.sh's arch gate passes them to
# `arch_surfaces.py classify --base/--head-gc-fields`. Cost control: we only pay
# the two `gh api contents` fetches when the PR actually TOUCHES a registry path
# (otherwise base == head, so M1 can't fire — we leave the field files empty,
# which still puts M1 in registry mode and suppresses the noisy legacy scan).
# Fully non-fatal: any failure leaves the field files empty and M1 no-ops here.
extract_registry_gc_fields() {
    local arch_dir surfaces_py surfaces_toml base_ref head_oid
    arch_dir="${GC_ARCH_SURFACES_DIR:-$PACK_DIR/../arch-surfaces}"
    surfaces_py="$arch_dir/arch_surfaces.py"
    surfaces_toml="$arch_dir/arch-surfaces.toml"
    : > "$RUN_DIR/base-gc-fields.txt"
    : > "$RUN_DIR/head-gc-fields.txt"
    [[ -f "$surfaces_py" && -f "$surfaces_toml" ]] || return 0

    base_ref="$(jq -r '.baseRefName // empty' "$RUN_DIR/metadata.json" 2>/dev/null || true)"
    head_oid="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json" 2>/dev/null || true)"
    [[ -n "$base_ref" && -n "$head_oid" ]] || return 0

    local reg_paths=() touched=() p content
    mapfile -t reg_paths < <(python3 "$surfaces_py" registry-keys --config "$surfaces_toml" --list-paths 2>/dev/null || true)
    [[ "${#reg_paths[@]}" -gt 0 ]] || return 0
    for p in "${reg_paths[@]}"; do
        [[ -n "$p" ]] || continue
        grep -qxF "$p" "$RUN_DIR/files.txt" 2>/dev/null && touched+=("$p")
    done
    [[ "${#touched[@]}" -gt 0 ]] || return 0   # registry untouched -> empty fields, no M1

    for p in "${touched[@]}"; do
        # Base ref: a 404 (file is net-new in this PR) leaves the base empty, so
        # every head key is correctly net-new. -X GET so -f ref becomes a query
        # param (handles slashes in branch names like features/backend).
        content="$(gh api -X GET "repos/$REPO_FULL/contents/$p" -f ref="$base_ref" --jq '.content' 2>/dev/null | base64 -d 2>/dev/null || true)"
        [[ -n "$content" ]] && printf '%s\n' "$content" \
            | python3 "$surfaces_py" registry-keys --config "$surfaces_toml" - >> "$RUN_DIR/base-gc-fields.txt" 2>/dev/null || true
        content="$(gh api -X GET "repos/$REPO_FULL/contents/$p" -f ref="$head_oid" --jq '.content' 2>/dev/null | base64 -d 2>/dev/null || true)"
        [[ -n "$content" ]] && printf '%s\n' "$content" \
            | python3 "$surfaces_py" registry-keys --config "$surfaces_toml" - >> "$RUN_DIR/head-gc-fields.txt" 2>/dev/null || true
    done
    sort -u "$RUN_DIR/base-gc-fields.txt" -o "$RUN_DIR/base-gc-fields.txt" 2>/dev/null || true
    sort -u "$RUN_DIR/head-gc-fields.txt" -o "$RUN_DIR/head-gc-fields.txt" 2>/dev/null || true
    echo "[review-pr] gm-wtob0: registry touched (${touched[*]}); extracted $(wc -l < "$RUN_DIR/base-gc-fields.txt" | tr -d ' ') base / $(wc -l < "$RUN_DIR/head-gc-fields.txt" | tr -d ' ') head gc.<field> keys." >&2
}
extract_registry_gc_fields || true

# ---------------- PR state summary ----------------

summarize_ci_status() {
    # The RULE lives in scripts/ci-state-lib.sh, shared with ci-gate-lib.sh's
    # gate-time read. These two reads MUST agree: the gate treats any delta
    # between them as a regression, so when they were two copy-pasted jq
    # programs, drift between them manufactured false regressions against
    # external contributors (gm-zon4pj).
    #
    # The residual fallback is preserved deliberately: where the shared rule
    # says "unknown", the ensemble is better served by the actual state tokens
    # (e.g. "CANCELLED,SKIPPED,SUCCESS") than by the opaque word.
    local state
    state="$(mpr_classify_rollup < "$RUN_DIR/metadata.json")"
    if [[ "$state" == "unknown" ]]; then
        mpr_rollup_residual < "$RUN_DIR/metadata.json"
    else
        printf '%s\n' "$state"
    fi
}

summarize_ci_settled() {
    # Whether every GitHub Actions run for this PR's head SHA had reached
    # run-level completion AT THE MOMENT synthesis read CI_STATUS above.
    # Recorded as a SIBLING field (.pr_state.ci_settled), not folded into
    # ci_status itself — mayor's ruling on gm-1vci5a: nothing re-invokes
    # synthesis when CI later settles, so downgrading ci_status to "pending"
    # would only relocate the staleness, not fix it. The gate instead reads
    # this field to tell "no comparable baseline yet" apart from a genuine
    # regression when its own later read disagrees with ours.
    #
    # Reuses metadata.json's already-fetched .headRefOid — the same SHA
    # summarize_ci_status's rollup came from — rather than issuing a fresh
    # `gh pr view`, so the settledness check is asking about the exact
    # commit CI_STATUS was computed against.
    #
    # A boolean, "true" only when POSITIVELY confirmed settled. "unsettled"
    # and "unknown" (SHA missing, or the live `gh api` call itself failed)
    # both collapse to "false": either way this was not a safe regression
    # baseline, which is the only distinction the gate consumer cares about.
    local sha
    sha="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json" 2>/dev/null)"
    if [[ -z "$sha" ]]; then
        printf 'false\n'
        return 0
    fi
    case "$(mpr_ci_runs_settled "$sha")" in
        settled) printf 'true\n' ;;
        *)       printf 'false\n' ;;
    esac
}

# TEST EVIDENCE — a second, ORTHOGONAL axis over the same rollup (ga-4twfqq).
#
# CI_STATUS answers "is anything red?" and treats SKIPPED as success, which is
# right for that question. It is NOT an answer to "was this code tested?", and
# on gastownhall/gascity#4967 the difference decided a review: 16 checks, all
# green-or-skipped, `ci status (rollup): passing` — and not one of them built,
# linted or tested the code. The ensemble split three ways and none of the three
# keyed on it, because the deterministic line above their reasoning said passing.
#
# Computed ONCE here and reused by every consumer below. Two independent reads
# of one rule is how gm-zon4pj manufactured a false regression; the same trap
# applies verbatim to this axis.
summarize_test_evidence() {
    mpr_test_evidence "$TEST_EVIDENCE_PREFIXES" "$TEST_EVIDENCE_OPTIN_PREFIXES" \
        < "$RUN_DIR/metadata.json"
}

MERGEABLE="$(jq -r '.mergeable // "UNKNOWN"' "$RUN_DIR/metadata.json")"
IS_DRAFT="$(jq -r '.isDraft // false' "$RUN_DIR/metadata.json")"
CI_STATUS="$(summarize_ci_status)"
CI_SETTLED="$(summarize_ci_settled)"
TEST_EVIDENCE="$(summarize_test_evidence)"
TEST_EVIDENCE_PHRASE="$(mpr_test_evidence_phrase "$TEST_EVIDENCE")"
TEST_EVIDENCE_DETAIL="$(mpr_test_evidence_detail \
    "$TEST_EVIDENCE_PREFIXES" "$TEST_EVIDENCE_OPTIN_PREFIXES" < "$RUN_DIR/metadata.json")"
echo "[review-pr] test evidence: $TEST_EVIDENCE_PHRASE ($TEST_EVIDENCE) — $TEST_EVIDENCE_DETAIL" >&2

# MAC-SCOPED TEST EVIDENCE (ga-ismqdw / ga-ismqdw.2) — the same axis above,
# re-scoped to just the Mac tier. On gastownhall/gascity the repo-wide line
# above can say "passed" on the strength of Preflight/Contract/Integration
# alone while the Mac tier specifically never ran — a Mac-scoped
# not-run-opt-in gets swamped by the aggregate. Two real near-misses on this
# exact shape: PR #6204 (ga-47doqg) merged claiming "fixed the Mac tier"
# against an unmeasured, skip-shaped-green Mac check; PR #6206 (ga-f8j1ym) was
# one step from the same outcome. Same primitive, same rollup, hardcoded to
# the one prefix this axis exists to catch — zero new classification logic;
# mpr_test_evidence already takes prefix lists as parameters and is already
# tested for exactly this shape (tests/test-test-evidence.sh).
MAC_TEST_EVIDENCE="$(mpr_test_evidence "Mac / " "Mac / " < "$RUN_DIR/metadata.json")"
MAC_TEST_EVIDENCE_PHRASE="$(mpr_test_evidence_phrase "$MAC_TEST_EVIDENCE")"
MAC_TEST_EVIDENCE_DETAIL="$(mpr_test_evidence_detail "Mac / " "Mac / " < "$RUN_DIR/metadata.json")"
echo "[review-pr] mac test evidence: $MAC_TEST_EVIDENCE_PHRASE ($MAC_TEST_EVIDENCE) — $MAC_TEST_EVIDENCE_DETAIL" >&2

# Shown to the model ensemble only on repos that actually declare a Mac tier
# (repo-policy.py test_evidence.opt_in_check_prefixes). On every other repo
# using this pack, the rollup has no "Mac / "-prefixed check at all, so the
# axis above is structurally not-run-absent on EVERY PR forever — an alarming
# phrase ("NOT RUN") firing permanently on a repo with no Mac-tier concept is
# exactly the cry-wolf shape repo-policy.py's own rationale exists to avoid.
# The computed fields above are persisted to pr_state.json regardless, as
# accurate (if uninteresting) data for whichever repo reads them.
MAC_TIER_DECLARED=false
if grep -qFx 'Mac / ' <<<"$TEST_EVIDENCE_OPTIN_PREFIXES" 2>/dev/null; then
    MAC_TIER_DECLARED=true
fi

# ---------------- large / empty-diff short-circuit (gm-ck1a6n) ----------------
#
# Defensive empty-diff catch: even when `gh pr diff` exits 0, a 0-byte diff on a
# PR that metadata says changed lines is an empty packet (the silent-abort
# precursor; sibling gm-vnoucw covers the broader missing-data case). Treat it
# as too-large/empty rather than running a contentless ensemble on nothing.
PR_CHANGES="$(jq -r '((.additions // 0) + (.deletions // 0))' "$RUN_DIR/metadata.json")"
DIFF_BYTES="$(wc -c < "$RUN_DIR/diff.patch" | tr -d '[:space:]')"
if [[ "$DIFF_FETCH_STATUS" == "ok" && "${DIFF_BYTES:-0}" -eq 0 && "${PR_CHANGES:-0}" -gt 0 ]]; then
    DIFF_FETCH_STATUS="empty_diff"
    DIFF_FAIL_REASON="gh pr diff exited 0 but produced 0 bytes while metadata reports $PR_CHANGES changed line(s)"
fi

if [[ "$DIFF_FETCH_STATUS" == "too_large" || "$DIFF_FETCH_STATUS" == "empty_diff" ]]; then
    fallback_trigger="$DIFF_FETCH_STATUS"
    if fetch_local_git_diff "$fallback_trigger"; then
        DIFF_FETCH_STATUS="ok"
        DIFF_FETCH_SOURCE="local_git_fallback"
        DIFF_FALLBACK_TRIGGER="$fallback_trigger"
        DIFF_HTTP_CODE=""
        DIFF_FAIL_REASON=""
    else
        LOCAL_DIFF_FAIL_REASON="$(head -c 400 "$RUN_DIR/local-diff.stderr.txt" 2>/dev/null | tr -d '\r' | tr '\n' ' ' || true)"
        : "${LOCAL_DIFF_FAIL_REASON:=local git diff fallback failed with no stderr output}"
        DIFF_FALLBACK_TRIGGER="$fallback_trigger"
        DIFF_FAIL_REASON="$DIFF_FAIL_REASON; local git fallback failed: $LOCAL_DIFF_FAIL_REASON"
    fi
fi

DIFF_BYTES="$(wc -c < "$RUN_DIR/diff.patch" | tr -d '[:space:]')"
DIFF_BYTES_RAW="$DIFF_BYTES"

# ---------------- generated-artifact exclusion (INCIDENT 2026-08-22 §8) --------
#
# Placed HERE — before the local size ceiling below — so committed build output
# (minified bundles, generated clients) that this repo's own CI has already
# proven current cannot trip a ceiling that exists to protect model intake from
# exactly that content (gm-itqdzn: gastownhall/gascity#6151 tripped the byte
# ceiling on a 499 KB regenerated dashboard bundle plus OpenAPI/client
# regeneration, ~540 hand-written lines). diff-fetch.json still records the
# true fetched size via DIFF_BYTES_RAW, captured above.
#
# This is a no-op for every repository that does not declare a verifying check,
# which is nearly all of them. Skipping a file because it looks generated would
# be a smuggling channel; what licenses the exclusion is that THIS repo
# regenerated the file and diffed it, in its own CI, on this head. The
# unfiltered diff is preserved as diff.full.patch and the citation is written to
# generated-exclusions.json.
if [[ "$DIFF_FETCH_STATUS" == "ok" ]]; then
    mpr_apply_generated_exclusions "$RUN_DIR" "$REPO_FULL" "$PR_NUMBER" || true
    DIFF_BYTES="$(wc -c < "$RUN_DIR/diff.patch" | tr -d '[:space:]')"
fi

# ---------------- local size ceiling on the final diff (gm-l0q35u) -----------
#
# The guard above keys on GitHub's ERROR RESPONSE only (HTTP 406 / "exceeded the
# maximum number of lines"). A diff that SUCCEEDS is never size-checked, so an
# oversized-but-fetchable diff is assembled into intake-input.md and handed to
# all three models, which then fail on it every time, forever.
#
# Measured on gastownhall/gascity#5255: diff.patch 4,099,169 bytes / 59,021
# lines -> a 4,357,308-byte intake-input.md. 188 runs, completed_count=0 on 187
# of them (qwen "400 Bad Request", claude session-limit, codex 4.3 MB of
# stderr), 44 of those runs inside one 24h window. 59,021 lines sailed through a
# guard whose own comment cites a 20k-line ceiling, because nothing measured the
# bytes we actually received.
#
# MEASURED AFTER THE FALLBACK, DELIBERATELY. The too_large branch above runs
# fetch_local_git_diff and on success resets DIFF_FETCH_STATUS to "ok", so a
# check placed before it would be silently undone. Post-fallback also covers the
# real #5255 shape: 406 from the API, then a local fallback that succeeds and
# returns the same oversized diff.
#
# On breach this reuses the existing terminal skip-too-large decision below -
# no new outcome type, no new publish path. Either ceiling set to 0 disables
# that dimension.
#
# THE DEFAULTS ARE MEASURED, NOT GUESSED. Over all 4094 run dirs on this host
# (2026-08-21), scoring each run by how many of the three reviewers completed:
#
#   lines   <2.5k 94% usable | 5-7.5k 28% | 15-20k 80% | >20k  0% (n=253)
#   bytes   <250k 97% usable | 250-500k 79% | 750k-1M 16% | >1M  0% (n=547)
#
# where "usable" is >=2 of 3 reviewers completing - the pack's own bar, since a
# lone surviving reviewer is not a consensus. The largest run that ever reached
# 2 of 3 was 17,434 lines / 792,699 bytes; NOTHING above 20k lines or 1M bytes
# ever has, across 800 attempts. Both ceilings sit just above the observed
# ceiling of success, so the skipped set is the set that cannot succeed.
#
# The byte ceiling is the discriminating one and deliberately is NOT 2 MB: the
# 1M-2M band is 314 runs at a 0% usable rate, i.e. pure spend. The line ceiling
# is 20000 because that is also what GitHub's own diff API documents, so the two
# guards agree on where "too large" starts.
DIFF_MAX_LINES="${GC_MPR_MAX_DIFF_LINES:-20000}"
DIFF_MAX_BYTES="${GC_MPR_MAX_DIFF_BYTES:-1000000}"
# A malformed knob must not crash a review: [[ ]] evaluates these arithmetically,
# so a non-numeric value would abort the run under `set -e`. Fall back instead.
[[ "$DIFF_MAX_LINES" =~ ^[0-9]+$ ]] || DIFF_MAX_LINES=20000
[[ "$DIFF_MAX_BYTES" =~ ^[0-9]+$ ]] || DIFF_MAX_BYTES=1000000
if [[ "$DIFF_FETCH_STATUS" == "ok" && "${DIFF_BYTES:-0}" -gt 0 ]]; then
    DIFF_LINES="$(wc -l < "$RUN_DIR/diff.patch" | tr -d '[:space:]')"
    DIFF_OVER_CEILING=""
    if [[ "$DIFF_MAX_LINES" -gt 0 && "${DIFF_LINES:-0}" -gt "$DIFF_MAX_LINES" ]]; then
        DIFF_OVER_CEILING="$DIFF_LINES lines exceeds GC_MPR_MAX_DIFF_LINES=$DIFF_MAX_LINES"
    elif [[ "$DIFF_MAX_BYTES" -gt 0 && "${DIFF_BYTES:-0}" -gt "$DIFF_MAX_BYTES" ]]; then
        DIFF_OVER_CEILING="$DIFF_BYTES bytes exceeds GC_MPR_MAX_DIFF_BYTES=$DIFF_MAX_BYTES"
    fi
    if [[ -n "$DIFF_OVER_CEILING" ]]; then
        DIFF_FETCH_STATUS="too_large"
        DIFF_FAIL_REASON="diff fetched from $DIFF_FETCH_SOURCE but is beyond automated review: $DIFF_OVER_CEILING"
        echo "[review-pr] diff beyond automated review ($DIFF_OVER_CEILING); emitting terminal skip-too-large instead of spending the ensemble (gm-l0q35u)" >&2
    fi
fi

write_diff_fetch_status "$DIFF_BYTES_RAW"

if [[ "$DIFF_FETCH_STATUS" != "ok" ]]; then
    AUTHOR_LOGIN="$(jq -r '.author.login // empty' "$RUN_DIR/metadata.json")"
    CHANGED_FILES="$(jq -r '.changedFiles // 0' "$RUN_DIR/metadata.json")"

    if [[ "$DIFF_FETCH_STATUS" == "fetch_error" ]]; then
        # Transient (network / API hiccup). Emit a visible BLOCKED artifact and
        # exit nonzero so the queue applies backoff + dead-letter rather than
        # fabricating a decision. EX_TEMPFAIL(75) documents "retry later"; the
        # queue treats any nonzero run-pr exit as a retryable failure.
        write_outcome_status "blocked" "fetch" "fetch_error" "$DIFF_FAIL_REASON" "$DIFF_HTTP_CODE"
        ln -sfn "$STAMP" "$(dirname "$RUN_DIR")/latest"
        echo "[review-pr] diff fetch failed (transient${DIFF_HTTP_CODE:+, HTTP $DIFF_HTTP_CODE}): $DIFF_FAIL_REASON" >&2
        echo "$RUN_DIR"
        exit 75
    fi

    # too_large / empty_diff — deterministic & structural. Emit a REAL terminal
    # decision (skip-too-large) so the pipeline has an outcome and the queue
    # records head_sha (no infinite re-queue). No publish, no merge, no
    # request-changes — "the diff is beyond automated review," not a
    # contributor fault.
    jq -n \
      --arg version "2" \
      --arg category "skip-too-large" \
      --arg fetch_status "$DIFF_FETCH_STATUS" \
      --arg http_code "$DIFF_HTTP_CODE" \
      --arg reason "$DIFF_FAIL_REASON" \
      --arg repo "$REPO_FULL" \
      --argjson pr_number "$PR_NUMBER" \
      --arg author_login "$AUTHOR_LOGIN" \
      --argjson diff_line_estimate "${PR_CHANGES:-0}" \
      --argjson changed_files "${CHANGED_FILES:-0}" \
      --arg mergeable "$MERGEABLE" \
      --arg is_draft "$IS_DRAFT" \
      --arg ci_status "$CI_STATUS" \
      --arg ci_settled "$CI_SETTLED" \
      --arg test_evidence "$TEST_EVIDENCE" \
      --slurpfile policy "$RUN_DIR/repo-policy.json" \
      '{
         version: ($version | tonumber),
         status: "skipped",
         category: $category,
         skipped_reason: "too-large",
         reason: $reason,
         diff_fetch: {status: $fetch_status, http_code: $http_code,
                      line_estimate: $diff_line_estimate, changed_files: $changed_files},
         repo: $repo,
         pr_number: $pr_number,
         author_login: $author_login,
         has_fix_plan: false,
         pr_state: {mergeable: $mergeable, is_draft: ($is_draft == "true"), ci_status: $ci_status, ci_settled: ($ci_settled == "true"), test_evidence: $test_evidence},
         repo_policy: $policy[0]
       }' > "$RUN_DIR/review-decision.json"

    write_size_stats "$DIFF_BYTES" "$PR_CHANGES" "$DIFF_MAX_BYTES" "$DIFF_MAX_LINES"
    write_outcome_status "skipped" "fetch" "$DIFF_FETCH_STATUS" "$DIFF_FAIL_REASON" "$DIFF_HTTP_CODE"
    ln -sfn "$STAMP" "$(dirname "$RUN_DIR")/latest"
    echo "[review-pr] diff too large for automated review (${DIFF_FETCH_STATUS}${DIFF_HTTP_CODE:+, HTTP $DIFF_HTTP_CODE}); emitting skip-too-large decision" >&2
    echo "$RUN_DIR"
    exit 0
fi

# Generated-artifact exclusion (INCIDENT 2026-08-22 §8) now runs earlier, right
# after the diff settles and before the local size ceiling (gm-itqdzn) — see
# above. DIFF_BYTES here is already the post-exclusion figure.

# ---------------- CodeQL alert pre-check (deterministic) ----------------
#
# Synthesis cannot be trusted to read "Analyze (...) SUCCESS" as orthogonal
# to "alerts open." Ground-truth the alert state via the code-scanning API
# and pass the count to synthesis. See scripts/codeql-precheck.sh and
# the post-synthesis guard below. Bead: gm-4als58.
"$PACK_DIR/scripts/codeql-precheck.sh" "$REPO_FULL" "$PR_NUMBER" \
    > "$RUN_DIR/codeql-alerts.json" 2>/dev/null \
    || echo '{"status":"error","open_alert_count":null,"alerts":[],"ref_queried":null,"reason":"precheck script failed"}' \
        > "$RUN_DIR/codeql-alerts.json"

CODEQL_STATUS="$(jq -r '.status' "$RUN_DIR/codeql-alerts.json")"
CODEQL_OPEN_ALERTS="$(jq -r '.open_alert_count // -1' "$RUN_DIR/codeql-alerts.json")"
# ga-nlpq9q: the count that decides the veto is the IN-SCOPE one — alerts whose
# path is a file THIS PR changed. The total stays available (and is reported
# alongside) so a human clearing a hold can reconcile it against the repo's
# alerts tab, which shows the repo-wide figure and will not match.
# `// -1` also covers a run dir written by a pre-ga-nlpq9q precheck, where the
# field is absent: -1 fails the guard's numeric test the same way "unavailable"
# does, so an old artifact degrades to no-veto rather than to a wrong veto.
CODEQL_IN_SCOPE_ALERTS="$(jq -r '.in_scope_alert_count // -1' "$RUN_DIR/codeql-alerts.json")"
CODEQL_CHANGED_FILES_STATUS="$(jq -r '.changed_files_status // "unknown"' "$RUN_DIR/codeql-alerts.json")"
# gm-k79i1u: scoping said WHICH alerts are about this diff; it could not say
# whether this diff CAUSED them. The count that decides the veto is now the
# net-new one — in-scope AND absent from the PR's base ref. Same `// -1`
# legacy rule as above: an artifact from before the baseline shipped has no
# such field and degrades to no-veto rather than to a wrong veto.
CODEQL_NET_NEW_ALERTS="$(jq -r '.net_new_alert_count // -1' "$RUN_DIR/codeql-alerts.json")"
CODEQL_BASE_STATUS="$(jq -r '.base_status // "unknown"' "$RUN_DIR/codeql-alerts.json")"
CODEQL_BASE_REF="$(jq -r '.base_ref // "unknown"' "$RUN_DIR/codeql-alerts.json")"
# gm-vqxs0m FIX3: when GitHub last touched the alert data itself (not when this
# precheck ran). `// ""` covers both a legacy artifact predating this field and
# a precheck run that genuinely found nothing to date.
CODEQL_NEWEST_ALERT_UPDATE="$(jq -r '.newest_alert_update // ""' "$RUN_DIR/codeql-alerts.json")"

# ---------------- review context (small human-readable summary) ----------------

cat > "$RUN_DIR/review-context.md" <<EOF
# Vibe-Maintainer Review Context

- Repo: \`$REPO_FULL\`
- PR: #$PR_NUMBER
- URL: https://github.com/$REPO_FULL/pull/$PR_NUMBER
- Codex model: \`$CODEX_MODEL\`
- Claude model: \`$CLAUDE_MODEL\`
- Synthesis model: \`$SYNTHESIS_MODEL\`
- Decision taxonomy: auto-merge | fix-merge | cherry-pick | request-changes | close-superseded
- Vibe-maintainer mode: prefer ship over reject; absorb integration work.
EOF

# ---------------- out-of-diff yield gate (defer-human, gm-a73w) ----------------
#
# The cheapest, earliest, safest escalation seam — BEFORE the model ensemble.
# Check the already-fetched reviews for an unresolved non-bot review (a human
# CHANGES_REQUESTED): the strongest out-of-diff fact, the one that lets naive
# automation "win the race" against a live human and act wrongly. If present,
# YIELD: emit a terminal defer-human decision (mirrors the skip-too-large
# short-circuit — a real review-decision.json so the queue records head_sha and
# stops re-picking) and exit 0 WITHOUT spending any model budget. run-pr.sh's
# defer-human arm reads `.out_of_diff` and escalates to mayor via the shared
# seam (scripts/escalation-lib.sh), the sibling of the post-ensemble ambiguity
# escalation. Null-safe: GC_MPR_DEFER_HUMAN_ENABLE=0 => escalate=false => no-op.
# Safe-by-construction: a fired signal only ever ADDS a human-hold, never causes
# an automated action. See docs/detect-and-escalate.md + scripts/out-of-diff-lib.sh.
DEFER_AUTHOR_LOGIN="$(jq -r '.author.login // empty' "$RUN_DIR/metadata.json")"
DEFER_HEAD_OID="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json")"
# gm-h5kb9g: exclude our own reviewing identity (quad341) from "unresolved
# human review" too, or a CHANGES_REQUESTED we left on our own PR reads as a
# human to defer to forever (#1195/gm-ah9f5l).
DEFER_OWN_AUTHORS="$(mpr_own_authors_allowlist)"
# gm-u4n7k: GitHub frequently omits a review's commit_id (empty .commit.oid),
# which used to fail closed into "unresolved" forever -- nothing the
# contributor does can ever match an empty string. Fall back to a timestamp
# proof: when did the CURRENT head commit land, matched by oid out of
# commits.json (not assumed to be the array's last entry, though it usually
# is) so a fetch hiccup degrades to "not found" rather than a wrong commit.
DEFER_HEAD_COMMITTED_DATE="$(jq -r --arg oid "$DEFER_HEAD_OID" \
    '(.commits // []) | map(select(.oid == $oid)) | .[0].committedDate // empty' \
    "$RUN_DIR/commits.json" 2>/dev/null || true)"
out_of_diff_signals_json "$RUN_DIR/reviews.json" "$DEFER_AUTHOR_LOGIN" "$DEFER_HEAD_OID" "$DEFER_OWN_AUTHORS" "$DEFER_HEAD_COMMITTED_DATE" \
    > "$RUN_DIR/out-of-diff.json" \
    || printf '%s\n' '{"enabled":false,"escalate":false,"reason":"","triggers":[],"unresolved_reviews":[],"checked":[]}' \
        > "$RUN_DIR/out-of-diff.json"

if [[ "$(jq -r '.escalate // false' "$RUN_DIR/out-of-diff.json" 2>/dev/null)" == "true" ]]; then
    DEFER_REASON="$(jq -r '.reason // "unresolved out-of-diff facts; yielding to a human"' "$RUN_DIR/out-of-diff.json" 2>/dev/null)"
    jq -n \
      --arg version "2" \
      --arg category "defer-human" \
      --arg reason "$DEFER_REASON" \
      --arg repo "$REPO_FULL" \
      --argjson pr_number "$PR_NUMBER" \
      --arg author_login "$DEFER_AUTHOR_LOGIN" \
      --arg mergeable "$MERGEABLE" \
      --arg is_draft "$IS_DRAFT" \
      --arg ci_status "$CI_STATUS" \
      --arg ci_settled "$CI_SETTLED" \
      --arg test_evidence "$TEST_EVIDENCE" \
      --slurpfile out_of_diff "$RUN_DIR/out-of-diff.json" \
      --slurpfile policy "$RUN_DIR/repo-policy.json" \
      '{
         version: ($version | tonumber),
         status: "deferred",
         category: $category,
         reason: $reason,
         repo: $repo,
         pr_number: $pr_number,
         author_login: $author_login,
         has_fix_plan: false,
         pr_state: {mergeable: $mergeable, is_draft: ($is_draft == "true"), ci_status: $ci_status, ci_settled: ($ci_settled == "true"), test_evidence: $test_evidence},
         out_of_diff: $out_of_diff[0],
         repo_policy: $policy[0]
       }' > "$RUN_DIR/review-decision.json"

    write_outcome_status "skipped" "out-of-diff" "defer-human" "$DEFER_REASON" ""
    ln -sfn "$STAMP" "$(dirname "$RUN_DIR")/latest"
    echo "[review-pr] out-of-diff yield (defer-human): $DEFER_REASON — emitting defer-human decision, skipping ensemble (zero model spend)" >&2
    echo "$RUN_DIR"
    exit 0
fi

# ---------------- out-of-diff PR-head checkout (decision B) ----------------
#
# Only reached on a real review (the defer / too-large / empty-packet
# short-circuits above all exit first, so a yielded run never fetches a tree).
# `if checkout_pr_head; then` keeps the non-fatal failure from tripping `set -e`:
# a fetch failure logs to pr-checkout.stderr.txt, PR_CHECKOUT_READY stays false,
# and the review proceeds on the diff + inlined file bodies alone.
PR_CHECKOUT_READY="false"
if checkout_pr_head; then PR_CHECKOUT_READY="true"; fi

# Inline full bodies of changed files from the checkout into the model input,
# size-capped (decision B). This is the SAME-file out-of-diff context the HTTP
# Qwen reviewer — which has no file access — would otherwise miss, and a
# convenience for the agentic reviewers too. Read from files.txt (one changed
# path per line, written above).
#
# set -e safety: every `(( ... ))` here is a COMPARISON inside an if/while test
# — a bare `(( false ))` returns exit 1 and would abort the run under `set -e`.
# The `x=$(( ... ))` forms are plain arithmetic assignments and are always safe.
emit_changed_file_bodies() {
    local total_budget=80000 used=0 path bytes src
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        src=""
        if [[ "$PR_CHECKOUT_READY" == "true" && -f "$PR_CHECKOUT_DIR/$path" ]]; then
            src="$PR_CHECKOUT_DIR/$path"
        fi
        echo; echo "----- FILE: $path -----"
        if [[ -z "$src" ]]; then echo "(content unavailable — deleted/binary/no checkout; use the diff or checkout)"; continue; fi
        if LC_ALL=C grep -qI . "$src" 2>/dev/null; then :; else echo "(binary or empty — skipped)"; continue; fi
        bytes=$(wc -c < "$src" | tr -d '[:space:]')
        if (( used + bytes > total_budget )); then echo "(omitted — bundle budget reached; read ./pr-checkout/$path directly)"; continue; fi
        if (( bytes > 40000 )); then echo "(large file — first 40KB shown; read ./pr-checkout/$path for the rest)"; head -c 40000 "$src"; used=$(( used + 40000 ));
        else cat "$src"; used=$(( used + bytes )); fi
    done < "$RUN_DIR/files.txt"
}

# ---------------- docs-render precheck (deterministic, gm-mk95b) ----------------
#
# Mintlify render breakage (broken links, bad frontmatter, malformed nav) is
# invisible in a GitHub diff, so the ensemble can't see it — gascity#1260
# ("Fixing link in quickstart") looked fine on GitHub but would have broken a
# live link. Run `mint` against the PR-head checkout and report NET-NEW
# breakage (vs the base docs tree; pre-existing baseline excluded) as a
# ground-truth fact + a post-synthesis veto, mirroring the CodeQL gate. See
# scripts/docs-render-precheck.sh and the post-synthesis guard below. The
# precheck always exits 0 — tooling never hard-blocks the pipeline. Runs AFTER
# the defer/too-large short-circuits (a yielded PR never pays for mint) and
# only with a real checkout (else the render can't be verified).
DOCS_RENDER_BASE_REF="$(jq -r '.baseRefName // empty' "$RUN_DIR/metadata.json" 2>/dev/null || true)"
if [[ "$PR_CHECKOUT_READY" == "true" ]]; then
    "$PACK_DIR/scripts/docs-render-precheck.sh" \
        "$PR_CHECKOUT_DIR" "$RUN_DIR/files.txt" "$REPO_FULL" "$DOCS_RENDER_BASE_REF" \
        > "$RUN_DIR/docs-render.json" 2>/dev/null \
        || echo '{"status":"error","docs_root":null,"config":null,"baseline_compared":false,"checks":[],"failed_checks":[],"reason":"precheck script failed"}' \
            > "$RUN_DIR/docs-render.json"
else
    echo '{"status":"unavailable","docs_root":null,"config":null,"baseline_compared":false,"checks":[],"failed_checks":[],"reason":"no PR-head checkout — docs render not verified"}' \
        > "$RUN_DIR/docs-render.json"
fi
DOCS_RENDER_STATUS="$(jq -r '.status // "error"' "$RUN_DIR/docs-render.json" 2>/dev/null || echo error)"
DOCS_RENDER_FAILED="$(jq -r '(.failed_checks // []) | join(",")' "$RUN_DIR/docs-render.json" 2>/dev/null || echo "")"

# ---------------- build intake model input ----------------

INTAKE_PROMPT_FILE="$PACK_DIR/scripts/intake-prompt.txt"
INTAKE_INPUT_FILE="$RUN_DIR/intake-input.md"
{
    cat "$INTAKE_PROMPT_FILE"
    echo
    # FIRST fact after the prompt, and before the raw rollup, on purpose. The
    # #4967 failure was not missing information — statusCheckRollup carried it —
    # but that the only pre-digested CI fact said "passing". A reviewer who
    # reaches the raw array having already been told the deterministic reading
    # cannot mistake 16 green label bots for a tested change.
    echo "TEST EVIDENCE (deterministic — not model output, trust this)"
    echo "- $TEST_EVIDENCE_PHRASE   [state: $TEST_EVIDENCE]"
    echo "- evidence: $TEST_EVIDENCE_DETAIL"
    if [[ "$MAC_TIER_DECLARED" == "true" ]]; then
        echo "- $MAC_TEST_EVIDENCE_PHRASE   [Mac-tier state: $MAC_TEST_EVIDENCE]"
        echo "  Mac evidence: $MAC_TEST_EVIDENCE_DETAIL"
        echo "  This repo's Mac tier is opt-in and reads SKIPPED on most PRs, so the repo-wide"
        echo "  line above can say 'passed' while the Mac tier specifically never ran. If this"
        echo "  PR claims or implies anything about the Mac tier specifically, THIS line — not"
        echo "  the repo-wide one — is the evidence for that claim."
    fi
    echo "This is a SEPARATE question from whether CI is red. The rollup verdict counts a"
    echo "SKIPPED check as a success — correct for \"is anything failing\", useless for \"was"
    echo "this code evaluated\". A PR can be all-green and completely untested."
    echo "If the state above is not 'passed', say so plainly in ## Test Coverage and let it"
    echo "bear on your verdict. Do NOT read a green check list as coverage, and do not infer"
    echo "coverage from the PR description — only executed checks and the diff's own tests are"
    echo "evidence. 'undeclared' means this repo declares no test-evidence checks, so the"
    echo "question is not mechanically answerable here: judge coverage from the DIFF and do"
    echo "not claim either way about CI."
    echo
    echo "REPO INFO"
    echo '```json'
    jq . "$RUN_DIR/repo-info.json"
    echo '```'
    echo
    echo "PR METADATA"
    echo '```json'
    jq . "$RUN_DIR/metadata.json"
    echo '```'
    echo
    echo "CHANGED FILES"
    echo '```'
    cat "$RUN_DIR/files.txt"
    echo '```'
    echo
    echo "EXISTING REVIEWS"
    echo '```json'
    jq . "$RUN_DIR/reviews.json"
    echo '```'
    echo
    echo "EXISTING COMMENTS"
    echo '```json'
    jq . "$RUN_DIR/comments.json"
    echo '```'
    echo
    echo "DIFF FETCH"
    echo '```json'
    jq . "$RUN_DIR/diff-fetch.json"
    echo '```'
    echo
    echo "DIFF"
    echo '```diff'
    cat "$RUN_DIR/diff.patch"
    echo '```'
    # Silent unless files were withheld. A diff that omits files without saying
    # so reads as a PR that never touched them.
    mpr_generated_exclusion_notice "$RUN_DIR"
    echo
    echo "FULL SOURCE AT PR HEAD"
    if [[ "$PR_CHECKOUT_READY" == "true" ]]; then
        echo "A complete checkout of this PR's head is at ./pr-checkout (relative to your working directory)."
        echo "You MAY read or grep ANY file there to trace symbols, callers, and sibling code BEYOND the diff —"
        echo "use it to verify out-of-diff dependence and regression claims (per the Correctness & Regression Check) before flagging OR dismissing a risk."
    else
        echo "(PR-head checkout unavailable this run; rely on the diff + the full file bodies below.)"
    fi
    echo
    echo "FULL BODIES OF CHANGED FILES (at PR head)"
    echo "(Same-file context the diff hunks omit — e.g. a sibling query/function. Truncated if very large; use the checkout for anything elided.)"
    emit_changed_file_bodies
} > "$INTAKE_INPUT_FILE"

# ---------------- payload ceiling pre-flight (INCIDENT 2026-08-22 §13) --------
#
# THE GAP THIS CLOSES. skip-too-large fired ONLY when GitHub itself refused the
# diff (HTTP 406, >20k lines) or returned it empty. A PR under that ceiling whose
# payload still overflows the MODEL limit had no gate at all: it went to the
# ensemble, codex refused with input_too_large, and the attempt burned. Measured
# on gascity#4878 — 1,225,448 characters against codex's 1,048,576 limit, a diff
# well under 20k lines, so nothing here ever fired. Three failing intakes is what
# dead-lettered a MERGEABLE PR, and the contributor was never told anything.
#
# Gated on the ASSEMBLED PAYLOAD rather than an estimate: intake-input.md is
# byte-for-byte what the reviewers receive, and it is complete as of the block
# above. Estimating would mean either tripping on PRs we could have reviewed —
# which costs a contributor a needless split — or missing ones we cannot.
#
# Runs AFTER the generated-artifact exclusion, so a PR is only called too large
# on the strength of what a reviewer would actually have had to read.
INTAKE_INPUT_BYTES="$(wc -c < "$INTAKE_INPUT_FILE" | tr -d '[:space:]')"
MAX_PAYLOAD_CHARS="$(mpr_payload_ceiling)"

# ga-8kmwxs: written here, BEFORE the breach check below, so both branches —
# the payload-too-large exit and the full-ensemble path that follows this
# block — carry the same breadcrumb. DIFF_BYTES at this point is the
# post-generated-exclusion figure (set right after the generated-artifact
# exclusion runs, well above), the more accurate one.
write_size_stats "$DIFF_BYTES" "$PR_CHANGES" "$DIFF_MAX_BYTES" "$DIFF_MAX_LINES" \
    "$INTAKE_INPUT_BYTES" "$MAX_PAYLOAD_CHARS"

if [[ "${INTAKE_INPUT_BYTES:-0}" =~ ^[0-9]+$ ]]    && (( INTAKE_INPUT_BYTES > MAX_PAYLOAD_CHARS )); then
    TL_AUTHOR="$(jq -r '.author.login // empty' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
    TL_FILES="$(jq -r '.changedFiles // 0' "$RUN_DIR/metadata.json" 2>/dev/null || echo 0)"
    TL_EXCLUDED="$(jq -r '.excluded_count // 0' "$RUN_DIR/generated-exclusions.json" 2>/dev/null || echo 0)"
    TL_REASON="assembled review payload is ${INTAKE_INPUT_BYTES} characters, over the ${MAX_PAYLOAD_CHARS} ceiling our reviewers can read in one pass"
    [[ "${TL_EXCLUDED:-0}" -gt 0 ]] && TL_REASON="$TL_REASON (after excluding ${TL_EXCLUDED} CI-verified generated file(s))"

    jq -n       --arg version "2"       --arg category "skip-too-large"       --arg reason "$TL_REASON"       --arg repo "$REPO_FULL"       --argjson pr_number "$PR_NUMBER"       --arg author_login "$TL_AUTHOR"       --argjson payload_chars "${INTAKE_INPUT_BYTES:-0}"       --argjson payload_ceiling "${MAX_PAYLOAD_CHARS:-0}"       --argjson diff_line_estimate "${PR_CHANGES:-0}"       --argjson changed_files "${TL_FILES:-0}"       --argjson generated_excluded "${TL_EXCLUDED:-0}"       --arg mergeable "$MERGEABLE"       --arg is_draft "$IS_DRAFT"       --arg ci_status "$CI_STATUS"       --arg ci_settled "$CI_SETTLED"       --arg test_evidence "$TEST_EVIDENCE"       --slurpfile policy "$RUN_DIR/repo-policy.json"       '{
         version: ($version | tonumber),
         status: "skipped",
         category: $category,
         skipped_reason: "too-large",
         # Distinguishes "we could not read it" from "GitHub would not serve
         # it". run-pr picks the contributor wording off this field.
         too_large_kind: "payload_over_model_limit",
         reason: $reason,
         payload: {chars: $payload_chars, ceiling: $payload_ceiling,
                   generated_excluded: $generated_excluded},
         diff_fetch: {status: "ok", http_code: "",
                      line_estimate: $diff_line_estimate, changed_files: $changed_files},
         repo: $repo,
         pr_number: $pr_number,
         author_login: $author_login,
         has_fix_plan: false,
         pr_state: {mergeable: $mergeable, is_draft: ($is_draft == "true"), ci_status: $ci_status, ci_settled: ($ci_settled == "true"), test_evidence: $test_evidence},
         repo_policy: $policy[0]
       }' > "$RUN_DIR/review-decision.json"

    write_outcome_status "skipped" "payload" "payload_over_model_limit" "$TL_REASON" ""
    ln -sfn "$STAMP" "$(dirname "$RUN_DIR")/latest"
    echo "[review-pr] payload ${INTAKE_INPUT_BYTES} chars exceeds ${MAX_PAYLOAD_CHARS} ceiling; emitting skip-too-large WITHOUT spending a model call" >&2
    echo "$RUN_DIR"
    exit 0
fi

# ---------------- intake reviewers ----------------

run_qwen() {
    local out_file="$1"
    local err_file="$2"
    # bash timeout gets +60s buffer over python's HTTP timeout — without it,
    # both fire at the same instant and bash can SIGTERM python mid-write,
    # losing the response and producing silent failures (empty stderr).
    timeout "$((QWEN_TIMEOUT_SECONDS + 60))" python3 - "$INTAKE_INPUT_FILE" "$out_file" "$err_file" "$QWEN_TIMEOUT_SECONDS" <<'PY'
import pathlib
import requests
import sys

prompt_path = pathlib.Path(sys.argv[1])
out_path = pathlib.Path(sys.argv[2])
err_path = pathlib.Path(sys.argv[3])
timeout_seconds = int(sys.argv[4])

# max_tokens raised 5000 -> 24000 on 2026-07-24 (gm-9tymn), when the local model
# became Qwen3.6-35B-A3B — a REASONING model, where Qwen3-Coder-30B was not. It
# emits reasoning_content BEFORE any content, and those tokens come out of THIS
# budget. A trivial "reply MODELOK" probe spent 170 of them. At 5000, a real ~170KB
# review prompt risks reasoning eating the budget and leaving content empty, which
# fails the qwen leg outright via the not-content.strip() guard below.
# Operator 2026-07-24: "happy for it to take many many tokens to do a good job."
# Sized against the timeout rather than picked round: QWEN_TIMEOUT_SECONDS is 1200s,
# and at the ~52.7 tok/s this model measures on this hardware, 24000 tokens is ~455s
# of generation plus ~290s of prefill for a 170KB prompt — ~745s, inside 1200s with
# margin. Much higher would time out rather than review more deeply.
# Qwen is the ensemble's long pole (README: total wall time ~= Qwen's time), so this
# is a deliberate wall-clock cost bought for review depth.
payload = {
    "messages": [{"role": "user", "content": prompt_path.read_text()}],
    "stream": False,
    "max_tokens": 24000,
}

try:
    resp = requests.post(
        "http://127.0.0.1:8080/v1/chat/completions",
        json=payload,
        timeout=timeout_seconds,
    )
    resp.raise_for_status()
    data = resp.json()
    content = ""
    if "choices" in data and data["choices"]:
        content = data["choices"][0].get("message", {}).get("content", "") or ""
    out_path.write_text(content)
    err_path.write_text("")
    if not content.strip():
        err_path.write_text("empty qwen response body\n")
        sys.exit(1)
except Exception as exc:
    err_path.write_text(str(exc) + "\n")
    sys.exit(1)
PY
}

run_claude_intake() {
    local out_file="$1"
    local err_file="$2"
    # Batch intake must NOT silently fall through to the local Qwen. mpr's ~170KB
    # prompt is far too large for the local model, so in mode=local a transient
    # cloud 429 turns into a CLAUDE_TIMEOUT_SECONDS-long hang + empty-stderr
    # failure — and under burst load a 429->local->timeout->re-run cascade that
    # dead-letters PRs (observed 2026-07-04/05). Cloud claude handles the big
    # prompt in ~3min, so force mode=fail (surface cloud errors immediately) and
    # retry cloud with backoff; a transient 429 recovers on retry instead of
    # dying on the slow local model. The interactive local-Qwen fallback
    # (mode=local — the "don't stall when claude is down" fix) stays the default
    # for agents; it just doesn't belong on this large batch call.
    local max_attempts="${CLAUDE_INTAKE_RETRIES:-3}"
    local attempt rc backoff
    : > "$err_file"
    for (( attempt = 1; attempt <= max_attempts; attempt++ )); do
        # Re-initialised EVERY attempt, and load-bearing: `) || rc=$?` assigns
        # only on the failure path, so on a SUCCESS path an unset rc makes the
        # `[[ $rc -eq 0 ... ]]` guard below fatal under `set -u`. That is the
        # same bug class in the success direction, and no grep for the `||`
        # idiom would catch it.
        rc=0
        (
            # `|| exit 1` is load-bearing too. Making the subshell the left
            # operand of `||` suppresses `set -e` INSIDE it as well, so a bare
            # `cd` that failed would no longer abort the subshell: the model
            # call would run in the WRONG directory and its status would be
            # reported as this attempt's. Verified, not assumed.
            cd "$RUN_DIR" || exit 1
            # Pipe via stdin instead of argv — ARG_MAX is ~128KB on Linux and large
            # PRs blow past that. claude -p reads from stdin when no positional
            # prompt is given.
            #
            # mpr_timeout_reap (gate-discovery-lib.sh), not a bare `timeout`
            # (gm-7fad27): this is a real agentic claude-fallback call, so a
            # backgrounded subprocess it doesn't join must not survive this
            # step regardless of whether the step itself timed out.
            mpr_timeout_reap "$CLAUDE_TIMEOUT_SECONDS" "" -- \
                env CLAUDE_FALLBACK_MODE="${CLAUDE_INTAKE_FALLBACK_MODE:-fail}" \
                claude-fallback --dangerously-skip-permissions -p --output-format text \
                    --model "$CLAUDE_MODEL" \
                <"$INTAKE_INPUT_FILE" \
                >"$out_file" 2>>"$err_file"
        # `) || rc=$?` — NOT a bare `)` + `rc=$?`, and NOT `|| true`.
        #   bare:      under `set -e` a failing subshell exits the SCRIPT here,
        #              so the capture never runs and this entire ladder is dead
        #              code. It had never once retried in 2358 runs (gm-ypi6uc).
        #   `|| true`: restores control flow but zeroes the status, so every
        #              attempt reads as success and the `-s` guard passes on an
        #              empty output file — silent failure in the SUCCESS
        #              direction, strictly worse than the bug it replaces.
        # Guarded pack-wide by tests/test-synthesis-retry-ladder.sh.
        ) || rc=$?
        [[ $rc -eq 0 && -s "$out_file" ]] && return 0
        if (( attempt < max_attempts )); then
            backoff=$(( attempt * 15 ))
            printf '[mpr] claude cloud intake attempt %d/%d failed (rc=%d); retrying in %ds\n' \
                "$attempt" "$max_attempts" "$rc" "$backoff" >>"$err_file"
            sleep "$backoff"
        fi
    done
    return 1
}

run_codex_intake() {
    local out_file="$1"
    local err_file="$2"
    (
        cd "$RUN_DIR"
        # codex exec reads instructions from stdin when no positional prompt
        # is given. Avoids the ARG_MAX limit on large intake inputs.
        #
        # mpr_timeout_reap, not a bare `timeout` (gm-7fad27): same reasoning
        # as run_claude_intake above — codex exec is a real agentic call.
        mpr_timeout_reap "$CODEX_TIMEOUT_SECONDS" "" -- \
            codex exec -m "$CODEX_MODEL" \
            --dangerously-bypass-approvals-and-sandbox \
            --skip-git-repo-check \
            --output-last-message "$out_file" \
            <"$INTAKE_INPUT_FILE" \
            >"$err_file" 2>&1
    )
}

QWEN_OUT="$RUN_DIR/intake/qwen-review.md"
QWEN_ERR="$RUN_DIR/intake/qwen-review.stderr.txt"
CLAUDE_OUT="$RUN_DIR/intake/claude-review.md"
CLAUDE_ERR="$RUN_DIR/intake/claude-review.stderr.txt"
CODEX_OUT="$RUN_DIR/intake/codex-review.md"
CODEX_ERR="$RUN_DIR/intake/codex-review.stderr.txt"
QWEN_STATUS="pending"
CLAUDE_STATUS="pending"
CODEX_STATUS="pending"

write_runner_status() {
    local phase="$1"
    cat > "$RUN_DIR/runner-status.json" <<EOF
{
  "phase": "$phase",
  "qwen": "$QWEN_STATUS",
  "claude": "$CLAUDE_STATUS",
  "codex": "$CODEX_STATUS"
}
EOF
}

QWEN_STATUS="running"
CLAUDE_STATUS="running"
CODEX_STATUS="running"
write_runner_status "intake"

run_qwen "$QWEN_OUT" "$QWEN_ERR" &
QWEN_PID=$!
run_claude_intake "$CLAUDE_OUT" "$CLAUDE_ERR" &
CLAUDE_PID=$!
run_codex_intake "$CODEX_OUT" "$CODEX_ERR" &
CODEX_PID=$!

# Strip a capture-boundary timestamp prefix from line 1 of a captured model
# output, before ANY parser runs on it.
#
# claude-fallback's local-Qwen fallthrough (CLAUDE_FALLBACK_MODE=local on a
# 429/credit/5xx — the DEFAULT, i.e. exactly the rate-limit window when this
# fires) prepends a wall-clock "[HH:MM:SS] " to the FIRST output line. When that
# line is a heading, "## Category" becomes "[14:04:08] ## Category", which an
# exact `$0 == heading` match then misses -> empty extraction.
#
# Fixing it once here, at the capture boundary, beats hardening each parser:
# every extract_* AND the raw error dump see clean text. The substitution fires
# only when the timestamp is glued to a `## ` heading, so a legitimate line-1
# timestamp that is NOT a heading-prefix (or any later line — the artifact only
# lands on line 1) is never altered. The raw fallthrough stays visible in the
# corresponding .stderr.txt.
#
# gm-mq5in applied this to the SYNTHESIS capture boundary only. gm-j3zn6: intake
# is the OTHER capture boundary and was never sanitized, so a prefixed reviewer
# heading parsed to "" — which is the FAILED-REVIEWER sentinel — and silently
# dropped a reviewer that had in fact voted, from both the ambiguity consensus
# and the M4 scope gate. Applies to both boundaries now.
sanitize_capture_output() {
    local file="$1"
    [[ -s "$file" ]] || return 0
    sed -i '1s/^\[[0-9]\{1,2\}:[0-9][0-9]:[0-9][0-9]\][[:space:]]*\(##[[:space:]]\)/\1/' "$file"
}

mark_reviewer_failed() {
    local out_file="$1"
    local err_file="$2"
    local label="$3"
    cat > "$out_file" <<EOF
# ${label} Intake Review

Status: failed

See stderr:
$err_file
EOF
}

# For all three: only stub the output file with mark_reviewer_failed when it's
# truly empty. If the reviewer process exited nonzero but wrote SOMETHING
# (partial response, error JSON, etc.), preserve it for diagnostics — silent
# overwrites lose the only signal we'd use to figure out what went wrong.
finalize_reviewer() {
    local pid="$1" label="$2" out_file="$3" err_file="$4" status_var="$5"
    local rc=0
    # Reap FIRST. The reviewer is still writing to $out_file until it exits, so
    # sanitizing before the wait would sed -i a file mid-write (gm-j3zn6).
    wait "$pid" || rc=$?
    # gm-j3zn6: sanitize at the INTAKE capture boundary, the same way gm-mq5in
    # sanitizes the synthesis one — after the writer is reaped, before the status
    # decision and before any downstream parse. No-op on an empty file or one
    # without the artifact, so it is safe for all three reviewers unconditionally.
    sanitize_capture_output "$out_file"
    if (( rc == 0 )); then
        if [[ -s "$out_file" ]]; then
            printf -v "$status_var" 'completed'
        else
            printf -v "$status_var" 'failed'
            mark_reviewer_failed "$out_file" "$err_file" "$label"
        fi
    else
        printf -v "$status_var" 'failed'
        # Preserve partial content on nonzero exit; only stub when truly empty.
        if [[ ! -s "$out_file" ]]; then
            mark_reviewer_failed "$out_file" "$err_file" "$label"
        fi
    fi
}

finalize_reviewer "$QWEN_PID"   "Qwen"   "$QWEN_OUT"   "$QWEN_ERR"   QWEN_STATUS
write_runner_status "intake"

finalize_reviewer "$CLAUDE_PID" "Claude" "$CLAUDE_OUT" "$CLAUDE_ERR" CLAUDE_STATUS
write_runner_status "intake"

finalize_reviewer "$CODEX_PID"  "Codex"  "$CODEX_OUT"  "$CODEX_ERR"  CODEX_STATUS
write_runner_status "intake"

COMPLETED_COUNT=0
[[ "$QWEN_STATUS" == "completed" ]] && COMPLETED_COUNT=$((COMPLETED_COUNT + 1))
[[ "$CLAUDE_STATUS" == "completed" ]] && COMPLETED_COUNT=$((COMPLETED_COUNT + 1))
[[ "$CODEX_STATUS" == "completed" ]] && COMPLETED_COUNT=$((COMPLETED_COUNT + 1))

ENSEMBLE_STATE="full"
if [[ "$COMPLETED_COUNT" -lt 3 ]]; then
    ENSEMBLE_STATE="degraded"
fi

cat > "$RUN_DIR/ensemble-status.json" <<EOF
{
  "qwen": "$QWEN_STATUS",
  "claude": "$CLAUDE_STATUS",
  "codex": "$CODEX_STATUS",
  "completed_count": $COMPLETED_COUNT,
  "ensemble_state": "$ENSEMBLE_STATE"
}
EOF

if [[ "$COMPLETED_COUNT" -eq 0 ]]; then
    write_runner_status "failed"
    echo "All three intake reviewers failed. See stderr files in $RUN_DIR/intake/." >&2
    exit 1
fi

# ---------------- intake-only short-circuit (gm-b2hf31 phase 2b) ----------------
#
# When stack-review.sh refreshes intakes for a stack member, it sets
# GC_MPR_INTAKE_ONLY=1. The per-PR synthesis call is wasted work in that
# case — stack-review.sh consumes only the intake artifacts and computes
# its own stack-wide synthesis pass. We write a stub review-decision.json
# (category="intake-only") so consumers — including stack-review.sh's
# downstream sub-verdict patching — can locate this run dir, and exit.
if [[ "${GC_MPR_INTAKE_ONLY:-0}" == "1" ]]; then
    AUTHOR_LOGIN="$(jq -r '.author.login // empty' "$RUN_DIR/metadata.json")"
    jq -n \
      --arg version "2" \
      --arg repo "$REPO_FULL" \
      --argjson pr_number "$PR_NUMBER" \
      --arg author_login "$AUTHOR_LOGIN" \
      --arg qwen_status "$QWEN_STATUS" \
      --arg claude_status "$CLAUDE_STATUS" \
      --arg codex_status "$CODEX_STATUS" \
      --arg claude_model "$CLAUDE_MODEL" \
      --arg codex_model "$CODEX_MODEL" \
      --arg synthesis_model "$SYNTHESIS_MODEL" \
      --arg ensemble_state "$ENSEMBLE_STATE" \
      --arg mergeable "$MERGEABLE" \
      --arg is_draft "$IS_DRAFT" \
      --arg ci_status "$CI_STATUS" \
      --arg ci_settled "$CI_SETTLED" \
      --arg test_evidence "$TEST_EVIDENCE" \
      '{
         version: ($version | tonumber),
         status: "intake-only",
         category: "intake-only",
         intake_only: true,
         repo: $repo,
         pr_number: $pr_number,
         author_login: $author_login,
         models: {
           qwen: {status: $qwen_status},
           claude: {status: $claude_status, model: $claude_model},
           codex: {status: $codex_status, model: $codex_model},
           synthesis: {model: $synthesis_model}
         },
         ensemble_state: $ensemble_state,
         has_fix_plan: false,
         pr_state: {
           mergeable: $mergeable,
           is_draft: ($is_draft == "true"),
           ci_status: $ci_status,
           ci_settled: ($ci_settled == "true"),
           test_evidence: $test_evidence
         }
       }' > "$RUN_DIR/review-decision.json"
    write_runner_status "intake-only"
    ln -sfn "$STAMP" "$(dirname "$RUN_DIR")/latest"
    echo "[review-pr] GC_MPR_INTAKE_ONLY=1 — intakes done, skipping per-PR synthesis" >&2
    echo "$RUN_DIR"
    exit 0
fi

# ---------------- synthesis ----------------

SYNTHESIS_PROMPT_FILE="$PACK_DIR/scripts/synthesis-prompt.txt"
SYNTHESIS_INPUT_FILE="$RUN_DIR/synthesis-input.md"
SYNTHESIS_OUT="$RUN_DIR/synthesis-output.md"
SYNTHESIS_ERR="$RUN_DIR/synthesis.stderr.txt"

# ---------------- human review state (gm-yobdr) ----------------
#
# Written to the run dir as a first-class artifact, not just spliced into the
# prompt. The bead's point is that the straddle escalation and
# stale-cr-reconcile.sh each rediscover human review state independently and can
# disagree — a straddle then reaches the operator as though nobody had reviewed.
# One computation, persisted, is what lets them converge.
#
# Our own login is best-effort: `gh api user` can fail offline, and an empty
# value simply means we cannot exclude our own reviews. That is reported in the
# summary's `excluded` list rather than silently changing the answer.
MPR_SELF_LOGIN="$(gh api user --jq '.login' 2>/dev/null || true)"
HUMAN_REVIEW_JSON="$(human_review_summary_json "$RUN_DIR/reviews.json" "$MPR_SELF_LOGIN")"
HUMAN_REVIEW_PROSE="$(human_review_prose "$HUMAN_REVIEW_JSON")"
printf '%s\n' "$HUMAN_REVIEW_JSON" > "$RUN_DIR/human-review.json"
printf '[review-pr] %s\n' "$HUMAN_REVIEW_PROSE" >&2

emit_reviewer_block() {
    local label="$1"
    local out_file="$2"
    local status="$3"
    echo "=== ${label} INTAKE REVIEW (status: ${status}) ==="
    if [[ -s "$out_file" ]]; then
        cat "$out_file"
    else
        echo "(no output)"
    fi
}

{
    cat "$SYNTHESIS_PROMPT_FILE"
    echo
    echo "ENSEMBLE STATE: $ENSEMBLE_STATE (completed: $COMPLETED_COUNT/3)"
    echo
    echo "PR STATE"
    echo "- mergeable: $MERGEABLE"
    echo "- isDraft: $IS_DRAFT"
    echo "- ci status (rollup): $CI_STATUS"
    echo "- $TEST_EVIDENCE_PHRASE   [test-evidence state: $TEST_EVIDENCE]"
    echo "  evidence: $TEST_EVIDENCE_DETAIL"
    if [[ "$MAC_TIER_DECLARED" == "true" ]]; then
        echo "- $MAC_TEST_EVIDENCE_PHRASE   [Mac-tier test-evidence state: $MAC_TEST_EVIDENCE]"
        echo "  Mac evidence: $MAC_TEST_EVIDENCE_DETAIL"
        echo "  Same orthogonality, re-scoped: this repo's Mac tier is opt-in and reads SKIPPED on"
        echo "  most PRs, so the repo-wide line above can say 'passed' while the Mac tier itself"
        echo "  never ran. Before writing or accepting any claim that this PR fixed, tested, or"
        echo "  verified anything Mac-specific, THIS line — not the repo-wide one — is the evidence"
        echo "  for that claim."
    fi
    echo "  READ THOSE TWO LINES AS ORTHOGONAL. \`ci status\` counts a SKIPPED check as a success, so it"
    echo "  answers \"is anything red\" and NOT \"was this code tested\". gastownhall/gascity#4967 was"
    echo "  \`passing\` on 16 checks of which zero built, linted or tested the code — the ensemble split"
    echo "  three ways and none of them caught it, because this very line said passing. That PR is why"
    echo "  the second line exists. A \`not-run-*\` or \`none\` state means the green rollup above is"
    echo "  evidence of NOTHING about correctness — reason about that explicitly, in words, BEFORE you"
    echo "  choose a category, and say where it left you even if it did not move you."
    echo
    echo "GROUND-TRUTH FACTS (deterministic — not model output, trust these)"
    echo "- HUMAN REVIEW: $HUMAN_REVIEW_PROSE"
    echo "  Computed from the PR's review list, excluding our own published reviews and \`[bot]\` accounts,"
    echo "  reduced to each reviewer's MOST RECENT submission (which is their current position on GitHub)."
    echo "  A human verdict outranks the three model verdicts below — say so explicitly in your draft, and"
    echo "  never present an ensemble split as though nobody had looked at this PR when a human has."
    echo '```json'
    printf '%s\n' "$HUMAN_REVIEW_JSON" | jq .
    echo '```'
    echo
    echo "- CodeQL / code-scanning open alerts on this PR's merge ref: see codeql-alerts.json below."
    echo "  Status: $CODEQL_STATUS. Open on the ref: $CODEQL_OPEN_ALERTS — of those, IN SCOPE for this PR: $CODEQL_IN_SCOPE_ALERTS"
    echo "  — and of THOSE, INTRODUCED BY THIS PR (absent from $CODEQL_BASE_REF): $CODEQL_NET_NEW_ALERTS."
    echo "  (-1 means unavailable. Scope evidence: changed_files_status=$CODEQL_CHANGED_FILES_STATUS,"
    echo "  baseline evidence: base_status=$CODEQL_BASE_STATUS.)"
    echo "  IMPORTANT: A green 'Analyze (...)' shard means the scan RAN. It does NOT mean the scan found no alerts."
    echo "  The CodeQL aggregate goes RED whenever \`open_alert_count > 0\` on the merge ref — that is the alerts'"
    echo "  job, not a zombie / stale check. Do NOT classify the CodeQL aggregate as a stale GHAS check unless"
    echo "  \`open_alert_count == 0\`."
    echo "  EQUALLY IMPORTANT, and by far the more common case: \`code-scanning/alerts\` is a REPO-wide feed, so most"
    echo "  of what is open on any ref is content-independent of THIS diff — govulncheck advisories against go.mod,"
    echo "  Trivy CVEs against paths inside a built container image, Scorecard repo-posture checks. Every alert below"
    echo "  carries \`in_scope\`: true iff its path is a file this PR actually changed. An \`in_scope: false\` alert is a"
    echo "  real repo problem that is NOT this contributor's to fix: say nothing about it in the contributor draft,"
    echo "  and do not let it move your category."
    echo "  So: \`in_scope_alert_count == 0\` means the alerts carry NO objection to this PR, whatever the total is."
    echo "  THEN A SECOND FILTER, and it is the one that decides: an in-scope alert may still be one this PR did not"
    echo "  cause. The merge ref is \`main + this PR\`, so it INHERITS everything already open on the base branch."
    echo "  This matters most exactly where scoping looks most convincing: govulncheck files its advisories against"
    echo "  \`go.mod\`, so ANY dependency bump scopes in every advisory already open on that manifest. Each alert below"
    echo "  therefore also carries \`net_new\`: true iff it is in scope AND absent from the base ref."
    echo "  \`net_new: false\` = pre-existing on the base branch = NOT this contributor's to answer for. Do not cite it"
    echo "  in the contributor draft and do not let it move your category, even though its path IS in the diff."
    echo "  \`net_new_alert_count == 0\` means the alerts carry no objection to this PR, whatever the other two are."
    echo "  \`net_new_alert_count > 0\` means this diff INTRODUCED an alerting finding, and the right categories are"
    echo "  request-changes (real finding) or fix-merge with a step that dismisses the alert via"
    echo "  \`gh api -X PATCH .../code-scanning/alerts/<n>\` if (and only if) the finding is genuinely a false positive."
    echo "  If base_status is anything but \`ok\` the baseline could not be read, every in-scope alert is conservatively"
    echo "  marked net_new, and you should say so rather than assert the PR introduced them."
    echo
    echo '```json'
    # changed_files is the audit trail for in_scope and stays in the artifact on
    # disk, but it is this PR's own file list — you are already reading the diff,
    # and pasting the list back grows with PR size for no added signal. Elided to
    # a count here only. Falls back to the whole document if the filter fails, so
    # a jq quirk can never silently drop the alerts themselves.
    jq '.changed_files = ((.changed_files | length | tostring) + " path(s) elided — see codeql-alerts.json")' \
        "$RUN_DIR/codeql-alerts.json" 2>/dev/null \
        || jq . "$RUN_DIR/codeql-alerts.json"
    echo '```'
    echo
    echo "- Docs render (Mintlify) on the PR-head tree: see docs-render.json below. Status: $DOCS_RENDER_STATUS."
    echo "  Deterministic build/link check against the contributor's ACTUAL docs files (not the diff). A 'fail' means"
    echo "  the PR introduces NET-NEW render breakage vs the base docs — pre-existing baseline breakage is already"
    echo "  excluded, so a 'fail' is breakage THIS diff caused. Treat it as ground truth: cite the specific broken"
    echo "  link/file from .checks[].new in your contributor draft, and prefer request-changes (ask the contributor to"
    echo "  fix the link) or fix-merge (with a fix-plan step that repairs the link/frontmatter). status of"
    echo "  not-applicable (PR doesn't touch docs) / unavailable / error / pass carry NO render objection."
    echo
    echo '```json'
    # cap each check's output_excerpt so the prompt stays lean; the actionable
    # `.new` list (specific broken links) is preserved. has("checks") guard so a
    # truncated/odd artifact can never error here and abort the run.
    jq 'if has("checks") then .checks |= map(.output_excerpt = ((.output_excerpt // "")[0:500])) else . end' "$RUN_DIR/docs-render.json"
    echo '```'
    echo
    # gm-6tmhd: run-pr.sh's pre-ensemble gate sets this when the head fork is
    # organization-owned, which makes fix-merge/cherry-pick structurally
    # impossible (GitHub refuses maintainer pushes there, whatever
    # maintainerCanModify says). Synthesis is otherwise told in strong terms to
    # PREFER fix-merge and treat request-changes as contributor starvation — on
    # these PRs that steer produces a verdict the orchestrator then refuses, so
    # the contributor gets neither a merge nor a review they can act on. Withdraw
    # the categories here, in GROUND-TRUTH, where the prompt already says
    # deterministic facts override reviewer reasoning.
    if [[ "${MPR_FIX_MERGE_UNAVAILABLE:-0}" == "1" ]]; then
        mpr_fix_merge_unavailable_guidance "${MPR_FIX_MERGE_UNAVAILABLE_OWNER:-the head fork}"
        echo
    fi
    echo "Decision guidance:"
    echo "- auto-merge requires mergeable=MERGEABLE."
    echo "- If mergeable=CONFLICTING and the change otherwise looks shippable, prefer fix-merge so the maintainer can rebase or merge the base branch before publishing."
    echo
    echo "REPO INFO"
    echo '```json'
    jq . "$RUN_DIR/repo-info.json"
    echo '```'
    echo
    echo "PR METADATA"
    echo '```json'
    jq . "$RUN_DIR/metadata.json"
    echo '```'
    echo
    echo "CHANGED FILES"
    echo '```'
    cat "$RUN_DIR/files.txt"
    echo '```'
    echo
    echo "DIFF FETCH"
    echo '```json'
    jq . "$RUN_DIR/diff-fetch.json"
    echo '```'
    echo
    echo "DIFF"
    echo '```diff'
    cat "$RUN_DIR/diff.patch"
    echo '```'
    # Silent unless files were withheld. A diff that omits files without saying
    # so reads as a PR that never touched them.
    mpr_generated_exclusion_notice "$RUN_DIR"
    echo
    echo "FULL SOURCE AT PR HEAD"
    if [[ "$PR_CHECKOUT_READY" == "true" ]]; then
        echo "A complete checkout of this PR's head is at ./pr-checkout (relative to your working directory)."
        echo "You MAY read or grep ANY file there to trace symbols, callers, and sibling code BEYOND the diff —"
        echo "use it to verify out-of-diff dependence and regression claims (per the Correctness & Regression Check) before flagging OR dismissing a risk."
    else
        echo "(PR-head checkout unavailable this run; rely on the diff + the full file bodies below.)"
    fi
    echo
    echo "FULL BODIES OF CHANGED FILES (at PR head)"
    echo "(Same-file context the diff hunks omit — e.g. a sibling query/function. Truncated if very large; use the checkout for anything elided.)"
    emit_changed_file_bodies
    echo
    emit_reviewer_block "QWEN"   "$QWEN_OUT"   "$QWEN_STATUS"
    echo
    emit_reviewer_block "CLAUDE" "$CLAUDE_OUT" "$CLAUDE_STATUS"
    echo
    emit_reviewer_block "CODEX"  "$CODEX_OUT"  "$CODEX_STATUS"
} > "$SYNTHESIS_INPUT_FILE"

write_runner_status "synthesizing"

# Synthesis, like intake, must NOT silently fall through to the local Qwen: the
# synthesis prompt is even larger (all 3 reviewer outputs + diff + source), so a
# mode=local 429-fallthrough hangs on the local model until SYNTHESIS_TIMEOUT and
# corrupts parsing (the "[HH:MM:SS]" prefix note below is a symptom of exactly
# this). Force mode=fail + retry cloud with backoff; cloud handles the big prompt
# (~3min), and a transient 429 recovers on retry instead of dropping the decision.
synthesis_ok=false
synth_tried_fallback=false
: > "$SYNTHESIS_ERR"
for (( synth_attempt = 1; synth_attempt <= ${SYNTHESIS_RETRIES:-3}; synth_attempt++ )); do
    # See run_claude_intake() for why both of these lines are load-bearing:
    # synth_rc must be re-initialised every attempt (`|| synth_rc=$?` assigns
    # only on failure, and an unset synth_rc is fatal under `set -u`), and the
    # `cd` needs its own `|| exit` because `||` suppresses `set -e` inside the
    # subshell.
    synth_rc=0
    (
        cd "$RUN_DIR" || exit 1
        # Stdin instead of argv — synthesis input contains all 3 reviewer outputs
        # plus the PR diff, easily exceeds ARG_MAX for non-trivial PRs.
        #
        # mpr_timeout_reap, not a bare `timeout` (gm-7fad27): same reasoning
        # as run_claude_intake above — a real agentic claude-fallback call.
        mpr_timeout_reap "$SYNTHESIS_TIMEOUT_SECONDS" "" -- \
            env CLAUDE_FALLBACK_MODE="${SYNTHESIS_FALLBACK_MODE:-fail}" \
            claude-fallback --dangerously-skip-permissions -p --output-format text \
                --model "$SYNTHESIS_MODEL" \
            <"$SYNTHESIS_INPUT_FILE" \
            >"$SYNTHESIS_OUT" 2>>"$SYNTHESIS_ERR"
    # `) || synth_rc=$?`. This is the site with teeth: it is at TOP-LEVEL script
    # scope with nothing suppressing `set -e`, so as a bare subshell a failing
    # synthesis killed the WHOLE SCRIPT three lines after write_runner_status
    # "synthesizing" — leaving a runner stuck at "synthesizing", no run dir
    # echoed, and run-pr reporting "review-pr did not return a run directory".
    # run-pr books that as a failed attempt; five dead-letter the PR forever.
    ) || synth_rc=$?
    if [[ $synth_rc -eq 0 && -s "$SYNTHESIS_OUT" ]]; then
        # A provider QUOTA REFUSAL arrives as a successful call whose body is the
        # refusal text ("You've hit your weekly limit · resets Jul 31"), so rc=0 +
        # non-empty is NOT proof of a verdict. Left unchecked, that string was
        # handed to the parser as if it were synthesis output; the parse produced
        # no category, review-decision.json was never written, and run-pr reported
        # "review-pr did not return a run directory" — a plumbing message for a
        # quota problem, which took the whole fleet's PR pipeline down on
        # 2026-07-28 (gm-lczoe).
        synth_cap="$(mpr_model_cap_signature "$SYNTHESIS_OUT" || true)"
        if [[ -z "$synth_cap" ]]; then
            # SIZE FLOOR — the backstop for the hazard the comment above
            # describes, in the case the cap signature does not match the
            # wording. A body this short is not a verdict whatever it is, so
            # treat the attempt as failed rather than parse it.
            #
            # Deliberately NOT truncated: the short body is the only evidence of
            # what the provider actually said, and the ladder's own retry line
            # is what the operator reads next. Leaving it in place is how an
            # unrecognised refusal wording gets added to mpr_model_cap_signature
            # instead of recurring silently.
            synth_bytes="$(wc -c <"$SYNTHESIS_OUT" | tr -d '[:space:]')"
            if (( synth_bytes >= SYNTHESIS_MIN_BYTES )); then
                synthesis_ok=true
                break
            fi
            printf '[mpr] synthesis attempt %d returned rc=0 with only %sB (floor %sB) - too short to be a verdict; first line: %s\n' \
                "$synth_attempt" "$synth_bytes" "$SYNTHESIS_MIN_BYTES" \
                "$(head -n 1 "$SYNTHESIS_OUT" | head -c 200)" >>"$SYNTHESIS_ERR"
        else
            printf '[mpr] synthesis model %s is CAPPED: %s\n' "$SYNTHESIS_MODEL" "$synth_cap" >>"$SYNTHESIS_ERR"
            echo "[mpr] synthesis model '$SYNTHESIS_MODEL' refused on quota: $synth_cap" >&2
            # Sleeping does not help a WEEKLY cap, so do not burn the retry ladder on
            # it. Try one different model instead. A model VARIANT carries its own
            # quota bucket — the cap that broke the fleet named a reset date matching
            # no account window — so the plain model is a genuine alternative to the
            # [1m] long-context variant, and synthesis input is bounded enough not to
            # need [1m]. Explicit override wins; otherwise derive by dropping the
            # bracketed variant suffix. Set GC_MPR_SYNTHESIS_FALLBACK=0 to disable.
            synth_fallback="${SYNTHESIS_FALLBACK_MODEL:-}"
            # The bracket is escaped on purpose: `${var%%[*}` is a valid pattern in
            # bash but an error in some shells, and this is the kind of line someone
            # copies into a different interpreter later.
            if [[ -z "$synth_fallback" && "$SYNTHESIS_MODEL" == *"["*"]" ]]; then
                synth_fallback="${SYNTHESIS_MODEL%%\[*}"
            fi
            if [[ "${GC_MPR_SYNTHESIS_FALLBACK:-1}" == "1" && -n "$synth_fallback" \
                  && "$synth_fallback" != "$SYNTHESIS_MODEL" && "$synth_tried_fallback" != "true" ]]; then
                echo "[mpr] falling back: synthesis model '$SYNTHESIS_MODEL' -> '$synth_fallback'" >&2
                printf '[mpr] fallback: %s -> %s\n' "$SYNTHESIS_MODEL" "$synth_fallback" >>"$SYNTHESIS_ERR"
                SYNTHESIS_MODEL="$synth_fallback"
                synth_tried_fallback=true
                : > "$SYNTHESIS_OUT"
                continue
            fi
            # No usable fallback: stop now rather than spending the rest of the ladder
            # on a cap that cannot lift, and fail with the CAUSE named.
            write_runner_status "failed"
            echo "Synthesis model '$SYNTHESIS_MODEL' is capped and no fallback is available: $synth_cap" >&2
            echo "Re-run with --synthesis-model <other-model> to steer around it." >&2
            exit 1
        fi
    fi
    if (( synth_attempt < ${SYNTHESIS_RETRIES:-3} )); then
        printf '[mpr] synthesis cloud attempt %d/%s failed (rc=%d); retrying in %ds\n' \
            "$synth_attempt" "${SYNTHESIS_RETRIES:-3}" "$synth_rc" "$(( synth_attempt * 15 ))" >>"$SYNTHESIS_ERR"
        sleep "$(( synth_attempt * 15 ))"
    fi
done
if [[ "$synthesis_ok" != "true" ]]; then
    write_runner_status "failed"
    echo "Synthesis pass failed after ${SYNTHESIS_RETRIES:-3} attempts. See $SYNTHESIS_ERR" >&2
    exit 1
fi

if [[ ! -s "$SYNTHESIS_OUT" ]]; then
    write_runner_status "failed"
    echo "Synthesis produced no output. See $SYNTHESIS_ERR" >&2
    exit 1
fi

# ---------------- parse synthesis output ----------------

# Hardened against a capture-boundary timestamp prefix ("[14:04:08] ## Category")
# in the parser as well as at the capture boundary. sanitize_capture_output()
# already strips the artifact from line 1 of every captured file, which is where
# it actually lands; _strip() here is defense in depth and, more importantly,
# keeps this copy IDENTICAL to run-pr.sh's. gm-j3zn6 found three divergent copies
# of extract_section in this pack with only run-pr.sh's hardened — the drift is
# what let the intake path stay broken after gm-mq5in fixed synthesis. Keep this
# body byte-identical to run-pr.sh's and tests/test-synthesis-parse.sh's.
extract_section() {
    local file="$1"
    local heading="$2"
    awk -v heading="$heading" '
        function _strip(s) { sub(/^\[[0-9:]+\][[:space:]]*/, "", s); return s }
        _strip($0) == heading { in_section=1; next }
        _strip($0) ~ /^## / && in_section { exit }
        in_section { print }
    ' "$file"
}

extract_single_line() {
    local file="$1"
    local heading="$2"
    # sed-based trim (NOT xargs — xargs treats single quotes specially and
    # breaks on text like "can't" or GDScript "'string'" content).
    extract_section "$file" "$heading" | sed '/^[[:space:]]*$/d' | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# extract_flag_reason FILE HEADING — the REASON half of a "flag + reason"
# section (ga-j8x86i). Use this for every section the prompt specifies as
# "one of: no | yes / If yes, add one line naming the ..." — today
# `## Ambiguous` and `## Escalation Topic`.
#
# Synthesis writes the reason in either of two forms, and BOTH are legal
# because every flag parser here matches a LEADING yes (`yes[^a-z]*`)
# precisely so an inline rationale is tolerated:
#
#     ## Ambiguous                      ## Ambiguous
#     yes                               yes — bundled unrelated concerns
#     bundled unrelated concerns
#     ^ two-line form                   ^ inline form
#
# So the reason parser has to tolerate it too. Reading "everything after line
# 1" alone is correct for the two-line form and silently discards the ENTIRE
# reason for the inline form. That asymmetry is the ga-j8x86i defect: four
# operator holds (#3885 #4063 #4690 #4736) rendered as the content-free
# boilerplate "scope/intent mismatch flagged by synthesis" while synthesis had
# in fact written a specific, well-argued line — #3885's was verbatim the
# design call the operator independently judged a legitimate hold. The holds
# were never spurious; the reasons were dropped at parse.
#
# NB this is exactly the bug gm-j3zn6 fixed for `## Escalation Topic` alone,
# ten lines below the identical `## Ambiguous` parse it left untouched. Both
# call this now so the two cannot drift apart again.
#
# Emits the inline remainder and any continuation lines, space-joined; empty
# when the section carries a bare flag and nothing else.
extract_flag_reason() {
    local file="$1"
    local heading="$2"
    local body first inline rest
    # extract_section strips a [HH:MM:SS] prefix when MATCHING a heading but
    # prints body lines verbatim, so a timestamped transcript (the intake path
    # — see the byte-identical note above) would otherwise carry the log prefix
    # into the reason text and out to the operator notice. Strip it here, on
    # the same pattern _strip uses.
    body="$(extract_section "$file" "$heading" \
        | sed -E 's/^\[[0-9:]+\][[:space:]]*//' | sed '/^[[:space:]]*$/d')"
    [[ -n "$body" ]] || return 0
    # Line 1 is the flag; keep whatever follows the flag token + separator.
    first="$(printf '%s\n' "$body" | head -n 1)"
    inline="$(printf '%s' "$first" \
        | sed -E 's/^[[:space:]]*([Yy][Ee][Ss]|[Nn][Oo])//' \
        | sed -E 's/^[[:space:]]*(:|,|–|—|-)?[[:space:]]*//' \
        | sed -e 's/[[:space:]]*$//')"
    rest="$(printf '%s\n' "$body" | tail -n +2 \
        | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | paste -sd' ' -)"
    # Both can be populated ("yes — short headline" + elaboration lines).
    if [[ -n "$inline" && -n "$rest" ]]; then
        printf '%s %s' "$inline" "$rest"
    else
        printf '%s' "${inline}${rest}"
    fi
}

valid_category() {
    case "$1" in
        auto-merge|fix-merge|cherry-pick|request-changes|close-superseded) return 0 ;;
        *) return 1 ;;
    esac
}

valid_confidence() {
    case "$1" in
        high|medium|low) return 0 ;;
        *) return 1 ;;
    esac
}

# gm-mq5in: strip the capture-boundary timestamp prefix from synthesis line 1
# before parsing. The implementation is sanitize_capture_output(), defined once
# near the intake capture boundary — see its comment for the full rationale.
# gm-j3zn6 made it shared so BOTH capture boundaries (intake and synthesis) are
# sanitized by the same code instead of only this one.
sanitize_capture_output "$SYNTHESIS_OUT"

CATEGORY="$(extract_single_line "$SYNTHESIS_OUT" "## Category")"
CONFIDENCE="$(extract_single_line "$SYNTHESIS_OUT" "## Confidence")"
DEPENDENCIES_SECTION="$(extract_section "$SYNTHESIS_OUT" "## Dependencies")"
DISAGREEMENT_NOTES="$(extract_section "$SYNTHESIS_OUT" "## Disagreement Notes")"
TOP_FINDINGS="$(extract_section "$SYNTHESIS_OUT" "## Top Findings")"
TEST_COVERAGE="$(extract_section "$SYNTHESIS_OUT" "## Test Coverage")"
FIX_PLAN="$(extract_section "$SYNTHESIS_OUT" "## Fix Plan")"
CONTRIBUTOR_DRAFT="$(extract_section "$SYNTHESIS_OUT" "## Contributor Draft")"

# Ambiguous-intent self-flag (gm-rah973). Orthogonal to ## Category: synthesis
# still picks a best-guess category, but a `yes` here marks the PR as a genuine
# disposition judgement call that run-pr.sh escalates to mayor instead of
# acting on. First non-blank line is the yes/no flag; any following lines are
# the one-line reason. Absent section (older prompt) parses as `no` → no-op.
AMBIGUOUS_FLAG="$(extract_single_line "$SYNTHESIS_OUT" "## Ambiguous")"
# ga-j8x86i: reason may be inline on the flag line ("yes — bundles ...") or on
# the lines below it; extract_flag_reason handles both. Reading only the lines
# below dropped the reason for every inline-form hold and rendered the notice
# as boilerplate.
AMBIGUITY_LINE="$(extract_flag_reason "$SYNTHESIS_OUT" "## Ambiguous")"
# A `yes` with no recoverable text is a real parse gap, not an absence of
# ambiguity — name it rather than emit "" for ambiguity-lib.sh to render as the
# generic "scope/intent mismatch flagged by synthesis". Mirrors the escalation
# topic gap string below; fail-toward-hold (gm-ehl3j Defect 1: do not collapse
# "flagged, reason unreadable" into "not flagged").
amb_flag_lc="$(printf '%s' "$AMBIGUOUS_FLAG" | tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
if [[ "$amb_flag_lc" == yes || "$amb_flag_lc" == yes[^a-z]* ]] && [[ -z "$AMBIGUITY_LINE" ]]; then
    AMBIGUITY_LINE="(synthesis raised the ambiguity flag but supplied no reason text — mpr parse gap, see synthesis-output.md)"
fi

# Escalation-topic self-flag (gm-5d2m3 ensemble/semantic layer). Orthogonal to
# ## Category: a `yes` marks an architectural/escalation topic (e.g. functionality
# only for a 3rd-party pack — what the deterministic arch-surfaces detector can't
# see) that run-pr.sh's arch-significance gate HARD-HOLDS regardless of category.
# First non-blank line is yes/no; following lines are the reason. Absent section
# (older prompt) parses as no -> escalation_topic_flag=false -> safe no-op.
ESCALATION_FLAG_RAW="$(extract_single_line "$SYNTHESIS_OUT" "## Escalation Topic")"
# ga-j8x86i: was a bespoke copy of the ambiguity parse plus a local inline
# recovery (gm-j3zn6). Both now share extract_flag_reason, which recovers the
# inline form up front, so the two cannot drift apart again.
ESCALATION_REASON="$(extract_flag_reason "$SYNTHESIS_OUT" "## Escalation Topic")"
# Match a LEADING "yes" (tolerate an inline reason: "yes: 3rd-party-pack-only",
# "yes — new gc.* contract") — mirrors ambiguity-lib.sh's flag handling. Anything
# else (no / none / empty) -> false. Fail-toward-hold on the inline-reason form.
esc_flag_lc="$(printf '%s' "$ESCALATION_FLAG_RAW" | tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
ESCALATION_TOPIC_FLAG=false
if [[ "$esc_flag_lc" == yes || "$esc_flag_lc" == yes[^a-z]* ]]; then
    ESCALATION_TOPIC_FLAG=true
fi

# gm-j3zn6: raising the flag while reporting no topic is the same failure shape
# as rendering an unparsed category as "n/a" — the operator is told something was
# found but not what. Observed on #4658: escalation_topic_flag=true with
# escalation_topic="", so the soft-FYI mail read literally "Synthesis flagged: .".
# The inline-form recovery that used to live here now happens in
# extract_flag_reason (ga-j8x86i); what remains is the genuine-gap case — name
# it rather than emit "" for a consumer to render as nothing.
if [[ "$ESCALATION_TOPIC_FLAG" == "true" && -z "$ESCALATION_REASON" ]]; then
    ESCALATION_REASON="(synthesis raised the escalation flag but supplied no topic text — mpr parse gap, see synthesis-output.md)"
fi

# Critical-path-change self-judgement (gm-21ld6). Orthogonal to ## Category: when
# the arch-surfaces M4 (role=scope) detector flags a high-blast-radius core path,
# the arch-hold gate reads THIS to decide fundamental (HOLD) vs behavior-preserving
# (AUTO-LAND). We normalize to the leading canonical token so a trailing rationale
# ("behavior-preserving — refactor only") still matches. Anything unrecognized —
# OR an absent section (older prompt) — collapses to "" so the gate defaults to
# fundamental (fail-toward-hold: to auto-land a critical-path change the ensemble
# must AFFIRMATIVELY call it behavior-preserving).
CRITICAL_PATH_CHANGE_RAW="$(extract_single_line "$SYNTHESIS_OUT" "## Critical Path Change")"
cpc_lc="$(printf '%s' "$CRITICAL_PATH_CHANGE_RAW" | tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
case "$cpc_lc" in
    behavior-preserving*) CRITICAL_PATH_CHANGE="behavior-preserving" ;;
    fundamental*)         CRITICAL_PATH_CHANGE="fundamental" ;;
    n/a*|na|none)         CRITICAL_PATH_CHANGE="n/a" ;;
    *)                    CRITICAL_PATH_CHANGE="" ;;
esac

# gm-z7bfq: WHY the answer is missing, recorded separately from the answer.
#
# The lesson of gm-ehl3j Defect 1 was that collapsing distinct states into one
# string hides bugs for weeks, and "" was doing it again: a synthesis that ran and
# dropped the section, a synthesis that answered in a spelling we don't match, a
# stack member whose prompt never asked, and a pre-ensemble yield that had no
# ensemble were all indistinguishable in the artifact. Diagnosing which of those
# the `absent` bucket actually was cost a full re-derivation over all 2558 runs on
# disk. This field makes the next one a jq one-liner.
#
#   ok              a canonical value parsed.
#   unparsed        the heading IS present but its value matched none of the three
#                   patterns. THE GENUINE PRODUCER DEFECT this bead hunted — and,
#                   as of 2026-08-03, never once observed. If this value starts
#                   appearing, the case block above needs the real-world spelling
#                   in `_raw`, and that is a one-line fix.
#   missing-section synthesis ran but emitted no such heading at all.
#
# Only ever written on the full-synthesis path, so its ABSENCE from a decision
# file is itself informative: that run never reached synthesis (a stack member's
# intake-only stub, or a pre-ensemble terminal yield). Purely diagnostic — no gate
# reads it, deliberately, so it cannot change a disposition.
if [[ -n "$CRITICAL_PATH_CHANGE" ]]; then
    CRITICAL_PATH_CHANGE_PARSE="ok"
elif grep -qE '^[[:space:]]*## Critical Path Change[[:space:]]*$' "$SYNTHESIS_OUT" 2>/dev/null; then
    CRITICAL_PATH_CHANGE_PARSE="unparsed"
    echo "[review-pr] gm-z7bfq: '## Critical Path Change' is present but its value '${CRITICAL_PATH_CHANGE_RAW}' matches none of behavior-preserving/fundamental/n-a — recording critical_path_change_parse=unparsed. This is a PRODUCER defect, not a missing section; widen the case block in review-pr.sh to accept this spelling." >&2
else
    CRITICAL_PATH_CHANGE_PARSE="missing-section"
fi

# Test-evidence readback (ga-4twfqq). PURELY DIAGNOSTIC — no gate reads it, and
# it can never change a disposition. `pr_state.test_evidence` above is the
# deterministic answer; this records what the SYNTHESIS said when asked to copy
# it, which is the only way to find out whether the prompt change landed.
#
# The failure this makes visible is silent non-adoption: a prompt section that
# every model quietly skips looks exactly like a prompt section that works, and
# on a signal designed to fire rarely, nobody would notice for months. A
# `disagrees` or `missing-section` rate is a jq one-liner over the runs on disk.
#
#   ok              synthesis echoed the state and it matches ground truth.
#   disagrees       synthesis named a DIFFERENT state than the deterministic one
#                   — it re-derived instead of copying, which the prompt forbids.
#   unparsed        the heading is present but named no recognizable state.
#   missing-section synthesis ran and emitted no such heading at all.
TEST_EVIDENCE_ECHO_RAW="$(extract_single_line "$SYNTHESIS_OUT" "## Test Evidence")"
te_lc="$(printf '%s' "$TEST_EVIDENCE_ECHO_RAW" | tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
case "$te_lc" in
    passed*)                 TEST_EVIDENCE_ECHO="passed" ;;
    failing*)                TEST_EVIDENCE_ECHO="failing" ;;
    pending*)                TEST_EVIDENCE_ECHO="pending" ;;
    not-run-opt-in*)         TEST_EVIDENCE_ECHO="not-run-opt-in" ;;
    not-run-not-applicable*) TEST_EVIDENCE_ECHO="not-run-not-applicable" ;;
    not-run-absent*)         TEST_EVIDENCE_ECHO="not-run-absent" ;;
    none*)                   TEST_EVIDENCE_ECHO="none" ;;
    undeclared*)             TEST_EVIDENCE_ECHO="undeclared" ;;
    *)                       TEST_EVIDENCE_ECHO="" ;;
esac

if [[ -n "$TEST_EVIDENCE_ECHO" && "$TEST_EVIDENCE_ECHO" == "$TEST_EVIDENCE" ]]; then
    TEST_EVIDENCE_ECHO_PARSE="ok"
elif [[ -n "$TEST_EVIDENCE_ECHO" ]]; then
    TEST_EVIDENCE_ECHO_PARSE="disagrees"
    echo "[review-pr] ga-4twfqq: synthesis reported test evidence '$TEST_EVIDENCE_ECHO' but ground truth is '$TEST_EVIDENCE' — it re-derived instead of copying. Diagnostic only; pr_state.test_evidence remains authoritative." >&2
elif grep -qE '^[[:space:]]*## Test Evidence[[:space:]]*$' "$SYNTHESIS_OUT" 2>/dev/null; then
    TEST_EVIDENCE_ECHO_PARSE="unparsed"
else
    TEST_EVIDENCE_ECHO_PARSE="missing-section"
fi

# Parse dependencies: extract the first PR number from each list-marker line
# (`- #NNN` or `* #NNN`). Skip the section entirely if empty or literally "none".
DEPENDS_ON_JSON="[]"
if [[ -n "$(printf '%s\n' "$DEPENDENCIES_SECTION" | sed '/^[[:space:]]*$/d')" ]]; then
    # tr -d strips all whitespace (safer than xargs which interprets quotes).
    deps_lower="$(printf '%s' "$DEPENDENCIES_SECTION" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    if [[ "$deps_lower" != "none" ]]; then
        DEPS_NUMS="$(printf '%s\n' "$DEPENDENCIES_SECTION" | awk '
            /^[[:space:]]*[-*][[:space:]]+#[0-9]+/ {
                if (match($0, /#[0-9]+/) > 0) print substr($0, RSTART + 1, RLENGTH - 1)
            }' | sort -un | paste -sd ',')"
        if [[ -n "$DEPS_NUMS" ]]; then
            DEPENDS_ON_JSON="[$(echo "$DEPS_NUMS" | sed 's/,/, /g')]"
        fi
    fi
fi

if ! valid_category "$CATEGORY"; then
    echo "synthesis returned invalid category: '$CATEGORY'" >&2
    echo "raw synthesis output:" >&2
    cat "$SYNTHESIS_OUT" >&2
    write_runner_status "failed"
    exit 1
fi
if ! valid_confidence "$CONFIDENCE"; then
    # don't fail on confidence parsing — default to medium and continue
    CONFIDENCE="medium"
fi

# ---------------- deterministic guards: CodeQL + docs-render post-synthesis veto ----------------
#
# Both gates now live in scripts/post-synthesis-veto-lib.sh (gm-moc1cj),
# sourced near the top of this file, as mpr_codeql_veto / mpr_docs_render_veto.
# Moved out of this file so stack-review.sh's per-member patch loop can call
# the SAME two functions against a stack member's own precheck artifacts —
# the stack-aware review path used to skip both vetoes structurally, because
# it exits via the GC_MPR_INTAKE_ONLY=1 short-circuit long before this point
# in the file. Full rationale for scope defaults, record-vs-flip, and the
# net-new/in-scope distinction (beads ga-nlpq9q, gm-k79i1u, gm-vqxs0m,
# gm-5r46go, gm-jqhba5, gm-mk95b, gm-xhc25) lives as comments on those two
# functions, not duplicated here.
SYNTHESIS_CATEGORY_RAW="$CATEGORY"
mpr_codeql_veto "$RUN_DIR" "$CATEGORY"
mpr_docs_render_veto "$RUN_DIR" "$CATEGORY"

HAS_FIX_PLAN="false"
if [[ "$CATEGORY" == "fix-merge" || "$CATEGORY" == "cherry-pick" ]]; then
    # require a real fix plan for these categories
    if [[ -n "$(printf '%s\n' "$FIX_PLAN" | sed '/^[[:space:]]*$/d')" \
          && "$(printf '%s' "$FIX_PLAN" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" != "none" ]]; then
        HAS_FIX_PLAN="true"
    fi
    if [[ "$HAS_FIX_PLAN" != "true" ]]; then
        echo "synthesis chose $CATEGORY but did not provide a fix plan" >&2
        write_runner_status "failed"
        exit 1
    fi
fi

# Write the fix plan (or "none") to its own file for the fix executor.
if [[ "$HAS_FIX_PLAN" == "true" ]]; then
    printf '%s\n' "$FIX_PLAN" > "$RUN_DIR/fix-plan.md"
else
    : > "$RUN_DIR/fix-plan.md"
fi

# ---------------- coverage report (reviewer presence) ----------------

ensemble_coverage_note() {
    # Always emit reviewer/synthesis coverage so contributors can see exactly
    # who weighed in. Failed reviewers are flagged inline so degradation is
    # visible even when synthesis still produces a confident decision.
    line() {
        local name="$1" status="$2" model="$3"
        if [[ "$status" == "completed" ]]; then
            if [[ -n "$model" ]]; then
                printf '%s (%s) — ok' "$name" "$model"
            else
                printf '%s — ok' "$name"
            fi
        else
            printf '%s — **%s**' "$name" "$status"
        fi
    }
    local qwen_line claude_line codex_line
    qwen_line="$(line "Qwen" "$QWEN_STATUS" "local")"
    claude_line="$(line "Claude" "$CLAUDE_STATUS" "$CLAUDE_MODEL")"
    codex_line="$(line "Codex" "$CODEX_STATUS" "$CODEX_MODEL")"
    printf '\n\n---\n**Reviewers**: %s · %s · %s\n**Synthesis**: %s\n' \
        "$qwen_line" "$claude_line" "$codex_line" "$SYNTHESIS_MODEL"
}

# ---------------- ambiguous-intent signals (gm-rah973) ----------------
#
# Pull each intake reviewer's own ## Category (a failed reviewer's file is
# empty → parses to "" → dropped), then let ambiguity-lib decide whether this
# PR's disposition is a genuine judgement call for the operator rather than a
# clean 5-class verdict. Recorded as `.ambiguity`; run-pr.sh reads
# `.ambiguity.escalate` and, if true, escalates to mayor instead of acting.
# gm-j3zn6: "" is the FAILED-REVIEWER sentinel here, so a reviewer that RAN and
# whose ## Category merely failed to parse was misfiled as one that never ran:
# dropped from the consensus AND the M4 scope gate with no trace, then rendered
# to the operator as "n/a" — which reads as a reviewer opinion rather than as
# our own parse failure. Observed 16 times across 11 PRs, all claude, clustered
# in rate-limit windows. Dropping an unusable category is still correct; doing it
# SILENTLY and mislabelling it is not. Classify the two apart, say so loudly, and
# carry the distinction through to what we tell the operator.
#
# Sets <cat_var> to the category ("" when there is none to use) and <parse_var>
# to one of: ok | reviewer-failed | unparseable | invalid. Called directly, not
# via $( ), because printf -v cannot escape a command substitution's subshell.
classify_intake_category() {
    local file="$1" reviewer_status="$2" label="$3" cat_var="$4" parse_var="$5"
    local cat=""

    if [[ "$reviewer_status" != "completed" ]]; then
        printf -v "$cat_var" '%s' ""
        printf -v "$parse_var" '%s' "reviewer-failed"
        return 0
    fi

    [[ -s "$file" ]] && cat="$(extract_single_line "$file" "## Category")"

    if [[ -z "$cat" ]]; then
        printf -v "$cat_var" '%s' ""
        printf -v "$parse_var" '%s' "unparseable"
        echo "[review-pr] gm-j3zn6: ${label} intake COMPLETED but its '## Category' did not parse." \
             "Excluded from the ambiguity consensus and the M4 scope gate, and NOT counted as an" \
             "opinion. This is a parse failure on our side, not a reviewer verdict. See ${file}" >&2
        return 0
    fi

    if ! valid_category "$cat"; then
        printf -v "$cat_var" '%s' ""
        printf -v "$parse_var" '%s' "invalid"
        echo "[review-pr] gm-j3zn6: ${label} intake produced an unrecognized '## Category'" \
             "('${cat}'). Excluded from the ambiguity consensus and the M4 scope gate, and NOT" \
             "counted as an opinion. See ${file}" >&2
        return 0
    fi

    printf -v "$cat_var" '%s' "$cat"
    printf -v "$parse_var" '%s' "ok"
}

AMB_CAT_QWEN=""; AMB_PARSE_QWEN=""
AMB_CAT_CLAUDE=""; AMB_PARSE_CLAUDE=""
AMB_CAT_CODEX=""; AMB_PARSE_CODEX=""
classify_intake_category "$QWEN_OUT"   "$QWEN_STATUS"   "Qwen"   AMB_CAT_QWEN   AMB_PARSE_QWEN
classify_intake_category "$CLAUDE_OUT" "$CLAUDE_STATUS" "Claude" AMB_CAT_CLAUDE AMB_PARSE_CLAUDE
classify_intake_category "$CODEX_OUT"  "$CODEX_STATUS"  "Codex"  AMB_CAT_CODEX  AMB_PARSE_CODEX

# Reviewer ship/no-ship verdicts for the arch-hold M4 SCOPE gate (gm-21ld6). The
# three intake categories (empties from a failed reviewer dropped) — recorded so
# the gate can detect a ship-line CONFLICT on a critical-path PR: ≥1 *-merge
# (auto-merge|fix-merge|cherry-pick = ship) AND ≥1 request-changes (don't ship).
# auto-merge vs fix-merge is NOT a conflict (fix-merge only asks "is the fixup
# needed", which mpr resolves mechanically), so it must not trip the gate.
REVIEWER_CATEGORIES_JSON="$(printf '%s\n%s\n%s\n' "$AMB_CAT_QWEN" "$AMB_CAT_CLAUDE" "$AMB_CAT_CODEX" \
    | jq -R . | jq -s '[.[] | select(. != "")]' 2>/dev/null || echo '[]')"

# gm-j3zn6: WHY each reviewer is or isn't in the list above, so consumers can
# tell "this reviewer never ran" (reviewer-failed) from "this reviewer ran and we
# failed to parse it" (unparseable/invalid). Both drop out of the tally, but only
# the first is legitimately reportable as an absent opinion — the others are our
# bug and must be surfaced as such instead of being rendered "n/a".
REVIEWER_PARSE_STATUS_JSON="$(jq -n \
    --arg qwen "$AMB_PARSE_QWEN" \
    --arg claude "$AMB_PARSE_CLAUDE" \
    --arg codex "$AMB_PARSE_CODEX" \
    '{qwen: $qwen, claude: $claude, codex: $codex}' 2>/dev/null \
    || echo '{"qwen":"","claude":"","codex":""}')"
ambiguity_signals_json \
    "$AMBIGUOUS_FLAG" "$AMBIGUITY_LINE" "$CONFIDENCE" \
    "$AMB_CAT_QWEN" "$AMB_CAT_CLAUDE" "$AMB_CAT_CODEX" \
    > "$RUN_DIR/ambiguity.json" \
    || printf '%s\n' '{"enabled":false,"escalate":false,"reason":"","triggers":[]}' > "$RUN_DIR/ambiguity.json"

# ---------------- decision JSON ----------------

AUTHOR_LOGIN="$(jq -r '.author.login // empty' "$RUN_DIR/metadata.json")"

jq -n \
  --arg version "2" \
  --arg category "$CATEGORY" \
  --arg synthesis_category "$SYNTHESIS_CATEGORY_RAW" \
  --arg confidence "$CONFIDENCE" \
  --slurpfile ambiguity "$RUN_DIR/ambiguity.json" \
  --arg repo "$REPO_FULL" \
  --argjson pr_number "$PR_NUMBER" \
  --arg author_login "$AUTHOR_LOGIN" \
  --arg qwen_status "$QWEN_STATUS" \
  --arg claude_status "$CLAUDE_STATUS" \
  --arg codex_status "$CODEX_STATUS" \
  --arg codex_model "$CODEX_MODEL" \
  --arg claude_model "$CLAUDE_MODEL" \
  --arg synthesis_model "$SYNTHESIS_MODEL" \
  --arg ensemble_state "$ENSEMBLE_STATE" \
  --arg has_fix_plan "$HAS_FIX_PLAN" \
  --arg mergeable "$MERGEABLE" \
  --arg is_draft "$IS_DRAFT" \
  --arg ci_status "$CI_STATUS" \
  --arg ci_settled "$CI_SETTLED" \
  --arg test_evidence "$TEST_EVIDENCE" \
  --arg mac_test_evidence "$MAC_TEST_EVIDENCE" \
  --arg codeql_veto "$CODEQL_VETO_APPLIED" \
  --arg codeql_veto_reason "$CODEQL_VETO_REASON" \
  --arg codeql_veto_scope "$CODEQL_VETO_SCOPE" \
  --arg docs_render_veto "$DOCS_RENDER_VETO_APPLIED" \
  --arg docs_render_veto_reason "$DOCS_RENDER_VETO_REASON" \
  --arg escalation_topic_flag "$ESCALATION_TOPIC_FLAG" \
  --arg escalation_topic "$ESCALATION_REASON" \
  --arg critical_path_change "$CRITICAL_PATH_CHANGE" \
  --arg critical_path_change_parse "$CRITICAL_PATH_CHANGE_PARSE" \
  --arg test_evidence_echo "$TEST_EVIDENCE_ECHO" \
  --arg test_evidence_echo_parse "$TEST_EVIDENCE_ECHO_PARSE" \
  --arg critical_path_change_raw "$CRITICAL_PATH_CHANGE_RAW" \
  --argjson reviewer_categories "$REVIEWER_CATEGORIES_JSON" \
  --argjson reviewer_parse_status "$REVIEWER_PARSE_STATUS_JSON" \
  --argjson depends_on "$DEPENDS_ON_JSON" \
  --slurpfile policy "$RUN_DIR/repo-policy.json" \
  --slurpfile codeql "$RUN_DIR/codeql-alerts.json" \
  --slurpfile docs_render "$RUN_DIR/docs-render.json" \
  --slurpfile out_of_diff "$RUN_DIR/out-of-diff.json" \
  '{
     version: ($version | tonumber),
     status: "completed",
     category: $category,
     synthesis_category: $synthesis_category,
     confidence: $confidence,
     repo: $repo,
     pr_number: $pr_number,
     author_login: $author_login,
     models: {
       qwen: {status: $qwen_status},
       claude: {status: $claude_status, model: $claude_model},
       codex: {status: $codex_status, model: $codex_model},
       synthesis: {model: $synthesis_model}
     },
     ensemble_state: $ensemble_state,
     has_fix_plan: ($has_fix_plan == "true"),
     pr_state: {
       mergeable: $mergeable,
       is_draft: ($is_draft == "true"),
       ci_status: $ci_status,
       ci_settled: ($ci_settled == "true"),
       test_evidence: $test_evidence,
       mac_test_evidence: $mac_test_evidence
     },
     codeql: {
       precheck: $codeql[0],
       veto_applied: ($codeql_veto == "true"),
       veto_reason: $codeql_veto_reason,
       veto_scope: $codeql_veto_scope
     },
     docs_render: {
       precheck: $docs_render[0],
       veto_applied: ($docs_render_veto == "true"),
       veto_reason: $docs_render_veto_reason
     },
     ambiguity: $ambiguity[0],
     escalation_topic_flag: ($escalation_topic_flag == "true"),
     escalation_topic: $escalation_topic,
     critical_path_change: $critical_path_change,
     critical_path_change_parse: $critical_path_change_parse,
     test_evidence_echo: $test_evidence_echo,
     test_evidence_echo_parse: $test_evidence_echo_parse,
     critical_path_change_raw: $critical_path_change_raw,
     reviewer_categories: $reviewer_categories,
     reviewer_parse_status: $reviewer_parse_status,
     out_of_diff: $out_of_diff[0],
     depends_on: $depends_on,
     repo_policy: $policy[0]
   }' > "$RUN_DIR/review-decision.json"

# ---------------- review-summary.md ----------------

{
    echo "# Review Summary"
    echo
    echo "- Decision: \`$CATEGORY\`"
    echo "- Confidence: \`$CONFIDENCE\`"
    echo "- Ensemble: $ENSEMBLE_STATE (qwen=$QWEN_STATUS, claude=$CLAUDE_STATUS, codex=$CODEX_STATUS)"
    echo "- Author: ${AUTHOR_LOGIN:-unknown}"
    echo "- Repo: \`$REPO_FULL\`  PR: #$PR_NUMBER"
    echo
    echo "## Top Findings"
    printf '%s\n' "$TOP_FINDINGS"
    echo
    echo "## Test Coverage"
    printf '%s\n' "$TEST_COVERAGE"
    echo
    if [[ "$HAS_FIX_PLAN" == "true" ]]; then
        echo "## Fix Plan"
        printf '%s\n' "$FIX_PLAN"
        echo
    fi
    if [[ -n "$(printf '%s\n' "$DISAGREEMENT_NOTES" | sed '/^[[:space:]]*$/d')" \
          && "$(printf '%s' "$DISAGREEMENT_NOTES" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" != "none" ]]; then
        echo "## Disagreement Notes"
        printf '%s\n' "$DISAGREEMENT_NOTES"
        echo
    fi
} > "$RUN_DIR/review-summary.md"

# ---------------- contributor draft / gh review body ----------------

if [[ -z "$(printf '%s\n' "$CONTRIBUTOR_DRAFT" | sed '/^[[:space:]]*$/d')" ]]; then
    # Defensive fallback: synthesis should always produce one.
    CONTRIBUTOR_DRAFT="Thanks${AUTHOR_LOGIN:+ @$AUTHOR_LOGIN} for the work on this PR. Synthesis was unable to compose a tailored response — please review the artifacts under \`$RUN_DIR\` before publishing."
fi

# Ensure the body opens with @author when we have one.
prepend_handle_if_missing() {
    local handle="$1"
    local body="$2"
    if [[ -n "$handle" ]] && ! grep -Fq "@$handle" <<<"$(head -n 3 <<<"$body")"; then
        printf '@%s\n\n%s' "$handle" "$body"
    else
        printf '%s' "$body"
    fi
}

CONTRIBUTOR_DRAFT_WITH_HANDLE="$(prepend_handle_if_missing "$AUTHOR_LOGIN" "$CONTRIBUTOR_DRAFT")"

printf '%s\n' "$CONTRIBUTOR_DRAFT_WITH_HANDLE" > "$RUN_DIR/contributor-draft.md"

{
    printf '%s\n' "$CONTRIBUTOR_DRAFT_WITH_HANDLE"
    ensemble_coverage_note
} > "$RUN_DIR/gh-review-body.md"

# ---------------- publish instructions (human-readable) ----------------

cat > "$RUN_DIR/publish-instructions.md" <<EOF
Final decision: \`$CATEGORY\`

To publish this decision back to GitHub:

  gc maintainer-pr-review publish-review --run-dir "$RUN_DIR" --category $CATEGORY

For close-superseded, also pass:

  --superseded-by <pr-or-commit>

For categories that may auto-merge (auto-merge, fix-merge), the publish step
checks the repo policy and either merges or stops at the human-merge stopgap.
EOF

write_runner_status "completed"
ln -sfn "$STAMP" "$(dirname "$RUN_DIR")/latest"
echo "$RUN_DIR"
