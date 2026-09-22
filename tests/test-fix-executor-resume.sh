#!/usr/bin/env bash
#
# test-fix-executor-resume.sh — gm-qzfofd: a fix-executor attempt killed by
# the order's own timeout (mid gate-check, or after gate-check passed but
# before the push landed) must be resumable on the next order tick without
# re-paying for the model call that already produced a good commit.
#
# THE PROBLEM
#   order-review-queue.py runs run-pr.sh synchronously inside one order
#   tick. If the tick's own timeout fires, the controller SIGKILLs the
#   whole process tree — no trap, no graceful shutdown. Before this bead,
#   every retry after such a kill re-cloned, re-checked-out, and re-ran the
#   ~30min model call from scratch, even when the prior attempt had already
#   built (and possibly gate-checked) a good commit that never got to push.
#
# THE FIX
#   Tier 1 (see test-unpushed-commit-rescue.sh's CONTRACT section): both
#   fix-executor paths in mpr_fx_run_once() now bank the commit
#   unconditionally, before gate-check runs, and write a
#   fix-executor-resume.json sidecar carrying the two values (checkout_tip,
#   head_pre_model) that only ever lived as locals inside the throwaway
#   clone's subshell and would otherwise vanish on a kill.
#
#   Tier 2 (this file): attempt_fix_executor_reuse(), a structural sibling
#   of attempt_review_reuse(), wired at exactly one call site (`elif
#   attempt_fix_executor_reuse || run_fix_executor; then`). It fetches the
#   banked bundle into a fresh clone, skips gate-check only when
#   fix-executor.phase already reads "push" (written strictly after a prior
#   gate-check already passed for this exact commit), and pushes with the
#   same --force-with-lease incantation the live paths use.
#
#   Tier 3 (deferred to a follow-up bead, not this file): the "already
#   pushed but the kill hit before recording it" case needs a queue-side
#   fix in order-review-queue.py. attempt_fix_executor_reuse cannot reach
#   that case at all: by the time it runs, attempt_review_reuse has already
#   had first refusal on RUN_DIR, and its headRefOid-match gate means a
#   FRESH RUN_DIR appears the moment a fix-executor commit becomes the live
#   head — out of this function's reach by construction, not by omission.
#
# The four functions under test (mpr_bank_unpushed_commit,
# mpr_fx_write_resume_sidecar, mpr_fx_write_applied_json,
# attempt_fix_executor_reuse) are extracted from run-pr.sh with the same
# awk brace-counting technique test-review-verdict-reuse.sh uses.
# mpr_work_root and fx_gate_check — real dependencies, but each with its
# own dedicated test coverage elsewhere — are stubbed. Resume-mechanics
# test cases use real local git repos with git/gh temporarily shadowed by
# minimal fakes (same technique test-rebase-resolve.sh uses, adapted to
# shell functions instead of a PATH-injected bin/ dir); refusal-gating
# cases need neither, since they refuse before any external call.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR_SH="$PACK_DIR/commands/run-pr.sh"

source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_true(){ local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "command failed: $*"; fi; }
assert_false(){ local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@e GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@e

# mpr_work_root is a real run-pr.sh function (throwaway-clone root
# resolution + a stale-dir sweep via find) — out of scope for this file,
# and already covered by test-unpushed-commit-rescue.sh's SWEEP section.
# Stub it to a fixed sandbox dir so every test's throwaway clone lands
# inside this file's own tmproot instead of touching /var/tmp.
MPR_WORK_ROOT_STUB="$(mpr_test_tmpdir workroot)"
mpr_work_root() { printf '%s' "$MPR_WORK_ROOT_STUB"; }

# fx_gate_check is the model re-verification gate — its own behavior has
# dedicated coverage in test-fix-executor-gate-check.sh. Stub it here as a
# call-counter with a configurable exit code, so this file can assert
# WHETHER and HOW OFTEN attempt_fix_executor_reuse invokes it, without
# re-testing what it does internally. Counted via a FILE, not a plain
# variable: the real call happens deep inside attempt_fix_executor_reuse's
# own `( cd "$tmpdir" || exit 1; ... )` subshell, and a subshell's variable
# writes never propagate back to the parent shell — only a write to a
# shared file survives the fork.
GATE_CHECK_CALLS_FILE="$(mpr_test_tmpdir gatecheck-calls)/count"
: > "$GATE_CHECK_CALLS_FILE"
GATE_CHECK_RC=0
fx_gate_check() {
    echo x >> "$GATE_CHECK_CALLS_FILE"
    return "$GATE_CHECK_RC"
}
gate_check_calls() { wc -l < "$GATE_CHECK_CALLS_FILE" | tr -d '[:space:]'; }

# Extract the four functions under test into one sourceable fragment.
FRAGMENT="$(mpr_test_tmpdir frag)/fix-executor-resume.sh"
: > "$FRAGMENT"
for fn in mpr_bank_unpushed_commit mpr_fx_write_resume_sidecar \
          mpr_fx_write_applied_json attempt_fix_executor_reuse; do
    n_before="$(wc -l < "$FRAGMENT")"
    awk -v fn="$fn" '
        $0 ~ ("^" fn "\\(\\) \\{") {
            in_fn = 1; depth = 1; print; next
        }
        in_fn {
            for (i = 1; i <= length($0); i++) {
                c = substr($0, i, 1)
                if (c == "{") depth++
                else if (c == "}") depth--
            }
            print
            if (depth == 0) { in_fn = 0 }
        }
    ' "$RUN_PR_SH" >> "$FRAGMENT"
    n_after="$(wc -l < "$FRAGMENT")"
    if [[ "$n_after" -eq "$n_before" ]]; then
        echo "extraction failed: $fn not found in $RUN_PR_SH" >&2
        exit 2
    fi
done

bash -n "$FRAGMENT" || {
    echo "extracted fragment has syntax errors" >&2
    cat "$FRAGMENT" >&2
    exit 2
}

# shellcheck disable=SC1090
source "$FRAGMENT"

# new_fixture LABEL — an independent bare "upstream" repo plus a
# contributor branch (pr-branch). Independent per test that will actually
# push: a shared fixture's ref would get mutated by the first successful
# push, silently corrupting preconditions (checkout_tip) for every later
# test still assuming the branch sits where it started. Tests that never
# reach the push step (refusal-gating, staleness) safely share the BASE
# fixture built once below. Sets FIX_UPSTREAM / FIX_CHECKOUT_TIP as
# side-effect globals — callers that need to keep more than one fixture
# alive at once must copy these out immediately after calling.
new_fixture() {
    local label="$1"
    local root; root="$(mpr_test_tmpdir "fixture-$label")"
    FIX_UPSTREAM="$root/upstream.git"
    git init -q --bare "$FIX_UPSTREAM"
    local seed="$root/seed"
    git init -q "$seed" && git -C "$seed" checkout -q -b pr-branch
    echo "contributor work $label" > "$seed/file.txt"
    git -C "$seed" add -A && git -C "$seed" commit -qm "contributor commit"
    git -C "$seed" remote add origin "$FIX_UPSTREAM"
    git -C "$seed" push -q origin pr-branch
    # Bare repos default HEAD to master; without this a plain clone of the
    # fixture checks out nothing named pr-branch by default.
    git -C "$FIX_UPSTREAM" symbolic-ref HEAD refs/heads/pr-branch
    FIX_CHECKOUT_TIP="$(git -C "$seed" rev-parse HEAD)"
}

# make_killed_run RUN_DIR UPSTREAM CHECKOUT_TIP [PHASE] — build a RUN_DIR
# exactly as Tier 1 leaves one behind on a kill: a real fix commit, banked
# via the REAL mpr_bank_unpushed_commit, a REAL resume sidecar via
# mpr_fx_write_resume_sidecar, fix-executor-commit.sha, and metadata.json
# (headRefName). PHASE, if given, seeds fix-executor.phase (omit to
# simulate a kill with no phase recorded at all, e.g. mid gate-check before
# the first phase write). Sets FIX_COMMIT_SHA as a side-effect global. Uses
# the CURRENT $PR_NUMBER / $REPO_FULL globals for the sidecar identity —
# call reset_globals first.
make_killed_run() {
    local run_dir="$1" upstream="$2" checkout_tip="$3" phase="${4:-}"
    mkdir -p "$run_dir"
    local clone; clone="$(mpr_test_tmpdir "kill-clone")"
    git clone -q "$upstream" "$clone"
    git -C "$clone" checkout -q pr-branch
    echo "maintainer fix" >> "$clone/file.txt"
    git -C "$clone" add -A && git -C "$clone" commit -qm "maintainer fix commit"
    FIX_COMMIT_SHA="$(git -C "$clone" rev-parse HEAD)"
    printf '%s' "$FIX_COMMIT_SHA" > "$run_dir/fix-executor-commit.sha"
    ( cd "$clone" && mpr_bank_unpushed_commit "$run_dir" "$checkout_tip" >/dev/null 2>&1 )
    mpr_fx_write_resume_sidecar "$run_dir" "$PR_NUMBER" "$REPO_FULL" "$checkout_tip" "deadbeefpremodel"
    printf '{"headRefName":"pr-branch"}\n' > "$run_dir/metadata.json"
    [[ -n "$phase" ]] && printf '%s\n' "$phase" > "$run_dir/fix-executor.phase"
    rm -rf "$clone"
}

# reset_globals PR RUN_DIR — set up the globals attempt_fix_executor_reuse
# reads, as run-pr.sh itself would have them at the dispatch site, plus the
# fx_gate_check stub's counters.
reset_globals() {
    PR_NUMBER="$1"
    REPO_FULL="acme/widget"
    RUN_DIR="$2"
    GC_MPR_QUEUE_RUN=1
    : > "$GATE_CHECK_CALLS_FILE"
    GATE_CHECK_RC=0
}

# with_shims CMD... — run CMD with git/gh temporarily shadowed by minimal
# fakes (git clone redirects to $SHIM_UPSTREAM; gh pr view reports
# $SHIM_HEAD_OID, or fails if empty/unset; gh pr checkout does a REAL
# checkout of pr-branch against whatever was cloned). The shadow functions
# are always removed again before returning, success or failure, so they
# can never leak into this file's OWN fixture-building git calls.
with_shims() {
    git() {
        case "$1" in
            clone)
                local dest="${@: -1}"
                command git clone -q "${SHIM_UPSTREAM:-/nonexistent}" "$dest"
                ;;
            *)
                command git "$@"
                ;;
        esac
    }
    gh() {
        if [[ "$1" == "pr" && "$2" == "view" ]]; then
            [[ -n "${SHIM_HEAD_OID:-}" ]] || return 1
            printf '%s\n' "$SHIM_HEAD_OID"
        elif [[ "$1" == "pr" && "$2" == "checkout" ]]; then
            command git checkout -q -B pr-branch origin/pr-branch
        else
            return 1
        fi
    }
    "$@"
    local rc=$?
    unset -f git gh
    return "$rc"
}

# BASE fixture — shared by every test that never reaches the push step
# (refusal-gating, staleness): none of those mutate the upstream ref, so
# sharing is safe and avoids paying for a fresh bare repo per case.
new_fixture base
BASE_UPSTREAM="$FIX_UPSTREAM"; BASE_TIP="$FIX_CHECKOUT_TIP"

echo "== 1. REFUSAL GATING: queue-run marker =="

RD1="$(mpr_test_tmpdir run1)"
reset_globals 100 "$RD1"
unset GC_MPR_QUEUE_RUN
attempt_fix_executor_reuse
assert_eq "queue_run_unset: return code" "$?" "1"

RD2="$(mpr_test_tmpdir run2)"
reset_globals 100 "$RD2"
GC_MPR_QUEUE_RUN=0
attempt_fix_executor_reuse
assert_eq "queue_run_zero: return code" "$?" "1"

echo
echo "== 2. REFUSAL GATING: missing artifacts / already terminal =="

RD3="$(mpr_test_tmpdir run3)"
reset_globals 200 "$RD3"
attempt_fix_executor_reuse
assert_eq "missing_bundle_and_sidecar: return code" "$?" "1"
assert_false "missing_bundle_and_sidecar: no fix-executor.json written" test -e "$RD3/fix-executor.json"

RD4="$(mpr_test_tmpdir run4)"
reset_globals 201 "$RD4"
make_killed_run "$RD4" "$BASE_UPSTREAM" "$BASE_TIP"
printf '{"status":"applied","commit":"deadbeef","pushed":true,"push_ref":"pr-branch"}\n' > "$RD4/fix-executor.json"
before_json="$(cat "$RD4/fix-executor.json")"
attempt_fix_executor_reuse
rc=$?
assert_eq "terminal_json_present: return code" "$rc" "1"
assert_eq "terminal_json_present: json unchanged" "$(cat "$RD4/fix-executor.json")" "$before_json"

echo
echo "== 3. REFUSAL GATING: sidecar identity mismatch =="

RD5="$(mpr_test_tmpdir run5)"
reset_globals 500 "$RD5"
make_killed_run "$RD5" "$BASE_UPSTREAM" "$BASE_TIP"
PR_NUMBER=999   # sidecar says 500 — simulate a RUN_DIR reused for the wrong PR
attempt_fix_executor_reuse
assert_eq "pr_number_mismatch: return code" "$?" "1"

RD6="$(mpr_test_tmpdir run6)"
reset_globals 501 "$RD6"
make_killed_run "$RD6" "$BASE_UPSTREAM" "$BASE_TIP"
REPO_FULL="acme/other"   # sidecar says acme/widget
attempt_fix_executor_reuse
assert_eq "repo_mismatch: return code" "$?" "1"

echo
echo "== 4. REFUSAL GATING: live head unresolvable =="

RD7="$(mpr_test_tmpdir run7)"
reset_globals 300 "$RD7"
make_killed_run "$RD7" "$BASE_UPSTREAM" "$BASE_TIP"
SHIM_HEAD_OID="" with_shims attempt_fix_executor_reuse
assert_eq "unresolvable_live_head: return code" "$?" "1"

echo
echo "== 5. STALENESS: live head has moved since the kill =="

RD8="$(mpr_test_tmpdir run8)"
reset_globals 301 "$RD8"
make_killed_run "$RD8" "$BASE_UPSTREAM" "$BASE_TIP"
SHIM_HEAD_OID="ffffffffffffffffffffffffffffffffffffffff" with_shims attempt_fix_executor_reuse
assert_eq "moved_to_something_else: return code" "$?" "1"
leftover="$(find "$MPR_WORK_ROOT_STUB" -mindepth 1 -maxdepth 1 -name 'gc-maintainer-fix.*' 2>/dev/null)"
assert_eq "moved_to_something_else: no leftover clone dir" "$leftover" ""

RD9="$(mpr_test_tmpdir run9)"
reset_globals 302 "$RD9"
make_killed_run "$RD9" "$BASE_UPSTREAM" "$BASE_TIP"
SHIM_HEAD_OID="$FIX_COMMIT_SHA" with_shims attempt_fix_executor_reuse
assert_eq "already_pushed_defensive: return code" "$?" "1"

echo
echo "== 6. RANGE-BUNDLE PREREQUISITE: fetch needs checkout_tip materialized first =="
#
# attempt_fix_executor_reuse's bundle is a RANGE bundle (checkout_tip..fix
# commit) — git's range-bundle prerequisites are the excluded endpoint, so
# a receiving repo that doesn't already hold checkout_tip cannot fetch it.
# This is why the function runs `gh pr checkout` before the bundle fetch.

RD_PREREQ="$(mpr_test_tmpdir run-prereq)"
reset_globals 303 "$RD_PREREQ"
make_killed_run "$RD_PREREQ" "$BASE_UPSTREAM" "$BASE_TIP"

git_fetch_quiet() { git -C "$1" fetch -q "$2" HEAD >/dev/null 2>&1; }

EMPTY_RECEIVER="$(mpr_test_tmpdir empty-receiver)"
git init -q "$EMPTY_RECEIVER"
assert_false "bundle_fetch_fails_without_checkout_tip" \
    git_fetch_quiet "$EMPTY_RECEIVER" "$RD_PREREQ/fix-executor-commit.bundle"

READY_RECEIVER="$(mpr_test_tmpdir ready-receiver)"
git clone -q "$BASE_UPSTREAM" "$READY_RECEIVER"
assert_true "bundle_fetch_succeeds_with_checkout_tip" \
    git_fetch_quiet "$READY_RECEIVER" "$RD_PREREQ/fix-executor-commit.bundle"

echo
echo "== 7. RESUME: phase==\"push\" skips gate-check =="

new_fixture push1
PUSH1_UPSTREAM="$FIX_UPSTREAM"; PUSH1_TIP="$FIX_CHECKOUT_TIP"
RD10="$(mpr_test_tmpdir run10)"
reset_globals 400 "$RD10"
make_killed_run "$RD10" "$PUSH1_UPSTREAM" "$PUSH1_TIP" push
PUSH1_FIX_SHA="$FIX_COMMIT_SHA"
SHIM_UPSTREAM="$PUSH1_UPSTREAM" SHIM_HEAD_OID="$PUSH1_TIP" with_shims attempt_fix_executor_reuse
rc=$?
assert_eq "phase_push_skip: return code" "$rc" "0"
assert_eq "phase_push_skip: gate-check not called" "$(gate_check_calls)" "0"
assert_eq "phase_push_skip: upstream ref now the fix commit" \
    "$(git -C "$PUSH1_UPSTREAM" rev-parse pr-branch)" "$PUSH1_FIX_SHA"
assert_eq "phase_push_skip: fix-executor.json is applied" \
    "$(jq -r '.status' "$RD10/fix-executor.json")" "applied"
assert_eq "phase_push_skip: fix-executor.json records pushed:true" \
    "$(jq -r '.pushed' "$RD10/fix-executor.json")" "true"
assert_eq "phase_push_skip: fix-executor.json records the right commit" \
    "$(jq -r '.commit' "$RD10/fix-executor.json")" "$PUSH1_FIX_SHA"
leftover10="$(find "$MPR_WORK_ROOT_STUB" -mindepth 1 -maxdepth 1 -name 'gc-maintainer-fix.*' 2>/dev/null)"
assert_eq "phase_push_skip: no leftover clone dir" "$leftover10" ""

echo
echo "== 8. RESUME: any other phase runs gate-check once before pushing =="

new_fixture push2
PUSH2_UPSTREAM="$FIX_UPSTREAM"; PUSH2_TIP="$FIX_CHECKOUT_TIP"
RD11="$(mpr_test_tmpdir run11)"
reset_globals 401 "$RD11"
make_killed_run "$RD11" "$PUSH2_UPSTREAM" "$PUSH2_TIP"   # no phase file at all
PUSH2_FIX_SHA="$FIX_COMMIT_SHA"
SHIM_UPSTREAM="$PUSH2_UPSTREAM" SHIM_HEAD_OID="$PUSH2_TIP" with_shims attempt_fix_executor_reuse
rc=$?
assert_eq "phase_unknown_reruns_gate: return code" "$rc" "0"
assert_eq "phase_unknown_reruns_gate: gate-check called exactly once" "$(gate_check_calls)" "1"
assert_eq "phase_unknown_reruns_gate: phase file now reads push" \
    "$(tr -d '[:space:]' < "$RD11/fix-executor.phase")" "push"
assert_eq "phase_unknown_reruns_gate: upstream ref now the fix commit" \
    "$(git -C "$PUSH2_UPSTREAM" rev-parse pr-branch)" "$PUSH2_FIX_SHA"

echo
echo "== 9. RESUME: gate-check failure => clean refusal, no push =="

new_fixture gatefail
GF_UPSTREAM="$FIX_UPSTREAM"; GF_TIP="$FIX_CHECKOUT_TIP"
RD12="$(mpr_test_tmpdir run12)"
reset_globals 402 "$RD12"
make_killed_run "$RD12" "$GF_UPSTREAM" "$GF_TIP"
GATE_CHECK_RC=1
SHIM_UPSTREAM="$GF_UPSTREAM" SHIM_HEAD_OID="$GF_TIP" with_shims attempt_fix_executor_reuse
rc=$?
assert_eq "gate_check_fails: return code" "$rc" "1"
assert_eq "gate_check_fails: gate-check called exactly once" "$(gate_check_calls)" "1"
assert_false "gate_check_fails: no fix-executor.json written" test -e "$RD12/fix-executor.json"
assert_eq "gate_check_fails: upstream ref unchanged (no push happened)" \
    "$(git -C "$GF_UPSTREAM" rev-parse pr-branch)" "$GF_TIP"

echo
echo "== 10. CONTRACT: run-pr.sh wiring =="

if grep -q 'attempt_fix_executor_reuse() {' "$RUN_PR_SH"; then
    record_pass "run-pr.sh defines attempt_fix_executor_reuse"
else
    record_fail "run-pr.sh defines attempt_fix_executor_reuse" "no definition found"
fi

if grep -Eq 'elif attempt_fix_executor_reuse \|\| run_fix_executor; then' "$RUN_PR_SH"; then
    record_pass "attempt_fix_executor_reuse is wired at the main fix-executor dispatch site"
else
    record_fail "attempt_fix_executor_reuse is wired at the main fix-executor dispatch site" \
        "no 'elif attempt_fix_executor_reuse || run_fix_executor; then' found"
fi

# The other two run_fix_executor call sites are the one-shot retry after
# run_deep_review produces a NEW fix-merge/cherry-pick plan — they must
# always act on that fresh plan, never a stale banked commit from before
# the plan existed, so reuse must NOT be wired in front of either of them.
bare_if_sites="$(grep -cE '^[[:space:]]+if run_fix_executor; then' "$RUN_PR_SH")"
assert_eq "other_two_run_fix_executor_call_sites_untouched" "$bare_if_sites" "2"

if grep -A3 'attempt_fix_executor_reuse() {' "$RUN_PR_SH" | grep -q 'GC_MPR_QUEUE_RUN'; then
    record_pass "the queue-only gate is checked inside attempt_fix_executor_reuse itself"
else
    record_fail "the queue-only gate is checked inside attempt_fix_executor_reuse itself" \
        "GC_MPR_QUEUE_RUN not checked near the function start"
fi

# Tier 1 now banks at 5 sites total — see test-unpushed-commit-rescue.sh's
# own CONTRACT section for the same count from the banking side.
banked="$(grep -c 'mpr_bank_unpushed_commit "\$RUN_DIR" "\$checkout_tip"' "$RUN_PR_SH")"
assert_eq "bank_call_sites_total" "$banked" "5"

echo
echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
