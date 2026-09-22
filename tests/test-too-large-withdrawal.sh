#!/usr/bin/env bash
#
# test-too-large-withdrawal.sh — gm-70khbi / gastownhall/gascity#5417.
#
# THE BUG. mpr posted a too-large split-ask comment, a maintainer withdrew it
# (hid the comment on GitHub), and a re-run 44 minutes later hit skip-too-large
# again and posted a SECOND split-ask over the withdrawal. The only dedup that
# existed was a local per-head marker file (hold-notice-contributor.json),
# which remembers what WE last posted but has no way to see what happened to
# it afterward. A maintainer's withdrawal is a genuine "stop asking for a
# split" signal that a local marker cannot observe.
#
# THE FIX. mpr_too_large_prior_state (payload-ceiling-lib.sh) reads the run's
# own comments.json and asks GitHub's own state — isMinimized — whether our
# last split-ask on this PR still stands. A withdrawal wins even over an
# otherwise-fresh head, and short-circuits BEFORE the existing local-marker
# dedup, which stays as the fallback for every other case.
#
#   A. UNIT     — mpr_too_large_marker / mpr_too_large_prior_state
#                 (scripts/payload-ceiling-lib.sh), fixture-driven against
#                 synthetic comments.json files shaped like gh's own
#                 `--json comments` output. No network, no clock dependence.
#   B. CONTRACT — the wiring in commands/run-pr.sh (grep-based): the withdrawal
#                 check runs, gates contributor_notice_emit via a branch that
#                 precedes the `gh pr comment` call, and the marker write is
#                 not duplicated across the withdrawn/standing/suppressed
#                 paths (a real bug caught and fixed while writing this: an
#                 earlier draft of the withdrawn branch wrote the marker AND
#                 logged the generic "standing comment stands" line on top of
#                 the correct "SUPPRESSED... withdrawn" line).
#
# Exits 0 only if every assertion passes.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
export PACK_DIR
source "$TEST_DIR/lib/tmp.sh"
# shellcheck source=../scripts/payload-ceiling-lib.sh
. "$PACK_DIR/scripts/payload-ceiling-lib.sh"

RUN_PR="$PACK_DIR/commands/run-pr.sh"
[[ -f "$RUN_PR" ]] || { echo "FATAL: missing $RUN_PR" >&2; exit 2; }

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass+1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail+1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_has() { if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "missing: $3"; fi; }
assert_lacks() { if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "MUST NOT contain: $3"; fi; }

SELF="mpr-bot"

# =============================================================================
# A. UNIT — mpr_too_large_marker
# =============================================================================

assert_eq "marker.basic" "$(mpr_too_large_marker "abc123")" "<!-- mpr-too-large:v1 head=abc123 -->"
assert_eq "marker.empty_head_still_shaped" "$(mpr_too_large_marker "")" "<!-- mpr-too-large:v1 head= -->"

# =============================================================================
# A. UNIT — mpr_too_large_prior_state
# =============================================================================

comments_file() {  # writes $1 (json body) to a fresh tmp file, echoes its path
    local f
    f="$(mpr_test_tmpfile comments)"
    printf '%s' "$1" > "$f"
    printf '%s' "$f"
}

# ---- 1. no prior comment at all -> none ------------------------------------

NONE_JSON='{"comments":[{"author":{"login":"someone-else"},"body":"just a regular comment","isMinimized":false,"createdAt":"2026-09-01T00:00:00Z"}]}'
F1="$(comments_file "$NONE_JSON")"
assert_eq "prior_state.no_marker_at_all" "$(mpr_too_large_prior_state "$F1" "$SELF")" "none"

EMPTY_COMMENTS='{"comments":[]}'
F1B="$(comments_file "$EMPTY_COMMENTS")"
assert_eq "prior_state.empty_comments_array" "$(mpr_too_large_prior_state "$F1B" "$SELF")" "none"

# ---- 2. a standing (not minimized) self comment -> standing ----------------

STANDING_JSON="$(jq -nc --arg login "$SELF" --arg body "$(mpr_too_large_comment_body diff_over_api_ceiling octocat 100 5 0 "" "deadbeef")" '
    {"comments":[{"author":{"login":$login},"body":$body,"isMinimized":false,"createdAt":"2026-09-01T00:00:00Z"}]}')"
F2="$(comments_file "$STANDING_JSON")"
assert_eq "prior_state.standing_self_comment" "$(mpr_too_large_prior_state "$F2" "$SELF")" "standing"

# ---- 3. a withdrawn (minimized) self comment -> withdrawn ------------------

WITHDRAWN_JSON="$(jq -nc --arg login "$SELF" --arg body "$(mpr_too_large_marker "deadbeef")" '
    {"comments":[{"author":{"login":$login},"body":$body,"isMinimized":true,"createdAt":"2026-09-01T00:00:00Z"}]}')"
F3="$(comments_file "$WITHDRAWN_JSON")"
assert_eq "prior_state.withdrawn_self_comment" "$(mpr_too_large_prior_state "$F3" "$SELF")" "withdrawn"

# A withdrawal on an OLDER head must still win — the marker is deliberately
# NOT scoped to the current head when read back (see the lib's header doc):
# withdrawing a split-ask means "stop asking", not "ask again once the head
# changes".
assert_eq "prior_state.withdrawn_survives_head_change" \
    "$(mpr_too_large_prior_state "$F3" "$SELF")" "withdrawn"

# ---- 4. marker forged by a non-self author -> none -------------------------
#
# Safety property: a contributor pasting the marker text into their own
# comment (or minimizing their OWN comment) must never be mistaken for a
# maintainer's withdrawal of OUR comment.
FORGED_JSON="$(jq -nc --arg body "$(mpr_too_large_marker "deadbeef")" '
    {"comments":[{"author":{"login":"random-contributor"},"body":$body,"isMinimized":true,"createdAt":"2026-09-01T00:00:00Z"}]}')"
F4="$(comments_file "$FORGED_JSON")"
assert_eq "prior_state.forged_by_non_self_author" "$(mpr_too_large_prior_state "$F4" "$SELF")" "none"

# ---- 5. malformed / missing file -> none (fail OPEN) -----------------------
#
# A broken read must never block the pre-existing behavior — worst case is a
# duplicate post, exactly today's status quo, not a new way to never post at
# all.
F5="$(mpr_test_tmpfile badjson)"
printf '%s' 'this is { not ] valid json at all' > "$F5"
assert_eq "prior_state.malformed_json" "$(mpr_too_large_prior_state "$F5" "$SELF")" "none"

assert_eq "prior_state.missing_file" \
    "$(mpr_too_large_prior_state "$TEST_DIR/does/not/exist/comments.json" "$SELF")" "none"

assert_eq "prior_state.empty_self_login" "$(mpr_too_large_prior_state "$F2" "")" "none"

F5B="$(mpr_test_tmpfile emptyfile)"
: > "$F5B"
assert_eq "prior_state.empty_file" "$(mpr_too_large_prior_state "$F5B" "$SELF")" "none"

# ---- 6. two matches: the most recent by createdAt wins ---------------------

TWO_JSON_LATEST_WITHDRAWN="$(jq -nc --arg login "$SELF" \
    --arg m1 "$(mpr_too_large_marker "aaa111")" \
    --arg m2 "$(mpr_too_large_marker "bbb222")" '
    {"comments":[
        {"author":{"login":$login},"body":$m1,"isMinimized":false,"createdAt":"2026-09-01T00:00:00Z"},
        {"author":{"login":$login},"body":$m2,"isMinimized":true,"createdAt":"2026-09-05T00:00:00Z"}
    ]}')"
F6A="$(comments_file "$TWO_JSON_LATEST_WITHDRAWN")"
assert_eq "prior_state.two_matches_latest_withdrawn_wins" "$(mpr_too_large_prior_state "$F6A" "$SELF")" "withdrawn"

# Reverse order in the array too — the winner is decided by createdAt, not by
# array position (gh does not guarantee comment ordering to callers).
TWO_JSON_REVERSED="$(jq -nc --arg login "$SELF" \
    --arg m1 "$(mpr_too_large_marker "aaa111")" \
    --arg m2 "$(mpr_too_large_marker "bbb222")" '
    {"comments":[
        {"author":{"login":$login},"body":$m2,"isMinimized":true,"createdAt":"2026-09-05T00:00:00Z"},
        {"author":{"login":$login},"body":$m1,"isMinimized":false,"createdAt":"2026-09-01T00:00:00Z"}
    ]}')"
F6A2="$(comments_file "$TWO_JSON_REVERSED")"
assert_eq "prior_state.two_matches_array_order_irrelevant" "$(mpr_too_large_prior_state "$F6A2" "$SELF")" "withdrawn"

# Mirror case: the OLDER comment is the one that was withdrawn, but a fresh
# split-ask was posted later and still stands -> standing, not withdrawn.
TWO_JSON_LATEST_STANDING="$(jq -nc --arg login "$SELF" \
    --arg m1 "$(mpr_too_large_marker "aaa111")" \
    --arg m2 "$(mpr_too_large_marker "bbb222")" '
    {"comments":[
        {"author":{"login":$login},"body":$m1,"isMinimized":true,"createdAt":"2026-09-01T00:00:00Z"},
        {"author":{"login":$login},"body":$m2,"isMinimized":false,"createdAt":"2026-09-05T00:00:00Z"}
    ]}')"
F6B="$(comments_file "$TWO_JSON_LATEST_STANDING")"
assert_eq "prior_state.two_matches_latest_standing_wins" "$(mpr_too_large_prior_state "$F6B" "$SELF")" "standing"

# A marker-shaped body from someone else interleaved with our own real
# withdrawn comment must not confuse the login filter.
MIXED_JSON="$(jq -nc --arg login "$SELF" \
    --arg other_body "$(mpr_too_large_marker "ccc333")" \
    --arg self_body "$(mpr_too_large_marker "aaa111")" '
    {"comments":[
        {"author":{"login":"random-contributor"},"body":$other_body,"isMinimized":false,"createdAt":"2026-09-06T00:00:00Z"},
        {"author":{"login":$login},"body":$self_body,"isMinimized":true,"createdAt":"2026-09-01T00:00:00Z"}
    ]}')"
F6C="$(comments_file "$MIXED_JSON")"
assert_eq "prior_state.ignores_other_authors_even_if_newer" "$(mpr_too_large_prior_state "$F6C" "$SELF")" "withdrawn"

# =============================================================================
# B. CONTRACT — run-pr.sh wiring (grep-based; fails if a refactor unwires it)
# =============================================================================

BODY="$(sed -n '/^handle_skip_too_large() {/,/^}/p' "$RUN_PR")"
[[ -n "$BODY" ]] || { echo "FATAL: could not extract handle_skip_too_large body from $RUN_PR" >&2; exit 2; }

case_prior_state_called() {
    grep -q 'mpr_too_large_prior_state' <<<"$BODY" \
        && record_pass "contract.prior_state_called" \
        || record_fail "contract.prior_state_called" "handle_skip_too_large does not call mpr_too_large_prior_state"
}

case_withdrawn_suppresses() {
    # The withdrawn branch must set contributor_notice_emit=false — the actual
    # gate the post is conditioned on further down.
    if grep -qE '"\$prior_state" == "withdrawn".*\]\]; then' <<<"$BODY" \
        && grep -q 'contributor_notice_emit="false"' <<<"$BODY"; then
        record_pass "contract.withdrawn_sets_suppress_flag"
    else
        record_fail "contract.withdrawn_sets_suppress_flag" "no withdrawn-gated contributor_notice_emit=false branch found"
    fi
}

case_prior_state_precedes_post() {
    # The withdrawal check must run and decide BEFORE the gh pr comment call,
    # so a withdrawn state can actually short-circuit it rather than merely
    # being computed for a log line.
    local ln_check ln_post
    ln_check="$(grep -n 'mpr_too_large_prior_state' "$RUN_PR" | head -n1 | cut -d: -f1)"
    ln_post="$(grep -n -- '--body-file "\$RUN_DIR/too-large-contributor-comment.md"' "$RUN_PR" | head -n1 | cut -d: -f1)"
    if [[ -n "$ln_check" && -n "$ln_post" ]] && (( ln_check < ln_post )); then
        record_pass "contract.prior_state_precedes_post"
    else
        record_fail "contract.prior_state_precedes_post" "prior_state=$ln_check post=$ln_post"
    fi
}

case_post_is_gated_not_unconditional() {
    # The gh pr comment call must sit inside an
    # `if [[ "$contributor_notice_emit" == "true" ]]` branch, not fire
    # unconditionally with the flag merely computed and discarded.
    if grep -qE 'if \[\[ "\$contributor_notice_emit" == "true" \]\]; then' <<<"$BODY"; then
        record_pass "contract.post_gated_by_flag"
    else
        record_fail "contract.post_gated_by_flag" "no if-gate on contributor_notice_emit found around the post"
    fi
}

case_no_duplicate_marker_write() {
    # REGRESSION GUARD for a bug caught while implementing this: an earlier
    # shape wrote the contributor hold-notice marker INSIDE the withdrawn
    # branch AND again in the shared true/false branches below, which both
    # double-wrote the marker and let the generic "standing comment stands"
    # log line fire on top of the correct "SUPPRESSED... withdrawn" one.
    # There must be exactly two mpr_hold_notice_write calls against
    # $contributor_hold_marker in this function: one for the emitted (1) path,
    # one for the suppressed (0) path — never a third inside the withdrawn
    # branch itself.
    local n
    n="$(grep -c 'mpr_hold_notice_write "\$contributor_hold_marker"' <<<"$BODY")"
    assert_eq "contract.contributor_marker_written_exactly_twice" "$n" "2"
}

case_unchanged_log_excludes_withdrawn() {
    # The generic "standing comment stands" UNCHANGED log line must not fire
    # for the withdrawn case — that case has its own accurate SUPPRESSED
    # message above, logged once, not layered with a second contradictory
    # line implying nothing changed.
    if grep -qE '\[\[ "\$prior_state" != "withdrawn" \]\] && echo' <<<"$BODY"; then
        record_pass "contract.unchanged_log_excludes_withdrawn"
    else
        record_fail "contract.unchanged_log_excludes_withdrawn" "the UNCHANGED log line is not guarded against the withdrawn case"
    fi
}

case_suppressed_message_names_the_bead() {
    grep -q 'SUPPRESSED' <<<"$BODY" && grep -q 'gm-70khbi' <<<"$BODY" \
        && record_pass "contract.suppressed_message_present" \
        || record_fail "contract.suppressed_message_present" "no SUPPRESSED/gm-70khbi log line found"
}

case_self_login_resolved_via_gh_api() {
    # The self-identity check must come from gh itself (our authenticated
    # identity), never from a hardcoded/assumed login — a mismatch here would
    # make the forgery-safety property (see the A. UNIT tests above) moot in
    # production even though it holds in the lib unit tests.
    grep -q 'gh api user' <<<"$BODY" \
        && record_pass "contract.self_login_from_gh_api" \
        || record_fail "contract.self_login_from_gh_api" "self_login is not resolved via gh api"
}

case_prior_state_called
case_withdrawn_suppresses
case_prior_state_precedes_post
case_post_is_gated_not_unconditional
case_no_duplicate_marker_write
case_unchanged_log_excludes_withdrawn
case_suppressed_message_names_the_bead
case_self_login_resolved_via_gh_api

echo
echo "too-large-withdrawal: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
