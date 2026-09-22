#!/usr/bin/env bash
# review-failure-lib.sh — say WHY a review pass produced no decision (gm-lczoe).
#
# THE BUG THIS EXISTS TO FIX
#
# When review-pr returns without a usable run directory, run-pr said exactly:
#
#     review-pr did not return a run directory
#
# On 2026-07-28 that message was the only signal the fleet's entire PR pipeline
# was down. The real cause was in the run dir the whole time:
#
#     claude-review.md    : "You've hit your weekly limit · resets Jul 31, 3am"
#     synthesis-output.md : the same message
#     review-decision.json: MISSING
#
# The synthesis model (claude-opus-5[1m]) had hit a weekly cap that belongs to
# that model variant, not to the account — the reset date matched no account
# window. qwen and codex were both fine and had produced verdicts. But the
# operator-facing message pointed at plumbing, so the mayor went looking for a
# broken script instead of a capped model.
#
# A failure message that names the wrong subsystem is worse than a vague one: it
# spends someone's whole first hour in the wrong place. This lib reads what the
# run actually left behind and says so.
#
# Sourced by commands/run-pr.sh; unit-tested by tests/test-review-failure.sh.

# mpr_model_cap_signature FILE...
#   Echo the first line across FILEs that looks like a provider quota/cap refusal,
#   and return 0. Return 1 when none matches.
#
#   These are provider-worded strings, not ours, so the match is deliberately
#   broad — a missed cap costs another hour in the wrong subsystem, while a false
#   positive only adds a wrong-but-checkable hint to a message that is already
#   reporting a failure.
mpr_model_cap_signature() {
    local f line
    for f in "$@"; do
        [[ -n "$f" && -r "$f" ]] || continue
        line="$(grep -m1 -iE "hit your (weekly|usage|[0-9]+-hour) limit|you'?ve hit your|usage limit reached|rate limit(ed)? |quota (exceeded|exhausted)|out of (credits|quota)|resets [A-Za-z]{3} [0-9]" "$f" 2>/dev/null || true)"
        if [[ -n "$line" ]]; then
            # Collapse whitespace so a wrapped provider message stays one line.
            printf '%s\n' "$line" | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//'
            return 0
        fi
    done
    return 1
}

# mpr_model_auth_signature FILE...
#   Echo the first line across FILEs that looks like a claude-fallback
#   session/protocol failure distinct from a quota cap -- an expired OAuth
#   session, or the CLI failing to parse its own response's JSON. Return 1
#   when none matches.
#
#   Kept separate from mpr_model_cap_signature rather than folded into its
#   regex: that function's name and its existing callers (review-pr.sh's
#   synthesis retry ladder, this file's own report/salvage helpers) all
#   promise "quota/cap refusal" specifically, and an auth/protocol failure is
#   a different family a reader shouldn't have to discover by reading the
#   regex. gm-1mnbf1: confirmed against pr-5364/pr-5369 (2026-09-03), where
#   the JSON-parse error immediately followed the OAuth failure in the same
#   run -- the expired session most likely corrupted the response the CLI
#   then failed to parse.
mpr_model_auth_signature() {
    local f line
    for f in "$@"; do
        [[ -n "$f" && -r "$f" ]] || continue
        line="$(grep -m1 -iE "oauth session expired|failed to parse json" "$f" 2>/dev/null || true)"
        if [[ -n "$line" ]]; then
            printf '%s\n' "$line" | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//'
            return 0
        fi
    done
    return 1
}

# mpr_latest_run_dir ARTIFACT_ROOT OWNER REPO PR
#   Newest run dir for the PR, or empty. Prefers the `runs/latest` symlink the
#   pipeline maintains, falling back to a lexical sort (the stamps sort correctly).
mpr_latest_run_dir() {
    local root="${1:-}" owner="${2:-}" repo="${3:-}" pr="${4:-}"
    [[ -n "$root" && -n "$owner" && -n "$repo" && -n "$pr" ]] || { echo ""; return 0; }
    local runs="$root/${owner}-${repo}/pr-${pr}/runs"
    [[ -d "$runs" ]] || { echo ""; return 0; }
    if [[ -d "$runs/latest" ]]; then
        (cd "$runs/latest" 2>/dev/null && pwd -P) || echo ""
        return 0
    fi
    # Run-dir names are UTC stamps (20260728T010913Z), so a lexical max is the
    # newest. Glob rather than `ls | grep` so an odd name cannot confuse the sort.
    local newest="" d
    for d in "$runs"/*/; do
        d="${d%/}"
        [[ -d "$d" ]] || continue
        [[ "${d##*/}" == "latest" ]] && continue
        if [[ -z "$newest" || "$d" > "$newest" ]]; then
            newest="$d"
        fi
    done
    printf '%s\n' "$newest"
}

# mpr_salvage_completed_run ARTIFACT_ROOT OWNER REPO PR LIVE_HEAD
#   Echo the newest run dir IFF it holds a review that ran to completion, and
#   return 0. Return 1 (silently) otherwise. This is the recovery half of the
#   defect above, and it is the reason 12 finished reviews sat unusable on disk.
#
# THE BUG (gm-cyzfs3)
#
# review-pr.sh is `set -euo pipefail` and its FINAL statement is `echo "$RUN_DIR"`
# — that echo is the ONLY channel by which a finished review reaches run-pr.
# run-pr's run_review() captures stdout and takes `tail -n 1`. So ANY non-zero
# exit after synthesis — including one raised after every artifact is written and
# write_runner_status "completed" has already run — loses the handoff. run-pr
# then reports "review-pr did not return a run directory", exits 1, and the
# order queue books a FAILED ATTEMPT against a review that actually SUCCEEDED.
# Five of those and the PR is dead-lettered permanently (order-review-queue.py
# MAX_FAIL_ATTEMPTS), re-picked only if its head SHA changes.
#
# Measured 2026-08-20: 19 dead-lettered PRs, 12 of them carrying a COMPLETE
# review on disk — contributor-draft.md, gh-review-body.md and
# publish-instructions.md all present. One was category=auto-merge. The full
# ensemble cost had been paid and the verdict thrown away.
#
# WHY `phase == "completed"` IS THE CORRECT GATE, AND NOT MERELY A CHEAP ONE
#
# Two post-synthesis gates MUTATE `category` in review-decision.json after
# synthesis first writes it: the CodeQL veto (review-pr.sh, the
# codeql-veto-guard block) and the human-review hold. Adopting a run that
# stopped BEFORE those gates could act on a pre-veto category and merge
# something the veto would have held. write_runner_status "completed" is the
# last status written, after both — so "completed" means "every gate that can
# change the verdict has already run". An `intake-only` or `failed` run is NOT
# salvageable and must stay a failure; both were observed in the same sweep
# (#4901 intake-only, #3825 failed) and both are correctly refused here.
#
# The pr_number/repo cross-check is not paranoia: `runs/latest` is a symlink the
# pipeline rewrites, and adopting another PR's run dir would publish one
# contributor's review onto another's PR.
#
# LIVE_HEAD IS THE SUBTLE ONE, AND IT IS REQUIRED
#
# `mpr_latest_run_dir` returns the newest run dir that EXISTS — which, when
# review-pr failed early enough to create none this time, is the run from a
# PREVIOUS head. That run can be phase=completed, for the right PR, with a valid
# category, and adopting it would apply a review of one diff to a different one.
# The verdict describes the code it read.
#
# This is the same invariant --use-verdict enforces (gm-vg294) — with one
# difference that decides the design: there a human may override it with
# --pin-stale-ok, because a human is present to judge. Here nobody is watching,
# so there is no override, and an unresolvable live head is a REFUSAL rather than
# a guess. Callers that cannot determine the head must pass empty.
mpr_salvage_completed_run() {
    local root="${1:-}" owner="${2:-}" repo="${3:-}" pr="${4:-}" live_head="${5:-}"
    local rd phase dpr drepo dcat rhead

    # Fail closed on an unknowable head rather than skipping the check.
    [[ -n "$live_head" ]] || return 1

    rd="$(mpr_latest_run_dir "$root" "$owner" "$repo" "$pr")"
    [[ -n "$rd" && -d "$rd" ]] || return 1
    [[ -f "$rd/runner-status.json" && -f "$rd/review-decision.json" ]] || return 1

    phase="$(jq -r '.phase // ""' "$rd/runner-status.json" 2>/dev/null || true)"
    [[ "$phase" == "completed" ]] || return 1

    # The decision must be THIS PR's, and must carry a verdict run-pr can act on.
    dpr="$(jq -r '.pr_number // ""' "$rd/review-decision.json" 2>/dev/null || true)"
    [[ -n "$dpr" && "$dpr" == "$pr" ]] || return 1
    drepo="$(jq -r '.repo // ""' "$rd/review-decision.json" 2>/dev/null || true)"
    [[ -z "$drepo" || "$drepo" == "${owner}/${repo}" ]] || return 1
    dcat="$(jq -r '.category // ""' "$rd/review-decision.json" 2>/dev/null || true)"
    [[ -n "$dcat" && "$dcat" != "null" ]] || return 1

    # The review must be OF the head we are about to act on.
    rhead="$(jq -r '.headRefOid // ""' "$rd/metadata.json" 2>/dev/null || true)"
    [[ -n "$rhead" && "$rhead" == "$live_head" ]] || return 1

    printf '%s\n' "$rd"
    return 0
}

# mpr_review_failure_report ARTIFACT_ROOT OWNER REPO PR
#   Print, on stdout, a diagnosis for a review pass that produced no decision.
#   Always succeeds — this runs on an error path and must never be the reason a
#   failure goes unreported.
mpr_review_failure_report() {
    local root="${1:-}" owner="${2:-}" repo="${3:-}" pr="${4:-}"
    local rd cap

    rd="$(mpr_latest_run_dir "$root" "$owner" "$repo" "$pr")"
    if [[ -z "$rd" || ! -d "$rd" ]]; then
        echo "review-pr produced no run directory for ${owner}/${repo}#${pr} — it failed before it could create one."
        echo "Looked under: ${root:-<unset>}/${owner}-${repo}/pr-${pr}/runs"
        return 0
    fi

    echo "review-pr left a run directory but no decision: $rd"
    if [[ -f "$rd/review-decision.json" ]]; then
        echo "review-decision.json IS present — the failure is downstream of synthesis, not in it."
        return 0
    fi
    echo "review-decision.json is MISSING, so synthesis did not produce a verdict."

    # The high-value case: a model refused on quota. Name the stage, because the
    # per-stage models are configured independently and only one of them is
    # usually capped.
    # Paths corrected 2026-08-23: review-pr.sh writes intake artifacts under
    # $RUN_DIR/intake/ (QWEN_OUT/CLAUDE_OUT/CODEX_OUT, review-pr.sh:895-900).
    # This scanned $rd/claude-review.md, which never exists — so the cap branch
    # below could not fire and every run reported "intake <leg>: EMPTY or
    # missing" regardless of what the legs actually did. The .stderr.txt files
    # are included because that is where the provider states the reason.
    cap="$(mpr_model_cap_signature "$rd/synthesis-output.md" \
        "$rd/intake/claude-review.md" "$rd/intake/claude-review.stderr.txt" \
        "$rd/intake/qwen-review.stderr.txt" "$rd/intake/codex-review.stderr.txt" || true)"
    if [[ -n "$cap" ]]; then
        echo
        echo "  MODEL CAP DETECTED: $cap"
        echo
        echo "  This is a provider quota refusal, not a bug in the pipeline. Note that a"
        echo "  model VARIANT can carry its own quota bucket — a [1m] long-context variant"
        echo "  hit a weekly cap whose reset matched no account window, so re-authing or"
        echo "  switching accounts did not help."
        echo
        echo "  Point the capped stage at another model:"
        echo "    gc maintainer-pr-review run-pr --pr $pr --repo ${owner}/${repo} \\"
        echo "        --synthesis-model claude-opus-5"
        echo "  (--claude-model sets the INTAKE model, --synthesis-model the SYNTHESIS"
        echo "   model; they are separate stages and only one of them may be capped.)"
        return 0
    fi

    # No cap signature — show what synthesis actually said instead of making the
    # reader go find the file.
    if [[ -s "$rd/synthesis-output.md" ]]; then
        echo
        echo "  Last lines of synthesis-output.md:"
        tail -n 15 "$rd/synthesis-output.md" 2>/dev/null | sed 's/^/    /'
    else
        echo "  synthesis-output.md is missing or empty — synthesis produced nothing at all."
    fi
    # Which intake legs DID work narrows it fast: all three failing is usually
    # infrastructure, one failing is usually that model.
    local leg
    for leg in qwen claude codex; do
        if [[ -s "$rd/intake/${leg}-review.md" ]]; then
            echo "  intake ${leg}: produced output"
        else
            echo "  intake ${leg}: EMPTY or missing"
        fi
    done
    # Name the CAUSE, and say whether it is ours. An operator reading this on a
    # dead-letter alert needs to know immediately whether to fix the PR or fix us.
    local cause; cause="$(mpr_classify_intake_failure "$rd")"
    echo "  failure cause: $cause"
    case "$cause" in
        upstream_capacity)
            echo "    OURS — our own capacity was down (provider quota, or our local"
            echo "    model server). This says NOTHING about the PR and must not be"
            echo "    treated as a review outcome. Retry when capacity returns." ;;
        too_large)
            echo "    Payload overflowed the provider limit. Partly ours: generated"
            echo "    files in the bundle inflate it (INCIDENT §8)." ;;
    esac
    return 0
}

# ===========================================================================
# INTAKE FAILURE: did it fail, why, and may we spend again?
# INCIDENT 2026-08-22 (mpr quota burn), §10 gap found in production 2026-08-23.
# ===========================================================================
#
# WHY THIS LIVES HERE AND NOT IN stack-review.sh
#
# The first negative cache was written as three private functions inside
# commands/stack-review.sh. Fifteen hours later production dead-lettered
# gastownhall/gascity#4878 — a MERGEABLE PR — after five full-cost attempts,
# because run-pr.sh's per-PR path has no such cache and never could: the code
# was not reachable from there. One copy, sourced by both, or this recurs on
# whichever path was not edited.
#
# WHY THE FIRST CACHE WAS INERT ANYWAY (measured 2026-08-23, both paths)
#
# Its "did every leg fail?" test was `! -s intake/<leg>-review.md` on all three.
# review-pr.sh does NOT leave those files empty on failure — finalize_reviewer
# calls mark_reviewer_failed, which WRITES A STUB:
#
#     # Qwen Intake Review \n Status: failed \n See stderr: <path>
#
# 191 bytes. Non-empty. So the predicate was false on the exact shape it was
# written to catch, intake-failures.json was never written, and the cache never
# engaged on EITHER path. §10 blamed the per-PR path alone; the emptiness test
# was independently broken.
#
# The authoritative signal is ensemble-status.json, which review-pr.sh writes
# unconditionally after reaping all three reviewers:
#
#     {"qwen":"failed","claude":"failed","codex":"failed",
#      "completed_count":0,"ensemble_state":"degraded"}
#
# completed_count == 0 means no leg produced a review. That is a fact the
# producer states about itself, not something we infer from file sizes.

# mpr_intake_all_failed RUN_DIR
#   Return 0 when NO intake leg produced a usable review.
#
#   Prefers ensemble-status.json. Falls back to a content test only when that
#   file is absent (a run that died before finalize_reviewer). The fallback
#   deliberately treats the mark_reviewer_failed stub and a bare provider cap
#   refusal as failures — the two shapes a size test gets wrong.
mpr_intake_all_failed() {
    local rd="${1:-}" status leg out any_ok
    [[ -n "$rd" && -d "$rd" ]] || return 1

    status="$rd/ensemble-status.json"
    if [[ -s "$status" ]]; then
        local count
        count="$(jq -r '.completed_count // empty' "$status" 2>/dev/null || true)"
        [[ "$count" =~ ^[0-9]+$ ]] && { (( count == 0 )); return $?; }
    fi

    # Spelled with an explicit true/false rather than a numeric flag returned
    # directly: an earlier version did `any_ok=0` to mean "a leg succeeded" and
    # then `return $any_ok`, which inverted the whole answer, because 0 is TRUE
    # to the shell. It reported all-failed for healthy runs and healthy for
    # all-failed ones, and only the fallback path was affected — the runs used
    # to spot-check it all had ensemble-status.json and never reached here.
    local found_ok=false
    for leg in qwen claude codex; do
        out="$rd/intake/${leg}-review.md"
        [[ -s "$out" ]] || continue
        # The failure stub review-pr.sh writes when a leg produced nothing.
        grep -qE '^Status: failed$' "$out" 2>/dev/null && continue
        # A provider refusal captured AS output (claude-review.md has held
        # nothing but "You've hit your weekly limit" on a capped account).
        mpr_model_cap_signature "$out" >/dev/null 2>&1 && continue
        found_ok=true
    done
    [[ "$found_ok" == "true" ]] && return 1
    return 0
}

# mpr_classify_intake_failure RUN_DIR [EXTRA_TEXT_FILE...]
#   Echo the CAUSE of an intake failure: conflicting | upstream_capacity | too_large | unknown.
#
#   MERGEABLE GROUND TRUTH COMES FIRST (gm-fd2pxd): if metadata.json says
#   GitHub itself reports this PR CONFLICTING, that's the cause, full stop —
#   checked before the capacity/too_large scan below even runs, and before the
#   "no readable artifacts" early-return, since a conflicting PR can fail
#   before any intake leg writes real content. Kept in lockstep with the
#   identical check in classify_failure_cause() in order-review-queue.py.
#
#   PRECEDENCE AMONG THE REST IS THE WHOLE POINT, and it follows the operator
#   ruling recorded in INCIDENT §7. #4987's three legs failed for three
#   different reasons:
#
#       claude: all accounts rate-limited        OURS
#       codex:  input_too_large                  partly ours — WE put generated
#                                                files in the payload
#       qwen:   400 from our own local server    OURS
#
#   When ANY leg failed for a reason that is ours, we learned NOTHING about the
#   PR, so the verdict must be upstream_capacity and must not be terminal. Only
#   when no leg failed on our capacity does too_large describe the situation.
#
#   Scans the .stderr.txt files, not just the .md — that is where the provider
#   actually says why (codex writes a 1.2MB stderr whose last line carries
#   input_error_code; the .md holds only a pointer to it).
mpr_classify_intake_failure() {
    local rd="${1:-}"; shift 2>/dev/null || true
    local -a files=()
    local leg f

    if [[ -n "$rd" && -r "$rd/metadata.json" ]]; then
        local mergeable
        mergeable="$(jq -r '.mergeable // "UNKNOWN"' "$rd/metadata.json" 2>/dev/null)"
        if [[ "$mergeable" == "CONFLICTING" ]]; then
            echo "conflicting"; return 0
        fi
    fi

    if [[ -n "$rd" && -d "$rd" ]]; then
        for leg in qwen claude codex; do
            files+=("$rd/intake/${leg}-review.md" "$rd/intake/${leg}-review.stderr.txt")
        done
        files+=("$rd/synthesis-output.md")
    fi
    for f in "$@"; do [[ -n "$f" ]] && files+=("$f"); done

    # Read only the TAIL of each artifact, into one buffer. codex's stderr holds
    # the entire bundle it tried to send (1.2MB on gascity#4878) with the actual
    # reason on the LAST line. Scanning the whole thing scans THE PR'S OWN DIFF:
    # measured on gascity#3657, "503 Service Unavailable" matched from a markdown
    # table in the PR documenting its API error codes. Kept in lockstep with
    # _CAUSE_SCAN_BYTES in order-review-queue.py.
    local buf="" f_ok=0
    for f in "${files[@]}"; do
        [[ -r "$f" ]] || continue
        f_ok=1
        buf+="$(tail -c 4096 "$f" 2>/dev/null)"$'\n'
    done
    (( f_ok )) || { echo "unknown"; return 0; }

    # OUR capacity, in the providers' own words. Checked first — see precedence.
    # Narrow on purpose: a false upstream_capacity fails OPEN forever, because it
    # makes the PR un-dead-letterable. No generic 5xx, no bare "429", no bare
    # "rate limit" — those match the content under review, not our health.
    if grep -qEi -- \
        'all accounts at weight 0|hit your (weekly|usage|[0-9]+-hour) limit|usage limit reached|quota (exceeded|exhausted)|out of (credits|quota)|429 Too Many Requests|rate.?limited|Bad Request for url: https?://(127\.0\.0\.1|localhost)|Connection refused|Failed to connect to (127\.0\.0\.1|localhost)' \
        <<<"$buf" 2>/dev/null; then
        echo "upstream_capacity"; return 0
    fi

    # Payload overflow. Partly ours too (generated files in the bundle), but
    # nothing here says our capacity was down.
    if grep -qEi -- \
        'input_too_large|Input exceeds the maximum length|context_length_exceeded|prompt is too long|maximum context length' \
        <<<"$buf" 2>/dev/null; then
        echo "too_large"; return 0
    fi

    echo "unknown"
}

# ---------------------------------------------------------------------------
# The negative cache itself.
# ---------------------------------------------------------------------------
#
# Records intake failures against head_oid so a known-bad head stops costing
# model calls. A new head_oid resets the count: a force-push is genuinely
# different work.
#
# THE COOLDOWN, AND WHY A CAUSE-BLIND CACHE WOULD REPRODUCE THE BUG IT FIXES
#
# A permanent per-head strike is right for too_large and unknown — nothing about
# the PR will change until the contributor pushes. It is WRONG for
# upstream_capacity: striking a head permanently because OUR quota was out just
# moves the permanent ejection from the queue into the cache. §10's finding is
# that our own outage must "back off and retry when capacity returns, not eject
# the PR forever". So capacity strikes expire after a cooldown and the PR gets
# another attempt; everything else holds until the head moves.
MPR_MAX_INTAKE_ATTEMPTS="${GC_MPR_MAX_INTAKE_ATTEMPTS:-3}"
MPR_CAPACITY_COOLDOWN_SECONDS="${GC_MPR_CAPACITY_COOLDOWN_SECONDS:-3600}"

mpr_intake_failure_file() {
    local root="${1:-}" owner="${2:-}" repo="${3:-}" pr="${4:-}"
    echo "$root/${owner}-${repo}/pr-${pr}/intake-failures.json"
}

# mpr_intake_failure_count ROOT OWNER REPO PR HEAD_OID
#   Attempts recorded against THIS head. 0 when the record is for another head.
mpr_intake_failure_count() {
    local f; f="$(mpr_intake_failure_file "$1" "$2" "$3" "$4")"
    local head="${5:-}"
    [[ -f "$f" ]] || { echo 0; return 0; }
    jq -r --arg h "$head" \
       'if (.head_oid // "") == $h then (.attempts // 0) else 0 end' \
       "$f" 2>/dev/null || echo 0
}

# mpr_record_intake_failure ROOT OWNER REPO PR HEAD_OID [CAUSE]
mpr_record_intake_failure() {
    local root="${1:-}" owner="${2:-}" repo="${3:-}" pr="${4:-}" head="${5:-}"
    local cause="${6:-unknown}" f prev now
    f="$(mpr_intake_failure_file "$root" "$owner" "$repo" "$pr")"
    mkdir -p "$(dirname "$f")" 2>/dev/null || true
    prev="$(mpr_intake_failure_count "$root" "$owner" "$repo" "$pr" "$head")"
    [[ "$prev" =~ ^[0-9]+$ ]] || prev=0
    now="$(date +%s)"
    jq -n --arg h "$head" --arg c "$cause" \
          --argjson a "$(( prev + 1 ))" --argjson t "$now" \
       '{head_oid:$h, attempts:$a, cause:$c, last_failure_ts:$t}' \
       > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f"
    echo "[mpr] recorded intake failure $(( prev + 1 ))/$MPR_MAX_INTAKE_ATTEMPTS for PR #${pr} at ${head:0:9} (cause=$cause)" >&2
}

# mpr_intake_blocked ROOT OWNER REPO PR HEAD_OID
#   Return 0 when we must NOT spend model calls on this head, printing a
#   one-line reason on stdout. Return 1 when an attempt is allowed.
mpr_intake_blocked() {
    local root="${1:-}" owner="${2:-}" repo="${3:-}" pr="${4:-}" head="${5:-}"
    local f attempts cause last age
    f="$(mpr_intake_failure_file "$root" "$owner" "$repo" "$pr")"
    [[ -f "$f" ]] || return 1

    attempts="$(mpr_intake_failure_count "$root" "$owner" "$repo" "$pr" "$head")"
    [[ "$attempts" =~ ^[0-9]+$ ]] || return 1
    (( attempts >= MPR_MAX_INTAKE_ATTEMPTS )) || return 1

    cause="$(jq -r '.cause // "unknown"' "$f" 2>/dev/null || echo unknown)"
    last="$(jq -r '.last_failure_ts // 0' "$f" 2>/dev/null || echo 0)"
    [[ "$last" =~ ^[0-9]+$ ]] || last=0

    if [[ "$cause" == "upstream_capacity" ]]; then
        age=$(( $(date +%s) - last ))
        if (( age >= MPR_CAPACITY_COOLDOWN_SECONDS )); then
            # Cooldown served. Allow one probe; if we are still down it will
            # re-record and back off again.
            return 1
        fi
        echo "intake failed ${attempts}x at ${head:0:9} from OUR capacity (cause=$cause); cooling down $(( (MPR_CAPACITY_COOLDOWN_SECONDS - age) / 60 ))m more — not terminal, set GC_MPR_CAPACITY_COOLDOWN_SECONDS to change"
        return 0
    fi

    echo "intake failed ${attempts}x at ${head:0:9} (cause=$cause) — not retrying until the head moves (negative cache; set GC_MPR_MAX_INTAKE_ATTEMPTS to change)"
    return 0
}

# mpr_newest_run_dir ROOT OWNER REPO PR
#   Newest run dir by LEXICAL sort of the timestamp-named directories.
#
#   Deliberately not mpr_latest_run_dir: that one prefers the runs/latest
#   symlink, and gm-2x4t4n is the live bug that the symlink is not always the
#   newest run. Measured 2026-08-23 on gastownhall/gascity#4878 — runs/latest
#   pointed at 20260821T200738Z while 20260823T020111Z and 20260823T103715Z
#   both existed. Classifying a failure from a stale run would attribute an old
#   cause to a new failure, which is the whole thing we are trying to stop
#   doing. The stamps are UTC and fixed-width, so they sort chronologically.
mpr_newest_run_dir() {
    local root="${1:-}" owner="${2:-}" repo="${3:-}" pr="${4:-}" runs newest
    [[ -n "$root" && -n "$owner" && -n "$repo" && -n "$pr" ]] || { echo ""; return 0; }
    runs="$root/${owner}-${repo}/pr-${pr}/runs"
    [[ -d "$runs" ]] || { echo ""; return 0; }
    newest="$(ls -1 "$runs" 2>/dev/null | grep -v '^latest$' | sort -r | head -1)"
    [[ -n "$newest" ]] || { echo ""; return 0; }
    echo "$runs/$newest"
}

# mpr_adopted_veto_still_stands RUN_DIR REPO_FULL PR_NUMBER [SCOPE]
#   Decide whether a CodeQL veto recorded in an ADOPTED run dir may still be
#   escalated. Returns 0 to escalate (the veto stands, or we could not prove it
#   does not), 1 to drop it (a superseded rule produced it and the current rule
#   clears it). Explains itself on stderr either way.
#
# THE DEFECT (gm-tiyk5y)
#
# mpr_salvage_completed_run adopts a completed run from a PREVIOUS invocation.
# Its guards are about identity — right PR, right repo, right head — so they
# establish that the run describes THIS DIFF. None of them establishes that the
# run was judged by the rules in force NOW, and a verdict is a function of both.
#
# Measured on gastownhall/gascity#5384, 2026-08-21. Its own fresh run queried
# the current precheck and got in_scope=0, net_new=0 — NO veto. Synthesis then
# died on a provider quota cap, so that run wrote no decision and never advanced
# `runs/latest`. Salvage adopted the run `latest` still pointed at, from
# 2026-08-18, and every guard passed correctly: phase=completed, pr=5384, head
# 93af5c86 == live head. But that run was judged on 08-18, and the scope rule
# (ga-nlpq9q) did not exist until 08-19 05:48, nor the baseline (gm-k79i1u)
# until 20:39. So run-pr escalated a repo-wide veto over four `note`-severity
# go.mod advisories that are open on main and that the PR never touched — the
# exact false hold both of those changes had already eliminated.
#
# The cost is not one hold. A detector that fires every time and is wrong every
# time trains the seat clearing it to wave the next one through by reflex, and
# that reflex is wrong the first time a PR genuinely introduces an alert.
#
# STALENESS IS DETECTED STRUCTURALLY, NOT BY A VERSION STAMP
#
# Each scope reads one count, and a precheck only emits the count its own
# generation knew how to compute. So the recorded precheck's SHAPE dates it:
#
#   net-new        .net_new_alert_count    — absent before gm-k79i1u
#   changed-files  .in_scope_alert_count   — absent before ga-nlpq9q
#   repo-wide      .open_alert_count       — present since the beginning
#
# If the field the CURRENT scope reads is missing, the verdict predates the
# current scope, full stop. No stamp to write, nothing to keep in sync, and it
# dates artifacts written before this function existed — which is the whole
# population it has to judge. This is the same legacy-artifact rule review-pr.sh
# already applies at the DECISION seam ("an artifact from before the baseline
# shipped has no such field and degrades to no-veto rather than to a wrong
# veto"); salvage simply replays a stored verdict and never reaches it.
#
# WHY RECOMPUTE RATHER THAN DROP
#
# review-pr.sh may degrade a missing count to no-veto because it is holding the
# live alert data and can see that nothing is in scope. Here we have only an old
# verdict, so "stale" is not evidence of "harmless" — dropping it outright would
# be a false PASS, the one direction a security gate must never fail in. The
# precheck is 1-3 API calls on a path that only runs when a review already
# failed, so we ask the question again and answer it with today's numbers.
#
# FAIL-SAFE: any inability to recompute — precheck missing, non-zero exit, a
# status other than ok, a non-numeric count — leaves the veto STANDING. A
# tooling hiccup must never be the reason a hold disappears.
mpr_adopted_veto_still_stands() {
    local rd="${1:-}" repo_full="${2:-}" pr="${3:-}" scope="${4:-}"
    local field recorded fresh count precheck

    [[ -n "$rd" && -f "$rd/review-decision.json" ]] || return 0

    scope="${scope:-${GC_MPR_CODEQL_VETO_SCOPE:-net-new}}"
    case "$scope" in
        net-new)       field="net_new_alert_count" ;;
        changed-files) field="in_scope_alert_count" ;;
        repo-wide)     field="open_alert_count" ;;
        # Unknown scope: review-pr.sh names it and falls back to net-new, so
        # match that exactly rather than inventing a second interpretation.
        *)             scope="net-new"; field="net_new_alert_count" ;;
    esac

    recorded="$(jq -r --arg f "$field" '.codeql.precheck[$f] // "" ' \
        "$rd/review-decision.json" 2>/dev/null || true)"
    if [[ "$recorded" =~ ^[0-9]+$ ]]; then
        # The recorded verdict already speaks the current scope's language.
        return 0
    fi

    echo "[run-pr] gm-tiyk5y: adopted run $rd recorded a CodeQL veto WITHOUT '$field', so it was decided before the '$scope' rule existed. Re-querying code scanning before escalating a verdict that may be superseded." >&2

    precheck="${BASH_SOURCE[0]%/*}/codeql-precheck.sh"
    if [[ ! -x "$precheck" ]]; then
        echo "[run-pr] gm-tiyk5y: codeql-precheck.sh not executable at $precheck — cannot recompute, so the veto STANDS (fail-safe)." >&2
        return 0
    fi
    if ! fresh="$("$precheck" "$repo_full" "$pr" 2>/dev/null)"; then
        echo "[run-pr] gm-tiyk5y: codeql-precheck.sh failed for ${repo_full}#${pr} — cannot recompute, so the veto STANDS (fail-safe)." >&2
        return 0
    fi
    if [[ "$(jq -r '.status // ""' <<<"$fresh" 2>/dev/null || true)" != "ok" ]]; then
        echo "[run-pr] gm-tiyk5y: code scanning is not answering for ${repo_full}#${pr} — cannot recompute, so the veto STANDS (fail-safe)." >&2
        return 0
    fi

    count="$(jq -r --arg f "$field" '.[$f] // ""' <<<"$fresh" 2>/dev/null || true)"
    if [[ ! "$count" =~ ^[0-9]+$ ]]; then
        echo "[run-pr] gm-tiyk5y: fresh precheck carries no numeric '$field' — cannot recompute, so the veto STANDS (fail-safe)." >&2
        return 0
    fi
    if (( count > 0 )); then
        echo "[run-pr] gm-tiyk5y: recomputed under '$scope' — $count alert(s) still count against ${repo_full}#${pr}; the veto STANDS." >&2
        return 0
    fi

    echo "[run-pr] gm-tiyk5y: recomputed under '$scope' — $field is 0 for ${repo_full}#${pr}, so the adopted veto was an artifact of a superseded rule. NOT escalating it." >&2
    return 1
}
