#!/usr/bin/env bash
#
# test-tmp-hygiene-production.sh — commands/ and scripts/ must not leak temp
# entries, on their FAILURE paths as well as their happy ones.
#
# Bead gm-a49jw. Sibling to test-tmp-hygiene.sh, which covers tests/. They are
# separate files because the two halves need different techniques and have
# different truths:
#
#   tests/       leaked on the happy path — the files simply never cleaned up,
#                and running them was enough to prove it.
#   commands/    do NOT leak on the happy path. Every site already removes its
#   scripts/     scratch file where it decides what to do. What they missed is
#                the paths that skip that line: a `set -e` abort between the
#                mint and the remove, and signals.
#
# So the dynamic layer here deliberately drives each entrypoint TWICE — once
# succeeding, once failing — because a single happy-path run reports clean for
# code that strands a file on every error. That is not hypothetical: measured
# against the pre-fix publish-review.sh, `gh pr comment` returning nonzero in the
# close-superseded branch aborted under `set -e` past its `rm -f` and left a
# /tmp/tmp.XXXXXXXXXX behind, while the identical run with a succeeding comment
# left nothing. Case 2 below is that exact regression.
#
# Why a private TMPDIR rather than diffing the real one: mktemp honours TMPDIR,
# so everything a child mints lands in ours, and concurrent mpr runs elsewhere on
# this host (there are several a day) cannot make the assertion flap. Whatever
# survives in there is unambiguously ours.
#
# NOTE these are hygiene assertions only. Whether each script does its real job
# is covered by test-publish-silencer.sh, test-codeql-precheck.sh and
# test-stale-cr-reconcile.sh; this file deliberately ignores exit codes and
# output, because a script that fails its task must still not litter.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
FAKE_GC_BIN="$TEST_DIR/lib/fake-gc.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/mpr-prod-hygiene.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT

BIN="$ROOT/bin"; mkdir -p "$BIN"
ln -sf "$FAKE_GH_BIN" "$BIN/gh"
[[ -f "$FAKE_GC_BIN" ]] && ln -sf "$FAKE_GC_BIN" "$BIN/gc"

# --- layer 1: static — no bare `mktemp` anywhere in production ---------------
# Bare = `mktemp` or `mktemp -d` with no template argument. That form yields
# /tmp/tmp.XXXXXXXXXX, which names no owner: it is why 841 orphaned files and
# 5129 orphaned dirs on this host could not be attributed to a caller without
# bisecting the corpus. A template costs one string and makes any future leak
# self-identifying.
#
# Unlike the tests/ ratchet this list is EMPTY, and should stay that way — the
# production corpus was converted in full rather than grandfathered, because it
# is four sites rather than thirty-two. An entry here is a regression, not a
# backlog item.
BARE_MKTEMP_GRANDFATHERED=()

uses_bare_mktemp() {
    # `grep -c`, never `grep -q` — see the same note in test-tmp-hygiene.sh.
    # Under `set -o pipefail`, `grep -q` exits at its first match, SIGPIPEs the
    # still-writing sed, and the pipeline reports the sed failure instead, so a
    # file would pass BECAUSE its violation appeared early. `-c` reads all input.
    #
    # A quote or a dash after the command means a template or another flag
    # follows, so neither may appear in the terminator class.
    local hits
    hits="$(sed 's/^[[:space:]]*#.*$//' "$1" \
        | grep -cE 'mktemp([[:space:]]+-d)?[[:space:]]*(\)|;|&|\||$)')" || true
    [[ "${hits:-0}" -gt 0 ]]
}

test_no_bare_mktemp_in_production() {
    local offenders="" stale="" f base g listed
    for f in "$PACK_DIR"/commands/*.sh "$PACK_DIR"/scripts/*.sh; do
        [[ -f "$f" ]] || continue
        base="$(basename "$f")"
        listed=0
        for g in ${BARE_MKTEMP_GRANDFATHERED+"${BARE_MKTEMP_GRANDFATHERED[@]}"}; do
            [[ "$base" == "$g" ]] && { listed=1; break; }
        done
        if uses_bare_mktemp "$f"; then
            (( listed )) || offenders+=" $base"
        else
            (( listed )) && stale+=" $base"
        fi
    done

    if [[ -n "$offenders" ]]; then
        record_fail "no bare 'mktemp' in commands/ or scripts/" \
            "give it a template, e.g. mktemp -d \"\${TMPDIR:-/tmp}/mpr-<what>.XXXXXX\" —$offenders"
    else
        record_pass "no bare 'mktemp' in commands/ or scripts/"
    fi

    if [[ -n "$stale" ]]; then
        record_fail "production grandfather list is empty" \
            "converted — remove from BARE_MKTEMP_GRANDFATHERED:$stale"
    else
        record_pass "production grandfather list is empty (ratchet is tight)"
    fi
}

# --- layer 2: dynamic — each entrypoint leaves a private TMPDIR empty --------

# assert_clean LABEL <<< runs a command with TMPDIR pointed at a fresh sandbox.
# Usage: assert_clean "label" env... -- command...
assert_clean() {
    local label="$1"; shift
    local sandbox leaked
    sandbox="$(mktemp -d "$ROOT/sandbox.XXXXXX")"
    ( export TMPDIR="$sandbox" PATH="$BIN:$PATH"; "$@" ) >/dev/null 2>&1
    leaked="$(find "$sandbox" -mindepth 1 2>/dev/null)"
    if [[ -n "$leaked" ]]; then
        record_fail "$label" \
            "$(printf '%s\n' "$leaked" | wc -l) entr(y/ies) left: $(printf '%s\n' "$leaked" | head -3 | xargs -r -n1 basename | tr '\n' ' ')"
    else
        record_pass "$label"
    fi
    rm -rf "$sandbox"
}

make_publish_run_dir() {
    local d; d="$(mktemp -d "$ROOT/pubrun.XXXXXX")"
    cp -r "$TEST_DIR/fixtures/run-dir/." "$d/"
    printf '%s' "$d"
}

test_publish_review_hygiene() {
    local run_dir
    run_dir="$(make_publish_run_dir)"

    # 1. happy path — the one a naive guard would check, and which passed even
    #    before the fix.
    assert_clean \
        "publish-review close-superseded (comment succeeds)" \
        env FAKE_GH_COMMENT_RC=0 \
        bash "$PACK_DIR/commands/publish-review.sh" \
            --run-dir "$run_dir" --category close-superseded --superseded-by '#999'

    # 2. THE REGRESSION. `gh pr comment` fails, `set -e` aborts the script past
    #    its own `rm -f`, and anything minted after the EXIT trap was installed
    #    is stranded unless the trap covers the containing directory.
    assert_clean \
        "publish-review close-superseded (comment FAILS — set -e abort path)" \
        env FAKE_GH_COMMENT_RC=1 \
        bash "$PACK_DIR/commands/publish-review.sh" \
            --run-dir "$run_dir" --category close-superseded --superseded-by '#999'

    # 3. the ordinary category, which mints the same three body files by a
    #    different route.
    assert_clean \
        "publish-review request-changes" \
        env bash "$PACK_DIR/commands/publish-review.sh" \
            --run-dir "$run_dir" --category request-changes
}

test_codeql_precheck_hygiene() {
    # 200 = the parse-and-return path; 404 = the early-return path, where
    # `gh api` exits nonzero and the function bails before its normal cleanup.
    assert_clean "codeql-precheck (alerts returned, HTTP 200)" \
        env FAKE_GH_CODEQL_STATUS=200 FAKE_GH_CODEQL_BODY='[]' \
        bash "$PACK_DIR/scripts/codeql-precheck.sh" test-owner/test-repo 4242

    assert_clean "codeql-precheck (code scanning off, HTTP 404 — early return)" \
        env FAKE_GH_CODEQL_STATUS=404 \
        bash "$PACK_DIR/scripts/codeql-precheck.sh" test-owner/test-repo 4242
}

make_stale_cr_run_dir() {
    local d; d="$(mktemp -d "$ROOT/screrun.XXXXXX")"
    jq -n '{category:"request-changes", repo:"test-owner/test-repo", pr_number:4242,
            author_login:"contributor", repo_policy:{is_maintained_repo:true},
            out_of_diff:{stale_reviews:[{author:"human-reviewer",
                                         state:"CHANGES_REQUESTED",
                                         submittedAt:"2026-06-01T00:00:00Z",
                                         commit:"cafe0001"}]}}' \
        > "$d/review-decision.json"
    jq -n '{headRefOid:"beef0002", title:"a test PR",
            url:"https://github.com/test-owner/test-repo/pull/4242"}' > "$d/metadata.json"
    printf '%s' "$d"
}

test_stale_cr_reconcile_hygiene() {
    local reviews
    reviews="$(jq -nc '[{id:987654, user:{login:"human-reviewer"},
                         state:"CHANGES_REQUESTED", commit_id:"cafe0001",
                         submitted_at:"2026-06-01T00:00:00Z",
                         body:"Please rename foo to bar."}]')"

    # The verify command is a model call — the slowest step here and so the
    # likeliest place to be interrupted. Drive it both ways: a normal verdict,
    # and one that exits nonzero mid-loop.
    assert_clean "stale-cr-reconcile (verify returns a verdict)" \
        env FAKE_GH_USER=mpr-bot FAKE_GH_REVIEWS="$reviews" \
            FAKE_GH_COMPARE_FILES='[{"filename":"x.py","status":"modified","patch":"@@ -1 +1 @@\n-foo\n+bar"}]' \
            GC_MPR_STALE_CR_RECONCILE=surface \
            GC_MPR_STALE_CR_VERIFY_CMD='printf "## Addressed\nyes\n"' \
        bash "$PACK_DIR/scripts/stale-cr-reconcile.sh" "$(make_stale_cr_run_dir)"

    assert_clean "stale-cr-reconcile (verify command FAILS)" \
        env FAKE_GH_USER=mpr-bot FAKE_GH_REVIEWS="$reviews" \
            FAKE_GH_COMPARE_FILES='[{"filename":"x.py","status":"modified","patch":"@@ -1 +1 @@\n-foo\n+bar"}]' \
            GC_MPR_STALE_CR_RECONCILE=surface \
            GC_MPR_STALE_CR_VERIFY_CMD='exit 1' \
        bash "$PACK_DIR/scripts/stale-cr-reconcile.sh" "$(make_stale_cr_run_dir)"
}

echo "=== tmp hygiene (production: commands/ + scripts/) ==="
test_no_bare_mktemp_in_production
test_publish_review_hygiene
test_codeql_precheck_hygiene
test_stale_cr_reconcile_hygiene

echo
echo "passed: $pass  failed: $fail"
(( fail == 0 ))
