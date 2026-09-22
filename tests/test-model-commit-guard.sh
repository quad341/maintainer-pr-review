#!/usr/bin/env bash
#
# test-model-commit-guard.sh — gm-qie636: what the fix-executor MODEL commits by
# itself is content-guarded before it is force-pushed to a contributor's PR.
#
# INVARIANT: no commit reaching the contributor's branch via run_fix_executor's
# Path A touches a `.claude/**` path or adds a bare gitlink — and the
# contributor's own fix survives the filtering rather than being thrown away.
#
# WHY PATH A IS A SEPARATE BUG FROM ITS TWO SIBLINGS, which is the thing to
# understand before reading anything below. gm-g218c (gitlinks) and gm-hio4x2
# (.claude) both guard the INDEX: they run after the orchestrator's own
# `git add -A`, on content the orchestrator is about to commit. Path A never
# stages anything. The model commits during its own run — fix-executor-prompt.txt
# instructs it to — and the orchestrator only observes that HEAD moved and
# force-pushes. At that moment there is nothing staged for an index guard to
# look at, so both existing guards are structurally blind to it and both of
# their test files pass while the leak ships. Before this bead no test in the
# pack referenced Path A at all.
#
# The premise is otherwise identical to gm-hio4x2's, and just as reachable: a
# Claude Code process under --dangerously-skip-permissions, inside a clone of a
# repo that tracks .claude/ upstream (beads ships 8 such files on origin/main),
# with GIT_AUTHOR_* pinned to the CONTRIBUTOR and a force-push to their public
# branch at the end. What goes out is the agent's scratch config under the name
# of a person who never wrote it.
#
# MODEL (mirrors test-agent-config-guard.sh and test-nested-repo-guard.sh):
#   §A behavioral — EXTRACTS both helpers from the shipped run-pr.sh and
#      EXECUTES them against real local git repos with real remotes, so this
#      test cannot drift into passing while the live helpers rot.
#   §B contract — Path A must scan, must fail closed, and must re-verify. Written
#      as scans over the shipped text rather than line numbers.
#   §C defect shapes — the three implementations this problem invites are
#      rebuilt here and shown to be broken, so §A is not vacuous.
#
# THE DEFECT SHAPES ARE THE POINT OF THIS FILE. Each one is what you get by
# writing the obvious thing:
#   C1 endpoint diff (`git diff <pre> <post>`) instead of a commit-range scan —
#      clean for a model that adds .claude/ and removes it again, while the
#      push publishes both commits and the first one carries the config.
#   C2 a range scan WITHOUT `--not --remotes=origin` — trips on upstream's own
#      legitimate .claude commits when the model merges fresh upstream, and the
#      remediation then publishes a REVERSAL of somebody else's config change
#      under the contributor's name. Strictly worse than the bug.
#   C3 letting rename detection stay on — a move out of .claude/ is reported as
#      one R record naming only the DESTINATION, so the .claude source vanishes.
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

ROOT="$(mpr_test_tmpdir model-commit-guard)"

# ── extraction ────────────────────────────────────────────────────────────────
#
# run-pr.sh is a command script, not a library — pull just the helpers out rather
# than sourcing (and running) the whole orchestrator. Same technique as the two
# sibling guard tests. mpr_filter_model_commits DELEGATES to the two index
# guards rather than restating their predicates, so they are extracted too: if
# that delegation is what is under test (§B7), the test has to run the real
# ones.

FN="$ROOT/guard-fns.sh"
{
    awk '/^mpr_unstage_nested_repos\(\) \{/,/^\}/'    "$RUN_PR"
    awk '/^mpr_unstage_agent_config\(\) \{/,/^\}/'    "$RUN_PR"
    awk '/^mpr_model_range_denylisted\(\) \{/,/^\}/'  "$RUN_PR"
    awk '/^mpr_filter_model_commits\(\) \{/,/^\}/'    "$RUN_PR"
} > "$FN"
for want in mpr_unstage_nested_repos mpr_unstage_agent_config \
            mpr_model_range_denylisted mpr_filter_model_commits; do
    if ! grep -q "^${want}() {" "$FN"; then
        echo "  FAIL extract_helpers — $want not found in run-pr.sh"
        exit 1
    fi
done
record_pass "extract_helpers — all four helpers extracted from run-pr.sh"
# shellcheck source=/dev/null
. "$FN"

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@e GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@e

# ── fixtures ──────────────────────────────────────────────────────────────────

# mkclone <dir> — the real Path A shape: a bare origin, and a working clone with
# REMOTE-TRACKING REFS. The refs are not decoration — `--not --remotes=origin`
# is what separates the model's commits from upstream's, and a fixture without
# them cannot exercise that at all (§A6, §C2).
#
# Upstream tracks .claude/settings.json, which is the beads shape and the
# configuration the original bug was found in.
mkclone() {
    local base="$1"
    git init -q --bare "$base/origin.git"
    git init -q "$base/seed"
    git -C "$base/seed" config user.email t@example.invalid
    git -C "$base/seed" config user.name  t
    git -C "$base/seed" commit -q --allow-empty -m base
    mkdir -p "$base/seed/.claude"
    printf '{"permissions":[]}\n' > "$base/seed/.claude/settings.json"
    echo "upstream source" > "$base/seed/src.txt"
    git -C "$base/seed" add -A
    git -C "$base/seed" commit -qm "base with tracked .claude"
    git -C "$base/seed" push -q "$base/origin.git" HEAD:refs/heads/main
    git -C "$base/origin.git" symbolic-ref HEAD refs/heads/main
    git clone -q "$base/origin.git" "$base/work"
    git -C "$base/work" config user.email t@example.invalid
    git -C "$base/work" config user.name  t
}

# advance_upstream <base> <content> — a LEGITIMATE upstream change to the very
# file the guard denylists, published to origin and fetched into the clone.
advance_upstream() {
    local base="$1" content="$2"
    printf '%s\n' "$content" > "$base/seed/.claude/settings.json"
    git -C "$base/seed" add -A
    git -C "$base/seed" commit -qm "upstream changes its own .claude config"
    git -C "$base/seed" push -q "$base/origin.git" HEAD:refs/heads/main
    git -C "$base/work" fetch -q origin
}

# tracked_at <repo> <rev> <path> — file content at a revision, or the empty
# string when absent. Used to prove the contributor's config is RESTORED rather
# than deleted.
tracked_at() { git -C "$1" show "$2:$3" 2>/dev/null || true; }

# commits_since <repo> <rev> — how many commits the branch gained.
commits_since() { git -C "$1" rev-list --count "$2..HEAD" 2>/dev/null; }

# ── §A behavioral ─────────────────────────────────────────────────────────────

echo "== A. behavior =="

# A1. THE HEADLINE CASE. The model made a real fix and, in the same commit,
#     rewrote the contributor's TRACKED .claude/settings.json as it accumulated
#     permissions. The config change must not be published; the fix must be.
B="$ROOT/a1"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
printf '{"permissions":["Bash(rm:*)"]}\n' > "$W/.claude/settings.json"   # executor scratch
echo "the actual fix" > "$W/src.txt"                                     # real work
git -C "$W" add -A && git -C "$W" commit -qm "fix: the real change"
POST="$(git -C "$W" rev-parse HEAD)"

assert_eq "A1 detector names the config path" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$POST")" ".claude/settings.json"

mpr_filter_model_commits "$W" "$PRE" "$POST" >/dev/null 2>&1; rc=$?
assert_eq "A1 filter returns 0 when a real fix survives"  "$rc" "0"
assert_empty "A1 nothing denylisted survives the rewrite" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)")"
assert_eq "A1 the real fix IS published"  "$(tracked_at "$W" HEAD src.txt)" "the actual fix"
# The sharpest assertion in the file: the contributor's config is left exactly
# as THEY committed it — present, at their content. A remediation built on
# `git rm --cached` would leave this empty, publishing a DELETION of their file.
assert_eq "A1 contributor's tracked config is RESTORED, not deleted" \
    "$(tracked_at "$W" HEAD .claude/settings.json)" '{"permissions":[]}'
assert_eq "A1 the model's commits collapse to exactly one"  "$(commits_since "$W" "$PRE")" "1"

# A2. A nested clone the model made to reproduce a bug, committed as a bare
#     gitlink — an object no clone can ever obtain, published under the
#     contributor's name.
B="$ROOT/a2"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
echo "the actual fix" > "$W/src.txt"
git -C "$W" init -q "$W/vendor/repro"
git -C "$W/vendor/repro" commit -q --allow-empty -m nested
git -C "$W" add -A 2>/dev/null
git -C "$W" commit -qm "fix: with a repro clone left behind"
POST="$(git -C "$W" rev-parse HEAD)"

assert_eq "A2 detector names the gitlink"  "$(mpr_model_range_denylisted "$W" "$PRE" "$POST")" "vendor/repro"
mpr_filter_model_commits "$W" "$PRE" "$POST" >/dev/null 2>&1; rc=$?
assert_eq    "A2 filter returns 0"  "$rc" "0"
assert_empty "A2 no gitlink survives" "$(mpr_model_range_denylisted "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)")"
assert_eq    "A2 the real fix IS published" "$(tracked_at "$W" HEAD src.txt)" "the actual fix"
# Index-only commit: the nested repo is still sitting in the working tree, and
# must not be re-added by the rewrite.
assert_true  "A2 the nested repo is still in the working tree" test -d "$W/vendor/repro"
assert_empty "A2 but it is not in the published tree" \
    "$(git -C "$W" ls-tree -r --name-only HEAD | grep '^vendor/' || true)"

# A3. THE CASE AN ENDPOINT DIFF CANNOT SEE, and the reason this is a range scan.
#     The model adds .claude/skills/x.md in one commit and removes it in the
#     next. `git diff <pre> <post>` is clean — but the force-push publishes BOTH
#     commits, and the first one carries the file. Rebuilt as a defect in §C1.
B="$ROOT/a3"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
mkdir -p "$W/.claude/skills"; echo "scratch skill" > "$W/.claude/skills/x.md"
echo "the actual fix" > "$W/src.txt"
git -C "$W" add -A && git -C "$W" commit -qm "fix, plus scratch skill"
git -C "$W" rm -q "$W/.claude/skills/x.md" && git -C "$W" commit -qm "tidy up"
POST="$(git -C "$W" rev-parse HEAD)"

assert_empty "A3 precondition — the ENDPOINT diff really is clean" \
    "$(git -C "$W" diff --raw --no-renames "$PRE" "$POST" | cut -f2- | grep '\.claude/' || true)"
assert_contains "A3 the range scan still catches it" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$POST")" ".claude/skills/x.md"

# A4. The model committed ONLY its scratch config — no fix at all. There is
#     nothing left to publish, so the filter reports 3 and the caller takes the
#     no-changes path rather than force-pushing the branch back onto itself.
B="$ROOT/a4"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
printf '{"permissions":["Bash(rm:*)"]}\n' > "$W/.claude/settings.json"
git -C "$W" add -A && git -C "$W" commit -qm "chore: settings"
mpr_filter_model_commits "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)" >/dev/null 2>&1; rc=$?
assert_eq "A4 filter returns 3 when nothing publishable survives" "$rc" "3"
assert_eq "A4 and it leaves the branch back at the pre-model tip" \
    "$(git -C "$W" rev-parse HEAD)" "$PRE"

# A5. NO FALSE POSITIVE ON THE NORMAL CASE. An ordinary model commit must leave
#     the detector empty, because that is what keeps the clean path — the
#     overwhelming majority of runs — byte-identical to its pre-guard behavior.
B="$ROOT/a5"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
echo "the actual fix" > "$W/src.txt"
mkdir -p "$W/docs"; echo "notes" > "$W/docs/notes.md"
git -C "$W" add -A && git -C "$W" commit -qm "fix: ordinary work"
assert_empty "A5 an ordinary model commit trips nothing" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)")"

# A6. THE FALSE POSITIVE THAT WOULD BE WORSE THAN THE BUG. The model fetched and
#     merged fresh upstream, and upstream had legitimately changed its own
#     .claude/settings.json. Those commits are inside <pre>..<post> — but they
#     are UPSTREAM's, not the model's. Reporting them would make the remediation
#     restore the path to its pre-model content, i.e. publish a REVERSAL of
#     somebody else's config change under the contributor's name.
#     `--not --remotes=origin` is what prevents it; §C2 rebuilds the version
#     without it and shows the reversal happening.
B="$ROOT/a6"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
advance_upstream "$B" '{"upstream":"legitimate change"}'
echo "the actual fix" > "$W/src.txt"
git -C "$W" add -A && git -C "$W" commit -qm "fix: ordinary work"
git -C "$W" merge -q --no-edit origin/main >/dev/null 2>&1
POST="$(git -C "$W" rev-parse HEAD)"
assert_contains "A6 precondition — upstream's .claude commit IS in the range" \
    "$(git -C "$W" log --format='' --raw --no-renames "$PRE..$POST" | cut -f2-)" ".claude/settings.json"
assert_empty "A6 the detector does NOT claim upstream's legitimate change" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$POST")"

# A7. Contributor authorship survives the rewrite. run_fix_executor pins
#     GIT_AUTHOR_*/GIT_COMMITTER_* to the contributor before the model runs
#     (gm-b2hf31 rule 4); the rewritten commit inherits that environment, so the
#     collapsed commit must still be theirs and must NOT become the maintainer's.
B="$ROOT/a7"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
printf '{"permissions":["Bash(rm:*)"]}\n' > "$W/.claude/settings.json"
echo "the actual fix" > "$W/src.txt"
(
    export GIT_AUTHOR_NAME="Contributor" GIT_AUTHOR_EMAIL="contrib@example.invalid"
    export GIT_COMMITTER_NAME="Contributor" GIT_COMMITTER_EMAIL="contrib@example.invalid"
    git -C "$W" add -A && git -C "$W" commit -qm "fix: contributor work"
    mpr_filter_model_commits "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)" >/dev/null 2>&1
)
assert_eq "A7 author survives the rewrite" \
    "$(git -C "$W" log -1 --format='%an <%ae>')" "Contributor <contrib@example.invalid>"
assert_eq "A7 committer survives the rewrite" \
    "$(git -C "$W" log -1 --format='%cn <%ce>')" "Contributor <contrib@example.invalid>"

# A8. The model's own commit message is preserved through the collapse, so the
#     contributor's branch still reads as intended work rather than as a
#     machine artifact.
B="$ROOT/a8"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
echo one > "$W/src.txt";  git -C "$W" add -A && git -C "$W" commit -qm "fix: first half"
printf '{"permissions":["x"]}\n' > "$W/.claude/settings.json"
echo two > "$W/other.txt"; git -C "$W" add -A && git -C "$W" commit -qm "fix: second half, the real subject"
mpr_filter_model_commits "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)" >/dev/null 2>&1
assert_eq "A8 three model commits collapse to one" "$(commits_since "$W" "$PRE")" "1"
assert_eq "A8 the model's own subject is kept" \
    "$(git -C "$W" log -1 --format=%s)" "fix: second half, the real subject"
assert_eq "A8 both halves of the fix are published (a)" "$(tracked_at "$W" HEAD src.txt)"   "one"
assert_eq "A8 both halves of the fix are published (b)" "$(tracked_at "$W" HEAD other.txt)" "two"

# A9. An empty / whitespace-only model commit message must not lose the fix:
#     git would refuse the commit and the rewrite would fail closed over a
#     formatting accident.
B="$ROOT/a9"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
printf '{"permissions":["x"]}\n' > "$W/.claude/settings.json"
echo "the actual fix" > "$W/src.txt"
git -C "$W" add -A && git -C "$W" commit -q --allow-empty-message -m "" 2>/dev/null
mpr_filter_model_commits "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)" >/dev/null 2>&1; rc=$?
assert_eq "A9 an empty model message still commits the fix" "$rc" "0"
assert_eq "A9 and falls back to a templated subject" \
    "$(git -C "$W" log -1 --format=%s)" "chore(review): maintainer-applied fix"

# A10. --no-renames is load-bearing here exactly as it is in the index guard: a
#      move OUT of .claude/ is one R record naming only the destination, and the
#      .claude source disappears from the listing. Rebuilt as a defect in §C3.
B="$ROOT/a10"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
mkdir -p "$W/.claude"; printf 'aaaaaaaa\nbbbbbbbb\ncccccccc\ndddddddd\n' > "$W/.claude/secret.md"
git -C "$W" add -A && git -C "$W" commit -qm "pre-existing agent file"
PRE="$(git -C "$W" rev-parse HEAD)"
git -C "$W" mv .claude/secret.md leaked.md
git -C "$W" commit -qm "move it out"
#      assert_eq, not assert_contains: the point is that the SOURCE is reported
#      as one clean path. A rename-detecting form also "contains" it, welded to
#      the destination by a tab (§C3), and a contains-assertion would pass on
#      that mangled output.
assert_eq "A10 a move out of .claude/ is reported as one clean path" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)")" ".claude/secret.md"

# A11. Directory form only — a plain `.claude` FILE is not agent config, matching
#      the index guard's documented behavior. Pinned so the two cannot drift.
B="$ROOT/a11"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
# The fixture tracks a .claude DIRECTORY upstream, so clear it first — this case
# is specifically about a plain FILE of that name.
git -C "$W" rm -rq .claude && git -C "$W" commit -qm "drop the config dir"
PRE="$(git -C "$W" rev-parse HEAD)"
echo "not agent config" > "$W/.claude"
git -C "$W" add -A && git -C "$W" commit -qm "a file named .claude"
assert_empty "A11 a plain '.claude' FILE is not matched" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)")"

# A12. A nested .claude/ anywhere in the tree is matched, not just the root one.
#      This is where the class's four guards deliberately DISAGREE: the deployer
#      and witness guards anchor at the root because there a nested sub/.claude/
#      is somebody else's checked-in fixture. That ownership split does not
#      exist here — mpr runs in a clone where the whole tree is the
#      contributor's — so this guard stays broad. Pinned so it cannot be
#      "unified" with its siblings by analogy.
B="$ROOT/a12"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
mkdir -p "$W/sub/pkg/.claude"; echo "scratch" > "$W/sub/pkg/.claude/settings.json"
git -C "$W" add -A && git -C "$W" commit -qm "nested config"
assert_contains "A12 a nested sub/.../.claude/ path is matched too" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)")" "sub/pkg/.claude/settings.json"

# A13. An EXISTING submodule bump is legitimate contributor work and must not be
#      refused — the same carve-out the index gitlink guard documents. Only a
#      NEWLY-ADDED gitlink is denylisted.
B="$ROOT/a13"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
git -C "$W" init -q "$W/vendor/dep"
git -C "$W/vendor/dep" commit -q --allow-empty -m v1
git -C "$W" add -A 2>/dev/null; git -C "$W" commit -qm "vendor dep at v1"
PRE="$(git -C "$W" rev-parse HEAD)"
git -C "$W/vendor/dep" commit -q --allow-empty -m v2
git -C "$W" add -A 2>/dev/null; git -C "$W" commit -qm "bump vendored dep"
assert_empty "A13 bumping an EXISTING gitlink is not refused" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$(git -C "$W" rev-parse HEAD)")"

# A14/A15. FAIL-CLOSED PROPAGATION, and these exist because mutation testing
#     found the gap. Both index guards return 1 only when a denylisted path is
#     STILL staged after their reset pass — a state no ordinary fixture can
#     reach, so `|| return 1` could be weakened to `|| true` and every other
#     assertion in this file would still pass while the rewrite committed the
#     very content it was called to remove. Shadowing the guard inside a command
#     substitution (a subshell, so the redefinition cannot leak) forces exactly
#     that state and proves the delegation is fail-closed rather than advisory.
for guard in mpr_unstage_nested_repos mpr_unstage_agent_config; do
    B="$ROOT/a14-$guard"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
    PRE="$(git -C "$W" rev-parse HEAD)"
    printf '{"permissions":["Bash(rm:*)"]}\n' > "$W/.claude/settings.json"
    echo "the actual fix" > "$W/src.txt"
    git -C "$W" add -A && git -C "$W" commit -qm "fix: work"
    POST="$(git -C "$W" rev-parse HEAD)"
    rc="$(
        eval "$guard() { return 1; }"
        mpr_filter_model_commits "$W" "$PRE" "$POST" >/dev/null 2>&1
        echo $?
    )"
    assert_eq "A14 filter fails closed when $guard refuses" "$rc" "1"
    assert_eq "A14 and it publishes no commit when $guard refuses" \
        "$(commits_since "$W" "$PRE")" "0"
done

# ── §B contract ───────────────────────────────────────────────────────────────
#
# Scans over the shipped text: the behavior above is worthless if Path A never
# calls it. Written as scans rather than line numbers so the assertions survive
# ordinary edits to run-pr.sh.

echo "== B. contract =="

# Written to FILES, not shell variables: these assertions run their greps in a
# `bash -c` child, which does not inherit an unexported variable — a scan that
# silently greps an empty string would report the guard missing no matter what
# run-pr.sh says. The sibling guard tests grep files for the same reason.
PATH_A_F="$ROOT/path-a.txt"
FILTER_F="$ROOT/filter-fn.txt"
DETECT_F="$ROOT/detect-fn.txt"
# gm-x6r19t: run_fix_executor's original body (Path A/B, this guard included)
# was renamed to mpr_fx_run_once when run_fix_executor became a thin retry
# wrapper around it -- extract from the new home, not the wrapper.
awk '/^mpr_fx_run_once\(\) \{/,/^\}/' "$RUN_PR" \
  | awk '/head_post_model" != "\$head_pre_model/,/^        fi$/' > "$PATH_A_F"
awk '/^mpr_filter_model_commits\(\) \{/,/^\}/'   "$RUN_PR" > "$FILTER_F"
awk '/^mpr_model_range_denylisted\(\) \{/,/^\}/' "$RUN_PR" > "$DETECT_F"

PATH_A="$(cat "$PATH_A_F")"
assert_nonempty "B0 Path A block located in run_fix_executor" "$PATH_A"

# B1. Path A scans before it does anything else with the model's commits.
assert_true "B1 Path A calls the range detector" \
    grep -q 'mpr_model_range_denylisted' "$PATH_A_F"

# B2. The scan happens BEFORE the push, not after it. Ordering is the whole
#     guarantee — a scan after the force-push protects nothing.
order="$(printf '%s' "$PATH_A" | grep -n 'mpr_model_range_denylisted\|git push' | head -1)"
assert_contains "B2 the scan precedes the push" "$order" "mpr_model_range_denylisted"

# B3. It must REWRITE rather than merely warn: a guard that logs and pushes
#     anyway is the failure mode this whole class keeps producing.
assert_true "B3 Path A invokes the rewrite" \
    grep -q 'mpr_filter_model_commits' "$PATH_A_F"

# B4. Fail closed. A rewrite that cannot complete must not fall through to the
#     push — that is the difference between this and a warning.
#
#     B4c is the one that matters and it exists because mutation testing found
#     the hole: asserting only that `exit 6` and `exit 3` APPEAR in the block is
#     satisfied by a version that never captures the rewrite's status at all
#     (`... || true`, leaving filter_rc at 0). The branches are then dead code,
#     every string assertion still passes, and a failed rewrite is force-pushed.
#     So assert the status is CAPTURED from the call and BRANCHED on.
assert_true "B4a Path A exits 6 (commit_failed) when the rewrite fails" \
    grep -q 'exit 6' "$PATH_A_F"
assert_true "B4b Path A exits 3 (no_changes) when nothing publishable survives" \
    grep -q 'exit 3' "$PATH_A_F"
assert_true "B4c the rewrite's exit status is CAPTURED, not discarded" \
    grep -qE 'mpr_filter_model_commits[^|&]*(\|\||;)[[:space:]]*[A-Za-z_]+=\$\?' "$PATH_A_F"
assert_true "B4d and the captured status is what the exits branch on" \
    grep -qE '\$\{?filter_rc\}?"?[[:space:]]*(-eq|-ne|==|!=)' "$PATH_A_F"

# B5. RE-VERIFICATION. The same predicate that tripped must be re-run against
#     the rewritten range, so the contract is checked rather than assumed. A
#     rewrite is only trustworthy if something independent confirms it.
recheck="$(printf '%s' "$PATH_A" | grep -c 'mpr_model_range_denylisted')"
if (( recheck >= 2 )); then
    record_pass "B5 the predicate is re-run after the rewrite ($recheck calls)"
else
    record_fail "B5 the predicate is re-run after the rewrite" \
        "only $recheck call(s) to mpr_model_range_denylisted in Path A — the rewrite is asserted, not verified"
fi

# B6. THE SCOPING FLAG. `--not --remotes=origin` is not an optimization and must
#     not be dropped as noise: without it the guard trips on upstream's own
#     commits and the rewrite publishes a reversal of their config change. §C2
#     rebuilds that. Pinned here because it is the single most deletable-looking
#     part of the detector.
assert_true "B6 the detector scopes the scan to non-upstream commits" \
    grep -q -- '--not --remotes=origin' "$DETECT_F"

# B7. --no-renames. NOT for the index guard's reason — under `--raw` a rename
#     still lists its source — but because the R record carries TWO tab-separated
#     paths, and `cut -f2-` would emit them as one mangled field into the
#     operator-facing refused-paths list. §C3 shows it.
assert_true "B7 the detector disables rename detection" \
    grep -q -- '--no-renames' "$DETECT_F"

# B8. THE PREDICATE LIVES IN ONE PLACE PER CLASS. The rewrite must delegate to
#     the two existing index guards rather than restating their patterns — that
#     delegation is what stops the staged path and the committed path from
#     drifting apart, which is exactly how Path A came to be unguarded while
#     both siblings had tests.
#     Wired FAIL-CLOSED, not merely called: `|| true` here would let the rewrite
#     commit content the guard had just refused to unstage. A14/A15 prove the
#     same property behaviorally; this pins the shape so it cannot be softened
#     in a way the fixtures happen not to reach.
assert_true "B8a the rewrite reuses the gitlink guard, fail-closed" \
    grep -qE 'mpr_unstage_nested_repos [^|]*\|\| return 1' "$FILTER_F"
assert_true "B8b the rewrite reuses the agent-config guard, fail-closed" \
    grep -qE 'mpr_unstage_agent_config [^|]*\|\| return 1' "$FILTER_F"
assert_false "B8c the rewrite does NOT restate the denylist patterns itself" \
    grep -qE '\.claude/|160000' "$FILTER_F"

# B9. The rewrite commits the INDEX, never the working tree. `commit -a` would
#     re-introduce the executor's scratch config, which is still sitting there.
assert_false "B9 the rewrite never uses 'commit -a'" \
    grep -qE 'commit +(-[a-z]*a|--all)' "$FILTER_F"

# B10. NO OVERRIDE, deliberately — same argument as the index guard: mpr writes
#      under the contributor's identity onto their public branch, so there is
#      nobody present to consent to an exception.
assert_false "B10 no override/allow escape hatch on either helper" \
    grep -qiE 'allow[_-]claude|ALLOW_CLAUDE|--force|override' "$DETECT_F"

# ── §C defect shapes ──────────────────────────────────────────────────────────
#
# Rebuild the wrong implementations and prove they are wrong, so §A cannot
# quietly become vacuous and none of these can return in review.

echo "== C. defect shapes (must fail) =="

# C1. THE ONE THIS PROBLEM INVITES: compare the endpoints. It reads as obviously
#     equivalent and is not — the push publishes the HISTORY, not the diff.
detector_endpoint_only() {
    git -C "$1" -c core.quotePath=false diff --raw --no-renames "$2" "$3" 2>/dev/null \
      | cut -f2- | grep -E '(^|/)\.claude/' || true
}
B="$ROOT/c1"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
mkdir -p "$W/.claude/skills"; echo "scratch" > "$W/.claude/skills/x.md"
echo fix > "$W/src.txt"
git -C "$W" add -A && git -C "$W" commit -qm "fix plus scratch"
git -C "$W" rm -q "$W/.claude/skills/x.md" && git -C "$W" commit -qm "tidy"
POST="$(git -C "$W" rev-parse HEAD)"
assert_empty    "C1 the endpoint-diff form reports nothing (it is blind)" \
    "$(detector_endpoint_only "$W" "$PRE" "$POST")"
assert_nonempty "C1 while the file is demonstrably published in the range" \
    "$(git -C "$W" show --format='' --raw "$(git -C "$W" rev-list "$PRE..$POST" | tail -1)" | cut -f2- | grep '\.claude/' || true)"
assert_contains "C1 the shipped detector catches what it misses" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$POST")" ".claude/skills/x.md"

# C2. THE ONE THAT IS WORSE THAN THE BUG: a range scan without
#     `--not --remotes=origin`. It trips on upstream's own commits, and the
#     rewrite then publishes a REVERSAL of their config change under the
#     contributor's name — the same shape as the `git rm --cached` trap the
#     sibling guards document, arrived at from a different direction.
detector_unscoped() {
    git -C "$1" -c core.quotePath=false log --format='' --raw --no-renames --cc "$2..$3" 2>/dev/null \
      | grep '^:' | cut -f2- | grep -E '(^|/)\.claude/' | sort -u || true
}
B="$ROOT/c2"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
PRE="$(git -C "$W" rev-parse HEAD)"
advance_upstream "$B" '{"upstream":"legitimate change"}'
echo fix > "$W/src.txt"
git -C "$W" add -A && git -C "$W" commit -qm "fix: ordinary work"
git -C "$W" merge -q --no-edit origin/main >/dev/null 2>&1
POST="$(git -C "$W" rev-parse HEAD)"
assert_nonempty "C2 the unscoped form trips on upstream's legitimate commit" \
    "$(detector_unscoped "$W" "$PRE" "$POST")"
assert_empty    "C2 the shipped detector correctly stays quiet" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$POST")"
# And show the harm that follows from acting on that false positive: the
# rewrite restores the path to its pre-model content, reverting upstream.
upstream_now="$(tracked_at "$W" HEAD .claude/settings.json)"
mpr_filter_model_commits "$W" "$PRE" "$POST" >/dev/null 2>&1
assert_eq "C2 acting on it would REVERT upstream's config (the harm)" \
    "$(tracked_at "$W" HEAD .claude/settings.json)" '{"permissions":[]}'
assert_contains "C2 precondition — upstream's content really had moved on" \
    "$upstream_now" "legitimate change"

# C3. Letting rename detection stay on — and the reason it is wrong here is NOT
#     the reason it is wrong in the index guard, which is the trap. That guard
#     reads `--name-only`, where a rename prints only the DESTINATION and the
#     .claude source vanishes outright. This detector reads `--raw`, where the R
#     record carries BOTH paths — so detection survives, and a reviewer checking
#     only "does it still fire?" would conclude the flag is redundant and drop
#     it. What actually breaks is the OUTPUT: `cut -f2-` returns "src<TAB>dst"
#     as one field, so the string written to fix-executor-refused-paths.txt and
#     echoed to the operator is not a path at all. Both halves are asserted
#     below, because the first is what makes the flag look droppable.
detector_renames_on() {
    git -C "$1" -c core.quotePath=false log --format='' --raw --cc "$2..$3" --not --remotes=origin 2>/dev/null \
      | grep '^:' | cut -f2- | grep -E '(^|/)\.claude/' | sort -u || true
}
B="$ROOT/c3"; mkdir -p "$B"; mkclone "$B"; W="$B/work"
mkdir -p "$W/.claude"; printf 'aaaaaaaa\nbbbbbbbb\ncccccccc\ndddddddd\n' > "$W/.claude/secret.md"
git -C "$W" add -A && git -C "$W" commit -qm "pre-existing agent file"
PRE="$(git -C "$W" rev-parse HEAD)"
git -C "$W" mv .claude/secret.md leaked.md
git -C "$W" commit -qm "move it out"
POST="$(git -C "$W" rev-parse HEAD)"
renamed_out="$(detector_renames_on "$W" "$PRE" "$POST")"
# The half that makes the flag look unnecessary: it DOES still detect.
assert_contains "C3 the rename-detecting form does still detect the move" "$renamed_out" ".claude/secret.md"
# The half that makes it wrong: what it emits is two paths welded together.
assert_true  "C3 but what it emits is a mangled two-path field" \
    bash -c "printf '%s' \"$renamed_out\" | grep -q \"$(printf '\t')\""
assert_false "C3 so the emitted string is not a real path" test -e "$W/$renamed_out"
# The shipped detector emits exactly the one real path, and nothing else.
assert_eq "C3 the shipped detector emits one clean path" \
    "$(mpr_model_range_denylisted "$W" "$PRE" "$POST")" ".claude/secret.md"

# ── summary ───────────────────────────────────────────────────────────────────

echo
echo "model-commit guard: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
