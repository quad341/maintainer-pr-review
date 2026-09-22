#!/usr/bin/env bash
# pre-pr-check.sh — DEPRECATED SHIM.
#
# The outbound PR pre-flight check moved to the `beads-contributor` pack
# (gm-gul6d2). maintainer-pr-review is about PRs coming AT us (us-as-maintainer);
# outbound contributor quality is the inverse concern and now lives alongside the
# other beads-contributor guardrails.
#
# This shim forwards to the new location so `gc maintainer-pr-review pre-pr-check`
# keeps working for any existing caller. Update callers to:
#
#     gc beads-contributor pre-pr-check
#
# Removal: drop this shim (and its [[commands]] entry in pack.toml) once no caller
# uses the old path.

printf '\033[1;33m[deprecated]\033[0m pre-pr-check moved to the beads-contributor pack. Use:\n' >&2
printf '    gc beads-contributor pre-pr-check %s\n\n' "$*" >&2

new="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../beads-contributor/commands" 2>/dev/null && pwd)/pre-pr-check.sh"
if [ -f "$new" ]; then
  exec bash "$new" "$@"
fi
echo "[error] could not locate the moved script (expected $new) — run: gc beads-contributor pre-pr-check" >&2
exit 2
