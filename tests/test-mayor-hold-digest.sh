#!/usr/bin/env bash
#
# test-mayor-hold-digest.sh — gm-n5tp9p piece 3: weekly digest of mayor's
# own hold rulings.
#
# WHAT THIS GUARDS
#   1. A non-OBE close inside the window is reported: mail sent, subject and
#      body name it.
#   2. An obe-hold-sweep.py auto-close (close_reason starts with "OBE:") is
#      excluded — it is housekeeping, not a mayor ruling.
#   3. A non-OBE close OLDER than the window is excluded.
#   4. MPR_HOLD_DIGEST_DAYS widens or narrows the window as expected.
#   5. A bead visible from both bd-list calls (label + title match) is
#      counted once.
#   6. Zero rulings in the window sends no mail at all (quiet week).
#   7. PR link resolves from metadata, falls back to the legacy title regex,
#      and is simply omitted (not a placeholder) when neither is present.
#   8. A bd-list failure on one filter does not lose the other filter's beads.
#
# HERMETIC: stubs `bd` and `gc` on PATH. No network calls, no real bd
# writes, no real mail — same convention as test-obe-hold-sweep.sh, for the
# same reason (see that file's header and gm-n5tp9p's bd notes).

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/mayor-hold-digest.py"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "missing '$3' in: $2"; fi; }
assert_not_contains() { if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "unexpectedly contains '$3'"; fi; }

TMP="$(mpr_test_tmpdir)"
mkdir -p "$TMP/bin"

export BD_LABEL_LIST="$TMP/bd_label_list.json"
export BD_TITLE_LIST="$TMP/bd_title_list.json"
export BD_LIST_LABEL_FAIL="$TMP/bd_list_label_fail"
export GC_MAIL_CAPTURE="$TMP/mail_capture.log"

cat > "$TMP/bin/bd" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  list)
    shift
    if [[ " $* " == *" --label "* ]]; then
      if [[ -f "$BD_LIST_LABEL_FAIL" ]]; then
        echo "stub: bd list --label denied" >&2
        exit 1
      fi
      cat "$BD_LABEL_LIST" 2>/dev/null || echo "[]"
    elif [[ " $* " == *" --title-contains "* ]]; then
      cat "$BD_TITLE_LIST" 2>/dev/null || echo "[]"
    else
      echo "[]"
    fi
    exit 0
    ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/bd"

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

days_ago() { date -u -d "-$1 days" '+%Y-%m-%dT%H:%M:%SZ'; }

reset_state() {
  echo "[]" > "$BD_LABEL_LIST"; echo "[]" > "$BD_TITLE_LIST"
  rm -f "$BD_LIST_LABEL_FAIL"
  : > "$GC_MAIL_CAPTURE"
  unset MPR_HOLD_DIGEST_DAYS
}

run() { python3 "$SCRIPT" 2>&1; }

# bead id repo number mail_id closed_at close_reason title_suffix
meta_ruling_bead() {
  printf '{"id": "%s", "title": "mpr: %s#%s held for human review", "closed_at": "%s", "close_reason": "%s", "metadata": {"mpr.repo": "%s", "mpr.pr_number": "%s"}}' \
    "$1" "$2" "$3" "$5" "$6" "$2" "$3"
}
legacy_ruling_bead() { # id repo number closed_at close_reason suffix
  printf '{"id": "%s", "title": "mpr: %s#%s %s", "closed_at": "%s", "close_reason": "%s"}' \
    "$1" "$2" "$3" "$6" "$4" "$5"
}

echo "a non-OBE close inside the window is reported:"
reset_state
echo "[$(meta_ruling_bead gm-rul001 acme/widget 100 '' "$(days_ago 1)" 'Ambiguity resolved as zero-blast-radius; ruled fix-merge per rubric class 1.')]" > "$BD_LABEL_LIST"
out="$(run)"
assert_contains "mail was sent"        "$(cat "$GC_MAIL_CAPTURE")" "gm-rul001"
assert_contains "PR link resolved"     "$(cat "$GC_MAIL_CAPTURE")" "https://github.com/acme/widget/pull/100"
assert_contains "ruling text included" "$(cat "$GC_MAIL_CAPTURE")" "zero-blast-radius"
assert_contains "subject counts one"   "$(cat "$GC_MAIL_CAPTURE")" "1 ruling(s)"
assert_contains "stdout reports it"    "$out" "1 ruling(s) reported"

echo "an obe-hold-sweep auto-close is excluded:"
reset_state
echo "[$(legacy_ruling_bead gm-obe001 acme/widget 200 "$(days_ago 1)" 'OBE: acme/widget#200 is MERGED upstream as of 2026-08-30. Verified 2026-08-31 by obe-hold-sweep against the GitHub API.' 'held for human review')]" > "$BD_TITLE_LIST"
out="$(run)"
assert_eq "no mail sent (only OBE close this week)" "$(cat "$GC_MAIL_CAPTURE")" ""
assert_contains "stdout says quiet" "$out" "no rulings"

echo "a non-OBE close OLDER than the window is excluded:"
reset_state
echo "[$(meta_ruling_bead gm-old001 acme/widget 300 '' "$(days_ago 10)" 'Ruled directly, but this happened 10 days ago.')]" > "$BD_LABEL_LIST"
out="$(run)"
assert_eq "no mail — outside default 7d window" "$(cat "$GC_MAIL_CAPTURE")" ""

echo "MPR_HOLD_DIGEST_DAYS widens the window to catch the same bead:"
export MPR_HOLD_DIGEST_DAYS=14
out="$(run)"
assert_contains "now included under a 14d window" "$(cat "$GC_MAIL_CAPTURE")" "gm-old001"
unset MPR_HOLD_DIGEST_DAYS

echo "a bead visible from both list calls is counted once:"
reset_state
echo "[$(meta_ruling_bead gm-dup001 acme/widget 400 '' "$(days_ago 1)" 'Ruled once.')]" > "$BD_LABEL_LIST"
echo "[$(legacy_ruling_bead gm-dup001 acme/widget 400 "$(days_ago 1)" 'Ruled once.' 'held for human review')]" > "$BD_TITLE_LIST"
out="$(run)"
count="$(grep -c '^gm-dup001' "$GC_MAIL_CAPTURE")"
assert_eq "appears exactly once in the digest body" "$count" "1"
assert_contains "subject counts one, not two" "$(cat "$GC_MAIL_CAPTURE")" "1 ruling(s)"

echo "zero rulings in the window sends no mail:"
reset_state
out="$(run)"
assert_eq "mail capture stays empty" "$(cat "$GC_MAIL_CAPTURE")" ""
assert_contains "stdout says quiet" "$out" "no rulings"

echo "legacy bead with no metadata still resolves a PR link via title regex:"
reset_state
echo "[$(legacy_ruling_bead gm-leg002 acme/widget 500 "$(days_ago 1)" 'Skip-too-large ruled directly: 1.2k real lines under vendored noise.' 'too large for automated review')]" > "$BD_TITLE_LIST"
out="$(run)"
assert_contains "PR link resolved from title" "$(cat "$GC_MAIL_CAPTURE")" "https://github.com/acme/widget/pull/500"

echo "a bead with no metadata and no parseable title still appears, without a PR link:"
reset_state
echo "[{\"id\": \"gm-nolink1\", \"title\": \"some other closed bead that also carries the label\", \"closed_at\": \"$(days_ago 1)\", \"close_reason\": \"Ruled directly, no PR ref available.\"}]" > "$BD_LABEL_LIST"
out="$(run)"
assert_contains "still listed by id"      "$(cat "$GC_MAIL_CAPTURE")" "gm-nolink1"
assert_not_contains "no fabricated PR link" "$(cat "$GC_MAIL_CAPTURE")" "github.com/None"

echo "a bd list failure on one filter does not lose the other filter's beads:"
reset_state
touch "$BD_LIST_LABEL_FAIL"
echo "[$(legacy_ruling_bead gm-surv01 acme/widget 600 "$(days_ago 1)" 'Ruled despite label-list outage.' 'held for human review')]" > "$BD_TITLE_LIST"
out="$(run)"
assert_contains "title-list bead still reported" "$(cat "$GC_MAIL_CAPTURE")" "gm-surv01"
rm -f "$BD_LIST_LABEL_FAIL"

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
