#!/usr/bin/env bash
#
# test-hold-notice-dedup.sh — tests for the single standing human-hold notice
# (bead gm-i3ou0).
#
#   A. UNIT     — the pure lib (scripts/hold-notice-lib.sh): path, the
#                 should-emit decision, and the marker accounting. Fixture-driven
#                 in a tmpdir; no network, no model calls, no clock dependence.
#   B. CONTRACT — the wiring in commands/run-pr.sh (grep-based): the lib is
#                 sourced; escalate_to_human_hold gates the NOTIFICATION on the
#                 dedup AFTER writing the queue-terminal artifacts and BEFORE the
#                 mail/bead; mpr_escalate_to_mayor suppresses the rich mail too;
#                 the GC_MPR_HOLD_NOTICE_DEDUP knob is honored. Fails if a
#                 refactor unwires any of it.
#   C. UNIT+CONTRACT — the CONTRIBUTOR-comment marker (bead gm-nms1uh): a
#                 second, independent per-head dedup for handle_skip_too_large's
#                 `gh pr comment` call, which previously had none at all (every
#                 re-run on an unchanged head reposted the split-ask comment).
#                 Proves the contributor marker is a separate file from the
#                 mayor-mail hold-notice.json and that writing one never
#                 perturbs the other's dedup state, plus grep-based wiring
#                 checks mirroring section B's style.
#
# Exits 0 only if every assertion passes.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
HN_LIB="$PACK_DIR/scripts/hold-notice-lib.sh"
ESC_LIB="$PACK_DIR/scripts/escalation-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"

for f in "$HN_LIB" "$ESC_LIB" "$RUN_PR"; do
    [[ -f "$f" ]] || { echo "FATAL: missing $f" >&2; exit 2; }
done

# shellcheck source=../scripts/hold-notice-lib.sh
. "$HN_LIB"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-holdnotice-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
record_pass() { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
record_fail() { fail=$((fail + 1)); printf 'FAIL: %s — %s\n' "$1" "${2:-}"; }
assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected [$2] got [$3]"; fi
}
# assert_emit NAME MARKER SIGNATURE HEAD EXPECTED(emit|suppress)
assert_emit() {
    local got
    if mpr_hold_notice_should_emit "$2" "$3" "$4"; then got="emit"; else got="suppress"; fi
    assert_eq "$1" "$5" "$got"
}
field() { jq -r "$2" "$1" 2>/dev/null; }

# ---------------------------------------------------------------------------
# A. UNIT — mpr_hold_notice_path
# ---------------------------------------------------------------------------
ROOT="$TMP/artifacts"
P="$(mpr_hold_notice_path "$ROOT" "OakfernStudios" "OFClient" 1825)"
assert_eq "path_suffix" "OakfernStudios-OFClient/pr-1825/hold-notice.json" "${P#*artifacts/}"
[[ -d "$(dirname "$P")" ]] && record_pass "path_creates_parent_dir" || record_fail "path_creates_parent_dir" "parent dir not created"

# ---------------------------------------------------------------------------
# A. UNIT — should_emit / write happy path
# ---------------------------------------------------------------------------
M="$TMP/artifacts/OakfernStudios-OFClient/pr-1825/hold-notice.json"

# No marker yet -> emit.
assert_emit "no_marker_emits" "$M" "ambiguous-needs-discussion" "aaa111" "emit"

# First emit: record it.
mpr_hold_notice_write "$M" "ambiguous-needs-discussion" "aaa111" \
    "ambiguous-needs-discussion: bundles unrelated refactor + feature" "ambiguous-needs-discussion" 1
[[ -f "$M" ]] && record_pass "write_creates_marker" || record_fail "write_creates_marker" "no marker written"
assert_eq "marker_signature"     "ambiguous-needs-discussion" "$(field "$M" .signature)"
assert_eq "marker_head"          "aaa111"                     "$(field "$M" .head_sha)"
assert_eq "marker_reason_code"   "ambiguous-needs-discussion" "$(field "$M" .reason_code)"
assert_eq "marker_reason_text"   "ambiguous-needs-discussion: bundles unrelated refactor + feature" "$(field "$M" .reason)"
assert_eq "marker_notify_count1" "1" "$(field "$M" .notify_count)"
assert_eq "marker_seen_count1"   "1" "$(field "$M" .seen_count)"
[[ -n "$(field "$M" .first_flagged_ts)" ]] && record_pass "marker_first_ts_set" || record_fail "marker_first_ts_set" "empty first_flagged_ts"

# Same (signature, head) -> suppress.
assert_emit "same_state_suppresses" "$M" "ambiguous-needs-discussion" "aaa111" "suppress"
# New head -> emit (a new state worth one notice).
assert_emit "new_head_emits"        "$M" "ambiguous-needs-discussion" "bbb222" "emit"
# New signature -> emit.
assert_emit "new_signature_emits"   "$M" "defer-human"                "aaa111" "emit"
# Empty head can't be deduped -> emit even though a marker exists.
assert_emit "empty_head_emits"      "$M" "ambiguous-needs-discussion" ""       "emit"

# ---------------------------------------------------------------------------
# A. UNIT — counter accounting (clock-independent: seed an OLD first_flagged_ts)
# ---------------------------------------------------------------------------
M2="$TMP/m2.json"
cat > "$M2" <<'JSON'
{"signature":"ambiguous-needs-discussion","reason":"r","reason_code":"ambiguous-needs-discussion","head_sha":"aaa111","first_flagged_ts":"2020-01-01T00:00:00Z","last_notified_ts":"2020-01-01T00:00:00Z","last_seen_ts":"2020-01-01T00:00:00Z","notify_count":1,"seen_count":1}
JSON
# A suppressed re-check (emitted=0): bump seen only, keep notify_count + first_ts.
mpr_hold_notice_write "$M2" "ambiguous-needs-discussion" "aaa111" "r" "ambiguous-needs-discussion" 0
assert_eq "suppress_keeps_notify" "1" "$(field "$M2" .notify_count)"
assert_eq "suppress_bumps_seen"   "2" "$(field "$M2" .seen_count)"
assert_eq "suppress_keeps_first"  "2020-01-01T00:00:00Z" "$(field "$M2" .first_flagged_ts)"
# A forced re-emit on the SAME state (emitted=1, e.g. dedup knob off): bump both.
mpr_hold_notice_write "$M2" "ambiguous-needs-discussion" "aaa111" "r" "ambiguous-needs-discussion" 1
assert_eq "reemit_bumps_notify" "2" "$(field "$M2" .notify_count)"
assert_eq "reemit_bumps_seen"   "3" "$(field "$M2" .seen_count)"
assert_eq "reemit_keeps_first"  "2020-01-01T00:00:00Z" "$(field "$M2" .first_flagged_ts)"
# A CHANGED state resets the counters to a fresh marker.
mpr_hold_notice_write "$M2" "defer-human" "aaa111" "defer-human: alice CR" "defer-human" 1
assert_eq "changed_resets_notify" "1" "$(field "$M2" .notify_count)"
assert_eq "changed_resets_seen"   "1" "$(field "$M2" .seen_count)"
assert_eq "changed_new_signature" "defer-human" "$(field "$M2" .signature)"
[[ "$(field "$M2" .first_flagged_ts)" != "2020-01-01T00:00:00Z" ]] && record_pass "changed_resets_first" || record_fail "changed_resets_first" "first_flagged_ts not reset"

# ---------------------------------------------------------------------------
# A. UNIT — fail-OPEN on bad markers, and a deterministic mechanical reason
# ---------------------------------------------------------------------------
BAD="$TMP/corrupt.json"
printf '%s' 'this is { not ] json' > "$BAD"
assert_emit "corrupt_marker_emits" "$BAD" "ambiguous-needs-discussion" "aaa111" "emit"
EMPTYJSON="$TMP/empty.json"
printf '%s' '{}' > "$EMPTYJSON"
assert_emit "valid_json_missing_fields_emits" "$EMPTYJSON" "ambiguous-needs-discussion" "aaa111" "emit"

# A mechanical (text-keyed) hold signature round-trips and dedups exactly.
MECH="$TMP/mech.json"
MECH_SIG="CodeQL veto: len() on in-memory map flagged. Synthesis category preserved; held."
mpr_hold_notice_write "$MECH" "$MECH_SIG" "ccc333" "$MECH_SIG" "" 1
assert_emit "mech_same_suppresses"   "$MECH" "$MECH_SIG"            "ccc333" "suppress"
assert_emit "mech_diff_text_emits"   "$MECH" "Docs-render veto: x"  "ccc333" "emit"

# ---------------------------------------------------------------------------
# C. UNIT — mpr_hold_notice_contributor_path: separate file, same directory
# ---------------------------------------------------------------------------
CP="$(mpr_hold_notice_contributor_path "$ROOT" "OakfernStudios" "OFClient" 1825)"
assert_eq "contributor_path_suffix" "OakfernStudios-OFClient/pr-1825/hold-notice-contributor.json" "${CP#*artifacts/}"
[[ -d "$(dirname "$CP")" ]] && record_pass "contributor_path_creates_parent_dir" || record_fail "contributor_path_creates_parent_dir" "parent dir not created"
assert_eq "contributor_path_differs_from_mayor_path" "1" "$([[ "$CP" != "$P" ]] && echo 1 || echo 0)"
[[ "$(dirname "$CP")" == "$(dirname "$P")" ]] && record_pass "contributor_path_same_dir_as_mayor" || record_fail "contributor_path_same_dir_as_mayor" "dir=$(dirname "$CP") vs $(dirname "$P")"

# ---------------------------------------------------------------------------
# C. UNIT — independence: writing the contributor marker must never perturb
# the mayor marker's dedup state, and vice versa, even on the SAME head.
# (This is the exact failure mode a shared file with two signatures would
# have — see the A. UNIT "new_signature_emits" case above: a changed
# signature resets a shared marker's state. Reusing the mayor's hold_marker
# for the contributor audience would flip mayor-mail dedup to "emit" on
# every skip-too-large re-run, reintroducing gm-djqght's spam bug.)
# ---------------------------------------------------------------------------
IROOT="$TMP/independence"
MAYOR_M="$(mpr_hold_notice_path "$IROOT" "acme" "widgets" 42)"
CONTRIB_M="$(mpr_hold_notice_contributor_path "$IROOT" "acme" "widgets" 42)"

# Both start empty -> both emit.
assert_emit "indep_mayor_first_emits"      "$MAYOR_M"   "skip-too-large"              "sha1" "emit"
assert_emit "indep_contributor_first_emits" "$CONTRIB_M" "skip-too-large-contributor"  "sha1" "emit"

# Mayor notifies and records; contributor posts and records — same head.
mpr_hold_notice_write "$MAYOR_M"   "skip-too-large"             "sha1" "too large" "" 1
mpr_hold_notice_write "$CONTRIB_M" "skip-too-large-contributor" "sha1" "too large" "" 1

# Unchanged head, second run of handle_skip_too_large: BOTH must now suppress.
assert_emit "indep_mayor_suppresses_after_write"      "$MAYOR_M"   "skip-too-large"             "sha1" "suppress"
assert_emit "indep_contributor_suppresses_after_write" "$CONTRIB_M" "skip-too-large-contributor" "sha1" "suppress"

# The two files are genuinely independent on disk.
assert_eq "indep_files_distinct" "1" "$([[ "$MAYOR_M" != "$CONTRIB_M" ]] && echo 1 || echo 0)"
assert_eq "indep_mayor_sig_untouched"      "skip-too-large"             "$(field "$MAYOR_M" .signature)"
assert_eq "indep_contributor_sig_untouched" "skip-too-large-contributor" "$(field "$CONTRIB_M" .signature)"

# ---------------------------------------------------------------------------
# B. CONTRACT — run-pr.sh wiring (grep-based; fails if a refactor unwires it)
# ---------------------------------------------------------------------------
ln() { grep -n -- "$1" "$RUN_PR" | head -n1 | cut -d: -f1; }

case_lib_sourced() {
    if grep -q 'scripts/hold-notice-lib.sh' "$RUN_PR"; then record_pass "run_pr_sources_lib"; else record_fail "run_pr_sources_lib" "hold-notice-lib.sh not sourced"; fi
}
case_gate_present() {
    local missing=()
    grep -q 'mpr_hold_notice_should_emit' "$RUN_PR" || missing+=("should_emit call")
    grep -q 'mpr_hold_notice_write' "$RUN_PR"       || missing+=("write call")
    grep -q 'GC_MPR_HOLD_NOTICE_DEDUP' "$RUN_PR"    || missing+=("dedup knob")
    grep -q 'MPR_HOLD_NOTICE_EMIT' "$RUN_PR"        || missing+=("emit flag")
    if ((${#missing[@]})); then record_fail "run_pr_gate_present" "${missing[*]}"; else record_pass "run_pr_gate_present"; fi
}
case_artifacts_before_gate() {
    # The queue-terminal publish-result.json must be written BEFORE the
    # notification dedup gate — the dedup must never skip the artifact the queue
    # relies on, only the mail/bead.
    local ln_artifact ln_gate
    ln_artifact="$(ln '> "$RUN_DIR/publish-result.json"')"
    ln_gate="$(ln 'mpr_hold_notice_should_emit')"
    if [[ -n "$ln_artifact" && -n "$ln_gate" && "$ln_artifact" -lt "$ln_gate" ]]; then
        record_pass "artifacts_before_gate"
    else
        record_fail "artifacts_before_gate" "publish-result=$ln_artifact gate=$ln_gate"
    fi
}
case_gate_before_notify() {
    # The dedup decision must precede BOTH the terse mayor mail and the tracking
    # bead, so a suppressed state emits neither.
    local ln_gate ln_mail ln_bead
    ln_gate="$(ln 'mpr_hold_notice_should_emit')"
    ln_mail="$(ln 'mail_subject="\[mpr\] human-hold')"
    ln_bead="$(ln '--label=needs-human-review')"
    local ok=1
    [[ -n "$ln_gate" && -n "$ln_mail" && "$ln_gate" -lt "$ln_mail" ]] || ok=0
    [[ -n "$ln_gate" && -n "$ln_bead" && "$ln_gate" -lt "$ln_bead" ]] || ok=0
    if [[ "$ok" == "1" ]]; then record_pass "gate_before_notify"; else record_fail "gate_before_notify" "gate=$ln_gate mail=$ln_mail bead=$ln_bead"; fi
}
case_rich_mail_gated() {
    # mpr_escalate_to_mayor must suppress the rich follow-up mail when the
    # standing-notice dedup suppressed the terse one (read MPR_HOLD_NOTICE_EMIT
    # AFTER calling escalate_to_human_hold).
    local ln_hold ln_check ln_send
    ln_hold="$(ln 'escalate_to_human_hold "$reason_code: $reason_text"')"
    ln_check="$(grep -n 'MPR_HOLD_NOTICE_EMIT:-true.*!= "true"' "$RUN_PR" | head -n1 | cut -d: -f1)"
    ln_send="$(ln 'gc mail send mayor "$rich_subject"')"
    if [[ -n "$ln_hold" && -n "$ln_check" && -n "$ln_send" && "$ln_hold" -lt "$ln_check" && "$ln_check" -lt "$ln_send" ]]; then
        record_pass "rich_mail_gated"
    else
        record_fail "rich_mail_gated" "hold=$ln_hold check=$ln_check send=$ln_send"
    fi
}
case_contributor_marker_wired() {
    local missing=()
    grep -q 'mpr_hold_notice_contributor_path' "$RUN_PR" || missing+=("contributor path call")
    grep -q '"skip-too-large-contributor"' "$RUN_PR"     || missing+=("contributor signature")
    if ((${#missing[@]})); then record_fail "run_pr_contributor_marker_wired" "${missing[*]}"; else record_pass "run_pr_contributor_marker_wired"; fi
}
case_contributor_gate_before_post() {
    # The per-head dedup decision for the CONTRIBUTOR comment must precede the
    # gh pr comment call itself, so a suppressed state never reposts.
    local ln_gate ln_post
    ln_gate="$(ln '"skip-too-large-contributor"')"
    ln_post="$(ln '--body-file "\$RUN_DIR/too-large-contributor-comment.md"')"
    if [[ -n "$ln_gate" && -n "$ln_post" && "$ln_gate" -lt "$ln_post" ]]; then
        record_pass "contributor_gate_before_post"
    else
        record_fail "contributor_gate_before_post" "gate=$ln_gate post=$ln_post"
    fi
}
case_contributor_marker_distinct_from_mayor() {
    # The contributor block must key off its OWN marker variable
    # (contributor_hold_marker), never reuse the mayor's hold_marker — sharing
    # a marker file between the two audiences is exactly the regression this
    # bead (gm-nms1uh) exists to prevent (see the C. UNIT independence test
    # above for why: a changed signature resets a shared marker's state).
    # Scoped to handle_skip_too_large itself (not grep'd file-wide): the
    # unrelated escalate_to_human_hold function has its own same-named local
    # $hold_marker, which would otherwise double-count and false-fail this.
    local body mayor_calls contributor_calls
    body="$(sed -n '/^handle_skip_too_large() {/,/^}/p' "$RUN_PR")"
    mayor_calls="$(grep -c 'mpr_hold_notice_should_emit "\$hold_marker"' <<<"$body")"
    contributor_calls="$(grep -c 'mpr_hold_notice_should_emit "\$contributor_hold_marker"' <<<"$body")"
    if [[ -n "$body" && "$mayor_calls" == "1" && "$contributor_calls" == "1" ]]; then
        record_pass "contributor_marker_distinct_from_mayor"
    else
        record_fail "contributor_marker_distinct_from_mayor" "mayor_calls=$mayor_calls contributor_calls=$contributor_calls (want 1 and 1)"
    fi
}
case_lib_sourced
case_gate_present
case_artifacts_before_gate
case_gate_before_notify
case_rich_mail_gated
case_contributor_marker_wired
case_contributor_gate_before_post
case_contributor_marker_distinct_from_mayor

echo
echo "hold-notice-dedup tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
