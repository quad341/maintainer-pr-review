#!/usr/bin/env bash
#
# test-dead-letter-queue.sh — gm-cyzfs3: the dead-letter queue must be VISIBLE and
# DRAINABLE, and its recoverability verdict must agree with run-pr's.
#
# Companion to test-dead-letter-recovery.sh, which covers the bash-side salvage
# gate. This one covers the operator surfaces built on top of it:
#
#   LISTING      — every dead-lettered PR appears, classified, worst-loss-first.
#   AGREEMENT    — the Python classifier and the bash salvage gate return the
#                  SAME verdict on the SAME tree. They are two implementations of
#                  one rule (run-pr must be able to act on what the listing calls
#                  recoverable), so drift between them is a real defect: the
#                  listing would promise a recovery run-pr then refuses.
#   RECOVERY     — clears the flag AND the attempt count, and touches nothing else.
#   LOUDNESS     — a non-empty queue reports itself on every ordinary tick.
#   REFUSALS     — a missing state file is an ERROR, never an empty list.
#
# NOTHING HERE TOUCHES LIVE STATE. Every case runs against a fixture city root
# under the suite's temp root. That is not merely hygiene: `--recover` writes, and
# an earlier draft of this work re-queued a live PR by running the real command
# against the real city while testing exit codes.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
QUEUE="$PACK_DIR/scripts/order-review-queue.py"
CMD="$PACK_DIR/commands/dead-letters.sh"
LIB="$PACK_DIR/scripts/review-failure-lib.sh"

source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/review-failure-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_contains() {
    if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "output missing '$3'"; fi
}
assert_not_contains() {
    if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "output unexpectedly contains '$3'"; fi
}

CITY="$(mpr_test_tmpdir dead-letter-queue)"
STATE_DIR="$CITY/.gc/state/maintainer-pr-review"
ART="$CITY/.gc/maintainer-pr-review"
mkdir -p "$STATE_DIR" "$ART"
STATE="$STATE_DIR/order-queue-state.json"

# The queue script resolves BOTH the state file and ARTIFACT_ROOT from the city
# root, so pointing GC_CITY_ROOT at the fixture is all the isolation needed.
# ARTIFACT_ROOT is exported by tests/run-all.sh to a shared throwaway dir, which
# would otherwise win over the fixture — unset it for this script only.
unset ARTIFACT_ROOT
export GC_CITY_ROOT="$CITY"
q() { python3 "$QUEUE" "$@" 2>&1; }

# The head every fixture entry is stuck on, and that its review is "of" unless a
# case overrides it. classify_dead_letter compares the two.
HEAD="abc"

# make_run OWNER REPO PR STAMP PHASE [DECISION_PR] [DECISION_REPO] [CATEGORY] [HEAD]
make_run() {
    local owner="$1" repo="$2" pr="$3" stamp="$4" phase="$5"
    local dpr="${6:-$pr}" drepo="${7:-$owner/$repo}" dcat="${8-fix-merge}"
    local dhead="${9:-$HEAD}"
    local rd="$ART/${owner}-${repo}/pr-${pr}/runs/${stamp}"
    mkdir -p "$rd"
    printf '{"headRefOid":"%s","number":"%s"}\n' "$dhead" "$pr" > "$rd/metadata.json"
    printf '{"phase":"%s"}\n' "$phase" > "$rd/runner-status.json"
    if [[ "$dpr" != "-" ]]; then
        printf '{"repo":"%s","pr_number":"%s","category":"%s"}\n' \
            "$drepo" "$dpr" "$dcat" > "$rd/review-decision.json"
    fi
    ln -sfn "$stamp" "$ART/${owner}-${repo}/pr-${pr}/runs/latest"
}

write_state() { printf '%s\n' "$1" > "$STATE"; }

entry() { # entry PR MERGEABLE DEAD
    printf '"%s":{"dead_lettered":%s,"attempt_count":5,"last_status":"failed","last_returncode":1,"mergeable":"%s","head_sha":"%s"}' \
        "$1" "$3" "$2" "${4:-$HEAD}"
}

echo "== 1. REFUSAL: a missing state file is an error, not an empty list =="

# The whole feature exists because silence read as health. An empty listing from
# a state file that is not there is the same defect wearing the fix's clothes.
rm -f "$STATE"
out="$(q --list-dead-letters)"; rc=$?
assert_eq "missing state file exits 2" "$rc" "2"
assert_contains "missing state file names the path it looked at" "$out" "no queue state at"
assert_not_contains "missing state file does NOT claim there are none" "$out" "No dead-lettered PRs"

echo
echo "== 2. LISTING =="

write_state "{\"prs\":{$(entry 'acme/widget#1' MERGEABLE true),$(entry 'acme/widget#2' CONFLICTING true),$(entry 'acme/widget#3' MERGEABLE false)}}"
make_run acme widget 1 20260820T010000Z completed 1 acme/widget auto-merge
make_run acme widget 2 20260820T010000Z failed -
make_run acme widget 3 20260820T010000Z completed

out="$(q --list-dead-letters)"
assert_contains "listing counts the dead-lettered PRs" "$out" "2 dead-lettered PR(s); 1 recoverable"
assert_contains "listing names the recoverable PR" "$out" "acme/widget#1"
assert_contains "listing names the unrecoverable PR" "$out" "acme/widget#2"
assert_not_contains "a PR that is NOT dead-lettered is absent" "$out" "acme/widget#3"
assert_contains "listing surfaces the recovered verdict's category" "$out" "auto-merge"
assert_contains "listing explains WHY the other is unrecoverable" "$out" "phase=failed"

# The recorded mergeable state is weeks old by the time anyone reads this. Saying
# "MERGEABLE" flat produced exactly one wrong read on this bead: #3906 was listed
# mergeable while GitHub had it CONFLICTING since 08-14, and a human caught it by
# hand. The column must not claim to be live.
assert_contains "the mergeable column is labelled as RECORDED, not live" "$out" "WAS-MERGEABLE"
assert_contains "the listing warns the recorded state may have drifted" "$out" "not live"

json="$(q --list-dead-letters --json)"
assert_eq "--json emits one row per dead-lettered PR" \
    "$(printf '%s' "$json" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" "2"
assert_eq "--json marks exactly the recoverable one" \
    "$(printf '%s' "$json" | python3 -c 'import json,sys; print(sum(1 for r in json.load(sys.stdin) if r["recoverable"]))')" "1"
assert_eq "--json orders recoverable-first (biggest loss first)" \
    "$(printf '%s' "$json" | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["pr"])')" "acme/widget#1"

echo
echo "== 2b. A review of a PREVIOUS head is not recoverable =="

# runs/latest is simply the newest run that EXISTS. When a later attempt fails
# before creating one, it still points at the completed run from the head BEFORE
# a force-push — right PR, real category, phase=completed. Calling that
# recoverable would apply a review of one diff to another. Live case: gascity#3657
# has a completed review of bb1e3dce0 while its entry is stuck on 1f5b6991f.
write_state "{\"prs\":{$(entry 'acme/widget#7' MERGEABLE true newhead)}}"
make_run acme widget 7 20260819T010000Z completed 7 acme/widget fix-merge oldhead

out="$(q --list-dead-letters)"
assert_contains "a stale-head review is NOT counted as recoverable" "$out" "0 recoverable"
assert_contains "the listing says the review predates a force-push" "$out" "predates a force-push"
assert_contains "the listing shows both heads so it can be checked" "$out" "oldhead"

echo
echo "== 3. AGREEMENT: the Python classifier and the bash salvage gate concur =="

# Restore the section-2 fixture set (2b replaced the state with a single PR).
write_state "{\"prs\":{$(entry 'acme/widget#1' MERGEABLE true),$(entry 'acme/widget#2' CONFLICTING true),$(entry 'acme/widget#3' MERGEABLE false)}}"
json="$(q --list-dead-letters --json)"

# Two implementations of one rule. If they drift, the listing promises a recovery
# that run-pr then refuses — the PR looks rescued and silently is not.
disagreements=0
while IFS=$'\t' read -r pr recoverable; do
    repo="${pr%#*}"; num="${pr##*#}"; owner="${repo%%/*}"; name="${repo##*/}"
    if mpr_salvage_completed_run "$ART" "$owner" "$name" "$num" "$HEAD" >/dev/null 2>&1; then
        bash_says=true
    else
        bash_says=false
    fi
    if [[ "$bash_says" != "$recoverable" ]]; then
        echo "    disagreement on $pr: python=$recoverable bash=$bash_says"
        disagreements=$((disagreements + 1))
    fi
done < <(printf '%s' "$json" | python3 -c '
import json,sys
for r in json.load(sys.stdin):
    print("%s\t%s" % (r["pr"], "true" if r["recoverable"] else "false"))')
assert_eq "python and bash agree on every dead-lettered PR" "$disagreements" "0"

echo
echo "== 4. RECOVERY =="

out="$(q --recover all-recoverable --dry-run)"
assert_contains "--dry-run says what it would do" "$out" "[dry-run] would recover 1"
assert_eq "--dry-run leaves the flag set" \
    "$(python3 -c 'import json;print(json.load(open("'"$STATE"'"))["prs"]["acme/widget#1"]["dead_lettered"])')" "True"

out="$(q --recover all-recoverable)"
assert_contains "recovery reports what it recovered" "$out" "Recovered 1 PR(s)"
assert_eq "recovery clears dead_lettered" \
    "$(python3 -c 'import json;print(json.load(open("'"$STATE"'"))["prs"]["acme/widget#1"]["dead_lettered"])')" "False"
# retry_due()'s backoff is computed from attempt_count. Leaving it at 5 would
# re-queue the PR straight into a 24h-capped window: recovered, still stuck.
assert_eq "recovery RESETS attempt_count so backoff does not re-strand it" \
    "$(python3 -c 'import json;print(json.load(open("'"$STATE"'"))["prs"]["acme/widget#1"]["attempt_count"])')" "0"
assert_eq "recovery leaves the UNrecoverable PR dead-lettered" \
    "$(python3 -c 'import json;print(json.load(open("'"$STATE"'"))["prs"]["acme/widget#2"]["dead_lettered"])')" "True"

out="$(q --recover all-recoverable)"
assert_contains "a second all-recoverable pass is a clean no-op" "$out" "Nothing to recover"

echo
echo "== 5. TARGETED RECOVERY =="

write_state "{\"prs\":{$(entry 'acme/widget#2' CONFLICTING true)}}"
out="$(q --recover 'acme/widget#999')"; rc=$?
assert_eq "an unknown target exits 1 rather than reporting success" "$rc" "1"
assert_contains "an unknown target says so" "$out" "No queue entry"

# Recovering a PR with no reusable review is a legitimate escape hatch, but it
# buys a FRESH ensemble run — and mpr already burns real money re-reviewing
# unmergeable PRs (gm-l0q35u). The operator must be told which they are getting.
out="$(q --recover 'acme/widget#2' --dry-run)"
assert_contains "a non-recoverable target warns it buys a fresh run" "$out" "FRESH ensemble run"
assert_contains "a non-recoverable CONFLICTING target says it may not be actionable" "$out" "CONFLICTING"

echo
echo "== 6. LOUDNESS: a non-empty queue reports itself on an ordinary tick =="

write_state "{\"prs\":{$(entry 'acme/widget#1' MERGEABLE true)}}"
warn="$(python3 -c '
import sys; sys.path.insert(0, "'"$PACK_DIR"'/scripts")
import importlib.util
spec = importlib.util.spec_from_file_location("q", "'"$QUEUE"'")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.dead_letter_warning(m.load_state()), end="")')"
assert_contains "the tick warning names the count" "$warn" "1 PR(s) are DEAD-LETTERED"
assert_contains "the tick warning says a complete review is on disk" "$warn" "COMPLETE review"
assert_contains "the tick warning dates its mergeable claim" "$warn" "when dropped"
assert_contains "the tick warning names the recovery command" "$warn" "--recover all-recoverable"

write_state '{"prs":{}}'
empty_warn="$(python3 -c '
import importlib.util
spec = importlib.util.spec_from_file_location("q", "'"$QUEUE"'")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.dead_letter_warning(m.load_state()), end="")')"
assert_eq "an EMPTY queue is silent (no nagging on a healthy city)" "$empty_warn" ""

echo
echo "== 7. CONTRACT: the operator command is wired =="

if grep -q 'name = "dead-letters"' "$PACK_DIR/pack.toml"; then
    record_pass "dead-letters is registered in pack.toml"
else
    record_fail "dead-letters is registered in pack.toml" "no [[commands]] entry"
fi
if [[ -x "$CMD" ]]; then record_pass "commands/dead-letters.sh is executable"
else record_fail "commands/dead-letters.sh is executable" "not executable"; fi

out="$(bash "$CMD" --help 2>&1)"
assert_contains "--help documents the recover surface" "$out" "--recover"
assert_contains "--help states recovery does not merge" "$out" "does NOT merge"

echo
echo "== 8. ESCALATION: the dead-letter notice tells the reader what to do =="

# The old notice said only "it will NOT be re-picked until its head SHA changes",
# which reads as "nothing can be done" — and that is how 19 of these accumulated.
# `gc mail` is never actually invoked here: subprocess.run is stubbed so the test
# captures the subject and body instead of sending mail to the live mayor.
notify_probe() { # notify_probe PR_KEY MERGEABLE PHASE
    python3 - "$1" "$2" "$3" "$HEAD" <<'PROBE'
import importlib.util, json, os, sys
key, mergeable, phase, head = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
spec = importlib.util.spec_from_file_location("q", os.environ["QUEUE"])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
captured = {}
def fake_run(argv, **kw):
    captured["subject"], captured["body"] = argv[4], argv[5]
    class R: returncode = 0
    return R()
m.subprocess.run = fake_run
repo, num = key.rsplit("#", 1)
state = {"prs": {key: {"dead_lettered": True, "attempt_count": 5, "head_sha": head,
                       "last_status": "failed", "mergeable": mergeable}}}
# notify_dead_letter also mirrors the notice to stderr. Swallow it: a line
# reading "mpr queue dead-lettered acme/widget#1" in the suite log is fixture
# noise that scans exactly like a real drop.
_stderr, sys.stderr = sys.stderr, open(os.devnull, "w")
try:
    m.notify_dead_letter(repo, {"number": num, "mergeable": mergeable}, 5, 1, "", state=state)
finally:
    sys.stderr.close(); sys.stderr = _stderr
print(json.dumps(captured))
PROBE
}
export QUEUE

cap="$(notify_probe 'acme/widget#1' MERGEABLE completed)"
subject="$(printf '%s' "$cap" | python3 -c 'import json,sys; print(json.load(sys.stdin)["subject"])')"
body="$(printf '%s' "$cap" | python3 -c 'import json,sys; print(json.load(sys.stdin)["body"])')"
assert_contains "a MERGEABLE drop gets its own ALERT subject" "$subject" "ALERT"
assert_contains "the ALERT subject names the PR" "$subject" "acme/widget#1"
assert_contains "the body says the PR was mergeable" "$body" "This PR was MERGEABLE"
assert_contains "the body says the review is recoverable" "$body" "RECOVERABLE"
assert_contains "the body gives the exact recovery command" "$body" "--recover acme/widget#1"
assert_contains "the body points at the full listing" "$body" "dead-letters"

cap="$(notify_probe 'acme/widget#2' CONFLICTING failed)"
subject="$(printf '%s' "$cap" | python3 -c 'import json,sys; print(json.load(sys.stdin)["subject"])')"
body="$(printf '%s' "$cap" | python3 -c 'import json,sys; print(json.load(sys.stdin)["body"])')"
assert_not_contains "a CONFLICTING drop does NOT cry wolf with ALERT" "$subject" "ALERT"
assert_not_contains "a CONFLICTING drop is not described as mergeable" "$body" "This PR was MERGEABLE"
assert_contains "an unrecoverable drop says why there is nothing to reuse" "$body" "No reusable review on disk"

echo
echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
