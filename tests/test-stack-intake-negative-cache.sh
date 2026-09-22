#!/usr/bin/env bash
#
# test-stack-intake-negative-cache.sh — INCIDENT 2026-08-22.
#
# THE BUG
#   stack-review's reuse test is POSITIVE-ONLY: a run dir is usable only if it has
#   at least one non-empty intake artifact. A member whose intakes ALWAYS fail never
#   becomes cacheable, so it is re-attempted on EVERY tick, forever, 3 model calls a
#   time. gastownhall/gascity#5255 was re-run 261 times in 8 days (~783 intake calls):
#   too large for codex, Claude accounts rate-limited, local qwen 400 — all three
#   empty, every time. The only thing retried forever was the thing that could never
#   succeed. It burned a week of 7-day quota across three accounts.
#
# THE RULE
#   A recorded intake failure at a given head_oid must STOP the retry without
#   spending. The assertion that matters is not the exit code — it is that
#   review-pr.sh is never invoked. A new head_oid resets the count, because a
#   force-push is genuinely different work.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
CMD="$PACK_DIR/commands/stack-review.sh"

pass=0; fail=0
record_pass() { pass=$((pass+1)); echo "  ok   $1"; }
record_fail() { fail=$((fail+1)); echo "  FAIL $1 — ${2:-}"; }

REPO="test-org/test-repo"

setup_env() {
    TMP="$(mktemp -d -t mpr-negcache.XXXXXX)"
    mkdir -p "$TMP/bin" "$TMP/artifacts" "$TMP/state"
    cat > "$TMP/pr-list.json" <<JSON
[
 {"number":100,"baseRefName":"main","headRefName":"branch-100","headRefOid":"oid-100","isCrossRepository":false,"author":{"login":"someone"},"isDraft":false,"mergeable":"MERGEABLE","title":"a","url":"u","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z","reviewRequests":[],"comments":[]},
 {"number":101,"baseRefName":"branch-100","headRefName":"branch-101","headRefOid":"oid-101","isCrossRepository":false,"author":{"login":"someone"},"isDraft":false,"mergeable":"MERGEABLE","title":"b","url":"u","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z","reviewRequests":[],"comments":[]}
]
JSON
    echo '{"default_branch":"main"}' > "$TMP/repo-info.json"
    echo "diff --git a/x b/x" > "$TMP/full-diff.patch"

    cat > "$TMP/bin/gh" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  pr) case "\${2:-}" in
        list) cat "$TMP/pr-list.json" ;;
        diff) cat "$TMP/full-diff.patch" ;;
        *) echo "{}" ;;
      esac ;;
  api) for a in "\$@"; do case "\$a" in
         repos/$REPO) cat "$TMP/repo-info.json"; exit 0 ;;
         repos/$REPO/compare/*) cat "$TMP/full-diff.patch"; exit 0 ;;
       esac; done; echo "{}" ;;
  *) echo "{}" ;;
esac
EOF
    # The sentinel: if stack-review invokes review-pr, we SPENT model calls.
    # Tagged with the PR number (call shape is always
    # `gc maintainer-pr-review review-pr --pr <n> --repo <repo>`, so $4 is
    # the pr number) — gm-y8sej6 made the intake loop continue past a
    # blocked member instead of aborting the whole stack, so a healthy
    # sibling now legitimately gets spent on in the same invocation that
    # blocks another member. Assertions need to name which PR, not just
    # whether spend.log is non-empty.
    cat > "$TMP/bin/gc" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "maintainer-pr-review" && "\${2:-}" == "review-pr" ]]; then
    echo "SPENT \${4:-}" >> "$TMP/spend.log"
    echo "$TMP/artifacts/fake-run-dir"
    exit 0
fi
exit 0
EOF
    chmod +x "$TMP/bin/gh" "$TMP/bin/gc"
    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"
    export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1
    export GC_MPR_STACK_SYNTHESIS_MOCK="$TMP/synth.md"
    echo "mock synthesis" > "$TMP/synth.md"
}

plant_failures() {  # pr, head_oid, attempts
    local d="$ARTIFACT_ROOT/test-org-test-repo/pr-$1"
    mkdir -p "$d"
    printf '{"head_oid":"%s","attempts":%s}\n' "$2" "$3" > "$d/intake-failures.json"
}

# ---------- at the cap: must NOT spend ----------
setup_env
plant_failures 100 "oid-100" 3
bash "$CMD" --pr 100 --repo "$REPO" >"$TMP/out.log" 2>"$TMP/err.log"
status=$?
if grep -qx "SPENT 100" "$TMP/spend.log" 2>/dev/null; then
    record_fail "at-cap.blocked-pr-not-spent" "review-pr WAS invoked for the blocked PR despite $(cat "$ARTIFACT_ROOT/test-org-test-repo/pr-100/intake-failures.json")"
else
    record_pass "at-cap.blocked-pr-not-spent"
fi
# gm-y8sej6: PR 101 is #100's healthy, never-attempted stack-mate — the fix's
# whole point is that a blocked member no longer starves it. Pin that here so
# a regression back to "abort the whole stack" is caught, not just "the
# blocked PR itself is still protected."
if grep -qx "SPENT 101" "$TMP/spend.log" 2>/dev/null; then
    record_pass "at-cap.sibling-still-attempted"
else
    record_fail "at-cap.sibling-still-attempted" "PR 101 (unblocked sibling) was never attempted — stack review must not starve healthy members when one is blocked"
fi
if [[ "$status" -eq 8 ]]; then record_pass "at-cap.exit-8"; else record_fail "at-cap.exit-8" "got exit=$status"; fi
if grep -q "negative cache" "$TMP/err.log" 2>/dev/null; then
    record_pass "at-cap.explains-itself"
else
    record_fail "at-cap.explains-itself" "stderr did not mention the negative cache"
fi
rm -rf "$TMP"

# ---------- below the cap: MUST still attempt ----------
setup_env
plant_failures 100 "oid-100" 1
bash "$CMD" --pr 100 --repo "$REPO" >"$TMP/out.log" 2>"$TMP/err.log"
if [[ -s "$TMP/spend.log" ]]; then
    record_pass "below-cap.still-attempts"
else
    record_fail "below-cap.still-attempts" "negative cache blocked a retry it should have allowed"
fi
rm -rf "$TMP"

# ---------- a NEW head resets the count: MUST attempt ----------
setup_env
plant_failures 100 "oid-STALE" 99
bash "$CMD" --pr 100 --repo "$REPO" >"$TMP/out.log" 2>"$TMP/err.log"
if [[ -s "$TMP/spend.log" ]]; then
    record_pass "new-head.resets-count"
else
    record_fail "new-head.resets-count" "a force-push must clear the negative cache"
fi
rm -rf "$TMP"

echo
echo "stack-intake-negative-cache: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
