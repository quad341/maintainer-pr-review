#!/usr/bin/env bash
#
# test-stale-cr-failclosed.sh — the FAIL-CLOSED 3-way stale-CR gate (gm-cc3js,
# operator 2026-06-08). When an approve-class verdict carries a stale human
# CHANGES_REQUESTED, stale-cr-reconcile.sh emits a gate_outcome that run-pr.sh
# acts on:
#   proceed — every stale CR verified addressed.
#   drop    — a CR unresolved AND mpr never engaged this PR (the human reviewer owns it).
#   hold    — a CR unresolved AND mpr already part of the review.
#
# (1) Exercise the real reconcile script's gate_outcome with a stub verify + a
#     fake gh (no network). (2) Contract-grep run-pr.sh for the fail-closed wiring.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RECON="$PACK_DIR/scripts/stale-cr-reconcile.sh"
RUNPR="$PACK_DIR/commands/run-pr.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
ok(){ echo "  ok   $1"; pass=$((pass + 1)); }
no(){ echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
eq(){ [[ "$3" == "$2" ]] && ok "$1" || no "$1" "expected '$2' got '$3'"; }
has(){ grep -qF -- "$2" "$1" && ok "$3" || no "$3" "run-pr.sh missing: $2"; }

# fake gh — no network. user -> a login; every api call -> [].
gh(){ case "$*" in *"api user"*) echo "testbot";; *) echo "[]";; esac; }
export -f gh
# fake gc — the reconcile mails mayor on an "addressed" verdict; no-op it so this
# test never sends real mail.
gc(){ :; }
export -f gc

WORK="$(mpr_test_tmpdir)"

setup_run(){  # $1=runs-timestamp ; echoes the run-dir
    # Separate `local` statements: `local a=$1 b=...$a...` expands every RHS
    # before any assignment, so $a is unbound under `set -u`.
    local ts="$1"
    local rd="$WORK/gastownhall-gascity/pr-1/runs/$ts"
    mkdir -p "$rd"
    cat > "$rd/review-decision.json" <<'J'
{"category":"auto-merge","repo":"gastownhall/gascity","pr_number":1,"out_of_diff":{"stale_reviews":[{"author":"devondocs","commit":"abc123"}]}}
J
    cat > "$rd/metadata.json" <<'J'
{"headRefOid":"def456","title":"t","url":"https://github.com/gastownhall/gascity/pull/1"}
J
    echo "$rd"
}
outcome_of(){  # $1=run-dir $2=addressed-verdict
    GC_MPR_STALE_CR_VERIFY_CMD="printf '## Addressed\n$2\n'" bash "$RECON" "$1" >/dev/null 2>&1
    jq -r '.gate_outcome // "MISSING"' "$1/stale-cr-reconcile.json" 2>/dev/null
}

# --- contract: run-pr.sh wires the gate, fail-closed ---
has "$RUNPR" '.gate_outcome // "hold"'        contract_failclosed_default
has "$RUNPR" 'status:"deferred-to-reviewer"'  contract_drop_records_terminal
has "$RUNPR" 'gm-cc3js fail-closed'           contract_gate_reason

# --- behavior: the 3-way, exercised through the real reconcile script ---
RD="$(setup_run 20260608T000000Z)"
eq proceed_all_addressed       proceed "$(outcome_of "$RD" yes)"        # A
eq drop_uncertain_uninvolved   drop    "$(outcome_of "$RD" uncertain)"  # B (no prior run)
eq drop_not_addressed          drop    "$(outcome_of "$RD" no)"         # B ("no" is also unresolved)
# mpr has now engaged this PR (a prior run-dir exists) -> uncertain must HOLD
mkdir -p "$WORK/gastownhall-gascity/pr-1/runs/20260607T000000Z"
eq hold_uncertain_involved     hold    "$(outcome_of "$RD" uncertain)"  # C

echo
echo "stale-cr-failclosed tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
