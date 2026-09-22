#!/usr/bin/env bash
#
# test-adopted-veto-staleness.sh — gm-tiyk5y: a SALVAGED run's CodeQL veto must
# be re-validated against today's policy before it is escalated.
#
# THE INCIDENT
#
# gastownhall/gascity#5384, 2026-08-21. Its own fresh run queried the current
# precheck and got in_scope=0, net_new=0 — no veto. Synthesis then died on a
# provider quota cap, so that run wrote no decision and never advanced
# `runs/latest`. The gm-cyzfs3 salvage path adopted the run `latest` still
# pointed at, from 2026-08-18, and every guard passed CORRECTLY: phase=completed,
# pr=5384, repo matched, headRefOid 93af5c86 == live head.
#
# But those guards are all about IDENTITY. They prove the adopted run describes
# THIS DIFF; none of them proves it was judged by the rules in force NOW. The
# scope rule (ga-nlpq9q) did not exist until 08-19 05:48, nor the net-new
# baseline (gm-k79i1u) until 20:39 — so run-pr escalated a repo-wide veto over
# four `note`-severity go.mod advisories that are open on main and that the PR
# never touched. The exact false hold both of those changes had already killed.
#
# WHAT IS ASSERTED HERE
#
#   1. STALENESS IS STRUCTURAL — a recorded verdict is dated by the SHAPE of the
#      precheck it stored, not by a version stamp. If the field the current
#      scope reads is absent, the verdict predates that scope.
#   2. RECOMPUTE, DON'T DROP — a stale veto is re-decided on fresh numbers.
#      "Stale" is not evidence of "harmless"; dropping outright would be a false
#      PASS, the one direction a security gate must never fail in.
#   3. FAIL-SAFE IN ONE DIRECTION — every inability to recompute leaves the veto
#      STANDING. A tooling hiccup must never be why a hold disappears.
#   4. THE SEAM IS WIRED — run-pr.sh only spends the recompute on an ADOPTED
#      run, and a run this invocation produced is never re-validated.
#
# The lib is sourced from a COPY next to a stub precheck, which exercises the
# real sibling-resolution path (${BASH_SOURCE[0]%/*}) rather than mocking it
# away. No network, no gh, no model call.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/review-failure-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_true()  { local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "expected 0: $*"; fi; }
assert_false() { local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }
assert_eq()    { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/mpr-test.adopted-veto.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT

# ── harness ──────────────────────────────────────────────────────────────────
# The function resolves its precheck as a SIBLING of the file that defines it.
# So each scenario gets its own scripts/ dir holding a copy of the real lib plus
# whichever stub precheck that scenario needs. Sourcing the copy means the
# resolution logic under test is the real one.
mk_env() {  # <stub-body-or-empty> ; echoes the scripts dir
    local body="$1" d
    d="$ROOT/env.$RANDOM$RANDOM/scripts"
    mkdir -p "$d"
    cp "$LIB" "$d/review-failure-lib.sh"
    if [[ -n "$body" ]]; then
        printf '%s\n' "$body" > "$d/codeql-precheck.sh"
        chmod +x "$d/codeql-precheck.sh"
    fi
    printf '%s' "$d"
}

mk_run() {  # <decision-json> ; echoes the run dir
    local d="$ROOT/run.$RANDOM$RANDOM"
    mkdir -p "$d"
    printf '%s' "$1" > "$d/review-decision.json"
    printf '%s' "$d"
}

# Run the function from a scenario env, in a SUBSHELL so each scenario's copy of
# the lib is the one that answers. Status only; stderr is the explanation and is
# captured, not printed, so a passing run stays readable.
call() {  # <scripts-dir> <run-dir> [repo] [pr] [scope]
    local d="$1"; shift
    ( . "$d/review-failure-lib.sh" >/dev/null 2>&1
      mpr_adopted_veto_still_stands "$@" ) >/dev/null 2>&1
}

# Same, but echo stderr so a case can assert on the explanation.
call_err() {  # <scripts-dir> <run-dir> [repo] [pr] [scope]
    local d="$1"; shift
    ( . "$d/review-failure-lib.sh" >/dev/null 2>&1
      mpr_adopted_veto_still_stands "$@" ) 2>&1 >/dev/null
}

# A stub that answers with a fixed JSON document.
stub_ok() {  # <json>
    printf '#!/usr/bin/env bash\nprintf %%s %s\n' "$(printf '%q' "$1")"
}

# Decision documents. `dated` carries the current scope's field (so it is
# current); `undated` is the pre-ga-nlpq9q shape that lacks every scoped count.
UNDATED='{"codeql":{"veto_applied":true,"precheck":{"status":"ok","open_alert_count":4}}}'
dated() { printf '{"codeql":{"veto_applied":true,"precheck":{"status":"ok","open_alert_count":4,"%s":%s}}}' "$1" "$2"; }

echo "[test-adopted-veto-staleness]"

# ── 1. STRUCTURAL DATING ─────────────────────────────────────────────────────
# A verdict carrying the field the current scope reads was decided under that
# scope. It needs no recompute — and must not spend one, so the env has NO stub
# precheck at all: if the function reached for it, the fail-safe would still
# return 0 and the case would pass for the wrong reason. Instead assert on the
# stderr, which is empty only when the function returned before recomputing.
NOSTUB="$(mk_env "")"
r_dated="$(mk_run "$(dated net_new_alert_count 3)")"
assert_true "current_scope_field_present_stands" call "$NOSTUB" "$r_dated" o/r 1
assert_eq   "current_scope_field_present_no_recompute" \
    "$(call_err "$NOSTUB" "$r_dated" o/r 1)" ""

# Zero is a real answer, not a missing field: a verdict that recorded 0 net-new
# and vetoed anyway is somebody else's bug, and re-deciding it here would be
# this function silently overruling a current-generation verdict.
r_zero="$(mk_run "$(dated net_new_alert_count 0)")"
assert_true "recorded_zero_is_still_current" call "$NOSTUB" "$r_zero" o/r 1
assert_eq   "recorded_zero_no_recompute" "$(call_err "$NOSTUB" "$r_zero" o/r 1)" ""

# The pre-scope shape IS detected as stale — proven by it reaching the recompute
# (which cannot run here), so the stderr names the missing field.
assert_true "undated_reaches_recompute" \
    grep -q "decided before the 'net-new' rule existed" \
    <(call_err "$NOSTUB" "$(mk_run "$UNDATED")" o/r 1)

# ── 2. RECOMPUTE DECIDES ─────────────────────────────────────────────────────
CLEAR="$(mk_env "$(stub_ok '{"status":"ok","open_alert_count":4,"in_scope_alert_count":0,"net_new_alert_count":0}')")"
STILL="$(mk_env "$(stub_ok '{"status":"ok","open_alert_count":4,"in_scope_alert_count":2,"net_new_alert_count":2}')")"

# The #5384 case, end to end: an undated veto whose alerts are out of scope today.
assert_false "stale_veto_recomputed_clear_is_dropped" call "$CLEAR" "$(mk_run "$UNDATED")" o/r 5384
assert_true  "stale_veto_recomputed_nonzero_stands"   call "$STILL" "$(mk_run "$UNDATED")" o/r 5384
assert_true  "drop_says_why" \
    grep -q 'was an artifact of a superseded rule' \
    <(call_err "$CLEAR" "$(mk_run "$UNDATED")" o/r 5384)

# ── 3. SCOPE SELECTION ───────────────────────────────────────────────────────
# Each scope reads its OWN count, so the same fresh numbers decide differently.
# changed-files sees in_scope=1 (stands) while net-new sees 0 (drops) — the two
# cases differ only in the scope argument, which isolates it.
SPLIT="$(mk_env "$(stub_ok '{"status":"ok","open_alert_count":9,"in_scope_alert_count":1,"net_new_alert_count":0}')")"
assert_false "scope_netnew_reads_net_new"      call "$SPLIT" "$(mk_run "$UNDATED")" o/r 1 net-new
assert_true  "scope_changed_files_reads_scope" call "$SPLIT" "$(mk_run "$UNDATED")" o/r 1 changed-files
assert_true  "scope_repo_wide_reads_open"      call "$SPLIT" "$(mk_run "$UNDATED")" o/r 1 repo-wide
# An unknown scope must resolve exactly as review-pr.sh resolves it — to
# net-new — rather than inventing a second interpretation of the same string.
assert_false "scope_unknown_falls_back_to_netnew" call "$SPLIT" "$(mk_run "$UNDATED")" o/r 1 bogus-scope
# ...and the env knob is honored when the caller passes no scope. Wrapped in a
# status-only helper: a redirect on the assert_true line itself would hide the
# assertion's own ok/FAIL line, not just the callee's noise.
call_with_scope_env() {  # <scope> <scripts-dir> <run-dir>
    ( export GC_MPR_CODEQL_VETO_SCOPE="$1"
      . "$2/review-failure-lib.sh"
      mpr_adopted_veto_still_stands "$3" o/r 1 ) >/dev/null 2>&1
}
assert_true  "scope_env_knob_honored"  call_with_scope_env changed-files "$SPLIT" "$(mk_run "$UNDATED")"
# The knob's counterpart, so the case above is not passing on the default: the
# same env under net-new drops instead of standing.
assert_false "scope_env_knob_not_default" call_with_scope_env net-new "$SPLIT" "$(mk_run "$UNDATED")"

# A verdict is dated per-scope: one recorded under changed-files predates
# net-new, so flipping the scope forward re-dates it as stale.
r_cf="$(mk_run "$(dated in_scope_alert_count 2)")"
assert_true  "cf_verdict_is_current_under_cf"     call "$NOSTUB" "$r_cf" o/r 1 changed-files
assert_false "cf_verdict_is_stale_under_netnew"   call "$CLEAR"  "$r_cf" o/r 1 net-new

# ── 4. FAIL-SAFE: EVERY UNKNOWN LEAVES THE VETO STANDING ─────────────────────
# There is exactly one direction this may fail in. Each case below would be a
# silent security-gate disarm if it returned 1.
assert_true "failsafe_no_precheck_present" call "$NOSTUB" "$(mk_run "$UNDATED")" o/r 1

NOEXEC="$(mk_env "$(stub_ok '{"status":"ok","net_new_alert_count":0}')")"
chmod -x "$NOEXEC/codeql-precheck.sh"
assert_true "failsafe_precheck_not_executable" call "$NOEXEC" "$(mk_run "$UNDATED")" o/r 1

RC1="$(mk_env '#!/usr/bin/env bash
exit 1')"
assert_true "failsafe_precheck_nonzero_exit" call "$RC1" "$(mk_run "$UNDATED")" o/r 1

UNAVAIL="$(mk_env "$(stub_ok '{"status":"unavailable","net_new_alert_count":0,"reason":"GHAS off"}')")"
assert_true "failsafe_status_not_ok" call "$UNAVAIL" "$(mk_run "$UNDATED")" o/r 1

# status ok but the count is absent or junk — the shape the invariants forbid,
# which is exactly when it must not be trusted.
NONNUM="$(mk_env "$(stub_ok '{"status":"ok","net_new_alert_count":null}')")"
assert_true "failsafe_null_count" call "$NONNUM" "$(mk_run "$UNDATED")" o/r 1
GARBAGE="$(mk_env '#!/usr/bin/env bash
printf %s "not json at all"')"
assert_true "failsafe_unparseable_output" call "$GARBAGE" "$(mk_run "$UNDATED")" o/r 1

# No decision file / no run dir at all: nothing to re-validate, so nothing to
# drop. This is the guard that keeps a caller from having to pre-check.
assert_true "failsafe_missing_decision_file" call "$CLEAR" "$ROOT/does-not-exist" o/r 1
assert_true "failsafe_empty_run_dir_arg"     call "$CLEAR" "" o/r 1

# Every fail-safe path must SAY it is failing safe, or an operator reading the
# log sees a hold with no stated cause.
assert_true "failsafe_explains_itself" \
    grep -q 'the veto STANDS (fail-safe)' \
    <(call_err "$RC1" "$(mk_run "$UNDATED")" o/r 1)

# ── 5. CONTRACT: run-pr.sh spends this only on an ADOPTED run ────────────────
# Without these the behavioural cases above are correct and unreached.
assert_true "runpr_defines_adopted_flag_false" \
    grep -q '^RUN_DIR_ADOPTED="false"' "$RUN_PR"
assert_true "runpr_sets_adopted_on_salvage" \
    grep -q 'RUN_DIR_ADOPTED="true"' "$RUN_PR"
assert_true "runpr_calls_revalidation" \
    grep -q 'mpr_adopted_veto_still_stands "$RUN_DIR" "$REPO_FULL" "$PR_NUMBER"' "$RUN_PR"
# The short-circuit: a fresh run must skip the recompute entirely.
assert_true "runpr_short_circuits_fresh_runs" \
    grep -q 'RUN_DIR_ADOPTED" != "true"' "$RUN_PR"
# The flag must be initialised on EVERY path into the seam, not only the salvage
# one — under `set -u` an unset var here would abort the run outright.
assert_true "runpr_flag_initialised_before_seam" \
    bash -c '
      init=$(grep -n "^RUN_DIR_ADOPTED=\"false\"" "$1" | head -1 | cut -d: -f1)
      use=$(grep -n "RUN_DIR_ADOPTED\" != \"true\"" "$1" | head -1 | cut -d: -f1)
      [[ -n "$init" && -n "$use" && "$init" -lt "$use" ]]' _ "$RUN_PR"
# And the veto read itself must survive the rewiring (test-codeql-veto.sh's
# contract check depends on it).
assert_true "runpr_still_reads_veto_applied" grep -q '\.codeql\.veto_applied' "$RUN_PR"

echo "[test-adopted-veto-staleness] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
