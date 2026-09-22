#!/usr/bin/env bash
#
# test-issue-xref.sh — unit + integration tests for the maintainer issue
# cross-reference step (scripts/issue-xref-lib.sh, gm-tkpor.7).
#
# Unit: every pure helper (mode/scope/idempotency parsers/render/compose/extract/
#       outcome). Integration: issue_xref_run driven by the INJECT test hook and
#       by the MODEL_CMD test hook, with bespoke `gh`/`bd` stubs on PATH — no
#       network, no model, no real beads.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
export PACK_DIR

# shellcheck source=../scripts/issue-xref-lib.sh
. "$PACK_DIR/scripts/issue-xref-lib.sh"
source "$TEST_DIR/lib/tmp.sh"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL: $1"; }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (want [$3] got [$2])"; fi; }
truthy(){ if "$@"; then ok "${*}"; else bad "expected success: ${*}"; fi; }
falsy() { if "$@"; then bad "expected failure: ${*}"; else ok "! ${*}"; fi; }
contains(){ if grep -qF -- "$2" <<<"$1"; then ok "$3"; else bad "$3 (missing [$2] in: $1)"; fi; }
absent(){ if grep -qF -- "$2" <<<"$1"; then bad "$3 (unexpected [$2])"; else ok "$3"; fi; }

echo "== issue_xref_mode =="
eq "default mode is write" "$(issue_xref_mode)" "write"
eq "MODE=shadow"  "$(GC_MPR_ISSUE_XREF_MODE=shadow issue_xref_mode)" "shadow"
eq "MODE=off"     "$(GC_MPR_ISSUE_XREF_MODE=off issue_xref_mode)" "off"
eq "ENABLE=0 forces off" "$(GC_MPR_ISSUE_XREF_ENABLE=0 issue_xref_mode)" "off"
eq "unknown mode -> write" "$(GC_MPR_ISSUE_XREF_MODE=bogus issue_xref_mode)" "write"

echo "== issue_xref_scope_ok =="
truthy issue_xref_scope_ok "gastownhall/gascity"
falsy  issue_xref_scope_ok "gastownhall/beads"
falsy  issue_xref_scope_ok ""
( export GC_MPR_ISSUE_XREF_REPOS="a/b, gastownhall/gascity ,c/d"
  truthy issue_xref_scope_ok "gastownhall/gascity"
  truthy issue_xref_scope_ok "a/b" )

echo "== issue_xref_maintainer_phrase =="
eq "default phrase from repo" "$(issue_xref_maintainer_phrase gastownhall/gascity)" "the gascity maintainers"
eq "phrase override" "$(GC_MPR_ISSUE_XREF_MAINTAINER_PHRASE='the crew' issue_xref_maintainer_phrase x/y)" "the crew"

echo "== issue_xref_body_mentions_issue (word boundary) =="
truthy issue_xref_body_mentions_issue "see #1857 for context" 1857
falsy  issue_xref_body_mentions_issue "see #18570 here" 1857
falsy  issue_xref_body_mentions_issue "see #185 here" 1857
falsy  issue_xref_body_mentions_issue "no number here" 1857
truthy issue_xref_body_mentions_issue "fixes #1857." 1857

echo "== marker / block parsers =="
BODY_WITH_BLOCK="$(printf 'Original body text.\nMore.\n\n%s\n---\n🔗 hi:\n- Related to #1857 — addresses that issue.\n- Related to #42 — related.\n\n<sub>x</sub>\n%s\n' "$ISSUE_XREF_MARKER_OPEN" "$ISSUE_XREF_MARKER_CLOSE")"
truthy issue_xref_marker_present "$BODY_WITH_BLOCK"
falsy  issue_xref_marker_present "plain body"
eq "block issues parsed" "$(issue_xref_block_issues "$BODY_WITH_BLOCK" | tr '\n' ',')" "1857,42,"
STRIPPED="$(issue_xref_strip_block "$BODY_WITH_BLOCK")"
contains "$STRIPPED" "Original body text." "strip keeps original"
absent   "$STRIPPED" "$ISSUE_XREF_MARKER_OPEN" "strip removes marker"
absent   "$STRIPPED" "Related to #1857" "strip removes bullets"
eq "strip is idempotent on plain body" "$(issue_xref_strip_block "hello")" "hello"

echo "== issue_xref_timeline_linked_issues =="
TL='[{"event":"cross-referenced","source":{"issue":{"number":1857}}},{"event":"cross-referenced","source":{"issue":{"number":99,"pull_request":{"url":"x"}}}},{"event":"labeled"},{"event":"cross-referenced","source":{"issue":{"number":1250}}}]'
eq "timeline issues (PRs excluded)" "$(issue_xref_timeline_linked_issues "$TL" | tr '\n' ',')" "1250,1857,"
eq "timeline empty" "$(issue_xref_timeline_linked_issues '[]')" ""

echo "== issue_xref_sanitize_line (one-#-mention) =="
eq "second #N -> that issue" "$(issue_xref_sanitize_line 'fixes part of #1857 but not all of #1857' 1857)" "fixes part of that issue but not all of that issue"
eq "other numbers untouched" "$(issue_xref_sanitize_line 'touches #42 not this one' 1857)" "touches #42 not this one"

echo "== issue_xref_render_block =="
CANDS='[{"issue":1857,"public_line":"addresses the UID mismatch (Bug 2 of that issue); Bug 1 is separate"}]'
BLOCK="$(issue_xref_render_block gastownhall/gascity "$CANDS")"
contains "$BLOCK" "$ISSUE_XREF_MARKER_OPEN" "render: open marker"
contains "$BLOCK" "$ISSUE_XREF_MARKER_CLOSE" "render: close marker"
contains "$BLOCK" "the gascity maintainers" "render: byline"
contains "$BLOCK" "- Related to #1857 — addresses the UID mismatch" "render: bullet"
contains "$BLOCK" "not auto-closing" "render: sub line"
# one-#-mention enforced even if model leaked #1857 into the line
LEAK='[{"issue":1857,"public_line":"fixes #1857 partially"}]'
LB="$(issue_xref_render_block gastownhall/gascity "$LEAK")"
eq "render: exactly one #1857 in block" "$(grep -o '#1857' <<<"$LB" | wc -l | tr -d ' ')" "1"
eq "render: empty candidates -> empty" "$(issue_xref_render_block gastownhall/gascity '[]')" ""

echo "== issue_xref_compose_body (idempotent refresh) =="
NEWBODY="$(issue_xref_compose_body "Hello body." "$BLOCK")"
contains "$NEWBODY" "Hello body." "compose: keeps base"
contains "$NEWBODY" "$ISSUE_XREF_MARKER_OPEN" "compose: adds block"
# composing again over the already-composed body must not duplicate the block
NEWBODY2="$(issue_xref_compose_body "$NEWBODY" "$BLOCK")"
eq "compose: idempotent (one open marker)" "$(grep -cF "$ISSUE_XREF_MARKER_OPEN" <<<"$NEWBODY2")" "1"
# empty block strips an existing block
eq "compose: empty block strips" "$(issue_xref_compose_body "$NEWBODY" "" | grep -cF "$ISSUE_XREF_MARKER_OPEN")" "0"

echo "== issue_xref_extract_json =="
eq "fenced json" "$(issue_xref_extract_json $'pre\n```json\n[{"issue":1}]\n```\npost' | jq -c .)" '[{"issue":1}]'
eq "bare json" "$(issue_xref_extract_json '[{"issue":2}]' | jq -c .)" '[{"issue":2}]'
eq "timestamp prefix" "$(issue_xref_extract_json $'[12:34:56] ```json\n{"match":true}\n```' | jq -c .)" '{"match":true}'
eq "garbage -> []" "$(issue_xref_extract_json 'no json here')" '[]'

echo "== issue_xref_outcome (decision table) =="
eq "refuted"        "$(issue_xref_outcome write false high false)" "refuted"
eq "already-linked" "$(issue_xref_outcome write true high true)"   "skipped-already-linked"
eq "low-conf"       "$(issue_xref_outcome write true medium false)" "low-confidence"
eq "shadow-would-write" "$(issue_xref_outcome shadow true high false)" "shadow-would-write"
eq "written"        "$(issue_xref_outcome write true high false)"  "written"
# shadow leaves the non-terminal outcomes identical to write (only the would-write differs)
eq "shadow refuted == write refuted" "$(issue_xref_outcome shadow false high false)" "refuted"
eq "shadow already-linked == write" "$(issue_xref_outcome shadow true high true)" "skipped-already-linked"

# ============================================================================
# INTEGRATION — issue_xref_run with bespoke gh/bd stubs on PATH
# ============================================================================
echo "== integration: issue_xref_run =="
WORK="$(mpr_test_tmpdir)"
BIN="$WORK/bin"; mkdir -p "$BIN"

# --- fake gh: env-driven; logs calls; captures edited body ---
cat > "$BIN/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$FAKE_GH_LOG"
full=" $* "
case "$1 $2" in
  "pr view")   printf '%s' "${FAKE_PR_JSON:-{} }" ;;
  "pr diff")   printf '%s' "${FAKE_PR_DIFF:-}" ;;
  "pr edit")
    for ((i=1;i<=$#;i++)); do
      if [[ "${!i}" == "--body-file" ]]; then j=$((i+1)); cat "${!j}" > "$FAKE_EDIT_BODY"; fi
    done ;;
  "issue list") printf '%s' "${FAKE_ISSUE_LIST:-[]}" ;;
  "issue view") printf '%s' "${FAKE_ISSUE_VIEW:-{} }" ;;
  "api "*) : ;;
  *) if [[ "$full" == *" api "* && "$full" == *timeline* ]]; then printf '%s' "${FAKE_TIMELINE:-[]}"; fi ;;
esac
# generic api timeline (when $1=api)
if [[ "$1" == "api" && "$full" == *timeline* ]]; then printf '%s' "${FAKE_TIMELINE:-[]}"; fi
exit 0
GH
chmod +x "$BIN/gh"

# --- fake bd: logs create; list returns preset (idempotency); export no-op ---
cat > "$BIN/bd" <<'BD'
#!/usr/bin/env bash
echo "bd $*" >> "$FAKE_BD_LOG"
case "$1" in
  list)   printf '%s' "${FAKE_BD_LIST:-[]}" ;;
  create) printf '{"id":"gm-fake-001"}' ;;
  update) : ;;
  export) : ;;
  *) : ;;
esac
exit 0
BD
chmod +x "$BIN/bd"

export PATH="$BIN:$PATH"
export FAKE_GH_LOG="$WORK/gh.log"; : > "$FAKE_GH_LOG"
export FAKE_BD_LOG="$WORK/bd.log"; : > "$FAKE_BD_LOG"
export FAKE_EDIT_BODY="$WORK/edited-body.md"; : > "$FAKE_EDIT_BODY"
export GC_MPR_ISSUE_XREF_PARENT="gm-tkpor"
export FAKE_PR_DIFF="diff --git a/x b/x"
export FAKE_TIMELINE="[]"

run_case() {  # name verdicts_json
  : > "$FAKE_GH_LOG"; : > "$FAKE_BD_LOG"; : > "$FAKE_EDIT_BODY"
  local inj="$WORK/inject.json"; printf '%s' "$2" > "$inj"
  local rec="$WORK/rec.$1"; rm -rf "$rec"; mkdir -p "$rec"
  GC_MPR_ISSUE_XREF_INJECT="$inj" issue_xref_run --repo gastownhall/gascity --pr 3693 \
      --record-dir "$rec" "${@:3}" >/dev/null 2>"$rec/err"
  echo "$rec"
}

# 1) write path: fresh high-conf match -> gh pr edit with block + eval bead
export FAKE_PR_JSON='{"number":3693,"title":"fix uid","body":"## Summary\nNo linked issue.","headRefOid":"abc","files":[]}'
REC="$(run_case write-fresh '[{"issue":1857,"match":true,"class":"fixes-partial","confidence":"high","public_line":"addresses the UID mismatch","reasoning":"r"}]' --mode write)"
contains "$(cat "$FAKE_GH_LOG")" "pr edit" "write: gh pr edit called"
contains "$(cat "$FAKE_EDIT_BODY")" "Related to #1857 — addresses the UID mismatch" "write: block in new body"
contains "$(cat "$FAKE_EDIT_BODY")" "No linked issue." "write: preserves contributor body"
contains "$(cat "$FAKE_BD_LOG")" "create" "write: eval bead created"
contains "$(cat "$FAKE_BD_LOG")" "mpr.xref.outcome" "write: bead carries metadata"
eq "write: summary wrote=true" "$(jq -r '.wrote' "$REC/issue-xref.json")" "true"

# 2) shadow path: high-conf match -> NO edit, but eval bead recorded
REC="$(run_case shadow '[{"issue":1857,"match":true,"class":"related","confidence":"high","public_line":"same area","reasoning":"r"}]' --mode shadow)"
absent   "$(cat "$FAKE_GH_LOG")" "pr edit" "shadow: no gh pr edit"
contains "$(cat "$FAKE_BD_LOG")" "create" "shadow: eval bead still recorded"
eq "shadow: outcome recorded" "$(jq -r '.evaluations[0].outcome' "$REC/issue-xref.json")" "shadow-would-write"
# the eval bead must carry the would-write outcome in metadata so scoring can filter on it
contains "$(cat "$FAKE_BD_LOG")" "shadow-would-write" "shadow: bead title/metadata carries would-write outcome"

# 3) already-linked: PR body mentions #1857 -> skip write
export FAKE_PR_JSON='{"number":3693,"title":"fix","body":"This fixes #1857 already.","headRefOid":"abc","files":[]}'
REC="$(run_case linked '[{"issue":1857,"match":true,"class":"related","confidence":"high","public_line":"x","reasoning":"r"}]' --mode write)"
absent "$(cat "$FAKE_GH_LOG")" "pr edit" "already-linked: no write"
eq "already-linked: outcome" "$(jq -r '.evaluations[0].outcome' "$REC/issue-xref.json")" "skipped-already-linked"

# 4) timeline-linked: issue already cross-refs the PR -> skip write
export FAKE_PR_JSON='{"number":3693,"title":"fix","body":"no mention here","headRefOid":"abc","files":[]}'
export FAKE_TIMELINE='[{"event":"cross-referenced","source":{"issue":{"number":1857}}}]'
REC="$(run_case tl '[{"issue":1857,"match":true,"class":"related","confidence":"high","public_line":"x","reasoning":"r"}]' --mode write)"
absent "$(cat "$FAKE_GH_LOG")" "pr edit" "timeline-linked: no write"
eq "timeline-linked: outcome" "$(jq -r '.evaluations[0].outcome' "$REC/issue-xref.json")" "skipped-already-linked"
export FAKE_TIMELINE="[]"

# 5) refuted: deep-confirm match=false -> no write, bead outcome refuted
REC="$(run_case refuted '[{"issue":1249,"match":false,"class":"related","confidence":"low","public_line":"","reasoning":"different root cause"}]' --mode write)"
absent "$(cat "$FAKE_GH_LOG")" "pr edit" "refuted: no write"
eq "refuted: outcome" "$(jq -r '.evaluations[0].outcome' "$REC/issue-xref.json")" "refuted"

# 6) scope gate: out-of-scope repo -> no-op (no gh/bd at all)
: > "$FAKE_GH_LOG"; : > "$FAKE_BD_LOG"
inj="$WORK/inj6.json"; echo '[{"issue":1,"match":true,"confidence":"high","public_line":"x"}]' > "$inj"
GC_MPR_ISSUE_XREF_INJECT="$inj" issue_xref_run --repo gastownhall/beads --pr 1 --record-dir "$WORK/rec6" >/dev/null 2>&1 || true
eq "scope gate: no gh calls" "$(wc -l < "$FAKE_GH_LOG" | tr -d ' ')" "0"

# 7) eval-bead idempotency: an existing (repo,pr,issue) bead -> no second create
export FAKE_PR_JSON='{"number":3693,"title":"fix","body":"x","headRefOid":"abc","files":[]}'
export FAKE_BD_LIST='[{"id":"gm-existing","metadata":{"mpr.xref.repo":"gastownhall/gascity","mpr.xref.pr":"3693","mpr.xref.issue":"1857"}}]'
REC="$(run_case idem '[{"issue":1857,"match":true,"class":"related","confidence":"high","public_line":"x","reasoning":"r"}]' --mode shadow)"
absent "$(cat "$FAKE_BD_LOG")" "create" "bead idempotency: no duplicate create"
unset FAKE_BD_LIST

# 8) live two-stage path via MODEL_CMD stub (match -> deep-confirm)
echo "== integration: two-stage matcher (stubbed model) =="
cat > "$BIN/model" <<'MODEL'
#!/usr/bin/env bash
in="$(cat)"
if grep -q "MANDATORY deep-confirmation" <<<"$in"; then
  printf '```json\n{"match":true,"class":"fixes-partial","confidence":"high","public_line":"addresses the UID mismatch","reasoning":"diff maps to bug 2"}\n```\n'
else
  printf '```json\n[{"issue":1857,"provisional_class":"fixes-partial","provisional_confidence":"high","why":"uid"}]\n```\n'
fi
MODEL
chmod +x "$BIN/model"
: > "$FAKE_GH_LOG"; : > "$FAKE_BD_LOG"; : > "$FAKE_EDIT_BODY"
export FAKE_PR_JSON='{"number":3693,"title":"fix uid","body":"no linked issue","headRefOid":"abc","files":[]}'
export FAKE_ISSUE_LIST='[{"number":1857,"title":"uid mismatch","labels":[]}]'
export FAKE_ISSUE_VIEW='{"number":1857,"title":"uid mismatch","body":"runner runs as wrong uid","labels":[],"state":"OPEN"}'
rec="$WORK/rec8"; mkdir -p "$rec"
GC_MPR_ISSUE_XREF_MODEL_CMD="$BIN/model" issue_xref_run --repo gastownhall/gascity --pr 3693 \
    --record-dir "$rec" --mode write >/dev/null 2>"$rec/err"
contains "$(cat "$FAKE_EDIT_BODY")" "Related to #1857 — addresses the UID mismatch" "two-stage: wrote confirmed match"
eq "two-stage: one verdict" "$(jq 'length' "$rec/verdicts.json")" "1"
eq "two-stage: outcome written" "$(jq -r '.evaluations[0].outcome' "$rec/issue-xref.json")" "written"

# 9) promotion: a prior shadow-would-write bead + a later live write (mode=write)
#    -> the existing bead is upgraded in place to written, not duplicated.
echo "== integration: shadow-would-write -> written promotion =="
export FAKE_PR_JSON='{"number":3693,"title":"fix uid","body":"## Summary\nNo linked issue.","headRefOid":"abc","files":[]}'
export FAKE_TIMELINE="[]"
export FAKE_BD_LIST='[{"id":"gm-shadow-pre","metadata":{"mpr.xref.repo":"gastownhall/gascity","mpr.xref.pr":"3693","mpr.xref.issue":"1857","mpr.xref.outcome":"shadow-would-write"}}]'
REC="$(run_case promote '[{"issue":1857,"match":true,"class":"related","confidence":"high","public_line":"addresses the UID mismatch","reasoning":"r"}]' --mode write)"
contains "$(cat "$FAKE_GH_LOG")" "pr edit" "promote: live write posted the block"
contains "$(cat "$FAKE_BD_LOG")" "update gm-shadow-pre" "promote: existing bead updated in place"
contains "$(cat "$FAKE_BD_LOG")" "mpr.xref.outcome=written" "promote: outcome flipped to written"
absent   "$(cat "$FAKE_BD_LOG")" "create" "promote: no duplicate create"

# 10) no spurious flip: a re-run STILL in shadow over an existing shadow-would-write
#     bead must NOT update (only a real live write promotes) and must NOT duplicate.
REC="$(run_case noflip '[{"issue":1857,"match":true,"class":"related","confidence":"high","public_line":"x","reasoning":"r"}]' --mode shadow)"
absent "$(cat "$FAKE_BD_LOG")" "update" "no-flip: shadow re-run leaves the bead untouched"
absent "$(cat "$FAKE_BD_LOG")" "create" "no-flip: shadow re-run does not duplicate"
unset FAKE_BD_LIST

echo
echo "issue-xref: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
