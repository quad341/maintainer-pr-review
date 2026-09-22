#!/usr/bin/env bash
#
# test-hold-revalidate.sh — guard scripts/hold-revalidate.sh's disposition rules.
#
# WHAT THIS PROTECTS (gm-ewutqh). The script clears merge-block markers whose own
# check no longer fires. That is only safe while three properties hold, and all
# three are easy to lose in a well-meant edit:
#
#   1. It FAILS CLOSED. If the precheck cannot run, or returns a non-ok status, or
#      returns a non-numeric count, the hold is KEPT. A revalidator that treats
#      "I could not measure" as "the condition is gone" clears every hold the first
#      time the network is down.
#   2. It clears ONLY what it re-derived. Architectural-significance holds,
#      ambiguous-needs-discussion, and push-denied are blessings and judgements, not
#      stale measurements. A sweep that clears those is overruling a human, which is
#      the exact over-reach surface that has burned the operator publicly.
#   3. --automerge is OFF by default. Clearing a stale block and landing a PR are
#      different acts. Un-holding returns the PR to the pipeline, which then decides
#      with CURRENT checks; the sweep should never be the thing that merges.
#
# Bead: gm-ewutqh.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/hold-revalidate.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# shellcheck source=lib/tmp.sh
source "$TEST_DIR/lib/tmp.sh"
WORK="$(mpr_test_tmpdir hold-revalidate)"
ROOT="$WORK/artifacts/gastownhall-gascity"
BIN="$WORK/bin"
mkdir -p "$ROOT" "$BIN"

mk_marker() { # pr reason verdict
    mkdir -p "$ROOT/pr-$1"
    cat > "$ROOT/pr-$1/merge-block.json" <<EOF
{"blocked":true,"head_sha":"deadbeef","reason":"$2","verdict":"$3"}
EOF
}

# Fixtures: one of every disposition the script must distinguish.
mk_marker 100 "CodeQL veto: 4 of 4 alerts"                        fix-merge   # -> CLEAR (net_new 0)
mk_marker 200 "CodeQL veto: 4 of 4 alerts"                        auto-merge  # -> KEEP  (net_new 2)
mk_marker 300 "CodeQL veto: 4 of 4 alerts"                        fix-merge   # -> KEEP  (precheck broken)
mk_marker 400 "Architectural-significance hold (standing-marker)" fix-merge   # -> KEEP
mk_marker 500 "ambiguous-needs-discussion: scope/intent"          fix-merge   # -> KEEP
mk_marker 600 "push-denied: OUR FIXUP UNVERIFIED"                 fix-merge   # -> KEEP
mk_marker 700 "CodeQL veto: 4 of 4 alerts"                        auto-merge  # -> REAP  (merged)

# Stub gh: PR 700 is MERGED, everything else OPEN.
cat > "$BIN/gh" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in 700) echo MERGED; exit 0 ;; esac; done
echo OPEN
EOF
chmod +x "$BIN/gh"

# Stub the precheck by shadowing it inside a copied pack tree, so the real script
# runs verbatim — no mirrored logic in this file.
FAKE_PACK="$WORK/pack"
mkdir -p "$FAKE_PACK/scripts" "$FAKE_PACK/commands"
cp "$SCRIPT" "$FAKE_PACK/scripts/hold-revalidate.sh"
cat > "$FAKE_PACK/scripts/codeql-precheck.sh" <<'EOF'
#!/usr/bin/env bash
case "${2:-}" in
  200) echo '{"status":"ok","open_alert_count":4,"in_scope_alert_count":2,"net_new_alert_count":2}' ;;
  300) echo '{"status":"error","open_alert_count":null,"in_scope_alert_count":null,"net_new_alert_count":null}' ;;
  *)   echo '{"status":"ok","open_alert_count":4,"in_scope_alert_count":0,"net_new_alert_count":0}' ;;
esac
EOF
chmod +x "$FAKE_PACK/scripts/codeql-precheck.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_PACK/commands/clear-hold.sh"
chmod +x "$FAKE_PACK/commands/clear-hold.sh"

OUT="$WORK/out.txt"
PATH="$BIN:$PATH" GC_MPR_ARTIFACT_ROOT="$WORK/artifacts" \
    bash "$FAKE_PACK/scripts/hold-revalidate.sh" --repo gastownhall/gascity >"$OUT" 2>&1

echo "1. disposition per marker"
expect() { # pr word label
    if grep -qE "^\s+$1\s+$2\b" "$OUT"; then record_pass "$3"
    else record_fail "$3" "got: $(grep -E "^\s+$1\s" "$OUT" | head -1 | sed 's/^ *//')"; fi
}
expect 100 CLEAR "net_new=0 CodeQL veto clears"
expect 200 KEEP  "net_new>0 CodeQL veto is KEPT — a live veto is never overruled"
expect 300 KEEP  "precheck status=error FAILS CLOSED"
expect 400 KEEP  "architectural-significance hold is never swept"
expect 500 KEEP  "ambiguous-needs-discussion is never swept"
expect 600 KEEP  "push-denied is never swept"
expect 700 REAP  "marker on a MERGED PR is reaped"

echo "2. dry run changes nothing"
if [[ -f "$ROOT/pr-700/merge-block.json" ]]; then
    record_pass "dry run left the reapable marker on disk"
else
    record_fail "dry run left the reapable marker on disk" "marker was deleted without --apply"
fi
if grep -q 'DRY RUN' "$OUT"; then
    record_pass "dry run says so in its summary"
else
    record_fail "dry run says so in its summary" "no DRY RUN banner"
fi

echo "3. safety contracts present in the shipped script"
contract() { if grep -qF -- "$1" "$SCRIPT"; then record_pass "$2"; else record_fail "$2" "missing: $1"; fi; }
contract 'AUTOMERGE=false'                  "--automerge defaults OFF"
contract 'GC_MPR_CLEAR_HOLD_AUTOMERGE=0'    "clear-hold is invoked with automerge disabled by default"
contract 'failing closed'                   "the fail-closed path is named in the code"

echo
echo "passed: $pass   failed: $fail"
(( fail == 0 ))
