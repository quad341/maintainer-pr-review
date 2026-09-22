#!/usr/bin/env bash
#
# test-stale-triage-report.sh — gm-onfe5: delivery for the cheap triage.
#
# WHAT THIS GUARDS. stale-pr-triage.py was written, tested, and never wired to
# anything — it had never run once. The wrapper exists to deliver its output to
# a reader, so the failure modes worth testing are delivery failure modes, not
# classification (test-stale-pr-triage.sh already covers classification):
#
#   1. It must actually send.           A silent report is the original bug.
#   2. It must NOT send when nothing    An unchanging report every cycle trains
#      changed.                         the reader to skip it — strictly worse
#                                       than no report. We learned this from
#                                       the mail monitor re-announcing the same
#                                       wisp three times in one night.
#   3. It must report DEPARTURES too.   A PR leaving the actionable set means
#                                       someone answered; silent drops are
#                                       where a dedup bug would hide.
#   4. It must not dump needs-rebase.   67 of 90 on the first real run. Listing
#                                       them per cycle is how a channel becomes
#                                       noise — counted, never enumerated.
#
# HERMETIC: stubs both stale-pr-triage.py and `gc`, so this makes no network
# calls and sends no real mail.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
WRAPPER="$PACK_DIR/scripts/stale-triage-report.py"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "missing '$3'"; fi; }
assert_not_contains() { if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "unexpectedly contains '$3'"; fi; }

TMP="$(mpr_test_tmpdir)"

mkdir -p "$TMP/bin" "$TMP/scripts" "$TMP/city"
cp "$WRAPPER" "$TMP/scripts/stale-triage-report.py"

# Stub `gc`: record each `mail send` body instead of delivering it.
cat > "$TMP/bin/gc" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "mail" && "${2:-}" == "send" ]]; then
  # args: mail send mayor -s <subject> -m <body>
  subject=""; body=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -s) subject="$2"; shift 2 ;;
      -m) body="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  { echo "SUBJECT: $subject"; echo "$body"; } >> "$GC_MAIL_CAPTURE"
  echo "sent"
  exit 0
fi
exit 0
STUB
chmod +x "$TMP/bin/gc"
export PATH="$TMP/bin:$PATH"
export GC_MAIL_CAPTURE="$TMP/mail.log"

# Stub the triage script: emit whatever JSON the current case needs.
write_triage() {
  # Emit the JSON verbatim. Do NOT round-trip it through json.dumps() — the
  # rows carry `null`, which is valid JSON and a NameError in Python.
  cat > "$TMP/scripts/stale-pr-triage.py" <<STUB
#!/usr/bin/env python3
print(r'''$1''')
STUB
}

run() {
  GC_CITY_ROOT="$TMP/city" MPR_STALE_TRIAGE_REPOS="acme/widget" \
    python3 "$TMP/scripts/stale-triage-report.py" 2>&1
}

row() { echo "{\"number\": $1, \"class\": \"$2\", \"mergeable\": \"M\", \"author\": \"a$1\", \"title\": \"t$1\", \"url\": \"u\", \"age_days\": 50, \"quiet_days\": null}"; }
row_hold() { echo "{\"number\": $1, \"class\": \"hold\", \"mergeable\": \"M\", \"author\": \"a$1\", \"title\": \"t$1\", \"url\": \"u\", \"age_days\": 50, \"quiet_days\": null, \"hold_verdict\": \"$2\", \"hold_days\": $3}"; }

BASE="[$(row 100 never-engaged), $(row 200 went-quiet), $(row 300 needs-rebase), $(row 400 still-viable)]"

echo "delivery:"
write_triage "$BASE"
: > "$GC_MAIL_CAPTURE"
out="$(run)"
mail="$(cat "$GC_MAIL_CAPTURE")"
assert_contains "first run sends a baseline"        "$mail"  "BASELINE"
assert_contains "baseline says it is not an influx" "$mail"  "FIRST RUN"
assert_contains "counts every class"                "$mail"  "needs-rebase     1"

echo "it must go quiet when nothing changes:"
: > "$GC_MAIL_CAPTURE"
out="$(run)"
assert_eq "unchanged run sends NOTHING"             "$(cat "$GC_MAIL_CAPTURE")" ""
assert_contains "and says so on stdout"             "$out"  "no change"

echo "arrivals and departures:"
# 100 stays, 200 leaves, 500 arrives.
write_triage "[$(row 100 never-engaged), $(row 500 never-engaged), $(row 300 needs-rebase)]"
: > "$GC_MAIL_CAPTURE"
out="$(run)"
mail="$(cat "$GC_MAIL_CAPTURE")"
assert_contains "new actionable PR is listed"       "$mail"  "#500"
assert_contains "departure is reported"             "$mail"  "NO LONGER ACTIONABLE"
assert_contains "departure names the PR"            "$mail"  "#200"
assert_not_contains "unchanged PR is not re-listed" "$mail"  "#100 "

echo "needs-rebase is counted, never dumped:"
write_triage "[$(row 601 needs-rebase), $(row 602 needs-rebase), $(row 700 went-quiet)]"
: > "$GC_MAIL_CAPTURE"
out="$(run)"
mail="$(cat "$GC_MAIL_CAPTURE")"
assert_contains "rebase count is present"           "$mail"  "needs-rebase     2"
assert_not_contains "but rows are not enumerated"   "$mail"  "#601"

echo "a triage failure must be loud, not empty:"
cat > "$TMP/scripts/stale-pr-triage.py" <<'STUB'
#!/usr/bin/env python3
import sys
sys.stderr.write("boom\n")
sys.exit(3)
STUB
: > "$GC_MAIL_CAPTURE"
out="$(run)"
assert_contains "non-zero exit surfaces an error"   "$out"  "triage failed"
assert_eq "and sends no mail"                       "$(cat "$GC_MAIL_CAPTURE")" ""

echo "hold re-asserts on a cadence instead of only on change (gm-ouzmyt):"
write_triage "[$(row_hold 900 fix-merge 9), $(row 602 needs-rebase)]"
: > "$GC_MAIL_CAPTURE"
out="$(run)"
mail="$(cat "$GC_MAIL_CAPTURE")"
assert_contains "hold PR is listed on first sighting"       "$mail"  "#900"
assert_contains "hold row is formatted as held, not aged"   "$mail"  "held 9d"
assert_contains "hold row carries its verdict"              "$mail"  "verdict=fix-merge"
assert_contains "hold explanatory blurb appears"            "$mail"  "escalated it to a human"

: > "$GC_MAIL_CAPTURE"
out="$(run)"
assert_eq "unchanged hold sends NOTHING before its window"  "$(cat "$GC_MAIL_CAPTURE")" ""

echo "and re-enters 'added' once the reassert window elapses, even though it never left:"
export MPR_HOLD_REASSERT_DAYS=0
: > "$GC_MAIL_CAPTURE"
out="$(run)"
mail="$(cat "$GC_MAIL_CAPTURE")"
assert_contains "hold re-fires with the window collapsed to 0d" "$mail" "#900"
unset MPR_HOLD_REASSERT_DAYS

echo "reassertion is hold-specific, not a blanket re-notify:"
write_triage "[$(row_hold 900 fix-merge 9), $(row 602 needs-rebase), $(row 950 went-quiet)]"
: > "$GC_MAIL_CAPTURE"
out="$(run)"
mail="$(cat "$GC_MAIL_CAPTURE")"
assert_contains "the new went-quiet PR is listed"              "$mail"  "#950"
assert_not_contains "hold stays quiet again (window restored)" "$mail"  "#900"
assert_not_contains "and its blurb does not linger without it" "$mail"  "escalated it to a human"

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
