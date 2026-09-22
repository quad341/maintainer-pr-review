#!/usr/bin/env bash
#
# test-clear-hold-closes-triage-bead.sh — gm-86eapw: clearing a hold must also
# close the bd triage bead escalate_to_human_hold (or the skip-too-large path)
# filed for it. Before this fix clear-hold only ever touched the merge-block /
# arch-hold / hold-notice markers, never bd — so a cleared hold left its
# tracking bead open forever whenever the PR itself stayed open (the OBE sweep
# only closes on PR resolution). 8 of 9 CodeQL-veto triage beads were found
# orphaned this way, flagged on gm-vqxs0m.
#
# Layers:
#   1. INTEGRATION — a merge-block clear with a triage_bead_id stamped on the
#      hold-notice marker closes exactly that bead; the reason names clear-hold
#      and gm-86eapw and does NOT start with "OBE:" (mayor-hold-digest.py's own
#      OBE-exclusion filter must not swallow a genuine ruling).
#   2. GATING — nothing on disk at all (no merge-block, arch-hold, or
#      hold-notice marker) closes nothing.
#   3. ARCH-HOLD ALSO CLOSES — an arch-hold-only clear (external PR, no
#      merge-block) closes the bead too; cleared_any is not merge-block-specific.
#   3b. BARE HUMAN-HOLD ALSO CLOSES (gm-42792w addendum) — a contributor PR
#      held via escalate_to_human_hold's default mayor-escalation route gets
#      neither a merge-block marker (own-PR-only) nor an arch-hold marker (no
#      arch trigger) — only the hold-notice marker every hold gets. Before this
#      fix, cleared_any stayed 0 for this class entirely, so clearing it was a
#      silent no-op: no bead close, no blessed-review publish, no queue
#      release, even though the marker (the only thing that ever sets it) was
#      genuinely removed by mayor/operator calling this script.
#   4. FALLBACK SWEEP — a marker with no triage_bead_id (predates the routing
#      stamp) or no marker at all falls back to a bd list --label sweep,
#      matching by metadata first, then by title prefix; closes every match;
#      a bd list failure or an empty result closes nothing and does not crash.
#   5. NON-FATAL — a failing `bd close` warns but still lets clear-hold finish
#      (the hold-notice marker is still removed, exit code is still 0).
#   6. ATTRIBUTION — the close reason names GC_AGENT (default "mayor").
#   7. CONTRACT — static greps: close_triage_bead is defined, gated on
#      cleared_any, and runs before the hold-notice marker is removed.
#
# HERMETIC: stubs `gh` and `bd` on PATH, logs every call to $CALL_LOG. No run
# dir is ever seeded, so post_blessed_review/complete_auto_merge stay in their
# own early no-op branches — this test is scoped to the bead-closing behavior
# only, not the publish/merge machinery already covered by
# test-clear-hold-publishes-review.sh. Merge-block markers are seeded with a
# non-auto-merge verdict for the same reason: it keeps complete_auto_merge out
# of the gh-stub-richness business entirely.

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
BIN="$ROOT/bin"; mkdir -p "$BIN"
CALL_LOG="$ROOT/calls.log"
BD_LIST_JSON="$ROOT/bd_list.json"
BD_LIST_FAIL="$ROOT/bd_list_fail"
BD_CLOSE_FAIL="$ROOT/bd_close_fail"

# Minimal gh: only the arch-hold-clear path's two calls (live head lookup +
# label removal) are ever reached in this test's scope (merge-block markers
# below are always seeded with a non-auto-merge verdict, so complete_auto_merge
# returns before it would touch gh at all).
cat > "$BIN/gh" <<EOF
#!/usr/bin/env bash
echo "gh \$*" >> "$CALL_LOG"
case "\$*" in
  *"pr view"*--jq*headRefOid*) echo "HEADSHA" ;;
  *"pr view"*)                 echo '{}' ;;
  *) : ;;
esac
exit 0
EOF
chmod +x "$BIN/gh"

# bd: `list` answers from a seeded JSON fixture (or fails outright under
# BD_LIST_FAIL, exercising close_triage_bead's `|| echo '[]'` fallback on a
# real nonzero exit rather than just an empty file); `close` logs the id +
# full args (so a case can assert on --reason text) and can be made to fail
# via BD_CLOSE_FAIL, to prove a failed close does not abort the rest of the
# clear.
cat > "$BIN/bd" <<EOF
#!/usr/bin/env bash
echo "bd \$*" >> "$CALL_LOG"
case "\${1:-}" in
  list)  [[ -f "$BD_LIST_FAIL" ]] && exit 1; cat "$BD_LIST_JSON" 2>/dev/null || echo "[]" ;;
  close) [[ -f "$BD_CLOSE_FAIL" ]] && exit 1; exit 0 ;;
  *) exit 0 ;;
esac
exit 0
EOF
chmod +x "$BIN/bd"

REPO="gastownhall/gascity"; OWNER="gastownhall"; NAME="gascity"; PR=321
ART="$ROOT/art"

seed_marker() {  # [verdict] — non-auto-merge default keeps complete_auto_merge a no-op
    local mk; mk="$(mpr_merge_block_path "$ART" "$OWNER" "$NAME" "$PR")"
    mkdir -p "$(dirname "$mk")"
    jq -n --arg v "${1-fix-merge}" '{active:true, verdict:$v, head_sha:"HEADSHA"}' > "$mk"
}

seed_arch_marker() {
    local mk; mk="$(mpr_arch_hold_path "$ART" "$OWNER" "$NAME" "$PR")"
    mkdir -p "$(dirname "$mk")"
    jq -n '{arch_hold:true, head_sha:"HEADSHA", summary:"fundamental change", metric_ids:["M4"]}' > "$mk"
}

seed_hn_marker() {  # [triage_bead_id] — omit to seed a marker with no id stamped
    local mk; mk="$(mpr_hold_notice_path "$ART" "$OWNER" "$NAME" "$PR")"
    mkdir -p "$(dirname "$mk")"
    if [[ -n "${1:-}" ]]; then
        jq -n --arg id "$1" '{signature:"codeql-veto", head_sha:"HEADSHA", triage_bead_id:$id, mail_id:"mail-1"}' > "$mk"
    else
        jq -n '{signature:"codeql-veto", head_sha:"HEADSHA"}' > "$mk"
    fi
}

hn_marker_path() { mpr_hold_notice_path "$ART" "$OWNER" "$NAME" "$PR"; }

seed_bd_list() { printf '%s' "$1" > "$BD_LIST_JSON"; }  # raw JSON array text

meta_triage_bead() {  # id repo number
    printf '{"id": "%s", "title": "mpr: %s#%s held for human review", "metadata": {"mpr.repo": "%s", "mpr.pr_number": "%s"}}' \
        "$1" "$2" "$3" "$2" "$3"
}
title_only_triage_bead() {  # id repo number suffix
    printf '{"id": "%s", "title": "mpr: %s#%s %s"}' "$1" "$2" "$3" "$4"
}

run_clear_hold() {  # extra env passed as KEY=VAL args
    : > "$CALL_LOG"
    # GC_CITY_ROOT pinned inside $ROOT so release_from_order_queue's
    # order-review-queue.py --release-hold resolves its state file into the
    # sandbox instead of the real repo (it defaults to two dirs up from
    # clear-hold.sh's own location — see clear-hold.sh's GC_CITY_ROOT
    # bootstrap). A fake PR key never has a real entry there either way, but
    # this keeps the test from ever touching real queue state at all.
    # -u GC_AGENT: this agent session's own GC_AGENT (pack-author.pack-author)
    # is inherited by `env` otherwise, silently defeating the
    # default-attribution case below. A test that wants an override passes
    # GC_AGENT=... in "$@", which re-adds it after the strip.
    env -u GC_AGENT PATH="$BIN:$PATH" GC_MPR_ARTIFACT_ROOT="$ART" GC_CITY_ROOT="$ROOT" "$@" \
        bash "$CLEAR_HOLD" --repo "$REPO" --pr "$PR" >"$ROOT/out.txt" 2>&1
    echo $?
}

reset_all() {
    rm -rf "$ART"; echo "[]" > "$BD_LIST_JSON"; rm -f "$BD_CLOSE_FAIL" "$BD_LIST_FAIL"
}

# ── 1. INTEGRATION: marker-stamped id, merge-block clear, closes exactly that bead ──
reset_all; seed_marker; seed_hn_marker "gm-triage01"
run_clear_hold >/dev/null
assert_true  "closes_marker_stamped_id" grep -q '^bd close gm-triage01 --reason' "$CALL_LOG"
assert_true  "reason_names_clear_hold"  grep -q 'Hold cleared via clear-hold' "$CALL_LOG"
assert_true  "reason_names_bead"        grep -q 'gm-86eapw' "$CALL_LOG"
assert_false "reason_not_prefixed_obe"  grep -q -- '--reason OBE:' "$CALL_LOG"
assert_true  "logs_close_line"          grep -q 'closed triage bead gm-triage01' "$ROOT/out.txt"

# ── 2. GATING: nothing on disk at all closes nothing ────────────────────────────
reset_all
run_clear_hold >/dev/null
assert_false "nothing_cleared_no_close" grep -q '^bd close' "$CALL_LOG"

# ── 3. ARCH-HOLD-ONLY clear also closes the bead (cleared_any isn't merge-block-only) ──
reset_all; seed_arch_marker; seed_hn_marker "gm-archclose"
run_clear_hold >/dev/null
assert_true "archonly_closes_bead" grep -q '^bd close gm-archclose --reason' "$CALL_LOG"

# ── 3b. BARE HUMAN-HOLD (gm-42792w addendum): hn_marker only, no MB/AH marker ──
# This is the exact shape escalate_to_human_hold's default mayor-escalation
# route leaves on disk for a contributor PR: no merge-block (own-PR-only), no
# arch-hold (no arch trigger), just the hold-notice every hold gets. Before
# the fix, cleared_any stayed 0 here and this whole block silently did nothing.
reset_all; seed_hn_marker "gm-barehold"
run_clear_hold >/dev/null
assert_true  "bare_hold_closes_bead"    grep -q '^bd close gm-barehold --reason' "$CALL_LOG"
assert_true  "bare_hold_detected_log"   grep -q 'no merge-block/arch-hold marker' "$ROOT/out.txt"
assert_false "bare_hold_marker_removed" test -f "$(hn_marker_path)"

# 3c. Bare human-hold with NO stamped triage_bead_id still falls back to the sweep.
reset_all; seed_hn_marker   # marker present, no id argument
seed_bd_list "[$(meta_triage_bead gm-baremeta "$REPO" "$PR")]"
run_clear_hold >/dev/null
assert_true "bare_hold_fallback_closes" grep -q '^bd close gm-baremeta --reason' "$CALL_LOG"

# ── 4. FALLBACK: marker has no id → sweep by metadata ──────────────────────────
reset_all; seed_marker; seed_hn_marker   # no id argument -> marker present, no triage_bead_id
seed_bd_list "[$(meta_triage_bead gm-meta01 "$REPO" "$PR")]"
run_clear_hold >/dev/null
assert_true "fallback_queries_bd_list"    grep -q '^bd list .*--label mpr-hold-triage' "$CALL_LOG"
assert_true "fallback_closes_metadata_match" grep -q '^bd close gm-meta01 --reason' "$CALL_LOG"

# ── 4b. FALLBACK: no marker file at all → same sweep path ──────────────────────
reset_all; seed_marker   # no seed_hn_marker call at all
seed_bd_list "[$(meta_triage_bead gm-meta02 "$REPO" "$PR")]"
run_clear_hold >/dev/null
assert_true "no_marker_falls_back" grep -q '^bd close gm-meta02 --reason' "$CALL_LOG"

# ── 5. FALLBACK: metadata absent, title-prefix match still closes ──────────────
reset_all; seed_marker; seed_hn_marker
seed_bd_list "[$(title_only_triage_bead gm-title01 "$REPO" "$PR" 'held for human review')]"
run_clear_hold >/dev/null
assert_true "fallback_title_match_closes" grep -q '^bd close gm-title01 --reason' "$CALL_LOG"

# 5b. Title-prefix match must not blur PR 32 into PR 321 (digit-prefix guard).
reset_all; seed_marker; seed_hn_marker
seed_bd_list "[$(title_only_triage_bead gm-wrongpr "$REPO" 32 'held for human review')]"
run_clear_hold >/dev/null
assert_false "title_match_respects_pr_boundary" grep -q '^bd close gm-wrongpr' "$CALL_LOG"

# ── 6. FALLBACK: multiple pre-fix orphans for the same PR all close ────────────
reset_all; seed_marker; seed_hn_marker
seed_bd_list "[$(meta_triage_bead gm-dup01 "$REPO" "$PR"), $(meta_triage_bead gm-dup02 "$REPO" "$PR")]"
run_clear_hold >/dev/null
assert_true "fallback_closes_first_dup"  grep -q '^bd close gm-dup01 --reason' "$CALL_LOG"
assert_true "fallback_closes_second_dup" grep -q '^bd close gm-dup02 --reason' "$CALL_LOG"

# ── 7. FALLBACK: no candidates at all → no close, no crash ─────────────────────
reset_all; seed_marker; seed_hn_marker   # marker present, no id; bd list stays "[]"
rc="$(run_clear_hold)"
assert_false "no_candidates_no_close" grep -q '^bd close' "$CALL_LOG"
[[ "$rc" == "0" ]] && record_pass "no_candidates_exit_zero" || record_fail "no_candidates_exit_zero" "exited $rc"

# ── 8. bd list itself exiting nonzero degrades to "no candidates", no crash ────
reset_all; seed_marker; seed_hn_marker
touch "$BD_LIST_FAIL"
rc="$(run_clear_hold)"
assert_false "bd_list_failure_no_close" grep -q '^bd close' "$CALL_LOG"
[[ "$rc" == "0" ]] && record_pass "bd_list_failure_exit_zero" || record_fail "bd_list_failure_exit_zero" "exited $rc"
rm -f "$BD_LIST_FAIL"

# ── 9. A failing bd close warns but does not abort the rest of the clear ───────
reset_all; seed_marker; seed_hn_marker "gm-willfail"
touch "$BD_CLOSE_FAIL"
rc="$(run_clear_hold)"
assert_true  "failed_close_attempted" grep -q '^bd close gm-willfail' "$CALL_LOG"
assert_true  "failed_close_warns"     grep -q 'WARNING: failed to close triage bead gm-willfail' "$ROOT/out.txt"
[[ "$rc" == "0" ]] && record_pass "failed_close_still_exits_zero" || record_fail "failed_close_still_exits_zero" "exited $rc"
assert_false "failed_close_marker_still_removed" test -f "$(hn_marker_path)"
rm -f "$BD_CLOSE_FAIL"

# ── 10. The hold-notice marker is still removed after a successful close (regression guard) ──
reset_all; seed_marker; seed_hn_marker "gm-triage10"
run_clear_hold >/dev/null
assert_false "marker_removed_after_close" test -f "$(hn_marker_path)"
assert_true  "marker_removal_still_logged" grep -q 'reset standing hold-notice' "$ROOT/out.txt"

# ── 11. ATTRIBUTION: reason names GC_AGENT, default "mayor" ────────────────────
reset_all; seed_marker; seed_hn_marker "gm-attr01"
run_clear_hold >/dev/null
assert_true "default_attribution_is_mayor" grep -q -- '--reason Hold cleared via clear-hold by mayor ' "$CALL_LOG"

reset_all; seed_marker; seed_hn_marker "gm-attr02"
run_clear_hold GC_AGENT=operator >/dev/null
assert_true "attribution_respects_gc_agent" grep -q -- '--reason Hold cleared via clear-hold by operator ' "$CALL_LOG"

# ── 12. CONTRACT: static wiring ─────────────────────────────────────────────────
assert_true "close_triage_bead_defined" grep -q '^close_triage_bead() {' "$CLEAR_HOLD"
assert_true "close_triage_bead_called"  grep -q '^close_triage_bead$' "$CLEAR_HOLD"
assert_true "gated_on_cleared_any" bash -c \
    "awk '/^close_triage_bead\(\) \{/,/^\}/' '$CLEAR_HOLD' | grep -q 'cleared_any'"
# The call must precede the marker rm -f, since it reads HN_MARKER before this
# removes it — anchoring on the region between the function's own closing
# brace and the `rm -f \"\$HN_MARKER\"` line, rather than a whole-file grep,
# proves ORDER rather than just co-occurrence.
between_region="$(awk '
    /^close_triage_bead\(\) \{/ { inf = 1 }
    inf && /^\}/                { inf = 0; seen = 1; next }
    seen                        { print }
    seen && /rm -f "\$HN_MARKER"/ { exit }
' "$CLEAR_HOLD")"
assert_true "close_called_before_marker_rm" grep -q '^close_triage_bead$' <<<"$between_region"
if awk '/^close_triage_bead\(\) \{/,/^\}/' "$CLEAR_HOLD" | grep -q '"OBE:'; then
    record_fail "reason_not_hardcoded_obe" "close_triage_bead's reason text starts with OBE:"
else record_pass "reason_not_hardcoded_obe"; fi

echo "[test-clear-hold-closes-triage-bead] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
