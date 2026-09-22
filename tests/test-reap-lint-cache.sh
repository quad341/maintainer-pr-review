#!/usr/bin/env bash
#
# test-reap-lint-cache.sh — golangci-lint-cache disk reaper (gm-0uok4q).
#
# WHAT IS ACTUALLY TESTED. The safety properties matter more than the happy
# path: §A/§B prove dry-run changes nothing and --execute deletes exactly the
# golangci-lint-cache directories and nothing else — a run dir, its sibling
# artifacts (review-decision.json, other gate-check logs), a similarly-but
# not-exactly named decoy directory, a plain FILE that happens to be named
# golangci-lint-cache, and a SYMLINK named golangci-lint-cache all must
# survive --execute untouched. §C proves the root safety check refuses a
# missing root and a root whose basename isn't "maintainer-pr-review" rather
# than silently scanning the wrong tree. §D covers flag handling, §E the
# --json output shape, §F the default root computed from GC_CITY_ROOT when
# --root is omitted.
#
# Deterministic: pure filesystem fixtures, no processes, no timing — nothing
# here needs a sleep or a race guard.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
REAPER="$PACK_DIR/commands/reap-lint-cache.sh"

source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then record_pass "$name"
    else record_fail "$name" "got '$got', want '$want'"; fi
}
assert_true()  { if "${@:2}"; then record_pass "$1"; else record_fail "$1" "expected true"; fi; }
assert_contains() {
    local name="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then record_pass "$name"
    else record_fail "$name" "missing '$needle' in: $haystack"; fi
}
not_exists() { [[ ! -e "$1" ]]; }
is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }

WORK="$(mpr_test_tmpdir)"

# ---------------------------------------------------------------------------
# §A + §B fixture: one tree exercising every survival case, scanned (§A) then
# reaped (§B) so both share the same before/after picture.
# ---------------------------------------------------------------------------
ROOT="$WORK/maintainer-pr-review"
mkdir -p "$ROOT"

# PR 1, run T1: a real cache dir with its own nested content, plus sibling
# artifacts one level up that a hold or the review record depends on.
mkdir -p "$ROOT/acme-repo/pr-1/runs/T1/gate-check/golangci-lint-cache/nested"
echo "cache-bytes" > "$ROOT/acme-repo/pr-1/runs/T1/gate-check/golangci-lint-cache/nested/f"
echo "log" > "$ROOT/acme-repo/pr-1/runs/T1/gate-check/other-log.txt"
echo "decision" > "$ROOT/acme-repo/pr-1/runs/T1/review-decision.json"

# PR 1, run T2: a second real cache dir, same PR — proves per-run, not
# per-PR-first-match, scanning.
mkdir -p "$ROOT/acme-repo/pr-1/runs/T2/gate-check/golangci-lint-cache"
echo "more-cache-bytes" > "$ROOT/acme-repo/pr-1/runs/T2/gate-check/golangci-lint-cache/f"

# PR 2, run T3: a third real cache dir, PLUS a decoy directory whose name
# merely starts with the target name — find -name is an exact basename match,
# so this must survive both dry-run and --execute.
mkdir -p "$ROOT/acme-repo/pr-2/runs/T3/gate-check/golangci-lint-cache"
echo "x" > "$ROOT/acme-repo/pr-2/runs/T3/gate-check/golangci-lint-cache/f"
mkdir -p "$ROOT/acme-repo/pr-2/runs/T3/gate-check/golangci-lint-cache-old"
echo "decoy" > "$ROOT/acme-repo/pr-2/runs/T3/gate-check/golangci-lint-cache-old/f"

# PR 3, run T4: a plain FILE (not a directory) named exactly
# golangci-lint-cache — -type d must exclude it.
mkdir -p "$ROOT/acme-repo/pr-3/runs/T4/gate-check"
echo "not-a-directory" > "$ROOT/acme-repo/pr-3/runs/T4/gate-check/golangci-lint-cache"

# PR 4, run T5: a SYMLINK named golangci-lint-cache pointing at an unrelated
# real directory — -type d never matches a symlink (even to a directory)
# without -L, so this must survive AND its target must never be touched.
REAL_ELSEWHERE="$(mpr_test_tmpdir real-elsewhere)"
echo "precious" > "$REAL_ELSEWHERE/precious.txt"
mkdir -p "$ROOT/acme-repo/pr-4/runs/T5/gate-check"
ln -s "$REAL_ELSEWHERE" "$ROOT/acme-repo/pr-4/runs/T5/gate-check/golangci-lint-cache"

REAL_CACHES=(
    "$ROOT/acme-repo/pr-1/runs/T1/gate-check/golangci-lint-cache"
    "$ROOT/acme-repo/pr-1/runs/T2/gate-check/golangci-lint-cache"
    "$ROOT/acme-repo/pr-2/runs/T3/gate-check/golangci-lint-cache"
)
SURVIVORS=(
    "$ROOT/acme-repo/pr-1/runs/T1"
    "$ROOT/acme-repo/pr-1/runs/T1/gate-check/other-log.txt"
    "$ROOT/acme-repo/pr-1/runs/T1/review-decision.json"
    "$ROOT/acme-repo/pr-2/runs/T3/gate-check/golangci-lint-cache-old"
    "$ROOT/acme-repo/pr-2/runs/T3/gate-check/golangci-lint-cache-old/f"
    "$ROOT/acme-repo/pr-3/runs/T4/gate-check/golangci-lint-cache"
    "$ROOT/acme-repo/pr-4/runs/T5/gate-check/golangci-lint-cache"
    "$REAL_ELSEWHERE/precious.txt"
)

echo "=== §A dry run: reports without deleting ==="
out="$("$REAPER" --root "$ROOT" 2>&1)"; rc=$?
assert_eq  "dryrun.exit0" "$rc" "0"
assert_contains "dryrun.says_dry_run" "$out" "dry run"
assert_contains "dryrun.found_3" "$out" "found 3 golangci-lint-cache dir(s)"
for d in "${REAL_CACHES[@]}"; do
    assert_true "dryrun.survives:${d#"$ROOT"/}" test -e "$d"
done
for s in "${SURVIVORS[@]}"; do
    assert_true "dryrun.untouched:${s#"$ROOT"/}" test -e "$s"
done
assert_true "dryrun.symlink_stays_a_symlink" test -L \
    "$ROOT/acme-repo/pr-4/runs/T5/gate-check/golangci-lint-cache"

echo
echo "=== §B execute: deletes exactly the real caches, nothing else ==="
out="$("$REAPER" --root "$ROOT" --execute 2>&1)"; rc=$?
assert_eq "execute.exit0" "$rc" "0"
assert_contains "execute.reports_deleted_3" "$out" "deleted 3 dir(s)"
for d in "${REAL_CACHES[@]}"; do
    assert_true "execute.removed:${d#"$ROOT"/}" not_exists "$d"
done
for s in "${SURVIVORS[@]}"; do
    assert_true "execute.survives:${s#"$ROOT"/}" test -e "$s"
done
assert_true "execute.symlink_survives_as_symlink" test -L \
    "$ROOT/acme-repo/pr-4/runs/T5/gate-check/golangci-lint-cache"

out="$("$REAPER" --root "$ROOT" 2>&1)"
assert_contains "postexecute.zero_found" "$out" "found 0 golangci-lint-cache dir(s)"

echo
echo "=== §C root safety ==="
out="$("$REAPER" --root "$WORK/does-not-exist/maintainer-pr-review" 2>&1)"; rc=$?
assert_eq "badroot.missing_exit1" "$rc" "1"

BADNAME="$(mpr_test_tmpdir not-the-expected-name)"
out="$("$REAPER" --root "$BADNAME" 2>&1)"; rc=$?
assert_eq "badroot.wrongname_exit1" "$rc" "1"
assert_contains "badroot.wrongname_message" "$out" "maintainer-pr-review"

echo
echo "=== §D flag handling ==="
out="$("$REAPER" --help 2>&1)"; rc=$?
assert_eq "help.exit0" "$rc" "0"
assert_contains "help.mentions_usage" "$out" "USAGE"

out="$("$REAPER" --root "$ROOT" --this-flag-does-not-exist 2>&1)"; rc=$?
assert_eq "badflag.exit2" "$rc" "2"

out="$("$REAPER" --root 2>&1)"; rc=$?
assert_eq "rootflag_missing_value.exit2" "$rc" "2"

echo
echo "=== §E JSON mode ==="
JROOT="$WORK/json/maintainer-pr-review"
mkdir -p "$JROOT/r/pr-9/runs/T/gate-check/golangci-lint-cache"
echo "abcdefghij" > "$JROOT/r/pr-9/runs/T/gate-check/golangci-lint-cache/f"

out="$("$REAPER" --root "$JROOT" --json 2>&1)"; rc=$?
assert_eq "json.exit0" "$rc" "0"
if echo "$out" | jq -e . >/dev/null 2>&1; then record_pass "json.valid_json"
else record_fail "json.valid_json" "invalid JSON: $out"; fi

assert_eq "json.root" "$(echo "$out" | jq -r '.root')" "$JROOT"
assert_eq "json.dry_run_true" "$(echo "$out" | jq -r '.dry_run')" "true"
assert_eq "json.count_1" "$(echo "$out" | jq -r '.count')" "1"
assert_eq "json.dirs0_path" "$(echo "$out" | jq -r '.dirs[0].path')" \
    "$JROOT/r/pr-9/runs/T/gate-check/golangci-lint-cache"
assert_true "json.dirs0_kb_is_uint" is_uint "$(echo "$out" | jq -r '.dirs[0].kb')"
assert_true "json.dryrun_survives" test -e \
    "$JROOT/r/pr-9/runs/T/gate-check/golangci-lint-cache"

out="$("$REAPER" --root "$JROOT" --json --execute 2>&1)"
assert_eq "json_execute.dry_run_false" "$(echo "$out" | jq -r '.dry_run')" "false"
assert_true "json_execute.deleted" not_exists \
    "$JROOT/r/pr-9/runs/T/gate-check/golangci-lint-cache"

EROOT="$WORK/empty/maintainer-pr-review"
mkdir -p "$EROOT"
out="$("$REAPER" --root "$EROOT" --json 2>&1)"
assert_eq "json.empty_count_0" "$(echo "$out" | jq -r '.count')" "0"
assert_eq "json.empty_dirs_len_0" "$(echo "$out" | jq -r '.dirs | length')" "0"
assert_eq "json.empty_total_kb_0" "$(echo "$out" | jq -r '.total_kb')" "0"

echo
echo "=== §F default root (no --root) resolves under GC_CITY_ROOT ==="
# tests/lib/tmp.sh unconditionally isolates GC_CITY_ROOT away from the real
# tree (gm-knv7ig) — this exercises the reaper's own default-path assembly
# against that isolated root, never the real .gc/maintainer-pr-review.
DEFAULT_ROOT="$GC_CITY_ROOT/.gc/maintainer-pr-review"
mkdir -p "$DEFAULT_ROOT/x/pr-1/runs/T/gate-check/golangci-lint-cache"
out="$("$REAPER" 2>&1)"; rc=$?
assert_eq "defaultroot.exit0" "$rc" "0"
assert_contains "defaultroot.found_1" "$out" "found 1 golangci-lint-cache dir(s)"
assert_contains "defaultroot.path_under_gc_city_root" "$out" "$GC_CITY_ROOT"

echo
echo "reap-lint-cache tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
