#!/usr/bin/env bash
#
# test-retention-report.sh — run-dir retention report (gm-lrj42p).
#
# WHAT IS ACTUALLY TESTED. This script is read-only (no --execute exists),
# so the safety properties to prove are about CLASSIFICATION, not deletion:
# §A newest-N-per-PR retention and reclaimable sizing on a plain tree; §B a
# fix-executor-commit.bundle unconditionally pins its run dir even when it
# would otherwise have aged out of the newest-N window; §C root safety
# (missing root, wrong-basename root); §D flag handling including --keep-n
# validation; §E the --json output shape; §F default root resolution under
# GC_CITY_ROOT; §G a live open hold bead pins via its structured
# metadata["mpr.run_dir"] field; §H the free-text regex fallback pins a run
# dir cited in a hold bead's prose, INCLUDING the case where the cited path
# sits immediately before a JSON-escaped \n\n — proving the sed-unescape
# step (not just the regex) is doing its job, since the naive regex alone
# would run past a literal backslash into following prose and never match
# any real on-disk path; §H2-§H6 (gm-ys91ss) a hold query that fails --
# the bd command itself exiting nonzero, succeeding with empty output, or
# returning invalid JSON alike -- must never read as "zero live holds":
# every run dir is forced pinned (hold-unknown) and reclaimable is forced
# to 0, proven against a tree that would otherwise show real reclaimable
# dirs, in both text and --json output, with a matching check that a
# genuinely healthy empty-holds query is NOT mistaken for the failure
# case; §I the runs/latest symlink is read by its actual target, not
# assumed to be the lexicographically-newest run dir; §J --keep-n actually
# changes what's kept, including the --keep-n 0 edge case.
#
# `bd` IS STUBBED IN EVERY SECTION, not just §G/§H — this is the first
# script in this pack whose *report* output depends on a live `bd` query,
# so an unstubbed run would hit whatever real store this host's `bd`
# resolves to (this repo's own, mid-session, with dozens of real open
# mpr-human-hold beads per gm-lrj42p's own notes) and make every section's
# hold/reclaim counts non-deterministic. Same hazard class tests/lib/tmp.sh
# guards for GC_CITY_ROOT; here the guard is a PATH-prepended stub instead,
# same convention as test-mayor-hold-digest.sh. The stub also has toggle
# files for the three ways that query can fail (nonzero exit, empty
# stdout, invalid JSON), independent of its normal $BD_HOLD_LIST content —
# see reset_holds() and §H2-§H6.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
REPORTER="$PACK_DIR/commands/retention-report.sh"

source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then record_pass "$name"
    else record_fail "$name" "got '$got', want '$want'"; fi
}
assert_contains() {
    local name="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then record_pass "$name"
    else record_fail "$name" "missing '$needle' in: $haystack"; fi
}
assert_true() { if "${@:2}"; then record_pass "$1"; else record_fail "$1" "expected true"; fi; }
is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
at_most_n_lines() { [[ "$(wc -l < "$1")" -le "$2" ]]; }

WORK="$(mpr_test_tmpdir)"
mkdir -p "$WORK/bin"

# ---------------------------------------------------------------------------
# bd stub — every section runs with this on PATH. Default: zero live holds.
# `bd list --status open --label mpr-human-hold --json --limit 0` is the
# only invocation shape retention-report.sh ever makes; anything else the
# stub sees is a bug in the script under test, so it deliberately errors
# rather than guessing a response.
# ---------------------------------------------------------------------------
export BD_HOLD_LIST="$WORK/bd_hold_list.json"
export BD_HOLD_LIST_GARBAGE="$WORK/bd_hold_list_garbage"
export BD_HOLD_LIST_FAIL="$WORK/bd_hold_list_fail"
export BD_HOLD_LIST_EMPTY="$WORK/bd_hold_list_empty"

cat > "$WORK/bin/bd" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "list" ]]; then
    shift
    if [[ " $* " == *" --label mpr-human-hold "* ]]; then
        if [[ -f "$BD_HOLD_LIST_FAIL" ]]; then
            echo "stub bd: simulated query failure" >&2
            exit 1
        fi
        if [[ -f "$BD_HOLD_LIST_EMPTY" ]]; then
            exit 0
        fi
        if [[ -f "$BD_HOLD_LIST_GARBAGE" ]]; then
            echo "not valid json {{{"
            exit 0
        fi
        cat "$BD_HOLD_LIST" 2>/dev/null || echo "[]"
        exit 0
    fi
    echo "stub bd: unexpected list invocation: $*" >&2
    exit 1
fi
echo "stub bd: unexpected invocation: $*" >&2
exit 1
STUB
chmod +x "$WORK/bin/bd"
export PATH="$WORK/bin:$PATH"

reset_holds() {
    echo "[]" > "$BD_HOLD_LIST"
    rm -f "$BD_HOLD_LIST_GARBAGE" "$BD_HOLD_LIST_FAIL" "$BD_HOLD_LIST_EMPTY"
}
reset_holds

mkfile_kb() { # path kb
    mkdir -p "$(dirname "$1")"
    dd if=/dev/zero of="$1" bs=1024 count="$2" 2>/dev/null
}

echo "=== §A newest-N-per-PR retention + reclaimable sizing ==="
reset_holds
ROOT="$WORK/a/maintainer-pr-review"
RUNS=(20260901T000000Z 20260905T000000Z 20260910T000000Z 20260915T000000Z 20260919T000000Z)
for r in "${RUNS[@]}"; do
    mkfile_kb "$ROOT/acme-repo1/pr-1/runs/$r/diff.patch" 4
done
ln -s "20260919T000000Z" "$ROOT/acme-repo1/pr-1/runs/latest"

out="$("$REPORTER" --root "$ROOT" 2>&1)"; rc=$?
assert_eq "a.exit0" "$rc" "0"
assert_contains "a.one_pr" "$out" "1 PR dir(s)"
assert_contains "a.five_rundirs" "$out" "5 run dir(s) total"
assert_contains "a.kept_recent_3" "$out" "newest 3 per PR = 3 run dir(s)"
assert_contains "a.reclaimable_2" "$out" "reclaimable — 2 run dir(s)"
assert_contains "a.reclaimable_lists_oldest" "$out" "20260901T000000Z"
assert_contains "a.reclaimable_lists_second" "$out" "20260905T000000Z"
assert_true "a.newest_survives" test -e "$ROOT/acme-repo1/pr-1/runs/20260919T000000Z"
assert_true "a.oldest_untouched_on_disk" test -e "$ROOT/acme-repo1/pr-1/runs/20260901T000000Z"

echo
echo "=== §J --keep-n changes what's kept ==="
# --keep-n 0 means "recent" pins nothing, but runs/latest (§A's symlink,
# pointing at the newest run) is a SEPARATE, unconditional pin source --
# it must survive even at keep-n 0, leaving 4 reclaimable, not 5.
out0="$("$REPORTER" --root "$ROOT" --keep-n 0 2>&1)"
assert_contains "j.keepn0_kept_0" "$out0" "newest 0 per PR = 0 run dir(s)"
assert_contains "j.keepn0_reclaimable_4" "$out0" "reclaimable — 4 run dir(s)"
assert_true "j.keepn0_latest_target_survives" test -e \
    "$ROOT/acme-repo1/pr-1/runs/20260919T000000Z"

out5="$("$REPORTER" --root "$ROOT" --keep-n 5 2>&1)"
assert_contains "j.keepn5_kept_5" "$out5" "newest 5 per PR = 5 run dir(s)"
assert_contains "j.keepn5_reclaimable_0" "$out5" "reclaimable — 0 run dir(s)"

out_badn="$("$REPORTER" --root "$ROOT" --keep-n banana 2>&1)"; rc=$?
assert_eq "j.non_numeric_keepn_exit2" "$rc" "2"

echo
echo "=== §B fix-executor-commit.bundle unconditionally pins its run dir ==="
reset_holds
BROOT="$WORK/b/maintainer-pr-review"
BRUNS=(20260801T000000Z 20260805T000000Z 20260810T000000Z 20260815T000000Z)
for r in "${BRUNS[@]}"; do
    mkfile_kb "$BROOT/acme-repo2/pr-2/runs/$r/diff.patch" 4
done
# oldest run carries the unlanded bundle -- would be reclaimable by age
# alone under --keep-n 3 (4 runs, keep newest 3), but must survive because
# of the bundle.
echo "bundle-bytes" > "$BROOT/acme-repo2/pr-2/runs/20260801T000000Z/fix-executor-commit.bundle"

out="$("$REPORTER" --root "$BROOT" --keep-n 3 2>&1)"; rc=$?
assert_eq "b.exit0" "$rc" "0"
assert_contains "b.pinned_bundle_1" "$out" "bundle=1"
assert_contains "b.reclaimable_0" "$out" "reclaimable — 0 run dir(s)"
assert_true "b.bundle_rundir_survives" test -e \
    "$BROOT/acme-repo2/pr-2/runs/20260801T000000Z"

echo
echo "=== §C root safety ==="
out="$("$REPORTER" --root "$WORK/does-not-exist/maintainer-pr-review" 2>&1)"; rc=$?
assert_eq "c.missing_root_exit1" "$rc" "1"

BADNAME="$(mpr_test_tmpdir not-the-expected-name)"
out="$("$REPORTER" --root "$BADNAME" 2>&1)"; rc=$?
assert_eq "c.wrongname_exit1" "$rc" "1"
assert_contains "c.wrongname_message" "$out" "maintainer-pr-review"

echo
echo "=== §D flag handling ==="
out="$("$REPORTER" --help 2>&1)"; rc=$?
assert_eq "d.help_exit0" "$rc" "0"
assert_contains "d.help_mentions_usage" "$out" "USAGE"

out="$("$REPORTER" --root "$ROOT" --this-flag-does-not-exist 2>&1)"; rc=$?
assert_eq "d.badflag_exit2" "$rc" "2"

out="$("$REPORTER" --root 2>&1)"; rc=$?
assert_eq "d.rootflag_missing_value_exit2" "$rc" "2"

out="$("$REPORTER" --root "$ROOT" --keep-n 2>&1)"; rc=$?
assert_eq "d.keepnflag_missing_value_exit2" "$rc" "2"

echo
echo "=== §E JSON output shape ==="
reset_holds
EROOT="$WORK/e/maintainer-pr-review"
mkfile_kb "$EROOT/acme-repo3/pr-9/runs/20260901T000000Z/diff.patch" 4
mkfile_kb "$EROOT/acme-repo3/pr-9/runs/20260905T000000Z/diff.patch" 4

out="$("$REPORTER" --root "$EROOT" --keep-n 1 --json 2>&1)"; rc=$?
assert_eq "e.exit0" "$rc" "0"
if echo "$out" | jq -e . >/dev/null 2>&1; then record_pass "e.valid_json"
else record_fail "e.valid_json" "invalid JSON: $out"; fi

assert_eq "e.root" "$(echo "$out" | jq -r '.root')" "$EROOT"
assert_eq "e.keep_n" "$(echo "$out" | jq -r '.keep_n')" "1"
assert_eq "e.total_prs" "$(echo "$out" | jq -r '.total_prs')" "1"
assert_eq "e.total_run_dirs" "$(echo "$out" | jq -r '.total_run_dirs')" "2"
assert_eq "e.kept_recent" "$(echo "$out" | jq -r '.kept_recent')" "1"
assert_eq "e.reclaimable_count" "$(echo "$out" | jq -r '.reclaimable_count')" "1"
assert_true "e.reclaimable_kb_is_uint" is_uint "$(echo "$out" | jq -r '.reclaimable_kb')"
assert_eq "e.hold_query_ok_true" "$(echo "$out" | jq -r '.hold_query_ok')" "true"
assert_eq "e.pinned_hold_unknown_0" "$(echo "$out" | jq -r '.pinned_hold_unknown')" "0"

oldrow="$(echo "$out" | jq -c '.run_dirs[] | select(.path | endswith("20260901T000000Z"))')"
assert_eq "e.old_row_reclaimable_true" "$(echo "$oldrow" | jq -r '.reclaimable')" "true"
assert_true "e.old_row_kb_is_uint" is_uint "$(echo "$oldrow" | jq -r '.kb')"
newrow="$(echo "$out" | jq -c '.run_dirs[] | select(.path | endswith("20260905T000000Z"))')"
assert_eq "e.new_row_reclaimable_false" "$(echo "$newrow" | jq -r '.reclaimable')" "false"
assert_contains "e.new_row_reason_recent" "$(echo "$newrow" | jq -r '.reasons | join(",")')" "recent"

EMPTYROOT="$WORK/empty/maintainer-pr-review"
mkdir -p "$EMPTYROOT"
out="$("$REPORTER" --root "$EMPTYROOT" --json 2>&1)"
assert_eq "e.empty_total_prs_0" "$(echo "$out" | jq -r '.total_prs')" "0"
assert_eq "e.empty_total_run_dirs_0" "$(echo "$out" | jq -r '.total_run_dirs')" "0"
assert_eq "e.empty_reclaimable_kb_0" "$(echo "$out" | jq -r '.reclaimable_kb')" "0"
assert_eq "e.empty_run_dirs_len_0" "$(echo "$out" | jq -r '.run_dirs | length')" "0"

echo
echo "=== §F default root (no --root) resolves under GC_CITY_ROOT ==="
reset_holds
# tests/lib/tmp.sh unconditionally isolates GC_CITY_ROOT (gm-knv7ig) -- this
# exercises the reporter's own default-path assembly against that isolated
# root, never the real .gc/maintainer-pr-review.
DEFAULT_ROOT="$GC_CITY_ROOT/.gc/maintainer-pr-review"
mkfile_kb "$DEFAULT_ROOT/x/pr-1/runs/20260901T000000Z/diff.patch" 4
out="$("$REPORTER" 2>&1)"; rc=$?
assert_eq "f.exit0" "$rc" "0"
assert_contains "f.one_rundir" "$out" "1 run dir(s) total"
assert_contains "f.path_under_gc_city_root" "$out" "$GC_CITY_ROOT"

echo
echo "=== §G hold pin via structured metadata[mpr.run_dir] ==="
GROOT="$WORK/g/maintainer-pr-review"
GRUNS=(20260701T000000Z 20260705T000000Z 20260710T000000Z 20260715T000000Z)
for r in "${GRUNS[@]}"; do
    mkfile_kb "$GROOT/acme-repo4/pr-4/runs/$r/diff.patch" 4
done
HELD_RUNDIR="$GROOT/acme-repo4/pr-4/runs/20260701T000000Z"
cat > "$BD_HOLD_LIST" <<EOF
[{"id": "gm-test001", "metadata": {"mpr.run_dir": "$HELD_RUNDIR"}}]
EOF

out="$("$REPORTER" --root "$GROOT" --keep-n 3 2>&1)"; rc=$?
assert_eq "g.exit0" "$rc" "0"
assert_contains "g.pinned_hold_1" "$out" "hold=1"
assert_contains "g.reclaimable_0" "$out" "reclaimable — 0 run dir(s)"
reset_holds

echo
echo "=== §H hold pin via free-text regex fallback, across a JSON-escaped \\n ==="
# Real hold beads' raw JSON embeds description newlines as a literal 2-char
# \n sequence (confirmed against a real captured hold bead, gm-eripg6) --
# NOT a real line break. A path cited immediately before one, like
# "...runs/<ts>\n\nThe orchestrator...", must still resolve to exactly
# "...runs/<ts>" and nothing past it. This is the regression this section
# guards: drop the sed-unescape step in retention-report.sh and this run
# dir stops being pinned (the corrupted match born of running the regex
# straight through the literal backslash-n never matches any real ondisk
# path, so it silently vanishes from PIN_HOLD instead of erroring loudly).
HROOT="$WORK/h/.gc/maintainer-pr-review"
HRUNS=(20260601T000000Z 20260605T000000Z 20260610T000000Z 20260615T000000Z)
for r in "${HRUNS[@]}"; do
    mkfile_kb "$HROOT/acme-repo5/pr-5/runs/$r/diff.patch" 4
done
CITED_RUNDIR="$HROOT/acme-repo5/pr-5/runs/20260601T000000Z"
printf '[{"id": "gm-test002", "metadata": {}, "description": "bundle at %s\\n\\nThe orchestrator exhausted its escalation budget."}]' \
    "$CITED_RUNDIR" > "$BD_HOLD_LIST"

# sanity: prove the fixture really does carry a literal backslash-n, not a
# real newline -- otherwise this section would pass for the wrong reason.
assert_contains "h.fixture_has_literal_backslash_n" "$(cat "$BD_HOLD_LIST")" '\n\n'
assert_true "h.fixture_is_single_line" at_most_n_lines "$BD_HOLD_LIST" 1

out="$("$REPORTER" --root "$HROOT" --keep-n 3 2>&1)"; rc=$?
assert_eq "h.exit0" "$rc" "0"
assert_contains "h.pinned_hold_1" "$out" "hold=1"
assert_contains "h.reclaimable_0" "$out" "reclaimable — 0 run dir(s)"
reset_holds

echo
echo "=== §H2 malformed bd JSON fails CLOSED (gm-ys91ss), not to zero holds ==="
# Reuse §A/§J's $ROOT: 5 run dirs, 2 normally reclaimable at keep-n 3 when
# the hold query is healthy. A broken query must not let those 2 look
# safe -- it must force all 5 to report pinned instead.
reset_holds
: > "$BD_HOLD_LIST_GARBAGE"
out="$("$REPORTER" --root "$ROOT" --keep-n 3 2>&1)"; rc=$?
assert_eq "h2.exit3_on_garbage" "$rc" "3"
assert_contains "h2.warns" "$out" "WARNING"
assert_contains "h2.reclaimable_0" "$out" "reclaimable — 0 run dir(s)"
assert_contains "h2.hold_unknown_5" "$out" "hold-unknown=5"
rm -f "$BD_HOLD_LIST_GARBAGE"
reset_holds

echo
echo "=== §H3 a failing bd command (nonzero exit) also fails CLOSED ==="
: > "$BD_HOLD_LIST_FAIL"
out="$("$REPORTER" --root "$ROOT" --keep-n 3 2>&1)"; rc=$?
assert_eq "h3.exit3_on_command_failure" "$rc" "3"
assert_contains "h3.warns" "$out" "WARNING"
assert_contains "h3.reclaimable_0" "$out" "reclaimable — 0 run dir(s)"
assert_contains "h3.hold_unknown_5" "$out" "hold-unknown=5"
rm -f "$BD_HOLD_LIST_FAIL"
reset_holds

echo
echo "=== §H4 empty bd output (exit 0, no bytes) also fails CLOSED ==="
: > "$BD_HOLD_LIST_EMPTY"
out="$("$REPORTER" --root "$ROOT" --keep-n 3 2>&1)"; rc=$?
assert_eq "h4.exit3_on_empty_output" "$rc" "3"
assert_contains "h4.warns" "$out" "WARNING"
assert_contains "h4.reclaimable_0" "$out" "reclaimable — 0 run dir(s)"
assert_contains "h4.hold_unknown_5" "$out" "hold-unknown=5"
rm -f "$BD_HOLD_LIST_EMPTY"
reset_holds

echo
echo "=== §H5 --json carries hold_query_ok=false + pinned_hold_unknown (stdout stays valid JSON) ==="
# stderr is captured SEPARATELY here, not merged via 2>&1 -- a real --json
# caller only parses stdout, and the WARNING is deliberately written to
# stderr so it can never land inside the parsed object.
: > "$BD_HOLD_LIST_GARBAGE"
out="$("$REPORTER" --root "$ROOT" --keep-n 3 --json 2>"$WORK/h5.stderr")"; rc=$?
err="$(cat "$WORK/h5.stderr")"
assert_eq "h5.exit3" "$rc" "3"
assert_contains "h5.warns_on_stderr" "$err" "WARNING"
if echo "$out" | jq -e . >/dev/null 2>&1; then record_pass "h5.stdout_is_valid_json"
else record_fail "h5.stdout_is_valid_json" "invalid JSON: $out"; fi
assert_eq "h5.hold_query_ok_false" "$(echo "$out" | jq -r '.hold_query_ok')" "false"
assert_eq "h5.pinned_hold_unknown_5" "$(echo "$out" | jq -r '.pinned_hold_unknown')" "5"
assert_eq "h5.reclaimable_count_0" "$(echo "$out" | jq -r '.reclaimable_count')" "0"
assert_eq "h5.no_row_marked_reclaimable" \
    "$(echo "$out" | jq -r '[.run_dirs[] | select(.reclaimable)] | length')" "0"
assert_contains "h5.rows_carry_hold_unknown_reason" \
    "$(echo "$out" | jq -r '[.run_dirs[].reasons[]] | unique | join(",")')" "hold-unknown"
rm -f "$BD_HOLD_LIST_GARBAGE"
reset_holds

echo
echo "=== §H6 a genuinely healthy empty-holds query is NOT mistaken for failure ==="
# Guards against a sloppy fix that conflates "queried fine, zero holds"
# with "couldn't query" -- reset_holds's healthy "[]" must not trip §H2-H5's
# new failure path. Cross-checks §A/§J's own reclaimable=2 baseline via
# --json this time.
out="$("$REPORTER" --root "$ROOT" --keep-n 3 --json 2>&1)"; rc=$?
assert_eq "h6.exit0" "$rc" "0"
assert_eq "h6.hold_query_ok_true" "$(echo "$out" | jq -r '.hold_query_ok')" "true"
assert_eq "h6.pinned_hold_unknown_0" "$(echo "$out" | jq -r '.pinned_hold_unknown')" "0"
assert_eq "h6.reclaimable_count_2" "$(echo "$out" | jq -r '.reclaimable_count')" "2"

echo
echo "=== §I runs/latest is read by its actual symlink target ==="
IROOT="$WORK/i/maintainer-pr-review"
IRUNS=(20260501T000000Z 20260505T000000Z 20260510T000000Z)
for r in "${IRUNS[@]}"; do
    mkfile_kb "$IROOT/acme-repo6/pr-6/runs/$r/diff.patch" 4
done
# latest deliberately points at the OLDEST run, not the newest -- proves
# the report reads the real target rather than assuming "latest" == newest.
ln -s "20260501T000000Z" "$IROOT/acme-repo6/pr-6/runs/latest"

out="$("$REPORTER" --root "$IROOT" --keep-n 1 --json 2>&1)"; rc=$?
assert_eq "i.exit0" "$rc" "0"
oldest_row="$(echo "$out" | jq -c '.run_dirs[] | select(.path | endswith("20260501T000000Z"))')"
assert_eq "i.oldest_pinned_via_latest" "$(echo "$oldest_row" | jq -r '.reclaimable')" "false"
assert_contains "i.oldest_reason_is_latest" "$(echo "$oldest_row" | jq -r '.reasons | join(",")')" "latest"
middle_row="$(echo "$out" | jq -c '.run_dirs[] | select(.path | endswith("20260505T000000Z"))')"
assert_eq "i.middle_reclaimable_true" "$(echo "$middle_row" | jq -r '.reclaimable')" "true"
newest_row="$(echo "$out" | jq -c '.run_dirs[] | select(.path | endswith("20260510T000000Z"))')"
assert_contains "i.newest_reason_is_recent" "$(echo "$newest_row" | jq -r '.reasons | join(",")')" "recent"

echo
echo "retention-report tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
