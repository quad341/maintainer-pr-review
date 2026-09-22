#!/usr/bin/env bash
#
# test-pinned-verdict.sh — human-pinned single-reviewer verdict (gm-vg294).
#
# The thing worth guarding here is not that a verdict can be read — that part is
# a heading match. It is the set of refusals. `--use-verdict` is the one mpr path
# that skips the ensemble entirely and drives the fix executor straight from a
# stored opinion, so every way of getting a verdict WRONG lands real commits on a
# contributor's branch:
#
#   - inventing a verdict for a reviewer that failed or did not parse,
#   - pinning against a head the reviewer never saw,
#   - dispatching a fix-merge whose fix plan is empty,
#   - overwriting the ensemble run whose split motivated the pin,
#   - telling the contributor an ensemble agreed when a human overruled it.
#
# Each of those has a test below. The happy path has one.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/pinned-verdict-lib.sh"

source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/pinned-verdict-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then record_pass "$name"
    else record_fail "$name" "expected '$expected', got '$actual'"; fi
}
assert_contains() {
    local name="$1" needle="$2" hay="$3"
    if [[ "$hay" == *"$needle"* ]]; then record_pass "$name"
    else record_fail "$name" "expected to contain '$needle', got: $hay"; fi
}
assert_not_contains() {
    local name="$1" needle="$2" hay="$3"
    if [[ "$hay" != *"$needle"* ]]; then record_pass "$name"
    else record_fail "$name" "expected NOT to contain '$needle', got: $hay"; fi
}

# ---------------- fixtures ----------------

# write_intake RUN_DIR REVIEWER CATEGORY FIX_PLAN [LINE1_PREFIX]
#
# LINE1_PREFIX reproduces the real capture-boundary artifact: claude-fallback's
# local-Qwen fallthrough prepends a wall-clock "[HH:MM:SS] " to the FIRST output
# line only (gm-mq5in). review-pr sanitizes it at capture, but run dirs written
# before that fix — exactly the archived runs a pin reads from — still carry it,
# and line 1 is `## Category`, the one heading a pin cannot do without.
write_intake() {
    local run_dir="$1" reviewer="$2" category="$3" plan="$4" prefix="${5:-}"
    mkdir -p "$run_dir/intake"
    {
        printf '%s## Category\n' "$prefix"
        printf '%s\n\n' "$category"
        printf '## Confidence\nhigh\n\n'
        printf '## Reasoning\nBecause of the thing.\n\n'
        printf '## Fix Plan\n%s\n\n' "$plan"
        printf '## Top Findings\n- medium: a finding from %s\n\n' "$reviewer"
        printf '## Test Coverage\nCovered.\n\n'
        printf '## Correctness Risks\nnone\n\n'
        printf '## Contributor Draft\nThanks for the patch, it does the thing.\n'
    } > "$(mpr_pin_intake_file "$run_dir" "$reviewer")"
}

# make_run RUNS_DIR STAMP HEAD_SHA — a run dir with the surrounding artifacts a
# real one carries, so fork/rewrite are exercised against realistic shape.
make_run() {
    local runs="$1" stamp="$2" head="$3" d="$1/$2"
    mkdir -p "$d/intake"
    printf '{"headRefOid":"%s","headRefName":"feat","baseRefName":"main","mergeable":"MERGEABLE"}\n' \
        "$head" > "$d/metadata.json"
    printf 'diff --git a/x b/x\n' > "$d/diff.patch"
    jq -n --arg h "$head" '{
        version: 2, status: "completed", category: "request-changes",
        synthesis_category: "request-changes", confidence: "low",
        repo: "o/r", pr_number: 42, author_login: "someone",
        has_fix_plan: false,
        reviewer_categories: ["auto-merge", "fix-merge", "request-changes"],
        ambiguity: {reviewer_categories: {qwen: "auto-merge", claude: "fix-merge", codex: "request-changes"}},
        codeql: {veto_applied: false}, docs_render: {veto_applied: false},
        repo_policy: {auto_merge: true}, head_probe: $h
    }' > "$d/review-decision.json"
    printf '%s' "$d"
}

# ---------------- reading one reviewer's verdict ----------------

echo "reading a recorded verdict:"

RUNS="$(mpr_test_tmpdir runs)"
R1="$(make_run "$RUNS" 20260804T100000Z abc123456789)"
write_intake "$R1" claude fix-merge "- edit foo.go, drop the unused import"
write_intake "$R1" qwen auto-merge "none"
# An archived run whose line 1 still carries the capture-boundary timestamp. If
# this did not parse, that reviewer would read as "never spoke" and the pin would
# refuse a verdict that is right there on disk.
write_intake "$R1" codex request-changes "none" "[10:04:22] "

assert_eq "claude's category is read"        "fix-merge"       "$(mpr_pin_category "$R1" claude)"
assert_eq "qwen's category is read"          "auto-merge"      "$(mpr_pin_category "$R1" qwen)"
assert_eq "a line-1 [HH:MM:SS] capture prefix still parses" \
                                             "request-changes" "$(mpr_pin_category "$R1" codex)"
assert_eq "confidence is read"               "high"            "$(mpr_pin_confidence "$R1" claude)"
assert_contains "the fix plan comes back" "drop the unused import" "$(mpr_pin_section "$R1" claude '## Fix Plan')"

# `none` is the intake prompt's literal for "nothing here" — it must read as
# absence, not as a one-word plan.
assert_eq "a 'none' fix plan is absence, not content" "" "$(mpr_pin_section "$R1" qwen '## Fix Plan')"
if mpr_pin_has_fix_plan "$R1" claude; then record_pass "claude has a fix plan"
else record_fail "claude has a fix plan" "reported none"; fi
if mpr_pin_has_fix_plan "$R1" qwen; then record_fail "qwen has no fix plan" "reported one"
else record_pass "qwen has no fix plan"; fi

echo
echo "a reviewer that did not speak yields NOTHING (never a default):"

# The single most dangerous failure mode: manufacturing a verdict. Three ways a
# reviewer can be absent, all of which must refuse rather than fall back.
R2="$(make_run "$RUNS" 20260804T110000Z abc123456789)"
if mpr_pin_category "$R2" claude >/dev/null 2>&1
then record_fail "no intake file -> refuse" "returned a category"
else record_pass "no intake file -> refuse"; fi

printf '## Confidence\nhigh\n' > "$(mpr_pin_intake_file "$R2" claude)"
if mpr_pin_category "$R2" claude >/dev/null 2>&1
then record_fail "intake with no '## Category' -> refuse" "returned a category"
else record_pass "intake with no '## Category' -> refuse"; fi

write_intake "$R2" codex "probably-fine" "none"
if mpr_pin_category "$R2" codex >/dev/null 2>&1
then record_fail "category outside the five -> refuse" "returned it anyway"
else record_pass "category outside the five -> refuse"; fi

if mpr_pin_category "$R1" gemini >/dev/null 2>&1
then record_fail "unknown reviewer name -> refuse" "returned a category"
else record_pass "unknown reviewer name -> refuse"; fi

echo
echo "the refusal path can say what IS pinnable:"
assert_eq "all three list when all three spoke" \
    "qwen claude codex" "$(mpr_pin_candidates "$R1" | cut -f1 | tr '\n' ' ' | sed 's/ $//')"
assert_contains "candidates carry the category too" "claude	fix-merge" "$(mpr_pin_candidates "$R1")"
# R2 has a claude file with no '## Category' and a codex file with an invalid
# one. Neither is a verdict, so neither may be offered as pinnable.
assert_eq "reviewers whose output did not parse are not offered" \
    "" "$(mpr_pin_candidates "$R2" | cut -f1 | tr '\n' ' ' | sed 's/ $//')"

# ---------------- locating the run to pin from ----------------

echo
echo "resolving which run to pin from:"

RUNS2="$(mpr_test_tmpdir runs2)"
OLD="$(make_run "$RUNS2" 20260801T090000Z aaa111222333)"
MID="$(make_run "$RUNS2" 20260802T090000Z bbb444555666)"
NEW="$(make_run "$RUNS2" 20260803T090000Z ccc777888999)"
write_intake "$OLD" claude auto-merge "none"
write_intake "$MID" claude fix-merge "- do the thing"
# Newest run exists but claude failed in it — resolution must fall back to the
# newest run that ACTUALLY has claude, not to the newest run.
write_intake "$NEW" qwen auto-merge "none"
ln -sfn 20260803T090000Z "$RUNS2/latest"

assert_eq "picks the newest run that has THAT reviewer" \
    "$MID" "$(mpr_pin_resolve_run_dir "$RUNS2" claude)"
assert_eq "a reviewer only in the newest run resolves there" \
    "$NEW" "$(mpr_pin_resolve_run_dir "$RUNS2" qwen)"
# The `latest` symlink aliases a real run; following it would double-count and
# could resolve to a run already rejected.
assert_not_contains "the 'latest' symlink is never returned" \
    "latest" "$(mpr_pin_resolve_run_dir "$RUNS2" qwen)"
if mpr_pin_resolve_run_dir "$RUNS2" codex >/dev/null 2>&1
then record_fail "a reviewer in no run -> refuse" "resolved something"
else record_pass "a reviewer in no run -> refuse"; fi
if mpr_pin_resolve_run_dir "$RUNS2/nope" claude >/dev/null 2>&1
then record_fail "missing runs dir -> refuse" "resolved something"
else record_pass "missing runs dir -> refuse"; fi

assert_eq "the recorded head is readable (the staleness guard's input)" \
    "bbb444555666" "$(mpr_pin_head_sha "$MID")"

# ---------------- forking ----------------

echo
echo "forking preserves the ensemble's own record:"

SRC="$MID"
mkdir -p "$SRC/pr-checkout/.git" "$SRC/local-diff-repo" "$SRC/gates/iter-1"
printf 'huge\n' > "$SRC/pr-checkout/big.bin"
printf 'stale executor output\n' > "$SRC/fix-executor-output.md"
printf 'deadbeef\n' > "$SRC/fix-executor-commit.sha"
printf 'body\n' > "$SRC/gh-review-body.md"
DST="$(mpr_test_tmpdir fork)/20260806T120000Z"
mpr_pin_fork_run_dir "$SRC" "$DST"

for f in metadata.json diff.patch review-decision.json gh-review-body.md intake/claude-review.md; do
    if [[ -f "$DST/$f" ]]; then record_pass "fork carries $f"
    else record_fail "fork carries $f" "missing"; fi
done
# Heavy working checkouts and the PREVIOUS run's action outputs must not come
# along: a fresh pin run reading a stale executor commit as its own is how a pin
# would "succeed" without doing anything.
for f in pr-checkout local-diff-repo gates fix-executor-output.md fix-executor-commit.sha; do
    if [[ -e "$DST/$f" ]]; then record_fail "fork excludes $f" "present in fork"
    else record_pass "fork excludes $f"; fi
done

printf 'MUTATED\n' > "$DST/review-decision.json"
assert_not_contains "writing the fork does not touch the source run" \
    "MUTATED" "$(cat "$SRC/review-decision.json")"

# ---------------- provenance ----------------

echo
echo "provenance records that a human overrode the ensemble:"

PROV="$(mpr_pin_provenance_json claude "$MID" fix-merge high \
        bbb444555666 bbb444555666 false alice 2026-08-06T12:00:00Z \
        "$MID/review-decision.json")"
assert_eq "names the pinned reviewer"       "claude"     "$(jq -r .reviewer <<<"$PROV")"
assert_eq "records the pinned category"     "fix-merge"  "$(jq -r .category <<<"$PROV")"
# Without this an audit cannot tell a pinned run from a unanimous one, and the
# split that justified the pin vanishes from the record.
assert_eq "records what the ENSEMBLE had decided" "request-changes" "$(jq -r .ensemble_category <<<"$PROV")"
assert_eq "records the full reviewer split" "auto-merge" "$(jq -r '.reviewer_categories.qwen' <<<"$PROV")"
assert_eq "records who pinned it"           "alice"      "$(jq -r .pinned_by <<<"$PROV")"
assert_eq "head match is computed, not asserted" "true"  "$(jq -r .head_matched <<<"$PROV")"

PROV_STALE="$(mpr_pin_provenance_json claude "$MID" fix-merge high \
              bbb444555666 zzz999 true alice 2026-08-06T12:00:00Z \
              "$MID/review-decision.json")"
assert_eq "a stale pin is recorded as stale"    "false" "$(jq -r .head_matched <<<"$PROV_STALE")"
assert_eq "and records that the override was used" "true" "$(jq -r .stale_ok <<<"$PROV_STALE")"

# An unreadable source decision must still yield valid JSON — provenance is
# written before dispatch and a jq error here would abort a legitimate pin.
PROV_NODEC="$(mpr_pin_provenance_json claude "$MID" fix-merge high h h false alice t /nonexistent)"
assert_eq "missing source decision still yields valid provenance" \
    "claude" "$(jq -r .reviewer <<<"$PROV_NODEC")"
assert_eq "with an empty ensemble category rather than a crash" \
    "" "$(jq -r .ensemble_category <<<"$PROV_NODEC")"

# ---------------- rewriting the decision ----------------

echo
echo "the rewritten decision is additive, not destructive:"

DST2="$(mpr_test_tmpdir fork2)/20260806T130000Z"
mpr_pin_fork_run_dir "$MID" "$DST2"
printf -- '- do the thing\n' > "$DST2/fix-plan.md"
mpr_pin_rewrite_decision "$DST2" "$PROV"
D="$(cat "$DST2/review-decision.json")"

assert_eq "category is now the pinned one"  "fix-merge" "$(jq -r .category <<<"$D")"
assert_eq "confidence follows the reviewer" "high"      "$(jq -r .confidence <<<"$D")"
assert_eq "has_fix_plan tracks the file we actually wrote" "true" "$(jq -r .has_fix_plan <<<"$D")"
assert_eq "the pin is recorded on the decision" "claude" "$(jq -r .pinned_verdict.reviewer <<<"$D")"
# The ensemble's own field is left exactly as written: no reader loses access to
# what synthesis decided just because a human overrode it.
assert_eq "synthesis_category survives untouched" "request-changes" "$(jq -r .synthesis_category <<<"$D")"
assert_eq "recorded facts survive untouched"      "false"           "$(jq -r .codeql.veto_applied <<<"$D")"
assert_eq "and the reviewer split survives"       "request-changes" "$(jq -r '.pinned_verdict.reviewer_categories.codex' <<<"$D")"

# An empty fix-plan.md must report has_fix_plan=false — the dispatch reads this
# to decide whether the fix executor has anything to do.
DST3="$(mpr_test_tmpdir fork3)/20260806T140000Z"
mpr_pin_fork_run_dir "$MID" "$DST3"
: > "$DST3/fix-plan.md"
mpr_pin_rewrite_decision "$DST3" "$PROV"
assert_eq "an empty fix plan reports has_fix_plan=false" \
    "false" "$(jq -r .has_fix_plan "$DST3/review-decision.json")"

# ---------------- what the contributor is told ----------------

echo
echo "the published note does not pass a human override off as consensus:"

NOTE="$(mpr_pin_coverage_note "$PROV")"
assert_contains "says a maintainer made the call"   "maintainer"      "$NOTE"
assert_contains "names the reviewer that was used"  "claude"          "$NOTE"
assert_contains "shows the disagreement honestly"   "codex=request-changes" "$NOTE"
assert_contains "names what the combined pass had"  "request-changes" "$NOTE"
# gm-opx75y: review-pr's top-level .reviewer_categories is a bare ARRAY (the
# defunct M4 ship-line axis); zipping it as if it were the named map turns this
# line into "0=auto-merge, 1=fix-merge, 2=fix-merge" — array indices standing in
# for reviewers. That exact text reached a real PR (#5010). make_run's fixture
# now carries both the array (top-level) and the real named map
# (.ambiguity.reviewer_categories), so this guards the actual production shape.
assert_not_contains "does not regress to index-keyed reviewers" "0=auto-merge" "$NOTE"
# The default footer's shape. Emitting it on a pinned run would report the
# ensemble as the decider on precisely the PRs where it was overruled.
assert_not_contains "does not claim a synthesis verdict" "**Synthesis**" "$NOTE"

# ---------------- category classification ----------------

echo
echo "which categories need a fix plan to be actionable:"
for c in fix-merge cherry-pick; do
    if mpr_pin_category_needs_fix_plan "$c"; then record_pass "$c requires a fix plan"
    else record_fail "$c requires a fix plan" "reported not required"; fi
done
for c in auto-merge request-changes close-superseded; do
    if mpr_pin_category_needs_fix_plan "$c"; then record_fail "$c needs no fix plan" "reported required"
    else record_pass "$c needs no fix plan"; fi
done

# ---------------- the glue in run-pr.sh, executed ----------------
#
# prepare_pinned_run is where the lib is sequenced into a usable run dir, and it
# lives in a command script rather than a library. Extract it from the SHIPPED
# file and run it, so this cannot keep passing while the live function rots —
# the same technique as test-nested-repo-guard.sh.

echo
echo "prepare_pinned_run, extracted from the shipped run-pr.sh:"

RUNPR="$PACK_DIR/commands/run-pr.sh"
FN="$(mpr_test_tmpfile prepfn).sh"
awk '/^prepare_pinned_run\(\) \{/,/^\}/' "$RUNPR" > "$FN"
if [[ -s "$FN" ]]; then record_pass "the function is still extractable from run-pr.sh"
else record_fail "the function is still extractable from run-pr.sh" "not found — did it get renamed?"; fi

# A `gh` that answers only the one question prepare_pinned_run asks.
GHDIR="$(mpr_test_tmpdir gh)"
cat > "$GHDIR/gh" <<'FAKEGH'
#!/usr/bin/env bash
# gh pr view -R <repo> <n> --json headRefOid --jq '...'
printf '%s\n' "${FAKE_LIVE_HEAD:-}"
FAKEGH
chmod +x "$GHDIR/gh"

# run_prepare LIVE_HEAD STALE_OK [PIN_RUN_DIR] -> prints "<rc>|<stdout+stderr>"
# Runs in a subshell because every refusal path exits.
run_prepare() {
    local live="$1" stale="$2" pin="${3:-}" out rc
    out="$(
        set +e
        export PATH="$GHDIR:$PATH" FAKE_LIVE_HEAD="$live"
        ARTIFACT_ROOT="$AROOT" OWNER=o REPO_NAME=r PR_NUMBER=42 REPO_FULL="o/r" \
        USE_VERDICT=claude PIN_RUN_DIR="$pin" PIN_STALE_OK="$stale" \
        GC_AGENT=tester RUN_DIR="" \
        bash -c '
            set -uo pipefail
            . "'"$LIB"'"
            . "'"$FN"'"
            prepare_pinned_run || exit $?
            printf "RUN_DIR=%s\n" "$RUN_DIR"
        ' 2>&1
    )"
    rc=$?
    printf '%s|%s' "$rc" "$out"
}

# Synthetic artifact tree: o/r#42, one ensemble run at head deadbeef1234 where
# the ensemble said request-changes and claude said fix-merge.
AROOT="$(mpr_test_tmpdir aroot)"
PRRUNS="$(mpr_pin_runs_dir "$AROOT" o r 42)"
mkdir -p "$PRRUNS"
ERUN="$(make_run "$PRRUNS" 20260805T080000Z deadbeef1234)"
write_intake "$ERUN" claude fix-merge "- edit foo.go, drop the unused import"
write_intake "$ERUN" qwen auto-merge "none"
write_intake "$ERUN" codex request-changes "none"

# --- the head must match ---
res="$(run_prepare "0000000000" false)"
assert_eq "a moved head refuses the pin (exit 2)" "2" "${res%%|*}"
assert_contains "and explains that the plan describes older code" \
    "no longer what would be fixed" "${res#*|}"
assert_eq "and writes NO new run dir" "1" \
    "$(find "$PRRUNS" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"

res="$(run_prepare "" false)"
assert_eq "an unknowable live head refuses too (exit 2)" "2" "${res%%|*}"
assert_contains "rather than guessing" "Refusing rather than guessing" "${res#*|}"

# --- the happy path ---
res="$(run_prepare "deadbeef1234" false)"
rc="${res%%|*}"; out="${res#*|}"
assert_eq "a current head pins cleanly (exit 0)" "0" "$rc"
PINNED="$(sed -n 's/^RUN_DIR=//p' <<<"$out")"
if [[ -n "$PINNED" && -d "$PINNED" ]]; then record_pass "it produced a run dir"
else record_fail "it produced a run dir" "got '$PINNED'"; fi

assert_eq "the dispatch will read the PINNED category" \
    "fix-merge" "$(jq -r .category "$PINNED/review-decision.json")"
assert_eq "with has_fix_plan set so the fix executor engages" \
    "true" "$(jq -r .has_fix_plan "$PINNED/review-decision.json")"
assert_contains "and the fix plan on disk is the reviewer's" \
    "drop the unused import" "$(cat "$PINNED/fix-plan.md")"
assert_eq "the override is recorded on the decision" \
    "claude" "$(jq -r .pinned_verdict.reviewer "$PINNED/review-decision.json")"
assert_eq "provenance is written beside it" \
    "request-changes" "$(jq -r .ensemble_category "$PINNED/pinned-verdict.json")"

# The contributor-facing half.
assert_contains "the review body carries the reviewer's own draft" \
    "Thanks for the patch" "$(cat "$PINNED/gh-review-body.md")"
assert_contains "and opens with the author handle" \
    "@someone" "$(cat "$PINNED/gh-review-body.md")"
assert_contains "and says a maintainer picked this" \
    "maintainer" "$(cat "$PINNED/gh-review-body.md")"
assert_contains "the summary names the source run" \
    "20260805T080000Z" "$(cat "$PINNED/review-summary.md")"

# The whole reason for forking: the ensemble's record must survive a pin.
assert_eq "the source run still says what the ENSEMBLE decided" \
    "request-changes" "$(jq -r .category "$ERUN/review-decision.json")"
if [[ ! -f "$ERUN/pinned-verdict.json" ]]; then record_pass "and carries no pin of its own"
else record_fail "and carries no pin of its own" "the source run was written to"; fi
assert_eq "'latest' now points at the pinned run" \
    "$(basename "$PINNED")" "$(readlink "$PRRUNS/latest")"

# --- --pin-stale-ok is an override, and is recorded as one ---
res="$(run_prepare "cafe99887766" true)"
assert_eq "--pin-stale-ok allows a moved head (exit 0)" "0" "${res%%|*}"
assert_contains "but says so loudly" "WARNING: --pin-stale-ok" "${res#*|}"
PINNED2="$(sed -n 's/^RUN_DIR=//p' <<<"${res#*|}")"
assert_eq "and the record shows the heads did not match" \
    "false" "$(jq -r .head_matched "$PINNED2/pinned-verdict.json")"

# --- an explicit --pin-run-dir is honored ---
res="$(run_prepare "deadbeef1234" false "$ERUN")"
assert_eq "--pin-run-dir pins from that exact run (exit 0)" "0" "${res%%|*}"
res="$(run_prepare "deadbeef1234" false "$AROOT/no-such-run")"
assert_eq "a bad --pin-run-dir refuses (exit 2)" "2" "${res%%|*}"

# --- a fix-merge with no plan is not dispatchable ---
NOPLAN="$(mpr_test_tmpdir noplan)"
NPRUNS="$(mpr_pin_runs_dir "$NOPLAN" o r 42)"
mkdir -p "$NPRUNS"
NPRUN="$(make_run "$NPRUNS" 20260805T090000Z deadbeef1234)"
write_intake "$NPRUN" claude fix-merge "none"
AROOT_SAVE="$AROOT"; AROOT="$NOPLAN"
res="$(run_prepare "deadbeef1234" false)"
assert_eq "a fix-merge with an empty fix plan refuses (exit 2)" "2" "${res%%|*}"
assert_contains "rather than running an executor with nothing to do" \
    "no fix plan" "${res#*|}"
AROOT="$AROOT_SAVE"

# --- nothing to pin at all ---
EMPTY="$(mpr_test_tmpdir empty)"
AROOT_SAVE="$AROOT"; AROOT="$EMPTY"
res="$(run_prepare "deadbeef1234" false)"
assert_eq "no runs for the PR refuses (exit 2)" "2" "${res%%|*}"
assert_contains "and points at reviewing it first" "Review it once first" "${res#*|}"
AROOT="$AROOT_SAVE"

# ---------------- run-pr argument guards ----------------
#
# These run the real command. Each guard below fires during argument validation,
# before PR resolution and before any network call, so the suite stays hermetic.

echo
echo "run-pr refuses a pin it must not take:"

RUNPR="$PACK_DIR/commands/run-pr.sh"

out="$(GC_MPR_QUEUE_RUN=1 bash "$RUNPR" --pr 9999 --repo o/r --use-verdict claude 2>&1)"; rc=$?
assert_eq "the autonomous queue may not pin a verdict (exit 2)" "2" "$rc"
assert_contains "and says why: the ensemble would be blessing itself" "bless" "$out"

out="$(bash "$RUNPR" --pr 9999 --repo o/r --use-verdict gemini 2>&1)"; rc=$?
assert_eq "an unknown reviewer name is rejected (exit 2)" "2" "$rc"
assert_contains "and lists the reviewers that exist" "claude" "$out"

out="$(bash "$RUNPR" --pr 9999 --repo o/r --pin-stale-ok 2>&1)"; rc=$?
assert_eq "--pin-stale-ok without --use-verdict is rejected (exit 2)" "2" "$rc"

out="$(bash "$RUNPR" --help 2>&1)"; rc=$?
assert_eq "--help still works" "0" "$rc"
assert_contains "and documents the flag" "--use-verdict" "$out"

echo
echo "pinned-verdict: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
