#!/usr/bin/env bash
#
# test-generated-artifacts.sh — INCIDENT 2026-08-22 §8, implemented.
#
# THE RULE BEING GUARDED
#
# Committed-but-generated files may be dropped from the model payload ONLY where
# the repository itself regenerates them and diffs the result, in its own CI, on
# the head under review, and publishes that as a check we can read.
#
# The exclusion is licensed by EVIDENCE, never by the filename. A pattern-based
# skip is a published smuggling channel: learn the pattern, put unreviewed code
# behind it, and collect a verdict the reviewer never earned. So the assertions
# that matter most here are the NEGATIVE ones — every path where we must decline
# to exclude:
#
#   * a repo that declares no verifying check          (nearly all of them)
#   * the check exists but FAILED
#   * the check is still PENDING
#   * the check was SKIPPED  <- "absent is not green", with a green tick next to it
#   * the check is missing from the rollup entirely
#   * a file NOT in the declared list, even when the check is green
#
# WHY SKIPPED GETS ITS OWN CASE. ci-gate-lib.sh's classify_ci_state folds SKIPPED
# into "passing", correctly, for "may this PR merge". Here we are asking a
# different question — did anything regenerate this file and check it? — and a
# skipped job regenerated nothing. gascity's preflight job is path-gated, so this
# is reachable in production.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
export PACK_DIR

source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/generated-artifacts-lib.sh
. "$PACK_DIR/scripts/generated-artifacts-lib.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass+1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail+1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

# ---- a fake gh whose rollup we control -------------------------------------
BIN="$(mktemp -d -p "$MPR_TEST_TMPROOT" bin.XXXXXX)"
ROLLUP="$BIN/rollup.json"
cat > "$BIN/gh" <<EOF
#!/usr/bin/env bash
# only implements: gh pr view -R <repo> <pr> --json statusCheckRollup
cat "$ROLLUP"
EOF
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH"

set_check() {  # <name> <conclusion>   ; empty name => rollup without our check
    if [[ -z "${1:-}" ]]; then
        echo '{"statusCheckRollup":[{"name":"Some Other Check","conclusion":"SUCCESS"}]}' > "$ROLLUP"
    else
        printf '{"statusCheckRollup":[{"name":"Some Other Check","conclusion":"SUCCESS"},{"name":"%s","conclusion":"%s"}]}\n' \
            "$1" "$2" > "$ROLLUP"
    fi
}

GASCITY="gastownhall/gascity"
CHECK="Preflight / generated artifacts"

# ---- 1. conclusion mapping --------------------------------------------------

set_check "$CHECK" SUCCESS
assert_eq "conclusion.success" "$(mpr_generated_check_conclusion "$GASCITY" 1 "$CHECK")" "SUCCESS"
set_check "$CHECK" FAILURE
assert_eq "conclusion.failure" "$(mpr_generated_check_conclusion "$GASCITY" 1 "$CHECK")" "FAILURE"
set_check "$CHECK" IN_PROGRESS
assert_eq "conclusion.pending" "$(mpr_generated_check_conclusion "$GASCITY" 1 "$CHECK")" "PENDING"
# THE ONE THAT MATTERS: a skipped job proved nothing.
set_check "$CHECK" SKIPPED
assert_eq "conclusion.skipped_is_absent" "$(mpr_generated_check_conclusion "$GASCITY" 1 "$CHECK")" "ABSENT"
set_check "$CHECK" NEUTRAL
assert_eq "conclusion.neutral_is_absent" "$(mpr_generated_check_conclusion "$GASCITY" 1 "$CHECK")" "ABSENT"
set_check "" ""
assert_eq "conclusion.missing_is_absent" "$(mpr_generated_check_conclusion "$GASCITY" 1 "$CHECK")" "ABSENT"

# ---- 2. excludable set: only on a green declared check ----------------------

set_check "$CHECK" SUCCESS
assert_eq "excludable.green_yields_paths" \
    "$( [[ "$(mpr_generated_excludable "$GASCITY" 1 2>/dev/null | wc -l)" -gt 0 ]] && echo yes || echo no )" "yes"

for state in FAILURE IN_PROGRESS SKIPPED; do
    set_check "$CHECK" "$state"
    assert_eq "excludable.no_exclusion_when_$state" \
        "$(mpr_generated_excludable "$GASCITY" 1 2>/dev/null | wc -l)" "0"
done

# THE HEADLINE CASE. A repo with no declared verifying check excludes nothing,
# no matter what its CI happens to be doing. This is the normal state of the
# world — gascity is the exception, not the template.
set_check "$CHECK" SUCCESS
assert_eq "excludable.undeclared_repo_excludes_nothing" \
    "$(mpr_generated_excludable "some/unconfigured-repo" 1 2>/dev/null | wc -l)" "0"
assert_eq "excludable.undeclared_repo_beads" \
    "$(mpr_generated_excludable "gastownhall/beads" 1 2>/dev/null | wc -l)" "0"

# ---- 3. path matching -------------------------------------------------------

PATS=("internal/api/dashboardspa/dist/**" "internal/api/openapi.json" "docs/reference/cli.md")
mpr_path_matches_patterns "internal/api/openapi.json" "${PATS[@]}" \
    && record_pass "match.exact" || record_fail "match.exact" "exact path not matched"
mpr_path_matches_patterns "internal/api/dashboardspa/dist/assets/index-BZ7F484z.js" "${PATS[@]}" \
    && record_pass "match.tree_glob" || record_fail "match.tree_glob" "nested path under /** not matched"
mpr_path_matches_patterns "internal/api/handler_sessions.go" "${PATS[@]}" \
    && record_fail "match.unrelated_not_matched" "a hand-written file matched a generated pattern" \
    || record_pass "match.unrelated_not_matched"
# The smuggling guard: a lookalike outside the declared tree is NOT covered.
mpr_path_matches_patterns "internal/api/dashboardspa/dist-evil/payload.js" "${PATS[@]}" \
    && record_fail "match.lookalike_rejected" "a path outside the declared tree was treated as generated" \
    || record_pass "match.lookalike_rejected"

# ---- 4. the diff filter -----------------------------------------------------

RD="$(mktemp -d -p "$MPR_TEST_TMPROOT" run.XXXXXX)"
cat > "$RD/files.txt" <<'EOF'
internal/api/handler_sessions.go
internal/api/openapi.json
internal/api/dashboardspa/dist/assets/index-abc.js
README.md
EOF
cat > "$RD/diff.patch" <<'EOF'
diff --git a/internal/api/handler_sessions.go b/internal/api/handler_sessions.go
index 111..222 100644
--- a/internal/api/handler_sessions.go
+++ b/internal/api/handler_sessions.go
@@ -1 +1 @@
-old handler
+new handler
diff --git a/internal/api/openapi.json b/internal/api/openapi.json
index 333..444 100644
--- a/internal/api/openapi.json
+++ b/internal/api/openapi.json
@@ -1 +1 @@
-GENERATED SPEC OLD
+GENERATED SPEC NEW
diff --git a/internal/api/dashboardspa/dist/assets/index-abc.js b/internal/api/dashboardspa/dist/assets/index-abc.js
index 555..666 100644
--- a/internal/api/dashboardspa/dist/assets/index-abc.js
+++ b/internal/api/dashboardspa/dist/assets/index-abc.js
@@ -1 +1 @@
-GENERATED BUNDLE OLD
+GENERATED BUNDLE NEW
diff --git a/README.md b/README.md
index 777..888 100644
--- a/README.md
+++ b/README.md
@@ -1 +1 @@
-docs old
+docs new
EOF

set_check "$CHECK" SUCCESS
mpr_apply_generated_exclusions "$RD" "$GASCITY" 1 2>/dev/null

grep -q "new handler" "$RD/diff.patch" \
    && record_pass "filter.keeps_handwritten" || record_fail "filter.keeps_handwritten" "hand-written hunk was dropped"
grep -q "docs new" "$RD/diff.patch" \
    && record_pass "filter.keeps_unrelated" || record_fail "filter.keeps_unrelated" "unrelated file was dropped"
grep -q "GENERATED SPEC NEW" "$RD/diff.patch" \
    && record_fail "filter.drops_generated_spec" "declared generated file survived in the payload" \
    || record_pass "filter.drops_generated_spec"
grep -q "GENERATED BUNDLE NEW" "$RD/diff.patch" \
    && record_fail "filter.drops_generated_bundle" "declared generated tree survived in the payload" \
    || record_pass "filter.drops_generated_bundle"

# The evidence must survive: a verdict citing an exclusion has to be auditable
# against what was actually withheld.
grep -q "GENERATED BUNDLE NEW" "$RD/diff.full.patch" 2>/dev/null \
    && record_pass "filter.preserves_full_diff" \
    || record_fail "filter.preserves_full_diff" "the unfiltered diff was not preserved"
assert_eq "filter.records_count" \
    "$(jq -r '.excluded_count' "$RD/generated-exclusions.json" 2>/dev/null)" "2"
assert_eq "filter.records_citation" \
    "$(jq -r '.verify_check' "$RD/generated-exclusions.json" 2>/dev/null)" "$CHECK"

# The reviewer must be TOLD, or absence reads as "not changed".
notice="$(mpr_generated_exclusion_notice "$RD")"
[[ "$notice" == *"$CHECK"* ]] \
    && record_pass "notice.cites_the_check" || record_fail "notice.cites_the_check" "notice omits the authority"
[[ "$notice" == *"did not change them"* ]] \
    && record_pass "notice.warns_against_misreading" \
    || record_fail "notice.warns_against_misreading" "notice does not warn that absence != unchanged"

# ---- 5. a RED check leaves the payload completely untouched -----------------

RD2="$(mktemp -d -p "$MPR_TEST_TMPROOT" run2.XXXXXX)"
cp "$RD/diff.full.patch" "$RD2/diff.patch"
cp "$RD/files.txt" "$RD2/files.txt"
before="$(wc -c < "$RD2/diff.patch")"
set_check "$CHECK" FAILURE
mpr_apply_generated_exclusions "$RD2" "$GASCITY" 1 2>/dev/null
assert_eq "red_check.diff_untouched" "$(wc -c < "$RD2/diff.patch")" "$before"
[[ -f "$RD2/generated-exclusions.json" ]] \
    && record_fail "red_check.no_citation_written" "wrote a citation for a check that failed" \
    || record_pass "red_check.no_citation_written"

# ---- 6. fail-open on an unparseable section --------------------------------

RD3="$(mktemp -d -p "$MPR_TEST_TMPROOT" run3.XXXXXX)"
printf 'internal/api/openapi.json\n' > "$RD3/files.txt"
cat > "$RD3/diff.patch" <<'EOF'
diff --git weird-header-without-prefixes
@@ -1 +1 @@
-KEEP ME
+KEEP ME TOO
EOF
set_check "$CHECK" SUCCESS
mpr_apply_generated_exclusions "$RD3" "$GASCITY" 1 2>/dev/null
grep -q "KEEP ME TOO" "$RD3/diff.patch" \
    && record_pass "failopen.unparseable_section_kept" \
    || record_fail "failopen.unparseable_section_kept" "an unparseable header caused content to be dropped"

# ---- 7. THE SAFETY PROPERTY, proved by exhaustion -------------------------
#
# Stated as an invariant rather than a collection of cases:
#
#   The payload is modified for EXACTLY ONE combination — a repo that explicitly
#   declares a verify_check AND a paths list, whose named check concluded
#   SUCCESS on this head. In every other cell of the matrix the diff must come
#   out BYTE-IDENTICAL to what went in.
#
# Asserting byte-identity rather than "no exclusions recorded" is deliberate: it
# catches a partial filter, a stray rewrite, or a trailing-newline change that a
# count-based assertion would sail past.
GOLDEN="$(mktemp -p "$MPR_TEST_TMPROOT" golden.XXXXXX)"
cp "$RD/diff.full.patch" "$GOLDEN"
GOLDEN_SUM="$(md5sum < "$GOLDEN" | cut -d" " -f1)"

matrix_case() {  # <label> <repo> <check-name-in-rollup> <conclusion> <expect: filtered|untouched>
    local label="$1" repo="$2" cname="$3" concl="$4" expect="$5" d sum
    d="$(mktemp -d -p "$MPR_TEST_TMPROOT" mx.XXXXXX)"
    cp "$GOLDEN" "$d/diff.patch"
    cp "$RD/files.txt" "$d/files.txt"
    if [[ -z "$cname" ]]; then set_check "" ""; else set_check "$cname" "$concl"; fi
    mpr_apply_generated_exclusions "$d" "$repo" 1 2>/dev/null
    sum="$(md5sum < "$d/diff.patch" | cut -d" " -f1)"
    if [[ "$expect" == "untouched" ]]; then
        if [[ "$sum" == "$GOLDEN_SUM" ]]; then record_pass "matrix.$label"
        else record_fail "matrix.$label" "PAYLOAD WAS FILTERED WITHOUT A LICENSED GREEN CHECK"; fi
    else
        if [[ "$sum" != "$GOLDEN_SUM" ]]; then record_pass "matrix.$label"
        else record_fail "matrix.$label" "the one licensed case did not filter"; fi
    fi
    rm -rf "$d"
}

# The single licensed cell.
matrix_case "declared+SUCCESS_filters" "$GASCITY" "$CHECK" SUCCESS filtered

# Same repo, every non-SUCCESS conclusion.
for st in FAILURE ERROR CANCELLED TIMED_OUT ACTION_REQUIRED PENDING QUEUED IN_PROGRESS SKIPPED NEUTRAL STALE ""; do
    matrix_case "declared_${st:-EMPTYCONCL}_untouched" "$GASCITY" "$CHECK" "${st:-UNKNOWN}" untouched
done

# The declared check simply absent from the rollup.
matrix_case "declared_check_missing_untouched" "$GASCITY" "" "" untouched

# Every OTHER repo, including ones we configure for other purposes, and with a
# green check sitting right there in the rollup to tempt it.
for r in "gastownhall/beads" "OakfernStudios/OFClient" "quad341/driftpad"          "some/unconfigured-repo" "evil/lookalike" "gastownhall/gascity-fork"; do
    matrix_case "other_repo_${r//[^A-Za-z0-9]/_}_untouched" "$r" "$CHECK" SUCCESS untouched
done

# A malformed repo argument must not fall through to anything.
matrix_case "empty_repo_untouched" "" "$CHECK" SUCCESS untouched

# ---- 8. half-declarations are inert ---------------------------------------
#
# POLICIES entries layer over DEFAULT_POLICY with a SHALLOW merge, so declaring
# generated_artifacts at all REPLACES the whole dict. The likely mistake is
# adding paths and forgetting the check — that must exclude nothing, not
# exclude everything on no evidence.
HALF="$(mktemp -d -p "$MPR_TEST_TMPROOT" half.XXXXXX)"
cat > "$HALF/repo-policy.py" <<'PYEOF'
#!/usr/bin/env python3
import json, sys
print(json.dumps({"generated_artifacts": {"paths": ["internal/api/openapi.json"]}}))
PYEOF
mkdir -p "$HALF/scripts"; mv "$HALF/repo-policy.py" "$HALF/scripts/"
d="$(mktemp -d -p "$MPR_TEST_TMPROOT" halfrun.XXXXXX)"
cp "$GOLDEN" "$d/diff.patch"; cp "$RD/files.txt" "$d/files.txt"
set_check "$CHECK" SUCCESS
( PACK_DIR="$HALF"; mpr_apply_generated_exclusions "$d" "$GASCITY" 1 2>/dev/null )
assert_eq "half_declaration.paths_without_check_is_inert"     "$(md5sum < "$d/diff.patch" | cut -d' ' -f1)" "$GOLDEN_SUM"

cat > "$HALF/scripts/repo-policy.py" <<'PYEOF'
#!/usr/bin/env python3
import json, sys
print(json.dumps({"generated_artifacts": {"verify_check": "Preflight / generated artifacts"}}))
PYEOF
cp "$GOLDEN" "$d/diff.patch"
( PACK_DIR="$HALF"; mpr_apply_generated_exclusions "$d" "$GASCITY" 1 2>/dev/null )
assert_eq "half_declaration.check_without_paths_is_inert"     "$(md5sum < "$d/diff.patch" | cut -d' ' -f1)" "$GOLDEN_SUM"

# An unreadable / crashing policy script must also be inert.
cat > "$HALF/scripts/repo-policy.py" <<'PYEOF'
#!/usr/bin/env python3
raise SystemExit("boom")
PYEOF
cp "$GOLDEN" "$d/diff.patch"
( PACK_DIR="$HALF"; mpr_apply_generated_exclusions "$d" "$GASCITY" 1 2>/dev/null )
assert_eq "half_declaration.broken_policy_is_inert"     "$(md5sum < "$d/diff.patch" | cut -d' ' -f1)" "$GOLDEN_SUM"

# ---- 9. mpr_generated_declared_paths: paths regardless of conclusion ------
#
# gm-70khbi / gastownhall/gascity#5417: unlike mpr_generated_excludable, this
# is NOT an exclusion authority — it must echo the declared paths even when
# the check is red, pending, or absent, since it exists solely to answer a
# hypothetical ("would it fit IF this had gone green").

for state in SUCCESS FAILURE IN_PROGRESS SKIPPED; do
    set_check "$CHECK" "$state"
    assert_eq "declared_paths.ignores_conclusion_$state" \
        "$([[ "$(mpr_generated_declared_paths "$GASCITY" 2>/dev/null | wc -l)" -gt 0 ]] && echo yes || echo no)" "yes"
done

set_check "" ""
assert_eq "declared_paths.ignores_missing_check_in_rollup" \
    "$([[ "$(mpr_generated_declared_paths "$GASCITY" 2>/dev/null | wc -l)" -gt 0 ]] && echo yes || echo no)" "yes"

set_check "$CHECK" SUCCESS
assert_eq "declared_paths.undeclared_repo_empty" \
    "$(mpr_generated_declared_paths "some/unconfigured-repo" 2>/dev/null | wc -l)" "0"

# It never writes any of the real mechanism's reserved filenames — it is a
# pure, read-only answer to a hypothetical.
DPD="$(mktemp -d -p "$MPR_TEST_TMPROOT" declpaths.XXXXXX)"
( cd "$DPD" && mpr_generated_declared_paths "$GASCITY" >/dev/null 2>&1 )
for reserved in diff.full.patch generated-exclusions.json .generated-excluded.paths; do
    [[ -e "$DPD/$reserved" ]] \
        && record_fail "declared_paths.no_reserved_file_$reserved" "wrote $reserved as a side effect" \
        || record_pass "declared_paths.no_reserved_file_$reserved"
done

# ---- 10. mpr_generated_hypothetical_fit --------------------------------
#
# gm-70khbi: answers "would the diff fit under the size ceiling IF the
# declared generated paths were excluded" without touching diff.patch, so an
# ABSENT/PENDING generated-artifacts check (stale head, or still running) can
# be told apart from a genuinely oversized diff BEFORE a split-ask fires.

HF="$(mktemp -d -p "$MPR_TEST_TMPROOT" hypofit.XXXXXX)"
cp "$RD/files.txt" "$HF/files.txt"
cp "$RD/diff.full.patch" "$HF/diff.patch" 2>/dev/null || cp "$GOLDEN" "$HF/diff.patch"
HF_BYTES="$(wc -c < "$HF/diff.patch")"
HF_LINES="$(wc -l < "$HF/diff.patch")"

# The declared-generated sections (openapi.json + the dist bundle) make up
# most of this fixture's bytes — a ceiling comfortably below the whole diff
# but above what's left once they're excluded must read "fits". Conclusion
# (SUCCESS/PENDING/ABSENT/etc.) is irrelevant to this function by design; the
# caller decides what to do with fits/over/unknown.
FIT_BYTE_CEILING=$(( HF_BYTES - 40 ))
assert_eq "hypofit.absent_or_pending_fits" \
    "$(mpr_generated_hypothetical_fit "$HF" "$GASCITY" "$FIT_BYTE_CEILING" 0)" "fits"

# A ceiling below even the POST-exclusion size must still read "over" — a
# stale check does not manufacture headroom that was never there.
assert_eq "hypofit.still_over_after_exclusion" \
    "$(mpr_generated_hypothetical_fit "$HF" "$GASCITY" 10 0)" "over"

# Line-ceiling dimension, independently of the byte ceiling (0 = disabled).
FIT_LINE_CEILING=$(( HF_LINES - 2 ))
assert_eq "hypofit.line_ceiling_fits" \
    "$(mpr_generated_hypothetical_fit "$HF" "$GASCITY" 0 "$FIT_LINE_CEILING")" "fits"
assert_eq "hypofit.line_ceiling_over" \
    "$(mpr_generated_hypothetical_fit "$HF" "$GASCITY" 0 1)" "over"

# Both ceilings disabled (0/0, this pack's convention) can never be "over".
assert_eq "hypofit.both_ceilings_disabled_is_fits" \
    "$(mpr_generated_hypothetical_fit "$HF" "$GASCITY" 0 0)" "fits"

# No declared paths at all -> unknown, never a guess.
assert_eq "hypofit.undeclared_repo_unknown" \
    "$(mpr_generated_hypothetical_fit "$HF" "some/unconfigured-repo" 10 0)" "unknown"

# Missing/empty run-dir inputs -> unknown, same fail-safe posture as
# mpr_apply_generated_exclusions.
HF_EMPTY="$(mktemp -d -p "$MPR_TEST_TMPROOT" hypofitempty.XXXXXX)"
assert_eq "hypofit.missing_diff_patch_unknown" \
    "$(mpr_generated_hypothetical_fit "$HF_EMPTY" "$GASCITY" 10 0)" "unknown"
cp "$HF/diff.patch" "$HF_EMPTY/diff.patch"
assert_eq "hypofit.missing_files_txt_unknown" \
    "$(mpr_generated_hypothetical_fit "$HF_EMPTY" "$GASCITY" 10 0)" "unknown"
assert_eq "hypofit.nonexistent_rundir_unknown" \
    "$(mpr_generated_hypothetical_fit "$HF_EMPTY/does-not-exist" "$GASCITY" 10 0)" "unknown"

# A fixture where NONE of the changed files match a declared pattern (all
# hand-written) -> unknown: there is nothing a green check could exclude, so
# there is no hypothetical to test.
HF_NOMATCH="$(mktemp -d -p "$MPR_TEST_TMPROOT" hypofitnomatch.XXXXXX)"
printf 'README.md\n' > "$HF_NOMATCH/files.txt"
cat > "$HF_NOMATCH/diff.patch" <<'EOF'
diff --git a/README.md b/README.md
index 777..888 100644
--- a/README.md
+++ b/README.md
@@ -1 +1 @@
-docs old
+docs new
EOF
assert_eq "hypofit.no_matching_files_unknown" \
    "$(mpr_generated_hypothetical_fit "$HF_NOMATCH" "$GASCITY" 10 0)" "unknown"

# It must NEVER write any of the real mechanism's reserved filenames, and it
# must leave the real diff.patch it read completely untouched — this is
# purely a read-only hypothetical, never a side channel into the actual
# exclusion mechanism.
HF_BEFORE_SUM="$(md5sum < "$HF/diff.patch" | cut -d' ' -f1)"
mpr_generated_hypothetical_fit "$HF" "$GASCITY" "$FIT_BYTE_CEILING" 0 >/dev/null 2>&1
assert_eq "hypofit.leaves_diff_patch_untouched" "$(md5sum < "$HF/diff.patch" | cut -d' ' -f1)" "$HF_BEFORE_SUM"
for reserved in diff.full.patch generated-exclusions.json .generated-excluded.paths; do
    [[ -e "$HF/$reserved" ]] \
        && record_fail "hypofit.no_reserved_file_$reserved" "wrote $reserved as a side effect" \
        || record_pass "hypofit.no_reserved_file_$reserved"
done

# ---- 11. run-pr.sh wiring (grep-based; fails if a refactor unwires it) ----
#
# handle_skip_too_large tests the hypothetical BEFORE deciding a diff is
# genuinely too large: a PENDING check whose hypothetical fits must DEFER
# (exit 75) strictly before the publish-result.json write (a terminal
# artifact the queue depends on — writing it and then exiting 75 would
# desync run-pr.sh's own state from what the queue believes happened), and an
# ABSENT check whose hypothetical fits must route to the new
# diff_over_ceiling_needs_refresh kind rather than either pre-existing kind.
RUN_PR="$PACK_DIR/commands/run-pr.sh"
[[ -f "$RUN_PR" ]] || { echo "FATAL: missing $RUN_PR" >&2; exit 2; }
SKIP_BODY="$(sed -n '/^handle_skip_too_large() {/,/^}/p' "$RUN_PR")"
[[ -n "$SKIP_BODY" ]] || { echo "FATAL: could not extract handle_skip_too_large body" >&2; exit 2; }

case_hypothetical_fit_called() {
    grep -q 'mpr_generated_hypothetical_fit' <<<"$SKIP_BODY" \
        && record_pass "wired.hypothetical_fit_called" \
        || record_fail "wired.hypothetical_fit_called" "handle_skip_too_large does not call mpr_generated_hypothetical_fit"
}

case_check_conclusion_uses_declared_check() {
    # Must read the repo's OWN declared check name (via mpr_generated_policy),
    # never a hardcoded string — a repo-specific check name is the whole point
    # of repo-policy.py's generated_artifacts.verify_check field.
    if grep -q 'mpr_generated_policy "\$REPO_FULL"' <<<"$SKIP_BODY" \
        && grep -qE 'mpr_generated_check_conclusion "\$REPO_FULL" "\$PR_NUMBER" "\$gen_check"' <<<"$SKIP_BODY"; then
        record_pass "wired.conclusion_uses_declared_check"
    else
        record_fail "wired.conclusion_uses_declared_check" "gen_check is not sourced from mpr_generated_policy / threaded into mpr_generated_check_conclusion"
    fi
}

case_pending_fits_exits_75() {
    if grep -q '"\$gen_concl" == "PENDING"' <<<"$SKIP_BODY" \
        && grep -q '"\$gen_fit" == "fits"' <<<"$SKIP_BODY" \
        && grep -q 'exit 75' <<<"$SKIP_BODY"; then
        record_pass "wired.pending_fits_exits_75"
    else
        record_fail "wired.pending_fits_exits_75" "no PENDING+fits-gated exit 75 found"
    fi
}

case_exit75_precedes_publish_result() {
    # Line numbers relative to the extracted function body (not the whole
    # file), so this survives unrelated edits elsewhere in run-pr.sh.
    local ln_exit ln_publish
    ln_exit="$(grep -n 'exit 75' <<<"$SKIP_BODY" | tail -n1 | cut -d: -f1)"
    ln_publish="$(grep -n '> "\$RUN_DIR/publish-result.json"' <<<"$SKIP_BODY" | head -n1 | cut -d: -f1)"
    if [[ -n "$ln_exit" && -n "$ln_publish" ]] && (( ln_exit < ln_publish )); then
        record_pass "wired.exit75_precedes_publish_result"
    else
        record_fail "wired.exit75_precedes_publish_result" "exit75=$ln_exit publish=$ln_publish"
    fi
}

case_absent_fits_uses_new_kind() {
    if grep -q 'absent_would_fit="true"' <<<"$SKIP_BODY" \
        && grep -q 'tl_kind="diff_over_ceiling_needs_refresh"' <<<"$SKIP_BODY"; then
        record_pass "wired.absent_fits_uses_new_kind"
    else
        record_fail "wired.absent_fits_uses_new_kind" "absent_would_fit does not drive tl_kind=diff_over_ceiling_needs_refresh"
    fi
}

case_absent_fits_overrides_mayor_note_too() {
    # Both audiences (mayor bead/mail via split_ask_note, and the contributor
    # via tl_kind) must be told the truth — not just one of them.
    grep -q 'absent_would_fit' <<<"$SKIP_BODY" \
        && grep -c 'absent_would_fit' <<<"$SKIP_BODY" | grep -qE '^[3-9]|^[1-9][0-9]+$' \
        && record_pass "wired.absent_fits_drives_both_audiences" \
        || record_fail "wired.absent_fits_drives_both_audiences" "absent_would_fit appears to gate only one audience"
}

case_gen_check_threaded_into_comment_body() {
    # The refresh-kind message needs to NAME the check; gen_check must reach
    # mpr_too_large_comment_body as its 8th positional arg.
    grep -qE 'mpr_too_large_comment_body "\$tl_kind" "\$AUTHOR_LOGIN"' <<<"$SKIP_BODY" \
        && grep -q '"\$head_sha" "\$gen_check"' <<<"$SKIP_BODY" \
        && record_pass "wired.gen_check_threaded_into_comment_body" \
        || record_fail "wired.gen_check_threaded_into_comment_body" "gen_check is not passed through to mpr_too_large_comment_body"
}

case_hypothetical_fit_called
case_check_conclusion_uses_declared_check
case_pending_fits_exits_75
case_exit75_precedes_publish_result
case_absent_fits_uses_new_kind
case_absent_fits_overrides_mayor_note_too
case_gen_check_threaded_into_comment_body

echo
echo "generated-artifacts: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
