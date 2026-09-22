#!/usr/bin/env bash
#
# test-unpushed-commit-rescue.sh — gm-rs9w6: a maintainer commit whose push
# failed must survive the run, and the hold notice must say where it survives.
#
# The bug: run_fix_executor commits inside a throwaway clone under
# $(mpr_work_root) and then ran `rm -rf "$tmpdir"` UNCONDITIONALLY — including
# on exit 7 (push_failed). The verified maintainer commit was therefore deleted
# milliseconds after it was created, while the hold notice went on quoting its
# SHA and inviting a "merge retry". Both confirmed dead:
#
#     #4760  8ec8cdbf1a9e  -> fatal: Not a valid object name
#     #4680  04503cd244f9  -> fatal: Not a valid object name
#
# so each hold sent a maintainer hunting for an object no repository contained,
# after burning a full ensemble pass (intake x3 + synthesis + executor +
# verifier) to produce it.
#
# Layers:
#   1. RESCUE — the bundle really restores the commit into a fresh repo after
#      the clone that made it is destroyed. This is the whole point; if this
#      fails, nothing else matters.
#   2. TEXT — the notice names the recovery artifact, and when the rescue failed
#      it says so explicitly instead of printing a bare unresolvable SHA.
#   3. CONTRACT — run-pr.sh banks before both `exit 7`s, no longer deletes the
#      clone unconditionally, and passes the artifacts through to the notice.
#   4. SWEEP — held dirs are outside the 12h reap and expire on their own clock.
#
# No network, no orchestrator run: the rescue helper is extracted from run-pr.sh
# and exercised against real local git repos.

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

# run-pr.sh is a command script, not a library — pull just the helper out rather
# than sourcing (and running) the whole orchestrator.
FN="$ROOT/bank-fn.sh"
awk '/^mpr_bank_unpushed_commit\(\) \{/,/^\}/' "$RUN_PR" > "$FN"
if [[ ! -s "$FN" ]]; then
    echo "  FAIL extract_helper — mpr_bank_unpushed_commit not found in run-pr.sh"
    exit 1
fi
# shellcheck source=/dev/null
. "$FN"

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@e GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@e

# ── 1. RESCUE ─────────────────────────────────────────────────────────────────
#
# Reproduce the exact shape: contributor branch exists remotely, we clone it,
# add the maintainer commit, the push fails, the clone is destroyed. The commit
# must still be recoverable afterwards.

UPSTREAM="$ROOT/upstream.git"
git init -q --bare "$UPSTREAM"
SEED="$ROOT/seed"
git init -q "$SEED" && git -C "$SEED" checkout -q -b main
echo "contributor work" > "$SEED/file.txt"
git -C "$SEED" add -A && git -C "$SEED" commit -qm "contributor commit"
git -C "$SEED" remote add origin "$UPSTREAM" && git -C "$SEED" push -q origin main
# The bare repo defaults HEAD to master; without this the clones below check out
# nothing and every commit assertion fails for a reason unrelated to the rescue.
git -C "$UPSTREAM" symbolic-ref HEAD refs/heads/main

CLONE="$ROOT/gc-maintainer-fix.999.abc"
git clone -q "$UPSTREAM" "$CLONE"
CONTRIB_TIP="$(git -C "$CLONE" rev-parse HEAD)"
echo "maintainer fix" >> "$CLONE/file.txt"
git -C "$CLONE" add -A && git -C "$CLONE" commit -qm "maintainer fix commit"
MAINT_SHA="$(git -C "$CLONE" rev-parse HEAD)"

RUN_DIR="$ROOT/run"; mkdir -p "$RUN_DIR"
BUNDLE_OUT="$( cd "$CLONE" && mpr_bank_unpushed_commit "$RUN_DIR" "$CONTRIB_TIP" 2>/dev/null )"

assert_eq "bank_returns_bundle_path" "$BUNDLE_OUT" "$RUN_DIR/fix-executor-commit.bundle"
assert_true "bundle_exists_nonempty" test -s "$RUN_DIR/fix-executor-commit.bundle"

# Destroy the clone — exactly what `rm -rf "$tmpdir"` did, and what the 12h
# sweep would do later regardless.
rm -rf "$CLONE"

# The SHA is now unresolvable anywhere, which is the #4760/#4680 condition.
FRESH="$ROOT/fresh"
git clone -q "$UPSTREAM" "$FRESH"
assert_false "sha_dead_without_rescue" git -C "$FRESH" cat-file -e "${MAINT_SHA}^{commit}"

# ...and the bundle brings it back.
assert_true "bundle_fetch_succeeds" \
    git -C "$FRESH" fetch -q "$RUN_DIR/fix-executor-commit.bundle" HEAD
assert_true "sha_alive_after_rescue" git -C "$FRESH" cat-file -e "${MAINT_SHA}^{commit}"
assert_eq "rescued_content_matches" \
    "$(git -C "$FRESH" show "$MAINT_SHA:file.txt" 2>/dev/null | tail -1)" "maintainer fix"

# A rescue attempt from a non-repo must fail loudly, not write a corrupt bundle.
BAD_RUN="$ROOT/run-bad"; mkdir -p "$BAD_RUN"
( cd "$ROOT" && mpr_bank_unpushed_commit "$BAD_RUN" "" >/dev/null 2>&1 )
assert_false "no_bundle_left_on_failure" test -e "$BAD_RUN/fix-executor-commit.bundle"

# ── 2. TEXT ───────────────────────────────────────────────────────────────────

note_with="$(mpr_push_denial_recovery_note "/run/x.bundle" "/var/tmp/gc-maintainer-held.1")"
assert_true "note_names_bundle"   grep -q '/run/x.bundle' <<<"$note_with"
assert_true "note_gives_fetch"    grep -q 'git fetch /run/x.bundle' <<<"$note_with"
assert_true "note_names_held_dir" grep -q 'gc-maintainer-held.1' <<<"$note_with"
# gm-9hkg42: #4976's retained clone was ALREADY GONE by the time anyone looked
# — something sweeps /var/tmp (mpr's own GC_MPR_HELD_TTL_MIN reap, or a host
# janitor pruning stranded dirs sooner). The old wording ("RETAINED ... instead
# of being deleted") reads as a durable second copy; it is not one, and must
# not claim to be. The bundle is the only artifact of record.
assert_true "note_does_not_overclaim_retention" grep -qi 'not a second copy' <<<"$note_with"
assert_true "note_flags_retained_clone_as_swept" grep -qi 'swept' <<<"$note_with"

note_none="$(mpr_push_denial_recovery_note "" "")"
assert_true "note_admits_loss" grep -q 'could NOT be banked' <<<"$note_none"
assert_false "note_no_false_promise" grep -q 'RECOVERABLE' <<<"$note_none"

# Every class carries the recovery clause — the commit is destroyed by the same
# rm -rf no matter why the push failed, so no class may cite a bare SHA.
for cls in permanent_denial protected_branch stale_lease local_gate_failed \
           local_guard_blocked transient; do
    r="$(mpr_push_denial_hold_reason "$cls" deadbeefcafe1 "/run/x.bundle" "")"
    assert_true "hold_${cls}_has_recovery" grep -q 'THE COMMIT IS RECOVERABLE' <<<"$r"
done

# The gm-9m53s contract still holds: permanence must not invite a retry.
perm="$(mpr_push_denial_hold_reason permanent_denial deadbeefcafe1 "/run/x.bundle" "")"
assert_false "perm_still_not_publish_retry" grep -q '^publish-retry' <<<"$perm"
tr_="$(mpr_push_denial_hold_reason transient deadbeefcafe1 "/run/x.bundle" "")"
assert_true "transient_still_publish_retry" grep -q '^publish-retry' <<<"$tr_"

# Back-compatible: two-arg callers still work, and say the commit is gone.
two="$(mpr_push_denial_hold_reason transient deadbeefcafe1)"
assert_true "two_arg_still_works" grep -q 'publish-retry' <<<"$two"
assert_true "two_arg_admits_loss" grep -q 'could NOT be banked' <<<"$two"

# ── 3. CONTRACT (run-pr.sh) ───────────────────────────────────────────────────

# The unconditional delete is the bug. grep is line-based, so an inline \n
# pattern here would match nothing and pass vacuously even if the bug came back
# — check the two lines following the subshell close explicitly instead.
after_subshell="$(grep -A2 -F ') || exec_status=$?' "$RUN_PR")"
assert_false "rm_rf_no_longer_unconditional" \
    grep -qE '^-\s*rm -rf "\$tmpdir"' <<<"$after_subshell"
assert_true "rm_rf_is_guarded" \
    grep -q 'exec_status:-0}" -eq 7 && -d "$tmpdir"' "$RUN_PR"

# Both push sites must bank before giving up — plus, since gm-a14wl4,
# fx_gate_check's own preflight-failure path (same rationale: rescue the
# commit before the caller's rm -rf takes the clone, this time for a fix that
# never even reached a push attempt). See test-fix-executor-gate-check.sh for
# fx_gate_check's own bank-on-failure coverage. Since gm-qzfofd, both paths
# ALSO bank unconditionally before gate-check even runs (so a kill mid-gate-
# check is resumable at all) — that's 2 more sites, for 5 total. See
# test-fix-executor-resume.sh for the resume path itself.
banked="$(grep -c 'mpr_bank_unpushed_commit "\$RUN_DIR" "\$checkout_tip"' "$RUN_PR")"
assert_eq "both_push_sites_plus_gate_check_bank_plus_pre_gate_check_bank" "$banked" "5"

# The artifacts must reach the notice.
assert_true "hold_reason_gets_artifacts" \
    grep -q 'mpr_push_denial_hold_reason "\$_pf_class" "\$_pf_commit" "\$_pf_bundle" "\$_pf_held"' "$RUN_PR"
assert_true "json_records_bundle" grep -q 'bundle:\$bundle, held_dir:\$held' "$RUN_PR"

# The retained clone must leave the swept namespace.
assert_true "held_dir_renamed_out_of_sweep" \
    grep -q 'gc-maintainer-fix./gc-maintainer-held.' "$RUN_PR"

# ── 4. SWEEP ──────────────────────────────────────────────────────────────────

# The 12h reap list must NOT include held dirs...
sweep_block="$(awk '/^mpr_sweep_stale_work_dirs\(\) \{/,/^\}/' "$RUN_PR")"
# Anchor to the SHORT-ttl find only. A bare "stale=\"$(find" substring also
# matches held_stale="$(find", which would make this assertion self-defeating.
short_find="$(awk '/^ *stale="\$\(find/,/-mmin/' <<<"$sweep_block")"
held_in_short_ttl="$(grep -c "gc-maintainer-held" <<<"$short_find")"
assert_eq "held_not_in_12h_reap" "$held_in_short_ttl" "0"
# ...but they must still expire on their own clock, or retention is just a leak.
assert_true "held_has_own_ttl" grep -q 'GC_MPR_HELD_TTL_MIN' <<<"$sweep_block"
assert_true "held_is_swept_eventually" grep -q "name 'gc-maintainer-held.\*'" <<<"$sweep_block"

echo
echo "  passed: $pass   failed: $fail"
[[ "$fail" -eq 0 ]]
