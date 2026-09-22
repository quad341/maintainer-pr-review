#!/usr/bin/env bash
#
# stale-cr-reconcile.sh — reconcile an ADDRESSED stale human CHANGES_REQUESTED
# (maintainer-pr-review pack; bead gm-h1g5y FIX #2).
#
# GitHub never auto-dismisses a human's CHANGES_REQUESTED when the author pushes
# fixes. The out-of-diff gate (scripts/out-of-diff-lib.sh) already STOPS BLOCKING
# on a provably-stale CR (the reviewer's reviewed commit != current head), but it
# never tells anyone the concern looks resolved — so the red ✗ lingers and the
# contributor is stuck. This script closes that loop.
#
# OVER-REACH IS THE HAZARD HERE. Acting on a human reviewer's review on a
# contributor PR is exactly the surface that has burned the operator publicly
# (the quad341 incident, the disavowal history). So this script is built to be
# maximally conservative:
#
#   * PER-CONCERN VERIFICATION (Q3, mayor gm-wisp-4qai9w). "The author pushed
#     commits + the ensemble re-review is clean" is NOT sufficient. A focused
#     model judgment must confirm the reviewer's SPECIFIC ask is met by the
#     commits SINCE the review. Only a literal "yes" counts; "uncertain"/"no"
#     route to a human. (Mirrors how the Julian/#2688 case was actually done.)
#
#   * MODE KNOB GC_MPR_STALE_CR_RECONCILE, default `surface`:
#       off          — do nothing (record a disabled result).
#       surface      — DEFAULT. Mail mayor a dossier. Writes NOTHING to the PR
#                      and never touches the human review. A human decides.
#       acknowledge  — surface + post a respectful acknowledgment comment
#                      (no review-state change), deduped by an invisible marker
#                      so a re-push can't re-spam.
#       dismiss      — acknowledge + dismiss the stale human review via the
#                      GitHub reviews dismissals API. HARD-gated: gate_outcome
#                      must be `proceed` (EVERY stale CR on the PR verified
#                      addressed, not just this one — gm-j46u9o), plus
#                      maintained repo, not our own / not the author's review.
#
#   The DEFAULT is `surface` — deliberately one notch more conservative than the
#   acknowledge-only default mayor endorsed — because the standing order is "do
#   NOT touch a live human review until the operator nods" (gm-wisp-4qai9w /
#   gm-wisp-bbag1i). `surface` mails mayor and writes zero to any PR, so it cannot
#   post on a held PR (e.g. gascity#2928) before that nod.
#
#   ⚠ POLICY (gm-cc3js, operator 2026-06-08; RE-DECIDED for the VERIFIED case by
#   gm-j46u9o, operator ruling 2026-09-21 13:53Z): the FAIL-CLOSED 3-way gate
#   below (gate_outcome = proceed/drop/hold) is the AUTHORITATIVE policy for a
#   stale human CHANGES_REQUESTED. It proceeds (every stale CR on the PR verified
#   addressed), drops (mpr never engaged this PR -> the human owns it), or holds
#   (mpr is engaged but can't verify everything -> escalate).
#
#   `dismiss` may act ONLY when gate_outcome=proceed — never on hold, drop,
#   uncertain or no. This is enforced structurally, not by convention: the gate
#   is computed from every candidate's verify result BEFORE any candidate's
#   action is decided (see PASS 1/2/3 below), so a candidate that is itself
#   "yes" can no longer be dismissed while a sibling stale CR on the same PR is
#   still unresolved — that was the exact over-reach the 2026-06-08 policy
#   forbade and gm-92dqd was filed to redesign around. gm-92dqd itself was
#   auto-closed by the reaper in July with no decision; this ruling supersedes
#   it. The 2026-06-08 no-auto-dismiss default still holds for every case short
#   of full verification — this is a narrow, gated carve-out, not a reversal.
#   `acknowledge` is unaffected: it posts a comment and touches no review state,
#   so it stays gated per-candidate as it always was.
#
#   ⚠ DIFF SCOPING (gm-w5d64v): the "changes since the review" diff below is
#   scoped to files the PR itself currently touches and size-capped, NOT a raw
#   cr_commit...HEAD_OID compare. That raw compare balloons to ALL of main's
#   history once a contributor merges/rebases main into their branch after the
#   review — merge-base(cr_commit, HEAD_OID) stays cr_commit (it's still an
#   ancestor), so the compare walks every file main changed in between, not
#   just this PR's own work. That overflowed the local verify model's
#   context/timeout on every affected PR (0/53 measured runs ever returned
#   "yes"). A diff still too large after scoping fails to a human (uncertain)
#   rather than truncating the diff or guessing.
#
# ALWAYS exits 0 (fail-open gate, like codeql-precheck.sh / docs-render-precheck.sh):
# a tooling/model/network failure must never block or alter the review pipeline.
# Emits $RUN_DIR/stale-cr-reconcile.json for the audit trail.
#
# Tuning knobs (env, optional):
#   GC_MPR_STALE_CR_RECONCILE      off|surface|acknowledge|dismiss (default surface)
#   GC_MPR_STALE_CR_VERIFY_CMD     shell cmd; reads the verify prompt on stdin,
#                                  writes the verdict (with a `## Addressed` line)
#                                  on stdout. Default: local qwen (zero cloud cost).
#   GC_MPR_STALE_CR_VERIFY_TIMEOUT per-concern verify timeout secs (default 120)
#   GC_MPR_QWEN_URL                local qwen endpoint (default 127.0.0.1:8080)
#   GC_MPR_STALE_CR_MAX_DIFF_FILES since-review file-count cap (default 40)
#   GC_MPR_STALE_CR_MAX_DIFF_CHARS since-review patch-bytes cap (default 20000)

set -uo pipefail

RUN_DIR="${1:-}"
if [[ -z "$RUN_DIR" || ! -d "$RUN_DIR" ]]; then
    echo "usage: stale-cr-reconcile.sh <run-dir>" >&2
    exit 0
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Temp-file hygiene (gm-a49jw). The per-candidate prompt/verdict files are
# removed at the end of each loop iteration, so the happy path is already clean.
# What the directory adds is the paths that iteration cannot reach: a signal
# during the verify call (which is a model invocation and the slowest thing here,
# so the likeliest moment to be interrupted), and any future `continue` added
# between the mint and the `rm`. One `rm -rf` releases whatever is outstanding.
MPR_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mpr-stale-cr.XXXXXX")"
trap 'rm -rf "$MPR_TMP_DIR"' EXIT

MODE="${GC_MPR_STALE_CR_RECONCILE:-surface}"
VERIFY_CMD="${GC_MPR_STALE_CR_VERIFY_CMD:-}"
VERIFY_TIMEOUT="${GC_MPR_STALE_CR_VERIFY_TIMEOUT:-120}"
QWEN_URL="${GC_MPR_QWEN_URL:-http://127.0.0.1:8080/v1/chat/completions}"
MAX_DIFF_FILES="${GC_MPR_STALE_CR_MAX_DIFF_FILES:-40}"
MAX_DIFF_CHARS="${GC_MPR_STALE_CR_MAX_DIFF_CHARS:-20000}"
OUT="$RUN_DIR/stale-cr-reconcile.json"

ACK_MARKER_PREFIX="<!-- mpr-stale-cr-ack"

# always-emit + exit 0. $1=status, $2=candidates JSON array (default []),
# $3=gate_outcome (proceed|drop|hold; default proceed — "no stale CR to gate").
#
# gate_outcome is the FAIL-CLOSED 3-way decision (gm-cc3js, operator 2026-06-08)
# that run-pr.sh acts on: proceed = merge may continue; hold = escalate to a human;
# drop = back off (the other reviewer owns it). Default proceed is correct for the
# early-return paths (gate off / not-approve-class / no stale CR) — they carry no
# unresolved reviewer CR. If this script can't emit at all, the JSON has no
# gate_outcome and run-pr.sh fails CLOSED (treats absence as hold).
emit_and_exit() {
    local status="$1" candidates="${2:-[]}" gate_outcome="${3:-proceed}"
    jq -n --arg mode "$MODE" --arg status "$status" --arg gate_outcome "$gate_outcome" --argjson candidates "$candidates" '
        {
          enabled: ($mode != "off"),
          mode: $mode,
          status: $status,
          gate_outcome: $gate_outcome,
          candidates: $candidates,
          counts: {
            total:        ($candidates | length),
            addressed:    ([$candidates[] | select(.addressed=="yes")] | length),
            surfaced:     ([$candidates[] | select(.action=="surfaced" or .action=="acknowledged" or .action=="dismissed")] | length),
            acknowledged: ([$candidates[] | select(.action=="acknowledged" or .action=="dismissed")] | length),
            dismissed:    ([$candidates[] | select(.action=="dismissed")] | length)
          }
        }' > "$OUT" 2>/dev/null || printf '{"status":"emit-error","mode":"%s"}\n' "$MODE" > "$OUT"
    exit 0
}

[[ "$MODE" == "off" ]] && emit_and_exit "disabled"

DECISION="$RUN_DIR/review-decision.json"
[[ -f "$DECISION" ]] || emit_and_exit "no-decision"

# Only reconcile when OUR fresh verdict is a ship/approve class. If synthesis
# itself wants request-changes, we AGREE changes are needed — nothing to clear.
CATEGORY="$(jq -r '.category // ""' "$DECISION" 2>/dev/null || echo "")"
case "$CATEGORY" in
    auto-merge|fix-merge|cherry-pick) ;;
    *) emit_and_exit "not-approve-class" ;;
esac

STALE="$(jq -c '.out_of_diff.stale_reviews // []' "$DECISION" 2>/dev/null || echo '[]')"
[[ -n "$STALE" ]] || STALE='[]'
N="$(jq 'length' <<<"$STALE" 2>/dev/null || echo 0)"
[[ "$N" =~ ^[0-9]+$ ]] || N=0
[[ "$N" -gt 0 ]] || emit_and_exit "no-stale-cr"

REPO="$(jq -r '.repo // ""' "$DECISION" 2>/dev/null || echo "")"
PR="$(jq -r '.pr_number // ""' "$DECISION" 2>/dev/null || echo "")"
AUTHOR="$(jq -r '.author_login // ""' "$DECISION" 2>/dev/null || echo "")"
IS_MAINTAINED="$(jq -r '.repo_policy.is_maintained_repo // false' "$DECISION" 2>/dev/null || echo "false")"
HEAD_OID="$(jq -r '.headRefOid // ""' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
PR_TITLE="$(jq -r '.title // ""' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
PR_URL="$(jq -r '.url // ""' "$RUN_DIR/metadata.json" 2>/dev/null || echo "")"
[[ -n "$PR_URL" ]] || PR_URL="https://github.com/$REPO/pull/$PR"
AUTH_USER="$(gh api user --jq '.login' 2>/dev/null || echo "")"

[[ -n "$REPO" && -n "$PR" ]] || emit_and_exit "missing-repo-or-pr"

# REST reviews (carry the integer id + body + commit_id the GraphQL view lacks)
# and issue comments (for the ack-marker dedup).
REST_REVIEWS="$(gh api "repos/$REPO/pulls/$PR/reviews" --paginate 2>/dev/null || echo '[]')"
[[ -n "$REST_REVIEWS" ]] || REST_REVIEWS='[]'
ISSUE_COMMENTS="$(gh api "repos/$REPO/issues/$PR/comments" --paginate 2>/dev/null || echo '[]')"
[[ -n "$ISSUE_COMMENTS" ]] || ISSUE_COMMENTS='[]'

# The PR's own current changed files (gm-w5d64v). GitHub computes pulls/N/files
# as base...head over the PR resource itself, so it does NOT balloon when the
# base branch advances — unlike a raw commit-to-commit compare (see DIFF
# SCOPING above). Used below to keep "since review" scoped to files this PR
# actually touches. Raw JSON + local jq rather than `gh --jq`, matching
# query_changed_files() in codeql-precheck.sh for the same endpoint.
PR_FILES_RAW="$(gh api --paginate "repos/$REPO/pulls/$PR/files?per_page=100" 2>/dev/null || echo '[]')"
[[ -n "$PR_FILES_RAW" ]] || PR_FILES_RAW='[]'
PR_FILES="$(jq -c -s '[(add // [])[]? | .filename // empty]' <<<"$PR_FILES_RAW" 2>/dev/null || echo '[]')"
[[ -n "$PR_FILES" ]] || PR_FILES='[]'
PR_FILES_N="$(jq 'length' <<<"$PR_FILES" 2>/dev/null || echo 0)"
[[ "$PR_FILES_N" =~ ^[0-9]+$ ]] || PR_FILES_N=0

# run_verify PROMPT_FILE -> verdict on stdout; rc nonzero on failure.
run_verify() {
    local prompt_file="$1"
    if [[ -n "$VERIFY_CMD" ]]; then
        timeout "$VERIFY_TIMEOUT" bash -c "$VERIFY_CMD" < "$prompt_file" 2>/dev/null
        return $?
    fi
    timeout "$((VERIFY_TIMEOUT + 30))" python3 - "$prompt_file" "$VERIFY_TIMEOUT" "$QWEN_URL" <<'PY'
import sys, pathlib
try:
    import requests
except Exception as e:
    sys.stderr.write("no requests: %s" % e); sys.exit(1)
prompt = pathlib.Path(sys.argv[1]).read_text()
timeout = int(sys.argv[2]); url = sys.argv[3]
try:
    # max_tokens raised 1200 -> 4000 on 2026-07-24 (gm-9tymn). The local model is now
    # Qwen3.6-35B-A3B, a REASONING model whose reasoning_content is spent from this
    # budget before any content appears — a trivial probe used 170 tokens, so 1200 was
    # the most exposed of mpr's three qwen budgets despite doing the smallest job.
    # NOT raised further because the binding constraint here is TIME, not tokens:
    # GC_MPR_STALE_CR_VERIFY_TIMEOUT defaults to 120s, which at ~52.7 tok/s only buys
    # ~6300 tokens before prefill. Raising max_tokens past that would trade a clean
    # token-limit truncation for a timeout. If this leg starts failing, raise the
    # TIMEOUT first, then the budget.
    r = requests.post(url, json={"messages":[{"role":"user","content":prompt}],
                                 "stream":False,"max_tokens":4000}, timeout=timeout)
    r.raise_for_status()
    d = r.json()
    c = (d.get("choices") or [{}])[0].get("message",{}).get("content","") or ""
    sys.stdout.write(c)
    sys.exit(0 if c.strip() else 1)
except Exception as e:
    sys.stderr.write(str(e)); sys.exit(1)
PY
}

parse_addressed() {
    awk '
        $0 ~ /^##[[:space:]]+Addressed/ { grab=1; next }
        /^##/ && grab { exit }
        grab && NF { print tolower($1); exit }
    ' "$1" 2>/dev/null | tr -dc 'a-z'
}

# Has this (reviewer, reviewed-commit) already been acknowledged on the PR?
# The marker is keyed on the REVIEWED commit (stable across head re-pushes), so
# a re-push can't re-spam the same acknowledgment.
already_acked() {
    # Separate `local` statements: a single `local a=$1 b=...$a...` expands every
    # RHS before any assignment lands, so $a would be unbound under `set -u`.
    local reviewer="$1"
    local commit="$2"
    local needle="$ACK_MARKER_PREFIX reviewer=$reviewer commit=$commit -->"
    jq -e --arg n "$needle" 'any(.[]; (.body // "") | contains($n))' <<<"$ISSUE_COMMENTS" >/dev/null 2>&1
}

post_ack_comment() {
    local reviewer="$1" commit="$2"
    local body
    body="$(cat <<EOF
Thanks @$AUTHOR — and thanks @$reviewer for the earlier review.

@$reviewer requested changes on \`${commit:0:9}\`; the commits pushed since appear to address that, and the maintainer ensemble's re-review is clean. Flagging so the stale \`CHANGES_REQUESTED\` doesn't hold this up. @$reviewer — please re-request changes if I've misread your ask.

$ACK_MARKER_PREFIX reviewer=$reviewer commit=$commit -->
EOF
)"
    gh pr comment -R "$REPO" "$PR" --body "$body" >/dev/null 2>&1
}

dismiss_review() {
    local review_id="$1" reviewer="$2" commit="$3"
    local msg="Automated reconciliation (maintainer-pr-review): the changes requested here on ${commit:0:9} appear addressed by the commits since, and the maintainer ensemble re-review is clean. Re-request changes if this was dismissed in error. Thank you @$reviewer."
    gh api -X PUT "repos/$REPO/pulls/$PR/reviews/$review_id/dismissals" \
        -f message="$msg" -f event="DISMISS" >/dev/null 2>&1
}

# --- PASS 1: per-concern verification ---------------------------------------
# Determines `addressed` (yes/no/uncertain) for every stale CR candidate on
# this PR. Action decisions are deferred to PASS 3 below, after the
# fail-closed gate is computed from ALL candidates together (gm-j46u9o,
# operator ruling 2026-09-21): a candidate that itself verifies "yes" must
# not be acted on in isolation when a sibling stale CR on the same PR is
# still unresolved and the gate is HOLD or DROP.
candidates='[]'
idx=0
while [[ "$idx" -lt "$N" ]]; do
    cr="$(jq -c ".[$idx]" <<<"$STALE" 2>/dev/null || echo '{}')"
    idx=$((idx+1))
    cr_author="$(jq -r '.author // ""' <<<"$cr" 2>/dev/null || echo "")"
    cr_commit="$(jq -r '.commit // ""' <<<"$cr" 2>/dev/null || echo "")"
    [[ -n "$cr_author" ]] || continue

    # Enrich: latest matching REST review (author + reviewed commit) -> id, body.
    match="$(jq -c --arg a "$cr_author" --arg c "$cr_commit" '
        [ .[] | select((.user.login // "")==$a and (.commit_id // "")==$c) ]
        | sort_by(.submitted_at // "") | last // {}' <<<"$REST_REVIEWS" 2>/dev/null || echo '{}')"
    review_id="$(jq -r '.id // ""' <<<"$match" 2>/dev/null || echo "")"
    review_body="$(jq -r '.body // ""' <<<"$match" 2>/dev/null || echo "")"

    # Inline thread comments (the line-specific asks).
    thread='[]'
    if [[ -n "$review_id" ]]; then
        thread="$(gh api "repos/$REPO/pulls/$PR/reviews/$review_id/comments" --paginate --jq '[.[].body]' 2>/dev/null || echo '[]')"
        [[ -n "$thread" ]] || thread='[]'
    fi

    # Diff of everything pushed SINCE the reviewed commit, scoped to files the
    # PR itself currently touches (gm-w5d64v — see DIFF SCOPING above). A raw
    # cr_commit...HEAD_OID compare balloons once a contributor has merged/
    # rebased the base branch into their branch since the review; intersecting
    # with the PR's own file list drops everything that ballooned in from
    # elsewhere. Falls back to the unscoped compare only if the PR-files fetch
    # itself failed (PR_FILES_N == 0, which a real PR can never legitimately
    # have) — a transient API hiccup narrows nothing; the size cap below is
    # what actually protects that fallback case.
    since='[]'
    if [[ -n "$cr_commit" && -n "$HEAD_OID" ]]; then
        raw_since="$(gh api "repos/$REPO/compare/$cr_commit...$HEAD_OID" \
            --jq '[.files[]? | {filename, status, patch: (.patch // "")}]' 2>/dev/null || echo '[]')"
        [[ -n "$raw_since" ]] || raw_since='[]'
        if [[ "$PR_FILES_N" -gt 0 ]]; then
            since="$(jq -c --argjson pr_files "$PR_FILES" \
                '[.[] | select(.filename as $f | $pr_files | index($f) != null)]' \
                <<<"$raw_since" 2>/dev/null || echo '[]')"
        else
            since="$raw_since"
        fi
        [[ -n "$since" ]] || since='[]'
    fi

    # Size cap on the (already-scoped) since-diff. A legitimately huge PR, or a
    # big file both the PR and unrelated base-branch history touch, can still
    # be unsafe to hand the verify model — fail to a human (uncertain) rather
    # than truncate the diff or guess.
    since_files="$(jq 'length' <<<"$since" 2>/dev/null || echo 0)"
    since_chars="$(jq -r '[.[].patch] | join("") | length' <<<"$since" 2>/dev/null || echo 0)"
    [[ "$since_files" =~ ^[0-9]+$ ]] || since_files=0
    [[ "$since_chars" =~ ^[0-9]+$ ]] || since_chars=0
    too_large=""
    if [[ "$since_files" -gt "$MAX_DIFF_FILES" || "$since_chars" -gt "$MAX_DIFF_CHARS" ]]; then
        too_large="1"
    fi

    verify_status="ran"; addressed=""; reasoning=""
    if [[ -n "$too_large" ]]; then
        verify_status="too-large"
        addressed="uncertain"
        reasoning="since-review diff too large to verify safely ($since_files files / $since_chars chars of patch text vs caps $MAX_DIFF_FILES/$MAX_DIFF_CHARS); failing to a human rather than truncating the diff or guessing."
    else
        # Build the per-concern verify prompt.
        pf="$(mktemp "$MPR_TMP_DIR/prompt.XXXXXX")"; vf="$(mktemp "$MPR_TMP_DIR/verdict.XXXXXX")"
        {
            cat "$PACK_DIR/scripts/stale-cr-verify-prompt.txt"
            echo; echo "=== PR CONTEXT ==="
            echo "Repo: $REPO   PR: #$PR   Title: $PR_TITLE"
            echo "Maintainer ensemble's current verdict: $CATEGORY"
            echo; echo "=== REVIEWER @$cr_author — CHANGES_REQUESTED on ${cr_commit:0:9} ==="
            echo "Review body:"
            printf '%s\n' "$review_body"
            echo; echo "Inline thread comments:"
            jq -r '.[]? | "- " + .' <<<"$thread" 2>/dev/null || true
            echo; echo "=== CHANGES SINCE ${cr_commit:0:9} (now ${HEAD_OID:0:9}) ==="
            if [[ "$since_files" -eq 0 ]]; then
                echo "(none — no file this PR currently touches has changed since the reviewed commit;"
                echo "any commits since then were unrelated history, e.g. a merge/rebase of the base"
                echo "branch, and did not modify this PR's own diff. Treat the reviewer's concern as"
                echo "addressed only if the discussion above resolves it — not by assuming a code fix.)"
            else
                jq -r '.[]? | "--- " + .filename + " (" + .status + ") ---\n" + .patch' <<<"$since" 2>/dev/null || true
            fi
        } > "$pf"

        if ! run_verify "$pf" > "$vf"; then verify_status="error"; fi
        addressed="$(parse_addressed "$vf")"
        case "$addressed" in yes|no|uncertain) ;; *) addressed="uncertain" ;; esac
        [[ "$verify_status" == "error" ]] && addressed="uncertain"
        reasoning="$(head -c 2000 "$vf" 2>/dev/null || echo "")"
        rm -f "$pf" "$vf"
    fi

    candidates="$(jq -c \
        --arg author "$cr_author" --arg commit "$cr_commit" --arg review_id "$review_id" \
        --arg addressed "$addressed" --arg verify_status "$verify_status" \
        --arg reasoning "$reasoning" \
        '. + [{author:$author, reviewed_commit:$commit, review_id:$review_id,
               addressed:$addressed, verify_status:$verify_status, reasoning:$reasoning,
               action:"recorded", action_detail:""}]' \
        <<<"$candidates" 2>/dev/null || echo "$candidates")"
done

# --- PASS 2: FAIL-CLOSED 3-way gate (gm-cc3js, operator 2026-06-08) ---------
# Decide whether the merge may PROCEED, must HOLD for a human, or should be
# DROPPED. Always fail CLOSED on doubt. Computed from ALL candidates' verify
# results, BEFORE any candidate's action is decided (gm-j46u9o) — see PASS 3.
#   A. EVERY stale CR verified addressed (all "yes")  -> proceed (clear the hold).
#   B. ANY stale CR unresolved (no/uncertain, incl. verify-error):
#        - mpr has NEVER engaged this PR  -> DROP (back off; the human reviewer owns it).
#        - mpr is ALREADY part of the review -> HOLD for a human.
# "mpr engaged this PR" = a prior run-dir for this PR OR a prior review by our
# maintainer account.
GATE_TOTAL="$(jq 'length' <<<"$candidates" 2>/dev/null || echo 0)"
GATE_YES="$(jq '[.[] | select(.addressed=="yes")] | length' <<<"$candidates" 2>/dev/null || echo 0)"
[[ "$GATE_TOTAL" =~ ^[0-9]+$ ]] || GATE_TOTAL=0
[[ "$GATE_YES" =~ ^[0-9]+$ ]] || GATE_YES=0
if [[ "$GATE_TOTAL" -gt 0 && "$GATE_YES" -eq "$GATE_TOTAL" ]]; then
    GATE_OUTCOME="proceed"
else
    runs_parent="$(dirname "$RUN_DIR")"
    prior_runs="$(( $(ls -1d "$runs_parent"/*/ 2>/dev/null | wc -l) - 1 ))"
    [[ "$prior_runs" =~ ^-?[0-9]+$ ]] || prior_runs=0
    our_reviews="$(jq --arg u "$AUTH_USER" '[.[] | select((.user.login // "")==$u)] | length' <<<"$REST_REVIEWS" 2>/dev/null || echo 0)"
    [[ "$our_reviews" =~ ^[0-9]+$ ]] || our_reviews=0
    if [[ "$prior_runs" -gt 0 || ( -n "$AUTH_USER" && "$our_reviews" -gt 0 ) ]]; then
        GATE_OUTCOME="hold"
    else
        GATE_OUTCOME="drop"
    fi
fi

# --- PASS 3: decide + apply the action per candidate ------------------------
# Only "yes" can trigger any action. `dismiss` additionally requires
# gate_outcome=proceed (operator ruling 2026-09-21, gm-j46u9o item 1): a
# candidate verified "yes" is not enough on its own, because gate_outcome is
# only "proceed" when EVERY stale CR on the PR came back "yes" — never
# dismiss on hold, drop, uncertain or no. `acknowledge` is intentionally left
# per-candidate: it posts an appreciative comment and touches no review
# state, so this ruling doesn't reach it (see the header POLICY note).
updated='[]'
idx=0
while [[ "$idx" -lt "$GATE_TOTAL" ]]; do
    c="$(jq -c ".[$idx]" <<<"$candidates" 2>/dev/null || echo '{}')"
    idx=$((idx+1))
    cr_author="$(jq -r '.author // ""' <<<"$c" 2>/dev/null || echo "")"
    cr_commit="$(jq -r '.reviewed_commit // ""' <<<"$c" 2>/dev/null || echo "")"
    review_id="$(jq -r '.review_id // ""' <<<"$c" 2>/dev/null || echo "")"
    addressed="$(jq -r '.addressed // ""' <<<"$c" 2>/dev/null || echo "")"

    # Decide the action for this candidate. Only "yes" can trigger any action.
    action="recorded"; action_detail=""
    if [[ "$addressed" == "yes" ]]; then
        case "$MODE" in
            surface)
                action="surfaced"
                ;;
            acknowledge)
                if already_acked "$cr_author" "$cr_commit"; then
                    action="already-acknowledged"
                elif post_ack_comment "$cr_author" "$cr_commit"; then
                    action="acknowledged"
                else
                    action="surfaced"; action_detail="ack comment failed; surfaced only"
                fi
                ;;
            dismiss)
                # HARD gate. Any failure downgrades to surface — never silently skip.
                if [[ "$GATE_OUTCOME" != "proceed" ]]; then
                    action="surfaced"; action_detail="gate_outcome=$GATE_OUTCOME (not every stale CR on this PR verified addressed); will not dismiss"
                elif [[ "$IS_MAINTAINED" != "true" ]]; then
                    action="surfaced"; action_detail="not a maintained repo; will not dismiss a human review"
                elif [[ -z "$review_id" ]]; then
                    action="surfaced"; action_detail="no REST review id matched; cannot dismiss"
                elif [[ -n "$AUTH_USER" && "$cr_author" == "$AUTH_USER" ]]; then
                    action="surfaced"; action_detail="review is our own; nothing to dismiss"
                elif [[ "$cr_author" == "$AUTHOR" ]]; then
                    action="surfaced"; action_detail="reviewer is the PR author; refusing"
                elif already_acked "$cr_author" "$cr_commit"; then
                    action="already-acknowledged"
                else
                    post_ack_comment "$cr_author" "$cr_commit" || true
                    if dismiss_review "$review_id" "$cr_author" "$cr_commit"; then
                        action="dismissed"
                    else
                        action="acknowledged"; action_detail="dismiss API failed; acknowledged only"
                    fi
                fi
                ;;
        esac
    fi

    updated="$(jq -c --argjson one "$c" --arg action "$action" --arg action_detail "$action_detail" \
        '. + [$one + {action:$action, action_detail:$action_detail}]' \
        <<<"$updated" 2>/dev/null || echo "$updated")"
done
candidates="$updated"

# Surface to mayor whenever ANY concern came back addressed (all non-off modes).
# Internal mail only — touches no PR and no review. Keeps a human in the loop even
# when acknowledge/dismiss already acted. Runs after PASS 3 so `action` below is
# each candidate's FINAL action (e.g. a gate-blocked dismiss reports "surfaced"
# with why, not a stale pre-gate guess).
ADDRESSED_N="$(jq '[.[] | select(.addressed=="yes")] | length' <<<"$candidates" 2>/dev/null || echo 0)"
if [[ "$ADDRESSED_N" =~ ^[0-9]+$ && "$ADDRESSED_N" -gt 0 ]]; then
    subject="[mpr] stale-CR reconcile: $REPO#$PR — $ADDRESSED_N addressed ($MODE)"
    body="$(
        echo "Maintainer ensemble verdict: $CATEGORY. $ADDRESSED_N stale human CHANGES_REQUESTED appear ADDRESSED by commits since (per-concern verified). gate_outcome=$GATE_OUTCOME."
        echo "PR: $PR_URL"
        echo "Run dir: $RUN_DIR"
        echo
        jq -r '.[] | select(.addressed=="yes")
            | "- @\(.author) (reviewed \(.reviewed_commit[0:9])): addressed=\(.addressed), action=\(.action)\(if .action_detail != "" then " (\(.action_detail))" else "" end)"' \
            <<<"$candidates" 2>/dev/null || true
        if [[ "$MODE" == "surface" ]]; then
            echo
            echo "MODE=surface: nothing was posted to the PR and no review was touched. Decide whether to clear the human review (set GC_MPR_STALE_CR_RECONCILE=acknowledge|dismiss once the operator nods)."
        fi
    )"
    gc mail send mayor "$subject" "$body" >/dev/null 2>&1 || true
fi

emit_and_exit "completed" "$candidates" "$GATE_OUTCOME"
