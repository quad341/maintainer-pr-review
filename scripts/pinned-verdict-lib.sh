#!/usr/bin/env bash
#
# pinned-verdict-lib.sh — read ONE recorded ensemble reviewer's verdict back out
# of a completed run dir so a human can pin it and have mpr act on it (gm-vg294).
#
# THE GAP THIS FILLS
#
# When the ensemble splits, mpr escalates and a human picks a side. Until now
# there was no way to execute that pick. The two commands that exist both refuse
# the job for good reasons of their own:
#
#   run-pr      always runs a FRESH review. On a genuinely split PR that re-runs
#               the same three models over the same diff and re-derives the same
#               straddle — burning the ensemble to re-ask a question the human
#               has already answered.
#   clear-hold  un-holds, and completes the merge only for an `auto-merge`
#               verdict. Every other verdict needs fixups applied first, and
#               clear-hold deliberately does not apply them.
#
# So a chosen `fix-merge` had to be written out BY HAND onto the contributor
# branch (gastownhall/gascity#3919, operator 2026-08-04), losing the attribution
# and verification the fix executor normally provides.
#
# This lib supplies the missing read path: the reviewers already emit `## Category`
# and `## Fix Plan` in their intake markdown, and review-pr already preserves
# every reviewer's raw output under `intake/`. Nothing new has to be generated —
# the verdict the human chose is on disk, in full, and only needed to be loadable.
#
# THE SPLIT — what a pin does and does not override
#
# A pin replaces the ensemble's JUDGMENT with one reviewer's: category,
# confidence, fix plan, findings, test coverage, correctness risks, contributor
# draft. It does NOT touch the deterministic FACTS the run recorded about the PR
# — CodeQL alerts, docs render, CI state, critical-path detection, the dependency
# graph, human-review state, repo policy. Those are measurements, not opinions;
# a human choosing between reviewers is not choosing between measurements, and
# re-deriving them would need the network only to reach the same answer.
#
# WHY A HUMAN, ALWAYS
#
# Every function here is pure — no network, no model call, no mutation of the
# source run. The guardrails that make a pin safe (never autonomous, head must
# match, reviewer must actually have spoken) live at the call site in run-pr.sh
# where the live PR state is known. What this file guarantees is narrower and
# load-bearing: it will not manufacture a verdict. A reviewer that failed, or
# whose `## Category` did not parse, yields nothing rather than a default — the
# same distinction review-pr draws in classify_intake_category, and for the same
# reason. "Nobody said this" must never round to "somebody said the usual thing."
#
# Sourced by commands/run-pr.sh and directly by tests/test-pinned-verdict.sh.
# See docs/pinned-verdict.md for the operator workflow.

# The three ensemble reviewers, in the order review-pr runs them. Kept as one
# list so the "what IS pinnable" error path and the tests cannot drift from the
# set of names the flag accepts.
MPR_PIN_REVIEWERS="qwen claude codex"

# Run-dir entries the fork deliberately does NOT carry (mpr_pin_fork_run_dir).
# Two kinds, both reconstructible:
#   - working checkouts the reviewers used (pr-checkout, local-diff-repo). The
#     fix executor clones fresh into its own work root, so nothing downstream
#     reads these, and they are by far the largest thing in a run dir.
#   - the PREVIOUS run's action outputs (fix-executor*, gates, and the post-fix
#     records). Carrying those would let a fresh pin run read a stale executor
#     commit or gate result as if it were its own.
MPR_PIN_FORK_EXCLUDES="pr-checkout local-diff-repo gates fix-executor-output.md fix-executor-input.md fix-executor.json fix-executor.stderr.txt fix-executor-commit.sha merge-conflict-files.txt docs-render-postfix.json push-denied-comment.md"

mpr_pin_valid_reviewer() {
    case "${1:-}" in
        qwen|claude|codex) return 0 ;;
        *) return 1 ;;
    esac
}

mpr_pin_valid_category() {
    case "${1:-}" in
        auto-merge|fix-merge|cherry-pick|request-changes|close-superseded) return 0 ;;
        *) return 1 ;;
    esac
}

# A pinned category that implies the fix executor must have something to do.
mpr_pin_category_needs_fix_plan() {
    case "${1:-}" in
        fix-merge|cherry-pick) return 0 ;;
        *) return 1 ;;
    esac
}

mpr_pin_intake_file() {
    printf '%s/intake/%s-review.md' "${1:-}" "${2:-}"
}

mpr_pin_runs_dir() {
    # artifact_root owner repo pr
    printf '%s/%s-%s/pr-%s/runs' "${1:-}" "${2:-}" "${3:-}" "${4:-}"
}

# ---------------- section extraction ----------------
#
# Byte-identical in behavior to review-pr.sh's extract_section, including the
# leading `[HH:MM:SS]` strip: codex prefixes every line of its output with a
# timestamp, so a heading match that did not strip it would silently find
# nothing and report codex as unparseable on every run.

mpr_pin_extract_section() {
    local file="${1:-}" heading="${2:-}"
    [[ -f "$file" ]] || return 0
    awk -v heading="$heading" '
        function _strip(s) { sub(/^\[[0-9:]+\][[:space:]]*/, "", s); return s }
        _strip($0) == heading { in_section=1; next }
        _strip($0) ~ /^## / && in_section { exit }
        in_section { print }
    ' "$file"
}

mpr_pin_extract_single_line() {
    mpr_pin_extract_section "${1:-}" "${2:-}" \
        | sed '/^[[:space:]]*$/d' | head -n 1 \
        | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# mpr_pin_section_is_none SECTION_TEXT — true when a section carries no content.
# The intake prompt specifies the literal `none` for an empty Fix Plan /
# Correctness Risks, so blank and "none" are the same absence and both must be
# treated as "the reviewer supplied nothing here".
mpr_pin_section_is_none() {
    local text="${1:-}" squashed
    squashed="$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    [[ -z "$squashed" || "$squashed" == "none" ]]
}

# ---------------- reading one reviewer's verdict ----------------

# mpr_pin_category RUN_DIR REVIEWER
#   Prints the reviewer's recorded category on stdout, exit 0.
#   Exits 1 and prints NOTHING when this reviewer has no usable verdict in this
#   run — file absent (reviewer never ran or failed), heading missing
#   (unparseable), or a category outside the five (invalid). The caller cannot
#   distinguish those three from the exit code alone and should not try to: all
#   three mean the same thing for pinning, which is that there is no verdict here
#   to act on.
mpr_pin_category() {
    local run_dir="${1:-}" reviewer="${2:-}" file cat
    mpr_pin_valid_reviewer "$reviewer" || return 1
    file="$(mpr_pin_intake_file "$run_dir" "$reviewer")"
    [[ -s "$file" ]] || return 1
    cat="$(mpr_pin_extract_single_line "$file" "## Category")"
    [[ -n "$cat" ]] || return 1
    mpr_pin_valid_category "$cat" || return 1
    printf '%s' "$cat"
}

mpr_pin_confidence() {
    local run_dir="${1:-}" reviewer="${2:-}" file conf
    file="$(mpr_pin_intake_file "$run_dir" "$reviewer")"
    conf="$(mpr_pin_extract_single_line "$file" "## Confidence")"
    case "$conf" in
        high|medium|low) printf '%s' "$conf" ;;
        # An unparseable confidence is not a reason to refuse a pin — the human
        # already supplied the judgment the confidence was going to inform.
        *) printf 'medium' ;;
    esac
}

# mpr_pin_section RUN_DIR REVIEWER HEADING — a content section, normalized so an
# explicit "none" comes back empty. Used for Fix Plan / Top Findings / Test
# Coverage / Correctness Risks / Contributor Draft.
mpr_pin_section() {
    local file text
    file="$(mpr_pin_intake_file "${1:-}" "${2:-}")"
    text="$(mpr_pin_extract_section "$file" "${3:-}")"
    mpr_pin_section_is_none "$text" && return 0
    printf '%s' "$text"
}

mpr_pin_has_fix_plan() {
    [[ -n "$(mpr_pin_section "${1:-}" "${2:-}" "## Fix Plan")" ]]
}

# mpr_pin_candidates RUN_DIR — every reviewer in this run that COULD be pinned,
# as `reviewer<TAB>category` lines. This is what the refusal path prints, and it
# is the difference between "--use-verdict claude is not available" and a user
# having to open the run dir to find out what is.
mpr_pin_candidates() {
    local run_dir="${1:-}" r c
    for r in $MPR_PIN_REVIEWERS; do
        if c="$(mpr_pin_category "$run_dir" "$r")"; then
            printf '%s\t%s\n' "$r" "$c"
        fi
    done
}

# ---------------- locating the run to pin from ----------------

# mpr_pin_resolve_run_dir RUNS_DIR REVIEWER
#   Newest run dir under RUNS_DIR carrying a usable verdict from REVIEWER.
#   Run dirs are stamped YYYYMMDDTHHMMSSZ, so a reverse lexical sort is
#   chronological. The `latest` symlink is skipped — following it would make the
#   newest run appear twice and, worse, could resolve to a run we already
#   rejected. Prints the absolute path; exit 1 if no run qualifies.
mpr_pin_resolve_run_dir() {
    local runs_dir="${1:-}" reviewer="${2:-}" d
    [[ -d "$runs_dir" ]] || return 1
    while IFS= read -r d; do
        [[ -n "$d" ]] || continue
        [[ -L "$d" ]] && continue
        [[ -d "$d" ]] || continue
        if mpr_pin_category "$d" "$reviewer" >/dev/null; then
            (cd "$d" && pwd -P) && return 0
        fi
    done < <(find "$runs_dir" -mindepth 1 -maxdepth 1 2>/dev/null | sort -r)
    return 1
}

# mpr_pin_head_sha RUN_DIR — the head this run reviewed. Empty when unknown,
# which the caller must treat as "cannot prove the pin is current" rather than
# as a match.
mpr_pin_head_sha() {
    jq -r '.headRefOid // empty' "${1:-}/metadata.json" 2>/dev/null || true
}

# ---------------- forking the run dir ----------------

# mpr_pin_fork_run_dir SRC DST
#   Copy a completed run into a fresh run dir the pin run can write over, minus
#   MPR_PIN_FORK_EXCLUDES. Copying everything-but rather than an allowlist is
#   deliberate: run dirs gain artifacts over time, and an allowlist fails by
#   silently omitting the new one at exactly the moment some downstream reader
#   started depending on it.
#
#   The source is never modified. That is the point of forking at all — run-pr
#   rewrites review-decision.json and fix-plan.md in place, and overwriting the
#   ensemble's own record would destroy the evidence of what it said, which is
#   the provenance that made the split visible in the first place.
mpr_pin_fork_run_dir() {
    local src="${1:-}" dst="${2:-}" ex excludes=()
    [[ -d "$src" ]] || return 1
    mkdir -p "$dst" || return 1
    for ex in $MPR_PIN_FORK_EXCLUDES; do
        excludes+=(--exclude="./$ex")
    done
    tar -C "$src" "${excludes[@]}" -cf - . 2>/dev/null | tar -C "$dst" -xf - 2>/dev/null
}

# ---------------- provenance ----------------

# mpr_pin_provenance_json REVIEWER SRC_RUN_DIR CATEGORY CONFIDENCE HEAD_SHA \
#                         LIVE_HEAD_SHA STALE_OK PINNED_BY PINNED_AT SRC_DECISION_JSON
#
# The durable record that this decision was a human override. It deliberately
# carries what the ensemble ORIGINALLY said alongside what was pinned: an audit
# months later must be able to see that the ensemble was overridden, by whom,
# and away from what — otherwise a pinned run is indistinguishable from a
# unanimous one, and the split that motivated the pin disappears from the record.
mpr_pin_provenance_json() {
    local reviewer="${1:-}" src="${2:-}" category="${3:-}" confidence="${4:-}"
    local head="${5:-}" live_head="${6:-}" stale_ok="${7:-false}"
    local by="${8:-}" at="${9:-}" src_decision="${10:-}"
    local synth_cat="" reviewer_cats='{}'

    if [[ -s "$src_decision" ]]; then
        synth_cat="$(jq -r '.category // ""' "$src_decision" 2>/dev/null || echo "")"
        # .reviewer_categories at the top level is review-pr's bare ARRAY for the
        # (now-defunct) M4 ship-line axis -- positions don't identify reviewers.
        # The real named reviewer->category map lives at .ambiguity.reviewer_categories
        # (ambiguity-lib.sh). Only fall back to the top-level key if some other
        # producer ever writes it as an object; never treat the array as a map.
        reviewer_cats="$(jq -c '
            if (.ambiguity.reviewer_categories | type) == "object" then .ambiguity.reviewer_categories
            elif (.reviewer_categories | type) == "object" then .reviewer_categories
            else {}
            end
        ' "$src_decision" 2>/dev/null || echo '{}')"
    fi

    jq -n \
        --arg reviewer "$reviewer" \
        --arg source_run_dir "$src" \
        --arg source_run_stamp "$(basename "$src")" \
        --arg category "$category" \
        --arg confidence "$confidence" \
        --arg head_sha "$head" \
        --arg live_head_sha "$live_head" \
        --arg stale_ok "$stale_ok" \
        --arg pinned_by "$by" \
        --arg pinned_at "$at" \
        --arg ensemble_category "$synth_cat" \
        --argjson reviewer_categories "$reviewer_cats" \
        '{
           pinned: true,
           reviewer: $reviewer,
           category: $category,
           confidence: $confidence,
           ensemble_category: $ensemble_category,
           reviewer_categories: $reviewer_categories,
           source_run_dir: $source_run_dir,
           source_run_stamp: $source_run_stamp,
           head_sha: $head_sha,
           live_head_sha: $live_head_sha,
           head_matched: ($head_sha != "" and $head_sha == $live_head_sha),
           stale_ok: ($stale_ok == "true"),
           pinned_by: $pinned_by,
           pinned_at: $pinned_at
         }'
}

# mpr_pin_rewrite_decision RUN_DIR PROVENANCE_JSON
#   Rewrite the forked review-decision.json so the pinned reviewer's judgment is
#   what the dispatch reads, while every recorded FACT survives untouched.
#
#   `.synthesis_category` is left exactly as the ensemble wrote it and
#   `.pinned_verdict` is added rather than replacing anything, so the override is
#   additive in the record: no reader loses access to what the ensemble decided.
mpr_pin_rewrite_decision() {
    local run_dir="${1:-}" prov="${2:-}" decision="${1:-}/review-decision.json"
    local category confidence has_plan tmp
    [[ -s "$decision" ]] || return 1
    category="$(jq -r '.category' <<<"$prov")"
    confidence="$(jq -r '.confidence' <<<"$prov")"
    if [[ -s "$run_dir/fix-plan.md" ]]; then has_plan="true"; else has_plan="false"; fi

    tmp="$decision.pin.tmp"
    jq \
        --arg category "$category" \
        --arg confidence "$confidence" \
        --arg has_fix_plan "$has_plan" \
        --argjson pinned "$prov" \
        '.category = $category
         | .confidence = $confidence
         | .has_fix_plan = ($has_fix_plan == "true")
         | .pinned_verdict = $pinned' \
        "$decision" > "$tmp" 2>/dev/null || return 1
    mv -f "$tmp" "$decision"
}

# mpr_pin_coverage_note PROVENANCE_JSON — replaces the ensemble coverage footer on
# the published review body.
#
# The default footer reports "Reviewers: … Synthesis: …", which on a pinned run
# would present a maintainer's override as the ensemble's own consensus. It is
# the contributor's PR; if a human overruled the machines on it, the comment
# should say so — and naming the split is also the honest version, because the
# other reviewers did disagree and that is not a detail to quietly drop.
mpr_pin_coverage_note() {
    local prov="${1:-}" reviewer category ensemble split
    reviewer="$(jq -r '.reviewer' <<<"$prov" 2>/dev/null || echo "?")"
    category="$(jq -r '.category' <<<"$prov" 2>/dev/null || echo "?")"
    ensemble="$(jq -r '.ensemble_category // ""' <<<"$prov" 2>/dev/null || echo "")"
    split="$(jq -r '.reviewer_categories // {} | to_entries
                    | map("\(.key)=\(.value)") | join(", ")' <<<"$prov" 2>/dev/null || echo "")"

    printf '\n\n---\n'
    printf 'The automated reviewers did not agree on this one, so a maintainer read them and picked: this is **%s**, from the %s review.\n' \
        "$category" "$reviewer"
    [[ -n "$split" ]] && printf '\nWhat each reviewer said: %s.' "$split"
    if [[ -n "$ensemble" && "$ensemble" != "$category" ]]; then
        printf ' The combined pass had landed on `%s`.' "$ensemble"
    fi
    printf '\n'
}
