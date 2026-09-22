#!/usr/bin/env bash
#
# test-stale-cr-reconcile.sh — unit tests for scripts/stale-cr-reconcile.sh
# (gm-h1g5y FIX #2). Reconcile an ADDRESSED stale human CHANGES_REQUESTED.
#
# Hermetic: fake gh + fake gc on PATH; the per-concern verifier is injected via
# GC_MPR_STALE_CR_VERIFY_CMD (no qwen / no network). Each case constructs a
# run-dir (review-decision.json + metadata.json) and asserts the emitted
# stale-cr-reconcile.json plus the gh/gc invocation logs.
#
# Safety properties under test:
#   - default mode `surface` mails mayor and writes NOTHING to the PR
#   - only a per-concern "yes" triggers any action; no/uncertain/error → recorded
#   - acknowledge is deduped by an invisible marker (no re-spam on re-push)
#   - dismiss is hard-gated (maintained repo, not our/author's review) and
#     downgrades to surface when a gate fails
#   - dismiss additionally requires gate_outcome=proceed: a candidate that is
#     itself "yes" is still blocked while a sibling stale CR on the same PR
#     is unresolved (hold or drop) — gm-j46u9o. acknowledge is unaffected.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/stale-cr-reconcile.sh"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
FAKE_GC_BIN="$TEST_DIR/lib/fake-gc.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
F0=0; begin() { F0=$fail; }; end() { [[ "$fail" -eq "$F0" ]] && ok "$1" || true; }

ROOT="$(mpr_test_tmpdir)"

REVIEWER="human-reviewer"
CR_COMMIT="cafe0001"
HEAD="beef0002"
REVIEW_ID="987654"

# A second, independent reviewer/commit/review-id for the multi-candidate gate
# tests (15-19, gm-j46u9o). Deliberately not a prefix/suffix of REVIEWER so a
# `grep "@$REVIEWER "` in the discriminating verify scripts below can't
# cross-match the other candidate's line.
REVIEWER2="second-reviewer"
CR_COMMIT2="cafe0002"
REVIEW_ID2="987655"

# Build a run dir. $1=category $2=is_maintained(true|false) $3=author_login
mk_run_dir() {
    local category="$1" maintained="$2" author="${3:-contributor}"
    local d; d="$(mktemp -d "$ROOT/run.XXXXXX")"
    jq -n --arg cat "$category" --arg m "$maintained" --arg a "$author" \
          --arg rev "$REVIEWER" --arg c "$CR_COMMIT" '
        {category:$cat, repo:"test-owner/test-repo", pr_number:4242, author_login:$a,
         repo_policy:{is_maintained_repo:($m=="true")},
         out_of_diff:{stale_reviews:[{author:$rev, state:"CHANGES_REQUESTED",
                                      submittedAt:"2026-06-01T00:00:00Z", commit:$c}]}}' \
        > "$d/review-decision.json"
    jq -n --arg h "$HEAD" '{headRefOid:$h, title:"a test PR",
        url:"https://github.com/test-owner/test-repo/pull/4242"}' > "$d/metadata.json"
    printf '%s' "$d"
}

# Same, but with TWO stale CR candidates (REVIEWER/CR_COMMIT and
# REVIEWER2/CR_COMMIT2) — for the gate-vs-per-candidate tests. $3=parent dir
# (default $ROOT; the gate-outcome tests pass an isolated one so prior sibling
# run-dirs from earlier/later cases sharing $ROOT can't skew prior_runs).
mk_run_dir_2cr() {
    local category="$1" maintained="$2" parent="${3:-$ROOT}" author="${4:-contributor}"
    local d; d="$(mktemp -d "$parent/run.XXXXXX")"
    jq -n --arg cat "$category" --arg m "$maintained" --arg a "$author" \
          --arg r1 "$REVIEWER" --arg c1 "$CR_COMMIT" \
          --arg r2 "$REVIEWER2" --arg c2 "$CR_COMMIT2" '
        {category:$cat, repo:"test-owner/test-repo", pr_number:4242, author_login:$a,
         repo_policy:{is_maintained_repo:($m=="true")},
         out_of_diff:{stale_reviews:[
             {author:$r1, state:"CHANGES_REQUESTED", submittedAt:"2026-06-01T00:00:00Z", commit:$c1},
             {author:$r2, state:"CHANGES_REQUESTED", submittedAt:"2026-06-01T00:05:00Z", commit:$c2}
         ]}}' \
        > "$d/review-decision.json"
    jq -n --arg h "$HEAD" '{headRefOid:$h, title:"a test PR",
        url:"https://github.com/test-owner/test-repo/pull/4242"}' > "$d/metadata.json"
    printf '%s' "$d"
}

# A REST reviews payload that matches the stale CR (author + commit) with an id+body.
reviews_payload() {
    jq -nc --arg id "$REVIEW_ID" --arg u "$REVIEWER" --arg c "$CR_COMMIT" \
        '[{id:($id|tonumber), user:{login:$u}, state:"CHANGES_REQUESTED",
           commit_id:$c, submitted_at:"2026-06-01T00:00:00Z",
           body:"Please rename foo to bar and add a test."}]'
}

# Same, with both candidates' reviews present (for mk_run_dir_2cr cases).
reviews_payload_2cr() {
    jq -nc --arg id1 "$REVIEW_ID" --arg u1 "$REVIEWER" --arg c1 "$CR_COMMIT" \
           --arg id2 "$REVIEW_ID2" --arg u2 "$REVIEWER2" --arg c2 "$CR_COMMIT2" \
        '[{id:($id1|tonumber), user:{login:$u1}, state:"CHANGES_REQUESTED",
           commit_id:$c1, submitted_at:"2026-06-01T00:00:00Z",
           body:"Please rename foo to bar and add a test."},
          {id:($id2|tonumber), user:{login:$u2}, state:"CHANGES_REQUESTED",
           commit_id:$c2, submitted_at:"2026-06-01T00:05:00Z",
           body:"Also please add docs."}]'
}

# An isolated parent dir containing ONLY the run dir the caller creates next —
# forces prior_runs==0 in the fail-closed gate. Must NOT be $ROOT, which
# accumulates a sibling run-dir from every other case in this file.
isolated_empty_parent() { mpr_test_tmpdir "iso-empty"; }

# An isolated parent pre-seeded with one sibling directory — forces
# prior_runs>=1 in the gate, deterministically (not by relying on how many
# other cases happened to share $ROOT before this one ran).
isolated_parent_with_sibling() {
    local p; p="$(mpr_test_tmpdir "iso-sib")"
    mkdir -p "$p/prior-run"
    printf '%s' "$p"
}

# --- discriminating verify scripts for the multi-candidate gate tests -------
# PASS 1 invokes the verify command once per candidate, piping that
# candidate's own prompt (which names its reviewer as "@$REVIEWER ...") on
# stdin. These scripts grep for which reviewer is being verified this call
# and answer per-candidate, so one run_reconcile call can exercise "R1 yes,
# R2 unresolved" — the exact shape gm-j46u9o's fix is about.
VERIFY_2CR_YES_NO_SCRIPT="$(mpr_test_tmpfile verify)"
cat > "$VERIFY_2CR_YES_NO_SCRIPT" <<EOF
prompt="\$(cat)"
if grep -q "@$REVIEWER " <<<"\$prompt"; then
    printf '## Addressed\nyes\n\n## Reasoning\nfoo renamed to bar.\n'
else
    printf '## Addressed\nno\n\n## Reasoning\nnot done.\n'
fi
EOF
VERIFY_2CR_YES_NO="bash '$VERIFY_2CR_YES_NO_SCRIPT'"

VERIFY_2CR_YES_UNCERTAIN_SCRIPT="$(mpr_test_tmpfile verify)"
cat > "$VERIFY_2CR_YES_UNCERTAIN_SCRIPT" <<EOF
prompt="\$(cat)"
if grep -q "@$REVIEWER " <<<"\$prompt"; then
    printf '## Addressed\nyes\n\n## Reasoning\nfoo renamed to bar.\n'
else
    printf '## Addressed\nuncertain\n'
fi
EOF
VERIFY_2CR_YES_UNCERTAIN="bash '$VERIFY_2CR_YES_UNCERTAIN_SCRIPT'"

VERIFY_2CR_ALL_YES_SCRIPT="$(mpr_test_tmpfile verify)"
cat > "$VERIFY_2CR_ALL_YES_SCRIPT" <<'EOF'
cat >/dev/null
printf '## Addressed\nyes\n\n## Reasoning\nfoo renamed to bar.\n'
EOF
VERIFY_2CR_ALL_YES="bash '$VERIFY_2CR_ALL_YES_SCRIPT'"

# run_reconcile MODE RUNDIR VERIFY_CMD [extra env...] -> sets LOG/GCLOG/DISMISS/RC
DEFAULT_COMPARE_FILES='[{"filename":"x.py","status":"modified","patch":"@@ -1 +1 @@\n-foo\n+bar"}]'
DEFAULT_PR_FILES='[{"filename":"x.py"}]'
run_reconcile() {
    local mode="$1" run_dir="$2" verify="$3"
    local bin; bin="$(mktemp -d "$ROOT/bin.XXXXXX")"
    ln -s "$FAKE_GH_BIN" "$bin/gh"; ln -s "$FAKE_GC_BIN" "$bin/gc"
    LOG="$run_dir/_gh.log"; : > "$LOG"
    GCLOG="$run_dir/_gc.log"; : > "$GCLOG"
    BODYLOG="$run_dir/_body.log"; : > "$BODYLOG"
    DISMISS="$run_dir/_dismiss.log"; : > "$DISMISS"
    RUN_DIR="$run_dir"
    # NOTE: the JSON defaults are pulled from plain variables (not inlined as
    # literal `${VAR:-[{...}]}` text) on purpose — bash's ${VAR:-word} scans
    # `word` for the first bare `}` without depth-counting literal `{`/`}`
    # pairs, so an inline default containing its own `{...}` gets truncated
    # there and leaks trailing text (e.g. `]}`) into the value. Keeping the
    # defaults in $DEFAULT_* avoids putting any literal brace inside `${...}`.
    local compare_files="${CASE_COMPARE_FILES:-$DEFAULT_COMPARE_FILES}"
    local pr_files="${CASE_PR_FILES:-$DEFAULT_PR_FILES}"
    PATH="$bin:$PATH" \
    FAKE_GH_LOG="$LOG" FAKE_GC_LOG="$GCLOG" FAKE_GH_BODY_LOG="$BODYLOG" FAKE_GH_DISMISS_LOG="$DISMISS" \
    FAKE_GH_USER="mpr-bot" \
    FAKE_GH_REVIEWS="${CASE_REVIEWS:-$(reviews_payload)}" \
    FAKE_GH_COMMENTS="${CASE_COMMENTS:-[]}" \
    FAKE_GH_REVIEW_COMMENTS="[]" \
    FAKE_GH_COMPARE_FILES="$compare_files" \
    FAKE_GH_PR_FILES="$pr_files" \
    GC_MPR_STALE_CR_RECONCILE="$mode" \
    GC_MPR_STALE_CR_VERIFY_CMD="$verify" \
    bash "$SCRIPT" "$run_dir" >"$run_dir/_out.txt" 2>&1
    RC=$?
}

j()      { jq -r "$1" "$RUN_DIR/stale-cr-reconcile.json" 2>/dev/null; }
gh_has() { grep -qE "$1" "$LOG"; }
gc_has() { grep -qE "$1" "$GCLOG"; }
VERIFY_YES='printf "## Addressed\nyes\n\n## Per-concern\n- rename — addressed\n\n## Reasoning\nfoo renamed to bar.\n"'
VERIFY_NO='printf "## Addressed\nno\n\n## Reasoning\nnot done.\n"'
VERIFY_UNCERTAIN='printf "## Addressed\nuncertain\n"'
VERIFY_ERR='exit 1'
reset_case() { CASE_REVIEWS=""; CASE_COMMENTS=""; CASE_COMPARE_FILES=""; CASE_PR_FILES=""; }

# ---------------- 1: off → disabled, no action ----------------
reset_case; begin
d="$(mk_run_dir auto-merge true)"; run_reconcile off "$d" "$VERIFY_YES"
[[ "$RC" -eq 0 ]] || bad "1-off" "exit $RC"
[[ "$(j .status)" == "disabled" ]] || bad "1-off" "status=$(j .status) want disabled"
! gh_has '^gh pr' || bad "1-off" "off must not touch the PR"
! gc_has 'mail send' || bad "1-off" "off must not mail"
end "1-off"

# ---------------- 2: not approve-class → no-op ----------------
reset_case; begin
d="$(mk_run_dir request-changes true)"; run_reconcile surface "$d" "$VERIFY_YES"
[[ "$(j .status)" == "not-approve-class" ]] || bad "2-not-approve" "status=$(j .status)"
! gc_has 'mail send' || bad "2-not-approve" "should not mail on request-changes"
end "2-not-approve"

# ---------------- 3: no stale CR → no-op ----------------
reset_case; begin
d="$(mk_run_dir auto-merge true)"
jq '.out_of_diff.stale_reviews=[]' "$d/review-decision.json" > "$d/rd.tmp" && mv "$d/rd.tmp" "$d/review-decision.json"
run_reconcile surface "$d" "$VERIFY_YES"
[[ "$(j .status)" == "no-stale-cr" ]] || bad "3-no-stale" "status=$(j .status)"
end "3-no-stale"

# ---------------- 4: surface + addressed=yes → mail mayor, NO PR write ----------------
reset_case; begin
d="$(mk_run_dir auto-merge true)"; run_reconcile surface "$d" "$VERIFY_YES"
[[ "$(j .status)" == "completed" ]] || bad "4-surface-yes" "status=$(j .status)"
[[ "$(j '.candidates[0].addressed')" == "yes" ]] || bad "4-surface-yes" "addressed=$(j '.candidates[0].addressed')"
[[ "$(j '.candidates[0].action')" == "surfaced" ]] || bad "4-surface-yes" "action=$(j '.candidates[0].action') want surfaced"
gc_has 'mail send mayor' || bad "4-surface-yes" "surface must mail mayor"
! gh_has '^gh pr comment' || bad "4-surface-yes" "surface must NOT comment on the PR"
! gh_has 'dismissals' || bad "4-surface-yes" "surface must NOT dismiss"
[[ "$(cat "$DISMISS")" == "" ]] || bad "4-surface-yes" "no dismissal expected"
end "4-surface-yes"

# ---------------- 5: surface + addressed=no → recorded, no mail/PR write ----------------
reset_case; begin
d="$(mk_run_dir auto-merge true)"; run_reconcile surface "$d" "$VERIFY_NO"
[[ "$(j '.candidates[0].addressed')" == "no" ]] || bad "5-surface-no" "addressed=$(j '.candidates[0].addressed')"
[[ "$(j '.candidates[0].action')" == "recorded" ]] || bad "5-surface-no" "action=$(j '.candidates[0].action') want recorded"
! gc_has 'mail send' || bad "5-surface-no" "no mail when nothing addressed"
end "5-surface-no"

# ---------------- 6: acknowledge + yes → comment posted (with marker) + mail ----------------
reset_case; begin
d="$(mk_run_dir auto-merge true)"; run_reconcile acknowledge "$d" "$VERIFY_YES"
[[ "$(j '.candidates[0].action')" == "acknowledged" ]] || bad "6-ack-yes" "action=$(j '.candidates[0].action') want acknowledged"
gh_has '^gh pr comment' || bad "6-ack-yes" "acknowledge should post a comment"
grep -q "mpr-stale-cr-ack reviewer=$REVIEWER commit=$CR_COMMIT" "$BODYLOG" || bad "6-ack-yes" "ack marker missing from comment"
gc_has 'mail send mayor' || bad "6-ack-yes" "acknowledge should also mail mayor"
! gh_has 'dismissals' || bad "6-ack-yes" "acknowledge must not dismiss"
end "6-ack-yes"

# ---------------- 7: acknowledge + yes + already-acked → no new comment ----------------
reset_case; begin
CASE_COMMENTS="$(jq -nc --arg r "$REVIEWER" --arg c "$CR_COMMIT" \
    '[{body:("earlier\n<!-- mpr-stale-cr-ack reviewer=\($r) commit=\($c) -->")}]')"
d="$(mk_run_dir auto-merge true)"; run_reconcile acknowledge "$d" "$VERIFY_YES"
[[ "$(j '.candidates[0].action')" == "already-acknowledged" ]] || bad "7-ack-dedup" "action=$(j '.candidates[0].action') want already-acknowledged"
! gh_has '^gh pr comment' || bad "7-ack-dedup" "must not re-post an acknowledgment"
end "7-ack-dedup"

# ---------------- 8: dismiss + yes + maintained + not-self → dismissed ----------------
reset_case; begin
d="$(mk_run_dir auto-merge true)"; run_reconcile dismiss "$d" "$VERIFY_YES"
[[ "$(j '.candidates[0].action')" == "dismissed" ]] || bad "8-dismiss-yes" "action=$(j '.candidates[0].action') want dismissed"
gh_has "reviews/$REVIEW_ID/dismissals" || bad "8-dismiss-yes" "dismiss API not called"
grep -q "$REVIEW_ID" "$DISMISS" || bad "8-dismiss-yes" "dismissed review id not logged"
gh_has '^gh pr comment' || bad "8-dismiss-yes" "dismiss should also post the ack comment"
end "8-dismiss-yes"

# ---------------- 9: dismiss + yes but NOT maintained → downgrade to surfaced ----------------
reset_case; begin
d="$(mk_run_dir auto-merge false)"; run_reconcile dismiss "$d" "$VERIFY_YES"
[[ "$(j '.candidates[0].action')" == "surfaced" ]] || bad "9-dismiss-nonmaintained" "action=$(j '.candidates[0].action') want surfaced"
! gh_has 'dismissals' || bad "9-dismiss-nonmaintained" "must NOT dismiss on a non-maintained repo"
[[ "$(cat "$DISMISS")" == "" ]] || bad "9-dismiss-nonmaintained" "no dismissal expected"
end "9-dismiss-nonmaintained"

# ---------------- 10: dismiss + uncertain → no action (recorded) ----------------
reset_case; begin
d="$(mk_run_dir auto-merge true)"; run_reconcile dismiss "$d" "$VERIFY_UNCERTAIN"
[[ "$(j '.candidates[0].addressed')" == "uncertain" ]] || bad "10-uncertain" "addressed=$(j '.candidates[0].addressed')"
[[ "$(j '.candidates[0].action')" == "recorded" ]] || bad "10-uncertain" "action=$(j '.candidates[0].action') want recorded"
! gh_has 'dismissals' || bad "10-uncertain" "uncertain must not dismiss"
! gc_has 'mail send' || bad "10-uncertain" "uncertain must not mail"
end "10-uncertain"

# ---------------- 11: verify error → conservative uncertain, no action ----------------
reset_case; begin
d="$(mk_run_dir auto-merge true)"; run_reconcile dismiss "$d" "$VERIFY_ERR"
[[ "$(j '.candidates[0].addressed')" == "uncertain" ]] || bad "11-verify-error" "addressed=$(j '.candidates[0].addressed') want uncertain"
[[ "$(j '.candidates[0].verify_status')" == "error" ]] || bad "11-verify-error" "verify_status=$(j '.candidates[0].verify_status') want error"
! gh_has 'dismissals' || bad "11-verify-error" "verify error must not dismiss"
end "11-verify-error"

# ---------------- 12: self-review (reviewer == authed user) → not dismissed ----------------
reset_case; begin
# Make the stale review authored by us (mpr-bot) — we must never dismiss our own.
CASE_REVIEWS="$(jq -nc --arg id "$REVIEW_ID" --arg c "$CR_COMMIT" \
    '[{id:($id|tonumber), user:{login:"mpr-bot"}, state:"CHANGES_REQUESTED", commit_id:$c,
       submitted_at:"2026-06-01T00:00:00Z", body:"self"}]')"
d="$(mk_run_dir auto-merge true)"
jq '.out_of_diff.stale_reviews[0].author="mpr-bot"' "$d/review-decision.json" > "$d/rd.tmp" && mv "$d/rd.tmp" "$d/review-decision.json"
run_reconcile dismiss "$d" "$VERIFY_YES"
[[ "$(j '.candidates[0].action')" == "surfaced" ]] || bad "12-self-review" "action=$(j '.candidates[0].action') want surfaced (refuse self-dismiss)"
! gh_has 'dismissals' || bad "12-self-review" "must not dismiss our own review"
end "12-self-review"

# ---------------- 13: since-diff scoped to the PR's own files (gm-w5d64v) ----------------
# Simulates a contributor merging main into their branch after the review: the
# raw compare balloons in a file the PR never touched. The fix must drop it,
# so only the PR's own file reaches the verify prompt.
reset_case; begin
CASE_COMPARE_FILES='[{"filename":"keep.py","status":"modified","patch":"@@ -1 +1 @@\n-old\n+PRFIX_MARKER"},{"filename":"unrelated-from-main.py","status":"modified","patch":"MAIN_BALLOON_MARKER"}]'
CASE_PR_FILES='[{"filename":"keep.py"}]'
d="$(mk_run_dir auto-merge true)"
run_reconcile surface "$d" "tee '$d/_prompt_seen.txt' >/dev/null; $VERIFY_YES"
grep -q "PRFIX_MARKER" "$d/_prompt_seen.txt" || bad "13-scoped" "the PR's own since-diff is missing from the verify prompt"
! grep -q "MAIN_BALLOON_MARKER" "$d/_prompt_seen.txt" || bad "13-scoped" "a file outside the PR leaked into the verify prompt"
end "13-scoped"

# ---------------- 14: since-diff too large even after scoping -> uncertain, model never called (gm-w5d64v) ----------------
reset_case; begin
big_patch="$(printf 'x%.0s' $(seq 1 25000))"
CASE_COMPARE_FILES="$(jq -nc --arg p "$big_patch" '[{filename:"keep.py", status:"modified", patch:$p}]')"
CASE_PR_FILES='[{"filename":"keep.py"}]'
d="$(mk_run_dir auto-merge true)"
run_reconcile surface "$d" "echo CALLED >> '$d/_verify_called.log'; $VERIFY_YES"
[[ "$(j '.candidates[0].verify_status')" == "too-large" ]] || bad "14-too-large" "verify_status=$(j '.candidates[0].verify_status') want too-large"
[[ "$(j '.candidates[0].addressed')" == "uncertain" ]] || bad "14-too-large" "addressed=$(j '.candidates[0].addressed') want uncertain"
[[ "$(j '.candidates[0].action')" == "recorded" ]] || bad "14-too-large" "action=$(j '.candidates[0].action') want recorded"
[[ ! -f "$d/_verify_called.log" ]] || bad "14-too-large" "verify model must NOT be invoked when the diff is too large"
! gc_has 'mail send' || bad "14-too-large" "too-large/uncertain must not mail"
end "14-too-large"

# ---------------- 15: dismiss-on-proceed multi-candidate → both dismissed (gm-j46u9o) ----------------
# Two stale CRs, BOTH verify "yes" → gate_outcome=proceed → dismiss may act on
# both, individually, exactly like the single-candidate case 8.
reset_case; begin
CASE_REVIEWS="$(reviews_payload_2cr)"
d="$(mk_run_dir_2cr auto-merge true)"; run_reconcile dismiss "$d" "$VERIFY_2CR_ALL_YES"
[[ "$(j '.gate_outcome')" == "proceed" ]] || bad "15-dismiss-proceed-multi" "gate_outcome=$(j '.gate_outcome') want proceed"
[[ "$(j '.candidates[0].action')" == "dismissed" ]] || bad "15-dismiss-proceed-multi" "candidate0 action=$(j '.candidates[0].action') want dismissed"
[[ "$(j '.candidates[1].action')" == "dismissed" ]] || bad "15-dismiss-proceed-multi" "candidate1 action=$(j '.candidates[1].action') want dismissed"
gh_has "reviews/$REVIEW_ID/dismissals" || bad "15-dismiss-proceed-multi" "candidate0 dismiss API not called"
gh_has "reviews/$REVIEW_ID2/dismissals" || bad "15-dismiss-proceed-multi" "candidate1 dismiss API not called"
grep -q "$REVIEW_ID" "$DISMISS" || bad "15-dismiss-proceed-multi" "candidate0 review id not logged as dismissed"
grep -q "$REVIEW_ID2" "$DISMISS" || bad "15-dismiss-proceed-multi" "candidate1 review id not logged as dismissed"
end "15-dismiss-proceed-multi"

# ---------------- 16: no-dismiss-on-hold multi-candidate (gm-j46u9o) ----------------
# R1 verifies yes, R2 verifies no; mpr already engaged this PR (sibling run-dir
# forces prior_runs>=1) → gate_outcome=hold. The bug this fixes: R1's OWN
# verdict is "yes", but it must NOT be dismissed while R2 is unresolved.
reset_case; begin
parent="$(isolated_parent_with_sibling)"
CASE_REVIEWS="$(reviews_payload_2cr)"
d="$(mk_run_dir_2cr auto-merge true "$parent")"; run_reconcile dismiss "$d" "$VERIFY_2CR_YES_NO"
[[ "$(j '.gate_outcome')" == "hold" ]] || bad "16-no-dismiss-on-hold" "gate_outcome=$(j '.gate_outcome') want hold"
[[ "$(j '.candidates[0].addressed')" == "yes" ]] || bad "16-no-dismiss-on-hold" "candidate0 addressed=$(j '.candidates[0].addressed') want yes"
[[ "$(j '.candidates[0].action')" == "surfaced" ]] || bad "16-no-dismiss-on-hold" "candidate0 action=$(j '.candidates[0].action') want surfaced (gate must block its own-yes dismiss)"
[[ "$(j '.candidates[0].action_detail')" == *"gate_outcome=hold"* ]] || bad "16-no-dismiss-on-hold" "action_detail=$(j '.candidates[0].action_detail') missing gate_outcome=hold"
[[ "$(j '.candidates[1].addressed')" == "no" ]] || bad "16-no-dismiss-on-hold" "candidate1 addressed=$(j '.candidates[1].addressed') want no"
[[ "$(j '.candidates[1].action')" == "recorded" ]] || bad "16-no-dismiss-on-hold" "candidate1 action=$(j '.candidates[1].action') want recorded"
! gh_has 'dismissals' || bad "16-no-dismiss-on-hold" "must NOT dismiss while a sibling stale CR is unresolved and gate=hold"
[[ "$(cat "$DISMISS")" == "" ]] || bad "16-no-dismiss-on-hold" "no dismissal expected"
end "16-no-dismiss-on-hold"

# ---------------- 17: no-dismiss-on-drop multi-candidate (gm-j46u9o) ----------------
# R1 verifies yes, R2 verifies no; mpr has NEVER engaged this PR (fresh, empty
# parent forces prior_runs==0, and neither reviewer is our own account) →
# gate_outcome=drop. R1's "yes" must still not be dismissed.
reset_case; begin
parent="$(isolated_empty_parent)"
CASE_REVIEWS="$(reviews_payload_2cr)"
d="$(mk_run_dir_2cr auto-merge true "$parent")"; run_reconcile dismiss "$d" "$VERIFY_2CR_YES_NO"
[[ "$(j '.gate_outcome')" == "drop" ]] || bad "17-no-dismiss-on-drop" "gate_outcome=$(j '.gate_outcome') want drop"
[[ "$(j '.candidates[0].action')" == "surfaced" ]] || bad "17-no-dismiss-on-drop" "candidate0 action=$(j '.candidates[0].action') want surfaced"
[[ "$(j '.candidates[0].action_detail')" == *"gate_outcome=drop"* ]] || bad "17-no-dismiss-on-drop" "action_detail=$(j '.candidates[0].action_detail') missing gate_outcome=drop"
! gh_has 'dismissals' || bad "17-no-dismiss-on-drop" "must NOT dismiss when mpr never engaged this PR"
[[ "$(cat "$DISMISS")" == "" ]] || bad "17-no-dismiss-on-drop" "no dismissal expected"
end "17-no-dismiss-on-drop"

# ---------------- 18: no-dismiss-on-uncertain multi-candidate (gm-j46u9o) ----------------
# Same shape as 16, but R2 verifies "uncertain" rather than an outright "no" —
# still unresolved, still gate=hold, still must not dismiss R1.
reset_case; begin
parent="$(isolated_parent_with_sibling)"
CASE_REVIEWS="$(reviews_payload_2cr)"
d="$(mk_run_dir_2cr auto-merge true "$parent")"; run_reconcile dismiss "$d" "$VERIFY_2CR_YES_UNCERTAIN"
[[ "$(j '.gate_outcome')" == "hold" ]] || bad "18-no-dismiss-on-uncertain" "gate_outcome=$(j '.gate_outcome') want hold"
[[ "$(j '.candidates[1].addressed')" == "uncertain" ]] || bad "18-no-dismiss-on-uncertain" "candidate1 addressed=$(j '.candidates[1].addressed') want uncertain"
[[ "$(j '.candidates[0].action')" == "surfaced" ]] || bad "18-no-dismiss-on-uncertain" "candidate0 action=$(j '.candidates[0].action') want surfaced"
! gh_has 'dismissals' || bad "18-no-dismiss-on-uncertain" "must NOT dismiss while a sibling stale CR is uncertain"
end "18-no-dismiss-on-uncertain"

# ---------------- 19: acknowledge unaffected by the gate (gm-j46u9o scope check) ----------------
# Same R1=yes/R2=no shape forced to gate_outcome=drop — but MODE=acknowledge,
# which this ruling does NOT touch: it posts a comment and changes no review
# state, so it stays gated per-candidate exactly as before. Proves the fix is
# scoped to `dismiss` only.
reset_case; begin
parent="$(isolated_empty_parent)"
CASE_REVIEWS="$(reviews_payload_2cr)"
d="$(mk_run_dir_2cr auto-merge true "$parent")"; run_reconcile acknowledge "$d" "$VERIFY_2CR_YES_NO"
[[ "$(j '.gate_outcome')" == "drop" ]] || bad "19-acknowledge-unaffected" "gate_outcome=$(j '.gate_outcome') want drop (test setup should force non-proceed)"
[[ "$(j '.candidates[0].action')" == "acknowledged" ]] || bad "19-acknowledge-unaffected" "candidate0 action=$(j '.candidates[0].action') want acknowledged (gate must not gate acknowledge)"
grep -q "mpr-stale-cr-ack reviewer=$REVIEWER commit=$CR_COMMIT" "$BODYLOG" || bad "19-acknowledge-unaffected" "ack marker missing from comment"
[[ "$(j '.candidates[1].action')" == "recorded" ]] || bad "19-acknowledge-unaffected" "candidate1 action=$(j '.candidates[1].action') want recorded"
! gh_has 'dismissals' || bad "19-acknowledge-unaffected" "acknowledge must never dismiss"
end "19-acknowledge-unaffected"


# ---------------- 20: empty since-diff gets an explicit marker, not a blank section (gm-j46u9o item 3) ----------------
# Same "merge main into branch" shape as 13, but the PR's OWN file was never
# touched by any commit since the review (only unrelated upstream churn was).
# The scoped since-diff is legitimately empty — but the old prompt just ended
# at the "CHANGES SINCE" header with nothing under it, which the verify model
# read as broken/missing data (uncertain) rather than "confirmed: nothing
# relevant changed" (a real production case: PR #5116, 2026-09-21). The
# prompt must say so explicitly instead of going silent.
reset_case; begin
CASE_COMPARE_FILES='[{"filename":"unrelated-from-main.py","status":"modified","patch":"MAIN_BALLOON_MARKER"}]'
CASE_PR_FILES='[{"filename":"keep.py"}]'
d="$(mk_run_dir auto-merge true)"
run_reconcile surface "$d" "tee '$d/_prompt_seen.txt' >/dev/null; $VERIFY_YES"
grep -q "none — no file this PR currently touches has changed since the reviewed commit" "$d/_prompt_seen.txt" \
    || bad "20-empty-since-marker" "expected explicit 'none' marker missing from verify prompt"
! grep -q "MAIN_BALLOON_MARKER" "$d/_prompt_seen.txt" || bad "20-empty-since-marker" "unrelated file leaked into the verify prompt"
! grep -q '^--- ' "$d/_prompt_seen.txt" || bad "20-empty-since-marker" "a patch hunk marker appeared despite an empty since-diff"
end "20-empty-since-marker"

echo "[test-stale-cr-reconcile] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
