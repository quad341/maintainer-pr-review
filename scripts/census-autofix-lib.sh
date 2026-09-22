#!/usr/bin/env bash
# census-autofix-lib.sh — mechanical repair for gascity's resource-census
# growth ratchet firing on a legitimate fix-executor commit (gm-y56ajm).
#
# THE GAP THIS CLOSES
# --------------------
# internal/testpolicy/resourcecensus checks a per-scope/resource call/file
# count baseline in TWO places that must agree byte-for-byte — census.go's
# bootstrapPolicy literal and test/test-resources.toml — plus a generated
# TESTING.md ledger table that must match both. A fix-executor commit that
# legitimately adds one more occurrence of a tracked resource (e.g. one more
# test file calling os.Getwd()) makes
# TestRepositoryLedgerMatchesCensusAndDocumentation fail with a message that
# already fully specifies the repair (old baseline, new actual count) — but
# fx_gate_check (commands/run-pr.sh) previously treated this exactly like any
# other local gate failure and escalated a one-line, mechanical edit to a
# human hold. See census-autofix.py's module docstring for the full
# detection/matching contract and its deliberate refuse-rather-than-guess
# boundaries; this file is thin plumbing around it.
#
# Exposes _fx_census_autofix(gate_dir), called from fx_gate_check at the
# point a (baseline-narrowed) local gate check is still red. Contract:
#   - Returns 1 and touches NONE of census.go/test-resources.toml/TESTING.md
#     on any ineligibility, ambiguity, or failure at any step.
#   - Returns 0 only once all three files are patched IN THE WORKING TREE
#     (uncommitted) and mutually consistent; prints their paths to stdout
#     (one per line) so the caller can revert them later if a post-fix gate
#     re-run still doesn't pass.
# Every non-zero-returning branch past the point python is invoked reverts
# defensively (git checkout -- on all three paths) rather than reasoning
# precisely about exactly which of the two files a given failure did or
# didn't reach — a checkout of an untouched, clean file is a free no-op.
#
# Kill switch: GC_MPR_CENSUS_AUTOFIX=0 restores the old behavior (always
# decline; the ratchet falls straight through to the existing human-hold
# escalation path), mirroring this pack's other autonomous-behavior knobs
# (GC_MPR_FIX_GATE_PREFLIGHT, GC_MPR_HOLD_BLOCKS_MERGE, ...).
#
# Also sourced directly by tests/test-census-autofix.sh.

_fx_census_autofix() {
    local gate_dir="$1"
    if [[ "${GC_MPR_CENSUS_AUTOFIX:-1}" == "0" ]]; then
        return 1
    fi

    local summary_json="$gate_dir/gate-summary.json"
    local results_json="$gate_dir/gate-results.json"
    [[ -f "$summary_json" && -f "$results_json" ]] || return 1

    # Only fire on the exact narrow case this exists for: after baseline
    # narrowing, exactly one gate is genuinely red. A mixed failure (this
    # ratchet plus something else actually broken by the fixup) is not safe
    # to auto-repair — decline and let the normal path handle all of it.
    local fail_count
    fail_count="$(jq -r '.fail_set // [] | length' "$summary_json" 2>/dev/null)"
    [[ "$fail_count" == "1" ]] || return 1

    local gate_name
    gate_name="$(jq -r '.fail_set[0]' "$summary_json" 2>/dev/null)"
    [[ -n "$gate_name" && "$gate_name" != "null" ]] || return 1

    # gate-summary.json's fail_set only carries names — resolve the FULL
    # (non-truncated) log via gate-results.json rather than fail-set.txt,
    # whose tail-60 excerpt can cut off a census message buried under other
    # test output.
    local log_path
    log_path="$(jq -r --arg n "$gate_name" \
        '.[] | select(.name == $n) | .log // ""' "$results_json" 2>/dev/null)"
    [[ -n "$log_path" && -f "$log_path" ]] || return 1

    # Only meaningful in a gascity-shaped checkout. cwd is the repo root at
    # this point in fx_gate_check (run_gates_locally is always called with
    # "." as repo_dir).
    local census_go="internal/testpolicy/resourcecensus/census.go"
    local toml="test/test-resources.toml"
    local testing_md="TESTING.md"
    [[ -f "$census_go" && -f "$toml" && -f "$testing_md" ]] || return 1

    local pack_dir
    pack_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

    local result rc
    result="$(python3 "$pack_dir/scripts/census-autofix.py" apply \
        --log "$log_path" --census-go "$census_go" --toml "$toml" \
        2>"$gate_dir/census-autofix.stderr")"
    rc=$?
    if (( rc != 0 )); then
        local reason=""
        [[ -n "$result" ]] && reason="$(jq -r '.reason // empty' <<<"$result" 2>/dev/null)"
        [[ -n "$reason" ]] || reason="rc=$rc (see $gate_dir/census-autofix.stderr)"
        _gate_log "census-autofix: declined — $reason"
        # census-autofix.py aims to fail closed, but a two-file write can't
        # be made atomic from here either way — revert defensively rather
        # than trust a nonzero exit to mean "wrote nothing".
        git checkout -- "$census_go" "$toml" "$testing_md" 2>/dev/null
        return 1
    fi

    # Regenerate TESTING.md's checked ledger block to match the just-bumped
    # TOML — census_test.go's own -update flag is the only supported way to
    # produce this file (its failure message names this exact invocation).
    # A failure here means census.go/toml are bumped but TESTING.md isn't;
    # revert all three rather than leave them mutually inconsistent.
    if ! go test ./internal/testpolicy/resourcecensus \
        -run '^TestRepositoryLedgerMatchesCensusAndDocumentation$' -update \
        >"$gate_dir/census-autofix-update.log" 2>&1
    then
        _gate_log "census-autofix: TESTING.md regeneration (-update) failed — reverting census.go/test-resources.toml/TESTING.md; see $gate_dir/census-autofix-update.log"
        git checkout -- "$census_go" "$toml" "$testing_md" 2>/dev/null
        return 1
    fi

    _gate_log "census-autofix: applied — $(jq -c '.applied // []' <<<"$result" 2>/dev/null)"
    printf '%s\n' "$census_go" "$toml" "$testing_md"
    return 0
}
