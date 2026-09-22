#!/usr/bin/env bash
#
# test-pseudo-version.sh — assert the "released versions only" guard (gm-mkijn)
# catches the case that produced the rule, and stays quiet on the cases the rule
# does not govern.
#
# The first section is the one that matters. gastownhall/gascity#4920 bumped to
# `v1.1.1-0.20260802141721-eada50a0290b`, a FORM 3 pseudo-version (base version
# is a release, so Go writes `-0.` before the timestamp). The pattern everyone
# reaches for first — vX.Y.Z-<14 digits>-<12 hex> — does not match it. Any future
# "simplification" of IS_PSEUDO_VERSION_RE that reintroduces that blind spot
# fails here.
#
# The remaining sections guard the two ways this check could become noise and
# get switched off: reporting `// indirect` requirements nobody chose, and
# re-reporting a pseudo-version that was already in go.mod before this change.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/pseudo-version-lib.sh"
CHECK="$PACK_DIR/commands/dep-version-check.sh"

# shellcheck source=../scripts/pseudo-version-lib.sh
. "$LIB"

# Temp-file hygiene: named prefix so an orphan is attributable, trap on the
# containing directory so future code paths inherit the cleanup.
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mpr-pseudo-version-test.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected '$expected', got '$actual'"
    fi
}

is_pv() { if is_pseudo_version "$1"; then echo true; else echo false; fi; }

# ---------------- is_pseudo_version: the three forms ----------------

echo "is_pseudo_version — the three Go pseudo-version forms:"

# Form 3, the #4920 case. THE regression test for this whole guard.
assert_eq "form 3 (base is a release) — the real #4920 version" true \
    "$(is_pv 'v1.1.1-0.20260802141721-eada50a0290b')"
# Form 1, no base tag. The only form the naive pattern catches.
assert_eq "form 1 (no base tag)" true \
    "$(is_pv 'v0.0.0-20191202100458-e7afc7fbc510')"
# Form 2, base is a prerelease.
assert_eq "form 2 (base is a prerelease)" true \
    "$(is_pv 'v1.2.3-pre.0.20260802141721-eada50a0290b')"

# The three that are live in gascity's go.mod, so this test also documents them.
assert_eq "live: gascity-packs (form 3)" true \
    "$(is_pv 'v0.3.1-0.20260617013242-33d3a430a67d')"
assert_eq "live: gorilla/websocket (form 3)" true \
    "$(is_pv 'v1.5.4-0.20250319132907-e064f32e3674')"
assert_eq "live: google/shlex (form 1)" true \
    "$(is_pv 'v0.0.0-20191202100458-e7afc7fbc510')"

echo "is_pseudo_version — released versions must NOT match:"
assert_eq "plain release" false "$(is_pv 'v1.1.0')"
assert_eq "release, two-digit minor" false "$(is_pv 'v0.56.0')"
assert_eq "prerelease tag is a real release" false "$(is_pv 'v1.2.3-rc.1')"
assert_eq "+incompatible is a real release" false "$(is_pv 'v2.0.0+incompatible')"
assert_eq "empty string" false "$(is_pv '')"
assert_eq "not a version at all" false "$(is_pv 'main')"
# A 14-digit run inside an ordinary prerelease must not be enough on its own.
assert_eq "timestamp-shaped prerelease without the pseudo shape" false \
    "$(is_pv 'v1.2.3-build.20260802141721')"

# ---------------- parse_gomod_require_line ----------------

echo "parse_gomod_require_line:"
assert_eq "direct requirement" "github.com/a/b	v1.0.0	direct" \
    "$(parse_gomod_require_line '	github.com/a/b v1.0.0')"
assert_eq "indirect requirement" "github.com/a/b	v1.0.0	indirect" \
    "$(parse_gomod_require_line '	github.com/a/b v1.0.0 // indirect')"
assert_eq "diff-added line keeps its directness" "github.com/a/b	v1.0.0	direct" \
    "$(parse_gomod_require_line '+	github.com/a/b v1.0.0')"
assert_eq "single-line require form" "github.com/a/b	v1.0.0	direct" \
    "$(parse_gomod_require_line 'require github.com/a/b v1.0.0')"
assert_eq "module directive is not a requirement" "" \
    "$(parse_gomod_require_line 'module github.com/gastownhall/gascity')"
assert_eq "go directive is not a requirement" "" \
    "$(parse_gomod_require_line 'go 1.26.5')"
assert_eq "block close is not a requirement" "" "$(parse_gomod_require_line ')')"
assert_eq "comment is not a requirement" "" "$(parse_gomod_require_line '// a note')"
assert_eq "blank line is not a requirement" "" "$(parse_gomod_require_line '')"

# ---------------- direct-only scanning of a whole go.mod ----------------

cat >"$TMP_DIR/go.mod" <<'EOF'
module github.com/example/thing

go 1.26.5

require (
	github.com/clean/dep v1.4.0
	github.com/bad/direct v1.1.1-0.20260802141721-eada50a0290b
	github.com/google/shlex v0.0.0-20191202100458-e7afc7fbc510
)

require (
	github.com/noisy/indirect v0.0.0-20211112161151-bc219186db40 // indirect
	github.com/other/indirect v0.20.1-0.20260605175459-433dbaebc97f // indirect
)
EOF

echo "direct_pseudo_versions_from_gomod — indirect requirements are out of scope:"
scan="$(direct_pseudo_versions_from_gomod "$TMP_DIR/go.mod")"
assert_eq "reports exactly the two direct pseudo-versions" "2" \
    "$(printf '%s\n' "$scan" | grep -c . )"
assert_eq "reports the direct offender" "v1.1.1-0.20260802141721-eada50a0290b" \
    "$(printf '%s\n' "$scan" | awk -F'\t' '$1=="github.com/bad/direct"{print $2}')"
assert_eq "does NOT report an indirect pseudo-version" "" \
    "$(printf '%s\n' "$scan" | awk -F'\t' '$1=="github.com/noisy/indirect"{print $2}')"
assert_eq "does NOT report a clean direct dep" "" \
    "$(printf '%s\n' "$scan" | awk -F'\t' '$1=="github.com/clean/dep"{print $2}')"

# ---------------- diff scope: only what THIS change adds ----------------

REPO="$TMP_DIR/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name  test
# Base already carries a pseudo-version. It is pre-existing, so it is a backlog
# item — not this change's fault, and not a reason to block this change.
cat >"$REPO/go.mod" <<'EOF'
module github.com/example/repo

go 1.26.5

require (
	github.com/pre/existing v0.0.0-20191202100458-e7afc7fbc510
	github.com/clean/dep v1.4.0
)
EOF
git -C "$REPO" add go.mod
git -C "$REPO" commit -qm base
git -C "$REPO" branch -q base-ref

echo "added_direct_pseudo_versions — diff scope:"
assert_eq "a change that adds nothing reports nothing" "" \
    "$(added_direct_pseudo_versions "$REPO" base-ref)"

# Now add one, and bump the clean dep to a pseudo-version.
cat >"$REPO/go.mod" <<'EOF'
module github.com/example/repo

go 1.26.5

require (
	github.com/pre/existing v0.0.0-20191202100458-e7afc7fbc510
	github.com/clean/dep v1.4.1-0.20260802141721-eada50a0290b
	github.com/new/indirect v0.0.0-20211112161151-bc219186db40 // indirect
)
EOF
git -C "$REPO" commit -qam "bump"

added="$(added_direct_pseudo_versions "$REPO" base-ref)"
assert_eq "reports the newly-added direct pseudo-version" "v1.4.1-0.20260802141721-eada50a0290b" \
    "$(printf '%s\n' "$added" | awk -F'\t' '$1=="github.com/clean/dep"{print $2}')"
assert_eq "does NOT re-report the pre-existing one" "" \
    "$(printf '%s\n' "$added" | awk -F'\t' '$1=="github.com/pre/existing"{print $2}')"
assert_eq "does NOT report a newly-added INDIRECT pseudo-version" "" \
    "$(printf '%s\n' "$added" | awk -F'\t' '$1=="github.com/new/indirect"{print $2}')"

# ---------------- end-to-end exit codes ----------------

echo "dep-version-check.sh — exit codes:"
out="$(bash "$CHECK" --repo="$REPO" --base=base-ref 2>&1)"; rc=$?
assert_eq "exits 1 when the change adds a pseudo-version" "1" "$rc"
case "$out" in
    *"[BLOCK]"*"github.com/clean/dep"*) record_pass "names the offending module in the BLOCK" ;;
    *) record_fail "names the offending module in the BLOCK" "got: $out" ;;
esac

git -C "$REPO" checkout -q base-ref
out_clean="$(bash "$CHECK" --repo="$REPO" --base=base-ref 2>&1)"; rc_clean=$?
assert_eq "exits 0 when the change adds nothing" "0" "$rc_clean"
case "$out_clean" in
    *"[OK]"*) record_pass "says so rather than exiting silently" ;;
    *) record_fail "says so rather than exiting silently" "got: $out_clean" ;;
esac
git -C "$REPO" checkout -q -

# A repo with no go.mod is not this check's business, and must not fail a
# generic pre-push path in a mixed-language repo.
NON_GO="$TMP_DIR/nongo"; mkdir -p "$NON_GO"; git -C "$NON_GO" init -q
bash "$CHECK" --repo="$NON_GO" --all >/dev/null 2>&1
assert_eq "exits 0 on a repo with no go.mod" "0" "$?"

# --all reports the whole file, including the pre-existing one.
all_out="$(bash "$CHECK" --repo="$REPO" --all 2>&1)"; rc_all=$?
assert_eq "--all exits 1 while any direct pseudo-version remains" "1" "$rc_all"
case "$all_out" in
    *"github.com/pre/existing"*) record_pass "--all surfaces the pre-existing one" ;;
    *) record_fail "--all surfaces the pre-existing one" "got: $all_out" ;;
esac

echo
echo "[test-pseudo-version] passed=$pass failed=$fail"
(( fail == 0 ))
