#!/usr/bin/env bash
#
# test-rebase-resolve.sh — unit tests for the rebase-on-conflict feature
# (bead gm-vs5r954). Two layers:
#
#   1. Conflict-resolution logic (scripts/rebase-resolve-lib.sh) exercised
#      against real temp git repos: identical → take one, disjoint/one-side
#      addition → keep, both-add-tests → keep both, real code conflict → refuse.
#   2. Static guards on commands/run-pr.sh: the executor pushes use
#      --force-with-lease (Part 1 deterministic-push fix), and the rebase
#      force-push uses --force-with-lease too. Plus a real-git integration
#      proof that a force-with-lease push lands a rebased branch where a plain
#      push is rejected non-fast-forward.
#
# No network, no gh, no models. Pure git + the lib.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/rebase-resolve-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

# shellcheck source=../scripts/rebase-resolve-lib.sh disable=SC1091
. "$LIB"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# Deterministic, hermetic git identity for the temp repos.
export GIT_AUTHOR_NAME="Test Author" GIT_AUTHOR_EMAIL="author@example.com"
export GIT_COMMITTER_NAME="Test Maintainer" GIT_COMMITTER_EMAIL="maint@example.com"
export GIT_CONFIG_NOSYSTEM=1
unset GIT_DIR GIT_WORK_TREE 2>/dev/null || true

# new_repo: create an isolated git repo in a fresh tmpdir, print its path.
new_repo() {
    local d
    d="$(mktemp -d "${TMPDIR:-/tmp}/gc-rebase-test.XXXXXX")"
    git -C "$d" init -q -b main
    git -C "$d" config commit.gpgsign false
    printf '%s' "$d"
}

# make_conflict_repo <file> <base_content> <ours_content> <theirs_content>
#
# Builds main with <base_content> in <file>, branches `feature` from it, makes
# `feature` set the file to <ours_content>, advances main to <theirs_content>,
# then checks out feature and rebases it onto main — leaving the working tree
# mid-rebase with a conflict in <file>. Echoes the repo path. (If the rebase
# happens to apply cleanly, the test using it will detect "not in conflict".)
make_conflict_repo() {
    local file="$1" base="$2" ours="$3" theirs="$4"
    local d; d="$(new_repo)"
    (
        cd "$d" || exit 1
        mkdir -p "$(dirname "$file")"
        printf '%s' "$base" > "$file"
        git add -A && git commit -qm "base"
        git checkout -q -b feature
        printf '%s' "$ours" > "$file"
        git add -A && git commit -qm "feature change"
        git checkout -q main
        printf '%s' "$theirs" > "$file"
        git add -A && git commit -qm "main change"
        git checkout -q feature
        git rebase main >/dev/null 2>&1 || true
    )
    printf '%s' "$d"
}

# in_conflict <repo>: 0 if the repo currently has unmerged paths.
in_conflict() {
    [[ -n "$(git -C "$1" ls-files --unmerged 2>/dev/null)" ]]
}

# has_markers <repo>: 0 if any tracked file still has conflict markers.
has_markers() {
    git -C "$1" -c core.pager=cat grep -lE '^(<<<<<<< |=======$|>>>>>>> )' -- . 2>/dev/null | grep -q .
}

# ---------------------------------------------------------------------------
# is_additive_keepboth_path classification
# ---------------------------------------------------------------------------

test_additive_path_classification() {
    local p
    # Should be treated as additive (keep-both safe):
    for p in \
        "packs/foo/tests/test-bar.sh" \
        "src/widget_test.go" \
        "app/components/Button.test.tsx" \
        "spec/models/user_spec.rb" \
        "docs/usage.md" \
        "README.md" \
        "CHANGELOG.md" \
        "testdata/golden/out.txt" \
        "internal/fixtures/sample.json" \
        "x/__snapshots__/View.snap" \
        "pkg/foo_test.py" \
        "test_helpers.py" \
        "e2e/login.spec.ts"
    do
        if ! is_additive_keepboth_path "$p"; then
            record_fail "additive-path/$p" "expected additive, got non-additive"
            return
        fi
    done
    # Should NOT be treated as additive (source code → never auto-keep-both):
    for p in \
        "src/main.go" \
        "internal/server/handler.py" \
        "app/components/Button.tsx" \
        "lib/parser.rb" \
        "cmd/gc/main.go" \
        "Makefile" \
        "scripts/deploy.sh"
    do
        if is_additive_keepboth_path "$p"; then
            record_fail "additive-path/$p" "expected NON-additive (source), got additive"
            return
        fi
    done
    record_pass "additive-path classification (tests/docs/fixtures yes; source no)"
}

# ---------------------------------------------------------------------------
# resolve_conflict_markers_in_file — direct unit cases (no git needed)
# ---------------------------------------------------------------------------

# write_conflict_file <path> <ours_block> <theirs_block>
write_conflict_file() {
    local path="$1" ours="$2" theirs="$3"
    {
        echo "unchanged top"
        echo "<<<<<<< HEAD"
        [[ -n "$ours" ]] && printf '%s\n' "$ours"
        echo "======="
        [[ -n "$theirs" ]] && printf '%s\n' "$theirs"
        echo ">>>>>>> branch"
        echo "unchanged bottom"
    } > "$path"
}

test_resolve_identical_takes_one() {
    local f; f="$(mktemp)"
    write_conflict_file "$f" "same line" "same line"
    if resolve_conflict_markers_in_file "$f" 0; then
        # Exactly one copy of "same line", no markers.
        if [[ "$(grep -c '^same line$' "$f")" == "1" ]] && ! grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/identical-takes-one"
        else
            record_fail "resolve/identical-takes-one" "content: $(tr '\n' '|' < "$f")"
        fi
    else
        record_fail "resolve/identical-takes-one" "returned non-zero (rc=$?)"
    fi
    rm -f "$f"
}

test_resolve_one_side_empty_takes_nonempty() {
    local f; f="$(mktemp)"
    # ours empty, theirs adds a line → take theirs.
    write_conflict_file "$f" "" "added by theirs"
    if resolve_conflict_markers_in_file "$f" 0; then
        if grep -q '^added by theirs$' "$f" && ! grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/one-side-empty-takes-nonempty"
        else
            record_fail "resolve/one-side-empty-takes-nonempty" "content: $(tr '\n' '|' < "$f")"
        fi
    else
        record_fail "resolve/one-side-empty-takes-nonempty" "returned non-zero (rc=$?)"
    fi
    rm -f "$f"
}

test_resolve_both_add_refused_when_not_allowed() {
    local f; f="$(mktemp)"
    # both non-empty, differ, keep-both NOT allowed (source file policy) → refuse.
    write_conflict_file "$f" "ours_code()" "theirs_code()"
    if resolve_conflict_markers_in_file "$f" 0; then
        record_fail "resolve/both-add-refused-source" "should have refused, but resolved"
    else
        # File must be left UNTOUCHED (markers intact).
        if grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/both-add-refused-source (markers left intact)"
        else
            record_fail "resolve/both-add-refused-source" "refused but mutated file"
        fi
    fi
    rm -f "$f"
}

test_resolve_both_add_kept_when_allowed() {
    local f; f="$(mktemp)"
    # both non-empty, differ, keep-both ALLOWED (test/doc policy) → union.
    write_conflict_file "$f" "func TestA(t *testing.T) {}" "func TestB(t *testing.T) {}"
    if resolve_conflict_markers_in_file "$f" 1; then
        if grep -q 'TestA' "$f" && grep -q 'TestB' "$f" && ! grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/both-add-kept-when-allowed (union keeps both)"
        else
            record_fail "resolve/both-add-kept-when-allowed" "content: $(tr '\n' '|' < "$f")"
        fi
    else
        record_fail "resolve/both-add-kept-when-allowed" "returned non-zero (rc=$?)"
    fi
    rm -f "$f"
}

test_resolve_both_add_go_invalid_union_refused() {
    # Same allow_keepboth=1 path as both-add-kept-when-allowed above, but the
    # union of ours+theirs is not valid Go (an unbalanced brace: "theirs"
    # opens an `if` that only the shared unchanged bottom's `}` exists to
    # close, leaving the outer func unclosed). Guards gm-e5w4zo / ga-nlvpzq:
    # the awk marker resolution alone reports success even though the result
    # doesn't parse — resolve_conflict_markers_in_file must catch this for
    # *.go paths and refuse rather than certify a broken merge.
    local f; f="$(mktemp --suffix=.go)"
    {
        echo "package foo"
        echo ""
        echo "func TestShared(t *testing.T) {"
        echo "	setup()"
        echo "<<<<<<< HEAD"
        echo "	x := 1"
        echo "======="
        echo "	if x > 0 {"
        echo ">>>>>>> branch"
        echo "}"
    } > "$f"
    if resolve_conflict_markers_in_file "$f" 1; then
        record_fail "resolve/both-add-go-invalid-refused" "should have refused unparseable Go union, but resolved"
    else
        if grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/both-add-go-invalid-refused (markers left intact)"
        else
            record_fail "resolve/both-add-go-invalid-refused" "refused but mutated file"
        fi
    fi
    rm -f "$f"
}

test_resolve_both_add_go_nested_func_refused() {
    # The actual ga-okig8k / gm-oxpe4c production shape, distinct from the
    # unbalanced-brace-via-if-statement shape in both-add-go-invalid-refused
    # above: "ours" is a plain continuation of TestFoo's body (adds a line,
    # no brace of its own); "theirs" starts a whole second, complete test
    # function at the same anchor. Keep-both concatenation (ours then theirs)
    # nests TestBar's declaration inside TestFoo's still-open body, and
    # TestFoo's own trailing "}" (shared, below the hunk) ends up closing
    # over the nested func instead of TestFoo. awk's marker accounting alone
    # sees a fully-resolved hunk and would report success; only a real Go
    # parse catches this.
    local f; f="$(mktemp --suffix=.go)"
    {
        echo "package foo"
        echo ""
        echo "import \"testing\""
        echo ""
        echo "func TestFoo(t *testing.T) {"
        echo "	setup()"
        echo "<<<<<<< HEAD"
        echo "	extra()"
        echo "======="
        echo "func TestBar(t *testing.T) {"
        echo "	other()"
        echo "}"
        echo ">>>>>>> branch"
        echo "}"
    } > "$f"
    if resolve_conflict_markers_in_file "$f" 1; then
        record_fail "resolve/both-add-go-nested-func-refused" "should have refused the nested-declaration union, but resolved"
    else
        if grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/both-add-go-nested-func-refused (markers left intact)"
        else
            record_fail "resolve/both-add-go-nested-func-refused" "refused but mutated file"
        fi
    fi
    rm -f "$f"
}

test_resolve_both_add_sh_invalid_union_refused() {
    # gm-oxpe4c generalization: the same union-not-verified-parseable gap
    # applies to any language the resolver might KEEP-BOTH on, not just Go.
    # "ours" opens a block (an `if`) it never closes within the hunk;
    # "theirs" starts an unrelated function at the same anchor. Concatenated,
    # the shared trailing "}" below the hunk closes theirs' function instead
    # of ours' dangling `if` (which needed a `fi`, not a brace) — a real
    # shell parse error, invisible to the marker-only awk pass.
    local f; f="$(mktemp --suffix=.sh)"
    {
        echo "#!/usr/bin/env bash"
        echo "foo() {"
        echo "	if [[ -n \"\$1\" ]]; then"
        echo "<<<<<<< HEAD"
        echo "		echo ours"
        echo "======="
        echo "bar() {"
        echo "	echo theirs"
        echo "}"
        echo ">>>>>>> branch"
        echo "}"
    } > "$f"
    if resolve_conflict_markers_in_file "$f" 1; then
        record_fail "resolve/both-add-sh-invalid-refused" "should have refused unparseable shell union, but resolved"
    else
        if grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/both-add-sh-invalid-refused (markers left intact)"
        else
            record_fail "resolve/both-add-sh-invalid-refused" "refused but mutated file"
        fi
    fi
    rm -f "$f"
}

test_resolve_both_add_py_invalid_union_refused() {
    # Same gap, Python shape: "ours" continues the first def's body; "theirs"
    # opens a second def with an unclosed parameter list. The union is
    # neither valid as one function nor two — a real compile catches it,
    # markers alone do not.
    local f; f="$(mktemp --suffix=.py)"
    {
        echo "def foo():"
        echo "    setup()"
        echo "<<<<<<< HEAD"
        echo "    extra()"
        echo "======="
        echo "def bar("
        echo "    other()"
        echo ">>>>>>> branch"
    } > "$f"
    if resolve_conflict_markers_in_file "$f" 1; then
        record_fail "resolve/both-add-py-invalid-refused" "should have refused unparseable Python union, but resolved"
    else
        if grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/both-add-py-invalid-refused (markers left intact)"
        else
            record_fail "resolve/both-add-py-invalid-refused" "refused but mutated file"
        fi
    fi
    rm -f "$f"
}

test_resolve_both_add_toml_invalid_union_refused() {
    # Same gap, TOML shape: both sides add a key into the same already-open
    # table ("a"), and one of the keys collides — a duplicate key is a TOML
    # decode error, not something the marker-only awk pass can see.
    local f; f="$(mktemp --suffix=.toml)"
    {
        echo "[a]"
        echo "x = 1"
        echo "<<<<<<< HEAD"
        echo "y = 2"
        echo "======="
        echo "x = 3"
        echo ">>>>>>> branch"
    } > "$f"
    if resolve_conflict_markers_in_file "$f" 1; then
        record_fail "resolve/both-add-toml-invalid-refused" "should have refused unparseable TOML union, but resolved"
    else
        if grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/both-add-toml-invalid-refused (markers left intact)"
        else
            record_fail "resolve/both-add-toml-invalid-refused" "refused but mutated file"
        fi
    fi
    rm -f "$f"
}

test_resolve_both_add_json_invalid_union_refused() {
    # Same gap, JSON shape: both sides add a sibling key at the same anchor.
    # Each addition is individually plausible, but naive keep-both
    # concatenation omits the comma that would need to separate them —
    # invalid JSON that only a real parse detects.
    local f; f="$(mktemp --suffix=.json)"
    {
        echo "{"
        echo "  \"a\": 1,"
        echo "<<<<<<< HEAD"
        echo "  \"b\": 2"
        echo "======="
        echo "  \"c\": 3"
        echo ">>>>>>> branch"
        echo "}"
    } > "$f"
    if resolve_conflict_markers_in_file "$f" 1; then
        record_fail "resolve/both-add-json-invalid-refused" "should have refused unparseable JSON union, but resolved"
    else
        if grep -q '^<<<<<<< ' "$f"; then
            record_pass "resolve/both-add-json-invalid-refused (markers left intact)"
        else
            record_fail "resolve/both-add-json-invalid-refused" "refused but mutated file"
        fi
    fi
    rm -f "$f"
}

test_resolve_malformed_markers_refused() {
    local f; f="$(mktemp)"
    # Unterminated conflict (no >>>>>>>) → malformed → refuse, untouched.
    {
        echo "<<<<<<< HEAD"
        echo "ours"
        echo "======="
        echo "theirs"
    } > "$f"
    if resolve_conflict_markers_in_file "$f" 1; then
        record_fail "resolve/malformed-refused" "should have refused malformed markers"
    else
        record_pass "resolve/malformed-refused"
    fi
    rm -f "$f"
}

# ---------------------------------------------------------------------------
# attempt_trivial_conflict_resolution — against real git rebases
# ---------------------------------------------------------------------------

# Disjoint additive change in a SOURCE file: ours adds a line near the top,
# theirs adds a line at the bottom. The desired TRIVIAL outcome is "both
# additions present, no conflict markers". git's own 3-way merge resolves
# well-separated disjoint additions cleanly (no conflict) — that is itself the
# trivial-success result. When the regions are close enough that git DOES emit
# a conflict, the hunks are one-side-empty and our resolver keeps both. Accept
# either path; assert only the end state (both lines present, no markers).
test_git_disjoint_keepboth_source() {
    local d
    d="$(make_conflict_repo "src/app.go" \
        $'package app\n\nfunc A() {}\nfunc B() {}\nfunc C() {}\n' \
        $'package app\n\n// added by feature\nfunc A() {}\nfunc B() {}\nfunc C() {}\n' \
        $'package app\n\nfunc A() {}\nfunc B() {}\nfunc C() {}\n\n// added by main\n')"
    if in_conflict "$d"; then
        if ! ( cd "$d" && attempt_trivial_conflict_resolution ); then
            record_fail "git/disjoint-keepboth-source" "resolver refused a trivially-disjoint conflict (rc=$?)"
            rm -rf "$d"; return
        fi
    fi
    if ! has_markers "$d" \
       && grep -q 'added by feature' "$d/src/app.go" \
       && grep -q 'added by main' "$d/src/app.go"; then
        record_pass "git/disjoint-keepboth-source (both disjoint additions kept)"
    else
        record_fail "git/disjoint-keepboth-source" "markers or content wrong: $(tr '\n' '|' < "$d/src/app.go")"
    fi
    rm -rf "$d"
}

# Force a genuine ONE-SIDE-EMPTY conflict in a SOURCE file and verify the
# resolver keeps the non-empty side even for source code (no both-non-empty
# hunk, so it's provably safe). Construction: a one-line file; feature inserts a
# line *above* it, main also inserts a *different* line above it at the same
# anchor — but we make feature's hunk and main's hunk land on opposite sides so
# one side of the merge hunk is empty. We achieve a deterministic one-side-empty
# conflict by having feature delete-and-re-add identical content (no net change)
# while main inserts — git then shows main's insertion against an empty feature
# side.
test_git_one_side_empty_resolves() {
    local d; d="$(new_repo)"
    (
        cd "$d" || exit 1
        printf 'package app\nfunc Keep() {}\n' > app.go
        git add -A && git commit -qm base
        git checkout -q -b feature
        # Feature: rewrite the file to the SAME bytes (touch, no semantic change)
        # plus an appended blank — then revert the blank so feature == base in
        # content but with its own commit. Net: feature makes no content change
        # at the conflict region.
        printf 'package app\nfunc Keep() {}\n' > app.go
        git commit -q --allow-empty -am "feature no-op touch"
        git checkout -q main
        # Main: insert a new function below — a pure addition.
        printf 'package app\nfunc Keep() {}\nfunc MainOnly() {}\n' > app.go
        git add -A && git commit -qm "main adds MainOnly"
        git checkout -q feature
        git rebase main >/dev/null 2>&1 || true
    )
    # This commonly applies cleanly (feature had no real change) — that is the
    # trivial outcome. If it conflicts, our resolver must keep MainOnly.
    if in_conflict "$d"; then
        if ! ( cd "$d" && attempt_trivial_conflict_resolution ); then
            record_fail "git/one-side-empty-resolves" "resolver refused a one-side-empty conflict (rc=$?)"
            rm -rf "$d"; return
        fi
    fi
    if ! has_markers "$d" && grep -q 'MainOnly' "$d/app.go"; then
        record_pass "git/one-side-empty-resolves (non-empty side kept, no markers)"
    else
        record_fail "git/one-side-empty-resolves" "content: $(tr '\n' '|' < "$d/app.go")"
    fi
    rm -rf "$d"
}

# Both-add to a TEST file at the SAME location (both non-empty, differ). This is
# the operator's canonical "a and b both add tests, just keep both" case. The
# resolver must KEEP BOTH because the path is a test file.
test_git_both_add_tests_keepboth() {
    local d
    d="$(make_conflict_repo "pkg/widget_test.go" \
        $'package widget\n' \
        $'package widget\n\nfunc TestFeatureA(t *testing.T) { /* a */ }\n' \
        $'package widget\n\nfunc TestFeatureB(t *testing.T) { /* b */ }\n')"
    if ! in_conflict "$d"; then
        record_fail "git/both-add-tests-keepboth" "rebase did not produce a conflict to test"
        rm -rf "$d"; return
    fi
    if ( cd "$d" && attempt_trivial_conflict_resolution ); then
        if ! has_markers "$d" \
           && grep -q 'TestFeatureA' "$d/pkg/widget_test.go" \
           && grep -q 'TestFeatureB' "$d/pkg/widget_test.go"; then
            record_pass "git/both-add-tests-keepboth (test file → union keeps both)"
        else
            record_fail "git/both-add-tests-keepboth" "content: $(tr '\n' '|' < "$d/pkg/widget_test.go")"
        fi
    else
        record_fail "git/both-add-tests-keepboth" "resolver refused both-add on a test file (rc=$?)"
    fi
    rm -rf "$d"
}

# Identical change on both sides → take one (cleanly resolves, single copy).
test_git_identical_take_one() {
    local d
    d="$(make_conflict_repo "src/app.go" \
        $'package app\n\nconst X = 1\n' \
        $'package app\n\nconst X = 2\n' \
        $'package app\n\nconst X = 2\n')"
    # When both sides make the IDENTICAL change, git often auto-merges and there
    # is no conflict at all — which is itself a fine "trivial" outcome. Only
    # assert resolution behavior when a conflict actually materialized.
    if in_conflict "$d"; then
        if ( cd "$d" && attempt_trivial_conflict_resolution ) \
           && ! has_markers "$d" \
           && [[ "$(grep -c 'const X = 2' "$d/src/app.go")" == "1" ]]; then
            record_pass "git/identical-take-one (single copy, no markers)"
        else
            record_fail "git/identical-take-one" "content: $(tr '\n' '|' < "$d/src/app.go")"
        fi
    else
        # No conflict — git already collapsed the identical change. Trivial.
        record_pass "git/identical-take-one (git auto-merged identical change)"
    fi
    rm -rf "$d"
}

# Real semantic conflict in a SOURCE file (both sides change the same line to
# different non-empty values). The resolver MUST refuse (return 1) and leave
# markers intact so the caller aborts + routes.
test_git_real_conflict_refused() {
    local d
    d="$(make_conflict_repo "src/app.go" \
        $'package app\n\nconst Timeout = 10\n' \
        $'package app\n\nconst Timeout = 30\n' \
        $'package app\n\nconst Timeout = 60\n')"
    if ! in_conflict "$d"; then
        record_fail "git/real-conflict-refused" "rebase did not produce a conflict to test"
        rm -rf "$d"; return
    fi
    if ( cd "$d" && attempt_trivial_conflict_resolution ); then
        record_fail "git/real-conflict-refused" "resolver wrongly resolved a real semantic conflict"
    else
        # Must still be in conflict / markers intact (caller will `rebase --abort`).
        if has_markers "$d"; then
            record_pass "git/real-conflict-refused (refused; markers intact for abort)"
        else
            record_fail "git/real-conflict-refused" "refused but markers gone"
        fi
    fi
    rm -rf "$d"
}

# Structural conflict (delete/modify): theirs deletes a SOURCE file, ours
# modifies it. Must be refused (never auto-resolved).
test_git_delete_modify_refused() {
    local d; d="$(new_repo)"
    (
        cd "$d" || exit 1
        printf 'package app\nfunc Old() {}\n' > app.go
        git add -A && git commit -qm base
        git checkout -q -b feature
        printf 'package app\nfunc Old() { /* feature edit */ }\n' > app.go
        git add -A && git commit -qm "feature edits app.go"
        git checkout -q main
        git rm -q app.go && git commit -qm "main deletes app.go"
        git checkout -q feature
        git rebase main >/dev/null 2>&1 || true
    )
    if ! in_conflict "$d"; then
        record_fail "git/delete-modify-refused" "rebase did not produce a delete/modify conflict"
        rm -rf "$d"; return
    fi
    if ( cd "$d" && attempt_trivial_conflict_resolution ); then
        record_fail "git/delete-modify-refused" "resolver wrongly resolved a delete/modify conflict"
    else
        record_pass "git/delete-modify-refused (structural conflict routed)"
    fi
    rm -rf "$d"
}

# ---------------------------------------------------------------------------
# Part 1 — deterministic push fix: executor pushes use --force-with-lease.
# Part 2 — rebase force-push uses --force-with-lease.
# Static assertions on run-pr.sh source (and a real-git integration proof).
# ---------------------------------------------------------------------------

test_executor_push_uses_force_with_lease() {
    # Both `git push ... "HEAD:$head_ref"` sites inside run_fix_executor must
    # carry an EXPLICIT --force-with-lease=<ref>:<tip>. Two distinct bugs to
    # guard against: a plain `git push <remote> HEAD:<ref>` is the
    # non-fast-forward bug (PR #2245); a *bare* `--force-with-lease` (no
    # =ref:tip) is the "(stale info)" bug on fork pushes, since gh pr checkout
    # leaves no fork remote-tracking ref to lease against (bead gm-w5le).
    # Assert zero of either form and ≥2 explicit-lease HEAD pushes.
    local bare bare_lease lease
    # SC2016 intentional: these are literal-text searches for the strings
    # `$head_ref` / `--force-with-lease` as they appear in run-pr.sh's source.
    # shellcheck disable=SC2016
    bare="$(grep -nE 'git push[^|]*"HEAD:\$head_ref"' "$RUN_PR" | grep -v -- '--force-with-lease' || true)"
    # shellcheck disable=SC2016
    bare_lease="$(grep -nE 'git push --force-with-lease [^|]*"HEAD:\$head_ref"' "$RUN_PR" || true)"
    # shellcheck disable=SC2016
    lease="$(grep -cE 'git push --force-with-lease=[^ ]+ [^|]*"HEAD:\$head_ref"' "$RUN_PR" || true)"
    if [[ -n "$bare" ]]; then
        record_fail "push/executor-force-with-lease" "found bare HEAD push(es) (PR #2245 non-ff bug): $bare"
    elif [[ -n "$bare_lease" ]]; then
        record_fail "push/executor-force-with-lease" "bare --force-with-lease (no =ref:tip) at HEAD push reintroduces gm-w5le stale-info: $bare_lease"
    elif [[ "$lease" -lt 2 ]]; then
        record_fail "push/executor-force-with-lease" "expected ≥2 explicit --force-with-lease=<ref>:<tip> HEAD pushes, found $lease"
    else
        record_pass "push/executor-force-with-lease (both executor pushes use explicit --force-with-lease=ref:tip, gm-w5le)"
    fi
}

test_push_never_bare_force() {
    # We must NEVER use a bare `--force` push anywhere in run-pr.sh — only
    # --force-with-lease (preserves contributor work, refuses to clobber).
    local bad
    bad="$(grep -nE 'git push .*--force([^-]|$)' "$RUN_PR" | grep -v -- '--force-with-lease' || true)"
    if [[ -n "$bad" ]]; then
        record_fail "push/no-bare-force" "bare --force push found: $bad"
    else
        record_pass "push/no-bare-force (no bare --force anywhere)"
    fi
}

test_rebase_push_uses_force_with_lease() {
    # attempt_rebase_against_base's force-push must be --force-with-lease.
    # SC2016 intentional: literal-text search of run-pr.sh source.
    # shellcheck disable=SC2016
    if grep -qE 'git push --force-with-lease origin "\$branch"' "$RUN_PR"; then
        record_pass "push/rebase-force-with-lease"
    else
        record_fail "push/rebase-force-with-lease" "rebase push is not --force-with-lease"
    fi
}

# Integration proof: a rebased (history-rewritten) branch cannot be pushed with
# a plain push (non-fast-forward rejection) but CAN with --force-with-lease.
# This is the exact failure mode Part 1 fixes.
test_force_with_lease_lands_rebase_plain_rejected() {
    local remote work
    remote="$(mktemp -d "${TMPDIR:-/tmp}/gc-rebase-remote.XXXXXX")"
    work="$(mktemp -d "${TMPDIR:-/tmp}/gc-rebase-work.XXXXXX")"
    git -C "$remote" init -q --bare -b main

    git -C "$work" init -q -b main
    git -C "$work" config commit.gpgsign false
    (
        cd "$work" || exit 1
        git remote add origin "$remote"
        printf 'base\n' > f.txt; git add -A; git commit -qm base
        git push -q origin main
        # Diverge "base" branch from main on the remote-tracked branch.
        git checkout -q -b feature
        printf 'feature\n' >> f.txt; git add -A; git commit -qm feature
        git push -q origin feature
        # Simulate a rebase that rewrites history (new SHA for the same logical
        # change) — exactly what run_fix_executor's base-merge + model edits do.
        git reset -q --hard HEAD~1
        printf 'feature-rebased\n' >> f.txt; git add -A; git commit -qm "feature (rebased)"
    )

    # Plain push must be REJECTED (non-fast-forward).
    local plain_rc lease_rc
    git -C "$work" push origin feature >/dev/null 2>&1; plain_rc=$?
    # Force-with-lease must SUCCEED.
    git -C "$work" push --force-with-lease origin feature >/dev/null 2>&1; lease_rc=$?

    if [[ $plain_rc -ne 0 && $lease_rc -eq 0 ]]; then
        record_pass "push/integration: plain rejected, force-with-lease lands rebase"
    else
        record_fail "push/integration" "plain_rc=$plain_rc (want !=0), lease_rc=$lease_rc (want 0)"
    fi
    rm -rf "$remote" "$work"
}

# ---------------------------------------------------------------------------
# Real-conflict path: routing happens, no force-push, no PR comment.
# We verify attempt_rebase_against_base's contract on a real conflict by
# stubbing git's *network* verbs (clone/fetch/checkout/push) to operate on a
# local fixture repo, and stubbing gh/gc/bd so we can observe that:
#   - no `git push` is issued,
#   - a routing bead is filed (bd create called),
#   - no `gh pr comment` is issued.
# ---------------------------------------------------------------------------

test_rebase_real_conflict_routes_no_push_no_comment() {
    # Build a "remote" fixture whose feature branch really conflicts with main.
    local remote
    remote="$(mktemp -d "${TMPDIR:-/tmp}/gc-rb-remote.XXXXXX")"
    git -C "$remote" init -q -b main
    git -C "$remote" config commit.gpgsign false
    (
        cd "$remote" || exit 1
        printf 'package app\nconst Timeout = 10\n' > app.go
        git add -A && git commit -qm base
        git checkout -q -b feature
        printf 'package app\nconst Timeout = 30\n' > app.go
        git add -A && git commit -qm "feature: 30"
        git checkout -q main
        printf 'package app\nconst Timeout = 60\n' > app.go
        git add -A && git commit -qm "main: 60"
        git checkout -q feature
    )

    local sandbox; sandbox="$(mktemp -d "${TMPDIR:-/tmp}/gc-rb-sandbox.XXXXXX")"
    local bin="$sandbox/bin"; mkdir -p "$bin"
    local calls="$sandbox/calls.log"; : > "$calls"
    local run_dir="$sandbox/run"; mkdir -p "$run_dir"
    printf '{"baseRefName":"main"}\n' > "$run_dir/metadata.json"

    # Fake git: pass through to the real git for local ops, but rewrite the
    # network verbs (clone/fetch/push) to use the local fixture as origin and
    # log pushes. `gh pr checkout` is faked via the gh stub below.
    local real_git; real_git="$(command -v git)"
    cat > "$bin/git" <<EOF
#!/usr/bin/env bash
set -uo pipefail
REAL=$real_git
CALLS="$calls"
REMOTE="$remote"
# Find a -C <dir> arg if present (we don't use it here, the lib cd's instead).
case "\$1" in
  clone)
    # last arg is the destination dir; clone the local fixture instead of https.
    dest="\${@: -1}"
    "\$REAL" clone -q "\$REMOTE" "\$dest" >/dev/null 2>&1
    # Make origin point at the fixture so fetch works and 'feature' exists.
    "\$REAL" -C "\$dest" fetch -q origin '+refs/heads/*:refs/remotes/origin/*' >/dev/null 2>&1 || true
    exit 0 ;;
  push)
    echo "git push \$*" >> "\$CALLS"
    # Simulate "no maintainer perm / rejected": never actually push.
    exit 1 ;;
  *)
    "\$REAL" "\$@" ;;
esac
EOF
    chmod +x "$bin/git"

    # Fake gh: only `pr checkout` and `pr view --json baseRefName` are used here.
    cat > "$bin/gh" <<EOF
#!/usr/bin/env bash
set -uo pipefail
CALLS="$calls"
REAL_GIT=$real_git
echo "gh \$*" >> "\$CALLS"
if [[ "\$1" == "pr" && "\$2" == "checkout" ]]; then
    # We're invoked from inside the clone (cwd). Check out feature to match
    # gh pr checkout semantics.
    "\$REAL_GIT" checkout -q -B feature origin/feature >/dev/null 2>&1
    exit 0
fi
if [[ "\$1" == "pr" && "\$2" == "view" ]]; then
    # baseRefName query.
    printf 'main\n'; exit 0
fi
if [[ "\$1" == "pr" && "\$2" == "comment" ]]; then
    exit 0
fi
exit 0
EOF
    chmod +x "$bin/gh"

    # Fake gc + bd: record bead filing / sling.
    cat > "$bin/bd" <<EOF
#!/usr/bin/env bash
echo "bd \$*" >> "$calls"
# Emit a plausible created-id line so the parser finds one.
echo "Created issue: gm-testbd1 — routed"
exit 0
EOF
    chmod +x "$bin/bd"
    cat > "$bin/gc" <<EOF
#!/usr/bin/env bash
echo "gc \$*" >> "$calls"
exit 0
EOF
    chmod +x "$bin/gc"

    # Run attempt_rebase_against_base in a subshell with the stubbed PATH and the
    # required env. We source run-pr.sh's function bodies by extracting them is
    # overkill; instead source the lib (already loaded) and define the function
    # by sourcing run-pr.sh in a guarded mode is not available — so we re-source
    # just the two functions from run-pr.sh via a tiny shim.
    local out rc
    out="$(
        export PATH="$bin:$PATH"
        export REPO_FULL="test-owner/test-repo" PR_NUMBER=4242 RUN_DIR="$run_dir"
        export TMPDIR="$sandbox"
        # Pull attempt_rebase_against_base + file_rebase_routing_bead out of
        # run-pr.sh without executing the whole orchestrator: source the lib,
        # then eval the two function definitions sliced from run-pr.sh.
        # shellcheck source=../scripts/rebase-resolve-lib.sh
        . "$LIB"
        eval "$(awk '/^file_rebase_routing_bead\(\) \{/,/^\}/' "$RUN_PR")"
        eval "$(awk '/^attempt_rebase_against_base\(\) \{/,/^\}$/' "$RUN_PR")"
        # mpr_work_root lives in run-pr.sh's top level (not sliced here). The
        # rebase clone just needs a writable root; point it at the sandbox so the
        # throwaway clone stays inside the test's scratch dir (gm-jfqqz/R3).
        mpr_work_root() { printf '%s' "$sandbox"; }
        attempt_rebase_against_base
    )" 2>&1
    rc=$?

    local ok=1
    # Contract on a real conflict:
    #   (1) returns non-zero (caller falls through to hold path)
    if [[ $rc -eq 0 ]]; then ok=0; fi
    #   (2) NO successful push landed — our fake push logs but returns 1; the
    #       function must NOT have treated it as success. Equivalent assertion:
    #       a routing bead was filed (only happens on the real-conflict branch).
    if ! grep -q '^bd create' "$calls"; then ok=0; fi
    #   (3) No PR comment posted by the function.
    if grep -q '^gh pr comment' "$calls"; then ok=0; fi

    if [[ $ok -eq 1 ]]; then
        record_pass "rebase/real-conflict routes (bead filed, no comment, non-zero return)"
    else
        record_fail "rebase/real-conflict routes" "rc=$rc calls=[$(tr '\n' ';' < "$calls")] out=[$out]"
    fi

    rm -rf "$remote" "$sandbox"
}

# ---------------------------------------------------------------------------
# R1 (gm-prezv / gm-wisp-hkukbq): file_rebase_routing_bead must PARK the bead
# under the non-routed label `mpr-needs-rebase` and NOT auto-dispatch it — no
# `needs-investigation` label, no unconditional `gc sling gascity/investigator`.
# GC_MPR_REBASE_ROUTE_TO opts back into an explicit sling.
test_rebase_bead_parks_not_routed() {
    local bin; bin="$(mpr_test_tmpdir)"
    local calls="$bin/calls.log"; : > "$calls"
    cat > "$bin/bd" <<EOF
#!/usr/bin/env bash
echo "bd \$*" >> "$calls"
echo "Created issue: gm-park01 — parked"
exit 0
EOF
    cat > "$bin/gc" <<EOF
#!/usr/bin/env bash
echo "gc \$*" >> "$calls"
exit 0
EOF
    cat > "$bin/gh" <<EOF
#!/usr/bin/env bash
echo "gh \$*" >> "$calls"
printf 'main\n'
exit 0
EOF
    chmod +x "$bin/bd" "$bin/gc" "$bin/gh"
    local slice; slice="$(awk '/^file_rebase_routing_bead\(\) \{/,/^\}/' "$RUN_PR")"

    # Default: PARK (no sling), label mpr-needs-rebase, NOT needs-investigation.
    : > "$calls"
    ( export PATH="$bin:$PATH" REPO_FULL="test-owner/test-repo" PR_NUMBER=4242
      unset GC_MPR_REBASE_ROUTE_TO
      eval "$slice"
      file_rebase_routing_bead "real conflict" "" )
    local ok=1
    grep -q 'bd create.*--label=mpr-needs-rebase' "$calls" || ok=0
    grep -q 'needs-investigation' "$calls" && ok=0
    grep -q '^gc sling' "$calls" && ok=0
    [[ $ok -eq 1 ]] && record_pass "rebase bead: PARKED (mpr-needs-rebase, no needs-investigation, no sling)" \
        || record_fail "rebase bead parks" "calls=[$(tr '\n' ';' < "$calls")]"

    # Opt-in: GC_MPR_REBASE_ROUTE_TO -> explicit sling to that target.
    : > "$calls"
    ( export PATH="$bin:$PATH" REPO_FULL="test-owner/test-repo" PR_NUMBER=4242
      export GC_MPR_REBASE_ROUTE_TO="somerig/builder"
      eval "$slice"
      file_rebase_routing_bead "real conflict" "" )
    ok=1
    grep -q '^gc sling somerig/builder gm-park01' "$calls" || ok=0
    grep -q 'bd create.*--label=mpr-needs-rebase' "$calls" || ok=0
    [[ $ok -eq 1 ]] && record_pass "rebase bead: GC_MPR_REBASE_ROUTE_TO opts back into a sling" \
        || record_fail "rebase bead route opt-in" "calls=[$(tr '\n' ';' < "$calls")]"

    rm -rf "$bin"
}

# ---------------------------------------------------------------------------
run_all() {
    test_additive_path_classification

    test_resolve_identical_takes_one
    test_resolve_one_side_empty_takes_nonempty
    test_resolve_both_add_refused_when_not_allowed
    test_resolve_both_add_kept_when_allowed
    test_resolve_both_add_go_invalid_union_refused
    test_resolve_both_add_go_nested_func_refused
    test_resolve_both_add_sh_invalid_union_refused
    test_resolve_both_add_py_invalid_union_refused
    test_resolve_both_add_toml_invalid_union_refused
    test_resolve_both_add_json_invalid_union_refused
    test_resolve_malformed_markers_refused

    test_git_disjoint_keepboth_source
    test_git_one_side_empty_resolves
    test_git_both_add_tests_keepboth
    test_git_identical_take_one
    test_git_real_conflict_refused
    test_git_delete_modify_refused

    test_executor_push_uses_force_with_lease
    test_push_never_bare_force
    test_rebase_push_uses_force_with_lease
    test_force_with_lease_lands_rebase_plain_rejected

    test_rebase_real_conflict_routes_no_push_no_comment
    test_rebase_bead_parks_not_routed
}

run_all
echo
echo "rebase-resolve tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
