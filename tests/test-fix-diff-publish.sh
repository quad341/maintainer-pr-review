#!/usr/bin/env bash
# test-fix-diff-publish — mpr_fix_diff_comment_block
#
# THE BUG (operator, 2026-08-05): "we really need to be publishing diffs if we
# can't push people's branches... saying we fixed something and not sharing it
# is a bit mean."
#
# mpr_push_denial_contributor_note tells the contributor they are "very welcome
# to pull our suggested change in" — and nothing ever showed them the change.
# The verified maintainer fix existed only as a git bundle on our disk. On
# gastownhall/gascity#3961 the hold notice named commit d513d63f6; that SHA is
# unreachable today, because the pre-gm-rs9w6 cleanup deleted it. We announced a
# fix we had already destroyed.
#
# These cover the two recovery routes (retained clone, banked bundle), the
# no-artifact case, the size clamp, and the one class that must NOT publish.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# lib/tmp.sh FIRST: it installs the per-script tmp root and its EXIT trap, and
# mpr_test_tmpdir must be defined before any temp dir is taken. Bare `mktemp -d`
# is banned here and test-tmp-hygiene.sh enforces it — bare use previously leaked
# 5029 orphaned directories and 843 files into /tmp.
# shellcheck source=/dev/null
source "$HERE/lib/tmp.sh"
# shellcheck source=/dev/null
source "$HERE/../scripts/push-denial-lib.sh"

pass=0; fail=0
ok()   { if [[ -n "$2" ]]; then echo "  ok   $1"; pass=$((pass+1)); else echo "  FAIL $1"; fail=$((fail+1)); fi; }
nok()  { if [[ -z "$2" ]]; then echo "  ok   $1"; pass=$((pass+1)); else echo "  FAIL $1"; fail=$((fail+1)); fi; }

echo "=== test-fix-diff-publish ==="

WORK="$(mpr_test_tmpdir fix-diff)"
# No trap here: lib/tmp.sh already installed one EXIT trap for the whole root,
# and every dir taken via mpr_test_tmpdir lives inside it. Adding our own would
# be the clobbering the library documents against.

# Build a clone shaped like the executor's: contributor commit, then ONE
# maintainer commit on top. The block must render only the maintainer commit.
REPO="$WORK/held"
mkdir -p "$REPO" && git -C "$REPO" init -q
git -C "$REPO" config user.email t@t && git -C "$REPO" config user.name t
printf 'contributor line\n' > "$REPO/file.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "contributor work"
printf 'contributor line\nMAINTAINER_FIX_MARKER\n' > "$REPO/file.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "maintainer fix"
FIX_SHA="$(git -C "$REPO" rev-parse HEAD)"

RUN_DIR="$WORK/run"; mkdir -p "$RUN_DIR"

# ---------- route 1: retained clone ----------
out="$(mpr_fix_diff_comment_block "$RUN_DIR" "$FIX_SHA" "" "$REPO" 2>/dev/null)"
ok "renders a patch from the retained clone" "$(grep -c 'MAINTAINER_FIX_MARKER' <<<"$out" | grep -v '^0$')"
ok "wraps it in a diff fence"                "$(grep -c '```diff' <<<"$out" | grep -v '^0$')"
ok "tells them how to apply it"              "$(grep -c 'git am' <<<"$out" | grep -v '^0$')"
# The contributor's own commit must not be in the patch — we publish OUR change.
nok "does not republish the contributor's commit" "$(grep -c 'contributor work' <<<"$out" | grep -v '^0$')"

# ---------- route 2a: SELF-CONTAINED bundle, clone already swept ----------
SELF="$RUN_DIR/self-contained.bundle"
git -C "$REPO" bundle create "$SELF" --all >/dev/null 2>&1
out2="$(mpr_fix_diff_comment_block "$RUN_DIR" "$FIX_SHA" "$SELF" "/nonexistent" 2>/dev/null)"
ok "recovers the patch from a self-contained bundle when the clone is gone" \
   "$(grep -c 'MAINTAINER_FIX_MARKER' <<<"$out2" | grep -v '^0$')"

# ---------- route 2b: the THIN bundle banking actually creates ----------
# mpr_bank_unpushed_commit uses `<base>..HEAD`, which records <base> as a
# PREREQUISITE rather than including it. Nothing can unbundle that standalone.
# This is a real limit of the banked artifact — assert we degrade cleanly
# instead of emitting a half-built block, and keep it visible so nobody assumes
# the bundle alone is a recovery path.
THIN="$RUN_DIR/fix-executor-commit.bundle"
git -C "$REPO" bundle create "$THIN" HEAD~1..HEAD >/dev/null 2>&1
if mpr_fix_diff_comment_block "$RUN_DIR" "$FIX_SHA" "$THIN" "/nonexistent" >/dev/null 2>&1; then
    echo "  FAIL thin bundle unexpectedly rendered (limitation may have been fixed — update this test)"; fail=$((fail+1))
else
    echo "  ok   thin banked bundle degrades to rc 1 without emitting a broken block"; pass=$((pass+1))
fi

# ---------- no artifact: must fail cleanly, not emit a broken block ----------
if mpr_fix_diff_comment_block "$RUN_DIR" "" "" "" >/dev/null 2>&1; then
    echo "  FAIL returns non-zero when nothing is recoverable"; fail=$((fail+1))
else
    echo "  ok   returns non-zero when nothing is recoverable"; pass=$((pass+1))
fi

# ---------- size clamp: a huge patch must not blow the 65536 comment cap ----------
BIG="$WORK/big"; mkdir -p "$BIG" && git -C "$BIG" init -q
git -C "$BIG" config user.email t@t && git -C "$BIG" config user.name t
: > "$BIG/f.txt"; git -C "$BIG" add -A; git -C "$BIG" commit -qm base
awk 'BEGIN{for(i=0;i<20000;i++) print "a line of maintainer change "i}' > "$BIG/f.txt"
git -C "$BIG" add -A && git -C "$BIG" commit -qm "big maintainer fix"
BIG_SHA="$(git -C "$BIG" rev-parse HEAD)"
big_out="$(mpr_fix_diff_comment_block "$RUN_DIR" "$BIG_SHA" "" "$BIG" 2>/dev/null)"
if [[ "${#big_out}" -lt 65536 ]]; then
    echo "  ok   clamps an oversized patch below the GitHub comment cap (${#big_out})"; pass=$((pass+1))
else
    echo "  FAIL oversized patch would 422 the comment (${#big_out})"; fail=$((fail+1))
fi
ok "says so when it truncated" "$(grep -c 'truncated' <<<"$big_out" | grep -v '^0$')"

# ---------- the exclusion: our own gate rejected the fix ----------
# local_gate_failed means OUR tests failed on OUR fix. Publishing it would hand
# the contributor known-broken code. Guarded at the call site in run-pr.sh.
RUNPR="$HERE/../commands/run-pr.sh"
ok "run-pr guards the publish on local_gate_failed" \
   "$(grep -c 'local_gate_failed' <<<"$(grep -B8 'mpr_fix_diff_comment_block' "$RUNPR")" | grep -v '^0$')"

echo
echo "fix-diff-publish: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
