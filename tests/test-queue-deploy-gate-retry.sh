#!/usr/bin/env bash
#
# test-queue-deploy-gate-retry.sh — ga-7c7fxy: a held_for_deploy_gate publish
# must not be terminal forever, and a failed label add must not vanish.
#
# THE BUG
#   first_due_pr() decides re-entry purely from last_status. process_one()
#   records last_status="processed" (terminal) for ANY run that produced a
#   decision, including a held_for_deploy_gate publish -- nothing merged, but
#   the queue treats it exactly like a landed PR. On an unchanged head the
#   only re-entry paths are a "failed" last_status + backoff, or the
#   lowest-priority arch-hold rederive tier; a deploy-gate hold matches
#   neither, so the PR is unreachable, permanently. 8 real PRs sat this way:
#   #5408 #5411 #5414 #5419 #5598 #5691 #5746 #5784.
#
#   Compounding: repo-policy.py's blocked_on_deploy_gate_label
#   ("blocked-on-deploy-gate") is not a real GitHub label on
#   gastownhall/gascity. label_add() in publish-review.sh swallows the
#   failure (`... || true`), so the hold removes the ready-to-merge label and
#   silently adds nothing.
#
# THIS FILE
#   RED-1/RED-2 drive order-review-queue.py::first_due_pr through a probe
#   (tests/lib/queue_deploy_gate_probe.py) with a synthetic held_for_deploy_gate
#   entry on an unchanged head:
#     RED-1 no clearance status yet   -> NOT_DUE (still held, nothing spent)
#     RED-2 clearance goes to success -> DUE (the assertion that fails pre-fix)
#   RED-3 drives publish-review.sh's real held_for_deploy_gate branch through
#   the run-dir fixture with the --add-label call forced to fail, and asserts
#   the failure is recorded in publish-result.json and warned on stderr,
#   instead of disappearing into `|| true`.
#
# Scope: this file does NOT touch the 107 human_hold entries, the 6 still-open
# stranded PRs, deploy-gate-lib.sh's own fail-closed verdict logic, or the
# real GitHub label set (operator action, out of scope for the builder).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
PUBLISH="$PACK_DIR/commands/publish-review.sh"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"

source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

# ========================= RED-1 / RED-2: first_due_pr =========================
#
# run_probe <cleared:yes|no> [author] -> "<DUE|NOT_DUE> <status-call-count>"
# author defaults to "fake-contributor" inside the probe, which is "ours" --
# RED-1/RED-2 don't pass it and so keep exercising the clearance-status path.
run_probe() {
    python3 "$TEST_DIR/lib/queue_deploy_gate_probe.py" "$SCRIPT" "$1" "${2:-}" 2>/dev/null | tr '\n' ' '
}

echo "first_due_pr() re-entry for a held_for_deploy_gate publish:"

RED1_OUT="$(run_probe no)"
RED1_DUE="${RED1_OUT%% *}"
RED1_CALLS="${RED1_OUT#* }"; RED1_CALLS="${RED1_CALLS// /}"
assert_eq "RED-1 no clearance yet -> NOT_DUE (still held, nothing spent)" "$RED1_DUE" "NOT_DUE"
if [[ "${RED1_CALLS:-0}" -le 1 ]]; then
    record_pass "RED-1 at most one status call"
else
    record_fail "RED-1 at most one status call" "expected <=1, got $RED1_CALLS"
fi

RED2_OUT="$(run_probe yes)"
RED2_DUE="${RED2_OUT%% *}"
RED2_CALLS="${RED2_OUT#* }"; RED2_CALLS="${RED2_CALLS// /}"
assert_eq "RED-2 clearance now success -> DUE (fails pre-fix)" "$RED2_DUE" "DUE"
if [[ "${RED2_CALLS:-0}" -le 1 ]]; then
    record_pass "RED-2 at most one status call"
else
    record_fail "RED-2 at most one status call" "expected <=1, got $RED2_CALLS"
fi

# gm-8pbn9s: is_our_own_pr() is allowlist-only now, and deploy_gate_cleared()
# short-circuits on it before ever checking a status. A PR held for the
# deploy gate whose author is NOT (or is no longer) in GC_MPR_OWN_AUTHORS
# must become due again on its own -- re-entry into the normal contributor
# path, never a hand-edited label -- with no clearance status posted at all.
RED4_OUT="$(run_probe no other-person)"
RED4_DUE="${RED4_OUT%% *}"
RED4_CALLS="${RED4_OUT#* }"; RED4_CALLS="${RED4_CALLS// /}"
assert_eq "RED-4 reclassified PR (author no longer allowlisted) -> DUE with no clearance status" \
    "$RED4_DUE" "DUE"
if [[ "${RED4_CALLS:-0}" -eq 0 ]]; then
    record_pass "RED-4 is_our_own_pr short-circuit makes zero status calls"
else
    record_fail "RED-4 is_our_own_pr short-circuit makes zero status calls" "expected 0, got $RED4_CALLS"
fi

# ============================ RED-3: label_add failure ============================
#
# The real incident: the policy label does not exist on the repo, so
# --add-label fails. label_add() must record that, not swallow it.

echo
echo "publish-review.sh label_add failure recording:"

CONTEXT='release-gate/deploy-clearance'

make_held_case() {
    local tmp
    tmp="$(mpr_test_tmpdir rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    jq --arg ctx "$CONTEXT" '
        . + {
            labels_enabled: true,
            ready_to_merge_label: "status/ready-to-merge",
            blocked_on_deploy_gate_label: "blocked-on-deploy-gate",
            deploy_gate_status_context: $ctx,
            deploy_gate_enforcement_enabled: true
        }' "$FIXTURE/repo-policy.json" > "$tmp/repo-policy.json"
    printf '%s' "$tmp"
}

with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

field() { jq -r "$2" "$1/publish-result.json" 2>/dev/null || echo MISSING; }

RED3_DIR="$(make_held_case)"
RED3_BIN="$(with_fake_gh)"
: > "$RED3_DIR/_gh.log"
env \
    GC_MPR_OWN_AUTHORS=fake-contributor \
    FAKE_GH_CROSS_REPO=false \
    FAKE_GH_PR_STATE=OPEN \
    FAKE_GH_MERGEABLE=MERGEABLE \
    FAKE_GH_USER=fake-maintainer \
    FAKE_GH_LABEL_ADD_RC=1 \
    PATH="$RED3_BIN:$PATH" \
    FAKE_GH_LOG="$RED3_DIR/_gh.log" \
    bash "$PUBLISH" --run-dir "$RED3_DIR" --category fix-merge \
    >/dev/null 2>"$RED3_DIR/_stderr.log"

RED3_STATUS="$(field "$RED3_DIR" '.status')"
assert_eq "RED-3 setup: publish still reaches held_for_deploy_gate" "$RED3_STATUS" "held_for_deploy_gate"

RED3_RECORDED="$(field "$RED3_DIR" '.label_add_failures // [] | join(",")')"
assert_eq "RED-3 failed add-label recorded in publish-result.json (fails pre-fix)" \
    "$RED3_RECORDED" "blocked-on-deploy-gate"

if grep -qi 'blocked-on-deploy-gate' "$RED3_DIR/_stderr.log" 2>/dev/null; then
    record_pass "RED-3 stderr warns naming the label (fails pre-fix)"
else
    record_fail "RED-3 stderr warns naming the label (fails pre-fix)" \
        "no mention of blocked-on-deploy-gate in $RED3_DIR/_stderr.log: $(cat "$RED3_DIR/_stderr.log" 2>/dev/null)"
fi

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
