#!/usr/bin/env bash
#
# test-bd-path-lib.sh — gm-fx5quf: mpr_ensure_bd_on_path must put bd's
# directory on PATH for every CHILD process that follows it, whether bd was
# already reachable via the ambient PATH or only at this fleet's known
# install location under an account home that getent resolves.
#
# Deliberately asserts via child-process PATH inheritance, not just by
# inspecting $PATH in the calling shell — the real bug (gm-fx5quf) is that a
# *subprocess* (git's pre-push hook) couldn't see bd, not that the calling
# shell couldn't. A test that only checked $PATH in-process could pass while
# the actual failure mode stayed broken.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
source "$TEST_DIR/lib/tmp.sh"
. "$PACK_DIR/scripts/bd-path-lib.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# make_fake_bd DIR — drop an executable `bd` at DIR/bd.
make_fake_bd() {
    local dir="$1"
    mkdir -p "$dir"
    printf '#!/usr/bin/env bash\necho fake-bd\n' > "$dir/bd"
    chmod +x "$dir/bd"
}

# make_getent_shim DIR HOME_VALUE — an executable `getent` at DIR/getent that
# answers `getent passwd <anything>` with a passwd(5)-shaped line whose home
# field is HOME_VALUE, regardless of the argument given. Makes
# _mpr_bd_dir_candidates' "real account home" lookup deterministic in tests,
# independent of whatever account actually runs this suite.
make_getent_shim() {
    local dir="$1" home_value="$2"
    mkdir -p "$dir"
    cat > "$dir/getent" <<EOF
#!/usr/bin/env bash
echo "testuser:x:1000:1000:Test User:${home_value}:/bin/bash"
EOF
    chmod +x "$dir/getent"
}

echo "bd already on PATH:"
FAKE1="$(mpr_test_tmpdir fakebin)"
make_fake_bd "$FAKE1"
result="$(
    export PATH="$FAKE1:/usr/bin:/bin"
    before="$PATH"
    mpr_ensure_bd_on_path
    if [[ "$PATH" == "$before" ]]; then
        echo PASS
    else
        echo "FAIL:PATH mutated from '$before' to '$PATH'"
    fi
)"
case "$result" in
    PASS) record_pass "no mutation when bd's dir is already on PATH" ;;
    *) record_fail "no mutation when bd's dir is already on PATH" "${result#FAIL:}" ;;
esac

echo "bd missing from PATH, present under \$HOME/.local/bin (fleet convention):"
FIXTURE_HOME="$(mpr_test_tmpdir home)"
make_fake_bd "$FIXTURE_HOME/.local/bin"
GETENT_MISS="$(mpr_test_tmpdir getent-miss)"
make_getent_shim "$GETENT_MISS" "/nonexistent-test-home-$$"
result="$(
    export HOME="$FIXTURE_HOME"
    export PATH="$GETENT_MISS:/usr/bin:/bin"
    mpr_ensure_bd_on_path
    # The load-bearing assertion: a CHILD process, not just this shell, must
    # now resolve bd — that's what the pre-push hook subprocess needs.
    child_resolved="$(bash -c 'command -v bd' 2>/dev/null)"
    if [[ "$child_resolved" == "$FIXTURE_HOME/.local/bin/bd" ]]; then
        echo PASS
    else
        echo "FAIL:child resolved '$child_resolved', PATH ended up '$PATH'"
    fi
)"
case "$result" in
    PASS) record_pass "\$HOME/.local/bin/bd fallback: child process resolves bd" ;;
    *) record_fail "\$HOME/.local/bin/bd fallback: child process resolves bd" "${result#FAIL:}" ;;
esac

echo "bd missing from \$HOME, present only under the getent-resolved account home:"
# Reproduces the real gm-fx5quf shape: agent sessions run with HOME
# overridden to a per-agent subdirectory, while bd is installed once under
# the base account (see reference_home_override in project memory).
AGENT_HOME="$(mpr_test_tmpdir agent-home)"
mkdir -p "$AGENT_HOME"
REAL_ACCOUNT_HOME="$(mpr_test_tmpdir real-account-home)"
make_fake_bd "$REAL_ACCOUNT_HOME/.local/bin"
GETENT_HIT="$(mpr_test_tmpdir getent-hit)"
make_getent_shim "$GETENT_HIT" "$REAL_ACCOUNT_HOME"
result="$(
    export HOME="$AGENT_HOME"
    export PATH="$GETENT_HIT:/usr/bin:/bin"
    mpr_ensure_bd_on_path
    child_resolved="$(bash -c 'command -v bd' 2>/dev/null)"
    if [[ "$child_resolved" == "$REAL_ACCOUNT_HOME/.local/bin/bd" ]]; then
        echo PASS
    else
        echo "FAIL:child resolved '$child_resolved', PATH ended up '$PATH'"
    fi
)"
case "$result" in
    PASS) record_pass "getent-resolved account home fallback: child process resolves bd" ;;
    *) record_fail "getent-resolved account home fallback: child process resolves bd" "${result#FAIL:}" ;;
esac

echo "bd nowhere — neither PATH, \$HOME, nor the account home:"
EMPTY_HOME="$(mpr_test_tmpdir empty-home)"
mkdir -p "$EMPTY_HOME"
GETENT_EMPTY="$(mpr_test_tmpdir getent-empty)"
make_getent_shim "$GETENT_EMPTY" "$EMPTY_HOME"
result="$(
    export HOME="$EMPTY_HOME"
    export PATH="$GETENT_EMPTY:/usr/bin:/bin"
    before="$PATH"
    mpr_ensure_bd_on_path
    rc=$?
    if [[ "$PATH" == "$before" && "$rc" -eq 0 ]]; then
        echo PASS
    else
        echo "FAIL:rc=$rc before='$before' after='$PATH'"
    fi
)"
case "$result" in
    PASS) record_pass "bd unfindable: silent no-op, PATH unchanged, exits 0" ;;
    *) record_fail "bd unfindable: silent no-op, PATH unchanged, exits 0" "${result#FAIL:}" ;;
esac

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
