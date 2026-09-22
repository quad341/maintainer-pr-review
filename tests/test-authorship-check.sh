#!/usr/bin/env bash
#
# test-authorship-check.sh — unit tests for scripts/authorship-check.sh
# (gm-b2hf31 phase 3b). Sources the helper and fakes `gh` so we exercise the
# verdict logic without touching the network. The fake gh is driven per
# scenario via FAKE_MERGE_OID (the `gh pr view` mergeCommit oid) and
# FAKE_COMMIT_JSON_FILE (the `gh api .../commits/<sha>` body).
#
# Scenarios run in the parent shell (not subshells) so the pass/fail counters
# aggregate; each scenario resets the FAKE_* env + PATH first so state can't
# leak between them.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
HELPER="$PACK_DIR/scripts/authorship-check.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then record_pass "$name"; else record_fail "$name" "got='$got' want='$want'"; fi
}
assert_contains() {
    local name="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then record_pass "$name"; else record_fail "$name" "'$needle' not in '$haystack'"; fi
}
assert_file_exists() {
    local name="$1" path="$2"
    if [[ -f "$path" ]]; then record_pass "$name"; else record_fail "$name" "missing: $path"; fi
}

# shellcheck source=../scripts/authorship-check.sh
source "$HELPER"

ORIG_PATH="$PATH"
TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/mpr-authorship.XXXXXX")"
trap 'rm -rf "$TMPROOT"' EXIT

# Build a fake `gh` in <dir>/bin. The fake reads its responses from the two
# FAKE_* env vars so each scenario controls exactly what GitHub "returns".
make_gh() {
    local dir="$1"
    mkdir -p "$dir/bin"
    cat > "$dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
if [[ "${1:-}" == "pr" && "${2:-}" == "view" ]]; then
    # ... --json mergeCommit --jq '.mergeCommit.oid // empty'
    printf '%s\n' "${FAKE_MERGE_OID:-}"
    exit 0
fi
if [[ "${1:-}" == "api" ]]; then
    # repos/<owner>/<repo>/commits/<sha>
    if [[ -n "${FAKE_COMMIT_JSON_FILE:-}" && -f "${FAKE_COMMIT_JSON_FILE}" ]]; then
        cat "${FAKE_COMMIT_JSON_FILE}"
    fi
    exit 0
fi
exit 0
EOF
    chmod +x "$dir/bin/gh"
}

# Per-scenario reset: clear fakes, restore PATH, build a fresh sandbox dir
# with a fake gh wired onto PATH. Sets the global SBOX to the sandbox dir.
# MUST be called as a plain statement (not in $(...)), or the env changes
# would be trapped in a command-substitution subshell and never reach us.
SBOX=""
scenario_env() {
    local name="$1"
    unset FAKE_MERGE_OID FAKE_COMMIT_JSON_FILE
    SBOX="$TMPROOT/$name"
    mkdir -p "$SBOX"
    make_gh "$SBOX"
    export PATH="$SBOX/bin:$ORIG_PATH"
}

# Emit a fake `gh api .../commits/<sha>` body. Args: <login> <email> <message>
commit_json() {
    jq -n --arg login "$1" --arg email "$2" --arg msg "$3" \
        '{author: {login: $login}, commit: {author: {name: $login, email: $email}, message: $msg}}'
}

# ---------------- scenario 1: preserved ----------------
echo "=== scenario 1: contributor is the landed author, maintainer absent ==="
scenario_env s1; dir="$SBOX"
export FAKE_MERGE_OID="abc123"
export FAKE_COMMIT_JSON_FILE="$dir/commit.json"
commit_json "alice-contributor" "alice@example.com" "feat: a thing" > "$FAKE_COMMIT_JSON_FILE"
out="$dir/authorship.json"
verdict="$(check_landed_authorship "owner/repo" 42 "alice-contributor" "maintainer-bot" "squash" "$out" | tail -n1)"
assert_eq "1.verdict preserved" "$verdict" "preserved"
assert_file_exists "1.json written" "$out"
assert_eq "1.json verdict" "$(jq -r '.verdict' "$out")" "preserved"
assert_eq "1.json merge_commit" "$(jq -r '.merge_commit' "$out")" "abc123"
assert_eq "1.json landed_author" "$(jq -r '.landed_author_login' "$out")" "alice-contributor"

# ---------------- scenario 2: violated (maintainer is author) ----------------
echo "=== scenario 2: maintainer ended up as the landed author ==="
scenario_env s2; dir="$SBOX"
export FAKE_MERGE_OID="def456"
export FAKE_COMMIT_JSON_FILE="$dir/commit.json"
commit_json "maintainer-bot" "bot@example.com" "feat: a thing" > "$FAKE_COMMIT_JSON_FILE"
out="$dir/authorship.json"
verdict="$(check_landed_authorship "owner/repo" 42 "alice-contributor" "maintainer-bot" "squash" "$out" | tail -n1)"
assert_eq "2.verdict violated" "$verdict" "violated"
assert_contains "2.note mentions author" "$(jq -r '.note' "$out")" "author"

# ---------------- scenario 3: violated (maintainer is a co-author) ----------------
echo "=== scenario 3: contributor authored, but maintainer is a Co-Authored-By ==="
scenario_env s3; dir="$SBOX"
export FAKE_MERGE_OID="aaa111"
export FAKE_COMMIT_JSON_FILE="$dir/commit.json"
commit_json "alice-contributor" "alice@example.com" \
    "feat: a thing

Co-authored-by: maintainer-bot <bot@example.com>" > "$FAKE_COMMIT_JSON_FILE"
out="$dir/authorship.json"
verdict="$(check_landed_authorship "owner/repo" 42 "alice-contributor" "maintainer-bot" "squash" "$out" | tail -n1)"
assert_eq "3.verdict violated" "$verdict" "violated"
assert_contains "3.note mentions co-author" "$(jq -r '.note' "$out")" "Co-Authored-By"

# ---------------- scenario 4: contributor co-author is NOT a violation ----------------
echo "=== scenario 4: a Co-Authored-By for the contributor (not maintainer) is fine ==="
scenario_env s4; dir="$SBOX"
export FAKE_MERGE_OID="bbb222"
export FAKE_COMMIT_JSON_FILE="$dir/commit.json"
commit_json "alice-contributor" "alice@example.com" \
    "feat: a thing

Co-authored-by: bob-pair <bob@example.com>" > "$FAKE_COMMIT_JSON_FILE"
out="$dir/authorship.json"
verdict="$(check_landed_authorship "owner/repo" 42 "alice-contributor" "maintainer-bot" "squash" "$out" | tail -n1)"
assert_eq "4.verdict preserved" "$verdict" "preserved"

# ---------------- scenario 5: author_mismatch ----------------
echo "=== scenario 5: landed author is a third party (neither PR creator nor maintainer) ==="
scenario_env s5; dir="$SBOX"
export FAKE_MERGE_OID="ccc333"
export FAKE_COMMIT_JSON_FILE="$dir/commit.json"
commit_json "someone-else" "else@example.com" "feat: a thing" > "$FAKE_COMMIT_JSON_FILE"
out="$dir/authorship.json"
verdict="$(check_landed_authorship "owner/repo" 42 "alice-contributor" "maintainer-bot" "squash" "$out" | tail -n1)"
assert_eq "5.verdict author_mismatch" "$verdict" "author_mismatch"

# ---------------- scenario 6: deferred (no merge commit yet) ----------------
echo "=== scenario 6: auto-merge queued, no merge commit yet ==="
scenario_env s6; dir="$SBOX"
export FAKE_MERGE_OID=""        # gh pr view returns empty oid
out="$dir/authorship.json"
verdict="$(check_landed_authorship "owner/repo" 42 "alice-contributor" "maintainer-bot" "squash" "$out" | tail -n1)"
assert_eq "6.verdict deferred" "$verdict" "deferred"
assert_eq "6.json merge_commit empty" "$(jq -r '.merge_commit' "$out")" ""

# ---------------- scenario 7: skipped_method (non-squash) ----------------
echo "=== scenario 7: non-squash merge method is skipped, no gh calls needed ==="
scenario_env s7; dir="$SBOX"
out="$dir/authorship.json"
verdict="$(check_landed_authorship "owner/repo" 42 "alice-contributor" "maintainer-bot" "merge" "$out" | tail -n1)"
assert_eq "7.verdict skipped_method" "$verdict" "skipped_method"
assert_contains "7.note mentions method" "$(jq -r '.note' "$out")" "merge"

# ---------------- scenario 8: case-insensitive maintainer match ----------------
echo "=== scenario 8: maintainer match is case-insensitive ==="
scenario_env s8; dir="$SBOX"
export FAKE_MERGE_OID="ddd444"
export FAKE_COMMIT_JSON_FILE="$dir/commit.json"
commit_json "Maintainer-Bot" "bot@example.com" "feat: a thing" > "$FAKE_COMMIT_JSON_FILE"
out="$dir/authorship.json"
verdict="$(check_landed_authorship "owner/repo" 42 "alice-contributor" "maintainer-bot" "squash" "$out" | tail -n1)"
assert_eq "8.verdict violated (case-insensitive)" "$verdict" "violated"

# ---------------- scenario 9: maintainer's OWN PR is not a violation (gm-fjkcku) ----------------
echo "=== scenario 9: pr_author == maintainer == landed (self-authored PR) is preserved, not violated ==="
scenario_env s9; dir="$SBOX"
export FAKE_MERGE_OID="eee555"
export FAKE_COMMIT_JSON_FILE="$dir/commit.json"
commit_json "quad341" "quad341@example.com" "feat: my own change" > "$FAKE_COMMIT_JSON_FILE"
out="$dir/authorship.json"
# Reproduces OFClient #1661: the maintainer (quad341) auto-merged their own
# PR. landed_author == pr_author == maintainer == quad341. That is correct
# attribution, NOT a rule-4 leak — must be preserved, must not page the mayor.
verdict="$(check_landed_authorship "owner/repo" 1661 "quad341" "quad341" "squash" "$out" | tail -n1)"
assert_eq "9.verdict preserved (self-PR)" "$verdict" "preserved"
assert_eq "9.json verdict" "$(jq -r '.verdict' "$out")" "preserved"

echo
echo "authorship-check: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
