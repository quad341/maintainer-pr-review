#!/usr/bin/env bash
#
# test-queue-self-push.sh — a head that moved only because OUR fix-executor
# pushed is not a contributor push (gm-tgymm4, 2026-08-29).
#
# Measured 2026-08-29 on gastownhall/gascity#5153: the executor pushed a fix,
# the queue saw "new head", re-bought the three-model ensemble, synthesis said
# fix-merge again, the executor pushed again — four rounds in 30 hours, then
# human-hold. The run that pushes a fix already verifies and publishes against
# the pushed head, so re-reviewing it buys nothing but quota. process_one now
# records fix_commit on the entry and first_due_pr treats head == fix_commit as
# the same head (terminal if processed, retryable-after-backoff if failed).
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

probe() {  # $1=entry-json-or-NONE  $2=live-head  -> prints DUE or IDLE
  python3 - "$SCRIPT" "$1" "$2" <<'PY'
import importlib.util, json, pathlib, sys, time
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
pr = {"number": 5153, "headRefOid": sys.argv[3], "mergeable": "MERGEABLE", "isDraft": False,
      "author": {"login": "someone"}, "title": "t", "url": "u"}
m.queued_prs = lambda now=None: [("gastownhall/gascity", pr)]
m.rederive_due = lambda state, now: None
state = {"prs": {}}
if sys.argv[2] != "NONE":
    state["prs"]["gastownhall/gascity#5153"] = json.loads(sys.argv[2])
print("DUE" if m.first_due_pr(state, now=time.time(), adopt=False) else "IDLE")
PY
}

PROCESSED='{"head_sha":"A","last_status":"processed","decision":"fix-merge","fix_commit":"B"}'
echo "a head equal to our own pushed fix is NOT due:"
assert_eq "self-pushed head B is idle" "$(probe "$PROCESSED" B)" "IDLE"
echo "a contributor push on top of it IS due:"
assert_eq "contributor head C is due" "$(probe "$PROCESSED" C)" "DUE"
echo "an entry recorded before fix_commit existed keeps the old behaviour:"
assert_eq "no fix_commit -> head B is due" "$(probe '{"head_sha":"A","last_status":"processed","decision":"fix-merge"}' B)" "DUE"
echo "a self-pushed head after a FAILED run follows the failure backoff:"
OLD=$(( $(date +%s) - 200000 ))
assert_eq "failed + backoff elapsed -> due" "$(probe "{\"head_sha\":\"A\",\"last_status\":\"failed\",\"attempt_count\":1,\"last_attempt_ts\":$OLD,\"fix_commit\":\"B\"}" B)" "DUE"
NOW=$(date +%s)
assert_eq "failed + inside backoff -> idle" "$(probe "{\"head_sha\":\"A\",\"last_status\":\"failed\",\"attempt_count\":1,\"last_attempt_ts\":$NOW,\"fix_commit\":\"B\"}" B)" "IDLE"

echo "fix_commit_of reads only an APPLIED executor record:"
FX="$(python3 - "$SCRIPT" <<'PY'
import importlib.util, pathlib, sys, tempfile, json
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
d = pathlib.Path(tempfile.mkdtemp())
out = []
(d / "fix-executor.json").write_text(json.dumps({"status": "applied", "commit": "deadbeef"})); out.append(m.fix_commit_of(d))
(d / "fix-executor.json").write_text(json.dumps({"status": "model_failed", "commit": ""})); out.append(m.fix_commit_of(d))
(d / "fix-executor.json").unlink(); out.append(m.fix_commit_of(d)); out.append(m.fix_commit_of(""))
print("|".join(out))
PY
)"
assert_eq "applied->sha, model_failed->'', absent->'', no dir->''" "$FX" "deadbeef|||"

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
