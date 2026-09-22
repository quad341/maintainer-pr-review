#!/usr/bin/env bash
#
# codeql-precheck.sh — query open CodeQL (and other code-scanning) alerts
# on a PR's merge ref, producing a deterministic fact synthesis can rely on,
# and mark which of those alerts are actually IN SCOPE for this PR's diff.
#
# Motivation (gm-4als58, 2026-05-17): the ensemble synthesis confidently
# misread a CodeQL aggregate FAILURE as "stale zombie GHAS check" because
# every `Analyze (...)` shard had SUCCESS conclusion. "Analyze SUCCESS"
# only means the scan ran cleanly — alerts are the orthogonal axis. The
# aggregate goes RED when there are unresolved alerts affecting the merge
# ref, and that's exactly what was happening on gascity#2145 (alert #14,
# go/allocation-size-overflow, high severity, blocking admin merge).
#
# This helper does the cheap API call before synthesis runs so the
# orchestrator can both (a) tell the synthesizer about it, and (b) apply
# a deterministic post-synthesis guard that vetoes merge categories when
# open alerts exist on the merge ref.
#
# ---------------------------------------------------------------------------
# SCOPING — why a raw open-alert COUNT is not a usable gate (ga-nlpq9q,
# from the research on ga-5vh1ct, 2026-08-19)
# ---------------------------------------------------------------------------
#
# `code-scanning/alerts` is a REPO-wide feed, not a PR-wide one. Every tool
# wired into GHAS lands in it, and most of what lands is content-independent
# of any given diff. Measured on gastownhall/gascity, 2026-08-19 — 66 open
# alerts, of which exactly ONE was a source finding:
#
#   Trivy        46   container-image paths (usr/bin/gh, usr/local/bin/dolt,
#                     library/gc-mcp-mail) — never a repo path at all
#   Scorecard    15   repo posture (workflows, Dockerfiles), 4 of them
#                     carrying the no-file sentinel below
#   govulncheck   4   go.mod — the dependency manifest, not the caller
#   CodeQL        1   internal/productmetrics/pause.go — a real source finding
#
# A gate keyed on "count > 0" therefore vetoes EVERY pull request forever,
# regardless of content: confirmed against three PRs with disjoint file sets,
# none of which touched an alert's own path. That is not a security control,
# it is an outage with a security-shaped name — and the failure is invisible,
# because each individual veto looks like the gate working.
#
# THE RULE, and it is deliberately the whole rule:
#
#   An alert is in scope for a PR iff its `location.path` exactly matches one
#   of the PR's changed-file paths.
#
# One rule, no per-tool branching, and it is correct for all four tools by
# construction rather than by coincidence:
#
#   * CodeQL      — a real source location, so it matches iff the PR touches
#                   that file. The originally-motivating case still fires.
#   * govulncheck — the path is the manifest (go.mod), so it matches iff the
#                   PR changes dependencies. A PR that bumps into a known-
#                   vulnerable transitive dep is still correctly vetoed; a PR
#                   that never opens go.mod is correctly not.
#   * Trivy       — the path is inside a built image, so it structurally
#                   cannot intersect a repo diff, and never vetoes.
#   * Scorecard   — file-level checks match iff the PR touches that exact
#                   workflow/Dockerfile; repo-level checks carry the sentinel
#                   and structurally never match.
#
# SINGLE RESPONSIBILITY — the guard against this growing back into an outage:
# this script answers "is this alert about a file this PR changed?" and
# NOTHING else. It does not rank tools, weight severities, allowlist rules,
# or decide dispositions. Every one of those is a policy question, and policy
# belongs to synthesis and to review-pr.sh's guard — which is exactly why the
# rejected alternative (filter to tool == CodeQL) is strictly worse: it is a
# tool allowlist wearing a scope rule's clothes, and it would silently drop
# the legitimate "this PR's own go.mod bump introduces a CVE" case.
#
# Recording is unconditional and complete: both counts, the changed-file list
# that was compared against, and a per-alert `in_scope` flag are always
# emitted, so the scoping decision is auditable after the fact. WHETHER a
# veto fires from the in-scope count or the total is review-pr.sh's call
# (GC_MPR_CODEQL_VETO_SCOPE) — this script never decides.
#
# FAIL-SAFE: if the changed-file set cannot be established, the scope is
# UNKNOWN, and an unknown scope is never read as "nothing in scope." Every
# alert is marked in scope and the gate behaves exactly as it did before this
# change. Over-holding on a tooling hiccup is a deliberate trade.
#
# ---------------------------------------------------------------------------
# BASELINE — why scoping alone still holds every dependency PR (gm-k79i1u)
# ---------------------------------------------------------------------------
#
# Scoping answers "is this alert about a file this PR changed?". It does NOT
# answer "did this PR cause it", and for one common shape those differ. The
# alerts a dependency scanner files land on the MANIFEST — go.mod — so ANY PR
# that bumps a dependency scopes in every advisory already open against that
# manifest, and is vetoed for findings it did not introduce. Measured on
# gastownhall/gascity, 2026-08-19: four govulncheck advisories sit open on
# go.mod, so in_scope_alert_count == 4 and the veto fires for a PR whose own
# bump introduced none of them. For a Go repo that is the common case, not a
# corner: the whole point of a dependency PR is to touch the file the scanner
# reports against.
#
# The merge ref is `main + this PR`, so it INHERITS everything open on main by
# construction. Comparing it against nothing therefore asks "does main have an
# alert here", not "does this PR add one". Scoping narrowed which alerts are
# consulted; it did not introduce a baseline, so the original defect survived
# inside the scoped set.
#
# THE SECOND RULE, applied AFTER the scope rule (both are additive; neither
# subsumes the other):
#
#   An in-scope alert counts against the PR iff it is ALSO absent from the
#   PR's base ref — i.e. this PR introduced it.
#
# IDENTITY IS THE ALERT `number`, deliberately not (rule_id, path). A
# code-scanning alert is a repo-scoped entity with a stable number, and the
# `ref` filter selects which alerts have an instance on that ref — so an alert
# inherited from main is literally the SAME entity in both answers, and a
# genuinely new finding gets a number that is not in the base set. Matching on
# (rule_id, path) instead would treat a real SECOND finding of the same rule in
# the same file as pre-existing and let it merge. That is a false pass, which
# is the one direction this gate must never fail in; precision here is the safe
# choice rather than the risky one.
#
# COST: the base query runs ONLY when the scoped count is non-zero. If nothing
# is in scope there is no veto for a baseline to soften, so the fetch is pure
# cost, and the common path keeps exactly the API-call count it had before.
# Same shape as the docs-render gate, which materializes its base tree only
# when the head actually fails (see docs/docs-render-gate.md § baseline-aware).
#
# FAIL-SAFE, in the same direction as the scope fail-safe: if the base ref or
# its alerts cannot be fetched, the baseline is UNKNOWN and every in-scope
# alert stays net-new — the veto behaves exactly as it did before this change.
# A tooling hiccup must never silently disarm a security gate, and `base_status`
# makes the degradation a field rather than something inferred from a count.
#
# ---------------------------------------------------------------------------
# SCANNER ADVISORY EXCEPTION (gm-p6pkzr) — parity with gm-qq561t
# ---------------------------------------------------------------------------
#
# Scoping and baseline (above) both narrow which alerts COUNT. This is the
# one thing that can flip an alert OFF net_new entirely, and only for the
# same narrow reason ci-gate-lib.sh's CI-polling path already accepts: a
# repo-wide vulnerability-scanner red that is not this PR's fault and not
# this PR's to fix. It reuses scanner-advisory-lib.sh UNCHANGED — see that
# file's header for the exact four properties required — and only bridges
# the vocabulary gap between a code-scanning alert's `tool.name` (what this
# script has) and the CI rollup check name every scanner-advisory-lib.sh
# function keys off (what it needs), via repo-policy.py's
# scanner_advisory_alert_tools map.
#
# ALL FOUR properties must hold, checked live, for the alert's TOOL as a
# whole (see apply_scanner_advisory_exemption for why grouping by tool,
# rather than evaluating per alert, is still correct):
#   (a) declared in scanner_advisory_alert_tools AND scanner_advisory_checks,
#       and NOT required by the live branch-protection ruleset
#   (b)+(c) a fresh re-scan of the merge base (no diff) also fails
#   (d) a repo-wide fix bead exists, or is filed now (mandatory, not optional)
#
# Applied to net_new only — NEVER to in_scope, in_scope_alert_count, or
# open_alert_count. net-new is the veto scope review-pr.sh applies by
# default (GC_MPR_CODEQL_VETO_SCOPE), and the one gm-qq561t's own exception
# narrows; the wider scopes (changed-files, repo-wide) are a human's
# deliberate escalation/rollback lever, and this exception must never
# silently defeat a widened choice. Same reason it is this specific
# four-property test and not a general "non-required reds are advisory"
# rule — that broader rule was explicitly rejected (operator ruling, memory
# operator-ruling-red-ci-special-case-not-general-relaxation).
#
# CodeQL can never qualify: it has no scanner_advisory_alert_tools entry, by
# construction (repo-policy.py) — gm-4als58, this script's original
# motivation, is a real source finding and must keep blocking.
#
# An exempted alert gains two fields: advisory_exempt: true, and
# advisory_fix_bead: "<bead-id>" naming the tracked repo-wide fix.
#
# Usage:
#   codeql-precheck.sh <owner/repo> <pr-number>
#
# Output (stdout, JSON):
#   {
#     "status": "ok" | "unavailable" | "error",
#     "open_alert_count": <int> | null,        # TOTAL open alerts on the ref
#     "in_scope_alert_count": <int> | null,    # of those, in this PR's diff
#     "net_new_alert_count": <int> | null,     # of THOSE, absent from the base ref
#     "alerts": [ {number, rule_id, severity, path, tool, state,
#                  in_scope, net_new,
#                  advisory_exempt, advisory_fix_bead}, ... ],  # last two:
#                                    # only on an alert exempted under the
#                                    # scanner advisory exception (gm-p6pkzr);
#                                    # absent otherwise.
#     "changed_files": [ "<path>", ... ],      # what in_scope was computed against
#     "changed_files_status": "ok" | "empty" | "error" | "skipped",
#     "base_ref": "refs/heads/<branch>" | null,  # what net_new was computed against
#     "base_alert_count": <int> | null,          # total open on the base ref
#     "base_status": "ok" | "unavailable" | "error" | "skipped",
#     "ref_queried": "refs/pull/<n>/merge" | "refs/pull/<n>/head" | null,
#     "reason": "<human note>"   # always present, explains status
#   }
#
#   Invariants, whenever status == "ok":
#       in_scope_alert_count == ([.alerts[] | select(.in_scope)] | length)
#       net_new_alert_count  == ([.alerts[] | select(.net_new)]  | length)
#       net_new implies in_scope, for every alert — the baseline only ever
#       NARROWS the scoped set, so:
#           net_new_alert_count <= in_scope_alert_count <= open_alert_count
#       advisory_exempt implies NOT net_new, for every alert (gm-p6pkzr) —
#           the exception only ever narrows net_new further, so the chain
#           above still holds unchanged.
#
#   `changed_files_status` values:
#     ok       — the list was fetched and is non-empty; in_scope is a real answer
#     empty    — fetched, but listed no files. review-pr.sh has already exited on
#                an empty diff by the time this runs, so this is inconsistent
#                rather than informative → treated as UNKNOWN (fail-safe).
#     error    — the fetch failed → UNKNOWN (fail-safe).
#     skipped  — nothing to scope (no open alerts, or alerts unavailable), so
#                the call was never made.
#   Under `empty` and `error`, every alert carries in_scope: true and
#   in_scope_alert_count == open_alert_count. That keeps the invariant above
#   true and makes the degradation visible in one field instead of implied by
#   a count that silently means something else.
#
#   `base_status` values — the same shape, one level down:
#     ok          — the base ref's open alerts were fetched; net_new is a real
#                   answer and pre-existing findings have been subtracted.
#     unavailable — code scanning answered 403/404 for the base ref.
#     error       — the base branch name or its alerts could not be fetched.
#     skipped     — nothing was in scope, so no veto existed for a baseline to
#                   soften and the call was never made.
#   Under every value except `ok`, net_new mirrors in_scope exactly and
#   net_new_alert_count == in_scope_alert_count — the pre-gm-k79i1u behavior.
#
# Exit codes:
#   0 — always (this is a precheck; never block the pipeline on tooling)
#
# The pipeline must always continue. On error/unavailable, downstream
# logic should treat unknown-alert-state as "do not trust 'zombie GHAS'
# reasoning" — see review-pr.sh post-synthesis guard for the policy.

set -u
set -o pipefail

usage() {
    cat >&2 <<'EOF'
Usage: codeql-precheck.sh <owner/repo> <pr-number>
EOF
    exit 2
}

[[ $# -eq 2 ]] || usage
REPO_FULL="$1"
PR_NUMBER="$2"

# gm-p6pkzr: pulls in ci-gate-lib.sh (transitively ci-state-lib.sh and
# scanner-advisory-lib.sh) so apply_scanner_advisory_exemption() below can
# reuse the exact four-property scanner-advisory mechanism gm-qq561t gave
# the CI-polling path, instead of re-deriving it here. Safe under this
# script's own `set -u`: ci-gate-lib.sh's header contract promises sourcing
# it only defines functions and never produces output or mutates state, and
# nothing it defines is dereferenced until this script actually calls
# mpr_sa_* below — CI_POLL_INTERVAL picks up ci-gate-lib.sh's own tunable
# default, and this script never touches RUN_DIR/CATEGORY/NO_MERGE/publish/
# escalate_to_human_hold, which are what that file's OTHER functions need
# from THEIR caller, not what sourcing it needs. Idempotent-sourcing guard,
# the same idiom ci-gate-lib.sh itself already uses twice.
if ! declare -F mpr_sa_all_failures_exempt >/dev/null 2>&1; then
    . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ci-gate-lib.sh"
fi

# GitHub's stand-in `location.path` for an alert with no file location —
# repo-level Scorecard checks carry this sentence verbatim (4 of the 15
# Scorecard alerts on gascity, 2026-08-19). It is prose, not a path, so it
# could never match a real changed file; matching it EXPLICITLY is what
# documents the case at the point of use, and keeps a repo that happens to
# contain a file of that name from scoping itself in by accident.
NO_FILE_SENTINEL="no file associated with this alert"

# Temp-file hygiene (gm-a49jw). query_alerts() removes its scratch file on both
# of its own paths, so this is not covering a leak that happens today — it covers
# the ones the code cannot: a signal between mint and `rm`, and any future path
# added past the existing cleanup. Trapping the containing directory means new
# code inherits the property instead of having to remember it. The template also
# replaces a bare `mktemp`, whose /tmp/tmp.XXXXXXXXXX output is unattributable
# once orphaned.
MPR_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mpr-codeql-precheck.XXXXXX")"
trap 'rm -rf "$MPR_TMP_DIR"' EXIT

emit_json() {
    # $1 status, $2 count-or-null, $3 alerts-array-json, $4 ref-or-null, $5 reason
    # $6 in-scope-count-or-null (default null), $7 changed-files array (default []),
    # $8 changed-files status (default "skipped"),
    # $9 net-new-count-or-null (default null), $10 base ref (default ""),
    # $11 base status (default "skipped"), $12 base-alert-count-or-null (default null),
    # $13 newest-alert-update-or-empty (default "" -> null; gm-vqxs0m FIX3 -- the
    # most recent updated_at/created_at across the alerts returned for this ref,
    # i.e. how fresh the code-scanning data itself is, independent of when this
    # precheck happened to run)
    jq -n \
        --arg status "$1" \
        --argjson count "$2" \
        --argjson alerts "$3" \
        --arg ref "$4" \
        --arg reason "$5" \
        --argjson in_scope_count "${6:-null}" \
        --argjson changed_files "${7:-[]}" \
        --arg changed_files_status "${8:-skipped}" \
        --argjson net_new_count "${9:-null}" \
        --arg base_ref "${10:-}" \
        --arg base_status "${11:-skipped}" \
        --argjson base_alert_count "${12:-null}" \
        --arg newest_alert_update "${13:-}" \
        '{
            status: $status,
            open_alert_count: $count,
            in_scope_alert_count: $in_scope_count,
            net_new_alert_count: $net_new_count,
            alerts: $alerts,
            changed_files: $changed_files,
            changed_files_status: $changed_files_status,
            base_ref: (if $base_ref == "" then null else $base_ref end),
            base_alert_count: $base_alert_count,
            base_status: $base_status,
            ref_queried: (if $ref == "" then null else $ref end),
            newest_alert_update: (if $newest_alert_update == "" then null else $newest_alert_update end),
            reason: $reason
        }'
}

# Merge a stream of per-page JSON arrays into one array. `jq -s` collects the
# stream into an array-of-arrays and `add` concatenates them; an empty stream
# adds to null. A non-array page body (the error object a non-200 returns)
# collapses to [] — those statuses are decided from the HTTP status line, never
# from the body, so nothing downstream reads the collapsed value.
merge_pages() {
    jq -c -s '(add // []) | if type == "array" then . else [] end' 2>/dev/null \
        || printf '[]\n'
}

# Query strategy: prefer the merge ref (what would land on main if merged
# now), fall back to the head ref if the merge ref is unindexed (happens
# when the PR is CONFLICTING and GitHub hasn't created refs/pull/N/merge).
query_alerts() {
    local ref="$1"
    local body status
    local tmp
    tmp="$(mktemp "$MPR_TMP_DIR/alerts.XXXXXX")"
    # --include emits the HTTP status as the first line so we can distinguish
    # "200 with empty array" (real: no alerts) from "404/403" (code scanning
    # not enabled or repo private to us) and "200 with array" (real alerts).
    #
    # --paginate (ga-nlpq9q FR6): without it this silently truncated at the
    # first 100 alerts. gascity sat at 66 open on 2026-08-19 — one bad week
    # from a gate that reads "0 alerts" off a page it never fetched, which
    # fails OPEN and is invisible because a short array looks exactly like a
    # clean repo.
    #
    # The two flags compose, but gh emits a FULL header block per PAGE: the
    # output is (head, blank, body) repeated N times — 33 such blocks at
    # per_page=2 against the live repo. "Everything after the first blank
    # line" therefore splices page 2's headers into the JSON and produces a
    # parse error, so strip head blocks per page and merge the bodies.
    if ! gh api \
        --include \
        --paginate \
        "repos/$REPO_FULL/code-scanning/alerts?state=open&ref=$ref&per_page=100" \
        > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        printf '404\n[]\n'
        return
    fi
    status="$(awk 'NR==1 {print $2; exit}' "$tmp")"
    # Header lines never begin with `[` or `{`, and a compact JSON body never
    # begins with `HTTP/`, so the two are separable without parsing either.
    body="$(awk '
        /^HTTP\// { inhead = 1; next }
        inhead && /^\r?$/ { inhead = 0; next }
        inhead { next }
        { print }
    ' "$tmp")"
    rm -f "$tmp"
    # gh api emits a JSON value (object on error, array on success).
    if [[ -z "$body" ]]; then
        body="[]"
    fi
    body="$(printf '%s\n' "$body" | merge_pages)"
    [[ -n "$body" ]] || body="[]"
    printf '%s\n%s\n' "$status" "$body"
}

# Fetch the PR's changed-file paths — the scope that alerts are intersected
# against. Prints two lines: a status (ok|empty|error) and a compact JSON array.
#
# `pulls/<n>/files` rather than `gh pr diff --name-only` on purpose: it is
# base...head computed by GitHub over the PR resource itself, so it neither
# depends on a local checkout nor drifts from whichever ref the alerts fetch
# actually landed on (the merge ref, or the head-ref fallback above). That is
# what removes the TOCTOU between "the ref the alerts describe" and "the files
# we compared them to" instead of merely narrowing it.
#
# Raw JSON + local jq rather than `gh --jq '.[].filename'`: the pagination
# merge is then the same shape as query_alerts', and one flag's behavior is
# not load-bearing in two different ways in the same file.
query_changed_files() {
    local tmp paths count
    tmp="$(mktemp "$MPR_TMP_DIR/files.XXXXXX")"
    if ! gh api \
        --paginate \
        "repos/$REPO_FULL/pulls/$PR_NUMBER/files?per_page=100" \
        > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        printf 'error\n[]\n'
        return
    fi
    paths="$(jq -c -s '[ (add // [])[]? | .filename // empty ]' "$tmp" 2>/dev/null)"
    rm -f "$tmp"
    if [[ -z "$paths" ]]; then
        printf 'error\n[]\n'
        return
    fi
    count="$(printf '%s' "$paths" | jq 'length' 2>/dev/null || printf '0')"
    if [[ "$count" -eq 0 ]]; then
        printf 'empty\n[]\n'
        return
    fi
    printf 'ok\n%s\n' "$paths"
}

# Resolve the PR's base branch — the ref the baseline is read from. Prints the
# branch name, or nothing if it cannot be determined (which the caller reads as
# an unknown baseline, never as "no pre-existing alerts").
#
# The PR resource rather than a local `git symbolic-ref`: the base branch is a
# property of the pull request, a PR can target a non-default branch, and this
# script has no checkout to consult. Same surface the changed-file list comes
# from, so the two cannot disagree about which PR they describe.
query_base_ref() {
    local out
    out="$(gh api "repos/$REPO_FULL/pulls/$PR_NUMBER" --jq '.base.ref' 2>/dev/null)" || {
        printf '\n'
        return
    }
    # `--jq` on a missing field prints an empty line, and gh can exit 0 having
    # printed the literal "null". Both mean "no answer"; normalize them to the
    # empty string so exactly one value means unknown.
    out="$(printf '%s' "$out" | tr -d '[:space:]')"
    [[ "$out" == "null" ]] && out=""
    printf '%s\n' "$out"
}

normalize_alerts() {
    # Trim each alert to the fields synthesis actually needs. Keeps the
    # output small enough to embed in the synthesis prompt verbatim.
    #
    # `tool` (ga-nlpq9q FR5) was already in every API response and silently
    # discarded. It is what lets a human reading a hold tell a real CodeQL
    # source finding from a Trivy container CVE at a glance. The GATE stays
    # tool-agnostic — see the scoping rule in the header — so this field is
    # for the reader, never a branch.
    jq '[ .[]? | {
        number: .number,
        rule_id: (.rule.id // .rule.name // ""),
        severity: (.rule.severity // .rule.security_severity_level // "unknown"),
        path: (.most_recent_instance.location.path // ""),
        tool: (.tool.name // "unknown"),
        state: (.state // "open"),
        updated_at: (.updated_at // .created_at // "")
    } ]'
}

mark_in_scope() {
    # stdin: normalized alerts array. stdout: the same array with `in_scope`.
    # $1 changed-files JSON array, $2 changed-files status.
    local files_json="$1" files_status="$2"
    if [[ "$files_status" != "ok" ]]; then
        # Scope UNKNOWN → every alert stays in scope (fail-safe; see header).
        jq -c '[ .[]? | . + {in_scope: true} ]'
        return
    fi
    # Exact string comparison, no case-folding and no normalization: both
    # sides come from the same gh api surface for the same PR, so any
    # "helpful" normalization here would only widen what an alert path can
    # be spelled as to match a file the PR did not touch.
    jq -c --argjson files "$files_json" --arg sentinel "$NO_FILE_SENTINEL" '
        ($files | map(select(type == "string" and . != "")) | INDEX(.)) as $idx
        | [ .[]? | . + {
              in_scope: (
                  ((.path // "") as $p
                   | if $p == "" or $p == $sentinel then false
                     else ($idx[$p] != null) end)
              )
          } ]'
}

mark_net_new() {
    # stdin: SCOPED alerts array (every element already carries in_scope).
    # stdout: the same array with `net_new` added.
    # $1 base-ref alert numbers as a JSON array, $2 base status.
    #
    # net_new is always ANDed with in_scope, so the baseline can only ever
    # narrow the scoped set and the documented `net_new implies in_scope`
    # invariant holds on every path, including both fail-safes.
    #
    # `.in_scope != false` and NOT `.in_scope // true`: `//` is jq's ALTERNATIVE
    # operator, which yields its right side when the left is false OR null — so
    # the `//` spelling reads an out-of-scope alert as net-new, breaking the
    # invariant above and over-vetoing. `!= false` defaults a MISSING field to
    # true (the intent) without flipping a present false.
    local base_numbers="$1" base_status="$2"
    if [[ "$base_status" != "ok" ]]; then
        # Baseline UNKNOWN → nothing is subtracted (fail-safe; see header).
        jq -c '[ .[]? | . + {net_new: (.in_scope != false)} ]'
        return
    fi
    # An alert with no usable number cannot be matched against the base set, so
    # it stays net-new — the same direction every other unknown takes here.
    jq -c --argjson base "$base_numbers" '
        ($base | map(select(type == "number") | tostring) | INDEX(.)) as $idx
        | [ .[]? | . + {
              net_new: (
                  (.in_scope != false)
                  and (((.number // null) | if . == null then true
                                            else ($idx[tostring] == null) end))
              )
          } ]'
}

# Read the base ref's open alert numbers. Echoes three lines:
#   status (ok|unavailable|error), the base ref (or empty), the numbers array.
query_baseline() {
    local branch base_ref http body numbers
    branch="$(query_base_ref)"
    if [[ -z "$branch" ]]; then
        printf 'error\n\n[]\n'
        return
    fi
    base_ref="refs/heads/$branch"

    local -a base_result=()
    readarray -t base_result < <(query_alerts "$base_ref")
    http="${base_result[0]:-000}"
    body="${base_result[1]:-[]}"

    if [[ "$http" != "200" ]]; then
        case "$http" in
            403|404) printf 'unavailable\n%s\n[]\n' "$base_ref" ;;
            *)       printf 'error\n%s\n[]\n' "$base_ref" ;;
        esac
        return
    fi

    numbers="$(printf '%s' "$body" | jq -c '[ .[]? | .number ]' 2>/dev/null)"
    if [[ -z "$numbers" ]]; then
        # A 200 we could not parse is not an empty baseline. Saying `error`
        # keeps it in the fail-safe lane instead of subtracting nothing while
        # claiming a real comparison was made.
        printf 'error\n%s\n[]\n' "$base_ref"
        return
    fi
    printf 'ok\n%s\n%s\n' "$base_ref" "$numbers"
}

# apply_scanner_advisory_exemption: gm-p6pkzr parity with gm-qq561t's
# CI-polling exception, reusing scanner-advisory-lib.sh's four-property
# mechanism instead of re-deriving it. stdin: the scoped+net-new alerts
# array (every element already carries in_scope and net_new). stdout: the
# same array, with net_new flipped to false — and advisory_exempt/
# advisory_fix_bead added — on every alert whose tool qualifies.
#
# Grouped by unique tool, not evaluated per alert: mpr_sa_reproduces_on_base
# and mpr_sa_ensure_fix_bead each do real API/bead work, and every in-scope
# net-new alert from the same tool shares the same answer to "is this
# check's red an advisory" — the CHECK is what is declared/required/
# re-scanned, not the individual finding. scanner-advisory-lib.sh's own
# caches and dedup would absorb a per-alert call shape too, but grouping
# avoids the redundant calls outright instead of relying on that.
#
# A tool can only ever be exempted when it is declared in BOTH repo-policy.py
# maps — scanner_advisory_alert_tools (to find its check name) and
# scanner_advisory_checks (to find that check's workflow file). CodeQL has
# neither, so a CodeQL alert always falls through untouched, same as any
# other undeclared tool.
#
# Deliberately NOT the verify-all-then-act-all shape mpr_sa_all_failures_
# exempt uses: that orchestrator grants one all-or-nothing exemption for a
# single CI gate, where a partial grant would be incoherent. Here each
# TOOL's alerts are independently exempt or not — a Trivy finding qualifying
# has no bearing on whether a govulncheck finding does — so verifying and
# acting per tool, within the same loop iteration, is the correct
# granularity and still satisfies the mandatory fix-routing arm: a tool's
# alerts are only ever flipped after ITS OWN fix bead has actually been
# filed or found.
apply_scanner_advisory_exemption() {
    local alerts_json
    alerts_json="$(cat)"
    [[ -n "$alerts_json" && "$alerts_json" != "null" ]] || { printf '%s' "$alerts_json"; return; }

    local tools
    tools="$(printf '%s' "$alerts_json" | jq -r '
        [ .[]? | select(.in_scope == true and .net_new == true) | (.tool // "") ]
        | map(select(. != "")) | unique | .[]
    ' 2>/dev/null)"
    [[ -n "$tools" ]] || { printf '%s' "$alerts_json"; return; }

    local tool check_name workflow bead_id updated
    while IFS= read -r tool; do
        [[ -z "$tool" ]] && continue

        # (a) declared, and not required by the live ruleset. Both lookups
        # fail closed to empty/required on any read trouble (see
        # mpr_sa_check_is_required's own header), so an ambiguous ruleset
        # read `continue`s here — the alert stays net_new, i.e. blocking.
        check_name="$(mpr_sa_check_name_for_tool "$tool")"
        [[ -n "$check_name" ]] || continue

        workflow="$(mpr_sa_workflow_for_check "$check_name")"
        [[ -n "$workflow" ]] || continue

        mpr_sa_check_is_required "$check_name" && continue

        # (b)+(c) reproduces on the merge base, without this PR's diff.
        mpr_sa_reproduces_on_base "$check_name" "$workflow" || continue

        # (d) mandatory fix-routing arm — never optional. A failure to
        # file/dedup the repo-wide fix bead withholds the exemption entirely.
        bead_id="$(mpr_sa_ensure_fix_bead "$check_name")" || continue
        mpr_sa_post_advisory_comment "$check_name" "$bead_id"

        updated="$(printf '%s' "$alerts_json" | jq -c \
            --arg tool "$tool" --arg bead "$bead_id" '
            [ .[]? | if (.tool == $tool and .in_scope == true and .net_new == true)
                      then . + {net_new: false, advisory_exempt: true, advisory_fix_bead: $bead}
                      else . end ]
        ' 2>/dev/null)"
        [[ -n "$updated" ]] && alerts_json="$updated"
    done <<<"$tools"

    printf '%s' "$alerts_json"
}

# Scope a successful alerts fetch and emit the final JSON.
#   $1 normalized alerts array, $2 total count, $3 ref queried, $4 reason prefix
scope_and_emit() {
    local normalized="$1" count="$2" ref="$3" prefix="$4" newest_update="$5"

    if [[ "$count" -eq 0 ]]; then
        # Nothing to scope, so the changed-files call is pure cost. `skipped`
        # says that explicitly rather than leaving a reader to infer it from
        # an empty array that also means two other things.
        emit_json "ok" 0 "[]" "$ref" "${prefix}no open alerts" 0 "[]" "skipped" \
            0 "" "skipped" "null" ""
        return
    fi

    local -a files_result=()
    readarray -t files_result < <(query_changed_files)
    local files_status="${files_result[0]:-error}"
    local files_json="${files_result[1]:-[]}"

    local scoped in_scope_count reason
    scoped="$(printf '%s' "$normalized" | mark_in_scope "$files_json" "$files_status" 2>/dev/null)"
    if [[ -z "$scoped" ]]; then
        # jq itself failed. Fail-safe rather than emit alerts with no in_scope
        # field at all, which a downstream `select(.in_scope)` would read as
        # "nothing is in scope" — the one reading this must never produce.
        scoped="$(printf '%s' "$normalized" | jq -c '[ .[]? | . + {in_scope: true} ]' 2>/dev/null)"
        [[ -n "$scoped" ]] || scoped="[]"
        files_status="error"
        files_json="[]"
    fi
    in_scope_count="$(printf '%s' "$scoped" | jq '[ .[] | select(.in_scope) ] | length' 2>/dev/null)"
    [[ "$in_scope_count" =~ ^[0-9]+$ ]] || in_scope_count="$count"

    # --- baseline: of the scoped alerts, which did this PR actually introduce?
    #
    # Gated on in_scope_count so a PR with nothing in scope pays nothing (see
    # the COST note in the header). Note this runs under a DEGRADED scope too:
    # when changed-file scoping is unavailable every alert is in scope, and the
    # baseline is then the only filter left standing — so a scoping hiccup no
    # longer implies a hold for alerts that were already on the base branch.
    local base_status="skipped" base_ref="" base_numbers="[]" base_count="null"
    if [[ "$in_scope_count" -gt 0 ]]; then
        local -a baseline_result=()
        readarray -t baseline_result < <(query_baseline)
        base_status="${baseline_result[0]:-error}"
        base_ref="${baseline_result[1]:-}"
        base_numbers="${baseline_result[2]:-[]}"
        if [[ "$base_status" == "ok" ]]; then
            base_count="$(printf '%s' "$base_numbers" | jq 'length' 2>/dev/null)"
            [[ "$base_count" =~ ^[0-9]+$ ]] || base_count="null"
        fi
    fi

    local with_net_new net_new_count
    with_net_new="$(printf '%s' "$scoped" | mark_net_new "$base_numbers" "$base_status" 2>/dev/null)"
    if [[ -z "$with_net_new" ]]; then
        # jq failed. Same reasoning as the in_scope fallback above: an alert
        # array with no net_new field at all would read as "nothing is new" to
        # a downstream `select(.net_new)`, which is the one answer this must
        # never produce.
        with_net_new="$(printf '%s' "$scoped" | jq -c '[ .[]? | . + {net_new: (.in_scope != false)} ]' 2>/dev/null)"
        [[ -n "$with_net_new" ]] || with_net_new="$scoped"
        base_status="error"
        base_count="null"
    fi
    local base_net_new_count
    base_net_new_count="$(printf '%s' "$with_net_new" | jq '[ .[] | select(.net_new) ] | length' 2>/dev/null)"
    [[ "$base_net_new_count" =~ ^[0-9]+$ ]] || base_net_new_count="$in_scope_count"

    # gm-p6pkzr: narrow scanner-advisory exception (gm-qq561t parity) — only
    # ever flips net_new, and only for a tool that is declared AND not
    # required AND reproduces on base AND gets its repo-wide fix bead filed
    # or found. Spliced in here, after net_new is established
    # (base_net_new_count above is therefore the PRE-exemption, real "did
    # this PR introduce it" answer the base_clause text below still reports)
    # and before the emitted net_new_alert_count is derived, so the
    # exemption lands in the one count review-pr.sh's default veto scope
    # (GC_MPR_CODEQL_VETO_SCOPE=net-new) actually reads. See the SCANNER
    # ADVISORY EXCEPTION header section for why in_scope/in_scope_alert_
    # count/open_alert_count are never touched. Falls back to the
    # unexempted array on any failure — fail-closed, same direction as
    # every other jq fallback in this function.
    local exempted advisory_count=0
    exempted="$(printf '%s' "$with_net_new" | apply_scanner_advisory_exemption 2>/dev/null)"
    if [[ -n "$exempted" ]]; then
        with_net_new="$exempted"
        advisory_count="$(printf '%s' "$with_net_new" | jq '[ .[] | select(.advisory_exempt == true) ] | length' 2>/dev/null)"
        [[ "$advisory_count" =~ ^[0-9]+$ ]] || advisory_count=0
    fi

    net_new_count="$(printf '%s' "$with_net_new" | jq '[ .[] | select(.net_new) ] | length' 2>/dev/null)"
    [[ "$net_new_count" =~ ^[0-9]+$ ]] || net_new_count="$base_net_new_count"

    local scope_clause base_clause advisory_clause
    case "$files_status" in
        ok)
            if [[ "$in_scope_count" -gt 0 ]]; then
                scope_clause="${in_scope_count} of ${count} open alert(s) are in this PR's changed files"
            else
                scope_clause="${count} open alert(s), none in this PR's changed files (repo-scoped findings)"
            fi
            ;;
        *)
            scope_clause="${count} open alert(s); changed-file scoping unavailable (${files_status}) — all treated as in scope"
            ;;
    esac

    if [[ "$in_scope_count" -gt 0 ]]; then
        case "$base_status" in
            ok)
                if [[ "$base_net_new_count" -gt 0 ]]; then
                    base_clause="; ${base_net_new_count} of them absent from ${base_ref} — introduced by this PR"
                else
                    base_clause="; all of them already open on ${base_ref} — none introduced by this PR"
                fi
                ;;
            *)
                base_clause="; baseline comparison unavailable (${base_status}) — all treated as introduced by this PR"
                ;;
        esac
    else
        base_clause=""
    fi

    advisory_clause=""
    if [[ "$advisory_count" -gt 0 ]]; then
        advisory_clause="; ${advisory_count} of them exempted as scanner advisory (reproduces on base, repo-wide fix tracked, gm-qq561t)"
    fi

    reason="${prefix}${scope_clause}${base_clause}${advisory_clause}"

    emit_json "ok" "$count" "$with_net_new" "$ref" "$reason" \
        "$in_scope_count" "$files_json" "$files_status" \
        "$net_new_count" "$base_ref" "$base_status" "$base_count" "$newest_update"
}

# --- attempt 1: merge ref ---

readarray -t MERGE_RESULT < <(query_alerts "refs/pull/$PR_NUMBER/merge")
MERGE_STATUS="${MERGE_RESULT[0]:-000}"
MERGE_BODY="${MERGE_RESULT[1]:-[]}"

if [[ "$MERGE_STATUS" == "200" ]]; then
    # Got a real answer (possibly empty) for the merge ref.
    NORMALIZED="$(printf '%s' "$MERGE_BODY" | normalize_alerts 2>/dev/null || echo "[]")"
    COUNT="$(printf '%s' "$NORMALIZED" | jq 'length' 2>/dev/null || echo 0)"
    # gm-vqxs0m FIX3: when GitHub last touched any of these alert records, i.e.
    # how stale the code-scanning data itself is — NOT when this script ran.
    # An open alert's updated_at only moves when a fresh analysis re-confirms
    # it, so an untouched alert's timestamp is a faithful proxy for "CodeQL has
    # not re-analyzed this ref since then".
    NEWEST_UPDATE="$(printf '%s' "$NORMALIZED" | jq -r '[ .[].updated_at ] | map(select(. != "")) | if length > 0 then max else "" end' 2>/dev/null || echo "")"
    scope_and_emit "$NORMALIZED" "$COUNT" "refs/pull/$PR_NUMBER/merge" "" "$NEWEST_UPDATE"
    exit 0
fi

# --- attempt 2: head ref fallback ---

if [[ "$MERGE_STATUS" == "404" || "$MERGE_STATUS" == "422" ]]; then
    # Merge ref not indexed by code scanning (often the case on
    # CONFLICTING PRs, or PRs with no scan against the merge commit yet).
    # Head ref is the next-best signal.
    readarray -t HEAD_RESULT < <(query_alerts "refs/pull/$PR_NUMBER/head")
    HEAD_STATUS="${HEAD_RESULT[0]:-000}"
    HEAD_BODY="${HEAD_RESULT[1]:-[]}"
    if [[ "$HEAD_STATUS" == "200" ]]; then
        NORMALIZED="$(printf '%s' "$HEAD_BODY" | normalize_alerts 2>/dev/null || echo "[]")"
        COUNT="$(printf '%s' "$NORMALIZED" | jq 'length' 2>/dev/null || echo 0)"
        NEWEST_UPDATE="$(printf '%s' "$NORMALIZED" | jq -r '[ .[].updated_at ] | map(select(. != "")) | if length > 0 then max else "" end' 2>/dev/null || echo "")"
        scope_and_emit "$NORMALIZED" "$COUNT" "refs/pull/$PR_NUMBER/head" \
            "merge ref unindexed; using head ref — " "$NEWEST_UPDATE"
        exit 0
    fi
fi

# --- code scanning not enabled, or auth/network failure ---

case "$MERGE_STATUS" in
    403|404)
        emit_json "unavailable" "null" "[]" "" "code-scanning API returned $MERGE_STATUS — scanning may be disabled or unauthorized for this repo"
        ;;
    *)
        emit_json "error" "null" "[]" "" "code-scanning API returned unexpected status $MERGE_STATUS"
        ;;
esac
exit 0
