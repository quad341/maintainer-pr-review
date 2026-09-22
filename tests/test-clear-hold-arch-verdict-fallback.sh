#!/usr/bin/env bash
#
# test-clear-hold-arch-verdict-fallback.sh — gm-5gvxd: clearing an arch hold
# must publish and merge under the ENSEMBLE's verdict, not the override.
#
# THE BUG
#   The arch gate OVERWRITES review-decision.json .category with
#   "needs-architectural-review" and preserves the real answer in
#   .arch_significance.ensemble_category (and .synthesis_category).
#
#   clear-hold resolved its verdict with:
#       jq -r '.category // .synthesis_category // ""'
#   and its comment called .synthesis_category "only a backstop".
#
#   But jq's `//` falls through only on null/false. .category is ALWAYS a
#   non-null string on this path — the arch gate just set it — so the backstop
#   is UNREACHABLE. The verdict always resolved to "needs-architectural-review",
#   which verdict_is_postable rejects, so clear-hold published nothing and
#   merged nothing.
#
#   Net effect: "mayor clears the arch hold" removed a marker and did nothing
#   else. The PR stayed open, unmerged, with no blessed review posted — which
#   is consistent with 186 open gascity PRs sitting on holds.
#
# THE RULE
#   When .category is the arch-override sentinel, fall back to the preserved
#   ensemble verdict. Otherwise .category still wins.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
CLEAR_HOLD="$PACK_DIR/commands/clear-hold.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

ROOT="$(mpr_test_tmpdir)"

# Extract the resolver so we can drive it without running the whole command.
resolve() {  # $1 = review-decision.json content
    local d="$ROOT/run"; mkdir -p "$d"; printf '%s' "$1" > "$d/review-decision.json"
    bash -c '
        run_dir="$1"
        eval "$(sed -n "/^mpr_clear_hold_resolve_verdict()/,/^}/p" "$2")"
        mpr_clear_hold_resolve_verdict "$run_dir"
    ' _ "$d" "$CLEAR_HOLD" 2>/dev/null
}

echo "arch-override must fall back to the preserved ensemble verdict:"
assert_eq "auto-merge recovered from arch override" \
  "$(resolve '{"category":"needs-architectural-review","synthesis_category":"auto-merge","arch_significance":{"ensemble_category":"auto-merge"}}')" \
  "auto-merge"
assert_eq "fix-merge recovered from arch override" \
  "$(resolve '{"category":"needs-architectural-review","synthesis_category":"fix-merge","arch_significance":{"ensemble_category":"fix-merge"}}')" \
  "fix-merge"
# ensemble_category is the more authoritative record; prefer it when both exist.
assert_eq "ensemble_category wins over synthesis_category" \
  "$(resolve '{"category":"needs-architectural-review","synthesis_category":"fix-merge","arch_significance":{"ensemble_category":"auto-merge"}}')" \
  "auto-merge"
assert_eq "falls back to synthesis_category when no arch_significance" \
  "$(resolve '{"category":"needs-architectural-review","synthesis_category":"auto-merge"}')" \
  "auto-merge"

echo "a non-override category must still win (no regression):"
assert_eq "plain auto-merge unchanged" \
  "$(resolve '{"category":"auto-merge","synthesis_category":"fix-merge"}')" "auto-merge"
assert_eq "request-changes unchanged" \
  "$(resolve '{"category":"request-changes","synthesis_category":"auto-merge"}')" "request-changes"

echo "degenerate inputs must not invent a verdict:"
assert_eq "override with nothing preserved stays the override" \
  "$(resolve '{"category":"needs-architectural-review"}')" "needs-architectural-review"
assert_eq "empty decision yields empty" "$(resolve '{}')" ""

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
