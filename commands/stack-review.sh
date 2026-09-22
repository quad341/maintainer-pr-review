#!/usr/bin/env bash
#
# stack-review.sh — vibe-maintainer stack-aware synthesis pass.
# gm-b2hf31 phase 2.
#
# Given the bottom PR of a stack (or any member), discover the full
# stack via base→head ref chains, ensure each member has a fresh
# intake (qwen + claude + codex) run on disk, then run ONE synthesis
# pass against the full stack diff using
# scripts/synthesis-prompt-stack.txt. The synthesizer returns a
# stack-wide category PLUS a `## Per-PR Verdicts` block; we parse it
# and persist the result under
# .gc/state/maintainer-pr-review/stacks/<repo>/<stack_id>/<key>/synthesis.json
# where <key> is the SHA-256 hash of the sorted (pr_number, head_oid)
# tuples. Any push to any member invalidates the cache automatically.
#
# Phase 3 (publish loop) reads this cache for per-PR sub-verdicts. This
# command is currently invoked manually or by an order; the run-pr.sh
# wire-in is queued separately (phase 2b).
#
# Output: prints the cache file path on stdout. Nothing is posted to
# GitHub and nothing is merged.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/stack-synthesis-lib.py"
PROMPT="$PACK_DIR/scripts/synthesis-prompt-stack.txt"
# Shared stack-shape classifier (single source of truth with stack-publish.sh).
source "$PACK_DIR/scripts/stack-topology-lib.sh"

# mpr_timeout_reap / mpr_reap_tagged_descendants (gm-7fad27): wraps the
# synthesis model call below instead of a bare `timeout`, so a subprocess the
# model backgrounds and does not join cannot outlive the step. Pure function
# definitions; sourcing produces no output.
source "$PACK_DIR/scripts/gate-discovery-lib.sh"

# Ambiguous-intent escalation signals (bead gm-rah973). Used below to compute a
# stack-wide `.ambiguity` object (trigger #1: the stack synthesis's scope/intent
# self-flag) and patch it into each member's review-decision.json so run-pr.sh's
# gate escalates an ambiguous stack to mayor. Pure helpers; sourcing is silent.
# shellcheck source=../scripts/ambiguity-lib.sh
. "$PACK_DIR/scripts/ambiguity-lib.sh"
# shellcheck source=../scripts/review-failure-lib.sh
# The intake negative cache + failure classifier live here so run-pr.sh's
# per-PR path shares ONE implementation. They were private to this file until
# 2026-08-23, which is precisely why #4878 dead-lettered: the other path could
# not reach them. See the long note at the top of that section in the lib.
. "$PACK_DIR/scripts/review-failure-lib.sh"
# shellcheck source=../scripts/ci-state-lib.sh
# Only mpr_test_evidence_phrase is used here (a pure state->prose lookup). The
# CI/test-evidence STATE itself is read back from each member's own
# review-decision.json below rather than re-derived from the raw rollup —
# ci-gate-lib.sh vs review-pr.sh keeping two copies of that rule is exactly
# what produced a false regression on gascity#5003 (see this lib's header).
. "$PACK_DIR/scripts/ci-state-lib.sh"
# shellcheck source=../scripts/post-synthesis-veto-lib.sh
# CodeQL / docs-render post-synthesis vetoes (gm-moc1cj). Same two functions
# review-pr.sh calls at its own call site — used below, per stack member, so
# a stack-derived sub-verdict gets the SAME safety gates a normal per-PR
# review gets. Before this fix the stack path never applied either veto:
# every stack member takes review-pr.sh's GC_MPR_INTAKE_ONLY=1 short-circuit,
# which exits long before review-pr.sh's own veto call site, so
# `.codeql.veto_applied` / `.docs_render.veto_applied` read false
# unconditionally regardless of that member's own precheck artifacts.
. "$PACK_DIR/scripts/post-synthesis-veto-lib.sh"

usage() {
    cat <<'EOF'
Usage:
  gc maintainer-pr-review stack-review --pr <number> --repo <owner/repo>
                                       [--force]
                                       [--no-intake]
                                       [--synthesis-model 'claude-opus-5[1m]']

Resolves the stack containing --pr (any member works as the entry
point), ensures fresh intakes for every member, runs a single
stack-wide synthesis pass, and caches the parsed verdict under
.gc/state/maintainer-pr-review/stacks/. Prints the cache file path on
stdout.

  --force        bypass the cache and re-run synthesis even on a hit.
  --no-intake    refuse to (re)run review-pr.sh for missing intakes;
                 fail if any member lacks one. Useful for tests / orders
                 that only orchestrate previously-prepared runs.
EOF
}

PR_ARG=""
REPO_ARG=""
SYNTHESIS_MODEL="claude-opus-5[1m]"
SYNTHESIS_TIMEOUT_SECONDS="${SYNTHESIS_TIMEOUT_SECONDS:-900}"
FORCE="false"
NO_INTAKE="false"
ARTIFACT_ROOT="${ARTIFACT_ROOT:-.gc/maintainer-pr-review}"
STATE_ROOT="${STATE_ROOT:-.gc/state/maintainer-pr-review}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pr) PR_ARG="${2:-}"; shift 2 ;;
        --repo) REPO_ARG="${2:-}"; shift 2 ;;
        --synthesis-model) SYNTHESIS_MODEL="${2:-}"; shift 2 ;;
        --force) FORCE="true"; shift ;;
        --no-intake) NO_INTAKE="true"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[[ -n "$PR_ARG"   ]] || { echo "--pr is required" >&2; exit 2; }
[[ -n "$REPO_ARG" ]] || { echo "--repo is required" >&2; exit 2; }
[[ "$PR_ARG" =~ ^[0-9]+$ ]] || { echo "--pr must be a number" >&2; exit 2; }

REPO_FULL="$REPO_ARG"
ENTRY_PR="$PR_ARG"

# ---------------- maintained-repo entry gate ----------------
# Same hard stop as review-pr.sh / run-pr.sh — never burn synthesis
# tokens on a repo we don't maintain. gm-ar1hboe.
POLICY_JSON="$(python3 "$PACK_DIR/scripts/repo-policy.py" "$REPO_FULL")"
IS_DENIED_REPO="$(jq -r '.is_denied_repo // false' <<<"$POLICY_JSON")"
if [[ "$IS_DENIED_REPO" == "true" ]]; then
    echo "[stack-review] $REPO_FULL is in the mpr DENY_REPOS list — refusing entirely (override does NOT bypass deny)." >&2
    exit 4
fi
IS_MAINTAINED_REPO="$(jq -r '.is_maintained_repo // false' <<<"$POLICY_JSON")"
if [[ "$IS_MAINTAINED_REPO" != "true" && "${GC_MPR_ALLOW_UNMAINTAINED:-0}" != "1" ]]; then
    echo "[stack-review] $REPO_FULL is not in maintained scope; refusing." >&2
    exit 3
fi

# ---------------- discover the stack ----------------
#
# Pull all open PRs and run detect_stacks() from the queue script so
# detection logic stays in one place (no second implementation to drift).
# Then filter to the connected component containing ENTRY_PR.

# gm-y8sej6: a member the intake loop below can't get fresh intake for
# (negative-cache block, a failed review-pr.sh call, or a malformed synthesis
# output/timeout afterward) used to abort the WHOLE script immediately,
# discarding fresh/reused intake already paid for by every other member —
# permanently, since nothing else ever revisits a PR that already produced a
# run (the order queue does not re-enqueue it). Measured 2026-08-26: 108
# gascity PRs stuck this way, 92% from one burst where large stacks each lost
# every member the moment one sibling went bad at a fixed head. Two changes
# fix this together: the intake loop now records a blocked member and
# continues instead of exiting, so every member gets a chance regardless of
# where the poison sits in iteration order (see BLOCKED_MEMBERS_FILE below);
# and this trap salvages whatever is left stranded whenever the script does
# still exit non-zero (blocked members mean synthesis was skipped entirely, or
# the synthesis call itself failed/timed out after the loop succeeded).
# run-pr.sh's attempt_stack_aware_review() already falls back to a plain
# (non-INTAKE_ONLY) review-pr.sh call on ANY non-zero, non-5 exit here — but
# only for $ENTRY_PR, the one PR it happened to be dispatching; it has no way
# to know about this PR's stack-mates. This salvages the rest: on any
# non-zero exit, walk every member this invocation already paid fresh intake
# for (recorded in RUN_DIRS_FILE as the loop below goes), skip ENTRY_PR
# (run-pr.sh's own fallback already covers it — salvaging it too would just
# pay for a second, redundant ensemble run), and independently fall back to
# plain per-PR review for anyone still stuck at category="intake-only". This
# does spend again (review-pr.sh has no "resynthesize from existing intake"
# mode to reuse — confirmed by reading it), same as run-pr.sh's own fallback
# already does for the entry PR; it does NOT touch the negative-cache
# protection itself, so a genuinely poisoned member is still never re-spent
# on. Skipped entirely under --no-intake, which explicitly promises the
# caller no spending happens.
salvage_stranded_members() {
    local ec=$?
    set +e
    if [[ "$ec" -eq 0 || "$NO_INTAKE" == "true" || ! -f "${RUN_DIRS_FILE:-/nonexistent}" ]]; then
        return "$ec"
    fi

    local n run_dir cat
    while IFS=$'\t' read -r n run_dir; do
        [[ -z "$n" || "$n" == "$ENTRY_PR" ]] && continue
        [[ -d "$run_dir" && -f "$run_dir/review-decision.json" ]] || continue
        cat="$(jq -r '.category // ""' "$run_dir/review-decision.json" 2>/dev/null)"
        [[ "$cat" == "intake-only" ]] || continue
        echo "[stack-review] salvaging stranded member PR #$n: stack synthesis aborted (exit=$ec) but this member already has fresh paid intake; falling back to independent per-PR review" >&2
        gc maintainer-pr-review review-pr --pr "$n" --repo "$REPO_FULL" >/dev/null 2>&1
        if [[ $? -ne 0 ]]; then
            echo "[stack-review] salvage fallback failed for PR #$n; left as intake-only, next invocation will retry" >&2
        fi
    done < <(jq -r 'to_entries[]? | [.key, .value] | @tsv' "$RUN_DIRS_FILE" 2>/dev/null)

    return "$ec"
}

WORK_DIR="$(mktemp -d -t mpr-stack-review.XXXXXX)"
trap 'salvage_stranded_members; rm -rf "$WORK_DIR"' EXIT

# --limit 100 made the stack graph blind to every PR outside the 100 most
# recent (gh returns newest-first), so an older PR resolved as "not in the open
# PR set" and its whole stack was invisible. Reproduced live on #390 (113d old).
# Same defect the review queue carried in c8751b26e.
gh pr list -R "$REPO_FULL" --state open --limit 1000 \
    --json number,title,url,author,baseRefName,headRefName,headRefOid,isDraft,mergeable \
    > "$WORK_DIR/all-prs.json" 2>/dev/null

STACK_JSON="$(python3 - "$LIB" "$ENTRY_PR" "$WORK_DIR/all-prs.json" "$REPO_FULL" <<'PY'
import json, sys, pathlib, importlib.util
lib_path = pathlib.Path(sys.argv[1])
entry = int(sys.argv[2])
prs = json.loads(pathlib.Path(sys.argv[3]).read_text())
repo = sys.argv[4]
queue_lib = lib_path.parent / "order-review-queue.py"
spec = importlib.util.spec_from_file_location("orq", queue_lib)
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
# Use the SAME per-repo stack_detection mode the queue uses, so stack-review
# sees the same stacks the queue does — including dotted-branch flattened
# stacks (gm-b2hf31) and lane exclusions from that grouping (gm-83eaei).
# Detection stays single-sourced in order-review-queue.
dotted = m._stack_detection_mode(repo) == "dotted_branch"
excluded_lanes = m._stack_detection_excluded_lanes(repo)
stacks = m.detect_stacks(prs, dotted_branch=dotted, excluded_lanes=excluded_lanes)
if entry not in stacks:
    print(json.dumps({"error": f"PR #{entry} is not in the open PR set"}))
    sys.exit(0)
stack_id = stacks[entry]["stack_id"]
members = [pr for pr in prs if stacks.get(pr["number"], {}).get("stack_id") == stack_id]
def position(p):
    return stacks[p["number"]]["position"]
members.sort(key=position)
out = {
    "stack_id": stack_id,
    "size": len(members),
    "members": [
        {
            "number": p["number"],
            "head_oid": p.get("headRefOid", ""),
            "position": position(p),
            "title": p.get("title", ""),
            "author_login": (p.get("author") or {}).get("login", ""),
            "base_ref": p.get("baseRefName", ""),
            "head_ref": p.get("headRefName", ""),
            "mergeable": p.get("mergeable", ""),
        }
        for p in members
    ],
}
print(json.dumps(out))
PY
)"

if [[ "$(jq -r '.error // empty' <<<"$STACK_JSON")" ]]; then
    echo "[stack-review] $(jq -r '.error' <<<"$STACK_JSON")" >&2
    exit 4
fi

STACK_ID="$(jq -r '.stack_id' <<<"$STACK_JSON")"
STACK_SIZE="$(jq -r '.size' <<<"$STACK_JSON")"

if [[ "$STACK_SIZE" -lt 2 ]]; then
    echo "[stack-review] PR #$ENTRY_PR is a standalone PR (stack size 1); nothing to do. Run review-pr / run-pr instead." >&2
    exit 5
fi

echo "[stack-review] stack_id=$STACK_ID size=$STACK_SIZE entry=#$ENTRY_PR" >&2

# Materialize members as a JSON file for the lib's --members consumers.
MEMBERS_FILE="$WORK_DIR/members.json"
jq -c '.members' <<<"$STACK_JSON" > "$MEMBERS_FILE"

# ---------------- cache check ----------------

CACHE_KEY="$(python3 "$LIB" key --repo "$REPO_FULL" --stack-id "$STACK_ID" --members "$MEMBERS_FILE")"
CACHE_PATH="$(python3 "$LIB" --state-root "$STATE_ROOT" path \
    --repo "$REPO_FULL" --stack-id "$STACK_ID" --key "$CACHE_KEY")"
echo "[stack-review] cache_key=$CACHE_KEY" >&2
echo "[stack-review] cache_path=$CACHE_PATH" >&2

if [[ "$FORCE" != "true" && -f "$CACHE_PATH" ]]; then
    echo "[stack-review] cache HIT — reusing existing synthesis (use --force to override)" >&2
    echo "$CACHE_PATH"
    exit 0
fi

# ---------------- ensure intake outputs ----------------
#
# Each member needs a recent intake (qwen.md, claude.md, codex.md). We
# look up the latest run dir for each PR. If the latest run's metadata
# has the same head_oid as the current PR, we reuse those intakes. If
# not, we (re)run review-pr.sh unless --no-intake refuses.

INTAKES_FILE="$WORK_DIR/intakes.json"
echo "{}" > "$INTAKES_FILE"

# Per-PR run_dirs map (PR number → run dir). Populated as we walk members
# below; persisted into the cache's _meta.members for downstream consumers
# (run-pr.sh's phase-2b stack-aware path needs to know which run dir to use
# for each PR after stack-review's invocation refreshed the intakes there).
RUN_DIRS_FILE="$WORK_DIR/run-dirs.json"
echo "{}" > "$RUN_DIRS_FILE"

# gm-y8sej6: members the intake loop below could not get fresh intake for
# (blocked by the negative cache, or a fresh review-pr.sh failure). Recorded
# instead of aborting immediately so ONE bad member doesn't stop the loop from
# reaching every other member — see the loop's comment for why.
BLOCKED_MEMBERS_FILE="$WORK_DIR/blocked-members.json"
echo "{}" > "$BLOCKED_MEMBERS_FILE"

# INCIDENT 2026-08-22 — NEGATIVE CACHE for intake failures.
#
# The reuse test below is POSITIVE-ONLY: a run dir counts as usable only if it
# has at least one non-empty intake artifact. So a member whose intakes ALWAYS
# fail never becomes cacheable and is re-attempted on EVERY stack-review tick,
# forever, at 3 model calls a time. gascity#5255 was re-run 261 times in 8 days
# (~783 intake calls) for exactly this reason: too large for codex, Claude
# accounts rate-limited, local qwen returning 400 — all three empty, every time.
#
# The only thing retried forever was the thing that could never succeed. Record
# failures against head_oid so a known-bad head stops costing anything until the
# contributor pushes.
# The cache itself now lives in scripts/review-failure-lib.sh (shared with
# run-pr.sh). These wrappers just bind this script's REPO_FULL/ARTIFACT_ROOT.
MAX_INTAKE_ATTEMPTS="$MPR_MAX_INTAKE_ATTEMPTS"

intake_failure_count() {
    mpr_intake_failure_count "$ARTIFACT_ROOT" "${REPO_FULL%%/*}" "${REPO_FULL#*/}" "$1" "$2"
}

record_intake_failure() {
    # Classify from the run dir when we have one: an outage of OURS must not be
    # cached the same way a genuinely unreviewable PR is.
    local cause="unknown" rd="${3:-}"
    # Callers on the error paths have no run dir in hand, but review-pr.sh
    # usually left one before it died — that is where the provider stated why.
    # Deliberately NOT mpr_latest_run_dir: it prefers the runs/latest symlink,
    # which gm-2x4t4n shows is not always the newest run (on pr-4878 it points
    # at an Aug-21 run while two Aug-23 runs exist). Classifying from a stale
    # run would attribute an old cause to a new failure. Lexical sort is correct
    # here — the stamps sort chronologically.
    if [[ -z "$rd" ]]; then
        rd="$(find_latest_run_dir "$1")"
    fi
    [[ -n "$rd" && -d "$rd" ]] && cause="$(mpr_classify_intake_failure "$rd")"
    mpr_record_intake_failure "$ARTIFACT_ROOT" "${REPO_FULL%%/*}" "${REPO_FULL#*/}" \
        "$1" "$2" "$cause"
}

find_latest_run_dir() {
    local pr_number="$1"
    local owner="${REPO_FULL%%/*}"
    local repo_name="${REPO_FULL#*/}"
    local pr_root="$ARTIFACT_ROOT/${owner}-${repo_name}/pr-${pr_number}/runs"
    [[ -d "$pr_root" ]] || { echo ""; return 0; }
    # Newest dir wins (timestamps are lexically sortable).
    ls -1 "$pr_root" 2>/dev/null | sort -r | head -1 | awk -v root="$pr_root" '{print root "/" $0}'
}

run_dir_head_oid() {
    local run_dir="$1"
    [[ -f "$run_dir/metadata.json" ]] || { echo ""; return 0; }
    jq -r '.headRefOid // empty' "$run_dir/metadata.json" 2>/dev/null
}

build_intake_block() {
    # Concatenate the three intake outputs with status headers, same
    # shape review-pr.sh's emit_reviewer_block uses, so the synthesis
    # prompt sees a familiar layout.
    local run_dir="$1"
    local pr="$2"

    # review-pr.sh writes intake outputs as <reviewer>-review.md (see its
    # QWEN_OUT/CLAUDE_OUT/CODEX_OUT). Read those exact names — a mismatch here
    # silently harvests "(no output)" and the synthesis never sees the
    # per-PR intakes.
    local qwen_out="$run_dir/intake/qwen-review.md"
    local claude_out="$run_dir/intake/claude-review.md"
    local codex_out="$run_dir/intake/codex-review.md"

    {
        echo "=== QWEN INTAKE REVIEW (status: $( [[ -s "$qwen_out"   ]] && echo ok || echo missing )) ==="
        [[ -s "$qwen_out"   ]] && cat "$qwen_out"   || echo "(no output)"
        echo
        echo "=== CLAUDE INTAKE REVIEW (status: $( [[ -s "$claude_out" ]] && echo ok || echo missing )) ==="
        [[ -s "$claude_out" ]] && cat "$claude_out" || echo "(no output)"
        echo
        echo "=== CODEX INTAKE REVIEW (status: $( [[ -s "$codex_out"  ]] && echo ok || echo missing )) ==="
        [[ -s "$codex_out"  ]] && cat "$codex_out"  || echo "(no output)"
    }
}

while IFS=$'\t' read -r pr_num head_oid; do
    [[ -z "$pr_num" ]] && continue
    run_dir="$(find_latest_run_dir "$pr_num")"
    needs_rerun="false"
    if [[ -z "$run_dir" ]]; then
        needs_rerun="true"
        reason="no prior run dir"
    elif [[ "$(run_dir_head_oid "$run_dir")" != "$head_oid" ]]; then
        needs_rerun="true"
        reason="stale head_oid"
    elif mpr_intake_all_failed "$run_dir"; then
        # Was `! -s` on all three .md files until 2026-08-23. review-pr.sh stubs
        # a failed leg with "Status: failed" (191 bytes), so that test was FALSE
        # on the real failure shape: this branch never fired, a run where all
        # three legs failed was REUSED as though it held reviews, and the
        # negative cache below never got a chance to record anything.
        # mpr_intake_all_failed reads ensemble-status.json instead.
        needs_rerun="true"
        reason="all intakes failed"
    fi

    if [[ "$needs_rerun" == "true" ]]; then
        # Negative cache: refuse to re-buy a failure we already own at this head.
        if blocked_reason="$(mpr_intake_blocked "$ARTIFACT_ROOT" \
                "${REPO_FULL%%/*}" "${REPO_FULL#*/}" "$pr_num" "$head_oid")"; then
            # gm-y8sej6: used to be `exit 8` here, immediately. That aborted the
            # WHOLE stack the instant the loop reached one negative-cached member
            # — discarding fresh/reused intake already paid for by every member
            # visited earlier in THIS SAME iteration, and never even attempting
            # any member positioned later (member order here is stack topology
            # order, not PR number order — a poisoned PR is not guaranteed to
            # sort last, so "later" members could be starved on every future
            # invocation too, forever, as long as the poison persists). Recording
            # and continuing instead means every non-poisoned member always gets
            # a chance at fresh/reused intake, regardless of where the poison
            # sits. Whether stack-wide synthesis can still run is decided once,
            # after the full loop below — see BLOCKED_MEMBERS_FILE.
            echo "[stack-review] PR #$pr_num: $blocked_reason. Marking stack blocked; skipping this member (no spend)." >&2
            jq --arg n "$pr_num" --arg r "$blocked_reason" '. + {($n): $r}' \
               "$BLOCKED_MEMBERS_FILE" > "$BLOCKED_MEMBERS_FILE.tmp"
            mv -f "$BLOCKED_MEMBERS_FILE.tmp" "$BLOCKED_MEMBERS_FILE"
            continue
        fi
        if [[ "$NO_INTAKE" == "true" ]]; then
            # Unlike the failure paths below, --no-intake's whole contract is "do
            # not spend, ever" — nothing to salvage by continuing, so this stays
            # an immediate hard failure.
            echo "[stack-review] --no-intake set but PR #$pr_num lacks fresh intake ($reason); failing" >&2
            exit 6
        fi
        echo "[stack-review] preparing intake for PR #$pr_num ($reason)" >&2
        # Invoke review-pr.sh with GC_MPR_INTAKE_ONLY=1 so it stops after the
        # 3-reviewer ensemble: we consume only its intake artifacts, then run
        # ONE synthesis pass below with the full stack diff. The env var also
        # tells review-pr.sh to write a stub review-decision.json (category=
        # "intake-only") into the run dir; we patch it with the real
        # stack-derived sub-verdict after this loop completes.
        new_run_dir="$(GC_MPR_INTAKE_ONLY=1 gc maintainer-pr-review review-pr --pr "$pr_num" --repo "$REPO_FULL" 2>&1 | tail -n 1)" || {
            # gm-y8sej6: same reasoning as the negative-cache branch above — a
            # fresh failure on THIS member must not cost every other member its
            # already-paid-for intake. Record and continue; BLOCKED_MEMBERS_FILE
            # gates synthesis after the loop.
            echo "[stack-review] review-pr.sh failed for PR #$pr_num; marking stack blocked, skipping this member" >&2
            record_intake_failure "$pr_num" "$head_oid"
            jq --arg n "$pr_num" --arg r "review-pr.sh failed" '. + {($n): $r}' \
               "$BLOCKED_MEMBERS_FILE" > "$BLOCKED_MEMBERS_FILE.tmp"
            mv -f "$BLOCKED_MEMBERS_FILE.tmp" "$BLOCKED_MEMBERS_FILE"
            continue
        }
        [[ -d "$new_run_dir" ]] || {
            echo "[stack-review] review-pr.sh returned non-existent run dir for PR #$pr_num: '$new_run_dir'; marking stack blocked, skipping this member" >&2
            record_intake_failure "$pr_num" "$head_oid"
            jq --arg n "$pr_num" --arg r "no run dir returned" '. + {($n): $r}' \
               "$BLOCKED_MEMBERS_FILE" > "$BLOCKED_MEMBERS_FILE.tmp"
            mv -f "$BLOCKED_MEMBERS_FILE.tmp" "$BLOCKED_MEMBERS_FILE"
            continue
        }
        # review-pr.sh can exit 0 having produced NOTHING usable — that is the
        # actual gascity#5255 shape: all three reviewers fail for three different
        # reasons (payload too large / accounts rate-limited / local qwen 400) and
        # it still returns a run dir. Without this check the `||` branch above never
        # fires, no failure is recorded, and the negative cache never engages.
        if mpr_intake_all_failed "$new_run_dir"; then
            echo "[stack-review] review-pr.sh produced NO usable intake for PR #$pr_num (no leg completed; cause=$(mpr_classify_intake_failure "$new_run_dir")); marking stack blocked, skipping this member" >&2
            record_intake_failure "$pr_num" "$head_oid" "$new_run_dir"
            jq --arg n "$pr_num" --arg r "no usable intake leg" '. + {($n): $r}' \
               "$BLOCKED_MEMBERS_FILE" > "$BLOCKED_MEMBERS_FILE.tmp"
            mv -f "$BLOCKED_MEMBERS_FILE.tmp" "$BLOCKED_MEMBERS_FILE"
            continue
        fi
        run_dir="$new_run_dir"
    else
        echo "[stack-review] reusing intake for PR #$pr_num at $run_dir" >&2
    fi

    intake_text="$(build_intake_block "$run_dir" "$pr_num")"
    # Stash into intakes.json via jq with the PR number as the key.
    jq --arg n "$pr_num" --arg text "$intake_text" \
       '. + {($n): $text}' "$INTAKES_FILE" > "$INTAKES_FILE.tmp"
    mv -f "$INTAKES_FILE.tmp" "$INTAKES_FILE"

    # Track this PR's run_dir so we can patch its review-decision.json with
    # the stack sub-verdict, and so phase 2b's run-pr.sh consumer can find
    # the run dir from the cache.
    jq --arg n "$pr_num" --arg path "$run_dir" \
       '. + {($n): $path}' "$RUN_DIRS_FILE" > "$RUN_DIRS_FILE.tmp"
    mv -f "$RUN_DIRS_FILE.tmp" "$RUN_DIRS_FILE"
done < <(jq -r '.members[] | [.number, .head_oid] | @tsv' <<<"$STACK_JSON")

# gm-y8sej6: decide ONCE, after every member has had a chance at fresh/reused
# intake, whether stack-wide synthesis can run at all. A blocked member has no
# diff/intake to contribute — synthesizing without it would silently produce a
# stack verdict that never looked at that member's change, worse than not
# synthesizing. Bail the same way the old immediate-abort did (exit 8), but now
# RUN_DIRS_FILE already holds every healthy member regardless of iteration
# order, so the EXIT trap's salvage pass (below, near WORK_DIR's trap) can fall
# back to independent per-PR review for all of them, not just whichever ones
# happened to be visited before the poisoned one.
BLOCKED_COUNT="$(jq 'length' "$BLOCKED_MEMBERS_FILE")"
if [[ "$BLOCKED_COUNT" -gt 0 ]]; then
    echo "[stack-review] $BLOCKED_COUNT member(s) blocked (see above); cannot run stack-wide synthesis without silently omitting their diff. Falling back to independent per-PR review for every member with fresh intake." >&2
    exit 8
fi

# ---------------- per-member CI / test-evidence state (ga-0i14tr) ----------------
#
# Known gap this closes: the stack synthesis prompt carried no CI or
# test-evidence state at all, even though every member's own intake (just
# above, review-pr.sh run with GC_MPR_INTAKE_ONLY=1) already computed both
# via ci-state-lib.sh and wrote them into run_dir/review-decision.json's
# .pr_state — reading them back is one jq call per member, no re-derivation.
MEMBER_CI_FILE="$WORK_DIR/member-ci.json"
echo "{}" > "$MEMBER_CI_FILE"
while IFS=$'\t' read -r pr_num run_dir; do
    [[ -z "$pr_num" ]] && continue
    decision_file="$run_dir/review-decision.json"
    ci_status="$(jq -r '.pr_state.ci_status // empty' "$decision_file" 2>/dev/null)" || ci_status=""
    test_evidence="$(jq -r '.pr_state.test_evidence // empty' "$decision_file" 2>/dev/null)" || test_evidence=""
    [[ -n "$ci_status" ]] || ci_status="unknown"
    [[ -n "$test_evidence" ]] || test_evidence="undeclared"
    test_evidence_phrase="$(mpr_test_evidence_phrase "$test_evidence")"
    jq --arg n "$pr_num" --arg ci "$ci_status" --arg te "$test_evidence" --arg tep "$test_evidence_phrase" \
       '. + {($n): {ci_status: $ci, test_evidence: $te, test_evidence_phrase: $tep}}' \
       "$MEMBER_CI_FILE" > "$MEMBER_CI_FILE.tmp"
    mv -f "$MEMBER_CI_FILE.tmp" "$MEMBER_CI_FILE"
done < <(jq -r 'to_entries[] | [.key, .value] | @tsv' "$RUN_DIRS_FILE")

# Fold straight into MEMBERS_FILE: StackMember(**item) on the python side
# picks the new fields up with zero CLI plumbing. A member absent from the
# map shouldn't happen (BLOCKED_COUNT above already guarantees every member
# has a run_dir) but still gets an honestly-labelled default over a hard
# failure.
jq --slurpfile ci_map "$MEMBER_CI_FILE" '
  map(. + ($ci_map[0][(.number | tostring)] //
           {ci_status: "unknown", test_evidence: "undeclared",
            test_evidence_phrase: "tests: unknown"}))
' "$MEMBERS_FILE" > "$MEMBERS_FILE.tmp"
mv -f "$MEMBERS_FILE.tmp" "$MEMBERS_FILE"

# ---------------- compute the full stack diff ----------------
#
# The "full stack diff" must contain EVERY member's changes — synthesis
# reviews the stack as one logical unit, so a diff that silently omits a
# member defeats the whole pass. How we build it depends on the stack
# topology (classified once via the shared lib, in agreement with
# stack-publish.sh):
#
#   base_head  — each member's branch is built on the one below, so the top
#                branch is cumulative: compare/bottom.base...top.head is the
#                complete diff in one clean pass (no duplicated hunks).
#
#   flattened  — every member branches off the default branch and the
#                members DIVERGE (verified on quad341's gascity stacks: the
#                top head is NOT a superset of the lower members — e.g.
#                #2762→#2770→#2777, where compare/main...top omits 8 files
#                incl. internal/config/config.go). So
#                compare/bottom.base...top.head silently OMITS whole members.
#                The only complete representation is the per-member UNION:
#                each member's own diff against its base, one section per PR.
#                Shared hunks may appear in more than one section — that
#                reflects the stacking and is strictly better than dropping a
#                member entirely. (gm-b2hf31 synthesis-side flattened gap.)
#
# A shape that is neither flattened nor base_head (stale cache / contributor
# mid-rebase) is not expected here; we treat it like base_head (best-effort
# compare, per-member union as the failure fallback). stack-review never
# merges, so a best-effort diff is safe — only stack-publish refuses
# malformed shapes.

TOPOLOGY="$(classify_stack_topology "$STACK_JSON")"
FULL_DIFF_FILE="$WORK_DIR/full-stack.patch"

# Per-member union: each member's own diff against its base, concatenated
# with per-PR headers. PRIMARY path for flattened stacks; also the fallback
# when the compare endpoint is unavailable for a base_head stack.
build_per_member_union_diff() {
    : > "$FULL_DIFF_FILE"
    while IFS=$'\t' read -r pr_num head_ref; do
        [[ -z "$pr_num" ]] && continue
        echo "# === PR #$pr_num ($head_ref) ===" >> "$FULL_DIFF_FILE"
        gh pr diff -R "$REPO_FULL" "$pr_num" >> "$FULL_DIFF_FILE" 2>/dev/null || true
        echo "" >> "$FULL_DIFF_FILE"
    done < <(jq -r '.members[] | [.number, .head_ref] | @tsv' <<<"$STACK_JSON")
}

if [[ "$TOPOLOGY" == "flattened" ]]; then
    echo "[stack-review] flattened stack — full diff = per-member union (compare/base...top.head would omit siblings)" >&2
    build_per_member_union_diff
    echo "[stack-review] full stack diff via per-member union ($(wc -l < "$FULL_DIFF_FILE") lines)" >&2
else
    BOTTOM_BASE_REF="$(jq -r '.members[0].base_ref' <<<"$STACK_JSON")"
    TOP_HEAD_OID="$(jq -r '.members[-1].head_oid' <<<"$STACK_JSON")"
    # `repos/<repo>/compare/<base>...<head>` with the diff media type returns
    # the cumulative unified diff. We pass the head_oid for the top to avoid
    # any branch-rename ambiguity.
    if gh api -H "Accept: application/vnd.github.v3.diff" \
            "repos/$REPO_FULL/compare/$BOTTOM_BASE_REF...$TOP_HEAD_OID" \
            > "$FULL_DIFF_FILE" 2>/dev/null && [[ -s "$FULL_DIFF_FILE" ]]; then
        echo "[stack-review] full stack diff via compare API ($(wc -l < "$FULL_DIFF_FILE") lines)" >&2
    else
        echo "[stack-review] compare API failed; falling back to per-PR diff concat" >&2
        build_per_member_union_diff
    fi
fi

# Repo info — small JSON the synthesis prompt expects.
REPO_INFO_FILE="$WORK_DIR/repo-info.json"
gh api "repos/$REPO_FULL" --jq '{default_branch, private, archived}' \
    > "$REPO_INFO_FILE" 2>/dev/null || echo "{}" > "$REPO_INFO_FILE"

# ---------------- build synthesis input ----------------

SYNTH_IN="$WORK_DIR/stack-synthesis-input.md"
SYNTH_OUT="$WORK_DIR/stack-synthesis-output.md"
SYNTH_ERR="$WORK_DIR/stack-synthesis.stderr.txt"

python3 "$LIB" build \
    --prompt "$PROMPT" \
    --repo "$REPO_FULL" \
    --stack-id "$STACK_ID" \
    --topology "$TOPOLOGY" \
    --members "$MEMBERS_FILE" \
    --full-diff "$FULL_DIFF_FILE" \
    --repo-info "$REPO_INFO_FILE" \
    --intakes "$INTAKES_FILE" \
    > "$SYNTH_IN"

echo "[stack-review] synthesis input: $(wc -l < "$SYNTH_IN") lines, $(wc -c < "$SYNTH_IN") bytes" >&2

# ---------------- invoke synthesis ----------------
#
# Stdin (NOT argv) because the stack diff + intakes can easily exceed
# ARG_MAX (per memory `when-invoking-llm-clis-claude-fallback-codex-exec`).

# OFClient repo: route to local qwen, same policy as review-pr.sh.
if [[ "$REPO_FULL" == "OakfernStudios/OFClient" && "${GC_MPR_FORCE_CLOUD:-0}" != "1" ]]; then
    export ANTHROPIC_BASE_URL="${CLAUDE_FALLBACK_LOCAL_URL:-http://127.0.0.1:8080}"
    echo "[stack-review] OFClient repo: routing synthesis to local qwen ($ANTHROPIC_BASE_URL); set GC_MPR_FORCE_CLOUD=1 to override" >&2
fi

# When GC_MPR_STACK_SYNTHESIS_MOCK is set, skip the LLM call and use the
# fixture file. Tests exercise the cache + parse + write path without
# spending tokens.
if [[ -n "${GC_MPR_STACK_SYNTHESIS_MOCK:-}" ]]; then
    if [[ ! -s "$GC_MPR_STACK_SYNTHESIS_MOCK" ]]; then
        echo "[stack-review] GC_MPR_STACK_SYNTHESIS_MOCK points at missing/empty file: $GC_MPR_STACK_SYNTHESIS_MOCK" >&2
        exit 8
    fi
    cp "$GC_MPR_STACK_SYNTHESIS_MOCK" "$SYNTH_OUT"
    echo "[stack-review] (mock) using fixture synthesis output from $GC_MPR_STACK_SYNTHESIS_MOCK" >&2
else
    # mpr_timeout_reap, not a bare `timeout` (gm-7fad27): a real agentic
    # claude-fallback call, same reasoning as review-pr.sh's synthesis call.
    mpr_timeout_reap "$SYNTHESIS_TIMEOUT_SECONDS" "" -- \
        env CLAUDE_FALLBACK_MODE="${CLAUDE_FALLBACK_MODE:-local}" \
        claude-fallback --dangerously-skip-permissions -p --output-format text \
            --model "$SYNTHESIS_MODEL" \
        < "$SYNTH_IN" \
        > "$SYNTH_OUT" 2> "$SYNTH_ERR" || {
            echo "[stack-review] stack synthesis call failed; see $SYNTH_ERR" >&2
            cat "$SYNTH_ERR" >&2 || true
            exit 9
        }
fi

if [[ ! -s "$SYNTH_OUT" ]]; then
    echo "[stack-review] synthesis produced no output" >&2
    exit 9
fi

# ---------------- parse + cache ----------------

VERDICT_FILE="$WORK_DIR/verdict.json"
python3 "$LIB" parse \
    --members "$MEMBERS_FILE" \
    --output "$SYNTH_OUT" \
    > "$VERDICT_FILE"

# Stamp the verdict with cache-provenance metadata for the publish step.
# We also fold each member's run_dir into _meta.members so downstream
# consumers (phase 2b's run-pr.sh stack-aware path) can locate the run dir
# for any PR in the stack without re-discovering it via timestamp sort.
jq --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
   --arg key "$CACHE_KEY" \
   --arg repo "$REPO_FULL" \
   --argjson stack_id "$STACK_ID" \
   --arg synth_model "$SYNTHESIS_MODEL" \
   --slurpfile members "$MEMBERS_FILE" \
   --slurpfile run_dirs "$RUN_DIRS_FILE" \
   '. + {
       _meta: {
           created_at: $ts,
           cache_key: $key,
           repo: $repo,
           stack_id: $stack_id,
           synthesis_model: $synth_model,
           members: ($members[0] | map(. + {run_dir: ($run_dirs[0][(.number | tostring)] // "")}))
       }
   }' "$VERDICT_FILE" > "$VERDICT_FILE.tmp"
mv -f "$VERDICT_FILE.tmp" "$VERDICT_FILE"

# Write through the lib so the cache layout stays single-sourced.
python3 "$LIB" --state-root "$STATE_ROOT" cache-put \
    --repo "$REPO_FULL" --stack-id "$STACK_ID" --key "$CACHE_KEY" \
    < "$VERDICT_FILE" \
    > /dev/null

# Extract stack-wide fix_plan, contributor_draft, top_findings, test_coverage
# and disagreement_notes once before the patch loop (gm-83eaei). These mirror
# the fields review-pr.sh pulls from its own per-PR synthesis for
# review-summary.md; here they come from the stack verdict instead, since the
# stack synthesis — not any single member's — is the unit of judgement.
SYNTH_FIX_PLAN="$(jq -r '.fix_plan // ""' "$VERDICT_FILE")"
SYNTH_CONTRIBUTOR_DRAFT="$(jq -r '.contributor_draft // ""' "$VERDICT_FILE")"
SYNTH_TOP_FINDINGS="$(jq -r '.top_findings // ""' "$VERDICT_FILE")"
SYNTH_TEST_COVERAGE="$(jq -r '.test_coverage // ""' "$VERDICT_FILE")"
SYNTH_DISAGREEMENT_NOTES="$(jq -r '.disagreement_notes // ""' "$VERDICT_FILE")"
SYNTH_STACK_MEMBERS="$(jq -r '[._meta.members[].number] | map("#" + (. | tostring)) | join(", ")' "$VERDICT_FILE")"
SYNTH_HAS_FIX_PLAN="false"
_fp_norm="$(printf '%s\n' "$SYNTH_FIX_PLAN" | sed '/^[[:space:]]*$/d' | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
[[ -n "$_fp_norm" && "$_fp_norm" != "none" ]] && SYNTH_HAS_FIX_PLAN="true"

# Stack-wide ambiguity object (gm-rah973). The stack synthesis is the unit of
# judgement here, so trigger #1 (its scope/intent self-flag) is the stack
# signal; the 3-reviewer straddle (trigger #2) is per-PR and not modelled at
# the stack level, so reviewer categories are passed empty. Computed via the
# shared lib so the `.ambiguity` shape matches the per-PR path exactly, then
# overlaid onto every member below (stack synthesis supersedes per-PR synthesis).
SYNTH_AMBIGUOUS="$(jq -r '.ambiguous // "no"' "$VERDICT_FILE")"
SYNTH_AMBIGUITY_LINE="$(jq -r '.ambiguity_line // ""' "$VERDICT_FILE")"
SYNTH_CONFIDENCE="$(jq -r '.confidence // ""' "$VERDICT_FILE")"
ambiguity_signals_json \
    "$SYNTH_AMBIGUOUS" "$SYNTH_AMBIGUITY_LINE" "$SYNTH_CONFIDENCE" "" "" "" \
    > "$WORK_DIR/stack-ambiguity.json" \
    || printf '%s\n' '{"enabled":false,"escalate":false,"reason":"","triggers":[]}' > "$WORK_DIR/stack-ambiguity.json"

# Patch each member's review-decision.json with the stack-derived
# sub-verdict (gm-b2hf31 phase 2b). When stack-review refreshed the intake
# for a member, the intake-only short-circuit in review-pr.sh wrote a stub
# review-decision.json with category="intake-only"; now that the stack
# synthesis exists, replace the stub category with the per-PR sub-verdict
# and stamp cache provenance so run-pr.sh can detect+trust the override.
# If the run dir was reused from a prior (full) review-pr run, we still
# overlay the sub-verdict — synthesis seen-in-isolation is exactly the
# thing the stack-wide synthesis is supposed to supersede.
# Also write synthesis artifacts (fix-plan.md, synthesis-output.md,
# gh-review-body.md) so run-pr.sh dispatch finds them in the expected places.
while IFS=$'\t' read -r pr_num run_dir sub_cat sub_source sub_cpc; do
    [[ -z "$pr_num" || -z "$run_dir" || ! -d "$run_dir" ]] && continue
    [[ -f "$run_dir/review-decision.json" ]] || continue

    # CodeQL / docs-render post-synthesis vetoes (gm-moc1cj). Must run BEFORE
    # the jq patch below, against $sub_cat — the real stack-derived category,
    # not the "intake-only" stub category still on disk. Each function reads
    # only this member's OWN already-on-disk precheck artifacts
    # ($run_dir/codeql-alerts.json, $run_dir/docs-render.json — both written
    # by review-pr.sh's prechecks before the intake-only short-circuit exits,
    # so both are guaranteed present here) and sets its own CODEQL_VETO_*/
    # DOCS_RENDER_VETO_* globals, consumed by the jq call right below.
    mpr_codeql_veto "$run_dir" "$sub_cat"
    mpr_docs_render_veto "$run_dir" "$sub_cat"

    # Patch review-decision.json: category + stack metadata + has_fix_plan +
    # stack-wide ambiguity (overlays any per-PR ambiguity; stack synthesis is
    # authoritative for the stack) + codeql/docs_render (gm-moc1cj — same
    # shape review-pr.sh's own stamp writes, so run-pr.sh's consult-only
    # reads at .codeql.veto_applied / .docs_render.veto_applied behave
    # identically regardless of which review path produced this run).
    #
    # gm-z7bfq: critical_path_change is patched here too, and MUST be — it is
    # the only chance this field gets on a stack member. The intake-only
    # short-circuit that produced this stub (review-pr.sh, GC_MPR_INTAKE_ONLY=1)
    # exits long before the per-PR synthesis parse that normally writes it, so
    # without this line every stacked PR reaches the arch gate with no
    # critical_path_change at all. On an M4 surface that gate reads the absence
    # as "the ensemble never answered" and exits 69 — and the re-run lands right
    # back here, because the absence was structural rather than a flaky model.
    # Measured over all 2558 runs on disk: 18/18 live "absent" non-deferred
    # decisions were stack members, and 0 were a synthesis that dropped the
    # section. Recorded as "" when the synthesizer did not answer for this PR:
    # that is the honest value, and the gate is entitled to re-run on it.
    # Keep in lockstep with VALID_CRITICAL_PATH in stack-synthesis-lib.py.
    jq --arg cat "$sub_cat" \
       --arg source "$sub_source" \
       --arg cpc "$sub_cpc" \
       --arg cache_key "$CACHE_KEY" \
       --argjson stack_id "$STACK_ID" \
       --argjson has_fix_plan "$SYNTH_HAS_FIX_PLAN" \
       --slurpfile ambiguity "$WORK_DIR/stack-ambiguity.json" \
       --arg codeql_veto "$CODEQL_VETO_APPLIED" \
       --arg codeql_veto_reason "$CODEQL_VETO_REASON" \
       --arg codeql_veto_scope "$CODEQL_VETO_SCOPE" \
       --arg docs_render_veto "$DOCS_RENDER_VETO_APPLIED" \
       --arg docs_render_veto_reason "$DOCS_RENDER_VETO_REASON" \
       --slurpfile codeql "$run_dir/codeql-alerts.json" \
       --slurpfile docs_render "$run_dir/docs-render.json" \
       '. + {
           category: $cat,
           stack_sub_verdict: true,
           stack_sub_verdict_source: $source,
           stack_id: $stack_id,
           stack_cache_key: $cache_key,
           has_fix_plan: $has_fix_plan,
           critical_path_change: $cpc,
           ambiguity: $ambiguity[0],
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
           }
       }' "$run_dir/review-decision.json" > "$run_dir/review-decision.json.tmp"
    mv -f "$run_dir/review-decision.json.tmp" "$run_dir/review-decision.json"

    # Flip runner-status.json's phase to "completed" (gm-voos0 Bug A). Must
    # run AFTER the veto patch above, never before: order-review-queue.py's
    # adoptable_run_for() gates adoption on phase=="completed" alone, so
    # flipping it first would make a veto-blind verdict adoptable — including
    # a future auto-merge category actually merging past a real open alert.
    # review-pr.sh's own write_runner_status (intake-only short-circuit) left
    # this file on disk with phase="intake-only" (or, on a reused prior-run
    # run_dir, whatever phase that run last wrote); we only ever touch
    # .phase, preserving the real per-model qwen/claude/codex statuses
    # already recorded — stack-review.sh's process never ran those models
    # itself and has no values of its own to write. Without this, every
    # stack member is permanently stuck "intake-only" and order-review-
    # queue.py can never adopt its (now-correct, now-veto-checked) verdict.
    jq '.phase = "completed"' "$run_dir/runner-status.json" > "$run_dir/runner-status.json.tmp"
    mv -f "$run_dir/runner-status.json.tmp" "$run_dir/runner-status.json"

    # Write review-summary.md (gm-83eaei). Same template review-pr.sh uses,
    # except Decision is this member's own sub-verdict ($sub_cat, from the
    # loop var above) while Confidence/Top Findings/Test Coverage/Fix Plan/
    # Disagreement Notes are the stack-wide values extracted once above —
    # properties of the stack synthesis as a whole, not of any one member.
    # Ensemble/model status and author come back out of this member's own
    # (just-patched) review-decision.json. Without this file, run-pr.sh's
    # mpr_fx_run_once() does an unconditional `cat` on review-summary.md
    # under `set -euo pipefail` and hard-crashes the whole script the first
    # time a stack member reaches the fix executor.
    IFS=$'\t' read -r sub_author sub_ensemble sub_qwen sub_claude sub_codex \
        < <(jq -r '[.author_login // "unknown", .ensemble_state // "",
                    .models.qwen.status // "", .models.claude.status // "",
                    .models.codex.status // ""] | @tsv' "$run_dir/review-decision.json")
    {
        echo "# Review Summary (stack sub-verdict)"
        echo
        echo "- Decision: \`$sub_cat\`"
        echo "- Confidence: \`$SYNTH_CONFIDENCE\`"
        echo "- Ensemble: $sub_ensemble (qwen=$sub_qwen, claude=$sub_claude, codex=$sub_codex)"
        echo "- Author: ${sub_author:-unknown}"
        echo "- Repo: \`$REPO_FULL\`  PR: #$pr_num"
        echo "- Stack: #$STACK_ID ($TOPOLOGY) — members: $SYNTH_STACK_MEMBERS"
        echo
        echo "## Top Findings"
        printf '%s\n' "$SYNTH_TOP_FINDINGS"
        echo
        echo "## Test Coverage"
        printf '%s\n' "$SYNTH_TEST_COVERAGE"
        echo
        if [[ "$SYNTH_HAS_FIX_PLAN" == "true" ]]; then
            echo "## Fix Plan"
            printf '%s\n' "$SYNTH_FIX_PLAN"
            echo
        fi
        if [[ -n "$(printf '%s\n' "$SYNTH_DISAGREEMENT_NOTES" | sed '/^[[:space:]]*$/d')" \
              && "$(printf '%s' "$SYNTH_DISAGREEMENT_NOTES" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" != "none" ]]; then
            echo "## Disagreement Notes"
            printf '%s\n' "$SYNTH_DISAGREEMENT_NOTES"
            echo
        fi
    } > "$run_dir/review-summary.md"

    # Copy stack synthesis output so run-pr.sh dispatch can read it.
    cp "$SYNTH_OUT" "$run_dir/synthesis-output.md"

    # Write fix-plan.md (empty stub when no real fix plan so run-pr.sh has
    # the file present regardless).
    if [[ "$SYNTH_HAS_FIX_PLAN" == "true" ]]; then
        printf '%s\n' "$SYNTH_FIX_PLAN" > "$run_dir/fix-plan.md"
    else
        : > "$run_dir/fix-plan.md"
    fi

    # Write contributor-draft.md and gh-review-body.md from synthesis
    # contributor draft so publish-review has a body file to post.
    if [[ -n "$(printf '%s\n' "$SYNTH_CONTRIBUTOR_DRAFT" | sed '/^[[:space:]]*$/d')" ]]; then
        printf '%s\n' "$SYNTH_CONTRIBUTOR_DRAFT" > "$run_dir/contributor-draft.md"
        printf '%s\n' "$SYNTH_CONTRIBUTOR_DRAFT" > "$run_dir/gh-review-body.md"
    fi
done < <(jq -r '
    ._meta.members[] as $m
    | ($m.number | tostring) as $n
    | [$n, $m.run_dir, (.per_pr[$n].category // .stack_category), (.per_pr[$n].source // "stack-category"),
       (.per_pr[$n].critical_path_change // "")]
    | @tsv
' "$VERDICT_FILE")

# Also drop the full input/output for human inspection alongside the cache.
ART_DIR="$(dirname "$CACHE_PATH")"
cp "$SYNTH_IN"  "$ART_DIR/stack-synthesis-input.md"
cp "$SYNTH_OUT" "$ART_DIR/stack-synthesis-output.md"

echo "[stack-review] stack_category=$(jq -r '.stack_category' "$VERDICT_FILE")  confidence=$(jq -r '.confidence' "$VERDICT_FILE")" >&2
echo "[stack-review] per-PR sub-verdicts:" >&2
jq -r '.per_pr | to_entries[] | "  #\(.key): \(.value.category) (\(.value.source))"' "$VERDICT_FILE" >&2

echo "$CACHE_PATH"
