#!/usr/bin/env bash
#
# test-human-review.sh — human review state as a first-class fact (gm-yobdr).
#
# The failure this guards against is specific and quiet: mpr publishes its OWN
# reviews as the authenticated user, into the same `reviews` array as everyone
# else's. If those are counted, every PR mpr has already reviewed reports "a
# human reviewed this" — a tautology precisely on the PRs where the answer
# matters, telling the operator a human had looked when none had.
#
# The rest is about the two ways this signal can mislead rather than merely be
# absent: reporting a superseded position as current (GitHub keeps a reviewer's
# latest submission as their standing verdict), and reporting "none" when the
# data simply could not be read.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
LIB="$PACK_DIR/scripts/human-review-lib.sh"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mpr-human-review-test.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

# shellcheck source=../scripts/human-review-lib.sh
. "$LIB"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then record_pass "$name"
    else record_fail "$name" "expected '$expected', got '$actual'"; fi
}

mkjson() { printf '%s' "$2" > "$TMP_DIR/$1.json"; printf '%s' "$TMP_DIR/$1.json"; }
field() { jq -r "$2" <<<"$1"; }

# ---------------- our own reviews are not "a human" ----------------

echo "our own published reviews must not count as human review:"

F="$(mkjson ours '{"reviews":[{"author":{"login":"quad341"},"state":"APPROVED","submittedAt":"2026-08-01T10:00:00Z"}]}')"
S="$(human_review_summary_json "$F" quad341)"
assert_eq "a PR mpr approved reports human_reviewed=false" "false" "$(field "$S" .human_reviewed)"
assert_eq "and says WHY it was excluded" "authenticated-user" "$(field "$S" '.excluded[0].reason')"
case "$(human_review_prose "$S")" in
    *"NONE"*"quad341"*) record_pass "prose distinguishes 'nobody looked' from 'only we looked'" ;;
    *) record_fail "prose distinguishes 'nobody looked' from 'only we looked'" "got: $(human_review_prose "$S")" ;;
esac

# Without a login we cannot exclude ourselves. That must not silently flip the
# answer to "a human reviewed" — but it also must not pretend to know better.
S="$(human_review_summary_json "$F" "")"
assert_eq "with no self-login, our review is NOT silently excluded" "true" "$(field "$S" .human_reviewed)"

# ---------------- bots ----------------

echo "bot accounts:"
F="$(mkjson bots '{"reviews":[{"author":{"login":"codecov[bot]"},"state":"COMMENTED","submittedAt":"2026-08-01T10:00:00Z"}]}')"
S="$(human_review_summary_json "$F" quad341)"
assert_eq "a [bot] review is not human review" "false" "$(field "$S" .human_reviewed)"
assert_eq "reported as github-bot" "github-bot" "$(field "$S" '.excluded[0].reason')"

F="$(mkjson cfgx '{"reviews":[{"author":{"login":"reviewbot"},"state":"APPROVED","submittedAt":"2026-08-01T10:00:00Z"}]}')"
S="$(MPR_HUMAN_REVIEW_EXCLUDE=reviewbot human_review_summary_json "$F" quad341)"
assert_eq "MPR_HUMAN_REVIEW_EXCLUDE excludes a non-[bot] bot" "false" "$(field "$S" .human_reviewed)"

# This is the jq trap that shipped broken once: inside index(...) the `.`
# rebinds to index's own input, so `$extra_list | index(.login)` evaluates
# .login against the ARRAY. It only fires for a login that is neither ours nor
# a bot, so every single-reviewer case passes and it looks fine.
F="$(mkjson thirdparty '{"reviews":[{"author":{"login":"haldrenn"},"state":"APPROVED","submittedAt":"2026-08-01T10:00:00Z"}]}')"
S="$(MPR_HUMAN_REVIEW_EXCLUDE=someoneelse human_review_summary_json "$F" quad341)"
assert_eq "a third-party reviewer resolves with a non-empty exclude list" "true" "$(field "$S" .human_reviewed)"

# ---------------- latest submission wins ----------------

echo "a reviewer's CURRENT position is their latest submission:"
F="$(mkjson latest '{"reviews":[
 {"author":{"login":"haldrenn"},"state":"CHANGES_REQUESTED","submittedAt":"2026-08-01T10:00:00Z"},
 {"author":{"login":"haldrenn"},"state":"APPROVED","submittedAt":"2026-08-02T10:00:00Z"}]}')"
S="$(human_review_summary_json "$F" quad341)"
assert_eq "counts the reviewer once, not twice" "1" "$(field "$S" .count)"
assert_eq "reports the LATEST state" "APPROVED" "$(field "$S" '.reviewers[0].state')"
assert_eq "a superseded CHANGES_REQUESTED no longer blocks" "false" "$(field "$S" .has_changes_requested)"

F="$(mkjson latest2 '{"reviews":[
 {"author":{"login":"haldrenn"},"state":"APPROVED","submittedAt":"2026-08-01T10:00:00Z"},
 {"author":{"login":"haldrenn"},"state":"CHANGES_REQUESTED","submittedAt":"2026-08-02T10:00:00Z"}]}')"
S="$(human_review_summary_json "$F" quad341)"
assert_eq "and the reverse order blocks" "true" "$(field "$S" .has_changes_requested)"
case "$(human_review_prose "$S")" in
    *"CURRENTLY REQUESTING CHANGES"*) record_pass "prose shouts when a human is blocking" ;;
    *) record_fail "prose shouts when a human is blocking" "got: $(human_review_prose "$S")" ;;
esac

# PENDING is an unsubmitted draft, not a position.
F="$(mkjson pending '{"reviews":[{"author":{"login":"haldrenn"},"state":"PENDING","submittedAt":"2026-08-01T10:00:00Z"}]}')"
assert_eq "a PENDING draft is not a review" "false" \
    "$(field "$(human_review_summary_json "$F" quad341)" .human_reviewed)"

# ---------------- both payload shapes ----------------

echo "accepts both capture shapes:"
F="$(mkjson rest '[{"user":{"login":"wrenholt"},"state":"APPROVED","submitted_at":"2026-08-01T10:00:00Z"}]')"
assert_eq "bare REST array (publish-review's shape)" "true" \
    "$(field "$(human_review_summary_json "$F" quad341)" .human_reviewed)"
F="$(mkjson gql '{"reviews":[{"author":{"login":"wrenholt"},"state":"APPROVED","submittedAt":"2026-08-01T10:00:00Z"}]}')"
assert_eq "gh pr view --json reviews (review-pr's shape)" "true" \
    "$(field "$(human_review_summary_json "$F" quad341)" .human_reviewed)"

# ---------------- unavailable is not "none" ----------------

echo "unavailable must never be reported as 'no human reviewed':"
S="$(human_review_summary_json /nonexistent/path quad341)"
assert_eq "missing file -> available=false" "false" "$(field "$S" .available)"
case "$(human_review_prose "$S")" in
    *UNAVAILABLE*) record_pass "prose says UNAVAILABLE, not NONE" ;;
    *) record_fail "prose says UNAVAILABLE, not NONE" "got: $(human_review_prose "$S")" ;;
esac
F="$(mkjson garbage 'not json at all')"
assert_eq "garbage file -> available=false, still well-formed" "false" \
    "$(field "$(human_review_summary_json "$F" quad341)" .available)"

# Sourcing must be inert.
# shellcheck source=../scripts/human-review-lib.sh
out="$(. "$LIB" 2>&1)"
assert_eq "sourcing the lib emits nothing" "" "$out"

# ---------------- consumers are wired ----------------

echo "consumers read the shared signal:"
if grep -q 'human_review_summary_json' "$PACK_DIR/commands/review-pr.sh"; then
    record_pass "review-pr computes it"
else record_fail "review-pr computes it" "synthesis would stay blind to human review"; fi
if grep -q 'human-review.json' "$PACK_DIR/commands/review-pr.sh"; then
    record_pass "review-pr persists it as a run-dir artifact"
else record_fail "review-pr persists it as a run-dir artifact" \
    "the escalation path could not read the same signal"; fi
if grep -q 'HUMAN REVIEW' "$PACK_DIR/commands/review-pr.sh"; then
    record_pass "it reaches the synthesis ground-truth block"
else record_fail "it reaches the synthesis ground-truth block" "computed but never shown to synthesis"; fi
if grep -q '## Human Review' "$PACK_DIR/scripts/synthesis-prompt.txt"; then
    record_pass "synthesis is asked to report it"
else record_fail "synthesis is asked to report it" "the operator's actual request"; fi
if grep -q 'human_review_line' "$PACK_DIR/commands/run-pr.sh"; then
    record_pass "the ambiguity escalation to the operator carries it"
else record_fail "the ambiguity escalation to the operator carries it" \
    "a straddle would still reach the operator as if nobody had looked"; fi

echo
echo "[test-human-review] passed=$pass failed=$fail"
(( fail == 0 ))
