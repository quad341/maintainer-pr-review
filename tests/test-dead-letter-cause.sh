#!/usr/bin/env bash
#
# test-dead-letter-cause.sh — INCIDENT 2026-08-22 §7/§10.
#
# THE BUG
#   The retry ladder could not tell "this PR failed review" from "we were down".
#   On 2026-08-23 03:38 it permanently ejected gastownhall/gascity#4878 — a
#   MERGEABLE PR, no conflicts, no failing checks — after five attempts, every
#   one of which failed because OUR OWN capacity was out:
#
#       claude: [model-router] all accounts at weight 0 (rate-limited)   OURS
#       codex:  input_too_large                                       partly ours
#       qwen:   400 from our own server at 127.0.0.1:8080             OURS
#
# THE RULE (operator ruling, INCIDENT §7)
#   A dead-letter is an assertion about a PULL REQUEST. When every signal we hold
#   is an assertion about US, we have learned nothing about the PR and must not
#   make one. So: if ANY leg failed for a reason of ours, the attempt classifies
#   as upstream_capacity and is NOT terminal.
#
# WHAT THIS ASSERTS, and why these and not exit codes
#   1. PRECEDENCE — capacity beats too_large even when both are present. That is
#      the exact #4987/#4878 shape; get it backwards and the PR is ejected.
#   2. AGREEMENT  — the shell classifier (gates SPEND) and the Python one (gates
#      TERMINALITY) return the same answer on the same tree. They are two
#      implementations of one rule; drift means one half protects and the other
#      ejects.
#   3. NON-TERMINAL — at MAX_FAIL_ATTEMPTS, a capacity failure does not set
#      dead_lettered, and a too_large one does. This is the actual fix.
#   4. THE INVERSION GUARD — mpr_intake_all_failed must be right in BOTH
#      directions. Its first version returned a numeric flag directly, so 0
#      ("a leg succeeded") read as shell-true and inverted every answer. It was
#      caught only because a run WITHOUT ensemble-status.json exercised the
#      fallback; the runs used to spot-check it all had one.
#   5. NOT-EMPTY-IS-NOT-OK — review-pr.sh stubs a failed leg with a 191-byte
#      "Status: failed" file, so a size test says "produced output". The first
#      negative cache used a size test and was inert on the only shape it existed
#      to catch.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
QUEUE="$PACK_DIR/scripts/order-review-queue.py"
LIB="$PACK_DIR/scripts/review-failure-lib.sh"

source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/review-failure-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

ART="$(mktemp -d -p "$MPR_TEST_TMPROOT" art.XXXXXX)"
OWNER=acme; REPO=widget

# mk_run <pr> <stamp> — a run dir with the REAL layout (intake/ subdir).
mk_run() {
    local d="$ART/${OWNER}-${REPO}/pr-${1}/runs/${2}"
    mkdir -p "$d/intake"
    printf '%s\n' "$d"
}

# The three failure shapes, in the providers' own words, copied from the live
# artifacts of gastownhall/gascity#4878 run 20260823T103715Z.
plant_capacity_claude() {
    printf "[model-router] all accounts at weight 0 (all rate-limited?); picking first enabled\n" \
        > "$1/intake/claude-review.stderr.txt"
    printf "[03:37:56] You've hit your weekly limit · resets Aug 28, 3am (America/Los_Angeles)\n" \
        > "$1/intake/claude-review.md"
}
plant_capacity_qwen() {
    printf '400 Client Error: Bad Request for url: http://127.0.0.1:8080/v1/chat/completions\n' \
        > "$1/intake/qwen-review.stderr.txt"
    printf '# Qwen Intake Review\n\nStatus: failed\n\nSee stderr:\n%s\n' \
        "$1/intake/qwen-review.stderr.txt" > "$1/intake/qwen-review.md"
}
plant_too_large_codex() {
    printf 'Error: turn/start failed: Input exceeds the maximum length of 1048576 characters. (code -32602), data: {"input_error_code":"input_too_large","max_chars":1048576,"actual_chars":1225448}\n' \
        > "$1/intake/codex-review.stderr.txt"
    printf '# Codex Intake Review\n\nStatus: failed\n\nSee stderr:\n%s\n' \
        "$1/intake/codex-review.stderr.txt" > "$1/intake/codex-review.md"
}
ensemble() { printf '{"qwen":"%s","claude":"%s","codex":"%s","completed_count":%s,"ensemble_state":"degraded"}\n' \
    "$2" "$3" "$4" "$5" > "$1/ensemble-status.json"; }

# ── 1. PRECEDENCE: ours wins over too_large ──────────────────────────────────

rd="$(mk_run 100 20260823T103715Z)"
plant_capacity_claude "$rd"; plant_capacity_qwen "$rd"; plant_too_large_codex "$rd"
ensemble "$rd" failed failed failed 0
assert_eq "precedence.capacity_beats_too_large" \
    "$(mpr_classify_intake_failure "$rd")" "upstream_capacity"

# too_large ALONE, with no capacity signal anywhere, must still classify as
# too_large — otherwise the fix would make every failure non-terminal and the
# dead-letter would stop working at all.
rd2="$(mk_run 101 20260823T103715Z)"
plant_too_large_codex "$rd2"
printf '# Qwen Intake Review\n\nStatus: failed\n' > "$rd2/intake/qwen-review.md"
printf '# Claude Intake Review\n\nStatus: failed\n' > "$rd2/intake/claude-review.md"
ensemble "$rd2" failed failed failed 0
assert_eq "precedence.too_large_alone" \
    "$(mpr_classify_intake_failure "$rd2")" "too_large"

rd3="$(mk_run 102 20260823T103715Z)"
printf '# Qwen Intake Review\n\nStatus: failed\n' > "$rd3/intake/qwen-review.md"
ensemble "$rd3" failed failed failed 0
assert_eq "precedence.unknown_when_silent" \
    "$(mpr_classify_intake_failure "$rd3")" "unknown"

# CONFLICTING (gm-fd2pxd): mergeable ground truth beats every regex-derived
# cause below it, even when a capacity/too_large signal is ALSO present. Real
# shape is `gh pr view --json`'s output; only .mergeable matters here.
plant_metadata() { printf '{"mergeable":"%s"}\n' "$2" > "$1/metadata.json"; }

rd4="$(mk_run 110 20260823T103715Z)"
plant_capacity_claude "$rd4"; plant_too_large_codex "$rd4"
plant_metadata "$rd4" CONFLICTING
ensemble "$rd4" failed failed failed 0
assert_eq "precedence.conflicting_beats_capacity_and_too_large" \
    "$(mpr_classify_intake_failure "$rd4")" "conflicting"

# The mergeable check must fire BEFORE the "no readable artifacts" early
# return -- a CONFLICTING PR can fail before any intake leg writes content.
rd5="$(mk_run 111 20260823T103715Z)"
plant_metadata "$rd5" CONFLICTING
assert_eq "precedence.conflicting_with_no_intake_content" \
    "$(mpr_classify_intake_failure "$rd5")" "conflicting"

# ── 2. all-failed detection, BOTH directions and BOTH paths ──────────────────

# 2a. All three failed, ensemble-status present.
if mpr_intake_all_failed "$rd"; then
    record_pass "allfailed.primary_true"
else
    record_fail "allfailed.primary_true" "completed_count=0 was not read as all-failed"
fi

# 2b. THE INVERSION GUARD. One leg genuinely completed — must be FALSE.
rd_ok="$(mk_run 103 20260823T103715Z)"
plant_capacity_qwen "$rd_ok"; plant_too_large_codex "$rd_ok"
printf '## Verdict\nauto-merge\n\nLooks good.\n' > "$rd_ok/intake/claude-review.md"
ensemble "$rd_ok" failed completed failed 1
if mpr_intake_all_failed "$rd_ok"; then
    record_fail "allfailed.primary_false" "a run with a completed leg was called all-failed"
else
    record_pass "allfailed.primary_false"
fi

# 2c/2d. The SAME two trees with ensemble-status.json removed, so the fallback
# runs. The inversion lived here and nowhere else.
rd_f="$(mk_run 104 20260823T103715Z)"
plant_capacity_claude "$rd_f"; plant_capacity_qwen "$rd_f"; plant_too_large_codex "$rd_f"
if mpr_intake_all_failed "$rd_f"; then
    record_pass "allfailed.fallback_true"
else
    record_fail "allfailed.fallback_true" "fallback missed an all-failed run"
fi

rd_fok="$(mk_run 105 20260823T103715Z)"
plant_capacity_qwen "$rd_fok"
printf '## Verdict\nauto-merge\n\nLooks good.\n' > "$rd_fok/intake/claude-review.md"
if mpr_intake_all_failed "$rd_fok"; then
    record_fail "allfailed.fallback_false" "fallback called a healthy run all-failed (return inverted?)"
else
    record_pass "allfailed.fallback_false"
fi

# 2e. NOT-EMPTY IS NOT OK. Every leg carries a non-empty "Status: failed" stub,
#     which is what defeated the original size test. No ensemble-status.json, so
#     only content can decide.
rd_stub="$(mk_run 106 20260823T103715Z)"
for leg in qwen claude codex; do
    printf '# %s Intake Review\n\nStatus: failed\n\nSee stderr:\n/dev/null\n' "$leg" \
        > "$rd_stub/intake/${leg}-review.md"
done
sizes="$(stat -c%s "$rd_stub"/intake/*-review.md | tr '\n' ' ')"
if mpr_intake_all_failed "$rd_stub"; then
    record_pass "allfailed.stub_is_not_output"
else
    record_fail "allfailed.stub_is_not_output" "non-empty failure stubs (bytes: $sizes) read as real reviews"
fi

# ── 3. AGREEMENT: the Python classifier must match the shell one ─────────────

py_cause() {
    ARTIFACT_ROOT="$ART" python3 - "$1" "$2" <<'PY'
import importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("q", os.environ["QUEUE_PATH"])
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
q.ARTIFACT_ROOT = Path(os.environ["ARTIFACT_ROOT"])
print(q.classify_failure_cause(sys.argv[1], sys.argv[2]))
PY
}
export QUEUE_PATH="$QUEUE"

for pr in 100 101 102 110 111; do
    sh_c="$(mpr_classify_intake_failure "$ART/${OWNER}-${REPO}/pr-${pr}/runs/20260823T103715Z")"
    py_c="$(py_cause "${OWNER}/${REPO}" "$pr")"
    assert_eq "agreement.pr${pr}" "$py_c" "$sh_c"
done

# ── 4. THE FIX: capacity is not terminal, too_large is ───────────────────────

dead_after_max() {  # <cause> ; echoes True/False
    ARTIFACT_ROOT="$ART" MPR_QUEUE_MAX_FAIL_ATTEMPTS=3 python3 - "$1" <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("q", os.environ["QUEUE_PATH"])
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
cause = sys.argv[1]
state = {"prs": {}}
pr = {"number": 1, "headRefOid": "deadbeef", "mergeable": "MERGEABLE"}
for _ in range(q.MAX_FAIL_ATTEMPTS):
    q.record_failed_attempt(state, "acme/widget", pr, 1, "", fail_cause=cause)
e = state["prs"]["acme/widget#1"]
print(f'{e["dead_lettered"]} {e["attempt_count"]} {e["fail_cause"]}')
PY
}
assert_eq "terminal.capacity_not_dead_lettered" "$(dead_after_max upstream_capacity)" \
    "False 3 upstream_capacity"
assert_eq "terminal.too_large_dead_lettered"    "$(dead_after_max too_large)" \
    "True 3 too_large"
assert_eq "terminal.unknown_dead_lettered"      "$(dead_after_max unknown)" \
    "True 3 unknown"
assert_eq "terminal.conflicting_not_dead_lettered" "$(dead_after_max conflicting)" \
    "False 3 conflicting"

# ── 5. run-pr exit 8 (DEFERRED) must not count as a failed attempt ───────────

deferred_keeps_count() {
    ARTIFACT_ROOT="$ART" python3 - <<'PY'
import importlib.util, os
spec = importlib.util.spec_from_file_location("q", os.environ["QUEUE_PATH"])
q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
state = {"prs": {}}
pr = {"number": 1, "headRefOid": "deadbeef", "mergeable": "MERGEABLE"}
q.record_failed_attempt(state, "acme/widget", pr, 1, "", fail_cause="unknown")
before = state["prs"]["acme/widget#1"]["attempt_count"]
for _ in range(10):
    q.record_deferred_attempt(state, "acme/widget", pr)
e = state["prs"]["acme/widget#1"]
print(f'{before} {e["attempt_count"]} {e["dead_lettered"]}')
PY
}
assert_eq "deferred.does_not_increment" "$(deferred_keeps_count)" "1 1 False"

# ── 6. the negative cache: capacity strikes expire, others do not ────────────

CACHE_ART="$(mktemp -d -p "$MPR_TEST_TMPROOT" cache.XXXXXX)"
plant_cache() {  # <pr> <head> <attempts> <cause> <age_seconds>
    local d="$CACHE_ART/${OWNER}-${REPO}/pr-${1}"
    mkdir -p "$d"
    printf '{"head_oid":"%s","attempts":%s,"cause":"%s","last_failure_ts":%s}\n' \
        "$2" "$3" "$4" "$(( $(date +%s) - $5 ))" > "$d/intake-failures.json"
}

plant_cache 200 head-a 3 too_large 60
if mpr_intake_blocked "$CACHE_ART" "$OWNER" "$REPO" 200 head-a >/dev/null; then
    record_pass "cache.too_large_blocks"
else
    record_fail "cache.too_large_blocks" "a too_large strike at cap did not block"
fi

# The whole point: a capacity strike must NOT be a life sentence.
plant_cache 201 head-a 3 upstream_capacity 60
if mpr_intake_blocked "$CACHE_ART" "$OWNER" "$REPO" 201 head-a >/dev/null; then
    record_pass "cache.capacity_blocks_during_cooldown"
else
    record_fail "cache.capacity_blocks_during_cooldown" "did not back off at all"
fi

plant_cache 202 head-a 3 upstream_capacity 7200   # cooldown default is 3600
if mpr_intake_blocked "$CACHE_ART" "$OWNER" "$REPO" 202 head-a >/dev/null; then
    record_fail "cache.capacity_expires" \
        "our own outage permanently ejected the PR from the cache instead of the queue"
else
    record_pass "cache.capacity_expires"
fi

# A new head always resets, whatever the cause.
plant_cache 203 head-OLD 99 too_large 60
if mpr_intake_blocked "$CACHE_ART" "$OWNER" "$REPO" 203 head-NEW >/dev/null; then
    record_fail "cache.new_head_resets" "a force-push did not clear the strike"
else
    record_pass "cache.new_head_resets"
fi

echo
echo "dead-letter-cause: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
