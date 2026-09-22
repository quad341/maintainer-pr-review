#!/usr/bin/env bash
# test-arch-bless-durable.sh (gm-vhy1v)
#
# The bug: clearing an arch hold was expressed ONLY as deleting arch-hold.json,
# so the next pipeline run re-derived the same verdict from the same diff and
# re-armed the gate. On a fix-merge verdict that is a closed loop — clear-hold
# cannot merge a fix-merge, the fixups need a run-pr pass, and that pass re-holds.
# gascity#4682 went round it twice with an operator blessing on record.
#
# These tests pin BOTH halves of the fix. The second matters as much as the first:
# a blessing that never expired would silently disarm the critical-path gate for
# that PR forever, which is worse than the loop it fixes.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../scripts/hold-notice-lib.sh
. "$PACK_DIR/scripts/hold-notice-lib.sh"
source "$SCRIPT_DIR/lib/tmp.sh"

TMP="$(mpr_test_tmpdir)"

pass=0; fail=0
ok()   { echo "ok   - $1"; pass=$((pass+1)); }
bad()  { echo "FAIL - $1"; fail=$((fail+1)); }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

HEAD_A="4f3022c6c85b1a4624968ed82c4f2ac3d33f150b"
HEAD_B="deadbeef00000000000000000000000000000000"

BLESS="$(mpr_arch_bless_path "$TMP" acme widget 4682)"

# --- path shape --------------------------------------------------------------
case "$BLESS" in
  */acme-widget/pr-4682/arch-bless.json) ok "bless path is co-located with the other per-PR markers" ;;
  *) bad "bless path unexpected: $BLESS" ;;
esac

# --- absent record is not a blessing -----------------------------------------
if mpr_arch_bless_active "$BLESS" "$HEAD_A"; then
  bad "absent record must NOT count as blessed"
else
  ok "absent record is not a blessing"
fi

# --- refuse an unscoped blessing ---------------------------------------------
# A blessing with no head could never expire, so it must be refused outright
# rather than written and silently treated as permanent.
if mpr_arch_bless_set "$BLESS" "" mayor scope-gate "x" 2>/dev/null; then
  bad "empty head_sha must be REFUSED (an unscoped blessing never expires)"
else
  ok "refuses to record a blessing with no head_sha"
fi

# --- record and honour at the same head --------------------------------------
if mpr_arch_bless_set "$BLESS" "$HEAD_A" mayor scope-gate "critical-path scrutiny [M4]"; then
  ok "records a blessing"
else
  bad "failed to record a blessing"
fi

check "records the blessed head" "$(jq -r '.head_sha' "$BLESS")" "$HEAD_A"
check "records who blessed it"   "$(jq -r '.by' "$BLESS")"        "mayor"
check "records what was cleared" "$(jq -r '.via' "$BLESS")"       "scope-gate"
check "blessed flag is true"     "$(jq -r '.blessed' "$BLESS")"   "true"

if mpr_arch_bless_active "$BLESS" "$HEAD_A"; then
  ok "blessing is ACTIVE at the head it was recorded against"
else
  bad "blessing should be active at its own head"
fi

# --- THE EXPIRY PROPERTY -----------------------------------------------------
# New head == new code. If this ever regresses, one bless permanently disarms the
# critical-path gate for that PR and no reviewer will notice.
if mpr_arch_bless_active "$BLESS" "$HEAD_B"; then
  bad "blessing MUST NOT survive a head change (gate would be permanently disarmed)"
else
  ok "blessing EXPIRES when the head moves — new code faces the gate again"
fi

# --- empty live head is never blessed ----------------------------------------
if mpr_arch_bless_active "$BLESS" ""; then
  bad "an empty live head must not match a blessing"
else
  ok "empty live head is not treated as blessed"
fi

# --- re-blessing a moved head re-scopes, does not accumulate ------------------
mpr_arch_bless_set "$BLESS" "$HEAD_B" operator standing-marker "re-blessed" >/dev/null
if mpr_arch_bless_active "$BLESS" "$HEAD_B" && ! mpr_arch_bless_active "$BLESS" "$HEAD_A"; then
  ok "re-blessing moves the scope to the new head and drops the old one"
else
  bad "re-blessing should scope to the new head only"
fi

echo "----"
echo "PASS=$pass FAIL=$fail"
[[ "$fail" -eq 0 ]]
