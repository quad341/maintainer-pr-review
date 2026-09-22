#!/usr/bin/env bash
#
# test-run-pr-stack-aware.sh — tests for the attempt_stack_aware_review()
# function in commands/run-pr.sh (gm-b2hf31 phase 2b). The function is
# exercised by extracting it from run-pr.sh and sourcing it with a fake
# `gc` shim that controls stack-review.sh's behavior (exit code + cache
# contents).
#
# We avoid running run-pr.sh end-to-end — that would drag in `gh`,
# `claude-fallback`, the ensemble, the verifier, and the merge/publish
# action. The stack-aware setup is self-contained: it calls one
# subprocess (stack-review), reads the resulting cache JSON, and either
# sets $RUN_DIR or returns 1.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR_SH="$PACK_DIR/commands/run-pr.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "got='$got' want='$want'"
    fi
}

TMP="$(mktemp -d -t mpr-run-pr-stack-test.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

# Extract attempt_stack_aware_review() from run-pr.sh into a sourceable
# fragment. We pick the function body bracketed by its definition line
# and the closing brace; awk's brace-counting keeps us honest if the
# function body grows nested blocks.
FRAGMENT="$TMP/attempt_stack_aware_review.sh"
awk '
    /^attempt_stack_aware_review\(\) \{/ {
        in_fn = 1
        depth = 1
        print
        next
    }
    in_fn {
        # Count braces to find the close. Naive but works for shell
        # functions that do not embed `}` in strings (which this one
        # does not).
        for (i = 1; i <= length($0); i++) {
            c = substr($0, i, 1)
            if (c == "{") depth++
            else if (c == "}") depth--
        }
        print
        if (depth == 0) { in_fn = 0 }
    }
' "$RUN_PR_SH" > "$FRAGMENT"

if [[ ! -s "$FRAGMENT" ]]; then
    echo "extraction failed: attempt_stack_aware_review not found in $RUN_PR_SH" >&2
    exit 2
fi

# Verify the extracted fragment is syntactically valid.
bash -n "$FRAGMENT" || {
    echo "extracted fragment has syntax errors" >&2
    cat "$FRAGMENT" >&2
    exit 2
}

# ---------------- shim setup ----------------
#
# Each test case writes a `gc` shim in $TMP/bin that emits a controlled
# exit code, optionally writes a cache file, and (for the happy path)
# preps the run_dir + review-decision.json that the function will read.

mkdir -p "$TMP/bin"
export PATH="$TMP/bin:$PATH"

prep_cache_and_rundir() {
    # Args: pr_number subverdict_category sub_verdict_flag(true|false)
    # Writes $TMP/cache.json with _meta.members[] containing a run_dir,
    # and creates that run_dir with a stub review-decision.json.
    local pr="$1" cat="$2" flag="$3"
    local rundir="$TMP/artifacts/owner-repo/pr-${pr}/runs/20260521T000000Z"
    mkdir -p "$rundir"
    cat > "$rundir/review-decision.json" <<JSON
{
    "category": "$cat",
    "stack_sub_verdict": $flag,
    "repo": "owner/repo",
    "pr_number": $pr,
    "stack_id": $pr
}
JSON
    cat > "$TMP/cache.json" <<JSON
{
    "stack_category": "$cat",
    "per_pr": {"$pr": {"category": "$cat", "source": "synthesis"}},
    "_meta": {
        "stack_id": $pr,
        "members": [
            {"number": $pr, "head_oid": "oid-$pr", "run_dir": "$rundir"}
        ]
    }
}
JSON
    echo "$rundir"
}

write_gc_shim() {
    # Args: exit_code stdout_line
    local code="$1" stdout="${2:-}"
    cat > "$TMP/bin/gc" <<EOF
#!/usr/bin/env bash
# only respond to maintainer-pr-review stack-review; refuse anything else
case " \$* " in
    *" stack-review "*) ;;
    *) echo "fake gc: unsupported invocation \$*" >&2; exit 99 ;;
esac
${stdout:+printf '%s\\n' "$stdout"}
exit $code
EOF
    chmod +x "$TMP/bin/gc"
}

# ---------------- happy path: stack-review succeeds, sub-verdict applied ----------------

PR_NUMBER=100
REPO_FULL="owner/repo"
RUN_DIR=""
rundir100=$(prep_cache_and_rundir 100 "auto-merge" "true")
write_gc_shim 0 "$TMP/cache.json"

# shellcheck disable=SC1090
source "$FRAGMENT"
attempt_stack_aware_review
status=$?

assert_eq "happy_path.return_code" "$status" "0"
assert_eq "happy_path.RUN_DIR_set" "$RUN_DIR" "$rundir100"

# ---------------- standalone PR: exit 5 → return 1, RUN_DIR untouched ----------------

PR_NUMBER=200
REPO_FULL="owner/repo"
RUN_DIR=""
write_gc_shim 5

# shellcheck disable=SC1090
source "$FRAGMENT"
attempt_stack_aware_review
status=$?

assert_eq "standalone.return_code" "$status" "1"
assert_eq "standalone.RUN_DIR_untouched" "$RUN_DIR" ""

# ---------------- generic failure: exit 7 → return 1, RUN_DIR untouched ----------------

PR_NUMBER=300
REPO_FULL="owner/repo"
RUN_DIR=""
write_gc_shim 7

# shellcheck disable=SC1090
source "$FRAGMENT"
attempt_stack_aware_review
status=$?

assert_eq "fail7.return_code" "$status" "1"
assert_eq "fail7.RUN_DIR_untouched" "$RUN_DIR" ""

# ---------------- cache file path missing ----------------

PR_NUMBER=400
REPO_FULL="owner/repo"
RUN_DIR=""
write_gc_shim 0 "/nonexistent/cache.json"

# shellcheck disable=SC1090
source "$FRAGMENT"
attempt_stack_aware_review
status=$?

assert_eq "missing_cache.return_code" "$status" "1"
assert_eq "missing_cache.RUN_DIR_untouched" "$RUN_DIR" ""

# ---------------- cache has no run_dir for this PR ----------------

PR_NUMBER=500
REPO_FULL="owner/repo"
RUN_DIR=""
cat > "$TMP/cache-no-rundir.json" <<JSON
{
    "stack_category": "auto-merge",
    "_meta": {
        "stack_id": 500,
        "members": [
            {"number": 999, "head_oid": "oid-other", "run_dir": ""}
        ]
    }
}
JSON
write_gc_shim 0 "$TMP/cache-no-rundir.json"

# shellcheck disable=SC1090
source "$FRAGMENT"
attempt_stack_aware_review
status=$?

assert_eq "no_member.return_code" "$status" "1"
assert_eq "no_member.RUN_DIR_untouched" "$RUN_DIR" ""

# ---------------- sub_verdict_flag is false (stack-review wrote cache but didn't patch) ----------------

PR_NUMBER=600
REPO_FULL="owner/repo"
RUN_DIR=""
rundir600=$(prep_cache_and_rundir 600 "auto-merge" "false")
# rewrite cache.json with new contents
write_gc_shim 0 "$TMP/cache.json"

# shellcheck disable=SC1090
source "$FRAGMENT"
attempt_stack_aware_review
status=$?

assert_eq "unpatched.return_code" "$status" "1"
assert_eq "unpatched.RUN_DIR_untouched" "$RUN_DIR" ""

# ---------------- summary ----------------

echo
echo "run-pr-stack-aware: $pass passed, $fail failed"
exit "$fail"
