#!/usr/bin/env bash
#
# test-draft-gate.sh — verify the "skip drafts entirely" gate (operator ruling
# 2026-09-12, gm-5o725f, Discord msg 1548147695548375201: "we should not be
# reviewing drafts in general. we assume the author will publish when it's
# ready for review.").
#
# Five required behaviors, from the bead:
#   1. the queue never selects an isDraft PR             -> pr_in_scope()
#   2. run-pr refuses a draft BEFORE intake, no ensemble,
#      nothing posted                                     -> run-pr.sh gate
#   3. a PR turned back to draft is not re-reviewed until
#      ready again                                        -> same gate,
#      re-derived live every tick; no extra state to test beyond #2/#4
#   4. a draft that becomes ready re-enters the queue
#      normally                                           -> same pr_in_scope()
#      filter as #1; nothing test-specific to add
#   5. --allow-draft escape hatch, operator only           -> both entrypoints,
#      refused from the queue
#
# run-pr.sh cases invoke the real entrypoint under the fake gh shim
# (tests/lib/fake-gh.sh) and MUST strip GC_TEMPLATE/GC_AGENT: an agent session
# invoking this file carries its own GC_TEMPLATE/GC_AGENT (e.g.
# pack-author.pack-author), which trips run-pr's caller-authority gate
# (operator directive 2026-06-16, exit 3) before the draft gate is ever
# reached — making the test's outcome depend on who runs it. Same fix as
# test-clear-hold-closes-triage-bead.sh's `env -u GC_AGENT ...`.
#
# publish-review.sh has no analogous caller gate (grepped: no GC_TEMPLATE/
# GC_AGENT reference in that file), so its cases below do not strip them,
# matching test-publish-silencer.sh's existing convention.
#
# Deliberately no `set -e`: the draft-refusal cases exit 14 by design, and a
# bare `set -e` script would abort at the first such invocation before any
# assertion runs. Matches test-entry-gate.sh / test-run-lock.sh's style, NOT
# test-publish-silencer.sh's -- every one of ITS cases happens to exit 0.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
DISP="$PACK_DIR/scripts/order-review-queue.py"
source "$TEST_DIR/lib/tmp.sh"

# Isolate from the LIVE pack state tree (gm-vrjoxd) — same reasoning as
# test-entry-gate.sh: the run-pr.sh cases below use a sentinel PR
# (--pr 9999 --repo gastownhall/gascity), which would otherwise leak a
# pr-9999 run-dir into .gc/maintainer-pr-review when this file is run
# standalone (run-all.sh also isolates; this covers direct runs).
ARTIFACT_ROOT_TMP="$(mpr_test_tmpdir artifacts)"
export ARTIFACT_ROOT="$ARTIFACT_ROOT_TMP"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then record_pass "$name"
    else record_fail "$name" "got '$got', want '$want'"; fi
}
assert_contains() {
    local name="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then record_pass "$name"
    else record_fail "$name" "missing '$needle' in: $haystack"; fi
}

with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

make_run_dir() {
    local tmp
    tmp="$(mpr_test_tmpdir rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    printf '%s' "$tmp"
}

DRAFT_MSG="is a draft; refusing before intake"
QUEUE_OVERRIDE_MSG="refusing: --allow-draft from the autonomous queue"

# ---------------------------------------------------------------------------
# run-pr.sh cases
# ---------------------------------------------------------------------------

# Invoke run-pr.sh --pr 9999 --repo gastownhall/gascity with extra env in $1
# ("VAR=val VAR2=val2", word-split intentionally) and extra CLI args in "$@".
# Captures rc into RC, stderr into ERR_FILE, gh invocation log into GH_LOG.
# Strips GC_TEMPLATE/GC_AGENT (see header). A bounded `timeout` guards the
# cases that run far enough to shell out to review-pr.sh -- empirically
# ~0.5s end-to-end under the fake shim, but this is the first test file to
# let run-pr.sh run this far, so a generous ceiling is cheap insurance
# against a future change turning a should-be-fast local path into a hang.
RC=""; ERR_FILE=""; GH_LOG=""
invoke_run_pr() {
    local extra_env="${1:-}" bin_dir
    shift || true
    bin_dir="$(with_fake_gh)"
    GH_LOG="$(mpr_test_tmpfile ghlog)"; : > "$GH_LOG"
    ERR_FILE="$(mpr_test_tmpfile err)"
    # shellcheck disable=SC2086 # extra_env is intentionally word-split
    env -u GC_TEMPLATE -u GC_AGENT PATH="$bin_dir:$PATH" FAKE_GH_LOG="$GH_LOG" $extra_env \
        timeout 20 bash "$PACK_DIR/commands/run-pr.sh" \
        --pr 9999 --repo gastownhall/gascity "$@" >/dev/null 2>"$ERR_FILE"
    RC=$?
}

# ---- case: non-draft PR proceeds past the draft gate ----
case_nondraft_passes() {
    invoke_run_pr "FAKE_GH_IS_DRAFT=false"

    if grep -Fq "$DRAFT_MSG" "$ERR_FILE"; then
        record_fail "run-pr/nondraft-passes" "draft-refusal message present on a non-draft PR: $(cat "$ERR_FILE")"
    else
        record_pass "run-pr/nondraft-passes"
    fi
    if grep -Fq "$QUEUE_OVERRIDE_MSG" "$ERR_FILE"; then
        record_fail "run-pr/nondraft-no-queue-msg" "queue-override message present unexpectedly: $(cat "$ERR_FILE")"
    else
        record_pass "run-pr/nondraft-no-queue-msg"
    fi
    # First gh call must be the cheap isDraft probe, not anything heavier.
    if [[ -s "$GH_LOG" ]] && head -1 "$GH_LOG" | grep -q -- '--json isDraft'; then
        record_pass "run-pr/nondraft-probes-isdraft-first"
    else
        record_fail "run-pr/nondraft-probes-isdraft-first" "first gh call: $(head -1 "$GH_LOG" 2>/dev/null)"
    fi
}

# ---- case: draft PR refused before intake, no ensemble, nothing posted ----
case_draft_refused() {
    invoke_run_pr "FAKE_GH_IS_DRAFT=true"

    assert_eq "run-pr/draft-refused/exit" "$RC" "14"
    assert_contains "run-pr/draft-refused/message" "$(cat "$ERR_FILE")" "$DRAFT_MSG"
    assert_contains "run-pr/draft-refused/message-cites-bead" "$(cat "$ERR_FILE")" "gm-5o725f"

    # Exactly one gh call: the isDraft probe. No stack walk, no ensemble, no
    # comment/review/merge call of any kind reached GitHub.
    local gh_lines
    gh_lines="$(wc -l < "$GH_LOG" | tr -d ' ')"
    assert_eq "run-pr/draft-refused/single-gh-call" "$gh_lines" "1"
    if grep -q -- '--json isDraft' "$GH_LOG"; then
        record_pass "run-pr/draft-refused/gh-call-is-isdraft-probe"
    else
        record_fail "run-pr/draft-refused/gh-call-is-isdraft-probe" "$(cat "$GH_LOG")"
    fi
}

# ---- case: --allow-draft bypasses the gate for a draft PR ----
case_allow_draft_bypasses() {
    invoke_run_pr "FAKE_GH_IS_DRAFT=true" --allow-draft

    if grep -Fq "$DRAFT_MSG" "$ERR_FILE"; then
        record_fail "run-pr/allow-draft-bypasses" "draft still refused despite --allow-draft: $(cat "$ERR_FILE")"
    else
        record_pass "run-pr/allow-draft-bypasses"
    fi
}

# ---- case: --allow-draft from the queue is refused (operator-only) ----
case_allow_draft_refused_from_queue() {
    invoke_run_pr "FAKE_GH_IS_DRAFT=true GC_MPR_QUEUE_RUN=1" --allow-draft

    assert_eq "run-pr/allow-draft-from-queue/exit" "$RC" "2"
    assert_contains "run-pr/allow-draft-from-queue/message" "$(cat "$ERR_FILE")" "$QUEUE_OVERRIDE_MSG"
    # Refused before even the cheap isDraft probe -- no gh call at all.
    if [[ ! -s "$GH_LOG" ]]; then
        record_pass "run-pr/allow-draft-from-queue/no-network"
    else
        record_fail "run-pr/allow-draft-from-queue/no-network" "gh called: $(cat "$GH_LOG")"
    fi
}

# ---------------------------------------------------------------------------
# publish-review.sh cases
# ---------------------------------------------------------------------------

# ---- case: draft PR refused before the first post ----
case_publish_draft_refused() {
    local run_dir bin_dir log err rc
    run_dir="$(make_run_dir)"
    bin_dir="$(with_fake_gh)"
    log="$run_dir/_gh.log"; : > "$log"
    err="$(mpr_test_tmpfile err)"

    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$log" \
    FAKE_GH_IS_DRAFT="true" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category fix-merge >/dev/null 2>"$err"
    rc=$?

    assert_eq "publish-review/draft-refused/exit" "$rc" "14"
    assert_contains "publish-review/draft-refused/message" "$(cat "$err")" "is a draft; refusing to post"
    assert_contains "publish-review/draft-refused/message-cites-bead" "$(cat "$err")" "gm-5o725f"

    if [[ -e "$run_dir/publish-result.json" ]]; then
        record_fail "publish-review/draft-refused/no-result-file" "publish-result.json was written despite draft refusal"
    else
        record_pass "publish-review/draft-refused/no-result-file"
    fi

    local gh_lines
    gh_lines="$(wc -l < "$log" | tr -d ' ')"
    assert_eq "publish-review/draft-refused/single-gh-call" "$gh_lines" "1"
}

# ---- case: --allow-draft bypasses publish-review's gate too ----
case_publish_allow_draft_bypasses() {
    local run_dir bin_dir log err rc status
    run_dir="$(make_run_dir)"
    bin_dir="$(with_fake_gh)"
    log="$run_dir/_gh.log"; : > "$log"
    err="$(mpr_test_tmpfile err)"

    # fake gh user returns 'fake-maintainer'; fixture author is
    # 'fake-contributor' — they differ, so the normal approve+merge path runs
    # (same reasoning as test-publish-silencer.sh's test_open_proceeds).
    # Category is auto-merge, not fix-merge: this test is about the draft
    # gate, not fix-pending semantics, and fix-merge with no fix-executor
    # result would incorrectly trip the gm-kxx5i2 fix_pending gate.
    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$log" \
    FAKE_GH_IS_DRAFT="true" \
    FAKE_GH_PR_STATE="OPEN" \
    FAKE_GH_MERGEABLE="MERGEABLE" \
    FAKE_GH_USER="fake-maintainer" \
    bash "$PACK_DIR/commands/publish-review.sh" \
        --run-dir "$run_dir" --category auto-merge --allow-draft >/dev/null 2>"$err"
    rc=$?

    assert_eq "publish-review/allow-draft-bypasses/exit" "$rc" "0"
    status="$(jq -r '.status' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    assert_eq "publish-review/allow-draft-bypasses/status" "$status" "published"
}

# ---------------------------------------------------------------------------
# order-review-queue.py: pr_in_scope() + process_one()/SKIP_DRAFT_PR
# ---------------------------------------------------------------------------

# ---- required behavior #1 (and #4, same filter): the queue never selects an
# isDraft PR, regardless of any other field.
case_queue_excludes_draft() {
    local out
    out="$(python3 - "$DISP" <<'PY' 2>&1
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

draft_pr = {"number": 1, "isDraft": True, "title": "x", "author": {"login": "someone"}}
print("draft_excluded", m.pr_in_scope(draft_pr) is False)
PY
)"
    assert_contains "queue/pr_in_scope-excludes-draft" "$out" "draft_excluded True"
}

# ---- required behavior #5 continued: dispatcher honors SKIP_DRAFT_PR exactly
# like SKIP_DUPLICATE_RUN -- state untouched, no dead-letter, clean tick. This
# is the narrow TOCTOU race the comment above SKIP_DRAFT_PR describes: the
# queue's own scope filter already excludes drafts, so this only fires if a
# PR turns draft between the queue's fetch and run-pr's own re-check.
case_dispatcher_honors_skip_draft() {
    local out
    out="$(python3 - "$DISP" <<'PY' 2>&1
import importlib.util, pathlib, sys, types
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

called = {"save": False}
m.save_state = lambda *a, **k: called.__setitem__("save", True)
m.subprocess.run = lambda *a, **k: types.SimpleNamespace(
    returncode=m.SKIP_DRAFT_PR, stdout="", stderr="")

state = {}
pr = {"number": 3181, "url": "https://github.com/o/r/pull/3181", "headRefOid": "deadbeef"}
rc = m.process_one("o/r", pr, state)
entry = state.get("prs", {}).get("o/r#3181", {})
print("rc", rc)
print("save_called", called["save"])
print("in_flight_cleared", "in_flight_since" not in entry and "in_flight_head_sha" not in entry)
print("no_phantom_failure", "fail_cause" not in entry and "last_status" not in entry)
PY
)"
    assert_contains "queue/skip_draft-returns-0"        "$out" "rc 0"
    assert_contains "queue/skip_draft-saves-state"      "$out" "save_called True"
    assert_contains "queue/skip_draft-clears-in-flight" "$out" "in_flight_cleared True"
    assert_contains "queue/skip_draft-no-phantom-fail"  "$out" "no_phantom_failure True"
}

# ---- cross-file contract: SKIP_DRAFT_PR must equal run-pr.sh's actual
# `exit 14` on the draft-refusal path, independently re-derived from source
# (not from a runtime RC) -- same philosophy as test-run-lock.sh's
# SKIP_CONST/LOSER_EXIT pattern for SKIP_DUPLICATE_RUN.
case_skip_draft_contract() {
    local const runpr_exit
    const="$(grep -E '^SKIP_DRAFT_PR[[:space:]]*=' "$DISP" | grep -oE '[0-9]+' | head -1)"
    runpr_exit="$(grep -A5 -F "$DRAFT_MSG" "$PACK_DIR/commands/run-pr.sh" \
        | grep -oE 'exit [0-9]+' | head -1 | grep -oE '[0-9]+')"
    assert_eq "contract/skip_draft_const_is_14"    "$const" "14"
    assert_eq "contract/run_pr_exit_matches_const" "$runpr_exit" "$const"
}

case_nondraft_passes
case_draft_refused
case_allow_draft_bypasses
case_allow_draft_refused_from_queue
case_publish_draft_refused
case_publish_allow_draft_bypasses
case_queue_excludes_draft
case_dispatcher_honors_skip_draft
case_skip_draft_contract

echo
echo "draft-gate tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
