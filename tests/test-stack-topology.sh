#!/usr/bin/env bash
#
# test-stack-topology.sh — unit tests for scripts/stack-topology-lib.sh's
# classify_stack_topology (gm-b2hf31).
#
# The classifier is the single source of truth shared by stack-publish.sh
# (the merge walk) and stack-review.sh (the synthesis diff). A wrong
# classification silently routes a stack down the wrong path — most
# importantly, a flattened stack misread as base_head gets an INCOMPLETE
# synthesis diff (compare/bottom.base...top.head omits the lower members).
# These tests pin every shape detect_stacks can emit plus the malformed
# guards.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
source "$PACK_DIR/scripts/stack-topology-lib.sh"

pass=0; fail=0
assert_topology() {
    local name="$1" json="$2" want="$3"
    local got; got="$(classify_stack_topology "$json")"
    if [[ "$got" == "$want" ]]; then
        echo "  ok   $name"; pass=$((pass + 1))
    else
        echo "  FAIL $name — got='$got' want='$want'"; fail=$((fail + 1))
    fi
}

# base_head, linear: #101.base_ref == #100.head_ref → exactly one root (#100).
assert_topology "base_head.linear" '{"members":[
  {"number":100,"base_ref":"main","head_ref":"feat/a"},
  {"number":101,"base_ref":"feat/a","head_ref":"feat/b"}
]}' "base_head"

# base_head, branching tree: bottom #100, two children both based on feat/a →
# still a single root. (stack-publish walks each subtree independently.)
assert_topology "base_head.tree" '{"members":[
  {"number":100,"base_ref":"main","head_ref":"feat/a"},
  {"number":101,"base_ref":"feat/a","head_ref":"feat/b"},
  {"number":102,"base_ref":"feat/a","head_ref":"feat/c"}
]}' "base_head"

# flattened: every member sits on the default branch (no base→head edge among
# them) → every member is a root. quad341's gascity stacks are this shape.
assert_topology "flattened.two" '{"members":[
  {"number":200,"base_ref":"main","head_ref":"builder/ga-x.1-foo"},
  {"number":201,"base_ref":"main","head_ref":"builder/ga-x.2-bar"}
]}' "flattened"

# flattened, non-contiguous dotted positions (.1/.3/.4) — still all-roots.
assert_topology "flattened.three" '{"members":[
  {"number":200,"base_ref":"main","head_ref":"builder/ga-x.1-a"},
  {"number":201,"base_ref":"main","head_ref":"builder/ga-x.3-b"},
  {"number":202,"base_ref":"main","head_ref":"builder/ga-x.4-c"}
]}' "flattened"

# self_loop: a member whose base_ref equals its OWN head_ref (stale cache /
# mid-rebase corruption). Detected before the root count so it can't masquerade
# as base_head.
assert_topology "self_loop" '{"members":[
  {"number":300,"base_ref":"loop","head_ref":"loop"},
  {"number":301,"base_ref":"main","head_ref":"feat/z"}
]}' "self_loop"

# Malformed <k>_roots: a 2-chain (root #400) PLUS a disconnected default-branch
# member (#402) that is no member's parent → two roots, neither all-roots nor
# single-root. The "<k>_roots" sentinel is what stack-publish refuses (exit 6).
assert_topology "two_roots.mixed" '{"members":[
  {"number":400,"base_ref":"main","head_ref":"feat/a"},
  {"number":401,"base_ref":"feat/a","head_ref":"feat/b"},
  {"number":402,"base_ref":"main","head_ref":"feat/detached"}
]}' "2_roots"

echo ""
echo "test-stack-topology: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
