#!/usr/bin/env bash
#
# run-pr.sh — vibe-maintainer end-to-end runner for one PR.
#
# Flow:
#   1. review-pr (intake + synthesis)
#   2. Branch on the synthesized category:
#        - auto-merge           → publish (approve + maybe merge)
#        - fix-merge            → fix executor → verifier → publish OR escalate
#        - cherry-pick          → fix executor (maintainer branch) → verifier → publish OR escalate
#        - request-changes      → publish
#        - close-superseded     → caller must pass --superseded-by; publish
#   3. On verifier `block` from a fix attempt, run a deep-review fallback that
#      reads everything and produces a new decision. We honor that decision
#      next, with NO further loops.
#
# The escalation path is one-way: fix-merge → deep-review → publish. Never the
# reverse. Each PR enters at most two action phases.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# CI-gated merge helpers (attempt_merge_with_ci_gate, classify_ci_state,
# wait_for_ci_completion, rerun_failed_checks). See scripts/ci-gate-lib.sh
# for the principles and the table of decisions. The lib is also sourced
# directly by tests/test-ci-gate.sh so the gate can be exercised without
# starting an orchestrator run.
# shellcheck source=../scripts/ci-gate-lib.sh
. "$PACK_DIR/scripts/ci-gate-lib.sh"

# Conservative trivial-conflict auto-resolution for the rebase-on-conflict
# path (attempt_rebase_against_base, below). Defines:
#   is_additive_keepboth_path, resolve_conflict_markers_in_file,
#   attempt_trivial_conflict_resolution.
# Also sourced directly by tests/test-rebase-resolve.sh. See gm-vs5r954.
# shellcheck source=../scripts/rebase-resolve-lib.sh
. "$PACK_DIR/scripts/rebase-resolve-lib.sh"

# Contributor-identity helper (rule 4 / gm-v2icm): export_contributor_identity sets
# BOTH author and committer of every commit we make on a contributor branch to the
# contributor, so a squash-merge never co-authors the maintainer (GitHub aggregates
# Co-Authored-By from committers too). Called in each tmpdir subshell after checkout.
# shellcheck source=../scripts/contributor-identity-lib.sh
. "$PACK_DIR/scripts/contributor-identity-lib.sh"

# Context-size guard for the fix-executor model call (gm-au1pnl). Defines:
#   fix_executor_input_too_large, fix_executor_too_large_detail,
#   fix_executor_est_tokens, fix_executor_max_input_tokens.
# Refuses an oversized assembled input before the call instead of 400-ing and
# burning the retry ladder. Also sourced directly by
# tests/test-fix-executor-budget.sh.
# shellcheck source=../scripts/fix-executor-budget-lib.sh
. "$PACK_DIR/scripts/fix-executor-budget-lib.sh"

# Per-PR run lock (gm-68f0gw). Defines:
#   mpr_run_lock_path, mpr_acquire_run_lock, mpr_run_lock_describe,
#   mpr_release_run_lock, mpr_reap_run_lock_orphans, mpr_run_without_lock_fds.
# Backstop against two concurrent run-pr processes acting on the same PR
# (queue TOCTOU / cooldown overlap / manual run). Also sourced directly by
# tests/test-run-lock.sh.
# shellcheck source=../scripts/run-lock-lib.sh
. "$PACK_DIR/scripts/run-lock-lib.sh"

# The close-without-merge signal (ga-hg59ct). A `needs-deploy` bead can be
# pointing at a commit whose PR we close instead of merging; this leaves the
# durable, SHA-keyed note the deployer needs to tell "replaced by X" from
# "nothing left to deploy". Pure helpers; sourcing posts nothing.
# shellcheck source=../scripts/close-disposition-lib.sh
. "$PACK_DIR/scripts/close-disposition-lib.sh"

# Human review state (gm-yobdr) — read by the ambiguity escalation so a straddle
# with a human verdict on record does not reach the operator as though nobody
# had looked. Pure helpers; sourcing calls nothing.
# shellcheck source=../scripts/human-review-lib.sh
. "$PACK_DIR/scripts/human-review-lib.sh"

# Shared mayor-escalation seam (gm-a73w). Defines the reason-code registry
# (mpr_escalation_label / mpr_is_escalation_code) and the shared dossier-envelope
# emitter (mpr_escalation_dossier_json) used by BOTH the ambiguous-intent and the
# out-of-diff (defer-human) escalation wrappers below, so the two triggers can
# never drift on reason code or dossier shape. Pure helpers; sourcing is a no-op.
# The throttle+mail composer (mpr_escalate_to_mayor) lives below in this file
# because it needs run-scoped globals + escalate_to_human_hold. See
# scripts/escalation-lib.sh, docs/ambiguity-escalation.md, docs/detect-and-escalate.md.
# shellcheck source=../scripts/escalation-lib.sh
. "$PACK_DIR/scripts/escalation-lib.sh"

# Single standing human-hold notice (gm-i3ou0). Pure dedup helpers
# (mpr_hold_notice_path / _should_emit / _write) so escalate_to_human_hold —
# the chokepoint every hold flows through — flags a parked PR ONCE and stays
# quiet on every subsequent re-check of the SAME hold-state (same signature +
# head), instead of re-mailing mayor + re-filing the bead each 30m cooldown.
# The human-hold analog of the re-review delta (gm-h1g5y FIX #1); marker is
# on-disk (holds post nothing to GitHub). Sourcing is a no-op. Also sourced
# directly by tests/test-hold-notice-dedup.sh. See scripts/hold-notice-lib.sh
# and docs/human-hold-dedup.md.
# shellcheck source=../scripts/hold-notice-lib.sh
. "$PACK_DIR/scripts/hold-notice-lib.sh"

# Architectural-significance HARD-HOLD gate (gm-5d2m3). Uses the arch-hold marker
# helpers in hold-notice-lib.sh (sourced just above) and the shared deterministic
# detector in packs/arch-surfaces/. See the lib header + packs/arch-surfaces/README.md.
# shellcheck source=../scripts/arch-hold-lib.sh
. "$PACK_DIR/scripts/arch-hold-lib.sh"

# Post-fix docs-render re-validation + no-op guardrail decision core (gm-eo3rj,
# gm-xhc25). Defines the pure helpers the seam below uses:
#   docs_render_should_revalidate, docs_render_postfix_verdict, docs_render_noop_verdict.
# Under the LIVE DEFAULT veto scope auto-merge-only (operator-blessed 2026-06-07;
# merge-classes is the conservative rollback), a fix-merge that repairs a broken
# Mintlify link is no longer pre-vetoed in review-pr.sh; instead we re-run the
# precheck against the POST-FIX checkout here, hold if the fix didn't fix it, and
# (gm-xhc25) close the PR kindly if the fix emptied it. Also sourced directly by
# tests/test-docs-render-revalidate.sh. See the lib header and docs/docs-render-gate.md.
# shellcheck source=../scripts/docs-render-revalidate-lib.sh
. "$PACK_DIR/scripts/docs-render-revalidate-lib.sh"

# Gate-discovery + complete-failure-set local gate runner (discover_repo_gates,
# run_gates_locally) for the gate-STATE fix loop (gm-3fx1b2, Phase A) AND the
# default fix-executor's fx_gate_check preflight (gm-a14wl4, below) — sourcing
# is defining-only and free either way. Also sourced directly by
# tests/test-gate-discovery.sh.
# shellcheck source=../scripts/gate-discovery-lib.sh
. "$PACK_DIR/scripts/gate-discovery-lib.sh"

# Mechanical repair for gascity's resource-census growth ratchet firing on a
# legitimate fix-executor commit (gm-y56ajm): _fx_census_autofix(gate_dir),
# called from fx_gate_check below when a narrowed local gate check is still
# red on exactly that one gate. Kill switch GC_MPR_CENSUS_AUTOFIX=0. Also
# sourced directly by tests/test-census-autofix.sh. See the lib header and
# scripts/census-autofix.py's module docstring for the full contract.
# shellcheck source=../scripts/census-autofix-lib.sh
. "$PACK_DIR/scripts/census-autofix-lib.sh"

# Maintainer issue cross-reference step (epic gm-tkpor / build gm-tkpor.7). A
# per-PR step that runs AFTER intake/synthesis and is INDEPENDENT of the merge
# decision: for an in-scope PR (gascity only) that doesn't link the issue(s) it
# fixes/relates to, it deep-confirms candidates and writes a maintainer-attributed,
# reference-only "Related to #N" block FOR the contributor (never closing). Pure
# helpers + the issue_xref_run driver; sourcing is defining-only and free when the
# step is disabled or out of scope. Also exposed as `gc maintainer-pr-review
# issue-xref` and unit-tested in tests/test-issue-xref.sh. See docs/issue-xref.md.
# shellcheck source=../scripts/issue-xref-lib.sh
. "$PACK_DIR/scripts/issue-xref-lib.sh"

# Maintainer-commit read-back for verifier context (gm-wujft). Distinguishes a
# GitHub read-after-write LAG from a genuinely missing commit, so a verifier stops
# spending its concern budget on a race it cannot resolve (gastownhall/gascity
# #4490). Pure helpers; sourcing is defining-only. Also sourced directly by
# tests/test-commit-readback.sh. See the lib header for the full failure story.
# shellcheck source=../scripts/commit-readback-lib.sh
. "$PACK_DIR/scripts/commit-readback-lib.sh"

# Push-denial classification + fork-editability preflight (gm-9m53s). A 403 from an
# ORGANIZATION-owned fork was reported as a "transient network/publish" failure and
# held for a maintainer retry that can never succeed — each retry re-running the
# full ensemble. Pure helpers; sourcing is defining-only. Also sourced directly by
# tests/test-push-denial.sh. See the lib header for the full failure story.
# shellcheck source=../scripts/push-denial-lib.sh
. "$PACK_DIR/scripts/push-denial-lib.sh"

# Diagnosis for a review pass that produced no decision (gm-lczoe). "review-pr did
# not return a run directory" was the only signal the fleet's whole PR pipeline was
# down on a synthesis-model weekly cap — it named plumbing for a quota problem.
# Pure helpers; sourcing is defining-only. Also sourced directly by
# tests/test-review-failure.sh.
# shellcheck source=../scripts/review-failure-lib.sh
. "$PACK_DIR/scripts/review-failure-lib.sh"

# shellcheck source=../scripts/payload-ceiling-lib.sh
# The too-large ceiling and the contributor message it produces.
. "$PACK_DIR/scripts/payload-ceiling-lib.sh"

# Human-pinned single-reviewer verdict (gm-vg294). Reads ONE reviewer's recorded
# intake back out of a completed run dir so `--use-verdict <reviewer>` can act on
# the side a human picked, instead of re-running the ensemble to re-derive the
# same straddle it already escalated. Pure helpers; sourcing is defining-only and
# free when the flag is unset. Also sourced directly by
# tests/test-pinned-verdict.sh. See docs/pinned-verdict.md.
# shellcheck source=../scripts/pinned-verdict-lib.sh
. "$PACK_DIR/scripts/pinned-verdict-lib.sh"

# bd on PATH for every subprocess this script spawns (gm-fx5quf), including
# the pre-push hook git invokes for the fix executor / gate-loop / rebase
# throwaway clones below. Must run before the first of those clones exists;
# right after sourcing, ahead of all argument parsing, is the simplest place
# that is unconditionally true. See scripts/bd-path-lib.sh for the failure
# this prevents.
# shellcheck source=../scripts/bd-path-lib.sh
. "$PACK_DIR/scripts/bd-path-lib.sh"
mpr_ensure_bd_on_path

# Fail-closed hold for a stack-sourced verdict whose CodeQL/docs-render
# post-synthesis veto was never evaluated (gm-btjtj4, interim guard for
# gm-moc1cj). Pure helper; sourcing is defining-only. Also sourced directly
# by tests/test-stack-veto-guard.sh.
# shellcheck source=../scripts/stack-veto-guard-lib.sh
. "$PACK_DIR/scripts/stack-veto-guard-lib.sh"

usage() {
    cat <<'EOF'
Usage:
  gc maintainer-pr-review run-pr --pr <number-or-url> [--repo owner/repo]
                                 [--codex-model gpt-5.6-sol]
                                 [--claude-model 'claude-opus-5[1m]']
                                 [--synthesis-model 'claude-opus-5[1m]']
                                 [--no-merge]
                                 [--superseded-by <pr-or-commit>]
                                 [--use-verdict qwen|claude|codex]
                                 [--pin-run-dir <run-dir>] [--pin-stale-ok]
                                 [--allow-draft]

Runs review-pr to get a decision, then takes the action implied by the
category. Honors the per-repo policy (labels, auto-merge). On fix-merge or
cherry-pick, runs the fix executor on a checkout and verifies before
publishing.

--allow-draft
    Review a draft PR anyway. By default run-pr refuses a draft before intake
    -- no ensemble spent, nothing posted (operator ruling 2026-09-12: "we
    should not be reviewing drafts in general. we assume the author will
    publish when it's ready for review."). The autonomous queue never needs
    this (its own scope filter already excludes drafts) and may not carry it
    -- refused if GC_MPR_QUEUE_RUN=1. Operator/mayor only.

--use-verdict <reviewer>
    Act on ONE recorded reviewer's verdict instead of running a fresh ensemble.
    For a split the ensemble already escalated: the human picks a side, and this
    executes it. No intake, no synthesis, no model call before dispatch — the
    chosen reviewer's category and fix plan are read from the last run dir that
    recorded them, and the normal fix executor -> verifier -> publish path runs.

    Operator/mayor only. The autonomous queue may not pin a verdict for itself
    (that would let the ensemble bless itself), and the pin is refused if the PR
    head has moved since the verdict was recorded — see --pin-stale-ok.

    Usual sequence for a held, split PR:
      gc maintainer-pr-review clear-hold --repo R --pr N     # bless
      gc maintainer-pr-review run-pr --repo R --pr N --use-verdict claude

--pin-run-dir <run-dir>
    Pin from THIS run dir rather than the newest one carrying that reviewer's
    verdict. Use when you have read a specific run and want that exact reading.

--pin-stale-ok
    Allow a pin whose recorded head is not the PR's current head. Off by default:
    a verdict describes the code it read, and acting on it after the contributor
    has pushed applies a plan to a diff nobody reviewed. Recorded in provenance.
EOF
}

PR_ARG=""
REPO_ARG="gastownhall/gascity"
CODEX_MODEL="gpt-5.6-sol"
CLAUDE_MODEL="claude-opus-5[1m]"
# Empty = "let review-pr use its own default". run-pr only FORWARDS this; it does
# not own the default, so the two scripts cannot drift (gm-lczoe).
SYNTHESIS_MODEL=""
NO_MERGE="false"
SUPERSEDED_BY=""
# Human-pinned verdict (gm-vg294). Empty = normal fresh-ensemble run.
USE_VERDICT=""
PIN_RUN_DIR=""
PIN_STALE_OK="false"
# Operator-only escape hatch for the draft gate below (gm-5o725f). Empty/false
# = normal behavior (refuse a draft before intake, before any spend).
ALLOW_DRAFT="false"
FIX_EXECUTOR_TIMEOUT="${FIX_EXECUTOR_TIMEOUT:-1800}"
VERIFIER_TIMEOUT="${VERIFIER_TIMEOUT:-600}"
DEEP_REVIEW_TIMEOUT="${DEEP_REVIEW_TIMEOUT:-900}"

# Fail-fast default for every sub-step claude call (fix-executor, deep-review,
# issue-xref, verifier). Each site reads ${CLAUDE_FALLBACK_MODE:-local}; the
# "local" default silently routes a transient cloud 429 to the local Qwen — a
# model that can't handle mpr's large prompts — hanging until that step's (long)
# timeout, then failing empty (the 2026-07-04/05 cascade; #3933 executor_failed).
# Flip the orchestrator-wide default to fail-fast so a 429 surfaces immediately;
# the queue re-picks the PR next tick on a FRESH clone (safe for the
# state-mutating executor) and the global concurrency cap keeps 429s rare.
# Intake+synthesis carry their own fail-fast + inline retry (review-pr.sh).
# OFClient's intentional claude->local-qwen routing uses ANTHROPIC_BASE_URL, a
# separate mechanism, and is unaffected. Override: CLAUDE_FALLBACK_MODE=local.
export CLAUDE_FALLBACK_MODE="${CLAUDE_FALLBACK_MODE:-fail}"

# Set by run_fix_executor when it refuses an oversized input (return code 2);
# the fix-merge dispatch reads it as the human-hold reason (gm-au1pnl).
FIX_EXECUTOR_TOO_LARGE_DETAIL=""

# Set by escalate_to_human_hold (the hold chokepoint): "true" when this run
# actually emitted the human-hold notification, "false" when the standing-notice
# dedup suppressed it because the hold-state was unchanged (same signature +
# head). mpr_escalate_to_mayor reads it to decide whether to ALSO send its rich
# follow-up mail. Defaults to "true" so any path that doesn't compute it fails
# OPEN (notifies). (gm-i3ou0)
MPR_HOLD_NOTICE_EMIT="true"

# Stack-walking guard. When a stacked PR triggers recursive run-pr on its
# parent, GC_MPR_STACK_DEPTH increments. We cap to avoid runaway recursion
# on cycles or absurdly tall stacks.
STACK_DEPTH="${GC_MPR_STACK_DEPTH:-0}"
MAX_STACK_DEPTH="${GC_MPR_MAX_STACK_DEPTH:-5}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pr) PR_ARG="${2:-}"; shift 2 ;;
        --repo) REPO_ARG="${2:-}"; shift 2 ;;
        --codex-model) CODEX_MODEL="${2:-}"; shift 2 ;;
        --claude-model) CLAUDE_MODEL="${2:-}"; shift 2 ;;
        --synthesis-model) SYNTHESIS_MODEL="${2:-}"; shift 2 ;;
        --no-merge) NO_MERGE="true"; shift ;;
        --superseded-by) SUPERSEDED_BY="${2:-}"; shift 2 ;;
        --use-verdict) USE_VERDICT="${2:-}"; shift 2 ;;
        --pin-run-dir) PIN_RUN_DIR="${2:-}"; shift 2 ;;
        --pin-stale-ok) PIN_STALE_OK="true"; shift ;;
        --allow-draft) ALLOW_DRAFT="true"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ -z "$PR_ARG" ]]; then
    echo "--pr is required" >&2
    exit 2
fi

# ---------------- pinned-verdict argument validation (gm-vg294) ----------------
# Argument-shape checks only; the guards that need live PR state (head match,
# reviewer actually spoke) run in prepare_pinned_run below, after the run lock.
if [[ -n "$USE_VERDICT" ]]; then
    if ! mpr_pin_valid_reviewer "$USE_VERDICT"; then
        echo "--use-verdict must name one of the ensemble reviewers: ${MPR_PIN_REVIEWERS// /, } (got '$USE_VERDICT')" >&2
        exit 2
    fi
    # A pinned verdict is a HUMAN decision about a split the ensemble could not
    # resolve. If the autonomous queue could pin one, the ensemble would be
    # choosing which of its own members to believe — self-blessing, which is the
    # property the arch-hold gate exists to prevent and which no amount of care
    # downstream can restore. There is deliberately no override env for this one.
    if [[ "${GC_MPR_QUEUE_RUN:-0}" == "1" ]]; then
        echo "[run-pr] gm-vg294: refusing --use-verdict from the autonomous queue. Pinning a reviewer is a human judgment about a split the ensemble already escalated; the queue selecting one for itself would let the ensemble bless its own verdict. Run it as the operator/mayor." >&2
        exit 2
    fi
elif [[ -n "$PIN_RUN_DIR" || "$PIN_STALE_OK" == "true" ]]; then
    echo "--pin-run-dir / --pin-stale-ok are only meaningful with --use-verdict" >&2
    exit 2
fi

# ---------------- resolve PR target up-front (needed for stack handling) ----------------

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
# Hard stop: mpr only reviews repos we MAINTAIN. On a non-maintained repo
# (is_maintained_repo=false in repo-policy.py) we refuse here — before any
# gh fetch, ensemble, synthesis, or comment. We are contributors, not
# maintainers, on those repos; inserting ourselves into their review process
# isn't our place, and it burns qwen+claude+codex tokens for work we
# shouldn't do. Operator 2026-05-19: "why are we querying beads at all? it's
# not our place to review beads code at all."
#
# publish-review.sh keeps its is_maintained_repo OUTPUT gate as
# defense-in-depth, but this entry gate means it should never see a
# non-maintained repo. Override for local experimentation only:
# GC_MPR_ALLOW_UNMAINTAINED=1.
POLICY_JSON="$(python3 "$PACK_DIR/scripts/repo-policy.py" "$REPO_FULL" 2>/dev/null || echo '{}')"
IS_DENIED_REPO="$(jq -r '.is_denied_repo // false' <<<"$POLICY_JSON" 2>/dev/null || echo "false")"
if [[ "$IS_DENIED_REPO" == "true" ]]; then
    echo "[run-pr] $REPO_FULL is in the mpr DENY_REPOS list — refusing entirely (GC_MPR_ALLOW_UNMAINTAINED does NOT bypass deny)." >&2
    exit 4
fi
IS_MAINTAINED_REPO="$(jq -r '.is_maintained_repo // false' <<<"$POLICY_JSON" 2>/dev/null || echo "false")"
if [[ "$IS_MAINTAINED_REPO" != "true" && "${GC_MPR_ALLOW_UNMAINTAINED:-0}" != "1" ]]; then
    echo "[run-pr] $REPO_FULL is not in maintained scope; mpr does not review here (set GC_MPR_ALLOW_UNMAINTAINED=1 to override). Refusing before any network call." >&2
    exit 3
fi
# Read here (not just in publish-review.sh) so escalate_to_human_hold can clear
# a stale merge-queued label itself on a hold — see gm-y4gs6z below. Empty for
# any repo with labels_enabled=false; label_add/remove callers already treat
# an empty label name as a no-op, so no separate LABELS_ENABLED plumbing is
# needed here.
MERGE_QUEUED_LABEL="$(jq -r '.merge_queued_label // ""' <<<"$POLICY_JSON" 2>/dev/null || echo "")"

# ---------------- caller authority (operator directive 2026-06-16) ----------------
# mpr (PR review + merge) is run ONLY by the mayor or the autonomous review queue.
# A rig agent — reviewer, builder, validator, deployer — must NEVER run mpr: doing
# so conflates a rig role with PR-merge authority (the gascity/reviewer auto-merged
# #3549 exactly this way). Canonical flow: builder -> validator -> builder ->
# reviewer (re-routes if wrong) -> deployer (opens the PR) -> mpr (mayor/queue) merges.
# Allowed callers:
#   - the autonomous queue: scripts/order-review-queue.py exports GC_MPR_QUEUE_RUN=1
#   - the mayor session: GC_TEMPLATE=mayor (or GC_AGENT=mayor)
#   - a plain operator shell: no GC_TEMPLATE set
# Operator-only override (e.g. local debugging): GC_MPR_ALLOW_ANY_CALLER=1.
if [[ "${GC_MPR_QUEUE_RUN:-0}" != "1" \
   && "${GC_TEMPLATE:-}" != "mayor" \
   && "${GC_AGENT:-}" != "mayor" \
   && -n "${GC_TEMPLATE:-}" \
   && "${GC_MPR_ALLOW_ANY_CALLER:-0}" != "1" ]]; then
    echo "[run-pr] refusing: maintainer-pr-review runs only via the mayor or the autonomous queue; a rig agent (GC_TEMPLATE='${GC_TEMPLATE:-}', GC_AGENT='${GC_AGENT:-}') must route PR review/merge to mayor (operator directive 2026-06-16). Override: GC_MPR_ALLOW_ANY_CALLER=1." >&2
    exit 3
fi

# ---------------- draft gate (operator ruling 2026-09-12, gm-5o725f) ----------------
# Verbatim, Discord msg 1548147695548375201, 2026-09-12 01:47Z: "we should not
# be reviewing drafts in general. we assume the author will publish when it's
# ready for review." Prompted by gastownhall/gascity#3181: a maintainer's own
# direct run-pr invocation (an "E4 runner" run, bypassing the queue entirely)
# reviewed a draft and posted a merge-promise it then had to walk back. The
# queue's own scope filter (pr_in_scope() in order-review-queue.py) already
# excludes drafts from dispatch and re-derives isDraft fresh from live GitHub
# state every tick -- so a reviewed PR turned back to draft simply stops being
# selected, and starts again the moment it's marked ready. That leaves exactly
# one gap: THIS script, invoked directly on a PR number/URL rather than through
# the queue. Close it here, as early as possible -- before the run-lock/
# concurrency slot, before the arch-hold/org-fork probes, and before
# handle_stack (which can rebase and FORCE-PUSH the PR branch) -- so a draft
# costs nothing: no lock/slot held, no branch touched, no ensemble spent, no
# comment or review posted. One cheap `gh pr view` replaces all of that.
#
# --allow-draft is the sole override, operator-only: the queue never needs it
# (it never selects a draft to begin with), so a queue run asking for it means
# something upstream is already wrong, not that this draft should be reviewed.
if [[ "$ALLOW_DRAFT" == "true" && "${GC_MPR_QUEUE_RUN:-0}" == "1" ]]; then
    echo "[run-pr] refusing: --allow-draft from the autonomous queue. The queue never selects a draft PR (pr_in_scope in order-review-queue.py); an override arriving with GC_MPR_QUEUE_RUN=1 means something upstream is wrong, not that this draft should be reviewed now. Operator/mayor only." >&2
    exit 2
fi
if [[ "$ALLOW_DRAFT" != "true" ]]; then
    MPR_DRAFT_PROBE="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json isDraft --jq '.isDraft // false' 2>/dev/null || echo "false")"
    if [[ "$MPR_DRAFT_PROBE" == "true" ]]; then
        echo "[run-pr] $REPO_FULL#$PR_NUMBER is a draft; refusing before intake (operator ruling 2026-09-12, gm-5o725f) -- no ensemble spent, nothing posted. It re-enters review normally once marked ready. Override (operator only): --allow-draft." >&2
        exit 14
    fi
fi

# ---------------- per-PR run lock (gm-68f0gw) ----------------
# At most one LIVE run-pr per PR. Two concurrent runs on the same PR (queue
# TOCTOU, cooldown overlap with timeout>interval, or a manual run racing the
# queue) once held a PR that had already merged: gascity#1149, run-dirs
# 20260522T161240Z + ...161257Z, 17s apart. Acquire here — after the
# maintained-repo gate (never lock repos we won't review) and before any
# fetch/clone/ensemble work. Held for the rest of this process via
# $MPR_RUN_LOCK_FD; flock(2) releases it automatically on exit, even on crash
# or `timeout` SIGKILL, so no stale lock can wedge a PR. The lock path tracks
# ARTIFACT_ROOT (same default + env as review-pr.sh), so every automated spawn
# (all share cwd=CITY) resolves the same lock. Override: GC_MPR_NO_RUN_LOCK=1
# (tests / deliberate local concurrency).
#
# MPR_RUN_LOCK_FD holds the open lock descriptor for the rest of the process —
# it is assigned by name (nameref out-param) inside mpr_acquire_run_lock and is
# intentionally not read again here: keeping the FD open IS the lock, and the
# kernel drops it on exit. shellcheck can't see the cross-file nameref write.
# shellcheck disable=SC2034
MPR_RUN_LOCK_FD=""
if [[ "${GC_MPR_NO_RUN_LOCK:-0}" != "1" ]]; then
    MPR_RUN_LOCK_FILE="$(mpr_run_lock_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$OWNER" "$REPO_NAME" "$PR_NUMBER")"
    if ! mpr_acquire_run_lock "$MPR_RUN_LOCK_FILE" MPR_RUN_LOCK_FD "$REPO_FULL#$PR_NUMBER"; then
        # Before giving up, try to reclaim (gm-uapvs). A lock whose acquirer is
        # DEAD is held only by orphaned children of a run that will never
        # finish — nothing will ever consume their output — and nothing else
        # bounds how long they keep this PR hostage. The reclaim refuses unless
        # every one of its preconditions holds, so the ordinary "someone else is
        # genuinely running" case falls straight through to the refusal below.
        # Disable with GC_MPR_NO_LOCK_REAP=1.
        if [[ "${GC_MPR_NO_LOCK_REAP:-0}" == "1" ]] \
           || ! mpr_reclaim_orphaned_run_lock "$MPR_RUN_LOCK_FILE" MPR_RUN_LOCK_FD "$REPO_FULL#$PR_NUMBER"; then
            # Describe the VERIFIED holder, never the pid recorded in the file:
            # flock belongs to the open file description, so a child that
            # inherited the descriptor keeps the lock after its parent dies, and
            # the recorded pid is then dead while the lock is genuinely held
            # (gm-9b1ej, #4658).
            _mpr_denial="$(mpr_describe_run_lock_denial "$MPR_RUN_LOCK_FILE")"
            echo "[run-pr] PR #$PR_NUMBER ($REPO_FULL) already has an in-flight run (held by ${_mpr_denial:-another process}); skipping this duplicate. lock: $MPR_RUN_LOCK_FILE" >&2
            if [[ "$_mpr_denial" == *"inherited descriptor"* ]]; then
                echo "[run-pr] NOTE: inherited-descriptor leak (gm-9b1ej) — a child outlived the run that took this lock. Do NOT rm the lock file: the next run would flock a fresh inode and two runs could then execute on this PR (gascity#1149). Inspect the holders with: fuser -v $MPR_RUN_LOCK_FILE" >&2
            fi
            # Exit 75 (EX_TEMPFAIL), NOT a plain failure and NOT success: the queue
            # dispatcher (order-review-queue.py SKIP_DUPLICATE_RUN) special-cases
            # this code to leave the PR's state completely untouched — no
            # dead-letter (which a generic non-zero exit would trigger) and no
            # processed marker (which exit 0 would let a stale empty decision stick
            # if the winner's dispatcher died). The WINNING run owns the outcome.
            # Manual callers: 75 == "already in flight, try later".
            exit 75
        fi
    fi
fi

# ---------------- global concurrency cap (bound citywide concurrent runs) ----------------
# The per-PR lock above only stops SAME-PR doubles. A burst of DISTINCT-PR runs
# still (a) overloads cloud rate limits -> 429 fallthrough cascades, and (b) on
# the Strix Halo APU (CPU+GPU share one power/thermal budget) pegs the CPU and
# starves the local-qwen GPU of the boost headroom it needs -> qwen crawls ->
# timeouts. Cap total concurrent run-pr processes; excess exit 75 (EX_TEMPFAIL)
# so the dispatcher re-picks them next tick, exactly like a duplicate.
# Override: GC_MPR_NO_GLOBAL_CAP=1; tune concurrency: MPR_MAX_CONCURRENT (default 2).
# shellcheck disable=SC2034
MPR_GLOBAL_SLOT_FD=""
if [[ "${GC_MPR_NO_GLOBAL_CAP:-0}" != "1" ]]; then
    _mpr_slot_dir="${ARTIFACT_ROOT:-.gc/maintainer-pr-review}/.run-slots"
    if ! mpr_acquire_global_slot "$_mpr_slot_dir" "${MPR_MAX_CONCURRENT:-2}" MPR_GLOBAL_SLOT_FD; then
        # Slots leak the same way per-PR locks do (gm-uapvs), and a leaked slot
        # is worse: it lowers the cap for the whole city permanently, so enough
        # of them stop mpr entirely. Sweep for orphans before deferring.
        if [[ "${GC_MPR_NO_LOCK_REAP:-0}" == "1" ]] \
           || ! mpr_reclaim_orphaned_global_slot "$_mpr_slot_dir" "${MPR_MAX_CONCURRENT:-2}" MPR_GLOBAL_SLOT_FD; then
            echo "[run-pr] global mpr concurrency cap (${MPR_MAX_CONCURRENT:-2}) reached; deferring ${REPO_FULL}#${PR_NUMBER} to next tick." >&2
            exit 75
        fi
    fi
fi

# ---------------- pre-ensemble arch-hold short-circuit (gm-zgdcz) ----------------
# A PR already under a standing arch-hold whose head is UNCHANGED needs no fresh
# review: the full ensemble (qwen + opus + codex + synthesis = 4 model runs) would
# only re-derive a verdict the un-overridable marker overrides at the action gate
# below anyway. OakfernStudios/OFClient#1943 ran 8 ensembles in ~27h on one head
# exactly this way. Skip the ensemble HERE — before handle_stack / fetch / review,
# mirroring the gate's "never touch a held PR's branch" placement — reuse the prior
# run dir, and re-affirm the hold so it keeps standing. The single cheap `gh pr view`
# replaces the whole ensemble. A CHANGED head falls through to a normal review (the
# gate re-holds via the same marker), as does any uncertainty (empty live head, no
# prior run dir): fail toward doing the real review. Override: GC_MPR_NO_ARCHHOLD_SKIP=1.
if [[ "${GC_MPR_NO_ARCHHOLD_SKIP:-0}" != "1" ]]; then
    _ah_marker="$(mpr_arch_hold_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$OWNER" "$REPO_NAME" "$PR_NUMBER")"
    if mpr_arch_hold_active "$_ah_marker"; then
        _ah_live_sha="$(gh pr view "$PR_NUMBER" -R "$REPO_FULL" --json headRefOid --jq '.headRefOid' 2>/dev/null || echo "")"
        _ah_prev_run="$(cd "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}/${OWNER}-${REPO_NAME}/pr-${PR_NUMBER}/runs/latest" 2>/dev/null && pwd -P || echo "")"
        if mpr_arch_hold_skip_ensemble "$_ah_marker" "$_ah_live_sha" && [[ -n "$_ah_prev_run" && -d "$_ah_prev_run" ]]; then
            mpr_arch_hold_set "$_ah_marker" "$_ah_live_sha" \
                "$(jq -r '.summary // ""' "$_ah_marker" 2>/dev/null || echo "")" \
                "$(jq -r '(.metric_ids // []) | join(",")' "$_ah_marker" 2>/dev/null || echo "")"
            echo "[run-pr] gm-zgdcz: ${REPO_FULL}#${PR_NUMBER} under a standing arch-hold on the current head (${_ah_live_sha:0:9}); skipping the ensemble re-run, re-affirming the hold. Reusing prior run: $_ah_prev_run" >&2
            echo "$_ah_prev_run"
            exit 0
        fi
        # Not skipping despite an active marker. When the head is UNCHANGED, the
        # reason is gm-ehl3j Finding A: this is an ensemble-informed (M4-only) hold
        # whose stamped gate_version no longer matches the gate we run, so the stale
        # verdict must be re-derived THROUGH the ensemble. Say so — otherwise a
        # re-review of a held PR looks indistinguishable from the skip path failing.
        if [[ -n "$_ah_live_sha" ]] \
           && [[ "$(jq -r '.head_sha // empty' "$_ah_marker" 2>/dev/null || echo "")" == "$_ah_live_sha" ]]; then
            echo "[run-pr] gm-ehl3j: ${REPO_FULL}#${PR_NUMBER} is held on an UNCHANGED head but by a superseded gate (marker gate_version='$(jq -r '.gate_version // "<none>"' "$_ah_marker" 2>/dev/null || echo "<none>")', current='$(mpr_arch_gate_version)'); re-running the ensemble so the current gate decides. The hold stands unless the gate clears it." >&2
        fi
    fi
fi

# ---------------- pre-ensemble org-fork gate (gm-6tmhd) ----------------
# GitHub does not grant maintainers write access to ORGANIZATION-owned forks, and
# reports maintainerCanModify=true on exactly those PRs. gm-9m53s added a check for
# this, but placed it inside `case "$CATEGORY" in fix-merge|cherry-pick)` far below
# — and CATEGORY is synthesis OUTPUT, so the full ensemble has already been spent
# by the time it runs. It saves the executor pass and nothing before it.
#
# The cost that leaves on the table, measured on gastownhall/gascity#3961: TWO
# complete ensembles (qwen + claude + codex) on the IDENTICAL head 07905067c8,
# 57 minutes apart, each ending in the same PERMANENT preflight hold. Nobody
# retried anything — that is just what the queue does with a live contributor PR.
#
# So the check moves here, beside the arch-hold short-circuit (gm-zgdcz) and for
# the same reason: BEFORE handle_stack / fetch / review, where two cheap `gh` calls
# can replace four model runs. Two outcomes, and the split matters:
#
#   UNCHANGED head + standing push-hold + same fork owner
#       -> nothing a re-review could discover has changed. Skip the ensemble,
#          re-affirm the marker, reuse the prior run dir. This is the #3961 case.
#   CHANGED head (or first sighting)
#       -> the contributor pushed NEW CODE and it deserves a real review even on a
#          fork we cannot push to. Run the full ensemble — but export
#          MPR_FIX_MERGE_UNAVAILABLE so review-pr.sh can tell synthesis that
#          fix-merge cannot land, turning a verdict we would refuse into a
#          request-changes that spells the fix out for the contributor.
#
# `unknown` from the availability probe deliberately proceeds as an ordinary PR:
# a flaky API lookup must never silence a contributor's review or mislabel a
# perfectly pushable fork. Override: GC_MPR_NO_ORGFORK_GATE=1.
if [[ "${GC_MPR_NO_ORGFORK_GATE:-0}" != "1" ]]; then
    _of_marker="$(mpr_push_hold_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$OWNER" "$REPO_NAME" "$PR_NUMBER")"
    _of_avail="$(mpr_maintainer_push_available "$REPO_FULL" "$PR_NUMBER")"
    if [[ "$_of_avail" == "unavailable_org_fork" ]]; then
        # ONE view for both fields. This gate runs on every mpr run city-wide, so
        # the cheap path stays cheap: a same-repo PR costs a single `gh pr view`
        # inside mpr_maintainer_push_available and never reaches here at all.
        _of_view="$(gh pr view "$PR_NUMBER" -R "$REPO_FULL" \
            --json headRefOid,headRepositoryOwner 2>/dev/null || echo '')"
        _of_live_sha="$(jq -r '.headRefOid // empty' <<<"$_of_view" 2>/dev/null || echo "")"
        _of_owner="$(jq -r '.headRepositoryOwner.login // empty' <<<"$_of_view" 2>/dev/null || echo "")"
        _of_prev_run="$(cd "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}/${OWNER}-${REPO_NAME}/pr-${PR_NUMBER}/runs/latest" 2>/dev/null && pwd -P || echo "")"
        # PRs already sitting in a push-denied hold when this gate shipped have no
        # marker yet, and would each pay one more full ensemble before the skip
        # path could ever engage — the exact cost this gate exists to remove.
        # Adopt the standing hold from the prior run dir instead, but only when it
        # is a push denial recorded at THIS head.
        if ! mpr_push_hold_active "$_of_marker"; then
            mpr_push_hold_adopt_prior_run "$_of_marker" "$_of_prev_run" "$_of_live_sha" "$_of_owner" \
                && echo "[run-pr] gm-6tmhd: adopted the standing push-denied hold on ${REPO_FULL}#${PR_NUMBER} from $_of_prev_run — no marker existed yet, and re-deriving it would cost a full ensemble." >&2
        fi
        if mpr_push_hold_skip_ensemble "$_of_marker" "$_of_live_sha" "$_of_owner" \
           && [[ -n "$_of_prev_run" && -d "$_of_prev_run" ]]; then
            mpr_push_hold_set "$_of_marker" "$_of_live_sha" "$_of_owner"
            echo "[run-pr] gm-6tmhd: ${REPO_FULL}#${PR_NUMBER} head fork '${_of_owner}' is an ORGANIZATION and the head is unchanged (${_of_live_sha:0:9}); fix-merge cannot land and no re-review can change that. Skipping the ensemble, re-affirming the push-hold. Reusing prior run: $_of_prev_run" >&2
            echo "$_of_prev_run"
            exit 0
        fi
        # Falling through to a real review. Record/refresh the marker NOW rather
        # than after synthesis: if this run dies mid-ensemble, the next one must
        # still be able to recognise the standing hold instead of starting over.
        mpr_push_hold_set "$_of_marker" "$_of_live_sha" "$_of_owner"
        export MPR_FIX_MERGE_UNAVAILABLE=1
        export MPR_FIX_MERGE_UNAVAILABLE_OWNER="$_of_owner"
        echo "[run-pr] gm-6tmhd: ${REPO_FULL}#${PR_NUMBER} head fork '${_of_owner}' is an ORGANIZATION — fix-merge/cherry-pick cannot land. Reviewing normally with those categories withdrawn from synthesis." >&2
    elif mpr_push_hold_active "$_of_marker"; then
        # The fork is pushable now but a hold is on file: the PR was re-pointed at
        # a personal fork, or the org transferred it. Clear it — a stale push-hold
        # would keep suppressing fix-merge on a PR we can push to perfectly well.
        mpr_push_hold_clear "$_of_marker"
        echo "[run-pr] gm-6tmhd: ${REPO_FULL}#${PR_NUMBER} carries a push-hold but the head fork is pushable again (probe: $_of_avail); clearing the stale hold." >&2
    fi
fi

# ---------------- per-repo review-routing policy ----------------
# OFClient: route all Claude calls to the local Qwen3-Coder llama-server.
# Decision by user mayor 2026-05-12 — the OFClient review quality bar
# can tolerate qwen, and the cloud Opus burn for MPR over its many open
# PRs was outsized vs the operational value. Setting ANTHROPIC_BASE_URL
# here propagates to every subprocess claude (intake / synthesis /
# fix-executor / verifier / deep-review) so the whole pipeline runs
# against local qwen at zero cloud token cost. The claude-fallback
# proxy is bypassed entirely on this path.
#
# Override: set GC_MPR_FORCE_CLOUD=1 to ignore this routing (e.g. for
# the rare OFClient PR where opus quality is required).
if [[ "$REPO_FULL" == "OakfernStudios/OFClient" && "${GC_MPR_FORCE_CLOUD:-0}" != "1" ]]; then
    export ANTHROPIC_BASE_URL="${CLAUDE_FALLBACK_LOCAL_URL:-http://127.0.0.1:8080}"
    echo "[run-pr] OFClient repo: routing all claude calls to local qwen ($ANTHROPIC_BASE_URL); set GC_MPR_FORCE_CLOUD=1 to override" >&2
fi

# ---------------- git committer identity ----------------
# The clones we make for rebase / fix-executor don't inherit a global git
# config (especially under systemd or sandboxed HOMEs). Set committer
# identity via env so every `git rebase` / `git commit` we do as the
# maintainer succeeds. Override via env if caller wants different identity.
if [[ -z "${GIT_COMMITTER_EMAIL:-}" ]]; then
    GIT_COMMITTER_EMAIL=$(gh api user --jq '.email // empty' 2>/dev/null)
    if [[ -z "$GIT_COMMITTER_EMAIL" ]]; then
        AUTHED_LOGIN=$(gh api user --jq '.login // empty' 2>/dev/null)
        GIT_COMMITTER_EMAIL="${AUTHED_LOGIN:-noreply}@users.noreply.github.com"
    fi
    export GIT_COMMITTER_EMAIL
fi
if [[ -z "${GIT_COMMITTER_NAME:-}" ]]; then
    GIT_COMMITTER_NAME=$(gh api user --jq '.name // .login // empty' 2>/dev/null)
    if [[ -z "$GIT_COMMITTER_NAME" ]]; then
        GIT_COMMITTER_NAME="maintainer-bot"
    fi
    export GIT_COMMITTER_NAME
fi
# `git rebase` also requires GIT_AUTHOR_* when rewriting commits; default
# to the same identity unless callers set their own.
export GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-$GIT_COMMITTER_EMAIL}"
export GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-$GIT_COMMITTER_NAME}"

# ---------------- throwaway clone work-root (gm-wisp-y2laps / gm-jfqqz) -------
#
# mpr_work_root: directory under which the throwaway FULL clones live — the stack
# rebase, the conflict rebase, and the fix-merge executor all `git clone` into a
# `$(mpr_work_root)/gc-maintainer-*.<pr>.XXXXXX` dir. It DEFAULTS to a NON-tmpfs
# partition. On this city /tmp is tmpfs (RAM-backed) and is reaped under memory
# pressure — which aborted a fix-merge mid-build (gascity#1824). /var/tmp is
# disk-backed (FHS: the canonical large-temp dir, survives reboots), so a full
# /tmp can no longer kill an in-flight maintainer build. MPR_WORK_ROOT overrides
# (the same knob extract-supersede.sh uses). We deliberately do NOT fall back to
# $TMPDIR by default: it commonly points at the tmpfs /tmp, which is exactly what
# we are avoiding — MPR_WORK_ROOT is the seam for a custom directory.
mpr_work_root() {
    local root="${MPR_WORK_ROOT:-}"
    if [[ -z "$root" ]]; then
        if [[ -d /var/tmp && -w /var/tmp ]]; then root="/var/tmp"; else root="${TMPDIR:-/tmp}"; fi
    fi
    mkdir -p "$root" 2>/dev/null || true
    mpr_sweep_stale_work_dirs "${root%/}"
    printf '%s' "${root%/}"
}

# mpr_sweep_stale_work_dirs <root>: best-effort reap of leftover throwaway clone
# dirs older than GC_MPR_WORK_TTL_MIN minutes (default 720 = 12h). Each clone is
# normally removed by its creator, but a run KILLED mid-build (e.g. SIGKILL when
# /tmp filled, or a wall-clock timeout) skips that cleanup and leaks the dir — 7
# had piled up since 2026-05-31 (gm-wisp-y2laps). A SIGKILL can't be trapped, so
# a sweep — not an EXIT trap — is the correct mechanism. Runs at most once per
# process; never aborts the run. 12h is far longer than any in-flight clone, so
# concurrent runs are never disturbed.
mpr_sweep_stale_work_dirs() {
    [[ -n "${_MPR_WORK_SWEPT:-}" ]] && return 0
    _MPR_WORK_SWEPT=1
    local root="$1" ttl="${GC_MPR_WORK_TTL_MIN:-720}"
    [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=720
    [[ -d "$root" ]] || return 0
    local stale
    stale="$(find "$root" -maxdepth 1 -type d \
                \( -name 'gc-maintainer-fix.*' -o -name 'gc-maintainer-rebase.*' \
                   -o -name 'gc-maintainer-rebase-conflict.*' \
                   -o -name 'gc-maintainer-docsrevalidate.*' \) \
                -mmin "+$ttl" 2>/dev/null || true)"
    if [[ -n "$stale" ]]; then
        local n; n="$(printf '%s\n' "$stale" | grep -c .)"
        printf '%s\n' "$stale" | xargs -r rm -rf 2>/dev/null || true
        echo "[mpr] swept $n stale maintainer clone dir(s) (> ${ttl}m old) from $root" >&2
    fi

    # gm-rs9w6: gc-maintainer-held.* dirs are deliberately NOT in the list above.
    # Each one holds a verified maintainer commit whose push failed, retained so
    # the fix is not destroyed the way #4760's and #4680's were. They still expire
    # — an unbounded retention is just a slower leak — but on their own much
    # longer clock, long enough for a human to act on the hold notice.
    local held_ttl="${GC_MPR_HELD_TTL_MIN:-20160}"   # 14 days
    [[ "$held_ttl" =~ ^[0-9]+$ ]] || held_ttl=20160
    local held_stale
    held_stale="$(find "$root" -maxdepth 1 -type d -name 'gc-maintainer-held.*' \
                    -mmin "+$held_ttl" 2>/dev/null || true)"
    if [[ -n "$held_stale" ]]; then
        local hn; hn="$(printf '%s\n' "$held_stale" | grep -c .)"
        printf '%s\n' "$held_stale" | xargs -r rm -rf 2>/dev/null || true
        echo "[mpr] swept $hn HELD maintainer clone dir(s) (> ${held_ttl}m old) from $root" >&2
    fi
    return 0
}

# mpr_bank_unpushed_commit <run_dir> <base_sha>
#   gm-rs9w6: the fix executor commits INSIDE a throwaway clone and the caller
#   does `rm -rf "$tmpdir"` unconditionally — including when the push failed. So
#   on every push_failed the verified maintainer commit was destroyed
#   milliseconds after being created, while the hold notice went on citing its
#   SHA. Confirmed dead on #4760 (8ec8cdbf1a9e) and #4680 (04503cd244f9): git
#   answers "malformed object name" for both. A full ensemble pass — intake x3 +
#   synthesis + executor + verifier — was spent producing an artifact we deleted.
#
#   Bank it into the RUN DIR, which persists as the permanent record of the run,
#   before anything reaps the clone. A bundle is the right shape: one file, no
#   network (the network is what just failed), and `git fetch <bundle>` restores
#   it anywhere. Bundling the RANGE base..HEAD keeps it small and works from the
#   blob:none partial clone, since every object in the range was created locally.
#
#   Best-effort by contract: must run INSIDE the clone, and a failure here may
#   never mask the push failure that triggered it. Prints the bundle path on
#   success, nothing on failure.
mpr_bank_unpushed_commit() {
    local run_dir="${1:-}" base="${2:-}"
    [[ -n "$run_dir" && -d "$run_dir" ]] || return 1
    local bundle="$run_dir/fix-executor-commit.bundle"
    local log="$run_dir/fix-executor.stderr.txt"
    local spec="HEAD"
    [[ -n "$base" ]] && spec="$base..HEAD"
    if git bundle create "$bundle" "$spec" >>"$log" 2>&1 && [[ -s "$bundle" ]]; then
        echo "[mpr] banked unpushed maintainer commit to $bundle ($spec)" >&2
        printf '%s' "$bundle"
        return 0
    fi
    rm -f "$bundle" 2>/dev/null || true
    echo "[mpr] WARNING: could not bank the unpushed maintainer commit (see $log)" >&2
    return 1
}

# mpr_fx_write_resume_sidecar <run_dir> <pr_number> <repo> <checkout_tip> <head_pre_model>
#   gm-qzfofd: the fix executor's clone is a subshell-local throwaway -- its
#   checkout_tip and head_pre_model vanish the instant the subshell exits,
#   including on a SIGKILL mid-attempt. Persist just enough on the RUN_DIR
#   (which survives a kill) for a later order tick to resume: which PR this
#   was, the tip the fix was built against, and the pre-model baseline
#   fx_gate_check needs if a resume has to re-run it. Best-effort, same
#   contract as mpr_bank_unpushed_commit: must never mask a real failure.
mpr_fx_write_resume_sidecar() {
    local run_dir="${1:-}" pr_number="${2:-}" repo="${3:-}" checkout_tip="${4:-}" head_pre_model="${5:-}"
    [[ -n "$run_dir" && -d "$run_dir" ]] || return 1
    jq -n --arg pr_number "$pr_number" --arg repo "$repo" \
          --arg checkout_tip "$checkout_tip" --arg head_pre_model "$head_pre_model" \
          '{pr_number:$pr_number, repo:$repo, checkout_tip:$checkout_tip, head_pre_model:$head_pre_model}' \
          > "$run_dir/fix-executor-resume.json" 2>/dev/null || return 1
}

# mpr_fx_write_applied_json <run_dir> <head_ref>
#   gm-qzfofd: the "applied" success shape (gm-b2hkrl: pushed:true/push_ref,
#   not just a bare SHA), shared between a fresh fix-executor pass (case 0
#   below) and a resumed one (attempt_fix_executor_reuse) so the two writers
#   cannot drift apart.
mpr_fx_write_applied_json() {
    local run_dir="${1:-}" head_ref="${2:-}"
    [[ -n "$run_dir" && -d "$run_dir" ]] || return 1
    jq -n --arg status "applied" \
          --arg commit "$(cat "$run_dir/fix-executor-commit.sha" 2>/dev/null || echo '')" \
          --arg push_ref "$head_ref" \
          --argjson pushed true \
          '{status:$status, commit:$commit, pushed:$pushed, push_ref:$push_ref}' > "$run_dir/fix-executor.json"
}

# mpr_unstage_nested_repos [<repo-dir>] — drop newly-staged gitlinks (gm-g218c).
#
# `git add -A` does not recurse into a directory that is itself a git repo. It
# stages that directory as a mode-160000 GITLINK holding the nested repo's HEAD
# sha, and — with no .gitmodules written beside it — that sha names an object no
# clone can obtain from any remote. Nothing about this is loud: a bare gitlink
# breaks no build, dirties no working tree, and fails no push. It simply poisons
# every branch it rides until somebody tries to merge one. That already happened
# once on the witness salvage path (gm-42bev), where mayor had to cherry-pick
# around a branch rather than merge it.
#
# The blast radius is worse here. Both callers commit with GIT_AUTHOR_* pinned to
# the CONTRIBUTOR and then force-push to the contributor's PR branch, so the
# unresolvable object goes out in public under their name. The fix-executor model
# is the plausible trigger: it runs in a throwaway clone with
# --dangerously-skip-permissions, and any dependency or fixture repo it clones to
# reproduce a bug lands in the very next `git add -A`.
#
# `git diff --cached --quiet` does not save us — a gitlink IS a staged change, so
# the commit proceeds.
#
# Three details that are easy to get wrong:
#
#   * `git reset`, NOT `git rm --cached`. The latter REFUSES on a freshly-staged
#     gitlink ("staged content different from both the file and the HEAD"), fails
#     to stderr, and a caller that does not check commits the poison anyway. That
#     variant looks correct in review and passes a grep-only test, so it is
#     re-synthesized as a defect shape in tests/test-nested-repo-guard.sh.
#   * `--diff-filter=A` plus a `^:000000 160000 ` match touches only NEWLY-added
#     gitlinks, which matters because mpr runs against arbitrary contributor
#     repos: bumping an EXISTING submodule is an M whose old mode is 160000 and
#     is never matched. A brand-new legitimate submodule would be refused, which
#     is the right call on a path where a maintainer touch-up has no business
#     adding one — and it says so on stderr instead of failing silently.
#   * `cut -f2-` takes the path after the raw format's tab, so paths with spaces
#     survive intact; `-c core.quotePath=false` keeps non-ASCII paths unquoted so
#     the reset argument matches what git actually indexed.
#
# Returns 1 — fail CLOSED — if any gitlink is still staged after the reset pass.
# The caller MUST NOT commit. Stricter than the gm-42bev guard on purpose: that
# one poisoned a local branch, this one publishes.
mpr_unstage_nested_repos() {
    local repo="${1:-.}" staged p
    # `|| true` throughout: grep exits 1 when there is no nested repo, which is
    # the normal case, and this script runs under `set -e`.
    staged="$(git -C "$repo" -c core.quotePath=false diff --cached --raw --diff-filter=A 2>/dev/null \
                | grep '^:000000 160000 ' | cut -f2- || true)"
    [[ -n "$staged" ]] || return 0
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        git -C "$repo" reset -q -- "$p" >/dev/null 2>&1 || true
        echo "[mpr] REFUSED to stage nested git repo: $p" >&2
    done <<< "$staged"
    # Re-ask git rather than trusting the resets: a path shape this loop cannot
    # round-trip (a tab or newline in a directory name) would otherwise be reset
    # under the wrong name and commit anyway. Deliberately a second query — the
    # helper is extracted whole by its test, and one more diff is cheap next to
    # publishing an unresolvable object under a contributor's name.
    staged="$(git -C "$repo" -c core.quotePath=false diff --cached --raw --diff-filter=A 2>/dev/null \
                | grep '^:000000 160000 ' | cut -f2- || true)"
    if [[ -n "$staged" ]]; then
        echo "[mpr] ERROR: nested git repo still staged after reset; refusing to commit" >&2
        return 1
    fi
    return 0
}

# mpr_unstage_agent_config [<repo-dir>] — drop staged .claude/** paths (gm-hio4x2).
#
# The fourth site in the .claude/** leak class — be-xug.2 fixed witness salvage,
# be-xug.3 the deploy gate, be-xug.4 the outbound pre-PR check — and the only one
# that publishes under somebody else's name. Both callers commit with GIT_AUTHOR_*
# pinned to the CONTRIBUTOR and then force-push to the contributor's public PR
# branch, so what goes out is the agent's own scratch config — accumulated
# permissions in .claude/settings.json, local skills, hooks — attributed to a
# person who never wrote it and cannot see it coming.
#
# REACHABLE, NOT THEORETICAL. The clone is of a repo that tracks .claude/
# UPSTREAM (beads carries 8 such files on origin/main: settings.json,
# test-strategy.md, skills/beads-docs/**), the fix-executor is a Claude Code
# process running inside that clone under --dangerously-skip-permissions, and it
# rewrites .claude/settings.json as it goes. The very next `git add -A` stages it.
#
# WHY COPYING THE GITLINK GUARD ABOVE WOULD BE WRONG, which is the whole trap
# here. That one filters `--diff-filter=A` because a gitlink can only ever arrive
# as an addition. The dominant shape on this path is the exact opposite:
# .claude/settings.json is ALREADY TRACKED, so the executor's rewrite is an M and
# an A-filter misses it every single time — on precisely the repo the bug was
# found in. Deletions matter too: a published `D .claude/...` removes a file from
# the contributor's branch under their name. So this guard takes every staged
# change type and filters on the PATH alone.
#
# `--no-renames` is load-bearing for the same class of reason. With rename
# detection on (the default since git 2.9) a move OUT of .claude/ is reported as
# one R whose listed path is the DESTINATION, so the .claude source silently
# disappears from the listing. --no-renames decomposes it into D(old) + A(new),
# and both sides become visible.
#
# `git reset`, NEVER `git rm --cached` — sharper here than in the gitlink case.
# On a freshly-staged gitlink `git rm --cached` at least REFUSES (rc 1). On a
# MODIFIED tracked file it SUCCEEDS, rc 0, and stages a DELETION: "drop the
# noise" quietly becomes "delete the contributor's config file on their own
# branch", with no error for a caller to notice. Rebuilt in
# tests/test-agent-config-guard.sh §C2.
#
# NO OVERRIDE, deliberately — unlike pre-pr-check.sh's --allow-claude-config.
# That flag exists because a human may legitimately be contributing TO the
# tracked .claude/ files and is there to say so. Here nobody is: mpr is writing
# under the contributor's identity onto their public branch, so there is no one
# present to consent. The fix simply lands without the .claude paths.
#
# PATTERN CHOICE — (^|/)\.claude/, BROADER than two of its three siblings, and
# deliberately so. The class has four guards now and they do NOT agree. Do not
# "unify" them without reading this:
#
#   deployer  rebase-resolve-lib.sh:667  git pathspec -- '.claude'   root-anchored
#   witness   witness.md.tmpl:169        ':(top).claude'             root-anchored
#   pre-PR    pre-pr-check.sh:208        (^|/)\.claude/  + override  broad
#   here      (^|/)\.claude/  no override                            broad
#
# The two root-anchored guards rest on an OWNERSHIP SPLIT: root `.claude/` is
# MINE (the agent's), a nested `sub/.claude/` is SOMEBODY ELSE'S checked-in
# fixture and must survive. test-witness-salvage-denylist.sh:47-51 states it
# outright, and for the witness — salvaging this rig's own uncommitted work —
# it is correct.
#
# That premise is absent here, and if anything inverted. mpr runs inside a clone
# where the ENTIRE tree is somebody else's, and the root `.claude/` is exactly
# where the contributor's TRACKED config (beads ships 8 such files on
# origin/main) and the executor's scratch mutation land — in the SAME file. No
# anchoring can separate ownership on this path, so anchoring buys nothing here
# and only narrows coverage of an executor we run under
# --dangerously-skip-permissions and cannot predict. Copying `:(top)` across
# would be inheriting a rationale whose premise does not hold.
#
# Directory form only: a plain `.claude` FILE is not agent config and is not
# matched.
#
# Returns 1 — fail CLOSED — if any .claude path is still staged after the reset
# pass. The caller MUST NOT commit.
mpr_unstage_agent_config() {
    local repo="${1:-.}" staged p
    # `|| true` throughout: grep exits 1 when nothing matches, which is the
    # normal case, and this script runs under `set -e`.
    staged="$(git -C "$repo" -c core.quotePath=false diff --cached --name-only --no-renames 2>/dev/null \
                | grep -E '(^|/)\.claude/' || true)"
    [[ -n "$staged" ]] || return 0
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        git -C "$repo" reset -q -- "$p" >/dev/null 2>&1 || true
        echo "[mpr] REFUSED to stage agent config: $p" >&2
    done <<< "$staged"
    # Re-ask git rather than trusting the resets, exactly as the gitlink guard
    # does: a path shape this loop cannot round-trip (a newline in a directory
    # name) would otherwise be reset under the wrong name and commit anyway.
    staged="$(git -C "$repo" -c core.quotePath=false diff --cached --name-only --no-renames 2>/dev/null \
                | grep -E '(^|/)\.claude/' || true)"
    if [[ -n "$staged" ]]; then
        echo "[mpr] ERROR: .claude path still staged after reset; refusing to commit" >&2
        return 1
    fi
    return 0
}

# mpr_model_range_denylisted <repo> <from> <to> — print every denylisted path a
# MODEL-AUTHORED commit in <from>..<to> touches (gm-qie636).
#
# THE PATH THE TWO GUARDS ABOVE DO NOT COVER. Both of them are INDEX guards:
# they run after the orchestrator's own `git add -A`, on content the
# orchestrator is about to commit. run_fix_executor has a second, earlier shape
# — Path A — where the MODEL commits by itself during its run
# (fix-executor-prompt.txt instructs it to) and the orchestrator merely notices
# HEAD moved and force-pushes. By then the content is already in a commit, so
# nothing is staged and neither guard has anything to look at. The premise is
# otherwise identical to gm-hio4x2's: a Claude Code process under
# --dangerously-skip-permissions, inside a clone of a repo that tracks .claude/
# upstream, with GIT_AUTHOR_* pinned to the contributor and a force-push to
# their public branch waiting at the end.
#
# WHY THIS IS A RANGE SCAN AND NOT `git diff <from> <to>`, which is the obvious
# implementation and is wrong: a model that adds .claude/settings.json in one
# commit and removes it in the next has an endpoint diff that is perfectly
# clean, yet the force-push publishes both commits and the first one carries the
# config. What is published is the HISTORY, so the predicate has to be about the
# history. --cc extends that to a merge's own conflict resolution while still
# reporting nothing for an ordinary merge.
#
# `--not --remotes=origin` IS THE LOAD-BEARING PART AND IT IS NOT AN
# OPTIMIZATION. Without it this scan reports upstream's commits too. The
# orchestrator merges origin/<base> before the snapshot, but a model that
# fetches and merges NEWER upstream during its run pulls upstream's own commits
# into <from>..<to> — and if any of them legitimately touches .claude/ (beads
# ships 8 such files on origin/main, and they do change), the guard trips on
# somebody else's work. The remediation would then restore those paths to their
# pre-model state, i.e. publish a commit REVERTING an upstream config change,
# under the contributor's name. That is the same class of harm as the
# `git rm --cached` trap the sibling guards document: "drop the noise" quietly
# becoming "delete somebody else's file". Excluding everything reachable from a
# remote-tracking ref scopes the scan to what the model itself authored, which
# is the only thing this guard has any business rewriting. Verified against a
# live fixture (plain scan: upstream's .claude commit AND the model's; scoped
# scan: the model's alone), and it degrades safely — a clone with no
# remote-tracking refs excludes nothing rather than erroring.
#
# The two predicates stay DELIBERATELY DIFFERENT, exactly as they are in the
# index guards, and for the same reasons documented there: the gitlink arm
# matches only a NEWLY-ADDED mode-160000 entry, because bumping an existing
# submodule is legitimate contributor work; the .claude arm matches the PATH
# across every change type, because the dominant shape is a modification of an
# already-tracked file and an A-filter would miss it every time. Do not collapse
# them into one pattern.
#
# `--no-renames` IS LOAD-BEARING, BUT NOT FOR THE REASON IT IS LOAD-BEARING IN
# THE INDEX GUARD, and the difference is worth stating because the two look like
# the same flag doing the same job. That guard reads `--name-only`, where a
# rename is ONE R record printing only the DESTINATION — so a move out of
# .claude/ makes the source vanish and the guard goes blind. This one reads
# `--raw`, where the R record carries BOTH paths (`R100<TAB>src<TAB>dst`), so
# detection would survive. What breaks without the flag is the OUTPUT: `cut -f2-`
# then yields "src<TAB>dst" as a single field, and that two-path string is what
# would be written to fix-executor-refused-paths.txt and echoed to the operator
# as though it were a path. --no-renames decomposes the rename into D(old) +
# A(new), one real path per record. Measured both forms rather than assumed;
# tests/test-model-commit-guard.sh §C3 rebuilds the rename-detecting version and
# shows the mangled field.
#
# KNOWN BOUNDARY: a merge commit's combined-diff records (`::`) carry three
# modes, so the gitlink arm's `^:000000 160000 ` does not match them — a gitlink
# introduced solely by an evil merge is not detected here. The .claude arm is
# unaffected (it reads the path field, which combined records still carry). This
# is a corner of a corner, and it is not silent in practice: any OTHER trip runs
# the remediation, whose index pass is mpr_unstage_nested_repos and does catch
# the gitlink.
#
# Prints one path per line, deduped. Empty output means clean — callers test for
# emptiness, not exit status, because grep's "no match" is the normal case.
mpr_model_range_denylisted() {
    local repo="${1:-.}" from="$2" to="$3" raw
    # `|| true` throughout: this script runs under `set -e` and every grep here
    # exits 1 on the (normal) no-match case.
    raw="$(git -C "$repo" -c core.quotePath=false log --format='' --raw --no-renames --cc \
             "$from..$to" --not --remotes=origin 2>/dev/null || true)"
    {
        printf '%s\n' "$raw" | grep '^:000000 160000 ' | cut -f2- || true
        printf '%s\n' "$raw" | grep '^:' | cut -f2- | grep -E '(^|/)\.claude/' || true
    } | sed '/^$/d' | sort -u
}

# mpr_filter_model_commits <repo> <from> <msg-src> — rewrite the model's own
# commits so no denylisted path survives, preserving the fix (gm-qie636).
#
# WHY REWRITE RATHER THAN REFUSE. The bead left this open. Refusing the push is
# simpler and obviously safe, but the trigger is ROUTINE rather than
# exceptional: the executor rewrites .claude/settings.json as it accumulates
# permissions, and beads — the repo the whole class was found in — tracks those
# files upstream. Fail-closed there means every fix run on that repo is lost and
# escalated to a human. Path B already filters-and-continues for these exact
# bytes; a Path A that refused would be an inconsistent posture for the same
# content, and a worse product.
#
# HOW IT REUSES THE GUARDS INSTEAD OF RESTATING THEM, which is the whole reason
# it is shaped this way. `git reset --soft <from>` moves HEAD back but leaves
# the index holding the model's final tree — which is exactly the state the two
# index guards were written for. `git reset -- <path>` inside them then restores
# each denylisted path to its <from> content. So the denylist predicate lives in
# ONE place per class, and this path cannot drift away from the staged path.
# The model's commits collapse into one; its own message is preserved so the
# contributor's branch still reads as intended work.
#
# The working tree is deliberately left alone. It still holds the executor's
# scratch config and any nested clone, and the caller deletes the whole
# throwaway clone moments later; committing the INDEX (never `commit -a`) is
# what keeps them out.
#
# Contributor authorship is inherited, not re-derived: export_contributor_identity
# has already pinned GIT_AUTHOR_*/GIT_COMMITTER_* in this subshell, so the
# rewritten commit carries the same identity the model's did (gm-b2hf31 rule 4).
#
# Returns 0 filtered and committed · 3 nothing publishable survived, the model
# committed only denylisted content and there is now nothing to push · 1 the
# rewrite itself failed. Callers map 3 to no_changes and 1 to commit_failed.
mpr_filter_model_commits() {
    local repo="${1:-.}" from="$2" msg_src="$3" msg
    msg="$(git -C "$repo" log -1 --format=%B "$msg_src" 2>/dev/null || true)"
    # A model can leave an empty or whitespace-only message; git would reject the
    # commit and the fix would be lost to a formatting accident.
    if [[ -z "${msg//[[:space:]]/}" ]]; then
        msg="chore(review): maintainer-applied fix"
    fi
    git -C "$repo" reset --soft "$from" >/dev/null 2>&1 || return 1
    mpr_unstage_nested_repos "$repo" || return 1
    mpr_unstage_agent_config "$repo" || return 1
    if git -C "$repo" diff --cached --quiet; then
        return 3
    fi
    git -C "$repo" commit -q -m "$msg" >/dev/null 2>&1 || return 1
    return 0
}

# ---------------- stack walking (recursive parent processing) ----------------
#
# Vibe-maintainer principle: never blame the contributor for stacking
# correctly. When this PR's base is not the repo's default branch, the parent
# PR (whose head is our base) gets the full run-pr treatment FIRST. If it
# lands, we then rebase this PR onto fresh default_branch and continue. If
# the parent doesn't land, we continue with this PR anyway; synthesis will
# acknowledge the stacked state warmly (no request-changes for stack alone).

maintainer_rebase_onto_target() {
    local target="$1"
    local old_base="$2"  # The PR's existing baseRefName (commits between this and HEAD are what we keep).
    local parent_pr="${3:-}"  # Optional. When set, verify origin/<target> contains parent's merge commit before rebasing.
    local tmpdir status

    tmpdir=$(mktemp -d "$(mpr_work_root)/gc-maintainer-rebase.${PR_NUMBER}.XXXXXX")

    if ! GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
         git clone --filter=blob:none "https://github.com/$REPO_FULL.git" "$tmpdir" >/dev/null 2>&1; then
        rm -rf "$tmpdir"
        echo "[stack] rebase: clone failed; continuing in stacked state" >&2
        return 1
    fi

    # `|| status=$?` captures the subshell's exit code. Without it, set -e
    # would propagate `exit N` from the subshell all the way up.
    status=0
    (
        # `|| exit` is required, not decoration: this subshell is the left operand
        # of `||`, which suppresses `set -e` INSIDE it — so a bare `cd` that failed
        # would fall through and run the commands below in the WRONG directory
        # (here, whatever cwd run-pr was invoked from). Guarded pack-wide by
        # tests/test-synthesis-retry-ladder.sh section 6.
        cd "$tmpdir" || exit 1
        GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
            gh pr checkout -R "$REPO_FULL" "$PR_NUMBER" >/dev/null 2>&1 || exit 1

        # Capture the branch name BEFORE rebase --onto puts us in detached HEAD.
        local branch
        branch=$(git symbolic-ref --short HEAD 2>/dev/null || git branch --show-current 2>/dev/null)
        if [[ -z "$branch" ]]; then
            exit 1
        fi
        # rule 4 / gm-v2icm: pin author AND committer of the replayed commits to the
        # contributor before the --onto rebase + force-push (a squash co-authors the
        # committer too, so a maintainer committer would leak).
        export_contributor_identity

        git fetch origin "$target" >/dev/null 2>&1 || exit 1
        git fetch origin "$old_base" >/dev/null 2>&1 || true

        # github auto-merge replication lag: gh pr view can report a parent
        # PR as MERGED before origin/$target's ref actually contains the
        # squash-merge commit. Rebasing onto a stale target then conflicts
        # because the parent's commits look unrelated. Verify the parent's
        # merge commit is reachable from origin/$target before proceeding;
        # retry-fetch with exponential backoff (2+4+8+16+32 = 62s total).
        if [[ -n "$parent_pr" ]]; then
            local merge_oid
            merge_oid=$(gh pr view -R "$REPO_FULL" "$parent_pr" --json mergeCommitOid --jq '.mergeCommitOid' 2>/dev/null)
            if [[ -n "$merge_oid" && "$merge_oid" != "null" ]]; then
                local attempts=0 max_attempts=5 sleep_seconds=2
                while ! git rev-list --is-ancestor "$merge_oid" "origin/$target" >/dev/null 2>&1; do
                    if (( attempts >= max_attempts )); then
                        echo "[stack] parent PR #$parent_pr merge commit $merge_oid not propagated to origin/$target after ${attempts} retries; bailing" >&2
                        exit 4
                    fi
                    sleep "$sleep_seconds"
                    git fetch origin "$target" >/dev/null 2>&1 || exit 1
                    sleep_seconds=$(( sleep_seconds * 2 ))
                    attempts=$(( attempts + 1 ))
                done
            fi
        fi

        # Use `git rebase --onto NEW_BASE OLD_BASE HEAD` so only the commits
        # UNIQUE to this PR (not on old_base) get replayed onto new target.
        # This is the textbook fix for squash-merge + stacked PRs: the parent
        # branch's individual commits have been squashed into a single commit
        # on the target, so trying to replay them would conflict. We just drop
        # them (they're "on old_base") and keep only the child's new work.
        # NB: this detaches HEAD from the branch — use explicit refspec on push.
        if ! git rebase --onto "origin/$target" "origin/$old_base" HEAD >/dev/null 2>&1; then
            git rebase --abort >/dev/null 2>&1 || true
            exit 2
        fi
        # Re-attach the local branch ref to the rebased HEAD so the next push
        # is a normal branch push (not a detached-HEAD push) and --force-with-lease
        # can compute the lease automatically.
        git checkout -B "$branch" >/dev/null 2>&1 || exit 3
        if ! GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
             git push --force-with-lease origin "$branch" >/dev/null 2>&1; then
            exit 3
        fi
        # Retarget the PR base to the rebase target — best-effort; needs maintainer perms.
        gh pr edit -R "$REPO_FULL" "$PR_NUMBER" --base "$target" >/dev/null 2>&1 || true
    ) || status=$?
    rm -rf "$tmpdir"

    case $status in
        0) echo "[stack] PR #$PR_NUMBER rebased onto '$target' (from '$old_base') and pushed" >&2; return 0 ;;
        2) echo "[stack] rebase had conflicts (--onto $target from $old_base); continuing in stacked state" >&2; return 1 ;;
        3) echo "[stack] push failed (likely no perm on contributor branch); continuing in stacked state" >&2; return 1 ;;
        4) echo "[stack] parent merge commit didn't propagate to origin/$target in time; continuing in stacked state (cron sweep will retry)" >&2; return 1 ;;
        *) echo "[stack] rebase failed (status=$status); continuing in stacked state" >&2; return 1 ;;
    esac
}

# ---------------- rebase-on-conflict (gm-vs5r954) ----------------
#
# When a fix-merge / cherry-pick / auto-merge branch is mergeable=CONFLICTING,
# "something just needing a rebase is something a fix-merge should HANDLE — or
# at least try" (operator 2026-05-17). attempt_rebase_against_base does exactly
# that: clone the PR head, `git rebase origin/<base>`, and auto-resolve ONLY
# provably-trivial conflicts (identical hunks, one-side-empty additions, and
# both-add on test/doc/fixture files — see scripts/rebase-resolve-lib.sh). If
# the rebase comes out clean we force-push (--force-with-lease, preserving
# contributor authorship) and tell the caller to PROCEED with the merge. If
# there is ANY real/semantic conflict we cannot trivially resolve, we abort the
# rebase, file a routing bead to an investigator, and return non-zero so the
# caller downgrades to the existing label-and-stopgap / human-hold exit. When in
# doubt, ROUTE — never post a comment that misrepresents the state.
#
# Standing memory: agents-have-routine-rebase-authority.

# file_rebase_routing_bead <reason> <run_dir_or_empty>
#
# Best-effort: file a P2 bead describing a PR that needs a non-trivial rebase a
# human should resolve, and PARK it (label mpr-needs-rebase, no assignee) for a
# human to pick up — do NOT auto-dispatch it to an agent. These are typically
# contributor forks with semantic conflicts we can't safely auto-rebase; routing
# them to investigator agents (the old behavior: label needs-investigation + an
# unconditional `gc sling gascity/investigator`) piled ~50-90 un-actionable beads
# into investigator queues (gm-wisp-hkukbq / gm-n8km0). The non-routed label
# keeps BOTH the deacon and the investigator work_query (--label=needs-investigation)
# from pulling it. Set GC_MPR_REBASE_ROUTE_TO=<rig>/<agent> to opt back into an
# explicit sling. Failure here must never abort the run (bd may be unavailable
# mid-migration), so every call is guarded.
file_rebase_routing_bead() {
    local reason="$1"
    local run_dir_hint="${2:-}"
    local pr_url="https://github.com/$REPO_FULL/pull/$PR_NUMBER"
    local bd_title bd_body new_id=""
    bd_title="mpr: $REPO_FULL#$PR_NUMBER needs non-trivial rebase (human)"
    bd_body="$(cat <<EOF
$reason

  PR:   $pr_url
  Repo: $REPO_FULL
  Base: $(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json baseRefName --jq '.baseRefName' 2>/dev/null || echo "?")
  ${run_dir_hint:+Run dir: $run_dir_hint}

mpr attempted an automatic rebase of this PR onto its base branch and found a
real (non-trivial) merge conflict it would not auto-resolve. Per gm-vs5r954 the
conservative resolver only auto-fixes identical hunks, one-side-empty additions,
and both-add conflicts in test/doc/fixture files; anything that looks like a
semantic code conflict is parked here for a human rather than guessed at.

Suggested next steps:
  1. Check out the PR branch and rebase it onto origin/<base> by hand.
  2. Resolve the conflicts preserving the contributor's intent.
  3. Push (force-with-lease) and let the next mpr sweep re-review, or
     run \`gc maintainer-pr-review run-pr --pr $PR_NUMBER --repo $REPO_FULL\`.
EOF
)"
    # File the bead with a NON-routed label and PARK it (best-effort). The deacon
    # routes a fixed label set (needs-plan/architecture/pm/design/tests,
    # ready-to-build, needs-review/deploy) and the investigator pulls
    # --label=needs-investigation; 'mpr-needs-rebase' is in neither, so the bead
    # waits for a human (bd list --label mpr-needs-rebase) instead of landing in
    # an agent queue.
    new_id="$(bd create --priority=2 --type=task \
        --label=mpr-needs-rebase \
        --title "$bd_title" --description "$bd_body" 2>/dev/null \
        | grep -oE '[a-z]+-[a-z0-9]+' | head -n1 || true)"
    if [[ -z "$new_id" ]]; then
        echo "[rebase] could not file rebase bead for $REPO_FULL#$PR_NUMBER (bd unavailable?); continuing" >&2
        return
    fi
    # Default: PARK (no sling) — these are human work, not agent work. Opt back
    # into an explicit dispatch with GC_MPR_REBASE_ROUTE_TO=<rig>/<agent>.
    local route_to="${GC_MPR_REBASE_ROUTE_TO:-}"
    if [[ -n "$route_to" ]]; then
        # Report what actually happened — the old form swallowed the sling and
        # announced "slung to" unconditionally, so a refused route read as a
        # successful dispatch (gm-0ypdi).
        if gc sling "$route_to" "$new_id" --nudge >/dev/null; then
            echo "[rebase] filed bead $new_id (label mpr-needs-rebase) and slung to $route_to for $REPO_FULL#$PR_NUMBER" >&2
        else
            echo "[rebase] WARNING: filed bead $new_id (label mpr-needs-rebase) for $REPO_FULL#$PR_NUMBER but the sling to $route_to FAILED — the bead is UNROUTED; route it by hand" >&2
        fi
    else
        echo "[rebase] filed bead $new_id (label mpr-needs-rebase, PARKED for a human) for $REPO_FULL#$PR_NUMBER" >&2
    fi
}

# attempt_rebase_against_base
#
# Returns:
#   0 — branch is now cleanly rebased on origin/<base> and force-pushed; caller
#       should proceed with the merge.
#   1 — could not produce a clean rebase (real conflict, clone/push failure, or
#       no maintainer push perm). Caller falls through to its existing
#       CONFLICTING hold/stopgap path. A routing bead is filed on the
#       real-conflict case.
#
# This function is intentionally side-effect-light on GitHub: it pushes the
# rebased branch ONLY on success, and posts NO PR comment in any case. The
# caller owns all contributor-facing messaging.
attempt_rebase_against_base() {
    local base_ref tmpdir status
    base_ref="$(jq -r '.baseRefName // empty' "$RUN_DIR/metadata.json" 2>/dev/null)"
    if [[ -z "$base_ref" ]]; then
        base_ref="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json baseRefName --jq '.baseRefName' 2>/dev/null)"
    fi
    if [[ -z "$base_ref" ]]; then
        echo "[rebase] could not determine base branch for $REPO_FULL#$PR_NUMBER; skipping rebase attempt" >&2
        return 1
    fi

    echo "[rebase] PR #$PR_NUMBER is CONFLICTING; attempting automatic rebase onto origin/$base_ref before holding" >&2

    tmpdir="$(mktemp -d "$(mpr_work_root)/gc-maintainer-rebase-conflict.${PR_NUMBER}.XXXXXX")"
    if ! GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
         git clone --filter=blob:none "https://github.com/$REPO_FULL.git" "$tmpdir" >/dev/null 2>&1; then
        rm -rf "$tmpdir"
        echo "[rebase] clone failed; falling back to hold path" >&2
        return 1
    fi

    # `|| status=$?` so a subshell `exit N` doesn't propagate through set -e.
    status=0
    (
        # `|| exit` is required, not decoration: this subshell is the left operand
        # of `||`, which suppresses `set -e` INSIDE it — so a bare `cd` that failed
        # would fall through and run the commands below in the WRONG directory
        # (here, whatever cwd run-pr was invoked from). Guarded pack-wide by
        # tests/test-synthesis-retry-ladder.sh section 6.
        cd "$tmpdir" || exit 10
        GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
            gh pr checkout -R "$REPO_FULL" "$PR_NUMBER" >/dev/null 2>&1 || exit 10

        local branch
        branch="$(git symbolic-ref --short HEAD 2>/dev/null || git branch --show-current 2>/dev/null)"
        [[ -n "$branch" ]] || exit 10
        # rule 4 / gm-v2icm: rebase preserves the replayed commits' authors but sets
        # the committer to us — and a squash co-authors the committer too. Pin both
        # to the contributor before the rebase + force-push.
        export_contributor_identity

        git fetch origin "$base_ref" >/dev/null 2>&1 || exit 11

        # Already on top of base? Then CONFLICTING was stale; nothing to do —
        # report "no rebase needed" so the caller proceeds without a force-push.
        if git rev-list --is-ancestor "origin/$base_ref" HEAD >/dev/null 2>&1; then
            exit 20
        fi

        # Try the rebase. On a clean replay we are done. On conflict, attempt
        # conservative trivial resolution hunk-by-hunk, continuing the rebase
        # after each resolved step. Cap the number of conflicted steps we'll
        # try to resolve so a pathological history can't loop us forever.
        if git rebase "origin/$base_ref" >/dev/null 2>&1; then
            : # clean rebase
        else
            local steps=0 max_steps=50
            while :; do
                # Are we actually mid-rebase with conflicts? If the rebase
                # stopped for another reason (e.g. empty commit), abort+route.
                if [[ ! -d .git/rebase-merge && ! -d .git/rebase-apply ]]; then
                    git rebase --abort >/dev/null 2>&1 || true
                    exit 12
                fi
                steps=$((steps + 1))
                if (( steps > max_steps )); then
                    git rebase --abort >/dev/null 2>&1 || true
                    exit 12
                fi
                # attempt_trivial_conflict_resolution returns 0 only when EVERY
                # unmerged path was provably-trivially resolved + staged.
                if ! attempt_trivial_conflict_resolution; then
                    git rebase --abort >/dev/null 2>&1 || true
                    exit 12   # real / non-trivial conflict
                fi
                # Continue the rebase with the staged resolutions. GIT_EDITOR=true
                # accepts the existing commit message non-interactively.
                if GIT_EDITOR=true git rebase --continue >/dev/null 2>&1; then
                    break     # rebase finished cleanly
                fi
                # --continue returned non-zero: either the next commit also
                # conflicts (loop again) or a hard failure. The loop's top
                # re-checks for a rebase-in-progress and bails if not.
            done
        fi

        # Belt-and-suspenders: no conflict markers may remain anywhere.
        if git -c core.pager=cat grep -lE '^(<<<<<<< |=======$|>>>>>>> )' -- . 2>/dev/null | grep -q .; then
            exit 12
        fi

        # Force-push the rebased branch. --force-with-lease (NOT --force) keeps
        # us from clobbering a concurrent contributor push; authorship of the
        # replayed commits is preserved by rebase (we only set committer).
        if ! GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
             git push --force-with-lease origin "$branch" >/dev/null 2>&1; then
            exit 13
        fi
    ) || status=$?
    rm -rf "$tmpdir"

    case $status in
        0)
            echo "[rebase] PR #$PR_NUMBER rebased onto origin/$base_ref (trivial conflicts auto-resolved) and force-pushed; proceeding with merge" >&2
            # Give GitHub a moment to recompute mergeability before the caller
            # re-checks / merges.
            sleep 2
            return 0
            ;;
        20)
            echo "[rebase] PR #$PR_NUMBER already contains origin/$base_ref (stale CONFLICTING); proceeding with merge" >&2
            return 0
            ;;
        12)
            echo "[rebase] PR #$PR_NUMBER has a real (non-trivial) conflict; aborted rebase and routing to investigator" >&2
            file_rebase_routing_bead "Automatic rebase onto origin/$base_ref hit a real merge conflict the conservative resolver would not touch." "$RUN_DIR" || true
            return 1
            ;;
        13)
            echo "[rebase] PR #$PR_NUMBER rebased cleanly but force-push failed (likely no maintainer perm on the contributor branch); falling back to hold path" >&2
            return 1
            ;;
        10|11)
            echo "[rebase] PR #$PR_NUMBER rebase setup failed (checkout/fetch); falling back to hold path" >&2
            return 1
            ;;
        *)
            echo "[rebase] PR #$PR_NUMBER rebase failed (status=$status); falling back to hold path" >&2
            return 1
            ;;
    esac
}

handle_stack() {
    if [[ $STACK_DEPTH -gt $MAX_STACK_DEPTH ]]; then
        echo "[stack] depth $STACK_DEPTH > $MAX_STACK_DEPTH for PR #$PR_NUMBER; running this PR in isolation" >&2
        return 0
    fi

    local default_branch pr_base parent_pr parent_base parent_state rebase_target
    default_branch=$(gh api "repos/$REPO_FULL" --jq '.default_branch' 2>/dev/null || echo "main")
    pr_base=$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json baseRefName --jq '.baseRefName' 2>/dev/null)

    if [[ -z "$pr_base" || "$pr_base" == "$default_branch" ]]; then
        return 0
    fi

    # Look for parents. Distinguish two cases:
    #   - true stack parent: exactly one PR uses this branch as HEAD (open
    #     now, or recently merged)
    #   - integration branch: many PRs over time use this as HEAD (e.g.
    #     `features/backend` is the head of dozens of historical
    #     "Sync features/backend → main" integration PRs)
    #
    # If we see >1 PR with this head, treat it as an integration branch
    # and DO NOT walk. The team chose to target it intentionally.
    # gh pr search "head:<branch>" is a substring/prefix match, so we must
    # filter to exact head==pr_base in jq. Also exclude self-references
    # (a PR can't be its own parent — defends against weird gh state).
    parent_candidates=$(gh pr list -R "$REPO_FULL" --state=all --search "head:$pr_base" \
        --json number,state,baseRefName,headRefName 2>/dev/null \
        | jq --arg head "$pr_base" --arg self "$PR_NUMBER" \
            '[.[] | select(.headRefName == $head) | select(.number != ($self | tonumber))]')
    candidate_count=$(jq 'length' <<<"$parent_candidates" 2>/dev/null || echo 0)

    if [[ "$candidate_count" -eq 0 ]]; then
        echo "[stack] PR #$PR_NUMBER base='$pr_base' has no parent PR; treating as targeted branch, not a stack. Skipping walk." >&2
        return 0
    fi

    if [[ "$candidate_count" -gt 1 ]]; then
        echo "[stack] PR #$PR_NUMBER base='$pr_base' is the HEAD of $candidate_count PRs over time — that's an integration branch, not a stack parent. Skipping walk." >&2
        return 0
    fi

    # Exactly one candidate — that's our parent.
    parent_pr=$(jq -r '.[0].number' <<<"$parent_candidates")
    local parent_state_initial
    parent_state_initial=$(jq -r '.[0].state' <<<"$parent_candidates")
    parent_base=$(jq -r '.[0].baseRefName' <<<"$parent_candidates")
    rebase_target="${parent_base:-$default_branch}"

    if [[ "$parent_state_initial" == "MERGED" ]]; then
        echo "[stack] PR #$PR_NUMBER's parent PR #$parent_pr is already MERGED (base was '$parent_base'); rebasing this branch onto '$rebase_target'" >&2
        # `|| true` because rebase conflicts return 1 but we want to continue
        # to review (synthesis decides the right next move). Pass parent_pr
        # so the rebase function can verify origin/<target> has caught up
        # with the parent merge commit before attempting (avoids gh-reports-MERGED
        # vs origin-ref-stale race).
        maintainer_rebase_onto_target "$rebase_target" "$pr_base" "$parent_pr" || true
        sleep 2
        return 0
    fi

    if [[ "$parent_state_initial" != "OPEN" ]]; then
        # Closed-without-merge or some other terminal state. Don't recurse; leave the PR alone.
        echo "[stack] PR #$PR_NUMBER's parent PR #$parent_pr state=$parent_state_initial — not landing this stack here. Skipping walk." >&2
        return 0
    fi

    # Open parent: recurse.
    echo "[stack] PR #$PR_NUMBER is stacked on open parent PR #$parent_pr (parent base='$parent_base'); depth=$STACK_DEPTH" >&2
    echo "[stack] processing parent PR #$parent_pr first (depth $((STACK_DEPTH + 1)))" >&2
    local recursive_args=("--pr" "$parent_pr" "--repo" "$REPO_FULL")
    recursive_args+=("--codex-model" "$CODEX_MODEL")
    recursive_args+=("--claude-model" "$CLAUDE_MODEL")
    [[ -n "$SYNTHESIS_MODEL" ]] && recursive_args+=("--synthesis-model" "$SYNTHESIS_MODEL")
    [[ "$NO_MERGE" == "true" ]] && recursive_args+=("--no-merge")

    # Spawn WITHOUT this run's lock descriptors (gm-uapvs): the child is a full
    # run for a DIFFERENT PR, so inheriting our per-PR lock would make it hold
    # PR #$PR_NUMBER hostage for its entire lifetime — and if we are then
    # OOM-killed, reclaiming that lock would mean killing this legitimate run.
    if ! mpr_run_without_lock_fds env "GC_MPR_STACK_DEPTH=$((STACK_DEPTH + 1))" \
         gc maintainer-pr-review run-pr "${recursive_args[@]}"; then
        echo "[stack] parent PR #$parent_pr did not land cleanly; continuing with PR #$PR_NUMBER in stacked state" >&2
        return 0
    fi

    parent_state=$(gh pr view -R "$REPO_FULL" "$parent_pr" --json state --jq '.state' 2>/dev/null)
    if [[ "$parent_state" != "MERGED" ]]; then
        echo "[stack] parent PR #$parent_pr state=$parent_state (not MERGED); continuing in stacked state" >&2
        return 0
    fi
    echo "[stack] parent PR #$parent_pr merged; rebasing PR #$PR_NUMBER onto '$rebase_target' (parent's base)" >&2

    # `|| true` is important — a rebase conflict returns 1, but we want to
    # continue with review (synthesis will see the stacked state and decide).
    # Pass parent_pr so the rebase function can verify propagation first.
    maintainer_rebase_onto_target "$rebase_target" "$pr_base" "$parent_pr" || true
    # Give GitHub a moment to reflect the new base/state before review pulls metadata.
    sleep 2
}

handle_stack

# ---------------- review pass ----------------

run_review() {
    local output
    # review-pr has accepted --synthesis-model all along; run-pr just never
    # forwarded it, so an operator could change the INTAKE model but not the
    # SYNTHESIS model — and synthesis is the stage that hit a weekly cap and
    # took the whole fleet's review pipeline down with no workaround (gm-lczoe).
    # Only pass it when set, so review-pr keeps owning the default and the two
    # scripts cannot drift.
    local model_args=(--codex-model "$CODEX_MODEL" --claude-model "$CLAUDE_MODEL")
    [[ -n "$SYNTHESIS_MODEL" ]] && model_args+=(--synthesis-model "$SYNTHESIS_MODEL")
    if [[ "$REPO_ARG" == "gastownhall/gascity" ]]; then
        output="$(gc maintainer-pr-review review-pr --pr "$PR_ARG" "${model_args[@]}")"
    else
        output="$(gc maintainer-pr-review review-pr --pr "$PR_ARG" --repo "$REPO_ARG" "${model_args[@]}")"
    fi
    printf '%s\n' "$output" | tail -n 1
}

refresh_locals_from_run_dir() {
    REPO_FULL="$(jq -r '.repo' "$RUN_DIR/review-decision.json")"
    PR_NUMBER="$(jq -r '.pr_number' "$RUN_DIR/review-decision.json")"
    CATEGORY="$(jq -r '.category' "$RUN_DIR/review-decision.json")"
    HAS_FIX_PLAN="$(jq -r '.has_fix_plan' "$RUN_DIR/review-decision.json")"
    AUTHOR_LOGIN="$(jq -r '.author_login' "$RUN_DIR/review-decision.json")"
    AUTHOR_EMAIL="${AUTHOR_LOGIN}@users.noreply.github.com"
}

# Content/sibling-PR dependency walker. Synthesis emits a `depends_on` array
# (parsed from `## Dependencies`) listing PRs whose content/CI this PR rests
# on. Both PRs typically have base=main but one references files only the
# other adds. We walk each dep recursively (depth + visited-set guards) and,
# if any merge as a result, re-run review so synthesis sees the new state.
#
# The vibe-maintainer principle (never request-changes for dep reasons) is
# enforced in the synthesis prompt; this orchestration just walks the graph.
# If no deps merge, we proceed with the original decision — synthesis already
# chose category as if deps were resolved.
DEPS_DEFERRED="false"

process_content_dependencies() {
    local deps_count any_merged="false" unresolved=0
    deps_count="$(jq '.depends_on // [] | length' "$RUN_DIR/review-decision.json")"

    if [[ "$deps_count" -eq 0 ]]; then
        return 0
    fi

    if [[ $STACK_DEPTH -gt $MAX_STACK_DEPTH ]]; then
        echo "[deps] depth $STACK_DEPTH > $MAX_STACK_DEPTH; not walking content deps for PR #$PR_NUMBER" >&2
        return 0
    fi

    local self_token="$REPO_FULL#$PR_NUMBER"
    local visited="${GC_MPR_VISITED:-}"

    echo "[deps] PR #$PR_NUMBER depends on $deps_count PR(s); walking" >&2

    local dep_pr
    while IFS= read -r dep_pr; do
        [[ -z "$dep_pr" ]] && continue
        local dep_token="$REPO_FULL#$dep_pr"

        if [[ ",$visited,$self_token," == *",$dep_token,"* ]]; then
            echo "[deps] PR #$dep_pr already in walk path; skipping (cycle guard)" >&2
            unresolved=$((unresolved + 1))
            continue
        fi

        local dep_state_initial
        dep_state_initial="$(gh pr view -R "$REPO_FULL" "$dep_pr" --json state --jq '.state' 2>/dev/null || echo "")"

        case "$dep_state_initial" in
            MERGED)
                echo "[deps] PR #$dep_pr already MERGED — counting as resolved" >&2
                any_merged="true"
                ;;
            OPEN)
                echo "[deps] processing dep PR #$dep_pr (depth $((STACK_DEPTH + 1)))" >&2
                local recursive_args=("--pr" "$dep_pr" "--repo" "$REPO_FULL")
                recursive_args+=("--codex-model" "$CODEX_MODEL")
                recursive_args+=("--claude-model" "$CLAUDE_MODEL")
                [[ -n "$SYNTHESIS_MODEL" ]] && recursive_args+=("--synthesis-model" "$SYNTHESIS_MODEL")
                [[ "$NO_MERGE" == "true" ]] && recursive_args+=("--no-merge")

                local new_visited
                if [[ -z "$visited" ]]; then
                    new_visited="$self_token"
                else
                    new_visited="$visited,$self_token"
                fi

                # Same reasoning as the stack-parent recursion above (gm-uapvs):
                # a dep run is a different PR, so it must not inherit our lock.
                if ! mpr_run_without_lock_fds env \
                     "GC_MPR_STACK_DEPTH=$((STACK_DEPTH + 1))" \
                     "GC_MPR_VISITED=$new_visited" \
                     gc maintainer-pr-review run-pr "${recursive_args[@]}"; then
                    echo "[deps] dep PR #$dep_pr run-pr returned non-zero; continuing" >&2
                fi

                local dep_state_after
                dep_state_after="$(gh pr view -R "$REPO_FULL" "$dep_pr" --json state --jq '.state' 2>/dev/null || echo "")"
                if [[ "$dep_state_after" == "MERGED" ]]; then
                    echo "[deps] dep PR #$dep_pr merged" >&2
                    any_merged="true"
                else
                    echo "[deps] dep PR #$dep_pr did not merge (state=$dep_state_after)" >&2
                    unresolved=$((unresolved + 1))
                fi
                ;;
            *)
                echo "[deps] PR #$dep_pr state=${dep_state_initial:-unknown} — counts as unresolved" >&2
                unresolved=$((unresolved + 1))
                ;;
        esac
    done < <(jq -r '.depends_on // [] | .[]' "$RUN_DIR/review-decision.json")

    if [[ "$unresolved" -gt 0 ]]; then
        # Unmerged deps remain. Don't proceed to publish — fix-merge would try
        # to merge into a base that doesn't yet have the deps, fail, and fall
        # through to the request-changes degradation path. That's exactly what
        # we're trying to avoid. Defer instead: the PR stays open, a future
        # run-pr (after deps land) picks it up cleanly.
        echo "[deps] $unresolved unresolved dep(s); deferring action on PR #$PR_NUMBER" >&2
        DEPS_DEFERRED="true"
        return 0
    fi

    if [[ "$any_merged" == "true" ]]; then
        # All deps now in main, at least one landed during this walk. Re-run
        # review so synthesis sees fresh CI status (it may now pass).
        echo "[deps] all deps resolved; re-running review for PR #$PR_NUMBER" >&2
        sleep 3
        RUN_DIR="$(run_review)"
        if [[ ! -d "$RUN_DIR" ]]; then
            echo "[deps] re-review did not return a run directory" >&2
            mpr_review_failure_report "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" \
                "$OWNER" "$REPO_NAME" "$PR_NUMBER" >&2
            exit 1
        fi
        refresh_locals_from_run_dir
    fi
}

# Phase 2b (gm-b2hf31): try stack-aware review before falling back to the
# per-PR path. If this PR is part of a multi-member stack, stack-review.sh
# computes one synthesis pass on the full stack diff and patches each
# member's review-decision.json with the per-PR sub-verdict — so we read
# back the patched file directly and skip the per-PR synthesis call
# entirely. A standalone PR (exit=5) or any other non-0 exit falls
# through to the existing per-PR review.
#
# Idempotent + cached: when other PRs in the same stack run through here
# afterwards, the cache hits and no LLM calls are made — we just read
# this PR's sub-verdict from `_meta.members[number == $PR_NUMBER].run_dir`.
#
# Standalone-PR fast-path: most PRs are stack_size=1 and exit immediately
# with 5 (no synthesis triggered), so the cost of trying is just the
# detection walk.
attempt_stack_aware_review() {
    local stack_cmd=("gc" "maintainer-pr-review" "stack-review"
                     "--pr" "$PR_NUMBER" "--repo" "$REPO_FULL")
    # gm-vz8mfa: order-review-queue.py's stub-resynthesis tier re-dispatches a
    # PR whose recorded decision was an intake-only stub. Neither the stack's
    # membership nor any head_oid changes on that retry — that's the whole
    # point, the PR is being retried BECAUSE nothing moved — so an unforced
    # call would hit stack-review.sh's own cache (keyed on exactly those two
    # things) and hand back the SAME stale stub, forever. GC_MPR_STACK_REVIEW_
    # FORCE is order-review-queue.py's only way to reach past that cache.
    if [[ "${GC_MPR_STACK_REVIEW_FORCE:-}" == "1" ]]; then
        stack_cmd+=("--force")
    fi
    local cache_path
    local stderr_log status
    stderr_log=$(mktemp -t mpr-stack-review-err.XXXXXX)
    # gm-a49jw: the eight `rm -f "$stderr_log"` below already cover every branch
    # of the case, but "every branch" is a property that has to be re-proved each
    # time a branch is added. The RETURN trap makes it structural instead. Both
    # remain: the explicit removes free the file at the point of decision, the
    # trap catches the branch someone forgets.
    #
    # The `-n` guard is not optional, and is why the GSL_CLONE trap further down
    # this file has the same shape. A RETURN trap set inside a function stays
    # registered after that function returns, so it fires again on later returns
    # in this scope — where `stderr_log`, being `local`, no longer exists. Without
    # the guard that is an unbound-variable abort under `set -u`, several
    # functions away from anything to do with temp files (caught by
    # test-run-pr-stack-aware.sh, which is what the bare form broke).
    trap '[[ -n "${stderr_log:-}" ]] && rm -f "$stderr_log"' RETURN
    cache_path=$("${stack_cmd[@]}" 2>"$stderr_log")
    status=$?
    case "$status" in
        0)
            # Last stdout line is the cache path (synthesis.json). Pull this
            # PR's run_dir from _meta.members.
            local last_line
            last_line=$(printf '%s\n' "$cache_path" | tail -n 1)
            if [[ -z "$last_line" || ! -f "$last_line" ]]; then
                echo "[run-pr] stack-review exit=0 but no readable cache file ('$last_line'); falling back to per-PR review" >&2
                rm -f "$stderr_log"
                return 1
            fi
            local my_run_dir
            my_run_dir=$(jq -r --argjson pr "$PR_NUMBER" \
                '._meta.members[] | select(.number == $pr) | .run_dir // empty' \
                "$last_line")
            if [[ -z "$my_run_dir" || ! -d "$my_run_dir" ]]; then
                echo "[run-pr] stack cache missing run_dir for PR #$PR_NUMBER ('$my_run_dir'); falling back to per-PR review" >&2
                rm -f "$stderr_log"
                return 1
            fi
            if [[ ! -f "$my_run_dir/review-decision.json" ]]; then
                echo "[run-pr] stack run_dir $my_run_dir has no review-decision.json; falling back to per-PR review" >&2
                rm -f "$stderr_log"
                return 1
            fi
            # Sanity check: the patched sub-verdict flag should be set.
            local sub_verdict_flag
            sub_verdict_flag=$(jq -r '.stack_sub_verdict // false' "$my_run_dir/review-decision.json")
            if [[ "$sub_verdict_flag" != "true" ]]; then
                echo "[run-pr] stack run_dir $my_run_dir review-decision.json missing stack_sub_verdict flag; falling back to per-PR review" >&2
                rm -f "$stderr_log"
                return 1
            fi
            RUN_DIR="$my_run_dir"
            echo "[run-pr] stack-aware: using sub-verdict from stack cache $last_line; run_dir=$RUN_DIR" >&2
            rm -f "$stderr_log"
            return 0
            ;;
        5)
            # Standalone PR — fall through to per-PR path. This is the
            # common case (size=1 stacks); do not log.
            rm -f "$stderr_log"
            return 1
            ;;
        *)
            echo "[run-pr] stack-review failed (exit=$status); falling back to per-PR review. stderr:" >&2
            cat "$stderr_log" >&2 || true
            rm -f "$stderr_log"
            return 1
            ;;
    esac
}

# ---------------- human-pinned verdict (gm-vg294) ----------------
#
# Stands in for run_review when --use-verdict names a reviewer: instead of asking
# three models a question a human has already answered, load that reviewer's
# recorded answer and enter the same dispatch the ensemble would have.
#
# Sets RUN_DIR (a FRESH fork — the source ensemble run is never written to) and
# returns 0, or explains the refusal and exits non-zero. Every refusal here is
# deliberate: the failure mode this command could have is applying a real fix
# plan to the wrong code, which is worse than not running.
prepare_pinned_run() {
    local runs_dir src pin_cat conf live_head rec_head stamp dst prov author draft risks avail
    runs_dir="$(mpr_pin_runs_dir "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$OWNER" "$REPO_NAME" "$PR_NUMBER")"

    # ---- 1. locate the run carrying the verdict ----
    if [[ -n "$PIN_RUN_DIR" ]]; then
        src="$(cd "$PIN_RUN_DIR" 2>/dev/null && pwd -P || echo "")"
        if [[ -z "$src" ]]; then
            echo "[run-pr] gm-vg294: --pin-run-dir '$PIN_RUN_DIR' is not a directory." >&2
            exit 2
        fi
    elif ! src="$(mpr_pin_resolve_run_dir "$runs_dir" "$USE_VERDICT")"; then
        echo "[run-pr] gm-vg294: no recorded '$USE_VERDICT' verdict to pin for $REPO_FULL#$PR_NUMBER." >&2
        echo "[run-pr]   searched: $runs_dir" >&2
        if [[ -d "$runs_dir" ]]; then
            echo "[run-pr]   A run dir must contain intake/$USE_VERDICT-review.md with a parseable '## Category'." >&2
            echo "[run-pr]   Nothing to pin means that reviewer never completed, or its output did not parse — either way there is no verdict here, and inventing one is exactly what this command must not do." >&2
        else
            echo "[run-pr]   No runs at all for this PR. Review it once first, then pin from that run." >&2
        fi
        exit 2
    fi

    # ---- 2. the reviewer must actually have spoken IN that run ----
    if ! pin_cat="$(mpr_pin_category "$src" "$USE_VERDICT")"; then
        echo "[run-pr] gm-vg294: $USE_VERDICT has no usable verdict in $src." >&2
        avail="$(mpr_pin_candidates "$src" | sed 's/^/[run-pr]     /' || true)"
        if [[ -n "$avail" ]]; then
            echo "[run-pr]   Pinnable in that run:" >&2
            printf '%s\n' "$avail" >&2
        else
            echo "[run-pr]   No reviewer in that run has a pinnable verdict." >&2
        fi
        exit 2
    fi
    conf="$(mpr_pin_confidence "$src" "$USE_VERDICT")"

    # ---- 3. the verdict must describe the code that is there NOW ----
    # A review is a statement about a specific diff. Applying its fix plan after
    # the contributor has pushed means applying a plan to code nobody reviewed —
    # the same class of wrongness as a hold citing a commit that no longer exists
    # (gm-rzah2). Refuse by default; --pin-stale-ok is an explicit human override
    # and is recorded as one.
    rec_head="$(mpr_pin_head_sha "$src")"
    live_head="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid // empty' 2>/dev/null || echo "")"
    if [[ "$PIN_STALE_OK" != "true" ]]; then
        if [[ -z "$rec_head" || -z "$live_head" ]]; then
            echo "[run-pr] gm-vg294: cannot confirm the pinned verdict is current (recorded head='${rec_head:-unknown}', live head='${live_head:-unknown}')." >&2
            echo "[run-pr]   Refusing rather than guessing. Re-review the PR, or pass --pin-stale-ok if you have checked the diff yourself." >&2
            exit 2
        fi
        if [[ "$rec_head" != "$live_head" ]]; then
            echo "[run-pr] gm-vg294: $USE_VERDICT reviewed ${rec_head:0:9}, but $REPO_FULL#$PR_NUMBER is now at ${live_head:0:9}." >&2
            echo "[run-pr]   The head moved after that verdict was recorded, so its fix plan describes code that is no longer what would be fixed." >&2
            echo "[run-pr]   Re-run the review to get a verdict on the current head, or pass --pin-stale-ok if you have read the new diff and the plan still applies." >&2
            exit 2
        fi
    fi

    # ---- 4. an actionable category needs something to act on ----
    if mpr_pin_category_needs_fix_plan "$pin_cat" && ! mpr_pin_has_fix_plan "$src" "$USE_VERDICT"; then
        echo "[run-pr] gm-vg294: $USE_VERDICT said '$pin_cat' but recorded no fix plan in $src." >&2
        echo "[run-pr]   A $pin_cat with nothing to do would hand the fix executor an empty plan; that is a reviewer output we cannot act on, not a decision to execute." >&2
        exit 2
    fi

    # ---- 5. fork into a fresh run dir ----
    # The source stays exactly as the ensemble wrote it. run-pr rewrites
    # review-decision.json and fix-plan.md as it goes, and overwriting the
    # ensemble's own record would erase the split that motivated the pin.
    stamp="$(date -u +%Y%m%dT%H%M%SZ)"
    dst="$runs_dir/$stamp"
    if ! mpr_pin_fork_run_dir "$src" "$dst"; then
        echo "[run-pr] gm-vg294: could not fork run dir $src -> $dst" >&2
        exit 1
    fi
    dst="$(cd "$dst" && pwd -P)"

    # ---- 6. re-derive the human-facing artifacts from the PINNED reviewer ----
    prov="$(mpr_pin_provenance_json \
        "$USE_VERDICT" "$src" "$pin_cat" "$conf" "$rec_head" "$live_head" \
        "$PIN_STALE_OK" "${GC_AGENT:-${USER:-unknown}}" \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$src/review-decision.json")"
    printf '%s\n' "$prov" > "$dst/pinned-verdict.json"

    mpr_pin_section "$src" "$USE_VERDICT" "## Fix Plan" > "$dst/fix-plan.md"

    author="$(jq -r '.author_login // ""' "$dst/review-decision.json" 2>/dev/null || echo "")"
    {
        echo "# Review Summary (pinned: $USE_VERDICT)"
        echo
        echo "- Decision: \`$pin_cat\`  (pinned from the $USE_VERDICT review by ${GC_AGENT:-${USER:-unknown}})"
        echo "- Confidence: \`$conf\`"
        echo "- Ensemble had: \`$(jq -r '.ensemble_category // "?"' <<<"$prov")\`  ·  split: $(jq -r '.reviewer_categories // {} | to_entries | map("\(.key)=\(.value)") | join(", ")' <<<"$prov")"
        echo "- Source run: \`$(basename "$src")\`  ·  head \`${rec_head:0:9}\`"
        echo "- Author: ${author:-unknown}"
        echo "- Repo: \`$REPO_FULL\`  PR: #$PR_NUMBER"
        echo
        echo "## Top Findings"
        mpr_pin_section "$src" "$USE_VERDICT" "## Top Findings"
        echo
        echo "## Test Coverage"
        mpr_pin_section "$src" "$USE_VERDICT" "## Test Coverage"
        echo
        if [[ -s "$dst/fix-plan.md" ]]; then
            echo "## Fix Plan"
            cat "$dst/fix-plan.md"
            echo
        fi
        risks="$(mpr_pin_section "$src" "$USE_VERDICT" "## Correctness Risks")"
        if [[ -n "$risks" ]]; then
            echo "## Correctness Risks"
            printf '%s\n' "$risks"
            echo
        fi
    } > "$dst/review-summary.md"

    # The contributor hears from the reviewer we pinned, not from a synthesis that
    # reached a different conclusion — a body arguing for one outcome above a
    # comment enacting another is worse than no comment.
    draft="$(mpr_pin_section "$src" "$USE_VERDICT" "## Contributor Draft")"
    if [[ -z "$draft" ]]; then
        draft="Thanks${author:+ @$author} for this. A maintainer reviewed the automated readings directly and is proceeding with \`$pin_cat\`."
    fi
    if [[ -n "$author" ]] && ! grep -Fq "@$author" <<<"$(head -n 3 <<<"$draft")"; then
        draft="$(printf '@%s\n\n%s' "$author" "$draft")"
    fi
    printf '%s\n' "$draft" > "$dst/contributor-draft.md"
    {
        printf '%s\n' "$draft"
        mpr_pin_coverage_note "$prov"
    } > "$dst/gh-review-body.md"

    # ---- 7. make the pinned judgment the decision the dispatch reads ----
    if ! mpr_pin_rewrite_decision "$dst" "$prov"; then
        echo "[run-pr] gm-vg294: failed to rewrite review-decision.json in $dst" >&2
        exit 1
    fi

    ln -sfn "$stamp" "$runs_dir/latest" 2>/dev/null || true
    RUN_DIR="$dst"

    echo "[run-pr] gm-vg294: pinned $USE_VERDICT verdict '$pin_cat' for $REPO_FULL#$PR_NUMBER at ${live_head:0:9}" >&2
    echo "[run-pr]   from $src -> $dst (no ensemble run; source run untouched)" >&2
    if [[ "$PIN_STALE_OK" == "true" && "$rec_head" != "$live_head" ]]; then
        echo "[run-pr]   WARNING: --pin-stale-ok — verdict was recorded at ${rec_head:0:9}, PR is at ${live_head:0:9}." >&2
    fi
    return 0
}

# gm-tiyk5y: false unless the salvage path below adopts a PRE-EXISTING run.
# A run this invocation produced was judged by the code running right now, so
# nothing about it can be policy-stale.
RUN_DIR_ADOPTED="false"

# ---------------- intake negative cache (INCIDENT 2026-08-22 §10) ----------------
#
# THE GAP THIS CLOSES. The cache added on 08-22 lived only in stack-review.sh.
# Fifteen hours later this path — the plain per-PR one — dead-lettered
# gastownhall/gascity#4878, a MERGEABLE PR, after five full-cost attempts, each
# one rediscovering that OUR OWN infrastructure was down (Claude accounts all
# rate-limited, local qwen returning 400, codex payload over the limit partly
# because we ship generated files in it). intake-failures.json was never written
# for that PR because nothing on this path could write it.
#
# Resolve the live head ONCE here and reuse it for the salvage check below,
# which used to re-fetch it. It is the cache key: a force-push is genuinely
# different work and must reset the count.
MPR_LIVE_HEAD="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" \
    --json headRefOid --jq '.headRefOid // empty' 2>/dev/null || echo "")"

# A pinned verdict (--use-verdict) spends nothing, so the cache must not gate it.
if [[ -z "$USE_VERDICT" && -n "$MPR_LIVE_HEAD" ]]; then
    if MPR_INTAKE_BLOCK_REASON="$(mpr_intake_blocked \
            "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" \
            "$OWNER" "$REPO_NAME" "$PR_NUMBER" "$MPR_LIVE_HEAD")"; then
        echo "[run-pr] $REPO_FULL#$PR_NUMBER: $MPR_INTAKE_BLOCK_REASON" >&2
        echo "[run-pr] Skipping without spending a single model call." >&2
        # Exit 8 means DEFERRED, NOT FAILED. order-review-queue.py must not book
        # this as a failed attempt — counting a skip we chose toward the
        # dead-letter threshold would eject the PR for our own thrift, which is
        # the §10 bug wearing a different hat.
        exit 8
    fi
fi

# ---------------- resume an interrupted review on retry (gm-wlghkr) ----------------
#
# gm-o3yvhx made an order-queue kill between "review completed" and "fix-executor
# pushed" record as a failed attempt (CAUSE_INTERRUPTED) rather than a silent
# terminal adopt, so the queue retries it. But retrying re-buys the WHOLE
# ensemble — every reviewer, every model call — to reach a verdict that already
# sits on disk, complete and still describing the current diff. That cost
# question is what gm-o3yvhx spun out as gm-wlghkr.
#
# This reuses gm-cyzfs3's existing salvage gate (phase == "completed", pr/repo/
# category cross-check, exact head match — see mpr_salvage_completed_run in
# review-failure-lib.sh) from a SECOND call site: pre-flight, before either
# attempt_stack_aware_review or run_review would spend anything, instead of
# only post-hoc when review-pr exits without a run dir. The identity and
# freshness rules do not change — that function needs no modification for
# this — only WHEN they get consulted does.
#
# The exact-head-match requirement already excludes the one case that would
# make reuse wrong: if a prior attempt's fix-executor had already pushed
# before being killed, the live head would have moved past what the adopted
# run reviewed, and the salvage refuses. So this cannot resurrect a review
# whose fix has already landed — it only fires in the narrower "review
# finished, nothing pushed yet" window.
#
# Gated to the autonomous queue (GC_MPR_QUEUE_RUN=1, the same caller-authority
# marker checked above): a human re-running this by hand asked for a fresh
# review, and silently handing back an old verdict instead would defeat that
# ask. The queue is the only caller that can retry a run without knowing it
# already completed.
#
# Setting RUN_DIR_ADOPTED="true" on a hit reuses gm-tiyk5y's existing
# policy-staleness recheck for free: mpr_adopted_veto_still_stands already
# treats "any adopted run, of any age" uniformly, so a CodeQL veto recorded
# before a scope change that has since shipped is recomputed rather than
# blindly replayed.
attempt_review_reuse() {
    [[ "${GC_MPR_QUEUE_RUN:-0}" == "1" ]] || return 1
    [[ -n "$MPR_LIVE_HEAD" ]] || return 1
    local reused
    reused="$(mpr_salvage_completed_run \
        "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" \
        "$OWNER" "$REPO_NAME" "$PR_NUMBER" "$MPR_LIVE_HEAD")" || return 1
    RUN_DIR="$reused"
    RUN_DIR_ADOPTED="true"
    echo "[run-pr] gm-wlghkr: a prior interrupted attempt already has a completed, head-matching review — reusing it instead of re-running the ensemble: $RUN_DIR" >&2
    return 0
}

if [[ -n "$USE_VERDICT" ]]; then
    prepare_pinned_run
elif attempt_review_reuse; then
    :
elif ! attempt_stack_aware_review; then
    RUN_DIR="$(run_review)"
fi
if [[ ! -d "$RUN_DIR" ]]; then
    # gm-cyzfs3: review-pr's ONLY handoff channel is its final `echo "$RUN_DIR"`,
    # so a non-zero exit ANYWHERE after synthesis discards a review that already
    # ran to completion — every artifact written, every post-synthesis gate
    # (CodeQL veto, human-review hold) already applied. run-pr used to report
    # "did not return a run directory" and exit 1; the order queue booked that as
    # a failed attempt, and five of them dead-lettered the PR permanently.
    # Measured: 12 of 19 dead-lettered PRs had a complete review on disk, one of
    # them category=auto-merge.
    #
    # Adopt such a run instead of discarding it. The gate is phase == "completed"
    # (plus a pr_number/repo/category cross-check) — see the long rationale on
    # mpr_salvage_completed_run in scripts/review-failure-lib.sh for why an
    # earlier phase is NOT safe to adopt. Everything downstream of here — the
    # CodeQL escalation, the mergeable-category guard, publish — runs exactly as
    # it would have on the handoff that was lost, so this recovers the run
    # without shortcutting a single gate.
    #
    # The live head is resolved HERE rather than reused from earlier in the run:
    # the point of the check is that the run dir on disk may predate a
    # force-push, so it must be compared against the head as it is NOW. An
    # unresolvable head (gh down, rate-limited) yields empty, and the salvage
    # refuses rather than guessing — a stale verdict applied to a new diff is
    # exactly the failure this recovery must not introduce.
    # NOT reused from MPR_LIVE_HEAD above. That one is resolved BEFORE the
    # review, which is correct for deciding what to spend on but wrong here: a
    # review can run for many minutes, and if the contributor force-pushes
    # during it, the pre-flight head still matches the run dir we are about to
    # adopt — so the salvage would accept a verdict for a diff that no longer
    # exists, which is the one failure this recovery must not introduce. The
    # comparison has to be against the head as it is NOW.
    SALVAGE_LIVE_HEAD="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" \
        --json headRefOid --jq '.headRefOid // empty' 2>/dev/null || echo "")"
    if SALVAGED_RUN_DIR="$(mpr_salvage_completed_run \
            "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" \
            "$OWNER" "$REPO_NAME" "$PR_NUMBER" "$SALVAGE_LIVE_HEAD")"; then
        RUN_DIR="$SALVAGED_RUN_DIR"
        # gm-tiyk5y: an ADOPTED run was decided at some earlier wall-clock time,
        # so its recorded verdicts may predate a policy change that has since
        # shipped. The guards above prove the run describes the right DIFF; they
        # cannot prove it was judged by the CURRENT rules. Downstream gates that
        # replay a recorded verdict must know they are replaying rather than
        # reading a decision this invocation just made.
        RUN_DIR_ADOPTED="true"
        echo "[run-pr] gm-cyzfs3: review-pr exited without returning a run dir, but left a COMPLETED review — adopting it: $RUN_DIR" >&2
        echo "[run-pr]   (phase=completed, decision matches ${OWNER}/${REPO_NAME}#${PR_NUMBER} at ${SALVAGE_LIVE_HEAD:0:9}; all post-synthesis gates had already run)" >&2
    else
        echo "review-pr did not return a run directory" >&2
        mpr_review_failure_report "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" \
            "$OWNER" "$REPO_NAME" "$PR_NUMBER" >&2
        # Record it against the head so the NEXT attempt is free. Classified
        # from the newest run dir on disk — review-pr.sh exits 1 when no intake
        # leg completes (review-pr.sh:1032) but still leaves its artifacts, and
        # those artifacts are the only place the provider says WHY.
        if [[ -n "$MPR_LIVE_HEAD" ]]; then
            MPR_FAIL_RUN_DIR="$(mpr_newest_run_dir \
                "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" \
                "$OWNER" "$REPO_NAME" "$PR_NUMBER")"
            MPR_FAIL_CAUSE="unknown"
            [[ -n "$MPR_FAIL_RUN_DIR" && -d "$MPR_FAIL_RUN_DIR" ]] \
                && MPR_FAIL_CAUSE="$(mpr_classify_intake_failure "$MPR_FAIL_RUN_DIR")"
            mpr_record_intake_failure "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" \
                "$OWNER" "$REPO_NAME" "$PR_NUMBER" "$MPR_LIVE_HEAD" "$MPR_FAIL_CAUSE"
        fi
        exit 1
    fi
fi

refresh_locals_from_run_dir

process_content_dependencies

# ---------------- maintainer issue cross-reference (gm-tkpor.7) ----------------
#
# A per-PR step that runs AFTER intake/synthesis and is INDEPENDENT of the merge
# decision — placed here so it fires for EVERY in-scope PR, before any hold/exit
# gate below (so a held / request-changes / superseded PR still gets its issue
# cross-reference). Fully fail-open: the whole step is wrapped so nothing it does
# (a model call, a gh write, a bd create) can ever break the merge pipeline. It
# reuses the run dir's already-fetched diff + metadata. Mode resolves from
# GC_MPR_ISSUE_XREF_MODE (default write); the autonomous order queue ships it set
# to `shadow` (see orders/maintainer-pr-review-queue.toml) so eval beads accrue
# for operator review before the queue writes to PRs unattended. Scope + every
# other behavior lives in scripts/issue-xref-lib.sh; see docs/issue-xref.md.
run_issue_xref_step() {
    [[ "$(issue_xref_mode)" != "off" ]] || return 0
    issue_xref_scope_ok "$REPO_FULL" || return 0
    local xref_dir="$RUN_DIR/issue-xref"
    mkdir -p "$xref_dir" 2>/dev/null || true
    issue_xref_run --repo "$REPO_FULL" --pr "$PR_NUMBER" \
        --record-dir "$xref_dir" \
        --diff-file "$RUN_DIR/diff.patch" \
        --metadata "$RUN_DIR/metadata.json" >/dev/null 2>>"$xref_dir/step.stderr.txt" || true
}
( set +e; run_issue_xref_step ) || true

# ---------------- category/state guards ----------------

apply_mergeable_category_guard() {
    [[ "$CATEGORY" == "auto-merge" ]] || return 0

    local mergeable
    mergeable="$(jq -r '.mergeable // empty' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
    if [[ -z "$mergeable" || "$mergeable" == "null" ]]; then
        mergeable="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json mergeable --jq '.mergeable' 2>/dev/null || echo "UNKNOWN")"
    fi
    [[ "$mergeable" == "CONFLICTING" ]] || return 0

    echo "[run-pr] auto-merge requires mergeable=MERGEABLE; got CONFLICTING for PR #$PR_NUMBER, downgrading to fix-merge" >&2
    cat > "$RUN_DIR/fix-plan.md" <<EOF
Resolve the merge conflicts preventing PR #$PR_NUMBER from merging:
- Merge or rebase the current base branch into the PR branch.
- Resolve conflict markers while preserving the contributor's intended behavior.
- Run the relevant validation for the touched files.
- Commit only the conflict-resolution changes with contributor attribution.
EOF

    {
        echo
        echo "## Orchestrator Guard"
        echo
        echo "Downgraded from \`auto-merge\` to \`fix-merge\` because GitHub reports \`mergeable=CONFLICTING\`."
    } >> "$RUN_DIR/review-summary.md"

    # This guard is the ONE legitimate place the orchestrator overrides
    # synthesis: auto-merge → fix-merge on mergeable=CONFLICTING. The
    # `orchestrator_overrode_synthesis` flag records that intent so
    # downstream consumers (humans, dashboards) can tell synthesis vs.
    # orchestrator authorship apart. See gm-jqhba5.
    jq --arg original "$CATEGORY" \
       --arg mergeable "$mergeable" \
       '. + {
          category: "fix-merge",
          original_category: $original,
          synthesis_category: $original,
          downgrade_reason: "mergeable=CONFLICTING",
          mergeable_at_guard: $mergeable,
          has_fix_plan: true,
          orchestrator_overrode_synthesis: true
       }' "$RUN_DIR/review-decision.json" > "$RUN_DIR/review-decision.json.tmp"
    mv -f "$RUN_DIR/review-decision.json.tmp" "$RUN_DIR/review-decision.json"

    CATEGORY="fix-merge"
    HAS_FIX_PLAN="true"
}

# maybe_rebase_on_conflict — gm-vs5r954 wiring.
#
# For the three merge-intent categories, if GitHub reports the PR as CONFLICTING
# right now, TRY an automatic rebase onto the base before any hold/downgrade
# happens. attempt_rebase_against_base resolves only provably-trivial conflicts;
# on success it force-pushes the rebased branch (so a subsequent mergeable
# re-check is clean) and we let the normal flow continue. On a real conflict it
# has already aborted + filed a routing bead, and we simply fall through to the
# existing CONFLICTING handling (auto-merge → fix-merge downgrade guard, or the
# publish-review label-and-stopgap path) — no misleading comment, ROUTE not
# guess.
#
# Must run BEFORE apply_mergeable_category_guard: if the rebase clears the
# conflict, the auto-merge→fix-merge downgrade guard re-reads mergeable from
# GitHub, sees it is no longer CONFLICTING, and correctly leaves the category
# alone. For fix-merge/cherry-pick it means the fix-executor's base merge starts
# from an already-rebased branch.
maybe_rebase_on_conflict() {
    case "$CATEGORY" in
        auto-merge|fix-merge|cherry-pick) ;;
        *) return 0 ;;
    esac

    local mergeable
    mergeable="$(jq -r '.mergeable // empty' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
    if [[ -z "$mergeable" || "$mergeable" == "null" ]]; then
        mergeable="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json mergeable --jq '.mergeable' 2>/dev/null || echo "UNKNOWN")"
    fi
    [[ "$mergeable" == "CONFLICTING" ]] || return 0

    if attempt_rebase_against_base; then
        # Rebase landed (or was unnecessary). Refresh the cached mergeable in
        # metadata.json so the downstream guard/gate see the resolved state and
        # don't act on the now-stale CONFLICTING snapshot.
        local fresh
        fresh="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json mergeable --jq '.mergeable' 2>/dev/null || echo "UNKNOWN")"
        jq --arg m "$fresh" '.mergeable = $m' "$RUN_DIR/metadata.json" > "$RUN_DIR/metadata.json.tmp" 2>/dev/null \
            && mv -f "$RUN_DIR/metadata.json.tmp" "$RUN_DIR/metadata.json"
        echo "[rebase] post-rebase mergeable for PR #$PR_NUMBER is now '$fresh'" >&2
    fi
    # On failure we deliberately do nothing here — the existing CONFLICTING
    # handling downstream takes over (and the routing bead is already filed).
    return 0
}

# ---------------- fix executor ----------------

# gm-a14wl4: the default fix-executor path below pushed a maintainer fix
# straight from the model with zero local verification — the only gate was
# the remote pre-push hook, whose rejection fell through generically instead
# of the more specific local_gate_failed class push-denial-lib.sh already
# knows how to explain (hold text + contributor note + no-diff-publish, all
# already correct and tested). This runs the SAME gate-discovery-lib.sh
# machinery Phase A (GC_MPR_GATE_STATE_LOOP=1, gm-3fx1b2) already uses, but
# as a single non-looping preflight bolted onto the default path — NOT a
# promotion of that flag. No retry loop, no changed model prompt: just "run
# the repo's own gates once before pushing; if they fail, hold with the same
# local_gate_failed vocabulary the caller already handles."
#
# _fx_diff_is_gate_inert <log_file> <baseline_ref> — gm-mvfzu3.
# Answers "does anything in THIS gate's own captured failure output point at
# anything the fix diff touched" — evidence-based, not file-extension-based.
# A real content-caused failure (a lint finding, a compile error, a failing
# assertion) names the file it's unhappy with; a lock conflict, an OOM kill,
# or any other infrastructure fault almost never does, regardless of whether
# the diff happens to touch a doc file or a source file. Judging by what the
# tool actually said, rather than guessing from a changed path's extension
# which gates it could plausibly affect, is what makes this rule general
# instead of a per-tool string match: it needs no idea what golangci-lint's
# lock message looks like, only whether <log_file> mentions any path <diff>
# touched.
#
# Fails CLOSED: a missing baseline_ref, an empty/missing <log_file> (nothing
# to search), a git error, or zero changed paths all return 1 (not inert) —
# "can't tell" defaults to "may be genuine, stay blocking," never to "safe to
# wave through." Returns 1 the instant ANY changed path is found in the log;
# one implicated file is enough to keep the gate blocking.
_fx_diff_is_gate_inert() {
    local log_file="$1" baseline_ref="$2"
    [[ -n "$baseline_ref" ]] || return 1
    [[ -s "$log_file" ]] || return 1

    local changed
    changed="$(git diff --name-only "$baseline_ref" HEAD -- . 2>/dev/null)" || return 1
    [[ -n "$changed" ]] || return 1

    local path
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        grep -qF -- "$path" "$log_file" 2>/dev/null && return 1
    done <<< "$changed"

    return 0
}

# _fx_fixup_failure_is_flaky <name> <cmd> <timeout> <gate_dir> <toolchain_env>
# gm-pi2d1j. Called only for a gate that has already survived every cheaper
# narrowing check (fails/times out on neither both trees nor is gate-inert) —
# the rare case, not the common one, so re-running a whole gate command here
# instead of just its allotted per-gate timeout is an acceptable cost.
#
# Re-runs <cmd> on the FIXUP tree — cwd, exactly like the original run that
# produced the recorded failure this is re-checking, never the baseline
# worktree — up to GC_MPR_GATE_FLAKE_RERUNS more times (default 2, so up to 3
# total observations counting the original). Returns true (flaky, caller
# should drop it) the moment any re-run PASSES: a failure that doesn't
# reproduce on the very tree/command that supposedly caused it can't be
# pinned on the fix no matter how clean the baseline looked. Returns false
# (stays blocking) only once every re-run has failed or timed out — the
# original failure reproduces deterministically.
#
# Re-runs the WHOLE gate command, not a scoped subset (e.g. just the one
# failing test/package) — scoping down needs per-toolchain parsing of the
# gate's own failure output (Go test names, pytest node ids, ...), which is
# its own harder, language-specific plausibility check, not this one.
#
# GC_MPR_GATE_FLAKE_RERUNS=0 disables this check entirely: every gate that
# reaches here stays blocking on the strength of the single recorded fixup
# failure alone, same as before this bead.
_fx_fixup_failure_is_flaky() {
    local name="$1" cmd="$2" gtimeout="$3" gate_dir="$4" toolchain_env="$5"
    local reruns="${GC_MPR_GATE_FLAKE_RERUNS:-2}"
    [[ "$reruns" =~ ^[0-9]+$ ]] || reruns=2
    (( reruns > 0 )) || return 1

    local bslug rlog rstatus i
    bslug="$(_gate_slug "$name")"
    for (( i = 1; i <= reruns; i++ )); do
        rlog="$gate_dir/rerun-${bslug}-${i}.log"
        rstatus="$(run_one_gate "." "$cmd" "$gtimeout" "$rlog" "$toolchain_env")"
        if [[ "$rstatus" == "pass" ]]; then
            _gate_log "baseline-narrow: $name rerun $i/$reruns on the fixup tree PASSED — original failure was non-deterministic, not held against this fix"
            return 0
        fi
    done
    return 1
}

# _fx_gate_class_is_content_comparable <cls> <cmd> — gm-cyxxl rework (mayor
# 2026-09-15 review of gm-k7b52l). Gates a call to
# _fx_baseline_failure_has_new_content below on whether this gate's CLASS
# produces stable, content-addressable output in the first place.
#
# Deterministic, finding-producing classes (fmt/lint/vet/check/build) emit
# output that reappears byte-for-byte identical across runs of the SAME tree:
# a lint finding or compile error names a file:line and doesn't change unless
# the tree does. `test`-class output does not — per-test timing suffixes
# ("--- PASS: TestFoo (4.00s)") and Go's own non-deterministic test/package
# scheduling make a real make-test/go-test log differ from a byte-identical
# rerun almost line-for-line. The mayor's replay of 60 historical gate-check
# runs found the unconditional comm -13 comparison this bead originally
# shipped would flip EVERY make-test (15/15) and go-test (8/8) double-failure
# from environmental to blocking — all spurious timing noise — while
# lint-class flips were mostly real findings. `test` gates fall back to the
# pre-gm-cyxxl status-only classification here (both trees fail =>
# environmental), same as before this bead; the existing flake re-run
# handling (_fx_fixup_failure_is_flaky) already covers the baseline-passes
# side of that world.
#
# `workflow` and `precommit` gates carry no useful class of their own —
# _discover_workflow_gates stamps every extracted CI step "workflow" and
# _discover_precommit_gate stamps its one gate "precommit" regardless of
# which underlying tool actually ran (gate-discovery-lib.sh) — so their
# comparability is derived from the COMMAND text instead, reusing the same
# _GATE_WORKFLOW_ALLOW tool vocabulary already trusted to identify a safe gate
# command in the first place. The mayor's replay found a workflow step
# running `make test` (gate name "workflow-11" in 4 of the 60 runs) exactly as
# timing-noisy as a native test-class gate, so a test-tool match is checked
# FIRST and wins over the general allow-list match. Anything matching neither
# pattern (an unrecognized cmd, or precommit's own literal
# "pre-commit run --all-files", which names no single tool at all) defaults to
# NOT comparable — the old, safe, status-only behavior — rather than guessing
# at a tool this function has never seen.
_fx_gate_class_is_content_comparable() {
    local cls="$1" cmd="$2"
    case "$cls" in
        fmt|lint|vet|check|build) return 0 ;;
        test) return 1 ;;
    esac
    printf '%s' "$cmd" | grep -qE 'make[[:space:]]+test|go[[:space:]]+test|cargo[[:space:]]+test|npm[[:space:]]+(run[[:space:]]+)?test|pytest' 2>/dev/null && return 1
    printf '%s' "$cmd" | grep -qE "($_GATE_WORKFLOW_ALLOW)" 2>/dev/null && return 0
    return 1
}

# _fx_baseline_failure_has_new_content <fixup_log> <baseline_log> <baseline_ref>
# — gm-cyxxl. Answers "does the fixup tree's failure output for this gate say
# anything the baseline tree's own failure output for the SAME gate doesn't" —
# the per-gate analogue of _fx_diff_is_gate_inert above, for the case where
# BOTH trees already fail/time out (the caller's bstatus branch, not the
# bstatus==pass one _fx_diff_is_gate_inert guards). Only called for a gate
# whose class _fx_gate_class_is_content_comparable (above) has already judged
# capable of producing stable output — never for a `test`-class gate. A gate
# failing identically on both trees is pre-existing breakage; a gate whose
# fixup-side output is a strict superset of its baseline-side output has NEW
# findings on top of that pre-existing failure, and those are the fixup's
# fault regardless of what the gate's pass/fail STATUS says on either side.
#
# gm-cyxxl: gascity pr-5840 baselined make-check as "environmental" (failed on
# both trees) purely from status. It missed that the fixup run had 3
# redefines-builtin-id findings (lines 398/434/464) where the baseline run had
# only 1 (line 398, pre-existing) -- our own fix commit added the other two,
# and GitHub CI failed on exactly those. A gate that fails on both sides has
# to compare WHAT failed, not just THAT it failed.
#
# Line-set comparison (comm -13, sorted+deduped): order and repeat-count don't
# matter, only "did a line appear in the fixup log that never appeared in the
# baseline log at all". Deliberately NOT a smarter per-tool parse (parsing
# golangci-lint's own finding format, "N tests failed" counts, ...) — that's
# exactly the per-tool special-casing _fx_diff_is_gate_inert's own header
# rejects sibling-wide, and a generic line-presence check catches the gm-cyxxl
# shape without knowing anything about revive or Go.
#
# gm-4s791z: pure line-set comparison over-triggers when a fix shifts a
# pre-existing finding's line number (inserts/deletes above it in a file it
# touches) — same finding, new line, textually "new" under comm -13. Lines
# shaped like a tool finding (path:line:col:message) are compared as a
# (path, message) MULTISET with line/col stripped instead, so only a genuine
# increase in a finding's count counts as new; a shifted-but-otherwise-
# unchanged finding contributes zero. Lines without that shape keep the plain
# line-set behavior above.
#
# gm-cyxxl rework, mayor ask #2: raw comm -13 alone still treats ANY textual
# difference as "new content", including infra noise that never touches a
# path the fix changed (golangci-lint's "parallel golangci-lint is running"
# lock-conflict message, real incidents #6201/#4933 — see
# _seed_lock_conflict_log in the test suite — names no path at all and can
# still differ byte-for-byte between two runs, e.g. in the exit code make
# reports for the killed sub-process). So a non-empty new_lines is not
# trusted on its own: at least one new line must also mention a path this
# fix diff actually touched (git diff --name-only baseline_ref..HEAD),
# reusing _fx_diff_is_gate_inert's own evidence-based technique against
# new_lines specifically instead of the whole log.
#
# Fails CLOSED toward "no new content" (safe to keep today's environmental
# classification), NOT toward blocking, when there's nothing to compare: an
# empty/missing fixup log carries no lines at all, so by definition nothing in
# it can be "new" -- this is the one case where "can't tell" and "provably
# none" coincide, unlike _fx_diff_is_gate_inert's baseline_ref/log_file
# preconditions (there, missing data is genuinely ambiguous). A missing
# baseline log (shouldn't happen -- run_one_gate always creates its logfile
# via shell redirection, even for a silent command) is treated as "no prior
# content", so any fixup content at all counts as new. The same "fail toward
# no new content" direction extends to the new path check: no baseline_ref, a
# git error, or zero changed paths all mean there is no fix-caused difference
# between the trees to even attribute new_lines to, so they resolve to "no new
# content" too — the OPPOSITE of _fx_diff_is_gate_inert's own "can't tell, stay
# blocking" direction, kept deliberately asymmetric because the two functions
# face opposite ambiguities (see _fx_diff_is_gate_inert's header).
_fx_baseline_failure_has_new_content() {
    local fixup_log="$1" baseline_log="$2" baseline_ref="$3"
    [[ -s "$fixup_log" ]] || return 1

    if [[ ! -f "$baseline_log" ]]; then
        return 0
    fi

    # finding_re: path:line:col: — the shape golangci-lint/revive/go vet etc.
    # emit. key_sed strips the :line:col: back off, leaving path + a \x01
    # separator + message, so comm -13 on the (unsorted-count-preserving)
    # sorted key streams below counts occurrences per (path, message) rather
    # than per exact line.
    local finding_re='^[^:[:space:]][^:]*:[0-9]+:[0-9]+:'
    local key_sed="s/^([^:[:space:]][^:]*):[0-9]+:[0-9]+:/\\1$(printf '\x01')/"

    local new_unkeyed
    new_unkeyed="$(comm -13 \
        <(grep -vE "$finding_re" -- "$baseline_log" 2>/dev/null | sort -u) \
        <(grep -vE "$finding_re" -- "$fixup_log" 2>/dev/null | sort -u) \
        2>/dev/null)"

    local new_keyed
    new_keyed="$(comm -13 \
        <(grep -E "$finding_re" -- "$baseline_log" 2>/dev/null | sed -E "$key_sed" | sort) \
        <(grep -E "$finding_re" -- "$fixup_log" 2>/dev/null | sed -E "$key_sed" | sort) \
        2>/dev/null)"

    [[ -n "$new_unkeyed" || -n "$new_keyed" ]] || return 1

    [[ -n "$baseline_ref" ]] || return 1
    local changed
    changed="$(git diff --name-only "$baseline_ref" HEAD -- . 2>/dev/null)" || return 1
    [[ -n "$changed" ]] || return 1

    local path kpath kmsg
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        grep -qF -- "$path" <<< "$new_unkeyed" && return 0
        if [[ -n "$new_keyed" ]]; then
            while IFS=$'\x01' read -r kpath kmsg; do
                [[ -n "$kpath" ]] || continue
                [[ "$kpath" == *"$path"* ]] && return 0
            done <<< "$new_keyed"
        fi
    done <<< "$changed"

    return 1
}

# _fx_baseline_narrow_fail_set <gate_dir> <baseline_ref> — gm-azd0go Ask 1.
# fx_gate_check (below) rejects a fix on ANY local gate failure, but a gate can
# fail for reasons that have nothing to do with the fix: host-tool drift, a
# flaky suite, or a failure already present on the tree we branched from. This
# re-runs ONLY the gates that failed/timed-out in <gate_dir>/gate-results.json
# against a throwaway worktree checked out at <baseline_ref>.
#
# gm-azd0go Note 1: <baseline_ref> MUST be the exact tree the fixup was
# applied to — contributor tip PLUS the base merge, if fx_gate_check's caller
# performed one — never the bare contributor tip. If a base merge happened,
# baselining against the bare tip compares the fixup to a tree it never
# actually started from: a gate the merge alone would have broken could get
# wrongly absorbed as "environmental" against a tip that never had the
# problem, or a gate that only fails because of the merge could wrongly show
# as "blocking" (it passes on the pre-merge tip). Callers pass head_pre_model
# (captured after any base-merge attempt, before the model runs) as
# baseline_ref for this reason — see both fx_gate_check call sites in the
# fix-executor path below.
#
# A gate that fails/times out on BOTH trees is dropped from the blocking set
# UNLESS the fixup's own failure output contains something new the baseline's
# doesn't (see baseline-partial-regression.txt below) — in which case it stays
# blocking, exactly as if only the fixup tree had failed.
# <gate_dir>/gate-summary.json's fail_set/failed/timed_out are rewritten in
# place to cover only gates that are clean on the baseline, broken on the
# fixup, or broken on both but with new content on the fixup side. Dropped
# names are logged to one of four files for the caller to surface to the
# contributor, plus a fifth for names that stayed blocking despite failing on
# both trees:
#   baseline-environmental.txt — fails on both trees, no timeout involved.
#     Genuinely pre-existing breakage: both runs finished and both broke the
#     same way.
#   baseline-unknowable.txt    — a timeout was involved on at least one side
#     (gm-azd0go Note 2). Deliberately NOT called "environmental": a timeout
#     only says the gate didn't finish inside our local budget, not that it
#     would have failed. Whether it's genuinely broken is unknowable from
#     this box alone — GitHub CI is the backstop that actually answers it
#     (mpr only merges on green CI), so don't "fix" this by trying to make
#     the local run more conclusive; that's the wrong layer to solve it at.
#   baseline-infra-flake.txt   — gm-mvfzu3: baseline PASSES cleanly (no
#     failure, no timeout on either side) AND _fx_diff_is_gate_inert says
#     nothing in the fixup gate's OWN captured failure output names anything
#     the fix diff touched. A clean baseline pass looks like proof the fix
#     caused a regression — that inference only holds when the failure is
#     actually about something the diff touched. Judging by the tool's own
#     words instead of guessing from changed-file extensions is what makes
#     this general: a doc-only diff and a diff that edits a Go test file both
#     land here when the failure text is silent about which file it's unhappy
#     with (e.g. "parallel golangci-lint is running" — a lock conflict, not a
#     finding against any path), and a diff that DOES get named in the log
#     stays blocking no matter how innocuous the changed extension looks.
#     This is a SIBLING bucket, not a reinterpretation of "environmental"
#     (which implies the failure reproduces on both trees — it doesn't here)
#     or "unknowable" (which implies a timeout — there isn't one); same shape
#     as gm-1vci5a's ci_settled field: new nuance gets its own name and its
#     own accurate wording instead of being folded into an existing one.
#   baseline-flake-suspected.txt — gm-pi2d1j: baseline passes cleanly AND the
#     gate's own failure log DOES name something the diff touched (so it is
#     not gate-inert, above), but re-running the SAME gate command on the
#     FIXUP tree itself (see _fx_fixup_failure_is_flaky) does not reproduce
#     the failure on every attempt. A single fixup-tree run that fails once
#     and a single baseline run that passes once look exactly like "the fix
#     broke this" even when the gate is simply flaky and the coin landed
#     wrong on both sides that one time — gascity#4933: a ~176-package test
#     gate SIGKILL'd one unrelated package on the recorded fixup run, passed
#     clean on the baseline run, and mpr told the human "the FIXUP has to
#     change"; a manual re-run of the exact same fixup commit passed in 14s.
#     Only a fixup-tree failure that reproduces on every re-run is trusted as
#     deterministic evidence of a real regression.
#   baseline-partial-regression.txt — gm-cyxxl: fails/times out on BOTH trees
#     (like baseline-environmental.txt) but the fixup gate's own recorded
#     failure output contains content — a line — that never appears anywhere
#     in the baseline re-run's own output for the same gate. "Both sides are
#     red" is not proof the fixup is innocent when the two reds don't say the
#     same thing: gascity pr-5840's make-check failed on both the baseline (1
#     revive finding, pre-existing) and the fixup (3 findings — the same one
#     plus 2 new ones the fix commit itself introduced), and status-only
#     comparison waved the 2 new ones through as "environmental" right up
#     until GitHub CI failed on exactly them. Unlike the other four buckets,
#     this one does NOT shrink the blocking set — it's a strict SUBSET
#     annotation of gates that were already going to stay blocking anyway
#     (see _fx_baseline_failure_has_new_content), so it's written whenever
#     non-empty, independent of whether anything else in this run needed
#     gate-summary.json rewritten at all.
#
# Can only ever SHRINK the blocking set, never grow or reclassify it the other
# way. Any error along the way (git missing, worktree add/remove failure,
# malformed JSON) leaves gate-summary.json completely untouched — the caller
# must treat "no rewrite happened" as "fall back to the original, fully-
# blocking fail_set", never as "narrowing ran and found nothing environmental".
_fx_baseline_narrow_fail_set() {
    local gate_dir="$1" baseline_ref="$2"
    local results_json="$gate_dir/gate-results.json"
    local summary_json="$gate_dir/gate-summary.json"
    [[ -f "$results_json" && -f "$summary_json" ]] || return 1
    [[ -n "$baseline_ref" ]] || return 1

    local rows
    rows="$(jq -r '.[] | select(.status=="fail" or .status=="timeout") | [.name,.class,.command,.status] | @tsv' "$results_json" 2>/dev/null)" || return 1
    [[ -n "$rows" ]] || return 1

    local wt_dir="$gate_dir/baseline-tree"
    rm -rf "$wt_dir"
    if ! git worktree add --detach "$wt_dir" "$baseline_ref" >"$gate_dir/baseline-worktree.log" 2>&1; then
        _gate_log "baseline-narrow: git worktree add failed for $baseline_ref — falling back to un-narrowed fail_set"
        return 1
    fi

    # gm-xing22: capture the repo now, from $wt_dir itself (known-good,
    # absolute) rather than trusting ambient cwd at the `worktree remove`
    # below — cleanup paths in this script routinely run from outside the
    # repo. --git-common-dir, not --show-toplevel: inside a linked worktree
    # the latter returns the worktree itself, which stops existing once the
    # remove below succeeds.
    local repo_root
    repo_root="$(git -C "$wt_dir" rev-parse --path-format=absolute --git-common-dir)"

    # gm-azd0go Ask 2 (mayor redirect): use the baseline tree's OWN pinned
    # golangci-lint version/cache, not the fixup tree's — a fixup that bumps
    # GOLANGCI_LINT_VERSION must not have its baseline re-check silently pick
    # up the fixup's new pin, and this re-check gets its own fresh per-run
    # lint cache (Finding A) alongside the fixup loop's.
    local toolchain_env
    toolchain_env="$(_gate_toolchain_env "$wt_dir" "$gate_dir/golangci-lint-cache")"

    # gm-pi2d1j: _fx_fixup_failure_is_flaky (below) re-runs a would-be-blocking
    # gate on the FIXUP tree itself, so it needs that tree's own toolchain env
    # too. "." — not repo_root above, which is $wt_dir's (the baseline
    # worktree's) --git-common-dir — matches fx_gate_check's own
    # `run_gates_locally "." "$gate_dir" 0` call that produced the original
    # fixup failure this re-checks. Same shared per-run lint cache as
    # $toolchain_env (Finding A, cited above): safe across both trees for the
    # life of this one run.
    local toolchain_env_fixup
    toolchain_env_fixup="$(_gate_toolchain_env "." "$gate_dir/golangci-lint-cache")"

    local env_names=() unknowable_names=() infra_names=() flake_names=() blocking_names=() partial_regression_names=() blocking_failed=0 blocking_timed_out=0
    local name cls cmd fixup_status gtimeout bstatus blog bslug
    while IFS=$'\t' read -r name cls cmd fixup_status; do
        [[ -n "$name" ]] || continue
        gtimeout="$(_gate_timeout_for_class "$cls")"
        bslug="$(_gate_slug "$name")"
        blog="$gate_dir/baseline-${bslug}.log"
        # gm-azd0go Note 3: -affected/-changed style targets compute their set
        # from each tree's own history, so this baseline re-check can
        # legitimately run a DIFFERENT sub-test set than the fixup run did for
        # the same nominal gate name. Accepted: the asymmetry errs toward
        # blocking (a baseline run that happens to cover less can only fail to
        # prove "environmental", never wrongly prove it), never toward
        # silently waving through a real regression.
        bstatus="$(run_one_gate "$wt_dir" "$cmd" "$gtimeout" "$blog" "$toolchain_env")"
        if [[ "$bstatus" == "fail" || "$bstatus" == "timeout" ]]; then
            if [[ "$fixup_status" == "timeout" || "$bstatus" == "timeout" ]]; then
                unknowable_names+=("$name")
                _gate_log "baseline-narrow: $name — fixup=$fixup_status baseline=$bstatus, a timeout is involved — unknowable locally, dropped (GitHub CI is the backstop)"
            elif _fx_gate_class_is_content_comparable "$cls" "$cmd" && \
                 _fx_baseline_failure_has_new_content "$gate_dir/gate-${bslug}.log" "$blog" "$baseline_ref"; then
                blocking_names+=("$name")
                partial_regression_names+=("$name")
                blocking_failed=$((blocking_failed + 1))
                _gate_log "baseline-narrow: $name also $bstatus on pre-fixup tree, but the fixup's own failure output has content the baseline's doesn't (new findings on top of a pre-existing failure) — genuinely caused by this fix, still blocking"
            else
                env_names+=("$name")
                _gate_log "baseline-narrow: $name also $bstatus on pre-fixup tree — environmental, dropped"
            fi
        elif _fx_diff_is_gate_inert "$gate_dir/gate-${bslug}.log" "$baseline_ref"; then
            infra_names+=("$name")
            _gate_log "baseline-narrow: $name passes on pre-fixup tree and nothing in its own failure output points at anything this fix touched — infrastructure, dropped"
        elif _fx_fixup_failure_is_flaky "$name" "$cmd" "$gtimeout" "$gate_dir" "$toolchain_env_fixup"; then
            flake_names+=("$name")
            _gate_log "baseline-narrow: $name passes on pre-fixup tree, but did not reproduce on repeated re-runs of the fixup tree — non-deterministic, dropped"
        else
            blocking_names+=("$name")
            if [[ "$fixup_status" == "timeout" ]]; then
                blocking_timed_out=$((blocking_timed_out + 1))
            else
                blocking_failed=$((blocking_failed + 1))
            fi
            _gate_log "baseline-narrow: $name passes on pre-fixup tree and reproduces deterministically on re-run — genuinely caused by this fix, still blocking"
        fi
    done <<< "$rows"

    _gate_log_toolchain_used "$wt_dir"
    git -C "$repo_root" worktree remove --force "$wt_dir" >>"$gate_dir/baseline-worktree.log" 2>&1 || true

    (( ${#partial_regression_names[@]} > 0 )) && printf '%s\n' "${partial_regression_names[@]}" > "$gate_dir/baseline-partial-regression.txt"

    if (( ${#env_names[@]} == 0 && ${#unknowable_names[@]} == 0 && ${#infra_names[@]} == 0 && ${#flake_names[@]} == 0 )); then
        return 0
    fi

    (( ${#env_names[@]} > 0 )) && printf '%s\n' "${env_names[@]}" > "$gate_dir/baseline-environmental.txt"
    (( ${#unknowable_names[@]} > 0 )) && printf '%s\n' "${unknowable_names[@]}" > "$gate_dir/baseline-unknowable.txt"
    (( ${#infra_names[@]} > 0 )) && printf '%s\n' "${infra_names[@]}" > "$gate_dir/baseline-infra-flake.txt"
    (( ${#flake_names[@]} > 0 )) && printf '%s\n' "${flake_names[@]}" > "$gate_dir/baseline-flake-suspected.txt"

    local blocking_json="[]"
    if (( ${#blocking_names[@]} > 0 )); then
        blocking_json="$(printf '%s\n' "${blocking_names[@]}" | jq -R . | jq -sc .)"
    fi
    local tmp="$summary_json.tmp"
    if jq --argjson fs "$blocking_json" --argjson f "$blocking_failed" --argjson t "$blocking_timed_out" \
        '.fail_set = $fs | .failed = $f | .timed_out = $t' "$summary_json" > "$tmp" 2>/dev/null \
        && [[ -s "$tmp" ]]
    then
        mv "$tmp" "$summary_json"
    else
        rm -f "$tmp"
        _gate_log "baseline-narrow: failed to rewrite gate-summary.json — falling back to un-narrowed fail_set"
        rm -f "$gate_dir/baseline-environmental.txt" "$gate_dir/baseline-unknowable.txt" "$gate_dir/baseline-infra-flake.txt" "$gate_dir/baseline-flake-suspected.txt"
        return 1
    fi
    return 0
}

# GC_MPR_FIX_GATE_PREFLIGHT=0 restores the old always-push behavior (mirrors
# the existing GC_MPR_PUSH_PREFLIGHT escape hatch used later in this file).
# <baseline_ref> (gm-azd0go Note 1) defaults to <checkout_tip> when a caller
# only passes 2 args, but every caller in this file passes head_pre_model
# explicitly — the tree the fixup was actually applied to (tip + any base
# merge), not the bare pre-merge tip. checkout_tip keeps its existing,
# unrelated job here: it's what mpr_bank_unpushed_commit rescues against on
# failure, and it remains exactly what --force-with-lease uses at both call
# sites below — untouched by this change.
#
# gm-cyxxl: both run_gates_locally calls below pass prefer_affected=0 — this
# function verifies a commit that was JUST made, and an -affected/-changed
# Makefile target computes its scope from a diff against the current tree,
# which is empty right after that commit lands. See _discover_makefile_gates's
# prefer_affected doc comment for the full incident (gascity pr-5840).
fx_gate_check() {
    local stderr_file="$1" checkout_tip="$2" baseline_ref="${3:-$2}"
    if [[ "${GC_MPR_FIX_GATE_PREFLIGHT:-1}" == "0" ]]; then
        return 0
    fi
    local gate_dir="$RUN_DIR/gate-check"
    rm -rf "$gate_dir"
    if run_gates_locally "." "$gate_dir" 0 >/dev/null 2>&1; then
        return 0
    fi

    # gm-azd0go Ask 1: a failure here might be pre-existing/environmental (or,
    # per Note 2, unknowable-locally) rather than caused by OUR fixup — drop
    # any gate that fails/times out identically on the pre-fixup tree
    # (baseline_ref). Fail-safe: any error leaves gate-summary.json untouched,
    # i.e. today's un-narrowed behavior.
    _fx_baseline_narrow_fail_set "$gate_dir" "$baseline_ref" || true

    local failed=0 timed_out=0
    if [[ -f "$gate_dir/gate-summary.json" ]]; then
        failed="$(jq -r '.failed // 0' "$gate_dir/gate-summary.json" 2>/dev/null)"
        timed_out="$(jq -r '.timed_out // 0' "$gate_dir/gate-summary.json" 2>/dev/null)"
        [[ "$failed" =~ ^[0-9]+$ ]] || failed=0
        [[ "$timed_out" =~ ^[0-9]+$ ]] || timed_out=0
    fi
    if (( failed == 0 && timed_out == 0 )); then
        return 0
    fi

    # gm-y56ajm: exactly one narrowly-scoped, mechanical failure shape —
    # the resource-census growth ratchet firing on a legitimate count
    # increase from the fixup itself — has a safe repair its own failure
    # message fully specifies (see census-autofix-lib.sh). Attempt it once;
    # only a fresh, clean gate re-run earns the fix a pass. Anything else
    # reverts the attempt and falls through to the unchanged failure path
    # below, using whatever gate_dir the re-run left behind.
    local autofix_touched=""
    if autofix_touched="$(_fx_census_autofix "$gate_dir")"; then
        rm -rf "$gate_dir"
        if run_gates_locally "." "$gate_dir" 0 >/dev/null 2>&1; then
            return 0
        fi
        _fx_baseline_narrow_fail_set "$gate_dir" "$baseline_ref" || true
        if [[ -f "$gate_dir/gate-summary.json" ]]; then
            failed="$(jq -r '.failed // 0' "$gate_dir/gate-summary.json" 2>/dev/null)"
            timed_out="$(jq -r '.timed_out // 0' "$gate_dir/gate-summary.json" 2>/dev/null)"
            [[ "$failed" =~ ^[0-9]+$ ]] || failed=0
            [[ "$timed_out" =~ ^[0-9]+$ ]] || timed_out=0
        fi
        if (( failed == 0 && timed_out == 0 )); then
            return 0
        fi
        _gate_log "census-autofix: applied fix still left the gate red on re-run — reverting and escalating normally"
        local _autofix_paths=()
        mapfile -t _autofix_paths <<< "$autofix_touched"
        (( ${#_autofix_paths[@]} > 0 )) && git checkout -- "${_autofix_paths[@]}" 2>/dev/null
    fi

    local fail_set=""
    if [[ -f "$gate_dir/gate-summary.json" ]]; then
        fail_set="$(jq -r '.fail_set // [] | join(", ")' "$gate_dir/gate-summary.json" 2>/dev/null)"
    fi
    {
        echo "pre-push gate failed: our own local gate check rejected this fix before it was ever pushed."
        [[ -n "$fail_set" ]] && echo "failing gates: $fail_set"
        if [[ -s "$gate_dir/baseline-environmental.txt" ]]; then
            local env_note
            env_note="$(tr '\n' ',' < "$gate_dir/baseline-environmental.txt" | sed -E 's/,$//; s/,/, /g')"
            echo "also failing on the pre-fixup tree (environmental, not held against this fix): $env_note"
        fi
        if [[ -s "$gate_dir/baseline-unknowable.txt" ]]; then
            local unk_note
            unk_note="$(tr '\n' ',' < "$gate_dir/baseline-unknowable.txt" | sed -E 's/,$//; s/,/, /g')"
            echo "unknowable locally (timed out on at least one tree; GitHub CI is the backstop), not held against this fix: $unk_note"
        fi
        if [[ -s "$gate_dir/baseline-infra-flake.txt" ]]; then
            local infra_note
            infra_note="$(tr '\n' ',' < "$gate_dir/baseline-infra-flake.txt" | sed -E 's/,$//; s/,/, /g')"
            echo "also failing but nothing in its own failure output names anything this fix touched, and its own baseline passed on the same tree (infrastructure, e.g. a tool lock or host contention -- not held against this fix): $infra_note"
        fi
        if [[ -s "$gate_dir/baseline-flake-suspected.txt" ]]; then
            local flake_note
            flake_note="$(tr '\n' ',' < "$gate_dir/baseline-flake-suspected.txt" | sed -E 's/,$//; s/,/, /g')"
            echo "also failing but did not reproduce on repeated re-runs of the same fixup tree (non-deterministic -- not held against this fix): $flake_note"
        fi
        if [[ -s "$gate_dir/baseline-partial-regression.txt" ]]; then
            local partial_note
            partial_note="$(tr '\n' ',' < "$gate_dir/baseline-partial-regression.txt" | sed -E 's/,$//; s/,/, /g')"
            echo "also failing on the pre-fixup tree, but the fixup's failure output has content the baseline's doesn't (new findings on top of a pre-existing failure) -- held against this fix: $partial_note"
        fi
        echo "see $gate_dir/fail-set.txt and $gate_dir/gate-results.json for detail."
    } >> "$stderr_file"
    # gm-rs9w6: rescue before the caller's rm -rf takes the clone — same
    # rescue call already used at both push-failure sites below.
    mpr_bank_unpushed_commit "$RUN_DIR" "$checkout_tip" >/dev/null || true
    return 1
}

# mpr_fx_classify_exit_status EXIT_CODE
#   Pure. Print a short, bounded classification for a raw process exit code:
#   "timeout" (124, the `timeout` builtin's own signal for "I killed it"),
#   "signal:N" (128+N -- killed by signal N, e.g. signal:9 for SIGKILL/OOM), or
#   "exit:N" for an ordinary nonzero return. Deliberately LOW-CARDINALITY
#   (gm-x6r19t): this text ends up inside an escalate_to_human_hold reason
#   string, which becomes the hold's dedup signature VERBATIM for any reason
#   whose prefix isn't a registered escalation code (see
#   scripts/escalation-lib.sh's mpr_is_escalation_code and this file's own
#   hold_sig computation in escalate_to_human_hold) -- a raw code is bounded to
#   three shapes, so repeated identical-shaped deaths on an unchanged head
#   still dedup instead of re-spamming mayor every 30m queue re-check.
mpr_fx_classify_exit_status() {
    local code="${1:-}"
    if [[ ! "$code" =~ ^[0-9]+$ ]]; then
        echo "exit:unknown"
    elif [[ "$code" -eq 124 ]]; then
        echo "timeout"
    elif [[ "$code" -gt 128 ]]; then
        echo "signal:$((code - 128))"
    else
        echo "exit:$code"
    fi
    return 0
}

# mpr_fx_record_death ATTEMPT PHASE STATUS EXIT_CODE STDERR_FILE
#   Side-effecting. Classifies EXIT_CODE and upserts one attempt record onto
#   this PR@head's executor-death marker (hold-notice-lib.sh), tailing the
#   last few lines of STDERR_FILE (gm-x6r19t ask a: exit code/signal +
#   last-phase + final stderr lines, captured at the moment of death rather
#   than reconstructed later from a discarded `$?`). Truncated to 500 chars so
#   a runaway stderr blob can't blow up the marker or, via mpr_fx_infra_hold_reason,
#   leak into a hold's dedup signature. Always returns 0 -- called from a death
#   path that must still run its own cleanup/return afterward.
mpr_fx_record_death() {
    local attempt="$1" phase="$2" status="$3" code="$4" stderr_file="$5"
    local class head marker tail
    class="$(mpr_fx_classify_exit_status "$code")"
    head="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
    marker="$(mpr_fx_death_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" \
        "${REPO_FULL%%/*}" "${REPO_FULL#*/}" "$PR_NUMBER")"
    tail=""
    [[ -n "$stderr_file" && -f "$stderr_file" ]] \
        && tail="$(tail -n 5 "$stderr_file" 2>/dev/null | tr '\n' ' ' | cut -c1-500)"
    mpr_fx_death_record "$marker" "$head" "$attempt" "$phase" "$status" "$class" "$tail"
    return 0
}

# mpr_fx_quarantine_dead_report RUN_DIR PHASE ATTEMPT
#   Side-effecting. Renames RUN_DIR/fix-executor-output.md out of the way when
#   PHASE is "model_call" and the file exists, so a late-writing orphan (a
#   gm-m55h8u grandchild mpr_timeout_reap failed to catch, or one from before
#   this fix shipped) can never make a later reader mistake its content for a
#   live attempt's report. Renamed, not deleted: the dead content stays
#   around for forensics, under a name that says what it is.
#
#   Only fires for phase=="model_call" -- every OTHER phase (clone, checkout,
#   fetch_base, commit, push) fails BEFORE the model call ever runs, so
#   fix-executor-output.md at that point is either empty or holds a PRIOR
#   attempt's already-handled content; there is nothing to hide. model_call is
#   the one phase whose failure can still leave a live descendant holding an
#   open, inherited fd on this exact path (see mpr_timeout_reap in
#   gate-discovery-lib.sh) that keeps writing after the attempt is already
#   recorded dead.
#
#   Rename, not truncate/delete, because of how the orphan's fd works: a
#   rename(2) doesn't invalidate an already-open descriptor -- it still points
#   at the SAME inode, now reachable only via the new .dead-attempt name.
#   Whatever the NEXT attempt (or gate-loop iteration) creates at the
#   canonical path with a plain `>` redirect is a FRESH inode. So a late write
#   from the orphan lands in the renamed dead file, never in whatever a later
#   attempt or a human reads at the canonical path.
mpr_fx_quarantine_dead_report() {
    local run_dir="$1" phase="$2" attempt="$3"
    [[ "$phase" == "model_call" ]] || return 0
    local report="$run_dir/fix-executor-output.md"
    [[ -e "$report" ]] || return 0
    local ts
    ts="$(date -u +%Y%m%dT%H%M%SZ)"
    mv -f "$report" "$report.dead-attempt${attempt}.${ts}" 2>/dev/null || true
}

# run_fix_executor
#   Thin retry wrapper (gm-x6r19t ask b) around mpr_fx_run_once, the function's
#   entire pre-existing body (renamed, otherwise untouched below). MUST keep
#   this exact name/signature -- tests/test-push-denial.sh:226 greps the
#   caller's `elif run_fix_executor; then` for its exact-text location.
#
#   Both retry-eligible statuses (clone_failed, model_failed) occur STRICTLY
#   BEFORE any git-mutating call to the remote (the clone hasn't happened yet,
#   or the model call that would produce a commit never returned) -- so a
#   retry can never double-push or double-commit. push_failed and every other
#   failure status are NOT retried here: they reflect a real outcome (a
#   permanent push denial, a genuine merge/commit problem) that re-running the
#   same steps cannot fix, and push_failed already has its own rich handling
#   in the caller. One retry only: both historical incidents behind this bead
#   (PR #4812, #5122) were fine PRs where a bare re-run was the entire fix.
run_fix_executor() {
    local _fx_attempt _fx_rc _fx_status
    for _fx_attempt in 1 2; do
        mpr_fx_run_once "$_fx_attempt"
        _fx_rc=$?
        [[ "$_fx_rc" -eq 0 ]] && return 0
        _fx_status="$(jq -r '.status // ""' "$RUN_DIR/fix-executor.json" 2>/dev/null)"
        if [[ "$_fx_attempt" -eq 1 ]] \
           && { [[ "$_fx_status" == "clone_failed" ]] || [[ "$_fx_status" == "model_failed" ]]; }; then
            echo "[fix-executor] attempt 1 died ($_fx_status) -- retrying once before escalating (gm-x6r19t)" >&2
            continue
        fi
        return "$_fx_rc"
    done
}

mpr_fx_run_once() {
    local fx_attempt="${1:-1}"
    local plan_file="$RUN_DIR/fix-plan.md"
    local review_summary="$RUN_DIR/review-summary.md"
    local report_file="$RUN_DIR/fix-executor-output.md"
    local stderr_file="$RUN_DIR/fix-executor.stderr.txt"
    local prompt_file="$RUN_DIR/fix-executor-input.md"
    local tmpdir head_ref base_ref current_branch push_target
    local exec_status

    head_ref="$(jq -r '.headRefName' "$RUN_DIR/metadata.json")"
    base_ref="$(jq -r '.baseRefName' "$RUN_DIR/metadata.json")"

    # ga-8njmn3: the deployer's assert_deploy_ancestry_scope gate requires every
    # non-merge commit in a deploy range to literally cite one of the deploy's
    # accepted bead ids. A fix-executor model commit had no id to cite — the PR's
    # tracking bead is the CALLER's (mpr's) context, never passed into this
    # prompt. Rig-scoped builder branches are reliably bead-per-branch
    # (builder/<bead-id>[.<subtask>][-<slug>], see gc-management CLAUDE.md), so
    # when head_ref follows that exact, well-established shape we can derive the
    # branch's own working id and hand it to the model to cite. Anything else —
    # external contributor forks, other internal branch families, city-scope
    # singleton branches like pack-author's — yields no id, and the model is
    # told to omit the citation: today's unchanged behavior.
    #
    # gm-f8kr35: mpr now reviews and merges deployer PRs too, and those live on
    # deploy/<bead-id>-gate — resolve_deploy_branch_target's only output shape
    # (packs/actual/deployer/scripts/rebase-resolve-lib.sh), so the same
    # citation gap applies there and is now the common case, not the edge case.
    local fix_bead_id=""
    if [[ "$head_ref" =~ ^builder/([a-z]{2,20}-[a-z0-9]+(\.[0-9]+)*) ]]; then
        fix_bead_id="${BASH_REMATCH[1]}"
    elif [[ "$head_ref" =~ ^deploy/([a-z]{2,20}-[a-z0-9]+(\.[0-9]+)*)-gate$ ]]; then
        fix_bead_id="${BASH_REMATCH[1]}"
    fi

    # Build the fix-executor input.
    {
        cat "$PACK_DIR/scripts/fix-executor-prompt.txt"
        echo
        echo "REPO: $REPO_FULL"
        echo "PR: #$PR_NUMBER"
        echo "AUTHOR: ${AUTHOR_LOGIN:-unknown} <${AUTHOR_EMAIL}>"
        echo "BASE BRANCH: $base_ref"
        echo "HEAD BRANCH: $head_ref"
        if [[ -n "$fix_bead_id" ]]; then
            echo "BEAD: $fix_bead_id"
        fi
        echo
        echo "FIX PLAN"
        echo
        cat "$plan_file"
        echo
        echo "REVIEW SUMMARY"
        echo
        cat "$review_summary"
        echo
        echo "ORIGINAL DIFF"
        echo '```diff'
        cat "$RUN_DIR/diff.patch"
        echo '```'
    } > "$prompt_file"

    # gm-au1pnl: context-size guard. The input above includes the FULL original
    # diff, which on a huge-diff PR can exceed the model's context window. The
    # model call would then 400 ("request exceeds the available context size")
    # and waste the call — and the caller's retry ladder would burn two or three
    # more. Fail fast here, BEFORE the (network) clone and the model call:
    # measure the assembled input and, if it's over budget, record a distinct
    # status and signal the caller (return 2) to escalate to a human hold
    # instead of retrying an input that cannot fit. See fix-executor-budget-lib.sh.
    local prompt_bytes
    prompt_bytes="$(wc -c < "$prompt_file" | tr -d '[:space:]')"
    if fix_executor_input_too_large "$prompt_bytes"; then
        FIX_EXECUTOR_TOO_LARGE_DETAIL="$(fix_executor_too_large_detail "$prompt_bytes")"
        jq -n --arg status "input_too_large" \
              --argjson input_bytes "$prompt_bytes" \
              --argjson est_tokens "$(fix_executor_est_tokens "$prompt_bytes")" \
              --argjson budget_tokens "$(fix_executor_max_input_tokens)" \
              '{status:$status, commit:"", input_bytes:$input_bytes, est_tokens:$est_tokens, budget_tokens:$budget_tokens}' \
              > "$RUN_DIR/fix-executor.json"
        echo "[fix-executor] $FIX_EXECUTOR_TOO_LARGE_DETAIL" >&2
        return 2
    fi

    printf '%s\n' "clone" > "$RUN_DIR/fix-executor.phase" 2>/dev/null || true
    tmpdir="$(mktemp -d "$(mpr_work_root)/gc-maintainer-fix.${PR_NUMBER}.XXXXXX")"
    # Run unnegated and capture $? immediately: `if ! CMD; then ...` does NOT
    # preserve CMD's real exit status inside the then-branch, so the clone's
    # actual death (exit code, or 128+signal if it was killed) was previously
    # discarded entirely -- exactly the "zero diagnostics" gap in gm-x6r19t.
    GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
        git clone --filter=blob:none "https://github.com/$REPO_FULL.git" "$tmpdir" >"$stderr_file" 2>&1
    local clone_rc=$?
    if [[ "$clone_rc" -ne 0 ]]; then
        rm -rf "$tmpdir"
        echo "fix executor: clone failed (exit $clone_rc)" >>"$stderr_file"
        echo '{"status":"clone_failed","commit":"","notes":""}' > "$RUN_DIR/fix-executor.json"
        mpr_fx_record_death "$fx_attempt" "clone" "clone_failed" "$clone_rc" "$stderr_file"
        return 1
    fi

    # `|| exec_status=$?` is critical: subshell `exit N` paths would otherwise
    # propagate through set -e and kill the whole script.
    exec_status=0
    (
        # `|| exit` is required, not decoration: this subshell is the left operand
        # of `||`, which suppresses `set -e` INSIDE it — so a bare `cd` that failed
        # would fall through and run the commands below in the WRONG directory
        # (here, whatever cwd run-pr was invoked from). Guarded pack-wide by
        # tests/test-synthesis-retry-ladder.sh section 6.
        cd "$tmpdir" || exit 1
        printf '%s\n' "checkout" > "$RUN_DIR/fix-executor.phase" 2>/dev/null || true
        gh pr checkout -R "$REPO_FULL" "$PR_NUMBER" >>"$stderr_file" 2>&1
        current_branch="$(git branch --show-current)"
        push_target="$(git config --get "branch.$current_branch.remote" || true)"
        if [[ -z "$push_target" ]]; then push_target="origin"; fi

        # Contributor's fork branch tip exactly as gh pr checkout left it. This
        # is the correct expected value for --force-with-lease on the pushes
        # below: gh pr checkout fetched refs/pull/N/head (NOT a fork
        # remote-tracking ref) and push_target may be a bare URL, so a *bare*
        # --force-with-lease has no ref to lease against and git rejects every
        # push with "(stale info)" — the deterministic bug behind 7 human-holds
        # (#1608 #2594 #2610 #2781 #2819 #2855 #2928, incl. clean fast-forwards).
        # Leasing against this tip lets the ff/rebase push land yet still
        # refuses to clobber a contributor who pushed since our checkout.
        local checkout_tip
        checkout_tip="$(git rev-parse HEAD)"

        # Authorship preservation (gm-b2hf31 phase 3b / rule 4; gm-v2icm): author
        # AND committer of every commit we make here = the contributor, not the
        # maintainer. run-pr.sh's top-level default is GIT_*=maintainer, but a
        # SQUASH merge aggregates Co-Authored-By from the AUTHOR **and the
        # COMMITTER** of every commit in the PR — so leaving GIT_COMMITTER_*=
        # maintainer stamped the maintainer onto contributor squash-merges as a
        # co-author (#2902, #3055). Pinning both to the contributor's own identity
        # (from their branch tip) keeps the squash to a single identity; the
        # maintainer's touch-up folds silently. publish-review.sh's
        # authorship-check verifies this held on the landed commit.
        export_contributor_identity

        # If the branch conflicts with base, the executor's plan should resolve it.
        # We attempt the base merge first so it can address conflicts in context.
        printf '%s\n' "fetch_base" > "$RUN_DIR/fix-executor.phase" 2>/dev/null || true
        git fetch origin "$base_ref" >>"$stderr_file" 2>&1
        if ! git merge --no-edit "origin/$base_ref" >>"$stderr_file" 2>&1; then
            git diff --name-only --diff-filter=U > "$RUN_DIR/merge-conflict-files.txt"
            # leave the conflict markers in place for the executor to resolve.
        fi

        # Snapshot HEAD right before the model runs so we can detect whether
        # the model itself committed (it's instructed to in fix-executor-prompt.txt).
        local head_pre_model
        head_pre_model="$(git rev-parse HEAD)"

        # GIT_TERMINAL_PROMPT=0 prevents git from blocking on a credential
        # prompt (e.g., ksshaskpass) if auth ever fails. We'd rather see a
        # fast error than a hung clone. GIT_ASKPASS=/bin/echo is a belt
        # alongside the suspenders.
        printf '%s\n' "model_call" > "$RUN_DIR/fix-executor.phase" 2>/dev/null || true
        # Run unnegated and capture $? immediately (same bash-negation pitfall
        # as the clone above): mpr_timeout_reap returns 124 on its own kill,
        # else whatever claude-fallback exited/was signaled with, and that
        # value is gm-x6r19t's whole point -- it must reach the death marker,
        # not just collapse into "model_failed" with nothing else known.
        #
        # mpr_timeout_reap (gate-discovery-lib.sh) wraps `timeout --foreground`
        # rather than calling it directly: --foreground alone (gm-l8u7vy) keeps
        # this model call in the order's shared process group so an EXTERNAL
        # order-level kill still reaches it (PR #6100 was a retry that finished
        # 27 minutes after its order tick had already given up), but that same
        # --foreground also disables timeout's OWN internal group-kill on an
        # ordinary per-command timeout, letting a grandchild (model-router's own
        # model subprocess) silently outlive the kill and keep writing into
        # $report_file (gm-m55h8u). mpr_timeout_reap keeps --foreground (the
        # gm-l8u7vy property is unregressed -- verified: it puts this call in
        # the exact same process group a bare `timeout --foreground` would)
        # and additionally tag-reaps any surviving descendant unconditionally
        # on every exit, not just rc=124 (gm-7fad27: the incident CMD exited
        # rc=0 after backgrounding its loops), without ever touching process
        # groups. Same call as
        # gate-discovery-lib.sh's run_one_gate and gsl_run_executor below.
        mpr_timeout_reap "$FIX_EXECUTOR_TIMEOUT" "" -- \
            env CLAUDE_FALLBACK_MODE="${CLAUDE_FALLBACK_MODE:-local}" \
                GIT_TERMINAL_PROMPT=0 \
                GIT_ASKPASS=/bin/echo \
                SSH_ASKPASS=/bin/echo \
            claude-fallback --dangerously-skip-permissions -p --output-format text \
                --model "$CLAUDE_MODEL" \
            <"$prompt_file" \
            >"$report_file" 2>>"$stderr_file"
        local model_rc=$?
        if [[ "$model_rc" -ne 0 ]]; then
            echo "$model_rc" > "$RUN_DIR/fix-executor.model-exit-code"
            exit 4
        fi

        if git diff --name-only --diff-filter=U | grep -q .; then
            # Executor left unresolved conflict markers.
            exit 5
        fi

        # Path A: model committed during its run. GIT_AUTHOR_* is set to the
        # contributor above, so the model's commit is contributor-authored (no
        # Co-Authored-By trailer needed — see fix-executor-prompt.txt).
        # Just push that commit — don't re-stage or re-commit.
        local head_post_model
        head_post_model="$(git rev-parse HEAD)"
        if [[ "$head_post_model" != "$head_pre_model" ]]; then
            # gm-qie636: the model's OWN commit gets the same content guard the
            # orchestrator's does. gm-g218c and gm-hio4x2 both guard the staged
            # path only, so until now this branch — where the model already
            # committed and we merely push — published whatever it committed.
            # Nothing is staged here, so neither index guard can see it; scan
            # the commits instead, and rewrite rather than refuse (see
            # mpr_filter_model_commits for why losing the fix is the worse
            # trade). When the scan is clean, which is the normal case, this
            # block does nothing at all and the push below is unchanged.
            local denylisted filter_rc p
            denylisted="$(mpr_model_range_denylisted "." "$head_pre_model" "$head_post_model")"
            if [[ -n "$denylisted" ]]; then
                printf '%s\n' "$denylisted" > "$RUN_DIR/fix-executor-refused-paths.txt"
                while IFS= read -r p; do
                    [[ -n "$p" ]] || continue
                    echo "[mpr] REFUSED to publish model-committed path: $p" >&2
                done <<< "$denylisted"
                filter_rc=0
                mpr_filter_model_commits "." "$head_pre_model" "$head_post_model" || filter_rc=$?
                if [[ "$filter_rc" -eq 3 ]]; then
                    # Everything the model committed was denylisted. There is no
                    # fix to publish, so take the no-changes path rather than
                    # force-pushing the branch back to where it already is.
                    echo "[mpr] the model committed only denylisted content; nothing to publish" >&2
                    exit 3
                elif [[ "$filter_rc" -ne 0 ]]; then
                    exit 6
                fi
                # Re-verify with the SAME predicate that tripped, so the check is
                # the contract rather than a claim about the rewrite.
                if [[ -n "$(mpr_model_range_denylisted "." "$head_pre_model" "$(git rev-parse HEAD)")" ]]; then
                    echo "[mpr] ERROR: denylisted content survived the rewrite; refusing to publish" >&2
                    exit 6
                fi
                head_post_model="$(git rev-parse HEAD)"
            fi
            echo "$head_post_model" > "$RUN_DIR/fix-executor-commit.sha"
            # gm-qzfofd: bank + record resume state UNCONDITIONALLY, before
            # gate-check — gate-check's own baseline re-run is a plausible kill
            # point, and this is what keeps a kill mid-gate-check resumable at
            # all via attempt_fix_executor_reuse (below). Idempotent: a second
            # bank from fx_gate_check's own failure path just overwrites
            # equivalent content.
            mpr_bank_unpushed_commit "$RUN_DIR" "$checkout_tip" >/dev/null || true
            mpr_fx_write_resume_sidecar "$RUN_DIR" "$PR_NUMBER" "$REPO_FULL" "$checkout_tip" "$head_pre_model" || true
            # gm-a14wl4: run the repo's own gates locally before ever pushing —
            # see fx_gate_check's own header comment for the full rationale.
            # gm-azd0go Note 1: baseline against head_pre_model (tip + any base
            # merge, captured above before the model ran), not checkout_tip
            # (the bare pre-merge tip) — checkout_tip keeps its own unrelated
            # job below (--force-with-lease, rescue banking).
            if ! fx_gate_check "$stderr_file" "$checkout_tip" "$head_pre_model"; then
                exit 7
            fi
            # MUST be --force-with-lease, not a plain push. The executor merges
            # origin/<base> into the branch above (and a well-behaved model may
            # rebase or amend), so the local tip is no longer a fast-forward of
            # origin/<head>. A plain `git push` here is rejected non-fast-forward
            # — the deterministic bug behind 9 documented MPR failures incl. PR
            # #2245 (bead gm-vs5r954). The lease MUST be explicit
            # (=$head_ref:$checkout_tip): a bare --force-with-lease has no fork
            # remote-tracking ref to lease against, so git rejects it as
            # "(stale info)" (bead gm-w5le). The explicit tip lands the push yet
            # still refuses to clobber a contributor who pushed since checkout.
            printf '%s\n' "push" > "$RUN_DIR/fix-executor.phase" 2>/dev/null || true
            if ! git push --force-with-lease="$head_ref:$checkout_tip" "$push_target" "HEAD:$head_ref" >>"$stderr_file" 2>&1; then
                # gm-rs9w6: rescue before the caller's rm -rf takes the clone.
                mpr_bank_unpushed_commit "$RUN_DIR" "$checkout_tip" >/dev/null || true
                exit 7
            fi
            exit 0
        fi

        # Path B: model left changes unstaged.
        # Orchestrator stages and commits with a templated message.
        printf '%s\n' "commit" > "$RUN_DIR/fix-executor.phase" 2>/dev/null || true
        git add -A
        # gm-g218c: never let a nested git repo the executor left behind reach a
        # contributor-authored commit on a public PR branch. Deliberately BEFORE
        # the emptiness check below: if a gitlink was the only staged thing, the
        # correct outcome is the no-op path, not a commit. Fail closed (exit 6 =
        # commit_failed) if one cannot be unstaged.
        mpr_unstage_nested_repos || exit 6
        # gm-hio4x2: same posture for the executor's own .claude/** scratch
        # config, which would otherwise be force-pushed to the contributor's
        # public branch under their name. Also before the emptiness check, and
        # for the same reason: a pass whose only staged change was
        # .claude/settings.json must take the no-op path, not publish one.
        mpr_unstage_agent_config || exit 6
        if git diff --cached --quiet; then
            # No staged changes. Three scenarios collide here:
            #   B.0 (Path C): model says "## Status: applied" with no commit —
            #       it verified the branch is already in target state. The
            #       synthesis fix plan was a no-op (verify-only). Treat as
            #       success; verifier will check the existing tip.
            #   B.1 (Path C): model says "## Status: plan_complete_no_edits" —
            #       the plan's actionable items were entirely outside this repo
            #       (maintainer-only follow-up, another repo, rerun/await CI,
            #       merge via the UI) and the model verified the PR is
            #       otherwise ready. Also a success, not a failure — see gm-31onxy
            #       below.
            #   B.2: model aborted / decided nothing was safe, or errored. Real
            #       failure.
            # Disambiguate via the model's own report.
            local model_status
            model_status="$(awk '
                /^## Status$/ { in_section=1; next }
                /^## / && in_section { exit }
                in_section && NF { print tolower($0); exit }
            ' "$report_file" 2>/dev/null | tr -d "[:space:]")"

            # gm-5r2s: "partial" is ALSO a legitimate no-op here, not a failure.
            # Publish-only and CI-flake-rerun fix plans correctly leave no
            # committable change because the remaining push/rerun/merge is the
            # caller's step by design (fix-executor-prompt.txt: "Do not push —
            # the caller will push"), so the model honestly reports "partial".
            # Accepting it is safe under the SAME conditions an "applied" no-op
            # is safe: no staged changes (guaranteed — we're inside the
            # `git diff --cached --quiet` branch) and no unresolved merge
            # conflicts (guaranteed — the diff-filter=U check above already
            # `exit 5`'d if any remained). A real abort still fails: "aborted",
            # "error", or empty/garbled output all fall through to exit 3.
            if [[ "$model_status" == "applied" || "$model_status" == "partial" ]]; then
                # Path C: no-op fix. Use the existing tip as the "fix commit"
                # for verifier context. Skip the orchestrator's commit/push.
                echo "$head_post_model" > "$RUN_DIR/fix-executor-commit.sha"
                exit 0
            fi

            # gm-31onxy: a fix plan whose actionable items are entirely
            # off-repo/maintainer-side (proven on gastownhall/gascity#5347:
            # the remaining step was rerunning/merging via the UI) is a
            # COMPLETE, successful run with zero edits by design — not an
            # abort. Before this, the model's only vocabulary was
            # applied|partial|aborted|error, so its honest "nothing to change
            # here, verified" report had no accurate slot and fell through as
            # an abort, which this function already scored a failure
            # (no_changes, return 1). The caller's retry ladder then re-ran
            # deep-review + a second fix-executor, got the same honest answer
            # again, and escalated "executor failed twice" into a false
            # human-hold. Same safety conditions as the applied/partial no-op
            # above (no staged changes, no unresolved conflicts), plus the
            # model's own verification section in its report. Kept on a
            # DISTINCT exit code, not folded into 0/"applied", so
            # fix-executor.json never claims a commit was made or pushed here
            # — see order-review-queue.py's fix_commit_of(), which keys
            # specifically off status=="applied" to detect a self-inflicted
            # PR-head move.
            if [[ "$model_status" == "plan_complete_no_edits" ]]; then
                echo "$head_post_model" > "$RUN_DIR/fix-executor-commit.sha"
                exit 9
            fi
            exit 3
        fi

        # No Co-Authored-By trailer: GIT_AUTHOR_* above already makes this
        # commit contributor-authored, so the contributor keeps authorship
        # outright and the maintainer (committer only) folds silently under
        # squash. Adding a trailer would surface the maintainer as a
        # co-author on the landed commit — exactly what rule 4 forbids.
        local commit_msg
        commit_msg="chore(review): maintainer-applied fix for PR #$PR_NUMBER"
        if ! git commit -m "$commit_msg" >>"$stderr_file" 2>&1; then
            exit 6
        fi
        local head_after
        head_after="$(git rev-parse HEAD)"
        echo "$head_after" > "$RUN_DIR/fix-executor-commit.sha"
        # gm-qzfofd: same unconditional bank + resume-state record as Path A
        # above, before gate-check — see the comment there for the rationale.
        mpr_bank_unpushed_commit "$RUN_DIR" "$checkout_tip" >/dev/null || true
        mpr_fx_write_resume_sidecar "$RUN_DIR" "$PR_NUMBER" "$REPO_FULL" "$checkout_tip" "$head_pre_model" || true
        # gm-a14wl4: same local gate preflight as Path A above — see
        # fx_gate_check's own header comment for the full rationale.
        # gm-azd0go Note 1: same head_pre_model baseline as Path A — see the
        # comment there.
        if ! fx_gate_check "$stderr_file" "$checkout_tip" "$head_pre_model"; then
            exit 7
        fi
        # Same rationale as the Path-A push above: explicit-lease force-push
        # (=$head_ref:$checkout_tip). A bare --force-with-lease rejects with
        # "(stale info)" because there is no fork remote-tracking ref to lease
        # against (bead gm-w5le). Keeps contributor authorship; safe against a
        # concurrent push (bead gm-vs5r954).
        printf '%s\n' "push" > "$RUN_DIR/fix-executor.phase" 2>/dev/null || true
        if ! git push --force-with-lease="$head_ref:$checkout_tip" "$push_target" "HEAD:$head_ref" >>"$stderr_file" 2>&1; then
            # gm-rs9w6: rescue before the caller's rm -rf takes the clone.
            mpr_bank_unpushed_commit "$RUN_DIR" "$checkout_tip" >/dev/null || true
            exit 7
        fi
    ) || exec_status=$?

    # gm-rs9w6: this rm -rf used to be unconditional, which is what destroyed the
    # maintainer commit on every push_failed. On status 7 the clone is the last
    # place a NOT-YET-PUSHED verified commit exists, so retain it as a fallback
    # for the bundle above. Rename out of the gc-maintainer-fix.* namespace so the
    # 12h sweep cannot reap it as an ordinary abandoned clone; held dirs get their
    # own far longer TTL (see mpr_sweep_stale_work_dirs).
    FIX_EXECUTOR_HELD_DIR=""
    if [[ "${exec_status:-0}" -eq 7 && -d "$tmpdir" ]]; then
        local held="${tmpdir/gc-maintainer-fix./gc-maintainer-held.}"
        if [[ "$held" != "$tmpdir" ]] && mv -f "$tmpdir" "$held" 2>/dev/null; then
            FIX_EXECUTOR_HELD_DIR="$held"
        else
            FIX_EXECUTOR_HELD_DIR="$tmpdir"
        fi
        echo "[mpr] push failed — RETAINED the working clone at $FIX_EXECUTOR_HELD_DIR" >&2
    else
        rm -rf "$tmpdir"
    fi

    case "$exec_status" in
        0)
            # gm-b2hkrl: the success path used to record LESS than the
            # failure path — status 7 below already names bundle/held_dir
            # ("where the commit survives") for a push that FAILED, but a
            # push that SUCCEEDED told a human nothing beyond a bare SHA,
            # which reads identically to a genuinely-missing one once a
            # later event (e.g. the PR's own auto-merge, which can rewrite
            # history via squash/rebase) makes that exact SHA unreachable.
            # pushed:true is already-known information — this line only
            # runs after `git push` exited 0 above — not a new verification
            # step; push_ref names the branch the SHA was pushed to, so "is
            # this commit really gone" is answerable by checking that one
            # ref first, instead of authorship archaeology over the whole
            # repo.
            mpr_fx_write_applied_json "$RUN_DIR" "$head_ref"
            return 0
            ;;
        3)
            jq -n --arg status "no_changes" '{status:$status, commit:""}' > "$RUN_DIR/fix-executor.json"
            return 1
            ;;
        9)
            # gm-31onxy: plan verified complete with zero in-repo edits by
            # design (off-repo/maintainer-side plan). Success (return 0), but
            # kept distinct from "applied" so this file never claims a commit
            # was made or pushed. commit is the pre-existing tip (nothing
            # changed) — the same value run_verifier already expects to find
            # here for the applied/partial no-op case above.
            jq -n --arg status "plan_complete_no_edits" \
                  --arg commit "$(cat "$RUN_DIR/fix-executor-commit.sha" 2>/dev/null || echo '')" \
                  '{status:$status, commit:$commit}' > "$RUN_DIR/fix-executor.json"
            return 0
            ;;
        4)
            jq -n --arg status "model_failed" '{status:$status, commit:""}' > "$RUN_DIR/fix-executor.json"
            # gm-x6r19t: model_rc was captured *inside* the subshell above (its
            # own exit code collapses to the subshell's `exit 4` before it ever
            # reaches us), relayed via this small file so the real
            # timeout/claude-fallback exit (124 on timeout, 128+signal if
            # killed, else its own nonzero) reaches the death marker instead of
            # a synthetic "4" that says nothing about what actually happened.
            mpr_fx_record_death "$fx_attempt" "model_call" \
                "model_failed" "$(cat "$RUN_DIR/fix-executor.model-exit-code" 2>/dev/null || echo '')" \
                "$stderr_file"
            # gm-m55h8u: quarantine AFTER the death is recorded, not before --
            # a late-writing orphan mpr_timeout_reap failed to catch must never
            # let a later reader mistake its content for this (already-dead)
            # attempt's report.
            mpr_fx_quarantine_dead_report "$RUN_DIR" "model_call" "$fx_attempt"
            return 1
            ;;
        5)
            jq -n --arg status "unresolved_conflicts" '{status:$status, commit:""}' > "$RUN_DIR/fix-executor.json"
            return 1
            ;;
        6)
            jq -n --arg status "commit_failed" '{status:$status, commit:""}' > "$RUN_DIR/fix-executor.json"
            return 1
            ;;
        7)
            # gm-rs9w6: record WHERE the commit survives, not just its SHA. A bare
            # SHA here is what sent maintainers hunting for an object that no
            # repository contains.
            local _bundle="$RUN_DIR/fix-executor-commit.bundle"
            [[ -s "$_bundle" ]] || _bundle=""
            jq -n --arg status "push_failed" \
                  --arg commit "$(cat "$RUN_DIR/fix-executor-commit.sha" 2>/dev/null || echo '')" \
                  --arg bundle "$_bundle" \
                  --arg held "${FIX_EXECUTOR_HELD_DIR:-}" \
                  '{status:$status, commit:$commit, bundle:$bundle, held_dir:$held}' \
                  > "$RUN_DIR/fix-executor.json"
            return 1
            ;;
        *)
            jq -n --arg status "error" '{status:$status, commit:""}' > "$RUN_DIR/fix-executor.json"
            # gm-x6r19t: the true "zero diagnostics" bucket -- any exit path not
            # named above (a bare `cd || exit 1`, an unanticipated future exit,
            # or the subshell itself dying to a signal, which bash reports back
            # to `exec_status` as 128+signal). exec_status IS the real code
            # here (no negation/subshell boundary hid it), so classify and
            # record it directly; phase comes from the last phase marker this
            # attempt managed to write before dying.
            local _death_phase
            _death_phase="$(cat "$RUN_DIR/fix-executor.phase" 2>/dev/null || echo 'unknown')"
            mpr_fx_record_death "$fx_attempt" "$_death_phase" "error" "$exec_status" "$stderr_file"
            # gm-m55h8u: no-ops for every phase but model_call -- only that
            # phase can leave a live descendant still holding an open fd on
            # fix-executor-output.md (see mpr_fx_quarantine_dead_report).
            mpr_fx_quarantine_dead_report "$RUN_DIR" "$_death_phase" "$fx_attempt"
            return 1
            ;;
    esac
}

# ---------------- verifier ----------------

run_verifier() {
    local verify_dir="$RUN_DIR/verification"
    mkdir -p "$verify_dir"
    local plan_file="$RUN_DIR/fix-plan.md"
    local exec_report="$RUN_DIR/fix-executor-output.md"
    local commit_sha
    commit_sha="$(cat "$RUN_DIR/fix-executor-commit.sha" 2>/dev/null || echo '')"

    local verify_input="$verify_dir/verifier-input.md"
    {
        cat "$PACK_DIR/scripts/verifier-prompt.txt"
        echo
        echo "REPO: $REPO_FULL"
        echo "PR: #$PR_NUMBER"
        echo "MAINTAINER COMMIT: $commit_sha"
        echo
        # The verifier needs synthesis context to honor its CI judgement
        # (zombie aggregates, pre-existing environmental failures). Without
        # this, verifiers downstream of an over-strict reading of "tests
        # didn't pass = block" can flip a clean fix-merge into a block on
        # CI bookkeeping. See gm-jqhba5 / PR #2145.
        echo "SYNTHESIS OUTPUT (maintainer-side judgement — authoritative on CI characterizations)"
        echo
        if [[ -s "$RUN_DIR/synthesis-output.md" ]]; then
            cat "$RUN_DIR/synthesis-output.md"
        else
            echo "(synthesis-output.md missing — proceed with the plan/executor report alone)"
        fi
        echo
        echo "PLAN APPLIED"
        echo
        cat "$plan_file"
        echo
        echo "EXECUTOR REPORT"
        echo
        cat "$exec_report"
        echo
        echo "ORIGINAL DIFF (before maintainer fix)"
        echo '```diff'
        cat "$RUN_DIR/diff.patch"
        echo '```'
    } > "$verify_input"

    # Pull the new commit's file list for verifier context. The read-back races
    # GitHub's replication, so classify the outcome rather than pasting whatever
    # gh returned — an error body under a "MAINTAINER COMMIT FILE CHANGES" heading
    # reads to a verifier as a missing commit (gm-wujft, #4490). See
    # scripts/commit-readback-lib.sh.
    local commit_files_status="none"
    if [[ -n "$commit_sha" ]]; then
        commit_files_status="$(mpr_commit_files_readback \
            "$REPO_FULL" "$PR_NUMBER" "$commit_sha" "$verify_dir/maintainer-commit-files.json")"
        if [[ "$commit_files_status" != "ok" ]]; then
            echo "[verifier] PR #$PR_NUMBER: commit ${commit_sha:0:12} file-list read-back = $commit_files_status" >&2
        fi
        mpr_commit_files_note \
            "$commit_files_status" "$commit_sha" "$PR_NUMBER" \
            "$verify_dir/maintainer-commit-files.json" >> "$verify_input"
    fi

    run_qwen_verifier() {
        # +60s bash buffer over python's HTTP timeout — same race fix as
        # run_qwen in review-pr.sh.
        timeout "$((VERIFIER_TIMEOUT + 60))" python3 - \
            "$verify_input" \
            "$verify_dir/qwen-verify.md" \
            "$verify_dir/qwen-verify.stderr.txt" \
            "$VERIFIER_TIMEOUT" <<'PY'
import pathlib, requests, sys
prompt_path = pathlib.Path(sys.argv[1])
out_path = pathlib.Path(sys.argv[2])
err_path = pathlib.Path(sys.argv[3])
timeout_seconds = int(sys.argv[4])
# max_tokens raised 2000 -> 8000 on 2026-07-24 (gm-9tymn). Same cause as the intake
# budget in review-pr.sh: the local model is now Qwen3.6-35B-A3B, a REASONING model,
# and its reasoning_content is spent from this budget before any content is emitted.
# 2000 was tight even without reasoning; with it, a verify pass can end up returning
# empty content and failing this leg.
# Sized against VERIFIER_TIMEOUT (600s): 8000 tokens is ~152s of generation at the
# ~52.7 tok/s measured on this hardware, leaving ample room for prefill inside 600s.
payload = {
    "messages": [{"role": "user", "content": prompt_path.read_text()}],
    "stream": False,
    "max_tokens": 8000,
}
try:
    resp = requests.post(
        "http://127.0.0.1:8080/v1/chat/completions",
        json=payload, timeout=timeout_seconds,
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

    run_codex_verifier() {
        (
            cd "$RUN_DIR"
            # mpr_timeout_reap, not a bare `timeout` (gm-7fad27): codex exec is
            # a real agentic call, unlike run_qwen_verifier above (pure HTTP
            # text completion, no shell/tool access — no mpr_timeout_reap
            # needed there, same reasoning as stale-cr-verify-prompt.txt's
            # exemption in tests/test-host-safety-guardrail.sh).
            mpr_timeout_reap "$VERIFIER_TIMEOUT" "" -- \
                codex exec -m "$CODEX_MODEL" \
                --dangerously-bypass-approvals-and-sandbox \
                --skip-git-repo-check \
                --output-last-message "$verify_dir/codex-verify.md" \
            <"$verify_input" \
            >"$verify_dir/codex-verify.stderr.txt" 2>&1
        )
    }

    run_qwen_verifier &
    QV_PID=$!
    run_codex_verifier &
    CV_PID=$!

    QWEN_VERIFY="failed"
    CODEX_VERIFY="failed"
    wait "$QV_PID" && [[ -s "$verify_dir/qwen-verify.md" ]] && QWEN_VERIFY="completed" || true
    wait "$CV_PID" && [[ -s "$verify_dir/codex-verify.md" ]] && CODEX_VERIFY="completed" || true

    parse_verdict() {
        local file="$1"
        [[ -f "$file" ]] || { echo "unknown"; return; }
        awk '
            $0 == "## Verdict" { in_section=1; next }
            /^## / && in_section { exit }
            in_section && NF { print; exit }
        ' "$file" | tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || echo "unknown"
    }

    local qwen_verdict codex_verdict
    qwen_verdict="$(parse_verdict "$verify_dir/qwen-verify.md")"
    codex_verdict="$(parse_verdict "$verify_dir/codex-verify.md")"

    # Combine the two verdicts. NOTE: parse_verdict returns "unknown" both when
    # an engine ran but produced no verdict AND when it failed to run — so a
    # both-"unknown" pair is disambiguated below via the run status, not treated
    # as an automatic block.
    local combined="clean"
    case "$qwen_verdict $codex_verdict" in
        *block*)             combined="block" ;;
        *concern*)           combined="concern" ;;
        "unknown unknown")
            # Both engines produced no usable verdict. If at least one actually
            # RAN (completed) and still couldn't clear it, that's genuine
            # ambiguity -> block. But if BOTH ERRORED (timeout/auth/crash — e.g.
            # the post-outage codex-401 + qwen-timeout that false-held #2819 /
            # #2902 / #2688), we have NO verifier signal: do NOT block a vetted,
            # executor-self-verified fix on a tooling outage (operator decision
            # 2026-06-02, bead gm-24k8 sibling). The executor's own build/test
            # gate plus GitHub's required CI (native auto-merge lands only on
            # green) are the real safety net.
            if [[ "$QWEN_VERIFY" == "completed" || "$CODEX_VERIFY" == "completed" ]]; then
                combined="block"
            else
                combined="degraded"
                echo "[verifier] PR #$PR_NUMBER: both engines errored (qwen=$QWEN_VERIFY codex=$CODEX_VERIFY) — degraded ensemble, no verifier signal; proceeding on executor self-verify + GitHub CI gate (not blocking)" >&2
            fi
            ;;
        *clean*)             combined="clean" ;;
        *)                   combined="concern" ;;
    esac

    # commit_files records how the maintainer-commit read-back went (ok | lag |
    # absent | none). It is diagnostic, deliberately NOT an input to `combined`:
    # mechanically discounting a verdict whenever the read-back missed would also
    # discount a substantive concern that merely co-occurred with the race. The
    # cure for a fetch-shaped concern is to stop feeding the verifier a misleading
    # error blob (above) and to rule it out in verifier-prompt.txt — not to
    # second-guess a verdict after the fact. (gm-wujft)
    cat > "$verify_dir/verification-summary.json" <<EOF
{
  "qwen": {"status": "$QWEN_VERIFY", "verdict": "$qwen_verdict"},
  "codex": {"status": "$CODEX_VERIFY", "verdict": "$codex_verdict"},
  "commit_files": "$commit_files_status",
  "combined": "$combined"
}
EOF
    echo "$combined"
}

# ---------------- deep-review fallback ----------------

run_deep_review() {
    local prompt_file="$RUN_DIR/deep-review-input.md"
    local out_file="$RUN_DIR/deep-review-output.md"
    local err_file="$RUN_DIR/deep-review.stderr.txt"
    local exec_report="$RUN_DIR/fix-executor-output.md"
    local verify_dir="$RUN_DIR/verification"

    {
        cat "$PACK_DIR/scripts/deep-review-prompt.txt"
        echo
        echo "REPO: $REPO_FULL"
        echo "PR: #$PR_NUMBER"
        echo
        echo "ORIGINAL SYNTHESIS"
        echo
        cat "$RUN_DIR/synthesis-output.md"
        echo
        echo "FIX EXECUTOR REPORT"
        echo
        [[ -s "$exec_report" ]] && cat "$exec_report" || echo "(no executor report)"
        echo
        echo "EXECUTOR STATUS JSON"
        echo
        cat "$RUN_DIR/fix-executor.json" 2>/dev/null || echo "(none)"
        echo
        if [[ -d "$verify_dir" ]]; then
            echo "VERIFIER OUTPUTS"
            for f in "$verify_dir"/qwen-verify.md "$verify_dir"/codex-verify.md; do
                [[ -s "$f" ]] || continue
                echo
                echo "--- $(basename "$f") ---"
                cat "$f"
            done
            echo
            echo "VERIFICATION SUMMARY JSON"
            cat "$verify_dir/verification-summary.json" 2>/dev/null || echo "(none)"
            echo
        fi
        echo "ORIGINAL DIFF"
        echo '```diff'
        cat "$RUN_DIR/diff.patch"
        echo '```'
    } > "$prompt_file"

    (
        # `|| exit` is required, not decoration: this subshell is the left operand
        # of `||`, which suppresses `set -e` INSIDE it — so a bare `cd` that failed
        # would fall through and run the commands below in the WRONG directory
        # (here, whatever cwd run-pr was invoked from). Guarded pack-wide by
        # tests/test-synthesis-retry-ladder.sh section 6.
        cd "$RUN_DIR" || exit 1
        # mpr_timeout_reap, not a bare `timeout` (gm-7fad27): deep-review is a
        # real agentic claude-fallback call with shell/tool access.
        mpr_timeout_reap "$DEEP_REVIEW_TIMEOUT" "" -- \
            env CLAUDE_FALLBACK_MODE="${CLAUDE_FALLBACK_MODE:-local}" \
            claude-fallback --dangerously-skip-permissions -p --output-format text \
                --model "$CLAUDE_MODEL" \
            <"$prompt_file" \
            >"$out_file" 2>"$err_file"
    ) || { echo "deep-review pass failed"; return 1; }
    [[ -s "$out_file" ]] || { echo "deep-review produced no output"; return 1; }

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
        extract_section "$1" "$2" | sed '/^[[:space:]]*$/d' | head -n 1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
    }

    local new_cat new_conf
    new_cat="$(extract_single_line "$out_file" "## Category")"
    new_conf="$(extract_single_line "$out_file" "## Confidence")"
    case "$new_cat" in
        fix-merge|cherry-pick|request-changes|close-superseded) ;;
        *)
            # gm-jqhba5: a parse failure (e.g. a timestamp-prefixed heading like
            # "[17:47:08] ## Category") must NOT silently flip to request-changes
            # and bounce the contributor. Keep the synthesis verdict the
            # deep-review was re-affirming. (PR #3397 postmortem.)
            echo "[run-pr] deep-review category unparseable ('${new_cat}'); preserving synthesis category '${CATEGORY}' rather than defaulting to request-changes" >&2
            new_cat="$CATEGORY"
            ;;
    esac
    case "$new_conf" in high|medium|low) ;; *) new_conf="medium" ;; esac
    local new_fix_plan new_draft
    new_fix_plan="$(extract_section "$out_file" "## Fix Plan")"
    new_draft="$(extract_section "$out_file" "## Contributor Draft")"

    local has_fix_plan="false"
    if [[ "$new_cat" == "fix-merge" || "$new_cat" == "cherry-pick" ]]; then
        if [[ -n "$(printf '%s\n' "$new_fix_plan" | sed '/^[[:space:]]*$/d')" \
              && "$(printf '%s' "$new_fix_plan" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" != "none" ]]; then
            has_fix_plan="true"
        fi
    fi

    # Update review-decision.json with new category/confidence and append deep_review info.
    jq --arg category "$new_cat" \
       --arg confidence "$new_conf" \
       --arg has_fix_plan "$has_fix_plan" \
       '. + {category:$category, confidence:$confidence, has_fix_plan:($has_fix_plan == "true"), deep_review_applied:true}' \
       "$RUN_DIR/review-decision.json" > "$RUN_DIR/review-decision.json.tmp"
    mv "$RUN_DIR/review-decision.json.tmp" "$RUN_DIR/review-decision.json"

    if [[ "$has_fix_plan" == "true" ]]; then
        printf '%s\n' "$new_fix_plan" > "$RUN_DIR/fix-plan.md"
    else
        : > "$RUN_DIR/fix-plan.md"
    fi

    # Rewrite contributor draft + gh body from the deep-review output.
    if [[ -n "$(printf '%s\n' "$new_draft" | sed '/^[[:space:]]*$/d')" ]]; then
        local prepended="$new_draft"
        if [[ -n "$AUTHOR_LOGIN" ]] && ! grep -Fq "@$AUTHOR_LOGIN" <<<"$(head -n 3 <<<"$prepended")"; then
            prepended="$(printf '@%s\n\n%s' "$AUTHOR_LOGIN" "$prepended")"
        fi
        printf '%s\n' "$prepended" > "$RUN_DIR/contributor-draft.md"
        printf '%s\n' "$prepended" > "$RUN_DIR/gh-review-body.md"
    fi

    # Refresh the locals used by the rest of the script.
    CATEGORY="$new_cat"
    HAS_FIX_PLAN="$has_fix_plan"
    return 0
}

# ---------------- human-hold escalation ----------------
#
# Vibe-maintainer principle (operator directive 2026-05-15, see bead
# gm-jqhba5): when the orchestrator runs out of escalation budget on a
# synthesis=fix-merge / cherry-pick decision, it does NOT silently
# rewrite the category to request-changes. That would publish a
# contributor-facing "please fix this" message based on the
# orchestrator's failure, not the synthesis's judgement — exactly the
# opposite of "we want to fix it and virtually never reject back to the
# person."
#
# Instead, the run holds in a `human-hold` state:
#   - category in review-decision.json stays at synthesis's call
#   - human_hold=true, human_hold_reason=<situation> recorded
#   - human-hold.json artifact written for greppability
#   - publish-result.json records status=human_hold (so the queue's
#     state file shows the PR isn't done, without forcing a re-run on
#     the same head SHA)
#   - mayor receives mail + a needs-human-review bead
#   - publish-review is NOT invoked — nothing posted to GitHub
#
# The escalation budget (intake → synthesis → fix-executor → verifier →
# deep-review → second fix-executor → verifier) is unchanged. Only the
# behavior at the end of the budget is different.

# mpr_fx_infra_hold_reason BASE_REASON
#   Print BASE_REASON unchanged UNLESS one of two infra-shaped checks fires,
#   in which case print a distinct, LOW-CARDINALITY "infra-failure: ..."
#   reason instead. This is ask (c): label the hold class distinctly from OUR
#   FIXUP UNVERIFIED / ambiguous, both in the operator-facing text and in
#   escalate_to_human_hold's own hold_sig dedup signature (which is this
#   string verbatim whenever its prefix isn't a registered escalation code --
#   see scripts/escalation-lib.sh). Both checks are bounded to a fixed small
#   vocabulary (phase x class x status, or a 2-value family tag), never raw
#   stderr/timestamps, so repeat deaths on an unchanged head still dedup to
#   one notice.
#
#   Check 1 (pre-existing): this PR@head's executor-death marker's LAST
#   recorded attempt is infra-shaped (clone_failed or model_failed) -- i.e.
#   run_fix_executor's own single retry (gm-x6r19t ask b) was already
#   exhausted and it STILL died the same infra-shaped way. A
#   commit_failed/unresolved_conflicts/push_failed/error death is a REAL
#   outcome, not infra flakiness (push_failed already gets its own distinct,
#   richer hold reason at the caller) -- those fall through past check 1,
#   same as any read failure or a marker that's missing/stale (fail toward
#   today's existing, already-safe behavior).
#
#   Check 2 (gm-1mnbf1): deep-review's OWN model call dying. Unlike
#   fix-executor, run_deep_review is never wrapped by
#   mpr_fx_run_once/mpr_fx_record_death, so no death marker ever reflects its
#   failure -- check 1 alone left 5 real PRs (weekly/session-limit hits,
#   expired OAuth sessions, a JSON-parse error immediately following one)
#   recorded with the bare BASE_REASON, none dedup'd or retried as
#   infra-failure despite being exactly that shape. Scans deep-review's own
#   captured artifacts (run_deep_review's out_file/err_file) for a
#   provider-cap signature (mpr_model_cap_signature, gm-lczoe) or a
#   session/protocol signature (mpr_model_auth_signature); either way the
#   reason names only the FAMILY, never the matched text, for the same
#   dedup reason as check 1. Runs whenever check 1 didn't already produce an
#   infra label -- the two signals are orthogonal (e.g. a stale marker from
#   an old head must not suppress a live deep-review infra death), not a
#   priority order over the same event.
mpr_fx_infra_hold_reason() {
    local base_reason="$1"
    local marker owner repo
    owner="${REPO_FULL%%/*}"; repo="${REPO_FULL#*/}"
    marker="$(mpr_fx_death_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$owner" "$repo" "$PR_NUMBER" 2>/dev/null)"
    if [[ -n "$marker" && -f "$marker" && -r "$marker" ]]; then
        local live_head marker_head
        live_head="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
        marker_head="$(jq -r '.head_sha // empty' "$marker" 2>/dev/null || echo "")"
        if [[ -n "$live_head" && "$live_head" == "$marker_head" ]]; then
            local last_status last_phase last_class
            last_status="$(jq -r '(.attempts // []) | sort_by(.attempt) | last | .status // empty' "$marker" 2>/dev/null || echo "")"
            if [[ "$last_status" == "clone_failed" || "$last_status" == "model_failed" ]]; then
                last_phase="$(jq -r '(.attempts // []) | sort_by(.attempt) | last | .phase // "unknown"' "$marker" 2>/dev/null || echo "unknown")"
                last_class="$(jq -r '(.attempts // []) | sort_by(.attempt) | last | .class // "unknown"' "$marker" 2>/dev/null || echo "unknown")"
                echo "infra-failure: fix-executor died at phase=$last_phase (${last_class}), retried once, still $last_status"
                return 0
            fi
        fi
    fi
    local deep_review_hit=""
    if mpr_model_cap_signature "$RUN_DIR/deep-review.stderr.txt" "$RUN_DIR/deep-review-output.md" >/dev/null 2>&1; then
        deep_review_hit="provider-cap"
    elif mpr_model_auth_signature "$RUN_DIR/deep-review.stderr.txt" "$RUN_DIR/deep-review-output.md" >/dev/null 2>&1; then
        deep_review_hit="session-or-protocol"
    fi
    if [[ -n "$deep_review_hit" ]]; then
        echo "infra-failure: deep-review hit a $deep_review_hit signature"
        return 0
    fi
    echo "$base_reason"
    return 0
}

escalate_to_human_hold() {
    local reason="$1"
    # Optional routing target for the hold's NOTIFICATION. The run is HELD either
    # way (same review-decision.json / human-hold.json / publish-result.json) —
    # only WHO gets pinged and the tracking bead's routing differ. Default
    # "mayor" is byte-for-byte the historical behavior. "builder:<rig>" routes a
    # red-CI hold on one of OUR OWN PRs to that rig's builder instead of the mayor
    # (gm-wisp-pn2ok3 / gm-qkman) — those are "make the build green", not a
    # maintainer judgement call, so they shouldn't be mayor noise.
    local route="${2:-mayor}"
    local route_desc="the mayor"
    [[ "$route" == builder:* ]] && route_desc="${route#builder:}/builder"
    # Optional explicit machine-readable code for THIS hold (gm-givwkh). A caller
    # that already knows the cause's code (e.g. the merge-block re-assertion in
    # ci-gate-lib.sh, quoting a marker's own recorded origin_code) passes it here
    # directly instead of relying on the regex-inference below, which recognizes
    # only the two registered mayor-escalation codes and would otherwise always
    # come up empty for a mechanical/re-asserted hold. Every pre-existing call
    # site omits this arg and falls through to the historical inference unchanged.
    local explicit_code="${3:-}"
    local hold_code=""
    if [[ -n "$explicit_code" ]]; then
        hold_code="$explicit_code"
    elif [[ "$reason" =~ ^([a-z][a-z-]+):\  ]] && mpr_is_escalation_code "${BASH_REMATCH[1]}"; then
        hold_code="${BASH_REMATCH[1]}"
    fi
    # Optional explicit signature override (gm-3vt6bq). explicit_code alone only
    # fixes hold_sig for holds that HAD a registered code (ambiguous-needs-discussion/
    # defer-human) — most re-asserted holds are mechanical (e.g. "publish-retry: ...")
    # and never get a code, so explicit_code is empty and hold_sig would otherwise
    # fall through to THIS call's freshly-wrapped $reason text instead of the origin
    # hold's frozen signature, defeating hold-notice dedup across re-assertion call
    # sites. A caller that already knows the origin's frozen signature (its code if
    # set, else its raw reason) passes it here directly.
    local explicit_signature="${4:-}"
    local original_category run_dir_abs pr_url
    original_category="$(jq -r '.synthesis_category // .category // ""' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    run_dir_abs="$(cd "$RUN_DIR" 2>/dev/null && pwd)"
    [[ -z "$run_dir_abs" ]] && run_dir_abs="$RUN_DIR"
    pr_url="https://github.com/$REPO_FULL/pull/$PR_NUMBER"

    local ts
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    jq --arg reason "$reason" \
       --arg synthesis "$original_category" \
       '. + {
          human_hold: true,
          human_hold_reason: $reason,
          synthesis_category: $synthesis,
          orchestrator_overrode_synthesis: false
       }' "$RUN_DIR/review-decision.json" > "$RUN_DIR/review-decision.json.tmp"
    mv -f "$RUN_DIR/review-decision.json.tmp" "$RUN_DIR/review-decision.json"

    jq -n --arg reason "$reason" \
          --arg code "$hold_code" \
          --arg synthesis "$original_category" \
          --arg run_dir "$run_dir_abs" \
          --arg pr_url "$pr_url" \
          --arg ts "$ts" \
          '{
             status: "human_hold",
             reason: $reason,
             reason_code: $code,
             synthesis_category: $synthesis,
             pr_url: $pr_url,
             run_dir: $run_dir,
             timestamp: $ts
           }' > "$RUN_DIR/human-hold.json"

    # publish-result.json records the queue-side outcome. Even though we
    # didn't publish anything to GitHub, the order-queue reads this file
    # for `publish_status` and treats human_hold as terminal-on-this-SHA.
    jq -n --arg reason "$reason" \
          --arg run_dir "$run_dir_abs" \
          '{
             status: "human_hold",
             merged: false,
             mergeable: "",
             reason: $reason,
             run_dir: $run_dir
           }' > "$RUN_DIR/publish-result.json"

    # Stderr block — visible in the queue runner log and to anyone running
    # the command interactively.
    {
        echo
        echo "[run-pr] ======================================================"
        echo "[run-pr] HUMAN-HOLD: $REPO_FULL#$PR_NUMBER"
        echo "[run-pr]   synthesis chose: ${original_category:-unknown}"
        echo "[run-pr]   reason:          $reason"
        echo "[run-pr]   run dir:         $run_dir_abs"
        echo "[run-pr]   PR URL:          $pr_url"
        echo "[run-pr] NOT publishing request-changes — orchestrator refuses to"
        echo "[run-pr] silently override synthesis. Notifying: $route_desc."
        echo "[run-pr] ======================================================"
        echo
    } >&2

    # ---- single standing human-hold notice: dedup (gm-i3ou0) ----
    # The artifacts above are ALWAYS written (the queue reads publish-result.json
    # to treat the hold as terminal-on-this-head). This gate touches ONLY the
    # NOTIFICATION: the order re-checks parked PRs every 30m, and re-mailing mayor
    # + re-filing the bead on every re-check of an UNCHANGED hold-state is the
    # spam this kills — the human-hold analog of the re-review delta (gm-h1g5y
    # FIX #1): flag once, stay quiet until the state changes or resolves.
    #
    # Match key = (signature, head_sha). signature is the stable hold identity:
    # for the two registered mayor-escalation triggers it's the reason CODE
    # (the model-generated ambiguity/defer reason TEXT is not byte-stable across
    # re-runs, but the code is), else the reason TEXT (mechanical veto reasons ARE
    # deterministic for a head). Fail-OPEN (empty head / unreadable marker ->
    # notify). Disable with GC_MPR_HOLD_NOTICE_DEDUP=0 (pre-fix every-cycle).
    local head_sha hold_marker hold_sig hn_owner hn_repo
    head_sha="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
    # Derive owner/repo from REPO_FULL (what this function uses throughout) so
    # the marker dir matches run.lock's <root>/<owner>-<repo>/pr-<N>/ without
    # depending on the $OWNER/$REPO_NAME globals.
    hn_owner="${REPO_FULL%%/*}"; hn_repo="${REPO_FULL#*/}"
    hold_marker="$(mpr_hold_notice_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$hn_owner" "$hn_repo" "$PR_NUMBER")"
    # hold_code was already derived above (explicit_code override, else regex
    # inference) so it's available for the human-hold.json write too (gm-givwkh).
    # explicit_signature (gm-3vt6bq), when passed, wins outright — it's how a
    # re-assertion call site threads the origin hold's frozen signature through
    # even when the origin had no code at all.
    hold_sig="${explicit_signature:-${hold_code:-$reason}}"

    # ---- merge-block marker: a hold on one of OUR OWN PRs must BLOCK OUR OWN
    # merge chokepoints (gm-nua2l) ----
    # An open human-hold was previously only a NOTICE — a later autonomous run
    # had no memory of it and could walk straight back into merging. For OUR
    # OWN PRs we persist a per-PR merge-block marker that attempt_merge_with_ci_gate
    # / merge_after_fix_with_docs_revalidation consult and refuse to act past.
    # SCOPE: our pipeline only — contributor PRs get no marker, so their own
    # merge path is never blocked (operator: "from us; other reviewers can do
    # what they want"). Cleared by `gc maintainer-pr-review clear-hold`.
    # Runs BEFORE the dedup early-return so the marker state is always correct
    # even when the standing NOTICE is suppressed. Kill-switch:
    # GC_MPR_HOLD_BLOCKS_MERGE=0 restores the old notify-only behavior.
    if [[ "${GC_MPR_HOLD_BLOCKS_MERGE:-1}" == "1" ]] && is_our_own_pr; then
        local mb_marker
        mb_marker="$(mpr_merge_block_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$hn_owner" "$hn_repo" "$PR_NUMBER")"
        # Record the synthesis verdict ($original_category) on the marker so a
        # later `clear-hold` can complete the blessed merge from THIS verdict
        # without re-running run-pr (which would re-detect the arch/M-gate and
        # re-hold). gm-0yv9h.
        mpr_merge_block_set "$mb_marker" "$head_sha" "$reason" "$hold_code" "$original_category"
        echo "[run-pr] gm-nua2l: our-own PR $REPO_FULL#$PR_NUMBER held — merge-block marker set (clear: gc maintainer-pr-review clear-hold --repo $REPO_FULL --pr $PR_NUMBER)" >&2
    fi

    # ---- disarm any auto-merge WE armed, own PR or contributor's (gm-y4gs6z) ----
    # A GitHub-native auto-merge enabled by a prior run (publish-review.sh's
    # approve/fix-merge path, or cherry-pick-pr.sh) still lands the PR on green
    # out-of-band once we've held it, unless we retract that specific action.
    # UNLIKE the marker above, this is not "block a merge" in the sense the
    # operator scoped to our-own PRs — it's "undo what OUR pipeline itself
    # armed", which holds regardless of who authored the PR: a contributor PR
    # we approved and queued, then reversed course on (deep-review flip, a late
    # CodeQL/docs veto, a stale-CR re-check...) must not still be sitting there
    # armed. So this runs for every held PR, not just is_our_own_pr ones — and,
    # like the marker above, before the dedup early-return, so a re-affirmed
    # hold re-checks it every time too. See mpr_disarm_pending_merge's own
    # comment (ci-gate-lib.sh) for the full rationale. Defaulted (not a bare
    # ref) like ARTIFACT_ROOT above: a test that slices this function out of
    # run-pr.sh (awk + eval, see test-ci-hold-routing.sh) never runs the
    # top-level MERGE_QUEUED_LABEL read, and this function must not blow up
    # under set -u when it's simply unset rather than deliberately empty.
    mpr_disarm_pending_merge "$REPO_FULL" "$PR_NUMBER" "${MERGE_QUEUED_LABEL:-}"
    echo "[run-pr] gm-y4gs6z: $REPO_FULL#$PR_NUMBER held — native auto-merge disabled + merge-queued label cleared if present" >&2

    MPR_HOLD_NOTICE_EMIT="true"
    if [[ "${GC_MPR_HOLD_NOTICE_DEDUP:-1}" != "0" ]] \
       && ! mpr_hold_notice_should_emit "$hold_marker" "$hold_sig" "$head_sha"; then
        MPR_HOLD_NOTICE_EMIT="false"
    fi

    if [[ "$MPR_HOLD_NOTICE_EMIT" != "true" ]]; then
        # Standing notice already sent for this exact (signature, head). Stay
        # quiet: no re-mail, no re-filed/re-slung bead. Bump the seen counter so
        # the marker shows the PR is still parked, and log one line for the queue.
        mpr_hold_notice_write "$hold_marker" "$hold_sig" "$head_sha" "$reason" "$hold_code" 0
        local _hn_since _hn_n
        _hn_since="$(jq -r '.first_flagged_ts // "?"' "$hold_marker" 2>/dev/null || echo "?")"
        _hn_n="$(jq -r '.seen_count // "?"' "$hold_marker" 2>/dev/null || echo "?")"
        echo "[run-pr] human-hold $REPO_FULL#$PR_NUMBER UNCHANGED (sig='${hold_sig}' head=${head_sha:-?}); standing notice stands since $_hn_since (seen $_hn_n) — staying quiet, not re-notifying $route_desc (gm-i3ou0)." >&2
        return
    fi

    # Emitting a fresh/changed standing notice — record it so the NEXT re-check
    # of this same (signature, head) stays quiet.
    mpr_hold_notice_write "$hold_marker" "$hold_sig" "$head_sha" "$reason" "$hold_code" 1

    # Builder route (gm-wisp-pn2ok3): a red-CI hold on one of OUR OWN PRs is not
    # a maintainer judgement call — the build just needs to go green. File a
    # CI-fix bead and sling it to <rig>/builder; do NOT ping the mayor. If bd is
    # unavailable, or the sling itself fails, we fall back to a mayor mail so
    # the hold is never silent.
    #
    # gm-e96mx8: the bead MUST be filed in the <rig>'s own store (`gc bd --rig
    # "$rig" create`, not a bare `bd create`, which lands in whatever store
    # run-pr's own cwd resolves to — the city/HQ store here) AND carry the
    # builder's intake label (`ready-to-build`, per actual-builder/pack.toml's
    # work_query). Without both, the bead is invisible to every query the
    # builder actually runs — its pack.toml work_query that wakes a session at
    # all, and its own prompt's plain-`bd` Tier 1-3 startup checks once
    # running — even though `gc sling` itself reports success (it resolves
    # the bead fine from run-pr's own local/HQ store; the mismatch is on the
    # READING side, not the sling). 9 holds went stranded for weeks this way
    # before anything noticed the queue never drained.
    if [[ "$route" == builder:* ]]; then
        local rig="${route#builder:}"
        local bd_title bd_body new_id=""
        bd_title="mpr: $REPO_FULL#$PR_NUMBER held — CI red on our own PR ($rig/builder)"
        bd_body="$(cat <<EOF
$reason

  PR:                $pr_url
  Repo:              $REPO_FULL
  Synthesis decided: ${original_category:-unknown}
  Run dir:           $run_dir_abs

This is one of OUR OWN work-branch PRs (not a contributor fork) whose CI is red,
so the maintainer pipeline HELD it rather than merge on a failing build. This is
not a maintainer judgement call — the build just needs to go green — so it is
routed to $rig/builder instead of the mayor (gm-wisp-pn2ok3).

Next steps:
  1. Read the failing checks on $pr_url and the run dir's ci-* / verification
     artifacts.
  2. Push a fix to the PR branch.
  3. The next mpr sweep re-reviews, or run:
       gc maintainer-pr-review run-pr --pr $PR_NUMBER --repo $REPO_FULL
EOF
)"
        new_id="$(gc bd --rig "$rig" create --priority=2 --type=task \
            --label=mpr-ci-fix --label=ready-to-build \
            --title "$bd_title" --description "$bd_body" 2>/dev/null \
            | grep -oE '[a-z]+-[a-z0-9]+' | head -n1 || true)"
        if [[ -n "$new_id" ]]; then
            if gc sling "$rig/builder" "$new_id" --nudge >/dev/null; then
                echo "[run-pr] our-own CI-red hold routed to $rig/builder (bead $new_id), NOT mayor" >&2
            else
                gc mail send mayor "[mpr] human-hold $REPO_FULL#$PR_NUMBER (our-own CI red; sling to $rig/builder failed)" \
                    "$reason. synthesis said: ${original_category:-unknown}. run-dir: $run_dir_abs. PR: $pr_url Bead: $new_id (filed in $rig, but the sling to $rig/builder failed — it is UNROUTED)." >/dev/null 2>&1 || true
                echo "[run-pr] WARNING: our-own CI-red hold bead $new_id was filed but the sling to $rig/builder FAILED — fell back to mayor mail (was previously silent here, gm-e96mx8)" >&2
            fi
        else
            gc mail send mayor "[mpr] human-hold $REPO_FULL#$PR_NUMBER (our-own CI red; bead creation failed)" \
                "$reason. synthesis said: ${original_category:-unknown}. run-dir: $run_dir_abs. PR: $pr_url" >/dev/null 2>&1 || true
            echo "[run-pr] our-own CI-red hold: bead creation in $rig failed, fell back to mayor mail" >&2
        fi
        return
    fi

    # ---- default route: mayor ----
    # File the tracking bead FIRST so the mail can carry its id (gm-n5tp9p
    # piece 1): a mayor-routed, labeled bead is what makes this hold WORKABLE
    # and CLOSEABLE, not just readable — mail alone is write-only and a dead
    # hold's mail can bury a live one in the same inbox. Best-effort: the
    # orchestrator can run in environments where bd is unavailable (e.g. when
    # the workspace identity is mid-migration), so a failure here must not
    # propagate; an empty $triage_bead_id just means no bead line in the mail
    # and nothing to stamp onto the marker below.
    local mpr_metadata bd_title bd_body triage_bead_id=""
    mpr_metadata="$(jq -nc \
        --arg repo "$REPO_FULL" \
        --arg pr_number "$PR_NUMBER" \
        --arg head_sha "$head_sha" \
        --arg signature "$hold_sig" \
        --arg run_dir "$run_dir_abs" \
        '{"gc.routed_to":"mayor","mpr.repo":$repo,"mpr.pr_number":$pr_number,"mpr.head_sha":$head_sha,"mpr.signature":$signature,"mpr.run_dir":$run_dir}')"
    bd_title="mpr: $REPO_FULL#$PR_NUMBER held for human review"

    # gm-x6r19t ask (a): surface WHY the executor died, when it did, in the
    # one place a human actually reads to weigh in on a hold -- this bead's
    # tracking bead body (there is no separate "Hold Court feed doc"; that
    # phrase in the bug report referred to this exact bd_body). Empty
    # (no executor-death marker for this head) leaves the heredoc's existing
    # blank line between "Run dir:" and the next paragraph exactly as before.
    local fx_death_marker fx_death_text fx_death_block=""
    fx_death_marker="$(mpr_fx_death_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$hn_owner" "$hn_repo" "$PR_NUMBER")"
    if fx_death_text="$(mpr_fx_death_summary "$fx_death_marker")" && [[ -n "$fx_death_text" ]]; then
        fx_death_block=$'\n'"$fx_death_text"$'\n'
    fi

    bd_body="$(cat <<EOF
$reason

  PR:                $pr_url
  Repo:              $REPO_FULL
  Synthesis decided: ${original_category:-unknown}
  Run dir:           $run_dir_abs
$fx_death_block
The orchestrator exhausted its escalation budget on this PR. Per the
vibe-maintainer principle (operator directive 2026-05-15, bead
gm-jqhba5), the orchestrator does NOT silently rewrite synthesis's
fix-merge into request-changes. The run is held here pending human
judgement.

Disposition rubric: packs/maintainer-pr-review/docs/mayor-hold-rubric.md.

Suggested next steps:
  1. Open the run dir and read review-decision.json, synthesis-output.md,
     fix-executor-output.md, and verification/.
  2. If the situation is resolvable, manually run:
       gc maintainer-pr-review publish-review --run-dir <path> --category <choice>
     with the category you've decided on.
  3. If the contributor genuinely needs to act, publish request-changes
     with a clear, appreciative note explaining what.
  4. Otherwise close this bead with an explanation.
EOF
)"
    # gm-9hkg42: an "infra-failure: " reason (push-denial-lib.sh's
    # local_guard_blocked, or the fix-executor-death case from gm-8zz8qa) means
    # order-review-queue.py is already retrying this on backoff on its own —
    # the human side of the hold still fires unchanged, but the bead itself is
    # worth telling apart from a genuine judgement call, so a triage sweep
    # doesn't spend attention on one before the automatic retry has even had
    # a chance to clear it.
    local hold_labels=(--label=needs-human-review --label=mpr-human-hold --label=mpr-hold-triage)
    [[ "$reason" == "infra-failure: "* ]] && hold_labels+=(--label=mpr-hold-recoverable)

    # gm-3vt6bq belt-and-braces: mpr_hold_notice_should_emit's marker-file
    # dedup above is the primary defense against duplicate beads/mail for one
    # unchanged hold, but it depends on a marker FILE under ARTIFACT_ROOT
    # surviving between runs -- ARTIFACT_ROOT drift, an ephemeral runner, or a
    # wiped .gc/maintainer-pr-review dir all lose the marker without losing
    # the hold itself. As a second, independent check before filing a bead,
    # look for one already open for this exact repo+PR via bd's own metadata
    # (mirrors issue-xref-lib.sh's _issue_xref_create_bead find-or-create
    # pattern). If found, reuse it instead of creating a duplicate; only mail
    # the mayor again if the head or the hold signature moved on from what
    # that bead already recorded -- an exact repeat means this run has
    # nothing new to say (the marker-based dedup above should have caught
    # that already; this is the belt-and-braces path for when it didn't).
    local existing_obj existing_id="" existing_head="" existing_sig="" hold_unchanged=false
    existing_obj="$(bd list --status open --label mpr-human-hold --json --limit 0 2>/dev/null \
        | jq -c --arg r "$REPO_FULL" --arg p "$PR_NUMBER" '
            [ .[] | select((.metadata."mpr.repo"//"")==$r
                       and (.metadata."mpr.pr_number"//"")==$p) ] | .[0] // empty' 2>/dev/null)"
    if [[ -n "$existing_obj" ]]; then
        existing_id="$(printf '%s' "$existing_obj" | jq -r '.id // empty' 2>/dev/null)"
        existing_head="$(printf '%s' "$existing_obj" | jq -r '.metadata."mpr.head_sha" // empty' 2>/dev/null)"
        existing_sig="$(printf '%s' "$existing_obj" | jq -r '.metadata."mpr.signature" // empty' 2>/dev/null)"
    fi

    if [[ -n "$existing_id" ]]; then
        triage_bead_id="$existing_id"
        [[ "$existing_head" == "$head_sha" && "$existing_sig" == "$hold_sig" ]] && hold_unchanged=true
        bd update "$triage_bead_id" \
            --set-metadata "mpr.head_sha=$head_sha" \
            --set-metadata "mpr.signature=$hold_sig" \
            --append-notes "Re-asserted $(date -u +%Y-%m-%dT%H:%M:%SZ): $reason (head $head_sha)." \
            >/dev/null 2>&1 || true
        echo "[run-pr] gm-3vt6bq: human-hold $REPO_FULL#$PR_NUMBER already tracked by $triage_bead_id — belt-and-braces reuse instead of filing a duplicate (unchanged=$hold_unchanged)" >&2
    else
        triage_bead_id="$(bd create --priority=2 --type=task \
            "${hold_labels[@]}" \
            --metadata "$mpr_metadata" \
            --title "$bd_title" --description "$bd_body" 2>/dev/null \
            | grep -oE '[a-z]+-[a-z0-9]+' | head -n1 || true)"
    fi

    # Mail mayor. Wrapped so a transient mail failure (e.g. no recipient
    # configured) cannot abort the run after we've already recorded the
    # decision. Carries the bead id (when we have one) so the mail points
    # straight at the workable artifact instead of dead-ending in an inbox.
    # Skipped when the belt-and-braces reuse above found the exact same
    # head+signature already on the existing bead (gm-3vt6bq): nothing new to
    # tell the mayor.
    local mail_subject="[mpr] human-hold $REPO_FULL#$PR_NUMBER"
    local mail_body mail_id=""
    if [[ "$hold_unchanged" != "true" ]]; then
        mail_body="$reason. synthesis said: ${original_category:-unknown}. run-dir: $run_dir_abs. PR: $pr_url"
        [[ -n "$triage_bead_id" ]] && mail_body="$mail_body Bead: $triage_bead_id."
        mail_id="$(gc mail send mayor "$mail_subject" "$mail_body" --json 2>/dev/null | jq -r '.id // empty' 2>/dev/null || true)"
    fi

    # Stamp the mail id onto the BEAD's own metadata (not just the marker
    # below): the OBE sweep (gm-n5tp9p piece 2) queries beads via `bd list
    # --json` from whatever context its order runs in, which has no reliable
    # path back to this run's on-disk hold-notice marker. --set-metadata
    # merges one key rather than replacing the object bd create already wrote.
    if [[ -n "$triage_bead_id" && -n "$mail_id" ]]; then
        bd update "$triage_bead_id" --set-metadata "mpr.mail_id=$mail_id" >/dev/null 2>&1 || true
    fi

    # Also stamp bead+mail ids onto the standing-notice marker, for any
    # same-run/on-disk consumer.
    [[ -n "$triage_bead_id" ]] && mpr_hold_notice_set_routing "$hold_marker" "$triage_bead_id" "$mail_id"
}

# ---------------- shared mayor-escalation composer (gm-a73w) ----------------
#
# mpr_escalate_to_mayor REASON_CODE REASON_TEXT RICH_SUBJECT RICH_BODY
#
# The ONE composer both mayor-escalation triggers route through (ambiguous-intent
# + out-of-diff defer-human). It (1) HOLDS the run via the shared no-silent-
# override plumbing — escalate_to_human_hold patches review-decision.json, writes
# the queue-terminal artifacts + audit flags + tracking bead + the terse hold
# mail — tagging the hold with the distinct REASON_CODE (from the registry in
# scripts/escalation-lib.sh) so holds stay auditable and separable from CI
# human-holds; then (2) sends the RICH operator-facing follow-up mail, throttled
# per (reason-code, repo, UTC day) so a freshly-tuned threshold can't spam mayor.
# The HOLD is NEVER throttled — a flagged PR always holds (never auto-acts); only
# the verbose mail is capped. The per-trigger wrappers below build the dossier
# (shared envelope via mpr_escalation_dossier_json) + the rich body, then call
# this — that is the whole "one seam".
#
# Throttle knob: GC_MPR_ESCALATION_MAX_PER_DAY (0/unset = unlimited). For
# back-compat the ambiguity-era GC_MPR_AMBIGUITY_MAX_PER_DAY is honored as a
# fallback when the generalized knob is unset.
mpr_escalate_to_mayor() {
    local reason_code="$1" reason_text="$2" rich_subject="$3" rich_body="$4"

    # (1) Hold — distinct reason code; never a manufactured request-changes.
    # This also sets MPR_HOLD_NOTICE_EMIT via the standing-notice dedup.
    escalate_to_human_hold "$reason_code: $reason_text"

    # (1b) Standing-notice dedup (gm-i3ou0): if the terse hold notification was
    # suppressed because this hold-state is unchanged (same reason code + head),
    # suppress the rich follow-up mail too — re-sending it every 30m re-check is
    # the bulk of the spam this kills. Short-circuits BEFORE the per-day throttle.
    if [[ "${MPR_HOLD_NOTICE_EMIT:-true}" != "true" ]]; then
        echo "[run-pr] $reason_code rich-mail suppressed for $REPO_FULL#$PR_NUMBER — hold-state unchanged, standing notice already sent (gm-i3ou0)." >&2
        return
    fi

    # (2) Rich follow-up mail, throttled per (reason_code, repo, UTC day).
    local max_per_day="${GC_MPR_ESCALATION_MAX_PER_DAY:-${GC_MPR_AMBIGUITY_MAX_PER_DAY:-0}}"
    local throttled="false"
    if [[ "$max_per_day" =~ ^[0-9]+$ && "$max_per_day" -gt 0 ]]; then
        local tdir tfile day count
        tdir="${ARTIFACT_ROOT:-.gc/maintainer-pr-review}/escalation-throttle"
        day="$(date -u +%Y-%m-%d)"
        tfile="$tdir/${reason_code}-${OWNER:-unknown}-${REPO_NAME:-unknown}-${day}.count"
        mkdir -p "$tdir" 2>/dev/null || true
        count="$(cat "$tfile" 2>/dev/null || echo 0)"; [[ "$count" =~ ^[0-9]+$ ]] || count=0
        count=$((count + 1))
        printf '%s\n' "$count" > "$tfile" 2>/dev/null || true
        if (( count > max_per_day )); then
            throttled="true"
            echo "[run-pr] $reason_code rich-mail throttled for $REPO_FULL ($count > ${max_per_day}/day); run still HELD, terse hold mail already sent." >&2
        fi
    fi

    if [[ "$throttled" != "true" ]]; then
        gc mail send mayor "$rich_subject" "$rich_body" >/dev/null 2>&1 || true
    fi
}

# ---------------- ambiguous-intent escalation (gm-rah973; seam gm-a73w) -------
#
# A PR whose disposition is a genuine judgement call — scope/intent mismatch, an
# ensemble ship/hold straddle, or corroborated low confidence (computed by
# review-pr into `.ambiguity`) — is NOT forced into a 5-class verdict. Thin
# wrapper on the shared seam: build the ambiguity dossier (shared envelope) + a
# rich ensemble-split body, then hold + mail via mpr_escalate_to_mayor with the
# distinct reason code `ambiguous-needs-discussion`. See docs/ambiguity-escalation.md.
escalate_ambiguous_to_mayor() {
    local reason run_dir_abs amb
    amb="$(jq -c '.ambiguity // {}' "$RUN_DIR/review-decision.json" 2>/dev/null || echo '{}')"
    reason="$(jq -r '.ambiguity.reason // ""' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    [[ -n "$reason" ]] || reason="ambiguous disposition — needs operator discussion"
    run_dir_abs="$(cd "$RUN_DIR" 2>/dev/null && pwd)"; [[ -z "$run_dir_abs" ]] && run_dir_abs="$RUN_DIR"

    # Shared dossier envelope (greppable; same shape as out-of-diff-signals.json).
    mpr_escalation_dossier_json "$RUN_DIR" "$REPO_FULL" "$PR_NUMBER" \
        "ambiguous-needs-discussion" "$amb" \
        > "$RUN_DIR/ambiguity-signals.json" 2>/dev/null || true

    # Ensemble split + diff summary for the rich operator-facing mail.
    local cat_qwen cat_claude cat_codex syn_cat syn_conf triggers_csv
    local changed_files additions deletions
    # gm-j3zn6: an empty category is NOT automatically "the reviewer had no
    # opinion". It is also what our own parse failure looks like, and rendering
    # that as "n/a" told the operator a reviewer abstained when it had in fact
    # voted (observed on #4628: claude voted fix-merge, we printed claude=n/a).
    # Report the REASON the slot is empty, using .reviewer_parse_status written
    # by review-pr.sh. Runs predating that field still render "n/a".
    _amb_cat_render() {
        jq -r --arg who "$1" '
            (.ambiguity.reviewer_categories[$who] // "") as $c
            | if $c != "" then $c
              else (.reviewer_parse_status[$who] // "") as $s
                | if   $s == "reviewer-failed" then "did not run"
                  elif $s == "unparseable"     then "UNPARSEABLE (reviewer ran; mpr could not parse its category)"
                  elif $s == "invalid"         then "UNRECOGNIZED (reviewer ran; category not one of the 5)"
                  else "n/a" end
              end
        ' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "n/a"
    }
    cat_qwen="$(_amb_cat_render qwen)"
    cat_claude="$(_amb_cat_render claude)"
    cat_codex="$(_amb_cat_render codex)"
    syn_cat="$(jq -r '.synthesis_category // .category // "unknown"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "unknown")"
    syn_conf="$(jq -r '.confidence // "unknown"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "unknown")"
    triggers_csv="$(jq -r '(.ambiguity.triggers // []) | join(", ")' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    changed_files="$(jq -r '.changedFiles // 0' "$RUN_DIR/metadata.json" 2>/dev/null || echo 0)"
    additions="$(jq -r '.additions // 0' "$RUN_DIR/metadata.json" 2>/dev/null || echo 0)"
    deletions="$(jq -r '.deletions // 0' "$RUN_DIR/metadata.json" 2>/dev/null || echo 0)"

    # gm-yobdr: an ensemble straddle WITH a human verdict on record is not the
    # same situation as one where nobody has looked, and must not reach the
    # operator as though it were. review-pr.sh persists the deterministic
    # summary; render it from there rather than recomputing (the whole point of
    # the shared lib is that this path and stale-cr-reconcile agree).
    local human_review_line
    human_review_line="$(human_review_prose "$(cat "$RUN_DIR/human-review.json" 2>/dev/null)")"
    [[ -n "$human_review_line" ]] || human_review_line="human review: unavailable"

    local subject body
    subject="[mpr] ambiguous PR — operator discussion: $REPO_FULL#$PR_NUMBER"
    body="$(cat <<EOF
This PR was flagged AMBIGUOUS and HELD for an operator decision (not acted on).

Why:      $reason
Triggers: ${triggers_csv:-none}
Ensemble: qwen=$cat_qwen · claude=$cat_claude · codex=$cat_codex · synthesis=$syn_cat (confidence $syn_conf)
Human:    ${human_review_line}
Diff:     ${changed_files} file(s), +${additions}/-${deletions}
PR:       https://github.com/$REPO_FULL/pull/$PR_NUMBER
Run dir:  $run_dir_abs

Options for the operator (the run is held; synthesis's best-guess category was
'$syn_cat' but was NOT applied — relay your call back to act on it):
  1. merge-as-is      — accept it as one PR (re-run will act on synthesis's call)
  2. split            — ask the contributor to split into separate PRs
  3. request-changes  — send back with specific, appreciative guidance

Dossier: $run_dir_abs/ambiguity-signals.json
EOF
)"
    mpr_escalate_to_mayor "ambiguous-needs-discussion" "$reason" "$subject" "$body"
}

# ---------------- out-of-diff escalation (defer-human, gm-a73w) ---------------
#
# Sibling of the ambiguity trigger on the SAME seam. review-pr.sh yields a PR
# carrying an unresolved non-bot review PRE-ensemble (category=defer-human,
# recorded under `.out_of_diff`); this builds the out-of-diff dossier (shared
# envelope) + a rich body that names the unresolved reviewer(s) and points the
# operator at the extract-supersede executor, then holds + mails via
# mpr_escalate_to_mayor with the reason code `defer-human`. The model ensemble
# was never run, so there is no synthesis category to preserve. See
# docs/detect-and-escalate.md.
escalate_deferred_to_mayor() {
    local reason run_dir_abs ood
    ood="$(jq -c '.out_of_diff // {}' "$RUN_DIR/review-decision.json" 2>/dev/null || echo '{}')"
    reason="$(jq -r '.out_of_diff.reason // .reason // ""' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    [[ -n "$reason" ]] || reason="an unresolved out-of-diff fact — needs a human"
    run_dir_abs="$(cd "$RUN_DIR" 2>/dev/null && pwd)"; [[ -z "$run_dir_abs" ]] && run_dir_abs="$RUN_DIR"

    # Shared dossier envelope (greppable; same shape as ambiguity-signals.json).
    mpr_escalation_dossier_json "$RUN_DIR" "$REPO_FULL" "$PR_NUMBER" \
        "defer-human" "$ood" \
        > "$RUN_DIR/out-of-diff-signals.json" 2>/dev/null || true

    local triggers_csv reviewers_csv author_login
    triggers_csv="$(jq -r '(.out_of_diff.triggers // []) | join(", ")' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    reviewers_csv="$(jq -r '[(.out_of_diff.unresolved_reviews // [])[] | "@\(.author) (\(.state))"] | join(", ")' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    author_login="$(jq -r '.author_login // "the contributor"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "the contributor")"

    local subject body
    subject="[mpr] out-of-diff yield — operator discussion: $REPO_FULL#$PR_NUMBER"
    body="$(cat <<EOF
This PR was YIELDED on an out-of-diff fact and HELD for a human (not acted on,
and the model ensemble was NOT run — zero model spend).

Why:        $reason
Triggers:   ${triggers_csv:-none}
Unresolved: ${reviewers_csv:-none}
PR:         https://github.com/$REPO_FULL/pull/$PR_NUMBER
Run dir:    $run_dir_abs

The correct disposition depends on facts OUTSIDE the diff, so mpr took NO
mutating action — yielding to a human is never harmful, only slower. Options:
  1. resolve         — address/dismiss the human review, then let mpr re-review
  2. extract         — carry the clean subset forward + close source as superseded:
       gc maintainer-pr-review extract-supersede --source-repo $REPO_FULL \\
         --source-pr $PR_NUMBER --include "<paths>" --attribute $author_login \\
         --superseded-by "<refs>" --title "<title>" --dry-run
  3. request-changes — send back with specific, appreciative guidance

Dossier: $run_dir_abs/out-of-diff-signals.json
EOF
)"
    mpr_escalate_to_mayor "defer-human" "$reason" "$subject" "$body"
}

# ---------------- skip-too-large terminal handler (gm-ck1a6n) ----------------
#
# review-pr emits category=skip-too-large when the PR diff is beyond the GitHub
# diff API's 20k-line ceiling (HTTP 406) or comes back empty. This is a real
# terminal outcome — NOT a contributor fault and NOT a synthesis override — so
# we do NOT publish, merge, or request-changes. We record a queue-side
# publish-result (so order-review-queue treats it as terminal-on-this-SHA and
# stops re-picking it), notify the mayor, and file a deduplicated
# needs-human-review bead so a human can do a summary review. No GitHub comment
# by default: GC_MPR_TOO_LARGE_COMMENT=1 opts into a quiet, informative
# contributor note on maintained repos.
handle_skip_too_large() {
    local run_dir_abs pr_url reason fetch_status http_code line_estimate
    local diff_bytes diff_byte_ceiling diff_line_ceiling ceiling_desc split_ask_note
    local is_own_pr="false"
    run_dir_abs="$(cd "$RUN_DIR" 2>/dev/null && pwd)"; [[ -z "$run_dir_abs" ]] && run_dir_abs="$RUN_DIR"
    pr_url="https://github.com/$REPO_FULL/pull/$PR_NUMBER"
    reason="$(jq -r '.reason // "diff too large for automated review"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "diff too large for automated review")"
    fetch_status="$(jq -r '.diff_fetch.status // "too_large"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "too_large")"
    http_code="$(jq -r '.diff_fetch.http_code // ""' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    line_estimate="$(jq -r '.diff_fetch.line_estimate // 0' "$RUN_DIR/review-decision.json" 2>/dev/null || echo 0)"

    # gm-z642kx / gm-bypei9: name the ceiling that actually tripped (bytes vs
    # lines), not a hardcoded "20k-line" guess — a renamed minified bundle can
    # trip the 1MB byte ceiling at a few hundred lines. size-stats.json already
    # has both measured values and both ceilings (review-pr.sh's own
    # classification, untouched here — see mpr_diff_ceiling_desc).
    diff_bytes="$(jq -r '.diff_bytes // 0' "$RUN_DIR/size-stats.json" 2>/dev/null || echo 0)"
    diff_byte_ceiling="$(jq -r '.diff_byte_ceiling // 0' "$RUN_DIR/size-stats.json" 2>/dev/null || echo 0)"
    diff_line_ceiling="$(jq -r '.diff_line_ceiling // 0' "$RUN_DIR/size-stats.json" 2>/dev/null || echo 0)"
    ceiling_desc="$(mpr_diff_ceiling_desc "$diff_bytes" "$line_estimate" "$diff_byte_ceiling" "$diff_line_ceiling")"

    # ---- gm-70khbi: is this genuinely too large, or just a stale/in-flight
    # generated-artifacts check away from fitting? ----
    #
    # gastownhall/gascity#5417: a PR's generated-artifacts check had not yet
    # reported SUCCESS on this exact head (a rebase left it ABSENT; a fresh
    # push can leave it PENDING) and the raw diff, measured before any
    # exclusion, tripped the ceiling. Neither state means the diff is
    # genuinely too large — mpr_generated_excludable requires SUCCESS before
    # it will exclude anything (fail-closed, INCIDENT §8), so on an
    # ABSENT/PENDING head the diff is measured at its full, unexcluded size
    # even when the repo's own CI would clear it moments later. Test the
    # hypothetical BEFORE deciding this is a real split-ask: would the diff
    # fit if that check had already gone green?
    #
    #   PENDING + fits  -> defer (exit 75): the answer is still in flight;
    #                      let the queue re-pick this PR once it lands,
    #                      instead of terminating the run on a guess.
    #   ABSENT  + fits  -> proceed, but both audiences get told the truth: a
    #                      stale head, not an oversized diff (absent_would_fit).
    #   anything else   -> unchanged: today's real split-ask.
    local gen_policy gen_check gen_has_paths gen_concl gen_fit absent_would_fit="false"
    gen_policy="$(mpr_generated_policy "$REPO_FULL")"
    gen_check="$(jq -r '.verify_check // ""' <<<"$gen_policy" 2>/dev/null || echo "")"
    gen_has_paths="false"
    jq -e '(.paths // []) | length > 0' <<<"$gen_policy" >/dev/null 2>&1 && gen_has_paths="true"
    if [[ -n "$gen_check" && "$gen_has_paths" == "true" ]]; then
        gen_concl="$(mpr_generated_check_conclusion "$REPO_FULL" "$PR_NUMBER" "$gen_check")"
        if [[ "$gen_concl" == "PENDING" || "$gen_concl" == "ABSENT" ]]; then
            gen_fit="$(mpr_generated_hypothetical_fit "$RUN_DIR" "$REPO_FULL" "$diff_byte_ceiling" "$diff_line_ceiling")"
            if [[ "$gen_fit" == "fits" ]]; then
                if [[ "$gen_concl" == "PENDING" ]]; then
                    echo "[run-pr] skip-too-large deferred (rc=75): generated-artifacts check '$gen_check' is PENDING and the diff would fit once declared generated paths are excluded — retrying later instead of asking for a split (gm-70khbi)" >&2
                    exit 75
                else
                    absent_would_fit="true"
                fi
            fi
        fi
    fi

    # gm-bypei9 issue #2: promising a person will read and summarize this is
    # retired operator doctrine (payload-ceiling-lib.sh header) — no human read
    # happens either; the ask goes to the contributor. State the real
    # disposition instead.
    # IS_MAINTAINED_REPO/GC_MPR_TOO_LARGE_COMMENT are both already resolved this
    # far into run-pr.sh, well before the actual `gh pr comment` call below.
    #
    # gm-itqdzn: gastownhall/gascity#6151 — a split-ask comment addressed to
    # "@quad341" landed on quad341's own PR (self-addressed). An own-PR skip has
    # no external contributor to ask for a split; is_our_own_pr routes it to the
    # mayor/deployer instead (the bead/mail below, which already fires
    # unconditionally) and suppresses the GitHub comment entirely further down.
    is_our_own_pr && is_own_pr="true"
    if [[ "$is_own_pr" == "true" ]]; then
        split_ask_note="This is our own PR — no contributor comment was posted; routed to the mayor/deployer instead via this bead/mail."
    elif [[ "${GC_MPR_TOO_LARGE_COMMENT:-1}" == "1" && "$IS_MAINTAINED_REPO" == "true" ]]; then
        split_ask_note="A split-ask comment is going to the contributor (best-effort); no manual review is expected unless they reply."
    else
        split_ask_note="No contributor comment was posted (disabled, or repo not maintained); no manual review is expected either way."
    fi

    # gm-70khbi: override with the truth when the only reason this looks too
    # large is a stale generated-artifacts check (see above) — the
    # mayor-facing bead/mail must not say "too large" when a rebase/refresh
    # would likely clear it, regardless of which of the three branches above
    # fired (own-PR routing still applies; only the wording changes).
    if [[ "$absent_would_fit" == "true" ]]; then
        split_ask_note="This looks like a stale PR head, not a genuinely oversized diff: the generated-artifacts check ('$gen_check') has not reported success on this exact head, and the diff would fit under the size ceiling once its declared generated paths are excluded. A rebase/refresh to re-run that check would likely resolve this without a split."
    fi

    jq -n --arg reason "$reason" \
          --arg run_dir "$run_dir_abs" \
          --arg fetch_status "$fetch_status" \
          '{
             status: "skipped",
             skipped_reason: "too-large",
             merged: false,
             mergeable: "",
             diff_fetch_status: $fetch_status,
             reason: $reason,
             run_dir: $run_dir
           }' > "$RUN_DIR/publish-result.json"

    {
        echo
        echo "[run-pr] ======================================================"
        echo "[run-pr] SKIP-TOO-LARGE: $REPO_FULL#$PR_NUMBER"
        echo "[run-pr]   diff fetch:   $fetch_status${http_code:+ (HTTP $http_code)}"
        echo "[run-pr]   ~diff lines:  $line_estimate"
        echo "[run-pr]   ceiling:      $ceiling_desc"
        echo "[run-pr]   run dir:      $run_dir_abs"
        echo "[run-pr]   PR URL:       $pr_url"
        echo "[run-pr] No automated decision possible — $split_ask_note"
        echo "[run-pr] ======================================================"
        echo
    } >&2

    # ---- standing notice dedup (gm-n5tp9p / gm-djqght) ----
    # Previously the mayor mail fired UNGATED on every ~30m queue re-check of an
    # unresolved too-large PR — pure spam — while the bd-create used a weak
    # title-contains check that ignored head_sha entirely (a force-push wouldn't
    # refile even though a new head is a genuinely new situation worth a fresh
    # look). Reuse the same marker/signature/head primitive escalate_to_human_hold
    # uses, keyed on a fixed signature so a too-large hold and a mayor-judgement
    # hold on the same PR don't fight over one marker file.
    #
    # SCOPE: this gates only the mayor-facing mail + bead below. The contributor
    # PR comment further down is a different audience and is untouched here.
    local head_sha hold_marker hn_owner hn_repo notice_emit="true"
    head_sha="$(jq -r '.headRefOid // empty' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
    hn_owner="${REPO_FULL%%/*}"; hn_repo="${REPO_FULL#*/}"
    hold_marker="$(mpr_hold_notice_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$hn_owner" "$hn_repo" "$PR_NUMBER")"
    if [[ "${GC_MPR_HOLD_NOTICE_DEDUP:-1}" != "0" ]] \
       && ! mpr_hold_notice_should_emit "$hold_marker" "skip-too-large" "$head_sha"; then
        notice_emit="false"
    fi

    if [[ "$notice_emit" != "true" ]]; then
        mpr_hold_notice_write "$hold_marker" "skip-too-large" "$head_sha" "$reason" "" 0
        echo "[run-pr] skip-too-large $REPO_FULL#$PR_NUMBER UNCHANGED (head=${head_sha:-?}); standing notice stands — staying quiet, not re-notifying mayor (gm-djqght)." >&2
    else
        mpr_hold_notice_write "$hold_marker" "skip-too-large" "$head_sha" "$reason" "" 1

        local mpr_metadata bd_title bd_body triage_bead_id=""
        mpr_metadata="$(jq -nc \
            --arg repo "$REPO_FULL" \
            --arg pr_number "$PR_NUMBER" \
            --arg head_sha "$head_sha" \
            --arg run_dir "$run_dir_abs" \
            '{"gc.routed_to":"mayor","mpr.repo":$repo,"mpr.pr_number":$pr_number,"mpr.head_sha":$head_sha,"mpr.signature":"skip-too-large","mpr.run_dir":$run_dir}')"
        bd_title="mpr: $REPO_FULL#$PR_NUMBER too large for automated review"
        bd_body="$(cat <<EOF
mpr could not produce an automated decision for $pr_url: $ceiling_desc
(diff fetch: $fetch_status${http_code:+, HTTP $http_code}).

  PR:       $pr_url
  Repo:     $REPO_FULL
  Run dir:  $run_dir_abs

This is not a contributor fault — the change is simply too large for the
ensemble to read in one diff.

Disposition rubric: packs/maintainer-pr-review/docs/mayor-hold-rubric.md.

Suggested next steps:
  1. $split_ask_note
  2. The queue has recorded this head SHA and will not re-file this bead on
     every cycle — only when the head changes.
EOF
)"
        triage_bead_id="$(bd create --priority=2 --type=task \
            --label=needs-human-review --label=mpr-too-large --label=mpr-hold-triage \
            --metadata "$mpr_metadata" \
            --title "$bd_title" --description "$bd_body" 2>/dev/null \
            | grep -oE '[a-z]+-[a-z0-9]+' | head -n1 || true)"

        local mail_body mail_id=""
        mail_body="mpr could not produce an automated decision for $REPO_FULL#$PR_NUMBER: $ceiling_desc (diff fetch: $fetch_status${http_code:+, HTTP $http_code}). $split_ask_note run-dir: $run_dir_abs. PR: $pr_url"
        [[ -n "$triage_bead_id" ]] && mail_body="$mail_body Bead: $triage_bead_id."
        mail_id="$(gc mail send mayor "[mpr] skip-too-large $REPO_FULL#$PR_NUMBER" "$mail_body" --json 2>/dev/null | jq -r '.id // empty' 2>/dev/null || true)"

        # Stamp the mail id onto the BEAD's own metadata (see the matching
        # comment in escalate_to_human_hold): the OBE sweep needs this
        # reachable via `bd list --json`, not just the on-disk marker.
        if [[ -n "$triage_bead_id" && -n "$mail_id" ]]; then
            bd update "$triage_bead_id" --set-metadata "mpr.mail_id=$mail_id" >/dev/null 2>&1 || true
        fi

        [[ -n "$triage_bead_id" ]] && mpr_hold_notice_set_routing "$hold_marker" "$triage_bead_id" "$mail_id"
    fi

    # Optional, off by default: a quiet contributor note on maintained repos.
    # ---- tell the contributor, and ask for the split ----
    #
    # THE OLD MESSAGE SAID THE WRONG THING. It read "it'll get a human summary
    # review rather than the usual ensemble pass. No action needed from you."
    # Operator, 2026-08-23: "if it's too big for our models to review, it's too
    # big for a human to do a good job at too." That is right, and it makes the
    # old wording a promise we cannot keep — it tells a contributor their change
    # is handled when in practice an oversized diff gets a skim and a rubber
    # stamp from anyone, machine or human. Both too-large kinds now say the same
    # honest thing and ask for the same remedy.
    #
    # NO APOLOGY FOR LATENCY. Operator's standing rule: "we don't need to
    # apologize if we just haven't responded. we are not the only reviewer." An
    # unsolicited apology implies a service level we never promised.
    #
    # ON BY DEFAULT NOW (opt out with GC_MPR_TOO_LARGE_COMMENT=0). Silence was
    # the actual failure here: gascity#4878 burned five attempts and dead-lettered
    # while its author was told nothing at all.
    local tl_kind tl_body tl_payload tl_excluded
    tl_kind="$(jq -r '.too_large_kind // "diff_over_api_ceiling"' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "diff_over_api_ceiling")"
    # gm-70khbi: same override as split_ask_note above, contributor-facing
    # side — a stale/in-flight generated-artifacts check gets a "please
    # rebase/refresh" message, never a split-ask (absent_would_fit can only
    # be true here for the ABSENT case; the PENDING case already exited 75
    # above and never reaches this line).
    [[ "$absent_would_fit" == "true" ]] && tl_kind="diff_over_ceiling_needs_refresh"
    tl_payload="$(jq -r '.payload.chars // 0' "$RUN_DIR/review-decision.json" 2>/dev/null || echo 0)"
    tl_excluded="$(jq -r '.payload.generated_excluded // 0' "$RUN_DIR/review-decision.json" 2>/dev/null || echo 0)"

    # changed-file count comes off the decision, not a shell global: run-pr has
    # no CHANGED_FILES of its own, so the previous "${CHANGED_FILES:-}" always
    # rendered as the vague "several files" fallback.
    local tl_files tl_lines
    tl_files="$(jq -r '.diff_fetch.changed_files // empty' "$RUN_DIR/review-decision.json" 2>/dev/null || echo "")"
    # 0 means "not recorded", not "zero files". Passing it through would render
    # "across 0 files" at a contributor; empty makes the lib say "several".
    [[ "$tl_files" == "0" ]] && tl_files=""
    tl_lines="$line_estimate"
    [[ "$tl_lines" == "0" ]] && tl_lines=""
    # gm-itqdzn: pass the same ceiling_desc the mayor-facing message above
    # already uses, so a byte-ceiling trip is not mis-described as the
    # hardcoded "20,000-line ceiling" when kind=diff_over_api_ceiling.
    tl_body="$(mpr_too_large_comment_body "$tl_kind" "$AUTHOR_LOGIN" \
        "$tl_lines" "$tl_files" "$tl_excluded" "$ceiling_desc" "$head_sha" "$gen_check")"

    # The draft is kept in the run dir whether or not it is posted, so the exact
    # text that went out (or would have) is auditable next to the decision.
    #
    # No day-of-week gate. The weekend rule was RETIRED 2026-08-23, and the
    # reason is worth keeping so nobody reintroduces it: "depending on society
    # and timezone of the person, defining a weekend is a fool's errand."
    # Our clock is not the contributor's, and "the weekend" is not Sat/Sun
    # everywhere — it is Fri/Sat across much of the world. The rule also made
    # every caller classify its own message as giving-vs-asking before sending.
    # Both halves cost more than they bought.
    printf '%s\n' "$tl_body" > "$RUN_DIR/too-large-contributor-comment.md" 2>/dev/null || true
    # gm-itqdzn: never post to the contributor on our own PR — is_own_pr was
    # resolved above and already drove split_ask_note; the draft is still
    # written above regardless, for audit.
    if [[ "${GC_MPR_TOO_LARGE_COMMENT:-1}" == "1" && "$IS_MAINTAINED_REPO" == "true" && "$is_own_pr" != "true" ]]; then
        # gm-nms1uh: per-head dedup for THIS audience (the contributor),
        # independent of the mayor-mail marker above — own file, via
        # mpr_hold_notice_contributor_path, not a second signature sharing
        # hold_marker (see that function's header for why sharing is unsafe).
        # Reuses head_sha/hn_owner/hn_repo already computed earlier in this
        # function, and the same GC_MPR_HOLD_NOTICE_DEDUP knob.
        local contributor_hold_marker contributor_notice_emit="true"
        contributor_hold_marker="$(mpr_hold_notice_contributor_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$hn_owner" "$hn_repo" "$PR_NUMBER")"

        # gm-70khbi: a maintainer who hides (minimizes) our prior split-ask on
        # this PR is withdrawing it — "stop asking for a split", not "ask
        # again once you next re-run". The LOCAL per-head marker below cannot
        # see that: it only remembers what WE last posted, not what happened
        # to it afterward, so a re-run re-posted a SECOND split-ask over the
        # withdrawal (gastownhall/gascity#5417). Check GitHub's own comment
        # state first; a withdrawal wins even over an otherwise-fresh head.
        # Any read failure here fails open to "none" (see
        # mpr_too_large_prior_state) and falls through to the existing
        # local-marker dedup unchanged.
        local self_login prior_state
        self_login="$(gh api user --jq '.login // empty' 2>/dev/null || true)"
        prior_state="$(mpr_too_large_prior_state "$RUN_DIR/comments.json" "$self_login")"

        if [[ "$prior_state" == "withdrawn" ]]; then
            contributor_notice_emit="false"
            echo "[run-pr] skip-too-large-contributor SUPPRESSED: a prior split-ask on this PR was withdrawn (comment hidden) by a maintainer — not re-posting (gm-70khbi)." >&2
        elif [[ "${GC_MPR_HOLD_NOTICE_DEDUP:-1}" != "0" ]] \
           && ! mpr_hold_notice_should_emit "$contributor_hold_marker" "skip-too-large-contributor" "$head_sha"; then
            contributor_notice_emit="false"
        fi

        if [[ "$contributor_notice_emit" == "true" ]]; then
            gh pr comment "$PR_NUMBER" -R "$REPO_FULL" --body-file "$RUN_DIR/too-large-contributor-comment.md" \
                >/dev/null 2>&1 || true
            mpr_hold_notice_write "$contributor_hold_marker" "skip-too-large-contributor" "$head_sha" "$reason" "" 1
        else
            mpr_hold_notice_write "$contributor_hold_marker" "skip-too-large-contributor" "$head_sha" "$reason" "" 0
            [[ "$prior_state" != "withdrawn" ]] && echo "[run-pr] skip-too-large-contributor $REPO_FULL#$PR_NUMBER UNCHANGED (head=${head_sha:-?}); standing comment stands — not reposting to contributor (gm-nms1uh)." >&2
        fi
    fi
}

# ---------------- post-fix docs-render re-validation (gm-eo3rj) ----------------
#
# Under the LIVE DEFAULT auto-merge-only veto scope (operator-blessed 2026-06-07,
# gm-xhc25; merge-classes is the conservative rollback), a fix-merge/cherry-pick
# that synthesis picked to REPAIR a broken Mintlify link is no longer pre-vetoed
# in review-pr.sh. Instead, AFTER the fix executor + verifier clear and BEFORE we
# merge, re-run the SAME docs-render precheck against the POST-FIX checkout: if
# the fix repaired the render we merge; if it's still broken (or the fix
# introduced new breakage) we hold for a human. This is the safety net that makes
# narrowing the scope safe — the invariant "a fix-merge never merges net-new
# broken docs" still holds. (Under the merge-classes rollback scope a broken-render
# fix-merge is pre-held before reaching here, so this path is dormant under that
# scope.) The pure decisions live in scripts/docs-render-revalidate-lib.sh
# (sourced at the top + tested directly).

# _docs_revalidate_checkout_postfix_head <dir>
#   Materialize the POST-FIX PR head into <dir> as a shallow git repo with an
#   `origin` remote — exactly the shape docs-render-precheck.sh expects (the same
#   mechanism review-pr.sh:checkout_pr_head uses for the INITIAL gate). We can't
#   reuse review-pr.sh's pr-checkout (its EXIT trap rm's it) and the verifier only
#   pulls the fix commit's file-list via `gh api` (no tree), so a fresh checkout is
#   required. The fix executor force-pushed to the contributor FORK; GitHub syncs
#   refs/pull/N/head asynchronously, so retry (bounded) until the fetched head
#   matches the recorded fix-executor-commit.sha before validating. force-with-lease
#   guaranteed no concurrent contributor push, so a lingering mismatch is pure lag —
#   we then validate the real current head anyway (never wrong). Returns 0 on a
#   usable checkout, 1 if we could not produce one.
_docs_revalidate_checkout_postfix_head() {
    local dir="$1" want_sha attempts=0
    want_sha="$(cat "$RUN_DIR/fix-executor-commit.sha" 2>/dev/null || echo '')"
    git init -q "$dir" >/dev/null 2>&1 || return 1
    git -C "$dir" remote add origin "https://github.com/$REPO_FULL.git" >/dev/null 2>&1 || return 1
    while :; do
        GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
            git -C "$dir" fetch --depth 1 --no-tags origin \
                "+refs/pull/$PR_NUMBER/head:refs/remotes/origin/__mpr_postfix_head" >/dev/null 2>&1 || return 1
        git -C "$dir" checkout -q --detach refs/remotes/origin/__mpr_postfix_head >/dev/null 2>&1 || return 1
        [[ -z "$want_sha" ]] && return 0
        [[ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" == "$want_sha" ]] && return 0
        attempts=$((attempts + 1))
        if (( attempts >= 5 )); then
            echo "[docs-render] post-fix head still != $want_sha after $attempts fetches; validating current PR head (lag)" >&2
            return 0
        fi
        sleep 2
    done
}

# _docs_revalidate_record <orig_status> <postfix_status> <verdict>
#   Best-effort: stamp the re-validation outcome into review-decision.json so
#   dashboards/humans can see it ran and why it proceeded/held. Never aborts.
_docs_revalidate_record() {
    local orig="$1" postfix="$2" verdict="$3" tmp="$RUN_DIR/review-decision.json.revalidate.tmp"
    [[ -f "$RUN_DIR/review-decision.json" ]] || return 0
    if jq --arg orig "$orig" --arg postfix "$postfix" --arg verdict "$verdict" \
          '.docs_render = ((.docs_render // {}) + {revalidated: true, original_status: $orig, postfix_status: $postfix, postfix_verdict: $verdict})' \
          "$RUN_DIR/review-decision.json" > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$RUN_DIR/review-decision.json"
    else
        rm -f "$tmp"
    fi
    return 0
}

# revalidate_docs_render_after_fix
#   Returns 0 — proceed to merge (render OK post-fix, or nothing to re-validate).
#           1 — HOLD: the post-fix render still fails (or is unverified under strict).
revalidate_docs_render_after_fix() {
    local enable="${GC_MPR_DOCS_RENDER_ENABLE:-1}"
    local scope="${GC_MPR_DOCS_RENDER_REVALIDATE:-fix-fail}"
    local strict="${GC_MPR_DOCS_RENDER_STRICT:-0}"
    local postfix_json="$RUN_DIR/docs-render-postfix.json"
    local orig_status base_ref tmpdir co postfix_status verdict

    DOCS_REVALIDATION_RAN="false"   # gm-xhc25: the no-op guardrail keys off this
    orig_status="$(jq -r '.status // ""' "$RUN_DIR/docs-render.json" 2>/dev/null || echo "")"
    if ! docs_render_should_revalidate "$orig_status" "$enable" "$scope" "$strict"; then
        return 0   # non-docs PR, gate off, clean-and-not-defensive, or unverified-non-strict
    fi
    DOCS_REVALIDATION_RAN="true"
    echo "[docs-render] PR #$PR_NUMBER: re-validating post-fix render (original=$orig_status, scope=$scope, strict=$strict)" >&2

    base_ref="$(jq -r '.baseRefName // empty' "$RUN_DIR/metadata.json" 2>/dev/null || true)"
    tmpdir="$(mktemp -d "$(mpr_work_root)/gc-maintainer-docsrevalidate.${PR_NUMBER}.XXXXXX" 2>/dev/null || true)"
    if [[ -z "$tmpdir" || ! -d "$tmpdir" ]]; then
        echo "[docs-render] re-validate: could not create work dir — treating render as unverified" >&2
        printf '{"status":"unavailable","reason":"could not create post-fix work dir for re-validation"}\n' > "$postfix_json"
        verdict="$(docs_render_postfix_verdict unavailable "$strict")"
        _docs_revalidate_record "$orig_status" "unavailable" "$verdict"
        if [[ "$verdict" == "proceed" ]]; then return 0; else return 1; fi
    fi
    co="$tmpdir/pr-postfix"

    if ! _docs_revalidate_checkout_postfix_head "$co"; then
        rm -rf "$tmpdir"
        echo "[docs-render] re-validate: post-fix checkout failed — treating render as unverified" >&2
        printf '{"status":"unavailable","reason":"could not check out post-fix PR head for re-validation"}\n' > "$postfix_json"
        verdict="$(docs_render_postfix_verdict unavailable "$strict")"
        _docs_revalidate_record "$orig_status" "unavailable" "$verdict"
        if [[ "$verdict" == "proceed" ]]; then return 0; else return 1; fi
    fi

    # The SAME precheck invocation as the initial gate (review-pr.sh), against the
    # post-fix tree: same script, same files.txt, same base ref — only the checkout
    # differs. So "re-validate" is literally "run the gate again, after the fix."
    if ! "$PACK_DIR/scripts/docs-render-precheck.sh" \
            "$co" "$RUN_DIR/files.txt" "$REPO_FULL" "$base_ref" \
            > "$postfix_json" 2>/dev/null; then
        printf '{"status":"error","reason":"post-fix precheck script failed"}\n' > "$postfix_json"
    fi
    rm -rf "$tmpdir"

    postfix_status="$(jq -r '.status // "error"' "$postfix_json" 2>/dev/null || echo error)"
    verdict="$(docs_render_postfix_verdict "$postfix_status" "$strict")"
    _docs_revalidate_record "$orig_status" "$postfix_status" "$verdict"
    echo "[docs-render] PR #$PR_NUMBER: post-fix render status=$postfix_status -> $verdict" >&2
    if [[ "$verdict" == "proceed" ]]; then return 0; else return 1; fi
}

# ---- post-fix NO-OP guardrail (gm-xhc25, operator-blessed 2026-06-07) ----
#
# Once a docs-render fix RE-validates as OK, one question remains before merging:
# is anything left to merge? If the render-breaking edit was the contributor's
# ONLY change, repairing it empties the PR and the merge is a no-op. Per the
# operator we then CLOSE the PR with a kind note — we do NOT merge an empty diff,
# and we do NOT human-hold a no-op (human-hold is reserved for genuinely ambiguous
# cases). The pure verdict lives in scripts/docs-render-revalidate-lib.sh
# (docs_render_noop_verdict); these helpers feed and act on it.

# _docs_render_postfix_net_change -> echoes "empty" | "present" | "unknown"
#   The PR's current net contribution vs base, AFTER the fix-executor commit. Read
#   from the changed-file COUNT GitHub computes for the PR (head-vs-base — the same
#   set shown under "Files changed"); the re-validation checkout just confirmed
#   refs/pull/N/head == the fix commit, so this reflects the post-fix tree.
#     count == 0    -> empty   (merging would be a no-op)
#     count >  0    -> present (something substantive remains)
#     error/garbled -> unknown (the caller HOLDS — we never emit a false "empty",
#                      which would wrongly CLOSE a real contributor PR)
_docs_render_postfix_net_change() {
    local n
    n="$(gh pr view "$PR_NUMBER" -R "$REPO_FULL" --json files \
            --jq '.files | length' 2>/dev/null)" || { echo "unknown"; return; }
    case "$n" in
        0)           echo "empty" ;;
        ''|*[!0-9]*) echo "unknown" ;;
        *)           echo "present" ;;
    esac
}

# _docs_render_record_noop <net_change> <verdict>
#   Best-effort: stamp the no-op guardrail outcome onto review-decision.json and
#   drop a greppable docs-noop.json in the run dir. Never aborts.
_docs_render_record_noop() {
    local net="$1" verdict="$2" tmp="$RUN_DIR/review-decision.json.noop.tmp"
    if [[ -f "$RUN_DIR/review-decision.json" ]] \
       && jq --arg net "$net" --arg verdict "$verdict" \
             '.docs_render = ((.docs_render // {}) + {postfix_net_change: $net, noop_verdict: $verdict})' \
             "$RUN_DIR/review-decision.json" > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$RUN_DIR/review-decision.json"
    else
        rm -f "$tmp"
    fi
    jq -n --arg net "$net" --arg verdict "$verdict" \
          --arg guard "${GC_MPR_DOCS_RENDER_NOOP_GUARD:-close}" \
          '{postfix_net_change: $net, noop_verdict: $verdict, guard_mode: $guard}' \
          > "$RUN_DIR/docs-noop.json" 2>/dev/null || true
    return 0
}

# close_pr_as_docs_noop
#   Terminal action for a post-fix NO-OP: the docs-render fix repaired the render
#   but left no net change vs base. Close the PR with a genuinely kind,
#   appreciative note (GitHub-facing close mirrors publish-review.sh's
#   close-superseded arm) and record a terminal queue outcome so the order queue
#   stops re-picking this head (mirrors escalate_to_human_hold's bookkeeping). A
#   closed PR drops out of the open-PR queue, so its review-queue labels need no
#   cleanup. Best-effort throughout — a transient gh/mail failure must not abort
#   after we've decided.
close_pr_as_docs_noop() {
    local run_dir_abs pr_url base_ref body_file
    run_dir_abs="$(cd "$RUN_DIR" 2>/dev/null && pwd)"; [[ -z "$run_dir_abs" ]] && run_dir_abs="$RUN_DIR"
    pr_url="https://github.com/$REPO_FULL/pull/$PR_NUMBER"
    base_ref="$(jq -r '.baseRefName // empty' "$RUN_DIR/metadata.json" 2>/dev/null || true)"
    [[ -z "$base_ref" || "$base_ref" == "null" ]] && base_ref="the base branch"

    body_file="$RUN_DIR/docs-noop-close-comment.md"
    cat > "$body_file" <<EOF
Thank you for this contribution — it's genuinely appreciated. 🙏

While preparing to merge, the maintainer pipeline resolved a documentation
**render break** in this change (the Mintlify build / link check). After applying
that fix and re-validating, the diff against \`$base_ref\` came out **empty** — the
change that broke the render turned out to be the only net change here, so once it
was corrected there was nothing left to merge.

Rather than merge an empty change or leave this sitting in the review queue, I'm
closing it out. That takes nothing away from the effort or the intent — please
don't hesitate to reopen this or open a follow-up if there's more you'd like to
land. Thank you again for taking the time to contribute! 💛
EOF
    gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body-file "$body_file" >/dev/null 2>&1 || true
    gh pr close -R "$REPO_FULL" "$PR_NUMBER" \
        --comment "Closing: after the maintainer fixed the docs-render break, no net change remained against \`$base_ref\`. Thank you for the contribution — please reopen or follow up anytime!" \
        >/dev/null 2>&1 || true

    # Durable, machine-readable record that this PR closed WITHOUT merging and
    # has no successor (ga-hg59ct). A `needs-deploy` bead may be pointing at this
    # commit; without this the deployer finds a dead PR and cannot tell
    # "replaced by X" from "nothing left to deploy". Best-effort and strictly
    # AFTER the close — it must never gate it (design ga-f64kyv §2).
    post_close_disposition "$REPO_FULL" "$PR_NUMBER" \
        "$(pr_head_sha "$REPO_FULL" "$PR_NUMBER")" docs-noop

    # Terminal queue record. A non-"failed" status makes the order queue treat this
    # head as done (it won't re-pick until the head SHA changes).
    jq -n --arg reason "post-fix docs-render fix left an empty net diff (no-op); closed the PR with thanks (gm-xhc25)" \
          --arg run_dir "$run_dir_abs" \
          '{status: "closed_docs_noop", merged: false, mergeable: "", reason: $reason, run_dir: $run_dir}' \
          > "$RUN_DIR/publish-result.json"

    # Audit flag on the decision record. Category is left at synthesis's call — we
    # never rewrite it (gm-jqhba5).
    if [[ -f "$RUN_DIR/review-decision.json" ]]; then
        jq '. + {docs_noop_closed: true}' "$RUN_DIR/review-decision.json" \
            > "$RUN_DIR/review-decision.json.noopclose.tmp" 2>/dev/null \
            && mv -f "$RUN_DIR/review-decision.json.noopclose.tmp" "$RUN_DIR/review-decision.json" \
            || rm -f "$RUN_DIR/review-decision.json.noopclose.tmp"
    fi

    {
        echo
        echo "[run-pr] ======================================================"
        echo "[run-pr] DOCS NO-OP CLOSE: $REPO_FULL#$PR_NUMBER"
        echo "[run-pr]   the docs-render fix repaired the render but emptied the PR"
        echo "[run-pr]   (no net change vs $base_ref) — closed with a kind note."
        echo "[run-pr]   PR URL:  $pr_url"
        echo "[run-pr]   run dir: $run_dir_abs"
        echo "[run-pr] ======================================================"
        echo
    } >&2

    # One-line FYI to mayor — a clean terminal outcome, NOT a hold, so no
    # needs-human-review bead. Best-effort.
    gc mail send mayor "[mpr] docs no-op close $REPO_FULL#$PR_NUMBER" \
        "Docs-render fix emptied the PR (no net change vs $base_ref). Closed with an appreciative note rather than merging empty or holding. run-dir: $run_dir_abs. PR: $pr_url" \
        >/dev/null 2>&1 || true
}

# merge_after_fix_with_docs_revalidation
#   The post-fix MERGE seam: re-validate the docs render first (gm-eo3rj), then —
#   when a re-validation actually ran — apply the NO-OP guardrail (gm-xhc25) before
#   merging. Holds if the fix left the render broken; closes (kindly) if the fix
#   emptied the PR; otherwise merges. A near-no-op wrapper around
#   attempt_merge_with_ci_gate for non-docs fixes and clean docs (no re-validation
#   -> no no-op check -> straight to the merge).
merge_after_fix_with_docs_revalidation() {
    # gm-nua2l: a standing human-hold on our own PR blocks this terminal path too —
    # no merge AND no gm-xhc25 no-op auto-close — until operator/mayor clears it.
    if [[ "${GC_MPR_HOLD_BLOCKS_MERGE:-1}" == "1" ]]; then
        local _mb
        _mb="$(mpr_merge_block_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "${REPO_FULL%%/*}" "${REPO_FULL#*/}" "$PR_NUMBER")"
        if mpr_merge_block_active "$_mb"; then
            # gm-3yl88u: quote the FROZEN origin_reason/origin_code, not raw
            # .reason — a prior re-assertion here could already have overwritten
            # it with its own derived text (see hold-notice-lib.sh).
            local _mb_reason _mb_code _mb_msg _mb_sig
            _mb_reason="$(mpr_merge_block_origin_reason "$_mb")"
            _mb_code="$(mpr_merge_block_origin_code "$_mb")"
            # gm-3vt6bq: derive the signature the SAME way the origin hold did (its
            # code if it had one, else its raw reason) and pass it through
            # explicitly. Without this, a code-less origin (the common mechanical
            # case, e.g. "publish-retry: ...") would dedup on THIS call's own
            # freshly-wrapped _mb_msg instead — which differs from ci-gate-lib.sh's
            # differently-worded re-assertion text, so the two call sites would
            # each file their own duplicate hold.
            _mb_sig="${_mb_code:-$_mb_reason}"
            if [[ -n "$_mb_reason" ]]; then
                _mb_msg="Merge blocked: an unresolved human-hold stands on this PR (ours). Original cause: \"$_mb_reason\"${_mb_code:+ [$_mb_code]}. The post-fix docs-render path will not merge or auto-close it until cleared — gc maintainer-pr-review clear-hold --repo $REPO_FULL --pr $PR_NUMBER."
            else
                _mb_msg="Merge blocked: an unresolved human-hold stands on this PR (ours), but the merge-block marker has no recorded cause. The post-fix docs-render path will not merge or auto-close it until cleared — gc maintainer-pr-review clear-hold --repo $REPO_FULL --pr $PR_NUMBER."
            fi
            echo "[run-pr] gm-nua2l: $REPO_FULL#$PR_NUMBER held — skipping post-fix merge/no-op-close" >&2
            escalate_to_human_hold "$_mb_msg" "" "$_mb_code" "$_mb_sig"
            return 0
        fi
    fi
    # gm-5d2m3: an arch-significance hold also blocks this terminal path —
    # belt-and-suspenders (the action gate already exits before dispatch, so this
    # is reached only if that gate were bypassed). ANY author; NO kill-switch.
    local _ah
    _ah="$(mpr_arch_hold_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "${REPO_FULL%%/*}" "${REPO_FULL#*/}" "$PR_NUMBER")"
    if mpr_arch_hold_active "$_ah"; then
        # gm-3yl88u: quote the marker's real summary/metric_ids instead of
        # restating the hold's own existence as its justification.
        local _ah_summary _ah_metrics _ah_msg
        _ah_summary="$(mpr_arch_hold_summary "$_ah")"
        _ah_metrics="$(mpr_arch_hold_metric_ids "$_ah")"
        if [[ -n "$_ah_summary" ]]; then
            _ah_msg="Architectural-significance hold stands on this PR. Original cause: \"$_ah_summary\"${_ah_metrics:+ [$_ah_metrics]}. The post-fix path will not merge or auto-close it until cleared — gc maintainer-pr-review clear-hold --repo $REPO_FULL --pr $PR_NUMBER."
        else
            _ah_msg="Architectural-significance hold stands on this PR, but the marker has no recorded summary. The post-fix path will not merge or auto-close it until cleared — gc maintainer-pr-review clear-hold --repo $REPO_FULL --pr $PR_NUMBER."
        fi
        echo "[run-pr] gm-5d2m3: $REPO_FULL#$PR_NUMBER arch-held — skipping post-fix merge/no-op-close" >&2
        escalate_to_human_hold "$_ah_msg"
        return 0
    fi
    if ! revalidate_docs_render_after_fix; then
        local why
        why="$(jq -r '.reason // "post-fix docs render still fails"' "$RUN_DIR/docs-render-postfix.json" 2>/dev/null || echo "post-fix docs render still fails")"
        escalate_to_human_hold "Docs-render still failing after the maintainer fix (${why}). The applied fix did not repair the Mintlify render (or introduced new breakage); held for human review rather than merging broken docs — see docs-render-postfix.json in the run dir. (gm-eo3rj)"
        return 0
    fi

    # gm-xhc25 no-op guardrail — ONLY when a docs-render re-validation actually ran
    # (the "after fixing render/broken-link breaks and re-validating" case). The
    # render now passes; if repairing it left no net change vs base, merging would
    # be a no-op.
    local noop_guard="${GC_MPR_DOCS_RENDER_NOOP_GUARD:-close}"
    if [[ "${DOCS_REVALIDATION_RAN:-false}" == "true" && "$noop_guard" != "off" ]]; then
        local net verdict
        net="$(_docs_render_postfix_net_change)"
        verdict="$(docs_render_noop_verdict "$net" "$noop_guard")"
        _docs_render_record_noop "$net" "$verdict"
        echo "[docs-render] PR #$PR_NUMBER: post-fix net-change=$net, no-op guardrail ($noop_guard) -> $verdict" >&2
        case "$verdict" in
            close)
                close_pr_as_docs_noop
                return 0
                ;;
            hold)
                escalate_to_human_hold "Docs no-op guardrail: post-fix net-change check returned '${net}' (guard=$noop_guard). The docs-render fix re-validated, but held for human rather than auto-closing or merging an empty/unverifiable diff — see docs-noop.json. (gm-xhc25)"
                return 0
                ;;
            merge|*)
                : # substantive change survives — fall through to the CI-gated merge
                ;;
        esac
    fi

    attempt_merge_with_ci_gate
}

# ---------------- action dispatch ----------------
#
# The synthesis decision is authoritative for category. The orchestrator
# may downgrade auto-merge → fix-merge when mergeable=CONFLICTING (the
# apply_mergeable_category_guard above records this with
# orchestrator_overrode_synthesis=true). Anything else — including
# every "we tried and failed" path below — escalates to human-hold via
# escalate_to_human_hold rather than rewriting category to request-changes.
# request-changes ships ONLY when synthesis or deep-review explicitly
# picked it. See bead gm-jqhba5 and the principles comment above
# escalate_to_human_hold for the why.
#
# Merge-intent categories (auto-merge, and fix-merge/cherry-pick after a
# clean/concern verifier) route through attempt_merge_with_ci_gate instead of
# publish() directly — defined in scripts/ci-gate-lib.sh, sourced at the top
# of this file. See bead gm-t2v1ab / PR #2053 fixture for the rationale.

# gm-5d2m3: architectural-significance HARD-HOLD — the FIRST action gate, and
# UN-OVERRIDABLE by the review ensemble. A new CLI-or-route surface (per
# packs/arch-surfaces/), a standing arch-hold marker, or the
# needs-architectural-review label HOLDs the run for human architectural review
# REGARDLESS of synthesis's category. Placed before deps/CI/rebase so we never
# touch a held PR's branch (mirrors defer-human) and the hold precedes every other
# disposition. No kill-switch by design — it is governed only by which metrics are
# enabled in arch-surfaces.toml.
#
# THREE OUTCOMES since gm-3ktt7, so this MUST switch on the status rather than
# test it as a boolean: `if mpr_arch_significance_hold` would read the re-run
# status (2) as false and ship the PR on the degraded ensemble that asked for the
# re-run — the precise thing operator ruling gm-bs7lq forbids.
#
# `|| _arch_rc=$?` is LOAD-BEARING, not defensive style. This script runs under
# `set -euo pipefail` (line 20), and a BARE call here is an unprotected simple
# command: set -e kills the script the instant the gate returns non-zero, so
# line 2780 and the whole case block below never execute. Only outcome 0 (HELD)
# ever reached them. Since 729de2d6f every PROCEED (1) aborted run-pr with
# exit 1 AFTER the full ensemble had already been paid for, and every RE-RUN (2)
# exited 2 instead of the intended EX_UNAVAILABLE(69) with its explanatory line
# unprinted. The queue then booked each one as a failed attempt and dead-lettered
# the PR after five. Confirmed on gastownhall/gascity #3906, #4682 (both rc=1)
# and #4383 (rc=2, stderr ending at the gate's own message with run-pr's
# EX_UNAVAILABLE line absent — the tell). Placing the call in an `||` list puts
# it in a context where set -e is suppressed, which is what lets the case run.
mpr_arch_significance_hold || _arch_rc=$?
_arch_rc="${_arch_rc:-0}"
case "$_arch_rc" in
    0)  # HELD. The gate wrote the marker, escalated, and recorded provenance.
        echo "$RUN_DIR"
        exit 0
        ;;
    2)  # RE-RUN REQUIRED. A high-scrutiny surface was touched and the ensemble is
        # not fit to judge it (degraded, or no critical_path_change recorded).
        # gm-bs7lq: "a degraded ensemble is grounds to re-run, not to ship."
        #
        # Abandon the run with EX_UNAVAILABLE (69) — a required service, the
        # ensemble, was unavailable. Any non-zero status makes order-review-queue
        # record a failed attempt, so this re-runs under the existing exponential
        # backoff (1h, 2h, 4h, …) and dead-letters to mayor after
        # MPR_QUEUE_MAX_FAIL_ATTEMPTS. That bound is the whole reason this is a
        # failure and not exit 75: 75 means "re-pick next tick, no failure
        # recorded", which against a capped model is an unbounded hammer.
        #
        # Nothing is published and no marker is written: the PR is NOT held, it is
        # simply not decided yet.
        # The gate already logged the specific reason to stderr; this line records
        # what run-pr is doing about it.
        echo "[run-pr] gm-bs7lq: ${REPO_FULL}#${PR_NUMBER} — abandoning this run with EX_UNAVAILABLE(69) so the queue re-runs the review under backoff. NOT held (no marker, nothing posted) and NOT shipped. Dead-letters to mayor after ${MPR_QUEUE_MAX_FAIL_ATTEMPTS:-5} attempts if the ensemble stays unusable." >&2
        exit 69
        ;;
esac

if [[ "$DEPS_DEFERRED" == "true" ]]; then
    echo "[deps] PR #$PR_NUMBER deferred (unresolved deps); not publishing this run. A future run-pr after deps land will retry." >&2
    echo "$RUN_DIR"
    exit 0
fi

# gm-5r46go: a CodeQL open-alert veto is a HUMAN-HOLD, not a silent
# request-changes flip. review-pr now records codeql.veto_applied but no
# longer rewrites the category; honor the same no-silent-override principle
# (gm-jqhba5) as every other "we won't merge but synthesis didn't say
# request-changes" path: hold for human review, preserving synthesis's call.
if [[ "$(jq -r '.codeql.veto_applied // false' "$RUN_DIR/review-decision.json" 2>/dev/null)" == "true" ]]; then
    # gm-tiyk5y: the veto we are about to escalate may have been decided by a
    # rule that no longer exists. The gm-cyzfs3 salvage path adopts a COMPLETED
    # run from an earlier invocation, and its guards are all about identity —
    # right repo, right PR, right head — so they prove the run describes THIS
    # DIFF and nothing more. A verdict is a function of the diff AND the policy,
    # and only the diff half is checked there. On gastownhall/gascity#5384 that
    # gap escalated an Aug-18 repo-wide veto over four `note` go.mod advisories
    # the PR never touched, one day after the scope rule (ga-nlpq9q) had already
    # eliminated exactly that hold.
    #
    # A run THIS invocation produced was judged by the code running right now,
    # so it cannot be policy-stale and skips the check outright — the recompute
    # costs API calls, and this seam is on the path of every vetoed run.
    if [[ "$RUN_DIR_ADOPTED" != "true" ]] \
        || mpr_adopted_veto_still_stands "$RUN_DIR" "$REPO_FULL" "$PR_NUMBER"; then
        codeql_veto_reason="$(jq -r '.codeql.veto_reason // "open code-scanning alerts on the merge ref"' "$RUN_DIR/review-decision.json" 2>/dev/null)"
        escalate_to_human_hold "CodeQL veto: ${codeql_veto_reason}. Synthesis category preserved; held for human review rather than auto-merging past open code-scanning alerts (see codeql-alerts.json in the run dir)."
        echo "$RUN_DIR"
        exit 0
    fi
fi

# gm-mk95b: a docs-render veto (the PR introduces net-new Mintlify render
# breakage — a broken link / invalid build the diff caused, pre-existing
# baseline excluded) is a HUMAN-HOLD, mirroring the CodeQL veto above and the
# same no-silent-override principle (gm-jqhba5). review-pr records
# docs_render.veto_applied without rewriting the category; we hold the run,
# preserving synthesis's call, rather than merging docs that fail to render.
# Under the LIVE DEFAULT veto scope (auto-merge-only, operator-blessed 2026-06-07,
# gm-xhc25) this pre-action veto fires only for auto-merge; a broken-render
# fix-merge/cherry-pick is NOT vetoed here — it flows to the fix executor and is
# re-validated post-fix by merge_after_fix_with_docs_revalidation below, which
# holds only if the fix didn't repair the render (and closes the PR kindly if the
# fix emptied it, gm-xhc25). The merge-classes ROLLBACK scope
# (GC_MPR_DOCS_RENDER_VETO_SCOPE=merge-classes) restores the pre-hold-everything
# posture: the veto then fires for EVERY broken-render merge class right here.
# Null-safe: absent `.docs_render` (older run dirs, non-docs PRs, gate disabled,
# or short-circuit decisions like defer-human) reads false and is a no-op.
if [[ "$(jq -r '.docs_render.veto_applied // false' "$RUN_DIR/review-decision.json" 2>/dev/null)" == "true" ]]; then
    docs_render_veto_reason="$(jq -r '.docs_render.veto_reason // "net-new Mintlify render breakage on the PR-head docs tree"' "$RUN_DIR/review-decision.json" 2>/dev/null)"
    escalate_to_human_hold "Docs-render veto: ${docs_render_veto_reason}. Synthesis category preserved; held for human review rather than merging docs that fail to render (see docs-render.json in the run dir)."
    echo "$RUN_DIR"
    exit 0
fi

# gm-btjtj4: interim fail-closed guard for gm-moc1cj. A stack-sourced verdict
# (stack_sub_verdict==true) never runs review-pr.sh's own CodeQL/docs-render
# veto guards above — the intake-only short-circuit every stack member takes
# exits long before either one — so `.codeql`/`.docs_render` are simply
# ABSENT on a stack member's review-decision.json, not genuinely-evaluated
# `false`. The two consults above can't tell the difference; this can (a
# `!= null` presence check, see scripts/stack-veto-guard-lib.sh). Holds
# rather than risking an auto-merge past a gate that never ran. This guard
# stops firing on its own, with no code change needed, once gm-moc1cj's full
# fix lands and starts writing genuine evaluated fields — it is meant to
# stay in place permanently after that, as defense-in-depth.
if mpr_stack_veto_unevaluated_hold "$RUN_DIR"; then
    escalate_to_human_hold "gm-moc1cj: stack-sourced verdict never evaluated the CodeQL/docs-render post-synthesis veto — holding rather than risking an auto-merge past an unevaluated gate (see codeql-alerts.json / docs-render.json in the run dir)."
    echo "$RUN_DIR"
    exit 0
fi

# gm-rah973: ambiguous-intent escalation. If review-pr flagged this PR as a
# genuine disposition judgement call (scope/intent mismatch, an ensemble
# ship/hold straddle, or corroborated low confidence), do NOT force it into a
# 5-class verdict — hold the run and escalate to mayor for an operator
# discussion, mirroring the CodeQL-veto path above and every other "we won't
# act but synthesis didn't say request-changes" path. Placed AFTER the
# deps-deferred and CodeQL gates: deps must settle first, and an open-alert
# veto is the more urgent hold. Null-safe — absent `.ambiguity` (older run
# dirs, or GC_MPR_AMBIGUITY_ENABLE=0) reads false and is a no-op.
if [[ "$(jq -r '.ambiguity.escalate // false' "$RUN_DIR/review-decision.json" 2>/dev/null)" == "true" ]]; then
    escalate_ambiguous_to_mayor
    echo "$RUN_DIR"
    exit 0
fi

# gm-a73w: out-of-diff yield (defer-human). review-pr yielded this PR PRE-ensemble
# on an unresolved out-of-diff fact (a non-bot CHANGES_REQUESTED) and emitted a
# terminal category=defer-human decision. Hold + escalate to mayor through the
# SAME shared seam as the ambiguity gate above (escalate_deferred_to_mayor ->
# mpr_escalate_to_mayor), then stop. Sits here, alongside the other pre-action
# holds and BEFORE maybe_rebase_on_conflict, precisely so we never touch the
# contributor's branch on a PR we are yielding to a human. Null-safe: a normal
# decision has category != defer-human and is a no-op.
if [[ "$CATEGORY" == "defer-human" ]]; then
    escalate_deferred_to_mayor
    echo "$RUN_DIR"
    exit 0
fi

# gm-vs5r954: if the PR is CONFLICTING, TRY a trivial rebase before any
# downgrade/hold. Runs before apply_mergeable_category_guard so a successful
# rebase prevents the unnecessary auto-merge→fix-merge downgrade. On a real
# conflict it routes to an investigator and falls through to the existing
# CONFLICTING handling.
maybe_rebase_on_conflict

apply_mergeable_category_guard

# gm-h1g5y FIX #2: reconcile an ADDRESSED stale human CHANGES_REQUESTED. Fires
# ONLY for an approve-class verdict that carries a recorded stale CR (the author
# pushed since a human's CHANGES_REQUESTED, so it no longer hard-yields — but the
# red ✗ lingers). The script per-concern-verifies that the reviewer's specific ask
# is met, then acts by mode: default `surface` mails mayor and writes NOTHING to
# the PR (over-reach-safe); `acknowledge`/`dismiss` are opt-in knobs gated behind
# the operator nod. The mode governs ONLY any PR-side action; the merge-flow
# decision is the FAIL-CLOSED 3-way gate below (gm-cc3js): proceed / drop / hold.
# No-op only when there is no stale CR or the gate is off.
reconcile_stale_cr() {
    local mode="${GC_MPR_STALE_CR_RECONCILE:-surface}"
    [[ "$mode" == "off" ]] && return 0
    local stale_n
    stale_n="$(jq -r '(.out_of_diff.stale_reviews // []) | length' "$RUN_DIR/review-decision.json" 2>/dev/null || echo 0)"
    [[ "$stale_n" =~ ^[0-9]+$ ]] || stale_n=0
    [[ "$stale_n" -gt 0 ]] || return 0
    echo "[run-pr] stale-CR reconcile: $stale_n stale human CHANGES_REQUESTED on an approve-class verdict — invoking (mode=$mode)" >&2
    bash "$PACK_DIR/scripts/stale-cr-reconcile.sh" "$RUN_DIR" || true

    # FAIL-CLOSED 3-way gate (gm-cc3js, operator 2026-06-08). Read the reconcile's
    # decision and ACT on it; an absent/unreadable result fails CLOSED (hold).
    #   proceed -> continue to the merge dispatch below (every stale CR verified addressed).
    #   drop    -> a CR is unresolved AND mpr never engaged this PR: back off, the human
    #              reviewer owns it. Record a terminal-on-head result; no merge, no human-hold.
    #   hold    -> a CR is unresolved AND mpr is already part of the review: escalate to a human.
    # drop/hold EXIT here, before the merge dispatch.
    local stale_cr_outcome
    stale_cr_outcome="$(jq -r '.gate_outcome // "hold"' "$RUN_DIR/stale-cr-reconcile.json" 2>/dev/null || echo "hold")"
    case "$stale_cr_outcome" in
        proceed)
            return 0
            ;;
        drop)
            echo "[run-pr] stale-CR gate=DROP: unresolved reviewer CHANGES_REQUESTED and mpr never engaged this PR; backing off (the human reviewer owns it). No merge, no human-hold." >&2
            jq -n --arg reason "stale-CR: reviewer CHANGES_REQUESTED not verified addressed; mpr never engaged this PR; deferring to the human reviewer (gm-cc3js fail-closed: drop)" \
                  --arg run_dir "$RUN_DIR" \
                  '{status:"deferred-to-reviewer", merged:false, mergeable:"", reason:$reason, run_dir:$run_dir}' \
                  > "$RUN_DIR/publish-result.json" 2>/dev/null || true
            exit 0
            ;;
        hold|*)
            echo "[run-pr] stale-CR gate=HOLD: cannot verify reviewer CHANGES_REQUESTED is addressed and mpr is part of this review; escalating to a human." >&2
            escalate_to_human_hold "stale-CR: cannot verify the reviewer's CHANGES_REQUESTED is addressed and mpr is already part of this review; holding for a human (gm-cc3js fail-closed)"
            exit 0
            ;;
    esac
}
case "$CATEGORY" in
    auto-merge|fix-merge|cherry-pick) reconcile_stale_cr ;;
esac

publish() {
    local extra_args=()
    if [[ "$NO_MERGE" == "true" ]]; then
        extra_args+=("--no-merge")
    fi
    if [[ "$CATEGORY" == "close-superseded" && -n "$SUPERSEDED_BY" ]]; then
        extra_args+=("--superseded-by" "$SUPERSEDED_BY")
    fi
    gc maintainer-pr-review publish-review --run-dir "$RUN_DIR" --category "$CATEGORY" "${extra_args[@]}"
}

# ---------------- gate-STATE fix loop (gm-3fx1b2, Phase A) ----------------
#
# Opt-in via GC_MPR_GATE_STATE_LOOP=1. When OFF (default) the dispatch below is
# byte-for-byte the historical executor → verifier → deep-review ladder. When
# ON, fix-merge/cherry-pick routes through run_gate_state_loop instead: a
# deterministic loop that discovers the repo's OWN gates, runs the COMPLETE set
# locally, feeds every failure back to the executor, and loops until green OR a
# SPECIFIC named blocker — escalating with a TYPED reason, never "failed N times".
#
# Persistence lives HERE (the loop, gate discovery/run, stop conditions — all
# testable). Root-cause JUDGEMENT lives in the prompt (fix-executor-prompt.txt +
# fix-executor-gate-addendum.txt). The delicate explicit-lease force-push and the
# contributor-authorship rules are preserved verbatim from run_fix_executor (and
# guarded by the same static tests). This path duplicates the clone/push
# primitives rather than refactoring the live run_fix_executor, so the OFF path
# carries zero regression risk; the duplication collapses when the operator
# promotes Phase A to default and the old ladder is removed (follow-up bead).
#
# Module state set by gsl_prepare_clone and read by the other gsl_* helpers.
GSL_CLONE=""; GSL_HEAD_REF=""; GSL_BASE_REF=""; GSL_FETCHED_SHA=""
GSL_PUSH_TARGET=""; GSL_COMMITTED="false"; GSL_OVERSIZED="0"

# Clone + checkout the PR branch into a PERSISTENT working dir (unlike
# run_fix_executor's throwaway subshell clone), set contributor authorship, and
# merge the base in so the executor resolves conflicts in context. Mirrors the
# top of run_fix_executor — see there for the gm-b2hf31 authorship rationale.
gsl_prepare_clone() {
    local stderr_file="$RUN_DIR/fix-executor.stderr.txt"
    GSL_HEAD_REF="$(jq -r '.headRefName' "$RUN_DIR/metadata.json")"
    GSL_BASE_REF="$(jq -r '.baseRefName' "$RUN_DIR/metadata.json")"
    GSL_CLONE="$(mktemp -d "${TMPDIR:-/tmp}/gc-maintainer-gateloop.${PR_NUMBER}.XXXXXX")"
    if ! GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
         git clone --filter=blob:none "https://github.com/$REPO_FULL.git" "$GSL_CLONE" >"$stderr_file" 2>&1; then
        echo "gate-loop: clone failed" >>"$stderr_file"
        return 1
    fi
    local rc=0
    ( cd "$GSL_CLONE" && gh pr checkout -R "$REPO_FULL" "$PR_NUMBER" >>"$stderr_file" 2>&1 ) || rc=$?
    [[ $rc -eq 0 ]] || { echo "gate-loop: gh pr checkout failed" >>"$stderr_file"; return 1; }

    local current_branch
    current_branch="$(git -C "$GSL_CLONE" branch --show-current)"
    GSL_PUSH_TARGET="$(git -C "$GSL_CLONE" config --get "branch.$current_branch.remote" || true)"
    [[ -n "$GSL_PUSH_TARGET" ]] || GSL_PUSH_TARGET="origin"
    # Lease baseline = the contributor tip AS FETCHED (before any history rewrite
    # below). Anchors the explicit-lease push (see gsl_push / gm-rsgz4v).
    GSL_FETCHED_SHA="$(git -C "$GSL_CLONE" rev-parse HEAD)"

    # Author commits AS the contributor (gm-b2hf31): keeps the squash single-author.
    local cn ce
    cn="$(git -C "$GSL_CLONE" log -1 --format='%an' HEAD 2>/dev/null || true)"
    ce="$(git -C "$GSL_CLONE" log -1 --format='%ae' HEAD 2>/dev/null || true)"
    export GIT_AUTHOR_NAME="${cn:-${AUTHOR_LOGIN:-contributor}}"
    export GIT_AUTHOR_EMAIL="${ce:-$AUTHOR_EMAIL}"

    git -C "$GSL_CLONE" fetch origin "$GSL_BASE_REF" >>"$stderr_file" 2>&1 || true
    if ! git -C "$GSL_CLONE" merge --no-edit "origin/$GSL_BASE_REF" >>"$stderr_file" 2>&1; then
        git -C "$GSL_CLONE" diff --name-only --diff-filter=U > "$RUN_DIR/merge-conflict-files.txt" 2>/dev/null || true
        # Leave conflict markers for the executor to resolve in-context.
    fi
    return 0
}

# Build the executor input for one pass: base prompt + gate addendum + context +
# (when red) the COMPLETE local fail set. fail_set_file empty => no gate section.
gsl_build_prompt() {
    local fail_set_file="${1:-}" out="$2"
    local plan_file="$RUN_DIR/fix-plan.md" review_summary="$RUN_DIR/review-summary.md"
    {
        cat "$PACK_DIR/scripts/fix-executor-prompt.txt"
        cat "$PACK_DIR/scripts/fix-executor-gate-addendum.txt"
        echo
        echo "REPO: $REPO_FULL"
        echo "PR: #$PR_NUMBER"
        echo "AUTHOR: ${AUTHOR_LOGIN:-unknown} <${AUTHOR_EMAIL}>"
        echo "BASE BRANCH: $GSL_BASE_REF"
        echo "HEAD BRANCH: $GSL_HEAD_REF"
        echo
        echo "FIX PLAN"; echo; cat "$plan_file"
        echo
        echo "REVIEW SUMMARY"; echo; cat "$review_summary"
        if [[ -n "$fail_set_file" && -s "$fail_set_file" ]]; then
            echo
            echo "LOCAL GATE FAILURES (the COMPLETE current failing set — fix every item at root)"
            echo '```'
            cat "$fail_set_file"
            echo '```'
        fi
        echo
        echo "ORIGINAL DIFF"
        echo '```diff'
        cat "$RUN_DIR/diff.patch"
        echo '```'
    } > "$out"
}

# gsl_run_executor FAIL_SET_FILE
#   Thin retry wrapper (gm-o1h8jv, mirroring gm-x6r19t's run_fix_executor) around
#   gsl_run_once, the function's entire pre-existing body (renamed, otherwise
#   untouched below). MUST keep this exact name/signature -- run_gate_state_loop
#   and gsl_no_gates_fallback both call it unchanged.
#
#   Retries exactly once, and ONLY when gsl_run_once died at the model call
#   itself (status "model_failed" in the small per-call status file below).
#   Unlike run_fix_executor there is no clone-failed equivalent to retry here:
#   gsl_prepare_clone runs once, up-front, outside this function entirely (a
#   PERSISTENT clone across the whole gate-state loop, not a per-attempt
#   throwaway) -- its own failure is a separate concern the caller already
#   escalates on its own. A model-call death happens strictly BEFORE any
#   git-mutating step below it (no commit, no push), so a retry can never
#   double-commit or double-push. Every other return-1 site in gsl_run_once
#   (unresolved conflict markers, either mpr_unstage_* guard refusal, the
#   orchestrator's own commit failing) is a real outcome a bare retry cannot
#   fix, and is deliberately left un-retried -- exactly as run_fix_executor
#   leaves commit_failed/push_failed un-retried.
gsl_run_executor() {
    local fail_set_file="${1:-}"
    local _gsl_attempt _gsl_rc _gsl_status
    for _gsl_attempt in 1 2; do
        gsl_run_once "$fail_set_file" "$_gsl_attempt"
        _gsl_rc=$?
        [[ "$_gsl_rc" -eq 0 ]] && return 0
        _gsl_status="$(jq -r '.status // ""' "$RUN_DIR/gsl-executor.json" 2>/dev/null)"
        if [[ "$_gsl_attempt" -eq 1 && "$_gsl_status" == "model_failed" ]]; then
            echo "[gate-loop] attempt 1 died (model_failed) -- retrying once before escalating (gm-o1h8jv)" >&2
            continue
        fi
        return "$_gsl_rc"
    done
}

# Run the executor model once against the clone. Sets GSL_COMMITTED; on an
# oversized prompt sets GSL_OVERSIZED=1 and returns 0 (caller checks the flag).
# Returns non-zero only on a model error / left-unresolved conflicts.
gsl_run_once() {
    local fail_set_file="${1:-}"
    local gsl_attempt="${2:-1}"
    local prompt_file="$RUN_DIR/fix-executor-input.md"
    local report_file="$RUN_DIR/fix-executor-output.md"
    local stderr_file="$RUN_DIR/fix-executor.stderr.txt"
    GSL_OVERSIZED="0"; GSL_COMMITTED="false"

    gsl_build_prompt "$fail_set_file" "$prompt_file"

    local sz max
    sz="$(wc -c < "$prompt_file" 2>/dev/null || echo 0)"
    max="${GC_MPR_GATE_MAX_PROMPT_BYTES:-1500000}"
    if (( sz > max )); then
        GSL_OVERSIZED="1"
        return 0
    fi

    local head_pre
    head_pre="$(git -C "$GSL_CLONE" rev-parse HEAD 2>/dev/null || echo none)"

    # mpr_timeout_reap (gate-discovery-lib.sh): keeps --foreground so an
    # order-level kill still reaches this call (gm-l8u7vy -- see
    # mpr_fx_run_once's copy of this comment for the full rationale), and
    # additionally tag-reaps any grandchild that survives timeout's own
    # internal expiry (gm-m55h8u). This is the gate-state-loop path's own
    # copy of the same call.
    #
    # Run UNNEGATED and capture $? immediately (gm-o1h8jv: same bash
    # if-negated-subshell pitfall gm-x6r19t fixed on the run_fix_executor
    # side -- `if ! ( CMD ); then` collapses CMD's real exit code to a bare
    # 0/1 inside the then-branch, so mpr_timeout_reap's 124/signal/model-exit
    # value never reached the death marker before this fix). No relay file
    # needed here (unlike mpr_fx_run_once's model-exit-code trick): this
    # subshell exists only for the `cd`, with no enclosing exit-N dispatch
    # layer above it, so model_rc below already IS the real code.
    local model_rc
    ( cd "$GSL_CLONE" && mpr_timeout_reap "$FIX_EXECUTOR_TIMEOUT" "" -- \
            env CLAUDE_FALLBACK_MODE="${CLAUDE_FALLBACK_MODE:-local}" \
                GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
            claude-fallback --dangerously-skip-permissions -p --output-format text \
                --model "$CLAUDE_MODEL" \
            <"$prompt_file" >"$report_file" 2>>"$stderr_file" )
    model_rc=$?
    if [[ "$model_rc" -ne 0 ]]; then
        # gm-o1h8jv: status file drives gsl_run_executor's retry decision;
        # mpr_fx_record_death (gm-x6r19t) writes the same persistent
        # cross-invocation forensic marker the run_fix_executor path uses,
        # so a hold that survives the retry gets the same infra-failure
        # diagnostics via mpr_fx_infra_hold_reason at the caller.
        jq -n --arg status "model_failed" '{status:$status}' > "$RUN_DIR/gsl-executor.json"
        mpr_fx_record_death "$gsl_attempt" "model_call" "model_failed" "$model_rc" "$stderr_file"
        # gm-m55h8u: model-call death -- quarantine AFTER the death is
        # recorded, not before, so a late-writing orphan mpr_timeout_reap
        # failed to catch can't corrupt what a human or the next gate-loop
        # iteration reads at the canonical path. NOT applied to the
        # unresolved-conflict-markers return below -- that's a converged
        # model call with a valid report, not a death.
        mpr_fx_quarantine_dead_report "$RUN_DIR" "model_call" "$gsl_attempt"
        return 1
    fi

    # Unresolved conflict markers left behind → this pass did not converge.
    if git -C "$GSL_CLONE" diff --name-only --diff-filter=U | grep -q .; then
        return 1
    fi

    local head_post
    head_post="$(git -C "$GSL_CLONE" rev-parse HEAD 2>/dev/null || echo none)"
    if [[ "$head_post" != "$head_pre" ]]; then
        # Model committed (contributor-authored via GIT_AUTHOR_* above).
        echo "$head_post" > "$RUN_DIR/fix-executor-commit.sha"
        GSL_COMMITTED="true"
        return 0
    fi

    # Model left changes unstaged → orchestrator stages + commits (no
    # Co-Authored-By: GIT_AUTHOR_* already makes it contributor-authored).
    # gm-g218c: this redirect used to be `>/dev/null 2>&1`, which discarded git's
    # own "adding embedded git repository" warning — the only signal git emits
    # when `git add -A` swallows a nested repo. Keep it in the run's stderr file.
    ( cd "$GSL_CLONE" && git add -A ) >>"$stderr_file" 2>&1 || true
    # Same guard as run_fix_executor's Path B, and for the same reason: gsl_push
    # force-pushes this commit to the contributor's PR branch under their name.
    # A refusal here means the pass did not converge (return 1), never a commit.
    mpr_unstage_nested_repos "$GSL_CLONE" || return 1
    # gm-hio4x2: and the executor's own .claude/** config, same posture. This
    # loop re-enters, so the guard must be idempotent — it is: a second pass
    # re-stages the same mutation and this drops it again.
    mpr_unstage_agent_config "$GSL_CLONE" || return 1
    if ( cd "$GSL_CLONE" && ! git diff --cached --quiet ); then
        if ! ( cd "$GSL_CLONE" && git commit -m "chore(review): maintainer-applied fix for PR #$PR_NUMBER" ) >>"$stderr_file" 2>&1; then
            return 1
        fi
        echo "$(git -C "$GSL_CLONE" rev-parse HEAD)" > "$RUN_DIR/fix-executor-commit.sha"
        GSL_COMMITTED="true"
        return 0
    fi

    # Nothing committed, nothing staged: a no-op pass (model verified, or emitted
    # a BLOCKER, or did nothing). Record the existing tip; caller decides.
    echo "$head_post" > "$RUN_DIR/fix-executor-commit.sha"
    GSL_COMMITTED="false"
    return 0
}

# Run the discovered gates on the clone into <out_dir>. Returns run_gates_locally's
# code (0 iff nothing failed). Thin wrapper so the loop test can stub it.
gsl_run_gates() {
    run_gates_locally "$GSL_CLONE" "$1"
}

# Explicit-lease force-push of the clone's HEAD to the contributor branch. Same
# push shape as run_fix_executor (guarded by tests/test-ci-gate-style static
# checks): never a plain push, never a bare lease, never --force.
gsl_push() {
    local head_ref="$GSL_HEAD_REF" fetched_head_sha="$GSL_FETCHED_SHA" push_target="$GSL_PUSH_TARGET"
    local stderr_file="$RUN_DIR/fix-executor.stderr.txt"
    if ( cd "$GSL_CLONE" && git push --force-with-lease="$head_ref:$fetched_head_sha" "$push_target" "HEAD:$head_ref" ) >>"$stderr_file" 2>&1; then
        return 0
    fi
    return 1
}

# Qwen+Codex sanity verifier (reused unchanged). Echoes clean|concern|block.
gsl_verify() { run_verifier; }

# First `BLOCKER: <one-line>` the executor emitted (rule 4 of the gate addendum),
# stripped of the prefix. Empty if none.
gsl_blocker_line() {
    local report="$RUN_DIR/fix-executor-output.md"
    [[ -f "$report" ]] || return 0
    grep -aiE '^[[:space:]]*BLOCKER:' "$report" 2>/dev/null \
        | head -n1 \
        | sed -E 's/^[[:space:]]*[Bb][Ll][Oo][Cc][Kk][Ee][Rr]:[[:space:]]*//' || true
}

# File a follow-up bead for each `FOLLOWUP:` note the executor surfaced (rule 5).
# Best-effort; never aborts the run.
gsl_file_followups() {
    local report="$RUN_DIR/fix-executor-output.md"
    [[ -f "$report" ]] || return 0
    local line followup_id
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        followup_id=$(bd create --priority=2 --type=task --label=needs-mayor --label=mpr-gate-followup \
            --title "mpr gate-loop followup ($REPO_FULL#$PR_NUMBER): ${line:0:80}" \
            --description "Surfaced by the gate-state fix executor while fixing $REPO_FULL#$PR_NUMBER (gm-3fx1b2). Systemic gap, NOT folded into the PR per addendum rule 5:

$line

Run dir: $RUN_DIR" --json 2>/dev/null | jq -r '.id // empty' 2>/dev/null)
        [[ -n "$followup_id" ]] || continue
        # needs-triage would strand this: the triager's charter forbids routing a
        # first-party bead (no gh.* fields), so it would sit on its hook forever,
        # unfiled (gm-jdyfbh). These are unowned systemic gaps -- route to the
        # mayor the fleet's normal way: hand-stamp plus mail, since nothing slings
        # to mayor.
        bd update "$followup_id" --set-metadata gc.routed_to=mayor >/dev/null 2>&1 || true
        gc mail send mayor "[mpr] gate-loop followup filed: $followup_id ($REPO_FULL#$PR_NUMBER)" \
            "$line" >/dev/null 2>&1 || true
    done < <(grep -aiE '^[[:space:]]*FOLLOWUP:' "$report" 2>/dev/null \
        | sed -E 's/^[[:space:]]*[Ff][Oo][Ll][Ll][Oo][Ww][Uu][Pp]:[[:space:]]*//' || true)
}

# Terminal handler when no local gates are runnable: fall back to a single-pass
# executor + verifier judgement (the historical model), LOUDLY logged — we do
# NOT silently treat "no gates" as "green" (mayor gm-wisp-pxfrmn no-silent-caps).
gsl_no_gates_fallback() {
    _gate_log "no runnable local gates for $REPO_FULL#$PR_NUMBER — falling back to single-pass executor + verifier judgement (gate-state persistence needs gates to drive it)"
    if ! gsl_run_executor ""; then
        escalate_to_human_hold \
            "$(mpr_fx_infra_hold_reason "gate-loop(no-gates): fix-executor model call failed (see fix-executor.stderr.txt)")"
        return
    fi
    if [[ "$GSL_OVERSIZED" == "1" ]]; then
        escalate_to_human_hold "oversized-input: executor prompt exceeded the size cap before any gate run; not feeding a giant prompt blind"
        return
    fi
    gsl_file_followups
    local blocker; blocker="$(gsl_blocker_line)"
    if [[ -n "$blocker" ]]; then escalate_to_human_hold "named-blocker: $blocker"; return; fi
    if [[ "$GSL_COMMITTED" == "true" ]] && ! gsl_push; then
        escalate_to_human_hold "push_failed: no-gates fallback reached a fix but the explicit-lease push was rejected (plumbing; see fix-executor.stderr.txt)"
        return
    fi
    local verdict; verdict="$(gsl_verify)"
    case "$verdict" in
        clean|concern) attempt_merge_with_ci_gate ;;
        *) escalate_to_human_hold "verifier-blocked(no-gates): verifier flagged a concern and there are no local gates to adjudicate it" ;;
    esac
}

# The loop. Stop conditions are all TYPED holds (named-blocker / stalled /
# gate-cap-hit / push_failed / oversized-input / verifier-blocked-*), never an
# attempt count. Backstop cap is a runaway guard, NOT the escalation signal.
run_gate_state_loop() {
    trap '[[ -n "${GSL_CLONE:-}" ]] && rm -rf "$GSL_CLONE"' RETURN

    if ! gsl_prepare_clone; then
        escalate_to_human_hold "gate-loop: could not prepare checkout for $REPO_FULL#$PR_NUMBER (clone/checkout failed; see fix-executor.stderr.txt)"
        return
    fi

    local cap iter=0 prev_fail_set="" fail_set runnable green
    cap="${GC_MPR_GATE_LOOP_CAP:-6}"

    while (( iter < cap )); do
        iter=$((iter + 1))
        local gdir="$RUN_DIR/gates/iter-$iter"
        green=0
        gsl_run_gates "$gdir" >/dev/null 2>&1 && green=1
        runnable="$(jq -r '.runnable' "$gdir/gate-summary.json" 2>/dev/null || echo false)"
        fail_set="$(jq -r '.fail_set | sort | join(",")' "$gdir/gate-summary.json" 2>/dev/null || echo "")"

        # No runnable gates at all → can't drive a gate-state loop; fall back once.
        if [[ "$runnable" != "true" ]]; then
            gsl_no_gates_fallback
            return
        fi

        if (( green == 1 )); then
            # Verify-before-push: re-run the full gate set once more (req5).
            local vdir="$RUN_DIR/gates/verify-before-push-$iter"
            if gsl_run_gates "$vdir" >/dev/null 2>&1; then
                if ! gsl_push; then
                    escalate_to_human_hold "push_failed: gate-loop reached green locally but the explicit-lease push was rejected (plumbing, not fix quality; see fix-executor.stderr.txt)"
                    return
                fi
                local verdict; verdict="$(gsl_verify)"
                case "$verdict" in
                    clean|concern) attempt_merge_with_ci_gate ;;
                    *) escalate_to_human_hold "verifier-blocked-after-green-gates: local gates pass but the qwen+codex sanity verifier flagged a semantic concern the gates did not catch" ;;
                esac
                return
            fi
            # Confirm run flaked back to red — distrust the green; treat the
            # confirm fail set as current and fall through to the red path.
            fail_set="$(jq -r '.fail_set | sort | join(",")' "$vdir/gate-summary.json" 2>/dev/null || echo "")"
            green=0
        fi

        # Red. Stall check BEFORE spending another executor call: same fail set as
        # the set the previous pass was handed = no progress.
        if [[ -n "$prev_fail_set" && "$fail_set" == "$prev_fail_set" ]]; then
            local top="${fail_set%%,*}"
            escalate_to_human_hold "stalled: gate '$top' still failing unchanged after a fix pass (fail set: ${fail_set:-none})"
            return
        fi

        # Hand the COMPLETE fail set to the executor.
        if ! gsl_run_executor "$gdir/fail-set.txt"; then
            escalate_to_human_hold \
                "$(mpr_fx_infra_hold_reason "gate-loop: fix-executor model call failed at iteration $iter (see fix-executor.stderr.txt)")"
            return
        fi
        if [[ "$GSL_OVERSIZED" == "1" ]]; then
            escalate_to_human_hold "oversized-input: fail-set + diff exceeded the executor prompt size cap at iteration $iter; refusing to feed a giant prompt blind"
            return
        fi
        gsl_file_followups
        local blocker; blocker="$(gsl_blocker_line)"
        if [[ -n "$blocker" ]]; then
            escalate_to_human_hold "named-blocker: $blocker"
            return
        fi
        prev_fail_set="$fail_set"
    done

    escalate_to_human_hold "gate-cap-hit: reached the ${cap}-iteration backstop with gates still failing (last fail set: ${prev_fail_set:-unknown}); a human should look — this is a real blocker, not a flake"
}

# attempt_fix_executor_reuse — gm-qzfofd: resume a fix-executor pass whose
# order was SIGKILLed after the model committed (and possibly gate-checked)
# but before push+record completed, instead of re-paying for the model call.
# Sibling of attempt_review_reuse (above): same fail-closed posture, same
# GC_MPR_QUEUE_RUN gate (a human re-run asked for a fresh attempt and must get
# one), same "nobody is watching to judge staleness" reasoning for refusing on
# an unresolvable live head.
#
# Handles ONLY "not yet pushed" resume. "Already pushed but the crash hit
# before recording it" is a distinct case this cannot reach: by the time this
# runs, attempt_review_reuse has already had its own shot at RUN_DIR, and its
# adoption gate (mpr_salvage_completed_run) requires metadata.json's
# headRefOid to still equal the live head — true here (nothing has pushed
# since review completed, or attempt_review_reuse would have refused and a
# FRESH RUN_DIR would exist with nothing to resume), but never true once a
# fix-executor's own commit becomes the live head, since headRefOid is
# written once, at review time, and never refreshed. See gm-qzfofd's
# follow-up bead for that case.
attempt_fix_executor_reuse() {
    [[ "${GC_MPR_QUEUE_RUN:-0}" == "1" ]] || return 1

    local sidecar="$RUN_DIR/fix-executor-resume.json"
    local bundle="$RUN_DIR/fix-executor-commit.bundle"
    [[ -s "$sidecar" && -s "$bundle" ]] || return 1
    # A terminal fix-executor.json means this RUN_DIR's fix-executor attempt
    # already ran to completion (success, no_changes, push_failed, ...) —
    # nothing left to resume, at any status.
    [[ -f "$RUN_DIR/fix-executor.json" ]] && return 1

    local sc_pr sc_repo checkout_tip head_pre_model
    sc_pr="$(jq -r '.pr_number // ""' "$sidecar" 2>/dev/null)"
    sc_repo="$(jq -r '.repo // ""' "$sidecar" 2>/dev/null)"
    checkout_tip="$(jq -r '.checkout_tip // ""' "$sidecar" 2>/dev/null)"
    head_pre_model="$(jq -r '.head_pre_model // ""' "$sidecar" 2>/dev/null)"
    [[ -n "$sc_pr" && "$sc_pr" == "$PR_NUMBER" ]] || return 1
    [[ -z "$sc_repo" || "$sc_repo" == "$REPO_FULL" ]] || return 1
    [[ -n "$checkout_tip" && -n "$head_pre_model" ]] || return 1

    # Live head, resolved FRESH — never reuse $MPR_LIVE_HEAD, which was
    # captured near the top of the run, long before a fix-executor attempt
    # could even start, and is therefore always stale by the time this runs.
    local live_head
    live_head="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" \
        --json headRefOid --jq '.headRefOid // empty' 2>/dev/null || echo "")"
    [[ -n "$live_head" ]] || return 1

    if [[ "$live_head" != "$checkout_tip" ]]; then
        local banked_sha
        banked_sha="$(cat "$RUN_DIR/fix-executor-commit.sha" 2>/dev/null || echo "")"
        if [[ -n "$banked_sha" && "$live_head" == "$banked_sha" ]]; then
            echo "[run-pr] gm-qzfofd: live head already matches the banked fix commit — already pushed, nothing to resume (should be unreachable; see follow-up bead)" >&2
        else
            echo "[run-pr] gm-qzfofd: live head has moved since the banked fix commit was built — refusing to resume, falling through to a fresh attempt" >&2
        fi
        return 1
    fi

    local head_ref
    head_ref="$(jq -r '.headRefName' "$RUN_DIR/metadata.json" 2>/dev/null)"
    [[ -n "$head_ref" && "$head_ref" != "null" ]] || return 1

    local tmpdir
    tmpdir="$(mktemp -d "$(mpr_work_root)/gc-maintainer-fix.${PR_NUMBER}.XXXXXX")"
    if ! GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/echo SSH_ASKPASS=/bin/echo \
         git clone --filter=blob:none "https://github.com/$REPO_FULL.git" "$tmpdir" >>"$RUN_DIR/fix-executor.stderr.txt" 2>&1; then
        rm -rf "$tmpdir"
        return 1
    fi

    # `) || resumed=$?` — NOT a bare `)` + `resumed=$?`: this script runs
    # under `set -e` (line 20), and a bare pair would exit the whole script
    # at the closing paren on any failure, skipping both the capture below
    # and the graceful "fall through to a fresh attempt" return 1 that
    # depends on it (same bug class as gm-iv92na; see
    # tests/test-synthesis-retry-ladder.sh, which guards this pack-wide).
    # Every step inside already guards itself with its own `|| exit 1`
    # rather than a bare command, so — unlike a naive use of this idiom —
    # suppressing set -e for the subshell as a whole changes nothing about
    # its internal control flow.
    local resumed=0
    (
        cd "$tmpdir" || exit 1
        gh pr checkout -R "$REPO_FULL" "$PR_NUMBER" >>"$RUN_DIR/fix-executor.stderr.txt" 2>&1 || exit 1
        [[ "$(git rev-parse HEAD)" == "$checkout_tip" ]] || exit 1
        local push_target current_branch
        current_branch="$(git branch --show-current)"
        push_target="$(git config --get "branch.$current_branch.remote" || true)"
        [[ -z "$push_target" ]] && push_target="origin"

        # Materialize checkout_tip as a real local object BEFORE fetching the
        # bundle: it is a RANGE bundle (checkout_tip..fix_commit), and git's
        # range-bundle prerequisites are the excluded endpoint — the fetch
        # below cannot succeed against a clone that doesn't already hold
        # checkout_tip (the gh pr checkout above is what supplies it).
        git fetch -q "$bundle" HEAD >>"$RUN_DIR/fix-executor.stderr.txt" 2>&1 || exit 1
        git checkout -q FETCH_HEAD >>"$RUN_DIR/fix-executor.stderr.txt" 2>&1 || exit 1
        [[ "$(git rev-parse HEAD)" == "$(cat "$RUN_DIR/fix-executor-commit.sha" 2>/dev/null)" ]] || exit 1

        # phase=="push" is only ever written AFTER fx_gate_check already
        # returned 0 for this exact commit (both Path A and Path B write it
        # strictly after their gate-check calls succeed) — re-running it would
        # be pure waste. Any other value (including empty/partial — the phase
        # file is a plain printf, not an atomic rename) means "unknown," and
        # gate-check must run, same as a fresh attempt would.
        local phase
        phase="$(cat "$RUN_DIR/fix-executor.phase" 2>/dev/null | tr -d '[:space:]')"
        if [[ "$phase" != "push" ]]; then
            fx_gate_check "$RUN_DIR/fix-executor.stderr.txt" "$checkout_tip" "$head_pre_model" || exit 1
            printf '%s\n' "push" > "$RUN_DIR/fix-executor.phase" 2>/dev/null || true
        fi

        # Same explicit-lease incantation as both live paths — defense in
        # depth beyond the live_head check above: git itself refuses with
        # "(stale info)" if the remote moved past checkout_tip for any reason
        # that check didn't catch, so a contributor's subsequent push can't be
        # clobbered even in a compound race.
        git push --force-with-lease="$head_ref:$checkout_tip" "$push_target" "HEAD:$head_ref" \
            >>"$RUN_DIR/fix-executor.stderr.txt" 2>&1 || exit 1
    ) || resumed=$?
    rm -rf "$tmpdir"

    if [[ "$resumed" -ne 0 ]]; then
        echo "[run-pr] gm-qzfofd: resume attempt failed (gate-check or push) — falling through to a fresh fix-executor attempt" >&2
        return 1
    fi

    mpr_fx_write_applied_json "$RUN_DIR" "$head_ref"
    echo "[run-pr] gm-qzfofd: resumed a killed fix-executor attempt without re-running the model — pushed the already-verified commit: $(cat "$RUN_DIR/fix-executor-commit.sha" 2>/dev/null)" >&2
    return 0
}

case "$CATEGORY" in
    auto-merge)
        attempt_merge_with_ci_gate
        ;;

    fix-merge|cherry-pick)
        if [[ "$HAS_FIX_PLAN" != "true" ]]; then
            echo "category=$CATEGORY but no fix plan present; cannot proceed" >&2
            exit 1
        fi
        # Preflight the ONE thing a fix-merge cannot survive: not being able to push
        # to the head branch (gm-9m53s). GitHub does not grant maintainers write
        # access to ORGANIZATION-owned forks even when maintainerCanModify reports
        # true, so the executor would do all its work and then take a 403. Checking
        # here — before the executor, and covering BOTH the gate-state loop and the
        # default ladder — is what stops a guaranteed-futile full pass. `unknown`
        # deliberately proceeds: a flaky lookup must never block a legitimate
        # fix-merge. Knob: GC_MPR_PUSH_PREFLIGHT=0 restores the old always-attempt
        # behavior.
        if [[ "${GC_MPR_PUSH_PREFLIGHT:-1}" == "1" ]]; then
            _pp_avail="$(mpr_maintainer_push_available "$REPO_FULL" "$PR_NUMBER")"
            if [[ "$_pp_avail" == "unavailable_org_fork" ]]; then
                _pp_owner="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" \
                    --json headRepositoryOwner --jq '.headRepositoryOwner.login // empty' 2>/dev/null || echo '')"
                echo "[push-preflight] PR #$PR_NUMBER: head fork owner '${_pp_owner:-?}' is an Organization — maintainer edits unavailable; skipping the fix executor" >&2
                {
                    if [[ -s "$RUN_DIR/contributor-draft.md" ]]; then
                        cat "$RUN_DIR/contributor-draft.md"
                    fi
                    printf '\n\n---\n\n'
                    mpr_push_denial_contributor_note permanent_denial
                    printf '\n'
                } > "$RUN_DIR/push-denied-comment.md"
                gh pr comment "$PR_NUMBER" -R "$REPO_FULL" --body-file "$RUN_DIR/push-denied-comment.md" >/dev/null 2>&1 || true
                # gm-6tmhd: record the push-hold so the PRE-ENSEMBLE gate can skip
                # the whole 4-model pass next time instead of re-deriving this.
                # Reaching here means the intake gate did not fire — either it was
                # disabled, or its probe returned `unknown` and it correctly failed
                # toward doing the real review. Either way this is now proven, so
                # bank it. Marker head comes from the PR view, not the run dir, so
                # it matches what the intake gate will compare against.
                mpr_push_hold_set \
                    "$(mpr_push_hold_path "${ARTIFACT_ROOT:-.gc/maintainer-pr-review}" "$OWNER" "$REPO_NAME" "$PR_NUMBER")" \
                    "$(gh pr view "$PR_NUMBER" -R "$REPO_FULL" --json headRefOid --jq '.headRefOid' 2>/dev/null || echo "")" \
                    "${_pp_owner}"
                escalate_to_human_hold "$(mpr_push_denial_preflight_reason "${_pp_owner:-the head fork}" "$REPO_FULL" "$PR_NUMBER")"
                # Terminal for this run. Echo the run dir first — every other
                # early-exit does (mpr_arch_significance_hold, DEPS_DEFERRED, ...)
                # and the caller reads it off stdout.
                echo "$RUN_DIR"
                exit 0
            fi
        fi
        if [[ "${GC_MPR_GATE_STATE_LOOP:-0}" == "1" ]]; then
            # gm-3fx1b2 Phase A (opt-in): gate-state-driven persistence replaces
            # the attempt-counting ladder below. Discovers + runs the repo's own
            # gates locally, loops the executor over the COMPLETE failure set, and
            # escalates only with a TYPED reason. The ladder below is the
            # unchanged default (flag off).
            run_gate_state_loop
        elif attempt_fix_executor_reuse || run_fix_executor; then
            VERIFIED="$(run_verifier)"
            case "$VERIFIED" in
                clean|concern|degraded)
                    merge_after_fix_with_docs_revalidation
                    ;;
                block)
                    if run_deep_review; then
                        if [[ "$CATEGORY" == "fix-merge" || "$CATEGORY" == "cherry-pick" ]] \
                           && [[ "$HAS_FIX_PLAN" == "true" ]]; then
                            # Deep review proposed another fix-merge with a different plan.
                            # ONE more attempt only — no further loops.
                            if run_fix_executor; then
                                VERIFIED2="$(run_verifier)"
                                case "$VERIFIED2" in
                                    clean|concern|degraded) merge_after_fix_with_docs_revalidation ;;
                                    block|*)
                                        escalate_to_human_hold \
                                            "deep-review + retry: verifier blocked again after maintainer fix"
                                        ;;
                                esac
                            else
                                fx_status2="$(jq -r '.status // ""' "$RUN_DIR/fix-executor.json" 2>/dev/null)"
                                if [[ "$fx_status2" == "no_changes" ]]; then
                                    # gm-u6sast: a second honest "no_changes" is not a
                                    # failure -- deep-review's new plan concluded there was
                                    # nothing left to change. Route to the same
                                    # nothing-more-to-fix chokepoint used elsewhere in this
                                    # case statement instead of escalating a false failure.
                                    attempt_merge_with_ci_gate
                                else
                                    escalate_to_human_hold \
                                        "$(mpr_fx_infra_hold_reason "deep-review proposed a new plan but the second fix-executor failed")"
                                fi
                            fi
                        else
                            # Deep review chose something else (request-changes / close-superseded).
                            # The gate short-circuits to publish for those categories.
                            attempt_merge_with_ci_gate
                        fi
                    else
                        escalate_to_human_hold \
                            "deep-review failed to produce a usable second-attempt plan"
                    fi
                    ;;
            esac
        else
            fx_rc=$?
            fx_status="$(jq -r '.status // ""' "$RUN_DIR/fix-executor.json" 2>/dev/null)"
            if [[ "$fx_status" == "push_failed" ]]; then
                # Operator directive 2026-06-14 (PR #3397 postmortem): the fix was
                # APPLIED + verified; only the PUSH of the maintainer commit to the
                # contributor branch failed — an issue on OUR side, NOT a
                # contributor judgement. Never route this into the deep-review ->
                # request-changes escalation. Post the appreciative review, report
                # the issue, then human-hold (ours to resolve).
                #
                # gm-9m53s: but WHICH issue matters. This branch used to declare
                # every push_failed "transient" and promise a retry. A 403 from an
                # organization-owned fork is permanent — the mayor re-ran #3961 and
                # reproduced it identically — so the promise was false, and each
                # retry it invited re-ran the full ensemble before failing at the
                # same push. Classify from the executor's own stderr and only
                # promise a retry when one could actually succeed.
                _pf_commit="$(jq -r '.commit // ""' "$RUN_DIR/fix-executor.json" 2>/dev/null)"
                _pf_class="$(mpr_push_failure_class "$RUN_DIR/fix-executor.stderr.txt")"
                # gm-rs9w6: where the commit was rescued to, so the notice can name
                # a recoverable artifact instead of a SHA that resolves nowhere.
                _pf_bundle="$(jq -r '.bundle // ""' "$RUN_DIR/fix-executor.json" 2>/dev/null)"
                _pf_held="$(jq -r '.held_dir // ""' "$RUN_DIR/fix-executor.json" 2>/dev/null)"
                if mpr_push_failure_is_permanent "$_pf_class"; then
                    echo "[push-denied] PR #$PR_NUMBER: push failure classified '$_pf_class' — PERMANENT; not promising a retry" >&2
                fi
                jq -n --arg class "$_pf_class" --arg commit "$_pf_commit" \
                    --arg bundle "$_pf_bundle" --arg held "$_pf_held" \
                    '{push_failure_class:$class, commit:$commit, bundle:$bundle, held_dir:$held}' \
                    > "$RUN_DIR/push-failure.json" 2>/dev/null || true
                {
                    if [[ -s "$RUN_DIR/contributor-draft.md" ]]; then
                        cat "$RUN_DIR/contributor-draft.md"
                    fi
                    printf '\n\n---\n\n'
                    mpr_push_denial_contributor_note "$_pf_class"
                    printf '\n'
                    # Operator 2026-08-05: publish the diff when we cannot push the
                    # branch. The note above invites the contributor to "pull our
                    # suggested change in"; without this block there was nothing to
                    # pull — the fix lived only in a local bundle. Skipped for
                    # local_gate_failed, where our own tests rejected the fix and
                    # handing it over would be handing over known-broken code.
                    if [[ "$_pf_class" != "local_gate_failed" ]]; then
                        mpr_fix_diff_comment_block "$RUN_DIR" "$_pf_commit" \
                            "$_pf_bundle" "$_pf_held" || true
                    fi
                } > "$RUN_DIR/push-failed-comment.md"
                gh pr comment "$PR_NUMBER" -R "$REPO_FULL" --body-file "$RUN_DIR/push-failed-comment.md" >/dev/null 2>&1 || true
                # gm-h5kb9g: a push denial on OUR OWN PR (mpr as author/pusher) is not
                # a contributor-facing event — CATEGORY is already available here, so
                # review-decision.json exists and is_our_own_pr is safe to call.
                _pf_is_own="false"
                is_our_own_pr && _pf_is_own="true"
                escalate_to_human_hold "$(mpr_push_denial_hold_reason "$_pf_class" "$_pf_commit" "$_pf_bundle" "$_pf_held" "$REPO_FULL" "$PR_NUMBER" "$CATEGORY" "$_pf_is_own")"
            elif [[ "$fx_rc" -eq 2 ]]; then
                # gm-au1pnl: run_fix_executor refused the model call because the
                # assembled input exceeds the model context (it recorded
                # status=input_too_large). Deep-review + a second fix-executor
                # would re-assemble the same oversized diff and 400 again — the
                # exact "executor failed twice" burn. Escalate once and stop.
                escalate_to_human_hold "$FIX_EXECUTOR_TOO_LARGE_DETAIL"
            # Fix executor itself failed before producing a commit. Escalate.
            elif run_deep_review; then
                # Deep review may have picked request-changes / close-superseded / a new fix plan.
                if [[ "$CATEGORY" == "fix-merge" || "$CATEGORY" == "cherry-pick" ]] \
                   && [[ "$HAS_FIX_PLAN" == "true" ]]; then
                    if run_fix_executor; then
                        VERIFIED3="$(run_verifier)"
                        case "$VERIFIED3" in
                            clean|concern|degraded) merge_after_fix_with_docs_revalidation ;;
                            *)
                                escalate_to_human_hold \
                                    "executor failed, deep-review retry then verifier-blocked"
                                ;;
                        esac
                    else
                        fx_status3="$(jq -r '.status // ""' "$RUN_DIR/fix-executor.json" 2>/dev/null)"
                        if [[ "$fx_status3" == "no_changes" ]]; then
                            # gm-u6sast: same as the block-branch's second attempt above --
                            # a confirmed "no_changes" here is deep-review's retry plan
                            # concluding there was nothing left to change, not a crash.
                            attempt_merge_with_ci_gate
                        else
                            escalate_to_human_hold \
                                "$(mpr_fx_infra_hold_reason "executor failed twice (initial + deep-review retry)")"
                        fi
                    fi
                else
                    # Deep review picked a different category (request-changes
                    # / close-superseded). The gate short-circuits to publish.
                    attempt_merge_with_ci_gate
                fi
            else
                escalate_to_human_hold \
                    "$(mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan")"
            fi
        fi
        ;;

    request-changes)
        publish
        ;;

    close-superseded)
        if [[ -z "$SUPERSEDED_BY" ]]; then
            echo "category=close-superseded but --superseded-by was not given; cannot publish." >&2
            echo "$RUN_DIR"
            exit 2
        fi
        publish
        ;;

    skip-too-large)
        # Terminal no-review (diff beyond the 20k-line API ceiling). Records a
        # publish-result + notifies + files a bead; does NOT publish or merge.
        # Exits 0 so order-review-queue records head_sha and stops re-picking.
        handle_skip_too_large
        ;;

    *)
        echo "unknown decision category: $CATEGORY" >&2
        exit 1
        ;;
esac

echo "$RUN_DIR"
