#!/usr/bin/env bash
#
# test-test-evidence.sh — lock the TEST-EVIDENCE axis (ga-4twfqq, design ga-4gm3g5).
#
# WHY THIS FILE EXISTS
# --------------------
# mpr's ensemble reviewed gastownhall/gascity#4967 — a 44-file, +5303-line change
# to session reconciliation — and split three ways. None of the three keyed on
# the fact that NO TEST SUITE RAN, because the deterministic line above their
# reasoning said `ci status (rollup): passing`.
#
# It said that truthfully. `mpr_classify_rollup` answers "is anything red?" and
# treats SKIPPED as success, which is correct for ITS question and catastrophic
# as an answer to "was this code tested?". #4967's seven "successes" were
# remove-label, remove-triage-label x4 and request-docs-review x2 — label bots.
#
# So this suite asserts an ORTHOGONALITY, not a value: on the real #4967 rollup,
# mpr_classify_rollup must still say `passing` AND mpr_test_evidence must say
# `not-run-absent`. A future change that makes those two agree has destroyed the
# second axis, whichever direction it moved.
#
# Fixtures are REAL rollups captured from the API on 2026-08-25 (trimmed to
# name+conclusion): fixtures/rollup-pr4967.json is the incident;
# fixtures/rollup-pr5576.json is a PR whose CI genuinely ran. The declaration in
# repo-policy.py must fire on the first and stay silent on the second — a signal
# that cries wolf on healthy PRs gets ignored within a day, which is the whole
# reason this axis is per-repo declared instead of a name heuristic.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"

# shellcheck source=../scripts/ci-state-lib.sh
. "$PACK_DIR/scripts/ci-state-lib.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# The real gascity declaration, read from repo-policy.py rather than restated
# here. Restating it would let the policy drift while the tests kept passing
# against a copy — the same two-copies-of-one-rule defect gm-zon4pj was about.
policy_prefixes() { # $1 repo, $2 key -> newline-separated prefixes
    python3 "$PACK_DIR/scripts/repo-policy.py" "$1" \
        | jq -r --arg k "$2" '.test_evidence[$k][]?'
}
GASCITY_EV="$(policy_prefixes gastownhall/gascity evidence_check_prefixes)"
GASCITY_OPTIN="$(policy_prefixes gastownhall/gascity opt_in_check_prefixes)"

# rollup NAME:STATE [NAME:STATE ...] -> rollup JSON on stdout.
# Rightmost colon splits, so check names may contain colons.
rollup() {
    local entries=() pair name state
    for pair in "$@"; do
        name="${pair%:*}"; state="${pair##*:}"
        entries+=("$(jq -nc --arg s "$state" --arg nm "$name" '{conclusion:$s, name:$nm}')")
    done
    if ((${#entries[@]} == 0)); then
        printf '{"statusCheckRollup":[]}'
    else
        printf '%s\n' "${entries[@]}" | jq -sc '{statusCheckRollup: .}'
    fi
}

assert_ev() { # $1 case, $2 want, $3 rollup, $4 ev-prefixes, $5 optin-prefixes
    local got
    got="$(printf '%s' "$3" | mpr_test_evidence "${4-}" "${5-}")"
    [[ "$got" == "$2" ]] \
        && record_pass "$1" \
        || record_fail "$1" "expected '$2', got '$got'"
}

# ============================================================ (A) THE INCIDENT
# The orthogonality, on the real captured rollup. This is the regression this
# whole axis exists to prevent, so it is asserted on real data, not a synthetic.
echo "(A) gascity#4967 — the incident, real rollup"
INCIDENT="$TEST_DIR/fixtures/rollup-pr4967.json"

got="$(mpr_classify_rollup < "$INCIDENT")"
[[ "$got" == "passing" ]] \
    && record_pass "rollup classifier still says 'passing' (unchanged, and correct for ITS question)" \
    || record_fail "rollup classifier on #4967" "expected 'passing', got '$got' — if this moved, the ORTHOGONALITY below is no longer being tested"

got="$(mpr_test_evidence "$GASCITY_EV" "$GASCITY_OPTIN" < "$INCIDENT")"
[[ "$got" == "not-run-absent" ]] \
    && record_pass "test-evidence axis says 'not-run-absent' on the same rollup" \
    || record_fail "test-evidence on #4967" "expected 'not-run-absent', got '$got'"

# The two axes must DISAGREE here. Stated as its own assertion because that
# disagreement — not either value alone — is the product.
a="$(mpr_classify_rollup < "$INCIDENT")"
b="$(mpr_test_evidence "$GASCITY_EV" "$GASCITY_OPTIN" < "$INCIDENT")"
[[ "$a" == "passing" && "$b" == not-run-* ]] \
    && record_pass "the two axes disagree on #4967 (green rollup, no test evidence)" \
    || record_fail "orthogonality" "rollup='$a' evidence='$b' — the second axis has collapsed into the first"

# The detail line must NAME what ran instead. Without it, a stale declaration
# after a CI rename is indistinguishable from a genuine #4967.
detail="$(mpr_test_evidence_detail "$GASCITY_EV" "$GASCITY_OPTIN" < "$INCIDENT")"
[[ "$detail" == *"remove-triage-label"* || "$detail" == *"remove-label"* ]] \
    && record_pass "detail names the label bots that produced the green" \
    || record_fail "detail on #4967" "did not name the checks that ran: $detail"

# ==================================================== (B) NO FALSE ALARM
# The other half of the bargain. A signal that fires on healthy PRs is worse
# than no signal, because it gets ignored before it is ever needed.
echo "(B) gascity#5576 — a PR whose CI genuinely ran"
HEALTHY="$TEST_DIR/fixtures/rollup-pr5576.json"

got="$(mpr_test_evidence "$GASCITY_EV" "$GASCITY_OPTIN" < "$HEALTHY")"
[[ "$got" == "passed" ]] \
    && record_pass "declared prefixes match this repo's real suites -> 'passed'" \
    || record_fail "test-evidence on #5576" "expected 'passed', got '$got' — the declaration has drifted behind ci.yml's job names"

# The name heuristic this design rejected, re-proven against real data: gascity's
# test checks mostly do NOT contain the word "test". If this ever passes, a name
# heuristic became viable and the per-repo declaration could be revisited.
n_test_named="$(jq -r '[.statusCheckRollup[] | select((.name // "") | test("test|spec|suite|e2e"; "i"))] | length' "$HEALTHY")"
n_evidence="$(jq -r --arg p "$GASCITY_EV" '
    ($p | split("\n") | map(select(length > 0))) as $ps |
    [.statusCheckRollup[] | select((.name // "") as $n | any($ps[]; . as $x | $n | startswith($x)))] | length' "$HEALTHY")"
(( n_test_named < n_evidence )) \
    && record_pass "a /test|spec|suite|e2e/ heuristic finds $n_test_named of $n_evidence real evidence checks (still not viable)" \
    || record_fail "name heuristic" "found $n_test_named >= $n_evidence — revisit whether per-repo declaration is still needed"

# ==================================================== (C) STATES
echo "(C) state machine"
EV="Suite / "; OPTIN="Suite / mac"

assert_ev "SUCCESS evidence check -> passed" passed \
    "$(rollup "Suite / unit:SUCCESS" "lint-bot:SUCCESS")" "$EV" "$OPTIN"
assert_ev "failed evidence check -> failing (tests DID run)" failing \
    "$(rollup "Suite / unit:FAILURE" "lint-bot:SUCCESS")" "$EV" "$OPTIN"
assert_ev "in-flight evidence check -> pending" pending \
    "$(rollup "Suite / unit:IN_PROGRESS" "lint-bot:SUCCESS")" "$EV" "$OPTIN"
assert_ev "no evidence check present at all -> not-run-absent (the #4967 shape)" not-run-absent \
    "$(rollup "lint-bot:SUCCESS" "label-bot:SKIPPED")" "$EV" "$OPTIN"
assert_ev "empty rollup -> none" none \
    "$(rollup)" "$EV" "$OPTIN"

# pending outranks failing, mirroring mpr_classify_rollup: the caller waits and
# re-asks, so the verdict lands on a finished run rather than a snapshot.
assert_ev "pending outranks failing" pending \
    "$(rollup "Suite / unit:FAILURE" "Suite / int:IN_PROGRESS")" "$EV" "$OPTIN"

# A SUCCESS anywhere in the evidence set beats sibling skips: something did
# evaluate the code.
assert_ev "one SUCCESS among skipped evidence -> passed" passed \
    "$(rollup "Suite / unit:SUCCESS" "Suite / mac-a:SKIPPED")" "$EV" "$OPTIN"

# =========================================== (D) THE PRECEDENCE THAT WAS BACKWARDS
# Measured on real data: gascity's `Mac / *` suites are SKIPPED on EVERY ordinary
# PR. Under the naive rule ("any opt-in among the skips -> opt-in"),
# not-run-not-applicable becomes unreachable the moment a repo declares an opt-in
# prefix, and a docs-only PR reports "tests: NOT RUN (opt-in suite, never
# requested)" — an alarming phrase for the most benign case there is. The
# discriminator is whether a NON-opt-in evidence check is present and skipped.
echo "(D) not-applicable vs opt-in"

assert_ev "all evidence skipped, a NON-opt-in among them -> not-applicable (calm)" not-run-not-applicable \
    "$(rollup "Suite / unit:SKIPPED" "Suite / mac-a:SKIPPED")" "$EV" "$OPTIN"
assert_ev "every evidence check present is opt-in and skipped -> opt-in (actionable)" not-run-opt-in \
    "$(rollup "Suite / mac-a:SKIPPED" "Suite / mac-b:SKIPPED" "lint-bot:SUCCESS")" "$EV" "$OPTIN"

# Real-data version of the same trap: on a healthy gascity PR the Mac suites are
# skipped, and the answer must still be `passed`, never an opt-in alarm.
n_mac_skipped="$(jq -r '[.statusCheckRollup[] | select((.name // "") | startswith("Mac / ")) | select(.conclusion == "SKIPPED")] | length' "$HEALTHY")"
(( n_mac_skipped > 0 )) \
    && record_pass "#5576 really does carry $n_mac_skipped skipped opt-in Mac checks (the trap is live, not hypothetical)" \
    || record_fail "opt-in trap fixture" "expected skipped 'Mac / ' checks on #5576; the fixture no longer exercises this"

# ==================================================== (E) AMBIGUITY IS NOT GREEN
# ga-4gm3g5 NFR-2. An undeclared repo must not read as tested, and must not read
# as silence either — the caller says the question is unanswerable here.
echo "(E) undeclared is not 'passed'"

assert_ev "no declaration -> undeclared, NOT passed" undeclared \
    "$(rollup "Suite / unit:SUCCESS")" "" ""
got="$(mpr_test_evidence "" "" < "$HEALTHY")"
[[ "$got" != "passed" ]] \
    && record_pass "undeclared repo never reports 'passed' even on a fully-green rollup" \
    || record_fail "undeclared" "reported 'passed' with no declaration — ambiguity became green"

# The default policy must ship EMPTY, so a newly-added repo is `undeclared`
# rather than accidentally asserting evidence it never verified.
for key in evidence_check_prefixes opt_in_check_prefixes; do
    n="$(policy_prefixes some/never-configured-repo "$key" | grep -c . || true)"
    (( n == 0 )) \
        && record_pass "DEFAULT_POLICY ships empty $key" \
        || record_fail "DEFAULT_POLICY $key" "defaults to $n entries; an unconfigured repo must be 'undeclared'"
done

# ==================================================== (F) NEVER-EMPTY CONTRACT
# An empty answer would be compared against "passed" by a caller and read as
# "not green but not worth mentioning" — the exact silence this axis removes.
echo "(F) never-empty / never-forgeable"

for bad in '' 'not json at all' '{}' '{"statusCheckRollup":null}'; do
    got="$(printf '%s' "$bad" | mpr_test_evidence "$EV" "$OPTIN")"
    [[ -n "$got" && "$got" != "passed" ]] \
        && record_pass "malformed input (${bad:-<empty>}) -> non-empty, non-green ('$got')" \
        || record_fail "malformed input (${bad:-<empty>})" "got '$got'"
done

got="$(printf '%s' "$(rollup "Suite / unit:SUCCESS")" | mpr_test_evidence_detail "$EV" "$OPTIN")"
[[ -n "$got" ]] && record_pass "detail is never empty" || record_fail "detail" "empty"

# An empty prefix LINE must not match every check name — `startswith("")` is
# true for everything, so a stray blank line beside a real prefix would silently
# turn every label bot into test evidence. (A declaration of NOTHING but blank
# lines is a different case and correctly reads `undeclared`, asserted below.)
assert_ev "a blank line beside a real prefix does not match every check" not-run-absent \
    "$(rollup "lint-bot:SUCCESS" "label-bot:SUCCESS")" "$(printf 'Suite / \n\n')" ""
assert_ev "a blank line does not smuggle a bot in as evidence" passed \
    "$(rollup "lint-bot:SUCCESS" "Suite / unit:SUCCESS")" "$(printf 'Suite / \n\n')" ""
assert_ev "a declaration of only blank lines reads as undeclared" undeclared \
    "$(rollup "lint-bot:SUCCESS")" "$(printf '\n\n')" ""

# ==================================================== (G) PHRASES ARE TOTAL
# One spelling of these words, shared by the prompts, SKILL.md and the artifact,
# so the same state reads identically everywhere and can be grepped for.
echo "(G) operator-facing phrases"

seen=""
for st in passed failing pending not-run-opt-in not-run-not-applicable not-run-absent none undeclared; do
    ph="$(mpr_test_evidence_phrase "$st")"
    if [[ -z "$ph" ]]; then
        record_fail "phrase for '$st'" "empty"
    elif [[ "$seen" == *"|$ph|"* ]]; then
        record_fail "phrase for '$st'" "collides with another state's phrase: '$ph'"
    else
        seen="$seen|$ph|"
        record_pass "phrase for '$st' -> $ph"
    fi
done

# The three states that mean "nothing evaluated this code" must be visually
# loud; the benign one must not be.
[[ "$(mpr_test_evidence_phrase not-run-absent)" == *"NOT RUN"* ]] \
    && record_pass "not-run-absent phrase is loud" \
    || record_fail "not-run-absent phrase" "should be visually distinct — it is the #4967 case"
[[ "$(mpr_test_evidence_phrase not-run-not-applicable)" != *"NOT RUN"* ]] \
    && record_pass "not-applicable phrase is deliberately calm (no false alarm)" \
    || record_fail "not-applicable phrase" "shouting on the benign case is how this signal gets ignored"

# ==================================================== (H) WIRED, NOT ORPHANED
# A signal computed and never surfaced is the failure this bead reported, one
# layer down. Both the ensemble half and the synthesis half must consume it.
echo "(H) call sites"

grep -q 'mpr_test_evidence' "$PACK_DIR/commands/review-pr.sh" \
    && record_pass "review-pr.sh computes the test-evidence axis" \
    || record_fail "review-pr.sh" "never calls mpr_test_evidence — the signal is computed nowhere"

for f in intake-prompt.txt synthesis-prompt.txt; do
    grep -qi 'test evidence' "$PACK_DIR/scripts/$f" \
        && record_pass "$f tells its reader about the test-evidence fact" \
        || record_fail "$f" "does not mention test evidence — the signal reaches no model"
done

# The synthesis prompt must not be the ONLY consumer: #4967's ensemble split
# three ways before synthesis ever ran, so the intake half is load-bearing.
grep -q 'TEST EVIDENCE' "$PACK_DIR/commands/review-pr.sh" \
    && record_pass "review-pr.sh emits a labelled TEST EVIDENCE block" \
    || record_fail "review-pr.sh" "no TEST EVIDENCE block in the assembled payloads"

# ==================================================== (I) MAC-SCOPED CALL SITE
# ga-ismqdw / ga-ismqdw.2. (A)-(H) above are all REPO-WIDE. On
# gastownhall/gascity the Mac tier is opt-in and reads SKIPPED on nearly every
# PR, so a Mac-scoped not-run-opt-in gets swamped into an aggregate "passed"
# the moment Preflight/Contract/Integration/etc. succeed. Two real near-misses
# on exactly this shape: PR #6204 merged claiming "fixed the Mac tier" against
# an unmeasured, skip-shaped-green Mac check; #6206 was one step from the same
# outcome. Same primitive as (A)-(H), hardcoded to the one prefix pair this
# axis exists to catch — zero new classification logic, proven here against
# real gascity data rather than a synthetic.
echo "(I) Mac-scoped call site"

MAC_EV="Mac / "; MAC_OPTIN="Mac / "

# The swamped-signal shape itself, on REAL data: (B) already established that
# #5576 reports 'passed' in aggregate. Scoped to just the Mac tier it must
# report the opt-in shape instead — the disagreement is the product this
# bead's fix delivers, mirroring (A)'s own aggregate/axis disagreement.
aggregate="$(mpr_test_evidence "$GASCITY_EV" "$GASCITY_OPTIN" < "$HEALTHY")"
mac="$(mpr_test_evidence "$MAC_EV" "$MAC_OPTIN" < "$HEALTHY")"
[[ "$aggregate" == "passed" && "$mac" == "not-run-opt-in" ]] \
    && record_pass "on #5576, aggregate says 'passed' but Mac-scoped says 'not-run-opt-in' — the swamped signal, on real data" \
    || record_fail "Mac-scoped vs aggregate on #5576" "aggregate='$aggregate' mac='$mac' — expected passed/not-run-opt-in"

mac_detail="$(mpr_test_evidence_detail "$MAC_EV" "$MAC_OPTIN" < "$HEALTHY")"
[[ "$mac_detail" == *"Mac / "* ]] \
    && record_pass "Mac-scoped detail names the skipped Mac checks" \
    || record_fail "Mac-scoped detail on #5576" "did not name any Mac check: $mac_detail"

# This axis must not be permanently alarmed, only permanently ATTENTIVE: a Mac
# tier that genuinely ran still reports real evidence either way.
assert_ev "Mac tier actually ran and passed -> passed" passed \
    "$(rollup "Mac / smoke:SUCCESS" "Preflight:SUCCESS")" "$MAC_EV" "$MAC_OPTIN"
assert_ev "Mac tier ran and failed -> failing" failing \
    "$(rollup "Mac / smoke:FAILURE" "Preflight:SUCCESS")" "$MAC_EV" "$MAC_OPTIN"
assert_ev "no Mac check in the rollup at all -> not-run-absent" not-run-absent \
    "$(rollup "Preflight:SUCCESS" "Contract:SUCCESS")" "$MAC_EV" "$MAC_OPTIN"

# ---- wired, not orphaned (mirrors (H) for the repo-wide axis) ----
grep -q 'mpr_test_evidence "Mac / " "Mac / "' "$PACK_DIR/commands/review-pr.sh" \
    && record_pass "review-pr.sh computes the Mac-scoped axis with the literal prescribed call" \
    || record_fail "review-pr.sh" "no hardcoded mpr_test_evidence \"Mac / \" \"Mac / \" call site"

n_mac_refs="$(grep -c 'MAC_TEST_EVIDENCE_PHRASE' "$PACK_DIR/commands/review-pr.sh")"
(( n_mac_refs >= 3 )) \
    && record_pass "MAC_TEST_EVIDENCE_PHRASE referenced $n_mac_refs times (computed + intake + synthesis)" \
    || record_fail "review-pr.sh" "MAC_TEST_EVIDENCE_PHRASE referenced only $n_mac_refs time(s) — intake or synthesis prompt is missing it"

# Gated, not unconditional (see the review-pr.sh comment on MAC_TIER_DECLARED):
# every non-gascity repo using this pack has no "Mac / " check anywhere in its
# rollup, so an unconditional surface would read "tests: NOT RUN" on literally
# every PR of every such repo forever — the cry-wolf shape (B)/(D) exist to
# prevent, just for a different axis.
grep -q 'MAC_TIER_DECLARED' "$PACK_DIR/commands/review-pr.sh" \
    && record_pass "review-pr.sh gates the Mac-scoped surface on a declared Mac tier" \
    || record_fail "review-pr.sh" "no MAC_TIER_DECLARED gate — the Mac line would show on every PR of every repo"

echo
echo "passed: $pass   failed: $fail"
(( fail == 0 ))
