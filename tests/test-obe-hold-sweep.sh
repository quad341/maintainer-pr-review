#!/usr/bin/env bash
#
# test-obe-hold-sweep.sh — gm-n5tp9p piece 2: auto-close resolved mpr holds.
#
# WHAT THIS GUARDS
#   1. Metadata-bearing beads (mpr.repo/mpr.pr_number, filed by today's
#      run-pr.sh) close when their PR is MERGED or CLOSED upstream, and their
#      mpr.mail_id gets marked read.
#   2. The legacy tail (no metadata, only a `mpr: <owner>/<repo>#<n> ...`
#      title — everything filed before this metadata existed) closes the same
#      way via the title regex, but with NO mark-read call: there is no
#      recorded mail id for those, and that must not be treated as an error.
#   3. A bead visible from BOTH bd-list calls (label match AND title match —
#      true of every bead filed today) is processed exactly ONCE.
#   4. A still-open upstream PR is never touched.
#   5. A `gh api` failure skips just that bead (fail-closed, retried next
#      run) without aborting the rest of the sweep.
#   6. MPR_OBE_SWEEP_DRY_RUN=1 makes no bd/mail writes at all.
#   7. Every lookup failing in one run alerts mayor once, then goes silent
#      for the cooldown window (gm-cu1ig8: no mail on ordinary outcomes).
#
# HERMETIC: stubs `bd`, `gh`, and `gc` on PATH. No network calls, no real bd
# writes, no real mail — this suite exists BECAUSE a live smoke-test of this
# exact script during development accidentally closed 99 real beads (see
# gm-n5tp9p's bd notes for the incident). Never invoke the real script
# without MPR_OBE_SWEEP_DRY_RUN=1 outside of this stubbed PATH.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/obe-hold-sweep.py"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "missing '$3' in: $2"; fi; }
assert_not_contains() { if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "unexpectedly contains '$3'"; fi; }

TMP="$(mpr_test_tmpdir)"
mkdir -p "$TMP/bin" "$TMP/city" "$TMP/gh_fixtures"

export BD_LABEL_LIST="$TMP/bd_label_list.json"
export BD_TITLE_LIST="$TMP/bd_title_list.json"
export BD_LIST_LABEL_FAIL="$TMP/bd_list_label_fail"
export BD_CLOSE_LOG="$TMP/bd_close.log"
export BD_CLOSE_FAIL_IDS="$TMP/bd_close_fail_ids.txt"
export GH_FIXTURE_DIR="$TMP/gh_fixtures"
export MARK_READ_LOG="$TMP/mark_read.log"
export MARK_READ_FAIL_IDS="$TMP/mark_read_fail_ids.txt"
export GC_MAIL_CAPTURE="$TMP/mail_capture.log"

# Stub bd: list serves canned fixtures keyed by which filter was passed;
# close records id+reason (or is deniable per-id, for the failure-path case).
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
  close)
    id="$2"
    reason="$4"
    if [[ -f "$BD_CLOSE_FAIL_IDS" ]] && grep -qxF "$id" "$BD_CLOSE_FAIL_IDS" 2>/dev/null; then
      echo "stub: close denied for $id" >&2
      exit 1
    fi
    printf '%s\t%s\n' "$id" "$reason" >> "$BD_CLOSE_LOG"
    exit 0
    ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/bd"

# Stub gh: `gh api repos/<owner>/<repo>/issues/<number> --jq '...'` looks up
# a canned fixture file; a missing fixture means "this bead fails this run".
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

# Stub gc: mark-read is deniable per-id (retry-path testing); mail send
# captures subject+body like the rest of this suite's convention.
cat > "$TMP/bin/gc" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "mail" && "${2:-}" == "mark-read" ]]; then
  id="$3"
  if [[ -f "$MARK_READ_FAIL_IDS" ]] && grep -qxF "$id" "$MARK_READ_FAIL_IDS" 2>/dev/null; then
    echo "stub: mark-read denied for $id" >&2
    exit 1
  fi
  echo "$id" >> "$MARK_READ_LOG"
  exit 0
fi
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

gh_ok() { # repo number state merged closed_at
  local key="${1//\//__}__${2}"
  printf '{"state": "%s", "merged": %s, "closed_at": "%s"}\n' "$3" "$4" "$5" \
    > "$GH_FIXTURE_DIR/$key.json"
}
gh_fail() { # repo number
  local key="${1//\//__}__${2}"
  rm -f "$GH_FIXTURE_DIR/$key.json"
}

reset_state() {
  : > "$BD_LABEL_LIST"; : > "$BD_TITLE_LIST"
  echo "[]" > "$BD_LABEL_LIST"; echo "[]" > "$BD_TITLE_LIST"
  rm -f "$BD_LIST_LABEL_FAIL" "$BD_CLOSE_FAIL_IDS" "$MARK_READ_FAIL_IDS"
  : > "$BD_CLOSE_LOG"; : > "$MARK_READ_LOG"; : > "$GC_MAIL_CAPTURE"
  rm -rf "$TMP/gh_fixtures"; mkdir -p "$TMP/gh_fixtures"
  rm -rf "$TMP/city"; mkdir -p "$TMP/city"
}

run() {
  MPR_OBE_SWEEP_DRY_RUN="${DRY:-0}" GC_CITY_ROOT="$TMP/city" \
    python3 "$SCRIPT" 2>&1
}

meta_bead() { # id repo number mail_id
  printf '{"id": "%s", "title": "mpr: %s#%s held for human review", "metadata": {"mpr.repo": "%s", "mpr.pr_number": "%s", "mpr.mail_id": "%s"}}' \
    "$1" "$2" "$3" "$2" "$3" "$4"
}
legacy_bead() { # id repo number suffix
  printf '{"id": "%s", "title": "mpr: %s#%s %s"}' "$1" "$2" "$3" "$4"
}

echo "metadata bead: closed PR closes the bead and marks its mail read:"
reset_state
echo "[$(meta_bead gm-aaa001 acme/widget 100 gm-wisp-mail1)]" > "$BD_LABEL_LIST"
gh_ok acme/widget 100 closed true "2026-09-01T00:00:00Z"
out="$(run)"
assert_contains "bead closed"            "$(cat "$BD_CLOSE_LOG")" "gm-aaa001"
assert_contains "close reason cites OBE" "$(cat "$BD_CLOSE_LOG")" "OBE: acme/widget#100 is MERGED"
assert_contains "its mail is marked read" "$(cat "$MARK_READ_LOG")" "gm-wisp-mail1"
assert_contains "summary line printed"   "$out" "closed=1"

echo "metadata bead: still-open PR is left alone:"
reset_state
echo "[$(meta_bead gm-aaa002 acme/widget 200 gm-wisp-mail2)]" > "$BD_LABEL_LIST"
gh_ok acme/widget 200 open false "-"
out="$(run)"
assert_eq "no close happens"      "$(cat "$BD_CLOSE_LOG")" ""
assert_eq "no mail is marked"     "$(cat "$MARK_READ_LOG")" ""
assert_contains "summary shows checked, none closed" "$out" "checked=1 closed=0"

echo "legacy bead (no metadata, title only): closes via regex, no mail to mark:"
reset_state
echo "[$(legacy_bead gm-leg001 acme/widget 300 'too large for automated review')]" > "$BD_TITLE_LIST"
gh_ok acme/widget 300 closed false "2026-08-20T00:00:00Z"
out="$(run)"
assert_contains "legacy bead closed"       "$(cat "$BD_CLOSE_LOG")" "gm-leg001"
assert_contains "reason says CLOSED not MERGED" "$(cat "$BD_CLOSE_LOG")" "is CLOSED upstream"
assert_eq "no mark-read call (no mail id)" "$(cat "$MARK_READ_LOG")" ""

echo "a bead visible from BOTH list calls is only processed once:"
reset_state
echo "[$(meta_bead gm-dup001 acme/widget 400 gm-wisp-mail4)]" > "$BD_LABEL_LIST"
echo "[$(legacy_bead gm-dup001 acme/widget 400 'held for human review')]" > "$BD_TITLE_LIST"
gh_ok acme/widget 400 closed true "2026-08-25T00:00:00Z"
out="$(run)"
closed_lines="$(grep -c '^gm-dup001' "$BD_CLOSE_LOG")"
assert_eq "exactly one close call for the duplicate id" "$closed_lines" "1"
assert_contains "candidates de-duped in the summary" "$out" "candidates=1"

echo "a bead with no parseable ref is skipped, not counted as checked/error:"
reset_state
echo '[{"id": "gm-weird1", "title": "not an mpr hold at all"}]' > "$BD_TITLE_LIST"
out="$(run)"
assert_contains "unparsed counted"      "$out" "unparsed=1"
assert_contains "not counted as checked" "$out" "checked=0"
assert_eq "nothing closed"              "$(cat "$BD_CLOSE_LOG")" ""

echo "gh api failure skips just that bead, does not abort the rest:"
reset_state
echo "[$(meta_bead gm-ok001 acme/widget 500 '')]" > "$BD_LABEL_LIST"
echo "[$(legacy_bead gm-bad001 acme/widget 501 'held for human review')]" > "$BD_TITLE_LIST"
gh_ok acme/widget 500 closed true "2026-08-01T00:00:00Z"
gh_fail acme/widget 501
out="$(run)"
assert_contains "the good one still closes" "$(cat "$BD_CLOSE_LOG")" "gm-ok001"
assert_not_contains "the failing one is not closed" "$(cat "$BD_CLOSE_LOG")" "gm-bad001"
assert_contains "one error counted"         "$out" "errors=1"
assert_contains "and one still closed"      "$out" "closed=1"

echo "bd close itself failing is reported, not silently swallowed:"
reset_state
echo "[$(meta_bead gm-deny01 acme/widget 600 '')]" > "$BD_LABEL_LIST"
echo "gm-deny01" > "$BD_CLOSE_FAIL_IDS"
gh_ok acme/widget 600 closed true "2026-08-01T00:00:00Z"
out="$(run)"
assert_contains "close failure surfaced on stderr" "$out" "close failed for gm-deny01"
assert_contains "not counted as closed"            "$out" "closed=0"

echo "DRY RUN makes no writes at all:"
reset_state
echo "[$(meta_bead gm-dry001 acme/widget 700 gm-wisp-mail7)]" > "$BD_LABEL_LIST"
gh_ok acme/widget 700 closed true "2026-08-01T00:00:00Z"
DRY=1 out="$(run)"
assert_eq "no real close call"     "$(cat "$BD_CLOSE_LOG")" ""
assert_eq "no real mark-read call" "$(cat "$MARK_READ_LOG")" ""
assert_contains "still reports it as closed"       "$out" "closed=1"
assert_contains "and says DRY on stderr"           "$out" "DRY: would close gm-dry001"
DRY=0

echo "a bd list failure on one filter does not lose the other filter's beads:"
reset_state
touch "$BD_LIST_LABEL_FAIL"
echo "[$(legacy_bead gm-surv01 acme/widget 800 'held for human review')]" > "$BD_TITLE_LIST"
gh_ok acme/widget 800 closed true "2026-08-01T00:00:00Z"
out="$(run)"
assert_contains "title-list bead still closes despite label-list failure" \
  "$(cat "$BD_CLOSE_LOG")" "gm-surv01"
rm -f "$BD_LIST_LABEL_FAIL"

echo "every lookup failing alerts mayor once, then respects the cooldown:"
reset_state
echo "[$(legacy_bead gm-blind1 acme/widget 900 'held for human review')]" > "$BD_TITLE_LIST"
gh_fail acme/widget 900
run >/dev/null
assert_contains "first all-blind run alerts mayor" "$(cat "$GC_MAIL_CAPTURE")" "blind this run"
: > "$GC_MAIL_CAPTURE"
run >/dev/null
assert_eq "second all-blind run stays quiet (cooldown)" "$(cat "$GC_MAIL_CAPTURE")" ""

echo "an ordinary run — closes happened, nothing failed — sends no mail:"
reset_state
echo "[$(meta_bead gm-quiet1 acme/widget 1000 '')]" > "$BD_LABEL_LIST"
gh_ok acme/widget 1000 closed true "2026-08-01T00:00:00Z"
run >/dev/null
assert_eq "no mayor mail on an ordinary close" "$(cat "$GC_MAIL_CAPTURE")" ""

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
