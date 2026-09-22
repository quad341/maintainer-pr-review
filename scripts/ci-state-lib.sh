#!/usr/bin/env bash
#
# ci-state-lib.sh — the single source of truth for turning a GitHub
# `statusCheckRollup` into a CI verdict.
#
# Sourced by:
#   scripts/ci-gate-lib.sh   (gate-time, classify_ci_state — reads live `gh`)
#   commands/review-pr.sh    (synthesis-time, summarize_ci_status — reads
#                             $RUN_DIR/metadata.json)
#   commands/stack-review.sh (synthesis-time, mpr_test_evidence_phrase only —
#                             the STATE itself is read back from each member's
#                             own review-decision.json, already computed once
#                             by review-pr.sh; see ga-0i14tr)
#   tests/test-ci-state-classify.sh
#
# This file only defines functions; sourcing it must not produce output or
# mutate state. Every function reads rollup JSON — an object with a
# `.statusCheckRollup` array — on STDIN.
#
# WHY THIS FILE EXISTS (gm-zon4pj)
# --------------------------------
# The classification rule used to be copy-pasted as a jq program in two places:
# ci-gate-lib.sh (gate-time) and review-pr.sh (synthesis-time). The gate then
# compares its own read against the synthesis-time read and calls any DELTA a
# regression — so two independently-maintained copies of one rule are not a
# tidiness problem, they are the mechanism by which a false regression gets
# manufactured. On 2026-08-22 that held gastownhall/gascity#5003, an EXTERNAL
# contributor's PR, on a "CI is failing now but synthesis saw 'passing'" hold
# while the run had recorded zero failures and had not finished.
#
# THE TWO DEFECTS THAT LIVED IN THAT DUPLICATED RULE
# --------------------------------------------------
# 1. CANCELLED was listed as a failure conclusion. It is not one. A cancelled
#    job is most often a concurrency-group cancellation — a newer push
#    superseding an older run — or an interrupted runner. It carries no signal
#    about the code.
# 2. The failing branch was evaluated BEFORE the pending branch, so a single
#    terminal-looking state short-circuited the whole read while other checks
#    were still IN_PROGRESS. A partial read got frozen into a final verdict.
#
# Measured on #5003, both defects firing at once: 48 SUCCESS / 28 SKIPPED /
# 1 CANCELLED / 3 pending / 0 FAILURE was classified "failing". The hold mail
# went out 24 seconds after the cancelled job's completedAt, with two checks
# still IN_PROGRESS.
#
# THE RULE
# --------
#   no checks at all                             -> none
#   anything still queued or running              -> pending   [WINS over failing]
#   any FAILURE / ERROR / TIMED_OUT /
#       ACTION_REQUIRED                           -> failing
#   all SUCCESS / NEUTRAL / SKIPPED               -> passing
#   anything else (canonically: a lone CANCELLED) -> unknown
#
# `pending` deliberately outranks `failing`. Refusing to answer while the run is
# still moving is the whole point: the caller already waits on `pending` and
# re-classifies, so the verdict is reached on complete evidence instead of a
# snapshot. See wait_for_ci_completion in ci-gate-lib.sh.
#
# CANCELLED lands in `unknown`, NOT in `passing`. A cancelled job's evidence is
# MISSING, which is not the same as green. `unknown` routes to the lane the
# operator ratified in gm-24k8 — publish and hand off to GitHub NATIVE
# auto-merge, which lands only when required checks pass and never on red. So a
# cancelled run parks safely instead of either merging on absent evidence or
# accusing the contributor of a regression.
#
# TIMED_OUT stays a failure: a hung test is real signal about the code, unlike a
# cancellation.
#
# DO NOT "FIX" THE REVERSE DIRECTION — rerun_failed_checks() and
# failing_check_names() in ci-gate-lib.sh both deliberately DO include cancelled
# runs. Those answer "what is worth re-running", not "is this a failure", and a
# superseded run is exactly the thing you want to re-run. The two questions look
# alike and have opposite right answers. Guarded by tests/test-ci-state-classify.sh.

# Shared jq preamble. Normalizes each rollup entry to an upper-case state token,
# binds the token list as $states, and defines the three buckets. Each function
# below appends its own final expression. The root object stays addressable
# after the `as $states` binding, so name-extraction can still reach into
# .statusCheckRollup[].
_MPR_ROLLUP_JQ_PREAMBLE='
  def rollup_state:
    (.conclusion // .status // .state // .workflowRun.conclusion // .workflowRun.status // "UNKNOWN")
    | tostring | ascii_upcase;
  def is_pending: . == "PENDING" or . == "QUEUED" or . == "IN_PROGRESS"
               or . == "EXPECTED" or . == "WAITING" or . == "REQUESTED";
  def is_failure: . == "FAILURE" or . == "ERROR" or . == "TIMED_OUT"
               or . == "ACTION_REQUIRED";
  def is_success: . == "SUCCESS" or . == "NEUTRAL" or . == "SKIPPED";
  [.statusCheckRollup[]? | rollup_state] as $states |
'

mpr_classify_rollup() {
    # stdin: rollup JSON. stdout: passing | failing | pending | none | unknown.
    # Falls back to "unknown" on malformed input — the safe lane, never a verdict.
    # NOTE: `jq -r` on EMPTY stdin exits 0 and prints nothing, so the `||`
    # fallback never fires for that case. Capture and default instead — this
    # function must never return an empty string, which a caller would compare
    # against "passing"/"failing" and silently treat as neither.
    local out
    out="$(jq -r "$_MPR_ROLLUP_JQ_PREAMBLE"'
      if   ($states | length) == 0    then "none"
      elif any($states[]; is_pending) then "pending"
      elif any($states[]; is_failure) then "failing"
      elif all($states[]; is_success) then "passing"
      else "unknown"
      end
    ' 2>/dev/null)" || out=""
    printf '%s\n' "${out:-unknown}"
}

mpr_rollup_counts() {
    # stdin: rollup JSON. stdout: a one-line census, e.g.
    #   "54 SUCCESS / 1 FAILURE / 1 CANCELLED / 28 SKIPPED / 0 pending"
    # Every CI hold must carry this. The #5003 hold said "CI is failing now" and
    # named nothing, which is why it took a human to discover there were no
    # failures at all.
    local out
    out="$(jq -r "$_MPR_ROLLUP_JQ_PREAMBLE"'
      ([$states[] | select(. == "SUCCESS")]   | length) as $ok     |
      ([$states[] | select(is_failure)]       | length) as $bad    |
      ([$states[] | select(. == "CANCELLED")] | length) as $cancel |
      ([$states[] | select(. == "SKIPPED")]   | length) as $skip   |
      ([$states[] | select(is_pending)]       | length) as $wait   |
      "\($ok) SUCCESS / \($bad) FAILURE / \($cancel) CANCELLED / \($skip) SKIPPED / \($wait) pending"
    ' 2>/dev/null)" || out=""
    printf '%s\n' "${out:-counts unavailable}"
}

mpr_rollup_failing_names() {
    # stdin: rollup JSON. stdout: comma-separated names of the checks that are
    # genuinely failing (is_failure only — NOT cancelled). Empty when none are.
    jq -r "$_MPR_ROLLUP_JQ_PREAMBLE"'
      [ .statusCheckRollup[]?
        | select((rollup_state) | is_failure)
        | (.name // .context // "unnamed") ]
      | join(", ")
    ' 2>/dev/null || printf '\n'
}

mpr_rollup_residual() {
    # stdin: rollup JSON. stdout: the unique observed state tokens, joined.
    # review-pr.sh surfaces this into the ensemble's pr_state.ci_status instead
    # of the opaque word "unknown", so a reviewer can see WHICH states were odd.
    local out
    out="$(jq -r "$_MPR_ROLLUP_JQ_PREAMBLE"'
      $states | unique | join(",")
    ' 2>/dev/null)" || out=""
    printf '%s\n' "${out:-unknown}"
}

# ---------------------------------------------------------------------------
# TEST EVIDENCE — a second, ORTHOGONAL axis over the same rollup (ga-4twfqq)
# ---------------------------------------------------------------------------
#
# `mpr_classify_rollup` answers "is anything red?". It deliberately treats
# SKIPPED as success (is_success, above), because a path-gated job that did not
# apply is not a failure. That is correct for its question and catastrophic as
# an answer to a DIFFERENT one: "was this code actually tested?"
#
# MEASURED on gastownhall/gascity#4967 — a 44-file, +5303-line change to session
# reconciliation, about as critical-path as this repo gets:
#
#   mpr_classify_rollup -> passing
#   census              -> 7 SUCCESS / 0 FAILURE / 0 CANCELLED / 9 SKIPPED / 0 pending
#
# The synthesis prompt therefore printed `ci status (rollup): passing`. What
# those 16 checks actually were, in full:
#
#   SKIPPED  Dispatch requested suite x6, [code]smith, remove-triage-label x2
#   SUCCESS  remove-label, remove-triage-label x4, request-docs-review x2
#
# Not one check built, linted, or tested the code. Every "success" is a
# label/docs bot. ci.yml never ran at all (the PR is a fork PR; see ga-4gm3g5
# Layer 3). mpr's ensemble reviewed this PR and split three ways — none of the
# three keyed on the fact that no tests ran, because the deterministic PR STATE
# line above their reasoning said "passing".
#
# So this axis exists to make "was it tested?" answerable without re-reading a
# 16-element array by hand, and to make sure the answer can never be forged into
# a green by a skip.
#
# WHY THIS IS PER-REPO DECLARED AND NOT A NAME HEURISTIC
# -----------------------------------------------------
# The obvious implementation matches check names against /test|spec|suite|e2e/.
# It does not survive contact with this repo. Real gascity test checks are named:
#
#   Integration / packages-core-1-of-4     Contract / acceptance A (bd current)
#   Mac / acceptance (Tier A)              Preflight / unit cover (noncmdgc)
#   cmd/gc process / shard 7 of 12         Worker core phase 2 summary
#
# Almost NONE contain the word "test". A name heuristic reports "tests: not run"
# on a fully-tested PR — a false alarm on essentially every PR, which gets the
# signal ignored within a day. A signal that cries wolf is worse than no signal,
# because this one's whole job is to be believed on the rare PR that needs it.
#
# What makes a check real evidence is not its name; it is that THIS repository
# runs it as a suite that evaluates the code. That is knowable only per-repo,
# which is exactly the shape `generated_artifacts` already uses in
# repo-policy.py: declared per repo, derived from the repo's own CI, empty by
# default, with the undeclared consequence stated honestly rather than guessed.
# Prefix matching follows the existing `known_flake_check_prefixes` convention,
# so sharded names ("... 1 of 12") match one entry.
#
# THE STATES — none of which can fabricate a green
# ------------------------------------------------
#   passed                  >=1 declared evidence check concluded SUCCESS
#   failing                 a declared evidence check failed (tests DID run)
#   pending                 declared evidence checks still in flight
#   not-run-opt-in          every evidence check present is a declared OPT-IN
#                           suite, and all are skipped -> "nobody requested
#                           it", and requesting it is the fix
#   not-run-not-applicable  evidence checks present and all skipped, but at
#                           least one is NOT opt-in -> this repo's ordinary
#                           suites looked at these paths and declined
#   not-run-absent          checks ran, but NOT ONE declared evidence check is
#                           present. This is #4967.
#   none                    the rollup is empty — no checks at all
#   undeclared              this repo declares no evidence checks, so the
#                           question cannot be answered mechanically here
#
# `undeclared` is deliberately NOT "passed" and NOT silence. Per ga-4gm3g5
# NFR-2, ambiguous evidence state is untrusted, not green — the caller says so
# in words rather than implying tests ran.
#
# PRECEDENCE, and the two that are easy to get backwards.
#
# `not-run-absent` is decided BEFORE the opt-in question is asked at all —
# with zero evidence checks present there is nothing to ask it about. That is
# #4967. Note its six skipped "Dispatch requested suite" entries are NOT
# declared as evidence or as opt-in, deliberately: that job is a label
# dispatcher (`if: label == 'needs-mac' || label == 'needs-review-formulas'`),
# so it skips on essentially every label event on every PR. Declaring it would
# fire this signal constantly, which is the death described below.
#
# `not-run-not-applicable` outranks `not-run-opt-in` — MEASURED, and the
# reverse is what this function was first written with. The naive rule ("any
# opt-in suite among the skips -> opt-in") makes not-applicable unreachable the
# moment a repo declares an opt-in prefix at all, because gascity's `Mac / *`
# suites are skipped on EVERY ordinary PR — verified on #5003 / #5576 / #5580,
# each carrying 10 skipped `Mac / *` checks while their Linux suites all ran.
# A docs-only PR would then report "tests: NOT RUN (opt-in suite, never
# requested)": an alarming phrase for the most benign case there is, on most
# such PRs. That is the same false-alarm death the name-heuristic section above
# rejects, arriving by a second road.
#
# So the discriminator is whether a NON-opt-in evidence check is present and
# skipped. If one is, this repo's ordinary suites did look at these paths and
# declined -> not-applicable, the calm phrasing. Only when EVERY evidence check
# present is opt-in is "nobody requested it" both true and actionable.
#
# `pending` outranks `failing`, mirroring mpr_classify_rollup above. Same
# reason: the caller waits and re-asks, so the verdict lands on a finished run.
#
# SCOPE BOUNDARY, deliberate: this does NOT replicate ci.yml's
# path-category -> job mapping (ga-4gm3g5 Mechanism A / ga-oaz41a). That rule
# lives in the gascity repo and would rot silently if copied here. This reads
# only what the rollup reports.
#
# Guarded by tests/test-test-evidence.sh.

# Prefix-match preamble, layered over the shared one. $ev and $optin arrive as
# newline-separated prefix lists; empty lines are dropped so an empty string can
# never match every check name.
_MPR_TEST_EVIDENCE_JQ='
  ($ev    | split("\n") | map(select(length > 0))) as $evp    |
  ($optin | split("\n") | map(select(length > 0))) as $optinp |
  def check_name: (.name // .context // "unnamed");
  def matches($ps): . as $n | any($ps[]?; . as $p | $n | startswith($p));
  [.statusCheckRollup[]?] as $all |
  [$all[] | select(check_name | matches($evp))] as $ev_checks |
'

mpr_test_evidence() {
    # $1: newline-separated evidence-check prefixes (may be empty)
    # $2: newline-separated opt-in-suite prefixes (may be empty)
    # stdin: rollup JSON.
    # stdout: one of the states documented above. Never empty — an empty answer
    # would be compared against "passed" by a caller and silently read as
    # "not green but also not worth mentioning", which is the failure this
    # whole axis exists to remove.
    local out
    out="$(jq -r --arg ev "${1:-}" --arg optin "${2:-}" \
        "$_MPR_ROLLUP_JQ_PREAMBLE$_MPR_TEST_EVIDENCE_JQ"'
      if   ($all | length) == 0     then "none"
      elif ($evp | length) == 0     then "undeclared"
      elif ($ev_checks | length) == 0 then "not-run-absent"
      else
        [$ev_checks[] | rollup_state] as $st |
        if   any($st[]; is_pending) then "pending"
        elif any($st[]; is_failure) then "failing"
        elif any($st[]; . == "SUCCESS" or . == "NEUTRAL") then "passed"
        elif all($st[]; . == "SKIPPED" or . == "CANCELLED") then
          (if any($ev_checks[]; check_name | matches($optinp) | not)
           then "not-run-not-applicable" else "not-run-opt-in" end)
        else "unknown"
        end
      end
    ' 2>/dev/null)" || out=""
    printf '%s\n' "${out:-undeclared}"
}

mpr_test_evidence_detail() {
    # Same args/stdin as mpr_test_evidence. stdout: one line of EVIDENCE for the
    # state — which checks were counted and how they concluded, or when none
    # matched, what did run instead.
    #
    # This line is the reason a reader can disagree with us. The prefix list is
    # a per-repo declaration that can drift behind a CI rename, and when it does,
    # the state alone ("not-run-absent") is indistinguishable from a genuine
    # #4967. Naming the checks makes a stale declaration visible as a stale
    # declaration instead of a false alarm. Same principle as mpr_rollup_counts,
    # which exists because the #5003 hold said "CI is failing" and named nothing.
    local out
    out="$(jq -r --arg ev "${1:-}" --arg optin "${2:-}" \
        "$_MPR_ROLLUP_JQ_PREAMBLE$_MPR_TEST_EVIDENCE_JQ"'
      def census($xs):
        [$xs[] | "\(check_name) [\(rollup_state)]"] | sort | unique
        | (if length > 8 then (.[0:8] + ["+\(length - 8) more"]) else . end)
        | join(", ");
      if ($all | length) == 0 then
        "no checks reported on this head at all"
      elif ($evp | length) == 0 then
        "no test-evidence checks declared for this repo (repo-policy.py test_evidence) — evidence state not mechanically knowable; \($all | length) check(s) present"
      elif ($ev_checks | length) == 0 then
        "0 of \($all | length) check(s) match the declared test-evidence prefixes for this repo; what ran instead: \(census($all))"
      else
        "\($ev_checks | length) of \($all | length) check(s) are declared test evidence: \(census($ev_checks))"
      end
    ' 2>/dev/null)" || out=""
    printf '%s\n' "${out:-evidence detail unavailable}"
}

mpr_test_evidence_phrase() {
    # $1: a state from mpr_test_evidence. stdout: the operator-facing phrase.
    # ONE spelling of these words, shared by the prompts, the SKILL.md output
    # contract and the review artifact — so "tests: not run (opt-in, not
    # requested)" reads identically wherever it surfaces and can be grepped for.
    case "${1:-}" in
        passed)                 printf 'tests: passed\n' ;;
        failing)                printf 'tests: FAILING\n' ;;
        pending)                printf 'tests: still running\n' ;;
        not-run-opt-in)         printf 'tests: NOT RUN (opt-in suite, never requested)\n' ;;
        not-run-not-applicable) printf 'tests: not run (not applicable to this diff)\n' ;;
        not-run-absent)         printf 'tests: NOT RUN (no test suite executed on this head)\n' ;;
        none)                   printf 'tests: NOT RUN (no checks reported at all)\n' ;;
        undeclared)             printf 'tests: unknown (repo declares no test-evidence checks)\n' ;;
        *)                      printf 'tests: unknown\n' ;;
    esac
}
