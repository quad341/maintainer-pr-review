#!/usr/bin/env bash
#
# Run all maintainer-pr-review tests. Returns nonzero if any test file fails.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Isolate ALL test runs from the LIVE pack state tree (gm-vrjoxd). review-pr /
# run-pr / stack-publish / stack-review default ARTIFACT_ROOT to
# .gc/maintainer-pr-review relative to CWD; a test that invokes one with a
# sentinel PR (e.g. --pr 9999) from the repo root would otherwise leak a
# pr-9999 run-dir into the live state tree (which is what made #9999 look like
# it "entered the queue"). Export a throwaway root so no test can pollute live
# state. Tests that manage their own ARTIFACT_ROOT override this locally.
#
# Sourcing this also unconditionally exports GC_CITY_ROOT to a fresh temp dir
# (gm-knv7ig) — order-review-queue.py's scheduler state lives under that root,
# not ARTIFACT_ROOT, and an ambient GC_CITY_ROOT pointed at a live city is
# exactly what let one test run zero 146 production PR entries. See lib/tmp.sh.
source "$TEST_DIR/lib/tmp.sh"

# Safety net for roots orphaned by a hard kill (SIGKILL, host reboot), where no
# EXIT trap can ever run. Age-gated at 2h so a concurrently running suite — or a
# session deliberately holding one via MPR_TEST_KEEP_TMP=1 — is never swept out
# from under itself. Only our own mpr-test.* roots are touched, never /tmp at large.
find "${TMPDIR:-/tmp}" -maxdepth 1 -type d -name 'mpr-test.*' -mmin +120 \
     -exec rm -rf {} + 2>/dev/null || true

# Isolate ALL test runs from the LIVE pack state tree (gm-vrjoxd). Child test
# files inherit MPR_TEST_TMPROOT, so the whole suite shares one root and one
# cleanup; only this shell (its owner) removes it.
ARTIFACT_ROOT_TMP="$(mpr_test_tmpdir artifacts)"
export ARTIFACT_ROOT="$ARTIFACT_ROOT_TMP/mpr-test-artifacts"
mkdir -p "$ARTIFACT_ROOT"

failed=0
for t in "$TEST_DIR"/test-*.sh; do
    [[ -f "$t" ]] || continue
    echo "=== $(basename "$t") ==="
    if ! bash "$t"; then
        failed=$((failed + 1))
    fi
    echo
done

if (( failed > 0 )); then
    echo "FAILED: $failed test file(s)"
    exit 1
fi
echo "All test files passed."
