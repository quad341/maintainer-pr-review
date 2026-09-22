#!/usr/bin/env bash
#
# test-human-hold-blocks-merge.sh — gm-nua2l: an OPEN human-hold on one of OUR OWN
# PRs must BLOCK merge, not just notify. Also covers gm-y4gs6z: independent of that
# our-own-PR-scoped block, ANY held PR (contributor or ours) must have any
# GitHub-native auto-merge OUR OWN pipeline itself had armed retracted.
#
# Layers, mirroring test-hold-notice-dedup.sh / test-docs-render-revalidate.sh:
#   1.  UNIT — the pure merge-block marker lifecycle (hold-notice-lib.sh), driven in
#       a tmpdir: path shape, set->active, first_blocked_ts preserved, head refreshed,
#       clear + idempotent clear.
#   1b. UNIT — the marker carries the synthesis verdict (gm-0yv9h): recorded by the
#       5th arg, preserved when the arg is empty, overwritten when non-empty.
#   2.  FUNCTIONAL — a clear-hold command round-trip (set marker -> clear-hold removes
#       it, resets the notice, exit 0; idempotent on a clean PR; usage errors).
#   2b. FUNCTIONAL — clear-hold COMPLETES the blessed merge (gm-0yv9h) with gh stubbed:
#       an auto-merge verdict on a current+mergeable head merges (+ marker cleared);
#       fix-merge, a moved head, the kill-switch, and a repo whose policy disallows
#       auto-merge each do NOT merge; a blocked immediate merge falls back to --auto.
#   2c. FUNCTIONAL — clear-hold RELEASES the order-queue entry (gm-nbtvc): a clear
#       that does not itself complete/arm a merge drops state["prs"][key] so a
#       blessed, unchanged head is re-picked instead of staying terminal forever;
#       a clear that DOES complete or arm a merge leaves the entry alone (racing
#       a re-pick against GitHub landing the PR could re-arm the just-cleared
#       hold); an arch-hold-only clear releases too; an unseen PR is a no-op.
#   2d. FUNCTIONAL — escalate_to_human_hold DISARMS a pending native auto-merge on
#       a CONTRIBUTOR PR too, not just our own (gm-y4gs6z): sliced out of run-pr.sh
#       (as test-ci-hold-routing.sh does), but with ci-gate-lib.sh ALSO sourced so
#       is_our_own_pr and mpr_disarm_pending_merge both run for real (not stubbed)
#       and gh routed through fake-gh.sh — a fork/contributor PR still gets
#       `gh pr merge --disable-auto` + the merge-queued label removed, while the
#       is_our_own_pr-scoped marker correctly stays UNSET; an our-own PR gets both.
#   3.  CONTRACT — static greps that escalate_to_human_hold sets the merge-block
#       marker + records the verdict (gated on is_our_own_pr + the kill-switch,
#       marker only) and unconditionally disarms native auto-merge (gm-y4gs6z, NOT
#       gated on is_our_own_pr); both merge chokepoints consult the marker;
#       clear-hold completes the merge from the recorded verdict (gated,
#       policy-aware); the shared disarm helper (ci-gate-lib.sh) and its call sites
#       in publish-review.sh's request-changes/close-superseded arms are wired; and
#       it's all registered. Also covers gm-3vt6bq: both re-assertion call sites
#       derive a signature from the FROZEN origin_code/origin_reason and thread it
#       into escalate_to_human_hold's new 4th (explicit_signature) arg, rather than
#       letting hold_sig fall through to each call site's own freshly-wrapped
#       _mb_msg text.
#   4.  FUNCTIONAL — gm-3vt6bq end-to-end: one code-less mechanical hold (no
#       registered escalation code, e.g. "publish-retry: ..."), then run-pr.sh's
#       post-fix re-assertion, then ci-gate-lib.sh's merge-gate re-assertion, all on
#       the same head, with bd/gh/gc stubbed and real call counts captured. Expects
#       exactly one bead filed and one mail sent across all three calls — proving
#       the fix, not just its call-site text (the CONTRACT greps above already pin
#       that, but can't catch a wiring mistake that keeps the strings correct while
#       breaking the actual dedup outcome).
#   5.  FUNCTIONAL — gm-3vt6bq item 2 (belt-and-braces): the marker-file dedup in
#       layer 4 above depends on ARTIFACT_ROOT's marker surviving between runs; this
#       covers what happens when it doesn't. A completely fresh artifact root (no
#       marker at all, so the dedup fails open and "notify" runs) but bd already
#       lists an OPEN mpr-human-hold bead for this exact repo+PR from some earlier,
#       now-marker-less run. Same recorded head+signature -> reuse the bead, no new
#       bead, no new mail (an exact repeat has nothing new to say). Different
#       recorded head -> still reuse (no duplicate bead), but DOES mail (something
#       genuinely changed since that bead was filed).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/hold-notice-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
CI_GATE="$PACK_DIR/scripts/ci-gate-lib.sh"
CLEAR_HOLD="$PACK_DIR/commands/clear-hold.sh"
PUBLISH_REVIEW="$PACK_DIR/commands/publish-review.sh"

# shellcheck source=../scripts/hold-notice-lib.sh
. "$LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

# extract a top-level function body (sig line through the first column-0 `}`)
fnbody() { awk -v re="^$1\\\\(\\\\)[[:space:]]*\\\\{" '$0 ~ re {f=1} f{print} f&&/^\}$/{exit}' "$2"; }
# extract one `case` arm's body (its label line through the closing 8-space
# `;;`) — fnbody can't do this since these arms live inside a top-level
# `case`, not a function of their own (used by the publish-review.sh checks).
casearm() { awk -v lbl="    $1)" '$0==lbl{f=1} f{print} f&&/^        ;;$/{exit}' "$2"; }
ESC="$(fnbody escalate_to_human_hold "$RUN_PR")"

ROOT="$(mpr_test_tmpdir)"

# ---------- 1. UNIT: marker lifecycle ----------
M="$(mpr_merge_block_path "$ROOT" octo repo 42)"
case "$M" in
    */octo-repo/pr-42/merge-block.json) record_pass "path_format" ;;
    *) record_fail "path_format" "got $M" ;;
esac
if mpr_merge_block_active "$M"; then record_fail "inactive_before_set" "active with no file"; else record_pass "inactive_before_set"; fi
mpr_merge_block_set "$M" deadbeef "scope/bundling concern" ambiguous-needs-discussion
if mpr_merge_block_active "$M"; then record_pass "active_after_set"; else record_fail "active_after_set" "inactive after set"; fi
F1="$(jq -r '.first_blocked_ts' "$M" 2>/dev/null)"
sleep 1
mpr_merge_block_set "$M" cafef00d "scope concern again" ""
assert_eq "first_blocked_ts_preserved" "$(jq -r '.first_blocked_ts' "$M" 2>/dev/null)" "$F1"
assert_eq "head_sha_refreshed"         "$(jq -r '.head_sha' "$M" 2>/dev/null)" "cafef00d"
assert_eq "blocked_true"               "$(jq -r '.blocked' "$M" 2>/dev/null)" "true"
if mpr_merge_block_clear "$M"; then record_pass "clear_returns_success"; else record_fail "clear_returns_success" "clear failed"; fi
if mpr_merge_block_active "$M"; then record_fail "inactive_after_clear" "still active"; else record_pass "inactive_after_clear"; fi
if mpr_merge_block_clear "$M"; then record_pass "clear_idempotent_on_missing"; else record_fail "clear_idempotent_on_missing" "not idempotent"; fi

# ---------- 1b. UNIT: marker carries the synthesis verdict (gm-0yv9h) ----------
MV="$(mpr_merge_block_path "$ROOT" octo vrepo 7)"
mpr_merge_block_set "$MV" head1 "scope" "" auto-merge
assert_eq "verdict_recorded"            "$(jq -r '.verdict' "$MV" 2>/dev/null)" "auto-merge"
# An empty verdict arg PRESERVES the prior verdict — a secondary/older _set on the
# same PR can't wipe the verdict clear-hold needs.
mpr_merge_block_set "$MV" head2 "scope again" ""
assert_eq "verdict_preserved_on_empty"  "$(jq -r '.verdict' "$MV" 2>/dev/null)" "auto-merge"
# A non-empty verdict arg overwrites.
mpr_merge_block_set "$MV" head2 "scope" "" fix-merge
assert_eq "verdict_overwritten"         "$(jq -r '.verdict' "$MV" 2>/dev/null)" "fix-merge"
mpr_merge_block_clear "$MV"

# ---------- 1c. UNIT: origin_reason/origin_code freeze on first set (gm-givwkh) ----------
# The TRUE original cause must survive every later re-assertion untouched, while
# reason/reason_code keep updating normally — this is what lets a re-assertion
# quote a stable cause forever instead of compounding its own prior wrapper text.
MO="$(mpr_merge_block_path "$ROOT" octo orepo 55)"
mpr_merge_block_set "$MO" head1 "original scope concern" ambiguous-needs-discussion
assert_eq "origin_reason_set_on_first_call" "$(jq -r '.origin_reason' "$MO" 2>/dev/null)" "original scope concern"
assert_eq "origin_code_set_on_first_call"   "$(jq -r '.origin_code' "$MO" 2>/dev/null)"   "ambiguous-needs-discussion"
# A re-assertion with DIFFERENT reason/code text must NOT move origin_*...
mpr_merge_block_set "$MO" head2 "a totally different re-derived wrapper" some-other-code
assert_eq "origin_reason_preserved_on_reassert" "$(jq -r '.origin_reason' "$MO" 2>/dev/null)" "original scope concern"
assert_eq "origin_code_preserved_on_reassert"   "$(jq -r '.origin_code' "$MO" 2>/dev/null)"   "ambiguous-needs-discussion"
# ...while .reason/.reason_code DO still update — proving the two are decoupled,
# not that origin_* accidentally froze the whole marker.
assert_eq "reason_still_updates_on_reassert"      "$(jq -r '.reason' "$MO" 2>/dev/null)"      "a totally different re-derived wrapper"
assert_eq "reason_code_still_updates_on_reassert" "$(jq -r '.reason_code' "$MO" 2>/dev/null)" "some-other-code"
# A third re-assertion (simulating many gate re-checks) must still not move origin.
mpr_merge_block_set "$MO" head3 "yet another wrapper" yet-another-code
assert_eq "origin_reason_stable_after_many_reasserts" "$(jq -r '.origin_reason' "$MO" 2>/dev/null)" "original scope concern"

# The read-only helpers must agree with the raw jq reads above.
assert_eq "origin_reason_helper_reads_correctly" "$(mpr_merge_block_origin_reason "$MO")" "original scope concern"
assert_eq "origin_code_helper_reads_correctly"   "$(mpr_merge_block_origin_code "$MO")"   "ambiguous-needs-discussion"
# Helpers must not blow up (and must return empty) on a marker that doesn't exist.
assert_eq "origin_reason_helper_empty_on_missing" "$(mpr_merge_block_origin_reason "$ROOT/no-such-marker.json")" ""
assert_eq "origin_code_helper_empty_on_missing"   "$(mpr_merge_block_origin_code "$ROOT/no-such-marker.json")"   ""

# A marker written before origin_reason/origin_code existed (only reason/reason_code)
# must ADOPT its existing reason/reason_code as origin the first time it is re-set
# under this version — it must never silently start empty just because it predates
# the field.
LEGACY="$(mpr_merge_block_path "$ROOT" octo orepo 56)"
printf '{"blocked":true,"head_sha":"oldhead","reason":"legacy original cause","reason_code":"legacy-code","first_blocked_ts":"2026-01-01T00:00:00Z","last_blocked_ts":"2026-01-01T00:00:00Z"}\n' > "$LEGACY"
mpr_merge_block_set "$LEGACY" newhead "freshly re-derived text" fresh-code
assert_eq "legacy_marker_adopts_reason_as_origin"      "$(jq -r '.origin_reason' "$LEGACY" 2>/dev/null)" "legacy original cause"
assert_eq "legacy_marker_adopts_reason_code_as_origin" "$(jq -r '.origin_code' "$LEGACY" 2>/dev/null)"   "legacy-code"
mpr_merge_block_clear "$MO"; mpr_merge_block_clear "$LEGACY"

# ---------- 2. FUNCTIONAL: clear-hold command ----------
mpr_merge_block_set "$M" deadbeef "scope" ""
HN="$(mpr_hold_notice_path "$ROOT" octo repo 42)"
printf '{"signature":"x","head_sha":"deadbeef"}\n' > "$HN"
GC_MPR_ARTIFACT_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo octo/repo --pr 42 >/dev/null 2>&1; rc=$?
assert_eq "clear_hold_exit0" "$rc" "0"
if mpr_merge_block_active "$M"; then record_fail "clear_hold_removed_marker" "marker still active after clear-hold"; else record_pass "clear_hold_removed_marker"; fi
if [[ -f "$HN" ]]; then record_fail "clear_hold_reset_notice" "hold-notice remained"; else record_pass "clear_hold_reset_notice"; fi
# Accepts a full PR URL too.
mpr_merge_block_set "$(mpr_merge_block_path "$ROOT" octo repo 99)" abc123 "scope" ""
GC_MPR_ARTIFACT_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo placeholder/x --pr "https://github.com/octo/repo/pull/99" >/dev/null 2>&1
if mpr_merge_block_active "$(mpr_merge_block_path "$ROOT" octo repo 99)"; then record_fail "clear_hold_url_form" "URL-form did not clear octo/repo#99"; else record_pass "clear_hold_url_form"; fi
# Idempotent on a PR with no marker.
GC_MPR_ARTIFACT_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo octo/repo --pr 7 >/dev/null 2>&1
assert_eq "clear_hold_idempotent_exit0" "$?" "0"
# Usage errors -> exit 2.
GC_MPR_ARTIFACT_ROOT="$ROOT" bash "$CLEAR_HOLD" --pr 1 >/dev/null 2>&1;            assert_eq "clear_hold_requires_repo" "$?" "2"
GC_MPR_ARTIFACT_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo octo/repo >/dev/null 2>&1;  assert_eq "clear_hold_requires_pr"   "$?" "2"
GC_MPR_ARTIFACT_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo octo/repo --pr abc >/dev/null 2>&1; assert_eq "clear_hold_rejects_bad_pr" "$?" "2"

# ---------- 2b. FUNCTIONAL: clear-hold completes the blessed merge (gm-0yv9h) ----------
# A cleared auto-merge-verdict PR must MERGE (no manual gh pr merge); a fix-merge
# verdict, a stale head, a policy that disallows auto-merge, and the kill-switch
# must each NOT merge. gh is stubbed on PATH (logs calls, canned `pr view`); jq +
# python3 (repo-policy.py) stay real, so the policy gate is exercised for real.
GHBIN="$ROOT/bin"; mkdir -p "$GHBIN"
cat > "$GHBIN/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${GH_CALL_LOG:-/dev/null}"
if [[ "$1" == "pr" && "$2" == "view" ]]; then
    cat "${GH_PR_VIEW_JSON:-/dev/null}" 2>/dev/null || echo '{}'
    exit 0
fi
if [[ "$1" == "pr" && "$2" == "merge" ]]; then
    # Distinguish the immediate attempt from the --auto fallback so a test can
    # simulate "immediate blocked, fallback arms auto-merge" — without this,
    # both calls shared one GH_MERGE_RC and could not be told apart.
    for a in "$@"; do
        if [[ "$a" == "--auto" ]]; then
            exit "${GH_AUTO_MERGE_RC:-0}"
        fi
    done
    exit "${GH_MERGE_RC:-0}"
fi
exit 0
STUB
chmod +x "$GHBIN/gh"

# gastownhall/gascity has auto_merge_enabled=true (squash) in repo-policy.py.
MREPO="gastownhall/gascity"; MOWNER="gastownhall"; MNAME="gascity"
# run_clear VERDICT MARKER_HEAD VIEW_HEAD PR [extra env KEY=VAL ...]
# Sets a marker, writes a canned `pr view` (OPEN/MERGEABLE/VIEW_HEAD), runs
# clear-hold with gh stubbed, and leaves the call log at $ROOT/calls.log.
run_clear() {
    local verdict="$1" mhead="$2" vhead="$3" prn="$4"; shift 4
    local mk; mk="$(mpr_merge_block_path "$ROOT" "$MOWNER" "$MNAME" "$prn")"
    mpr_merge_block_set "$mk" "$mhead" "blessed" "" "$verdict"
    printf '{"state":"OPEN","mergeable":"MERGEABLE","headRefOid":"%s"}\n' "$vhead" > "$ROOT/view.json"
    : > "$ROOT/calls.log"
    env "$@" PATH="$GHBIN:$PATH" GH_CALL_LOG="$ROOT/calls.log" GH_PR_VIEW_JSON="$ROOT/view.json" \
        GC_MPR_ARTIFACT_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo "$MREPO" --pr "$prn" >/dev/null 2>&1
    echo "$mk"
}
merged_called() { grep -q "pr merge" "$ROOT/calls.log"; }

# Same shape as run_clear, but returns clear-hold's own stdout+stderr instead
# of the marker path — for asserting on the operator-facing message text
# itself, not just the resulting state (gm-xq7y96).
run_clear_captured() {
    local verdict="$1" mhead="$2" vhead="$3" prn="$4"; shift 4
    local mk; mk="$(mpr_merge_block_path "$ROOT" "$MOWNER" "$MNAME" "$prn")"
    mpr_merge_block_set "$mk" "$mhead" "blessed" "" "$verdict"
    printf '{"state":"OPEN","mergeable":"MERGEABLE","headRefOid":"%s"}\n' "$vhead" > "$ROOT/view.json"
    : > "$ROOT/calls.log"
    env "$@" PATH="$GHBIN:$PATH" GH_CALL_LOG="$ROOT/calls.log" GH_PR_VIEW_JSON="$ROOT/view.json" \
        GC_MPR_ARTIFACT_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo "$MREPO" --pr "$prn" 2>&1
}

# A) auto-merge verdict, current head, mergeable -> MERGES + marker cleared.
MK_A="$(run_clear auto-merge headA headA 3001)"
if merged_called; then record_pass "automerge_verdict_merges"; else record_fail "automerge_verdict_merges" "clear-hold did not call gh pr merge"; fi
if mpr_merge_block_active "$MK_A"; then record_fail "automerge_cleared_marker" "marker still active"; else record_pass "automerge_cleared_marker"; fi

# B) fix-merge verdict -> does NOT merge (fixups still required first).
run_clear fix-merge headB headB 3002 >/dev/null
if merged_called; then record_fail "fixmerge_verdict_no_merge" "clear-hold merged a fix-merge verdict"; else record_pass "fixmerge_verdict_no_merge"; fi

# C) auto-merge verdict but the head moved since the hold -> does NOT merge.
run_clear auto-merge headOLD headNEW 3003 >/dev/null
if merged_called; then record_fail "stale_head_no_merge" "merged a stale verdict after a force-push"; else record_pass "stale_head_no_merge"; fi

# D) kill-switch off -> does NOT merge, but STILL clears the marker.
MK_D="$(run_clear auto-merge headD headD 3004 GC_MPR_CLEAR_HOLD_AUTOMERGE=0)"
if merged_called; then record_fail "knob_off_no_merge" "merged despite GC_MPR_CLEAR_HOLD_AUTOMERGE=0"; else record_pass "knob_off_no_merge"; fi
if mpr_merge_block_active "$MK_D"; then record_fail "knob_off_still_clears" "marker not cleared with knob off"; else record_pass "knob_off_still_clears"; fi

# E) immediate merge blocked (gh exits 1) -> falls back to gh pr merge --auto.
run_clear auto-merge headE headE 3005 GH_MERGE_RC=1 >/dev/null
if grep -q -- "--auto" "$ROOT/calls.log"; then record_pass "automerge_fallback_to_auto"; else record_fail "automerge_fallback_to_auto" "no --auto fallback when the immediate merge failed"; fi

# F) repo policy disallows auto-merge (quad341/driftpad) -> does NOT merge.
MK_F="$(mpr_merge_block_path "$ROOT" quad341 driftpad 3006)"
mpr_merge_block_set "$MK_F" headF "blessed" "" auto-merge
printf '{"state":"OPEN","mergeable":"MERGEABLE","headRefOid":"headF"}\n' > "$ROOT/view.json"
: > "$ROOT/calls.log"
PATH="$GHBIN:$PATH" GH_CALL_LOG="$ROOT/calls.log" GH_PR_VIEW_JSON="$ROOT/view.json" \
    GC_MPR_ARTIFACT_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo quad341/driftpad --pr 3006 >/dev/null 2>&1
if merged_called; then record_fail "policy_disallows_no_merge" "merged on a repo with auto_merge_enabled=false"; else record_pass "policy_disallows_no_merge"; fi

# ---------- 2c. FUNCTIONAL: clear-hold releases the queue entry (gm-nbtvc) ----------
# order-review-queue.py::first_due_pr only re-picks a terminal, unchanged-head
# entry when it's a retryable FAILURE — a clear-hold bless is neither, so a
# blessed PR whose head never moves stayed invisible to the queue forever.
# GC_CITY_ROOT is pinned at $ROOT (via run_clear's env-passthrough) so the
# queue's state file is the hermetic fixture below, never the real repo.
QUEUE_PY="$PACK_DIR/scripts/order-review-queue.py"
QSTATE="$ROOT/.gc/state/maintainer-pr-review/order-queue-state.json"
seed_queue_entry() {
    local key="$1" head="$2"
    mkdir -p "$(dirname "$QSTATE")"
    jq -n --arg k "$key" --arg h "$head" \
        '{prs: {($k): {head_sha: $h, last_status: "processed", decision: "needs-architectural-review"}}}' \
        > "$QSTATE"
}
queue_has_entry() { [[ -f "$QSTATE" ]] && jq -e --arg k "$1" '.prs | has($k)' "$QSTATE" >/dev/null 2>&1; }
# gm-42792w: release_queue_entry no longer DELETES the entry — a deleted key on
# an unchanged head was silently re-derived back by reconcile_out_of_band's
# adopt_completed_run within one tick (main() always runs it before
# selection), undoing the release with no error. It now reshapes the entry
# into a retryable last_status="failed" (fail_cause=hold_released) instead, so
# "released" means RESHAPED, not absent — check the marker field release
# writes, not mere key presence.
queue_entry_released() { [[ -f "$QSTATE" ]] && [[ "$(jq -r --arg k "$1" '.prs[$k].fail_cause // empty' "$QSTATE" 2>/dev/null)" == "hold_released" ]]; }

# G) fix-merge verdict (does NOT merge) -> the queue entry IS released (reshaped
# into a retryable failure, not deleted — see queue_entry_released above).
seed_queue_entry "$MREPO#3007" headG
run_clear fix-merge headG headG 3007 GC_CITY_ROOT="$ROOT" >/dev/null
if queue_entry_released "$MREPO#3007"; then record_pass "release_on_fixmerge_clear"; else record_fail "release_on_fixmerge_clear" "queue entry was not reshaped into a retryable failure (gm-42792w)"; fi

# H) auto-merge verdict that MERGES directly -> the entry is left alone (the PR
# is about to leave the OPEN pool; queued_prs() only ever yields open PRs, so
# releasing would be a no-op at best and pure churn at worst). Checking
# last_status (not mere key presence) matters here: since gm-42792w's release
# no longer deletes the key, queue_has_entry alone is true whether or not
# release fired, and could no longer catch a gating regression.
seed_queue_entry "$MREPO#3008" headH
run_clear auto-merge headH headH 3008 GC_CITY_ROOT="$ROOT" >/dev/null
if queue_entry_released "$MREPO#3008"; then record_fail "no_release_on_completed_merge" "queue entry was released even though clear-hold completed the merge"; else record_pass "no_release_on_completed_merge"; fi

# I) auto-merge verdict whose immediate merge is blocked -> falls back to
# native auto-merge (ARMED, not yet landed — still OPEN). The entry is ALSO
# left alone: a re-pick racing GitHub's landing could re-review and re-arm
# the very hold this run just cleared.
seed_queue_entry "$MREPO#3009" headI
run_clear auto-merge headI headI 3009 GC_CITY_ROOT="$ROOT" GH_MERGE_RC=1 >/dev/null
if queue_entry_released "$MREPO#3009"; then record_fail "no_release_on_armed_automerge" "queue entry was released despite only ARMING native auto-merge"; else record_pass "no_release_on_armed_automerge"; fi

# H2/I2) same two skip cases as H and I, but asserting clear-hold's own
# output says so explicitly rather than staying silent about the queue
# (gm-xq7y96: "make clear-hold's output state explicitly whether the queue
# entry was released" — H and I above only ever checked the resulting STATE,
# never the operator-facing message).
seed_queue_entry "$MREPO#3010" headH2
OUT_H2="$(run_clear_captured auto-merge headH2 headH2 3010 GC_CITY_ROOT="$ROOT")"
if grep -q "queue entry NOT released" <<<"$OUT_H2"; then record_pass "explicit_skip_message_on_completed_merge"; else record_fail "explicit_skip_message_on_completed_merge" "out=$OUT_H2"; fi

seed_queue_entry "$MREPO#3013" headI2
OUT_I2="$(run_clear_captured auto-merge headI2 headI2 3013 GC_CITY_ROOT="$ROOT" GH_MERGE_RC=1)"
if grep -q "queue entry NOT released" <<<"$OUT_I2"; then record_pass "explicit_skip_message_on_armed_automerge"; else record_fail "explicit_skip_message_on_armed_automerge" "out=$OUT_I2"; fi

# J) the queue never recorded this PR at all -> clear-hold still exits 0 (a
# missing key is a harmless no-op, not a crash or a fatal error).
MK_J="$(mpr_merge_block_path "$ROOT" "$MOWNER" "$MNAME" 3011)"
mpr_merge_block_set "$MK_J" headJ "blessed" "" fix-merge
printf '{"state":"OPEN","mergeable":"MERGEABLE","headRefOid":"headJ"}\n' > "$ROOT/view.json"
PATH="$GHBIN:$PATH" GH_PR_VIEW_JSON="$ROOT/view.json" \
    GC_MPR_ARTIFACT_ROOT="$ROOT" GC_CITY_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo "$MREPO" --pr 3011 >/dev/null 2>&1
assert_eq "release_noop_on_unseen_pr_exit0" "$?" "0"

# K) an arch-hold-only clear (no merge-block marker at all — the shape of a
# contributor PR that is not ours) ALSO releases the entry: the release must
# not be scoped to the merge-block path alone.
AHK="$(mpr_arch_hold_path "$ROOT" "$MOWNER" "$MNAME" 3012)"
mpr_arch_hold_set "$AHK" headK "scope" ""
seed_queue_entry "$MREPO#3012" headK
printf '{"headRefOid":"headK"}\n' > "$ROOT/view-archonly.json"
PATH="$GHBIN:$PATH" GH_PR_VIEW_JSON="$ROOT/view-archonly.json" \
    GC_MPR_ARTIFACT_ROOT="$ROOT" GC_CITY_ROOT="$ROOT" bash "$CLEAR_HOLD" --repo "$MREPO" --pr 3012 >/dev/null 2>&1
if queue_entry_released "$MREPO#3012"; then record_pass "release_on_archhold_only_clear"; else record_fail "release_on_archhold_only_clear" "queue entry was not reshaped into a retryable failure (gm-42792w)"; fi

# ---------- 2d. FUNCTIONAL: escalate_to_human_hold disarms a pending native
# auto-merge on a CONTRIBUTOR PR too (gm-y4gs6z) ----------
# escalate_to_human_hold is sliced out of run-pr.sh via fnbody/$ESC (as
# test-ci-hold-routing.sh does with its own awk slice), but here ci-gate-lib.sh
# is ALSO sourced for real inside the subshell, so is_our_own_pr and
# mpr_disarm_pending_merge both run their actual logic instead of being
# stubbed — gh itself is routed through fake-gh.sh, driven by
# FAKE_GH_CROSS_REPO, so a genuine fork/contributor PR is simulated rather
# than hand-rolled. bd/gc are stubbed no-ops (mirrors test-ci-hold-routing.sh)
# so the mayor-notify tail this function falls into never touches the real bd
# DB or sends real mail — this test only cares about the disarm + the marker.
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"

# run_armed_then_held CROSS_REPO(true=fork/contributor, false=our-own) AUTHOR
# Prints "MARKER=<active|inactive>|LOG=<;-joined fake-gh call log>".
#
# gm-8pbn9s: is_our_own_pr is allowlist-only now, so "ours" is decided by
# AUTHOR being in GC_MPR_OWN_AUTHORS, not by CROSS_REPO -- CROSS_REPO is kept
# only to give fake-gh.sh's PR-view JSON a realistic isCrossRepository value
# (our own pushes are same-repo, a contributor's are a fork), and callers
# below set both consistently so this stays a real-shaped scenario, not a
# statement that CROSS_REPO still drives ownership.
run_armed_then_held() {
    local cross="$1" author="${2:-someone}"
    local rd; rd="$(mpr_test_tmpdir ah_rd)"
    printf '{"author_login":"%s"}\n' "$author" > "$rd/review-decision.json"
    local bin; bin="$(mpr_test_tmpdir ah_bin)"
    ln -s "$FAKE_GH_BIN" "$bin/gh"
    cat > "$bin/bd" <<'EOF'
#!/usr/bin/env bash
echo "Created issue: gm-ahtest1 — x"
exit 0
EOF
    cat > "$bin/gc" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$bin/bd" "$bin/gc"
    local log="$bin/_gh.log"; : > "$log"
    local aroot; aroot="$(mpr_test_tmpdir ah_root)"
    local mk; mk="$(mpr_merge_block_path "$aroot" octo repo 55)"
    (
        export PATH="$bin:$PATH" FAKE_GH_LOG="$log" FAKE_GH_CROSS_REPO="$cross"
        export RUN_DIR="$rd" REPO_FULL="octo/repo" PR_NUMBER=55 ARTIFACT_ROOT="$aroot"
        export MERGE_QUEUED_LABEL="status/merge-queued"
        export GC_MPR_OWN_AUTHORS="quad341"
        . "$CI_GATE"
        eval "$ESC"
        escalate_to_human_hold "scope concern"
    ) >/dev/null 2>&1
    local marker_state="inactive"
    mpr_merge_block_active "$mk" && marker_state="active"
    printf 'MARKER=%s|LOG=%s' "$marker_state" "$(tr '\n' ';' < "$log")"
}

OUT_CONTRIB="$(run_armed_then_held true someone)"
[[ "$OUT_CONTRIB" == *"--disable-auto"* ]] \
    && record_pass "contributor_pr_disables_auto_merge_on_hold" \
    || record_fail "contributor_pr_disables_auto_merge_on_hold" "$OUT_CONTRIB"
[[ "$OUT_CONTRIB" == *"--remove-label"* ]] \
    && record_pass "contributor_pr_removes_merge_queued_label_on_hold" \
    || record_fail "contributor_pr_removes_merge_queued_label_on_hold" "$OUT_CONTRIB"
[[ "$OUT_CONTRIB" == "MARKER=inactive"* ]] \
    && record_pass "contributor_pr_merge_block_marker_stays_unset" \
    || record_fail "contributor_pr_merge_block_marker_stays_unset" "$OUT_CONTRIB"

OUT_OWN="$(run_armed_then_held false quad341)"
[[ "$OUT_OWN" == *"--disable-auto"* ]] \
    && record_pass "own_pr_disables_auto_merge_on_hold" \
    || record_fail "own_pr_disables_auto_merge_on_hold" "$OUT_OWN"
[[ "$OUT_OWN" == "MARKER=active"* ]] \
    && record_pass "own_pr_merge_block_marker_set" \
    || record_fail "own_pr_merge_block_marker_set" "$OUT_OWN"

# ---------- 3. CONTRACT greps ----------
for fn in mpr_merge_block_path mpr_merge_block_active mpr_merge_block_set mpr_merge_block_clear; do
    grep -Eq "^${fn}\(\)" "$LIB" && record_pass "lib_defines_$fn" || record_fail "lib_defines_$fn" "missing in hold-notice-lib.sh"
done
grep -Eq "^mpr_disarm_pending_merge\(\)" "$CI_GATE" && record_pass "lib_defines_mpr_disarm_pending_merge" || record_fail "lib_defines_mpr_disarm_pending_merge" "missing in ci-gate-lib.sh"

# gm-y4gs6z split: the merge-block MARKER stays scoped to is_our_own_pr
# (operator: "from us; other reviewers can do what they want"), but disarming
# a pending native auto-merge must NOT be gated the same way — it undoes what
# OUR OWN pipeline armed, regardless of who authored the PR. Separate checks
# catch a regression that re-couples them in either direction.
if grep -q "is_our_own_pr" <<<"$ESC" \
   && grep -q "mpr_merge_block_set" <<<"$ESC" \
   && grep -q "GC_MPR_HOLD_BLOCKS_MERGE" <<<"$ESC"; then
    record_pass "escalate_sets_block_marker (our-PRs, knobbed)"
else
    record_fail "escalate_sets_block_marker" "escalate_to_human_hold must set the merge-block marker under is_our_own_pr + GC_MPR_HOLD_BLOCKS_MERGE"
fi
grep -q "mpr_disarm_pending_merge" <<<"$ESC" && record_pass "escalate_calls_disarm_pending_merge" || record_fail "escalate_calls_disarm_pending_merge" "escalate_to_human_hold must call mpr_disarm_pending_merge on every hold"
OWNGATE="$(awk '/is_our_own_pr; then/{f=1} f{print} f&&/^    fi$/{exit}' <<<"$ESC")"
if [[ -n "$OWNGATE" ]] && ! grep -q "mpr_disarm_pending_merge" <<<"$OWNGATE"; then
    record_pass "disarm_not_gated_on_is_our_own_pr"
else
    record_fail "disarm_not_gated_on_is_our_own_pr" "mpr_disarm_pending_merge must run unconditionally, not inside the is_our_own_pr-gated marker block (gm-y4gs6z: contributor PRs must be disarmed too)"
fi
DPM="$(fnbody mpr_disarm_pending_merge "$CI_GATE")"
if grep -q -- "--disable-auto" <<<"$DPM" && grep -q -- "--remove-label" <<<"$DPM"; then
    record_pass "disarm_helper_disables_automerge_and_label"
else
    record_fail "disarm_helper_disables_automerge_and_label" "mpr_disarm_pending_merge must call gh pr merge --disable-auto and gh pr edit --remove-label"
fi

RC_ARM="$(casearm request-changes "$PUBLISH_REVIEW")"
grep -q "mpr_disarm_pending_merge" <<<"$RC_ARM" && record_pass "publish_review_request_changes_disarms" || record_fail "publish_review_request_changes_disarms" "publish-review.sh's request-changes arm must call mpr_disarm_pending_merge"
CS_ARM="$(casearm close-superseded "$PUBLISH_REVIEW")"
grep -q "mpr_disarm_pending_merge" <<<"$CS_ARM" && record_pass "publish_review_close_superseded_disarms" || record_fail "publish_review_close_superseded_disarms" "publish-review.sh's close-superseded arm must call mpr_disarm_pending_merge"

AMG="$(fnbody attempt_merge_with_ci_gate "$CI_GATE")"
if grep -q "mpr_merge_block_active" <<<"$AMG" && grep -q "escalate_to_human_hold" <<<"$AMG"; then
    record_pass "ci_gate_blocks_on_active_marker"
else
    record_fail "ci_gate_blocks_on_active_marker" "attempt_merge_with_ci_gate must refuse to merge when the marker is active"
fi
# The block must be checked BEFORE any publish/merge in the gate.
if awk '/^attempt_merge_with_ci_gate\(\)[[:space:]]*\{/{f=1} f&&/mpr_merge_block_active/{blk=NR} f&&/publish/{if(!pub)pub=NR} f&&/^\}$/{exit} END{exit(blk&&pub&&blk<pub?0:1)}' "$CI_GATE"; then
    record_pass "ci_gate_block_precedes_publish"
else
    record_fail "ci_gate_block_precedes_publish" "the merge-block check must precede the first publish in attempt_merge_with_ci_gate"
fi

# gm-givwkh: escalate_to_human_hold accepts an explicit machine-readable code
# and writes it into human-hold.json as reason_code — the merge-block
# re-assertion checks right below depend on this.
grep -q "explicit_code" <<<"$ESC" && record_pass "escalate_accepts_explicit_code" || record_fail "escalate_accepts_explicit_code" "escalate_to_human_hold must accept an explicit machine-readable code (3rd arg) for callers that already know it"
grep -qF 'reason_code: $code' <<<"$ESC" && record_pass "escalate_writes_reason_code_field" || record_fail "escalate_writes_reason_code_field" "escalate_to_human_hold must write reason_code: \$code into human-hold.json"

# gm-givwkh: the re-assertion must read the FROZEN origin_reason/origin_code,
# not raw .reason (which a PRIOR re-assertion could already have overwritten
# with its own derived text) — locks in the anti-compounding design.
if grep -q "mpr_merge_block_origin_reason" <<<"$AMG" && grep -q "mpr_merge_block_origin_code" <<<"$AMG"; then
    record_pass "ci_gate_reassert_reads_origin_fields"
else
    record_fail "ci_gate_reassert_reads_origin_fields" "attempt_merge_with_ci_gate must quote origin_reason/origin_code, not raw .reason, when re-asserting"
fi
grep -qF 'escalate_to_human_hold "$_mb_msg" "" "$_mb_code" "$_mb_sig"' <<<"$AMG" && record_pass "ci_gate_threads_code_to_escalate" || record_fail "ci_gate_threads_code_to_escalate" "attempt_merge_with_ci_gate must pass the origin code through to escalate_to_human_hold's explicit_code arg, and the derived origin signature as the 4th arg"

# gm-3vt6bq: explicit_code alone only fixes hold_sig for holds that HAD a
# registered code — the common mechanical/code-less case (e.g. "publish-retry:
# ...") still fell through to each call site's own freshly-wrapped _mb_msg,
# producing a distinct signature per re-assertion site and defeating dedup.
grep -q "explicit_signature" <<<"$ESC" && record_pass "escalate_accepts_explicit_signature" || record_fail "escalate_accepts_explicit_signature" "escalate_to_human_hold must accept an explicit signature override (4th arg) so a re-assertion can pin hold_sig to the origin's, even when the origin had no code"
grep -qF 'hold_sig="${explicit_signature:-${hold_code:-$reason}}"' <<<"$ESC" && record_pass "escalate_signature_prefers_explicit_signature" || record_fail "escalate_signature_prefers_explicit_signature" "hold_sig must prefer explicit_signature over hold_code/reason, or a code-less re-assertion still forks the signature"
grep -qF '_mb_sig="${_mb_code:-$_mb_reason}"' <<<"$AMG" && record_pass "ci_gate_derives_origin_signature" || record_fail "ci_gate_derives_origin_signature" "attempt_merge_with_ci_gate must derive _mb_sig from the FROZEN origin_code/origin_reason, not the freshly-wrapped _mb_msg"

# gm-3yl88u: the structurally-identical arch-hold branch must quote the
# marker's real summary/metric_ids too, not restate its own existence as its
# justification (same defect class as the merge-block check above, no
# origin-freeze needed since arch-hold's summary is never self-referentially
# overwritten — see hold-notice-lib.sh).
if grep -q "mpr_arch_hold_summary" <<<"$AMG" && grep -q "mpr_arch_hold_metric_ids" <<<"$AMG"; then
    record_pass "ci_gate_arch_hold_reassert_reads_summary"
else
    record_fail "ci_gate_arch_hold_reassert_reads_summary" "attempt_merge_with_ci_gate's arch-hold branch must quote mpr_arch_hold_summary/_metric_ids, not a hardcoded generic message"
fi

MAF="$(fnbody merge_after_fix_with_docs_revalidation "$RUN_PR")"
if grep -q "mpr_merge_block_active" <<<"$MAF"; then
    record_pass "post_fix_path_blocks_on_marker"
else
    record_fail "post_fix_path_blocks_on_marker" "merge_after_fix_with_docs_revalidation must also block a held PR (no merge, no no-op auto-close)"
fi

# gm-3yl88u: same defect class, this call site — both the merge-block AND
# arch-hold branches here were the two self-referential re-assertions this
# bead exists to fix; pin that they now quote the real cause too.
if grep -q "mpr_merge_block_origin_reason" <<<"$MAF" && grep -q "mpr_merge_block_origin_code" <<<"$MAF"; then
    record_pass "post_fix_path_reassert_reads_origin_fields"
else
    record_fail "post_fix_path_reassert_reads_origin_fields" "merge_after_fix_with_docs_revalidation's merge-block branch must quote origin_reason/origin_code, not a hardcoded generic message"
fi
# gm-3vt6bq: same signature-forking defect as the ci-gate-lib.sh site above —
# pin that this call site also derives and threads the origin signature so a
# code-less hold dedups across BOTH re-assertion sites instead of forking.
grep -qF 'escalate_to_human_hold "$_mb_msg" "" "$_mb_code" "$_mb_sig"' <<<"$MAF" && record_pass "post_fix_path_threads_signature_to_escalate" || record_fail "post_fix_path_threads_signature_to_escalate" "merge_after_fix_with_docs_revalidation must pass the derived origin signature as escalate_to_human_hold's 4th arg"
grep -qF '_mb_sig="${_mb_code:-$_mb_reason}"' <<<"$MAF" && record_pass "post_fix_path_derives_origin_signature" || record_fail "post_fix_path_derives_origin_signature" "merge_after_fix_with_docs_revalidation must derive _mb_sig from the FROZEN origin_code/origin_reason, not the freshly-wrapped _mb_msg"
if grep -q "mpr_arch_hold_summary" <<<"$MAF" && grep -q "mpr_arch_hold_metric_ids" <<<"$MAF"; then
    record_pass "post_fix_path_arch_hold_reassert_reads_summary"
else
    record_fail "post_fix_path_arch_hold_reassert_reads_summary" "merge_after_fix_with_docs_revalidation's arch-hold branch must quote mpr_arch_hold_summary/_metric_ids, not a hardcoded generic message"
fi

# ---------- 4. FUNCTIONAL: gm-3vt6bq — a re-assertion must dedup against the
# ORIGIN hold's signature, not fork a new one per call site ----------
# Real functions this time, not just their text: escalate_to_human_hold and
# merge_after_fix_with_docs_revalidation are sliced out of run-pr.sh via
# fnbody/eval ($ESC/$MAF, already computed above); attempt_merge_with_ci_gate
# is real for free since ci-gate-lib.sh is sourced whole. Each merge-block
# branch's `mpr_merge_block_active` check is TRUE from the first call onward
# (the origin hold sets it), so both re-assertion functions hit their early
# return right inside that first if-block and never reach the heavier
# unrelated logic (CI checks, docs-render, arch-hold) further down.
run_dedup_sequence() {
    local rd; rd="$(mpr_test_tmpdir dd_rd)"
    printf '{"author_login":"quad341"}\n' > "$rd/review-decision.json"
    local head="deadbeef0000111122223333444455556666dddd"
    printf '{"headRefOid":"%s"}\n' "$head" > "$rd/metadata.json"
    local bin; bin="$(mpr_test_tmpdir dd_bin)"
    ln -s "$FAKE_GH_BIN" "$bin/gh"
    local log="$bin/_bdgc.log"; : > "$log"
    cat > "$bin/bd" <<'EOF'
#!/usr/bin/env bash
echo "$@" >> "$FAKE_BDGC_LOG"
[[ "$1" == "create" ]] && echo "Created issue: gm-ddtest1 — x"
exit 0
EOF
    cat > "$bin/gc" <<'EOF'
#!/usr/bin/env bash
echo "$@" >> "$FAKE_BDGC_LOG"
[[ "$1 $2 $3" == "mail send mayor" ]] && echo '{"id":"msg-ddtest1"}'
exit 0
EOF
    chmod +x "$bin/bd" "$bin/gc"
    local aroot; aroot="$(mpr_test_tmpdir dd_root)"
    (
        export PATH="$bin:$PATH" FAKE_GH_LOG="$bin/_gh.log" FAKE_GH_CROSS_REPO=false
        export FAKE_BDGC_LOG="$log"
        export RUN_DIR="$rd" REPO_FULL="octo/repo" PR_NUMBER=91 ARTIFACT_ROOT="$aroot"
        export GC_MPR_OWN_AUTHORS="quad341"
        . "$CI_GATE"
        eval "$ESC"
        eval "$MAF"
        # 1. Origin: a code-less mechanical hold, raised exactly as
        #    escalate_ci_failure_hold's fallback does (ci-gate-lib.sh) — no
        #    explicit code, no explicit signature.
        escalate_to_human_hold "publish-retry: automated retry backoff exceeded"
        # 2. run-pr.sh's post-fix path sees the still-active marker and
        #    re-escalates, unchanged head.
        merge_after_fix_with_docs_revalidation
        # 3. ci-gate-lib.sh's merge-gate does the same.
        attempt_merge_with_ci_gate
    ) >/dev/null 2>&1
    local creates mails
    creates="$(grep -c '^create ' "$log" || true)"
    mails="$(grep -c '^mail send mayor ' "$log" || true)"
    printf 'CREATES=%s|MAILS=%s' "$creates" "$mails"
}

OUT_DEDUP="$(run_dedup_sequence)"
[[ "$OUT_DEDUP" == "CREATES=1|MAILS=1" ]] \
    && record_pass "reassertion_dedups_across_call_sites" \
    || record_fail "reassertion_dedups_across_call_sites" "expected exactly one bead + one mail across the origin hold plus both re-assertion call sites for one unchanged code-less hold, got: $OUT_DEDUP"

# ---------- 5. FUNCTIONAL: gm-3vt6bq item 2 — belt-and-braces bd-metadata
# lookup must catch what a lost marker file would otherwise miss ----------
# A fresh $aroot (no marker file at all -> mpr_hold_notice_should_emit fails
# open and "notify" runs, exactly like a genuinely first-time hold) but bd
# already lists an OPEN mpr-human-hold bead for this exact repo+PR, simulating
# an earlier run whose marker was lost (ARTIFACT_ROOT drift, wiped state dir)
# without the bead itself being lost. $1/$2 are the head+signature that
# fake bd's `list` reports as already recorded on that existing bead.
run_belt_and_braces_check() {
    local exist_head="$1" exist_sig="$2"
    local rd; rd="$(mpr_test_tmpdir bb_rd)"
    printf '{"author_login":"quad341"}\n' > "$rd/review-decision.json"
    local head="cafef00d1111222233334444555566667777babe"
    printf '{"headRefOid":"%s"}\n' "$head" > "$rd/metadata.json"
    local bin; bin="$(mpr_test_tmpdir bb_bin)"
    ln -s "$FAKE_GH_BIN" "$bin/gh"
    local log="$bin/_bdgc.log"; : > "$log"
    cat > "$bin/bd" <<'EOF'
#!/usr/bin/env bash
echo "$@" >> "$FAKE_BDGC_LOG"
if [[ "$1" == "list" ]]; then
    printf '[{"id":"gm-existing1","metadata":{"mpr.repo":"%s","mpr.pr_number":"%s","mpr.head_sha":"%s","mpr.signature":"%s"}}]\n' \
        "$FAKE_EXIST_REPO" "$FAKE_EXIST_PR" "$FAKE_EXIST_HEAD" "$FAKE_EXIST_SIG"
fi
[[ "$1" == "create" ]] && echo "Created issue: gm-shouldnotexist — x"
exit 0
EOF
    cat > "$bin/gc" <<'EOF'
#!/usr/bin/env bash
echo "$@" >> "$FAKE_BDGC_LOG"
[[ "$1 $2 $3" == "mail send mayor" ]] && echo '{"id":"msg-bbtest1"}'
exit 0
EOF
    chmod +x "$bin/bd" "$bin/gc"
    local aroot; aroot="$(mpr_test_tmpdir bb_root)"
    (
        export PATH="$bin:$PATH" FAKE_GH_LOG="$bin/_gh.log" FAKE_GH_CROSS_REPO=false
        export FAKE_BDGC_LOG="$log"
        export FAKE_EXIST_REPO="octo/repo2" FAKE_EXIST_PR="55"
        export FAKE_EXIST_HEAD="$exist_head" FAKE_EXIST_SIG="$exist_sig"
        export RUN_DIR="$rd" REPO_FULL="octo/repo2" PR_NUMBER=55 ARTIFACT_ROOT="$aroot"
        export GC_MPR_OWN_AUTHORS="quad341"
        . "$CI_GATE"
        eval "$ESC"
        escalate_to_human_hold "publish-retry: automated retry backoff exceeded"
    ) >/dev/null 2>&1
    local creates mails updates
    creates="$(grep -c '^create ' "$log" || true)"
    mails="$(grep -c '^mail send mayor ' "$log" || true)"
    updates="$(grep -c '^update gm-existing1 ' "$log" || true)"
    printf 'CREATES=%s|MAILS=%s|UPDATES_EXISTING=%s' "$creates" "$mails" "$updates"
}

OUT_BB_SAME="$(run_belt_and_braces_check "cafef00d1111222233334444555566667777babe" "publish-retry: automated retry backoff exceeded")"
[[ "$OUT_BB_SAME" == "CREATES=0|MAILS=0|UPDATES_EXISTING=1" ]] \
    && record_pass "belt_and_braces_skips_mail_on_exact_repeat" \
    || record_fail "belt_and_braces_skips_mail_on_exact_repeat" "an existing open mpr-human-hold bead already carrying the SAME head+signature must be reused (no new bead, no new mail), got: $OUT_BB_SAME"

OUT_BB_DIFF="$(run_belt_and_braces_check "0000000000000000000000000000000000000a" "publish-retry: automated retry backoff exceeded")"
# 2 updates, not 1: the belt-and-braces reuse's own head/signature refresh,
# plus the pre-existing (unchanged) "stamp mail_id onto the bead" step
# downstream, which fires here too since a mail WAS sent this time.
[[ "$OUT_BB_DIFF" == "CREATES=0|MAILS=1|UPDATES_EXISTING=2" ]] \
    && record_pass "belt_and_braces_mails_on_changed_head" \
    || record_fail "belt_and_braces_mails_on_changed_head" "an existing open mpr-human-hold bead recorded against a DIFFERENT head must still be reused (no duplicate bead) but needs a fresh mail, got: $OUT_BB_DIFF"

grep -q 'name = "clear-hold"' "$PACK_DIR/pack.toml" && record_pass "clear_hold_registered_in_pack_toml" || record_fail "clear_hold_registered_in_pack_toml" "pack.toml missing the clear-hold command"

# gm-0yv9h: the marker carries the verdict, escalate records it, and clear-hold
# completes the merge from it (gated, policy-aware, --auto fallback).
SETBODY="$(fnbody mpr_merge_block_set "$LIB")"
grep -q "verdict" <<<"$SETBODY" && record_pass "lib_set_records_verdict" || record_fail "lib_set_records_verdict" "mpr_merge_block_set must record a verdict field"
grep -Eq "mpr_merge_block_set .*original_category" <<<"$ESC" && record_pass "escalate_records_verdict_on_marker" || record_fail "escalate_records_verdict_on_marker" "escalate_to_human_hold must pass \$original_category to mpr_merge_block_set"
CH="$(cat "$CLEAR_HOLD")"
grep -q "GC_MPR_CLEAR_HOLD_AUTOMERGE" <<<"$CH" && record_pass "clear_hold_has_automerge_knob" || record_fail "clear_hold_has_automerge_knob" "clear-hold must gate the merge on GC_MPR_CLEAR_HOLD_AUTOMERGE"
grep -q "repo-policy.py" <<<"$CH" && record_pass "clear_hold_reads_repo_policy" || record_fail "clear_hold_reads_repo_policy" "clear-hold must resolve repo policy (auto_merge_enabled/merge_method)"
grep -Eq "gh pr merge .* --auto" <<<"$CH" && record_pass "clear_hold_enables_auto_merge" || record_fail "clear_hold_enables_auto_merge" "clear-hold must fall back to gh pr merge --auto"
grep -q '\.verdict' <<<"$CH" && record_pass "clear_hold_reads_verdict" || record_fail "clear_hold_reads_verdict" "clear-hold must read the recorded verdict from the marker"

# gm-nbtvc: a clear must tell the order-queue, or a blessed-but-unmoved PR is
# never re-picked. clear-hold calls the release; the queue script defines it.
grep -q -- '--release-hold' <<<"$CH" && record_pass "clear_hold_invokes_release_hold_flag" || record_fail "clear_hold_invokes_release_hold_flag" "clear-hold must call order-review-queue.py --release-hold after a clear"
grep -q "GC_CITY_ROOT" <<<"$CH" && record_pass "clear_hold_defaults_city_root" || record_fail "clear_hold_defaults_city_root" "clear-hold must default GC_CITY_ROOT before calling order-review-queue.py (mirrors dead-letters.sh)"
RFQ="$(fnbody release_from_order_queue "$CLEAR_HOLD")"
grep -q "MB_MERGE_COMPLETED" <<<"$RFQ" && record_pass "release_skips_when_merge_completed" || record_fail "release_skips_when_merge_completed" "release_from_order_queue must skip when complete_auto_merge already merged or armed auto-merge"
grep -q 'def release_queue_entry' "$QUEUE_PY" && record_pass "queue_defines_release_queue_entry" || record_fail "queue_defines_release_queue_entry" "order-review-queue.py must define release_queue_entry"
grep -q -- '"--release-hold"' "$QUEUE_PY" && record_pass "queue_registers_release_hold_flag" || record_fail "queue_registers_release_hold_flag" "order-review-queue.py must register --release-hold in argparse"

echo
echo "human-hold-blocks-merge tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
