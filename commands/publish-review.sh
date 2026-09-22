#!/usr/bin/env bash
#
# publish-review.sh — apply a decision back to GitHub.
#
# Honors the per-repo policy:
#   - labels_enabled: whether to add/remove status/* labels
#   - auto_merge_enabled: whether to merge approved PRs
#   - human_merge_stopgap: if true, approve + ready-to-merge label, stop short
#
# Categories:
#   auto-merge       → approve + (maybe) merge
#   fix-merge        → approve + (maybe) merge (executor already pushed the fix)
#   cherry-pick      → approve + (maybe) merge (V1: treated as fix-merge variant)
#   request-changes  → request changes
#   close-superseded → comment + close (requires --superseded-by)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Landed-commit authorship preservation (gm-b2hf31 phase 3b).
# shellcheck source=../scripts/authorship-check.sh
source "$PACK_DIR/scripts/authorship-check.sh"
source "$PACK_DIR/scripts/do-not-merge-lib.sh"
# ci-gate-lib.sh is sourced for is_our_own_pr alone, which deploy-gate-lib.sh
# calls (ga-6z76y6.2). It defines functions plus four `: "${CI_*:=...}"`
# defaults and nothing else at source time, and none of its 17 function names
# collide with this file's — so pulling it in is inert for every path that does
# not call into it. Order matters only in that both must be present before the
# clearance computation below.
# shellcheck source=../scripts/ci-gate-lib.sh
source "$PACK_DIR/scripts/ci-gate-lib.sh"
# shellcheck source=../scripts/deploy-gate-lib.sh
source "$PACK_DIR/scripts/deploy-gate-lib.sh"
# The close-without-merge signal (ga-hg59ct) — see the close-superseded arm.
# shellcheck source=../scripts/close-disposition-lib.sh
source "$PACK_DIR/scripts/close-disposition-lib.sh"
# Outstanding-fixup marker (gm-qgc5yg) — see the mpr_fixup_pending_* call
# near the end of this script.
# shellcheck source=../scripts/hold-notice-lib.sh
source "$PACK_DIR/scripts/hold-notice-lib.sh"

usage() {
    cat <<'EOF'
Usage:
  gc maintainer-pr-review publish-review --run-dir <path> --category <category>
        [--body-file <path>]
        [--no-merge]
        [--superseded-by <pr-or-commit>]
        [--dry-run]
        [--allow-draft]

Categories: auto-merge | fix-merge | cherry-pick | request-changes | close-superseded

--allow-draft
    Post anyway if the PR is now a draft. By default publish-review refuses
    before posting anything (operator ruling 2026-09-12, gm-5o725f) -- this is
    the defense-in-depth copy of run-pr's draft gate, for a run-dir replayed
    directly (bypassing run-pr) or a contributor who drafted the PR mid-ensemble,
    after run-pr's own check already passed. Operator/mayor only.
EOF
}

RUN_DIR=""
CATEGORY=""
BODY_FILE=""
DRY_RUN="false"
NO_MERGE="false"
SUPERSEDED_BY=""
ALLOW_DRAFT="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --run-dir) RUN_DIR="${2:-}"; shift 2 ;;
        --category) CATEGORY="${2:-}"; shift 2 ;;
        --body-file) BODY_FILE="${2:-}"; shift 2 ;;
        --no-merge) NO_MERGE="true"; shift ;;
        --superseded-by) SUPERSEDED_BY="${2:-}"; shift 2 ;;
        --dry-run) DRY_RUN="true"; shift ;;
        --allow-draft) ALLOW_DRAFT="true"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[[ -n "$RUN_DIR" && -n "$CATEGORY" ]] || { usage >&2; exit 2; }
[[ -d "$RUN_DIR" ]] || { echo "run-dir does not exist: $RUN_DIR" >&2; exit 2; }
[[ -f "$RUN_DIR/metadata.json" ]] || { echo "missing metadata.json in $RUN_DIR" >&2; exit 2; }

case "$CATEGORY" in
    auto-merge|fix-merge|cherry-pick|request-changes|close-superseded) ;;
    skip-too-large) ;;
    *) echo "invalid category: $CATEGORY" >&2; exit 2 ;;
esac

# skip-too-large is a terminal no-review decision (diff beyond the 20k-line API
# ceiling — gm-ck1a6n). run-pr handles it directly via handle_skip_too_large and
# never calls publish-review for it; this branch only guards a manual
# `publish-review --category skip-too-large <run-dir>` so it cleanly no-ops
# instead of failing the body-file requirement below. Nothing is posted.
if [[ "$CATEGORY" == "skip-too-large" ]]; then
    echo "[publish-review] category=skip-too-large is a no-op (no GitHub publish); nothing to post for $RUN_DIR" >&2
    exit 0
fi

if [[ "$CATEGORY" == "close-superseded" && -z "$SUPERSEDED_BY" ]]; then
    echo "--superseded-by is required when --category close-superseded" >&2
    exit 2
fi

# ---------------- locate body ----------------

if [[ -z "$BODY_FILE" ]]; then
    BODY_FILE="$RUN_DIR/gh-review-body.md"
fi
[[ -f "$BODY_FILE" ]] || { echo "missing body file: $BODY_FILE" >&2; exit 2; }

# Temp-file hygiene (gm-a49jw). Every temp file this script mints lives inside
# one trap-covered directory, so a single `rm -rf` releases all of them no
# matter where we stop. Two measured reasons it is a directory and not a list of
# individually-trapped files:
#
#   1. This script runs under `set -e` and posts to GitHub with bare calls, so a
#      failing `gh` aborts mid-branch. A trap naming only the files that existed
#      when it was installed strands anything minted later — measured against the
#      previous code, `gh pr comment` returning nonzero in the close-superseded
#      branch left one file behind. Trapping the containing directory covers
#      files that do not exist yet.
#   2. Most of these paths are minted in `$(...)`, i.e. a subshell. A registry
#      array cannot work here at all: the append happens in the child and is lost
#      before the parent's trap ever reads it. (Tried it; every file leaked.) The
#      directory is created once in this shell, so what a subshell creates inside
#      it is still covered.
#
# Naming also matters: the bare `mktemp` these used produces /tmp/tmp.XXXXXXXXXX,
# unattributable once orphaned — exactly the property that made 841 such files on
# this host impossible to trace to a caller. Anything that escapes now says where
# it came from.
MPR_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mpr-publish-review.XXXXXX")"
mpr_tmpfile() { mktemp "$MPR_TMP_DIR/body.XXXXXX"; }

SANITIZED_BODY_FILE="$(mpr_tmpfile)"
FINAL_BODY_FILE="$(mpr_tmpfile)"
DELTA_BODY_FILE="$(mpr_tmpfile)"
cleanup() {
    rm -rf "$MPR_TMP_DIR"
}
trap cleanup EXIT

# Strip any leading drafting headers the model might have prepended.
awk '
    BEGIN { trimming = 1 }
    trimming && ($0 == "## Draft GitHub Review" || $0 == "## Draft Github Review" || $0 == "## Draft Contributor Response") { next }
    trimming && $0 == "" { next }
    { trimming = 0; print }
' "$BODY_FILE" > "$SANITIZED_BODY_FILE"

REPO_FULL="$(jq -r '.url | capture("github.com/(?<repo>[^/]+/[^/]+)/pull/(?<num>[0-9]+)").repo' "$RUN_DIR/metadata.json")"
PR_NUMBER="$(jq -r '.number' "$RUN_DIR/metadata.json")"
AUTHOR_LOGIN="$(jq -r '.author.login // empty' "$RUN_DIR/metadata.json")"

# Same default + env as run-pr.sh/review-pr.sh (every automated spawn shares
# cwd=CITY). Needed only for the outstanding-fixup marker near the end of
# this script.
ARTIFACT_ROOT="${ARTIFACT_ROOT:-.gc/maintainer-pr-review}"
OWNER="${REPO_FULL%%/*}"
REPO_NAME="${REPO_FULL#*/}"

# ---------------- draft gate (operator ruling 2026-09-12, gm-5o725f) ----------------
# Defense-in-depth copy of run-pr.sh's draft gate. Normally run-pr's own gate
# already refused before this script is ever invoked, but publish-review is
# independently callable (a run-dir replayed by hand, or the ensemble simply
# taking long enough that the contributor drafted the PR after run-pr's check
# passed but before this script posts) -- see scripts/repo-policy.py's own
# note naming "direct publish-review" as its own out-of-band entry point.
# "we should not be reviewing drafts in general" applies here too: refuse
# before the FIRST post (comment, review, or merge), not partway through.
if [[ "$ALLOW_DRAFT" != "true" ]]; then
    MPR_DRAFT_PROBE="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json isDraft --jq '.isDraft // false' 2>/dev/null || echo "false")"
    if [[ "$MPR_DRAFT_PROBE" == "true" ]]; then
        echo "[publish-review] $REPO_FULL#$PR_NUMBER is a draft; refusing to post (operator ruling 2026-09-12, gm-5o725f) -- nothing posted. Override (operator only): --allow-draft." >&2
        exit 14
    fi
fi

MERGEABLE="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json mergeable --jq '.mergeable')"

# Current PR head OID — anchors the delta-review marker (gm-h1g5y FIX #1). Prefer
# the metadata snapshot review-pr captured; fall back to a live fetch so a manual
# `publish-review` (no review-pr metadata) still gets a real head.
# Corrected below (gm-kaltk3) once FIX_COMMIT is known: for fix-merge/
# cherry-pick this run-start snapshot is superseded the moment mpr pushes its
# own fix, and every consumer of $HEAD_OID from here down needs the newer one.
HEAD_OID="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json" 2>/dev/null || true)"
if [[ -z "$HEAD_OID" ]]; then
    HEAD_OID="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null || true)"
fi

# ---------------- repo policy ----------------

POLICY_JSON="$(cat "$RUN_DIR/repo-policy.json" 2>/dev/null || python3 "$PACK_DIR/scripts/repo-policy.py" "$REPO_FULL")"
LABELS_ENABLED="$(jq -r '.labels_enabled' <<<"$POLICY_JSON")"
QUEUE_LABEL="$(jq -r '.queue_label // ""' <<<"$POLICY_JSON")"
REVIEWING_LABEL="$(jq -r '.reviewing_label // ""' <<<"$POLICY_JSON")"
BLOCKED_ON_REBASE_LABEL="$(jq -r '.blocked_on_rebase_label // ""' <<<"$POLICY_JSON")"
MERGE_QUEUED_LABEL="$(jq -r '.merge_queued_label // ""' <<<"$POLICY_JSON")"
READY_TO_MERGE_LABEL="$(jq -r '.ready_to_merge_label // ""' <<<"$POLICY_JSON")"
HUMAN_REVIEW_REQUIRED_LABEL="$(jq -r '.human_review_required_label // ""' <<<"$POLICY_JSON")"
# Deploy-gate clearance (ga-xykek3 / ga-6z76y6.2). Read here so the ambient
# inputs deploy_gate_clearance() expects are set before it is called; see
# scripts/deploy-gate-lib.sh for the contract. Enforcement defaults to false so
# a run dir carrying a repo-policy.json snapshot predating these keys behaves
# exactly as it did before.
# These two are read by deploy_gate_clearance() out of the ambient environment,
# the same zero-arg convention is_our_own_pr uses for REPO_FULL/PR_NUMBER/RUN_DIR.
# A global consumed inside a sourced function is invisible to static analysis,
# so SC2034 fires falsely on both; this file is otherwise warning-clean.
# shellcheck disable=SC2034 # consumed by deploy_gate_clearance in deploy-gate-lib.sh
DEPLOY_GATE_STATUS_CONTEXT="$(jq -r '.deploy_gate_status_context // ""' <<<"$POLICY_JSON")"
BLOCKED_ON_DEPLOY_GATE_LABEL="$(jq -r '.blocked_on_deploy_gate_label // ""' <<<"$POLICY_JSON")"
# shellcheck disable=SC2034 # consumed by deploy_gate_clearance in deploy-gate-lib.sh
DEPLOY_GATE_ENFORCEMENT_ENABLED="$(jq -r '.deploy_gate_enforcement_enabled // false' <<<"$POLICY_JSON")"
AUTO_MERGE_ENABLED="$(jq -r '.auto_merge_enabled' <<<"$POLICY_JSON")"
MERGE_METHOD="$(jq -r '.merge_method' <<<"$POLICY_JSON")"
HUMAN_MERGE_STOPGAP="$(jq -r '.human_merge_stopgap' <<<"$POLICY_JSON")"
# IS_MAINTAINED_REPO gates formal `gh pr review --approve` / `--request-changes`
# calls. On non-maintained repos (false), we still post the synthesis as a
# regular `gh pr comment` so the multi-model feedback reaches the author, but
# we never claim a maintainer-tier review state. See gm-mig0kf for context
# (2026-05-17 incident: mpr posted CHANGES_REQUESTED on gastownhall/beads
# #4004 where we are contributors, not maintainers).
IS_MAINTAINED_REPO="$(jq -r '.is_maintained_repo // false' <<<"$POLICY_JSON")"

# ---------------- finalize body ----------------

ENSEMBLE_STATE="unknown"
if [[ -f "$RUN_DIR/ensemble-status.json" ]]; then
    ENSEMBLE_STATE="$(jq -r '.ensemble_state' "$RUN_DIR/ensemble-status.json")"
fi

# ---------------- delta re-review (gm-h1g5y FIX #1) ----------------
#
# Re-posting the ENTIRE synthesis on every push to an already-reviewed PR is
# spammy and looks silly to contributors — the "3 approvals on #2928" symptom.
# Fix: anchor every mpr post with an invisible marker carrying the reviewed head
# + verdict, so a later run can read GitHub itself (no local state) and decide:
#   full  — first review, OR the verdict changed (e.g. request-changes -> approve),
#           OR we can't identify the head. Post the whole body (today's behavior).
#   delta — a re-push (new head) with the SAME verdict. Post a CONCISE delta note
#           instead of the full body; keep a SINGLE standing approval.
#   skip  — the exact head was already reviewed at this verdict (a re-run on the
#           same SHA). Post nothing; the standing review already covers it.
# Q1 (mayor, gm-wisp-4qai9w): delta POSTING only — the ensemble COMPUTE stays
# full upstream for regression safety; delta-scoped compute is a separate follow-up.
DELTA_REVIEW_ENABLE="${GC_MPR_DELTA_REVIEW_ENABLE:-1}"
MPR_REVIEW_MARKER_RE='<!-- mpr-review head=[0-9a-fA-F]+ verdict=[a-z-]+ -->'

mpr_review_marker() {
    # mpr_review_marker <head_oid> <category>
    printf '<!-- mpr-review head=%s verdict=%s -->' "$1" "$2"
}

# ---------------- fix-executor verification (gm-dfvz4j) ----------------
#
# fix-merge/cherry-pick claim OUR fixup is on the PR head. That claim is only
# true when this run's fix-executor.json records status "applied" — the exact
# signal order-review-queue.py's fix_commit_of() already keys off of (mirrored
# here, not reinvented). Every other status (no_changes, model_failed,
# unresolved_conflicts, commit_failed, push_failed, plan_complete_no_edits,
# error, or the file simply not existing) means no verified push happened in
# THIS run, regardless of what the category says.
#
# THE BUG this closes: build_final_body's "ready to merge" tail and the
# READY_TO_MERGE_LABEL add below used to fire for fix-merge/cherry-pick
# exactly as they do for auto-merge -- with no check that a fixup was ever
# pushed. clear-hold.sh's post_blessed_review always calls with --no-merge,
# which satisfied the old NO_MERGE=="true" condition unconditionally, so every
# clear of a fix-merge verdict claimed "Ready to merge" even when the run's
# fix-executor had failed, or the review was published straight off the
# ensemble's decision with no executor pass at all. #5010 sat 11 days
# "merge-ready" with its promised fix never applied.
FIX_COMMIT=""
if [[ -f "$RUN_DIR/fix-executor.json" ]]; then
    if [[ "$(jq -r '.status // ""' "$RUN_DIR/fix-executor.json" 2>/dev/null)" == "applied" ]]; then
        FIX_COMMIT="$(jq -r '.commit // ""' "$RUN_DIR/fix-executor.json" 2>/dev/null)"
    fi
fi

# gm-kaltk3: once mpr's own fix-executor has verifiably pushed a commit in
# THIS run, that pushed commit is the head everything downstream must treat
# as "the head we reviewed" -- not the metadata.json snapshot taken when the
# run started. run_verifier() (run-pr.sh) evaluates fix-executor-commit.sha
# itself (the same value fix-executor.json's `commit` field carries here as
# FIX_COMMIT), so pinning/posting against it is exactly "the head the gate
# and verification ran against", per gm-2ubsph's intent -- not a weakening of
# the pin, just correcting which commit it names.
#
# Every consumer of $HEAD_OID below (the delta-review marker + POST_MODE
# decision, and the merge/auto-merge --match-head-commit pin) reads it AFTER
# this point, so moving it here once fixes both measured failures: pinning a
# merge call to a head mpr had already replaced (merge_failed on every
# fix-carrying push), and a POST_MODE=skip that compared the stale pre-push
# head against GitHub's own marker and silently shipped an unreviewed
# maintainer commit with no post at all (#5010).
#
# Left untouched (auto-merge; fix-merge/cherry-pick with fix_pending true,
# i.e. no commit landed in this run) -- the original snapshot is still
# exactly what was reviewed there.
if [[ -n "$FIX_COMMIT" ]]; then
    HEAD_OID="$FIX_COMMIT"
fi

fix_pending() {
    # True only for fix-merge/cherry-pick with no verified pushed fix in this
    # run. auto-merge has nothing to fix and is never "pending" by this check.
    case "$CATEGORY" in
        fix-merge|cherry-pick) [[ -z "$FIX_COMMIT" ]] ;;
        *) return 1 ;;
    esac
}

build_final_body() {
    local body_path="$FINAL_BODY_FILE"
    cp "$SANITIZED_BODY_FILE" "$body_path"

    # Append a coverage footer when the ensemble was degraded.
    if [[ "$ENSEMBLE_STATE" == "degraded" && -f "$RUN_DIR/ensemble-status.json" ]]; then
        local qwen_status claude_status codex_status
        qwen_status="$(jq -r '.qwen' "$RUN_DIR/ensemble-status.json")"
        claude_status="$(jq -r '.claude' "$RUN_DIR/ensemble-status.json")"
        codex_status="$(jq -r '.codex' "$RUN_DIR/ensemble-status.json")"
        local completed=() unavailable=()
        for r in qwen claude codex; do
            local v=""
            case "$r" in
                qwen) v="$qwen_status" ;;
                claude) v="$claude_status" ;;
                codex) v="$codex_status" ;;
            esac
            if [[ "$v" == "completed" ]]; then completed+=("$r"); else unavailable+=("$r"); fi
        done
        if [[ "${#unavailable[@]}" -gt 0 ]] && ! grep -Fq "Review coverage:" "$body_path"; then
            {
                echo
                echo
                echo "Review coverage:"
                echo "- completed: \`${completed[*]}\`"
                echo "- unavailable: \`${unavailable[*]}\`"
            } >> "$body_path"
        fi
    fi

    # If we will stop short at human-merge stopgap, leave an unambiguous tail.
    # gm-dfvz4j: fix-merge/cherry-pick must not claim "ready to merge" unless
    # fix_pending (defined above) says a fixup actually landed in this run —
    # see that function for why. auto-merge has no fixup to verify, so it
    # keeps the original unconditional wording.
    case "$CATEGORY" in
        auto-merge)
            if [[ "$MERGEABLE" != "CONFLICTING" ]] && \
               [[ "$NO_MERGE" == "true" || "$AUTO_MERGE_ENABLED" != "true" ]] && \
               ! grep -Fq "only step left" "$body_path"; then
                {
                    echo
                    echo
                    echo "Verified locally + tests pass. Ready to merge — clicking the button is the only step left."
                } >> "$body_path"
            fi
            ;;
        fix-merge|cherry-pick)
            if [[ "$MERGEABLE" != "CONFLICTING" ]] && \
               [[ "$NO_MERGE" == "true" || "$AUTO_MERGE_ENABLED" != "true" ]] && \
               ! grep -Fq "only step left" "$body_path" && \
               ! grep -Fq "follow-up commit is still pending" "$body_path"; then
                if fix_pending; then
                    {
                        echo
                        echo
                        echo "Fix not yet applied — our follow-up commit is still pending. Please do not merge this PR yet; we'll follow up once the fix lands and is verified."
                    } >> "$body_path"
                else
                    {
                        echo
                        echo
                        echo "Verified locally + tests pass. Ready to merge — clicking the button is the only step left."
                    } >> "$body_path"
                fi
            fi
            ;;
    esac

    # Anchor the delta-review marker (gm-h1g5y). Invisible HTML comment; a later
    # run reads it back off GitHub to decide full/delta/skip. Only emit when we
    # know the head — a markerless post simply forces the next run to `full`.
    if [[ -n "$HEAD_OID" ]] && ! grep -Eq "$MPR_REVIEW_MARKER_RE" "$body_path"; then
        {
            echo
            echo
            mpr_review_marker "$HEAD_OID" "$CATEGORY"
        } >> "$body_path"
    fi
}

build_final_body

# ---------------- dry-run path ----------------

write_result() {
    local result_status="$1"
    local merged_value="$2"
    local self_author="${IS_SELF_AUTHOR:-false}"
    local authed_user="${AUTHENTICATED_USER:-}"
    local self_review_bead="${SELF_REVIEW_BEAD_ID:-}"
    local rebase_attempted="${REBASE_CLEAR_ATTEMPTED:-false}"
    local rebase_result="${REBASE_CLEAR_RESULT:-not_attempted}"
    local automerge_retry_attempts="${AUTOMERGE_RETRY_ATTEMPTS:-0}"
    # Delta-review audit (gm-h1g5y). Safe defaults: the dry-run + post-merge-
    # silencer paths call write_result before POST_MODE is computed and never
    # post — so post_mode=n/a, posted=false there.
    local post_mode="${POST_MODE:-n/a}"
    local posted="${POSTED:-false}"
    local prior_head="${PRIOR_HEAD:-}"
    local prior_verdict="${PRIOR_VERDICT:-}"
    local label_add_failures_json
    label_add_failures_json="$(printf '%s\n' "${LABEL_ADD_FAILURES[@]:-}" | jq -R . | jq -sc 'map(select(length>0))')"
    # gm-dfvz4j: thread the fix-verification state into the record so a future
    # sweep can find "published fix-merge/cherry-pick with no landed fix" (and
    # how long it has sat that way) without re-deriving it from
    # fix-executor.json on every PR -- see fix_pending's own comment.
    local fix_pending_value="false"
    fix_pending && fix_pending_value="true"
    jq -n \
        --argjson label_add_failures "$label_add_failures_json" \
        --arg fix_commit "$FIX_COMMIT" \
        --arg fix_pending "$fix_pending_value" \
        --arg dry_run "$([[ "$DRY_RUN" == "true" ]] && echo true || echo false)" \
        --arg post_mode "$post_mode" \
        --arg posted "$posted" \
        --arg prior_head "$prior_head" \
        --arg prior_verdict "$prior_verdict" \
        --arg repo "$REPO_FULL" \
        --argjson pr "$PR_NUMBER" \
        --arg category "$CATEGORY" \
        --arg body_file "$BODY_FILE" \
        --arg ensemble_state "$ENSEMBLE_STATE" \
        --arg superseded_by "$SUPERSEDED_BY" \
        --arg mergeable "$MERGEABLE" \
        --arg auto_merge_enabled "$AUTO_MERGE_ENABLED" \
        --arg human_merge_stopgap "$HUMAN_MERGE_STOPGAP" \
        --arg merged "$merged_value" \
        --arg self_author "$self_author" \
        --arg self_review_bead "$self_review_bead" \
        --arg authed_user "$authed_user" \
        --arg author_login "$AUTHOR_LOGIN" \
        --arg authorship_verdict "${AUTHORSHIP_VERDICT:-}" \
        --arg published_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg status "$result_status" \
        --arg rebase_clear_attempted "$rebase_attempted" \
        --arg rebase_clear_result "$rebase_result" \
        --argjson automerge_retry_attempts "$automerge_retry_attempts" \
        '{
          dry_run: ($dry_run == "true"),
          repo: $repo,
          pr_number: $pr,
          category: $category,
          body_file: $body_file,
          ensemble_state: $ensemble_state,
          superseded_by: $superseded_by,
          mergeable: $mergeable,
          auto_merge_enabled: ($auto_merge_enabled == "true"),
          human_merge_stopgap: ($human_merge_stopgap == "true"),
          merged: ($merged == "true"),
          self_author: ($self_author == "true"),
          self_review_bead_id: $self_review_bead,
          authenticated_user: $authed_user,
          author_login: $author_login,
          authorship_verdict: $authorship_verdict,
          published_at: $published_at,
          status: $status,
          rebase_clear_attempted: ($rebase_clear_attempted == "true"),
          rebase_clear_result: $rebase_clear_result,
          automerge_retry_attempts: $automerge_retry_attempts,
          post_mode: $post_mode,
          posted: ($posted == "true"),
          fix_commit: $fix_commit,
          fix_pending: ($fix_pending == "true"),
          prior_head: $prior_head,
          prior_verdict: $prior_verdict,
          label_add_failures: $label_add_failures
        }' > "$RUN_DIR/publish-result.json"
    echo "$RUN_DIR/publish-result.json"
}

if [[ "$DRY_RUN" == "true" ]]; then
    write_result "dry_run" "false"
    exit 0
fi

# ---------------- label helpers ----------------

# Labels that failed to add this run (e.g. a repo-policy label name with no
# matching GitHub label -- ga-7c7fxy). Threaded into publish-result.json by
# write_result so a bad policy/repo label mismatch is visible instead of
# disappearing into a swallowed `|| true`.
LABEL_ADD_FAILURES=()

label_remove() {
    local label="$1"
    [[ "$LABELS_ENABLED" == "true" && -n "$label" ]] || return 0
    gh pr edit -R "$REPO_FULL" "$PR_NUMBER" --remove-label "$label" >/dev/null 2>&1 || true
}
label_add() {
    local label="$1" err
    [[ "$LABELS_ENABLED" == "true" && -n "$label" ]] || return 0
    # Capture stderr only (discard stdout) so a failure -- most likely the
    # label just not existing on the repo -- is recorded and warned about
    # instead of vanishing. Non-fatal under set -e: the `if !` tests the
    # assignment's exit status itself.
    if ! err="$(gh pr edit -R "$REPO_FULL" "$PR_NUMBER" --add-label "$label" 2>&1 >/dev/null)"; then
        LABEL_ADD_FAILURES+=("$label")
        echo "[publish-review] failed to add label '$label' on $REPO_FULL#$PR_NUMBER: $err" >&2
    fi
}
clear_review_queue_labels() {
    label_remove "$REVIEWING_LABEL"
    label_remove "$QUEUE_LABEL"
}
# add_ready_to_merge_label — the one place READY_TO_MERGE_LABEL gets added
# (gm-dfvz4j). fix-merge/cherry-pick with fix_pending true must not claim
# ready-to-merge under ANY of the branches below that would otherwise add it
# — see fix_pending's own comment for the incident this guards against.
# Removes rather than merely withholding, so a label left over from a prior
# run (e.g. a re-push that regressed a previously-applied fix) does not sit
# stale: every other "not ready" arm in this file removes the label
# explicitly rather than trusting it was never added, and this matches that.
add_ready_to_merge_label() {
    if fix_pending; then
        echo "[publish-review] $REPO_FULL#$PR_NUMBER: fix-executor has not recorded a pushed commit for this run ($RUN_DIR/fix-executor.json) -- withholding $READY_TO_MERGE_LABEL." >&2
        label_remove "$READY_TO_MERGE_LABEL"
        return 0
    fi
    label_add "$READY_TO_MERGE_LABEL"
}
post_conflict_stopgap_comment() {
    local body
    if [[ -n "$QUEUE_LABEL" ]]; then
        body="Published maintainer review, but GitHub reports this PR has merge conflicts. Removed \`$QUEUE_LABEL\` so the auto-review queue will not re-run the ensemble until the conflicts are resolved. Rebase or merge the base branch, then re-add \`$QUEUE_LABEL\` if another automatic review is needed."
    else
        body="Published maintainer review, but GitHub reports this PR has merge conflicts. Resolve the conflicts before another automatic review pass."
    fi
    gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body "$body" >/dev/null 2>&1 || true
}

# ---------------- stuck-merge surfacing ----------------
#
# An approved auto-merge that can't complete must not silently rot. The old
# behavior silenced the merge error and only added a label, so an approved-but-
# unmerged PR (e.g. gascity #1591) sat until main moved on, it conflicted, and
# the author gave up. This surfaces it on two channels: notify-fanout (desktop/
# Discord/ntfy) AND mail to the mayor, whose session shows new mail next turn —
# so an un-landed approval gets eyes fast.
# Two distinct outcomes, two distinct titles (2026-08-29: #5215 and #5227 both
# mailed "merge stuck" for a PR that was queued on GitHub auto-merge and landed
# on green minutes later — a normal wait labelled as a failure trains the reader
# to ignore the real one). "stuck" is reserved for a merge that could not be
# queued at all. Note the flag form: notify-fanout takes --urgency; a bare
# leading word is parsed as the TITLE, which is what the old call did.
notify_merge_stuck() {
    local detail="$1"
    local title="MPR merge stuck: $REPO_FULL #$PR_NUMBER"
    local body="$REPO_FULL #$PR_NUMBER ($CATEGORY): $detail — $RUN_DIR"
    notify-fanout --urgency critical "$title" "$body" >/dev/null 2>&1 || true
    gc mail send mayor "$title" "$body" >/dev/null 2>&1 || true
}
notify_merge_queued() {
    local detail="$1"
    local title="MPR auto-merge armed: $REPO_FULL #$PR_NUMBER (lands on green)"
    local body="$REPO_FULL #$PR_NUMBER ($CATEGORY): $detail — $RUN_DIR"
    notify-fanout --urgency normal "$title" "$body" >/dev/null 2>&1 || true
    gc mail send mayor "$title" "$body" >/dev/null 2>&1 || true
}

# ---------------- phantom-block rebase clear (gm-7yo02r) ----------------
#
# An approved, non-CONFLICTING PR whose immediate merge is blocked is often
# held back by a PHANTOM block, not a real one: a stale CodeQL alert pinned to
# an out-of-date refs/pull/N/merge, an "out of date with base" state, or an
# ambiguous mergeable computation. A single server-side rebase regenerates the
# merge ref and forces GitHub to re-evaluate merge-time checks against current
# main — cheap, authorship-preserving (GitHub rebases server-side), and
# operator-endorsed as a default ("to clear things, try a rebase; that's a
# great default to have"). A GENUINE conflict — or a branch already current —
# makes `gh pr update-branch --rebase` fail, so we return non-zero and the
# caller falls through to the unchanged hold path; we never paper over a real
# conflict (that path is handled by the CONFLICTING branch above).
#
# Poll budget MPR_REBASE_CLEAR_POLL_SECS (default 30s) waits only for GitHub's
# quick mergeable recompute to leave UNKNOWN; it does NOT wait for slow
# merge-time checks (CodeQL). If those are still pending after the rebase, the
# caller's native auto-merge fallback lands the PR on the FRESH ref once they
# pass — no human hold. Returns 0 if the rebase applied, 1 if it did not.
try_rebase_clear() {
    local log="$RUN_DIR/rebase-clear.log"
    echo "[rebase-clear] gh pr update-branch --rebase $REPO_FULL #$PR_NUMBER" > "$log"
    if ! gh pr update-branch -R "$REPO_FULL" "$PR_NUMBER" --rebase >> "$log" 2>&1; then
        echo "[rebase-clear] update-branch did not apply (genuine conflict or branch already current)" >> "$log"
        return 1
    fi
    local budget="${MPR_REBASE_CLEAR_POLL_SECS:-30}" waited=0 m="unpolled"
    while (( waited < budget )); do
        m="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json mergeable --jq '.mergeable' 2>/dev/null || echo UNKNOWN)"
        [[ "$m" != "UNKNOWN" ]] && break
        sleep 3
        waited=$((waited + 3))
    done
    echo "[rebase-clear] rebase applied; mergeable=$m after ${waited}s" >> "$log"
    return 0
}

# ---------------- unstable-status auto-merge-arm retry (gm-kb7t02) ----------
#
# Arming native auto-merge right after try_rebase_clear() pushed a fresh head
# races that head's OWN checks: the poll above only waits for GitHub's
# mergeable (conflict) recompute to leave UNKNOWN, by design — it does NOT
# wait for check-suites to even start (see the comment on try_rebase_clear).
# The instant they do, GitHub reports mergeStateStatus=UNSTABLE and flatly
# refuses the enablePullRequestAutoMerge mutation ("Pull request ... is in
# unstable status") — a race of our own making, not a real block. Measured on
# gastownhall/gascity#4857: the refusal fired immediately after a same-run
# rebase, and the PR was fully clean (mergeState=CLEAN, 63/0 non-success)
# about a minute later — a normal wait we were mislabeling merge_failed and
# escalating to a human for nothing.
#
# Deliberately narrow: only retries when the failure IS that specific
# refusal (both the mutation name and "unstable status" must appear in the
# accumulated merge log) — any other `--auto` failure (branch protection,
# permissions, a real API outage) returns 1 on the very first attempt exactly
# as before, so this cannot turn into a general "wait and hope" that masks a
# genuinely stuck merge behind a delay (the #5215/#5227 lesson above cuts
# both ways: a real failure must not be relabeled a normal wait either).
# Exhausting the retry budget still falls through to the unchanged
# notify_merge_stuck escalation below — this only removes a false alarm for
# the fast/common case, it never suppresses a genuinely stuck merge.
#
# Only the predicate lives here; the retry loop itself is inline at its one
# call site in the approve) ladder below, same as the post-rebase immediate
# retry right above it there — do not factor it back out into a function
# defined up here. test-deploy-gate-clearance.sh's structural guard requires
# every native-merge invocation in this file to appear, by line order, after
# the DEPLOY_GATE_HELD arm; a function DEFINED up here wrapping such a call
# would trip it even though the CALL still only ever happens after the gate,
# same as every other merge attempt in the ladder. (Deliberately not spelling
# the literal command out in this sentence — that substring is exactly what
# the guard's line-order scan matches on.)
is_unstable_automerge_refusal() {
    grep -qi "enablePullRequestAutoMerge" "$1" 2>/dev/null && grep -qi "unstable status" "$1" 2>/dev/null
}

# ---------------- authorship preservation (gm-b2hf31 phase 3b) ----------------
#
# Rule 4: the contributor stays the commit author; maintainer touch-ups fold
# silently. The fix-executor (run-pr.sh) enforces this at commit time by
# authoring its commits as the contributor, so a squash merge has a single
# author and GitHub never adds the maintainer as a Co-Authored-By. This is
# the DETECTION half: after a merge actually lands, inspect the commit GitHub
# produced and — if the maintainer leaked in as author or co-author — surface
# it loudly so a human can fix-forward (the merge is already done; we can't
# gate on a commit that only exists post-merge). The verdict is recorded in
# authorship-check.json and threaded into publish-result.json.
AUTHORSHIP_VERDICT=""
notify_authorship_violation() {
    local detail="$1" out="$2"
    local title="MPR authorship leak: $REPO_FULL #$PR_NUMBER"
    local body="$REPO_FULL #$PR_NUMBER ($CATEGORY): rule-4 authorship violation on the landed commit — $detail — $out"
    notify-fanout critical "$title" "$body" >/dev/null 2>&1 || true
    gc mail send mayor "$title" "$body" >/dev/null 2>&1 || true
}
run_authorship_check() {
    local out="$RUN_DIR/authorship-check.json"
    local maintainer="${AUTHENTICATED_USER:-}"
    if [[ -z "$maintainer" ]]; then
        maintainer="$(gh api user --jq '.login' 2>/dev/null || true)"
    fi
    AUTHORSHIP_VERDICT="$(check_landed_authorship \
        "$REPO_FULL" "$PR_NUMBER" "$AUTHOR_LOGIN" "$maintainer" "$MERGE_METHOD" "$out" | tail -n1)"
    if [[ "$AUTHORSHIP_VERDICT" == "violated" ]]; then
        local detail
        detail="$(jq -r '.note // "maintainer ended up as the landed author/co-author"' "$out" 2>/dev/null || echo "rule-4 violation")"
        notify_authorship_violation "$detail" "$out"
    fi
}

# ---------------- self-review bead-filing (gm-mig0kf C) ----------------
#
# When the synthesis verdict is request-changes on a PR we authored ourselves,
# GitHub blocks the formal `gh pr review --request-changes` call. The comment
# we post is just an audit trail — nobody picks the asks up as work.
#
# This helper files a tracked bead in the PR's rig with the synthesis-output
# as the description, slings to <rig>/builder, and posts a follow-up comment
# linking to the bead. Result is recorded in publish-result.json so callers
# can see whether a routing destination exists.
#
# Gated on IS_MAINTAINED_REPO=true — for non-maintained repos we don't have
# a canonical owning rig (the basename heuristic would point at the wrong
# rig: gastownhall/beads is not "ours"). On those, the comment alone stands.
#
# Sets the SELF_REVIEW_BEAD_ID variable on success; leaves it empty on
# failure or when the gate disqualifies the run.
SELF_REVIEW_BEAD_ID=""

file_self_review_bead() {
    [[ "$IS_MAINTAINED_REPO" == "true" ]] || return 0
    local rig_name="${REPO_FULL##*/}"
    local title="Self-review request-changes: PR #$PR_NUMBER on $REPO_FULL — action items"
    local synth_path="$RUN_DIR/synthesis-output.md"
    local body_path
    body_path="$(mpr_tmpfile)"
    {
        echo "Self-review verdict for $REPO_FULL#$PR_NUMBER was \`request-changes\`."
        echo "GitHub blocks the formal review state on self-authored PRs, so this"
        echo "bead carries the action items so a routable owner can pick them up."
        echo
        echo "Run dir: \`$RUN_DIR\`"
        echo
        echo "## Synthesis output"
        echo
        if [[ -f "$synth_path" ]]; then
            cat "$synth_path"
        else
            echo "_synthesis-output.md not found in run dir._"
        fi
    } > "$body_path"

    local create_out
    if ! create_out="$(gc bd --rig "$rig_name" create \
        --title "$title" \
        --description "$(cat "$body_path")" \
        --type task \
        --priority p2 2>&1)"; then
        echo "[publish-review] gc bd create (self-review bead) failed: $create_out" >&2
        rm -f "$body_path"
        return 1
    fi
    rm -f "$body_path"

    # Parse the new bead id from the success line. bd's "Created issue: <id> — <title>"
    # format is the canonical shape; older outputs may use "Created: <id>".
    local new_id=""
    while IFS= read -r line; do
        case "$line" in
            *Created\ issue:*|*Created:*)
                # Pick the first space-separated token that contains a dash.
                for token in $line; do
                    case "$token" in
                        *-*)
                            local clean="${token//[^A-Za-z0-9-]/}"
                            if [[ -n "$clean" && "$clean" != "Created" ]]; then
                                new_id="$clean"
                                break
                            fi
                            ;;
                    esac
                done
                ;;
        esac
        [[ -n "$new_id" ]] && break
    done <<<"$create_out"

    if [[ -z "$new_id" ]]; then
        echo "[publish-review] could not parse bead id from: $create_out" >&2
        return 1
    fi

    # Sling to <rig>/builder and clear the assignee per sling-leave-assignee-blank.
    # The routing result is NOT swallowed (gm-0ypdi): ready queues never
    # self-drain, so a bead that fails to route is not merely delayed — nothing
    # will ever pick it up. Only stdout is dropped, so gc's own refusal text
    # still reaches the operator. Never aborts: the bead is filed either way.
    if ! gc sling "$rig_name/builder" "$new_id" --nudge >/dev/null; then
        echo "[publish-review] WARNING: bead $new_id was filed but NOT routed to $rig_name/builder — it is UNROUTED and no agent will claim it; route it by hand" >&2
    fi
    gc bd --rig "$rig_name" update "$new_id" --assignee="" >/dev/null 2>&1 || true

    # Link back from the PR. Skip if gh pr comment fails — the bead is the
    # source of truth; the link is nice-to-have.
    gh pr comment -R "$REPO_FULL" "$PR_NUMBER" \
        --body "Filed self-review action items as \`$new_id\` in the \`$rig_name\` rig (P2 task, slung to \`$rig_name/builder\`)." \
        >/dev/null 2>&1 || true

    SELF_REVIEW_BEAD_ID="$new_id"
    echo "[publish-review] self-review action items filed: $rig_name:$new_id" >&2
}

# ---------------- self-author detection ----------------

# GitHub refuses `gh pr review --approve` / `--request-changes` when the
# authenticated user is the PR author. In that case we fall back to posting
# the synthesized body as a plain comment (and merge if policy allows).
AUTHENTICATED_USER="$(gh api user --jq '.login' 2>/dev/null || echo '')"
IS_SELF_AUTHOR="false"
if [[ -n "$AUTHENTICATED_USER" && -n "$AUTHOR_LOGIN" && "$AUTHENTICATED_USER" == "$AUTHOR_LOGIN" ]]; then
    IS_SELF_AUTHOR="true"
fi

# ---------------- per-PR human-review opt-out ----------------
#
# If the PR carries the policy's human_review_required_label, the synthesis
# is still posted (audit trail) but the merge step is skipped. Used when
# the maintainer wants a co-maintainer's eyes on a specific PR — most often
# a self-authored substantive change. See repo-policy.py for the default.
HAS_HUMAN_REVIEW_LABEL="false"
if [[ -n "$HUMAN_REVIEW_REQUIRED_LABEL" ]]; then
    if gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json labels --jq '.labels[].name' 2>/dev/null \
        | grep -qFx "$HUMAN_REVIEW_REQUIRED_LABEL"; then
        HAS_HUMAN_REVIEW_LABEL="true"
    fi
fi

# ---------------- deploy-gate clearance (ga-xykek3 / ga-6z76y6.2) ----------------
#
# Computed here, beside the other live PR-state predicates, and NOT conditioned
# on $CATEGORY. Conditioning it would mean enumerating the merge-intent
# categories a second time, and the case statement below is meant to be the
# only place that list exists — a copy drifts the first time a category is
# added, and a gate that silently stops covering a category is the whole bug
# class this guards. The cost of computing it eagerly is bounded: on a repo
# with enforcement off, deploy_gate_clearance() returns before making any API
# call at all, so only an enforcing repo pays (two calls), and only there.
DEPLOY_GATE_HELD="false"
[[ "$(deploy_gate_clearance)" == "held" ]] && DEPLOY_GATE_HELD="true"

# ---------------- post-merge / post-close silencer ----------------
#
# The orchestrator can take many minutes (intake → synthesis → fix-executor →
# verifier → deep-review). During that window the PR may have been merged
# manually or closed. Publishing a "we approve, going to merge" review to a
# PR that has already been merged 13 minutes ago (fixture: gastownhall/gascity
# PR #2053, bead gm-t2v1ab) makes the pack look broken and confuses the
# contributor.
#
# A fresh state check right before posting catches this. We still write the
# verdict to publish-result.json so the audit trail is preserved — the queue
# state file reads `publish_status` to decide what to do next, and a
# `skipped_pr_merged` result is terminal-on-this-SHA just like a normal merge.
#
# This is a SILENCER, not an override: nothing decides what the right verdict
# would have been; we simply refuse to post about a PR that is no longer open.
PR_STATE_NOW="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json state --jq '.state' 2>/dev/null || echo "OPEN")"
if [[ "$PR_STATE_NOW" != "OPEN" ]]; then
    state_lower="$(printf '%s' "$PR_STATE_NOW" | tr '[:upper:]' '[:lower:]')"
    {
        echo "[publish-review] PR $REPO_FULL#$PR_NUMBER state=$PR_STATE_NOW (not OPEN); skipping GitHub publish."
        echo "[publish-review] would-have-been category: $CATEGORY"
        echo "[publish-review] run-dir: $RUN_DIR"
    } >&2
    write_result "skipped_pr_${state_lower}" "false"
    exit 0
fi

# ---------------- delta-review POST_MODE decision (gm-h1g5y FIX #1) ----------------
#
# Read mpr's own prior posts off GitHub (reviews + issue comments) to find the
# latest delta-review marker — self-contained per-PR state, no local file, robust
# to ephemeral run dirs. We match the marker TEXT (unique to mpr), not the author,
# so a changed authenticated identity still finds our prior review. On any fetch
# failure we stay in `full`: a redundant full post is harmless; a wrong skip is not.
POST_MODE="full"
PRIOR_HEAD=""
PRIOR_VERDICT=""
MPR_LATEST_APPROVED="false"

if [[ "$DELTA_REVIEW_ENABLE" == "1" && -n "$HEAD_OID" ]]; then
    _reviews_json="$(gh api "repos/$REPO_FULL/pulls/$PR_NUMBER/reviews" --paginate 2>/dev/null || echo '[]')"
    _comments_json="$(gh api "repos/$REPO_FULL/issues/$PR_NUMBER/comments" --paginate 2>/dev/null || echo '[]')"
    [[ -n "$_reviews_json" ]] || _reviews_json='[]'
    [[ -n "$_comments_json" ]] || _comments_json='[]'

    # Latest marker across reviews+comments, ordered by timestamp → head+verdict.
    _prior="$(jq -rn \
        --argjson reviews "$_reviews_json" \
        --argjson comments "$_comments_json" '
        def entries:
          ($reviews  | map({ts: (.submitted_at // ""), body: (.body // "")}))
          + ($comments | map({ts: (.created_at  // ""), body: (.body // "")}));
        [ entries[]
          | (.body | capture("<!-- mpr-review head=(?<h>[0-9a-fA-F]+) verdict=(?<v>[a-z-]+) -->")?) as $m
          | {ts: .ts, h: $m.h, v: $m.v} ]
        | sort_by(.ts)
        | last
        | if . == null then "" else "\(.h) \(.v)" end
    ' 2>/dev/null || echo "")"
    if [[ -n "$_prior" ]]; then
        PRIOR_HEAD="${_prior%% *}"
        PRIOR_VERDICT="${_prior##* }"
    fi

    # Is our OWN latest formal review an active approval? Drives the single-
    # standing-approval rule on delta (re-push). COMMENTED reviews + issue
    # comments are not a review state and don't count.
    if [[ -n "$AUTHENTICATED_USER" ]]; then
        MPR_LATEST_APPROVED="$(jq -rn --argjson reviews "$_reviews_json" --arg me "$AUTHENTICATED_USER" '
            [ $reviews[]
              | select((.user.login // "") == $me)
              | select((.state // "") | IN("APPROVED","CHANGES_REQUESTED","DISMISSED")) ]
            | sort_by(.submitted_at // "")
            | last
            | if . == null then "false" elif .state == "APPROVED" then "true" else "false" end
        ' 2>/dev/null || echo "false")"
    fi

    # Decide. Only an UNCHANGED verdict can delta/skip; a verdict change always
    # re-posts the full body (e.g. request-changes → approve is real news).
    if [[ -n "$PRIOR_VERDICT" && "$PRIOR_VERDICT" == "$CATEGORY" ]]; then
        if [[ -n "$PRIOR_HEAD" && "$PRIOR_HEAD" == "$HEAD_OID" ]]; then
            POST_MODE="skip"
        elif [[ -n "$PRIOR_HEAD" ]]; then
            POST_MODE="delta"
        fi
    fi
fi

# Build the concise delta note (used only in POST_MODE=delta).
build_delta_body() {
    local n="" prev_short="${PRIOR_HEAD:0:9}" new_short="${HEAD_OID:0:9}" tail_line
    if [[ -n "$PRIOR_HEAD" && -n "$HEAD_OID" ]]; then
        n="$(gh api "repos/$REPO_FULL/compare/$PRIOR_HEAD...$HEAD_OID" --jq '.ahead_by' 2>/dev/null || true)"
    fi
    case "$CATEGORY" in
        request-changes) tail_line="no newly-introduced concerns; the previously-requested changes still apply." ;;
        *)               tail_line="no new concerns — the prior review stands." ;;
    esac
    {
        if [[ "$n" =~ ^[0-9]+$ && "$n" -gt 0 ]]; then
            printf 'Re-reviewed `%s`..`%s` (%s new commit%s since the last review): %s\n' \
                "$prev_short" "$new_short" "$n" "$([[ "$n" == "1" ]] && echo "" || echo "s")" "$tail_line"
        else
            printf 'Re-reviewed the new commit(s) since `%s` (now `%s`): %s\n' \
                "$prev_short" "$new_short" "$tail_line"
        fi
        echo
        mpr_review_marker "$HEAD_OID" "$CATEGORY"
    } > "$DELTA_BODY_FILE"
}

if [[ "$POST_MODE" == "delta" ]]; then
    build_delta_body
fi
echo "[publish-review] delta-review: post_mode=$POST_MODE category=$CATEGORY head=${HEAD_OID:0:9} prior_head=${PRIOR_HEAD:0:9} prior_verdict=${PRIOR_VERDICT:-none} standing_approval=$MPR_LATEST_APPROVED" >&2

# ---------------- per-category publish ----------------

MERGED="false"
PUBLISH_STATUS="published"
# Whether this run actually posted anything to GitHub (false in POST_MODE=skip).
POSTED="true"
# gm-7yo02r rebase-clear audit (threaded into publish-result.json by write_result).
REBASE_CLEAR_ATTEMPTED="false"
REBASE_CLEAR_RESULT="not_attempted"

case "$CATEGORY" in
    auto-merge|fix-merge|cherry-pick)
        if [[ "$POST_MODE" == "skip" ]]; then
            # Exact head already reviewed at this verdict — don't re-post. The
            # standing approval/comment already covers it; the merge logic below
            # still runs so an approved-but-unmerged PR can still land.
            POSTED="false"
        elif [[ "$POST_MODE" == "delta" ]]; then
            # Re-push, unchanged verdict: post a CONCISE delta note and keep a
            # SINGLE standing approval (Q1). If our last review is still an active
            # APPROVE, a plain comment suffices (no approval stacking); otherwise
            # (re)establish ONE concise approval on the new head.
            if [[ "$IS_SELF_AUTHOR" == "true" || "$IS_MAINTAINED_REPO" != "true" ]]; then
                gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body-file "$DELTA_BODY_FILE"
            elif [[ "$MPR_LATEST_APPROVED" == "true" ]]; then
                gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body-file "$DELTA_BODY_FILE"
            else
                gh pr review -R "$REPO_FULL" "$PR_NUMBER" --approve --body-file "$DELTA_BODY_FILE"
            fi
        elif [[ "$IS_SELF_AUTHOR" == "true" ]]; then
            # Can't approve own PR. Post the synthesized message as a comment
            # so the audit trail is preserved; then merge (if policy allows).
            gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body-file "$FINAL_BODY_FILE"
        elif [[ "$IS_MAINTAINED_REPO" != "true" ]]; then
            # We are contributors here, not maintainers. Posting a formal
            # `--approve` review claims authority we don't have. Surface the
            # ensemble synthesis as a regular comment instead so the author
            # gets the feedback without us claiming a maintainer-tier state.
            gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body-file "$FINAL_BODY_FILE"
        else
            gh pr review -R "$REPO_FULL" "$PR_NUMBER" --approve --body-file "$FINAL_BODY_FILE"
        fi
        clear_review_queue_labels
        # gm-8pbn9s: unconditional clear-then-reset, same pattern as
        # READY_TO_MERGE_LABEL below. DEPLOY_GATE_HELD is re-derived fresh
        # every run from is_our_own_pr() + the live commit status, so a PR
        # that carried this label on a prior pass (held, or held then
        # reclassified as not ours) must lose it the moment either signal
        # flips -- even on an unchanged head, which no push will ever re-arm.
        # The DEPLOY_GATE_HELD arm below re-adds it if still actually held.
        label_remove "$BLOCKED_ON_DEPLOY_GATE_LABEL"

        if is_do_not_merge_title "$(pr_title_from_run_dir "$RUN_DIR")"; then
            # gm-8wm1j: the title marks this PR do-not-merge. This arm is
            # FIRST in the chain deliberately — it must outrank auto-merge,
            # policy, and every verdict. The review itself is still published
            # above (the contributor keeps the feedback); only the merge is
            # withheld.
            #
            # Deliberately NOT labelled ready-to-merge: that label is what
            # the queue and a human scanning the PR list read as "this can
            # land", which is the opposite of what the title says.
            label_remove "$READY_TO_MERGE_LABEL"
            PUBLISH_STATUS="held_do_not_merge_title"
        elif [[ "$MERGEABLE" == "CONFLICTING" ]]; then
            label_remove "$READY_TO_MERGE_LABEL"
            label_add "$BLOCKED_ON_REBASE_LABEL"
            post_conflict_stopgap_comment
            PUBLISH_STATUS="blocked_on_rebase"
        elif [[ "$NO_MERGE" == "true" ]]; then
            # Caller explicitly opted out of merge. This is clear-hold's own
            # invocation shape (always --no-merge) -- gm-dfvz4j.
            add_ready_to_merge_label
        elif [[ "$HAS_HUMAN_REVIEW_LABEL" == "true" ]]; then
            # Per-PR human-review opt-out: the PR carries
            # human_review_required_label. Synthesis is already posted as a
            # comment above (the audit trail lives on the PR). Mark
            # READY_TO_MERGE so the PR sits visibly in the queue for the
            # human reviewer's attention; skip the auto-merge attempt
            # entirely.
            add_ready_to_merge_label
            PUBLISH_STATUS="held_for_human_review"
        elif [[ "$DEPLOY_GATE_HELD" == "true" ]]; then
            # ga-xykek3: an internally-authored pipeline PR whose CURRENT head
            # has not been cleared by the deployer. The review is already
            # published above — only the merge is withheld, exactly like the
            # do-not-merge-title and human-review arms.
            #
            # Placed after the structural PR-shape checks (do-not-merge title,
            # CONFLICTING, --no-merge) and after the explicit human opt-out,
            # all of which should outrank a machine gate, but strictly ahead of
            # every path that can reach `gh pr merge`. No existing arm moved.
            #
            # ready-to-merge comes OFF: that label is what the queue and a human
            # scanning the PR list read as "this can land", and until the gate
            # clears it cannot. Nothing needs to remember to re-add the hold
            # label later — clearance is re-derived from the live commit status
            # on the next pass, and any push moves HEAD_OID and re-arms it.
            # Symmetrically, nothing needs to remember to take it back OFF
            # either (gm-8pbn9s) -- the unconditional label_remove right after
            # clear_review_queue_labels above already cleared it for this run,
            # and this is the only arm that puts it back.
            label_remove "$READY_TO_MERGE_LABEL"
            label_add "$BLOCKED_ON_DEPLOY_GATE_LABEL"
            PUBLISH_STATUS="held_for_deploy_gate"
        elif fix_pending; then
            # gm-kxx5i2: fix-merge/cherry-pick with no verified pushed fix in
            # this run must not reach the merge attempt below. On a CLEAN,
            # MERGEABLE PR with auto-merge enabled, that branch merges
            # immediately or arms GitHub native auto-merge unconditionally --
            # racing the fix executor (still cloning) and landing the PR
            # without the promised fix (gastownhall/gascity#6306: merged 8s
            # after the review posted "Nothing for you to do"; no fix ever
            # applied). build_final_body() already posts "please do not merge
            # yet" text for exactly this case (gm-dfvz4j) -- this arm makes
            # the merge step itself honor that instead of contradicting it in
            # the same run. Placed strictly ahead of every path that can reach
            # `gh pr merge`, same rationale as DEPLOY_GATE_HELD above.
            add_ready_to_merge_label
            PUBLISH_STATUS="held_fix_pending"
        elif [[ "$AUTO_MERGE_ENABLED" == "true" ]] && \
             [[ "$MERGEABLE" == "MERGEABLE" || "$MERGEABLE" == "UNKNOWN" ]]; then
            # Capture the merge output to the run dir — silencing it (the old
            # behavior) hid WHY a merge failed and let approved PRs rot
            # un-merged until they conflicted and the author closed them
            # (gascity #1591). Try an immediate merge; if it can't fire (e.g.
            # a required check is still pending/skipped), fall back to GitHub
            # native auto-merge so it lands when checks pass instead of
            # silently stalling.
            MERGE_LOG="$RUN_DIR/merge-attempt.log"
            # gm-2ubsph: pin every merge call to the head deploy_gate_clearance()
            # actually checked. HEAD_OID can be minutes-to-hours stale by the time
            # we get here (review-pipeline runtime, or a mail routed to mayor that
            # sits before it's acted on) — --match-head-commit makes GitHub refuse
            # atomically if a push landed in that window, instead of silently
            # shipping an uncleared commit (measured: gastownhall/gascity #5914).
            # Guarded on non-empty: HEAD_OID can legitimately be empty when deploy
            # gate enforcement is off for this repo (both its sources end in
            # `|| true`, see line ~155) — degrade to pre-fix behavior rather than
            # pass gh an empty --match-head-commit value.
            MATCH_ARGS=()
            [[ -n "$HEAD_OID" ]] && MATCH_ARGS=(--match-head-commit "$HEAD_OID")
            if gh pr merge -R "$REPO_FULL" "$PR_NUMBER" "--$MERGE_METHOD" --delete-branch=false "${MATCH_ARGS[@]}" >"$MERGE_LOG" 2>&1; then
                MERGED="true"
                label_add "$MERGE_QUEUED_LABEL"
                # The merge landed immediately — the squash commit exists now,
                # so verify it preserved contributor authorship (rule 4).
                run_authorship_check
            else
                # Immediate merge blocked. Before falling back to native
                # auto-merge — which on a STALE merge ref would queue forever
                # against a phantom block (gm-7yo02r, fixture gascity #2145) —
                # try ONE server-side rebase to regenerate the merge ref and
                # retry the immediate merge against current main.
                REBASE_CLEAR_ATTEMPTED="true"
                if try_rebase_clear; then
                    # try_rebase_clear() merges base into the PR branch via
                    # `gh pr update-branch` — that legitimately advances the head
                    # past HEAD_OID, so re-anchor the pin to the post-rebase head
                    # rather than either trusting the now-stale HEAD_OID or
                    # dropping the pin entirely for this attempt.
                    REBASE_HEAD_OID="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null || true)"
                    MATCH_ARGS=()
                    [[ -n "$REBASE_HEAD_OID" ]] && MATCH_ARGS=(--match-head-commit "$REBASE_HEAD_OID")
                    if gh pr merge -R "$REPO_FULL" "$PR_NUMBER" "--$MERGE_METHOD" --delete-branch=false "${MATCH_ARGS[@]}" >>"$MERGE_LOG" 2>&1; then
                        MERGED="true"
                        REBASE_CLEAR_RESULT="merged_after_rebase"
                        label_add "$MERGE_QUEUED_LABEL"
                        run_authorship_check
                    fi
                else
                    REBASE_CLEAR_RESULT="rebase_no_op"
                fi
                if [[ "$MERGED" != "true" ]]; then
                    # MATCH_ARGS still reflects whichever pin is current: the
                    # post-rebase head if try_rebase_clear() advanced it above,
                    # otherwise the original HEAD_OID untouched.
                    #
                    # gm-kb7t02: bounded retry, ONLY for the specific
                    # enablePullRequestAutoMerge/"unstable status" refusal (see
                    # is_unstable_automerge_refusal's comment near
                    # try_rebase_clear for the full incident) — any other
                    # `--auto` failure breaks out on the very first attempt,
                    # unchanged from before this fix.
                    AUTOMERGE_RETRY_ATTEMPTS=0
                    AUTOMERGE_MAX_ATTEMPTS="${MPR_AUTOMERGE_UNSTABLE_RETRY_ATTEMPTS:-10}"
                    AUTOMERGE_RETRY_INTERVAL_SECS="${MPR_AUTOMERGE_UNSTABLE_RETRY_INTERVAL_SECS:-6}"
                    AUTOMERGE_ARMED="false"
                    while true; do
                        AUTOMERGE_RETRY_ATTEMPTS=$((AUTOMERGE_RETRY_ATTEMPTS + 1))
                        if gh pr merge -R "$REPO_FULL" "$PR_NUMBER" --auto "--$MERGE_METHOD" --delete-branch=false "${MATCH_ARGS[@]}" >>"$MERGE_LOG" 2>&1; then
                            AUTOMERGE_ARMED="true"
                            break
                        fi
                        if (( AUTOMERGE_RETRY_ATTEMPTS >= AUTOMERGE_MAX_ATTEMPTS )) || ! is_unstable_automerge_refusal "$MERGE_LOG"; then
                            break
                        fi
                        sleep "$AUTOMERGE_RETRY_INTERVAL_SECS"
                    done
                    if [[ "$AUTOMERGE_ARMED" == "true" ]]; then
                        # Immediate merge still blocked, but GitHub accepted
                        # auto-merge: it lands once required checks pass. After a
                        # rebase this is now queued against the FRESH merge ref.
                        label_add "$MERGE_QUEUED_LABEL"
                        PUBLISH_STATUS="auto_merge_queued"
                        [[ "$REBASE_CLEAR_RESULT" == "not_attempted" ]] && REBASE_CLEAR_RESULT="auto_merge_queued_after_rebase"
                        notify_merge_queued "approved; immediate merge blocked, GitHub auto-merge enabled (lands when checks pass)"
                    else
                        # Neither an immediate merge (even post-rebase) nor
                        # enabling auto-merge worked — an approved PR we can't
                        # queue needs a human. Surface loudly instead of just
                        # labeling and moving on.
                        add_ready_to_merge_label
                        PUBLISH_STATUS="merge_failed"
                        [[ "$REBASE_CLEAR_RESULT" == "not_attempted" ]] && REBASE_CLEAR_RESULT="merge_failed_after_rebase"
                        RETRY_NOTE=""
                        (( AUTOMERGE_RETRY_ATTEMPTS > 1 )) && RETRY_NOTE=" after $AUTOMERGE_RETRY_ATTEMPTS attempts waiting out an unstable-status refusal"
                        notify_merge_stuck "approved but merge could not complete after a rebase attempt${RETRY_NOTE}; needs a human ($(tail -n1 "$MERGE_LOG" 2>/dev/null))"
                    fi
                fi
            fi
        else
            # auto_merge_enabled is false (stopgap) or PR not mergeable.
            add_ready_to_merge_label
        fi
        ;;

    request-changes)
        if [[ "$POST_MODE" == "skip" ]]; then
            # Exact head already reviewed at request-changes — the standing review
            # (or the comment + self-review bead) already covers it; post nothing.
            POSTED="false"
        elif [[ "$POST_MODE" == "delta" ]]; then
            # Re-push, still request-changes: a concise delta comment. The standing
            # request-changes review persists, so we do NOT re-submit a formal one,
            # and we do NOT re-file the self-review bead (the first full pass did) —
            # both would be the spam this fix removes.
            gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body-file "$DELTA_BODY_FILE"
        elif [[ "$IS_SELF_AUTHOR" == "true" ]]; then
            # Can't request changes on own PR (GitHub blocks self-review state).
            # Post the synthesized asks as a comment so the audit trail lives
            # on the PR, then file a tracked bead in the rig so the action
            # items have a routable owner. gm-mig0kf (C). Non-maintained repos
            # skip the bead step (file_self_review_bead returns early) — see
            # its docstring for the rationale.
            gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body-file "$FINAL_BODY_FILE"
            file_self_review_bead || true
        elif [[ "$IS_MAINTAINED_REPO" != "true" ]]; then
            # Non-maintained repo — see auto-merge branch for the rationale.
            # `--request-changes` on a repo where we're not maintainers is
            # role overreach. Comment with the same body, framed as
            # fellow-contributor feedback (the synthesis prompt should be
            # nudged to lead with "as a fellow contributor..." when this path
            # is taken; tracked in gm-mig0kf).
            gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body-file "$FINAL_BODY_FILE"
        else
            gh pr review -R "$REPO_FULL" "$PR_NUMBER" --request-changes --body-file "$FINAL_BODY_FILE"
        fi
        clear_review_queue_labels
        # gm-8pbn9s: a request-changes verdict is never deploy-gate-held --
        # drop a label a prior pass may have left (see the auto-merge arm
        # above for the full rationale).
        label_remove "$BLOCKED_ON_DEPLOY_GATE_LABEL"
        # gm-y4gs6z: retract any GitHub-native auto-merge OUR pipeline armed on
        # an earlier pass (approve/fix-merge queued it, deep-review or a later
        # re-check then flipped to request-changes) — own PR or contributor's,
        # unconditionally. Not the is_our_own_pr-scoped merge-block marker
        # (that one deliberately never touches a contributor's PR); this only
        # undoes an action WE took. See mpr_disarm_pending_merge's comment in
        # ci-gate-lib.sh. Runs every time this arm runs, including the
        # POST_MODE=skip fast path above, so a repeat pass on an unchanged
        # request-changes head re-checks it too.
        mpr_disarm_pending_merge "$REPO_FULL" "$PR_NUMBER" "$MERGE_QUEUED_LABEL"
        ;;

    close-superseded)
        TMP_BODY="$(mpr_tmpfile)"
        {
            cat "$FINAL_BODY_FILE"
            echo
            echo
            echo "Superseded by: \`$SUPERSEDED_BY\`"
        } > "$TMP_BODY"
        SUPERSEDE_HEAD_SHA="$(pr_head_sha "$REPO_FULL" "$PR_NUMBER")"
        gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body-file "$TMP_BODY"
        gh pr close -R "$REPO_FULL" "$PR_NUMBER" \
            --comment "Closing as superseded by \`$SUPERSEDED_BY\`." >/dev/null 2>&1 || true
        rm -f "$TMP_BODY"
        # Durable successor pointer for anything still tracking this commit
        # (ga-hg59ct). The close comment above says the same thing in prose, but
        # prose is worded differently at each close site and is not safe to
        # parse; this is the machine-readable half. SUPERSEDED_BY is passed
        # through verbatim — it is freeform by contract, not necessarily "#N".
        # Head SHA is captured BEFORE the close so the status is keyed to what
        # was actually reviewed. Best-effort; never gates the close.
        post_close_disposition "$REPO_FULL" "$PR_NUMBER" "$SUPERSEDE_HEAD_SHA" \
            superseded "$SUPERSEDED_BY"
        clear_review_queue_labels
        # gm-8pbn9s: a closed-superseded PR is never deploy-gate-held --
        # drop a label a prior pass may have left (see the auto-merge arm
        # above for the full rationale).
        label_remove "$BLOCKED_ON_DEPLOY_GATE_LABEL"
        # gm-y4gs6z: same as request-changes above — retract any auto-merge WE
        # armed on an earlier pass before closing this out. The PR is about to
        # be closed either way, but GitHub does not reliably treat "close"
        # itself as disarming a pending auto-merge request, so do it
        # explicitly rather than assume. Unconditional (own PR or
        # contributor's) — see mpr_disarm_pending_merge in ci-gate-lib.sh.
        mpr_disarm_pending_merge "$REPO_FULL" "$PR_NUMBER" "$MERGE_QUEUED_LABEL"
        ;;
esac

write_result "$PUBLISH_STATUS" "$MERGED"

# Outstanding-fixup marker (gm-qgc5yg) — a fix-merge/cherry-pick review
# published with no pushed fix must be tracked PAST this run so a later,
# unrelated sweep (fixup-stale-alarm.py) can notice the promise went stale
# and nobody ever came back to it (#5010 sat 11 days unnoticed). Unconditional
# clear-then-conditional-set, same idiom as the label handling above
# (gm-8pbn9s): every outcome that reaches here other than "still promised,
# still unpushed" must drop any marker a prior pass left. fix_pending()
# already restricts itself to fix-merge/cherry-pick (see its own definition
# above), so no separate CATEGORY check is needed here. HEAD_OID is still the
# pre-fix snapshot in exactly this case (gm-kaltk3 only reassigns it once
# FIX_COMMIT is non-empty) -- the correct head to key the outstanding
# promise on.
FIXUP_PENDING_MARKER="$(mpr_fixup_pending_path "$ARTIFACT_ROOT" "$OWNER" "$REPO_NAME" "$PR_NUMBER")"
if fix_pending; then
    mpr_fixup_pending_set "$FIXUP_PENDING_MARKER" "$HEAD_OID" "$CATEGORY" "$REPO_FULL" "$PR_NUMBER"
else
    mpr_fixup_pending_clear "$FIXUP_PENDING_MARKER"
fi
