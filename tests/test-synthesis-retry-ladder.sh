#!/usr/bin/env bash
#
# test-synthesis-retry-ladder.sh — guard the synthesis and intake retry ladders
# in commands/review-pr.sh against the `set -e` subshell trap.
#
# THE BUG (gm-iv92na). Both ladders were written as:
#
#     (  cd "$RUN_DIR"; timeout ... claude-fallback ... )
#     rc=$?                       # <-- never runs
#
# review-pr.sh is `set -euo pipefail`, and under `set -e` a failing `( ... )`
# exits the SCRIPT at the subshell. The capture on the next line never happens,
# so the retry loop, the backoff, and the model-cap guard were all dead code on
# every non-zero exit. review-pr.sh simply vanished mid-run: runner-status left
# at "synthesizing", no run dir echoed, and run-pr reporting "review-pr did not
# return a run directory" — a plumbing message for a quota problem. run-pr books
# that as a failed attempt; five of them dead-letter the PR permanently, and
# only a new head SHA ever re-picks it.
#
# HOW WE KNOW, rather than by reading: across 2358 recorded runs in the live
# artifact tree, the ladder's own retry line had been emitted ZERO times, and
# the intake ladder's equivalent zero times as well. Not "rarely" — never. A
# retry ladder that has never once retried is not a flaky ladder, it is an
# unreachable one.
#
# THE FIX: `) || rc=$?`. `set -e` is suppressed for a command that is the left
# operand of `||`, so the subshell's status reaches the variable and the loop
# continues.
#
# The class guards below are the durable half. Test 3 fails on ANY bare
# `)`-then-`var=$?` pair anywhere in the pack, so the next person who writes the
# natural-looking idiom gets a red test instead of a silently deleted ladder.
#
# Test 6 guards the hazard that FIX ITSELF CREATES, and the two are a pair for
# that reason: `||` suppresses `set -e` inside the subshell too, so rewriting
# `( ... )` as `( ... ) || rc=$?` quietly makes every bare `cd` in it non-fatal.
# The subshell then reports its LAST command's status, so a failed `cd` can book
# an attempt as a success. Fixing test 3's class without test 6's is a trade,
# not a repair.
#
# Beads: gm-iv92na (the ladders), gm-ypi6uc (the fix, the size floor, and the
# `cd` class it exposed).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# One shared root, cleaned once — never a bare `mktemp -d` (see lib/tmp.sh and
# tests/test-tmp-hygiene.sh for why the obvious idiom leaks here).
# shellcheck source=lib/tmp.sh
source "$TEST_DIR/lib/tmp.sh"
WORK="$(mpr_test_tmpdir retry-ladder)"

# ---------------------------------------------------------------------------
# 1. The shell semantics this whole test exists for, asserted rather than
#    assumed. If a future bash changes them, this is the line that says so.
# ---------------------------------------------------------------------------
echo "1. set -e subshell semantics"

if bash -c 'set -euo pipefail; ( exit 3 ); rc=$?; echo "captured=$rc"' >"$WORK/bare.out" 2>&1; then
    record_fail "bare subshell aborts the script" "script survived a failing bare subshell"
elif [[ -s "$WORK/bare.out" ]]; then
    record_fail "bare subshell aborts the script" "capture ran: $(cat "$WORK/bare.out")"
else
    record_pass "bare subshell aborts the script before the rc capture"
fi

if out="$(bash -c 'set -euo pipefail; rc=0; ( exit 3 ) || rc=$?; echo "captured=$rc"' 2>&1)" \
   && [[ "$out" == "captured=3" ]]; then
    record_pass "|| rc=\$? captures the status and continues"
else
    record_fail "|| rc=\$? captures the status and continues" "got: ${out:-<empty>}"
fi

# ---------------------------------------------------------------------------
# 2. The ladders in review-pr.sh use the guarded idiom.
# ---------------------------------------------------------------------------
echo "2. review-pr.sh ladder contract"

for probe in ') || synth_rc=$?' ') || rc=$?'; do
    if grep -qF -- "$probe" "$REVIEW_PR"; then
        record_pass "review-pr.sh contains \`$probe\`"
    else
        record_fail "review-pr.sh contains \`$probe\`" "idiom missing — a ladder is unreachable again"
    fi
done

# ---------------------------------------------------------------------------
# 3. CLASS GUARD — no bare `)` followed by a `$?` capture, pack-wide.
#    This is the test that matters in six months.
# ---------------------------------------------------------------------------
echo "3. class guard: no bare subshell followed by a \$? capture"

offenders="$(
    for f in "$PACK_DIR"/commands/*.sh "$PACK_DIR"/scripts/*.sh; do
        [[ -f "$f" ]] || continue
        awk -v F="$f" '
            prev ~ /^[[:space:]]*\)[[:space:]]*$/ && $0 ~ /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=\$\?[[:space:]]*$/ {
                printf "%s:%d: %s\n", F, NR, $0
            }
            { prev = $0 }
        ' "$f"
    done
)"
if [[ -z "$offenders" ]]; then
    record_pass "no bare-subshell \$? captures in commands/ or scripts/"
else
    record_fail "no bare-subshell \$? captures in commands/ or scripts/" "$(printf '%s' "$offenders" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
# 4. The size floor. Real refusal bodies captured live on 2026-08-20, byte for
#    byte including the U+00B7 separator, next to the smallest synthesis output
#    that has ever parsed (1624 bytes across 2622 recorded runs).
# ---------------------------------------------------------------------------
echo "4. size floor rejects a refusal, accepts the smallest real verdict"

FLOOR=512

printf '[11:42:14] You'\''ve hit your weekly limit \xc2\xb7 resets 3am (America/Los_Angeles)\n' >"$WORK/refusal-dot.md"
printf 'You'\''ve hit your weekly limit - resets Aug 24, 10am (America/Los_Angeles)\n'          >"$WORK/refusal-dash.md"
{ echo "## Category"; echo "fix-merge"; head -c 1600 /dev/zero | tr '\0' 'x'; } >"$WORK/real.md"

for f in refusal-dot refusal-dash; do
    n="$(wc -c <"$WORK/$f.md" | tr -d '[:space:]')"
    if (( n < FLOOR )); then
        record_pass "$f (${n}B) is below the ${FLOOR}B floor"
    else
        record_fail "$f (${n}B) is below the ${FLOOR}B floor" "floor would accept a refusal"
    fi
done

n="$(wc -c <"$WORK/real.md" | tr -d '[:space:]')"
if (( n >= FLOOR )); then
    record_pass "smallest-real-shaped output (${n}B) clears the ${FLOOR}B floor"
else
    record_fail "smallest-real-shaped output (${n}B) clears the ${FLOOR}B floor" "floor would reject a verdict"
fi

if grep -q 'SYNTHESIS_MIN_BYTES' "$REVIEW_PR"; then
    record_pass "review-pr.sh applies SYNTHESIS_MIN_BYTES"
else
    record_fail "review-pr.sh applies SYNTHESIS_MIN_BYTES" "size floor missing"
fi

# ---------------------------------------------------------------------------
# 5. The cap regex still matches both live refusal wordings. The floor is the
#    backstop; this is the primary detector and it must keep naming the cause.
# ---------------------------------------------------------------------------
echo "5. cap signature matches the live refusal wordings"

# shellcheck source=../scripts/review-failure-lib.sh
. "$PACK_DIR/scripts/review-failure-lib.sh"

for f in refusal-dot refusal-dash; do
    if sig="$(mpr_model_cap_signature "$WORK/$f.md")" && [[ -n "$sig" ]]; then
        record_pass "$f is recognised as a quota refusal"
    else
        record_fail "$f is recognised as a quota refusal" "no signature extracted"
    fi
done

if mpr_model_cap_signature "$WORK/real.md" >/dev/null 2>&1; then
    record_fail "a real verdict is NOT flagged as a refusal" "false positive on real output"
else
    record_pass "a real verdict is NOT flagged as a refusal"
fi

# ---------------------------------------------------------------------------
# 6. CLASS GUARD — a `||`-suppressed subshell must not begin with a bare `cd`.
#
#    THIS HAZARD IS CREATED BY THE FIX IN TEST 3, which is why the two guards
#    live in one file. `set -e` is suppressed for the left operand of `||` —
#    and that suppression reaches INSIDE the subshell. Before the ladder fix
#    these subshells were bare `( ... )`, so a failed `cd` correctly aborted
#    them; rewriting them as `) || rc=$?` to resurrect the ladder silently made
#    every bare `cd` in them non-fatal. Measured, not reasoned about:
#
#      bash -c 'set -euo pipefail
#               rc=0
#               ( cd /nonexistent; echo "still here, pwd=$PWD" ) || rc=$?
#               echo "rc=$rc"'
#      ->  still here, pwd=<the ORIGINAL cwd>
#          rc=0                          # <-- the trap, and it is worse
#                                        #     than running in the wrong dir
#
#    A subshell exits with its LAST command's status, so once the `cd` falls
#    through, the attempt reports whatever the final command did. If that is
#    anything but the model call, the ladder books a failed attempt as a
#    SUCCESS — the same silent-success direction that makes `|| true` the wrong
#    fix in test 2, arriving by a different road.
#
#    The scan is deliberately NARROW: only `||`/`&&`-suppressed subshells are
#    offenders. A plain `( ... )` and a backgrounded `( ... ) &` still abort on
#    a failed `cd` (asserted below), and this pack has two of those on purpose —
#    run_codex_intake() and run_codex_verifier(). Flagging them would push a
#    future author to "fix" correct code.
#
#    KNOWN BLIND SPOT, stated so it is not mistaken for coverage: the scanner
#    only sees subshells opened by `(` alone on a line. A one-liner
#    `( cd x && y ) || rc=$?` is invisible to it. Every multi-line subshell in
#    this pack uses the block form; if that changes, widen this.
# ---------------------------------------------------------------------------
echo "6. class guard: no bare cd inside a ||-suppressed subshell"

# The semantics the whole section rests on, asserted rather than trusted.
if bash -c 'set -euo pipefail
            rc=0
            ( cd /nonexistent-mpr-guard-dir 2>/dev/null; true ) || rc=$?
            [[ $rc -eq 0 ]]' 2>/dev/null; then
    record_pass "|| suppresses set -e INSIDE the subshell (failed cd books as rc=0)"
else
    record_fail "|| suppresses set -e INSIDE the subshell (failed cd books as rc=0)" \
        "bash no longer suppresses set -e inside a ||-suppressed subshell; re-derive this section"
fi

if bash -c 'set -euo pipefail
            ( cd /nonexistent-mpr-guard-dir 2>/dev/null; true )
            echo SURVIVED' 2>/dev/null | grep -q SURVIVED; then
    record_fail "a PLAIN subshell still aborts on a failed cd" \
        "plain subshell no longer aborts; the narrow scan below would become unsafe"
else
    record_pass "a PLAIN subshell still aborts on a failed cd"
fi

cat >"$WORK/scan.awk" <<'SCAN_AWK'
{
    line = $0
    t = line
    sub(/^[[:space:]]*/, "", t)
    ind = length(line) - length(t)

    if (t == "(") { d++; oi[d] = ind; ol[d] = FNR; cl[d] = 0; ct[d] = ""; next }

    if (d > 0 && ind == oi[d] && t ~ /^\)/) {
        if (t ~ /^\)[[:space:]]*(\|\||&&)/ && cl[d] > 0)
            printf "%s:%d: bare `%s` in a subshell closed at line %d by `%s`\n", F, cl[d], ct[d], FNR, t
        d--; next
    }
    if (d > 0 && t ~ /^cd[[:space:]]/ && t !~ /\|\|/ && cl[d] == 0) { cl[d] = FNR; ct[d] = t }
}
SCAN_AWK

# POSITIVE CONTROL — a guard that cannot fire is not a guard. Both offender
# shapes seen in the real fix: a `$?` capture and a brace group.
cat >"$WORK/offender.sh" <<'OFFENDER'
run_one() {
    status=0
    (
        cd "$tmpdir"
        do_work
    ) || status=$?
}
run_two() {
    (
        cd "$RUN_DIR"
        do_work
    ) || { echo "failed"; return 1; }
}
OFFENDER
hits="$(awk -v F=offender.sh -f "$WORK/scan.awk" "$WORK/offender.sh")"
if [[ "$(printf '%s\n' "$hits" | grep -c 'bare `cd')" == "2" ]]; then
    record_pass "scanner flags both offender shapes (\$? capture and brace group)"
else
    record_fail "scanner flags both offender shapes (\$? capture and brace group)" \
        "expected 2 hits, got: $(printf '%s' "$hits" | tr '\n' ' ')"
fi

# NEGATIVE CONTROL — the two legitimate live shapes must stay legal.
cat >"$WORK/legit.sh" <<'LEGIT'
run_codex_intake() {
    (
        cd "$RUN_DIR"
        do_work
    )
}
run_codex_verifier() {
    (
        cd "$RUN_DIR"
        do_work
    ) &
}
guarded() {
    (
        cd "$tmpdir" || exit 1
        do_work
    ) || status=$?
}
LEGIT
if [[ -z "$(awk -v F=legit.sh -f "$WORK/scan.awk" "$WORK/legit.sh")" ]]; then
    record_pass "scanner does NOT flag plain, backgrounded, or already-guarded subshells"
else
    record_fail "scanner does NOT flag plain, backgrounded, or already-guarded subshells" \
        "false positive would push an author to 'fix' correct code"
fi

cd_offenders="$(
    for f in "$PACK_DIR"/commands/*.sh "$PACK_DIR"/scripts/*.sh; do
        [[ -f "$f" ]] || continue
        awk -v F="$f" -f "$WORK/scan.awk" "$f"
    done
)"
if [[ -z "$cd_offenders" ]]; then
    record_pass "no bare cd inside a ||-suppressed subshell in commands/ or scripts/"
else
    record_fail "no bare cd inside a ||-suppressed subshell in commands/ or scripts/" \
        "$(printf '%s' "$cd_offenders" | tr '\n' ' ')"
fi


echo
echo "passed: $pass   failed: $fail"
(( fail == 0 ))
