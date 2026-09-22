#!/usr/bin/env bash
#
# scanner-advisory-lib.sh — gm-qq561t: treat a vulnerability-scanner red as
# ADVISORY (does not block merge) rather than merge-blocking, but only when
# ALL FOUR of these hold for EVERY currently-failing check on the PR:
#
#   (a) not required by the repo's live branch-protection ruleset
#   (b) reproduces on the merge base WITHOUT the PR's diff
#   (c) the advisory postdates the tree
#   (d) a repo-wide fix is tracked (a bead; filed here if one doesn't exist)
#
# (b) and (c) are checked together, and only for a PR that is fully up to
# date with its base branch (zero commits behind): a FRESH same-workflow,
# same-pinned-scanner-version re-scan of the base branch's CURRENT tip that
# ALSO fails is sufficient joint evidence for both, because with zero
# commits behind, the PR head's non-diff content IS the base's current
# content -- "base also fails" therefore really does mean "this fails
# independent of what the PR changed", which is the discriminator the
# operator ruling on gm-qq561t asked for. Drop the up-to-date precondition
# and that equivalence breaks: a stale PR could be failing for a reason
# base has since fixed (or vice versa), and re-scanning current base would
# prove nothing about the stale PR's own failure. This is a deliberate,
# narrower substitute for cairn's full byte-level Symbol-Results diff
# (govulncheck-red-on-pr-green-on-main topic): that needs artifact-download
# /parse machinery this pack doesn't otherwise have, and the operator
# ruling scoped this to the narrow four-property case, not a general
# non-required-check relaxation.
#
# THE FIX-BEAD ARM IS NOT OPTIONAL. Recording an advisory without filing
# and routing the repo-wide fix is not authorized -- ship both arms or
# neither. mpr_sa_all_failures_exempt verifies every failing check is
# exempt BEFORE filing or commenting on any of them, so a failure partway
# through can never leave an advisory-without-a-tracked-fix state.
#
# Sourced by ci-gate-lib.sh, into that file's scope: relies on REPO_FULL,
# PR_NUMBER (this file's own contract, same as ci-gate-lib.sh's) and on
# ci-gate-lib.sh/ci-state-lib.sh functions already in scope by the time
# this file is sourced (fetch_ci_rollup, mpr_rollup_failing_names,
# mpr_repo_to_rig, PACK_DIR). Not meant to be sourced alone.
#
# Deliberately does NOT rely on either command script's own private tmpfile
# helper (publish-review.sh's mpr_tmpfile/MPR_TMP_DIR, run-pr.sh's
# mpr_work_root) -- ci-gate-lib.sh is sourced by run-pr.sh in production but
# sourced directly (without run-pr.sh) by this pack's own tests, so a
# caller-private helper would work in one context and silently break in the
# other. See mpr_sa_tmpfile below.
#
# Tunables (env, with defaults):
#   GC_MPR_SA_CACHE_TTL       seconds a base-rescan verdict is trusted before
#                             re-triggering (default 3600). DB-publication
#                             propagation lags hours behind an advisory's
#                             `published` timestamp (cairn), so even this
#                             default is conservative relative to how fast
#                             the underlying signal actually moves; kept
#                             short anyway so a genuine same-day fix on base
#                             is picked up without a long stale window.
#   GC_MPR_SA_TRIGGER_TIMEOUT max seconds to wait for a triggered base
#                             workflow_dispatch run to appear and complete
#                             (default 900)

: "${GC_MPR_SA_CACHE_TTL:=3600}"
: "${GC_MPR_SA_TRIGGER_TIMEOUT:=900}"

# ---------------- shared helpers ----------------

# mpr_sa_slug <text>: lowercase, non [a-z0-9] -> '-', squeezed, trimmed.
# For building filesystem-path and marker-comment segments out of a check
# name or ref that may contain spaces/slashes.
mpr_sa_slug() {
    printf '%s' "$1" \
        | tr '[:upper:]' '[:lower:]' \
        | tr -c 'a-z0-9' '-' \
        | sed -e 's/-\{2,\}/-/g' -e 's/^-//' -e 's/-$//'
}

# mpr_sa_tmpfile: scratch file for this lib's own use (fix-bead body text).
# Self-contained on purpose -- see the file header for why this must not
# reach for a caller-private helper like mpr_tmpfile or mpr_work_root.
# A plain $TMPDIR file is fine here: this is a short-lived text body, not
# the large clone mpr_work_root's tmpfs-avoidance rationale is about.
mpr_sa_tmpfile() {
    mktemp "${TMPDIR:-/tmp}/mpr-sa-body.XXXXXX"
}

# mpr_sa_cache_path ARTIFACT_ROOT OWNER REPO CHECK_NAME REF
#   Print the per-(check,ref) base-rescan verdict cache path, creating the
#   parent dir. Mirrors mpr_merge_block_path's explicit-args shape
#   (hold-notice-lib.sh) rather than reading ARTIFACT_ROOT/REPO_FULL itself.
mpr_sa_cache_path() {
    local artifact_root="$1" owner="$2" repo="$3" check_name="$4" ref="$5"
    local dir="${artifact_root}/${owner}-${repo}/scanner-advisory/$(mpr_sa_slug "$check_name")"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/%s.json\n' "$abs" "$(mpr_sa_slug "$ref")"
}

# ---------------- (a) declared + not required by the live ruleset ----------------

# mpr_sa_workflow_for_check <check-name>: print the workflow file declared
# for this check in repo-policy.py's scanner_advisory_checks map, or empty
# if this check isn't declared (not eligible for consideration at all).
# Read live, same idiom as is_our_own_pr()'s own_authors read (gm-li7zdq) --
# not the possibly-stale review-decision.json snapshot -- because
# eligibility here is exemption-granting, not merely informational.
mpr_sa_workflow_for_check() {
    local check_name="$1"
    local pack_dir="${PACK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
    local policy_json
    policy_json="$(python3 "$pack_dir/scripts/repo-policy.py" "${REPO_FULL:-}" 2>/dev/null)" || policy_json='{}'
    jq -r --arg c "$check_name" '.scanner_advisory_checks[$c] // ""' <<<"$policy_json" 2>/dev/null
}

# mpr_sa_check_name_for_tool <tool-name>: print the scanner_advisory_checks
# key (rollup check name) declared for this code-scanning alert's tool.name
# in repo-policy.py's scanner_advisory_alert_tools map, or empty if this tool
# isn't declared (not eligible for consideration at all). Bridges the two
# GitHub surfaces a code-scanning alert and a CI rollup check each name a
# scanner with -- codeql-precheck.sh has only the former (tool.name, e.g.
# "govulncheck"); every other function in this file keys off the latter
# (rollup check name, e.g. "Go module vulnerabilities"). See
# repo-policy.py's scanner_advisory_alert_tools comment for why the two
# vocabularies differ. Same live-read idiom as mpr_sa_workflow_for_check,
# for the same reason: exemption-granting, not merely informational.
mpr_sa_check_name_for_tool() {
    local tool_name="$1"
    local pack_dir="${PACK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
    local policy_json
    policy_json="$(python3 "$pack_dir/scripts/repo-policy.py" "${REPO_FULL:-}" 2>/dev/null)" || policy_json='{}'
    jq -r --arg t "$tool_name" '.scanner_advisory_alert_tools[$t] // ""' <<<"$policy_json" 2>/dev/null
}

# mpr_sa_check_is_required <check-name>: 0 (true) if the live ruleset says
# this check IS required, 1 (false) only on a POSITIVE confirmation that it
# is not.
#
# FAILS CLOSED -- the opposite of main-ci-watcher.py's required_check_contexts,
# which fails OPEN (an empty/undeterminable required set there means "don't
# filter, alert on everything": safe for an alerting use case). This
# predicate GRANTS a merge-blocking exemption instead, and three prior
# hand-maintained required-check lists already silently drifted from the
# truth; a live read that quietly degrades toward permissiveness on a fetch
# hiccup would recreate that same failure mode at higher stakes. Only an
# explicit, well-formed "false" flips this to not-required -- anything else
# (unknown ruleset, fetch failure, malformed JSON) stays "required".
mpr_sa_check_is_required() {
    local check_name="$1"
    local pack_dir="${PACK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
    local policy_json ruleset_id rules_json verdict
    policy_json="$(python3 "$pack_dir/scripts/repo-policy.py" "${REPO_FULL:-}" 2>/dev/null)" || policy_json='{}'
    ruleset_id="$(jq -r '.branch_protection_ruleset_id // empty' <<<"$policy_json" 2>/dev/null)"
    [[ -n "$ruleset_id" ]] || return 0

    rules_json="$(gh api "repos/$REPO_FULL/rulesets/$ruleset_id" 2>/dev/null)"
    [[ -n "$rules_json" ]] || return 0

    verdict="$(jq -r --arg c "$check_name" '
        if (.rules? | type) != "array" then "unknown" else
          ( [ .rules[]? | select(.type == "required_status_checks")
              | .parameters.required_status_checks[]?.context ]
            | index($c) != null )
        end
    ' <<<"$rules_json" 2>/dev/null)"

    [[ "$verdict" == "false" ]] && return 1
    return 0
}

# ---------------- (b)+(c) reproduces on base, without the diff ----------------

# mpr_sa_trigger_and_wait WORKFLOW_FILE BASE_REF: dispatch WORKFLOW_FILE
# against BASE_REF, wait for a NEW run (distinct from whatever was already
# the latest for that workflow+branch) to appear and complete, print its
# conclusion (success|failure|... or "unknown" on any timeout/fetch issue).
mpr_sa_trigger_and_wait() {
    local workflow_file="$1" base_ref="$2"
    local prior_id new_id elapsed=0 view_json status

    prior_id="$(gh run list -R "$REPO_FULL" --workflow "$workflow_file" --branch "$base_ref" \
        --limit 1 --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null)"

    if ! gh workflow run "$workflow_file" -R "$REPO_FULL" --ref "$base_ref" >/dev/null 2>&1; then
        printf 'unknown\n'
        return 1
    fi

    new_id=""
    while [[ $elapsed -lt $GC_MPR_SA_TRIGGER_TIMEOUT ]]; do
        new_id="$(gh run list -R "$REPO_FULL" --workflow "$workflow_file" --branch "$base_ref" \
            --limit 1 --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null)"
        [[ -n "$new_id" && "$new_id" != "$prior_id" ]] && break
        new_id=""
        sleep "$CI_POLL_INTERVAL"
        elapsed=$((elapsed + CI_POLL_INTERVAL))
    done
    if [[ -z "$new_id" ]]; then
        printf 'unknown\n'
        return 1
    fi

    view_json=""
    while [[ $elapsed -lt $GC_MPR_SA_TRIGGER_TIMEOUT ]]; do
        view_json="$(gh run view "$new_id" -R "$REPO_FULL" --json status,conclusion 2>/dev/null)"
        status="$(jq -r '.status // "unknown"' <<<"$view_json" 2>/dev/null)"
        [[ "$status" == "completed" ]] && break
        sleep "$CI_POLL_INTERVAL"
        elapsed=$((elapsed + CI_POLL_INTERVAL))
    done
    jq -r '.conclusion // "unknown"' <<<"$view_json" 2>/dev/null
}

# mpr_sa_reproduces_on_base CHECK_NAME WORKFLOW_FILE: 0 if a fresh re-scan
# of the PR's base branch also fails this check (properties b+c jointly
# satisfied); 1 otherwise, including when the PR is behind base (see file
# header for why that precondition is load-bearing, not extra caution).
mpr_sa_reproduces_on_base() {
    local check_name="$1" workflow_file="$2"
    local base_ref head_sha behind

    base_ref="$(gh api "repos/$REPO_FULL/pulls/$PR_NUMBER" --jq '.base.ref' 2>/dev/null)"
    [[ -n "$base_ref" && "$base_ref" != "null" ]] || base_ref="main"

    head_sha="$(gh pr view -R "$REPO_FULL" "$PR_NUMBER" --json headRefOid --jq '.headRefOid' 2>/dev/null)"
    [[ -n "$head_sha" && "$head_sha" != "null" ]] || return 1

    # Compare head...base (args swapped from the usual base...head) so the
    # response's ahead_by field reports base-ahead-of-head, i.e. how many
    # commits the PR is BEHIND base -- reusing the existing compare fake
    # (and its ahead_by knob) rather than adding a behind_by-specific one.
    behind="$(gh api "repos/$REPO_FULL/compare/${head_sha}...${base_ref}" --jq '.ahead_by // 0' 2>/dev/null)"
    [[ "${behind:-0}" -eq 0 ]] || return 1

    local artifact_root="${ARTIFACT_ROOT:-.gc/maintainer-pr-review}"
    local owner="${REPO_FULL%%/*}" repo="${REPO_FULL#*/}"
    local cache_file
    cache_file="$(mpr_sa_cache_path "$artifact_root" "$owner" "$repo" "$check_name" "$base_ref")"

    if [[ -f "$cache_file" ]]; then
        local cached_ts now age cached_verdict
        cached_ts="$(jq -r '.checked_at // 0' "$cache_file" 2>/dev/null || echo 0)"
        now="$(date +%s)"
        age=$((now - cached_ts))
        if [[ "$age" -lt "$GC_MPR_SA_CACHE_TTL" ]]; then
            cached_verdict="$(jq -r '.conclusion // "unknown"' "$cache_file" 2>/dev/null)"
            [[ "$cached_verdict" == "failure" ]]
            return $?
        fi
    fi

    local conclusion
    conclusion="$(mpr_sa_trigger_and_wait "$workflow_file" "$base_ref")"
    jq -n --arg c "$conclusion" --argjson ts "$(date +%s)" \
        '{conclusion: $c, checked_at: $ts}' > "$cache_file" 2>/dev/null || true

    [[ "$conclusion" == "failure" ]]
}

# ---------------- (d) + mandatory emergency-fix routing ----------------

# mpr_sa_existing_fix_bead RIG CHECK_NAME: print the id of an already-open
# p1 bead tracking this check's repo-wide fix, or nothing if none exists.
# Mirrors main-ci-watcher.py's existing_open_bead_for matching rule (title
# contains the check name AND "on <repo>"). Fails OPEN (empty -> "no
# existing bead") on a list/parse failure: the asymmetric-safety twin of
# mpr_sa_check_is_required's fail-closed -- the worst case here is one
# harmless duplicate bead, not an ungrounded merge exemption.
mpr_sa_existing_fix_bead() {
    local rig="$1" check_name="$2"
    local list_json
    list_json="$(gc bd --rig "$rig" list --status=open --priority=p1 --json 2>/dev/null)"
    [[ -n "$list_json" ]] || return 0
    jq -r --arg chk "$check_name" --arg on "on ${REPO_FULL}" '
        [ .[]? | select((.title // "") as $t | ($t | contains($chk)) and ($t | contains($on))) ]
        | (first // {}) | .id // empty
    ' <<<"$list_json" 2>/dev/null
}

# mpr_sa_ensure_fix_bead CHECK_NAME: ensure a tracked, routed p1 bead exists
# for this check's repo-wide fix; print its id. Idempotent (dedups via
# mpr_sa_existing_fix_bead first). Models commands/publish-review.sh's
# file_self_review_bead() exactly (create -> parse id -> sling -> clear
# assignee; sling failure warns but never aborts, since the bead itself is
# the source of truth and an unrouted bead is still a tracked one) with
# --type bug --priority p1, matching main-ci-watcher.py's file_bead (a real
# CI-red signal, not a review-feedback backlog item).
mpr_sa_ensure_fix_bead() {
    local check_name="$1"
    local rig
    rig="$(mpr_repo_to_rig "$REPO_FULL")"
    if [[ -z "$rig" ]]; then
        echo "[scanner-advisory] no rig mapping for $REPO_FULL -- cannot file/route the required fix bead" >&2
        return 1
    fi

    local existing
    existing="$(mpr_sa_existing_fix_bead "$rig" "$check_name")"
    if [[ -n "$existing" ]]; then
        printf '%s\n' "$existing"
        return 0
    fi

    local title="Scanner advisory fix: ${check_name} red on ${REPO_FULL} (repo-wide, gm-qq561t)"
    local body_path
    body_path="$(mpr_sa_tmpfile)"
    {
        echo "\`$check_name\` is red on $REPO_FULL and is currently being treated as"
        echo "ADVISORY (not merge-blocking) under gm-qq561t's scanner-advisory"
        echo "exception: it is not required by the live branch-protection ruleset,"
        echo "and a fresh re-scan of the base branch (same workflow, same pinned"
        echo "scanner version) reproduces the same failure independent of any PR's"
        echo "diff."
        echo
        echo "This bead tracks the REPO-WIDE fix. The exception stays in force only"
        echo "while a repo-wide fix is tracked (property d) -- closing this without"
        echo "fixing the underlying issue re-opens every PR to the block the next"
        echo "time this check runs."
    } > "$body_path"

    local create_out
    if ! create_out="$(gc bd --rig "$rig" create \
        --title "$title" \
        --description "$(cat "$body_path")" \
        --type bug \
        --priority p1 2>&1)"; then
        echo "[scanner-advisory] gc bd create failed for $check_name on $REPO_FULL: $create_out" >&2
        rm -f "$body_path"
        return 1
    fi
    rm -f "$body_path"

    # Parse the new bead id from the success line, same as
    # publish-review.sh's file_self_review_bead: bd's "Created issue: <id>
    # — <title>" is canonical; older outputs may say "Created: <id>".
    local new_id=""
    while IFS= read -r line; do
        case "$line" in
            *Created\ issue:*|*Created:*)
                for token in $line; do
                    case "$token" in
                        *-*)
                            local clean="${token//[^A-Za-z0-9-]/}"
                            if [[ -n "$clean" && "$clean" != "Created" ]]; then
                                new_id="$clean"
                                break
                            fi
                            ;;
                    esac
                done
                ;;
        esac
        [[ -n "$new_id" ]] && break
    done <<<"$create_out"

    if [[ -z "$new_id" ]]; then
        echo "[scanner-advisory] could not parse bead id from: $create_out" >&2
        return 1
    fi

    # Never aborts past this point: the bead is filed either way, and a
    # routing failure must be loud (ready queues never self-drain, gm-0ypdi)
    # rather than swallowed.
    if ! gc sling "$rig/builder" "$new_id" --nudge >/dev/null; then
        echo "[scanner-advisory] WARNING: bead $new_id was filed but NOT routed to $rig/builder -- it is UNROUTED and no agent will claim it; route it by hand" >&2
    fi
    gc bd --rig "$rig" update "$new_id" --assignee="" >/dev/null 2>&1 || true

    printf '%s\n' "$new_id"
}

# ---------------- record the advisory on the PR ----------------

# mpr_sa_post_advisory_comment CHECK_NAME BEAD_ID: post a one-time PR
# comment recording that CHECK_NAME is advisory-only and naming the
# tracked fix bead. Dedups via a hidden marker, mirroring stale-cr-
# reconcile.sh's already_acked()/post_ack_comment() idiom, reusing the same
# /issues/{}/comments read those use -- no new fake-gh.sh surface needed.
# Best-effort: a failed post is not a reason to withhold the exemption, the
# same way publish-review.sh treats its own bead-link PR comment.
mpr_sa_post_advisory_comment() {
    local check_name="$1" bead_id="$2"
    local marker="<!-- mpr-scanner-advisory check=$(mpr_sa_slug "$check_name") -->"

    local comments
    comments="$(gh api "repos/$REPO_FULL/issues/$PR_NUMBER/comments" --paginate 2>/dev/null)"
    [[ -n "$comments" ]] || comments='[]'
    if jq -e --arg n "$marker" 'any(.[]?; (.body // "") | contains($n))' <<<"$comments" >/dev/null 2>&1; then
        return 0
    fi

    local body
    body="$(cat <<EOF
\`$check_name\` is red on this PR but is being treated as **advisory** (not merge-blocking), per gm-qq561t:

- not required by this repo's live branch-protection ruleset
- a fresh re-scan of the base branch (same workflow, same pinned scanner version) reproduces the same failure independent of this PR's diff — nothing in this PR caused it, and nothing in this PR can fix it
- repo-wide fix tracked: \`$bead_id\`

$marker
EOF
)"
    gh pr comment -R "$REPO_FULL" "$PR_NUMBER" --body "$body" >/dev/null 2>&1
}

# ---------------- orchestrator ----------------

# mpr_sa_all_failures_exempt: 0 iff EVERY currently-failing check is a
# declared scanner_advisory_checks entry and satisfies (a)+(b)+(c); 1
# otherwise (including "nothing is failing", which this is never meant to
# be asked about -- the caller only reaches this from the failing-CI
# branch). Two passes over the failing set on purpose: verify-all first,
# act (file bead + post comment) second, so the emergency-fix arm is never
# filed for a check that turns out not to be exempt, and the exemption is
# never granted without the fix arm having been filed for EVERY exempt
# check.
mpr_sa_all_failures_exempt() {
    local rollup names
    rollup="$(fetch_ci_rollup)" || return 1
    [[ -z "$rollup" ]] && return 1
    names="$(printf '%s' "$rollup" | mpr_rollup_failing_names)"
    [[ -z "$names" ]] && return 1

    local -a checks=() exempt_checks=()
    IFS=',' read -r -a checks <<< "$names"

    local raw trimmed workflow
    for raw in "${checks[@]}"; do
        trimmed="${raw# }"
        [[ -z "$trimmed" ]] && continue
        workflow="$(mpr_sa_workflow_for_check "$trimmed")"
        [[ -n "$workflow" ]] || return 1
        mpr_sa_check_is_required "$trimmed" && return 1
        mpr_sa_reproduces_on_base "$trimmed" "$workflow" || return 1
        exempt_checks+=("$trimmed")
    done
    [[ ${#exempt_checks[@]} -gt 0 ]] || return 1

    local check bead_id
    for check in "${exempt_checks[@]}"; do
        bead_id="$(mpr_sa_ensure_fix_bead "$check")" || return 1
        mpr_sa_post_advisory_comment "$check" "$bead_id"
    done
    return 0
}
