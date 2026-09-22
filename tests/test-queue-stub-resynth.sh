#!/usr/bin/env bash
#
# test-queue-stub-resynth.sh — gm-vz8mfa: the STUB-RESYNTH TIER.
#
# BUG: a run that landed on an "intake-only" stub (no real ensemble verdict)
# was recorded last_status="processed", which every dispatcher treats as
# TERMINAL. Once write-back started working, those PRs still never
# re-entered the queue — 118 of them piled up, silently stuck forever.
#
# FIX: a new, strictly-lowest-priority dispatch tier (stub_resynth_due /
# stub_resynth_batch), consulted from main() only after first_due_pr (which
# already covers ordinary-due, failed-retry, and the arch-hold re-derive
# tier) returns nothing. A stub re-synthesis reuses the existing intake
# (stack-review.sh --force via GC_MPR_STACK_REVIEW_FORCE) rather than buying
# a fresh one, is capped at GC_MPR_STUB_RESYNTH_PER_TICK per tick, and a
# repeat stub is recorded "incomplete" (not "processed") so it backs off and
# eventually dead-letters instead of looping forever.
#
# This file pins spec item 5 in full:
#   (A) stub_resynth_due    — the per-entry due predicate
#   (B) stub_resynth_batch  — selection, ordering, and the per-tick cap
#   (C) process_one         — an intake-only stub is recorded "incomplete",
#                             never "processed"
#   (D) main()               — tier ordering and dispatch wiring
# plus regression coverage for supporting fixes made alongside the spec:
#   (E1) classify_dead_letter — an intake-only stub is never reported
#        "recoverable" (there is no verdict to recover)
#   (E2) prune_closed_failed_entries — widened to also prune a closed PR's
#        "incomplete" entry, not just "failed"
#   (E3) record_failed_attempt — a "failed" streak and an "incomplete"
#        streak on the same PR/head are independent: switching status
#        resets the counter rather than inheriting the other streak's count
#   (E4) notify_dead_letter — dead-letter mail wording distinguishes a stub
#        that never got a verdict from an ordinary run-pr crash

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

# ============================================================================
# (A) stub_resynth_due — the per-entry due predicate
# ============================================================================

check_due() {
    # $1 seen-entry JSON, $2 now
    python3 - "$SCRIPT" "$1" "$2" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
seen = json.loads(sys.argv[2])
print("true" if m.stub_resynth_due(seen, float(sys.argv[3])) else "false")
PY
}

case_due_processed_empty_category() {
    assert_eq "due.processed_empty_category" "true" \
      "$(check_due '{"last_status":"processed","decision":""}' 100000)"
}
case_due_processed_intake_only() {
    assert_eq "due.processed_intake_only" "true" \
      "$(check_due '{"last_status":"processed","decision":"intake-only"}' 100000)"
}
case_due_processed_real_category_not_due() {
    assert_eq "due.processed_real_category_not_due" "false" \
      "$(check_due '{"last_status":"processed","decision":"auto-merge"}' 100000)"
}
case_due_processed_missing_category_field() {
    assert_eq "due.processed_missing_category_field" "true" \
      "$(check_due '{"last_status":"processed"}' 100000)"
}
case_due_incomplete_in_backoff() {
    assert_eq "due.incomplete_in_backoff" "false" \
      "$(check_due '{"last_status":"incomplete","attempt_count":1,"last_attempt_ts":100000}' 100010)"
}
case_due_incomplete_past_backoff() {
    assert_eq "due.incomplete_past_backoff" "true" \
      "$(check_due '{"last_status":"incomplete","attempt_count":1,"last_attempt_ts":100000}' 200000)"
}
case_due_dead_lettered_never_due() {
    assert_eq "due.dead_lettered_processed_intake_only" "false" \
      "$(check_due '{"last_status":"processed","decision":"intake-only","dead_lettered":true}' 100000)"
    assert_eq "due.dead_lettered_incomplete_past_backoff" "false" \
      "$(check_due '{"last_status":"incomplete","attempt_count":1,"last_attempt_ts":100000,"dead_lettered":true}' 200000)"
}
case_due_ordinary_failed_not_this_tier() {
    assert_eq "due.ordinary_failed_not_this_tier" "false" \
      "$(check_due '{"last_status":"failed","attempt_count":1,"last_attempt_ts":0}' 200000)"
}
case_due_unseen_not_due() {
    assert_eq "due.unseen_not_due" "false" "$(check_due '{}' 100000)"
}

# ============================================================================
# (B) stub_resynth_batch — selection, ordering, and the per-tick cap
# ============================================================================

pr_obj() {
    local num="$1" head="$2" mergeable="${3:-MERGEABLE}"
    printf '{"number":%s,"headRefOid":"%s","mergeable":"%s","url":"https://x/%s","title":"t","isDraft":false,"author":{"login":"contrib"},"labels":[{"name":"status/needs-review-auto"}],"reviewRequests":[],"headRefName":"b%s"}' \
      "$num" "$head" "$mergeable" "$num" "$num"
}
seen_stub() {
    printf '{"head_sha":"%s","last_status":"processed","decision":"intake-only","run_dir":"%s"}' "$1" "${2:-}"
}
seen_verdict() {
    printf '{"head_sha":"%s","last_status":"processed","decision":"auto-merge"}' "$1"
}
seen_incomplete() {
    printf '{"head_sha":"%s","last_status":"incomplete","attempt_count":%s,"last_attempt_ts":%s}' "$1" "$2" "$3"
}

run_batch() {
    local prs_json="$1" state_json="$2" now="$3" limit="${4:-1}"
    ARTIFACT_ROOT="$TMP_ROOT/artifacts" \
    MAINTAINER_PR_REVIEW_REPOS="gastownhall/gascity" \
    MAINTAINER_PR_REVIEW_MAINTAINER_LOGIN="quad341" \
    python3 - "$SCRIPT" "$prs_json" "$state_json" "$now" "$limit" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prs = json.loads(sys.argv[2]); state = json.loads(sys.argv[3])
now = float(sys.argv[4]); limit = int(sys.argv[5])
m.fetch_open_prs = lambda repo: prs
m.is_pr_denied = lambda repo, number: False
m.detect_stacks = lambda all_prs, dotted_branch=False, excluded_lanes=frozenset(): {}
batch = m.stub_resynth_batch(state, now=now, limit=limit)
print(",".join(f"{pr['number']}{'!' if pr.get('_stub_resynth') else ''}" for repo, pr in batch))
PY
}

case_batch_picks_processed_intake_only_stub() {
    local state
    state="$(printf '{"prs":{"gastownhall/gascity#9301":%s}}' "$(seen_stub shaA)")"
    assert_eq "batch.picks_processed_intake_only_stub" "9301!" \
      "$(run_batch "[$(pr_obj 9301 shaA)]" "$state" 100000)"
}
case_batch_finished_verdict_stays_terminal() {
    local state
    state="$(printf '{"prs":{"gastownhall/gascity#9302":%s}}' "$(seen_verdict shaA)")"
    assert_eq "batch.finished_verdict_stays_terminal" "" \
      "$(run_batch "[$(pr_obj 9302 shaA)]" "$state" 100000)"
}
case_batch_respects_limit_cap() {
    local prs state
    prs="[$(pr_obj 9303 shaA),$(pr_obj 9304 shaA),$(pr_obj 9305 shaA)]"
    state="$(printf '{"prs":{"gastownhall/gascity#9303":%s,"gastownhall/gascity#9304":%s,"gastownhall/gascity#9305":%s}}' \
      "$(seen_stub shaA)" "$(seen_stub shaA)" "$(seen_stub shaA)")"
    assert_eq "batch.respects_limit_cap" "9303!,9304!" "$(run_batch "$prs" "$state" 100000 2)"
}
case_batch_limit_high_enough_includes_all() {
    local prs state
    prs="[$(pr_obj 9303 shaA),$(pr_obj 9304 shaA),$(pr_obj 9305 shaA)]"
    state="$(printf '{"prs":{"gastownhall/gascity#9303":%s,"gastownhall/gascity#9304":%s,"gastownhall/gascity#9305":%s}}' \
      "$(seen_stub shaA)" "$(seen_stub shaA)" "$(seen_stub shaA)")"
    assert_eq "batch.limit_high_enough_includes_all" "9303!,9304!,9305!" \
      "$(run_batch "$prs" "$state" 100000 5)"
}
case_batch_moved_head_excluded() {
    local state
    state="$(printf '{"prs":{"gastownhall/gascity#9306":%s}}' "$(seen_stub shaOLD)")"
    assert_eq "batch.moved_head_excluded" "" \
      "$(run_batch "[$(pr_obj 9306 shaNEW)]" "$state" 100000)"
}
case_batch_oldest_first() {
    local prs state
    prs="[$(pr_obj 9307 shaA),$(pr_obj 9308 shaA)]"
    state="$(printf '{"prs":{"gastownhall/gascity#9307":%s,"gastownhall/gascity#9308":%s}}' \
      "$(seen_stub shaA "runs/20260820T000000Z")" "$(seen_stub shaA "runs/20260810T000000Z")")"
    assert_eq "batch.oldest_first" "9308!,9307!" "$(run_batch "$prs" "$state" 100000 5)"
}
case_batch_dead_lettered_excluded() {
    local state
    state='{"prs":{"gastownhall/gascity#9309":{"head_sha":"shaA","last_status":"processed","decision":"intake-only","dead_lettered":true}}}'
    assert_eq "batch.dead_lettered_excluded" "" \
      "$(run_batch "[$(pr_obj 9309 shaA)]" "$state" 100000)"
}
case_batch_incomplete_past_backoff_included() {
    local state
    state="$(printf '{"prs":{"gastownhall/gascity#9310":%s}}' "$(seen_incomplete shaA 1 0)")"
    assert_eq "batch.incomplete_past_backoff_included" "9310!" \
      "$(run_batch "[$(pr_obj 9310 shaA)]" "$state" 200000)"
}
case_batch_incomplete_in_backoff_excluded() {
    local state
    state="$(printf '{"prs":{"gastownhall/gascity#9311":%s}}' "$(seen_incomplete shaA 1 199990)")"
    assert_eq "batch.incomplete_in_backoff_excluded" "" \
      "$(run_batch "[$(pr_obj 9311 shaA)]" "$state" 200000)"
}
case_batch_unseen_pr_excluded() {
    assert_eq "batch.unseen_pr_excluded" "" \
      "$(run_batch "[$(pr_obj 9312 shaA)]" '{"prs":{}}' 100000)"
}

# ============================================================================
# (C) process_one — an intake-only stub is recorded "incomplete", never
#     "processed" (queue_incomplete_probe.py's fixed PR fixture carries no
#     _stub_resynth key, so this pins the core regression directly, whether
#     the stub was reached via the new tier or an ordinary first attempt)
# ============================================================================

run_status() {
    python3 "$TEST_DIR/lib/queue_incomplete_probe.py" "$SCRIPT" "$1" 2>/dev/null | tail -1
}
case_process_one_intake_only_is_incomplete_not_processed() {
    assert_eq "process_one.intake_only_is_incomplete" "incomplete" \
      "$(run_status '{"category":"intake-only"}')"
}
case_process_one_other_categories_still_processed() {
    assert_eq "process_one.auto_merge_stays_processed" "processed" \
      "$(run_status '{"category":"auto-merge"}')"
}

# ============================================================================
# (D) main() — tier ordering and dispatch wiring
# ============================================================================

case_main_check_reports_stub_resynth_when_idle() {
    local out
    out="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.load_state = lambda: {"prs": {}}
m.save_state = lambda *a, **k: None
m.first_due_pr = lambda state, adopt=False: None
m.prune_closed_failed_entries = lambda state: []
m.dead_letter_warning = lambda state: ""
seen_limits = []
def fake_batch(state, now=None, limit=1):
    seen_limits.append(limit)
    return [("gastownhall/gascity", {"number": 9401, "title": "t", "_stub_resynth": True})]
m.stub_resynth_batch = fake_batch
sys.argv = ["order-review-queue.py", "--check"]
import io, contextlib
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    rc = m.main()
print(f"{rc}|{seen_limits}|{buf.getvalue().strip()}")
PY
)"
    assert_eq "main.check_reports_stub_resynth_when_idle" \
      "0|[1]|gastownhall/gascity#9401 (stub re-synthesis)" "$out"
}

case_main_check_exit_1_when_truly_idle() {
    local rc
    rc="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.load_state = lambda: {"prs": {}}
m.save_state = lambda *a, **k: None
m.first_due_pr = lambda state, adopt=False: None
m.prune_closed_failed_entries = lambda state: []
m.dead_letter_warning = lambda state: ""
m.stub_resynth_batch = lambda state, now=None, limit=1: []
sys.argv = ["order-review-queue.py", "--check"]
print(m.main())
PY
)"
    assert_eq "main.check_exit_1_when_truly_idle" "1" "$rc"
}

case_main_real_tick_uses_full_per_tick_cap() {
    local out
    out="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, io, contextlib
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.load_state = lambda: {"prs": {}}
m.save_state = lambda *a, **k: None
m.first_due_pr = lambda state, adopt=False: None
m.prune_closed_failed_entries = lambda state: []
m.dead_letter_warning = lambda state: ""
seen_limits = []
def fake_batch(state, now=None, limit=1):
    seen_limits.append(limit)
    return []
m.stub_resynth_batch = fake_batch
sys.argv = ["order-review-queue.py"]
with contextlib.redirect_stdout(io.StringIO()):
    m.main()
print("true" if seen_limits == [m.STUB_RESYNTH_PER_TICK] else f"false:{seen_limits}!={m.STUB_RESYNTH_PER_TICK}")
PY
)"
    assert_eq "main.real_tick_uses_full_per_tick_cap" "true" "$out"
}

case_main_real_tick_dispatches_each_pr_in_batch() {
    local out
    out="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, io, contextlib
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.load_state = lambda: {"prs": {}}
m.save_state = lambda *a, **k: None
m.first_due_pr = lambda state, adopt=False: None
m.prune_closed_failed_entries = lambda state: []
m.dead_letter_warning = lambda state: ""
batch = [
    ("gastownhall/gascity", {"number": 9402, "title": "t2", "_stub_resynth": True}),
    ("gastownhall/gascity", {"number": 9403, "title": "t3", "_stub_resynth": True}),
]
m.stub_resynth_batch = lambda state, now=None, limit=1: list(batch)
calls = []
def fake_process_one(repo, pr, state):
    calls.append((repo, pr["number"]))
    return 0
m.process_one = fake_process_one
sys.argv = ["order-review-queue.py"]
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    rc = m.main()
lines = [ln for ln in buf.getvalue().splitlines() if ln.startswith("STUB-RESYNTH")]
print(f"{rc}|{calls}|{lines}")
PY
)"
    assert_eq "main.real_tick_dispatches_each_pr_in_batch" \
      "0|[('gastownhall/gascity', 9402), ('gastownhall/gascity', 9403)]|['STUB-RESYNTH gastownhall/gascity#9402: t2', 'STUB-RESYNTH gastownhall/gascity#9403: t3']" \
      "$out"
}

case_main_real_tick_latches_nonzero_return_code() {
    local rc
    rc="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, io, contextlib
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.load_state = lambda: {"prs": {}}
m.save_state = lambda *a, **k: None
m.first_due_pr = lambda state, adopt=False: None
m.prune_closed_failed_entries = lambda state: []
m.dead_letter_warning = lambda state: ""
batch = [
    ("gastownhall/gascity", {"number": 9404, "title": "t4", "_stub_resynth": True}),
    ("gastownhall/gascity", {"number": 9405, "title": "t5", "_stub_resynth": True}),
]
m.stub_resynth_batch = lambda state, now=None, limit=1: list(batch)
results = {9404: 0, 9405: 3}
m.process_one = lambda repo, pr, state: results[pr["number"]]
sys.argv = ["order-review-queue.py"]
with contextlib.redirect_stdout(io.StringIO()):
    rc = m.main()
print(rc)
PY
)"
    assert_eq "main.real_tick_latches_nonzero_return_code" "3" "$rc"
}

case_main_ordinary_due_skips_stub_tier() {
    local out
    out="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, io, contextlib
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.load_state = lambda: {"prs": {}}
m.save_state = lambda *a, **k: None
m.first_due_pr = lambda state, adopt=False: (
    "gastownhall/gascity", {"number": 9406, "title": "t6", "url": "https://x/9406"})
m.prune_closed_failed_entries = lambda state: []
m.dead_letter_warning = lambda state: ""
def boom(*a, **k):
    raise AssertionError("stub_resynth_batch must not be called when ordinary work is due")
m.stub_resynth_batch = boom
m.process_one = lambda repo, pr, state: 0
sys.argv = ["order-review-queue.py"]
try:
    with contextlib.redirect_stdout(io.StringIO()):
        rc = m.main()
    print(f"ok:{rc}")
except AssertionError as exc:
    print(f"FAIL:{exc}")
PY
)"
    assert_eq "main.ordinary_due_skips_stub_tier" "ok:0" "$out"
}

# ============================================================================
# (E1) classify_dead_letter — an intake-only stub is never "recoverable"
# ============================================================================

write_run() {
    # $1 pr, $2 head, $3 category
    local pr="$1" head="$2" category="$3"
    local dir="$TMP_ROOT/artifacts/gastownhall-gascity/pr-${pr}/runs/20260820T000000Z"
    mkdir -p "$dir"
    printf '{"phase":"completed"}' > "$dir/runner-status.json"
    printf '{"category":"%s","pr_number":%s,"repo":"gastownhall/gascity"}' "$category" "$pr" > "$dir/review-decision.json"
    printf '{"headRefOid":"%s"}' "$head" > "$dir/metadata.json"
    ln -sfn "20260820T000000Z" "$dir/../latest"
}

check_recoverable() {
    # $1 pr, $2 head_sha (as recorded on the dead-letter entry)
    ARTIFACT_ROOT="$TMP_ROOT/artifacts" python3 - "$SCRIPT" "$1" "$2" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
entry = {"head_sha": sys.argv[3], "mergeable": "MERGEABLE"}
info = m.classify_dead_letter(f"gastownhall/gascity#{sys.argv[2]}", entry)
print("true" if info["recoverable"] else "false")
PY
}

case_dead_letter_intake_only_not_recoverable() {
    write_run 9601 shaA intake-only
    assert_eq "dead_letter.intake_only_not_recoverable" "false" "$(check_recoverable 9601 shaA)"
}
case_dead_letter_real_verdict_recoverable() {
    write_run 9602 shaA auto-merge
    assert_eq "dead_letter.real_verdict_recoverable" "true" "$(check_recoverable 9602 shaA)"
}

# ============================================================================
# (E2) prune_closed_failed_entries — widened to also prune a closed PR's
#     "incomplete" entry, not just "failed" (test-queue-diagnostics.sh
#     already exhaustively covers "failed" across open/closed/scope/failsafe;
#     this only pins the ONE new dimension the widening added).
# ============================================================================

case_prune_incomplete_closed_pruned() {
    local out
    out="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.save_state = lambda *a, **k: None
m.repos_from_env = lambda: ["r/x"]
m.fetch_open_prs = lambda repo: []  # nothing open -> #700 closed
st = {"prs": {"r/x#700": {"last_status": "incomplete", "attempt_count": 1, "head_sha": "a"}}}
pruned = m.prune_closed_failed_entries(st)
ok = pruned == ["r/x#700"] and "r/x#700" not in st["prs"]
print("true" if ok else f"false:{pruned}:{list(st['prs'])}")
PY
)"
    assert_eq "prune.incomplete_closed_pruned" "true" "$out"
}
case_prune_incomplete_open_untouched() {
    local out
    out="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.save_state = lambda *a, **k: None
m.repos_from_env = lambda: ["r/x"]
m.fetch_open_prs = lambda repo: [{"number": 701}]  # #701 still open
st = {"prs": {"r/x#701": {"last_status": "incomplete", "attempt_count": 1, "head_sha": "a"}}}
pruned = m.prune_closed_failed_entries(st)
ok = pruned == [] and "r/x#701" in st["prs"]
print("true" if ok else f"false:{pruned}:{list(st['prs'])}")
PY
)"
    assert_eq "prune.incomplete_open_untouched" "true" "$out"
}

# ============================================================================
# (E3) record_failed_attempt — a "failed" streak and an "incomplete" streak
#     on the same PR/head are independent. There is only ONE entry per PR
#     key at a time (not parallel counters), so "independent" means: the
#     counter resets to 1 whenever the recorded status differs from the
#     status being recorded now, even on the same head — it never inherits
#     or combines with a differently-labeled streak.
# ============================================================================

run_record() {
    # $1 prior seen-entry JSON ("null" for none), $2 status to record now,
    # $3 head_sha, $4 optional MAX_FAIL_ATTEMPTS override
    local prior="$1" status="$2" head="$3" max_attempts="${4:-5}"
    MPR_QUEUE_MAX_FAIL_ATTEMPTS="$max_attempts" \
    python3 - "$SCRIPT" "$prior" "$status" "$head" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
prior = json.loads(sys.argv[2])
status = sys.argv[3]
head = sys.argv[4]
state = {"prs": {}}
if prior is not None:
    state["prs"]["r/x#1"] = prior
pr = {"number": 1, "headRefOid": head, "mergeable": "MERGEABLE"}
dead_crossed = m.record_failed_attempt(state, "r/x", pr, 1, "", status=status)
entry = state["prs"]["r/x#1"]
print(f"{entry['attempt_count']}|{entry['last_status']}|{entry['dead_lettered']}|{dead_crossed}")
PY
}

case_record_fresh_entry_starts_at_one() {
    assert_eq "record.fresh_entry_starts_at_one" "1|incomplete|False|False" \
      "$(run_record null incomplete shaA)"
}
case_record_same_status_same_head_increments() {
    local prior='{"head_sha":"shaA","last_status":"incomplete","attempt_count":2,"dead_lettered":false}'
    assert_eq "record.same_status_same_head_increments" "3|incomplete|False|False" \
      "$(run_record "$prior" incomplete shaA)"
}
case_record_switch_from_failed_to_incomplete_resets() {
    local prior='{"head_sha":"shaA","last_status":"failed","attempt_count":4,"dead_lettered":false}'
    assert_eq "record.switch_from_failed_to_incomplete_resets" "1|incomplete|False|False" \
      "$(run_record "$prior" incomplete shaA)"
}
case_record_switch_from_incomplete_to_failed_resets() {
    local prior='{"head_sha":"shaA","last_status":"incomplete","attempt_count":4,"dead_lettered":false}'
    assert_eq "record.switch_from_incomplete_to_failed_resets" "1|failed|False|False" \
      "$(run_record "$prior" failed shaA)"
}
case_record_dead_letter_threshold_independent_per_status() {
    # MAX_FAIL_ATTEMPTS=2: a PR with 1 prior "failed" attempt switching to
    # "incomplete" must NOT immediately dead-letter. The incomplete streak
    # starts fresh at attempt 1 of 2 -- if the two streaks were combined,
    # this would already be attempt 2 and dead-letter prematurely.
    local prior='{"head_sha":"shaA","last_status":"failed","attempt_count":1,"dead_lettered":false}'
    assert_eq "record.dead_letter_threshold_independent_per_status" "1|incomplete|False|False" \
      "$(run_record "$prior" incomplete shaA 2)"
}
case_record_dead_letter_crosses_within_same_status_streak() {
    # Counterpart to the previous case: two consecutive "incomplete" attempts
    # on the same head DOES cross a MAX_FAIL_ATTEMPTS=2 threshold, confirming
    # the streak mechanic itself still works for the new status label (the
    # independence above isn't just dead-lettering being broken generally).
    local prior='{"head_sha":"shaA","last_status":"incomplete","attempt_count":1,"dead_lettered":false}'
    assert_eq "record.dead_letter_crosses_within_same_status_streak" "2|incomplete|True|True" \
      "$(run_record "$prior" incomplete shaA 2)"
}

# ============================================================================
# (E4) notify_dead_letter — wording distinguishes a stub that never got a
#     verdict from an ordinary run-pr crash
# ============================================================================

case_notify_dead_letter_wording_for_stub() {
    local out
    out="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, io, contextlib, types
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.subprocess = types.SimpleNamespace(run=lambda *a, **k: None)
pr = {"number": 9501, "url": "https://x/9501", "mergeable": "CONFLICTING"}
state = {"prs": {"gastownhall/gascity#9501": {"last_status": "incomplete"}}}
buf = io.StringIO()
with contextlib.redirect_stderr(buf):
    m.notify_dead_letter("gastownhall/gascity", pr, 5, 0, state=state)
text = buf.getvalue()
ok = "never got past an intake-only stub" in text and "failed run-pr attempts" not in text
print("true" if ok else "false")
PY
)"
    assert_eq "notify.stub_dead_letter_wording" "true" "$out"
}

case_notify_dead_letter_wording_for_ordinary_failure() {
    local out
    out="$(python3 - "$SCRIPT" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys, io, contextlib, types
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.subprocess = types.SimpleNamespace(run=lambda *a, **k: None)
pr = {"number": 9502, "url": "https://x/9502", "mergeable": "CONFLICTING"}
state = {"prs": {"gastownhall/gascity#9502": {"last_status": "failed"}}}
buf = io.StringIO()
with contextlib.redirect_stderr(buf):
    m.notify_dead_letter("gastownhall/gascity", pr, 5, 1, state=state)
text = buf.getvalue()
ok = "failed run-pr attempts" in text and "never got past an intake-only stub" not in text
print("true" if ok else "false")
PY
)"
    assert_eq "notify.ordinary_dead_letter_wording" "true" "$out"
}

# ============================================================================
# (F) process_one — skip-too-large dead-letters on the FIRST occurrence
#     (ga-8kmwxs). A different bead, riding along in this file because
#     section (C) above already set up the no-network way to drive
#     process_one's happy path. skip-too-large is a DETERMINISTIC,
#     STRUCTURAL verdict (the diff or assembled payload is over a hard
#     ceiling) rather than a transient ensemble failure, so process_one
#     dead-letters it immediately instead of waiting on
#     record_failed_attempt's 5-strike gate — which this "processed" branch
#     never calls at all.
# ============================================================================

run_process_one_decision() {
    # $1 category written into review-decision.json for the fake run.
    # prints last_status|dead_lettered|fail_cause
    # (piped through tail -1: process_one does `sys.stdout.write(result.stdout)`
    # — echoing the fake subprocess's run_dir line — before our own summary
    # print, same as lib/queue_incomplete_probe.py's run_status caller below.)
    python3 - "$SCRIPT" "$1" <<'PY' 2>/dev/null | tail -1
import atexit, importlib.util, json, pathlib, shutil, sys, tempfile, types
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
run_dir = tempfile.mkdtemp()
atexit.register(shutil.rmtree, run_dir, True)
(pathlib.Path(run_dir) / "review-decision.json").write_text(json.dumps({"category": sys.argv[2]}))

class _Result:
    returncode = 0
    stdout = run_dir + "\n"
    stderr = ""

# process_one takes the last non-empty stdout line as the run dir.
m.subprocess = types.SimpleNamespace(run=lambda *a, **k: _Result())
m.save_state = lambda *a, **k: None
state: dict = {}
pr = {"number": 42, "headRefOid": "abc123", "mergeable": "MERGEABLE",
      "url": "https://github.com/o/r/pull/42"}
m.process_one("o/r", pr, state)
entry = (state.get("prs") or {}).get("o/r#42") or {}
print(f"{entry.get('last_status')}|{entry.get('dead_lettered')}|{entry.get('fail_cause')}")
PY
}

case_process_one_skip_too_large_dead_letters_immediately() {
    assert_eq "process_one.skip_too_large_dead_letters_immediately" "processed|True|too_large" \
      "$(run_process_one_decision skip-too-large)"
}
case_process_one_auto_merge_not_dead_lettered() {
    # Scoped to skip-too-large ONLY: every other real category keeps the
    # entry's existing shape, or dead-letters would misreport working PRs.
    assert_eq "process_one.auto_merge_not_dead_lettered" "processed|None|None" \
      "$(run_process_one_decision auto-merge)"
}

echo "test-queue-stub-resynth: STUB-RESYNTH TIER (gm-vz8mfa)"

case_due_processed_empty_category
case_due_processed_intake_only
case_due_processed_real_category_not_due
case_due_processed_missing_category_field
case_due_incomplete_in_backoff
case_due_incomplete_past_backoff
case_due_dead_lettered_never_due
case_due_ordinary_failed_not_this_tier
case_due_unseen_not_due

case_batch_picks_processed_intake_only_stub
case_batch_finished_verdict_stays_terminal
case_batch_respects_limit_cap
case_batch_limit_high_enough_includes_all
case_batch_moved_head_excluded
case_batch_oldest_first
case_batch_dead_lettered_excluded
case_batch_incomplete_past_backoff_included
case_batch_incomplete_in_backoff_excluded
case_batch_unseen_pr_excluded

case_process_one_intake_only_is_incomplete_not_processed
case_process_one_other_categories_still_processed

case_main_check_reports_stub_resynth_when_idle
case_main_check_exit_1_when_truly_idle
case_main_real_tick_uses_full_per_tick_cap
case_main_real_tick_dispatches_each_pr_in_batch
case_main_real_tick_latches_nonzero_return_code
case_main_ordinary_due_skips_stub_tier

case_dead_letter_intake_only_not_recoverable
case_dead_letter_real_verdict_recoverable

case_prune_incomplete_closed_pruned
case_prune_incomplete_open_untouched

case_record_fresh_entry_starts_at_one
case_record_same_status_same_head_increments
case_record_switch_from_failed_to_incomplete_resets
case_record_switch_from_incomplete_to_failed_resets
case_record_dead_letter_threshold_independent_per_status
case_record_dead_letter_crosses_within_same_status_streak

case_notify_dead_letter_wording_for_stub
case_notify_dead_letter_wording_for_ordinary_failure

case_process_one_skip_too_large_dead_letters_immediately
case_process_one_auto_merge_not_dead_lettered

echo
echo "queue-stub-resynth: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
