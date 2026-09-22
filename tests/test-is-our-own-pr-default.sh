#!/usr/bin/env bash
#
# test-is-our-own-pr-default.sh — order-review-queue.py's is_our_own_pr,
# the Python twin of ci-gate-lib.sh's bash predicate of the same name
# (gm-li7zdq).
#
# GC_MPR_OWN_AUTHORS unset must fall back to repo-policy.py's own_authors
# default (quad341), not to "nobody is us". The env var used to be the ONLY
# source, set on exactly one order's check/exec lines
# (maintainer-pr-review-queue.toml) — run-pr.sh run by hand (including a
# maintainer's own E4 runner), clear-hold re-runs, and a direct
# publish-review never set it, so is_our_own_pr returned False for our OWN
# pipeline's PRs on every one of those paths and deploy_gate_cleared
# silently cleared them everywhere but that one order — found re-reviewing
# gm-8pbn9s before merge.
#
# Pure-function style, same shape as test-queue-self-push.sh: import
# scripts/order-review-queue.py via importlib and call is_our_own_pr(repo,
# pr) directly. No gh, no queue state.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

# probe REPO PR_JSON -- calls is_our_own_pr(repo, pr) against whatever
# GC_MPR_OWN_AUTHORS is (or isn't) set to in the calling subshell. Runs the
# real repo-policy.py off disk (no stubbing), the same way order-review-queue
# does at runtime.
probe() {
    python3 - "$SCRIPT" "$1" "$2" <<'PY' 2>/dev/null
import importlib.util, json, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
pr = json.loads(sys.argv[3])
print("true" if m.is_our_own_pr(sys.argv[2], pr) else "false")
PY
}

# REPO is deliberately "o/r" — not in repo-policy.py's POLICIES map — so
# these exercise DEFAULT_POLICY's own_authors=[quad341], not a per-repo
# override.
REPO="o/r"

case_env_unset_default_author_matches() {
    local got
    got="$( unset GC_MPR_OWN_AUTHORS; probe "$REPO" '{"author":{"login":"quad341"}}' )"
    assert_eq "env unset, quad341 author -> ours via repo-policy default" "$got" "true"
}

case_env_unset_non_default_author_not_matched() {
    # Symmetric guard: the default must not over-match either. This is not
    # a same-repo fallback in disguise.
    local got
    got="$( unset GC_MPR_OWN_AUTHORS; probe "$REPO" '{"author":{"login":"someone-else"}}' )"
    assert_eq "env unset, someone-else author -> NOT ours (default does not over-match)" "$got" "false"
}

case_env_unset_missing_author_is_false() {
    local got
    got="$( unset GC_MPR_OWN_AUTHORS; probe "$REPO" '{}' )"
    assert_eq "env unset, missing author -> NOT ours" "$got" "false"
}

case_env_set_replaces_rather_than_merges_default() {
    # The env var REPLACES the default allowlist for this run, it does not
    # add to it — quad341 (the real default) must NOT match once the env
    # names a different, explicit set.
    local got
    got="$( export GC_MPR_OWN_AUTHORS="fake-contributor"; probe "$REPO" '{"author":{"login":"quad341"}}' )"
    assert_eq "env set to fake-contributor, quad341 author -> NOT ours (override replaces, not merges)" "$got" "false"
}

case_env_set_comma_separated_matches() {
    local got
    got="$( export GC_MPR_OWN_AUTHORS="quad341,fake-contributor"; probe "$REPO" '{"author":{"login":"fake-contributor"}}' )"
    assert_eq "env set 'quad341,fake-contributor', fake-contributor author -> ours" "$got" "true"
}

case_policy_load_failure_degrades_to_false() {
    # repo-policy.py unreachable (e.g. corrupted, python3 gone) must degrade
    # to "not ours", not crash the caller -- mirrors the bash side's
    # `[[ -n "$allow" ]] || return 1` after a failed policy_json load.
    local got
    got="$( unset GC_MPR_OWN_AUTHORS
        python3 - "$SCRIPT" "$REPO" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
def boom():
    raise RuntimeError("simulated repo-policy load failure")
m._repo_policy_module = boom
pr = {"author": {"login": "quad341"}}
print("true" if m.is_our_own_pr(sys.argv[2], pr) else "false")
PY
    )"
    assert_eq "repo-policy.py unreachable -> degrades to NOT ours, no crash" "$got" "false"
}

case_env_unset_default_author_matches
case_env_unset_non_default_author_not_matched
case_env_unset_missing_author_is_false
case_env_set_replaces_rather_than_merges_default
case_env_set_comma_separated_matches
case_policy_load_failure_degrades_to_false

echo
echo "is-our-own-pr-default: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
