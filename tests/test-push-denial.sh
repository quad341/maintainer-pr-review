#!/usr/bin/env bash
#
# test-push-denial.sh — gm-9m53s: a PERMANENT push denial must not be reported as
# a transient failure that invites a retry.
#
# The bug: run-pr.sh declared every fix-executor `push_failed` "transient
# network/publish" and held with "publish-retry ... Held for a maintainer-side
# merge retry". On gastownhall/gascity#4695 and #3961 the real error was
#
#     remote: Permission to Larkspur_Collective/gascity.git denied to quad341.
#     fatal: ... The requested URL returned error: 403
#
# reproduced identically on a deliberate re-run, so no retry can succeed. Each
# futile retry re-ran the full ensemble before failing at the same push.
#
# Layers:
#   1. CLASSIFY — the real stderr shapes, including the tail-scoping guard that
#      keeps an unrelated earlier 403 from poisoning a genuinely transient push.
#   2. PREFLIGHT — org-owned fork detection, and the same-repo case that must NOT
#      be refused just because our own org owns it (#4680's configuration).
#   3. TEXT — the permanent hold must not say "publish-retry" or promise a retry;
#      the contributor note must not promise one either. Transient text preserved.
#   4. CONTRACT — run-pr.sh sources the lib, uses it in both the preflight and the
#      failure path, and no longer hardcodes the unconditional transient verdict.
#
# The lib is sourced directly; `gh` is stubbed. No orchestrator run, no network.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/push-denial-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

# shellcheck source=../scripts/push-denial-lib.sh
. "$LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_true(){ local n="$1"; shift; if "$@"; then record_pass "$n"; else record_fail "$n" "command failed: $*"; fi; }
assert_false(){ local n="$1"; shift; if "$@"; then record_fail "$n" "expected non-zero: $*"; else record_pass "$n"; fi; }

ROOT="$(mpr_test_tmpdir)"
ERR="$ROOT/fix-executor.stderr.txt"

# ── 1. CLASSIFY ───────────────────────────────────────────────────────────────

# 1a. THE #4695 / #3961 CASE, verbatim from the run dir.
cat > "$ERR" <<'EOF'
Enumerating objects: 7, done.
Writing objects: 100% (4/4), 412 bytes | 412.00 KiB/s, done.
remote: Permission to Larkspur_Collective/gascity.git denied to quad341.
fatal: unable to access 'https://github.com/Larkspur_Collective/gascity.git/': The requested URL returned error: 403
EOF
assert_eq "class_403_denied" "$(mpr_push_failure_class "$ERR")" "permanent_denial"

# 1b. Protected branch gets its own class — the remedy is a rule change, not
#     credentials, so it must not be lumped in with a permission denial.
cat > "$ERR" <<'EOF'
remote: error: GH006: Protected branch update failed for refs/heads/main.
remote: error: Required status check "ci" is expected.
EOF
assert_eq "class_protected" "$(mpr_push_failure_class "$ERR")" "protected_branch"

# 1c. A refused lease means the contributor pushed since our checkout. A fresh run
#     CAN succeed, so this must stay retryable — sweeping it into permanent_denial
#     would strand a PR that only needed a re-checkout.
cat > "$ERR" <<'EOF'
 ! [rejected]        HEAD -> feature (stale info)
error: failed to push some refs to 'https://github.com/someone/gascity.git'
EOF
assert_eq "class_stale_lease" "$(mpr_push_failure_class "$ERR")" "stale_lease"

# 1d. Genuine network trouble stays transient (the case the old code was written for).
cat > "$ERR" <<'EOF'
fatal: unable to access 'https://github.com/x/y.git/': Could not resolve host: github.com
EOF
assert_eq "class_network" "$(mpr_push_failure_class "$ERR")" "transient"

cat > "$ERR" <<'EOF'
error: RPC failed; curl 56 GnuTLS recv error (-54): Error in the pull function.
fatal: the remote end hung up unexpectedly
EOF
assert_eq "class_rpc" "$(mpr_push_failure_class "$ERR")" "transient"

# 1e. No evidence -> transient. Absent a permanent signature we keep the old,
#     retry-friendly behavior rather than inventing a denial.
: > "$ERR"
assert_eq "class_empty_stderr"   "$(mpr_push_failure_class "$ERR")" "transient"
assert_eq "class_missing_file"   "$(mpr_push_failure_class "$ROOT/nope.txt")" "transient"
assert_eq "class_no_arg"         "$(mpr_push_failure_class)" "transient"

# 1f. TAIL SCOPING — the anti-false-positive guard. The executor appends clone,
#     checkout, commit and push to ONE stderr file. An unrelated 403 from an early
#     fetch must not turn a genuinely transient push failure into a permanent
#     denial, which would strand a PR that a retry would have fixed.
{
    echo "remote: Permission to Somewhere/other.git denied to quad341."
    echo "fatal: ... The requested URL returned error: 403"
    for i in $(seq 1 60); do echo "remote: Counting objects: $i"; done
    echo "fatal: unable to access 'https://github.com/x/y.git/': Could not resolve host: github.com"
} > "$ERR"
assert_eq "class_tail_scoped" "$(mpr_push_failure_class "$ERR")" "transient"
# ...and the same file classified over its FULL length would have said permanent,
# which is exactly what the tail bound prevents. (Anti-vacuity for the case above.)
assert_eq "class_full_scan_would_differ" \
    "$(MPR_PUSH_STDERR_TAIL=1000 mpr_push_failure_class "$ERR")" "permanent_denial"

# 1g. is_permanent partitions the classes the way the callers rely on.
assert_true  "perm_denial_is_permanent"   mpr_push_failure_is_permanent permanent_denial
assert_true  "perm_protected_is_permanent" mpr_push_failure_is_permanent protected_branch
assert_false "perm_stale_not_permanent"   mpr_push_failure_is_permanent stale_lease
assert_false "perm_transient_not_permanent" mpr_push_failure_is_permanent transient
assert_false "perm_empty_not_permanent"   mpr_push_failure_is_permanent ""

# ── 2. PREFLIGHT ──────────────────────────────────────────────────────────────

BIN="$ROOT/bin"; mkdir -p "$BIN"
VIEW_JSON="$ROOT/view.json"      # what `gh pr view --json ...` returns ('' = fail)
OWNER_TYPE="$ROOT/owner-type"    # what `gh api users/X --jq .type` returns ('' = fail)
cat > "$BIN/gh" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pr view"*isCrossRepository*)
      v="\$(cat "$VIEW_JSON" 2>/dev/null || echo '')"
      if [[ -z "\$v" ]]; then exit 1; fi
      echo "\$v"; exit 0 ;;
  *"api users/"*)
      t="\$(cat "$OWNER_TYPE" 2>/dev/null || echo '')"
      if [[ -z "\$t" ]]; then exit 1; fi
      echo "\$t"; exit 0 ;;
esac
exit 0
EOF
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"

setup_pr() {  # <view-json> <owner-type>
    printf '%s' "$1" > "$VIEW_JSON"
    printf '%s' "$2" > "$OWNER_TYPE"
}

# 2a. THE #4695 CASE: cross-repo fork owned by an Organization.
setup_pr '{"isCrossRepository":true,"headRepositoryOwner":{"login":"Larkspur_Collective"}}' 'Organization'
assert_eq "preflight_org_fork" \
    "$(mpr_maintainer_push_available gastownhall/gascity 4695)" "unavailable_org_fork"

# 2b. THE #4680 GUARD: the PR head is a branch in the UPSTREAM repo, so
#     headRepositoryOwner is our own org — but we fully own that branch and the
#     push works. Refusing here would break every internal PR.
setup_pr '{"isCrossRepository":false,"headRepositoryOwner":{"login":"gastownhall"}}' 'Organization'
assert_eq "preflight_same_repo_available" \
    "$(mpr_maintainer_push_available gastownhall/gascity 4680)" "available"

# 2c. The ordinary case: a personal fork.
setup_pr '{"isCrossRepository":true,"headRepositoryOwner":{"login":"kitefern"}}' 'User'
assert_eq "preflight_personal_fork" \
    "$(mpr_maintainer_push_available gastownhall/gascity 1234)" "available"

# 2d. A failed lookup must resolve to `unknown` so the caller PROCEEDS. Blocking a
#     legitimate fix-merge on a flaky API call would be a worse bug than the one
#     being fixed.
setup_pr '' 'User'
assert_eq "preflight_view_fails_unknown" \
    "$(mpr_maintainer_push_available gastownhall/gascity 1234)" "unknown"
setup_pr '{"isCrossRepository":true,"headRepositoryOwner":{"login":"kitefern"}}' ''
assert_eq "preflight_owner_lookup_fails_unknown" \
    "$(mpr_maintainer_push_available gastownhall/gascity 1234)" "unknown"
setup_pr '{"isCrossRepository":true,"headRepositoryOwner":{}}' 'User'
assert_eq "preflight_no_owner_unknown" \
    "$(mpr_maintainer_push_available gastownhall/gascity 1234)" "unknown"
assert_eq "preflight_no_args_unknown" "$(mpr_maintainer_push_available)" "unknown"

# ── 3. TEXT — what the human actually reads ───────────────────────────────────

perm_hold="$(mpr_push_denial_hold_reason permanent_denial 2e412adb467a1111)"
# The prefix IS the instruction. "publish-retry:" is what tells a maintainer to
# retry, and the retry is the futile full-ensemble burn.
assert_false "hold_perm_not_publish_retry" grep -q '^publish-retry' <<<"$perm_hold"
assert_true  "hold_perm_says_permanent"    grep -q 'PERMANENT' <<<"$perm_hold"
assert_true  "hold_perm_forbids_retry"     grep -q 'DO NOT retry' <<<"$perm_hold"
assert_true  "hold_perm_names_org_cause"   grep -qi 'organization-owned forks' <<<"$perm_hold"
assert_true  "hold_perm_names_commit"      grep -q '2e412adb467a' <<<"$perm_hold"

prot_hold="$(mpr_push_denial_hold_reason protected_branch abc123def456)"
assert_false "hold_protected_not_publish_retry" grep -q '^publish-retry' <<<"$prot_hold"
assert_true  "hold_protected_says_protected"    grep -qi 'PROTECTED' <<<"$prot_hold"

# Transient behavior is PRESERVED — this fix must not make a real network blip
# stop being retryable.
tr_hold="$(mpr_push_denial_hold_reason transient abc123def456)"
assert_true "hold_transient_still_publish_retry" grep -q '^publish-retry' <<<"$tr_hold"
assert_true "hold_transient_still_says_transient" grep -q 'transient network/publish' <<<"$tr_hold"
stale_hold="$(mpr_push_denial_hold_reason stale_lease abc123def456)"
assert_true "hold_stale_is_retryable"      grep -q '^publish-retry' <<<"$stale_hold"

# ── 3b. OWNERSHIP-AWARE TEXT (gm-h5kb9g) ──────────────────────────────────────
#
# gastownhall/gascity#4933: mpr pushed its OWN same-repo branch and got denied,
# but the hold text called it "a contributor's PR" and offered a cherry-pick
# route ("ask the contributor first") — there is no contributor here, it is
# our own fixup. IS_OWN (8th positional arg) swaps in ownership-neutral text.
# Every case above (args 1-7 or fewer) must keep reproducing that exact text —
# IS_OWN defaults to "false" and is opt-in, never a silent behavior change.

own_perm_hold="$(mpr_push_denial_hold_reason permanent_denial 2e412adb467a1111 "" "" "" "" "" true)"
assert_true  "own_perm_says_permanent"        grep -q 'PERMANENT' <<<"$own_perm_hold"
assert_true  "own_perm_forbids_retry"         grep -q 'DO NOT retry' <<<"$own_perm_hold"
assert_true  "own_perm_names_own_pr"          grep -qi 'our own' <<<"$own_perm_hold"
# The cherry-pick route only makes sense with a separate contributor to ask —
# must not be offered when the PR is ours.
assert_false "own_perm_no_cherry_pick_offer"  grep -qi 'cherry-pick' <<<"$own_perm_hold"

own_prot_hold="$(mpr_push_denial_hold_reason protected_branch abc123def456 "" "" "" "" "" true)"
assert_true  "own_protected_says_protected"      grep -qi 'PROTECTED' <<<"$own_prot_hold"
assert_true  "own_protected_names_own_pr"        grep -qi 'our own PR' <<<"$own_prot_hold"
assert_false "own_protected_no_cherry_pick_offer" grep -qi 'cherry-pick' <<<"$own_prot_hold"

own_stale_hold="$(mpr_push_denial_hold_reason stale_lease abc123def456 "" "" "" "" "" true)"
assert_true  "own_stale_is_retryable"           grep -q '^publish-retry' <<<"$own_stale_hold"
assert_false "own_stale_not_contributor_pushed" grep -qi 'the contributor pushed' <<<"$own_stale_hold"
assert_true  "own_stale_names_another_push"     grep -qi 'another push landed' <<<"$own_stale_hold"

# IS_OWN explicitly "false" must byte-for-byte match the args-omitted default
# above — confirms the new arg is additive, not a hidden change of default.
explicit_false_perm_hold="$(mpr_push_denial_hold_reason permanent_denial 2e412adb467a1111 "" "" "" "" "" false)"
assert_eq "own_false_matches_default_omitted" "$perm_hold" "$explicit_false_perm_hold"

pre_reason="$(mpr_push_denial_preflight_reason Larkspur_Collective)"
assert_true "preflight_reason_names_owner"  grep -q "Larkspur_Collective" <<<"$pre_reason"
assert_true "preflight_reason_says_skipped" grep -qi 'Skipped the fix executor' <<<"$pre_reason"

# The contributor must not be promised something that will not happen.
perm_note="$(mpr_push_denial_contributor_note permanent_denial)"
assert_false "note_perm_no_retry_promise" grep -q "retry the merge shortly" <<<"$perm_note"
assert_true  "note_perm_absolves"         grep -qi 'Nothing is wrong with your change' <<<"$perm_note"
tr_note="$(mpr_push_denial_contributor_note transient)"
assert_true  "note_transient_preserved"   grep -q "retry the merge shortly" <<<"$tr_note"

# ── 4. CONTRACT — wiring ──────────────────────────────────────────────────────

assert_true "runpr_sources_lib"       grep -q 'push-denial-lib.sh' "$RUN_PR"
assert_true "runpr_classifies"        grep -q 'mpr_push_failure_class' "$RUN_PR"
assert_true "runpr_uses_is_permanent" grep -q 'mpr_push_failure_is_permanent' "$RUN_PR"
assert_true "runpr_uses_hold_reason"  grep -q 'mpr_push_denial_hold_reason' "$RUN_PR"
assert_true "runpr_preflights"        grep -q 'mpr_maintainer_push_available' "$RUN_PR"
assert_true "runpr_preflight_knob"    grep -q 'GC_MPR_PUSH_PREFLIGHT' "$RUN_PR"
# gm-h5kb9g: a push denial on OUR OWN PR must not read as a contributor event —
# run-pr.sh has to compute is_our_own_pr and thread it into the hold reason.
assert_true "runpr_checks_is_own_pr" grep -q 'is_our_own_pr' "$RUN_PR"
assert_true "runpr_passes_is_own_to_hold_reason" \
    grep -q 'mpr_push_denial_hold_reason "\$_pf_class" "\$_pf_commit" "\$_pf_bundle" "\$_pf_held" "\$REPO_FULL" "\$PR_NUMBER" "\$CATEGORY" "\$_pf_is_own"' "$RUN_PR"
# The unconditional verdict must be GONE from the orchestrator, not merely joined
# by a classifier — that hardcoded string is the bug.
assert_false "runpr_no_hardcoded_transient_hold" \
    grep -q 'escalate_to_human_hold "publish-retry: fix-merge applied' "$RUN_PR"
# The preflight must run BEFORE the executor, and cover the gate-state loop too.
pf_line="$(grep -n 'mpr_maintainer_push_available' "$RUN_PR" | head -1 | cut -d: -f1)"
gsl_line="$(grep -n 'GC_MPR_GATE_STATE_LOOP:-0' "$RUN_PR" | head -1 | cut -d: -f1)"
ex_line="$(grep -n 'elif run_fix_executor; then' "$RUN_PR" | head -1 | cut -d: -f1)"
if [[ -n "$pf_line" && -n "$gsl_line" && -n "$ex_line" && "$pf_line" -lt "$gsl_line" && "$pf_line" -lt "$ex_line" ]]; then
    record_pass "preflight_precedes_both_paths"
else
    record_fail "preflight_precedes_both_paths" "preflight@${pf_line:-?} gate-loop@${gsl_line:-?} executor@${ex_line:-?}"
fi

# A terminal early-exit must echo the run dir before exiting — the caller reads it
# off stdout, and every other early-exit in run-pr.sh does the same.
if awk '/mpr_push_denial_preflight_reason/{found=1} found&&/exit 0/{exit} found&&/echo "\$RUN_DIR"/{ok=1} END{exit !ok}' "$RUN_PR"; then
    record_pass "preflight_echoes_run_dir"
else
    record_fail "preflight_echoes_run_dir" "preflight exits without echoing \$RUN_DIR"
fi

echo "[test-push-denial] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
