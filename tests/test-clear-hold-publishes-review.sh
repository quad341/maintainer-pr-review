#!/usr/bin/env bash
#
# test-clear-hold-publishes-review.sh — gm-7653g: when clear-hold clears a hold
# and COMPLETES the merge (an auto-merge verdict), it must FIRST publish the
# blessed review to the PR. It used to squash-merge with nothing posted — a
# silent merge with no maintainer feedback (gastownhall/gascity#3863).
#
# gm-1n9tq extends that: publishing must be coupled to the CLEAR, not to the MERGE.
# gm-7653g's post sat at the END of complete_auto_merge, so every non-merge exit
# (fix-merge verdict, no recorded verdict, head moved, CONFLICTING, unmergeable,
# automerge knob off) returned before it and posted nothing. The operator's rule:
# while HELD post nothing; once CLEARED, post the review and then proceed per the
# verdict. Observed on gastownhall/gascity#4644 — an operator-blessed fix-merge a
# human had to publish by hand.
#
# Layers:
#   1. INTEGRATION — clear-hold on an active merge-block marker (auto-merge
#      verdict) invokes publish-review with --no-merge, and does so BEFORE the
#      gh pr merge (the ordering the post-merge silencer requires).
#   2. GUARDS — no run dir / no gh-review-body.md → skip the post (warn) but
#      still merge; GC_MPR_CLEAR_HOLD_PUBLISH=0 disables the post.
#   3. CLEAR-COUPLED PUBLISH (gm-1n9tq) — every non-merge exit still publishes;
#      an arch-hold-only clear (external PR, no verdict) publishes from the run's
#      decision; nothing-cleared still publishes NOTHING; an unpostable verdict
#      skips cleanly; the publish and automerge knobs are independent.
#   4. CONTRACT — static greps: clear-hold references publish-review + the knob,
#      and the post is invoked from the clear path rather than from inside
#      complete_auto_merge.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
CLEAR_HOLD="$PACK_DIR/commands/clear-hold.sh"
# shellcheck source=../scripts/hold-notice-lib.sh
. "$PACK_DIR/scripts/hold-notice-lib.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_true(){ local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "command failed: $*"; fi; }
assert_false(){ local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }

ROOT="$(mpr_test_tmpdir)"

# A fake gh on PATH: log every call, answer the JSON queries clear-hold makes so
# complete_auto_merge reaches the merge (OPEN, MERGEABLE, head matches the
# marker). A `gh pr merge` logs "MERGE" so we can assert ordering vs the review
# post. repo-policy.py is real, so use a repo whose policy enables auto-merge
# (gastownhall/gascity); the fake gh means no network is touched.
BIN="$ROOT/bin"; mkdir -p "$BIN"
CALL_LOG="$ROOT/calls.log"
# PR state is a file so a case can make the head move / the PR conflict without
# rewriting the stub. Defaults reproduce the original mergeable-on-the-same-head
# situation.
PR_STATE="$ROOT/pr-state.json"
set_pr_state() {  # state mergeable headRefOid
    jq -n --arg s "${1:-OPEN}" --arg m "${2:-MERGEABLE}" --arg h "${3:-HEADSHA}" \
        '{state:$s, mergeable:$m, headRefOid:$h}' > "$PR_STATE"
}
set_pr_state
cat > "$BIN/gh" <<EOF
#!/usr/bin/env bash
echo "gh \$*" >> "$CALL_LOG"
case "\$*" in
  # The arch-hold path asks for the live head with --jq, so it expects a bare
  # value rather than a JSON object.
  *"pr view"*--jq*headRefOid*)            jq -r '.headRefOid' "$PR_STATE" ;;
  *"pr view"*state*mergeable*headRefOid*) cat "$PR_STATE" ;;
  *"pr view"*headRefOid*)                 jq -c '{headRefOid}' "$PR_STATE" ;;
  *"pr view"*state*)                      jq -c '{state}' "$PR_STATE" ;;
  *"pr view"*mergeable*)                  jq -c '{mergeable}' "$PR_STATE" ;;
  *"pr merge"*)                           echo "MERGE" >> "$CALL_LOG" ;;
  *) : ;;
esac
exit 0
EOF
chmod +x "$BIN/gh"

# A fake publish-review that logs its args (so we assert --no-merge + ordering)
# without driving the real command's full gh surface.
cat > "$BIN/fake-publish" <<EOF
#!/usr/bin/env bash
echo "PUBLISH \$*" >> "$CALL_LOG"
exit 0
EOF
chmod +x "$BIN/fake-publish"

REPO="gastownhall/gascity"; OWNER="gastownhall"; NAME="gascity"; PR=321
ART="$ROOT/art"

# Seed an active merge-block marker recording an auto-merge verdict on HEADSHA
# (this is what complete_auto_merge reads; a merge-block marker exists only for
# our own held PRs, so MB_WAS_ACTIVE is also the our-own proof).
seed_marker() {  # [verdict] [head_sha] — defaults reproduce the mergeable auto-merge case
    local mk; mk="$(mpr_merge_block_path "$ART" "$OWNER" "$NAME" "$PR")"
    mkdir -p "$(dirname "$mk")"
    jq -n --arg v "${1-auto-merge}" --arg h "${2:-HEADSHA}" \
        '{active:true, verdict:$v, head_sha:$h}' > "$mk"
}

# An arch-significance hold (gm-5d2m3). Unlike a merge-block it fires on ANY PR,
# including external contributions — which have no merge-block marker and so no
# recorded verdict.
seed_arch_marker() {
    local mk; mk="$(mpr_arch_hold_path "$ART" "$OWNER" "$NAME" "$PR")"
    mkdir -p "$(dirname "$mk")"
    jq -n '{arch_hold:true, head_sha:"HEADSHA", summary:"fundamental change on a critical path", metric_ids:["M4"]}' > "$mk"
}

# The run's own decision record — the verdict source when no marker carries one.
seed_decision() {  # [category]
    local rd="$ART/${OWNER}-${NAME}/pr-${PR}/runs/20260101T000000Z"
    mkdir -p "$rd"
    jq -n --arg c "${1-fix-merge}" --arg r "$REPO" \
        '{repo:$r, pr_number:'"$PR"', category:$c, has_fix_plan:true}' > "$rd/review-decision.json"
}

# Seed the latest run dir with metadata.json + gh-review-body.md (the blessed
# review body publish-review would post).
seed_run_dir() {
    local rd="$ART/${OWNER}-${NAME}/pr-${PR}/runs/20260101T000000Z"
    mkdir -p "$rd"
    jq -n --arg u "https://github.com/$REPO/pull/$PR" '{url:$u, number:'"$PR"', headRefOid:"HEADSHA"}' > "$rd/metadata.json"
    printf 'Approving — thanks for the change.\n' > "$rd/gh-review-body.md"
}

run_clear_hold() {  # extra env passed as KEY=VAL args
    : > "$CALL_LOG"
    env PATH="$BIN:$PATH" GC_MPR_ARTIFACT_ROOT="$ART" \
        MPR_PUBLISH_REVIEW_CMD="$BIN/fake-publish" "$@" \
        bash "$CLEAR_HOLD" --repo "$REPO" --pr "$PR" >"$ROOT/out.txt" 2>&1
}

# ── 1. INTEGRATION: publishes the review --no-merge, BEFORE the merge ──────────
rm -rf "$ART"; seed_marker; seed_run_dir
run_clear_hold
assert_true "publish_invoked"     grep -q '^PUBLISH ' "$CALL_LOG"
assert_true "publish_no_merge"    grep -q 'PUBLISH .*--no-merge' "$CALL_LOG"
assert_true "publish_category"    grep -q 'PUBLISH .*--category auto-merge' "$CALL_LOG"
assert_true "merge_happened"      grep -q '^MERGE$' "$CALL_LOG"
# ordering: the PUBLISH line must precede the MERGE line.
pub_ln="$(grep -n '^PUBLISH ' "$CALL_LOG" | head -1 | cut -d: -f1)"
mrg_ln="$(grep -n '^MERGE$'   "$CALL_LOG" | head -1 | cut -d: -f1)"
if [[ -n "$pub_ln" && -n "$mrg_ln" && "$pub_ln" -lt "$mrg_ln" ]]; then
    record_pass "publish_before_merge"
else record_fail "publish_before_merge" "publish@${pub_ln:-?} not before merge@${mrg_ln:-?}"; fi

# ── 2. GUARDS ─────────────────────────────────────────────────────────────────
# 2a. No gh-review-body.md in the run dir → skip publish (warn), still merge.
rm -rf "$ART"; seed_marker; seed_run_dir; rm -f "$ART/${OWNER}-${NAME}/pr-${PR}/runs/20260101T000000Z/gh-review-body.md"
run_clear_hold
assert_false "no_body_no_publish" grep -q '^PUBLISH ' "$CALL_LOG"
assert_true  "no_body_still_merges" grep -q '^MERGE$' "$CALL_LOG"

# 2b. No run dir at all → skip publish (warn), still merge.
rm -rf "$ART"; seed_marker
run_clear_hold
assert_false "no_rundir_no_publish"  grep -q '^PUBLISH ' "$CALL_LOG"
assert_true  "no_rundir_still_merges" grep -q '^MERGE$' "$CALL_LOG"

# 2c. Knob off → no publish, still merge.
rm -rf "$ART"; seed_marker; seed_run_dir
run_clear_hold GC_MPR_CLEAR_HOLD_PUBLISH=0
assert_false "knob_off_no_publish"  grep -q '^PUBLISH ' "$CALL_LOG"
assert_true  "knob_off_still_merges" grep -q '^MERGE$' "$CALL_LOG"

# ── 3. gm-1n9tq: publishing is coupled to the CLEAR, not to the MERGE ─────────
# Every one of these cases returns from complete_auto_merge before the merge. Under
# the old ordering (post_blessed_review as complete_auto_merge's last statement)
# each of them posted NOTHING — observed on gastownhall/gascity#4644, an
# operator-blessed fix-merge that a human had to publish by hand.

# 3a. THE #4644 CASE: fix-merge verdict — publish, do not merge.
rm -rf "$ART"; set_pr_state; seed_marker "fix-merge"; seed_run_dir
run_clear_hold
assert_true  "fixmerge_publishes"       grep -q '^PUBLISH ' "$CALL_LOG"
assert_true  "fixmerge_category"        grep -q 'PUBLISH .*--category fix-merge' "$CALL_LOG"
assert_true  "fixmerge_no_merge_flag"   grep -q 'PUBLISH .*--no-merge' "$CALL_LOG"
assert_false "fixmerge_does_not_merge"  grep -q '^MERGE$' "$CALL_LOG"

# 3b. No verdict recorded on the marker at all — still a clear, still publishes,
#     falling back to the run's own recorded category.
rm -rf "$ART"; set_pr_state; seed_marker ""; seed_run_dir; seed_decision "request-changes"
run_clear_hold
assert_true  "noverdict_publishes"      grep -q '^PUBLISH ' "$CALL_LOG"
assert_true  "noverdict_uses_decision"  grep -q 'PUBLISH .*--category request-changes' "$CALL_LOG"
assert_false "noverdict_does_not_merge" grep -q '^MERGE$' "$CALL_LOG"

# 3c. Head moved since the hold — the verdict is stale so we must not merge, but
#     the human still cleared it, so the review must be posted.
rm -rf "$ART"; set_pr_state OPEN MERGEABLE "NEWHEAD"; seed_marker "auto-merge" "OLDHEAD"; seed_run_dir
run_clear_hold
assert_true  "headmoved_publishes"      grep -q '^PUBLISH ' "$CALL_LOG"
assert_false "headmoved_does_not_merge" grep -q '^MERGE$' "$CALL_LOG"

# 3d. CONFLICTING head — needs a rebase, not a merge; the review still posts.
rm -rf "$ART"; set_pr_state OPEN CONFLICTING; seed_marker; seed_run_dir
run_clear_hold
assert_true  "conflicting_publishes"      grep -q '^PUBLISH ' "$CALL_LOG"
assert_false "conflicting_does_not_merge" grep -q '^MERGE$' "$CALL_LOG"

# 3e. mergeable is neither MERGEABLE nor UNKNOWN — same shape.
rm -rf "$ART"; set_pr_state OPEN BLOCKED; seed_marker; seed_run_dir
run_clear_hold
assert_true  "unmergeable_publishes"      grep -q '^PUBLISH ' "$CALL_LOG"
assert_false "unmergeable_does_not_merge" grep -q '^MERGE$' "$CALL_LOG"

# 3f. Arch-hold-only clear: an EXTERNAL PR has no merge-block marker, so nothing
#     records a verdict. It is still a clear, so it still publishes (from the run's
#     decision) — and it must still never merge, since MB_WAS_ACTIVE is 0.
rm -rf "$ART"; set_pr_state; seed_arch_marker; seed_run_dir; seed_decision "fix-merge"
run_clear_hold
assert_true  "archonly_publishes"        grep -q '^PUBLISH ' "$CALL_LOG"
assert_true  "archonly_category"         grep -q 'PUBLISH .*--category fix-merge' "$CALL_LOG"
assert_false "archonly_does_not_merge"   grep -q '^MERGE$' "$CALL_LOG"

# 3g. THE GATE. Nothing was cleared (no active hold) → post NOTHING. This is the
#     half of the operator's rule that already worked and must keep working: a
#     still-held PR never surfaces its judgment.
rm -rf "$ART"; set_pr_state; seed_run_dir; seed_decision "fix-merge"
run_clear_hold
assert_false "nothing_cleared_no_publish" grep -q '^PUBLISH ' "$CALL_LOG"
assert_false "nothing_cleared_no_merge"   grep -q '^MERGE$' "$CALL_LOG"

# 3h. A verdict publish-review cannot post from a clear (close-superseded needs a
#     --superseded-by we do not have) → skip cleanly, say why, still exit 0.
rm -rf "$ART"; set_pr_state; seed_marker "close-superseded"; seed_run_dir
run_clear_hold
rc=$?
assert_false "unpostable_no_publish" grep -q '^PUBLISH ' "$CALL_LOG"
assert_true  "unpostable_explains"   grep -q 'not publishable from a clear' "$ROOT/out.txt"
if [[ "$rc" -eq 0 ]]; then record_pass "unpostable_exit_zero"
else record_fail "unpostable_exit_zero" "clear-hold exited $rc"; fi

# 3i. The two knobs are independent: turning the MERGE off must not silence the
#     REVIEW. Under the old ordering GC_MPR_CLEAR_HOLD_AUTOMERGE=0 returned from
#     complete_auto_merge's first line and took publishing down with it.
rm -rf "$ART"; set_pr_state; seed_marker; seed_run_dir
run_clear_hold GC_MPR_CLEAR_HOLD_AUTOMERGE=0
assert_true  "automerge_off_publishes"      grep -q '^PUBLISH ' "$CALL_LOG"
assert_false "automerge_off_does_not_merge" grep -q '^MERGE$' "$CALL_LOG"

# Restore the default PR state for anything added after this block.
set_pr_state

# ── 4. CONTRACT: static wiring ────────────────────────────────────────────────
assert_true "references_publish_review" grep -q 'publish-review.sh' "$CLEAR_HOLD"
assert_true "posts_before_merge_comment" grep -q 'post_blessed_review' "$CLEAR_HOLD"
assert_true "has_publish_knob"          grep -q 'GC_MPR_CLEAR_HOLD_PUBLISH' "$CLEAR_HOLD"
# The post must be invoked from the top-level clear path — after post_blessed_review
# is defined and before complete_auto_merge is even defined — and gated on
# cleared_any. Anchoring on that REGION rather than grepping the whole file matters:
# `cleared_any == "1"` also guards the trailing "done." line, so a whole-file grep
# passes against the pre-fix script and proves nothing.
clear_path_region="$(awk '
    /^post_blessed_review\(\) \{/ { inf = 1 }
    inf && /^\}/                  { inf = 0; seen = 1; next }
    seen && /^complete_auto_merge\(\) \{/ { exit }
    seen                          { print }
' "$CLEAR_HOLD")"
assert_true "post_invoked_from_clear_path" grep -q 'post_blessed_review' <<<"$clear_path_region"
assert_true "post_gated_on_cleared_any"    grep -q 'cleared_any' <<<"$clear_path_region"
if awk '/^complete_auto_merge\(\) \{/,/^\}/' "$CLEAR_HOLD" | grep -q 'post_blessed_review'; then
    record_fail "post_not_inside_complete_auto_merge" "post_blessed_review is still called inside complete_auto_merge"
else record_pass "post_not_inside_complete_auto_merge"; fi

echo "[test-clear-hold-publishes-review] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
