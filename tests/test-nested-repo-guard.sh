#!/usr/bin/env bash
#
# test-nested-repo-guard.sh — gm-g218c: mpr never commits a nested git repo onto
# a contributor's PR branch.
#
# INVARIANT: after the orchestrator stages leftover executor changes with
# `git add -A`, no newly-added mode-160000 gitlink survives into the commit —
# and if one cannot be removed, no commit is made at all.
#
# WHY, precisely. `git add -A` does not recurse into a directory that is itself a
# git repo. It records that directory as a GITLINK: a mode-160000 index entry
# holding the nested repo's HEAD sha. With no .gitmodules beside it — and the
# orchestrator never writes one — that sha names an object no clone can obtain
# from any remote. git says so at stage time and then never again:
#
#     warning: adding embedded git repository: sub
#
# The failure is silent after that. A bare gitlink breaks no build, dirties no
# working tree, and fails no push. It sits in the tree poisoning every branch it
# rides until somebody tries to merge one. That is not hypothetical: the witness
# salvage path did exactly this in commit 2000c842b, whose entire content was
#
#     160000 commit d8003f5937e5eced9263993d18d069cb8aaf7d99  gm-3fx1b2
#
# so mayor had to cherry-pick around the branch instead of merging it (gm-42bev,
# 2026-07-27; the same path had already re-added it once, in gm-ghp4l).
#
# WHY THIS PATH IS WORSE. Both call sites here commit with GIT_AUTHOR_* pinned to
# the CONTRIBUTOR and then force-push to the contributor's PR branch. The witness
# case poisoned a local branch someone could cherry-pick around; this one
# publishes an unresolvable object to a public PR under someone else's name. The
# trigger is ordinary: the fix-executor model runs in a throwaway clone with
# --dangerously-skip-permissions, so any dependency or fixture repo it clones to
# reproduce a bug lands in the very next `git add -A`.
#
# The pre-existing `git diff --cached --quiet` check does NOT help — a gitlink IS
# a staged change, so the commit proceeds.
#
# THE PART THAT IS EASY TO GET WRONG. Unstage with `git reset`, NOT
# `git rm --cached`. The latter REFUSES on a freshly-staged gitlink — "the
# following file has staged content different from both the file and the HEAD" —
# writes that to stderr and returns 1. A caller that does not check commits the
# poison anyway. That variant looks correct in review and would pass a grep-only
# test, so §C re-synthesizes it as a defect shape and proves it is broken.
#
# MODEL (mirrors test-witness-salvage-gitlink.sh and test-unpushed-commit-rescue.sh):
#   §A behavioral — EXTRACTS the guard from the shipped run-pr.sh and EXECUTES it
#      against real local git repos, so the test cannot drift into passing while
#      the live helper rots.
#   §B contract — both live call sites must invoke the guard after `git add -A`
#      and before their commit, and must fail closed.
#   §C defect shapes — the naive form and the `git rm --cached` form are rebuilt
#      here and shown to fail, so §A is not vacuous.
#
# Static in the sense run-all.sh cares about: no gc, gh, dolt, jq or network.
# Needs `git` and a temp dir, both hermetic — every repo is created under
# mktemp -d and removed on exit; nothing outside it is read or written.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq()    { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_empty() { if [[ -z "$2" ]]; then record_pass "$1"; else record_fail "$1" "expected empty, got '$2'"; fi; }
assert_nonempty(){ if [[ -n "$2" ]]; then record_pass "$1"; else record_fail "$1" "expected non-empty"; fi; }
assert_true()  { local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "command failed: $*"; fi; }
assert_false() { local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }
assert_contains() {
    if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "'$3' not found in: $2"; fi
}

ROOT="$(mpr_test_tmpdir)"

# ── extraction ────────────────────────────────────────────────────────────────
#
# run-pr.sh is a command script, not a library — pull just the helper out rather
# than sourcing (and running) the whole orchestrator. Same technique as
# test-unpushed-commit-rescue.sh.

FN="$ROOT/guard-fn.sh"
awk '/^mpr_unstage_nested_repos\(\) \{/,/^\}/' "$RUN_PR" > "$FN"
if [[ ! -s "$FN" ]]; then
    echo "  FAIL extract_helper — mpr_unstage_nested_repos not found in run-pr.sh"
    exit 1
fi
record_pass "extract_helper — mpr_unstage_nested_repos extracted from run-pr.sh"
# shellcheck source=/dev/null
. "$FN"

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@e GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@e

# ── fixtures ──────────────────────────────────────────────────────────────────

# mkrepo <abs-dir> — an initialized repo with one commit, ready to stage into.
mkrepo() {
    git init -q "$1"
    git -C "$1" config user.email t@example.invalid
    git -C "$1" config user.name  t
    git -C "$1" commit -q --allow-empty -m base
}

# mknested <parent> <relpath> — a nested git repo carrying its own commit. It
# needs a commit: an empty repo has no HEAD sha to record as a gitlink.
mknested() {
    mkdir -p "$(dirname "$1/$2")"
    git init -q "$1/$2"
    git -C "$1/$2" config user.email t@example.invalid
    git -C "$1/$2" config user.name  t
    git -C "$1/$2" commit -q --allow-empty -m inner
}

# gitlinks <repo> — newly-staged gitlink paths, one per line. Deliberately
# written independently of the helper's own query so a bug in the helper's
# grep cannot make the assertions agree with it.
gitlinks() {
    git -C "$1" -c core.quotePath=false diff --cached --raw --diff-filter=A 2>/dev/null \
      | awk '$2 == "160000" { sub(/^[^\t]*\t/, ""); print }'
}

# staged <repo> — every staged path, one per line.
staged() { git -C "$1" -c core.quotePath=false diff --cached --name-only 2>/dev/null; }

# ── §A behavioral ─────────────────────────────────────────────────────────────

echo "== A. behavior =="

# A1. The headline case: a nested repo alongside real work. The gitlink goes,
#     the real work stays, and the commit that follows is clean.
R="$ROOT/a1"; mkrepo "$R"; mknested "$R" sub; echo "real work" > "$R/real.txt"
git -C "$R" add -A 2>/dev/null
assert_eq        "A1 precondition — git add -A staged the nested repo as a gitlink" "$(gitlinks "$R")" "sub"
mpr_unstage_nested_repos "$R" 2>"$ROOT/a1.err"; rc=$?
assert_eq        "A1 returns 0 when the gitlink was removable"      "$rc" "0"
assert_empty     "A1 no gitlink survives"                           "$(gitlinks "$R")"
assert_eq        "A1 real work is still staged"                     "$(staged "$R")" "real.txt"
assert_contains  "A1 says what it refused, on stderr"               "$(cat "$ROOT/a1.err")" "REFUSED to stage nested git repo: sub"
git -C "$R" commit -qm "maintainer fix"
assert_empty     "A1 the resulting commit contains no gitlink"      "$(git -C "$R" ls-tree -r HEAD | grep 160000 || true)"
assert_nonempty  "A1 the resulting commit contains the real work"   "$(git -C "$R" ls-tree -r HEAD -- real.txt)"

# A2. The gm-42bev shape: the nested repo is the ONLY thing staged. Nothing must
#     survive, so the caller's `git diff --cached --quiet` takes its no-op path
#     and makes no commit. An empty fix beats a poisoned one.
R="$ROOT/a2"; mkrepo "$R"; mknested "$R" sub
git -C "$R" add -A 2>/dev/null
assert_nonempty  "A2 precondition — the gitlink is staged"          "$(gitlinks "$R")"
mpr_unstage_nested_repos "$R" 2>/dev/null; rc=$?
assert_eq        "A2 returns 0"                                     "$rc" "0"
assert_true      "A2 index is empty, so the caller commits nothing" git -C "$R" diff --cached --quiet

# A3. No nested repo: the guard is a no-op and must not disturb the index.
R="$ROOT/a3"; mkrepo "$R"; echo "real work" > "$R/real.txt"; mkdir -p "$R/d"; echo x > "$R/d/f.txt"
git -C "$R" add -A 2>/dev/null
mpr_unstage_nested_repos "$R" 2>"$ROOT/a3.err"; rc=$?
assert_eq        "A3 returns 0 on a clean index"                    "$rc" "0"
assert_eq        "A3 leaves every staged path alone"                "$(staged "$R" | tr '\n' ' ')" "d/f.txt real.txt "
assert_empty     "A3 stays quiet when there is nothing to refuse"   "$(cat "$ROOT/a3.err")"

# A4. Path with spaces — `cut -f2-` must take everything after the raw tab.
R="$ROOT/a4"; mkrepo "$R"; mknested "$R" "my nested repo"; echo "real work" > "$R/real.txt"
git -C "$R" add -A 2>/dev/null
assert_eq        "A4 precondition — spaced path staged as a gitlink" "$(gitlinks "$R")" "my nested repo"
mpr_unstage_nested_repos "$R" 2>/dev/null; rc=$?
assert_eq        "A4 returns 0"                                     "$rc" "0"
assert_empty     "A4 unstages a path containing spaces"             "$(gitlinks "$R")"
assert_eq        "A4 real work survives"                            "$(staged "$R")" "real.txt"

# A5. Non-ASCII path — core.quotePath=false keeps the reset argument matching
#     what git actually indexed. Without it git prints "n\303\244st" in quotes
#     and the reset misses.
R="$ROOT/a5"; mkrepo "$R"; mknested "$R" "näst-repo"; echo "real work" > "$R/real.txt"
git -C "$R" add -A 2>/dev/null
mpr_unstage_nested_repos "$R" 2>/dev/null; rc=$?
assert_eq        "A5 returns 0"                                     "$rc" "0"
assert_empty     "A5 unstages a non-ASCII path"                     "$(gitlinks "$R")"

# A6. Nested one level down — the realistic executor shape (a dependency cloned
#     into vendor/, not into the repo root).
R="$ROOT/a6"; mkrepo "$R"; mknested "$R" "vendor/dep"; echo "real work" > "$R/real.txt"
git -C "$R" add -A 2>/dev/null
assert_eq        "A6 precondition — vendor/dep staged as a gitlink"  "$(gitlinks "$R")" "vendor/dep"
mpr_unstage_nested_repos "$R" 2>/dev/null
assert_empty     "A6 unstages a nested path"                        "$(gitlinks "$R")"

# A7. Multiple nested repos in one pass — all of them go, not just the first.
R="$ROOT/a7"; mkrepo "$R"; mknested "$R" one; mknested "$R" two; echo "real work" > "$R/real.txt"
git -C "$R" add -A 2>/dev/null
assert_eq        "A7 precondition — two gitlinks staged"            "$(gitlinks "$R" | tr '\n' ' ')" "one two "
mpr_unstage_nested_repos "$R" 2>/dev/null; rc=$?
assert_eq        "A7 returns 0"                                     "$rc" "0"
assert_empty     "A7 unstages every gitlink"                        "$(gitlinks "$R")"
assert_eq        "A7 real work survives"                            "$(staged "$R")" "real.txt"

# A8. REGRESSION GUARD, and the reason --diff-filter=A matters. mpr runs against
#     arbitrary contributor repos, and some legitimately carry submodules.
#     Bumping an EXISTING one is an M whose old mode is 160000, which the guard
#     must never match — otherwise mpr would silently revert a contributor's
#     submodule bump on their own PR.
R="$ROOT/a8"; mkrepo "$R"; mknested "$R" sub
inner="$(git -C "$R/sub" rev-parse HEAD)"
git -C "$R" update-index --add --cacheinfo "160000,$inner,sub"
printf '[submodule "sub"]\n\tpath = sub\n\turl = ./sub\n' > "$R/.gitmodules"
git -C "$R" add .gitmodules
git -C "$R" commit -qm "add submodule"
git -C "$R" -C sub commit -q --allow-empty -m inner2 2>/dev/null || git -C "$R/sub" commit -q --allow-empty -m inner2
git -C "$R" add -A 2>/dev/null
assert_empty     "A8 precondition — a bump is an M, not a newly-added gitlink" "$(gitlinks "$R")"
mpr_unstage_nested_repos "$R" 2>/dev/null; rc=$?
assert_eq        "A8 returns 0"                                     "$rc" "0"
assert_eq        "A8 leaves an existing submodule's bump staged"    "$(staged "$R")" "sub"

# A9. The site-1 calling shape: no argument, cwd IS the clone.
R="$ROOT/a9"; mkrepo "$R"; mknested "$R" sub; echo "real work" > "$R/real.txt"
git -C "$R" add -A 2>/dev/null
( cd "$R" && mpr_unstage_nested_repos ) 2>/dev/null; rc=$?
assert_eq        "A9 returns 0 when called with no argument"        "$rc" "0"
assert_empty     "A9 defaults to the current directory"             "$(gitlinks "$R")"

# A10. FAIL CLOSED. If a gitlink survives the reset pass the helper must return
#      nonzero so the caller refuses to commit, rather than assuming the reset
#      worked. Forced by neutering `git reset` for the duration — a path shape
#      the loop cannot round-trip (a tab or newline in a directory name) would
#      have the same effect in the wild.
R="$ROOT/a10"; mkrepo "$R"; mknested "$R" sub; echo "real work" > "$R/real.txt"
git -C "$R" add -A 2>/dev/null
git() { local a; for a in "$@"; do [[ "$a" == "reset" ]] && return 0; done; command git "$@"; }
mpr_unstage_nested_repos "$R" 2>"$ROOT/a10.err"; rc=$?
unset -f git
assert_eq        "A10 returns 1 when a gitlink survives the reset"  "$rc" "1"
assert_contains  "A10 says why it is refusing"                      "$(cat "$ROOT/a10.err")" "refusing to commit"
assert_nonempty  "A10 the gitlink really did survive (not vacuous)" "$(gitlinks "$R")"

# ── §B contract: the live call sites ──────────────────────────────────────────
#
# The helper is only worth anything if both `git add -A` sites actually call it,
# before their commit, and treat a nonzero return as a refusal.

echo "== B. live call sites =="

assert_true "B1 run-pr.sh defines mpr_unstage_nested_repos" \
    grep -q '^mpr_unstage_nested_repos() {' "$RUN_PR"

assert_true "B2 the helper unstages with 'git reset'" \
    bash -c "grep -q 'reset -q --' '$FN'"

assert_false "B3 the helper does NOT use 'git rm --cached' (see §C2)" \
    bash -c "grep -q 'rm --cached' '$FN'"

# B4. EVERY `git add -A` in run-pr.sh must be followed by the guard within a few
#     lines, and before any commit. Written as a scan rather than two hardcoded
#     line numbers so a THIRD site added later cannot slip past this test.
#     Comment lines are skipped: the helper's own prose quotes `git add -A`
#     repeatedly while explaining it, and that is documentation, not a call site.
unguarded="$(awk '
    function is_comment(l) { sub(/^[[:space:]]+/, "", l); return substr(l, 1, 1) == "#" }
    is_comment($0) { next }
    /git add -A/ { site = NR; want = 1; next }
    want && /mpr_unstage_nested_repos/ { want = 0; next }
    want && /git commit/ { print "line " site ": commit reached before the guard"; want = 0; next }
    want && NR > site + 8 { print "line " site ": no guard within 8 lines"; want = 0 }
' "$RUN_PR")"
assert_empty "B4 every 'git add -A' site is guarded before its commit" "$unguarded"

# B5. Both sites fail closed rather than logging and carrying on.
# gm-x6r19t: run_fix_executor's original body (Path A/B, this guard included)
# was renamed to mpr_fx_run_once when run_fix_executor became a thin retry
# wrapper around it -- extract from the new home, not the wrapper.
assert_true "B5a run_fix_executor Path B exits 6 (commit_failed) on refusal" \
    bash -c "awk '/^mpr_fx_run_once\(\) \{/,/^\}/' '$RUN_PR' | grep -q 'mpr_unstage_nested_repos || exit 6'"

# gm-o1h8jv: gsl_run_executor's original body (this guard included) was
# renamed to gsl_run_once when gsl_run_executor became a thin retry wrapper
# around it (mirroring gm-x6r19t above) -- extract from the new home, not
# the wrapper.
assert_true "B5b gsl_run_once returns 1 on refusal" \
    bash -c "awk '/^gsl_run_once\(\) \{/,/^\}/' '$RUN_PR' | grep -q 'mpr_unstage_nested_repos \"\$GSL_CLONE\" || return 1'"

# B6. gsl_run_executor used to send `git add -A` to /dev/null, discarding git's
#     "adding embedded git repository" warning — the one signal git emits.
assert_false "B6 'git add -A' output is no longer discarded to /dev/null" \
    grep -q 'git add -A ) >/dev/null' "$RUN_PR"

# B7. The guard runs BEFORE the emptiness check at site 1: if a gitlink was the
#     only staged change, the correct outcome is the no-op path, not a commit.
order="$(awk '/^mpr_fx_run_once\(\) \{/,/^\}/' "$RUN_PR" \
          | grep -n 'mpr_unstage_nested_repos\|git diff --cached --quiet' | head -2 | cut -d: -f2- | head -1)"
assert_contains "B7 site 1 guards before it checks for an empty index" "$order" "mpr_unstage_nested_repos"

# B8. THE SITE B4's SCAN CANNOT SEE (gm-qie636). Everything above is anchored to
#     `git add -A`, which makes it structurally blind to run_fix_executor's
#     Path A: there the MODEL commits during its own run and the orchestrator
#     merely force-pushes, so a gitlink can reach the contributor's branch
#     without ever passing through an index this helper inspects. B4 passed
#     throughout, because there is no `git add -A` on that path to anchor to.
#
#     The gitlink shape is fully reachable there — the executor clones a
#     dependency to reproduce a bug and commits it — so this class is not
#     covered until Path A is too. Behavior lives in
#     tests/test-model-commit-guard.sh; asserted here so this file's claim to
#     cover the gitlink class stays honest.
assert_true "B8a Path A is content-guarded before its push" \
    bash -c "awk '/^mpr_fx_run_once\(\) \{/,/^\}/' '$RUN_PR' | grep -q 'mpr_model_range_denylisted'"
assert_true "B8b and its rewrite delegates to THIS helper, fail-closed" \
    bash -c "awk '/^mpr_filter_model_commits\(\) \{/,/^\}/' '$RUN_PR' | grep -qE 'mpr_unstage_nested_repos [^|]*\|\| return 1'"

# ── §C defect shapes ──────────────────────────────────────────────────────────
#
# Rebuild the two wrong implementations and prove they are wrong, so §A cannot
# quietly become vacuous and so neither shape can return in review.

echo "== C. defect shapes (must fail) =="

# C1. The naive form this bead fixed: stage everything, check only that the index
#     is non-empty, commit. A gitlink IS a staged change, so it sails through.
R="$ROOT/c1"; mkrepo "$R"; mknested "$R" sub
git -C "$R" add -A 2>/dev/null
if ! git -C "$R" diff --cached --quiet; then
    git -C "$R" commit -qm "chore(review): maintainer-applied fix"
fi
assert_nonempty "C1 the naive form really does commit a bare gitlink" \
    "$(git -C "$R" ls-tree -r HEAD | grep 160000 || true)"
assert_empty    "C1 and writes no .gitmodules, so no clone can resolve it" \
    "$(git -C "$R" ls-tree -r HEAD -- .gitmodules)"

# C2. The plausible-looking fix: `git rm --cached` instead of `git reset`. git
#     REFUSES on a freshly-staged gitlink, the refusal goes to stderr, and a
#     caller that does not check the status commits the poison anyway.
R="$ROOT/c2"; mkrepo "$R"; mknested "$R" sub; echo "real work" > "$R/real.txt"
git -C "$R" add -A 2>/dev/null
git -C "$R" rm --cached -- sub >/dev/null 2>&1; rm_rc=$?
assert_eq       "C2 'git rm --cached' refuses on a freshly-staged gitlink" "$rm_rc" "1"
assert_nonempty "C2 and the gitlink survives its refusal"                  "$(gitlinks "$R")"
git -C "$R" commit -qm "chore(review): maintainer-applied fix"
assert_nonempty "C2 so that variant commits the poison too"                \
    "$(git -C "$R" ls-tree -r HEAD | grep 160000 || true)"

# ── summary ───────────────────────────────────────────────────────────────────

echo
echo "  passed: $pass   failed: $fail"
(( fail == 0 )) || exit 1
