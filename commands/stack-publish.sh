#!/usr/bin/env bash
#
# stack-publish.sh — vibe-maintainer bottom-up stack merge walker.
# gm-b2hf31 phase 3a (manual pilot, linear) + 3c part-2 (tree/branching).
#
# Reads the stack synthesis cache written by stack-review.sh and walks the
# stack from the bottom up, invoking publish-review.sh per member with the
# stack-derived sub-verdict.
#
# Topology: GitHub PRs have exactly ONE base ref each, so a connected
# component of PRs by base→head matching is always a TREE (single-parent
# DAG). The walker handles both shapes:
#   - Linear chain: A ← B ← C — bottom merges, top follows
#   - Branching tree: A ← {B, C}; B ← D — each subtree is independent
#
# A held member (request-changes / CONFLICTING / non-publishable category
# / not-merged-after-publish) holds its OWN subtree (the member + its
# descendants), but does NOT block siblings or independent subtrees. This
# is the "ship what you can, only reject what you have to reject" rule
# from gm-b2hf31's done-when #3 / rule #5.
#
# Manual invocation (not yet wired into the queue — queue auto-trigger is
# phase 3c part-1, on hold pending operator opt-in). Live invocation
# requires GC_MPR_STACK_PUBLISH_ENABLED=1 so accidental runs can't trigger
# merges; --dry-run bypasses the gate and exercises the orchestration
# without touching GitHub.
#
# Constraints (documented behavior, NOT bugs):
#   - Authorship preservation (Co-Authored-By scrubbing) is handled by
#     publish-review.sh's authorship-check helper (phase 3b shipped).
#   - Base-ref retargeting after each successful merge is ON by default
#     (--no-retarget to disable). publish-review.sh uses
#     --delete-branch=false, so GitHub's auto-retarget does NOT fire;
#     without explicit retargeting a child PR would merge into its parent's
#     head branch instead of the stack's destination.
#   - Malformed stacks (multiple roots, cycle, detached member) are
#     refused with exit 6 — those shapes indicate a stale cache or a
#     contributor mid-rebase, neither of which is safe to merge through.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/stack-synthesis-lib.py"
# Shared stack-shape classifier (single source of truth with stack-review.sh).
source "$PACK_DIR/scripts/stack-topology-lib.sh"

usage() {
    cat <<'EOF'
Usage:
  gc maintainer-pr-review stack-publish --pr <number> --repo <owner/repo>
                                        [--dry-run]
                                        [--force-stack-review]
                                        [--no-retarget]

Walks the stack containing --pr bottom-to-top, invoking publish-review per
member with the stack-derived sub-verdict. Auto-invokes stack-review if no
cache exists yet.

  --dry-run             pass --dry-run to publish-review for each member;
                        bypasses the GC_MPR_STACK_PUBLISH_ENABLED gate.
                        No GitHub state changes.
  --force-stack-review  pass --force to the underlying stack-review even if
                        a cache exists. Useful when the operator wants a
                        fresh synthesis read.
  --no-retarget         skip explicit base-ref retargeting after each merge.
                        Default behavior retargets each next member's base
                        to the bottom-of-stack base ref (typically main) so
                        the subsequent merge goes to the right branch.

Live invocations REQUIRE GC_MPR_STACK_PUBLISH_ENABLED=1. Without it (and
without --dry-run) the command exits 10 with a clear message.

Output:
  stdout — path to stack-publish-result.json (sibling of the cache file)
  stderr — per-member progress and walk-stop reason

Exit codes:
  0   walk completed (every member processed; each one merged or held with
      a recorded reason — held subtrees do not block siblings)
  2   usage / argument error
  3   repo is not in maintained scope
  4   --pr is not in the repo's open PR set
  5   PR is a standalone (stack size 1) — use run-pr / publish-review
  6   malformed stack shape (multiple roots, cycle, or detached member);
      cache is likely stale or a contributor is mid-rebase
  7   underlying stack-review invocation failed
  8   cache file exists but is malformed (missing fields)
  9   publish-review invocation failed for a member
  10  live invocation without GC_MPR_STACK_PUBLISH_ENABLED=1 (and not --dry-run)
EOF
}

PR_ARG=""
REPO_ARG=""
DRY_RUN="false"
FORCE_STACK_REVIEW="false"
NO_RETARGET="false"
ARTIFACT_ROOT="${ARTIFACT_ROOT:-.gc/maintainer-pr-review}"
STATE_ROOT="${STATE_ROOT:-.gc/state/maintainer-pr-review}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pr) PR_ARG="${2:-}"; shift 2 ;;
        --repo) REPO_ARG="${2:-}"; shift 2 ;;
        --dry-run) DRY_RUN="true"; shift ;;
        --force-stack-review) FORCE_STACK_REVIEW="true"; shift ;;
        --no-retarget) NO_RETARGET="true"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[[ -n "$PR_ARG"   ]] || { echo "--pr is required" >&2; exit 2; }
[[ -n "$REPO_ARG" ]] || { echo "--repo is required" >&2; exit 2; }
[[ "$PR_ARG" =~ ^[0-9]+$ ]] || { echo "--pr must be a number" >&2; exit 2; }

REPO_FULL="$REPO_ARG"
ENTRY_PR="$PR_ARG"

# ---------------- gate ----------------
# The default-off gate is the whole reason this exists as a separate command:
# stack-aware merges are new and high-blast-radius. The operator must opt in
# per invocation. --dry-run bypasses because there's no merge to gate against.
if [[ "$DRY_RUN" != "true" && "${GC_MPR_STACK_PUBLISH_ENABLED:-0}" != "1" ]]; then
    cat >&2 <<EOF
[stack-publish] live merges are gated. Set GC_MPR_STACK_PUBLISH_ENABLED=1
                to enable, or pass --dry-run to exercise orchestration
                without touching GitHub.
EOF
    exit 10
fi

# ---------------- maintained-repo entry gate ----------------
POLICY_JSON="$(python3 "$PACK_DIR/scripts/repo-policy.py" "$REPO_FULL")"
IS_DENIED_REPO="$(jq -r '.is_denied_repo // false' <<<"$POLICY_JSON")"
if [[ "$IS_DENIED_REPO" == "true" ]]; then
    echo "[stack-publish] $REPO_FULL is in the mpr DENY_REPOS list — refusing entirely (override does NOT bypass deny)." >&2
    exit 4
fi
IS_MAINTAINED_REPO="$(jq -r '.is_maintained_repo // false' <<<"$POLICY_JSON")"
if [[ "$IS_MAINTAINED_REPO" != "true" && "${GC_MPR_ALLOW_UNMAINTAINED:-0}" != "1" ]]; then
    echo "[stack-publish] $REPO_FULL is not in maintained scope; refusing." >&2
    exit 3
fi

# ---------------- discover the stack ----------------
# Re-use detect_stacks via the same path stack-review.sh uses, so the two
# commands always agree on what "the stack" is for a given entry PR.

WORK_DIR="$(mktemp -d -t mpr-stack-publish.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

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
# Same per-repo stack_detection mode as the queue + stack-review, so all three
# agree on "the stack" — including dotted-branch flattened stacks (gm-b2hf31)
# and lane exclusions from that same grouping (gm-83eaei).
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
    echo "[stack-publish] $(jq -r '.error' <<<"$STACK_JSON")" >&2
    exit 4
fi

STACK_ID="$(jq -r '.stack_id' <<<"$STACK_JSON")"
STACK_SIZE="$(jq -r '.size' <<<"$STACK_JSON")"

if [[ "$STACK_SIZE" -lt 2 ]]; then
    echo "[stack-publish] PR #$ENTRY_PR is a standalone PR (stack size 1); use run-pr/publish-review." >&2
    exit 5
fi

# ---------------- topology classification ----------------
# A multi-member stack reaches here from detect_stacks as one of two
# well-formed shapes:
#
#   base_head  — members chained by base→head refs (B.base_ref == A.head_ref).
#                Exactly ONE root (a member whose base_ref isn't any member's
#                head_ref). May branch into a tree; each subtree is walked
#                independently. This is the original shape.
#
#   flattened  — every member sits on the default branch (no member's base_ref
#                is any member's head_ref, so EVERY member is a "root"), grouped
#                by detect_stacks's dotted-branch pass (gm-b2hf31): shared author
#                + positional "<root>.<N>" branch naming, ordered by N.
#                quad341's gascity stacks are this shape. There is no base→head
#                chain to walk — ordering comes from the detect_stacks
#                `position`, and members need NO retarget (they already sit on
#                the destination branch, so the linear base→head retarget the
#                base_head walk performs would be both unnecessary and wrong).
#
# detect_stacks only ever emits these two shapes for a multi-member component:
# a base→head component has exactly one transitive root; a dotted component is
# all-roots by construction (and these never mix within one stack_id — the
# dotted pass only regroups PRs the base→head pass left standalone). Anything
# else — some-but-not-all roots, a self-loop, or a member unreachable from the
# root — means a stale cache or a contributor mid-rebase, so we refuse (exit 6)
# rather than merge through a shape we don't understand.
TOPOLOGY="$(classify_stack_topology "$STACK_JSON")"

case "$TOPOLOGY" in
    base_head)
        # Confirm the single-rooted component is a clean tree (no cycle, no
        # detached member): BFS from the unique root and count reachable.
        SHAPE_CHECK="$(jq -r '
            (.members | map({key: .head_ref, value: .number}) | from_entries) as $by_head
            | (.members | map(.number)) as $all_nums
            | (.members | map(select(($by_head[.base_ref] // null) == null) | .number)) as $roots
            | ($all_nums | map({key: (.|tostring), value: []}) | from_entries) as $empty
            | (.members | reduce .[] as $m ($empty;
                ($by_head[$m.base_ref] // null) as $p
                | if $p != null and $p != $m.number then
                    .[$p|tostring] |= (. + [$m.number])
                  else . end
              )) as $children
            | ($roots[0]) as $r
            | (reduce range(0; $all_nums | length) as $_ ({reached: [$r], frontier: [$r]};
                (.frontier | map($children[. | tostring][]) | unique) as $next
                | (.reached + $next | unique) as $reach
                | if ($next | length) == 0 then . | .frontier = [] else . | .reached = $reach | .frontier = $next end
              )) as $bfs
            | if ($bfs.reached | length) != ($all_nums | length) then "detached_or_cycle" else "tree" end
        ' <<<"$STACK_JSON")"
        if [[ "$SHAPE_CHECK" != "tree" ]]; then
            echo "[stack-publish] stack $STACK_ID has malformed base→head shape: detached member or cycle (not all members reachable from root). Refusing — cache is likely stale or contributor is mid-rebase." >&2
            exit 6
        fi
        ;;
    flattened)
        # detect_stacks renumbers dotted positions to a contiguous 0..n-1
        # sequence; verify that here. A gap or duplicate means a detection bug
        # or a tampered cache, and the position-ordered walk below relies on
        # every non-bottom member having exactly one predecessor (position-1).
        POS_CHECK="$(jq -r '
            (.members | map(.position) | sort) as $pos
            | (.members | length) as $n
            | if $pos == [range(0; $n)] then "ok" else "bad_positions" end
        ' <<<"$STACK_JSON")"
        if [[ "$POS_CHECK" != "ok" ]]; then
            echo "[stack-publish] flattened stack $STACK_ID has non-contiguous positions; refusing (detection bug or tampered cache)." >&2
            exit 6
        fi
        echo "[stack-publish] stack $STACK_ID is flattened (all members on the default branch); ordering by detect_stacks position, retarget disabled." >&2
        ;;
    self_loop)
        echo "[stack-publish] stack $STACK_ID has malformed shape: self-loop in base→head (a member's base_ref matches its own head_ref). Refusing — cache is likely stale or contributor is mid-rebase." >&2
        exit 6
        ;;
    *)
        # "<k>_roots" — a mix of base→head edges and disconnected roots: not a
        # single tree, not an all-roots flattened stack. Ambiguous bottom.
        echo "[stack-publish] stack $STACK_ID has malformed shape: multiple roots ($TOPOLOGY) — bottom is ambiguous. Refusing — cache is likely stale or contributor is mid-rebase." >&2
        exit 6
        ;;
esac

# Detect whether this stack is linear or branching for reporting / log
# clarity. A linear chain has every node with at most one child.
WALK_SHAPE="$(jq -r '
    (.members | map({key: .head_ref, value: .number}) | from_entries) as $by_head
    | [.members[] | select(($by_head[.base_ref] // null) != null) | $by_head[.base_ref]] as $parents
    | ($parents | group_by(.) | map(length) | max // 0) as $max_children
    | if $max_children > 1 then "tree" else "linear" end
' <<<"$STACK_JSON")"

echo "[stack-publish] stack_id=$STACK_ID size=$STACK_SIZE entry=#$ENTRY_PR shape=$WALK_SHAPE topology=$TOPOLOGY dry_run=$DRY_RUN" >&2

# Materialize members for cache-key computation.
MEMBERS_FILE="$WORK_DIR/members.json"
jq -c '.members' <<<"$STACK_JSON" > "$MEMBERS_FILE"

CACHE_KEY="$(python3 "$LIB" key --repo "$REPO_FULL" --stack-id "$STACK_ID" --members "$MEMBERS_FILE")"
CACHE_PATH="$(python3 "$LIB" --state-root "$STATE_ROOT" path \
    --repo "$REPO_FULL" --stack-id "$STACK_ID" --key "$CACHE_KEY")"

# ---------------- ensure cache exists ----------------
# Auto-invoke stack-review if no cache (or --force-stack-review). This makes
# stack-publish a one-command operator workflow.

need_review="false"
if [[ ! -f "$CACHE_PATH" ]]; then
    need_review="true"
    review_reason="no cache for current head_oids"
elif [[ "$FORCE_STACK_REVIEW" == "true" ]]; then
    need_review="true"
    review_reason="--force-stack-review"
fi

if [[ "$need_review" == "true" ]]; then
    echo "[stack-publish] auto-invoking stack-review ($review_reason)" >&2
    # Use the configurable command path so tests can stub the dispatcher.
    # Default is the real `gc maintainer-pr-review stack-review`.
    STACK_REVIEW_CMD="${GC_MPR_STACK_REVIEW_CMD:-gc maintainer-pr-review stack-review}"
    extra_args=()
    [[ "$FORCE_STACK_REVIEW" == "true" ]] && extra_args+=(--force)
    # shellcheck disable=SC2086
    if ! $STACK_REVIEW_CMD --pr "$ENTRY_PR" --repo "$REPO_FULL" "${extra_args[@]}" >"$WORK_DIR/stack-review.out" 2>"$WORK_DIR/stack-review.err"; then
        echo "[stack-publish] underlying stack-review failed; see output:" >&2
        cat "$WORK_DIR/stack-review.err" >&2
        exit 7
    fi
    # Re-resolve cache path in case the head_oids changed during review (rare
    # but possible if a contributor pushed between our gh-list and synthesis).
    if [[ ! -f "$CACHE_PATH" ]]; then
        echo "[stack-publish] stack-review completed but cache still missing at $CACHE_PATH" >&2
        exit 7
    fi
fi

[[ -f "$CACHE_PATH" ]] || { echo "[stack-publish] cache missing: $CACHE_PATH" >&2; exit 8; }

# ---------------- validate cache shape ----------------
# A malformed cache (missing _meta.members or per_pr) is unrecoverable here —
# we'd silently skip everything. Surface it loudly.

cache_members_count="$(jq -r '._meta.members | length // 0' "$CACHE_PATH" 2>/dev/null || echo "0")"
if [[ "$cache_members_count" != "$STACK_SIZE" ]]; then
    echo "[stack-publish] cache _meta.members count ($cache_members_count) != live stack size ($STACK_SIZE) — stale cache?" >&2
    echo "[stack-publish] try: gc maintainer-pr-review stack-publish --pr $ENTRY_PR --repo $REPO_FULL --force-stack-review" >&2
    exit 8
fi

per_pr_present="$(jq -r '.per_pr // {} | length' "$CACHE_PATH")"
if [[ "$per_pr_present" -lt 1 ]]; then
    echo "[stack-publish] cache has no per_pr verdicts; malformed" >&2
    exit 8
fi

# ---------------- walk bottom-to-top ----------------

RESULT_FILE="$(dirname "$CACHE_PATH")/stack-publish-result.json"
WALK_RECORDS="$WORK_DIR/walk.jsonl"
: > "$WALK_RECORDS"

MERGED_COUNT=0
HELD_COUNT=0
STOP_REASON=""
PUBLISH_CMD="${GC_MPR_PUBLISH_REVIEW_CMD:-gc maintainer-pr-review publish-review}"

BOTTOM_BASE_REF="$(jq -r '._meta.members[0].base_ref // empty' "$CACHE_PATH")"
[[ -n "$BOTTOM_BASE_REF" ]] || BOTTOM_BASE_REF="$(jq -r '.members[0].base_ref' <<<"$STACK_JSON")"

# Walk each member by position. The cache writes _meta.members already sorted
# bottom-first (stack-review.sh sorts by position before persisting), so we
# iterate as-is.

# Read positions/numbers into parallel arrays via process substitution to
# preserve loop state (a piped while-loop runs in a subshell and loses our
# counters).
MEMBER_NUMBERS=()
MEMBER_POSITIONS=()
MEMBER_RUN_DIRS=()
MEMBER_CATEGORIES=()
MEMBER_BASE_REFS=()
MEMBER_HEAD_REFS=()
MEMBER_PARENT_NUMS=()  # "" for the bottom (root); pr-number of parent otherwise

while IFS=$'\t' read -r pr_num position run_dir base_ref head_ref category parent_num; do
    MEMBER_NUMBERS+=("$pr_num")
    MEMBER_POSITIONS+=("$position")
    MEMBER_RUN_DIRS+=("$run_dir")
    MEMBER_CATEGORIES+=("$category")
    MEMBER_BASE_REFS+=("$base_ref")
    MEMBER_HEAD_REFS+=("$head_ref")
    MEMBER_PARENT_NUMS+=("$parent_num")
# Parent derivation depends on topology:
#   base_head — parent is the member whose head_ref this member's base_ref
#               points at (the base→head edge).
#   flattened — there are no base→head edges (all members sit on the default
#               branch), so the parent is the immediately-lower member by
#               position. This preserves bottom-to-top ordering and lets a hold
#               cascade up the chain exactly as it does for a linear base→head
#               stack; the bottom (position 0) gets no parent.
done < <(jq -r --arg topology "$TOPOLOGY" '
    (._meta.members | map({key: .head_ref, value: .number}) | from_entries) as $by_head
    | (._meta.members | map({key: (.position | tostring), value: .number}) | from_entries) as $by_pos
    | ._meta.members[] as $m
    | ($m.number | tostring) as $n
    | (if $topology == "flattened"
         then ($by_pos[(($m.position - 1) | tostring)] // "")
         else ($by_head[$m.base_ref] // "")
       end) as $parent
    | [
        $m.number,
        $m.position,
        ($m.run_dir // ""),
        ($m.base_ref // ""),
        ($m.head_ref // ""),
        (.per_pr[$n].category // .stack_category // "request-changes"),
        $parent
      ]
    | @tsv
' "$CACHE_PATH")

record_member() {
    local pr_num="$1" position="$2" category="$3" run_dir="$4" \
          mergeable="$5" publish_status="$6" publish_merged="$7" \
          publish_result_path="$8" held="$9" hold_reason="${10}" \
          parent_num="${11:-}" held_by_ancestor="${12:-}"
    local parent_arg merge_state
    if [[ -n "$parent_num" ]]; then
        parent_arg="--argjson"
    else
        # jq's --argjson rejects ""; use --arg and emit null in the body.
        parent_arg="--arg"
    fi
    if [[ "$publish_merged" == "true" ]]; then
        merge_state="true"
    else
        merge_state="false"
    fi
    jq -n \
        --argjson number "$pr_num" \
        --argjson position "$position" \
        --arg category "$category" \
        --arg run_dir "$run_dir" \
        --arg mergeable "$mergeable" \
        --arg publish_status "$publish_status" \
        --arg merged "$merge_state" \
        --arg publish_result_path "$publish_result_path" \
        --arg held "$held" \
        --arg hold_reason "$hold_reason" \
        $parent_arg parent_num "${parent_num:-null-sentinel}" \
        --arg held_by_ancestor "$held_by_ancestor" \
        '{
            number: $number,
            position: $position,
            category: $category,
            run_dir: $run_dir,
            mergeable_at_publish: $mergeable,
            publish_status: $publish_status,
            merged: ($merged == "true"),
            publish_result_path: $publish_result_path,
            held: ($held == "true"),
            hold_reason: $hold_reason,
            parent_num: (if ($parent_num | type) == "string" and $parent_num == "null-sentinel" then null else $parent_num end),
            held_by_ancestor: (if $held_by_ancestor == "" then null else ($held_by_ancestor | tonumber) end)
        }' >> "$WALK_RECORDS"
}

is_publishable_category() {
    case "$1" in
        auto-merge|fix-merge|cherry-pick) return 0 ;;
        *) return 1 ;;
    esac
}

mergeable_now() {
    local pr_num="$1"
    gh pr view -R "$REPO_FULL" "$pr_num" --json mergeable --jq '.mergeable' 2>/dev/null || echo "UNKNOWN"
}

# Walk state — subtree-scoped, not whole-walk-scoped:
#   HELD[pr_num]=true        — this member held; its descendants must hold too
#   MERGED_HEAD[pr_num]=ref  — this member merged; record its head_ref so its
#                              children can retarget from this ref → BOTTOM_BASE_REF
# STOP_REASON keeps the FIRST hold reason for top-level result reporting
# (backwards compat with the linear-only result schema).
declare -A HELD
declare -A MERGED_HEAD

for i in "${!MEMBER_NUMBERS[@]}"; do
    pr_num="${MEMBER_NUMBERS[$i]}"
    position="${MEMBER_POSITIONS[$i]}"
    run_dir="${MEMBER_RUN_DIRS[$i]}"
    category="${MEMBER_CATEGORIES[$i]}"
    base_ref="${MEMBER_BASE_REFS[$i]}"
    head_ref="${MEMBER_HEAD_REFS[$i]}"
    parent_num="${MEMBER_PARENT_NUMS[$i]}"

    mark_held() {
        local reason="$1"
        HELD[$pr_num]="true"
        if [[ -z "$STOP_REASON" ]]; then
            STOP_REASON="$reason"
        fi
        HELD_COUNT=$((HELD_COUNT + 1))
    }

    # Ancestor-hold propagation: if our parent (or any ancestor — by
    # induction, parent is processed before us in position order) held,
    # we hold too. Independent subtrees are unaffected.
    if [[ -n "$parent_num" && "${HELD[$parent_num]:-}" == "true" ]]; then
        ancestor_reason="ancestor #$parent_num held"
        mark_held "$ancestor_reason"
        record_member "$pr_num" "$position" "$category" "$run_dir" \
            "" "" "false" "" "true" \
            "ancestor #$parent_num held subtree" \
            "$parent_num" "$parent_num"
        echo "[stack-publish] HOLD #$pr_num (position=$position): ancestor #$parent_num held" >&2
        continue
    fi

    if [[ -z "$run_dir" || ! -d "$run_dir" ]]; then
        reason="PR #$pr_num has no run_dir in cache (synthesis incomplete)"
        mark_held "$reason"
        record_member "$pr_num" "$position" "$category" "$run_dir" \
            "" "" "false" "" "true" "$reason" \
            "$parent_num" ""
        echo "[stack-publish] HOLD #$pr_num: $reason" >&2
        continue
    fi

    if ! is_publishable_category "$category"; then
        reason="PR #$pr_num category=$category (not publishable)"
        mark_held "$reason"
        record_member "$pr_num" "$position" "$category" "$run_dir" \
            "" "" "false" "" "true" "$reason" \
            "$parent_num" ""
        echo "[stack-publish] HOLD #$pr_num: $reason" >&2
        continue
    fi

    # Retarget BEFORE re-checking mergeable: if we don't retarget, the
    # mergeable check will reflect mergeability against the (possibly now
    # merged-into-main) parent's head branch, which can flip to a confusing
    # state. Retarget only when:
    #   - this is a base_head stack (a flattened stack's members already sit on
    #     the destination branch — there is no parent head ref to retarget off,
    #     and rewriting base=main→main would be a pointless no-op at best)
    #   - we have a parent in this stack
    #   - that specific parent actually merged (MERGED_HEAD is keyed by
    #     parent_num — in a tree, "the last merged member" is the wrong
    #     mental model; what matters is OUR parent's status)
    #   - our base still points at our parent's head ref
    if [[ "$TOPOLOGY" != "flattened" \
          && -n "$parent_num" && -n "${MERGED_HEAD[$parent_num]:-}" \
          && "$NO_RETARGET" != "true" \
          && "$base_ref" == "${MERGED_HEAD[$parent_num]}" ]]; then
        if [[ "$DRY_RUN" == "true" ]]; then
            echo "[stack-publish] (dry-run) would retarget #$pr_num: base $base_ref -> $BOTTOM_BASE_REF" >&2
        else
            echo "[stack-publish] retarget #$pr_num: base $base_ref -> $BOTTOM_BASE_REF" >&2
            gh pr edit -R "$REPO_FULL" "$pr_num" --base "$BOTTOM_BASE_REF" >/dev/null 2>&1 \
                || echo "[stack-publish] retarget warning: gh pr edit failed for #$pr_num (continuing)" >&2
        fi
    fi

    mergeable="$(mergeable_now "$pr_num")"
    echo "[stack-publish] processing #$pr_num (position=$position, category=$category, mergeable=$mergeable)" >&2

    if [[ "$mergeable" == "CONFLICTING" ]]; then
        # publish-review.sh would still post the approval body and label
        # blocked_on_rebase — but it does NOT merge. From the walker's POV
        # this is a hold for THIS subtree (the merge gate doesn't fire, so
        # this member's children can't ride). Independent subtrees keep
        # walking.
        publish_result_path=""
        publish_status=""
        publish_merged="false"

        pr_args=(--run-dir "$run_dir" --category "$category")
        [[ "$DRY_RUN" == "true" ]] && pr_args+=(--dry-run)

        # shellcheck disable=SC2086
        if ! $PUBLISH_CMD "${pr_args[@]}" >"$WORK_DIR/publish-$pr_num.out" 2>"$WORK_DIR/publish-$pr_num.err"; then
            echo "[stack-publish] publish-review failed for #$pr_num:" >&2
            cat "$WORK_DIR/publish-$pr_num.err" >&2
            exit 9
        fi
        publish_result_path="$(tail -n1 "$WORK_DIR/publish-$pr_num.out" | tr -d '[:space:]')"
        if [[ -f "$publish_result_path" ]]; then
            publish_status="$(jq -r '.status // ""' "$publish_result_path")"
            publish_merged="$(jq -r '.merged // false | tostring' "$publish_result_path")"
        fi

        reason="PR #$pr_num mergeable=CONFLICTING"
        mark_held "$reason"
        record_member "$pr_num" "$position" "$category" "$run_dir" \
            "$mergeable" "$publish_status" "$publish_merged" "$publish_result_path" \
            "true" "$reason" \
            "$parent_num" ""
        echo "[stack-publish] HOLD #$pr_num: CONFLICTING" >&2
        continue
    fi

    # Invoke publish-review for this member.
    pr_args=(--run-dir "$run_dir" --category "$category")
    [[ "$DRY_RUN" == "true" ]] && pr_args+=(--dry-run)

    # shellcheck disable=SC2086
    if ! $PUBLISH_CMD "${pr_args[@]}" >"$WORK_DIR/publish-$pr_num.out" 2>"$WORK_DIR/publish-$pr_num.err"; then
        echo "[stack-publish] publish-review failed for #$pr_num:" >&2
        cat "$WORK_DIR/publish-$pr_num.err" >&2
        exit 9
    fi

    publish_result_path="$(tail -n1 "$WORK_DIR/publish-$pr_num.out" | tr -d '[:space:]')"
    publish_status=""
    publish_merged="false"
    if [[ -f "$publish_result_path" ]]; then
        publish_status="$(jq -r '.status // ""' "$publish_result_path")"
        publish_merged="$(jq -r '.merged // false | tostring' "$publish_result_path")"
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        # In dry-run, treat as if it would have merged (so the walk continues
        # and exercises every member's path). publish-review.sh's dry-run
        # writes status=dry_run/merged=false; we record those verbatim and
        # press on regardless. Mark MERGED_HEAD so descendants follow as if
        # the merge had succeeded — exercises the retarget path in dry-run.
        record_member "$pr_num" "$position" "$category" "$run_dir" \
            "$mergeable" "$publish_status" "$publish_merged" "$publish_result_path" \
            "false" "" \
            "$parent_num" ""
        MERGED_COUNT=$((MERGED_COUNT + 1))
        MERGED_HEAD[$pr_num]="$head_ref"
        echo "[stack-publish] (dry-run) #$pr_num would publish; continuing" >&2
        continue
    fi

    if [[ "$publish_merged" == "true" ]]; then
        record_member "$pr_num" "$position" "$category" "$run_dir" \
            "$mergeable" "$publish_status" "$publish_merged" "$publish_result_path" \
            "false" "" \
            "$parent_num" ""
        MERGED_COUNT=$((MERGED_COUNT + 1))
        MERGED_HEAD[$pr_num]="$head_ref"
        echo "[stack-publish] MERGED #$pr_num" >&2
    else
        # Approved but didn't merge — auto_merge_queued, merge_failed,
        # blocked_on_rebase, or some skipped state. This subtree's
        # descendants can't ride on a non-merge; hold the subtree.
        # Siblings & independent subtrees remain unaffected.
        reason="PR #$pr_num publish_status=$publish_status (not merged)"
        mark_held "$reason"
        record_member "$pr_num" "$position" "$category" "$run_dir" \
            "$mergeable" "$publish_status" "$publish_merged" "$publish_result_path" \
            "true" "$reason" \
            "$parent_num" ""
        echo "[stack-publish] HOLD #$pr_num: $reason" >&2
    fi
done

# ---------------- assemble result ----------------

outcome="walked"
if [[ "$HELD_COUNT" -gt 0 ]]; then
    outcome="stopped"
fi

jq -s --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg repo "$REPO_FULL" \
      --argjson stack_id "$STACK_ID" \
      --argjson stack_size "$STACK_SIZE" \
      --arg cache_key "$CACHE_KEY" \
      --arg cache_path "$CACHE_PATH" \
      --arg dry_run "$DRY_RUN" \
      --arg outcome "$outcome" \
      --arg stop_reason "$STOP_REASON" \
      --argjson merged_count "$MERGED_COUNT" \
      --argjson held_count "$HELD_COUNT" \
      --arg bottom_base_ref "$BOTTOM_BASE_REF" \
      --arg no_retarget "$NO_RETARGET" \
      --arg walk_shape "$WALK_SHAPE" \
      --arg topology "$TOPOLOGY" \
      '{
          walked_at: $ts,
          repo: $repo,
          stack_id: $stack_id,
          stack_size: $stack_size,
          cache_key: $cache_key,
          cache_path: $cache_path,
          bottom_base_ref: $bottom_base_ref,
          walk_shape: $walk_shape,
          topology: $topology,
          dry_run: ($dry_run == "true"),
          retarget: ($no_retarget != "true" and $topology != "flattened"),
          outcome: $outcome,
          stop_reason: $stop_reason,
          merged_count: $merged_count,
          held_count: $held_count,
          members: .
      }' "$WALK_RECORDS" > "$RESULT_FILE"

echo "[stack-publish] outcome=$outcome merged=$MERGED_COUNT held=$HELD_COUNT" >&2
[[ -n "$STOP_REASON" ]] && echo "[stack-publish] stop_reason: $STOP_REASON" >&2

echo "$RESULT_FILE"
