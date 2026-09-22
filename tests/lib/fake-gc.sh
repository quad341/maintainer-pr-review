#!/usr/bin/env bash
#
# fake-gc.sh — minimal `gc` shim for tests. Logs every invocation
# (one line per call) and emits canned output. Mutations succeed
# silently; the test grep-asserts the log.
#
# Recognized env vars:
#   FAKE_GC_LOG          path to append invocations (one line per call)
#   FAKE_GC_BEAD_ID      id to emit in `gc bd create` output (default: gm-fake01)
#   FAKE_GC_CREATE_FAIL  if "1", `gc bd create` exits 1 (simulate failure)
#   FAKE_GC_LIST_JSON    JSON array body for `gc bd --rig <rig> list ... --json`
#                        (default: empty stdout, i.e. "" — NOT "[]". A caller
#                        that treats empty-string as "no results" (gm-qq561t's
#                        mpr_sa_existing_fix_bead fail-open dedup check) sees
#                        the same "nothing found" outcome either way; a test
#                        that needs to exercise a dedup HIT sets this to a real
#                        [{"id":"...","title":"..."}] array.

set -u

ARGS=("$@")
if [[ -n "${FAKE_GC_LOG:-}" ]]; then
    printf 'gc %s\n' "${ARGS[*]}" >> "$FAKE_GC_LOG"
fi

if [[ "${1:-}" == "bd" ]]; then
    # gc bd --rig <rig> <subcommand> ...
    shift  # consume 'bd'
    # Skip --rig <name> if present.
    if [[ "${1:-}" == "--rig" ]]; then
        shift 2 2>/dev/null || true
    fi
    sub="${1:-}"
    case "$sub" in
        create)
            if [[ "${FAKE_GC_CREATE_FAIL:-0}" == "1" ]]; then
                echo "fake-gc: create failed (FAKE_GC_CREATE_FAIL=1)" >&2
                exit 1
            fi
            printf 'Created issue: %s — fake test bead\n' \
                "${FAKE_GC_BEAD_ID:-gm-fake01}"
            exit 0
            ;;
        list)
            if [[ -n "${FAKE_GC_LIST_JSON:-}" ]]; then
                printf '%s\n' "${FAKE_GC_LIST_JSON}"
            fi
            exit 0
            ;;
        update|close|show)
            exit 0
            ;;
    esac
fi

if [[ "${1:-}" == "sling" ]]; then
    echo "Slung ${3:-?} → ${2:-?}"
    exit 0
fi

# Default: unknown subcommand — succeed silently.
exit 0
