#!/usr/bin/env bash
#
# test-deep-review-infra-signature.sh — gm-1mnbf1: deep-review's own infra
# deaths (quota cap, expired OAuth session, a corrupted JSON response) fell
# through mpr_fx_infra_hold_reason uncaught.
#
# THE GAP THIS CLOSES
# --------------------
# mpr_fx_infra_hold_reason() only ever checked fix-executor's own death
# marker (mpr_fx_record_death/mpr_fx_death_path) -- scoped to the ORIGINAL
# mpr_fx_run_once call, wrapped by run_fix_executor's own 2-attempt retry.
# At the run-pr.sh call site reached when deep-review itself fails to
# produce a recovery plan, the actual cause is deep-review's OWN
# claude-fallback call dying -- deep-review is never wrapped by
# mpr_fx_run_once/mpr_fx_record_death, so no marker ever reflects its
# failure. Confirmed empirically: 5 real PRs (#4893, #4924, #4933 -- weekly
# / session limit; #5364, #5369 -- OAuth session expired, and on #5369 also
# "API Error: Failed to parse JSON" immediately after) all recorded the bare
# generic reason with no "infra-failure: " prefix, despite the underlying
# cause being exactly gm-8zz8qa's infra-exhaustion shape (which makes
# order-review-queue.py's process_one retry an "infra-failure: "-prefixed
# hold with ordinary backoff instead of stranding it as terminal).
#
# THE FIX
# -------
# A new mpr_model_auth_signature() (review-failure-lib.sh) covers the
# OAuth/JSON-parse family, sitting alongside the pre-existing
# mpr_model_cap_signature() (quota/cap family, gm-lczoe -- see
# test-review-failure.sh). mpr_fx_infra_hold_reason() now falls through to a
# SECOND check, against deep-review's own captured output
# (deep-review.stderr.txt, deep-review-output.md), whenever the first
# (fix-executor marker) check didn't already produce an infra label. Kept
# low-cardinality like the first check: the returned reason names which
# FAMILY matched ("provider-cap" or "session-or-protocol"), never the raw
# matched line, so a provider's own timestamp/wording can't fragment
# escalate_to_human_hold's dedup signature.
#
# Layers:
#   UNIT        — mpr_model_auth_signature (pure; mirrors test-review-failure.sh's
#                 CAP DETECTION section for its sibling).
#   INTEGRATION — mpr_fx_infra_hold_reason's new fallback branch, against the
#                 REAL hold-notice-lib.sh marker functions and real
#                 review-failure-lib.sh signature functions (nothing stubbed):
#                 no marker + a clean deep-review scan still falls through;
#                 no marker + a capped/auth-failed deep-review scan gets the
#                 new label; an existing fix-executor infra marker still
#                 takes priority over a (hypothetically) also-failing
#                 deep-review scan, so check 1's already-tested behavior is
#                 provably unchanged by this fix.
#   CONTRACT    — the exact call site gm-1mnbf1 was filed against is still
#                 wrapped, and both new/reused signature functions are
#                 actually reachable from run-pr.sh (sourced, not just
#                 defined in a file nothing loads).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
LIB="$PACK_DIR/scripts/review-failure-lib.sh"
HOLD_LIB="$PACK_DIR/scripts/hold-notice-lib.sh"

# shellcheck source=../scripts/review-failure-lib.sh
. "$LIB"
# shellcheck source=../scripts/hold-notice-lib.sh
. "$HOLD_LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_true(){ local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "command failed: $*"; fi; }
assert_false(){ local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }

ROOT="$(mpr_test_tmpdir)"

# ── 1. UNIT: mpr_model_auth_signature ─────────────────────────────────────────

auth_quiet() { mpr_model_auth_signature "$@" >/dev/null 2>&1; }

# 1a. The exact strings from the incident (pr-5364, pr-5369, 2026-09-03).
f="$ROOT/auth1.md"
printf 'Error: OAuth session expired, please re-authenticate\n' > "$f"
assert_true "auth_oauth_expired" auth_quiet "$f"

f="$ROOT/auth2.md"
printf 'API Error: Failed to parse JSON response from model\n' > "$f"
assert_true "auth_json_parse_error" auth_quiet "$f"

# The matched line itself is echoed, not just a boolean.
auth_line="$(mpr_model_auth_signature "$f")"
assert_true "auth_line_quoted" grep -qi 'failed to parse json' <<<"$auth_line"

# 1b. NO false positive on a normal deep-review recovery plan.
f="$ROOT/clean.md"
cat > "$f" <<'EOF'
## Recovery plan
Re-run the fix-executor targeting only the failing gate's package.
The original diff is sound; the gate failure looks environmental.
EOF
assert_false "auth_no_false_positive" auth_quiet "$f"
assert_false "auth_missing_file"      auth_quiet "$ROOT/nope.md"
assert_false "auth_no_args"           auth_quiet

# 1c. Multi-file scan: the signature may be in stderr rather than stdout.
printf 'nothing to see\n' > "$ROOT/a.md"
printf 'OAuth session expired\n' > "$ROOT/b.md"
assert_true "auth_scans_all_files" auth_quiet "$ROOT/a.md" "$ROOT/b.md"

# 1d. mpr_model_cap_signature (the sibling) must NOT match an auth failure,
#     and mpr_model_auth_signature must NOT match a cap refusal -- the two
#     families stay distinguishable, which is the whole reason gm-1mnbf1
#     added a second function instead of widening the first one's regex.
f="$ROOT/cap-only.md"
printf "You've hit your weekly limit · resets Sep 15, 3am\n" > "$f"
assert_false "cap_text_not_matched_as_auth" auth_quiet "$f"
f="$ROOT/auth-only.md"
printf 'OAuth session expired\n' > "$f"
if mpr_model_cap_signature "$f" >/dev/null 2>&1; then
    record_fail "auth_text_not_matched_as_cap" "mpr_model_cap_signature matched an OAuth-only file"
else
    record_pass "auth_text_not_matched_as_cap"
fi

# ── 2. INTEGRATION: mpr_fx_infra_hold_reason's new fallback branch ────────────

eval "$(awk '/^mpr_fx_infra_hold_reason\(\) \{/,/^\}$/' "$RUN_PR")"
if ! declare -F mpr_fx_infra_hold_reason >/dev/null; then
    echo "FATAL: mpr_fx_infra_hold_reason extraction failed — awk slice matched nothing in $RUN_PR" >&2
    exit 1
fi

reset_it() {
    ARTIFACT_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/gc-drinfra-artroot.XXXXXX")"
    REPO_FULL="acme/widgets"; PR_NUMBER="42"
    RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gc-drinfra-rundir.XXXXXX")"
    echo '{"headRefOid":"deadbeef01"}' > "$RUN_DIR/metadata.json"
}
cleanup_it() { rm -rf "$ARTIFACT_ROOT" "$RUN_DIR"; }

# 2a. No fix-executor marker, no deep-review artifacts at all -- must still
#     fall through unchanged (the pre-existing, already-safe default).
reset_it
out="$(mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan")"
assert_eq "no-marker-no-artifacts-falls-through" \
    "$out" "executor failed and deep-review could not produce a recovery plan"
cleanup_it

# 2b. No fix-executor marker, deep-review's stderr carries the weekly-limit
#     text (the pr-4893/pr-4924 shape) -- gets the new provider-cap label.
reset_it
printf "You've hit your weekly limit · resets Sep 15, 3am\n" > "$RUN_DIR/deep-review.stderr.txt"
out="$(mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan")"
assert_eq "deep-review-cap-in-stderr-gets-label" \
    "$out" "infra-failure: deep-review hit a provider-cap signature"
cleanup_it

# 2c. Same, but the signature landed in deep-review's stdout capture instead
#     of stderr (the model's own text response, not a CLI-level error) --
#     mpr_model_cap_signature's own established precedent (synthesis-output.md
#     in test-review-failure.sh) is that provider refusals commonly show up
#     on stdout, not just stderr.
reset_it
printf "usage limit reached, resets 8am\n" > "$RUN_DIR/deep-review-output.md"
out="$(mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan")"
if [[ "$out" == "infra-failure: deep-review hit a provider-cap signature" ]]; then
    record_pass "deep-review-cap-in-stdout-gets-label"
else
    record_fail "deep-review-cap-in-stdout-gets-label" "$out"
fi
cleanup_it

# 2d. No fix-executor marker, deep-review's stderr carries the OAuth-expired
#     text (the pr-5364/pr-5369 shape) -- gets the session-or-protocol label,
#     distinct from the provider-cap label in 2b/2c.
reset_it
printf 'Error: OAuth session expired, please re-authenticate\n' > "$RUN_DIR/deep-review.stderr.txt"
out="$(mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan")"
assert_eq "deep-review-oauth-gets-distinct-label" \
    "$out" "infra-failure: deep-review hit a session-or-protocol signature"
cleanup_it

# 2e. The JSON-parse-error half of the pr-5369 shape, alone (no OAuth text in
#     this particular file) -- still caught by the same check.
reset_it
printf 'API Error: Failed to parse JSON\n' > "$RUN_DIR/deep-review.stderr.txt"
out="$(mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan")"
assert_eq "deep-review-json-parse-error-gets-label" \
    "$out" "infra-failure: deep-review hit a session-or-protocol signature"
cleanup_it

# 2f. deep-review's artifacts exist but are a genuine, non-infra failure
#     (e.g. it ran fine and just declined to propose a plan) -- must still
#     fall through to BASE_REASON, not false-positive.
reset_it
printf 'No recovery plan possible: the underlying test is fundamentally incompatible with the diff.\n' > "$RUN_DIR/deep-review-output.md"
out="$(mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan")"
assert_eq "deep-review-genuine-failure-falls-through" \
    "$out" "executor failed and deep-review could not produce a recovery plan"
cleanup_it

# 2g. REGRESSION GUARD: an existing fix-executor infra marker still wins and
#     keeps its OWN (richer, phase/class/status) message, proving this fix's
#     restructuring of the early-return guards didn't change check 1's
#     already-tested behavior (full coverage of check 1 itself lives in
#     test-fix-executor-death-retry.sh; this just proves composition order).
reset_it
marker="$(mpr_fx_death_path "$ARTIFACT_ROOT" "acme" "widgets" "42")"
mpr_fx_death_record "$marker" "deadbeef01" 1 "model_call" "model_failed" "exit:1" ""
printf 'OAuth session expired\n' > "$RUN_DIR/deep-review.stderr.txt"
out="$(mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan")"
if [[ "$out" == "infra-failure: fix-executor died at phase=model_call (exit:1), retried once, still model_failed" ]]; then
    record_pass "fix-executor-marker-still-takes-priority"
else
    record_fail "fix-executor-marker-still-takes-priority" "$out"
fi
cleanup_it

# 2h. A STALE fix-executor marker (different head) must not block the new
#     check -- the two signals are orthogonal, not mutually exclusive.
reset_it
marker="$(mpr_fx_death_path "$ARTIFACT_ROOT" "acme" "widgets" "42")"
mpr_fx_death_record "$marker" "some-other-sha-not-current-head" 1 "clone" "clone_failed" "exit:128" ""
printf 'OAuth session expired\n' > "$RUN_DIR/deep-review.stderr.txt"
out="$(mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan")"
assert_eq "stale-marker-does-not-block-deep-review-check" \
    "$out" "infra-failure: deep-review hit a session-or-protocol signature"
cleanup_it

# ── 3. CONTRACT ────────────────────────────────────────────────────────────────

assert_true "runpr_sources_review_failure_lib" \
    grep -qF '. "$PACK_DIR/scripts/review-failure-lib.sh"' "$RUN_PR"
assert_true "target_call_site_still_wrapped" \
    grep -qF 'mpr_fx_infra_hold_reason "executor failed and deep-review could not produce a recovery plan"' "$RUN_PR"
assert_true "infra_hold_reason_calls_cap_signature" \
    grep -qF 'mpr_model_cap_signature "$RUN_DIR/deep-review.stderr.txt"' "$RUN_PR"
assert_true "infra_hold_reason_calls_auth_signature" \
    grep -qF 'mpr_model_auth_signature "$RUN_DIR/deep-review.stderr.txt"' "$RUN_PR"

echo "[test-deep-review-infra-signature] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
