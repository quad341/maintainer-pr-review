#!/usr/bin/env bash
#
# test-queue-rederive.sh — the arch-hold RE-DERIVE TIER in the queue dispatcher
# (gm-ehl3j Finding C).
#
# WHAT IS BEING PINNED
#   Finding A versioned the arch-hold MARKER so a superseded gate re-derives.
#   That fix was inert in production because a SECOND cache sits in front of it:
#   first_due_pr treats a terminal "processed" entry on an unchanged head as
#   done forever, and an arch-hold run records exactly that. Finding C is the
#   same version check one layer up, added as the LOWEST-priority tier.
#
#   Three properties matter and each has cases below:
#     1. AGREEMENT — the Python gate hash equals the bash one that stamps
#        markers. If these ever drift, every marker looks stale and the tier
#        re-derives the whole population forever. This is the load-bearing test.
#     2. NO STARVATION — an ordinary due PR always wins over a re-derive. This
#        is the mayor's #4628 concern, and it is a structural property (tier
#        order), not a tuning outcome, so it is asserted directly.
#     3. CLASS + PACING — a human-gated hold (M3; membership lives in
#        scripts/arch-hold-classes.env) is never re-derived, while a
#        non-human-gated one (M4, and M1 since the gm-zodvo ruling) always is;
#        mergeable PRs go first, and the interval bounds idle burn.
#
# Pure-function style, matching test-queue-prioritization.sh: import
# scripts/order-review-queue.py via importlib and monkeypatch fetch_open_prs so
# nothing shells out to gh. Markers are written into a temp ARTIFACT_ROOT.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
source "$TEST_DIR/lib/tmp.sh"

TMP_ROOT="$(mpr_test_tmpdir)"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected '$expected', got '$actual'"
    fi
}

# write_marker PR_NUMBER HEAD_SHA METRIC_IDS_JSON GATE_VERSION
# Lays down an arch-hold.json in the temp artifact root at the same path
# mpr_arch_hold_path() would produce.
write_marker() {
    local pr="$1" head="$2" metrics="$3" gate="$4"
    local dir="$TMP_ROOT/artifacts/gastownhall-gascity/pr-${pr}"
    mkdir -p "$dir"
    cat > "$dir/arch-hold.json" <<EOF
{
  "arch_hold": true,
  "head_sha": "$head",
  "summary": "critical-path scrutiny [M4]",
  "metric_ids": $metrics,
  "gate_version": "$gate",
  "first_held_ts": "2026-07-01T00:00:00Z",
  "last_held_ts": "2026-07-24T00:00:00Z"
}
EOF
}

# ---------------- 1. cross-language gate-version agreement ----------------
#
# THE load-bearing case. mpr_arch_gate_version (bash, hold-notice-lib.sh) STAMPS
# the value; arch_gate_version (python, this dispatcher) COMPARES against it. A
# drift in either direction is silent and catastrophic in opposite ways: if
# python's differs, every marker reads as stale and the tier never stops
# re-deriving; if a future refactor points them at different files, the tier
# stops firing and Finding A goes inert again exactly as it did before.

case_gate_version_agrees_across_languages() {
    local bash_ver py_ver
    bash_ver="$(bash -c "source '$PACK_DIR/scripts/hold-notice-lib.sh' >/dev/null 2>&1; mpr_arch_gate_version")"
    py_ver="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.arch_gate_version())
PY
)"
    if [[ -z "$bash_ver" ]]; then
        record_fail "gate_version.agrees_across_languages" "bash side produced an empty version"
        return
    fi
    assert_eq "gate_version.agrees_across_languages" "$bash_ver" "$py_ver"
}

case_gate_version_is_16_hex() {
    local py_ver
    py_ver="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.arch_gate_version())
PY
)"
    if [[ "$py_ver" =~ ^[0-9a-f]{16}$ ]]; then
        record_pass "gate_version.is_16_hex"
    else
        record_fail "gate_version.is_16_hex" "got '$py_ver'"
    fi
}

case_gate_version_tracks_content() {
    # Point the module at a different file via a copy: a changed gate must yield
    # a changed version, else nothing ever invalidates.
    local v1 v2
    v1="$(python3 - "$SCRIPT" "$TMP_ROOT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
p = pathlib.Path(sys.argv[2]) / "gate-a.sh"; p.write_text("# gate A\n")
m.ARCH_GATE_LIB = p
print(m.arch_gate_version())
PY
)"
    v2="$(python3 - "$SCRIPT" "$TMP_ROOT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
p = pathlib.Path(sys.argv[2]) / "gate-b.sh"; p.write_text("# gate B\n")
m.ARCH_GATE_LIB = p
print(m.arch_gate_version())
PY
)"
    if [[ -n "$v1" && "$v1" != "$v2" ]]; then
        record_pass "gate_version.tracks_content"
    else
        record_fail "gate_version.tracks_content" "v1='$v1' v2='$v2'"
    fi
}

case_gate_version_missing_file_is_empty() {
    assert_eq "gate_version.missing_file_is_empty" "" \
      "$(python3 - "$SCRIPT" "$TMP_ROOT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.ARCH_GATE_LIB = pathlib.Path(sys.argv[2]) / "does-not-exist.sh"
print(m.arch_gate_version())
PY
)"
}

# ---------------- 2. arch_hold_stale — the marker class matrix ----------------

check_stale() {
    local pr="$1" pr_head="$2" gate="$3"
    ARTIFACT_ROOT="$TMP_ROOT/artifacts" python3 - "$SCRIPT" "$pr" "$pr_head" "$gate" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
pr = {"number": int(sys.argv[2]), "headRefOid": sys.argv[3]}
print("true" if m.arch_hold_stale("gastownhall/gascity", pr, sys.argv[4]) else "false")
PY
}

case_stale_no_marker_is_false() {
    assert_eq "stale.no_marker" "false" "$(check_stale 9001 shaA curgate)"
}

case_stale_m4_superseded_gate_is_true() {
    write_marker 9002 shaA '["M4"]' oldgate
    assert_eq "stale.m4_superseded_gate" "true" "$(check_stale 9002 shaA curgate)"
}

case_stale_m4_current_gate_is_false() {
    # Already re-derived under this gate — must not be picked again, or the tier
    # would loop on the same PR forever instead of draining.
    write_marker 9003 shaA '["M4"]' curgate
    assert_eq "stale.m4_current_gate" "false" "$(check_stale 9003 shaA curgate)"
}

case_stale_m4_legacy_unversioned_is_true() {
    # The one-shot migration: pre-Finding-A markers carry no gate_version.
    write_marker 9004 shaA '["M4"]' ""
    assert_eq "stale.m4_legacy_unversioned" "true" "$(check_stale 9004 shaA curgate)"
}

case_stale_m3_human_gate_is_false() {
    # gm-tiinr's quota saving, preserved for the metrics that are STILL
    # human-gated: an M3 hold is not ensemble-overridable, so re-running it
    # cannot change the outcome and the re-derive tier must skip it.
    write_marker 9005 shaA '["M3"]' ""
    assert_eq "stale.m3_human_gate" "false" "$(check_stale 9005 shaA curgate)"
}

case_stale_m1_now_rederives() {
    # THE gm-zodvo REGRESSION GUARD (gm-3ktt7). M1 used to be human-gated, and
    # the class rule was written as the negation `any metric != "M4"`. When the
    # operator removed the M1 hold, that negation still classified every M1
    # marker as human-gated — so the ~24 PRs held on M1 could never re-derive and
    # would each have needed clearing by hand. M1 markers MUST now be stale.
    write_marker 9006 shaA '["M1"]' ""
    assert_eq "stale.m1_now_rederives" "true" "$(check_stale 9006 shaA curgate)"
}

case_stale_mixed_class_prefers_human_gate() {
    # One human-gated id anywhere on the marker wins: M3 pins it even beside M4.
    write_marker 9007 shaA '["M3","M4"]' ""
    assert_eq "stale.mixed_class_prefers_human_gate" "false" "$(check_stale 9007 shaA curgate)"
}

case_stale_mixed_nonhuman_class_rederives() {
    # …and a mix of two NON-human-gated ids has nothing to pin it, so it re-derives.
    write_marker 9008 shaA '["M1","M4"]' ""
    assert_eq "stale.mixed_nonhuman_rederives" "true" "$(check_stale 9008 shaA curgate)"
}

case_stale_unclassed_is_true() {
    # No metric_ids recorded: fail TOWARD review, matching the bash side's
    # "unknown class fails to review" behaviour. 34 live markers look like this.
    write_marker 9007 shaA '[]' ""
    assert_eq "stale.unclassed_fails_to_review" "true" "$(check_stale 9007 shaA curgate)"
}

case_stale_head_moved_is_false() {
    # A moved head is already due via the ordinary path; this tier is only for
    # IDLE PRs, and claiming it here would double-count them.
    write_marker 9008 shaOLD '["M4"]' oldgate
    assert_eq "stale.head_moved" "false" "$(check_stale 9008 shaNEW curgate)"
}

case_stale_empty_gate_version_is_false() {
    # We could not hash our own gate — prove nothing, re-derive nothing.
    write_marker 9009 shaA '["M4"]' oldgate
    assert_eq "stale.unknowable_gate" "false" "$(check_stale 9009 shaA "")"
}

case_stale_corrupt_marker_is_false() {
    local dir="$TMP_ROOT/artifacts/gastownhall-gascity/pr-9010"
    mkdir -p "$dir"; printf 'not json{' > "$dir/arch-hold.json"
    assert_eq "stale.corrupt_marker" "false" "$(check_stale 9010 shaA curgate)"
}

# ---------------- 3. rederive_rank ----------------

check_rank() {
    python3 - "$SCRIPT" "$1" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.rederive_rank({"mergeable": sys.argv[2]} if sys.argv[2] != "__MISSING__" else {}))
PY
}

case_rank_mergeable_first()  { assert_eq "rank.mergeable"   "0" "$(check_rank MERGEABLE)"; }
case_rank_unknown_middle()   { assert_eq "rank.unknown"     "1" "$(check_rank UNKNOWN)"; }
case_rank_conflicting_last() { assert_eq "rank.conflicting" "2" "$(check_rank CONFLICTING)"; }
case_rank_missing_is_middle() {
    # Absent field is treated as UNKNOWN, not as a conflict.
    assert_eq "rank.missing_is_middle" "1" "$(check_rank __MISSING__)"
}

# ---------------- 4. rederive_due + first_due_pr integration ----------------
#
# Fixtures: PRs are fed through a monkeypatched fetch_open_prs, markers through
# the temp ARTIFACT_ROOT, gate version forced so the test does not depend on the
# real arch-hold-lib.sh content.

run_due() {
    local prs_json="$1" state_json="$2" now="$3" fn="${4:-first_due_pr}"
    ARTIFACT_ROOT="$TMP_ROOT/artifacts" \
    MAINTAINER_PR_REVIEW_REPOS="gastownhall/gascity" \
    MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341" \
    MPR_QUEUE_REDERIVE="${MPR_QUEUE_REDERIVE:-1}" \
    MPR_QUEUE_REDERIVE_MIN_INTERVAL_SECONDS="${MPR_QUEUE_REDERIVE_MIN_INTERVAL_SECONDS:-3600}" \
    python3 - "$SCRIPT" "$prs_json" "$state_json" "$now" "$fn" <<'PY' 2>/dev/null
import importlib.util, os, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prs = json.loads(sys.argv[2]); state = json.loads(sys.argv[3]); now = float(sys.argv[4])
m.fetch_open_prs = lambda repo: prs
m.is_pr_denied = lambda repo, number: False
m.arch_gate_version = lambda: "curgate"
m.detect_stacks = lambda all_prs, dotted_branch=False, excluded_lanes=frozenset(): {}
# gm-ackexu: pin the CodeQL half too, so no case reaches the network and the
# arch cases stay byte-identical (they set neither var; a PR with no recorded
# hold is never a CodeQL candidate whatever these resolve to).
m.codeql_veto_version = lambda: os.environ.get("TEST_VETO_VERSION", "curveto")
_alerts = os.environ.get("TEST_OPEN_ALERT_IDS", "")
if _alerts == "__UNKNOWN__":
    m.open_alert_ids = lambda repo: None
else:
    _ids = {int(tok) for tok in _alerts.split(",") if tok.strip()}
    m.open_alert_ids = lambda repo: _ids
due = getattr(m, sys.argv[5])(state, now)
if due is None:
    print("none")
else:
    repo, pr = due
    print(f"{pr['number']}{'!' if pr.get('_rederive') else ''}")
PY
}

# A PR that is in scope for the queue. Marker state is set per-case.
pr_obj() {
    local num="$1" head="$2" mergeable="${3:-MERGEABLE}"
    printf '{"number":%s,"headRefOid":"%s","mergeable":"%s","url":"https://x/%s","title":"t","isDraft":false,"author":{"login":"contrib"},"labels":[{"name":"status/needs-review-auto"}],"reviewRequests":[],"headRefName":"b%s"}' \
      "$num" "$head" "$mergeable" "$num" "$num"
}

# state entry marking a PR terminal on this head (what an arch-hold run records)
seen_processed() {
    printf '{"prs":{"gastownhall/gascity#%s":{"head_sha":"%s","last_status":"processed","decision":"needs-architectural-review"}}%s}' "$1" "$2" "${3:-}"
}

case_rederive_picked_when_nothing_else_due() {
    write_marker 9101 shaA '["M4"]' oldgate
    assert_eq "due.rederive_when_idle" "9101!" \
      "$(run_due "[$(pr_obj 9101 shaA)]" "$(seen_processed 9101 shaA)" 100000)"
}

case_ordinary_work_beats_rederive() {
    # THE starvation guarantee (mayor: #4628 must not queue behind a migration).
    # 9102 is a stale-marker re-derive candidate; 9103 is ordinary unseen work.
    # Ordinary must win even though the re-derive candidate sorts first by number.
    write_marker 9102 shaA '["M4"]' oldgate
    assert_eq "due.ordinary_beats_rederive" "9103" \
      "$(run_due "[$(pr_obj 9102 shaA),$(pr_obj 9103 shaB)]" "$(seen_processed 9102 shaA)" 100000)"
}

case_rederive_disabled_by_knob() {
    write_marker 9104 shaA '["M4"]' oldgate
    assert_eq "due.disabled_by_knob" "none" \
      "$(MPR_QUEUE_REDERIVE=0 run_due "[$(pr_obj 9104 shaA)]" "$(seen_processed 9104 shaA)" 100000)"
}

case_rederive_rate_limited_inside_window() {
    write_marker 9105 shaA '["M4"]' oldgate
    local st
    st="$(seen_processed 9105 shaA ',"last_rederive_ts":99000')"
    # now=100000, last=99000 -> 1000s elapsed, under the 3600s default.
    assert_eq "due.rate_limited_inside_window" "none" "$(run_due "[$(pr_obj 9105 shaA)]" "$st" 100000)"
}

case_rederive_allowed_after_window() {
    write_marker 9106 shaA '["M4"]' oldgate
    local st
    st="$(seen_processed 9106 shaA ',"last_rederive_ts":90000')"
    # 10000s elapsed > 3600s.
    assert_eq "due.allowed_after_window" "9106!" "$(run_due "[$(pr_obj 9106 shaA)]" "$st" 100000)"
}

case_rederive_interval_is_a_knob() {
    write_marker 9107 shaA '["M4"]' oldgate
    local st
    st="$(seen_processed 9107 shaA ',"last_rederive_ts":99000')"
    assert_eq "due.interval_is_a_knob" "9107!" \
      "$(MPR_QUEUE_REDERIVE_MIN_INTERVAL_SECONDS=60 run_due "[$(pr_obj 9107 shaA)]" "$st" 100000)"
}

case_rederive_prefers_mergeable() {
    # All three stale; MERGEABLE must go first even though it has the highest
    # PR number, i.e. rank beats the numeric tiebreak.
    write_marker 9108 shaA '["M4"]' oldgate
    write_marker 9109 shaA '["M4"]' oldgate
    write_marker 9110 shaA '["M4"]' oldgate
    local prs state
    prs="[$(pr_obj 9108 shaA CONFLICTING),$(pr_obj 9109 shaA UNKNOWN),$(pr_obj 9110 shaA MERGEABLE)]"
    state='{"prs":{"gastownhall/gascity#9108":{"head_sha":"shaA","last_status":"processed"},"gastownhall/gascity#9109":{"head_sha":"shaA","last_status":"processed"},"gastownhall/gascity#9110":{"head_sha":"shaA","last_status":"processed"}}}'
    assert_eq "due.prefers_mergeable" "9110!" "$(run_due "$prs" "$state" 100000)"
}

case_rederive_unknown_beats_conflicting() {
    write_marker 9111 shaA '["M4"]' oldgate
    write_marker 9112 shaA '["M4"]' oldgate
    local prs state
    prs="[$(pr_obj 9111 shaA CONFLICTING),$(pr_obj 9112 shaA UNKNOWN)]"
    state='{"prs":{"gastownhall/gascity#9111":{"head_sha":"shaA","last_status":"processed"},"gastownhall/gascity#9112":{"head_sha":"shaA","last_status":"processed"}}}'
    assert_eq "due.unknown_beats_conflicting" "9112!" "$(run_due "$prs" "$state" 100000)"
}

case_rederive_skips_conflicting() {
    # gm-hz4tn9: a CONFLICTING head must not be spent on even via the
    # lowest-priority re-derive tier -- same decide-before-spending
    # short-circuit as the ordinary path in first_due_pr. Unlike the two
    # cases above, this is the ONLY candidate: nothing to rank against, so it
    # only passes if CONFLICTING is excluded outright rather than just
    # ranked last.
    write_marker 9120 shaA '["M4"]' oldgate
    local state='{"prs":{"gastownhall/gascity#9120":{"head_sha":"shaA","last_status":"processed"}}}'
    assert_eq "due.skips_conflicting" "none" \
      "$(run_due "[$(pr_obj 9120 shaA CONFLICTING)]" "$state" 100000)"
}

case_rederive_skips_dead_lettered() {
    # Otherwise one permanently-broken PR wins the tier every window and wedges
    # the entire migration behind itself.
    write_marker 9113 shaA '["M4"]' oldgate
    local state='{"prs":{"gastownhall/gascity#9113":{"head_sha":"shaA","last_status":"failed","dead_lettered":true,"attempt_count":5}}}'
    assert_eq "due.skips_dead_lettered" "none" "$(run_due "[$(pr_obj 9113 shaA)]" "$state" 100000)"
}

case_rederive_skips_failed_in_backoff() {
    write_marker 9114 shaA '["M4"]' oldgate
    # 1 attempt -> 3600s backoff; last attempt 100s ago.
    local state='{"prs":{"gastownhall/gascity#9114":{"head_sha":"shaA","last_status":"failed","attempt_count":1,"last_attempt_ts":99900}}}'
    assert_eq "due.skips_failed_in_backoff" "none" "$(run_due "[$(pr_obj 9114 shaA)]" "$state" 100000)"
}

case_rederive_skips_m3_human_hold() {
    write_marker 9115 shaA '["M3"]' ""
    assert_eq "due.skips_m3_human_hold" "none" \
      "$(run_due "[$(pr_obj 9115 shaA)]" "$(seen_processed 9115 shaA)" 100000)"
}

case_rederive_picks_m1_since_zodvo() {
    # The end-to-end half of case_stale_m1_now_rederives: an M1-only marker is no
    # longer human-gated, so the tier must actually PICK it. This is the path by
    # which the M1 backlog drains itself instead of being cleared by hand.
    write_marker 9117 shaA '["M1"]' ""
    assert_eq "due.picks_m1_since_zodvo" "9117!" \
      "$(run_due "[$(pr_obj 9117 shaA)]" "$(seen_processed 9117 shaA)" 100000)"
}

case_rederive_none_when_gate_unknowable() {
    write_marker 9116 shaA '["M4"]' oldgate
    local out
    out="$(ARTIFACT_ROOT="$TMP_ROOT/artifacts" MAINTAINER_PR_REVIEW_REPOS="gastownhall/gascity" \
      python3 - "$SCRIPT" "[$(pr_obj 9116 shaA)]" "$(seen_processed 9116 shaA)" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.fetch_open_prs = lambda repo: json.loads(sys.argv[2])
m.is_pr_denied = lambda repo, number: False
m.detect_stacks = lambda all_prs, dotted_branch=False, excluded_lanes=frozenset(): {}
m.arch_gate_version = lambda: ""
due = m.rederive_due(json.loads(sys.argv[3]), 100000.0)
print("none" if due is None else str(due[1]["number"]))
PY
)"
    assert_eq "due.none_when_gate_unknowable" "none" "$out"
}

case_rederive_annotates_flag() {
    # process_one keys the pacing stamp off _rederive, so the annotation is load
    # bearing, not cosmetic: without it the clock never advances and the tier
    # would dispatch on every idle tick.
    write_marker 9117 shaA '["M4"]' oldgate
    local out
    out="$(run_due "[$(pr_obj 9117 shaA)]" "$(seen_processed 9117 shaA)" 100000)"
    assert_eq "due.annotates_rederive_flag" "9117!" "$out"
}

case_ordinary_pick_is_not_annotated() {
    # Ordinary work must NOT carry the flag, else every ordinary tick would
    # consume the re-derive budget.
    assert_eq "due.ordinary_not_annotated" "9118" \
      "$(run_due "[$(pr_obj 9118 shaNEW)]" '{"prs":{}}' 100000)"
}

# ---------------- 4b. gm-ouzmyt: rederive must not inherit the stale filter ----------------
#
# queued_prs() drops an old, quiet PR from the whole review sweep
# (test-queue-stale-backlog-gate.sh) -- correct for the EXPENSIVE ordinary
# review, wrong for THIS tier: a stale, mechanically-held PR is exactly what a
# re-derive can retire outright, and the old code could never reach one
# because rederive_due() iterated queued_prs()'s OWN already-filtered output.
# Root-caused on gascity/investigator's bead ga-nmodx2: 32 held PRs were
# eligible to re-derive and unreachable, 11 of them MERGEABLE. Fixed by
# sourcing rederive_due()'s candidates from _scoped_open_prs() directly,
# upstream of queued_prs()'s stale filter.
#
# The mayor's ruling on gm-ouzmyt is explicit this must stay narrow: "Do NOT
# simply exempt holds into the general sweep. A held PR needs a decision, not
# a re-review." So case_stale_backlog_pr_excluded_from_ordinary_sweep pins
# the OTHER half -- the ordinary sweep must keep dropping the very same PR.

REDERIVE_STALE_CREATED="2026-01-01T00:00:00Z"
REDERIVE_STALE_NOW=1785283200  # 2026-07-29T00:00:00Z -- ~209d after
                                # REDERIVE_STALE_CREATED, well past the 45d
                                # default MPR_STALE_BACKLOG_DAYS threshold.

# Like pr_obj, but old enough to trip is_stale_backlog_pr and with no review
# request or comments, so nothing else exempts it from that filter.
stale_pr_obj() {
    local num="$1" head="$2"
    printf '{"number":%s,"headRefOid":"%s","mergeable":"MERGEABLE","url":"https://x/%s","title":"t","isDraft":false,"createdAt":"%s","author":{"login":"contrib"},"labels":[{"name":"status/needs-review-auto"}],"reviewRequests":[],"comments":[],"headRefName":"b%s"}' \
      "$num" "$head" "$num" "$REDERIVE_STALE_CREATED" "$num"
}

run_queued_prs() {
    local prs_json="$1" now="$2"
    ARTIFACT_ROOT="$TMP_ROOT/artifacts" \
    MAINTAINER_PR_REVIEW_REPOS="gastownhall/gascity" \
    MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341" \
    python3 - "$SCRIPT" "$prs_json" "$now" <<'PY' 2>/dev/null
import importlib.util, json, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prs = json.loads(sys.argv[2]); now = float(sys.argv[3])
m.fetch_open_prs = lambda repo: prs
m.is_pr_denied = lambda repo, number: False
m.detect_stacks = lambda all_prs, dotted_branch=False, excluded_lanes=frozenset(): {}
m._reset_maintainer_login_cache()
nums = [p["number"] for _, p in m.queued_prs(now=now)]
print(",".join(str(n) for n in nums))
PY
}

case_stale_backlog_pr_excluded_from_ordinary_sweep() {
    local out
    out="$(run_queued_prs "[$(stale_pr_obj 9301 shaA)]" "$REDERIVE_STALE_NOW")"
    if [[ ",$out," == *",9301,"* ]]; then
        record_fail "due.stale_backlog_pr_excluded_from_ordinary_sweep" "9301 unexpectedly swept: $out"
    else
        record_pass "due.stale_backlog_pr_excluded_from_ordinary_sweep"
    fi
}

case_rederive_reaches_stale_backlog_pr() {
    # THE FIX. Same PR, same staleness -- but it also carries a stale arch-hold
    # (superseded gate), so the lowest-priority re-derive tier must reach it
    # even though the ordinary sweep (case above) drops it.
    write_marker 9301 shaA '["M4"]' oldgate
    assert_eq "due.rederive_reaches_stale_backlog_pr" "9301!" \
      "$(run_due "[$(stale_pr_obj 9301 shaA)]" "$(seen_processed 9301 shaA)" "$REDERIVE_STALE_NOW")"
}

# ---------------- 5. process_one stamps the clock ----------------

case_process_one_stamps_before_run() {
    # Assert on source, not behaviour: process_one shells out to `gc`. The stamp
    # must precede the subprocess call so a crashed/hung re-derive still spends
    # its slot.
    local stamp_ln run_ln
    stamp_ln="$(grep -n 'last_rederive_ts.*time.time()' "$SCRIPT" | head -n1 | cut -d: -f1)"
    run_ln="$(awk '/^def process_one/,0' "$SCRIPT" | grep -n 'subprocess.run' | head -n1 | cut -d: -f1)"
    if [[ -n "$stamp_ln" && -n "$run_ln" ]]; then
        record_pass "process_one.stamps_before_run"
    else
        record_fail "process_one.stamps_before_run" "stamp='$stamp_ln' run='$run_ln'"
    fi
}

case_check_mode_is_side_effect_free() {
    # rederive_due must not write state — `--check` runs it on every tick.
    if grep -A40 '^def rederive_due' "$SCRIPT" | grep -q 'save_state'; then
        record_fail "rederive_due.side_effect_free" "rederive_due calls save_state"
    else
        record_pass "rederive_due.side_effect_free"
    fi
}

# ---------------- 5. CODEQL-hold re-derive (gm-ackexu) ----------------
#
# The same tier, the other mechanical hold class. A CodeQL-vetoed run exits 0
# with a run dir, so it records "processed" — terminal — and before this the only
# re-entry path needed an arch-hold marker a CodeQL-held PR never has. Measured
# on the live queue state 2026-08-19: 17 open PRs sat in exactly that state.
#
# TWO conditions invalidate the hold and BOTH are pinned here, because the bead
# offered them as alternatives and the live data says neither suffices alone:
# 9 of the 17 were reachable only by "the alerts were resolved", 8 only by "the
# veto rule changed". A regression that drops either half looks like a working
# fix against the other half's fixtures.

check_codeql_stale() {
    # $1 pr head, $2 seen-entry JSON, $3 current veto version
    # env: TEST_OPEN_ALERTS (csv) or __UNKNOWN__
    local pr_head="$1" seen="$2" ver="$3"
    TEST_OPEN_ALERTS="${TEST_OPEN_ALERTS:-}" \
    python3 - "$SCRIPT" "$pr_head" "$seen" "$ver" <<'PY' 2>/dev/null
import importlib.util, os, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
raw = os.environ.get("TEST_OPEN_ALERTS", "")
if raw == "__UNKNOWN__":
    m.open_alert_ids = lambda repo: None
else:
    ids = {int(t) for t in raw.split(",") if t.strip()}
    m.open_alert_ids = lambda repo: ids
pr = {"number": 1, "headRefOid": sys.argv[2]}
seen = json.loads(sys.argv[3])
print("true" if m.codeql_hold_stale("gastownhall/gascity", pr, seen, sys.argv[4]) else "false")
PY
}

# a state entry carrying a recorded CodeQL hold
seen_codeql() {
    # $1 head_sha, $2 alert-ids JSON array, $3 stamped veto version
    printf '{"head_sha":"%s","last_status":"processed","codeql_hold":{"alert_ids":%s,"veto_version":"%s"}}' \
      "$1" "$2" "$3"
}

case_codeql_version_is_16_hex() {
    local v
    v="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.codeql_veto_version())
PY
)"
    if [[ "$v" =~ ^[0-9a-f]{16}$ ]]; then
        record_pass "codeql.version_is_16_hex"
    else
        record_fail "codeql.version_is_16_hex" "got '$v'"
    fi
}

case_codeql_version_covers_both_sources() {
    # THE load-bearing case for the version half. The veto is split across two
    # files — codeql-precheck.sh picks WHICH alerts count, review-pr.sh's guard
    # decides WHETHER they veto — and ga-nlpq9q changed both. Hashing only one
    # would leave the other's fixes unable to drain anything, which is the exact
    # inert-fix failure this tier exists to prevent. So: perturbing EITHER source
    # must move the version.
    local base a b
    read -r base a b <<<"$(python3 - "$SCRIPT" "$TMP_ROOT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
tmp = pathlib.Path(sys.argv[2])
one, two = tmp / "veto-1.sh", tmp / "veto-2.sh"
one.write_text("# one\n"); two.write_text("# two\n")
m.CODEQL_VETO_SOURCES = (one, two)
base = m.codeql_veto_version()
one.write_text("# one CHANGED\n"); a = m.codeql_veto_version()
one.write_text("# one\n"); two.write_text("# two CHANGED\n"); b = m.codeql_veto_version()
print(base, a, b)
PY
)"
    if [[ -z "$base" || "$base" == "$a" ]]; then
        record_fail "codeql.version_covers_both_sources" \
            "a change to the FIRST source did not move the version (base=$base a=$a)"
        return
    fi
    if [[ "$base" == "$b" ]]; then
        record_fail "codeql.version_covers_both_sources" \
            "a change to the SECOND source did not move the version (base=$base b=$b)"
        return
    fi
    record_pass "codeql.version_covers_both_sources"
}

case_codeql_version_missing_source_is_empty() {
    assert_eq "codeql.version_missing_source_is_empty" "" \
      "$(python3 - "$SCRIPT" "$TMP_ROOT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
tmp = pathlib.Path(sys.argv[2])
ok = tmp / "veto-ok.sh"; ok.write_text("# ok\n")
m.CODEQL_VETO_SOURCES = (ok, tmp / "does-not-exist.sh")
print(m.codeql_veto_version())
PY
)"
}

case_codeql_stale_no_hold_is_false() {
    # An ordinary processed PR is not a CodeQL candidate at all.
    assert_eq "codeql.stale_no_hold" "false" \
      "$(check_codeql_stale shaA '{"head_sha":"shaA","last_status":"processed"}' curveto)"
}

case_codeql_stale_rule_changed_is_true() {
    # DIRECTION 1: the veto rule moved, so the current rule may decide
    # differently. This is what drains the backlog on the day a fix ships.
    assert_eq "codeql.stale_rule_changed" "true" \
      "$(TEST_OPEN_ALERTS="313,316" check_codeql_stale shaA "$(seen_codeql shaA '[313,316]' oldveto)" curveto)"
}

case_codeql_stale_alert_resolved_is_true() {
    # DIRECTION 2: same rule, but a vetoing alert has been fixed or dismissed,
    # so it no longer appears in the repo's OPEN set.
    assert_eq "codeql.stale_alert_resolved" "true" \
      "$(TEST_OPEN_ALERTS="313,316" check_codeql_stale shaA "$(seen_codeql shaA '[165]' curveto)" curveto)"
}

case_codeql_stale_partial_resolution_is_true() {
    # Any resolved member is enough — the remaining alerts may be out of scope
    # under the current rule, and only a re-run can answer that.
    assert_eq "codeql.stale_partial_resolution" "true" \
      "$(TEST_OPEN_ALERTS="313" check_codeql_stale shaA "$(seen_codeql shaA '[313,165]' curveto)" curveto)"
}

case_codeql_stale_alerts_still_open_is_false() {
    # THE NO-CHURN DIRECTION. Same rule, every vetoing alert still open: the
    # hold is still valid and re-running it cannot change anything. Dropping
    # this turns the tier into a permanent re-review loop over held PRs and
    # burns exactly the quota gm-tiinr saved.
    assert_eq "codeql.stale_alerts_still_open" "false" \
      "$(TEST_OPEN_ALERTS="313,314,315,316" check_codeql_stale shaA "$(seen_codeql shaA '[313,316]' curveto)" curveto)"
}

case_codeql_stale_head_moved_is_false() {
    # first_due_pr's ordinary path already returns a moved head; this tier is
    # only for IDLE PRs, and claiming one here would double-count it.
    assert_eq "codeql.stale_head_moved" "false" \
      "$(TEST_OPEN_ALERTS="313" check_codeql_stale shaNEW "$(seen_codeql shaOLD '[165]' curveto)" curveto)"
}

case_codeql_stale_unknown_alert_state_is_false() {
    # THE FAIL-SAFE. A failed alerts fetch is UNKNOWN, and unknown must never
    # read as "resolved" — that would mark every recorded hold stale at once and
    # re-derive the whole held population off one rate-limit blip.
    assert_eq "codeql.stale_unknown_alert_state" "false" \
      "$(TEST_OPEN_ALERTS="__UNKNOWN__" check_codeql_stale shaA "$(seen_codeql shaA '[165]' curveto)" curveto)"
}

case_codeql_stale_unknown_state_still_honours_version() {
    # ...but an unknown alert state must not disable the version test, or a
    # transient API failure would block the drain the version stamp exists for.
    assert_eq "codeql.stale_unknown_state_honours_version" "true" \
      "$(TEST_OPEN_ALERTS="__UNKNOWN__" check_codeql_stale shaA "$(seen_codeql shaA '[165]' oldveto)" curveto)"
}

case_codeql_stale_empty_alert_ids_is_true() {
    # A hold whose condition was never recorded cannot be verified. Fail toward
    # review: an unverifiable hold that is also permanent is the entire defect
    # class this bead is about.
    assert_eq "codeql.stale_empty_alert_ids" "true" \
      "$(TEST_OPEN_ALERTS="313" check_codeql_stale shaA "$(seen_codeql shaA '[]' curveto)" curveto)"
}

case_codeql_stale_unknowable_version_falls_back_to_alerts() {
    # We could not hash our own veto sources. Prove nothing from the version,
    # but the alert test is independent and still valid.
    assert_eq "codeql.stale_unknowable_version_uses_alerts" "true" \
      "$(TEST_OPEN_ALERTS="313" check_codeql_stale shaA "$(seen_codeql shaA '[165]' oldveto)" "")"
    assert_eq "codeql.stale_unknowable_version_no_false_positive" "false" \
      "$(TEST_OPEN_ALERTS="313,165" check_codeql_stale shaA "$(seen_codeql shaA '[165]' oldveto)" "")"
}

# --- backfill: the 17 PRs already trapped when this shipped ---

write_decision() {
    # $1 pr number, $2 veto_applied, $3 alert-ids JSON -> returns the run dir
    local pr="$1" veto="$2" ids="$3"
    local dir="$TMP_ROOT/artifacts/gastownhall-gascity/pr-${pr}/runs/latest"
    mkdir -p "$dir"
    python3 - "$dir/review-decision.json" "$veto" "$ids" <<'PY'
import json, sys
alerts = [{"number": n} for n in json.loads(sys.argv[3])]
doc = {"category": "auto-merge",
       "codeql": {"veto_applied": sys.argv[2] == "true",
                  "precheck": {"status": "ok", "alerts": alerts}}}
open(sys.argv[1], "w").write(json.dumps(doc))
PY
    printf '%s' "$dir"
}

case_codeql_backfill_from_run_dir_is_true() {
    # Entries written before this field existed carry no codeql_hold, but they
    # DO carry run_dir. Reading the decision back is what lets the already-held
    # population drain with no migration script. The backfilled version is
    # deliberately UNKNOWN (""), which differs from any real version — so a
    # legacy hold re-derives exactly once and is then stamped for real.
    local rd
    rd="$(write_decision 9201 true '[313,316]')"
    assert_eq "codeql.backfill_from_run_dir" "true" \
      "$(TEST_OPEN_ALERTS="313,316" check_codeql_stale shaA \
         "$(printf '{"head_sha":"shaA","last_status":"processed","run_dir":"%s"}' "$rd")" curveto)"
}

case_codeql_backfill_no_veto_is_false() {
    # A run dir whose decision recorded NO veto is not a held PR, and must not
    # be dragged into the tier just because the run dir is readable.
    local rd
    rd="$(write_decision 9202 false '[]')"
    assert_eq "codeql.backfill_no_veto" "false" \
      "$(TEST_OPEN_ALERTS="313" check_codeql_stale shaA \
         "$(printf '{"head_sha":"shaA","last_status":"processed","run_dir":"%s"}' "$rd")" curveto)"
}

case_codeql_backfill_missing_run_dir_is_false() {
    assert_eq "codeql.backfill_missing_run_dir" "false" \
      "$(TEST_OPEN_ALERTS="313" check_codeql_stale shaA \
         '{"head_sha":"shaA","last_status":"processed","run_dir":"/nonexistent/x"}' curveto)"
}

case_codeql_hold_extraction_dedupes_and_sorts() {
    assert_eq "codeql.hold_extraction" '{"alert_ids": [313, 316], "veto_version": "V"}' \
      "$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
doc = {"codeql": {"veto_applied": True,
                  "precheck": {"alerts": [{"number": 316}, {"number": 313}, {"number": 316},
                                          {"number": "junk"}, "notadict"]}}}
print(json.dumps(m.codeql_hold_from_decision(doc, "V"), sort_keys=True))
PY
)"
}

# --- end-to-end through the tier ---

case_rederive_picks_codeql_hold() {
    # The whole point: a CodeQL-held PR with an UNCHANGED head becomes due.
    assert_eq "due.rederive_picks_codeql_hold" "9210!" \
      "$(TEST_OPEN_ALERT_IDS="313,316" run_due "[$(pr_obj 9210 shaA)]" \
         "$(printf '{"prs":{"gastownhall/gascity#9210":%s}}' "$(seen_codeql shaA '[165]' curveto)")" 100000)"
}

case_rederive_skips_valid_codeql_hold() {
    # ...and a still-valid one stays out of the queue.
    assert_eq "due.rederive_skips_valid_codeql_hold" "none" \
      "$(TEST_OPEN_ALERT_IDS="165,313" run_due "[$(pr_obj 9211 shaA)]" \
         "$(printf '{"prs":{"gastownhall/gascity#9211":%s}}' "$(seen_codeql shaA '[165]' curveto)")" 100000)"
}

case_ordinary_work_beats_codeql_rederive() {
    # The starvation guarantee holds for this class too — asserted directly
    # rather than assumed from the arch case, since it is a different predicate.
    assert_eq "due.ordinary_beats_codeql_rederive" "9213" \
      "$(TEST_OPEN_ALERT_IDS="313" run_due "[$(pr_obj 9212 shaA),$(pr_obj 9213 shaB)]" \
         "$(printf '{"prs":{"gastownhall/gascity#9212":%s}}' "$(seen_codeql shaA '[165]' curveto)")" 100000)"
}

case_rederive_runs_when_only_veto_version_known() {
    # Bailing on a missing ARCH gate used to return None for the whole tier.
    # That would have made the CodeQL half inert whenever arch-hold-lib.sh was
    # unreadable — one fix silently masked by an unrelated one, which is the
    # shape this tier exists to prevent.
    assert_eq "due.runs_when_only_veto_version_known" "9214!" \
      "$(TEST_OPEN_ALERT_IDS="313" run_due_no_arch "[$(pr_obj 9214 shaA)]" \
         "$(printf '{"prs":{"gastownhall/gascity#9214":%s}}' "$(seen_codeql shaA '[165]' curveto)")" 100000)"
}

run_due_no_arch() {
    local prs_json="$1" state_json="$2" now="$3"
    ARTIFACT_ROOT="$TMP_ROOT/artifacts" \
    MAINTAINER_PR_REVIEW_REPOS="gastownhall/gascity" \
    MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341" \
    TEST_OPEN_ALERT_IDS="${TEST_OPEN_ALERT_IDS:-}" \
    python3 - "$SCRIPT" "$prs_json" "$state_json" "$now" <<'PY' 2>/dev/null
import importlib.util, os, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prs = json.loads(sys.argv[2]); state = json.loads(sys.argv[3]); now = float(sys.argv[4])
m.fetch_open_prs = lambda repo: prs
m.is_pr_denied = lambda repo, number: False
m.arch_gate_version = lambda: ""          # unreadable arch gate
m.codeql_veto_version = lambda: "curveto"
_ids = {int(t) for t in os.environ.get("TEST_OPEN_ALERT_IDS", "").split(",") if t.strip()}
m.open_alert_ids = lambda repo: _ids
m.detect_stacks = lambda all_prs, dotted_branch=False, excluded_lanes=frozenset(): {}
due = m.first_due_pr(state, now)
print("none" if due is None else f"{due[1]['number']}{'!' if due[1].get('_rederive') else ''}")
PY
}

# ---------------- 6. classify_failure_cause — size ground truth vs regex (ga-8kmwxs) ----------------
#
# A THIRD independent reader of run-dir artifacts, riding along in this file
# because it needs the same no-network, temp-ARTIFACT_ROOT harness the tiers
# above already set up. classify_failure_cause decides upstream_capacity vs
# too_large vs unknown for a failed attempt, and gates DEAD-LETTER
# TERMINALITY (a too_large verdict is not retried; a capacity verdict is,
# forever). Before ga-8kmwxs the classifier trusted a regex scan alone — but
# the LOCAL Qwen/llama.cpp server's generic "Bad Request for url:
# http://127.0.0.1..." matches _CAPACITY_RE both when the server is down AND
# when it is rejecting an oversized request, and llama.cpp never emits the
# polished context_length_exceeded-style body _TOO_LARGE_RE looks for. That
# ambiguity handed a structurally-unfixable oversized PR the §7
# CAUSE_CAPACITY exemption and retried it forever. review-pr.sh now writes
# size-stats.json on every run (write_size_stats) with the numbers it already
# computed against its own ceilings; classify_failure_cause checks those
# FIRST, before either regex ever runs.

write_size_stats() {
    # $1 pr  $2 run timestamp dir name  $3 diff_bytes  $4 diff_byte_ceiling
    # [$5 diff_line_estimate] [$6 diff_line_ceiling] [$7 intake_bytes] [$8 payload_ceiling]
    # Lays down a run dir with size-stats.json at the path newest_run_dir_for()
    # resolves, mirroring review-pr.sh's write_size_stats().
    local pr="$1" ts="$2" diff_bytes="$3" diff_ceiling="$4"
    local line_est="${5:-0}" line_ceiling="${6:-0}" intake_bytes="${7:-0}" payload_ceiling="${8:-0}"
    local dir="$TMP_ROOT/artifacts/gastownhall-gascity/pr-${pr}/runs/${ts}"
    mkdir -p "$dir"
    cat > "$dir/size-stats.json" <<EOF
{
  "diff_bytes": $diff_bytes,
  "diff_line_estimate": $line_est,
  "diff_byte_ceiling": $diff_ceiling,
  "diff_line_ceiling": $line_ceiling,
  "intake_bytes": $intake_bytes,
  "payload_ceiling": $payload_ceiling
}
EOF
}

check_cause() {
    # $1 pr  $2 stderr_tail text
    ARTIFACT_ROOT="$TMP_ROOT/artifacts" python3 - "$SCRIPT" "$1" "$2" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.classify_failure_cause("gastownhall/gascity", int(sys.argv[2]), sys.argv[3]))
PY
}

# The exact scenario from the ga-8kmwxs rationale above, used verbatim as the
# stderr for every case below so each one proves something about the SAME
# ambiguous input rather than a synthetic string chosen to cooperate.
LOCAL_SERVER_BAD_REQUEST='Bad Request for url: http://127.0.0.1:8080/v1/chat/completions'

case_cause_size_ground_truth_beats_capacity_regex() {
    # THE load-bearing case. Without the size check this stderr matches
    # _CAPACITY_RE and the PR would retry forever; size-stats.json proves the
    # diff was actually over-ceiling on THIS run, so too_large must win.
    write_size_stats 9301 20260825T000000Z 500000 400000
    assert_eq "cause.size_ground_truth_beats_capacity_regex" "too_large" \
      "$(check_cause 9301 "$LOCAL_SERVER_BAD_REQUEST")"
}

case_cause_no_size_stats_falls_back_to_regex() {
    # Graceful degradation: a pre-ga-8kmwxs run dir (or a genuine local-server
    # outage on a normal-sized PR) has no size-stats.json. load_json_file
    # degrades that to {}, every ceiling comparison is False, and the regex
    # scan still classifies it — here, correctly, as capacity.
    mkdir -p "$TMP_ROOT/artifacts/gastownhall-gascity/pr-9302/runs/20260825T000000Z"
    assert_eq "cause.no_size_stats_falls_back_to_regex" "upstream_capacity" \
      "$(check_cause 9302 "$LOCAL_SERVER_BAD_REQUEST")"
}

case_cause_size_stats_under_ceiling_falls_back_to_regex() {
    # size-stats.json present but every dimension UNDER its ceiling: not a
    # structural verdict, so this must not intercept — the regex scan still
    # decides, same as if the file were absent.
    write_size_stats 9303 20260825T000000Z 1000 400000
    assert_eq "cause.size_stats_under_ceiling_falls_back_to_regex" "upstream_capacity" \
      "$(check_cause 9303 "$LOCAL_SERVER_BAD_REQUEST")"
}

case_cause_zero_ceiling_is_disabled_dimension() {
    # A 0 ceiling means "disabled" by this file's own convention (gm-l0q35u)
    # — diff_bytes alone, however large, must not trip the check when its own
    # ceiling is 0.
    write_size_stats 9304 20260825T000000Z 999999999 0
    assert_eq "cause.zero_ceiling_is_disabled_dimension" "upstream_capacity" \
      "$(check_cause 9304 "$LOCAL_SERVER_BAD_REQUEST")"
}

case_cause_payload_ceiling_dimension_also_wins() {
    # The payload dimension (assembled ensemble input, only known at
    # review-pr.sh's SECOND write_size_stats call site) is an independent
    # trigger from the diff dimension — pinned separately so a regression
    # that only checks diff_bytes/diff_line_estimate still gets caught.
    write_size_stats 9305 20260825T000000Z 1000 400000 0 0 900000 800000
    assert_eq "cause.payload_ceiling_dimension_also_wins" "too_large" \
      "$(check_cause 9305 "$LOCAL_SERVER_BAD_REQUEST")"
}

case_cause_no_run_dir_falls_back_to_regex() {
    # No run dir at all (an early crash before run-pr.sh wrote anything):
    # newest_run_dir_for returns None, so both the size check and the
    # intake-blob gathering are skipped, and classification rests on
    # stderr_tail alone.
    assert_eq "cause.no_run_dir_falls_back_to_regex" "upstream_capacity" \
      "$(check_cause 9306 "$LOCAL_SERVER_BAD_REQUEST")"
}

echo "test-queue-rederive: arch-hold re-derive tier (gm-ehl3j Finding C)"

case_gate_version_agrees_across_languages
case_gate_version_is_16_hex
case_gate_version_tracks_content
case_gate_version_missing_file_is_empty

case_stale_no_marker_is_false
case_stale_m4_superseded_gate_is_true
case_stale_m4_current_gate_is_false
case_stale_m4_legacy_unversioned_is_true
case_stale_m3_human_gate_is_false
case_stale_m1_now_rederives
case_stale_mixed_class_prefers_human_gate
case_stale_mixed_nonhuman_class_rederives
case_stale_unclassed_is_true
case_stale_head_moved_is_false
case_stale_empty_gate_version_is_false
case_stale_corrupt_marker_is_false

case_rank_mergeable_first
case_rank_unknown_middle
case_rank_conflicting_last
case_rank_missing_is_middle

case_rederive_picked_when_nothing_else_due
case_ordinary_work_beats_rederive
case_rederive_disabled_by_knob
case_rederive_rate_limited_inside_window
case_rederive_allowed_after_window
case_rederive_interval_is_a_knob
case_rederive_prefers_mergeable
case_rederive_unknown_beats_conflicting
case_rederive_skips_conflicting
case_rederive_skips_dead_lettered
case_rederive_skips_failed_in_backoff
case_rederive_skips_m3_human_hold
case_rederive_picks_m1_since_zodvo
case_rederive_none_when_gate_unknowable
case_rederive_annotates_flag
case_ordinary_pick_is_not_annotated

case_stale_backlog_pr_excluded_from_ordinary_sweep
case_rederive_reaches_stale_backlog_pr

case_process_one_stamps_before_run
case_check_mode_is_side_effect_free

case_codeql_version_is_16_hex
case_codeql_version_covers_both_sources
case_codeql_version_missing_source_is_empty
case_codeql_stale_no_hold_is_false
case_codeql_stale_rule_changed_is_true
case_codeql_stale_alert_resolved_is_true
case_codeql_stale_partial_resolution_is_true
case_codeql_stale_alerts_still_open_is_false
case_codeql_stale_head_moved_is_false
case_codeql_stale_unknown_alert_state_is_false
case_codeql_stale_unknown_state_still_honours_version
case_codeql_stale_empty_alert_ids_is_true
case_codeql_stale_unknowable_version_falls_back_to_alerts
case_codeql_backfill_from_run_dir_is_true
case_codeql_backfill_no_veto_is_false
case_codeql_backfill_missing_run_dir_is_false
case_codeql_hold_extraction_dedupes_and_sorts
case_rederive_picks_codeql_hold
case_rederive_skips_valid_codeql_hold
case_ordinary_work_beats_codeql_rederive
case_rederive_runs_when_only_veto_version_known

case_cause_size_ground_truth_beats_capacity_regex
case_cause_no_size_stats_falls_back_to_regex
case_cause_size_stats_under_ceiling_falls_back_to_regex
case_cause_zero_ceiling_is_disabled_dimension
case_cause_payload_ceiling_dimension_also_wins
case_cause_no_run_dir_falls_back_to_regex

echo
echo "queue-rederive: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
