#!/usr/bin/env bash
#
# fake-gh.sh — minimal `gh` shim driven by env vars. Place on PATH as `gh`.
#
# Recognized env vars:
#   FAKE_GH_LOG          path to append invocations (one line per call)
#   FAKE_GH_PR_STATE     return value for `gh pr view --json state ...`        (default: OPEN)
#   FAKE_GH_CI_STATE     CI verdict to represent for `gh pr view --json
#                        statusCheckRollup ...`                        (default: passing)
#                        Accepts a shorthand word (passing|failing|pending|
#                        none|unknown), a bare conclusion token (TIMED_OUT,
#                        ACTION_REQUIRED, ...), or RAW rollup JSON (leading `{`
#                        or `[`) which is passed through verbatim. The shim
#                        emits real statusCheckRollup JSON, so the production
#                        classifier in scripts/ci-state-lib.sh actually runs
#                        against it (gm-zon4pj).
#   FAKE_GH_MERGEABLE    return value for `gh pr view --json mergeable ...`    (default: MERGEABLE)
#   FAKE_GH_IS_DRAFT     return value for `gh pr view --json isDraft ...`      (default: false)
#                        Drives the draft gate in run-pr.sh/publish-review.sh (gm-5o725f).
#   FAKE_GH_SHA          return value for `gh pr view --json headRefOid ...`   (default: deadbeefcafe)
#   FAKE_GH_SHA_SEQ      comma-separated list (overrides FAKE_GH_SHA on each
#                        call via seq_pop; holds the last element once
#                        exhausted). Simulates mpr's own fix-executor pushing a
#                        new head mid-poll (gm-1vci5a: a new head landed 5s
#                        after a rerun trigger on gastownhall/gascity#5559) --
#                        e.g. "old-sha,new-sha" returns old-sha on the first
#                        read (function entry) and new-sha on every read after.
#   FAKE_GH_USER         return value for `gh api user --jq .login`            (default: fake-maintainer)
#   FAKE_GH_RUN_IDS      newline-separated IDs for `gh api ... actions/runs`   (default: empty)
#   FAKE_GH_RUN_STATUSES newline-separated run-level `.status` values for the
#                        SAME actions/runs?head_sha= endpoint, but answering
#                        mpr_ci_runs_settled's unfiltered "is every run for
#                        this SHA completed" query rather than
#                        rerun_failed_checks's conclusion-filtered rerun
#                        selection — kept as a separate knob from
#                        FAKE_GH_RUN_IDS so a test can express "one run
#                        matched the conclusion filter" and "not every run has
#                        completed" independently (gm-1vci5a, gm-jbsrrr).
#                        (default: empty, which mpr_ci_runs_settled reads as
#                        "settled" — no unsettled run signal present, so
#                        existing tests that never set this knob are
#                        unaffected)
#   FAKE_GH_RUN_STATUSES_RC exit code for that same run-level .status query
#                        (default: 0). Nonzero simulates a failed/rate-limited
#                        settledness check, which mpr_ci_runs_settled must
#                        treat as "unknown" (never silently "settled") so
#                        classify_ci_state degrades to unknown rather than
#                        trusting a verdict it couldn't actually confirm.
#   FAKE_GH_CODEQL_STATUS HTTP status for code-scanning/alerts                 (default: 200)
#                        Set to 404/403 to simulate code scanning disabled.
#   FAKE_GH_CODEQL_BODY  JSON array body for code-scanning/alerts              (default: [])
#                        Used when FAKE_GH_CODEQL_STATUS=200.
#   FAKE_GH_PR_FILES     JSON array body for `gh api repos/{}/pulls/{}/files`  (default: [])
#                        Shape: [{"filename":"path/to/file"}, ...]. This is the
#                        changed-file set codeql-precheck.sh scopes alerts
#                        against (ga-nlpq9q). The DEFAULT of [] is the
#                        fail-safe "scope unknown" case, not "no files": a
#                        precheck test that wants a real scope must set it.
#   FAKE_GH_PR_FILES_RC  exit code for that same call                          (default: 0)
#                        Nonzero simulates a failed changed-files fetch, which
#                        must fall back to treating every alert as in scope. A
#                        body-only knob cannot express this — an empty body and
#                        a failed call are different verdicts to the caller.
#   FAKE_GH_CODEQL_BASE_BODY   JSON array body for code-scanning/alerts when the
#                        query is for a BASE ref (ref=refs/heads/...)  (default: [])
#                        This is the baseline codeql-precheck.sh subtracts to get
#                        net_new (gm-k79i1u). The DEFAULT of [] means "the base
#                        branch is clean", so every in-scope alert is net-new and
#                        the veto behaves exactly as it did before the baseline
#                        shipped — which is what keeps the pre-gm-k79i1u cases in
#                        this suite asserting the same thing they always did.
#                        Set it to the SAME alert (matching `number`) as
#                        FAKE_GH_CODEQL_BODY to express "pre-existing on main".
#   FAKE_GH_CODEQL_BASE_STATUS HTTP status for that base-ref query   (default: 200)
#                        403/404 → baseline unavailable → fail-safe (veto stands).
#   FAKE_GH_PR_BASE_REF  branch name for `gh api repos/{}/pulls/{} --jq .base.ref`
#                        (default: main). The ref the baseline is read from.
#   FAKE_GH_PR_BASE_REF_RC exit code for that same call             (default: 0)
#                        Nonzero simulates being unable to learn the base branch,
#                        which must fall back to treating every in-scope alert as
#                        introduced by the PR — not to subtracting nothing while
#                        claiming a real comparison happened.
#   FAKE_GH_CHECK_RUNS   Tab-separated lines of "name\tconclusion" for the
#                        check-runs endpoint. One line per check. Drives the
#                        flake-eligibility heuristic in ci-gate-lib.sh.
#                        Default: empty (no checks reported).
#   FAKE_GH_AUTHOR_ASSOC author_association value for `gh api repos/{}/pulls/{}` (default: empty)
#                        Drives is_first_time_contributor in ci-gate-lib.sh.
#                        Set to FIRST_TIME_CONTRIBUTOR or FIRST_TIMER to
#                        simulate an FTC PR; any other value (or empty)
#                        is treated as not-FTC.
#   FAKE_GH_AR_RUN_IDS   Newline-separated workflow-run IDs for the
#                        action_required query. Default: empty (no runs).
#                        These IDs feed approve_pending_action_required_runs.
#   FAKE_GH_APPROVE_LOG  Path appended with one line per /runs/{id}/approve
#                        call. Defaults to the same dir as FAKE_GH_LOG (or
#                        TMPDIR) under .fake-gh-approve.log so tests can
#                        assert exactly which run IDs got approved.
#   FAKE_GH_UPDATE_BRANCH_RC exit code for `gh pr update-branch ...`           (default: 0)
#                        Set to 1 to simulate a rebase that cannot apply
#                        (genuine conflict, or branch already current).
#   FAKE_GH_MERGE_AUTO_RC exit code for `gh pr merge --auto ...`               (default: 0)
#                        Drives whether enabling native auto-merge succeeds.
#                        Overridden per-call by FAKE_GH_MERGE_AUTO_RC_SEQ when set.
#   FAKE_GH_MERGE_AUTO_STDERR text emitted to stderr on a FAILED `--auto` call
#                        (default: none — silent failure, the pre-gm-kb7t02
#                        behavior). Set to text containing both
#                        "enablePullRequestAutoMerge" and "unstable status" to
#                        drive publish-review.sh's arm_auto_merge_with_retry
#                        retry path (gm-kb7t02); any other text (or the
#                        default silence) exercises its immediate-escalate
#                        path instead, unchanged.
#   FAKE_GH_COMMENT_RC   exit code for `gh pr comment ...`                     (default: 0)
#                        Only `pr comment` honors it — review/edit/close still
#                        always succeed. Used to drive a caller's `set -e` abort
#                        path (gm-a49jw temp-file hygiene).
#
# Sequential responses (consumed left-to-right, last value sticky):
#   FAKE_GH_CI_STATE_SEQ comma-separated list, e.g. "failing,passing"
#                        (overrides FAKE_GH_CI_STATE on each call)
#   FAKE_GH_MERGE_RC_SEQ comma-separated exit codes for successive IMMEDIATE
#                        `gh pr merge` calls (those WITHOUT --auto), e.g.
#                        "1,0" = first immediate merge fails, retry succeeds.
#                        Default: 0 (immediate merge always succeeds).
#   FAKE_GH_MERGE_AUTO_RC_SEQ comma-separated exit codes for successive
#                        `gh pr merge --auto` calls, e.g. "1,1,0" = refused
#                        twice then armed — for exercising
#                        arm_auto_merge_with_retry's retry-then-succeed path
#                        (gm-kb7t02). Unset, every call uses the scalar
#                        FAKE_GH_MERGE_AUTO_RC (default 0), same as before
#                        this knob existed.
#   FAKE_GH_RUN_IDS_SEQ  comma-separated successive values for the rerun-
#                        selection actions/runs query, e.g. ",42" = empty on
#                        the first poll (nothing rerunnable yet), then "42" on
#                        every poll after — for exercising rerun_failed_checks's
#                        settle-and-retry loop (gm-jbsrrr). Overrides
#                        FAKE_GH_RUN_IDS on each call; unset, behaves exactly
#                        like a fixed FAKE_GH_RUN_IDS.
#
# Mutations (gh pr review/comment/edit/close, gh run rerun) all return 0
# silently; the test should grep FAKE_GH_LOG to assert what was called.
# `gh pr merge` and `gh pr update-branch` honor the RC env vars above so a
# test can drive the rebase-before-hold ladder (gm-7yo02r).
#
# gm-h1g5y delta-review + stale-CR reconcile (all opt-in; inert defaults):
#   FAKE_GH_REVIEWS         JSON array for `gh api .../pulls/N/reviews`     (default: [])
#                           Shape: [{submitted_at,body,state,user:{login},commit_id,id}]
#   FAKE_GH_COMMENTS        JSON array for `gh api .../issues/N/comments`   (default: [])
#   FAKE_GH_REVIEW_COMMENTS JSON array for `.../reviews/{id}/comments`      (default: [])
#   FAKE_GH_AHEAD_BY        value for `.../compare/A...B --jq .ahead_by`    (default: 2)
#   FAKE_GH_COMPARE_FILES   JSON for `.../compare/A...B --jq [.files...]`   (default: [])
#   FAKE_GH_BODY_LOG        if set, every posted --body/--body-file is appended here,
#                           each terminated by a line `===FAKE_GH_BODY_END===`.
#   FAKE_GH_DISMISS_LOG     if set (else beside FAKE_GH_LOG), each dismissed review id
#                           from a PUT .../reviews/{id}/dismissals is appended here.
#
# ga-6z76y6.2 deploy-gate clearance (all opt-in; inert defaults):
#   FAKE_GH_COMMIT_STATUS   JSON body for `gh api repos/.../commits/<sha>/status`
#                           (default: {"statuses":[]} — the no-clearance state).
#                           Shape: {"statuses":[{"context":"...","state":"..."}]}
#   FAKE_GH_COMMIT_STATUS_RC exit code for that same call                (default: 0)
#                           Nonzero simulates a rate-limited/errored lookup, which
#                           deploy_gate_clearance() must treat as held, not clear.
#                           A body-only knob cannot express this: an empty body and
#                           a failed call are the same string but different verdicts.
#   FAKE_GH_COMMIT_STATUS_SHA when set, FAKE_GH_COMMIT_STATUS is returned ONLY for
#                           that SHA; every other SHA gets {"statuses":[]}. This is
#                           what makes a stale-clearance test real rather than
#                           circumstantial — the deploy gate's whole safety property
#                           is that a success bound to the pre-push SHA does not
#                           clear the post-push one, and a stub that answers the
#                           same body for every SHA cannot tell the two apart.
#   FAKE_GH_CROSS_REPO      value for `gh pr view --json isCrossRepository`
#                           (default: true — a fork, i.e. NOT one of ours, which is
#                           what the previously-unhandled path already resolved to).
#                           Set to false to present the PR as internally authored.
#
# ga-7c7fxy label_add failure recording (opt-in; inert default):
#   FAKE_GH_LABEL_ADD_RC    exit code for `gh pr edit ... --add-label ...`      (default: 0)
#                           Simulates the real incident: a policy label
#                           (blocked-on-deploy-gate) that does not exist on the
#                           repo, so GitHub rejects the add. Scoped to
#                           --add-label specifically (like FAKE_GH_COMMENT_RC is
#                           scoped to `comment`) — --remove-label and every
#                           other edit still always succeeds.
#
# gm-qq561t scanner-advisory exception (all opt-in; inert defaults):
#   FAKE_GH_RULESET_JSON     JSON body for `gh api repos/{}/rulesets/{id}`  (default: {"rules":[]})
#                            Shape: {"rules":[{"type":"required_status_checks",
#                            "parameters":{"required_status_checks":[{"context":"..."}]}}]}
#   FAKE_GH_RULESET_RC       exit code for that same call                  (default: 0)
#                            Nonzero simulates a failed ruleset fetch, which
#                            mpr_sa_check_is_required must treat as required
#                            (fail CLOSED — this predicate grants a merge
#                            exemption, the opposite safety direction from
#                            main-ci-watcher.py's required_check_contexts).
#   FAKE_GH_WORKFLOW_RUN_RC  exit code for `gh workflow run <file> --ref <ref>` (default: 0)
#                            Previously this ARGS[0] matched no case arm at all
#                            and fell through to unconditional success; this
#                            knob lets a test drive mpr_sa_trigger_and_wait's
#                            dispatch-failure path.
#   FAKE_GH_SA_RUN_ID        value for `gh run list ... --json databaseId`  (default: empty)
#   FAKE_GH_SA_RUN_ID_SEQ    comma-separated successive values for that same
#                            query, e.g. "100,100,200" = prior_id 100, still
#                            100 on the first poll after dispatch (not yet
#                            appeared), then 200 once the new run lands.
#   FAKE_GH_SA_RUN_STATUS     value for `gh run view ... --json status`      (default: completed)
#   FAKE_GH_SA_RUN_STATUS_SEQ comma-separated successive values, e.g.
#                            "in_progress,in_progress,completed" to exercise
#                            the poll-until-completed loop.
#   FAKE_GH_SA_RUN_CONCLUSION     value for `gh run view ... --json conclusion` (default: success)
#   FAKE_GH_SA_RUN_CONCLUSION_SEQ comma-separated successive values, paired
#                            positionally with FAKE_GH_SA_RUN_STATUS_SEQ (each
#                            sequence advances independently via seq_pop,
#                            since a single JSON blob can't be comma-split).
#   FAKE_GH_SA_RUN_VIEW_RC   exit code for `gh run view ...`                (default: 0)

set -u

ARGS=("$@")
if [[ -n "${FAKE_GH_LOG:-}" ]]; then
    printf 'gh %s\n' "${ARGS[*]}" >> "$FAKE_GH_LOG"
fi

# Pop the next value from a comma-separated sequence env var.
# State is kept in a sidecar file beside FAKE_GH_LOG (or in TMPDIR if no log)
# so successive `gh` invocations from the same test case advance the sequence
# together. Each test case should use a unique log path to avoid state bleed.
seq_pop() {
    local env_name="$1" default="$2"
    local state_dir
    if [[ -n "${FAKE_GH_LOG:-}" ]]; then
        state_dir="$(dirname "$FAKE_GH_LOG")"
    else
        state_dir="${TMPDIR:-/tmp}"
    fi
    local state_file="$state_dir/.fake-gh-seq-${env_name}"
    if [[ ! -f "$state_file" ]]; then
        local raw="${!env_name:-}"
        if [[ -z "$raw" ]]; then
            printf '%s\n' "$default"
            return
        fi
        printf '%s' "$raw" > "$state_file"
    fi
    local content head rest
    content="$(cat "$state_file")"
    head="${content%%,*}"
    if [[ "$content" == *,* ]]; then
        rest="${content#*,}"
        printf '%s' "$rest" > "$state_file"
    fi
    printf '%s\n' "$head"
}

# emit_rollup — turn a shorthand verdict word into a REPRESENTATIVE
# statusCheckRollup payload (gm-zon4pj).
#
# This shim used to answer `gh pr view --json statusCheckRollup` with the
# already-classified word ("passing"/"failing"/...), ignoring the --jq program
# it was handed. That meant the real classifier — the jq rule that decides
# whether a PR's checks are green — was NEVER executed by any test in this
# suite, and a rule that called CANCELLED a failure and froze mid-run reads into
# verdicts shipped and held an external contributor's PR.
#
# Emitting real JSON keeps every existing test expressing the same intent while
# routing it through the actual rule. A test that needs an exact payload (mixed
# states, a specific check name) can set FAKE_GH_CI_STATE to raw JSON and it is
# passed through verbatim.
emit_rollup() {
    local want="$1"
    case "$want" in
        \{*|\[*)  printf '%s\n' "$want" ;;
        passing)  printf '{"statusCheckRollup":[{"name":"build","conclusion":"SUCCESS"}]}\n' ;;
        failing)  printf '{"statusCheckRollup":[{"name":"build","conclusion":"FAILURE"}]}\n' ;;
        pending)  printf '{"statusCheckRollup":[{"name":"build","status":"IN_PROGRESS"}]}\n' ;;
        none)     printf '{"statusCheckRollup":[]}\n' ;;
        # A lone CANCELLED is the canonical shape that classifies as "unknown":
        # evidence missing, which is neither green nor a failure.
        unknown)  printf '{"statusCheckRollup":[{"name":"build","conclusion":"CANCELLED"}]}\n' ;;
        # Anything else is taken as a literal conclusion token (TIMED_OUT,
        # ACTION_REQUIRED, NEUTRAL, ...) so a test can drive one directly.
        *)        printf '{"statusCheckRollup":[{"name":"build","conclusion":"%s"}]}\n' "$want" ;;
    esac
}

FULL_CMD=" ${ARGS[*]} "

case "${ARGS[0]:-}" in
    pr)
        case "${ARGS[1]:-}" in
            view)
                if [[ "$FULL_CMD" == *"--json state"* ]]; then
                    printf '%s\n' "${FAKE_GH_PR_STATE:-OPEN}"; exit 0
                fi
                if [[ "$FULL_CMD" == *"--json statusCheckRollup"* ]]; then
                    emit_rollup "$(seq_pop FAKE_GH_CI_STATE_SEQ "${FAKE_GH_CI_STATE:-passing}")"
                    exit 0
                fi
                if [[ "$FULL_CMD" == *"--json mergeable,state"* ]]; then
                    printf '{"mergeable":"%s","state":"%s"}\n' \
                        "${FAKE_GH_MERGEABLE:-MERGEABLE}" \
                        "${FAKE_GH_PR_STATE:-OPEN}"; exit 0
                fi
                if [[ "$FULL_CMD" == *"--json mergeable"* ]]; then
                    printf '%s\n' "${FAKE_GH_MERGEABLE:-MERGEABLE}"; exit 0
                fi
                if [[ "$FULL_CMD" == *"--json headRefOid"* ]]; then
                    printf '%s\n' "$(seq_pop FAKE_GH_SHA_SEQ "${FAKE_GH_SHA:-deadbeefcafe}")"; exit 0
                fi
                # ga-6z76y6.2: is_our_own_pr's fork check. Previously fell through
                # to the `{}` default below, which compares unequal to "false" and
                # so already read as "not ours" — the default here preserves that
                # exactly, and the knob makes the internal case expressible.
                if [[ "$FULL_CMD" == *"--json isCrossRepository"* ]]; then
                    printf '%s\n' "${FAKE_GH_CROSS_REPO:-true}"; exit 0
                fi
                # gm-5o725f: the draft gate's own probe, `--json isDraft --jq
                # '.isDraft // false'`. Mirrors --json mergeable above: the fake
                # answers with the already-jq-filtered scalar, not raw JSON.
                if [[ "$FULL_CMD" == *"--json isDraft"* ]]; then
                    printf '%s\n' "${FAKE_GH_IS_DRAFT:-false}"; exit 0
                fi
                echo '{}'; exit 0
                ;;
            merge)
                # gm-7yo02r: immediate merge (no --auto) consumes the RC
                # sequence so a test can fail the first attempt and pass a
                # post-rebase retry; --auto honors its own scalar RC, or a
                # sequence + simulated stderr text (gm-kb7t02) so a test can
                # drive "refused while unstable N times, then armed".
                if [[ "$FULL_CMD" == *" --auto "* ]]; then
                    auto_rc="$(seq_pop FAKE_GH_MERGE_AUTO_RC_SEQ "${FAKE_GH_MERGE_AUTO_RC:-0}")"
                    if [[ "$auto_rc" != "0" && -n "${FAKE_GH_MERGE_AUTO_STDERR:-}" ]]; then
                        printf '%s\n' "${FAKE_GH_MERGE_AUTO_STDERR}" >&2
                    fi
                    exit "$auto_rc"
                fi
                exit "$(seq_pop FAKE_GH_MERGE_RC_SEQ 0)"
                ;;
            update-branch)
                exit "${FAKE_GH_UPDATE_BRANCH_RC:-0}"
                ;;
            review|comment|edit|close)
                # gm-h1g5y: opt-in capture of the posted body so tests can assert
                # delta vs full content (and the embedded marker). Each posted body
                # is appended, terminated by a sentinel line.
                if [[ -n "${FAKE_GH_BODY_LOG:-}" ]]; then
                    for ((bi=0; bi<${#ARGS[@]}; bi++)); do
                        if [[ "${ARGS[bi]}" == "--body-file" && -n "${ARGS[bi+1]:-}" ]]; then
                            cat "${ARGS[bi+1]}" >> "$FAKE_GH_BODY_LOG" 2>/dev/null || true
                            printf '\n===FAKE_GH_BODY_END===\n' >> "$FAKE_GH_BODY_LOG"
                        elif [[ "${ARGS[bi]}" == "--body" && -n "${ARGS[bi+1]:-}" ]]; then
                            printf '%s\n===FAKE_GH_BODY_END===\n' "${ARGS[bi+1]}" >> "$FAKE_GH_BODY_LOG"
                        fi
                    done
                fi
                # gm-a49jw: `gh pr comment` is the one mutation whose failure the
                # caller does NOT tolerate — publish-review.sh runs under
                # `set -e` and posts the superseded notice with a bare call, so a
                # nonzero here aborts the script mid-branch. That is the only way
                # to exercise its abort path, which is where a temp file can be
                # stranded. Scoped to `comment` alone (not review/edit/close) so
                # no existing test changes behaviour.
                if [[ "${ARGS[1]:-}" == "comment" ]]; then
                    exit "${FAKE_GH_COMMENT_RC:-0}"
                fi
                # ga-7c7fxy: --add-label failure (the real incident is a policy
                # label absent from the repo's actual label set). Scoped to
                # --add-label alone so --remove-label and every other edit
                # keeps succeeding.
                if [[ "${ARGS[1]:-}" == "edit" && "$FULL_CMD" == *"--add-label"* ]]; then
                    rc="${FAKE_GH_LABEL_ADD_RC:-0}"
                    if [[ "$rc" != "0" ]]; then
                        echo "simulated label add failure" >&2
                    fi
                    exit "$rc"
                fi
                exit 0
                ;;
        esac
        ;;
    api)
        # ga-6z76y6.2: combined commit status, read by deploy_gate_clearance().
        # The glob is anchored on the trailing /status so it cannot swallow
        # `/commits/<sha>/check-runs`, which shares the /commits/ prefix and is
        # handled further down. Placed first because it is the most specific
        # /commits/ pattern here.
        if [[ "$FULL_CMD" == */commits/*/status* ]]; then
            if [[ "${FAKE_GH_COMMIT_STATUS_RC:-0}" != "0" ]]; then
                echo "simulated status API failure" >&2
                exit "${FAKE_GH_COMMIT_STATUS_RC}"
            fi
            # Script scope, so no `local` — same constraint as the code-scanning
            # branch below.
            COMMIT_STATUS_FAKE="${FAKE_GH_COMMIT_STATUS:-}"
            [[ -n "$COMMIT_STATUS_FAKE" ]] || COMMIT_STATUS_FAKE='{"statuses":[]}'
            if [[ -n "${FAKE_GH_COMMIT_STATUS_SHA:-}" \
                  && "$FULL_CMD" != */commits/"$FAKE_GH_COMMIT_STATUS_SHA"/status* ]]; then
                COMMIT_STATUS_FAKE='{"statuses":[]}'
            fi
            printf '%s\n' "$COMMIT_STATUS_FAKE"
            exit 0
        fi
        # gm-h1g5y delta-review + stale-CR reconcile endpoints. These come BEFORE
        # the generic /pulls/ author_association branch because the reviews-list
        # path also contains "/pulls/". All opt-in via env (inert defaults), so
        # pre-existing tests that don't set them are unaffected.
        #
        # PUT /pulls/N/reviews/{id}/dismissals — log the dismissed review id.
        if [[ "$FULL_CMD" == *"/pulls/"*"/reviews/"*"/dismissals"* ]]; then
            DISMISS_TARGET=""
            for arg in "${ARGS[@]}"; do
                if [[ "$arg" == */pulls/*/reviews/*/dismissals ]]; then DISMISS_TARGET="$arg"; break; fi
            done
            DISMISS_ID="${DISMISS_TARGET##*/reviews/}"; DISMISS_ID="${DISMISS_ID%%/dismissals*}"
            if [[ -z "${FAKE_GH_DISMISS_LOG:-}" && -n "${FAKE_GH_LOG:-}" ]]; then
                FAKE_GH_DISMISS_LOG="$(dirname "$FAKE_GH_LOG")/.fake-gh-dismiss.log"
            fi
            [[ -n "${FAKE_GH_DISMISS_LOG:-}" ]] && printf '%s\n' "$DISMISS_ID" >> "$FAKE_GH_DISMISS_LOG"
            printf '{"state":"DISMISSED"}\n'; exit 0
        fi
        # GET /pulls/N/reviews/{id}/comments — a review's inline comment thread.
        if [[ "$FULL_CMD" == *"/pulls/"*"/reviews/"*"/comments"* ]]; then
            printf '%s\n' "${FAKE_GH_REVIEW_COMMENTS:-[]}"; exit 0
        fi
        # GET /pulls/N/reviews — list reviews.
        if [[ "$FULL_CMD" == *"/pulls/"*"/reviews"* ]]; then
            printf '%s\n' "${FAKE_GH_REVIEWS:-[]}"; exit 0
        fi
        # GET /issues/N/comments — issue-level comments.
        if [[ "$FULL_CMD" == *"/issues/"*"/comments"* ]]; then
            printf '%s\n' "${FAKE_GH_COMMENTS:-[]}"; exit 0
        fi
        # GET /compare/A...B — either `--jq .ahead_by` (delta count) or
        # `--jq [.files...]` (since-diff for stale-CR reconcile). Distinguish by
        # which field the caller asked for.
        if [[ "$FULL_CMD" == *"/compare/"* ]]; then
            if [[ "$FULL_CMD" == *"files"* ]]; then
                printf '%s\n' "${FAKE_GH_COMPARE_FILES:-[]}"; exit 0
            fi
            printf '%s\n' "${FAKE_GH_AHEAD_BY:-2}"; exit 0
        fi
        # GET /rulesets/{id} — gm-qq561t property (a): live branch-protection
        # ruleset read (scanner-advisory-lib.sh's mpr_sa_check_is_required).
        # Default is an empty rules array, i.e. "nothing is required" -- tests
        # that care about the fail-closed behavior set FAKE_GH_RULESET_RC to a
        # nonzero value (fetch failure) explicitly rather than relying on this
        # default to express "unknown".
        if [[ "$FULL_CMD" == *"/rulesets/"* ]]; then
            if [[ "${FAKE_GH_RULESET_RC:-0}" != "0" ]]; then
                echo "simulated rulesets API failure" >&2
                exit "${FAKE_GH_RULESET_RC}"
            fi
            printf '%s\n' "${FAKE_GH_RULESET_JSON:-{\"rules\":[]}}"
            exit 0
        fi
        # GET /pulls/N/files — the PR's changed-file list (ga-nlpq9q). MUST stay
        # above the generic /pulls/ branch below, which would otherwise swallow
        # it and answer with author_association; same ordering constraint the
        # reviews branches above are under.
        if [[ "$FULL_CMD" == *"/pulls/"*"/files"* ]]; then
            if [[ "${FAKE_GH_PR_FILES_RC:-0}" != "0" ]]; then
                echo "simulated pulls/files API failure" >&2
                exit "${FAKE_GH_PR_FILES_RC}"
            fi
            printf '%s\n' "${FAKE_GH_PR_FILES:-[]}"
            exit 0
        fi
        # pulls/N --jq .base.ref — the PR's base branch (gm-k79i1u baseline).
        # MUST stay above the generic /pulls/ branch below, which would otherwise
        # swallow it and answer with author_association; same ordering constraint
        # the reviews and files branches above are under. Distinguished by which
        # FIELD the caller asked for, exactly as the /compare/ branch does.
        if [[ "$FULL_CMD" == *"/pulls/"* && "$FULL_CMD" == *"base.ref"* ]]; then
            if [[ "${FAKE_GH_PR_BASE_REF_RC:-0}" != "0" ]]; then
                echo "simulated pulls/N base.ref API failure" >&2
                exit "${FAKE_GH_PR_BASE_REF_RC}"
            fi
            printf '%s\n' "${FAKE_GH_PR_BASE_REF:-main}"
            exit 0
        fi
        # pulls/N — return author_association as plain string (used with --jq).
        if [[ "$FULL_CMD" == *"/pulls/"* && "$FULL_CMD" != *"actions/runs"* ]]; then
            printf '%s\n' "${FAKE_GH_AUTHOR_ASSOC:-}"
            exit 0
        fi
        # /runs/{id}/approve — POST that approves a queued run. Log it so
        # tests can assert which IDs were approved.
        if [[ "$FULL_CMD" == *"/actions/runs/"*"/approve"* ]]; then
            APPROVE_TARGET=""
            for arg in "${ARGS[@]}"; do
                if [[ "$arg" == */actions/runs/*/approve ]]; then
                    APPROVE_TARGET="$arg"
                    break
                fi
            done
            APPROVE_RUN_ID="${APPROVE_TARGET##*/actions/runs/}"
            APPROVE_RUN_ID="${APPROVE_RUN_ID%%/approve*}"
            if [[ -z "${FAKE_GH_APPROVE_LOG:-}" ]]; then
                if [[ -n "${FAKE_GH_LOG:-}" ]]; then
                    FAKE_GH_APPROVE_LOG="$(dirname "$FAKE_GH_LOG")/.fake-gh-approve.log"
                else
                    FAKE_GH_APPROVE_LOG="${TMPDIR:-/tmp}/.fake-gh-approve.log"
                fi
            fi
            printf '%s\n' "$APPROVE_RUN_ID" >> "$FAKE_GH_APPROVE_LOG"
            exit 0
        fi
        if [[ "$FULL_CMD" == *"actions/runs"* ]]; then
            # status=action_required → emit FAKE_GH_AR_RUN_IDS
            if [[ "$FULL_CMD" == *"status=action_required"* ]]; then
                if [[ -n "${FAKE_GH_AR_RUN_IDS:-}" ]]; then
                    printf '%s\n' "${FAKE_GH_AR_RUN_IDS}"
                fi
                exit 0
            fi
            # run-level .status query (mpr_ci_runs_settled) → FAKE_GH_RUN_STATUSES.
            # Distinct knob from FAKE_GH_RUN_IDS: this query asks "is every run
            # for this SHA done", not "which runs match a conclusion" — a test
            # driving one must not silently drive the other (gm-1vci5a/gm-jbsrrr).
            if [[ "$FULL_CMD" == *".workflow_runs[]?.status"* ]]; then
                if [[ "${FAKE_GH_RUN_STATUSES_RC:-0}" != "0" ]]; then
                    echo "simulated actions/runs settledness check failure" >&2
                    exit "${FAKE_GH_RUN_STATUSES_RC}"
                fi
                if [[ -n "${FAKE_GH_RUN_STATUSES:-}" ]]; then
                    printf '%s\n' "${FAKE_GH_RUN_STATUSES}"
                fi
                exit 0
            fi
            # general actions/runs (rerun selection) → existing path. Routed
            # through seq_pop so a test can express "empty on the first poll,
            # populated on a later one" via FAKE_GH_RUN_IDS_SEQ; unset, this
            # behaves exactly like the old fixed FAKE_GH_RUN_IDS on every call.
            seq_pop FAKE_GH_RUN_IDS_SEQ "${FAKE_GH_RUN_IDS:-}"
            exit 0
        fi
        if [[ "$FULL_CMD" == *"check-runs"* ]]; then
            # Caller passes one of two --jq patterns:
            #   - select(failure/cancelled/timed_out) | .name   → failing names
            #   - "\(.name)\t\(.conclusion // .status)"         → name+conclusion
            # We pre-format the data and emit only what matches the requested
            # shape. The lines in FAKE_GH_CHECK_RUNS are tab-separated
            # "name\tconclusion" pairs.
            CR_LINES="${FAKE_GH_CHECK_RUNS:-}"
            if [[ -z "$CR_LINES" ]]; then
                exit 0
            fi
            if [[ "$FULL_CMD" == *"select"*"failure"* ]]; then
                # Emit names of failing/cancelled/timed_out only.
                printf '%s\n' "$CR_LINES" | awk -F'\t' '
                    tolower($2) == "failure" ||
                    tolower($2) == "cancelled" ||
                    tolower($2) == "timed_out" {print $1}'
                exit 0
            fi
            # Default: emit "name<TAB>conclusion".
            printf '%s\n' "$CR_LINES"
            exit 0
        fi
        if [[ "$FULL_CMD" == *"code-scanning/alerts"* ]]; then
            # Emulate `gh api --include`: emit a single header line that
            # codeql-precheck.sh parses (`HTTP/2 200`) followed by a blank
            # line and the JSON body. When --include is absent, emit body
            # only. NB: this branch runs at script scope (not inside a
            # function), so we cannot use `local`.
            CQL_STATUS_FAKE="${FAKE_GH_CODEQL_STATUS:-200}"
            CQL_BODY_FAKE="${FAKE_GH_CODEQL_BODY:-[]}"
            # gm-k79i1u: the precheck now queries TWO refs — the PR's merge/head
            # ref and the base branch — and the whole point of the baseline is
            # that they can answer differently. A stub answering one body for
            # both cannot express "pre-existing on main" at all, which is the
            # case the fix exists for. `refs/heads/` is what separates them: the
            # PR-side queries are always refs/pull/N/{merge,head}.
            if [[ "$FULL_CMD" == *"ref=refs/heads/"* ]]; then
                CQL_STATUS_FAKE="${FAKE_GH_CODEQL_BASE_STATUS:-200}"
                CQL_BODY_FAKE="${FAKE_GH_CODEQL_BASE_BODY:-[]}"
            fi
            if [[ "$FULL_CMD" == *"--include"* ]]; then
                printf 'HTTP/2 %s\n' "$CQL_STATUS_FAKE"
                printf '\n'
                if [[ "$CQL_STATUS_FAKE" == "200" ]]; then
                    printf '%s\n' "$CQL_BODY_FAKE"
                else
                    printf '{"message":"simulated %s"}\n' "$CQL_STATUS_FAKE"
                fi
                # Real `gh api` exits non-zero on >=400. Mirror that so the
                # caller's `|| { ... }` branches fire correctly.
                if [[ "$CQL_STATUS_FAKE" != "200" ]]; then
                    exit 22
                fi
                exit 0
            fi
            if [[ "$CQL_STATUS_FAKE" == "200" ]]; then
                printf '%s\n' "$CQL_BODY_FAKE"; exit 0
            fi
            exit 22
        fi
        if [[ "$FULL_CMD" == *" user "* ]] || [[ "${ARGS[1]:-}" == "user" ]]; then
            printf '%s\n' "${FAKE_GH_USER:-fake-maintainer}"; exit 0
        fi
        exit 0
        ;;
    run)
        # gm-qq561t: `gh run list`/`gh run view` polling used by
        # scanner-advisory-lib.sh's mpr_sa_trigger_and_wait to detect and await
        # a dispatched base-branch re-scan. Other `run` subcommands (e.g.
        # rerun) are untouched by this pack and fall through to the trailing
        # exit 0 below, same as before this case existed.
        case "${ARGS[1]:-}" in
            list)
                # --json databaseId --jq '.[0].databaseId // empty'. Routed
                # through seq_pop, same idiom as FAKE_GH_RUN_IDS_SEQ above, so a
                # test can express "prior run id, then still-prior on the first
                # poll or two, then a new id once the dispatch actually lands".
                seq_pop FAKE_GH_SA_RUN_ID_SEQ "${FAKE_GH_SA_RUN_ID:-}"
                exit 0
                ;;
            view)
                if [[ "${FAKE_GH_SA_RUN_VIEW_RC:-0}" != "0" ]]; then
                    echo "simulated run view failure" >&2
                    exit "${FAKE_GH_SA_RUN_VIEW_RC}"
                fi
                # --json status,conclusion. Status and conclusion are
                # sequenced independently (not as one JSON blob) because
                # seq_pop splits on bare commas and a JSON object contains
                # one; two parallel scalar sequences compose the same
                # "in_progress, in_progress, completed" progression the real
                # poll loop is written to observe.
                printf '{"status":"%s","conclusion":"%s"}\n' \
                    "$(seq_pop FAKE_GH_SA_RUN_STATUS_SEQ "${FAKE_GH_SA_RUN_STATUS:-completed}")" \
                    "$(seq_pop FAKE_GH_SA_RUN_CONCLUSION_SEQ "${FAKE_GH_SA_RUN_CONCLUSION:-success}")"
                exit 0
                ;;
        esac
        exit 0
        ;;
    workflow)
        # gh workflow run <file> -R <repo> --ref <base>. No default failure
        # mode existed before gm-qq561t needed one (this ARGS[0] previously
        # matched no case arm at all and fell through to the trailing exit 0
        # at the bottom of this script -- unconditional success). Kept as the
        # default here; FAKE_GH_WORKFLOW_RUN_RC lets a test exercise
        # mpr_sa_trigger_and_wait's dispatch-failure path.
        if [[ "${ARGS[1]:-}" == "run" ]]; then
            exit "${FAKE_GH_WORKFLOW_RUN_RC:-0}"
        fi
        exit 0
        ;;
esac

exit 0
