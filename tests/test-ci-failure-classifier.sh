#!/usr/bin/env bash
#
# test-ci-failure-classifier.sh — tests for the shared classifier module
# (gm-zjhi5l6). Tests both the Python API (via a small inline driver)
# and the CLI surface (stdin JSON → stdout JSON) so bash consumers and
# Python consumers stay in lockstep.
#
# Fixture coverage matches the bead's enumeration:
#   - CodeQL-flake-eligible failure (codeql aggregate with 0 open alerts)
#   - known-flake prefix match
#   - sibling-shard ≥75% green
#   - PR-caused-only signal (mpr scope; pr_changed_files supplied)
#   - unknown / unclassifiable failure
# Plus negatives:
#   - real_failure (sibling-shard not green enough, no flake prefix)
#   - dismissable not triggered when CodeQL still has open alerts

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/ci-failure-classifier.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "got='$got' want='$want'"
    fi
}

# Helper: call the CLI's `classify` subcommand with a JSON blob on stdin
# and return the parsed `.bucket` and `.matched_rule` so each test
# asserts cleanly without a stray `jq` per call.
classify() {
    # $1 = JSON request
    # Emits "<bucket>\t<matched_rule>" on stdout, exit nonzero on bad
    # JSON / classifier failure.
    local request="$1"
    local out
    out="$(printf '%s' "$request" | python3 "$SCRIPT" classify)" || return $?
    jq -r '[.bucket, (.matched_rule // "null")] | @tsv' <<<"$out"
}

overall() {
    local request="$1"
    local out
    out="$(printf '%s' "$request" | python3 "$SCRIPT" overall)" || return $?
    jq -r '.eligible' <<<"$out"
}

# ---------------- Fixture 1: CodeQL-flake-eligible (dismissable) ----------------
#
# CodeQL aggregate failing but precheck reports 0 open alerts → dismissable.

result=$(classify '{
    "name": "CodeQL / Analyze (go)",
    "conclusion": "failure",
    "codeql_alerts": {"status": "ok", "open_alert_count": 0, "alerts": []}
}')
assert_eq "codeql_zero_alerts.bucket"        "$(awk -F'\t' '{print $1}' <<<"$result")" "dismissable"
assert_eq "codeql_zero_alerts.matched_rule"  "$(awk -F'\t' '{print $2}' <<<"$result")" "codeql_zero_open_alerts"

# Negative: CodeQL with OPEN alerts must NOT be dismissable.
result=$(classify '{
    "name": "CodeQL / Analyze (go)",
    "conclusion": "failure",
    "codeql_alerts": {"status": "ok", "open_alert_count": 3, "alerts": []}
}')
assert_eq "codeql_with_open.not_dismissable" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# Negative: CodeQL precheck unavailable → not dismissable (conservative).
result=$(classify '{
    "name": "CodeQL / Analyze (go)",
    "conclusion": "failure",
    "codeql_alerts": {"status": "unavailable", "open_alert_count": null}
}')
assert_eq "codeql_unavailable.not_dismissable" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# Negative: non-CodeQL check name + 0 open alerts should NOT be dismissable
# (the codeql-aggregate heuristic shouldn't generalize).
result=$(classify '{
    "name": "Integration / packages-cmd-gc",
    "conclusion": "failure",
    "codeql_alerts": {"status": "ok", "open_alert_count": 0, "alerts": []}
}')
assert_eq "non_codeql_name.not_dismissable" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# ---------------- Fixture 2: known-flake prefix ----------------

result=$(classify '{
    "name": "cmd/gc process / shard 3 of 12",
    "conclusion": "failure",
    "repo_policy": {"known_flake_check_prefixes": ["cmd/gc process / shard", "Integration / packages-cmd-gc"]}
}')
assert_eq "known_flake.bucket"       "$(awk -F'\t' '{print $1}' <<<"$result")" "flake"
assert_eq "known_flake.matched_rule" "$(awk -F'\t' '{print $2}' <<<"$result")" "known_flake_prefix"

# Negative: empty prefix list, single failure, no siblings → unknown.
result=$(classify '{
    "name": "Some Random Check",
    "conclusion": "failure",
    "repo_policy": {"known_flake_check_prefixes": []}
}')
assert_eq "no_signal.unknown" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# ---------------- Fixture 3: sibling-shard ≥75% green ----------------

result=$(classify '{
    "name": "Integration / review-formulas (basic-1-of-4)",
    "conclusion": "failure",
    "all_checks": [
        {"name": "Integration / review-formulas (basic-1-of-4)", "conclusion": "failure"},
        {"name": "Integration / review-formulas (basic-2-of-4)", "conclusion": "success"},
        {"name": "Integration / review-formulas (basic-3-of-4)", "conclusion": "success"},
        {"name": "Integration / review-formulas (basic-4-of-4)", "conclusion": "success"}
    ]
}')
assert_eq "sibling_shard_green.bucket"       "$(awk -F'\t' '{print $1}' <<<"$result")" "flake"
assert_eq "sibling_shard_green.matched_rule" "$(awk -F'\t' '{print $2}' <<<"$result")" "sibling_shard_green"

# Edge case: 2-shard split (1 of 2 fail, 1 of 2 green) → SIBLING_MIN_TOTAL=3
# threshold prevents flake claim. Real failure (have sibling context).
result=$(classify '{
    "name": "Tests (foo)",
    "conclusion": "failure",
    "all_checks": [
        {"name": "Tests (foo)", "conclusion": "failure"},
        {"name": "Tests (bar)", "conclusion": "success"}
    ]
}')
assert_eq "sibling_too_few.real_failure" "$(awk -F'\t' '{print $1}' <<<"$result")" "real_failure"

# Edge case: 3 siblings but only 1 green → below 75%, real_failure.
result=$(classify '{
    "name": "Lint (a)",
    "conclusion": "failure",
    "all_checks": [
        {"name": "Lint (a)", "conclusion": "failure"},
        {"name": "Lint (b)", "conclusion": "failure"},
        {"name": "Lint (c)", "conclusion": "success"}
    ]
}')
assert_eq "sibling_low_green.real_failure" "$(awk -F'\t' '{print $1}' <<<"$result")" "real_failure"

# Edge case: name has no shard structure (no "(...)" or "N of M") →
# sibling_prefix returns the name unchanged, heuristic doesn't apply.
result=$(classify '{
    "name": "Build",
    "conclusion": "failure",
    "all_checks": [
        {"name": "Build", "conclusion": "failure"},
        {"name": "Lint", "conclusion": "success"},
        {"name": "Test", "conclusion": "success"}
    ]
}')
assert_eq "no_shard_structure.real_failure" "$(awk -F'\t' '{print $1}' <<<"$result")" "real_failure"

# ---------------- Fixture 4: PR-caused signal (mpr scope) ----------------

result=$(classify '{
    "name": "Lint /path/to/city/scripts/foo.sh",
    "conclusion": "failure",
    "pr_changed_files": ["scripts/foo.sh", "docs/README.md"]
}')
assert_eq "pr_caused_filename.bucket" "$(awk -F'\t' '{print $1}' <<<"$result")" "pr_caused"

# PR-caused beats flake — even if the name has shardy structure, a diff
# match wins.
result=$(classify '{
    "name": "Build foo.go (shard 1 of 4)",
    "conclusion": "failure",
    "pr_changed_files": ["pkg/foo.go"],
    "all_checks": [
        {"name": "Build foo.go (shard 1 of 4)", "conclusion": "failure"},
        {"name": "Build foo.go (shard 2 of 4)", "conclusion": "success"},
        {"name": "Build foo.go (shard 3 of 4)", "conclusion": "success"},
        {"name": "Build foo.go (shard 4 of 4)", "conclusion": "success"}
    ]
}')
assert_eq "pr_caused_beats_flake.bucket" "$(awk -F'\t' '{print $1}' <<<"$result")" "pr_caused"

# Negative: no pr_changed_files supplied (main-ci-watcher case) → never
# pr_caused, even if name happens to look like a path.
result=$(classify '{
    "name": "Lint scripts/foo.sh",
    "conclusion": "failure"
}')
assert_eq "no_pr_context.not_pr_caused" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# ---------------- Fixture 5: unknown / unclassifiable ----------------

# Non-terminal conclusion → unknown.
result=$(classify '{"name": "Build", "conclusion": "in_progress"}')
assert_eq "non_terminal.unknown" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# Empty name → unknown.
result=$(classify '{"name": "", "conclusion": "failure"}')
assert_eq "empty_name.unknown" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# Failure with no policy, no siblings, no codeql, no pr context → unknown.
result=$(classify '{"name": "Mystery Check", "conclusion": "failure"}')
assert_eq "no_signal_at_all.unknown" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# action_required is a terminal failure conclusion (matches FAILED_CONCLUSIONS).
result=$(classify '{
    "name": "cmd/gc process / shard 1 of 12",
    "conclusion": "action_required",
    "repo_policy": {"known_flake_check_prefixes": ["cmd/gc process / shard"]}
}')
assert_eq "action_required.terminal.flake" "$(awk -F'\t' '{print $1}' <<<"$result")" "flake"

# ---------------- Fixture 6: infra_outage (hosted-runner acquisition timeout, gm-6v84sr) ----------------
#
# GitHub cancels the check before a runner is ever acquired. The signature
# is conclusion=cancelled + steps_count==0 + an annotation matching "not
# acquired by runner of type" (case-insensitive substring).

result=$(classify '{
    "name": "check-res-case",
    "conclusion": "cancelled",
    "steps_count": 0,
    "annotations": ["This request was automatically failed because there were no available runners: Not acquired by Runner of type X within 60 minutes"]
}')
assert_eq "acquisition_timeout.bucket"       "$(awk -F'\t' '{print $1}' <<<"$result")" "infra_outage"
assert_eq "acquisition_timeout.matched_rule" "$(awk -F'\t' '{print $2}' <<<"$result")" "hosted_runner_acquisition_timeout"

# Case-insensitivity: annotation phrase in a different case still matches.
result=$(classify '{
    "name": "check-res-case",
    "conclusion": "cancelled",
    "steps_count": 0,
    "annotations": ["NOT ACQUIRED BY RUNNER OF TYPE linux-x64 within 60 minutes"]
}')
assert_eq "acquisition_timeout.case_insensitive" "$(awk -F'\t' '{print $1}' <<<"$result")" "infra_outage"

# Regression: the concurrency-cancellation shape (cancelled, steps_count=5 —
# i.e. the job DID start — no acquisition annotation; modelled on run
# 31067219112) must classify exactly as it did before infra_outage existed.
# Mirrors the bead's own verified pre-fix repro (name="check-res-case",
# all_checks=[single check], known_flake_check_prefixes=[]) with
# steps_count=5 added, to prove the new gate requires steps_count==0 and
# does not fire on a run that actually started.
result=$(classify '{
    "name": "check-res-case",
    "conclusion": "cancelled",
    "steps_count": 5,
    "all_checks": [{"name": "check-res-case", "conclusion": "cancelled"}],
    "repo_policy": {"known_flake_check_prefixes": []}
}')
assert_eq "concurrency_cancel_preserved.bucket" "$(awk -F'\t' '{print $1}' <<<"$result")" "real_failure"

# Negative: cancelled + steps_count==0 but NO acquisition annotation must
# not fire — steps_count alone (e.g. a job cancelled before its first step
# ran, for an ordinary concurrency-supersede reason) is not sufficient.
result=$(classify '{
    "name": "check-res-case",
    "conclusion": "cancelled",
    "steps_count": 0
}')
assert_eq "cancelled_zero_steps_no_annotation.not_infra_outage" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# Negative: acquisition annotation present but steps_count>0 must not fire —
# a run that got at least one step in did execute.
result=$(classify '{
    "name": "check-res-case",
    "conclusion": "cancelled",
    "steps_count": 1,
    "annotations": ["Not acquired by Runner of type X within 60 minutes"]
}')
assert_eq "annotation_but_steps_ran.not_infra_outage" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# Byte-identical when the new inputs are omitted entirely: every fixture
# above this section (1-5) already omits steps_count/annotations and this
# whole file still passes unchanged — that IS this done-when item's proof
# (gm-6v84sr).

# ---------------- Fixture 7: job_budget_exhausted (be-op6c1) ----------------
#
# A runner WAS acquired and the job ran for a while, but was cancelled
# mid-step with zero step failures — consistent with the job hitting its
# own timeout-minutes budget rather than a real test failure. New bucket,
# not a widening of infra_outage/hosted_runner_acquisition_timeout.

# Worked example: job 105794512126-shaped request — 10 steps ran, step 8
# cancelled mid-run, no step failures, outer conclusion cancelled.
result=$(classify '{
    "name": "Test (Proxied Dolt Cmd 2/15)",
    "conclusion": "cancelled",
    "steps_count": 10,
    "step_conclusions": ["success","success","success","success","success","success","success","cancelled","success","success"]
}')
assert_eq "job_budget_exhausted.worked_example.bucket"       "$(awk -F'\t' '{print $1}' <<<"$result")" "job_budget_exhausted"
assert_eq "job_budget_exhausted.worked_example.matched_rule" "$(awk -F'\t' '{print $2}' <<<"$result")" "job_budget_exhausted_cancel"

# Negative: any step conclusion=="failure" present must block the match —
# that is an ordinary failed-then-cancelled job, not a budget-exhausted one.
result=$(classify '{
    "name": "Test (Proxied Dolt Cmd 2/15)",
    "conclusion": "cancelled",
    "steps_count": 10,
    "step_conclusions": ["success","success","success","success","success","success","success","failure","cancelled","success"]
}')
assert_eq "job_budget_exhausted.failure_present_blocks_match" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# Negative: no step actually shows conclusion=="cancelled" — nothing to pin
# the mid-run cancellation on, so it must not match either.
result=$(classify '{
    "name": "Test (Proxied Dolt Cmd 2/15)",
    "conclusion": "cancelled",
    "steps_count": 3,
    "step_conclusions": ["success","success","success"]
}')
assert_eq "job_budget_exhausted.no_cancelled_step_blocks_match" "$(awk -F'\t' '{print $1}' <<<"$result")" "unknown"

# No shadowing in the other direction: even if step_conclusions were
# (nonsensically) also present on a 0-step acquisition-timeout request, the
# budget-exhausted rule's steps_count>0 gate excludes it immediately, and the
# ORIGINAL acquisition-timeout rule still matches unshadowed (Done-when #2).
result=$(classify '{
    "name": "check-res-case",
    "conclusion": "cancelled",
    "steps_count": 0,
    "step_conclusions": [],
    "annotations": ["Not acquired by Runner of type X within 60 minutes"]
}')
assert_eq "acquisition_timeout.unshadowed_by_budget_rule.bucket"       "$(awk -F'\t' '{print $1}' <<<"$result")" "infra_outage"
assert_eq "acquisition_timeout.unshadowed_by_budget_rule.matched_rule" "$(awk -F'\t' '{print $2}' <<<"$result")" "hosted_runner_acquisition_timeout"

# Known trade-off (be-op6c1, explicitly authorized): without an elapsed-vs-
# workflow-timeout-minutes comparison, this weaker signature cannot
# distinguish a genuine budget-exhausted cancel from a concurrency-group
# supersession that happens to show the same step shape (zero failures, one
# step cancelled mid-run). When step_conclusions IS supplied with that shape,
# it classifies as job_budget_exhausted even for what might be an ordinary
# cancellation — this is the accepted "lower confidence" fallback the bead
# permits. The mitigation is that step_conclusions is a NEW, opt-in field:
# pr-audit.py only ever supplies it for checks it already resolved to a
# concrete run+job, and the existing concurrency_cancel_preserved fixture
# above (which omits step_conclusions) proves the old real_failure path is
# untouched when that field is absent.
result=$(classify '{
    "name": "check-res-case",
    "conclusion": "cancelled",
    "steps_count": 5,
    "step_conclusions": ["success","success","success","success","cancelled"],
    "all_checks": [{"name": "check-res-case", "conclusion": "cancelled"}],
    "repo_policy": {"known_flake_check_prefixes": []}
}')
assert_eq "job_budget_exhausted.known_tradeoff_vs_concurrency_cancel" "$(awk -F'\t' '{print $1}' <<<"$result")" "job_budget_exhausted"

# ---------------- overall_flake_eligible (mpr is_flake_eligible replacement) ----------------

# Eligible: confidence=high, at least one failing check is a known flake.
result=$(overall '{
    "failing_checks": [{"name": "cmd/gc process / shard 1 of 12", "conclusion": "failure"}],
    "repo_policy": {"known_flake_check_prefixes": ["cmd/gc process / shard"]},
    "confidence": "high"
}')
assert_eq "overall.high_conf_known_flake" "$result" "true"

# Not eligible: confidence != high.
result=$(overall '{
    "failing_checks": [{"name": "cmd/gc process / shard 1 of 12", "conclusion": "failure"}],
    "repo_policy": {"known_flake_check_prefixes": ["cmd/gc process / shard"]},
    "confidence": "low"
}')
assert_eq "overall.low_conf_blocks" "$result" "false"

# Not eligible: confidence high but no failing check is flake.
result=$(overall '{
    "failing_checks": [{"name": "Build", "conclusion": "failure"}],
    "repo_policy": {"known_flake_check_prefixes": []},
    "confidence": "high"
}')
assert_eq "overall.no_flake_blocks" "$result" "false"

# Eligible: ANY failing check being flake is sufficient (matches the
# existing is_flake_eligible's "single match" semantics).
result=$(overall '{
    "failing_checks": [
        {"name": "Build", "conclusion": "failure"},
        {"name": "cmd/gc process / shard 1 of 12", "conclusion": "failure"}
    ],
    "repo_policy": {"known_flake_check_prefixes": ["cmd/gc process / shard"]},
    "confidence": "high",
    "all_checks": [
        {"name": "Build", "conclusion": "failure"},
        {"name": "cmd/gc process / shard 1 of 12", "conclusion": "failure"}
    ]
}')
assert_eq "overall.any_flake_match" "$result" "true"

# Not eligible: empty failing checks (degenerate case — nothing to rerun).
result=$(overall '{
    "failing_checks": [],
    "confidence": "high"
}')
assert_eq "overall.empty_failing" "$result" "false"

# ---------------- summary ----------------

echo
echo "ci-failure-classifier: $pass passed, $fail failed"
exit "$fail"
