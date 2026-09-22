#!/usr/bin/env bash
#
# test-deploy-gate-clearance.sh — DG1-DG14 for the SHA-keyed deploy gate
# (design ga-xykek3 §9, bead ga-6z76y6.2).
#
# The incident: mpr fix-merged gastownhall/gascity #4943 eleven minutes after
# the reviewer filed its deploy bead and one minute before the deployer claimed
# the gate. Nothing ordered the two loops. deploy_gate_clearance() is the
# ordering: an internally-authored PR does not get a merge-intent disposition
# until its CURRENT head carries a success status the deployer posted.
#
# LAYERS, following test-push-denial.sh:
#
#   CLASSIFY (DG1-DG8)  — the predicate alone, sourced into a harness with the
#       ambient globals it reads and `gh` stubbed. Covers the two bypasses
#       (external author, kill-switch off), the four not-cleared states, the
#       cleared state, and the two fail-closed edges: wrong context, API error.
#
#   FUNCTIONAL (DG9-DG11) — publish-review.sh end to end against the run-dir
#       fixture, asserting on publish-result.json and the fake-gh call log.
#       DG11 is the race itself: a success status on the SHA that was current
#       BEFORE the fix-executor's push must not clear the SHA that is current
#       after it.
#
#   CONTRACT (DG12) — the negative invariant, over every FUNCTIONAL run in this
#       file: held_for_deploy_gate and a `gh pr merge` call never co-occur in
#       one pass. DG9/DG10 assert the two branches behave; DG12 asserts no
#       branch can do both, which is the property that actually has to hold as
#       the case statement grows.
#
#   CONTRACT (DG13) — a second, independent invariant over the same ledger:
#       every `gh pr merge` call observed pins --match-head-commit. Clearance
#       is keyed on the head SHA at gate time (DG11); DG13 is what keeps that
#       meaningful all the way to the merge call itself — HEAD_OID can go stale
#       between when it's read and when the merge fires (gm-2ubsph, measured on
#       gastownhall/gascity #5914), and an unpinned merge would ship whatever
#       the head happens to be by then, gate or no gate.
#
#   CLASSIFY (DG14) — gm-li7zdq: GC_MPR_OWN_AUTHORS unset must fall back to
#       repo-policy.py's own_authors default (quad341), not to "nobody is us".
#       Every entry point but one order's check/exec lines never set that env
#       var, so before this fix the gate silently cleared our own deploy PRs
#       on all of them. DG14b is the symmetric guard: the default must not
#       over-match a non-default author either.
#
# A note on why CLASSIFY stubs `gh` by hand instead of using lib/fake-gh.sh:
# DG8 needs the status lookup to FAIL while the is_our_own_pr lookup that
# precedes it SUCCEEDS. That is one stub with two different exit codes on two
# different calls, which is cleanly expressed in eight lines here and would be
# another knob in a shared file everything else depends on. FUNCTIONAL uses the
# real fake-gh, so the shared stub is still exercised.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
GATE_LIB="$PACK_DIR/scripts/deploy-gate-lib.sh"
CI_GATE_LIB="$PACK_DIR/scripts/ci-gate-lib.sh"
PUBLISH="$PACK_DIR/commands/publish-review.sh"
FIXTURE="$TEST_DIR/fixtures/run-dir"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
CONTEXT='release-gate/deploy-clearance'

source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() {
    local name="$1" actual="$2" expected="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected '$expected', got '$actual'"
    fi
}

# deploy_gate_precedes_all_merges <file> — true (rc 0) iff every REACHABLE
# `gh pr merge` in <file> is line-ordered after the DEPLOY_GATE_HELD arm.
# "Reachable" resolves to the call SITE's line, not a function's definition
# site: a helper merely DEFINED above the gate, but only ever CALLED below it,
# is not a violation (gm-al12k0) — same as the plain top-level case has always
# meant "the line executes in that order" for a bare `gh pr merge` line.
# Comment-only lines (first non-blank char '#') never count as an occurrence
# of the gate, a merge call, or a function boundary — a sentence that quotes
# either phrase to explain the rule (gm-kb7t02's fix, right above this
# function in publish-review.sh) must not be able to trip it.
#
# Scope, deliberately: this resolves ONE call-site hop for a function whose
# OWN body contains a direct merge call (this file's actual shape — a helper
# defined once, invoked from the case ladder). It does not do general
# call-graph analysis (indirect calls via a variable, eval, an array of
# function names) — gm-al12k0 asks that the existing catches keep catching,
# not for a full bash interpreter. Narrowing stops here rather than risk a
# false negative on something cleverer, per the bead's own fallback: prefer
# staying noisy over guessing wrong in the unsafe direction.
#
# Relies on this file's function-definition convention (confirmed against
# publish-review.sh: `funcname() {` and its closing `}` both at column 0,
# never nested) — a function defined some other way would not be recognized
# as a function boundary and its body would be scanned as top-level text,
# which is the same (safe, fail-closed) behavior as before this fix existed.
deploy_gate_precedes_all_merges() {
    awk '
        {
            t = $0
            sub(/^[ \t]+/, "", t)
            is_comment = (t ~ /^#/)
            lines[NR] = $0
            comment[NR] = is_comment
        }
        !infunc && !is_comment && /^[A-Za-z_][A-Za-z0-9_]*\(\)[ \t]*\{[ \t]*$/ {
            fname = $0
            sub(/\(\).*/, "", fname)
            infunc = 1
            fstart[fname] = NR
        }
        infunc && !is_comment && /^\}[ \t]*$/ {
            fend[fname] = NR
            infunc = 0
        }
        !is_comment && /elif \[\[ "\$DEPLOY_GATE_HELD" == "true" \]\]/ { if (!gate) gate = NR }
        !infunc && !is_comment && /gh pr merge/ { if (!mrg) mrg = NR }
        infunc && !is_comment && /gh pr merge/ { merge_fn[fname] = 1 }
        END {
            for (fn in merge_fn) {
                for (i = 1; i <= NR; i++) {
                    if (comment[i]) continue
                    if (i >= fstart[fn] && i <= fend[fn]) continue
                    if (lines[i] ~ ("(^|[^A-Za-z0-9_])" fn "([^A-Za-z0-9_]|$)")) {
                        if (!mrg || i < mrg) mrg = i
                    }
                }
            }
            exit(gate && mrg && gate < mrg ? 0 : 1)
        }
    ' "$1"
}

# ============================ CLASSIFY: DG1-DG8 ============================
#
# clearance <<KEY=VAL ...>> — run deploy_gate_clearance() in a clean subshell
# with a hand-rolled `gh` on PATH, and echo its verdict.
#
# Knobs, all passed as env assignments:
#   ENFORCE=true|false   DEPLOY_GATE_ENFORCEMENT_ENABLED
#   CROSS=true|false     what `gh pr view --json isCrossRepository` returns
#   STATUS_JSON=<json>   body of the commit-status call
#   STATUS_RC=<int>      exit code of the commit-status call (nonzero = API error)
#   CONTEXT_OVERRIDE=<s> DEPLOY_GATE_STATUS_CONTEXT
#   HEAD=<sha>           HEAD_OID (empty is a legitimate case to test)

CLASSIFY_DIR="$(mpr_test_tmpdir classify)"
GH_STUB_DIR="$CLASSIFY_DIR/bin"
mkdir -p "$GH_STUB_DIR"
cat > "$GH_STUB_DIR/gh" <<'STUB'
#!/usr/bin/env bash
# Two endpoints, independently controllable — DG8 needs the fork check to
# succeed and the status lookup to fail in the same run.
FULL=" $* "
if [[ "$FULL" == *"--json isCrossRepository"* ]]; then
    printf '%s\n' "${CROSS:-true}"
    exit 0
fi
if [[ "$FULL" == */commits/*/status* ]]; then
    if [[ "${STATUS_RC:-0}" != "0" ]]; then
        echo "simulated API failure" >&2
        exit "${STATUS_RC}"
    fi
    printf '%s\n' "${STATUS_JSON:-{\"statuses\":[]\}}"
    exit 0
fi
exit 0
STUB
chmod +x "$GH_STUB_DIR/gh"

# review-decision.json is read by is_our_own_pr for the author allowlist.
# gm-8pbn9s: is_our_own_pr is allowlist-only now (no same-repo fallback), so
# every CLASSIFY case below that wants an "internal"/"ours" PR must pass
# GC_MPR_OWN_AUTHORS=fake-contributor explicitly -- CROSS is no longer
# consulted by is_our_own_pr at all (kept only because the gh stub's other
# half, the /status endpoint, is still exercised by these same cases; DG1's
# "external contributor" case is external because the author is NOT in
# GC_MPR_OWN_AUTHORS, independent of CROSS).
CLASSIFY_RUN_DIR="$CLASSIFY_DIR/run"
mkdir -p "$CLASSIFY_RUN_DIR"
printf '{"author_login":"fake-contributor"}\n' > "$CLASSIFY_RUN_DIR/review-decision.json"

# gm-li7zdq: a second RUN_DIR fixture, author=quad341 (repo-policy.py's real
# own_authors default), for DG14 below. Kept separate from CLASSIFY_RUN_DIR
# (author "fake-contributor") so DG14 never mutates a fixture DG1-DG8d rely on.
CLASSIFY_RUN_DIR_QUAD="$CLASSIFY_DIR/run-quad341"
mkdir -p "$CLASSIFY_RUN_DIR_QUAD"
printf '{"author_login":"quad341"}\n' > "$CLASSIFY_RUN_DIR_QUAD/review-decision.json"

clearance() {
    env "$@" \
        PATH="$GH_STUB_DIR:$PATH" \
        RUN_DIR="$CLASSIFY_RUN_DIR" \
        REPO_FULL="gastownhall/gascity" \
        PR_NUMBER="4943" \
        bash -c '
            set -uo pipefail
            source "$1"   # ci-gate-lib.sh, for is_our_own_pr
            source "$2"   # deploy-gate-lib.sh
            # `-` not `:-` throughout: an explicitly-empty knob must reach the
            # library as empty. With `:-` the harness would silently substitute
            # its own default and the "empty is not enforcement" case would be
            # testing the harness instead of the library.
            HEAD_OID="${HEAD-abc123def456}"
            DEPLOY_GATE_ENFORCEMENT_ENABLED="${ENFORCE-true}"
            DEPLOY_GATE_STATUS_CONTEXT="${CONTEXT_OVERRIDE-}"
            deploy_gate_clearance
        ' _ "$CI_GATE_LIB" "$GATE_LIB" 2>/dev/null
}

echo "CLASSIFY — deploy_gate_clearance():"

# DG1 — external contributor, enforcement on, no status. Community PRs were
# never in the internal deploy pipeline; enforcement must be invisible to them.
assert_eq "DG1 external PR clears (enforcement never touches contributors)" \
    "$(clearance ENFORCE=true CROSS=true)" "clear"

# DG2 — the per-repo kill-switch. Every repo but gascity has no deployer and
# would otherwise hold every internal PR forever. Checked ahead of
# is_our_own_pr, so it clears regardless of ownership.
assert_eq "DG2 enforcement off clears (per-repo kill-switch)" \
    "$(clearance ENFORCE=false CROSS=false)" "clear"
assert_eq "DG2b empty enforcement clears (only the literal \"true\" enforces)" \
    "$(clearance ENFORCE= CROSS=false)" "clear"
assert_eq "DG2c a non-boolean enforcement value clears rather than enforcing" \
    "$(clearance ENFORCE=yes CROSS=false)" "clear"

# DG3 — the base incident state: reviewer has filed the deploy bead, deployer
# has not run, no status exists. GC_MPR_OWN_AUTHORS makes this PR "ours".
assert_eq "DG3 internal PR with no status held (the #4943 state)" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor)" "held"

# DG4/DG5 — the deployer only ever posts success, but a status in our context
# from any other source must not be read as clearance.
assert_eq "DG4 pending in our context held" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor \
        "STATUS_JSON={\"statuses\":[{\"context\":\"$CONTEXT\",\"state\":\"pending\"}]}")" "held"
assert_eq "DG5 failure in our context held" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor \
        "STATUS_JSON={\"statuses\":[{\"context\":\"$CONTEXT\",\"state\":\"failure\"}]}")" "held"
assert_eq "DG5b error in our context held" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor \
        "STATUS_JSON={\"statuses\":[{\"context\":\"$CONTEXT\",\"state\":\"error\"}]}")" "held"

# DG6 — the one state that clears.
assert_eq "DG6 success in our context clears" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor \
        "STATUS_JSON={\"statuses\":[{\"context\":\"$CONTEXT\",\"state\":\"success\"}]}")" "clear"

# DG7 — context scoping. A green CI check is a success status too; reading "any
# success" would clear every passing PR and the gate would be decorative.
assert_eq "DG7 success under a foreign context held (not 'any success')" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor \
        'STATUS_JSON={"statuses":[{"context":"ci/build","state":"success"}]}')" "held"
assert_eq "DG7b our success ignored when the policy context differs" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor \
        CONTEXT_OVERRIDE=release-gate/other \
        "STATUS_JSON={\"statuses\":[{\"context\":\"$CONTEXT\",\"state\":\"success\"}]}")" "held"
# ...and the mirror: a custom context is honored when it does match, so DG7b is
# proving scoping rather than proving the override is simply broken.
assert_eq "DG7c a custom policy context clears when it matches" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor \
        CONTEXT_OVERRIDE=release-gate/other \
        'STATUS_JSON={"statuses":[{"context":"release-gate/other","state":"success"}]}')" "clear"

# DG8 — fail-closed. This is the deliberate inversion of push-denial-lib.sh's
# fail-open preflight; a flaky API must cost one cycle, not reopen the race.
assert_eq "DG8 API error held (fail-closed, unlike the push-denial preflight)" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor STATUS_RC=1)" "held"
assert_eq "DG8b malformed status body held" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor \
        'STATUS_JSON=not json at all')" "held"
# Same class: nothing to key clearance to means nothing can clear it.
assert_eq "DG8c empty HEAD_OID held (no SHA, no clearance)" \
    "$(clearance ENFORCE=true CROSS=false GC_MPR_OWN_AUTHORS=fake-contributor HEAD= \
        "STATUS_JSON={\"statuses\":[{\"context\":\"$CONTEXT\",\"state\":\"success\"}]}")" "held"
# And the dependency itself: if is_our_own_pr is missing, `! is_our_own_pr`
# would see 127, invert it, and answer "clear" for every PR on an enforcing
# repo — the gate silently off. It must hold instead.
DEP_VERDICT="$(env PATH="$GH_STUB_DIR:$PATH" RUN_DIR="$CLASSIFY_RUN_DIR" \
    REPO_FULL=gastownhall/gascity PR_NUMBER=1 HEAD_OID=abc \
    DEPLOY_GATE_ENFORCEMENT_ENABLED=true \
    bash -c 'set -uo pipefail; source "$1"; deploy_gate_clearance' _ "$GATE_LIB" 2>/dev/null)"
assert_eq "DG8d missing is_our_own_pr held (dependency gap fails closed)" \
    "$DEP_VERDICT" "held"

# DG14 — gm-li7zdq: GC_MPR_OWN_AUTHORS unset must not mean "nobody is us".
# Before this fix, GC_MPR_OWN_AUTHORS was set on exactly one order's
# check/exec lines (maintainer-pr-review-queue.toml) -- manual run-pr,
# clear-hold re-runs, and direct publish-review never set it, so
# is_our_own_pr answered false for our OWN pipeline's PRs on every one of
# those paths and this gate silently cleared them. REPO_FULL is deliberately
# "o/r" (not in repo-policy.py's POLICIES map) so this exercises
# DEFAULT_POLICY's own_authors=[quad341], not a per-repo override.
DG14_VERDICT="$(env PATH="$GH_STUB_DIR:$PATH" RUN_DIR="$CLASSIFY_RUN_DIR_QUAD" \
    REPO_FULL="o/r" PR_NUMBER=1 HEAD_OID=abc123def456 \
    DEPLOY_GATE_ENFORCEMENT_ENABLED=true \
    bash -c 'set -uo pipefail; unset GC_MPR_OWN_AUTHORS
        source "$1"; source "$2"; deploy_gate_clearance' \
    _ "$CI_GATE_LIB" "$GATE_LIB" 2>/dev/null)"
assert_eq "DG14 quad341 author, env unset, held (repo-policy default enforces the gate)" \
    "$DG14_VERDICT" "held"

# Symmetric guard: the default must not over-match either -- an author the
# default does not name still clears with the env var unset, same as before.
DG14B_VERDICT="$(env PATH="$GH_STUB_DIR:$PATH" RUN_DIR="$CLASSIFY_RUN_DIR" \
    REPO_FULL="o/r" PR_NUMBER=1 HEAD_OID=abc123def456 \
    DEPLOY_GATE_ENFORCEMENT_ENABLED=true \
    bash -c 'set -uo pipefail; unset GC_MPR_OWN_AUTHORS
        source "$1"; source "$2"; deploy_gate_clearance' \
    _ "$CI_GATE_LIB" "$GATE_LIB" 2>/dev/null)"
assert_eq "DG14b non-default author, env unset, clears (default does not over-match)" \
    "$DG14B_VERDICT" "clear"

# ========================== FUNCTIONAL: DG9-DG11 ==========================
#
# publish-review.sh against the run-dir fixture. The fixture's own
# repo-policy.json is replaced per case: publish-review prefers it over
# repo-policy.py, so this drives policy without touching the shared fixture or
# depending on the live gascity entry.

echo
echo "FUNCTIONAL — publish-review.sh:"

# Every FUNCTIONAL run appends "<status>\t<log path>" here; DG12 reads it.
RUN_LEDGER="$(mpr_test_tmpfile ledger)"

# make_case <enforcement:true|false> — a run dir with a deploy-gate-aware policy.
# labels_enabled=true so the label ops are observable in the gh log.
make_case() {
    local enforcement="$1" tmp
    tmp="$(mpr_test_tmpdir rundir)"
    cp -r "$FIXTURE/." "$tmp/"
    jq --arg ctx "$CONTEXT" --argjson enforce "$enforcement" '
        . + {
            labels_enabled: true,
            ready_to_merge_label: "status/ready-to-merge",
            blocked_on_deploy_gate_label: "blocked-on-deploy-gate",
            deploy_gate_status_context: $ctx,
            deploy_gate_enforcement_enabled: $enforce
        }' "$FIXTURE/repo-policy.json" > "$tmp/repo-policy.json"
    printf '%s' "$tmp"
}

with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

# run_publish <run_dir> <env assignments...> — publish as auto-merge (deploy-gate
# clearance is orthogonal to fix-pending state; auto-merge keeps these cases from
# incidentally tripping the gm-kxx5i2 fix_pending gate, which is unrelated to what
# this file tests), record the result status in the ledger, and echo it.
run_publish() {
    local run_dir="$1"; shift
    local bin_dir log status
    bin_dir="$(with_fake_gh)"
    log="$run_dir/_gh.log"
    : > "$log"
    env "$@" \
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$log" \
        FAKE_GH_PR_STATE=OPEN \
        FAKE_GH_MERGEABLE=MERGEABLE \
        FAKE_GH_USER=fake-maintainer \
        bash "$PUBLISH" --run-dir "$run_dir" --category auto-merge >/dev/null 2>&1
    status="$(jq -r '.status // "MISSING"' "$run_dir/publish-result.json" 2>/dev/null || echo MISSING)"
    printf '%s\t%s\n' "$status" "$log" >> "$RUN_LEDGER"
    printf '%s' "$status"
}

merge_called() { grep -q '^gh pr merge' "$1"; }

# --- DG9: internal + enforcement on + no clearance -> held, and NOT merged ---
DG9_DIR="$(make_case true)"
DG9_STATUS="$(run_publish "$DG9_DIR" \
    GC_MPR_OWN_AUTHORS=fake-contributor FAKE_GH_CROSS_REPO=false)"
assert_eq "DG9 status is held_for_deploy_gate" "$DG9_STATUS" "held_for_deploy_gate"
if merge_called "$DG9_DIR/_gh.log"; then
    record_fail "DG9 no merge attempted" "gh pr merge was called on a PR with no deploy clearance"
else
    record_pass "DG9 no merge attempted"
fi
if grep -q -- '--add-label blocked-on-deploy-gate' "$DG9_DIR/_gh.log"; then
    record_pass "DG9 blocked-on-deploy-gate label added"
else
    record_fail "DG9 blocked-on-deploy-gate label added" "no --add-label in $DG9_DIR/_gh.log"
fi
if grep -q -- '--remove-label status/ready-to-merge' "$DG9_DIR/_gh.log"; then
    record_pass "DG9 ready-to-merge label removed"
else
    record_fail "DG9 ready-to-merge label removed" "ready-to-merge left on a PR that cannot land"
fi
# The review itself still publishes — only the merge is withheld. A gate that
# also swallowed the feedback would be a regression for the contributor.
if grep -qE '^gh pr (review|comment)' "$DG9_DIR/_gh.log"; then
    record_pass "DG9 review still published (only the merge is withheld)"
else
    record_fail "DG9 review still published" "no review or comment posted"
fi

# --- DG10: same fixture, clearance present on the current head -> merges ---
DG10_DIR="$(make_case true)"
DG10_STATUS="$(run_publish "$DG10_DIR" \
    GC_MPR_OWN_AUTHORS=fake-contributor FAKE_GH_CROSS_REPO=false \
    "FAKE_GH_COMMIT_STATUS={\"statuses\":[{\"context\":\"$CONTEXT\",\"state\":\"success\"}]}")"
assert_eq "DG10 cleared PR reaches the normal published status" "$DG10_STATUS" "published"
if merge_called "$DG10_DIR/_gh.log"; then
    record_pass "DG10 merge attempted once cleared"
else
    record_fail "DG10 merge attempted once cleared" "clearance present but no gh pr merge"
fi
if grep -q -- '--add-label blocked-on-deploy-gate' "$DG10_DIR/_gh.log"; then
    record_fail "DG10 no hold label on a cleared PR" "blocked-on-deploy-gate added despite clearance"
else
    record_pass "DG10 no hold label on a cleared PR"
fi

# --- DG10b: enforcement off is bit-for-bit the pre-patch behavior ---
# The kill-switch is what every non-gascity repo relies on; if it drifted, three
# repos would start holding PRs that have no deployer to clear them.
DG10B_DIR="$(make_case false)"
DG10B_STATUS="$(run_publish "$DG10B_DIR" \
    GC_MPR_OWN_AUTHORS=fake-contributor FAKE_GH_CROSS_REPO=false)"
assert_eq "DG10b enforcement off publishes as before" "$DG10B_STATUS" "published"
if merge_called "$DG10B_DIR/_gh.log"; then
    record_pass "DG10b enforcement off still merges"
else
    record_fail "DG10b enforcement off still merges" "the kill-switch changed unrelated behavior"
fi
# ...and it costs nothing: enforcement is checked before any API call.
if grep -q '/status' "$DG10B_DIR/_gh.log"; then
    record_fail "DG10b disabled repos make no status call" "a non-enforcing repo paid for a status lookup"
else
    record_pass "DG10b disabled repos make no status call"
fi

# --- DG10c: external contributor on an enforcing repo still merges ---
DG10C_DIR="$(make_case true)"
DG10C_STATUS="$(run_publish "$DG10C_DIR" FAKE_GH_CROSS_REPO=true)"
assert_eq "DG10c external PR unaffected by enforcement" "$DG10C_STATUS" "published"
if merge_called "$DG10C_DIR/_gh.log"; then
    record_pass "DG10c external PR still merges"
else
    record_fail "DG10c external PR still merges" "enforcement leaked onto a community contributor"
fi

# --- DG11: the race. A stale success cannot clear a new head ---
# PR #4943 in miniature: the deployer cleared the reviewed SHA, then the
# fix-executor pushed. The success status still exists — bound to the OLD SHA —
# while the PR's current head is the new one. FAKE_GH_COMMIT_STATUS_SHA pins the
# clearance to `reviewedsha1234` so this is the real asymmetry and not a fixture
# that simply never clears anything.
# The fixture has no headRefOid, so publish-review resolves the head live from
# `gh pr view --json headRefOid` — i.e. FAKE_GH_SHA is the current head.
DG11_DIR="$(make_case true)"
DG11_STATUS="$(run_publish "$DG11_DIR" \
    GC_MPR_OWN_AUTHORS=fake-contributor FAKE_GH_CROSS_REPO=false \
    FAKE_GH_SHA=newheadafterfix \
    FAKE_GH_COMMIT_STATUS_SHA=reviewedsha1234 \
    "FAKE_GH_COMMIT_STATUS={\"statuses\":[{\"context\":\"$CONTEXT\",\"state\":\"success\"}]}")"
assert_eq "DG11 stale success on the pre-push SHA does not clear the new head" \
    "$DG11_STATUS" "held_for_deploy_gate"
if merge_called "$DG11_DIR/_gh.log"; then
    record_fail "DG11 stale clearance does not merge" "merged a head the deployer never cleared"
else
    record_pass "DG11 stale clearance does not merge"
fi
# The lookup must actually be keyed on the CURRENT head. If it were keyed on a
# PR number, or on a remembered SHA, the assertion above would pass for the
# wrong reason and the "any push resets clearance" property would not hold.
if grep -q "commits/newheadafterfix/status" "$DG11_DIR/_gh.log"; then
    record_pass "DG11 status lookup is keyed on the current head SHA"
else
    record_fail "DG11 status lookup is keyed on the current head SHA" \
        "expected a commits/newheadafterfix/status call; got: $(grep -c . "$DG11_DIR/_gh.log") calls in $DG11_DIR/_gh.log"
fi
# Complement: identical knobs except the head never moved. Same clearance, same
# pinned SHA — it merges. That is what makes DG11 a statement about the SHA
# having changed rather than about this fixture never clearing anything.
DG11B_DIR="$(make_case true)"
DG11B_STATUS="$(run_publish "$DG11B_DIR" \
    GC_MPR_OWN_AUTHORS=fake-contributor FAKE_GH_CROSS_REPO=false \
    FAKE_GH_SHA=reviewedsha1234 \
    FAKE_GH_COMMIT_STATUS_SHA=reviewedsha1234 \
    "FAKE_GH_COMMIT_STATUS={\"statuses\":[{\"context\":\"$CONTEXT\",\"state\":\"success\"}]}")"
assert_eq "DG11b same status, unmoved head, merges" "$DG11B_STATUS" "published"

# ============================== CONTRACT: DG12 ==============================
#
# Over every FUNCTIONAL run above: held_for_deploy_gate and `gh pr merge` must
# never appear together. DG9 proves one branch holds and DG10 proves another
# merges; this proves no branch does both, which is what has to survive future
# edits to the case statement.

echo
echo "CONTRACT — structural invariants:"

violations=0
runs=0
while IFS=$'\t' read -r st lg; do
    [[ -n "$st" ]] || continue
    runs=$((runs + 1))
    if [[ "$st" == "held_for_deploy_gate" ]] && merge_called "$lg"; then
        violations=$((violations + 1))
        echo "       violation: $lg held_for_deploy_gate AND called gh pr merge" >&2
    fi
done < "$RUN_LEDGER"

if (( runs == 0 )); then
    record_fail "DG12 held never co-occurs with a merge" \
        "ledger is empty — the FUNCTIONAL layer did not run, so this proved nothing"
elif (( violations == 0 )); then
    record_pass "DG12 held never co-occurs with a merge ($runs runs)"
else
    record_fail "DG12 held never co-occurs with a merge" "$violations of $runs runs both held and merged"
fi

# DG13: every gh pr merge call observed across the FUNCTIONAL runs above pins
# --match-head-commit. Without the pin, a push landing between HEAD_OID being
# read and the merge call firing ships silently instead of being refused
# (gm-2ubsph, measured on gastownhall/gascity #5914) — DG11 already proves the
# clearance lookup is keyed on the current head; this proves the merge call
# itself stays keyed on it too.
merge_lines=0
unpinned=0
while IFS=$'\t' read -r st lg; do
    [[ -n "$st" ]] || continue
    while IFS= read -r line; do
        merge_lines=$((merge_lines + 1))
        if [[ "$line" != *--match-head-commit* ]]; then
            unpinned=$((unpinned + 1))
            echo "       violation: unpinned merge call: $line" >&2
        fi
    done < <(grep '^gh pr merge' "$lg")
done < "$RUN_LEDGER"

if (( merge_lines == 0 )); then
    record_fail "DG13 every gh pr merge call pins --match-head-commit" \
        "no merge calls observed across the ledger — the FUNCTIONAL layer did not exercise a merge, so this proved nothing"
elif (( unpinned == 0 )); then
    record_pass "DG13 every gh pr merge call pins --match-head-commit ($merge_lines calls)"
else
    record_fail "DG13 every gh pr merge call pins --match-head-commit" "$unpinned of $merge_lines calls unpinned"
fi

# The arm must sit ahead of every REACHABLE gh pr merge in the file — a call
# site, not just a function's definition line (gm-al12k0). A correct
# predicate placed below the merge attempt is the same bug with more steps,
# and line order is the only thing enforcing it.
if deploy_gate_precedes_all_merges "$PUBLISH"; then
    record_pass "the deploy-gate arm precedes every gh pr merge in publish-review.sh"
else
    record_fail "the deploy-gate arm precedes every gh pr merge in publish-review.sh" \
        "the arm is missing, or a reachable merge call sits above it"
fi

# DG15 — the guard's own false-positive/false-negative edges (gm-al12k0): the
# naive single-pass scan this replaced matched the literal text "gh pr merge"
# anywhere in the file, so it could not tell a function's definition from its
# call site, or code from a comment. gm-kb7t02 hit the comment case for real
# (the explanatory comment above is_unstable_automerge_refusal() originally
# quoted the phrase itself); these fixtures prove both blind spots are closed
# AND that closing them did not open a hole on the other side — a real
# violation, direct or through a function, must still fail.
DG15_DIR="$(mpr_test_tmpdir dg15)"

DG15A="$DG15_DIR/false-positive-function-body.sh"
cat > "$DG15A" <<'FIXTURE'
#!/usr/bin/env bash
merge_it() {
    gh pr merge --auto "$PR" --match-head-commit
}

DEPLOY_GATE_HELD="false"
if [[ "$SOME_COND" == "true" ]]; then
    :
elif [[ "$DEPLOY_GATE_HELD" == "true" ]]; then
    exit 1
else
    merge_it
fi
FIXTURE
if deploy_gate_precedes_all_merges "$DG15A"; then
    record_pass "DG15a a helper defined above the gate, called only below it, is not a violation"
else
    record_fail "DG15a a helper defined above the gate, called only below it, is not a violation" \
        "false positive: the merge-carrying function's call site is after the gate"
fi

DG15B="$DG15_DIR/false-positive-comment.sh"
cat > "$DG15B" <<'FIXTURE'
#!/usr/bin/env bash
# This script must never call `gh pr merge` before checking the gate below.
DEPLOY_GATE_HELD="false"
if [[ "$SOME_COND" == "true" ]]; then
    :
elif [[ "$DEPLOY_GATE_HELD" == "true" ]]; then
    exit 1
else
    gh pr merge --auto "$PR" --match-head-commit
fi
FIXTURE
if deploy_gate_precedes_all_merges "$DG15B"; then
    record_pass "DG15b a comment quoting the phrase before the gate is not a violation"
else
    record_fail "DG15b a comment quoting the phrase before the gate is not a violation" \
        "false positive: a comment-only occurrence was counted as a real merge call"
fi

DG15C="$DG15_DIR/true-violation-function-call-site.sh"
cat > "$DG15C" <<'FIXTURE'
#!/usr/bin/env bash
merge_it() {
    gh pr merge --auto "$PR" --match-head-commit
}

if [[ "$SOME_COND" == "true" ]]; then
    merge_it
fi

DEPLOY_GATE_HELD="false"
if [[ "$OTHER" == "true" ]]; then
    :
elif [[ "$DEPLOY_GATE_HELD" == "true" ]]; then
    exit 1
fi
FIXTURE
if deploy_gate_precedes_all_merges "$DG15C"; then
    record_fail "DG15c a merge-carrying function called before the gate is still caught" \
        "false negative: a real pre-gate call site reached through a function was missed"
else
    record_pass "DG15c a merge-carrying function called before the gate is still caught"
fi

DG15D="$DG15_DIR/true-violation-direct-call.sh"
cat > "$DG15D" <<'FIXTURE'
#!/usr/bin/env bash
gh pr merge --auto "$PR" --match-head-commit

DEPLOY_GATE_HELD="false"
if [[ "$OTHER" == "true" ]]; then
    :
elif [[ "$DEPLOY_GATE_HELD" == "true" ]]; then
    exit 1
fi
FIXTURE
if deploy_gate_precedes_all_merges "$DG15D"; then
    record_fail "DG15d a direct top-level merge call before the gate is still caught" \
        "false negative: the baseline case the guard was built for stopped failing"
else
    record_pass "DG15d a direct top-level merge call before the gate is still caught"
fi

DG15E="$DG15_DIR/true-violation-misleading-comment.sh"
cat > "$DG15E" <<'FIXTURE'
#!/usr/bin/env bash
# gh pr merge is never called before the gate below (this comment lies).
gh pr merge --auto "$PR" --match-head-commit

DEPLOY_GATE_HELD="false"
if [[ "$OTHER" == "true" ]]; then
    :
elif [[ "$DEPLOY_GATE_HELD" == "true" ]]; then
    exit 1
fi
FIXTURE
if deploy_gate_precedes_all_merges "$DG15E"; then
    record_fail "DG15e a misleading comment cannot mask a real violation nearby" \
        "false negative: ignoring comment lines also ignored the real code next to it"
else
    record_pass "DG15e a misleading comment cannot mask a real violation nearby"
fi

# Producer/consumer handshake, from this side. packs/actual asserts the same
# equality from the deployer's side; both are cheap and a mismatch is invisible
# at runtime (the gm-yn6d5 class: a handshake whose halves never meet).
if grep -qF "$CONTEXT" "$GATE_LIB"; then
    record_pass "deploy-gate-lib.sh names the contract context"
else
    record_fail "deploy-gate-lib.sh names the contract context" "expected $CONTEXT"
fi
if python3 -c "
import importlib.util, pathlib, sys
p = pathlib.Path('$PACK_DIR/scripts/repo-policy.py')
spec = importlib.util.spec_from_file_location('repo_policy', p)
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
gas = m.policy_for('gastownhall/gascity')
oth = m.policy_for('some/unknown-repo')
assert gas['deploy_gate_status_context'] == '$CONTEXT', gas['deploy_gate_status_context']
assert gas['deploy_gate_enforcement_enabled'] is True, 'gascity must enforce'
assert oth['deploy_gate_enforcement_enabled'] is False, 'unknown repos must default off'
assert oth['deploy_gate_status_context'] == '$CONTEXT', 'context must default for every repo'
" 2>/dev/null; then
    record_pass "repo-policy: gascity enforces, everything else defaults off"
else
    record_fail "repo-policy: gascity enforces, everything else defaults off" \
        "$(python3 -c "
import importlib.util, pathlib
p = pathlib.Path('$PACK_DIR/scripts/repo-policy.py')
spec = importlib.util.spec_from_file_location('repo_policy', p)
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.policy_for('gastownhall/gascity').get('deploy_gate_enforcement_enabled'),
      m.policy_for('some/unknown-repo').get('deploy_gate_enforcement_enabled'))" 2>&1)"
fi

# publish-review must source the lib it calls. Sourcing ci-gate-lib.sh matters
# just as much: without is_our_own_pr the predicate holds every PR (DG8d).
for dep in ci-gate-lib.sh deploy-gate-lib.sh; do
    if grep -q "source .*$dep" "$PUBLISH"; then
        record_pass "publish-review.sh sources $dep"
    else
        record_fail "publish-review.sh sources $dep" "missing source line"
    fi
done

# §7: close-superseded and the docs-noop close are deliberately NOT gated —
# closing does not land code on main, and a stale exploratory PR that never
# reached needs-deploy would never be cleared, so gating closes would make it
# un-closeable forever. Assert the arm did not leak into those paths.
if awk '
    /^[[:space:]]*close-superseded\)/ { inarm = 1 }
    inarm && /DEPLOY_GATE_HELD/       { found = 1 }
    inarm && /^[[:space:]]*;;/        { inarm = 0 }
    END { exit(found ? 1 : 0) }
' "$PUBLISH"; then
    record_pass "close-superseded is not deploy-gated (design §7)"
else
    record_fail "close-superseded is not deploy-gated (design §7)" \
        "the gate leaked into a close path; a never-deployed PR would become un-closeable"
fi

echo
echo "deploy-gate clearance (DG1-DG14): $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
