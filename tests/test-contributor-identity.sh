#!/usr/bin/env bash
#
# test-contributor-identity.sh — gm-v2icm prevention: every commit mpr makes on a
# contributor branch must have BOTH author AND committer = the contributor, so a
# squash-merge never co-authors the maintainer (GitHub aggregates Co-Authored-By
# from committers too).
#
# FUNCTIONAL — drive export_contributor_identity in a throwaway git repo and prove
# a subsequent commit lands with author == committer == contributor (the committer
# half is the bug #2902/#3055 hit). Plus the no-HEAD fallback.
# CONTRACT — the lib pins committer to author; run-pr.sh sources the lib and calls
# the helper in all three contributor-branch subshells.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/contributor-identity-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

# shellcheck source=../scripts/contributor-identity-lib.sh
. "$LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

ROOT="$(mpr_test_tmpdir)"

CONTRIB_NAME="Nadia Kessler"
CONTRIB_EMAIL="nadia.kessler@example.com"
MAINT_NAME="Jim Wordelman"
MAINT_EMAIL="quad341@users.noreply.github.com"

# ---------- FUNCTIONAL: author AND committer become the contributor ----------
repo="$ROOT/repo"
git init -q "$repo"
git -C "$repo" config commit.gpgsign false 2>/dev/null || true
# Seed HEAD as the contributor's commit (what `gh pr checkout` leaves us on).
GIT_AUTHOR_NAME="$CONTRIB_NAME" GIT_AUTHOR_EMAIL="$CONTRIB_EMAIL" \
GIT_COMMITTER_NAME="$CONTRIB_NAME" GIT_COMMITTER_EMAIL="$CONTRIB_EMAIL" \
    git -C "$repo" commit -q --allow-empty -m "contributor work"

# Simulate mpr's top-level MAINTAINER identity (the leak source).
out="$(
    export GIT_AUTHOR_NAME="$MAINT_NAME"    GIT_AUTHOR_EMAIL="$MAINT_EMAIL"
    export GIT_COMMITTER_NAME="$MAINT_NAME" GIT_COMMITTER_EMAIL="$MAINT_EMAIL"
    cd "$repo" || exit 1
    export_contributor_identity            # the fix: pins all four to HEAD's identity
    git commit -q --allow-empty -m "mpr maintainer-applied fix"
    printf '%s\n%s\n%s\n%s\n' \
        "$(git log -1 --format='%an')" "$(git log -1 --format='%ae')" \
        "$(git log -1 --format='%cn')" "$(git log -1 --format='%ce')"
)"
landed_an="$(sed -n 1p <<<"$out")"
landed_ae="$(sed -n 2p <<<"$out")"
landed_cn="$(sed -n 3p <<<"$out")"
landed_ce="$(sed -n 4p <<<"$out")"
assert_eq "fix_commit_author_name"     "$landed_an" "$CONTRIB_NAME"
assert_eq "fix_commit_author_email"    "$landed_ae" "$CONTRIB_EMAIL"
# The committer is the half the bug leaked — this is the load-bearing assertion.
assert_eq "fix_commit_committer_name"  "$landed_cn" "$CONTRIB_NAME"
assert_eq "fix_commit_committer_email" "$landed_ce" "$CONTRIB_EMAIL"
if [[ "$landed_cn" == "$MAINT_NAME" || "$landed_ce" == "$MAINT_EMAIL" ]]; then
    record_fail "no_maintainer_identity_on_fix_commit" "maintainer leaked as committer (the gm-v2icm bug)"
else
    record_pass "no_maintainer_identity_on_fix_commit"
fi

# ---------- FUNCTIONAL: no-HEAD fallback to AUTHOR_LOGIN/AUTHOR_EMAIL ----------
emptyrepo="$ROOT/empty"
git init -q "$emptyrepo"
fb="$(
    cd "$emptyrepo" || exit 1
    AUTHOR_LOGIN="fallback-login" AUTHOR_EMAIL="fallback@users.noreply.github.com"
    export AUTHOR_LOGIN AUTHOR_EMAIL
    export_contributor_identity   # git log fails (no HEAD) -> fallback path
    printf '%s\n%s\n%s\n%s\n' "$GIT_AUTHOR_NAME" "$GIT_AUTHOR_EMAIL" "$GIT_COMMITTER_NAME" "$GIT_COMMITTER_EMAIL"
)"
assert_eq "fallback_author_name"     "$(sed -n 1p <<<"$fb")" "fallback-login"
assert_eq "fallback_author_email"    "$(sed -n 2p <<<"$fb")" "fallback@users.noreply.github.com"
assert_eq "fallback_committer_name"  "$(sed -n 3p <<<"$fb")" "fallback-login"
assert_eq "fallback_committer_email" "$(sed -n 4p <<<"$fb")" "fallback@users.noreply.github.com"

# ---------- CONTRACT ----------
grep -Eq '^export_contributor_identity\(\)' "$LIB" && record_pass "lib_defines_helper" || record_fail "lib_defines_helper" "missing export_contributor_identity"
# committer is pinned to author (the fix's core)
if grep -q 'export GIT_COMMITTER_NAME="\$GIT_AUTHOR_NAME"' "$LIB" \
   && grep -q 'export GIT_COMMITTER_EMAIL="\$GIT_AUTHOR_EMAIL"' "$LIB"; then
    record_pass "lib_pins_committer_to_author"
else
    record_fail "lib_pins_committer_to_author" "lib must export GIT_COMMITTER_* = GIT_AUTHOR_*"
fi
# all four identity vars exported
allfour=1
for v in GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL; do
    grep -q "export $v=" "$LIB" || allfour=0
done
[[ "$allfour" == "1" ]] && record_pass "lib_exports_all_four" || record_fail "lib_exports_all_four" "lib must export all four GIT_AUTHOR_*/GIT_COMMITTER_*"

grep -q 'contributor-identity-lib.sh' "$RUN_PR" && record_pass "run_pr_sources_lib" || record_fail "run_pr_sources_lib" "run-pr.sh must source contributor-identity-lib.sh"
# Called in all three contributor-branch subshells (stack --onto, rebase-against-base, fix-executor).
calls="$(grep -c '^[[:space:]]*export_contributor_identity$' "$RUN_PR" 2>/dev/null || echo 0)"
if [[ "$calls" -ge 3 ]]; then
    record_pass "run_pr_calls_helper_in_all_three_subshells ($calls calls)"
else
    record_fail "run_pr_calls_helper_in_all_three_subshells" "expected >=3 export_contributor_identity calls, found $calls"
fi

echo
echo "contributor-identity tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
