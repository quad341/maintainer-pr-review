#!/usr/bin/env bash
#
# test-host-safety-guardrail.sh — gm-7fad27: every mpr prompt surface with real
# shell access carries the HOST SAFETY guardrail, verbatim.
#
# WHY THIS EXISTS
# ---------------
# An mpr intake reviewer, asked to review a flaky test, decided to reproduce
# the race by hand: it spawned 8 CPU-burn busy-loops on the shared host and
# never reaped them. They ran for ~2h50m before anyone noticed. bd remember's
# herd-no-host-stress-2026-09-05 pinned the same rule after a worse incident
# (64 loops, 448 orphaned shells) but was never carried into mpr's own
# prompts — that gap is what this closes. (Orchestration-level containment —
# making sure a step's subprocesses can't outlive the step regardless of what
# the model does — is tracked separately as gm-7fad27's ASK #2; this test
# covers only the prompt-text half.)
#
# WHY 9 FILES, NOT THE 4 THE BEAD NAMED BY EXAMPLE. Full shell access plus a
# plausible "let me just verify this" temptation is the failure PATTERN, not
# a property of four specific files. Mapping every mpr model-prompt surface's
# invocation mechanics (commands/run-pr.sh, commands/review-pr.sh,
# commands/stack-review.sh, scripts/issue-xref-lib.sh) turned up 9
# shell-capable surfaces: intake, synthesis, synthesis-stack, fix-executor,
# fix-executor's gate-loop addendum, verifier (its codex leg), deep-review,
# and both issue-xref prompts (routed through the same claude-fallback call
# in issue-xref-lib.sh's _issue_xref_model()). Leaving the other 5 unpatched
# would be the same failure class this bead exists to close, just waiting on
# a surface the incident happened not to hit first.
#
# THE ONE DELIBERATE EXEMPTION: stale-cr-verify-prompt.txt. Its only call
# site, stale-cr-reconcile.sh's run_verify(), defaults to a raw Python
# requests.post against a local Qwen HTTP endpoint — pure text completion, no
# shell or tool access at all. It only gains a shell if an operator sets
# GC_MPR_STALE_CR_VERIFY_CMD (a test-hook override, not agentic model
# behavior). §B re-checks that premise every run rather than taking it on
# faith once.
#
# MODEL:
#   §A behavioral — greps the LIVE shipped prompt files for the exact
#      required sentence (verbatim, single source of truth below), so this
#      test cannot drift into passing while a file's wording rots.
#   §B contract — the file lists can't silently go stale: a completeness
#      scan proves REQUIRED ∪ EXEMPT is exactly the *.txt inventory shipped
#      in scripts/ (so a 10th prompt file added later fails closed instead
#      of being silently skipped), and a live check on
#      stale-cr-reconcile.sh proves the exemption's no-default-shell premise
#      still holds.
#   §C defect shapes — a file missing the section entirely, and a file with
#      a near-miss paraphrase instead of the required wording, both must
#      FAIL the check — so §A is proven to have teeth, not just proven to
#      pass today.
#
# Static in the sense run-all.sh cares about: no gc, gh, dolt, jq or network.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPTS_DIR="$PACK_DIR/scripts"
STALE_CR_RECONCILE="$SCRIPTS_DIR/stale-cr-reconcile.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq()      { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_empty()   { if [[ -z "$2" ]]; then record_pass "$1"; else record_fail "$1" "expected empty, got '$2'"; fi; }
assert_nonempty(){ if [[ -n "$2" ]]; then record_pass "$1"; else record_fail "$1" "expected non-empty"; fi; }
assert_contains(){ if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "'$3' not found in: $2"; fi; }

# Single source of truth — the bead's exact required wording. Every check in
# this file compares against THIS string, never a paraphrase of it.
SENTINEL='Never generate synthetic CPU, IO or memory load on the shared host (no busy loops, stress tools or fork fan-outs) to reproduce or verify a flake. Reason about the race from code and CI logs, or run the test normally with `-count`.'

# Every mpr prompt file with real shell access. Order does not matter; §B1
# proves this list plus EXEMPT_FILES below is the complete *.txt inventory.
REQUIRED_FILES=(
    intake-prompt.txt
    synthesis-prompt.txt
    synthesis-prompt-stack.txt
    fix-executor-prompt.txt
    fix-executor-gate-addendum.txt
    verifier-prompt.txt
    deep-review-prompt.txt
    issue-xref-match-prompt.txt
    issue-xref-confirm-prompt.txt
)

# Deliberately NOT required — see header for why. Kept as its own list (not
# folded into a "everything else" default) so a new exemption can never be
# added without a reviewer seeing it added here.
EXEMPT_FILES=(
    stale-cr-verify-prompt.txt
)

# ── §A behavioral: the live files actually carry the sentinel ────────────────

echo "== A. behavior =="

for f in "${REQUIRED_FILES[@]}"; do
    p="$SCRIPTS_DIR/$f"
    if [[ ! -f "$p" ]]; then
        record_fail "A $f exists" "file not found at $p"
        continue
    fi
    content="$(cat "$p")"
    assert_contains "A $f carries the HOST SAFETY sentinel verbatim" "$content" "$SENTINEL"
done

# ── §B contract: the file lists themselves can't go stale ───────────────────

echo "== B. contract =="

# B1. REQUIRED ∪ EXEMPT must be exactly the shipped *.txt inventory, so a new
# prompt file added later and forgotten here fails closed instead of being
# silently skipped by both §A (never listed) and this test (never noticed).
shipped="$(cd "$SCRIPTS_DIR" && ls -1 *.txt | sort)"
known="$( { printf '%s\n' "${REQUIRED_FILES[@]}"; printf '%s\n' "${EXEMPT_FILES[@]}"; } | sort)"
assert_eq "B1 REQUIRED + EXEMPT matches the shipped *.txt inventory exactly" "$known" "$shipped"

# B2. The exemption's premise: stale-cr-reconcile.sh's run_verify() has no
# UNCONDITIONAL shell/tool invocation in its default path — only behind an
# explicit operator override (GC_MPR_STALE_CR_VERIFY_CMD). If a default
# codex/claude-fallback call is ever added to run_verify(), this must fail so
# the exemption gets re-examined rather than silently continuing to apply.
verify_fn="$(awk '/^run_verify\(\) \{/,/^\}/' "$STALE_CR_RECONCILE")"
assert_nonempty "B2 precondition — run_verify() extracted from stale-cr-reconcile.sh" "$verify_fn"
guarded_shell_calls="$(printf '%s\n' "$verify_fn" | grep -E 'claude-fallback|codex exec' | grep -v 'VERIFY_CMD' || true)"
assert_empty "B2 run_verify() has no unconditional claude-fallback/codex call" "$guarded_shell_calls"
assert_contains "B2 the only shell escape hatch is the explicit override" "$verify_fn" 'VERIFY_CMD'

# ── §C defect shapes: prove §A has teeth ─────────────────────────────────────

echo "== C. defect shapes (must fail) =="

# C1. The pre-fix shape: a prompt with no HOST SAFETY section at all — this is
# literally what every one of the 9 files looked like before this bead.
C1_TEXT='You are a maintainer reviewing a PR in a vibe-maintainer workflow.

OUTPUT (exact markdown structure)

## Category
one of: auto-merge | fix-merge

DO NOT MERGE. DO NOT WRITE CODE. This is review framing.

PR CONTEXT FOLLOWS BELOW.'
if [[ "$C1_TEXT" == *"$SENTINEL"* ]]; then
    record_fail "C1 pre-fix fixture" "sentinel unexpectedly present — fixture is broken, test is vacuous"
else
    record_pass "C1 a prompt with no HOST SAFETY section correctly fails the presence check"
fi

# C2. A near-miss paraphrase — close in spirit, not the required wording. The
# check must require the LITERAL sentence, not "something host-safety-ish",
# so a future edit that softens or rewords it is still caught rather than
# waved through as close enough.
C2_TEXT='HOST SAFETY

Please avoid putting excessive load on the shared host when investigating flaky tests.

CONTEXT FOLLOWS BELOW.'
if [[ "$C2_TEXT" == *"$SENTINEL"* ]]; then
    record_fail "C2 paraphrase fixture" "paraphrase unexpectedly matched — fixture is broken, test is vacuous"
else
    record_pass "C2 a paraphrase (not the exact required wording) correctly fails the presence check"
fi

# ── summary ───────────────────────────────────────────────────────────────────

echo
echo "  passed: $pass   failed: $fail"
(( fail == 0 )) || exit 1
