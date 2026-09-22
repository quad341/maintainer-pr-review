#!/usr/bin/env bash
#
# test-author-scope.sh — assert is_author_in_scope from
# scripts/order-review-queue.py implements the deny-only model required
# by gm-y06y6i0 (allowlist retired 2026-05-19). Default deny is
# Octocat (2026-05-19) + devondocs (2026-06-08, detailed-docs author).
#
# We don't spin up gh; we exercise the function directly via `python3 -c`
# with each env permutation. Keeps the test surface tiny and the function
# contract sharp.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected $expected, got '$actual'"
    fi
}

# check_scope <login> <is_bot:true|false> [deny_csv]
# Returns "true" / "false" on stdout.
check_scope() {
    local login="$1" is_bot="$2" deny="${3:-__UNSET__}"
    if [[ "$deny" == "__UNSET__" ]]; then
        unset MAINTAINER_PR_REVIEW_DENY
    else
        export MAINTAINER_PR_REVIEW_DENY="$deny"
    fi
    python3 - "$login" "$is_bot" <<PY 2>/dev/null
import importlib.util, pathlib, sys
p = pathlib.Path("$SCRIPT")
spec = importlib.util.spec_from_file_location("order_review_queue", p)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
login = sys.argv[1]
is_bot = sys.argv[2].lower() == "true"
print("true" if mod.is_author_in_scope(login, is_bot) else "false")
PY
}

# default_deny: return the default deny set as a CSV string for inspection.
default_deny() {
    unset MAINTAINER_PR_REVIEW_DENY
    python3 - <<PY 2>/dev/null
import importlib.util, pathlib
p = pathlib.Path("$SCRIPT")
spec = importlib.util.spec_from_file_location("order_review_queue", p)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print(",".join(sorted(mod.denied_from_env())))
PY
}

# --- default deny set is exactly {Octocat, devondocs} ---

case_default_deny_is_default() {
    # sorted(): 'Octocat' (cap O=0x4f) sorts before lowercase 'devondocs'/'quillhaven'.
    assert_eq "default-deny-is-Octocat-devondocs-quillhaven" "Octocat,devondocs,quillhaven" "$(default_deny)"
}

# --- devondocs + quillhaven denied by default (operator 2026-06-08) ---

case_default_devondocs_excluded() {
    assert_eq "default-devondocs-excluded" "false" "$(check_scope devondocs false)"
}

case_default_quillhaven_excluded() {
    assert_eq "default-quillhaven-excluded" "false" "$(check_scope quillhaven false)"
}

# --- default scope: Octocat is OUT; everyone else (non-bot) is IN ---

case_default_human_in_scope() {
    assert_eq "default-human-in-scope" "true" "$(check_scope alice false)"
}

case_default_octocat_excluded() {
    assert_eq "default-octocat-excluded" "false" "$(check_scope Octocat false)"
}

case_default_octocat_excluded_case_insensitive() {
    # GitHub's API returns logins in their canonical (lowercase) form, so the
    # deny match must be case-insensitive. Real incident 2026-05-27: DEFAULT_DENY="Octocat"
    # but the API returns "octocat" -> case-sensitive check let the PR through.
    assert_eq "default-octocat-lower-excluded" "false" "$(check_scope octocat false)"
    assert_eq "default-octocat-mixed-excluded" "false" "$(check_scope OcToCaT false)"
}

case_default_bot_excluded() {
    assert_eq "default-bot-excluded" "false" "$(check_scope dependabot true)"
}

case_default_empty_login_excluded() {
    assert_eq "default-empty-login-excluded" "false" "$(check_scope "" false)"
}

# --- env override REPLACES the default; Octocat must be re-included if desired ---

case_env_override_replaces_default() {
    # If operator sets DENY=bob only, Octocat is no longer denied (operator
    # must include Octocat explicitly in the override). This is the documented
    # behavior — DEFAULT_DENY is only applied when the env var is unset.
    assert_eq "env-override-replaces-octocat" "true" "$(check_scope Octocat false "bob")"
    assert_eq "env-override-denies-bob" "false" "$(check_scope bob false "bob")"
}

case_env_override_can_keep_octocat() {
    # Operator wants Octocat + bob denied: include both in the override.
    assert_eq "env-override-keeps-octocat" "false" "$(check_scope Octocat false "Octocat,bob")"
    assert_eq "env-override-denies-bob" "false" "$(check_scope bob false "Octocat,bob")"
    assert_eq "env-override-allows-others" "true" "$(check_scope carol false "Octocat,bob")"
}

# --- bot exclusion is independent of the denylist ---

case_bot_excluded_regardless_of_deny() {
    assert_eq "bot-excluded-even-when-not-in-deny" "false" "$(check_scope renovate true "Octocat")"
}

# --- whitespace tolerance in the CSV ---

case_whitespace_in_deny_csv() {
    assert_eq "whitespace-in-deny-trimmed" "false" "$(check_scope Octocat false " bob , Octocat ")"
}

case_default_deny_is_default
case_default_devondocs_excluded
case_default_quillhaven_excluded
case_default_human_in_scope
case_default_octocat_excluded
case_default_octocat_excluded_case_insensitive
case_default_bot_excluded
case_default_empty_login_excluded
case_env_override_replaces_default
case_env_override_can_keep_octocat
case_bot_excluded_regardless_of_deny
case_whitespace_in_deny_csv

echo
echo "author-scope tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
