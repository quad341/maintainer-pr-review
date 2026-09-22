#!/usr/bin/env bash
#
# test-queue-release-hold-message.sh — ga-65pwn8: --release-hold's own success
# message (plus its argparse --help text and clear-hold.sh's explanatory
# comment, which repeated the same claim) promised the released PR would run
# "on the next tick". It does not: first_due_pr returns exactly ONE due PR per
# tick, in (repo, tier, number) order, and release only makes a PR ELIGIBLE —
# it does not cut the line. Measured live 2026-09-02 on gastownhall/gascity
# #5387: genuinely due, but 16 other due PRs sorted ahead of it. The wrong
# sentence cost a real mitigation: the mayor read a healthy (if backlogged)
# queue as a 6-hour regression and filed ga-8y824u.
#
# THREE SITES REPEATED THE CLAIM (root-cause section of ga-65pwn8) — checked
# here so a future edit to one cannot silently leave the other two making the
# promise this bead removed:
#   (A) release_queue_entry's own return message (runtime; clear-hold.sh:568
#       echoes it verbatim to the operator) — checked at both the function
#       level and end-to-end through the real CLI, since clear-hold.sh calls
#       the CLI, not the function, and a print()/argv seam bug would slip past
#       a function-only check.
#   (B) --release-hold's argparse --help text (operator-facing docs)
#   (C) clear-hold.sh's "RELEASING THE QUEUE" comment block (developer-facing)
#
# OUT OF SCOPE, DELIBERATELY (ga-65pwn8's own "out of scope" section):
#   - release semantics (gm-42792w's rewrite-not-delete mechanism) — this
#     suite's own release.* cases in test-queue-out-of-band-run.sh already
#     cover that; this file only re-touches it enough (entry_still_tracked
#     below) to notice if a future edit here widens into that territory.
#   - the --recover / dead-letter bulk-release message (a different flag,
#     order-review-queue.py:2962) — same "next tick" phrasing, not this bead.
#   - computing/printing actual queue position — a separate, larger feature.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="${ORQ_SCRIPT:-$PACK_DIR/scripts/order-review-queue.py}"
CLEAR_HOLD="$PACK_DIR/commands/clear-hold.sh"
source "$TEST_DIR/lib/tmp.sh"

echo "=== test-queue-release-hold-message (ga-65pwn8) ==="
pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# --- (A) the function's own message, and its two untouched neighbors ---------
MPR_RH_ROOT="$(mpr_test_tmpdir queue-release-hold)" python3 - "$SCRIPT" <<'PY'
import importlib.util, os, pathlib, sys

ROOT = pathlib.Path(os.environ["MPR_RH_ROOT"])
os.environ["GC_CITY_ROOT"] = str(ROOT)

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

fails = 0
def check(name, cond, detail=""):
    global fails
    if cond:
        print(f"  ok   {name}")
    else:
        print(f"  FAIL {name} — {detail}")
        fails += 1

REPO = "gastownhall/gascity"
NOW = 1_800_000_000.0

# A PR WITH an entry: released as eligible, not promised "next".
st = {"prs": {f"{REPO}#5387": {"head_sha": "sha-A"}}}
count, msg = m.release_queue_entry(st, f"{REPO}#5387", now=NOW)
check("release.exits_success", count == 1, f"count={count}")
check("release.no_next_tick_claim", "next tick" not in msg, repr(msg))
check("release.states_eligibility_not_position",
      "due again" in msg and "may sort ahead" in msg, repr(msg))
# gm-42792w rewrites the entry rather than deleting it; this bead does not
# touch that mechanism (see file header), only re-asserting the neighbor
# invariant so a regression there doesn't slip past unnoticed here.
check("release.entry_still_tracked", f"{REPO}#5387" in st["prs"], st["prs"])

# A PR with NO entry: unchanged no-op message (fix spec says leave this alone).
st_missing = {"prs": {}}
count_m, msg_m = m.release_queue_entry(st_missing, f"{REPO}#9999", now=NOW)
check("release.missing_entry_unchanged_message",
      count_m == 0 and "No queue entry" in msg_m and "nothing to release" in msg_m,
      repr(msg_m))

# dry-run: unchanged message, still no mutation (fix spec says leave this alone).
st_dry = {"prs": {f"{REPO}#5388": {"head_sha": "sha-B"}}}
before = dict(st_dry["prs"][f"{REPO}#5388"])
count_d, msg_d = m.release_queue_entry(st_dry, f"{REPO}#5388", dry_run=True, now=NOW)
check("release.dry_run_message_unchanged", "dry-run" in msg_d, repr(msg_d))
check("release.dry_run_no_mutation", st_dry["prs"][f"{REPO}#5388"] == before, "")

print()
print(f"queue-release-hold-message(function): {'all passed' if not fails else str(fails) + ' FAILED'}")
sys.exit(1 if fails else 0)
PY
if [[ $? -eq 0 ]]; then
    record_pass "release-hold-function-message"
else
    record_fail "release-hold-function-message" "see python assertions above"
fi

# --- (A2) end to end through the real CLI, the way clear-hold.sh invokes it --
#
# clear-hold.sh:568 does `echo "[clear-hold] $out"` with $out captured from
# exactly this invocation shape — a function-only check cannot catch a
# print()/argv-wiring bug that reintroduces the old string only at this seam.
CLI_ROOT="$(mpr_test_tmpdir queue-release-hold-cli)"
mkdir -p "$CLI_ROOT/.gc/state/maintainer-pr-review"
cat > "$CLI_ROOT/.gc/state/maintainer-pr-review/order-queue-state.json" <<'JSON'
{"prs": {"gastownhall/gascity#5387": {"head_sha": "sha-A"}}}
JSON
cli_out="$(GC_CITY_ROOT="$CLI_ROOT" python3 "$SCRIPT" --release-hold "gastownhall/gascity#5387" 2>&1)"
cli_rc=$?
if [[ "$cli_rc" -eq 0 ]] && ! grep -q "next tick" <<<"$cli_out" && grep -q "may sort ahead" <<<"$cli_out"; then
    record_pass "release-hold-cli-message"
else
    record_fail "release-hold-cli-message" "rc=$cli_rc out=$cli_out"
fi

# --- (B) the --release-hold argparse help text --------------------------------
# Anchor on the add_argument() call itself, not the bare flag name: --dry-run's
# own help text ("with --recover/--release-hold: ...") also contains the
# substring "--release-hold" and sorts earlier in the file, so a plain
# `grep -- '--release-hold'` matches it first and the old `head -5` cap cut off
# before ever reaching --release-hold's own help block below it — a vacuous
# pass in both directions, caught by running this test against the pre-fix
# script (see PACK_DIR/ORQ_SCRIPT).
help_window="$(grep -A5 -F -- 'add_argument("--release-hold"' "$SCRIPT" | head -6)"
if [[ -z "$help_window" ]]; then
    record_fail "argparse-help-no-next-tick" "could not locate the --release-hold add_argument() call in $SCRIPT"
elif grep -q "next tick" <<<"$help_window"; then
    record_fail "argparse-help-no-next-tick" "help_window=$help_window"
else
    record_pass "argparse-help-no-next-tick"
fi

# --- (C) clear-hold.sh's RELEASING THE QUEUE comment block --------------------
comment_block="$(awk '/^# RELEASING THE QUEUE/{f=1} f{print} f&&/^# CLOSING THE TRIAGE BEAD/{exit}' "$CLEAR_HOLD")"
if [[ -z "$comment_block" ]]; then
    record_fail "clear-hold-comment-found" "could not locate the RELEASING THE QUEUE comment block in $CLEAR_HOLD"
elif grep -q "next tick" <<<"$comment_block"; then
    record_fail "clear-hold-comment-no-next-tick" "$comment_block"
else
    record_pass "clear-hold-comment-no-next-tick"
fi

echo
echo "queue-release-hold-message: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
