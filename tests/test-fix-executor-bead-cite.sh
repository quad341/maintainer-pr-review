#!/usr/bin/env bash
#
# test-fix-executor-bead-cite.sh — ga-8njmn3: fix-executor commits can now cite
# the bead they're working under, so the deployer's assert_deploy_ancestry_scope
# gate can accept them.
#
# THE BUG: mpr's fix-merge/cherry-pick path runs a model on a clean checkout of
# the contributor's PR branch, and the model commits the fix itself
# (fix-executor-prompt.txt tells it to). That commit's message never cited any
# bead id — the PR's tracking bead lives in mpr's own context and was never
# passed into the executor's prompt at all. When such a commit later rode a
# deploy, assert_deploy_ancestry_scope (packs/actual/deployer/scripts/
# rebase-resolve-lib.sh) requires every non-merge commit's message to literally
# contain one of the deploy's accepted bead ids — this commit had none, so the
# gate correctly refused (rebase-resolve-lib.sh rc 21). Confirmed on
# builder/ga-1qepfl, commit 7f429ca5e06deb035f39af4b987eea10a5f5bda1, which
# stalled a 5-bead chain from 2026-08-19 until the mayor manually filed and
# assigned ga-3d579a as a post-hoc workaround.
#
# THE FIX is narrow and additive, not "always create a tracking bead": rig-scoped
# builder branches are reliably bead-per-branch (builder/<bead-id>[.<subtask>]
# [-<slug>] — see gc-management CLAUDE.md's branch-naming note). When the PR's
# head_ref follows that exact, well-established shape, run_fix_executor derives
# the branch's own id and feeds it to the model as a `BEAD:` context line;
# fix-executor-prompt.txt instructs the model to cite it in the commit subject
# when present, and to invent nothing when absent. Anything that doesn't match
# — external contributor forks, other internal branch families (backup/...,
# adopt-pr/..., bead-leaks/..., _wip-..., agent/...), city-scope singleton
# branches like pack-author's own gc-pack-author.pack-author-* — yields no id,
# and behavior is unchanged from today (gate refuses, a human intervenes, same
# as the ga-3d579a precedent).
#
# Blast radius of a parsing MISTAKE is bounded by construction: the gate only
# ever substring-matches a caller-supplied accepted-id list; a wrongly-derived
# citation either happens to match (fine) or doesn't (identical to citing
# nothing — the gate still refuses exactly as it does today). It can never
# cause the gate to accept something it shouldn't, so this mechanism cannot make
# ancestry-scope enforcement weaker than it already is.
#
# gm-f8kr35 EXTENSION: mpr now reviews and merges deployer PRs too, which live
# on deploy/<bead-id>-gate (resolve_deploy_branch_target's only output shape,
# packs/actual/deployer/scripts/rebase-resolve-lib.sh) — the same citation gap
# applies there and is now the common case, not the edge case. The derivation
# gained a second, narrower branch: anchored on the literal "-gate" suffix,
# since that's the only deploy/ shape the deployer ever produces.
#
# MODEL (mirrors test-model-commit-guard.sh / test-fix-executor-noop-status.sh):
#   §A unit     — the REAL derivation snippet, extracted from run-pr.sh and
#                 driven against a wide sample of real branch-name shapes
#                 (gascity `git branch -a` / `git ls-remote` output), including
#                 every family that must NOT match.
#   §B contract — grep-based wiring: the derivation runs before the prompt is
#                 assembled; the BEAD line is conditional (never emitted empty);
#                 fix-executor-prompt.txt carries the citation instruction AND
#                 the "do not invent one" safety clause.
#   §C policy   — the real derivation + the real conditional-echo, extracted and
#                 evaluated together, build an assembled-prompt fragment for a
#                 matching and a non-matching head_ref and assert the BEAD line
#                 is present/absent and exactly correct in each case.
#
# Hermetic: pure string/regex logic in a tmpdir. No network, clone, model, or
# clock dependence.
#
# Exits 0 only if every assertion passes.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
PROMPT_TXT="$PACK_DIR/scripts/fix-executor-prompt.txt"

[[ -f "$RUN_PR" ]] || { echo "FATAL: missing $RUN_PR" >&2; exit 2; }
[[ -f "$PROMPT_TXT" ]] || { echo "FATAL: missing $PROMPT_TXT" >&2; exit 2; }

source "$TEST_DIR/lib/tmp.sh"
ROOT="$(mpr_test_tmpdir bead-cite)"

pass=0
fail=0
record_pass() { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
record_fail() { fail=$((fail + 1)); printf 'FAIL: %s — %s\n' "$1" "${2:-}"; }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected [$2] got [$3]"; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "'$3' not found in: $2"; fi; }
assert_not_contains() { if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "unexpected '$3' found in: $2"; fi; }

# ---------------------------------------------------------------------------
# §A UNIT — the REAL derivation snippet, extracted from run-pr.sh
# ---------------------------------------------------------------------------
# Pull the lines between `local fix_bead_id=""` and its closing `fi` out of
# run_fix_executor so the test drives the ACTUAL code. Whitespace-tolerant end
# match so reindentation doesn't silently break extraction into a false pass.
DERIVE_SNIPPET="$(awk '
  /local fix_bead_id=""/ {grab=1}
  grab {print; if ($0 ~ /^[[:space:]]*fi[[:space:]]*$/) exit}
' "$RUN_PR")"

if [[ -n "$DERIVE_SNIPPET" ]]; then
    record_pass "derive_snippet_extracted_from_source"
else
    record_fail "derive_snippet_extracted_from_source" "could not locate fix_bead_id derivation in run-pr.sh"
fi

derive_bead_id() {
    local head_ref="$1"
    eval "$DERIVE_SNIPPET"
    printf '%s' "$fix_bead_id"
}

# Real builder/ shapes sampled from gascity `git branch -a` / `git ls-remote
# --heads origin` — the exact convention this mechanism targets.
assert_eq "derive: bare id"                  "ga-1qepfl"     "$(derive_bead_id 'builder/ga-1qepfl')"
assert_eq "derive: bare id, other rig prefix" "gm-u596tu"     "$(derive_bead_id 'builder/gm-u596tu')"
assert_eq "derive: single-level subtask"     "ga-42mt5x.9"   "$(derive_bead_id 'builder/ga-42mt5x.9-eventstest-hang-budget')"
assert_eq "derive: two-level subtask"        "ga-1xcg0l.3.1" "$(derive_bead_id 'builder/ga-1xcg0l.3.1-freshmain')"
assert_eq "derive: dotted subtask, no digits after" "crn-gvq5l.1" "$(derive_bead_id 'builder/crn-gvq5l.1')"
assert_eq "derive: long descriptive slug, no dot"   "ga-0t1lfm"   "$(derive_bead_id 'builder/ga-0t1lfm-hook-filter-fix-rebase20260824')"
assert_eq "derive: bare hyphen-digit suffix (not part of id)" "ga-0hhpny" "$(derive_bead_id 'builder/ga-0hhpny-1')"
assert_eq "derive: subtask + slug"           "ga-2znrco.4"   "$(derive_bead_id 'builder/ga-2znrco.4-mail-retention')"

# deploy/<bead-id>-gate — resolve_deploy_branch_target's only output shape
# (gm-f8kr35). Same id-shape group as builder/, anchored on -gate instead.
assert_eq "derive: deploy gate branch"        "ga-1qepfl"     "$(derive_bead_id 'deploy/ga-1qepfl-gate')"
assert_eq "derive: deploy gate, dotted subtask" "gm-f8kr35.2" "$(derive_bead_id 'deploy/gm-f8kr35.2-gate')"
assert_eq "derive: deploy gate, other rig prefix" "crn-d3h"  "$(derive_bead_id 'deploy/crn-d3h-gate')"

# Families that must NOT yield an id — the safety half of this mechanism.
assert_eq "reject: backup branch"            ""              "$(derive_bead_id 'backup/ga-1qepfl-pr123-pre-rebase-20260101')"
assert_eq "reject: adopt-pr branch"          ""              "$(derive_bead_id 'adopt-pr/123-followup-ga-1qepfl')"
assert_eq "reject: bead-leaks branch"        ""              "$(derive_bead_id 'bead-leaks/42-description')"
assert_eq "reject: _wip branch"              ""              "$(derive_bead_id '_wip-ga-1qepfl-description')"
assert_eq "reject: agent/ branch"            ""              "$(derive_bead_id 'agent/split-whitespace-mail-ids')"
assert_eq "reject: city-scope singleton branch (pack-author's own)" "" "$(derive_bead_id 'gc-pack-author.pack-author-gm-heag1')"
assert_eq "reject: arbitrary external-contributor branch" "" "$(derive_bead_id 'add-dark-mode-toggle')"
assert_eq "reject: benchmarks branch"        ""              "$(derive_bead_id 'benchmarks/coordstore-harness')"
assert_eq "reject: empty head_ref"           ""              "$(derive_bead_id '')"
assert_eq "reject: deploy branch missing -gate suffix" ""    "$(derive_bead_id 'deploy/ga-1qepfl')"
assert_eq "reject: release/<slug> rollup branch (not deploy/, not bead-id-shaped)" "" "$(derive_bead_id 'release/narrow-the-slow-path')"

# ---------------------------------------------------------------------------
# §B CONTRACT — wiring assertions on the shipped source
# ---------------------------------------------------------------------------
# Derivation must run before the prompt is assembled, else fix_bead_id is
# referenced before it's set (empty by accident, not by design).
derive_line="$(grep -n 'local fix_bead_id=""' "$RUN_PR" | head -1 | cut -d: -f1)"
assemble_line="$(grep -n '# Build the fix-executor input\.' "$RUN_PR" | head -1 | cut -d: -f1)"
if [[ -n "$derive_line" && -n "$assemble_line" && "$derive_line" -lt "$assemble_line" ]]; then
    record_pass "contract: derivation precedes prompt assembly"
else
    record_fail "contract: derivation precedes prompt assembly" "derive@$derive_line assemble@$assemble_line"
fi

# The BEAD line must be conditional — never printed empty. A bare
# `echo "BEAD: $fix_bead_id"` with no guard would emit `BEAD: ` on every
# non-matching branch, which is worse than useless: it reads as a real (empty)
# field to the model instead of the field being absent.
if grep -qE 'if \[\[ -n "\$fix_bead_id" \]\]; then' "$RUN_PR"; then
    record_pass "contract: BEAD line is gated on non-empty fix_bead_id"
else
    record_fail "contract: BEAD line is gated on non-empty fix_bead_id" "guard not found"
fi
if grep -q 'echo "BEAD: \$fix_bead_id"' "$RUN_PR"; then
    record_pass "contract: BEAD line wired into prompt assembly"
else
    record_fail "contract: BEAD line wired into prompt assembly" "echo not found"
fi

# fix-executor-prompt.txt must instruct the model to cite it AND must not
# instruct (or allow) fabricating one when absent.
prompt_text="$(cat "$PROMPT_TXT")"
assert_contains "contract: prompt instructs citing BEAD when present" "$prompt_text" "BEAD:"
assert_contains "contract: prompt forbids inventing an id" "$prompt_text" "do not invent or guess"

# ---------------------------------------------------------------------------
# §C POLICY — real derivation + real conditional-echo, evaluated together
# ---------------------------------------------------------------------------
# Extract the whole prompt-assembly block's HEAD BRANCH..BEAD lines so the test
# exercises the actual conditional-echo wiring, not a reimplementation of it.
ASSEMBLE_SNIPPET="$(awk '
  /echo "HEAD BRANCH: \$head_ref"/ {grab=1}
  grab {print}
  grab && /^[[:space:]]*fi[[:space:]]*$/ {exit}
' "$RUN_PR")"
if [[ -n "$ASSEMBLE_SNIPPET" ]]; then
    record_pass "assemble_snippet_extracted_from_source"
else
    record_fail "assemble_snippet_extracted_from_source" "could not locate HEAD BRANCH/BEAD echo block in run-pr.sh"
fi

build_prompt_fragment() {
    local head_ref="$1"
    eval "$DERIVE_SNIPPET"
    eval "$ASSEMBLE_SNIPPET"
}

out_match="$(build_prompt_fragment 'builder/ga-1qepfl')"
assert_contains "policy: matching branch — HEAD BRANCH line present" "$out_match" "HEAD BRANCH: builder/ga-1qepfl"
assert_contains "policy: matching branch — BEAD line present with correct id" "$out_match" "BEAD: ga-1qepfl"

out_subtask="$(build_prompt_fragment 'builder/ga-42mt5x.9-eventstest-hang-budget')"
assert_contains "policy: subtask branch — BEAD line cites dotted sub-bead" "$out_subtask" "BEAD: ga-42mt5x.9"

out_deploy="$(build_prompt_fragment 'deploy/ga-1qepfl-gate')"
assert_contains "policy: deploy gate branch — HEAD BRANCH line present" "$out_deploy" "HEAD BRANCH: deploy/ga-1qepfl-gate"
assert_contains "policy: deploy gate branch — BEAD line present with correct id" "$out_deploy" "BEAD: ga-1qepfl"

out_nomatch="$(build_prompt_fragment 'add-dark-mode-toggle')"
assert_contains "policy: non-matching branch — HEAD BRANCH line still present" "$out_nomatch" "HEAD BRANCH: add-dark-mode-toggle"
assert_not_contains "policy: non-matching branch — no BEAD line at all" "$out_nomatch" "BEAD:"

out_external="$(build_prompt_fragment 'some-external-contributors-feature-branch')"
assert_not_contains "policy: external-contributor branch — no BEAD line" "$out_external" "BEAD:"

echo
echo "== $pass passed, $fail failed =="
[[ "$fail" -eq 0 ]]
