#!/usr/bin/env bash
#
# test-stack-synthesis.sh — unit tests for scripts/stack-synthesis-lib.py
# (gm-b2hf31 phase 2). Pure-function tests; no gh, git, claude, or
# network. The LLM synthesis call is mocked with a fixture markdown file.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/stack-synthesis-lib.py"
PROMPT="$PACK_DIR/scripts/synthesis-prompt-stack.txt"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "got=$got want=$want"
    fi
}

assert_neq() {
    local name="$1" a="$2" b="$3"
    if [[ "$a" != "$b" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected $a != $b but they matched"
    fi
}

assert_contains() {
    local name="$1" got="$2" needle="$3"
    if grep -qF -- "$needle" <<<"$got"; then
        record_pass "$name"
    else
        record_fail "$name" "expected substring '$needle' not found"
    fi
}

# ---------------- fixtures ----------------

TMP="$(mktemp -d -t mpr-stack-synth.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/members.json" <<'JSON'
[
  {"number": 1234, "head_oid": "aaa111", "position": 0, "title": "bottom: add types", "author_login": "alice", "base_ref": "main", "head_ref": "alice/types", "mergeable": "MERGEABLE"},
  {"number": 1235, "head_oid": "bbb222", "position": 1, "title": "middle: wire callers", "author_login": "alice", "base_ref": "alice/types", "head_ref": "alice/wire", "mergeable": "MERGEABLE"},
  {"number": 1236, "head_oid": "ccc333", "position": 2, "title": "top: docs + tests",  "author_login": "alice", "base_ref": "alice/wire",  "head_ref": "alice/docs", "mergeable": "MERGEABLE"}
]
JSON

cat > "$TMP/members-changed.json" <<'JSON'
[
  {"number": 1234, "head_oid": "aaa111", "position": 0, "title": "bottom", "author_login": "alice", "base_ref": "main", "head_ref": "alice/types", "mergeable": "MERGEABLE"},
  {"number": 1235, "head_oid": "bbb222-NEW", "position": 1, "title": "middle", "author_login": "alice", "base_ref": "alice/types", "head_ref": "alice/wire", "mergeable": "MERGEABLE"},
  {"number": 1236, "head_oid": "ccc333", "position": 2, "title": "top", "author_login": "alice", "base_ref": "alice/wire", "head_ref": "alice/docs", "mergeable": "MERGEABLE"}
]
JSON

# ga-0i14tr: one member passing, one failing, one opt-in-skipped — distinct
# per member, so a test that only checked "the block mentions 'failing'
# somewhere" couldn't pass by accident if the values got attributed to the
# wrong PR.
cat > "$TMP/members-with-ci.json" <<'JSON'
[
  {"number": 1234, "head_oid": "aaa111", "position": 0, "title": "bottom", "author_login": "alice", "base_ref": "main", "head_ref": "alice/types", "mergeable": "MERGEABLE", "ci_status": "passing", "test_evidence": "passed", "test_evidence_phrase": "tests: passed"},
  {"number": 1235, "head_oid": "bbb222", "position": 1, "title": "middle", "author_login": "alice", "base_ref": "alice/types", "head_ref": "alice/wire", "mergeable": "MERGEABLE", "ci_status": "failing", "test_evidence": "failing", "test_evidence_phrase": "tests: FAILING"},
  {"number": 1236, "head_oid": "ccc333", "position": 2, "title": "top", "author_login": "alice", "base_ref": "alice/wire", "head_ref": "alice/docs", "mergeable": "MERGEABLE", "ci_status": "passing", "test_evidence": "not-run-opt-in", "test_evidence_phrase": "tests: NOT RUN (opt-in suite, never requested)"}
]
JSON

cat > "$TMP/full-diff.patch" <<'DIFF'
diff --git a/types.py b/types.py
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/types.py
@@ -0,0 +1,3 @@
+class Widget:
+    def __init__(self, x):
+        self.x = x
DIFF

cat > "$TMP/repo-info.json" <<'JSON'
{"name": "gascity", "owner": "gastownhall", "default_branch": "main"}
JSON

# minimal intake outputs — three reviewers per PR, all PASS-shaped.
python3 - "$TMP" <<'PY'
import json, sys, pathlib
tmp = pathlib.Path(sys.argv[1])
intakes = {}
for n in (1234, 1235, 1236):
    intakes[str(n)] = (
        f"=== QWEN INTAKE REVIEW (status: ok) ===\n"
        f"PR #{n}: clean, vibes-only\n"
        f"\n=== CLAUDE INTAKE REVIEW (status: ok) ===\n"
        f"PR #{n}: looks good\n"
        f"\n=== CODEX INTAKE REVIEW (status: ok) ===\n"
        f"PR #{n}: ship it\n"
    )
(tmp / "intakes.json").write_text(json.dumps(intakes))
PY

# fixture synthesis output — what a model would emit per the prompt.
cat > "$TMP/synth-output.md" <<'MD'
## Category
auto-merge

## Confidence
high

## Per-PR Verdicts

- #1234 — auto-merge — bottom of stack, clean diff, all gates green
- #1235 — fix-merge — depends on #1234; needs base rebase after #1234 lands
- #1236 — request-changes — substantive scope question for contributor on test naming

## Critical Path Change
- #1234 — n/a
- #1235 — Behavior-Preserving — mechanical rename, no control-flow change
- #1236 — fundamental

## Dependencies
none

## Disagreement Notes
none

## Top Findings
- info (#1234) Widget type module is small and well-typed
- low (#1236) test names don't match the `test_widget_*` convention

## Test Coverage
PR #1236 adds 4 unit tests; cross-PR (the code lives in #1234, tests in #1236) is normal.

## Fix Plan

### PR #1235
- rebase onto fresh main after #1234 lands
- re-run CI

## Contributor Draft
@alice — thanks for the stack! Landing #1234 now; #1235 needs a quick rebase after which I'll ship it; #1236 has a small naming question — see comments.
MD

# ---------------- 1. cache_key determinism ----------------

key1="$(python3 "$LIB" key --repo gastownhall/gascity --stack-id 1234 --members "$TMP/members.json")"
key2="$(python3 "$LIB" key --repo gastownhall/gascity --stack-id 1234 --members "$TMP/members.json")"
assert_eq "cache_key.deterministic" "$key1" "$key2"

# Different head_oid → different key
key_changed="$(python3 "$LIB" key --repo gastownhall/gascity --stack-id 1234 --members "$TMP/members-changed.json")"
assert_neq "cache_key.invalidates_on_head_oid_change" "$key1" "$key_changed"

# Different repo → different key
key_otherrepo="$(python3 "$LIB" key --repo gastownhall/beads --stack-id 1234 --members "$TMP/members.json")"
assert_neq "cache_key.repo_scoped" "$key1" "$key_otherrepo"

# Different stack_id → different key
key_otherstack="$(python3 "$LIB" key --repo gastownhall/gascity --stack-id 9999 --members "$TMP/members.json")"
assert_neq "cache_key.stack_scoped" "$key1" "$key_otherstack"

# Key is short hex (16 chars), printable.
if [[ "$key1" =~ ^[0-9a-f]{16}$ ]]; then
    record_pass "cache_key.format"
else
    record_fail "cache_key.format" "got '$key1', expected 16 hex chars"
fi

# ---------------- 2. cache_path layout ----------------

state_root="$TMP/state"
mkdir -p "$state_root"
got_path="$(python3 "$LIB" --state-root "$state_root" path \
    --repo gastownhall/gascity --stack-id 1234 --key "$key1")"
expected_path="$state_root/stacks/gastownhall__gascity/1234/$key1/synthesis.json"
assert_eq "cache_path.layout" "$got_path" "$expected_path"

# ---------------- 3. build_input shape ----------------

build_out="$(python3 "$LIB" build \
    --prompt "$PROMPT" \
    --repo gastownhall/gascity \
    --stack-id 1234 \
    --members "$TMP/members.json" \
    --full-diff "$TMP/full-diff.patch" \
    --repo-info "$TMP/repo-info.json" \
    --intakes "$TMP/intakes.json")"

assert_contains "build_input.contains_prompt_header" "$build_out" "acting as the senior maintainer"
assert_contains "build_input.contains_stack_id" "$build_out" "STACK ID: 1234"
assert_contains "build_input.contains_repo" "$build_out" "REPO: gastownhall/gascity"
assert_contains "build_input.contains_full_stack_diff_header" "$build_out" "FULL STACK DIFF"
assert_contains "build_input.contains_diff_body" "$build_out" "class Widget"
assert_contains "build_input.contains_member_bottom" "$build_out" "PR #1234 INTAKE (position 0)"
assert_contains "build_input.contains_member_middle" "$build_out" "PR #1235 INTAKE (position 1)"
assert_contains "build_input.contains_member_top" "$build_out" "PR #1236 INTAKE (position 2)"

# members JSON block should show bottom-first ordering (position 0 before 1 before 2)
positions_order=$(grep -oE '"position": [0-9]+' <<<"$build_out" | head -3 | tr '\n' ' ')
# We expect at least three positions appear in order 0, 1, 2.
if [[ "$positions_order" =~ \"position\":\ 0.*\"position\":\ 1.*\"position\":\ 2 ]] || \
   [[ "$positions_order" == "\"position\": 0 \"position\": 1 \"position\": 2 " ]]; then
    record_pass "build_input.member_order_bottom_first"
else
    record_fail "build_input.member_order_bottom_first" "positions seen: $positions_order"
fi

# ---------------- 4. parse_output → verdict ----------------

verdict_json="$(python3 "$LIB" parse \
    --members "$TMP/members.json" \
    --output "$TMP/synth-output.md")"

assert_eq "parse.stack_category" \
    "$(jq -r '.stack_category' <<<"$verdict_json")" "auto-merge"
assert_eq "parse.confidence" \
    "$(jq -r '.confidence' <<<"$verdict_json")" "high"
assert_eq "parse.per_pr.1234.category" \
    "$(jq -r '.per_pr["1234"].category' <<<"$verdict_json")" "auto-merge"
assert_eq "parse.per_pr.1234.source" \
    "$(jq -r '.per_pr["1234"].source' <<<"$verdict_json")" "synthesis"
assert_eq "parse.per_pr.1235.category" \
    "$(jq -r '.per_pr["1235"].category' <<<"$verdict_json")" "fix-merge"
assert_eq "parse.per_pr.1236.category" \
    "$(jq -r '.per_pr["1236"].category' <<<"$verdict_json")" "request-changes"
assert_contains "parse.contributor_draft_present" \
    "$(jq -r '.contributor_draft' <<<"$verdict_json")" \
    "@alice"
assert_contains "parse.top_findings_present" \
    "$(jq -r '.top_findings' <<<"$verdict_json")" \
    "Widget"
assert_eq "parse.dependencies_none" \
    "$(jq -r '.dependencies | length' <<<"$verdict_json")" "0"

# ---------------- 5. parse fallback when a PR is missing ----------------

cat > "$TMP/synth-partial.md" <<'MD'
## Category
fix-merge

## Confidence
medium

## Per-PR Verdicts

- #1234 — auto-merge — clean

## Dependencies
none
MD

verdict_partial="$(python3 "$LIB" parse \
    --members "$TMP/members.json" \
    --output "$TMP/synth-partial.md")"

assert_eq "parse.fallback.1234_stays_synthesis" \
    "$(jq -r '.per_pr["1234"].source' <<<"$verdict_partial")" "synthesis"
assert_eq "parse.fallback.1235_uses_stack_category" \
    "$(jq -r '.per_pr["1235"].category' <<<"$verdict_partial")" "fix-merge"
assert_eq "parse.fallback.1235_marked_fallback" \
    "$(jq -r '.per_pr["1235"].source' <<<"$verdict_partial")" "fallback-to-stack-category"
assert_eq "parse.fallback.1236_uses_stack_category" \
    "$(jq -r '.per_pr["1236"].category' <<<"$verdict_partial")" "fix-merge"

# ---------------- 6. cache write/read ----------------

# Miss on a key we haven't written yet
if python3 "$LIB" --state-root "$state_root" cache-get \
        --repo gastownhall/gascity --stack-id 1234 --key "$key1" >/dev/null 2>&1; then
    record_fail "cache.miss_returns_nonzero" "cache-get unexpectedly succeeded"
else
    record_pass "cache.miss_returns_nonzero"
fi

# Write the parsed verdict
echo "$verdict_json" | python3 "$LIB" --state-root "$state_root" cache-put \
    --repo gastownhall/gascity --stack-id 1234 --key "$key1" >/dev/null

# Hit on the same key
got_back="$(python3 "$LIB" --state-root "$state_root" cache-get \
    --repo gastownhall/gascity --stack-id 1234 --key "$key1" 2>/dev/null)"
assert_eq "cache.hit.stack_category_roundtrip" \
    "$(jq -r '.stack_category' <<<"$got_back")" "auto-merge"
assert_eq "cache.hit.per_pr_1235_category_roundtrip" \
    "$(jq -r '.per_pr["1235"].category' <<<"$got_back")" "fix-merge"

# A different key should still miss (cache is key-scoped)
if python3 "$LIB" --state-root "$state_root" cache-get \
        --repo gastownhall/gascity --stack-id 1234 --key "$key_changed" >/dev/null 2>&1; then
    record_fail "cache.different_key_misses" "cache-get with different key unexpectedly succeeded"
else
    record_pass "cache.different_key_misses"
fi

# ---------------- 7. unknown category guarding ----------------

cat > "$TMP/synth-bad-cat.md" <<'MD'
## Category
absolutely-not-a-real-category

## Confidence
high

## Per-PR Verdicts
- #1234 — auto-merge — clean
- #1235 — also-fake — gibberish
MD

verdict_bad="$(python3 "$LIB" parse \
    --members "$TMP/members.json" \
    --output "$TMP/synth-bad-cat.md")"

# stack_category should be empty when unrecognized
assert_eq "parse.unknown_stack_category_normalized" \
    "$(jq -r '.stack_category' <<<"$verdict_bad")" ""
# #1234 valid line still parses
assert_eq "parse.unknown.1234_valid" \
    "$(jq -r '.per_pr["1234"].category' <<<"$verdict_bad")" "auto-merge"
# #1235's fake category is dropped, then falls back. Falls back to empty stack_category
# → ultimately falls back to 'request-changes' per the lib's safety default.
assert_eq "parse.unknown.1235_falls_back_safely" \
    "$(jq -r '.per_pr["1235"].category' <<<"$verdict_bad")" "request-changes"
assert_eq "parse.unknown.1235_marked_fallback" \
    "$(jq -r '.per_pr["1235"].source' <<<"$verdict_bad")" "fallback-to-stack-category"

# ---------------- 9. per-PR critical_path_change (gm-z7bfq) ----------------
#
# The arch gate reads critical_path_change and, on an M4 surface, treats an empty
# one as "the ensemble never answered" -> exit 69 -> re-run -> dead-letter. Before
# this section the STACK prompt never asked the question at all, so every stacked
# PR was born with the field missing and the re-run could not possibly fix it (18
# of 18 live 'absent' decisions on disk were stack members). These assertions pin
# both halves: that a listed answer is captured and canonicalised, and that an
# unlisted one stays "" rather than being invented.

assert_eq "parse.cpc.1234_na" \
    "$(jq -r '.per_pr["1234"].critical_path_change' <<<"$verdict_json")" "n/a"
# Mixed case + a trailing rationale must still canonicalise — the prompt asks for
# a bare value, but review-pr.sh's own case block tolerates both and the two
# parsers are required to agree.
assert_eq "parse.cpc.1235_canonicalises_case_and_rationale" \
    "$(jq -r '.per_pr["1235"].critical_path_change' <<<"$verdict_json")" "behavior-preserving"
assert_eq "parse.cpc.1236_fundamental" \
    "$(jq -r '.per_pr["1236"].critical_path_change' <<<"$verdict_json")" "fundamental"

# A stack whose synthesis omits the section entirely: every member records "",
# NOT a default. Inventing a canonical value here would be exactly the
# "silence as consent" failure gm-z7bfq exists to prevent — an unanswered
# question must stay visibly unanswered so the gate can re-run on it.
verdict_no_cpc="$(python3 "$LIB" parse \
    --members "$TMP/members.json" \
    --output "$TMP/synth-partial.md")"
assert_eq "parse.cpc.absent_section_is_empty_not_defaulted" \
    "$(jq -r '.per_pr["1234"].critical_path_change' <<<"$verdict_no_cpc")" ""
assert_eq "parse.cpc.absent_section_empty_for_fallback_member" \
    "$(jq -r '.per_pr["1235"].critical_path_change' <<<"$verdict_no_cpc")" ""

# Section present but partial / malformed: listed members canonicalise, an
# unlisted one stays "", and a junk value is rejected rather than stored raw.
cat > "$TMP/synth-cpc-partial.md" <<'MD'
## Category
fix-merge

## Confidence
medium

## Per-PR Verdicts

- #1234 — auto-merge — clean
- #1235 — fix-merge — needs rebase
- #1236 — fix-merge — fine

## Critical Path Change
- #1234 — fundamental
- #1235 — probably fine?

## Dependencies
none
MD

verdict_cpc_partial="$(python3 "$LIB" parse \
    --members "$TMP/members.json" \
    --output "$TMP/synth-cpc-partial.md")"
assert_eq "parse.cpc.partial.1234_parsed" \
    "$(jq -r '.per_pr["1234"].critical_path_change' <<<"$verdict_cpc_partial")" "fundamental"
assert_eq "parse.cpc.partial.1235_junk_rejected" \
    "$(jq -r '.per_pr["1235"].critical_path_change' <<<"$verdict_cpc_partial")" ""
assert_eq "parse.cpc.partial.1236_unlisted_empty" \
    "$(jq -r '.per_pr["1236"].critical_path_change' <<<"$verdict_cpc_partial")" ""

# The category parse must be UNAFFECTED by a broken critical-path section. This is
# why the judgement got its own section instead of a fourth field on the Per-PR
# Verdicts bullet: a malformed answer degrades one field, never the disposition.
assert_eq "parse.cpc.partial.category_unaffected" \
    "$(jq -r '.per_pr["1235"].category' <<<"$verdict_cpc_partial")" "fix-merge"

# CONTRACT: the stack prompt must actually ask the question. Without this the
# parser above is dead code and every stacked PR silently regresses to the
# original bug — the exact failure that went unnoticed from 2026-07-03 to
# 2026-08-03 because nothing tied prompt to consumer.
if grep -q '^## Critical Path Change$' "$PROMPT"; then
    record_pass "contract.stack_prompt_asks_critical_path_change"
else
    record_fail "contract.stack_prompt_asks_critical_path_change" \
        "synthesis-prompt-stack.txt has no '## Critical Path Change' section"
fi
# ...and must enumerate all three legal values, or the model has no value set to
# answer from and the parser silently records "" for everything.
for v in fundamental behavior-preserving 'n/a'; do
    if grep -qF -- "$v" "$PROMPT"; then
        record_pass "contract.stack_prompt_lists_$v"
    else
        record_fail "contract.stack_prompt_lists_$v" "value '$v' not offered by the prompt"
    fi
done

# ---------------- 10. per-member CI / test-evidence in build_input (ga-0i14tr) ----------------
#
# Known gap: the stack synthesis prompt used to carry no CI or test-evidence
# state at all, even though every OTHER path (review-pr.sh, run-pr.sh) had it.
# These pin that build_input actually surfaces it, attributes it to the RIGHT
# PR number, and degrades honestly when a members.json predates the fields.

build_out_ci="$(python3 "$LIB" build \
    --prompt "$PROMPT" \
    --repo gastownhall/gascity \
    --stack-id 1234 \
    --members "$TMP/members-with-ci.json" \
    --full-diff "$TMP/full-diff.patch" \
    --repo-info "$TMP/repo-info.json" \
    --intakes "$TMP/intakes.json")"

assert_contains "build_input.ci_block_header" "$build_out_ci" \
    "CI / TEST EVIDENCE PER MEMBER (deterministic — not model output, trust this)"
assert_contains "build_input.ci_passing_attributed_to_1234" "$build_out_ci" \
    "- #1234 (position 0): ci=passing; tests: passed"
assert_contains "build_input.ci_failing_attributed_to_1235" "$build_out_ci" \
    "- #1235 (position 1): ci=failing; tests: FAILING"
assert_contains "build_input.ci_optin_attributed_to_1236" "$build_out_ci" \
    "- #1236 (position 2): ci=passing; tests: NOT RUN (opt-in suite, never requested)"
assert_contains "build_input.ci_json_field_present" "$build_out_ci" \
    '"ci_status": "failing"'
assert_contains "build_input.ci_json_test_evidence_field_present" "$build_out_ci" \
    '"test_evidence": "not-run-opt-in"'

# A members.json with no ci_status/test_evidence keys at all (every fixture
# above this section) must still produce a well-formed block — honest
# "unknown" defaults, not a crash and not a silently-omitted section. This is
# what an older caller or a stale members.json looks like.
assert_contains "build_input.ci_block_defaults_when_fields_absent" "$build_out" \
    "- #1234 (position 0): ci=unknown; tests: unknown"

# ---------------- summary ----------------

echo
echo "stack-synthesis-lib: $pass passed, $fail failed"
exit "$fail"
