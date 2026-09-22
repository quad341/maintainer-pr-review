#!/usr/bin/env bash
#
# test-codeql-veto.sh — exercise the deterministic post-synthesis CodeQL
# veto that records codeql.veto_applied (but does NOT rewrite the category)
# when the precheck reports open code-scanning alerts on the merge ref, and
# the run-pr.sh routing that turns that recorded veto into a HUMAN-HOLD.
#
# History: the veto originally FLIPPED fix-merge/auto-merge/cherry-pick to
# request-changes and posted a contributor-facing override note (gm-4als58).
# That silently manufactured a request-changes synthesis never picked, which
# violates the no-silent-override principle (gm-jqhba5). gm-5r46go changed it
# so review-pr.sh only RECORDS the veto (codeql.veto_applied / veto_reason)
# and preserves synthesis's category; run-pr.sh then routes the recorded veto
# to escalate_to_human_hold instead of publishing request-changes.
#
# We don't run the full review-pr.sh pipeline (it depends on claude-fallback,
# qwen, codex, etc.). Instead we mirror the guard logic in a subshell and
# contract-check the real scripts for the expected shape. If review-pr.sh or
# run-pr.sh ever changes the guard, this test should fail.
#
# ga-nlpq9q then narrowed WHAT TRIGGERS the veto. `code-scanning/alerts` is a
# REPO-wide feed, so keying on the raw open count vetoed every PR forever:
# measured live 2026-08-19, 6 of the 8 open gascity PRs carried the same 4
# govulncheck advisories against `go.mod` on their merge ref and not one of
# them touched go.mod. The gate now fires on the IN-SCOPE count (the alert's
# path is one of this PR's changed files), with GC_MPR_CODEQL_VETO_SCOPE as
# the rollback. The cases below pin BOTH directions — a repo-scoped alert must
# not veto, an in-diff alert still must — because a change of this shape can
# be "fixed" by simply never vetoing, and that failure is invisible.
#
# Beads: ga-nlpq9q (scoping), gm-5r46go (record-don't-flip), gm-jqhba5
# (principle), gm-4als58 (origin).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
STACK_REVIEW="$PACK_DIR/commands/stack-review.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
PRECHECK="$PACK_DIR/scripts/codeql-precheck.sh"
QUEUE="$PACK_DIR/scripts/order-review-queue.py"
VETO_LIB="$PACK_DIR/scripts/post-synthesis-veto-lib.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# --- assert the guard exists, with the expected shape, in the shared lib ---
# This is a contract-level check: the guard touches the CodeQL veto vars and
# review-pr.sh preserves SYNTHESIS_CATEGORY_RAW. Crucially, after gm-5r46go it
# must NOT flip the category to request-changes. If someone reintroduces the
# silent flip — or removes the veto-recording vars — this test fails.
#
# gm-moc1cj moved the guard itself out of review-pr.sh into
# post-synthesis-veto-lib.sh, sourced by BOTH review-pr.sh (its own per-PR
# path) and stack-review.sh (per stack member) — see case_guard_is_present
# below for the shared-lib checks and case_stack_review_calls_the_guard for
# the regression guard on the bug this fixed.
case_guard_is_present() {
    local missing=()
    grep -q 'CODEQL_VETO_APPLIED' "$VETO_LIB" || missing+=("CODEQL_VETO_APPLIED")
    grep -q 'CODEQL_VETO_REASON'  "$VETO_LIB" || missing+=("CODEQL_VETO_REASON")
    grep -q 'CODEQL_OPEN_ALERTS'  "$VETO_LIB" || missing+=("CODEQL_OPEN_ALERTS")
    grep -q 'codeql-precheck.sh'  "$REVIEW_PR" || missing+=("codeql-precheck.sh call")
    grep -q 'SYNTHESIS_CATEGORY_RAW' "$REVIEW_PR" || missing+=("SYNTHESIS_CATEGORY_RAW")
    # ga-nlpq9q: the scoped inputs and the rollback knob.
    grep -q 'CODEQL_IN_SCOPE_ALERTS' "$VETO_LIB" || missing+=("CODEQL_IN_SCOPE_ALERTS")
    grep -q 'CODEQL_CHANGED_FILES_STATUS' "$VETO_LIB" || missing+=("CODEQL_CHANGED_FILES_STATUS")
    grep -q 'GC_MPR_CODEQL_VETO_SCOPE' "$VETO_LIB" || missing+=("GC_MPR_CODEQL_VETO_SCOPE")
    # gm-k79i1u: the baseline half of the gate.
    grep -q 'CODEQL_NET_NEW_ALERTS' "$VETO_LIB" || missing+=("CODEQL_NET_NEW_ALERTS")
    grep -q 'CODEQL_BASE_STATUS'    "$VETO_LIB" || missing+=("CODEQL_BASE_STATUS")
    grep -q 'CODEQL_BASE_REF'       "$VETO_LIB" || missing+=("CODEQL_BASE_REF")
    # gm-vqxs0m FIX3: the staleness signal. FIX2 (source-naming) added no new
    # variable — it's pinned by the reason-content cases below instead.
    grep -q 'CODEQL_NEWEST_ALERT_UPDATE' "$VETO_LIB" || missing+=("CODEQL_NEWEST_ALERT_UPDATE")
    # gm-moc1cj: review-pr.sh must source the shared lib and actually call
    # into it, rather than carrying its own copy of the guard again.
    grep -q 'post-synthesis-veto-lib.sh' "$REVIEW_PR" || missing+=("review-pr.sh sources the veto lib")
    grep -q 'mpr_codeql_veto' "$REVIEW_PR" || missing+=("review-pr.sh calls mpr_codeql_veto")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "guard_is_present" "missing: ${missing[*]}"
        return
    fi
    record_pass "guard_is_present"
}

# --- gm-moc1cj: stack-review.sh must call the SAME guard, per member --------
# Before this fix, stack-review.sh's per-member patch loop had ZERO
# codeql/veto/docs_render references anywhere in the file — every
# stack-reviewed PR's .codeql.veto_applied / .docs_render.veto_applied read
# false unconditionally (jq `// false`), regardless of that PR's own
# already-on-disk precheck artifacts, because the intake-only short-circuit
# every stack member takes exits long before review-pr.sh's own guard call
# site. This is the structural regression guard: assert stack-review.sh
# sources the same lib and calls the same two functions review-pr.sh calls,
# so this can't silently regress back to "only computed on the non-stack
# path" without a named test failure.
case_stack_review_calls_the_guard() {
    local missing=()
    grep -q 'post-synthesis-veto-lib.sh' "$STACK_REVIEW" || missing+=("stack-review.sh sources the veto lib")
    grep -q 'mpr_codeql_veto'       "$STACK_REVIEW" || missing+=("stack-review.sh calls mpr_codeql_veto")
    grep -q 'mpr_docs_render_veto'  "$STACK_REVIEW" || missing+=("stack-review.sh calls mpr_docs_render_veto")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "stack_review_calls_the_guard" "gm-moc1cj regression: ${missing[*]}"
        return
    fi
    record_pass "stack_review_calls_the_guard"
}

# --- assert review-pr.sh no longer flips the category to request-changes ---
# gm-5r46go regression guard: the veto must NOT contain a
# CATEGORY="request-changes" assignment. The only sanctioned non-merge path
# (besides synthesis itself picking request-changes) is the run-pr.sh
# human-hold escalation.
case_review_pr_does_not_flip_category() {
    local f
    for f in "$REVIEW_PR" "$VETO_LIB"; do
        if grep -q 'CATEGORY="request-changes"' "$f"; then
            record_fail "review_pr_does_not_flip_category" \
                "$f still assigns CATEGORY=\"request-changes\" — silent override reintroduced (gm-5r46go/gm-jqhba5)"
            return
        fi
    done
    record_pass "review_pr_does_not_flip_category"
}

# --- assert run-pr.sh routes a recorded CodeQL veto to human-hold ---
# Contract check on run-pr.sh: it must read codeql.veto_applied from
# review-decision.json and call escalate_to_human_hold (not publish a
# request-changes review).
case_run_pr_routes_veto_to_human_hold() {
    local missing=()
    grep -q '\.codeql\.veto_applied' "$RUN_PR" || missing+=("read of .codeql.veto_applied")
    grep -Eq 'escalate_to_human_hold ["'\'']CodeQL veto' "$RUN_PR" \
        || missing+=("escalate_to_human_hold \"CodeQL veto ...\" call")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "run_pr_routes_veto_to_human_hold" \
            "missing markers in run-pr.sh: ${missing[*]}"
        return
    fi
    record_pass "run_pr_routes_veto_to_human_hold"
}

# --- guard execution (NOT a mirror) ---
#
# This used to be a hand-written COPY of the guard block from review-pr.sh,
# carrying the instruction "if the guard logic there changes, copy the new
# version here." gm-k79i1u is what that instruction costs: the baseline change
# edited the real guard, nobody updated the copy, and all six behavioural veto
# cases kept passing while asserting the behaviour of code that no longer
# shipped. Green, and blind. A test that cannot see the code it names is worse
# than no test, because it manufactures confidence in exactly the gate whose
# last outage was invisible for the same reason.
#
# gm-moc1cj went further: the guard is no longer even embedded in
# review-pr.sh to extract FROM. It lives as mpr_codeql_veto() in
# post-synthesis-veto-lib.sh, sourced directly here — the exact same function
# review-pr.sh and stack-review.sh both call. There is no copy anywhere left
# to drift from.
# shellcheck source=../scripts/post-synthesis-veto-lib.sh
. "$VETO_LIB"

# Args: category, codeql_status, open_alerts, in_scope_alerts,
#       [changed_files_status=ok], [veto_scope=<the guard's own default>],
#       [net_new_alerts=<in_scope_alerts>], [base_status=ok],
#       [base_ref=refs/heads/main], [newest_alert_update=<empty>]
# Output: "CATEGORY|CODEQL_VETO_APPLIED|CODEQL_VETO_REASON" — the category is
# PRESERVED in every case (gm-5r46go); only the flag and reason move.
#
# Builds a fixture codeql-alerts.json in a fresh run_dir and calls the real
# mpr_codeql_veto against it — the function's actual call shape (run_dir,
# category), not a hand-set bag of CODEQL_* variables. Every field below is
# written into the fixture with --arg (always a JSON string); mpr_codeql_veto
# reads each with plain `jq -r`, which flattens a present string or number
# field identically, so this reproduces every case's exact original meaning
# even though the delivery mechanism (a fixture file, not pre-set variables)
# changed.
run_guard() (
    set -uo pipefail
    local category="$1"
    local codeql_status="$2"
    local codeql_open_alerts="$3"
    local codeql_in_scope_alerts="$4"
    local changed_files_status="${5:-ok}"
    # An EMPTY scope arg leaves GC_MPR_CODEQL_VETO_SCOPE unset, so the guard's
    # own default applies and the suite pins the SHIPPED default rather than
    # whichever value the test happened to pick. That is deliberate: the last
    # two defects in this gate were both changes of default.
    if [[ -n "${6:-}" ]]; then
        GC_MPR_CODEQL_VETO_SCOPE="$6"
    else
        unset GC_MPR_CODEQL_VETO_SCOPE 2>/dev/null || true
    fi
    # net_new defaults to in_scope — i.e. "the baseline subtracted nothing",
    # which is precisely the pre-gm-k79i1u world. That is what lets every case
    # written before the baseline keep its exact original meaning under the new
    # default instead of being silently re-pointed at a different assertion.
    local net_new_alerts="${7:-$codeql_in_scope_alerts}"
    local base_status="${8:-ok}"
    local base_ref="${9:-refs/heads/main}"
    # gm-vqxs0m FIX3: empty by default, matching a precheck that found nothing
    # to date (or a legacy artifact from before this field existed) — every
    # case written before this field keeps its exact original meaning (no
    # staleness clause) unless a case opts in.
    local newest_alert_update="${10:-}"

    local run_dir
    run_dir="$(mpr_test_tmpdir veto-guard-run)"
    jq -n \
        --arg status "$codeql_status" \
        --arg open "$codeql_open_alerts" \
        --arg in_scope "$codeql_in_scope_alerts" \
        --arg changed_files_status "$changed_files_status" \
        --arg net_new "$net_new_alerts" \
        --arg base_status "$base_status" \
        --arg base_ref "$base_ref" \
        --arg newest_alert_update "$newest_alert_update" \
        '{
            status: $status,
            open_alert_count: $open,
            in_scope_alert_count: $in_scope,
            changed_files_status: $changed_files_status,
            net_new_alert_count: $net_new,
            base_status: $base_status,
            base_ref: $base_ref,
            newest_alert_update: $newest_alert_update
        }' > "$run_dir/codeql-alerts.json"

    # The guard logs to stderr. Route it to a file when the caller asks, so the
    # suite output stays readable AND the log lines stay assertable — they are
    # the only evidence for "a typo'd knob did not silently disable the gate".
    mpr_codeql_veto "$run_dir" "$category" 2>>"${GUARD_STDERR_LOG:-/dev/null}"

    printf '%s|%s|%s\n' "$category" "$CODEQL_VETO_APPLIED" "$CODEQL_VETO_REASON"
)

# Most cases only care about the first two fields.
guard_verdict() { run_guard "$@" | cut -d'|' -f1,2; }

case_veto_fires_on_fix_merge() {
    # Veto is RECORDED (flag=true) but the category is PRESERVED — run-pr.sh
    # turns the recorded veto into a human-hold; review-pr no longer flips it.
    local out
    out="$(guard_verdict fix-merge ok 1 1)"
    if [[ "$out" != "fix-merge|true" ]]; then
        record_fail "veto_fires_on_fix_merge" "expected fix-merge|true (category preserved, veto recorded), got '$out'"
        return
    fi
    record_pass "veto_fires_on_fix_merge"
}

case_veto_fires_on_auto_merge() {
    local out
    out="$(guard_verdict auto-merge ok 3 3)"
    if [[ "$out" != "auto-merge|true" ]]; then
        record_fail "veto_fires_on_auto_merge" "expected auto-merge|true (category preserved, veto recorded), got '$out'"
        return
    fi
    record_pass "veto_fires_on_auto_merge"
}

case_veto_fires_on_cherry_pick() {
    local out
    out="$(guard_verdict cherry-pick ok 1 1)"
    if [[ "$out" != "cherry-pick|true" ]]; then
        record_fail "veto_fires_on_cherry_pick" "expected cherry-pick|true (category preserved, veto recorded), got '$out'"
        return
    fi
    record_pass "veto_fires_on_cherry_pick"
}

case_no_veto_when_zero_alerts() {
    local out
    out="$(guard_verdict fix-merge ok 0 0)"
    if [[ "$out" != "fix-merge|false" ]]; then
        record_fail "no_veto_when_zero_alerts" "expected fix-merge|false, got '$out'"
        return
    fi
    record_pass "no_veto_when_zero_alerts"
}

case_no_veto_when_unavailable() {
    # When the API returned unavailable/error, we don't veto — the synthesis
    # might still be right, and we don't want to over-block on tooling
    # outages. The synthesis prompt is responsible for not classifying
    # the CodeQL aggregate as zombie without ground-truth; this is a
    # defense-in-depth, not the only line.
    local out
    out="$(guard_verdict fix-merge unavailable null null)"
    if [[ "$out" != "fix-merge|false" ]]; then
        record_fail "no_veto_when_unavailable" "expected fix-merge|false, got '$out'"
        return
    fi
    record_pass "no_veto_when_unavailable"
}

case_no_veto_when_request_changes() {
    # request-changes and close-superseded already don't merge, so the
    # guard should leave them alone (no veto flag, no change).
    local out
    out="$(guard_verdict request-changes ok 5 5)"
    if [[ "$out" != "request-changes|false" ]]; then
        record_fail "no_veto_when_request_changes" "expected request-changes|false, got '$out'"
        return
    fi
    record_pass "no_veto_when_request_changes"
}

# ---------------------------------------------------------------------------
# ga-nlpq9q — the scope axis
# ---------------------------------------------------------------------------

# --- THE regression case ---
# Open alerts on the ref, none of them about a file this PR changed. Before
# ga-nlpq9q this was a veto, and it was the state of nearly every PR in the
# repo. If this case ever goes back to true, the pack is back to holding every
# PR forever, and every individual hold will look correct.
case_no_veto_when_alerts_out_of_scope() {
    local out
    out="$(guard_verdict fix-merge ok 4 0)"
    if [[ "$out" != "fix-merge|false" ]]; then
        record_fail "no_veto_when_alerts_out_of_scope" \
            "4 open alerts, 0 in this PR's diff must NOT veto (the ga-nlpq9q outage); got '$out'"
        return
    fi
    record_pass "no_veto_when_alerts_out_of_scope"
}

# --- the other direction: scoping must not become "never veto" ---
# A subset in scope still holds. This is the half a lazy fix would drop, and
# dropping it would be silent — nothing fails when a gate stops gating.
case_veto_when_subset_in_scope() {
    local out
    out="$(guard_verdict auto-merge ok 66 1)"
    if [[ "$out" != "auto-merge|true" ]]; then
        record_fail "veto_when_subset_in_scope" \
            "1 of 66 alerts inside the diff must still veto; got '$out'"
        return
    fi
    record_pass "veto_when_subset_in_scope"
}

# --- FR4: the reason names BOTH counts ---
# A human clearing the hold reads this against the repo's alerts tab, which
# shows a third and larger number. A reason carrying one count leaves them
# reconciling figures that cannot match.
case_reason_reports_both_counts() {
    # Three DISTINCT numbers on purpose: net-new 2, in-scope 5, total 66. With
    # any two of them equal a reason that conflated a pair would still read
    # correctly, and the human clearing this hold is reconciling it against the
    # repo's alerts tab — which shows a fourth, larger figure again.
    local out reason
    out="$(run_guard fix-merge ok 66 5 ok "" 2)"
    reason="$(cut -d'|' -f3- <<<"$out")"
    local missing=()
    [[ "$reason" == *"2 of 5"*        ]] || missing+=("net-new of in-scope ('2 of 5')")
    [[ "$reason" == *"66"*            ]] || missing+=("the repo-ref total (66)")
    [[ "$reason" == *"refs/heads/main"* ]] || missing+=("the base ref it was compared against")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "reason_reports_both_counts" \
            "veto reason must carry ${missing[*]}; got '$reason'"
        return
    fi
    record_pass "reason_reports_both_counts"
}

# ---------------------------------------------------------------------------
# gm-vqxs0m — source-naming (FIX2) and staleness (FIX3)
# ---------------------------------------------------------------------------

# --- FIX2: the reason always names its source ---
# `gh pr checks` / statusCheckRollup judges only the latest CI run; this gate
# reads the cumulative code-scanning/alerts feed for the merge ref instead —
# a PR can show a passing CodeQL check and still be held on this. Every fired
# veto must say so, or "checks are green but this is held" reads as a bug
# instead of two different signals being reconciled.
case_veto_names_its_source() {
    local out reason
    out="$(run_guard fix-merge ok 1 1)"
    reason="$(cut -d'|' -f3- <<<"$out")"
    if [[ "$reason" != *"code-scanning/alerts API on the merge ref"* ]]; then
        record_fail "veto_names_its_source" \
            "a fired veto's reason must name the code-scanning/alerts API as its source, independent of CI check status; got '$reason'"
        return
    fi
    record_pass "veto_names_its_source"
}

# --- FIX3: the reason carries the alert data's own staleness, when known ---
# Measured 2026-09-01: merge-ref analysis lags 5-17 days behind "now", varying
# per ref. A notice that omits this reads as more current than the data
# actually is.
case_veto_reports_staleness_when_known() {
    local out reason
    out="$(run_guard fix-merge ok 1 1 ok "" "" ok refs/heads/main 2026-08-20T12:00:00Z)"
    reason="$(cut -d'|' -f3- <<<"$out")"
    if [[ "$reason" != *"alert data last updated 2026-08-20T12:00:00Z"* ]]; then
        record_fail "veto_reports_staleness_when_known" \
            "reason must carry the newest alert's updated_at when the precheck supplied one; got '$reason'"
        return
    fi
    record_pass "veto_reports_staleness_when_known"
}

# --- FIX3, the other direction: silence beats a broken-looking clause ---
# No 10th arg -> CODEQL_NEWEST_ALERT_UPDATE defaults to empty (a legacy
# artifact predating this field, or a ref the precheck genuinely found no
# alerts on) — the clause must be absent entirely, not present-but-empty, or
# "alert data last updated " with nothing after it reads as a truncated
# notice rather than an intentional omission.
case_veto_omits_staleness_when_unknown() {
    local out reason
    out="$(run_guard fix-merge ok 1 1)"
    reason="$(cut -d'|' -f3- <<<"$out")"
    if [[ -z "$reason" ]]; then
        record_fail "veto_omits_staleness_when_unknown" "run_guard produced no reason at all — assertion below would be vacuous"
        return
    fi
    if [[ "$reason" == *"alert data last updated"* ]]; then
        record_fail "veto_omits_staleness_when_unknown" \
            "reason must omit the staleness clause entirely when no newest-update value is known; got '$reason'"
        return
    fi
    record_pass "veto_omits_staleness_when_unknown"
}

# --- fail-safe: an unknown changed-file set behaves like the old gate ---
# The precheck marks every alert in scope when it cannot establish the diff, so
# the guard sees in_scope == open and holds. The reason must SAY the scoping
# degraded, or the hold looks like a genuine in-diff finding.
case_failsafe_when_scope_unknown() {
    local out verdict reason
    out="$(run_guard fix-merge ok 4 4 error)"
    verdict="$(cut -d'|' -f1,2 <<<"$out")"
    reason="$(cut -d'|' -f3- <<<"$out")"
    if [[ "$verdict" != "fix-merge|true" ]]; then
        record_fail "failsafe_when_scope_unknown" \
            "an unknown changed-file set must fall back to vetoing; got '$verdict'"
        return
    fi
    if [[ "$reason" != *"scoping unavailable"* ]]; then
        record_fail "failsafe_when_scope_unknown" \
            "the degraded-scope hold must say so in its reason; got '$reason'"
        return
    fi
    record_pass "failsafe_when_scope_unknown"
}

# --- the rollback knob ---
case_repo_wide_scope_restores_old_behavior() {
    local out
    out="$(guard_verdict fix-merge ok 4 0 ok repo-wide)"
    if [[ "$out" != "fix-merge|true" ]]; then
        record_fail "repo_wide_scope_restores_old_behavior" \
            "GC_MPR_CODEQL_VETO_SCOPE=repo-wide must veto on the total; got '$out'"
        return
    fi
    record_pass "repo_wide_scope_restores_old_behavior"
}

# --- an unknown knob value takes the default, it does not disable the gate ---
# A typo'd env var must not silently turn a security gate off, and must not
# silently restore the outage either.
case_unknown_scope_falls_back_to_default() {
    local out
    out="$(guard_verdict fix-merge ok 4 0 ok chnaged-files)"
    if [[ "$out" != "fix-merge|false" ]]; then
        record_fail "unknown_scope_falls_back_to_default" \
            "an unrecognized scope must behave as the default (net-new); got '$out'"
        return
    fi
    out="$(guard_verdict fix-merge ok 4 4 ok chnaged-files)"
    if [[ "$out" != "fix-merge|true" ]]; then
        record_fail "unknown_scope_falls_back_to_default" \
            "an unrecognized scope must still veto an in-scope alert; got '$out'"
        return
    fi
    record_pass "unknown_scope_falls_back_to_default"
}

# --- a pre-ga-nlpq9q artifact degrades to no-veto, not to a wrong veto ---
# Run dirs written before this change have no in_scope_alert_count, so the read
# defaults to -1. That must fail the numeric test rather than be compared as a
# number.
case_legacy_artifact_degrades_safely() {
    local out
    out="$(guard_verdict fix-merge ok 4 -1)"
    if [[ "$out" != "fix-merge|false" ]]; then
        record_fail "legacy_artifact_degrades_safely" \
            "an absent in_scope count (-1) must not veto; got '$out'"
        return
    fi
    record_pass "legacy_artifact_degrades_safely"
}

# --- the seam between the two files ---
# post-synthesis-veto-lib.sh (gm-moc1cj: formerly this same code inline in
# review-pr.sh) reads codeql-alerts.json with `jq ... // <default>` on every
# field, so a renamed or misspelled key does NOT error — it silently resolves
# to the default and the gate quietly stops firing. Run the real precheck and
# assert every field the lib reads is a field the precheck emits.
case_review_pr_reads_only_emitted_fields() {
    local bin_dir out emitted
    bin_dir="$(mpr_test_tmpdir veto-seam)"
    ln -s "$TEST_DIR/lib/fake-gh.sh" "$bin_dir/gh"
    out="$(
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$bin_dir/log" \
        FAKE_GH_CODEQL_STATUS=200 \
        FAKE_GH_CODEQL_BODY='[{"number":1,"rule":{"id":"r"},"tool":{"name":"CodeQL"},"most_recent_instance":{"location":{"path":"a.go"}},"state":"open"}]' \
        FAKE_GH_PR_FILES='[{"filename":"a.go"}]' \
        "$PRECHECK" test-owner/test-repo 1
    )"
    emitted="$(jq -r 'keys[]' <<<"$out" 2>/dev/null | sort -u)"
    if [[ -z "$emitted" ]]; then
        record_fail "review_pr_reads_only_emitted_fields" "precheck emitted no parseable JSON: $out"
        return
    fi
    local missing=() field
    while read -r field; do
        [[ -n "$field" ]] || continue
        grep -qx -- "$field" <<<"$emitted" || missing+=("$field")
    done < <(grep 'codeql-alerts\.json' "$VETO_LIB" \
             | grep -o "jq[^']*'\.[a-z_]\+" \
             | sed "s/.*'\.//" | sort -u)
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "review_pr_reads_only_emitted_fields" \
            "post-synthesis-veto-lib.sh reads field(s) the precheck never emits: ${missing[*]} (emitted: $(tr '\n' ' ' <<<"$emitted"))"
        return
    fi
    # And the fields the CodeQL-veto beads added must actually be among them,
    # so the check above cannot pass by both sides having quietly dropped one
    # together: ga-nlpq9q added the first two, gm-k79i1u the next three,
    # gm-vqxs0m the last (FIX3's staleness signal).
    local f
    for f in in_scope_alert_count changed_files_status \
             net_new_alert_count base_status base_ref \
             newest_alert_update; do
        grep -qx -- "$f" <<<"$emitted" || {
            record_fail "review_pr_reads_only_emitted_fields" "precheck no longer emits $f"
            return
        }
        grep -q "$f" "$VETO_LIB" || {
            record_fail "review_pr_reads_only_emitted_fields" "post-synthesis-veto-lib.sh no longer reads $f"
            return
        }
    done
    record_pass "review_pr_reads_only_emitted_fields"
}

# --- the hold must be DRAINABLE, not just correctly applied (gm-ackexu) ---
# A veto that is right and a veto that can never be lifted are the same thing to
# a contributor. review-pr.sh records the vetoing alert set into
# review-decision.json; order-review-queue.py reads it back to decide when a
# held PR is due again. Measured on the live queue 2026-08-19, BEFORE that
# existed: 17 open PRs held terminally with nothing able to re-queue them.
#
# This asserts the RECORDING side only — the seam this file owns. The drain
# behaviour itself is Python and is pinned where the module harness lives, in
# tests/test-queue-rederive.sh § 5 (both directions, the backfill, the
# fail-safe). gm-ackexu named this file as the natural home; the cases went
# where they can actually import the module, and this check is the pointer.
case_veto_records_a_drainable_condition() {
    local missing=()
    # The alert NUMBER is what the queue matches against the repo's open set, so
    # a normalization that stopped emitting it would silently make every hold
    # permanent again — with no test failing anywhere near this file.
    grep -q 'number: .number' "$PRECHECK" || missing+=("precheck emits alerts[].number")
    grep -q 'veto_applied' "$REVIEW_PR"   || missing+=("review-pr records codeql.veto_applied")
    grep -q 'codeql_hold_from_decision' "$QUEUE" || missing+=("queue reads the recorded hold")
    grep -q 'codeql_hold_stale'         "$QUEUE" || missing+=("queue has the staleness predicate")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "veto_records_a_drainable_condition" \
            "the veto->drain seam is broken: ${missing[*]}"
        return
    fi
    # And the field the queue keys on must actually appear in a real precheck
    # emission, not just in the source.
    local bin_dir out
    bin_dir="$(mpr_test_tmpdir veto-drain)"
    ln -s "$TEST_DIR/lib/fake-gh.sh" "$bin_dir/gh"
    out="$(
        PATH="$bin_dir:$PATH" FAKE_GH_LOG="$bin_dir/log" \
        FAKE_GH_CODEQL_STATUS=200 \
        FAKE_GH_CODEQL_BODY='[{"number":316,"rule":{"id":"r"},"tool":{"name":"govulncheck"},"most_recent_instance":{"location":{"path":"go.mod"}},"state":"open"}]' \
        FAKE_GH_PR_FILES='[{"filename":"go.mod"}]' \
        "$PRECHECK" test-owner/test-repo 1
    )"
    if [[ "$(jq -r '.alerts[0].number' <<<"$out" 2>/dev/null)" != "316" ]]; then
        record_fail "veto_records_a_drainable_condition" \
            "precheck output carries no usable alerts[].number: $out"
        return
    fi
    record_pass "veto_records_a_drainable_condition"
}


# ---------------------------------------------------------------------------
# gm-k79i1u — the baseline. Scoping said WHICH alerts are about this diff; it
# could not say whether this diff CAUSED them.
# ---------------------------------------------------------------------------

# --- THE bead's case: a dependency PR inherits the manifest's advisories -----
# govulncheck files against go.mod, so any bump scopes in every advisory
# already open on it. Four in scope, none introduced. Before the baseline this
# vetoed, and did so for every dependency PR forever — the same structural
# always-on hold ga-nlpq9q fixed one layer up.
case_net_new_default_ignores_preexisting() {
    local out
    out="$(guard_verdict fix-merge ok 66 4 ok "" 0)"
    if [[ "$out" != "fix-merge|false" ]]; then
        record_fail "net_new_default_ignores_preexisting" \
            "4 in-diff alerts that are all pre-existing on the base ref must NOT veto; got '$out'"
        return
    fi
    record_pass "net_new_default_ignores_preexisting"
}

# --- and the half a lazy fix would drop: a NEW finding must still veto ------
# The whole risk of subtracting a baseline is subtracting too much. A bump that
# pulls in a fifth advisory is exactly what this gate exists for.
case_veto_fires_on_net_new_alert() {
    local out
    out="$(guard_verdict fix-merge ok 66 5 ok "" 1)"
    if [[ "$out" != "fix-merge|true" ]]; then
        record_fail "veto_fires_on_net_new_alert" \
            "an in-diff alert absent from the base ref must still veto; got '$out'"
        return
    fi
    record_pass "veto_fires_on_net_new_alert"
}

# --- the middle rung of the rollback ladder still exists --------------------
case_changed_files_scope_restores_prebaseline() {
    local out
    out="$(guard_verdict fix-merge ok 66 4 ok changed-files 0)"
    if [[ "$out" != "fix-merge|true" ]]; then
        record_fail "changed_files_scope_restores_prebaseline" \
            "GC_MPR_CODEQL_VETO_SCOPE=changed-files must veto on the in-scope count regardless of the baseline; got '$out'"
        return
    fi
    record_pass "changed_files_scope_restores_prebaseline"
}

# --- fail-safe: an unreadable baseline holds, and SAYS it could not compare --
# The direction matters more than the verdict. A gate that silently treats
# "could not read the base branch" as "nothing was pre-existing" would pass
# every alert the moment the API blips.
case_failsafe_when_baseline_unknown() {
    local out verdict reason
    out="$(run_guard fix-merge ok 66 4 ok "" 4 error)"
    verdict="$(cut -d'|' -f1,2 <<<"$out")"
    reason="$(cut -d'|' -f3- <<<"$out")"
    if [[ "$verdict" != "fix-merge|true" ]]; then
        record_fail "failsafe_when_baseline_unknown" \
            "an unreadable baseline must fall back to vetoing; got '$verdict'"
        return
    fi
    if [[ "$reason" != *"baseline comparison unavailable"* ]]; then
        record_fail "failsafe_when_baseline_unknown" \
            "the degraded-baseline hold must say so in its reason, or it reads as a genuine introduced finding; got '$reason'"
        return
    fi
    record_pass "failsafe_when_baseline_unknown"
}

# --- an artifact from between ga-nlpq9q and gm-k79i1u degrades to no-veto ----
# It has in_scope_alert_count but no net_new_alert_count, so the read defaults
# to -1. Same rule as the pre-ga-nlpq9q case above: old artifacts degrade to
# no-veto, never to a wrong veto. The re-derive tier (gm-ackexu) hashes both
# veto sources, so such a run re-derives under the new rule rather than sitting
# on a stale verdict.
case_prebaseline_artifact_degrades_safely() {
    local out
    out="$(guard_verdict fix-merge ok 66 4 ok "" -1)"
    if [[ "$out" != "fix-merge|false" ]]; then
        record_fail "prebaseline_artifact_degrades_safely" \
            "an absent net_new count (-1) must not veto; got '$out'"
        return
    fi
    record_pass "prebaseline_artifact_degrades_safely"
}

# --- a typo'd knob must be AUDIBLE, not just safe ---------------------------
# The doc promises an unrecognized value "logs to stderr and takes the
# default". The taking-the-default half was pinned; the logging half never was,
# and a silent fallback is how you run for weeks on a scope you did not choose.
case_unknown_scope_warns_on_stderr() {
    local log
    log="$(mpr_test_tmpdir veto-stderr)/log"
    GUARD_STDERR_LOG="$log" run_guard fix-merge ok 66 4 ok chnaged-files 4 >/dev/null
    if ! grep -q 'is not a known scope' "$log" 2>/dev/null; then
        record_fail "unknown_scope_warns_on_stderr" \
            "an unrecognized scope must name itself on stderr; log was: $(cat "$log" 2>/dev/null)"
        return
    fi
    record_pass "unknown_scope_warns_on_stderr"
}

# --- the harness itself: the guard is EXTRACTED, never mirrored -------------
# This is the case that would have caught gm-k79i1u's test blindness. gm-moc1cj
# replaced sentinel-extraction with sourcing the real lib directly — so the
# equivalent check here is that mpr_codeql_veto is actually DEFINED after
# sourcing $VETO_LIB (not a stale copy, not silently missing because the
# source line above failed) and that its body is the real, load-bearing guard
# rather than an empty or gutted stand-in. If this ever goes vacant, every
# behavioural case above is exercising nothing.
case_guard_is_extracted_not_mirrored() {
    local missing=() body
    body="$(declare -f mpr_codeql_veto 2>/dev/null)"
    [[ -n "$body" ]] || missing+=("mpr_codeql_veto defined after sourcing $VETO_LIB")
    grep -q 'CODEQL_VETO_APPLIED' <<<"$body" || missing+=("the veto flag")
    grep -q 'net-new'             <<<"$body" || missing+=("the net-new rung")
    grep -q 'changed-files'       <<<"$body" || missing+=("the changed-files rung")
    grep -q 'repo-wide'           <<<"$body" || missing+=("the repo-wide rung")
    if [[ ${#missing[@]} -gt 0 ]]; then
        record_fail "guard_is_extracted_not_mirrored" \
            "sourced lib is missing: ${missing[*]} — the behavioural cases in this file are vacuous until this passes"
        return
    fi
    record_pass "guard_is_extracted_not_mirrored"
}

case_guard_is_present
case_stack_review_calls_the_guard
case_review_pr_does_not_flip_category
case_run_pr_routes_veto_to_human_hold
case_veto_fires_on_fix_merge
case_veto_fires_on_auto_merge
case_veto_fires_on_cherry_pick
case_no_veto_when_zero_alerts
case_no_veto_when_unavailable
case_no_veto_when_request_changes
case_no_veto_when_alerts_out_of_scope
case_veto_when_subset_in_scope
case_reason_reports_both_counts
case_veto_names_its_source
case_veto_reports_staleness_when_known
case_veto_omits_staleness_when_unknown
case_failsafe_when_scope_unknown
case_repo_wide_scope_restores_old_behavior
case_unknown_scope_falls_back_to_default
case_legacy_artifact_degrades_safely
case_net_new_default_ignores_preexisting
case_veto_fires_on_net_new_alert
case_changed_files_scope_restores_prebaseline
case_failsafe_when_baseline_unknown
case_prebaseline_artifact_degrades_safely
case_unknown_scope_warns_on_stderr
case_guard_is_extracted_not_mirrored
case_review_pr_reads_only_emitted_fields
case_veto_records_a_drainable_condition

echo
echo "codeql-veto tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
