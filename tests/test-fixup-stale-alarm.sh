#!/usr/bin/env bash
#
# test-fixup-stale-alarm.sh — gm-qgc5yg parts (b)/(c): the periodic sweep over
# fixup-pending.json markers (written by publish-review.sh — see
# test-fixup-pending-marker.sh for that half) must alarm mayor exactly once
# per stale episode, and must self-clear the moment either ground truth
# (fix landed, or the PR resolved upstream) makes the marker obsolete.
#
# WHAT THIS GUARDS
#   1. A marker below the 48h staleness threshold is left alone: no alarm,
#      no clear.
#   2. A marker at/above the threshold, with no applied fix found locally and
#      the PR still open upstream, alarms mayor once and stamps alarmed_at.
#   3. A repeat sweep of that SAME episode (alarmed_at already stamped) stays
#      quiet — no duplicate mail.
#   4. fix_applied() is checked BEFORE any gh call: a marker whose PR
#      directory holds an applied fix-executor run clears with no alarm and
#      no upstream lookup at all (proven here by never creating a gh fixture
#      for it).
#   5. upstream_state() clears a marker whose PR is no longer open, no alarm.
#   6. A single gh api failure skips just that marker (fail-closed, retried
#      next run) without disturbing a sibling marker that resolves fine in
#      the same sweep.
#   7. A fresh episode (new head, alarmed_at reset) that is ALSO already
#      stale independently re-alarms even at a marker path that was alarmed
#      before — "re-arm after clearing" needs no special-case code because
#      episode identity already resets first_flagged_ts/alarmed_at (see
#      test-fixup-pending-marker.sh's reset-on-different-head case).
#   8. Every gh lookup failing in one run reads as GitHub itself being
#      unreachable and alerts mayor once, then respects a cooldown
#      (gm-cu1ig8: no mail on ordinary outcomes; this is the one exception).
#   9. MPR_FIXUP_ALARM_DRY_RUN=1 makes no marker writes/deletes and no real
#      mail, for both the clear path and the alarm path.
#
# HERMETIC: stubs `gh` and `gc` on PATH; no `bd` calls exist in this script.
# No network calls, no real mail. Markers live under a private ARTIFACT_ROOT
# tmpdir, never the real .gc/maintainer-pr-review.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/fixup-stale-alarm.py"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "missing '$3' in: $2"; fi; }
assert_not_contains() { if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "unexpectedly contains '$3'"; fi; }

TMP="$(mpr_test_tmpdir)"
mkdir -p "$TMP/bin" "$TMP/city" "$TMP/artifacts" "$TMP/gh_fixtures"

export ARTIFACT_ROOT="$TMP/artifacts"
export GH_FIXTURE_DIR="$TMP/gh_fixtures"
export GC_MAIL_CAPTURE="$TMP/mail_capture.log"

# Stub gh: `gh api repos/<owner>/<repo>/issues/<number> --jq '...'` looks up a
# canned fixture that already IS the post-jq shape ({state, merged}) — same
# idiom as test-obe-hold-sweep.sh, since the real gh evaluates --jq itself
# before this script ever sees stdout. A missing fixture means "this lookup
# fails this run".
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "api" ]]; then
  path="$2"
  rest="${path#repos/}"
  number="${rest##*/issues/}"
  repo="${rest%/issues/*}"
  key="${repo//\//__}__${number}"
  fixture="$GH_FIXTURE_DIR/$key.json"
  if [[ -f "$fixture" ]]; then
    cat "$fixture"
    exit 0
  fi
  echo "stub: no gh fixture for $repo#$number" >&2
  exit 1
fi
exit 0
STUB
chmod +x "$TMP/bin/gh"

# Stub gc: only `gc mail send mayor -s ... -m ...` is ever called by this
# script (no mark-read, no bd calls at all).
cat > "$TMP/bin/gc" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "mail" && "${2:-}" == "send" ]]; then
  shift 2
  subject=""; body=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -s) subject="$2"; shift 2 ;;
      -m) body="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  { echo "SUBJECT: $subject"; echo "$body"; } >> "$GC_MAIL_CAPTURE"
  exit 0
fi
exit 0
STUB
chmod +x "$TMP/bin/gc"

export PATH="$TMP/bin:$PATH"

hours_ago() { date -u -d "-$1 hours" +%Y-%m-%dT%H:%M:%SZ; }

marker_dir() { # repo_full pr
  printf '%s/%s/pr-%s' "$ARTIFACT_ROOT" "${1/\//-}" "$2"
}

seed_marker() { # repo_full pr head first_ts alarmed_at [category]
  local repo="$1" pr="$2" head="$3" first="$4" alarmed="$5" category="${6:-fix-merge}"
  local dir; dir="$(marker_dir "$repo" "$pr")"
  mkdir -p "$dir"
  jq -n --arg repo "$repo" --arg pr "$pr" --arg head "$head" --arg category "$category" \
      --arg first "$first" --arg last "$first" --arg alarmed "$alarmed" \
      '{pending: true, repo: $repo, pr_number: $pr, head_sha: $head,
        category: $category, first_flagged_ts: $first, last_seen_ts: $last,
        alarmed_at: $alarmed}' \
      > "$dir/fixup-pending.json"
}

seed_applied_run() { # repo_full pr run_label status [commit]
  local repo="$1" pr="$2" run_label="$3" status="$4" commit="${5:-}"
  local dir; dir="$(marker_dir "$repo" "$pr")/runs/$run_label"
  mkdir -p "$dir"
  jq -n --arg status "$status" --arg commit "$commit" '{status: $status, commit: $commit}' \
      > "$dir/fix-executor.json"
}

gh_ok() { # repo number state merged
  local key="${1//\//__}__${2}"
  printf '{"state": "%s", "merged": %s}\n' "$3" "$4" > "$GH_FIXTURE_DIR/$key.json"
}
gh_fail() { # repo number
  local key="${1//\//__}__${2}"
  rm -f "$GH_FIXTURE_DIR/$key.json"
}

reset_state() {
  rm -rf "$TMP/artifacts" "$TMP/city" "$TMP/gh_fixtures"
  mkdir -p "$TMP/artifacts" "$TMP/city" "$TMP/gh_fixtures"
  : > "$GC_MAIL_CAPTURE"
}

run() {
  MPR_FIXUP_ALARM_DRY_RUN="${DRY:-0}" GC_CITY_ROOT="$TMP/city" ARTIFACT_ROOT="$ARTIFACT_ROOT" \
    python3 "$SCRIPT" 2>&1
}

echo "a fresh marker (below 48h) is left alone — no alarm, no clear:"
reset_state
seed_marker acme/widget 100 headA "$(hours_ago 1)" ""
gh_ok acme/widget 100 open false
out="$(run)"
if [[ -f "$(marker_dir acme/widget 100)/fixup-pending.json" ]]; then
  record_pass "fresh marker survives"
else
  record_fail "fresh marker survives" "marker was deleted"
fi
assert_eq "no mail on a fresh marker" "$(cat "$GC_MAIL_CAPTURE")" ""
assert_contains "summary shows fresh=1" "$out" "fresh=1"

echo "a marker past 48h, no applied fix, PR still open → alarms once:"
reset_state
seed_marker acme/widget 200 headB "$(hours_ago 50)" ""
gh_ok acme/widget 200 open false
out="$(run)"
assert_contains "mail names the PR" "$(cat "$GC_MAIL_CAPTURE")" "acme/widget#200"
assert_contains "mail cites the threshold breach" "$(cat "$GC_MAIL_CAPTURE")" "still unpushed"
marker_file="$(marker_dir acme/widget 200)/fixup-pending.json"
if [[ -f "$marker_file" ]]; then
  record_pass "alarmed marker is stamped, not deleted"
  alarmed_at="$(jq -r '.alarmed_at' "$marker_file")"
  if [[ -n "$alarmed_at" ]]; then
    record_pass "alarmed_at is stamped onto the marker"
  else
    record_fail "alarmed_at is stamped onto the marker" "still empty"
  fi
else
  record_fail "alarmed marker is stamped, not deleted" "marker file is gone"
fi
assert_contains "summary shows alarmed=1" "$out" "alarmed=1"

echo "a repeat sweep of the same alarmed episode stays quiet:"
# (continues the state from the previous case on purpose — same episode)
: > "$GC_MAIL_CAPTURE"
out2="$(run)"
assert_eq "no duplicate mail for the same episode" "$(cat "$GC_MAIL_CAPTURE")" ""
assert_contains "summary shows already_alarmed=1" "$out2" "already_alarmed=1"

echo "fix_applied() is checked before any gh call — clears with no alarm, no lookup:"
reset_state
seed_marker acme/widget 300 headC "$(hours_ago 50)" ""
seed_applied_run acme/widget 300 run1 applied commitsha123
# deliberately no gh_ok/gh_fail fixture for 300 — if upstream_state() were
# ever reached for this marker, the stub would fail the lookup and this
# would show up as errors=1 in the summary instead of cleared_applied=1.
out="$(run)"
if [[ -f "$(marker_dir acme/widget 300)/fixup-pending.json" ]]; then
  record_fail "applied fix clears the marker" "marker still present"
else
  record_pass "applied fix clears the marker"
fi
assert_eq "no mail on an applied-fix clear" "$(cat "$GC_MAIL_CAPTURE")" ""
assert_contains "summary shows cleared_applied=1" "$out" "cleared_applied=1"
assert_contains "no gh lookup was needed" "$out" "checked=0"

echo "upstream no longer open → clears with no alarm:"
reset_state
seed_marker acme/widget 400 headD "$(hours_ago 50)" ""
gh_ok acme/widget 400 closed true
out="$(run)"
if [[ -f "$(marker_dir acme/widget 400)/fixup-pending.json" ]]; then
  record_fail "closed-upstream clears the marker" "marker still present"
else
  record_pass "closed-upstream clears the marker"
fi
assert_eq "no mail on a closed-upstream clear" "$(cat "$GC_MAIL_CAPTURE")" ""
assert_contains "summary shows cleared_closed=1" "$out" "cleared_closed=1"

echo "a single gh api failure skips just that marker, not a sibling that resolves fine:"
reset_state
seed_marker acme/widget 500 headE "$(hours_ago 50)" ""
seed_marker acme/other 501 headF "$(hours_ago 1)" ""
gh_fail acme/widget 500
gh_ok acme/other 501 open false
out="$(run)"
if [[ -f "$(marker_dir acme/widget 500)/fixup-pending.json" ]]; then
  record_pass "the failing marker is left in place"
else
  record_fail "the failing marker is left in place" "marker was removed despite a lookup failure"
fi
if [[ -f "$(marker_dir acme/other 501)/fixup-pending.json" ]]; then
  record_pass "the sibling fresh marker is untouched"
else
  record_fail "the sibling fresh marker is untouched" "marker was removed"
fi
assert_eq "no mail (not a fully-blind run)" "$(cat "$GC_MAIL_CAPTURE")" ""
assert_contains "summary shows errors=1" "$out" "errors=1"
assert_contains "summary shows checked=2" "$out" "checked=2"

echo "a fresh episode that is already stale re-alarms, even at a path alarmed before:"
reset_state
seed_marker acme/widget 600 headG "$(hours_ago 50)" ""
gh_ok acme/widget 600 open false
run >/dev/null
assert_contains "first episode alarms" "$(cat "$GC_MAIL_CAPTURE")" "acme/widget#600"
: > "$GC_MAIL_CAPTURE"
# Simulate: the old episode cleared and a NEW promise (different head) took
# its place, already stale by the time this sweep sees it — exactly what
# publish-review.sh's reset-on-different-head behavior produces (see
# test-fixup-pending-marker.sh).
seed_marker acme/widget 600 headH "$(hours_ago 49)" ""
out2="$(run)"
assert_contains "the new episode independently re-alarms" "$(cat "$GC_MAIL_CAPTURE")" "acme/widget#600"
assert_contains "summary shows alarmed=1 again" "$out2" "alarmed=1"

echo "every gh lookup failing alerts mayor once, then respects the cooldown:"
reset_state
seed_marker acme/widget 700 headI "$(hours_ago 50)" ""
gh_fail acme/widget 700
run >/dev/null
assert_contains "first all-blind run alerts mayor" "$(cat "$GC_MAIL_CAPTURE")" "blind this run"
: > "$GC_MAIL_CAPTURE"
run >/dev/null
assert_eq "second all-blind run stays quiet (cooldown)" "$(cat "$GC_MAIL_CAPTURE")" ""

echo "DRY RUN makes no writes at all — neither a clear nor an alarm stamp:"
reset_state
seed_marker acme/dryclear 900 headJ "$(hours_ago 50)" ""
seed_applied_run acme/dryclear 900 run1 applied commitsha456
seed_marker acme/dryalarm 901 headK "$(hours_ago 50)" ""
gh_ok acme/dryalarm 901 open false
DRY=1 out="$(run)"
if [[ -f "$(marker_dir acme/dryclear 900)/fixup-pending.json" ]]; then
  record_pass "dry-run does not delete a clearable marker"
else
  record_fail "dry-run does not delete a clearable marker" "marker was deleted"
fi
alarmed_at="$(jq -r '.alarmed_at' "$(marker_dir acme/dryalarm 901)/fixup-pending.json" 2>/dev/null)"
assert_eq "dry-run does not stamp alarmed_at" "$alarmed_at" ""
assert_eq "dry-run sends no real mail" "$(cat "$GC_MAIL_CAPTURE")" ""
assert_contains "dry-run logs the would-be clear" "$out" "DRY: would clear"
assert_contains "dry-run logs the would-be mail" "$out" "DRY: would mail mayor"
DRY=0

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
