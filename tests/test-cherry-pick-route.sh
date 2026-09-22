#!/usr/bin/env bash
#
# test-cherry-pick-route.sh — the cherry-pick route (gm-ubcxn).
#
# The route replays a contributor's work onto a maintainer-owned branch when we
# cannot push to their fork. Its entire value is that their authorship survives
# the trip, so these tests are weighted accordingly:
#
#   G1  THE SQUASH REFUSAL — the single highest-value test in the feature. A
#       squash merge takes its author from the PR CREATOR (us), not from the
#       commits, so squashing here would re-attribute the contributor's whole
#       change to a maintainer who wrote none of it. scripts/repo-policy.py
#       returns "squash" for EVERY repo, which means the wrong behavior is one
#       plausible refactor away at all times. Tested as a unit AND end-to-end:
#       an unsafe method must abort before any mutation is even attempted.
#   G2  PRE-PUBLISH AUTHORSHIP — their commit is authored AND committed by them
#       before we open a PR. The committer half is the one that actually leaked
#       in production (gm-v2icm, #2902, #3055).
#   G3  POST-MERGE — their commit is reachable from the base branch with its
#       author field intact.
#
# Plus the scoping hazard the two identity libs create together (each exports
# into the current shell, so an unscoped caller gets whichever ran last), the
# contributor-facing text, and the wiring.
#
# No network. `gh` and `git` are PATH shims, matching the convention in
# tests/test-extract-supersede.sh.
#
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SUT="$PACK_DIR/commands/cherry-pick-pr.sh"
CP_LIB="$PACK_DIR/scripts/cherry-pick-lib.sh"
MAINT_LIB="$PACK_DIR/scripts/maintainer-identity-lib.sh"
CONTRIB_LIB="$PACK_DIR/scripts/contributor-identity-lib.sh"
AUTH_LIB="$PACK_DIR/scripts/authorship-check.sh"
PUSH_LIB="$PACK_DIR/scripts/push-denial-lib.sh"
PACK_TOML="$PACK_DIR/pack.toml"

[ -f "$SUT" ] || { echo "FATAL: script under test not found: $SUT" >&2; exit 2; }

REAL_GIT="$(command -v git)"
[ -n "$REAL_GIT" ] || { echo "FATAL: real git not found on PATH" >&2; exit 2; }

# shellcheck source=../scripts/cherry-pick-lib.sh
. "$CP_LIB"
# shellcheck source=../scripts/maintainer-identity-lib.sh
. "$MAINT_LIB"
# shellcheck source=../scripts/contributor-identity-lib.sh
. "$CONTRIB_LIB"
# shellcheck source=../scripts/push-denial-lib.sh
. "$PUSH_LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_true()  { if "${@:2}" >/dev/null 2>&1; then record_pass "$1"; else record_fail "$1" "expected success"; fi; }
assert_false() { if "${@:2}" >/dev/null 2>&1; then record_fail "$1" "expected failure"; else record_pass "$1"; fi; }
assert_match() { if grep -qi -- "$3" <<<"$2"; then record_pass "$1"; else record_fail "$1" "expected to match '$3' in: ${2:0:200}"; fi; }
assert_nomatch() { if grep -qi -- "$3" <<<"$2"; then record_fail "$1" "unexpectedly matched '$3'"; else record_pass "$1"; fi; }

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/test-cherry-pick-XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT

CONTRIB_NAME="Elena Kitefern"
CONTRIB_EMAIL="kitefern@larkspur-collective.example.com"
MAINT_NAME="Jim Wordelman"
MAINT_EMAIL="12345+quad341@users.noreply.github.com"

echo "── G1: the squash refusal (unit) ──"

assert_eq "pinned_method_is_merge" "$(mpr_cherry_pick_merge_method)" "merge"
assert_true  "method_merge_is_safe"    mpr_cherry_pick_method_is_safe merge
assert_false "method_squash_refused"   mpr_cherry_pick_method_is_safe squash
assert_false "method_rebase_refused"   mpr_cherry_pick_method_is_safe rebase
assert_false "method_empty_refused"    mpr_cherry_pick_method_is_safe ""
assert_false "method_noarg_refused"    mpr_cherry_pick_method_is_safe
# Fail-closed: an unrecognized value is not a reason to guess.
assert_false "method_typo_refused"     mpr_cherry_pick_method_is_safe MERGE
assert_false "method_unknown_refused"  mpr_cherry_pick_method_is_safe merge-commit

refusal="$(mpr_cherry_pick_method_refusal squash)"
assert_match "refusal_names_method"      "$refusal" "got 'squash'"
assert_match "refusal_explains_why"      "$refusal" "author from the PR CREATOR"
# The natural reaction to a guard blocking a merge is to hunt for the off
# switch, so the text must say there isn't one.
assert_match "refusal_says_not_tunable"  "$refusal" "not a tunable"
assert_match "refusal_warns_about_policy" "$refusal" "repo-policy"

echo
echo "── G2: identity verdicts (unit) ──"

v_ok="$(mpr_cherry_pick_identity_verdict "$CONTRIB_NAME" "$CONTRIB_EMAIL" \
          "$CONTRIB_NAME" "$CONTRIB_EMAIL" "$CONTRIB_NAME" "$CONTRIB_EMAIL")"
assert_eq "identity_ok" "$v_ok" "ok"

# The committer half is the one that leaked in #2902/#3055 — it must not be
# treated as cosmetic.
v_cm="$(mpr_cherry_pick_identity_verdict "$CONTRIB_NAME" "$CONTRIB_EMAIL" \
          "$CONTRIB_NAME" "$CONTRIB_EMAIL" "$MAINT_NAME" "$MAINT_EMAIL")"
assert_eq "identity_committer_mismatch" "$v_cm" "committer_mismatch"

v_am="$(mpr_cherry_pick_identity_verdict "$CONTRIB_NAME" "$CONTRIB_EMAIL" \
          "$MAINT_NAME" "$MAINT_EMAIL" "$CONTRIB_NAME" "$CONTRIB_EMAIL")"
assert_eq "identity_author_mismatch" "$v_am" "author_mismatch"

v_both="$(mpr_cherry_pick_identity_verdict "$CONTRIB_NAME" "$CONTRIB_EMAIL" \
            "$MAINT_NAME" "$MAINT_EMAIL" "$MAINT_NAME" "$MAINT_EMAIL")"
assert_eq "identity_both_mismatch" "$v_both" "author_and_committer_mismatch"

v_unk="$(mpr_cherry_pick_identity_verdict "$CONTRIB_NAME" "$CONTRIB_EMAIL" "" "" "" "")"
assert_eq "identity_unknown_on_empty" "$v_unk" "unknown"

# Email case must not manufacture a false violation.
v_case="$(mpr_cherry_pick_identity_verdict "$CONTRIB_NAME" "$CONTRIB_EMAIL" \
            "$CONTRIB_NAME" "KITEFERN@Larkspur-Collective.Example.com" "$CONTRIB_NAME" "$CONTRIB_EMAIL")"
assert_eq "identity_email_case_insensitive" "$v_case" "ok"

ref="$(mpr_cherry_pick_identity_refusal committer_mismatch "$CONTRIB_NAME" "$CONTRIB_EMAIL" \
        "$CONTRIB_NAME" "$CONTRIB_EMAIL" "$MAINT_NAME" "$MAINT_EMAIL")"
assert_match "identity_refusal_shows_both_halves" "$ref" "committer"
assert_match "identity_refusal_names_expected"    "$ref" "$CONTRIB_EMAIL"

echo
echo "── G3: ancestry decode (unit) ──"

# The compare is BASE=their commit, HEAD=the base branch, so "ahead" is the
# SUCCESS case. Getting this backwards would silently invert the guard.
assert_eq "ancestry_ahead_landed"      "$(mpr_cherry_pick_ancestry_verdict ahead)"     "landed"
assert_eq "ancestry_identical_landed"  "$(mpr_cherry_pick_ancestry_verdict identical)" "landed"
assert_eq "ancestry_behind_not"        "$(mpr_cherry_pick_ancestry_verdict behind)"    "not_ancestor"
assert_eq "ancestry_diverged_not"      "$(mpr_cherry_pick_ancestry_verdict diverged)"  "not_ancestor"
assert_eq "ancestry_empty_unknown"     "$(mpr_cherry_pick_ancestry_verdict '')"        "unknown"
assert_eq "ancestry_garbage_unknown"   "$(mpr_cherry_pick_ancestry_verdict wat)"       "unknown"

echo
echo "── naming and commit subject ──"

assert_eq "branch_name" "$(mpr_cherry_pick_branch 3961)" "mpr/pr-3961-cherry-pick"
assert_eq "subject_appends_ref" "$(mpr_cherry_pick_commit_subject "Fix the flaky sleep" 3961)" \
    "Fix the flaky sleep (#3961)"
assert_eq "subject_idempotent" "$(mpr_cherry_pick_commit_subject "Fix the flaky sleep (#3961)" 3961)" \
    "Fix the flaky sleep (#3961)"
assert_eq "subject_empty_title_fallback" "$(mpr_cherry_pick_commit_subject "" 3961)" \
    "Contributor work from #3961"

echo
echo "── identity libs: the scoping hazard ──"

# export_maintainer_identity resolution order and the no-network escape.
mi="$(
    MPR_MAINTAINER_NAME="$MAINT_NAME" MPR_MAINTAINER_EMAIL="$MAINT_EMAIL" \
    MPR_MAINTAINER_NO_NETWORK=1 \
    bash -c '. '"$MAINT_LIB"'; export_maintainer_identity;
             printf "%s\n%s\n%s\n%s\n" "$GIT_AUTHOR_NAME" "$GIT_AUTHOR_EMAIL" "$GIT_COMMITTER_NAME" "$GIT_COMMITTER_EMAIL"'
)"
assert_eq "maint_author_name"     "$(sed -n 1p <<<"$mi")" "$MAINT_NAME"
assert_eq "maint_author_email"    "$(sed -n 2p <<<"$mi")" "$MAINT_EMAIL"
assert_eq "maint_committer_name"  "$(sed -n 3p <<<"$mi")" "$MAINT_NAME"
assert_eq "maint_committer_email" "$(sed -n 4p <<<"$mi")" "$MAINT_EMAIL"

# A commit must still be possible when nothing resolves.
mi_fb="$(
    cd "$SANDBOX" && env -u MPR_MAINTAINER_NAME -u MPR_MAINTAINER_EMAIL \
      HOME="$SANDBOX" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
      MPR_MAINTAINER_NO_NETWORK=1 \
      bash -c '. '"$MAINT_LIB"'; export_maintainer_identity; printf "%s|%s\n" "$GIT_AUTHOR_NAME" "$GIT_AUTHOR_EMAIL"'
)"
assert_match "maint_falls_back_to_literal" "$mi_fb" "maintainer-pr-review"

# THE HAZARD: both libs export into the CURRENT shell, so a caller that does not
# subshell each commit gets whichever ran last — silently, on the commit whose
# authorship the whole route exists to protect. Prove the subshell discipline the
# command uses actually isolates them.
hz_repo="$SANDBOX/hazard"
git init -q "$hz_repo"
git -C "$hz_repo" config commit.gpgsign false 2>/dev/null || true
# HEAD is a BASE-BRANCH commit by someone unrelated — the exact shape of the
# route (we branch off the base, so HEAD is never the contributor's commit).
# A HEAD-probing identity helper pins their work to this person; the explicit
# helper must not.
GIT_AUTHOR_NAME="Base Committer" GIT_AUTHOR_EMAIL="base@example.com" \
GIT_COMMITTER_NAME="Base Committer" GIT_COMMITTER_EMAIL="base@example.com" \
    git -C "$hz_repo" commit -q --allow-empty -m "base branch tip"

(
    cd "$hz_repo" || exit 1
    mpr_cherry_pick_export_contributor_identity "$CONTRIB_NAME" "$CONTRIB_EMAIL"
    git commit -q --allow-empty -m "their squashed work"
) >/dev/null 2>&1
(
    cd "$hz_repo" || exit 1
    MPR_MAINTAINER_NAME="$MAINT_NAME" MPR_MAINTAINER_EMAIL="$MAINT_EMAIL" \
    MPR_MAINTAINER_NO_NETWORK=1
    export MPR_MAINTAINER_NAME MPR_MAINTAINER_EMAIL MPR_MAINTAINER_NO_NETWORK
    export_maintainer_identity
    git commit -q --allow-empty -m "maintainer follow-up"
) >/dev/null 2>&1

their_an="$(git -C "$hz_repo" log --format='%an' -1 HEAD~1)"
their_cn="$(git -C "$hz_repo" log --format='%cn' -1 HEAD~1)"
our_an="$(git -C "$hz_repo" log --format='%an' -1 HEAD)"
our_cn="$(git -C "$hz_repo" log --format='%cn' -1 HEAD)"
assert_eq "scoped_their_commit_author"    "$their_an" "$CONTRIB_NAME"
assert_eq "scoped_their_commit_committer" "$their_cn" "$CONTRIB_NAME"
assert_eq "scoped_our_commit_author"      "$our_an"   "$MAINT_NAME"
assert_eq "scoped_our_commit_committer"   "$our_cn"   "$MAINT_NAME"

echo
echo "── contributor-facing text ──"

body="$(mpr_cherry_pick_pr_body kitefern gastownhall/gascity 3961 "Shared sleep helper")"
# Line 1 is the credit — the spec is explicit that it goes first.
assert_match "body_line1_credits" "$(head -1 <<<"$body")" "@kitefern"
assert_match "body_links_their_pr"   "$body" "#3961"
assert_match "body_warns_no_squash"  "$body" "never a squash"
assert_match "body_explains_org_fork" "$body" "organization-owned forks"

close="$(mpr_cherry_pick_close_comment kitefern "#4801" "abc123def4567890")"
# "Closed" reads as rejection unless we get ahead of it.
assert_match "close_explains_closed_vs_merged" "$close" "closed"
assert_match "close_says_merged_first"    "$(head -1 <<<"$close")" "merged"
assert_match "close_thanks"               "$close" "Thank you @kitefern"
assert_match "close_names_commit"         "$close" "abc123def456"
assert_match "close_mentions_blame"       "$close" "blame"
assert_match "close_mentions_graph"       "$close" "contribution graph"
assert_nomatch "close_does_not_blame_them" "$close" "your fault"

offer="$(mpr_cherry_pick_offer gastownhall/gascity 3961)"
assert_match "offer_is_runnable"     "$offer" "cherry-pick-pr --repo gastownhall/gascity --pr 3961"
assert_match "offer_asks_first"      "$offer" "ask the contributor first"
assert_match "offer_needs_optin"     "$offer" "GC_MPR_CHERRY_PICK_ENABLED=1"
generic="$(mpr_cherry_pick_offer)"
assert_match "offer_degrades_gracefully" "$generic" "cherry-pick-pr --repo <owner/repo>"

# The hold texts a human actually reads must now lead somewhere real.
perm="$(mpr_push_denial_hold_reason permanent_denial deadbeef1234 "" "" gastownhall/gascity 3961)"
assert_match "hold_perm_offers_command" "$perm" "cherry-pick-pr --repo gastownhall/gascity --pr 3961"
assert_match "hold_perm_still_permanent" "$perm" "PERMANENT"
pre="$(mpr_push_denial_preflight_reason Larkspur_Collective gastownhall/gascity 3961)"
assert_match "preflight_offers_command" "$pre" "cherry-pick-pr --repo gastownhall/gascity --pr 3961"
assert_match "preflight_still_names_owner" "$pre" "Larkspur_Collective"
# Old call sites pass no repo/pr and must keep working.
legacy="$(mpr_push_denial_hold_reason permanent_denial deadbeef1234)"
assert_match "hold_legacy_arity_ok" "$legacy" "cherry-pick-pr"

echo
echo "── end-to-end (mocked, dry-run) ──"

BIN="$SANDBOX/bin"; mkdir -p "$BIN"
SEED_REPO="$SANDBOX/seed"
GH_LOG="$SANDBOX/gh.log"; : > "$GH_LOG"
PUSH_LOG="$SANDBOX/push.log"; : > "$PUSH_LOG"
ART="$SANDBOX/artifacts"; mkdir -p "$ART"

# Seed: main is the base; pr-head carries TWO contributor commits (so the
# squash-to-one is actually doing something).
mkdir -p "$SEED_REPO"
(
  cd "$SEED_REPO" || exit 1
  "$REAL_GIT" init -q -b main
  "$REAL_GIT" config user.email tester@example.com
  "$REAL_GIT" config user.name Tester
  "$REAL_GIT" config commit.gpgsign false
  printf 'baseline\n' > README.md
  "$REAL_GIT" add README.md && "$REAL_GIT" commit -q -m baseline
  "$REAL_GIT" checkout -q -b pr-head
  printf 'sleep helper\n' > helper.go
  "$REAL_GIT" add helper.go
  GIT_AUTHOR_NAME="$CONTRIB_NAME" GIT_AUTHOR_EMAIL="$CONTRIB_EMAIL" \
  GIT_COMMITTER_NAME="$CONTRIB_NAME" GIT_COMMITTER_EMAIL="$CONTRIB_EMAIL" \
    "$REAL_GIT" commit -q -m "add sleep helper"
  printf 'more\n' >> helper.go
  "$REAL_GIT" add helper.go
  GIT_AUTHOR_NAME="$CONTRIB_NAME" GIT_AUTHOR_EMAIL="$CONTRIB_EMAIL" \
  GIT_COMMITTER_NAME="$CONTRIB_NAME" GIT_COMMITTER_EMAIL="$CONTRIB_EMAIL" \
    "$REAL_GIT" commit -q -m "tidy"
  "$REAL_GIT" checkout -q main
) >/dev/null 2>&1

PRVIEW="$SANDBOX/pr-view.json"
cat > "$PRVIEW" <<JSON
{"number":9001,"title":"Shared sleep helper","state":"OPEN","baseRefName":"main","author":{"login":"kitefern"}}
JSON
PRLIST_OPEN="$SANDBOX/pr-list-open.json"
cat > "$PRLIST_OPEN" <<JSON
[{"number":4801,"state":"OPEN","url":"https://github.com/owner/target/pull/4801"}]
JSON

cat > "$BIN/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "gh \$*" >> "$GH_LOG"
case "\$1 \${2:-}" in
  "pr view")   cat "$PRVIEW" ;;
  "pr list")   cat "\${FAKE_PRLIST:-$PRLIST_OPEN}" ;;
  "pr create") echo "https://github.com/owner/target/pull/4801" ;;
esac
exit 0
EOF
chmod +x "$BIN/gh"

cat > "$BIN/git" <<EOF
#!/usr/bin/env bash
REAL_GIT="$REAL_GIT"
SEED_REPO="$SEED_REPO"
PUSH_LOG="$PUSH_LOG"
args=("\$@")
if [ "\${args[0]:-}" = "-C" ]; then sub="\${args[2]:-}"; else sub="\${args[0]:-}"; fi
case "\$sub" in
  clone)
    dst="\${args[\${#args[@]}-1]}"
    "\$REAL_GIT" clone --quiet "\$SEED_REPO" "\$dst"; exit \$? ;;
  fetch)
    repodir="\${args[1]}"; localref=""
    for a in "\${args[@]}"; do case "\$a" in *:refs/*) localref="\${a#*:}" ;; esac; done
    if [ -n "\$localref" ]; then
      "\$REAL_GIT" -C "\$repodir" fetch --quiet "\$SEED_REPO" "pr-head:\$localref" >/dev/null 2>&1
      exit \$?
    fi
    exec "\$REAL_GIT" "\$@" ;;
  push)
    printf '%s\n' "git \$*" >> "\$PUSH_LOG"; exit 0 ;;
  *) exec "\$REAL_GIT" "\$@" ;;
esac
EOF
chmod +x "$BIN/git"

run_sut() { # extra args...
  PATH="$BIN:$PATH" MPR_ARTIFACT_DIR="$ART" MPR_WORK_ROOT="$SANDBOX" \
  MPR_MAINTAINER_NAME="$MAINT_NAME" MPR_MAINTAINER_EMAIL="$MAINT_EMAIL" \
  MPR_MAINTAINER_NO_NETWORK=1 \
    bash "$SUT" --repo owner/target --pr 9001 "$@" 2>&1
}

# ---- the happy dry-run ----
OUT="$SANDBOX/run.out"
run_sut --dry-run > "$OUT" 2>&1; rc=$?
assert_eq "e2e_dryrun_exit_0" "$rc" "0"
if [[ "$rc" -ne 0 ]]; then sed 's/^/    /' "$OUT"; fi

ARTF="$ART/cherry-pick.json"
if [[ -f "$ARTF" ]]; then
  record_pass "e2e_artifact_written"
  assert_eq "e2e_artifact_method_is_merge" "$(jq -r '.merge_method' "$ARTF")" "merge"
  assert_eq "e2e_artifact_mode"            "$(jq -r '.mode' "$ARTF")" "dry-run"
  assert_eq "e2e_artifact_contributor"     "$(jq -r '.contributor' "$ARTF")" "kitefern"
  assert_eq "e2e_artifact_branch"          "$(jq -r '.branch' "$ARTF")" "mpr/pr-9001-cherry-pick"
  assert_eq "e2e_artifact_email"           "$(jq -r '.contributor_email' "$ARTF")" "$CONTRIB_EMAIL"
  sha="$(jq -r '.contributor_sha' "$ARTF")"
  [[ -n "$sha" && "$sha" != "null" ]] && record_pass "e2e_artifact_has_sha" \
      || record_fail "e2e_artifact_has_sha" "no contributor_sha recorded"
else
  record_fail "e2e_artifact_written" "no artifact at $ARTF"
fi

# G2 end-to-end: the commit the route actually built is theirs on BOTH halves.
assert_match "e2e_g2_logged" "$(cat "$OUT")" "G2 ok"
assert_match "e2e_commit_is_contributors" "$(cat "$OUT")" "$CONTRIB_EMAIL"
# Their two commits collapsed to one, titled with the PR backlink.
assert_match "e2e_subject_has_backlink" "$(cat "$OUT")" "Shared sleep helper (#9001)"

# A dry run must touch NOTHING.
assert_true  "e2e_dryrun_no_push"      test ! -s "$PUSH_LOG"
assert_false "e2e_dryrun_no_pr_create" grep -q "pr create" "$GH_LOG"
assert_false "e2e_dryrun_no_merge"     grep -q "pr merge"  "$GH_LOG"
assert_false "e2e_dryrun_no_close"     grep -q "pr close"  "$GH_LOG"

# ---- G1 END-TO-END: the highest-value assertion in the suite ----
: > "$GH_LOG"; : > "$PUSH_LOG"
OUT2="$SANDBOX/run-squash.out"
MPR_CHERRY_PICK_MERGE_METHOD=squash run_sut --dry-run > "$OUT2" 2>&1; rc2=$?
[[ "$rc2" -ne 0 ]] && record_pass "e2e_squash_aborts_nonzero" \
    || record_fail "e2e_squash_aborts_nonzero" "expected a nonzero exit under merge_method=squash"
assert_match "e2e_squash_explains" "$(cat "$OUT2")" "REFUSING TO MERGE"
# It must abort at preflight — before cloning, before touching anything.
assert_true  "e2e_squash_no_push"   test ! -s "$PUSH_LOG"
assert_false "e2e_squash_no_gh_at_all" test -s "$GH_LOG"

# ---- live runs need the opt-in ----
: > "$GH_LOG"; : > "$PUSH_LOG"
OUT3="$SANDBOX/run-live.out"
run_sut > "$OUT3" 2>&1; rc3=$?
[[ "$rc3" -ne 0 ]] && record_pass "live_run_requires_optin" \
    || record_fail "live_run_requires_optin" "a live run proceeded without GC_MPR_CHERRY_PICK_ENABLED=1"
assert_match "live_optin_message" "$(cat "$OUT3")" "GC_MPR_CHERRY_PICK_ENABLED=1"
assert_true "live_optin_blocks_before_mutation" test ! -s "$PUSH_LOG"

# ---- deny-list ----
OUT4="$SANDBOX/run-deny.out"
PATH="$BIN:$PATH" MPR_ARTIFACT_DIR="$ART" MPR_WORK_ROOT="$SANDBOX" \
  bash "$SUT" --repo gastownhall/beads --pr 12 --dry-run > "$OUT4" 2>&1; rc4=$?
[[ "$rc4" -ne 0 ]] && record_pass "denied_repo_refused" \
    || record_fail "denied_repo_refused" "a deny-listed repo was not refused"
assert_match "denied_repo_message" "$(cat "$OUT4")" "deny-list"

# ---- --finalize will not close their PR before ours has landed ----
# This is the contributor-harm guard: a PR closed on the strength of a merge
# that never happened leaves them with nothing.
: > "$GH_LOG"
OUT5="$SANDBOX/run-finalize.out"
FAKE_PRLIST="$PRLIST_OPEN" run_sut --finalize --dry-run > "$OUT5" 2>&1; rc5=$?
[[ "$rc5" -ne 0 ]] && record_pass "finalize_refuses_unmerged" \
    || record_fail "finalize_refuses_unmerged" "finalize proceeded while our PR was still OPEN"
assert_match "finalize_says_why" "$(cat "$OUT5")" "not MERGED"
assert_false "finalize_did_not_close" grep -q "pr close" "$GH_LOG"

echo
echo "── wiring / contract ──"

assert_true "pack_registers_command" grep -q 'name = "cherry-pick-pr"' "$PACK_TOML"
assert_true "pack_points_at_script"  grep -q 'commands/cherry-pick-pr.sh' "$PACK_TOML"
assert_true "sut_is_executable"      test -x "$SUT"
assert_true "sut_sources_cp_lib"     grep -q 'cherry-pick-lib.sh' "$SUT"
assert_true "sut_sources_maint"      grep -q 'maintainer-identity-lib.sh' "$SUT"
# The contributor's identity must come from their branch tip, NOT from a HEAD
# probe: on this route HEAD is our branch off the base, so the pack's usual
# export_contributor_identity pins their commit to whoever last touched the
# base branch. That bug shipped once and G2 caught it; this keeps it caught.
assert_true "sut_uses_explicit_identity" \
    grep -q 'mpr_cherry_pick_export_contributor_identity "\$CONTRIB_NAME" "\$CONTRIB_EMAIL"' "$SUT"
assert_false "sut_does_not_head_probe" grep -qE '^\s*export_contributor_identity$' "$SUT"
assert_true "authorship_has_checker" grep -q 'check_cherry_pick_landed_authorship()' "$AUTH_LIB"
# The squash-only checker must SAY it is blind here, or the next reader assumes
# skipped_method covers this route.
assert_true "authorship_notes_blindspot" grep -q 'cherry-pick-pr.sh' "$AUTH_LIB"
assert_true "docs_exist" test -f "$PACK_DIR/docs/cherry-pick-route.md"

# G1 is checked TWICE — preflight and immediately before the merge. One
# checkpoint is not enough: the merge is the irreversible step, and everything
# between preflight and it is a chance for the method to change.
g1_calls="$(grep -c 'assert_merge_method_safe' "$SUT" 2>/dev/null || echo 0)"
if [[ "$g1_calls" -ge 3 ]]; then   # 1 definition + 2 call sites
    record_pass "g1_checked_twice ($((g1_calls - 1)) call sites)"
else
    record_fail "g1_checked_twice" "expected >=2 assert_merge_method_safe call sites, found $((g1_calls - 1))"
fi
if awk '/^do_merge\(\)/{f=1} f&&/assert_merge_method_safe/{ok=1} f&&/pr merge/{exit} END{exit !ok}' "$SUT"; then
    record_pass "g1_guards_the_merge_call"
else
    record_fail "g1_guards_the_merge_call" "do_merge must re-check the method BEFORE calling gh pr merge"
fi

# The taxonomy must stay untouched: `cherry-pick` remains an alias of fix-merge
# so the ensemble can never auto-select a route that takes custody of someone's
# work. This route is reachable only by an explicit human command.
if grep -q 'fix-merge|cherry-pick' "$PACK_DIR/commands/run-pr.sh"; then
    record_pass "taxonomy_alias_untouched"
else
    record_fail "taxonomy_alias_untouched" "run-pr.sh no longer treats cherry-pick as a fix-merge alias — the ensemble may now be able to select this route"
fi

echo
echo "cherry-pick route tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
