#!/usr/bin/env bash
#
# test-agent-config-guard.sh — gm-hio4x2: mpr never publishes agent config to a
# contributor's PR branch under the contributor's own name.
#
# INVARIANT: after the orchestrator stages leftover executor changes with
# `git add -A`, no `.claude/**` path survives into the commit — and if one
# cannot be removed, no commit is made at all.
#
# WHY THIS PATH IS THE WORST OF THE CLASS. This is the fourth pass over the
# .claude/** leak: be-xug.2 fixed the witness salvage, be-xug.3 the deploy gate,
# be-xug.4 the outbound pre-PR check. Those three are ours-to-ours — we leak our
# own config onto our own branch. This one is not. Both call sites commit with
# GIT_AUTHOR_* pinned to the CONTRIBUTOR and then force-push to the
# CONTRIBUTOR's public PR branch, so what goes out is our agent's scratch config
# — accumulated tool permissions, local hooks, harness settings — attributed to
# a person who never wrote it and cannot see it coming.
#
# REACHABLE, NOT THEORETICAL, and this is the part worth checking before you
# trust the rest. The clone is of a repo that tracks .claude/ UPSTREAM: beads
# carries 8 such files on origin/main (settings.json, test-strategy.md,
# hooks/*.sh, skills/beads-docs/**). The fix-executor is a Claude Code process
# running inside that clone under --dangerously-skip-permissions, and it
# rewrites .claude/settings.json as it accumulates permissions. The very next
# `git add -A` stages that rewrite.
#
# WHY THIS IS NOT test-nested-repo-guard.sh WITH A DIFFERENT REGEX — the single
# most important thing in this file. The gitlink guard filters
# `--diff-filter=A`, because a gitlink can only ever arrive as an ADDITION. The
# dominant shape here is the exact opposite: .claude/settings.json is ALREADY
# TRACKED, so the executor's rewrite is an M, and an A-filter misses it every
# single time — on precisely the repo the bug was found in. Copying the sibling
# guard verbatim produces something that looks right, passes review, and never
# fires. §C1 rebuilds that exact mistake and shows it publishing the config.
#
# THREE MORE THINGS THAT ARE EASY TO GET WRONG, each rebuilt in §C or pinned
# in §A rather than asserted in prose:
#
#   1. `git reset`, NEVER `git rm --cached` — sharper here than in the gitlink
#      case. On a freshly-staged gitlink `git rm --cached` at least REFUSES
#      (rc 1). On a MODIFIED TRACKED file it SUCCEEDS, rc 0, and stages a
#      DELETION: "drop the noise" quietly becomes "delete the contributor's
#      config file on their own branch". Strictly worse than the bug. (§C2)
#   2. `--no-renames` is load-bearing. With rename detection on (git's default
#      since 2.9) a move OUT of .claude/ is reported as ONE R record whose
#      listed path is the DESTINATION — the .claude source silently vanishes
#      from `--name-only`. --no-renames decomposes it into D(old) + A(new) so
#      both sides are visible. (§A9, §C3)
#   3. Deletions count. A published `D .claude/...` removes a file from the
#      contributor's branch under their name, so the guard filters on the PATH
#      alone across every change type, not on a change-type filter. (§A10)
#
# THE PATTERN IS BROADER THAN TWO OF ITS THREE SIBLINGS, DELIBERATELY. The
# deployer (pathspec `-- '.claude'`) and the witness (`:(top).claude`) both
# anchor at the worktree root, resting on an ownership split — root .claude/ is
# the agent's, a nested sub/.claude/ is somebody else's checked-in fixture and
# must survive (test-witness-salvage-denylist.sh:47-51). That premise is absent
# here: mpr runs in a clone where the ENTIRE tree is somebody else's, and root
# .claude/ is where the contributor's tracked config and the executor's scratch
# mutation land in the SAME file. Anchoring cannot separate ownership on this
# path, so it buys nothing and only narrows coverage. §A6 pins the broad
# behavior so the choice cannot be quietly reverted to :(top) by analogy.
#
# MODEL (mirrors test-nested-repo-guard.sh):
#   §A behavioral — EXTRACTS the guard from the shipped run-pr.sh and EXECUTES
#      it against real local git repos, so this test cannot drift into passing
#      while the live helper rots.
#   §B contract — both `git add -A` sites must invoke the guard after staging
#      and before their commit, and must fail closed. Written as a SCAN, not as
#      line numbers, so a third site added later cannot slip past.
#   §C defect shapes — the A-filter form, the `git rm --cached` form and the
#      rename-detecting form are rebuilt here and shown to be broken, so §A is
#      not vacuous.
#
# Static in the sense run-all.sh cares about: no gc, gh, dolt, jq or network.
# Needs `git` and a temp dir, both hermetic — every repo is created under the
# suite's own tmp root (lib/tmp.sh, never a bare `mktemp -d`: tests/
# test-tmp-hygiene.sh ratchets against new ones) and removed on exit.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

# One per-script root, cleaned once, so nothing leaks to /tmp. See lib/tmp.sh.
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq()      { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_empty()   { if [[ -z "$2" ]]; then record_pass "$1"; else record_fail "$1" "expected empty, got '$2'"; fi; }
assert_nonempty(){ if [[ -n "$2" ]]; then record_pass "$1"; else record_fail "$1" "expected non-empty"; fi; }
assert_true()    { local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "command failed: $*"; fi; }
assert_false()   { local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }
assert_contains(){ if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "'$3' not found in: $2"; fi; }

ROOT="$(mpr_test_tmpdir agent-config-guard)"

# ── extraction ────────────────────────────────────────────────────────────────
#
# run-pr.sh is a command script, not a library — pull just the helper out rather
# than sourcing (and running) the whole orchestrator. Same technique as
# test-nested-repo-guard.sh.

FN="$ROOT/guard-fn.sh"
awk '/^mpr_unstage_agent_config\(\) \{/,/^\}/' "$RUN_PR" > "$FN"
if [[ ! -s "$FN" ]]; then
    echo "  FAIL extract_helper — mpr_unstage_agent_config not found in run-pr.sh"
    exit 1
fi
record_pass "extract_helper — mpr_unstage_agent_config extracted from run-pr.sh"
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

# mkrepo_tracking_claude <abs-dir> — the beads shape: .claude/settings.json is
# already COMMITTED upstream, so the executor's rewrite of it is an M. This is
# the configuration the real bug was found in, and the one an A-filter misses.
mkrepo_tracking_claude() {
    mkrepo "$1"
    mkdir -p "$1/.claude"
    printf '{"permissions":[]}\n' > "$1/.claude/settings.json"
    echo "upstream source" > "$1/src.txt"
    git -C "$1" add -A
    git -C "$1" commit -qm "base with tracked .claude"
}

# claude_staged <repo> — staged paths under .claude/, one per line. Written
# independently of the helper's own query (awk on --name-status, not the
# helper's grep) so a bug in the helper cannot make these assertions agree
# with it.
claude_staged() {
    git -C "$1" -c core.quotePath=false diff --cached --name-status --no-renames 2>/dev/null \
      | awk -F'\t' '{ for (i = 2; i <= NF; i++) if ($i ~ /(^|\/)\.claude\//) print $i }'
}

# staged <repo> — every staged path, one per line.
staged() { git -C "$1" -c core.quotePath=false diff --cached --name-only --no-renames 2>/dev/null; }

# added_only <repo> — what the SIBLING gitlink guard's --diff-filter=A would
# see. Used to prove the A-filter is blind to the dominant shape here.
added_only() { git -C "$1" diff --cached --name-only --diff-filter=A 2>/dev/null; }

# ── §A behavioral ─────────────────────────────────────────────────────────────

echo "== A. behavior =="

# A1. The headline case: the executor rewrote the contributor's TRACKED
#     .claude/settings.json while making a real fix. The config change goes, the
#     real fix stays, and the contributor's committed config is left exactly as
#     they wrote it — present, and at its original content.
R="$ROOT/a1"; mkrepo_tracking_claude "$R"
printf '{"permissions":["Bash(rm:*)"]}\n' > "$R/.claude/settings.json"   # executor mutation
echo "the actual fix" > "$R/src.txt"                                      # real work
git -C "$R" add -A
assert_eq       "A1 precondition — the config rewrite is staged"     "$(claude_staged "$R")" ".claude/settings.json"
mpr_unstage_agent_config "$R" 2>"$ROOT/a1.err"; rc=$?
assert_eq       "A1 returns 0 when the config change was removable"  "$rc" "0"
assert_empty    "A1 no .claude path survives"                        "$(claude_staged "$R")"
assert_eq       "A1 the real fix is still staged"                    "$(staged "$R")" "src.txt"
assert_contains "A1 names what it refused, on stderr"                "$(cat "$ROOT/a1.err")" "REFUSED to stage agent config: .claude/settings.json"
git -C "$R" commit -qm "chore(review): maintainer-applied fix"
assert_eq       "A1 the commit carries the fix"                      "$(git -C "$R" show HEAD:src.txt)" "the actual fix"
assert_eq       "A1 the contributor's config is UNCHANGED in the commit" \
                "$(git -C "$R" show HEAD:.claude/settings.json)" '{"permissions":[]}'
assert_true     "A1 and still exists — it was not deleted (see §C2)" \
                git -C "$R" cat-file -e "HEAD:.claude/settings.json"

# A2. THE CENTRAL ASSERTION. Same fixture, held against the sibling guard's
#     filter: --diff-filter=A sees NOTHING here, so a copy of the gitlink guard
#     would sail straight past. This is why the two guards cannot share a query.
R="$ROOT/a2"; mkrepo_tracking_claude "$R"
printf '{"permissions":["Bash(rm:*)"]}\n' > "$R/.claude/settings.json"
git -C "$R" add -A
assert_empty    "A2 --diff-filter=A is BLIND to the tracked-config rewrite" "$(added_only "$R")"
assert_nonempty "A2 but the change really is staged (not vacuous)"          "$(claude_staged "$R")"
mpr_unstage_agent_config "$R" 2>/dev/null
assert_empty    "A2 this guard catches it anyway"                           "$(claude_staged "$R")"

# A3. The other shape: .claude/ is NOT tracked upstream and the executor creates
#     it. That IS an A. Both shapes must be caught by one guard.
R="$ROOT/a3"; mkrepo "$R"; echo "the actual fix" > "$R/src.txt"
mkdir -p "$R/.claude"; printf '{"permissions":["Bash(rm:*)"]}\n' > "$R/.claude/settings.json"
git -C "$R" add -A
assert_eq       "A3 precondition — a new config file is staged as an A"  "$(added_only "$R" | grep '\.claude' || true)" ".claude/settings.json"
mpr_unstage_agent_config "$R" 2>/dev/null; rc=$?
assert_eq       "A3 returns 0"                                           "$rc" "0"
assert_empty    "A3 the untracked-config shape is caught too"            "$(claude_staged "$R")"
assert_eq       "A3 the real fix survives"                               "$(staged "$R")" "src.txt"
assert_true     "A3 the file is left on disk, merely unstaged"           test -f "$R/.claude/settings.json"

# A4. Config was the ONLY thing staged. Nothing must survive, so the caller's
#     `git diff --cached --quiet` takes its no-op path and makes NO commit. A
#     fix that does nothing beats a commit that publishes our config.
R="$ROOT/a4"; mkrepo_tracking_claude "$R"
printf '{"permissions":["Bash(rm:*)"]}\n' > "$R/.claude/settings.json"
git -C "$R" add -A
mpr_unstage_agent_config "$R" 2>/dev/null; rc=$?
assert_eq       "A4 returns 0"                                       "$rc" "0"
assert_true     "A4 index is empty, so the caller commits nothing"   git -C "$R" diff --cached --quiet

# A5. No config in play: the guard is a no-op and must not disturb the index or
#     say anything.
R="$ROOT/a5"; mkrepo "$R"; echo fix > "$R/src.txt"; mkdir -p "$R/d"; echo x > "$R/d/f.txt"
git -C "$R" add -A
mpr_unstage_agent_config "$R" 2>"$ROOT/a5.err"; rc=$?
assert_eq       "A5 returns 0 on a clean index"                      "$rc" "0"
assert_eq       "A5 leaves every staged path alone"                  "$(staged "$R" | tr '\n' ' ')" "d/f.txt src.txt "
assert_empty    "A5 stays quiet when there is nothing to refuse"     "$(cat "$ROOT/a5.err")"

# A6. NESTED config is refused too — the deliberate divergence from the witness
#     and deployer guards, pinned so it cannot be "unified" back to :(top) by
#     analogy. See the header: mpr has no root-is-mine ownership split to rest
#     that anchoring on.
R="$ROOT/a6"; mkrepo "$R"; echo fix > "$R/src.txt"
mkdir -p "$R/packages/app/.claude"; echo '{}' > "$R/packages/app/.claude/settings.json"
git -C "$R" add -A
mpr_unstage_agent_config "$R" 2>/dev/null; rc=$?
assert_eq       "A6 returns 0"                                       "$rc" "0"
assert_empty    "A6 a NESTED .claude/ is refused (broader than :(top))" "$(claude_staged "$R")"
assert_eq       "A6 the real fix survives"                           "$(staged "$R")" "src.txt"

# A7. PRECISION. Directory form only, and the dot is literal. None of these is
#     agent config and refusing any of them would silently drop a contributor's
#     real file. A sloppy `grep claude` fails this.
R="$ROOT/a7"; mkrepo "$R"
echo x > "$R/.claude"                       # a FILE named .claude, not a dir
echo x > "$R/.claudeignore"                 # shares the prefix
mkdir -p "$R/docs"; echo x > "$R/docs/claude.md"
mkdir -p "$R/my.claude"; echo x > "$R/my.claude/f.txt"   # no boundary before .claude
git -C "$R" add -A
before="$(staged "$R" | sort | tr '\n' ' ')"
mpr_unstage_agent_config "$R" 2>"$ROOT/a7.err"; rc=$?
assert_eq       "A7 returns 0"                                       "$rc" "0"
assert_eq       "A7 refuses none of the look-alikes"                 "$(staged "$R" | sort | tr '\n' ' ')" "$before"
assert_empty    "A7 and says nothing about them"                     "$(cat "$ROOT/a7.err")"

# A8. Deletion of a tracked config file is caught. `D .claude/settings.json`
#     published under the contributor's name REMOVES their file from their own
#     branch, so change-type must not be filtered on.
R="$ROOT/a8"; mkrepo_tracking_claude "$R"
git -C "$R" rm -q .claude/settings.json
assert_eq       "A8 precondition — the deletion is staged"           "$(claude_staged "$R")" ".claude/settings.json"
mpr_unstage_agent_config "$R" 2>/dev/null; rc=$?
assert_eq       "A8 returns 0"                                       "$rc" "0"
assert_empty    "A8 a staged DELETION is refused too"                "$(claude_staged "$R")"
# The index is empty once the deletion is refused, so this commit correctly
# declines — quieted rather than asserted, since A4 already pins that behavior.
git -C "$R" commit -qm fix >/dev/null 2>&1 || true
assert_true     "A8 the contributor's config survives in HEAD"       git -C "$R" cat-file -e "HEAD:.claude/settings.json"

# A9. RENAME OUT of .claude/ — the reason --no-renames is in the query. With
#     rename detection the source path is invisible (proved in §C3); here the
#     guard must still refuse it. The outcome is deliberately conservative: the
#     .claude side is restored, the destination is left staged, so the branch
#     ends up with a copy rather than a move — nothing under .claude/ changes,
#     which is the whole invariant.
R="$ROOT/a9"; mkrepo "$R"; mkdir -p "$R/.claude"
head -c 3000 /dev/urandom | base64 > "$R/.claude/settings.json"   # big+unique: rename detection will fire
git -C "$R" add -A; git -C "$R" commit -qm base
mkdir -p "$R/moved"; git -C "$R" mv .claude/settings.json moved/settings.json
mpr_unstage_agent_config "$R" 2>"$ROOT/a9.err"; rc=$?
assert_eq       "A9 returns 0"                                       "$rc" "0"
assert_empty    "A9 the .claude source side is refused"              "$(claude_staged "$R")"
assert_contains "A9 names the .claude source path on stderr"         "$(cat "$ROOT/a9.err")" ".claude/settings.json"
git -C "$R" commit -qm fix
assert_true     "A9 the contributor's config still exists in HEAD"   git -C "$R" cat-file -e "HEAD:.claude/settings.json"

# A10. Multiple config paths in one pass — all of them go, not just the first.
R="$ROOT/a10"; mkrepo "$R"; echo fix > "$R/src.txt"
mkdir -p "$R/.claude/skills/x"
echo a > "$R/.claude/settings.json"; echo b > "$R/.claude/skills/x/SKILL.md"; echo c > "$R/.claude/hooks.sh"
git -C "$R" add -A
mpr_unstage_agent_config "$R" 2>/dev/null; rc=$?
assert_eq       "A10 returns 0"                                      "$rc" "0"
assert_empty    "A10 every .claude path is refused"                  "$(claude_staged "$R")"
assert_eq       "A10 the real fix survives"                          "$(staged "$R")" "src.txt"

# A11. Paths with spaces and non-ASCII — the query is --name-only, so a path is
#      handed back to `git reset` verbatim; core.quotePath=false is what keeps
#      that argument matching what git actually indexed.
R="$ROOT/a11"; mkrepo "$R"; echo fix > "$R/src.txt"
mkdir -p "$R/my project/.claude" "$R/nästä/.claude"
echo x > "$R/my project/.claude/settings.json"; echo y > "$R/nästä/.claude/settings.json"
git -C "$R" add -A
mpr_unstage_agent_config "$R" 2>/dev/null; rc=$?
assert_eq       "A11 returns 0"                                      "$rc" "0"
assert_empty    "A11 unstages spaced and non-ASCII config paths"     "$(claude_staged "$R")"
assert_eq       "A11 the real fix survives"                          "$(staged "$R")" "src.txt"

# A12. The site-1 calling shape: no argument, cwd IS the clone.
R="$ROOT/a12"; mkrepo_tracking_claude "$R"
printf '{"permissions":["x"]}\n' > "$R/.claude/settings.json"
git -C "$R" add -A
( cd "$R" && mpr_unstage_agent_config ) 2>/dev/null; rc=$?
assert_eq       "A12 returns 0 when called with no argument"         "$rc" "0"
assert_empty    "A12 defaults to the current directory"              "$(claude_staged "$R")"

# A13. IDEMPOTENT across re-entry. gsl_run_executor loops: each pass re-runs
#      `git add -A`, which re-stages the same still-dirty config file. The guard
#      must drop it every time, not just the first.
R="$ROOT/a13"; mkrepo_tracking_claude "$R"
printf '{"permissions":["x"]}\n' > "$R/.claude/settings.json"
for i in 1 2 3; do
    git -C "$R" add -A
    mpr_unstage_agent_config "$R" 2>/dev/null || record_fail "A13 pass $i" "guard returned nonzero"
done
assert_empty    "A13 still refused after three loop passes"          "$(claude_staged "$R")"
assert_true     "A13 index still empty, so the loop commits nothing" git -C "$R" diff --cached --quiet

# A14. FAIL CLOSED. If a config path survives the reset pass the helper must
#      return nonzero so the caller refuses to commit, rather than assuming the
#      reset worked. Forced by neutering `git reset` for the duration — a path
#      shape the loop cannot round-trip (a newline in a directory name) would
#      have the same effect in the wild.
R="$ROOT/a14"; mkrepo_tracking_claude "$R"
printf '{"permissions":["x"]}\n' > "$R/.claude/settings.json"
echo fix > "$R/src.txt"
git -C "$R" add -A
git() { local a; for a in "$@"; do [[ "$a" == "reset" ]] && return 0; done; command git "$@"; }
mpr_unstage_agent_config "$R" 2>"$ROOT/a14.err"; rc=$?
unset -f git
assert_eq       "A14 returns 1 when a config path survives the reset" "$rc" "1"
assert_contains "A14 says why it is refusing"                         "$(cat "$ROOT/a14.err")" "refusing to commit"
assert_nonempty "A14 the config really did survive (not vacuous)"     "$(claude_staged "$R")"

# ── §B contract: the live call sites ──────────────────────────────────────────
#
# The helper is only worth anything if both `git add -A` sites actually call it,
# before their commit, and treat a nonzero return as a refusal.

echo "== B. live call sites =="

assert_true  "B1 run-pr.sh defines mpr_unstage_agent_config" \
    grep -q '^mpr_unstage_agent_config() {' "$RUN_PR"

assert_true  "B2 the helper unstages with 'git reset'" \
    bash -c "grep -q 'reset -q --' '$FN'"

assert_false "B3 the helper does NOT use 'git rm --cached' (see §C2)" \
    bash -c "grep -q 'rm --cached' '$FN'"

assert_true  "B4 the helper passes --no-renames (see §A9, §C3)" \
    bash -c "grep -q -- '--no-renames' '$FN'"

# B5. The copy-paste regression this whole class invites: adopting the sibling
#     gitlink guard's --diff-filter=A, which is blind to the dominant shape here
#     (§A2, §C1).
assert_false "B5 the helper does NOT filter on --diff-filter=A" \
    bash -c "grep -q -- '--diff-filter=A' '$FN'"

# B6. EVERY `git add -A` in run-pr.sh must be followed by this guard, within a
#     few CODE lines, and before any commit. Written as a scan rather than two
#     hardcoded line numbers so a THIRD site added later cannot slip past —
#     which is the acceptance criterion for gm-hio4x2 and the same shape
#     test-nested-repo-guard.sh:B4 uses for the gitlink guard.
#
#     Comment lines are skipped both as candidates and in the distance count:
#     the helper's own prose quotes `git add -A` repeatedly while explaining it,
#     and both call sites carry a multi-line rationale between the stage and the
#     guards. Counting raw lines would make this test fail on a comment edit.
unguarded="$(awk '
    function is_comment(l) { sub(/^[[:space:]]+/, "", l); return substr(l, 1, 1) == "#" }
    is_comment($0) { next }
    /git add -A/ { site = NR; want = 1; n = 0; next }
    want {
        n++
        if ($0 ~ /mpr_unstage_agent_config/) { want = 0; next }
        if ($0 ~ /git commit/) { print "line " site ": commit reached before the agent-config guard"; want = 0; next }
        if (n > 6) { print "line " site ": no agent-config guard within 6 code lines"; want = 0 }
    }
' "$RUN_PR")"
assert_empty "B6 every 'git add -A' site is guarded before its commit" "$unguarded"

# B7. The scan must actually find the sites — a regex that matches nothing would
#     make B6 vacuously true, which is the failure mode a scan-based assertion
#     is most prone to.
site_count="$(awk '
    function is_comment(l) { sub(/^[[:space:]]+/, "", l); return substr(l, 1, 1) == "#" }
    is_comment($0) { next }
    /git add -A/ { n++ }
    END { print n + 0 }
' "$RUN_PR")"
if (( site_count >= 2 )); then
    record_pass "B7 scan-not-vacuous ($site_count broad-stage sites found)"
else
    record_fail "B7 scan-not-vacuous" \
        "only $site_count 'git add -A' sites found in run-pr.sh — expected at least 2 (run_fix_executor Path B, gsl_run_once). The scan regex is probably broken; fix it before trusting B6."
fi

# B8. Both sites fail closed rather than logging and carrying on.
# gm-x6r19t: run_fix_executor's original body (Path A/B, this guard included)
# was renamed to mpr_fx_run_once when run_fix_executor became a thin retry
# wrapper around it -- extract from the new home, not the wrapper.
assert_true "B8a run_fix_executor Path B exits 6 (commit_failed) on refusal" \
    bash -c "awk '/^mpr_fx_run_once\(\) \{/,/^\}/' '$RUN_PR' | grep -q 'mpr_unstage_agent_config || exit 6'"

# gm-o1h8jv: gsl_run_executor's original body (this guard included) was
# renamed to gsl_run_once when gsl_run_executor became a thin retry wrapper
# around it (mirroring gm-x6r19t above) -- extract from the new home, not
# the wrapper.
assert_true "B8b gsl_run_once returns 1 on refusal" \
    bash -c "awk '/^gsl_run_once\(\) \{/,/^\}/' '$RUN_PR' | grep -q 'mpr_unstage_agent_config \"\\\$GSL_CLONE\" || return 1'"

# B9. The guard runs BEFORE the emptiness check at site 1: if the config was the
#     only staged change, the correct outcome is the no-op path, not a commit
#     (§A4).
order="$(awk '/^mpr_fx_run_once\(\) \{/,/^\}/' "$RUN_PR" \
          | grep -n 'mpr_unstage_agent_config\|git diff --cached --quiet' | head -1)"
assert_contains "B9 site 1 guards before it checks for an empty index" "$order" "mpr_unstage_agent_config"

# B10. NO OVERRIDE, deliberately — unlike pre-pr-check.sh's --allow-claude-config.
#      That flag exists because a human may legitimately be contributing TO the
#      tracked .claude/ files and is present to say so. Here nobody is: mpr
#      writes under the contributor's identity onto their public branch, so
#      there is no one present to consent. Pinned so an override cannot be added
#      without changing this test and re-reading that argument.
assert_false "B10 the helper has no override/allow escape hatch" \
    bash -c "grep -qiE 'allow[_-]claude|ALLOW_CLAUDE|--force|override' '$FN'"

# B11. THE SITE B6's SCAN CANNOT SEE, and it was found by closing this bead
#      (gm-qie636). B6 anchors on `git add -A`, which makes it structurally
#      blind to run_fix_executor's Path A: there the MODEL commits during its
#      own run — fix-executor-prompt.txt tells it to — and the orchestrator only
#      notices HEAD moved and force-pushes. Nothing is ever staged, so this
#      helper is never called and B6 keeps passing while the leak ships. The
#      third site is not a third `git add -A`; it is a path with no staging step
#      at all, which is precisely why a scan keyed to staging missed it.
#
#      Same premise as §A's, and the same blast radius: a Claude Code process
#      under --dangerously-skip-permissions in a clone that tracks .claude/
#      upstream, committing its own scratch config under the contributor's name.
#      Behavior lives in tests/test-model-commit-guard.sh; asserted here so this
#      file's claim to cover the .claude class stays honest.
assert_true "B11a Path A is content-guarded before its push" \
    bash -c "awk '/^mpr_fx_run_once\(\) \{/,/^\}/' '$RUN_PR' | grep -q 'mpr_model_range_denylisted'"
assert_true "B11b and its rewrite delegates to THIS helper, fail-closed" \
    bash -c "awk '/^mpr_filter_model_commits\(\) \{/,/^\}/' '$RUN_PR' | grep -qE 'mpr_unstage_agent_config [^|]*\|\| return 1'"

# ── §C defect shapes ──────────────────────────────────────────────────────────
#
# Rebuild the wrong implementations and prove they are wrong, so §A cannot
# quietly become vacuous and none of these can return in review.

echo "== C. defect shapes (must fail) =="

# C1. THE ONE THIS CLASS INVITES: copy the sibling gitlink guard, keeping its
#     --diff-filter=A. Against a tracked config file it matches nothing, unstages
#     nothing, and the config is published.
R="$ROOT/c1"; mkrepo_tracking_claude "$R"
printf '{"permissions":["Bash(rm:*)"]}\n' > "$R/.claude/settings.json"
echo fix > "$R/src.txt"
git -C "$R" add -A
# the A-filtered variant, verbatim in shape
c1_hits="$(git -C "$R" diff --cached --name-only --diff-filter=A 2>/dev/null | grep -E '(^|/)\.claude/' || true)"
assert_empty    "C1 the A-filtered variant finds nothing to unstage" "$c1_hits"
git -C "$R" commit -qm "chore(review): maintainer-applied fix"
assert_eq       "C1 so it publishes the executor's config"           \
                "$(git -C "$R" show HEAD:.claude/settings.json)" '{"permissions":["Bash(rm:*)"]}'

# C2. The plausible-looking fix: `git rm --cached` instead of `git reset`. On a
#     MODIFIED TRACKED file it does not refuse — it succeeds and stages a
#     DELETION, so the "fix" removes the contributor's config from their own
#     branch, under their name.
R="$ROOT/c2"; mkrepo_tracking_claude "$R"
printf '{"permissions":["Bash(rm:*)"]}\n' > "$R/.claude/settings.json"
echo fix > "$R/src.txt"
git -C "$R" add -A
git -C "$R" rm --cached -- .claude/settings.json >/dev/null 2>&1; rm_rc=$?
assert_eq       "C2 'git rm --cached' SUCCEEDS on a modified tracked file" "$rm_rc" "0"
assert_eq       "C2 and stages a DELETION rather than dropping the edit"   \
                "$(git -C "$R" diff --cached --name-status --no-renames | awk '$2 ~ /\.claude/ { print $1 }')" "D"
git -C "$R" commit -qm "chore(review): maintainer-applied fix"
# cat-file -e reports absence on stderr as well as by exit status; only the
# status is being asserted, so the message is noise.
assert_false    "C2 so that variant deletes the contributor's config"      \
                bash -c "git -C '$R' cat-file -e 'HEAD:.claude/settings.json' 2>/dev/null"

# C3. Dropping --no-renames. A move OUT of .claude/ becomes one R record whose
#     --name-only output is the DESTINATION only, so the .claude source is
#     invisible to a path filter and rides out in the commit.
R="$ROOT/c3"; mkrepo "$R"; mkdir -p "$R/.claude"
head -c 3000 /dev/urandom | base64 > "$R/.claude/settings.json"
git -C "$R" add -A; git -C "$R" commit -qm base
mkdir -p "$R/moved"; git -C "$R" mv .claude/settings.json moved/settings.json
with_renames="$(git -C "$R" diff --cached --name-only 2>/dev/null | grep -E '(^|/)\.claude/' || true)"
without="$(git -C "$R" diff --cached --name-only --no-renames 2>/dev/null | grep -E '(^|/)\.claude/' || true)"
assert_empty    "C3 with rename detection the .claude source is INVISIBLE" "$with_renames"
assert_eq       "C3 --no-renames exposes it"                               "$without" ".claude/settings.json"

# ── summary ───────────────────────────────────────────────────────────────────

echo
echo "  passed: $pass   failed: $fail"
(( fail == 0 )) || exit 1
