#!/usr/bin/env bash
#
# stack-topology-lib.sh — shared stack-shape classifier for the
# maintainer-pr-review stack commands (gm-b2hf31).
#
# Sourced by BOTH stack-publish.sh (the merge walk) and stack-review.sh
# (the synthesis diff). They MUST agree on what shape a stack is, because
# the shape decides how each one treats it:
#
#   - stack-publish: a base_head stack walks base→head and retargets each
#     member; a flattened stack skips retarget (members already sit on the
#     default branch).
#   - stack-review: a base_head stack's cumulative top.head IS the full
#     stack diff (compare/bottom.base...top.head); a flattened stack's
#     members DIVERGE off the default branch, so the top alone is partial
#     and the full diff must be the per-member union. (This was a real,
#     SILENT incompleteness bug — the compare endpoint succeeds and returns
#     a plausible-looking diff that omits whole members.)
#
# A second copy of this 11-line jq in each command would let the two drift
# out of sync; keeping it here is the single source of truth.

# classify_stack_topology <stack_json>
#   Echoes exactly one of: base_head | flattened | self_loop | <k>_roots
#
#   <stack_json> is a JSON object with a `.members[]` array of objects that
#   carry at least {number, base_ref, head_ref}.
#
#   detect_stacks (scripts/order-review-queue.py) only ever emits two
#   well-formed shapes for a multi-member component:
#     - base_head : exactly ONE root (a member whose base_ref is no member's
#                   head_ref). A base→head chain or tree.
#     - flattened : EVERY member is a root (no base→head edge exists among
#                   them), grouped by the dotted-branch pass — shared author
#                   + positional "<root>.<N>" branch naming. quad341's
#                   gascity stacks are this shape.
#   Anything else — a self-loop, or some-but-not-all roots — means a stale
#   cache or a contributor mid-rebase. The caller decides how to react
#   (stack-publish refuses; stack-review falls back to a best-effort diff).
classify_stack_topology() {
    jq -r '
        (.members | map({key: .head_ref, value: .number}) | from_entries) as $by_head
        | (.members | length) as $n
        | [.members[] | select(($by_head[.base_ref] // null) == .number)] as $self_loops
        | [.members[] | select(($by_head[.base_ref] // null) == null)]    as $roots
        | if   ($self_loops | length) > 0 then "self_loop"
          elif ($roots | length) == 1    then "base_head"
          elif ($roots | length) == $n   then "flattened"
          else ($roots | length | tostring) + "_roots"
          end
    ' <<<"$1"
}
