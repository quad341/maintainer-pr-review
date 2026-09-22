#!/usr/bin/env bash
#
# issue-xref-lib.sh — the maintainer "issue cross-reference" step for the
# maintainer-pr-review pack (epic gm-tkpor, build gm-tkpor.7).
#
# WHAT: during an mpr review of a PR that doesn't link the issue(s) it
# fixes/relates to, mpr adds the cross-reference FOR the contributor — a
# clearly maintainer-attributed, REFERENCE-ONLY block on the PR description.
# It NEVER closes an issue and NEVER uses closing keywords. Scope: a maintained
# repo allowlist (gascity only, for now). It is a per-PR step that runs AFTER
# intake/synthesis and is INDEPENDENT of the merge decision — it runs even on
# PRs we hold or don't merge.
#
# WHY (vibe-maintainer): triage visibility. Contributors routinely file a PR
# without wiring it to the issue it addresses; a maintainer who links it FOR
# them keeps the issue tracker honest without making the contributor do more
# work. The prototype (mayor, run live on gastownhall/gascity) proved the
# format and the gates: #3693->#1857, #3310->#1920, #3777->#3754, #3313->#1250
# written; #3318/#3275 skipped (already linked); #3773 held (deep-confirm
# refuted a title-level false positive). Those learnings are baked in below.
#
# DESIGN (two stages, because the repo has hundreds of open issues so we can
# never feed every full body):
#   1. MATCH        — PR (title/body/files/diff) + a DIGEST of open issues
#                     (number/title/labels) -> a small candidate set with a
#                     provisional class/confidence. Cheap; one model call.
#   2. DEEP-CONFIRM — per candidate, the FULL issue body + the PR diff/body ->
#                     confirm|refute + final class + confidence + the public
#                     one-liner. MANDATORY before any write. Title/summary
#                     matching alone is INSUFFICIENT (it gave the #3773 false
#                     positive and the #3310 fixes->related overclaim).
# Only a HIGH-confidence confirm that is NOT already linked is written. EVERY
# evaluated candidate (written/skipped/low-conf/refuted) is recorded as an eval
# bead — that is the dataset the operator uses to score precision later.
#
# IDEMPOTENCY is both-directional and skips a candidate if ANY holds:
#   (a) the PR body already mentions #N (outside our own block),
#   (b) the issue<->PR timeline already carries a cross-reference,
#   (c) our marker block already lists #N.
# Plus eval-bead idempotency: we never create a second (repo,pr,issue) eval
# bead — critical because the order queue re-runs mpr on every push.
#
# SOURCING CONTRACT: this file ONLY defines functions and a few readonly
# defaults. Sourcing it must produce no output and mutate no state (mirrors
# scripts/out-of-diff-lib.sh / scripts/ambiguity-lib.sh). All GitHub / model /
# bd side effects live inside the driver functions and are gated by mode.
#
# Sourced by:
#   commands/issue-xref.sh   (standalone `gc maintainer-pr-review issue-xref`)
#   commands/run-pr.sh       (the autonomous per-PR step)
#   tests/test-issue-xref.sh (unit + integration, model/gh/bd all stubbed)
#
# TUNING KNOBS (env, all optional):
#   GC_MPR_ISSUE_XREF_ENABLE    1|0          master switch (default 1).
#   GC_MPR_ISSUE_XREF_MODE      write|shadow|off
#                                            write  = deep-confirm + write the
#                                                     PR block + eval beads.
#                                            shadow = deep-confirm + eval beads,
#                                                     NO PR write (dry observe).
#                                            off    = skip the step entirely.
#                                            Default write. The autonomous order
#                                            queue ships this set to `shadow`
#                                            (see orders/) so the operator can
#                                            review eval-bead quality before the
#                                            queue writes to PRs unattended.
#   GC_MPR_ISSUE_XREF_REPOS     csv          maintained repos in scope
#                                            (default "gastownhall/gascity").
#   GC_MPR_ISSUE_XREF_MODEL     str          model for both stages
#                                            (default "claude-opus-5[1m]").
#   GC_MPR_ISSUE_XREF_PARENT    bead-id      eval-bead parent (default
#                                            "gm-tkpor"; empty = no parent).
#   GC_MPR_ISSUE_XREF_LABEL     str          eval-bead label (default
#                                            "mpr-issue-ref").
#   GC_MPR_ISSUE_XREF_EVAL_BEADS 1|0         record eval beads (default 1).
#   GC_MPR_ISSUE_XREF_MAX_CANDIDATES int     cap deep-confirm candidates per PR
#                                            (default 5; bounds cost + beads).
#   GC_MPR_ISSUE_XREF_MAX_ISSUES int         cap open-issue digest size
#                                            (default 500).
#   GC_MPR_ISSUE_XREF_MAINTAINER_PHRASE str  public block byline; default is
#                                            "the <reponame> maintainers".
#   GC_MPR_ISSUE_XREF_TIMEOUT   secs         per model call (default 240).
#   GC_MPR_ISSUE_XREF_MODEL_CMD str          TEST HOOK: command that reads the
#                                            prompt on stdin and writes model
#                                            output to stdout (bypasses
#                                            claude-fallback). For tests only.
#   GC_MPR_ISSUE_XREF_INJECT    path         TEST HOOK: a file of deep-confirm
#                                            verdict JSON (array). When set, the
#                                            driver skips fetch+match+confirm and
#                                            exercises the gate/render/write/bead
#                                            path against the injected verdicts.

# ----------------------------------------------------------------------------
# Stable on-PR markers. v1 is part of the public contract — do not change the
# bytes without a migration (older blocks must still be found + refreshed).
ISSUE_XREF_MARKER_OPEN='<!-- mpr:issue-refs v1 -->'
ISSUE_XREF_MARKER_CLOSE='<!-- /mpr:issue-refs -->'

# ============================================================================
# PURE HELPERS (no I/O; unit-tested directly in tests/test-issue-xref.sh)
# ============================================================================

# issue_xref_mode — echo the resolved mode: write | shadow | off.
# ENABLE=0 forces off; otherwise MODE (default write), validated.
issue_xref_mode() {
    local enable="${GC_MPR_ISSUE_XREF_ENABLE:-1}"
    if [[ "$enable" == "0" ]]; then echo "off"; return 0; fi
    local mode="${GC_MPR_ISSUE_XREF_MODE:-write}"
    case "$mode" in
        write|shadow|off) echo "$mode" ;;
        *) echo "write" ;;   # unknown value => safe, documented default
    esac
}

# issue_xref_scope_ok REPO — return 0 iff REPO is in the maintained allowlist.
issue_xref_scope_ok() {
    local repo="${1:-}"
    local csv="${GC_MPR_ISSUE_XREF_REPOS:-gastownhall/gascity}"
    [[ -n "$repo" ]] || return 1
    local IFS=','
    local entry
    for entry in $csv; do
        entry="${entry#"${entry%%[![:space:]]*}"}"   # ltrim
        entry="${entry%"${entry##*[![:space:]]}"}"    # rtrim
        [[ "$entry" == "$repo" ]] && return 0
    done
    return 1
}

# issue_xref_maintainer_phrase REPO — the public byline for the block.
issue_xref_maintainer_phrase() {
    local repo="${1:-}"
    if [[ -n "${GC_MPR_ISSUE_XREF_MAINTAINER_PHRASE:-}" ]]; then
        printf '%s' "$GC_MPR_ISSUE_XREF_MAINTAINER_PHRASE"; return 0
    fi
    local name="${repo##*/}"
    [[ -n "$name" ]] || name="repo"
    printf 'the %s maintainers' "$name"
}

# issue_xref_body_mentions_issue BODY N — return 0 if BODY references #N at a
# word boundary (so #18 does not match #1857). The caller is responsible for
# stripping our own marker block first (idempotency signal (a) is about the
# contributor/others linking it, not us).
issue_xref_body_mentions_issue() {
    local body="${1:-}" n="${2:-}"
    [[ "$n" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$body" | grep -Eq "(^|[^0-9A-Za-z])#${n}([^0-9]|$)"
}

# issue_xref_marker_present BODY — return 0 if our open marker is in BODY.
issue_xref_marker_present() {
    printf '%s' "${1:-}" | grep -qF "$ISSUE_XREF_MARKER_OPEN"
}

# issue_xref_strip_block BODY — echo BODY with our marker block removed
# (markers inclusive), trailing blank lines trimmed. Idempotent on a BODY with
# no block. Used to (1) recompute idempotency without self-matching and (2)
# rebuild the block in place on a re-run.
issue_xref_strip_block() {
    local body="${1:-}"
    printf '%s' "$body" | awk -v o="$ISSUE_XREF_MARKER_OPEN" -v c="$ISSUE_XREF_MARKER_CLOSE" '
        index($0, o) { skip=1 }
        skip && index($0, c) { skip=0; next }
        !skip { print }
    ' | sed -e :a -e '/^[[:space:]]*$/{$d;N;ba}'
}

# issue_xref_block_issues BODY — echo (newline-separated) the issue numbers our
# existing block already lists (parsed from `- Related to #N` / `- Addresses #N`
# bullets between the markers). Empty if no block.
issue_xref_block_issues() {
    local body="${1:-}"
    printf '%s' "$body" | awk -v o="$ISSUE_XREF_MARKER_OPEN" -v c="$ISSUE_XREF_MARKER_CLOSE" '
        index($0, o) { inb=1; next }
        inb && index($0, c) { inb=0 }
        inb { print }
    ' | grep -oE '#[0-9]+' | tr -d '#' | sort -u
}

# issue_xref_timeline_linked_issues TIMELINE_JSON — echo (newline-separated) the
# issue numbers already cross-referenced with this PR, from a
# `gh api repos/O/R/issues/<PR#>/timeline` payload. A cross-referenced event's
# `.source.issue` is the thing that mentioned the PR; we keep only real issues
# (no `.pull_request`) so a sibling PR mention doesn't suppress an issue link.
issue_xref_timeline_linked_issues() {
    local json="${1:-[]}"
    printf '%s' "$json" | jq -r '
        (if type=="array" then . else [] end)
        | map(select(.event=="cross-referenced"))
        | map(.source.issue // empty)
        | map(select((.pull_request // null) == null))
        | map(.number) | .[]?' 2>/dev/null | sort -u
}

# issue_xref_sanitize_line LINE N — enforce the one-#-mention rule on the public
# one-liner. We prepend "#N" ourselves, so the line body must not reintroduce
# "#N" (a double mention is sloppy and can double the GitHub cross-reference).
# Any "#N" at a word boundary in LINE is replaced with "that issue".
issue_xref_sanitize_line() {
    local line="${1:-}" n="${2:-}"
    [[ "$n" =~ ^[0-9]+$ ]] || { printf '%s' "$line"; return 0; }
    printf '%s' "$line" | sed -E "s/(^|[^0-9A-Za-z])#${n}([^0-9]|\$)/\1that issue\2/g"
}

# issue_xref_render_block REPO CANDIDATES_JSON — render the exact public marker
# block from a JSON array of {issue, public_line}. One bullet per issue, always
# the non-closing "Related to #N — <line>" form (class nuance lives in the eval
# bead + the honest line, never in a closing keyword). Echoes nothing if the
# array is empty. The byte layout reproduces the blessed prototype output.
issue_xref_render_block() {
    local repo="${1:-}" cands="${2:-[]}"
    local n
    n="$(printf '%s' "$cands" | jq 'length' 2>/dev/null || echo 0)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    [[ "$n" -gt 0 ]] || return 0

    local phrase bullets i issue line
    phrase="$(issue_xref_maintainer_phrase "$repo")"
    bullets=""
    for ((i=0; i<n; i++)); do
        issue="$(printf '%s' "$cands" | jq -r ".[$i].issue" 2>/dev/null)"
        line="$(printf '%s' "$cands" | jq -r ".[$i].public_line // \"\"" 2>/dev/null)"
        [[ "$issue" =~ ^[0-9]+$ ]] || continue
        line="$(issue_xref_sanitize_line "$line" "$issue")"
        # Trim surrounding whitespace; collapse internal newlines to spaces so a
        # bullet is always one line.
        line="$(printf '%s' "$line" | tr '\n' ' ' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        if [[ -n "$line" ]]; then
            bullets+="- Related to #${issue} — ${line}"$'\n'
        else
            bullets+="- Related to #${issue}"$'\n'
        fi
    done
    [[ -n "$bullets" ]] || return 0

    printf '%s\n' "$ISSUE_XREF_MARKER_OPEN"
    printf '%s\n' '---'
    printf '🔗 **Maintainer cross-reference** — added by %s, no action needed from you:\n' "$phrase"
    printf '%s' "$bullets"
    printf '\n'
    printf '%s\n' '<sub>Linked for triage visibility — not auto-closing. If this looks off, just delete this block.</sub>'
    printf '%s' "$ISSUE_XREF_MARKER_CLOSE"
}

# issue_xref_compose_body BODY BLOCK — echo the new PR body: strip any existing
# block from BODY, then append BLOCK after one blank-line separator. If BLOCK is
# empty the body is returned with any existing block stripped (a refresh that
# emptied the match set removes the stale block).
issue_xref_compose_body() {
    local body="${1:-}" block="${2:-}"
    local base
    base="$(issue_xref_strip_block "$body")"
    if [[ -z "$block" ]]; then
        printf '%s\n' "$base"
        return 0
    fi
    if [[ -n "$base" ]]; then
        printf '%s\n\n%s\n' "$base" "$block"
    else
        printf '%s\n' "$block"
    fi
}

# issue_xref_extract_json RAW — echo the model's JSON payload from RAW output.
# Tolerates: a leading "[HH:MM:SS] " timestamp prefix (claude-fallback's
# local-Qwen fallthrough prepends one to line 1; see review-pr.sh), a ```json
# fenced block, or bare JSON. Prefers a fenced block; else the first '['/'{' to
# the matching tail. Echoes "[]" if nothing parses.
issue_xref_extract_json() {
    local raw="${1:-}"
    # Strip a leading capture-boundary timestamp on the very first line.
    raw="$(printf '%s' "$raw" | sed '1s/^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\] //')"

    # 1) fenced ```json ... ``` (last one wins, in case of preamble examples).
    local fenced
    fenced="$(printf '%s\n' "$raw" | awk '
        /^[[:space:]]*```[jJ][sS][oO][nN][[:space:]]*$/ { grab=1; buf=""; next }
        /^[[:space:]]*```[[:space:]]*$/ { if (grab) { last=buf; grab=0 } next }
        grab { buf = buf $0 "\n" }
        END { printf "%s", last }
    ')"
    if [[ -n "$fenced" ]] && printf '%s' "$fenced" | jq -e . >/dev/null 2>&1; then
        printf '%s' "$fenced"; return 0
    fi

    # 2) the whole thing, if it is already valid JSON.
    if printf '%s' "$raw" | jq -e . >/dev/null 2>&1; then
        printf '%s' "$raw"; return 0
    fi

    # 3) from the first array/object opener to the last closer.
    local sliced
    sliced="$(printf '%s' "$raw" | sed -n '0,/[][{}]/p' >/dev/null 2>&1; \
              printf '%s' "$raw" | grep -ozE '[\[{].*[]}]' | tr -d '\0')"
    if [[ -n "$sliced" ]] && printf '%s' "$sliced" | jq -e . >/dev/null 2>&1; then
        printf '%s' "$sliced"; return 0
    fi

    printf '[]'
}

# issue_xref_outcome MODE MATCH CONF ALREADY_LINKED — classify a deep-confirmed
# candidate into its eval outcome. Pure decision table; the driver acts on it.
#   refuted                match!=true
#   skipped-already-linked match, but idempotency says linked
#   low-confidence         match, confidence != high
#   written                match, high, fresh, mode=write  (PR block WAS written)
#   shadow-would-write     match, high, fresh, mode=shadow (PR block would have
#                          been written, but shadow mode suppressed it)
# `written` and `shadow-would-write` are the SAME gate (a clean high-conf fresh
# match) differing only by mode. They are named distinctly on purpose: when the
# operator scores the eval dataset, `shadow-would-write` is exactly the set the
# autonomous queue WOULD have posted to contributor PRs had it been live, which
# must be tellable apart from `written` (an actual live/human-in-loop write).
issue_xref_outcome() {
    local mode="${1:-write}" match="${2:-false}" conf="${3:-low}" linked="${4:-false}"
    if [[ "$match" != "true" ]]; then echo "refuted"; return 0; fi
    if [[ "$linked" == "true" ]]; then echo "skipped-already-linked"; return 0; fi
    if [[ "$conf" != "high" ]]; then echo "low-confidence"; return 0; fi
    if [[ "$mode" == "shadow" ]]; then echo "shadow-would-write"; return 0; fi
    echo "written"
}

# ============================================================================
# IMPURE DRIVER (GitHub / model / bd). Stubbable via the TEST HOOK knobs.
# ============================================================================

# _issue_xref_model PROMPT_FILE OUT_FILE ERR_FILE — one model call. Honors the
# GC_MPR_ISSUE_XREF_MODEL_CMD test hook; otherwise the pack's claude-fallback
# idiom (same as review-pr.sh synthesis / run-pr.sh fix executor).
_issue_xref_model() {
    local prompt_file="$1" out_file="$2" err_file="$3"
    local timeout_s="${GC_MPR_ISSUE_XREF_TIMEOUT:-240}"
    local model="${GC_MPR_ISSUE_XREF_MODEL:-claude-opus-5[1m]}"
    if [[ -n "${GC_MPR_ISSUE_XREF_MODEL_CMD:-}" ]]; then
        # Test hook: a fake that maps stdin->stdout deterministically.
        ${GC_MPR_ISSUE_XREF_MODEL_CMD} <"$prompt_file" >"$out_file" 2>"$err_file"
        return $?
    fi
    # mpr_timeout_reap, not a bare `timeout` (gm-7fad27): a real agentic
    # claude-fallback call with shell/tool access, same idiom as review-pr.sh
    # synthesis / run-pr.sh fix executor. Requires gate-discovery-lib.sh to be
    # sourced by the caller (commands/issue-xref.sh).
    mpr_timeout_reap "$timeout_s" "" -- \
        env CLAUDE_FALLBACK_MODE="${CLAUDE_FALLBACK_MODE:-local}" \
        claude-fallback --dangerously-skip-permissions -p --output-format text \
            --model "$model" \
        <"$prompt_file" >"$out_file" 2>"$err_file"
}

# _issue_xref_fetch_open_issues REPO OUT — write a JSON digest (number/title/
# labels) of open issues to OUT. `gh issue list` already excludes PRs.
_issue_xref_fetch_open_issues() {
    local repo="$1" out="$2"
    local max="${GC_MPR_ISSUE_XREF_MAX_ISSUES:-500}"
    gh issue list --repo "$repo" --state open --limit "$max" \
        --json number,title,labels \
        --jq '[ .[] | {number, title, labels: [ (.labels // [])[].name ]} ]' \
        >"$out" 2>/dev/null || printf '[]' >"$out"
    [[ -s "$out" ]] || printf '[]' >"$out"
}

# _issue_xref_create_bead REPO PR ISSUE CLASS CONF OUTCOME PUBLIC REASONING —
# record one eval bead, idempotently (keyed on the repo/pr/issue metadata triple).
# Returns the bead id on stdout (or "" on skip/failure). Fail-open: any bd error
# is swallowed. ONE in-place exception to pure idempotency: if a prior bead
# recorded "shadow-would-write" and this call's OUTCOME is "written", the bead is
# promoted in place (the blessed shadow->review->promote-write workflow, or the
# mayor's concurrent live backfill racing the shadow queue) so the scoring dataset
# tracks the actual write instead of freezing at the would-write observation.
_issue_xref_create_bead() {
    local repo="$1" pr="$2" issue="$3" cls="$4" conf="$5" outcome="$6" public="$7" reasoning="$8"
    [[ "${GC_MPR_ISSUE_XREF_EVAL_BEADS:-1}" == "1" ]] || return 0
    command -v bd >/dev/null 2>&1 || return 0

    local label="${GC_MPR_ISSUE_XREF_LABEL:-mpr-issue-ref}"
    local parent="${GC_MPR_ISSUE_XREF_PARENT:-gm-tkpor}"

    local title="mpr-issue-ref: ${repo##*/}#${pr} -> #${issue} [${cls}, ${outcome}]"

    # Idempotency: a prior run may already have a bead for this (repo,pr,issue).
    # Match on our metadata triple so a re-review never spawns a duplicate.
    local existing_obj existing existing_outcome
    existing_obj="$(bd list --label "$label" --json --limit 0 2>/dev/null \
        | jq -c --arg r "$repo" --arg p "$pr" --arg i "$issue" '
            [ .[] | select((.metadata."mpr.xref.repo"//"")==$r
                       and (.metadata."mpr.xref.pr"//"")==$p
                       and (.metadata."mpr.xref.issue"//"")==$i) ] | .[0] // empty' 2>/dev/null)"
    if [[ -n "$existing_obj" ]]; then
        existing="$(printf '%s' "$existing_obj" | jq -r '.id // empty' 2>/dev/null)"
        existing_outcome="$(printf '%s' "$existing_obj" | jq -r '.metadata."mpr.xref.outcome" // empty' 2>/dev/null)"
        # Monotonic promotion shadow-would-write -> written: a shadow run recorded a
        # would-write; a later live write (mode=write — the operator promoting a
        # reviewed shadow candidate, or the concurrent backfill) actually posted the
        # block. Flip the eval bead to written so scoring reflects reality. This is
        # the ONLY in-place outcome change we make: "written" is otherwise sticky (a
        # re-eval of an already-written PR resolves to skipped-already-linked and must
        # not clobber our own write record), and a shadow-would-write that a THIRD
        # PARTY later links stays as-is (the queue independently finding the same link
        # is a precision signal worth keeping, not erasing).
        if [[ -n "$existing" && "$existing_outcome" == "shadow-would-write" && "$outcome" == "written" ]]; then
            bd update "$existing" --title "$title" \
                --set-metadata "mpr.xref.outcome=$outcome" \
                --set-metadata "mpr.xref.class=$cls" \
                --set-metadata "mpr.xref.confidence=$conf" \
                --append-notes "outcome: shadow-would-write -> written (a live mode=write run posted the block for this pair)" \
                >/dev/null 2>&1 || true
            bd export -o .beads/issues.jsonl >/dev/null 2>&1 || true
            echo "[issue-xref] eval bead $existing promoted shadow-would-write -> written" >&2
        fi
        printf '%s' "$existing"; return 0
    fi

    local desc
    desc="$(cat <<EOF
Automated mpr issue cross-reference evaluation (eval dataset for $parent).

- repo: $repo
- PR: #$pr
- issue: #$issue
- class: $cls
- confidence: $conf
- outcome: $outcome
- public wording: $public

Reasoning (internal, NOT posted to GitHub):
$reasoning
EOF
)"
    local meta
    meta="$(jq -nc --arg r "$repo" --arg p "$pr" --arg i "$issue" \
                   --arg c "$cls" --arg cf "$conf" --arg o "$outcome" '{
            "mpr.xref.repo":$r, "mpr.xref.pr":$p, "mpr.xref.issue":$i,
            "mpr.xref.class":$c, "mpr.xref.confidence":$cf, "mpr.xref.outcome":$o
        }')"

    local args=(create --type task --labels "$label" --metadata "$meta" "$title" -d "$desc")
    [[ -n "$parent" ]] && args+=(--parent "$parent")
    local id
    id="$(bd "${args[@]}" --json 2>/dev/null | jq -r '.id // .ID // empty' 2>/dev/null | head -n1)"
    # Pair every bd write with an export (bd close/create don't persist to JSONL
    # until exported — see project memory bd_close_persistence).
    bd export -o .beads/issues.jsonl >/dev/null 2>&1 || true
    printf '%s' "${id:-}"
}

# issue_xref_run — the per-PR step. Self-contained. Arguments:
#   --repo OWNER/REPO   (required)
#   --pr N              (required)
#   --record-dir DIR    where to write step artifacts (default a mktemp dir)
#   --diff-file PATH    pre-fetched diff (run-pr passes RUN_DIR/diff.patch)
#   --metadata PATH     pre-fetched `gh pr view` JSON (run-pr passes metadata.json)
#   --mode MODE         override the resolved mode (write|shadow|off)
# Prints the record dir on stdout. Returns 0 even when it does nothing (the step
# is fail-open by contract — it must never break a run-pr invocation).
issue_xref_run() {
    local repo="" pr="" record_dir="" diff_file="" meta_file="" mode_override=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repo) repo="${2:-}"; shift 2 ;;
            --pr) pr="${2:-}"; shift 2 ;;
            --record-dir) record_dir="${2:-}"; shift 2 ;;
            --diff-file) diff_file="${2:-}"; shift 2 ;;
            --metadata) meta_file="${2:-}"; shift 2 ;;
            --mode) mode_override="${2:-}"; shift 2 ;;
            *) shift ;;
        esac
    done
    pr="${pr#\#}"

    local mode; mode="${mode_override:-$(issue_xref_mode)}"
    if [[ "$mode" == "off" ]]; then
        echo "[issue-xref] disabled (mode=off); skipping" >&2
        return 0
    fi
    if [[ -z "$repo" || -z "$pr" ]]; then
        echo "[issue-xref] missing --repo/--pr; skipping" >&2
        return 0
    fi
    if ! issue_xref_scope_ok "$repo"; then
        echo "[issue-xref] $repo not in GC_MPR_ISSUE_XREF_REPOS scope; skipping" >&2
        return 0
    fi

    [[ -n "$record_dir" ]] || record_dir="$(mktemp -d -t mpr-issue-xref.XXXXXX)"
    mkdir -p "$record_dir"

    echo "[issue-xref] $repo#$pr (mode=$mode)" >&2

    # ---- gather PR context (reuse pre-fetched artifacts when given) ----------
    local pr_json="$record_dir/pr.json"
    if [[ -n "$meta_file" && -s "$meta_file" ]]; then
        cp -f "$meta_file" "$pr_json" 2>/dev/null || gh pr view "$pr" --repo "$repo" \
            --json number,title,body,headRefOid,files >"$pr_json" 2>/dev/null
    else
        gh pr view "$pr" --repo "$repo" \
            --json number,title,body,headRefOid,files >"$pr_json" 2>/dev/null || printf '{}' >"$pr_json"
    fi
    local pr_body pr_title head_oid
    pr_body="$(jq -r '.body // ""' "$pr_json" 2>/dev/null)"
    pr_title="$(jq -r '.title // ""' "$pr_json" 2>/dev/null)"
    head_oid="$(jq -r '.headRefOid // ""' "$pr_json" 2>/dev/null)"

    local diff_path="$record_dir/diff.patch"
    if [[ -n "$diff_file" && -s "$diff_file" ]]; then
        cp -f "$diff_file" "$diff_path" 2>/dev/null
    else
        gh pr diff "$pr" --repo "$repo" >"$diff_path" 2>/dev/null || : >"$diff_path"
    fi

    # ---- already-linked sets (both directions), computed once ----------------
    # (a) PR body mentions, EXCLUDING our own block; (c) our block's issues.
    local body_sans_block block_issues timeline_json timeline_issues
    body_sans_block="$(issue_xref_strip_block "$pr_body")"
    block_issues="$(issue_xref_block_issues "$pr_body")"
    timeline_json="$(gh api "repos/$repo/issues/$pr/timeline" --paginate \
        -H "Accept: application/vnd.github+json" 2>/dev/null || echo '[]')"
    timeline_issues="$(issue_xref_timeline_linked_issues "$timeline_json")"

    # ---- candidates: injected (tests) or matched+deep-confirmed (live) -------
    local verdicts
    if [[ -n "${GC_MPR_ISSUE_XREF_INJECT:-}" && -s "${GC_MPR_ISSUE_XREF_INJECT}" ]]; then
        verdicts="$(cat "${GC_MPR_ISSUE_XREF_INJECT}")"
        echo "[issue-xref] using injected verdicts (test hook)" >&2
    else
        verdicts="$(_issue_xref_match_and_confirm "$repo" "$pr" "$pr_title" \
                        "$pr_body" "$diff_path" "$record_dir")"
    fi
    printf '%s' "$verdicts" > "$record_dir/verdicts.json"
    [[ -s "$record_dir/verdicts.json" ]] || printf '[]' > "$record_dir/verdicts.json"

    # ---- gate each verdict -> write set + eval records -----------------------
    local n; n="$(jq 'length' "$record_dir/verdicts.json" 2>/dev/null || echo 0)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    local write_set='[]'
    local records='[]'
    local i
    for ((i=0; i<n; i++)); do
        local v issue match cls conf public reasoning linked outcome
        v="$(jq -c ".[$i]" "$record_dir/verdicts.json" 2>/dev/null)"
        issue="$(printf '%s' "$v" | jq -r '.issue // empty' 2>/dev/null)"
        [[ "$issue" =~ ^[0-9]+$ ]] || continue
        match="$(printf '%s' "$v" | jq -r '.match // false' 2>/dev/null)"
        cls="$(printf '%s' "$v" | jq -r '.class // "related"' 2>/dev/null)"
        conf="$(printf '%s' "$v" | jq -r '.confidence // "low"' 2>/dev/null)"
        public="$(printf '%s' "$v" | jq -r '.public_line // ""' 2>/dev/null)"
        reasoning="$(printf '%s' "$v" | jq -r '.reasoning // ""' 2>/dev/null)"

        # already-linked (any direction)?
        linked="false"
        if issue_xref_body_mentions_issue "$body_sans_block" "$issue" \
            || grep -qx "$issue" <<<"$block_issues" \
            || grep -qx "$issue" <<<"$timeline_issues"; then
            linked="true"
        fi

        outcome="$(issue_xref_outcome "$mode" "$match" "$conf" "$linked")"

        if [[ "$outcome" == "written" ]]; then
            write_set="$(printf '%s' "$write_set" | jq -c --argjson issue "$issue" --arg line "$public" \
                '. + [{issue:$issue, public_line:$line}]' 2>/dev/null || echo "$write_set")"
        fi

        records="$(printf '%s' "$records" | jq -c \
            --argjson issue "$issue" --arg cls "$cls" --arg conf "$conf" \
            --arg outcome "$outcome" --arg public "$public" --arg reasoning "$reasoning" \
            '. + [{issue:$issue, class:$cls, confidence:$conf, outcome:$outcome,
                   public_line:$public, reasoning:$reasoning}]' 2>/dev/null || echo "$records")"
    done
    printf '%s' "$records" | jq '.' > "$record_dir/records.json" 2>/dev/null || printf '%s' "$records" > "$record_dir/records.json"

    # ---- write the PR block (mode=write only; idempotent compose) ------------
    local wrote="false" wcount
    wcount="$(printf '%s' "$write_set" | jq 'length' 2>/dev/null || echo 0)"
    [[ "$wcount" =~ ^[0-9]+$ ]] || wcount=0
    if [[ "$mode" == "write" && "$wcount" -gt 0 ]]; then
        # Carry forward issues already in our existing block so a re-run that
        # found a NEW match refreshes the block without dropping prior links.
        local merged_set="$write_set" bi
        while IFS= read -r bi; do
            [[ "$bi" =~ ^[0-9]+$ ]] || continue
            # keep an existing-block entry only if it's not in the new write set
            if ! printf '%s' "$merged_set" | jq -e --argjson x "$bi" 'any(.issue==$x)' >/dev/null 2>&1; then
                local oldline
                oldline="$(printf '%s' "$pr_body" | awk -v o="$ISSUE_XREF_MARKER_OPEN" -v c="$ISSUE_XREF_MARKER_CLOSE" '
                    index($0,o){inb=1;next} inb&&index($0,c){inb=0} inb' \
                    | grep -E "^- (Related to|Addresses) #${bi} " | head -n1 | sed -E 's/^- (Related to|Addresses) #[0-9]+ — ?//')"
                merged_set="$(printf '%s' "$merged_set" | jq -c --argjson issue "$bi" --arg line "$oldline" \
                    '. + [{issue:$issue, public_line:$line}]' 2>/dev/null || echo "$merged_set")"
            fi
        done <<<"$block_issues"

        local block new_body
        block="$(issue_xref_render_block "$repo" "$merged_set")"
        new_body="$(issue_xref_compose_body "$pr_body" "$block")"
        printf '%s' "$new_body" > "$record_dir/new-body.md"
        if gh pr edit "$pr" --repo "$repo" --body-file "$record_dir/new-body.md" >/dev/null 2>&1; then
            wrote="true"
            echo "[issue-xref] wrote cross-reference block to $repo#$pr ($wcount issue(s))" >&2
        else
            echo "[issue-xref] gh pr edit failed for $repo#$pr; block not written (records still kept)" >&2
        fi
    fi

    # ---- eval beads for EVERY evaluated candidate ----------------------------
    local rn; rn="$(printf '%s' "$records" | jq 'length' 2>/dev/null || echo 0)"
    [[ "$rn" =~ ^[0-9]+$ ]] || rn=0
    for ((i=0; i<rn; i++)); do
        local r issue cls conf outcome public reasoning bead
        r="$(printf '%s' "$records" | jq -c ".[$i]" 2>/dev/null)"
        issue="$(printf '%s' "$r" | jq -r '.issue' 2>/dev/null)"
        cls="$(printf '%s' "$r" | jq -r '.class' 2>/dev/null)"
        conf="$(printf '%s' "$r" | jq -r '.confidence' 2>/dev/null)"
        outcome="$(printf '%s' "$r" | jq -r '.outcome' 2>/dev/null)"
        public="$(printf '%s' "$r" | jq -r '.public_line' 2>/dev/null)"
        reasoning="$(printf '%s' "$r" | jq -r '.reasoning' 2>/dev/null)"
        bead="$(_issue_xref_create_bead "$repo" "$pr" "$issue" "$cls" "$conf" "$outcome" "$public" "$reasoning" || true)"
        [[ -n "$bead" ]] && echo "[issue-xref] eval bead $bead — #$issue [$cls, $outcome]" >&2
    done

    # ---- summary artifact ----------------------------------------------------
    jq -n --arg repo "$repo" --arg pr "$pr" --arg mode "$mode" \
          --arg head "$head_oid" --argjson wrote "$([[ "$wrote" == true ]] && echo true || echo false)" \
          --argjson records "$records" --argjson write_count "$wcount" \
          '{repo:$repo, pr:($pr|tonumber? // $pr), mode:$mode, head:$head,
            wrote:$wrote, write_count:$write_count, evaluations:$records}' \
          > "$record_dir/issue-xref.json" 2>/dev/null || true

    echo "$record_dir"
    return 0
}

# _issue_xref_match_and_confirm REPO PR TITLE BODY DIFF_PATH RECORD_DIR — the
# live two-stage matcher. Echoes a JSON array of deep-confirm verdicts (the same
# shape the GC_MPR_ISSUE_XREF_INJECT hook supplies). Fail-open: any stage that
# fails echoes "[]" so the caller does nothing rather than acting on garbage.
_issue_xref_match_and_confirm() {
    local repo="$1" pr="$2" title="$3" body="$4" diff_path="$5" record_dir="$6"
    local max_cand="${GC_MPR_ISSUE_XREF_MAX_CANDIDATES:-5}"
    local pack_dir="${PACK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

    # ---- stage 1: MATCH against the open-issue digest ----
    local issues_file="$record_dir/open-issues.json"
    _issue_xref_fetch_open_issues "$repo" "$issues_file"

    local match_prompt="$record_dir/match-input.md"
    {
        cat "$pack_dir/scripts/issue-xref-match-prompt.txt" 2>/dev/null
        echo; echo "REPO: $repo"; echo "PR: #$pr"
        echo; echo "PR TITLE:"; echo "$title"
        echo; echo "PR BODY:"; echo "$body"
        echo; echo "PR DIFF (truncated to first 1200 lines):"
        echo '```diff'; head -n 1200 "$diff_path" 2>/dev/null; echo '```'
        echo; echo "OPEN ISSUES (number / title / labels), JSON:"
        echo '```json'; cat "$issues_file"; echo '```'
    } > "$match_prompt"

    if ! _issue_xref_model "$match_prompt" "$record_dir/match-output.txt" "$record_dir/match.stderr.txt"; then
        echo "[issue-xref] match model call failed; no candidates" >&2
        printf '[]'; return 0
    fi
    local candidates
    candidates="$(issue_xref_extract_json "$(cat "$record_dir/match-output.txt" 2>/dev/null)")"
    printf '%s' "$candidates" > "$record_dir/candidates.json"
    # Keep only well-formed candidates, cap the count (cost + bead volume).
    candidates="$(printf '%s' "$candidates" | jq -c --argjson max "$max_cand" '
        (if type=="array" then . else [] end)
        | map(select(.issue | numbers))
        | unique_by(.issue) | .[0:$max]' 2>/dev/null || echo '[]')"
    local cn; cn="$(printf '%s' "$candidates" | jq 'length' 2>/dev/null || echo 0)"
    [[ "$cn" =~ ^[0-9]+$ ]] || cn=0
    if [[ "$cn" -eq 0 ]]; then printf '[]'; return 0; fi

    # ---- stage 2: DEEP-CONFIRM each candidate (mandatory) ----
    local verdicts='[]' j
    for ((j=0; j<cn; j++)); do
        local issue full_issue confirm_prompt
        issue="$(printf '%s' "$candidates" | jq -r ".[$j].issue" 2>/dev/null)"
        [[ "$issue" =~ ^[0-9]+$ ]] || continue
        full_issue="$(gh issue view "$issue" --repo "$repo" --json number,title,body,labels,state 2>/dev/null || echo '{}')"
        confirm_prompt="$record_dir/confirm-$issue-input.md"
        {
            cat "$pack_dir/scripts/issue-xref-confirm-prompt.txt" 2>/dev/null
            echo; echo "REPO: $repo"; echo "PR: #$pr"
            echo; echo "PR TITLE:"; echo "$title"
            echo; echo "PR BODY:"; echo "$body"
            echo; echo "PR DIFF (truncated to first 1500 lines):"
            echo '```diff'; head -n 1500 "$diff_path" 2>/dev/null; echo '```'
            echo; echo "CANDIDATE ISSUE #$issue (full), JSON:"
            echo '```json'; printf '%s' "$full_issue"; echo; echo '```'
        } > "$confirm_prompt"

        if ! _issue_xref_model "$confirm_prompt" "$record_dir/confirm-$issue-output.txt" "$record_dir/confirm-$issue.stderr.txt"; then
            echo "[issue-xref] deep-confirm model call failed for #$issue; recording as refuted" >&2
            verdicts="$(printf '%s' "$verdicts" | jq -c --argjson i "$issue" \
                '. + [{issue:$i, match:false, class:"related", confidence:"low",
                       public_line:"", reasoning:"deep-confirm model call failed"}]' 2>/dev/null || echo "$verdicts")"
            continue
        fi
        local vobj
        vobj="$(issue_xref_extract_json "$(cat "$record_dir/confirm-$issue-output.txt" 2>/dev/null)")"
        # Normalize to our verdict shape; force the issue number we asked about.
        vobj="$(printf '%s' "$vobj" | jq -c --argjson i "$issue" '
            (if type=="array" then (.[0] // {}) else (if type=="object" then . else {} end) end)
            | {issue:$i,
               match: (.match // false),
               class: (.class // "related"),
               confidence: (.confidence // "low"),
               public_line: (.public_line // ""),
               reasoning: (.reasoning // "")}' 2>/dev/null || echo '{}')"
        [[ -n "$vobj" && "$vobj" != "{}" ]] || vobj="$(jq -nc --argjson i "$issue" '{issue:$i,match:false,class:"related",confidence:"low",public_line:"",reasoning:"unparseable deep-confirm output"}')"
        verdicts="$(printf '%s' "$verdicts" | jq -c --argjson v "$vobj" '. + [$v]' 2>/dev/null || echo "$verdicts")"
    done

    printf '%s' "$verdicts"
}
