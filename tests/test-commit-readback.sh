#!/usr/bin/env bash
#
# test-commit-readback.sh — gm-wujft: the maintainer-commit read-back must tell a
# GitHub read-after-write LAG apart from a genuinely missing commit.
#
# The bug: run_verifier fetched the fix commit's file list once, and `gh api`
# writes an error BODY to the output file on a 422/404. That body was pasted into
# the verifier prompt under "MAINTAINER COMMIT FILE CHANGES", so a verifier
# concluded the commit was unavailable. On gastownhall/gascity#4490 codex's ONLY
# concern was "could not be independently rechecked" — combined `concern`, run
# exited without merging. The commit was the PR head all along.
#
# Layers:
#   1. READBACK — retry ladder, bounded; ok / lag / absent classification; the
#      output file never survives a failed read as a stale error body.
#   2. NOTE — the verifier-facing wording, which is load-bearing: the lag case must
#      assert the commit EXISTS and rule out concern/block; the absent case must
#      NOT claim it exists.
#   3. CONTRACT — run-pr.sh sources the lib and calls it, the single-shot read is
#      gone, the classification is recorded, and verifier-prompt.txt carries the
#      standing "missing context is not a finding" rule.
#
# No orchestrator run, no network, no model call — the lib is sourced directly and
# `gh` is a stub whose per-call outcome is scripted.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/commit-readback-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
VERIFIER_PROMPT="$PACK_DIR/scripts/verifier-prompt.txt"

# shellcheck source=../scripts/commit-readback-lib.sh
. "$LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_true(){ local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "command failed: $*"; fi; }
assert_false(){ local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }

ROOT="$(mpr_test_tmpdir)"

BIN="$ROOT/bin"; mkdir -p "$BIN"
GH_PLAN="$ROOT/gh-plan"      # whitespace-separated per-call outcomes; last repeats
GH_HEAD="$ROOT/gh-head"      # what `gh pr view --json headRefOid` answers ('' = fail)
API_COUNT="$ROOT/api-count"
OUT="$ROOT/maintainer-commit-files.json"

REPO="gastownhall/gascity"; PR=4490
SHA="474a0b6d26409c3ca3d1e68c21a389e8ab8692ff"

# Stubbed gh. Outcomes, mirroring what the real client does:
#   ok    — success: the --jq '.files' result, an array, exit 0
#   err   — error body on STDOUT, exit 1   (the observed 422 shape)
#   err0  — error body on STDOUT, exit 0   (a non-zero exit is not the only failure
#           mode, so the lib must validate the payload, not just the status)
cat > "$BIN/gh" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"api repos/"*"/commits/"*)
      n=\$(( \$(cat "$API_COUNT" 2>/dev/null || echo 0) + 1 ))
      echo "\$n" > "$API_COUNT"
      read -r -a plan <<< "\$(cat "$GH_PLAN" 2>/dev/null || echo ok)"
      idx=\$(( n - 1 ))
      if (( idx >= \${#plan[@]} )); then idx=\$(( \${#plan[@]} - 1 )); fi
      case "\${plan[\$idx]}" in
        ok)   echo '[{"filename":"cmd/gc/cmd_sling.go","additions":9,"deletions":0}]'; exit 0 ;;
        err0) echo '{"message":"No commit found for SHA: $SHA","status":"422"}'; exit 0 ;;
        *)    echo '{"message":"No commit found for SHA: $SHA","status":"422"}'; exit 1 ;;
      esac
      ;;
  *"pr view"*headRefOid*)
      h="\$(cat "$GH_HEAD" 2>/dev/null || echo '')"
      if [[ -z "\$h" ]]; then exit 1; fi
      echo "\$h"; exit 0
      ;;
esac
exit 0
EOF
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"
export MPR_COMMIT_FETCH_SLEEP=0     # keep the ladder instant

reset() {  # <gh-plan> [head]
    : > "$API_COUNT"
    printf '%s\n' "$1" > "$GH_PLAN"
    printf '%s\n' "${2:-}" > "$GH_HEAD"
    rm -f "$OUT"
}
api_calls() { local n; n="$(cat "$API_COUNT" 2>/dev/null || true)"; echo "${n:-0}"; }
is_json_array() { jq -e 'type == "array"' "$1" >/dev/null 2>&1; }

# ── 1. READBACK ───────────────────────────────────────────────────────────────

# 1a. First try succeeds: ok, file holds the array, exactly one call (no needless
#     retry on the happy path).
reset "ok" "$SHA"
assert_eq "ok_status"        "$(mpr_commit_files_readback "$REPO" "$PR" "$SHA" "$OUT")" "ok"
assert_eq "ok_one_call"      "$(api_calls)" "1"
assert_true "ok_file_is_array" is_json_array "$OUT"

# 1b. THE #4490 CASE, resolved by the retry: 422 twice, then the commit propagates.
reset "err err ok" "$SHA"
assert_eq "retry_status"     "$(mpr_commit_files_readback "$REPO" "$PR" "$SHA" "$OUT")" "ok"
assert_eq "retry_took_three" "$(api_calls)" "3"
assert_true "retry_file_is_array" is_json_array "$OUT"

# 1c. THE #4490 CASE as observed: 422 throughout, but the commit IS the PR head —
#     the push landed, so this is lag, not a missing commit.
reset "err" "$SHA"
assert_eq "lag_status"       "$(mpr_commit_files_readback "$REPO" "$PR" "$SHA" "$OUT")" "lag"
# The stale error body must not survive to be read as a file list by anything else.
assert_false "lag_no_stale_file" test -e "$OUT"

# 1d. 422 throughout and the head is something else — we cannot vouch for it.
reset "err" "0000000000000000000000000000000000000000"
assert_eq "absent_status"    "$(mpr_commit_files_readback "$REPO" "$PR" "$SHA" "$OUT")" "absent"
assert_false "absent_no_stale_file" test -e "$OUT"

# 1e. 422 throughout and even the head lookup fails — still absent, never a crash.
reset "err" ""
assert_eq "absent_when_head_lookup_fails" "$(mpr_commit_files_readback "$REPO" "$PR" "$SHA" "$OUT")" "absent"

# 1f. A zero EXIT with an error body must not be mistaken for success.
reset "err0" "$SHA"
assert_eq "err0_not_ok"      "$(mpr_commit_files_readback "$REPO" "$PR" "$SHA" "$OUT")" "lag"

# 1g. The ladder is BOUNDED — this runs inside a live pipeline, so it must not
#     retry forever. attempts=N means 1 initial try + N retries.
reset "err" "$SHA"
MPR_COMMIT_FETCH_ATTEMPTS=2 mpr_commit_files_readback "$REPO" "$PR" "$SHA" "$OUT" >/dev/null
assert_eq "bounded_two"      "$(api_calls)" "3"
reset "err" "$SHA"
MPR_COMMIT_FETCH_ATTEMPTS=0 mpr_commit_files_readback "$REPO" "$PR" "$SHA" "$OUT" >/dev/null
assert_eq "bounded_zero"     "$(api_calls)" "1"

# 1h. Missing arguments classify as absent rather than exploding mid-run.
reset "ok" "$SHA"
assert_eq "no_sha_absent"    "$(mpr_commit_files_readback "$REPO" "$PR" "" "$OUT")" "absent"
assert_eq "no_sha_no_call"   "$(api_calls)" "0"

# ── 2. NOTE — the verifier-facing wording ─────────────────────────────────────

reset "ok" "$SHA"
mpr_commit_files_readback "$REPO" "$PR" "$SHA" "$OUT" >/dev/null
ok_note="$(mpr_commit_files_note ok "$SHA" "$PR" "$OUT")"
assert_true "note_ok_has_heading" grep -q 'MAINTAINER COMMIT FILE CHANGES' <<<"$ok_note"
assert_true "note_ok_has_files"   grep -q 'cmd_sling.go' <<<"$ok_note"

lag_note="$(mpr_commit_files_note lag "$SHA" "$PR" "$OUT")"
# The whole point: state that the commit exists, and rule out the inference that
# cost #4490 a merge. A note that only said "unavailable" is what caused the bug.
assert_true "note_lag_asserts_exists"   grep -q 'The commit EXISTS' <<<"$lag_note"
assert_true "note_lag_names_sha"        grep -q "$SHA" <<<"$lag_note"
assert_true "note_lag_forbids_verdict"  grep -qi "do NOT return" <<<"$lag_note"
assert_true "note_lag_names_both_verdicts" grep -q "'concern' or 'block'" <<<"$lag_note"
# It must NOT leak the raw 422 body — that string is exactly what misled the model.
assert_false "note_lag_no_error_body"   grep -q 'No commit found for SHA' <<<"$lag_note"

absent_note="$(mpr_commit_files_note absent "$SHA" "$PR" "$OUT")"
# The honest case must NOT borrow the lag reassurance — an unconfirmed commit is
# genuinely worth saying out loud.
assert_false "note_absent_no_exists_claim" grep -q 'The commit EXISTS' <<<"$absent_note"
assert_true  "note_absent_says_unconfirmed" grep -q 'could not be confirmed' <<<"$absent_note"

# ── 3. CONTRACT — wiring ──────────────────────────────────────────────────────

assert_true "runpr_sources_lib"   grep -q 'commit-readback-lib.sh' "$RUN_PR"
assert_true "runpr_calls_readback" grep -q 'mpr_commit_files_readback' "$RUN_PR"
assert_true "runpr_calls_note"    grep -q 'mpr_commit_files_note' "$RUN_PR"
# The single-shot read is what created the bug: it must be gone, not merely wrapped.
assert_false "runpr_no_single_shot_read" \
    grep -qE 'gh api "repos/\$REPO_FULL/commits/\$commit_sha" --jq' "$RUN_PR"
# The classification is recorded for diagnosis.
assert_true "summary_records_commit_files" grep -q '"commit_files"' "$RUN_PR"
# And the standing rule that makes a fetch-shaped concern wrong at the source.
assert_true "prompt_rules_out_missing_context" \
    grep -q 'Context you were not given is NEVER itself' "$VERIFIER_PROMPT"

echo "[test-commit-readback] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
