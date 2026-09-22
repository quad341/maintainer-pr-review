#!/usr/bin/env bash
#
# test-entry-gate.sh — verify the hard maintained-repo entry gate
# (gm-ar1hboe) and the hard DENY_REPOS list (gm-qcpc28). mpr must refuse
# to run on non-maintained repos BEFORE any network call, at both run-pr.sh
# and review-pr.sh entry, and the order queue must drop non-maintained repos
# from scope.
#
# There are TWO distinct refusal paths, checked in this order in
# run-pr.sh / review-pr.sh (see repo-policy.py):
#
#   1. DENY_REPOS (is_denied_repo)   — hard deny, exit 4, message contains
#      "DENY_REPOS list". GC_MPR_ALLOW_UNMAINTAINED does NOT bypass it.
#   2. maintained scope (is_maintained_repo) — exit 3, message contains
#      "not in maintained scope". GC_MPR_ALLOW_UNMAINTAINED DOES bypass it.
#
# We exercise each path with a repo that lands in exactly that bucket:
#   DENIED_REPO       — in DENY_REPOS                  → path 1
#   UNMAINTAINED_REPO — neither maintained nor denied  → path 2
#   gastownhall/gascity — maintained                   → neither (passes)

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
source "$TEST_DIR/lib/tmp.sh"

# A repo on the hard DENY_REPOS list (repo-policy.py). Off-limits entirely.
DENIED_REPO="gastownhall/beads"
# A repo that is neither maintained nor denied — repo-policy.py returns the
# DEFAULT_POLICY (is_maintained_repo=false, is_denied_repo=false), so it hits
# the maintained-scope gate, NOT the deny gate. A synthetic name is used on
# purpose: it makes the test independent of any real third-party repo and
# documents that "any unknown repo" lands here.
UNMAINTAINED_REPO="example-org/some-contrib-repo"

# Isolate from the LIVE pack state tree (gm-vrjoxd): the maintained-repo case
# invokes review-pr.sh with a sentinel PR (--pr 9999 --repo gastownhall/gascity),
# which would otherwise leak a pr-9999 run-dir into .gc/maintainer-pr-review when
# this file is run standalone. (run-all.sh also isolates; this covers direct runs.)
# No trap needed: this lives inside $MPR_TEST_TMPROOT, which lib/tmp.sh removes
# on EXIT (and keeps under MPR_TEST_KEEP_TMP=1, so a failed run is inspectable).
ARTIFACT_ROOT_TMP="$(mpr_test_tmpdir artifacts)"
export ARTIFACT_ROOT="$ARTIFACT_ROOT_TMP"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

# Run an mpr entrypoint ($1 = run-pr|review-pr) against $2=repo with extra
# env in $3 (string of "VAR=val VAR2=val2", may be empty). Captures rc into
# RC, stderr into ERR_FILE, and the gh invocation log into GH_LOG. Asserts
# nothing — the caller does.
RC=""; ERR_FILE=""; GH_LOG=""
invoke_entrypoint() {
    local cmd="$1" repo="$2" extra_env="${3:-}" bin_dir
    bin_dir="$(with_fake_gh)"
    GH_LOG="$(mpr_test_tmpfile ghlog)"; : > "$GH_LOG"
    ERR_FILE="$(mpr_test_tmpfile err)"
    # shellcheck disable=SC2086 # extra_env is intentionally word-split
    env PATH="$bin_dir:$PATH" FAKE_GH_LOG="$GH_LOG" $extra_env \
        bash "$PACK_DIR/commands/${cmd}.sh" \
        --pr 4004 --repo "$repo" >/dev/null 2>"$ERR_FILE"
    RC=$?
}

assert_no_network() {
    local name="$1"
    if [[ ! -s "$GH_LOG" ]]; then
        record_pass "$name/no-network"
    else
        record_fail "$name/no-network" "gh called: $(cat "$GH_LOG")"
    fi
}

assert_rc() {
    local name="$1" want="$2"
    if [[ "$RC" -eq "$want" ]]; then
        record_pass "$name/exit-$want"
    else
        record_fail "$name/exit-$want" "rc=$RC (wanted $want)"
    fi
}

assert_stderr_contains() {
    local name="$1" needle="$2"
    if grep -Fq "$needle" "$ERR_FILE"; then
        record_pass "$name/message"
    else
        record_fail "$name/message" "stderr: $(cat "$ERR_FILE")"
    fi
}

assert_stderr_absent() {
    local name="$1" needle="$2"
    if grep -Fq "$needle" "$ERR_FILE"; then
        record_fail "$name" "unexpected '$needle' in stderr: $(cat "$ERR_FILE")"
    else
        record_pass "$name"
    fi
}

# ---------- path 1: DENY_REPOS — hard refuse, exit 4, no network ----------

case_deny_refused() {
    local cmd="$1"
    invoke_entrypoint "$cmd" "$DENIED_REPO" ""
    assert_rc "$cmd/denied" 4
    assert_no_network "$cmd/denied"
    assert_stderr_contains "$cmd/denied" "DENY_REPOS list"
}

# The whole point of DENY_REPOS: the override that loosens the scope gate
# must NOT loosen the deny gate. Without this case the deny list could be
# silently bypassed by GC_MPR_ALLOW_UNMAINTAINED and the tests stay green.
case_deny_not_bypassed_by_override() {
    local cmd="$1"
    invoke_entrypoint "$cmd" "$DENIED_REPO" "GC_MPR_ALLOW_UNMAINTAINED=1"
    assert_rc "$cmd/denied-override" 4
    assert_no_network "$cmd/denied-override"
    assert_stderr_contains "$cmd/denied-override" "DENY_REPOS list"
}

# ---------- path 2: maintained scope — refuse, exit 3, no network ----------

case_unmaintained_refused() {
    local cmd="$1"
    invoke_entrypoint "$cmd" "$UNMAINTAINED_REPO" ""
    assert_rc "$cmd/unmaintained" 3
    assert_no_network "$cmd/unmaintained"
    assert_stderr_contains "$cmd/unmaintained" "not in maintained scope"
}

# Override DOES bypass the maintained-scope gate (path 2 only). On a
# non-denied unmaintained repo the run must proceed past the gate — neither
# refusal message present. (We assert message-absence rather than a gh call:
# an unmaintained repo has labels_enabled=false, so no gh fires immediately
# after the gate; matching case_maintained_passes_gate's robust pattern.)
case_override_bypasses_scope_gate() {
    invoke_entrypoint "review-pr" "$UNMAINTAINED_REPO" "GC_MPR_ALLOW_UNMAINTAINED=1" || true
    assert_stderr_absent "override/bypasses-scope-gate" "not in maintained scope"
    assert_stderr_absent "override/no-deny-message" "DENY_REPOS list"
}

# ---------- maintained repo is NOT refused by either gate ----------

case_maintained_passes_gate() {
    local bin_dir gh_log err
    bin_dir="$(with_fake_gh)"
    gh_log="$(mpr_test_tmpfile ghlog)"; : > "$gh_log"
    err="$(mpr_test_tmpfile err)"

    # gascity IS maintained — neither gate fires. The run will not complete
    # cleanly under fake gh, but both refusal lines must be absent.
    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$gh_log" \
    bash "$PACK_DIR/commands/review-pr.sh" \
        --pr 9999 --repo gastownhall/gascity >/dev/null 2>"$err" || true

    if grep -Fq "not in maintained scope" "$err" || grep -Fq "DENY_REPOS list" "$err"; then
        record_fail "maintained/passes-gate" "gate wrongly refused gascity: $(cat "$err")"
    else
        record_pass "maintained/passes-gate"
    fi
}

# ---------- order-review-queue.py drops non-maintained repos ----------

repos_from_env_for() {
    GC_CITY_ROOT="$(cd "$PACK_DIR/../.." && pwd)" \
    MAINTAINER_PR_REVIEW_REPOS="$1" \
    python3 - <<PY 2>/dev/null
import importlib.util, pathlib
p = pathlib.Path("$PACK_DIR/scripts/order-review-queue.py")
spec = importlib.util.spec_from_file_location("orq", p)
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(repr(m.repos_from_env()))
PY
}

case_queue_drops_denied() {
    local out
    out="$(repos_from_env_for "$DENIED_REPO")"
    if [[ "$out" == "[]" ]]; then
        record_pass "queue/drops-denied-from-env"
    else
        record_fail "queue/drops-denied-from-env" "repos_from_env() = $out"
    fi
}

case_queue_drops_unmaintained() {
    local out
    out="$(repos_from_env_for "$UNMAINTAINED_REPO")"
    if [[ "$out" == "[]" ]]; then
        record_pass "queue/drops-unmaintained-from-env"
    else
        record_fail "queue/drops-unmaintained-from-env" "repos_from_env() = $out"
    fi
}

case_queue_keeps_maintained() {
    local out
    out="$(repos_from_env_for "gastownhall/gascity,$DENIED_REPO")"
    if [[ "$out" == "['gastownhall/gascity']" ]]; then
        record_pass "queue/keeps-gascity-drops-denied"
    else
        record_fail "queue/keeps-gascity-drops-denied" "repos_from_env() = $out"
    fi
}

# ---------- run all ----------

# Path 1 (DENY_REPOS) at both entrypoints, with and without the override.
case_deny_refused run-pr
case_deny_refused review-pr
case_deny_not_bypassed_by_override run-pr
case_deny_not_bypassed_by_override review-pr

# Path 2 (maintained scope) at both entrypoints.
case_unmaintained_refused run-pr
case_unmaintained_refused review-pr
case_override_bypasses_scope_gate

# Maintained repo passes both gates.
case_maintained_passes_gate

# Order-queue env filtering.
case_queue_drops_denied
case_queue_drops_unmaintained
case_queue_keeps_maintained

echo
echo "entry-gate tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
