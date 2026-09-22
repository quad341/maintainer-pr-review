#!/usr/bin/env bash
# generated-artifacts-lib.sh — drop committed-but-generated files from the model
# payload ONLY where the repository has proved they are current.
#
# THE PROBLEM
#
# gascity#4878 and #4987 both failed codex intake with input_too_large: 1,225,448
# characters against a 1,048,576 limit. The bundle carried internal/api/openapi.json
# and the dashboard dist tree — machine-generated files nobody reviews by reading.
# Three intake legs failing is what dead-lettered a MERGEABLE PR, and this was one
# of the three. INCIDENT-2026-08-22 §8 wrote the rule; nothing implemented it, so
# codex has kept receiving oversized payloads.
#
# WHY THIS IS NOT A GLOB LIST
#
# The obvious fix — skip files matching a generated-looking pattern — is a
# published smuggling channel. Anyone who learns the pattern can put unreviewed
# code behind it, and the reviewer will state a verdict it never earned.
#
# What legitimises an exclusion is not the filename. It is that THE REPOSITORY
# ITSELF regenerates the file and diffs the result — in GitHub's sandbox, on a
# read-only token, on this exact head — and publishes the outcome as a check we
# can read. We are not vouching for the file; we are citing someone else's proof
# and saying who produced it.
#
# That proof is a property of one repository, never of the pack. gastownhall/gascity
# runs `Preflight / generated artifacts` (ci.yml:449 — `make dashboard-ci`,
# `make spec-ci`, `scripts/check-generated-docs-drift.sh`). Most repositories run
# nothing of the kind, and for them the correct behavior is to exclude nothing and
# review everything. An undeclared repo therefore excludes NOTHING — not as a
# conservative default we might relax later, but because there is no evidence to
# cite and a citation is the entire basis for the exclusion.
#
# FAIL CLOSED, EVERYWHERE
#
# Exclusion requires an explicit SUCCESS on the named check for the head under
# review. Every other outcome — failure, pending, skipped, absent, malformed
# policy, gh unreachable — excludes nothing and changes no behavior. The worst
# case of this library going wrong is the payload we already send today.
#
# ONE DELIBERATE NARROWING vs §8. §8 also says a RED check means "do not review"
# and an ABSENT one means "do not review and do not exclude" — escalation paths
# that belong to the hold machinery. This library implements only the payload
# half: GREEN excludes, everything else behaves exactly as it does today. That is
# strictly safer than the status quo and adds no new way to skip a review.
#
# Unit-tested by tests/test-generated-artifacts.sh.

# mpr_generated_policy REPO
#   Echo the repo's generated_artifacts policy as JSON, or {} when unavailable.
mpr_generated_policy() {
    local repo="${1:-}" pack_dir out
    [[ -n "$repo" ]] || { echo '{}'; return 0; }
    pack_dir="${PACK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
    out="$(python3 "$pack_dir/scripts/repo-policy.py" "$repo" 2>/dev/null)" || { echo '{}'; return 0; }
    jq -c '.generated_artifacts // {}' <<<"$out" 2>/dev/null || echo '{}'
}

# mpr_generated_check_conclusion REPO PR CHECK_NAME
#   Echo SUCCESS | FAILURE | PENDING | ABSENT for the named check on the PR's
#   current head.
#
#   SKIPPED IS **ABSENT**, NOT SUCCESS. This is the single most important line in
#   the file. classify_ci_state() in ci-gate-lib.sh folds SKIPPED into "passing",
#   which is right for "may this PR merge" — a path-gated job that had nothing to
#   do should not block a merge. It is exactly wrong here. We are asking a
#   different question: DID SOMETHING REGENERATE THIS FILE AND CHECK IT? A skipped
#   job regenerated nothing. Treating it as proof would exclude files on the
#   strength of a job that never ran, which is §8's "ABSENT is not green" with a
#   green tick next to it. gascity's preflight job is path-gated, so this case is
#   reachable in production, not hypothetical.
mpr_generated_check_conclusion() {
    local repo="${1:-}" pr="${2:-}" check="${3:-}" state
    [[ -n "$repo" && -n "$pr" && -n "$check" ]] || { echo "ABSENT"; return 0; }
    # Piped to a real jq rather than `gh --jq`: gh's built-in takes exactly one
    # expression and no jq flags, so `--jq --arg want ...` makes gh exit with
    # "accepts at most 1 arg(s), received 4". The fail-closed fallback below
    # turned that into a silent ABSENT — correct as a failure mode, and it would
    # have meant this feature never once fired in production while looking fine.
    state="$(gh pr view -R "$repo" "$pr" --json statusCheckRollup 2>/dev/null \
        | jq -r --arg want "$check" '
          [ .statusCheckRollup[]?
            | select((.name // .context // "") == $want)
            | (.conclusion // .state // .status // "") | tostring | ascii_upcase
          ] | first // "ABSENT"
        ' 2>/dev/null)" || { echo "ABSENT"; return 0; }
    [[ -n "$state" ]] || state="ABSENT"
    case "$state" in
        SUCCESS)                                  echo "SUCCESS" ;;
        FAILURE|ERROR|CANCELLED|TIMED_OUT|ACTION_REQUIRED) echo "FAILURE" ;;
        PENDING|QUEUED|IN_PROGRESS|EXPECTED|WAITING|REQUESTED) echo "PENDING" ;;
        *)                                        echo "ABSENT" ;;   # incl. SKIPPED, NEUTRAL
    esac
}

# mpr_path_matches_patterns PATH PATTERN...
#   Return 0 when PATH is covered by any pattern. Pure; no I/O.
#
#   `[[ ... == pattern ]]` is pattern matching, not pathname expansion, so `*`
#   spans `/` and a trailing `/**` covers a whole tree. Exact paths match exactly.
mpr_path_matches_patterns() {
    local path="${1:-}"; shift || true
    local pat
    [[ -n "$path" ]] || return 1
    for pat in "$@"; do
        [[ -n "$pat" ]] || continue
        # shellcheck disable=SC2053  # deliberate glob match against $pat
        [[ "$path" == $pat ]] && return 0
    done
    return 1
}

# mpr_generated_excludable REPO PR
#   Echo the newline-separated path patterns that may be excluded from the
#   payload for this PR, or NOTHING. Also echoes a one-line citation on fd 3 when
#   open, so callers can record WHY they excluded.
#
#   Emits nothing unless a check is declared AND concluded SUCCESS on this head.
mpr_generated_excludable() {
    local repo="${1:-}" pr="${2:-}" policy check concl
    policy="$(mpr_generated_policy "$repo")"
    check="$(jq -r '.verify_check // ""' <<<"$policy" 2>/dev/null || echo "")"
    [[ -n "$check" ]] || return 0          # repo declares no proof — exclude nothing
    jq -e '(.paths // []) | length > 0' <<<"$policy" >/dev/null 2>&1 || return 0

    concl="$(mpr_generated_check_conclusion "$repo" "$pr" "$check")"
    if [[ "$concl" != "SUCCESS" ]]; then
        echo "[mpr] generated-artifact exclusion NOT applied for ${repo}#${pr}: check '${check}' is ${concl}, not SUCCESS — reviewing every file (INCIDENT §8: absent is not green)" >&2
        return 0
    fi
    echo "[mpr] generated-artifact exclusion applied for ${repo}#${pr}, citing '${check}' = SUCCESS on this head" >&2
    jq -r '.paths[]' <<<"$policy" 2>/dev/null || true
}

# mpr_generated_declared_paths REPO
#   Echo the repo's declared generated-artifact path patterns whenever it
#   declares both a verify_check and at least one path — regardless of that
#   check's current conclusion.
#
#   THIS IS NOT AN EXCLUSION AUTHORITY. mpr_generated_excludable above is the
#   only function permitted to actually withhold anything from a reviewed
#   payload, and it stays SUCCESS-gated, unedited. This function only answers
#   "which paths would apply if that check had already gone green" — used
#   exclusively to test a hypothetical fit (mpr_generated_hypothetical_fit
#   below), never to exclude.
mpr_generated_declared_paths() {
    local repo="${1:-}" policy check
    policy="$(mpr_generated_policy "$repo")"
    check="$(jq -r '.verify_check // ""' <<<"$policy" 2>/dev/null || echo "")"
    [[ -n "$check" ]] || return 0
    jq -e '(.paths // []) | length > 0' <<<"$policy" >/dev/null 2>&1 || return 0
    jq -r '.paths[]' <<<"$policy" 2>/dev/null || true
}

# mpr_filter_generated_from_diff DIFF_IN DIFF_OUT EXCLUDED_PATHS_FILE
#   Copy DIFF_IN to DIFF_OUT, dropping the per-file sections whose path appears
#   in EXCLUDED_PATHS_FILE (one path per line). Echo the number of files dropped.
#
#   WHY THE DIFF AND NOT JUST THE INLINED FILE BODIES. The bodies are already
#   capped at 80KB by emit_changed_file_bodies, so filtering them alone would
#   have changed nothing. Measured on gascity#4878: diff.patch was 1,077,761
#   bytes of which 1,061,048 — 98% — were declared-generated, essentially all of
#   it one bundled dist/assets/index-*.js at 674,671 bytes. codex received
#   1,225,448 characters against a 1,048,576 limit. Dropping those sections
#   leaves 16,713 bytes of genuinely reviewable diff and brings the payload to
#   roughly 164,400 characters — under the limit, so that intake leg would have
#   succeeded rather than failing and helping dead-letter a MERGEABLE PR.
#
#   FAIL-OPEN BY CONSTRUCTION: a section whose path cannot be parsed is KEPT.
#   Every failure mode here leaves more in the payload, never less.
mpr_filter_generated_from_diff() {
    local in="${1:-}" out="${2:-}" excl="${3:-}"
    [[ -r "$in" && -n "$out" ]] || return 1
    if [[ ! -s "${excl:-/dev/null}" ]]; then
        cp -f "$in" "$out" 2>/dev/null || return 1
        echo 0; return 0
    fi
    awk -v exclfile="$excl" '
        BEGIN {
            while ((getline line < exclfile) > 0) { if (line != "") drop[line] = 1 }
            close(exclfile); skip = 0; n = 0
        }
        /^diff --git /{
            # "diff --git a/PATH b/PATH". Take field 4 and strip the b/ prefix.
            # Anything unexpected (spaces in a path, an odd header) leaves path
            # empty, which cannot be in drop[], so the section is KEPT.
            path = $4
            sub(/^b\//, "", path)
            if (path != "" && (path in drop)) { skip = 1; n++ } else { skip = 0 }
        }
        !skip { print }
        END { print n > "/dev/stderr" }
    ' "$in" > "$out" 2> >(cat >&2) || return 1
    grep -c . "$excl" 2>/dev/null || echo 0
}

# mpr_apply_generated_exclusions RUN_DIR REPO PR
#   The whole step, for review-pr.sh. No-op unless the repo declares a verify
#   check AND that check concluded SUCCESS on this head.
#
#   On exclusion it preserves the unfiltered diff as diff.full.patch — the
#   evidence must survive, because a verdict that cites an exclusion has to be
#   auditable against what was actually withheld — and records the citation in
#   generated-exclusions.json.
mpr_apply_generated_exclusions() {
    local run_dir="${1:-}" repo="${2:-}" pr="${3:-}"
    local -a pats=()
    local tmp_excl dropped n_pat

    [[ -d "$run_dir" && -s "$run_dir/diff.patch" && -s "$run_dir/files.txt" ]] || return 0

    mapfile -t pats < <(mpr_generated_excludable "$repo" "$pr")
    n_pat="${#pats[@]}"
    (( n_pat > 0 )) || return 0

    tmp_excl="$run_dir/.generated-excluded.paths"
    : > "$tmp_excl"
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        mpr_path_matches_patterns "$p" "${pats[@]}" && printf '%s\n' "$p" >> "$tmp_excl"
    done < "$run_dir/files.txt"

    if [[ ! -s "$tmp_excl" ]]; then
        rm -f "$tmp_excl"
        return 0
    fi

    cp -f "$run_dir/diff.patch" "$run_dir/diff.full.patch" 2>/dev/null || return 0
    if ! mpr_filter_generated_from_diff "$run_dir/diff.full.patch" \
            "$run_dir/diff.patch.filtered" "$tmp_excl" >/dev/null 2>&1; then
        rm -f "$run_dir/diff.patch.filtered"
        return 0
    fi
    mv -f "$run_dir/diff.patch.filtered" "$run_dir/diff.patch"

    dropped="$(grep -c . "$tmp_excl" 2>/dev/null || echo 0)"
    jq -n \
        --arg check "$(jq -r '.verify_check // ""' <<<"$(mpr_generated_policy "$repo")")" \
        --arg repo "$repo" --arg pr "$pr" \
        --argjson count "$dropped" \
        --argjson paths "$(jq -R -s 'split("\n") | map(select(length > 0))' < "$tmp_excl")" \
        '{repo:$repo, pr:$pr, verify_check:$check, conclusion:"SUCCESS",
          excluded_count:$count, excluded_paths:$paths,
          note:"Excluded from the model payload because the repository regenerated these files and diffed the result in its own CI on this head. The unfiltered diff is preserved as diff.full.patch."}' \
        > "$run_dir/generated-exclusions.json" 2>/dev/null || true
    rm -f "$tmp_excl"
    echo "[mpr] excluded $dropped verified-generated file(s) from the payload; unfiltered diff kept as diff.full.patch" >&2
}

# mpr_generated_hypothetical_fit RUN_DIR REPO BYTE_CEILING LINE_CEILING
#   gm-70khbi / gastownhall/gascity#5417: a PR whose generated-artifacts check
#   is ABSENT (stale head — a rebase/refresh would re-run it) or PENDING
#   (still running) is not necessarily too large; it may only look that way
#   because the one proof that would shrink it hasn't landed yet, since
#   mpr_generated_excludable (and therefore mpr_apply_generated_exclusions)
#   requires SUCCESS before excluding anything at all. This answers "would it
#   fit IF that check had already gone green" without touching the real
#   mechanism in any way: it never writes diff.full.patch,
#   generated-exclusions.json, or .generated-excluded.paths — those names are
#   reserved for mpr_apply_generated_exclusions — and it changes no behavior
#   about what is actually excluded from a real reviewed payload. All work
#   happens in mktemp files, cleaned up on every return path.
#
#   Same input guards as mpr_apply_generated_exclusions: no run dir, or no
#   non-empty diff.patch/files.txt, means "unknown" rather than a guess. A
#   ceiling of 0 means that dimension is disabled (this pack's convention —
#   see mpr_diff_ceiling_desc) and never trips "over" on its own.
#
#   Echoes: fits | over | unknown.
mpr_generated_hypothetical_fit() {
    local run_dir="${1:-}" repo="${2:-}" byte_ceiling="${3:-0}" line_ceiling="${4:-0}"
    local -a pats=()
    local tmp_excl="" tmp_diff="" n_pat p fit_bytes fit_lines

    [[ -d "$run_dir" && -s "$run_dir/diff.patch" && -s "$run_dir/files.txt" ]] || { echo "unknown"; return 0; }

    mapfile -t pats < <(mpr_generated_declared_paths "$repo")
    n_pat="${#pats[@]}"
    (( n_pat > 0 )) || { echo "unknown"; return 0; }

    tmp_excl="$(mktemp "${TMPDIR:-/tmp}/mpr-genfit-excl.XXXXXX")" || { echo "unknown"; return 0; }
    tmp_diff="$(mktemp "${TMPDIR:-/tmp}/mpr-genfit-diff.XXXXXX")" || { rm -f "$tmp_excl"; echo "unknown"; return 0; }

    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        mpr_path_matches_patterns "$p" "${pats[@]}" && printf '%s\n' "$p" >> "$tmp_excl"
    done < "$run_dir/files.txt"

    if [[ ! -s "$tmp_excl" ]]; then
        rm -f "$tmp_excl" "$tmp_diff"
        echo "unknown"; return 0
    fi

    if ! mpr_filter_generated_from_diff "$run_dir/diff.patch" "$tmp_diff" "$tmp_excl" >/dev/null 2>&1; then
        rm -f "$tmp_excl" "$tmp_diff"
        echo "unknown"; return 0
    fi

    fit_bytes="$(wc -c < "$tmp_diff" 2>/dev/null || echo 0)"
    fit_lines="$(wc -l < "$tmp_diff" 2>/dev/null || echo 0)"
    rm -f "$tmp_excl" "$tmp_diff"

    if [[ "$byte_ceiling" =~ ^[0-9]+$ ]] && (( byte_ceiling > 0 )) && (( fit_bytes > byte_ceiling )); then
        echo "over"; return 0
    fi
    if [[ "$line_ceiling" =~ ^[0-9]+$ ]] && (( line_ceiling > 0 )) && (( fit_lines > line_ceiling )); then
        echo "over"; return 0
    fi
    echo "fits"
}

# mpr_generated_exclusion_notice RUN_DIR
#   One prompt-ready block naming what was withheld and on whose authority.
#   Silent when nothing was excluded.
#
#   The reviewer MUST be told. A diff that silently omits files reads as a PR
#   that did not touch them, and a reviewer reasoning about, say, an API change
#   whose generated client is missing would draw a confident wrong conclusion.
mpr_generated_exclusion_notice() {
    local run_dir="${1:-}" f
    f="$run_dir/generated-exclusions.json"
    [[ -s "$f" ]] || return 0
    echo
    echo "GENERATED FILES WITHHELD FROM THIS DIFF"
    echo '```'
    jq -r '"\(.excluded_count) file(s) were removed from the diff above.\n" +
           "Authority: the check \"\(.verify_check)\" concluded \(.conclusion) on this exact head.\n" +
           "That job regenerates these files and fails if the result differs from what is committed,\n" +
           "so they are verified current by the repository itself rather than by you.\n" +
           "Do NOT treat their absence as \"the PR did not change them\" — it changed them, and they were checked.\n" +
           "Withheld:\n" + (.excluded_paths | map("  " + .) | join("\n"))' "$f" 2>/dev/null
    echo '```'
}
