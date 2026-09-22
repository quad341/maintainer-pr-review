#!/usr/bin/env bash
#
# docs-render-precheck.sh — validate that a docs-touching PR still RENDERS on
# Mintlify before mpr lets it reach a merge category, producing a deterministic
# fact synthesis (and a post-synthesis veto) can rely on.
#
# Motivation (gm-mk95b, 2026-06-06): mpr reviews the raw markdown/diff, never
# how it BUILDS or renders on Mintlify (docs.gascityhall.com). Render-only
# breakage — a broken internal link, bad frontmatter, a malformed nav entry —
# is invisible in a GitHub diff and sails straight through the ensemble. The
# concrete miss was gastownhall/gascity#1260 ("Fixing link in quickstart"):
# the diff looked like a valid link fix but would have broken a currently-
# working link on the live site. @devondocs caught it by hand and asked for a
# guardrail. This is that guardrail.
#
# Shape mirrors scripts/codeql-precheck.sh: a cheap deterministic precheck that
# (a) feeds a ground-truth fact into synthesis and (b) backs a post-synthesis
# guard that vetoes merge categories when the docs render is broken. Unlike
# CodeQL (a pure code-scanning API call), this needs the contributor's actual
# files — so it runs `mint` against the PR-head checkout mpr already makes
# (commands/review-pr.sh:checkout_pr_head, decision B).
#
# BASELINE-AWARE (gm-mk95b, empirically required). A naive "fail on ANY broken
# link" gate is unusable: gascity's live docs already carry pre-existing broken
# links, so every docs PR — even one that never touches them — would be held.
# The real #1260 failure mode is a REGRESSION (a working link broken by the
# diff). So when the PR-head tree has broken links, we materialize the BASE
# docs tree (git archive of the base ref's docs subtree — local, no extra
# checkout) and report only the NET-NEW breakage the PR introduces. Pre-existing
# baseline breakage is recorded but never blocks. The base comparison runs ONLY
# when the head actually fails, so clean PRs stay a single fast pass.
#
# PUBLISHED-BUILD FIDELITY (gm-mk95b, operator ask 2026-06-06). The gate's source
# of truth is how docs render on the LIVE Mintlify site, not the raw CLI verdict.
# `mint broken-links` over-reports bare-relative STATIC ASSET refs (images, etc.)
# that the published build serves fine — verified against docs.gascityhall.com:
# tutorials/03-sessions.md's `mayor-*.png` were CLI-flagged yet serve HTTP 200
# live, while a .md PAGE link pointing OUTSIDE the published docs/ tree
# (engdocs/...) was BOTH CLI-flagged AND a genuine 404 on live. So we reconcile
# ONLY static-asset records whose resolved target exists INSIDE the docs root and
# NEVER page links — on-disk existence does NOT prove a page is published (that
# engdocs file exists in-repo yet 404s). Toggle: GC_MPR_DOCS_RENDER_ASSET_RECONCILE=0.
#
# Usage:
#   docs-render-precheck.sh <checkout-dir> <files-txt> [<owner/repo>] [<base-ref>]
#
#   <checkout-dir>  PR-head working tree ($RUN_DIR/pr-checkout); a git repo with
#                   an `origin` remote. May be empty/missing if checkout failed.
#   <files-txt>     One changed path per line (review-pr.sh writes files.txt).
#   <owner/repo>    Optional, for human-readable messages only.
#   <base-ref>      Optional base branch (metadata.json .baseRefName). Enables
#                   the net-new delta; without it the gate degrades to a
#                   changed-files-scoped check (still baseline-FP-free).
#
# Output (stdout, JSON):
#   {
#     "status": "pass" | "fail" | "not-applicable" | "unavailable"
#               | "disabled" | "error",
#     "docs_root": "docs" | "." | null,
#     "config":    "docs/docs.json" | null,
#     "baseline_compared": true | false,   # did we diff against the base tree?
#     "checks": [
#       { "name": "broken-links", "ran": true, "ok": false, "exit_code": 1,
#         "summary": "...", "new": ["quickstart.mdx -> /old"], "baseline": [...],
#         "reconciled": ["tutorials/x.md -> shot.png"], "output_excerpt": "..." }, ...
#     ],
#     "failed_checks": ["broken-links"],   # checks with NET-NEW failures
#     "reason": "<human note>"
#   }
#
# Exit codes:
#   0 — ALWAYS. A precheck must never hard-block the pipeline on tooling.
#       "Broken docs" is reported as status=fail (a fact for the veto), never as
#       a nonzero exit. review-pr.sh owns the policy: on unavailable/error it
#       does NOT veto by default (fail-open), unless GC_MPR_DOCS_RENDER_STRICT=1.
#
# Env knobs (all optional):
#   GC_MPR_DOCS_RENDER_ENABLE        1|0   master switch (default 1)
#   GC_MPR_DOCS_RENDER_ROOT          path  explicit docs root (rel to checkout)
#   GC_MPR_DOCS_RENDER_CHECKS        csv   checks to run, in order
#                                          (default "broken-links,validate")
#   GC_MPR_DOCS_RENDER_ASSET_RECONCILE 1|0 reconcile in-tree static-asset refs the
#                                          published build serves but the CLI
#                                          over-reports (default 1; header note)
#   GC_MPR_MINT_CMD                  str   Mintlify CLI invocation
#                                          (default "npx --yes mint@latest")
#   GC_MPR_MINT_VALIDATE_ARGS        str   extra `mint validate` args
#                                          (default "--disable-openapi")
#   GC_MPR_MINT_BROKEN_LINKS_ARGS    str   extra `mint broken-links` args
#                                          (default "")
#   GC_MPR_DOCS_RENDER_TIMEOUT       secs  per-check wall-clock cap (default 180)

set -u
set -o pipefail

usage() { echo "Usage: docs-render-precheck.sh <checkout-dir> <files-txt> [<owner/repo>] [<base-ref>]" >&2; exit 2; }

[[ $# -ge 2 ]] || usage
CHECKOUT_DIR="$1"
FILES_TXT="$2"
REPO_FULL="${3:-}"
BASE_REF="${4:-}"

ENABLE="${GC_MPR_DOCS_RENDER_ENABLE:-1}"
EXPLICIT_ROOT="${GC_MPR_DOCS_RENDER_ROOT:-}"
CHECKS_CSV="${GC_MPR_DOCS_RENDER_CHECKS:-broken-links,validate}"
ASSET_RECONCILE="${GC_MPR_DOCS_RENDER_ASSET_RECONCILE:-1}"
MINT_CMD="${GC_MPR_MINT_CMD:-npx --yes mint@latest}"
VALIDATE_ARGS="${GC_MPR_MINT_VALIDATE_ARGS:---disable-openapi}"
BROKEN_LINKS_ARGS="${GC_MPR_MINT_BROKEN_LINKS_ARGS:-}"
RENDER_TIMEOUT="${GC_MPR_DOCS_RENDER_TIMEOUT:-180}"

# Named, not bare (gm-a49jw). The trap below already means this does not leak;
# the template is about what happens if it ever does. A bare `mktemp -d` yields
# /tmp/tmp.XXXXXXXXXX, which names no owner — the reason 5129 orphaned dirs on
# this host could not be attributed to a caller without bisecting the suite.
WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/mpr-docs-render.XXXXXX")"
trap 'rm -rf "$WORK_TMP"' EXIT

# emit_json STATUS DOCS_ROOT CONFIG BASELINE_COMPARED CHECKS_JSON FAILED_JSON REASON
emit_json() {
    jq -n \
        --arg status "$1" --arg docs_root "$2" --arg config "$3" \
        --argjson baseline_compared "$4" --argjson checks "$5" \
        --argjson failed "$6" --arg reason "$7" \
        '{
            status: $status,
            docs_root: (if $docs_root == "" then null else $docs_root end),
            config: (if $config == "" then null else $config end),
            baseline_compared: $baseline_compared,
            checks: $checks,
            failed_checks: $failed,
            reason: $reason
        }'
}

# --- master switch ---------------------------------------------------------
if [[ "$ENABLE" != "1" ]]; then
    emit_json "disabled" "" "" false "[]" "[]" "docs-render gate disabled via GC_MPR_DOCS_RENDER_ENABLE=$ENABLE"; exit 0
fi
if [[ -z "$CHECKOUT_DIR" || ! -d "$CHECKOUT_DIR" ]]; then
    emit_json "unavailable" "" "" false "[]" "[]" "no PR-head checkout available — cannot render docs"; exit 0
fi

# --- locate the Mintlify config in the checkout ----------------------------
# docs.json is current; mint.json is the legacy name. The directory CONTAINING
# the config is the docs project root we cd into to run `mint`.
CONFIG_REL=""
if [[ -n "$EXPLICIT_ROOT" ]]; then
    for name in docs.json mint.json; do
        [[ -f "$CHECKOUT_DIR/$EXPLICIT_ROOT/$name" ]] && { CONFIG_REL="${EXPLICIT_ROOT%/}/$name"; CONFIG_REL="${CONFIG_REL#./}"; break; }
    done
else
    for cand in docs/docs.json docs.json docs/mint.json mint.json; do
        [[ -f "$CHECKOUT_DIR/$cand" ]] && { CONFIG_REL="$cand"; break; }
    done
fi
if [[ -z "$CONFIG_REL" ]]; then
    emit_json "not-applicable" "" "" false "[]" "[]" "no Mintlify config (docs.json/mint.json) in PR-head checkout — not a Mintlify docs repo"; exit 0
fi
DOCS_ROOT="$(dirname "$CONFIG_REL")"

# --- applicability: did the PR touch the docs project? ---------------------
docs_touched() {
    local path
    [[ -s "$FILES_TXT" ]] || return 1
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        [[ "$path" == "$CONFIG_REL" ]] && return 0
        if [[ "$DOCS_ROOT" == "." ]]; then
            case "$path" in *.md|*.mdx) return 0 ;; esac
        else
            case "$path" in "$DOCS_ROOT"/*) return 0 ;; esac
        fi
    done < "$FILES_TXT"
    return 1
}
if ! docs_touched; then
    emit_json "not-applicable" "$DOCS_ROOT" "$CONFIG_REL" false "[]" "[]" "PR does not touch the docs project ($DOCS_ROOT/) — render check skipped"; exit 0
fi

# --- is the Mintlify CLI runnable? -----------------------------------------
read -r -a MINT_CMD_ARR <<< "$MINT_CMD"
MINT_BIN="${MINT_CMD_ARR[0]:-}"
if [[ -z "$MINT_BIN" ]] || ! command -v "$MINT_BIN" >/dev/null 2>&1; then
    emit_json "unavailable" "$DOCS_ROOT" "$CONFIG_REL" false "[]" "[]" "Mintlify CLI not runnable: '$MINT_BIN' not on PATH (set GC_MPR_MINT_CMD or install node/npx)"; exit 0
fi

TIMEOUT_PREFIX=()
command -v timeout >/dev/null 2>&1 && TIMEOUT_PREFIX=(timeout "$RENDER_TIMEOUT")

# run_mint CHECK DOCS_DIR OUT_FILE -> exit code; combined output -> OUT_FILE.
run_mint() {
    local check="$1" docs_dir="$2" out="$3" extra=()
    case "$check" in
        broken-links) read -r -a extra <<< "$BROKEN_LINKS_ARGS" ;;
        validate)     read -r -a extra <<< "$VALIDATE_ARGS" ;;
    esac
    ( cd "$docs_dir" && "${TIMEOUT_PREFIX[@]}" "${MINT_CMD_ARR[@]}" "$check" "${extra[@]}" ) > "$out" 2>&1
}

# normalize OUT_FILE -> clean, indent-preserving lines (ANSI/spinner/npm noise out).
# mint indents broken-link targets with NON-BREAKING spaces (U+00A0, \xc2\xa0),
# which [[:space:]] does NOT match — convert them to ASCII spaces FIRST so the
# indentation-keyed parser below sees targets as indented. (Verified against
# real `mint broken-links` output via cat -A; gm-mk95b.)
normalize() {
    sed -E 's/\xc2\xa0/ /g; s/\x1b\[[0-9;?]*[A-Za-z]//g; s/\r//g' "$1" \
        | grep -vaiE 'npm warn|deprecated|checking for broken links|validating build|^[[:space:]]*$' || true
}

# parse_broken_records: normalized stdin -> "source<TAB>target" set (one/line).
# Keys off INDENTATION (robust across the box-glyph/bullet): a non-indented,
# non-summary line is a source-file header; indented lines are its broken
# targets (leading glyph/bullet stripped). Output is sorted -u (a SET).
parse_broken_records() {
    awk '
        /^[Ff]ound .* broken/ { next }
        /^[[:space:]]/ {
            line=$0; sub(/^[[:space:]]+/,"",line);
            sub(/^[^[:alnum:]._\/]+[[:space:]]*/,"",line);   # strip leading glyph/bullet
            if (line != "" && src != "") print src "\t" line;
            next
        }
        /[^[:space:]]/ { src=$0 }
    ' | sort -u
}

# positive broken-count backstop for the undocumented exit-0-with-findings case.
broken_links_positive_count() { grep -qiE '([1-9][0-9]*)[[:space:]]+broken[[:space:]]+link|found[[:space:]]+([1-9][0-9]*)[[:space:]]+broken' "$1"; }

# --- asset reconciliation (published-build fidelity; see header) ------------
# `mint broken-links` over-reports bare-relative STATIC ASSET refs (images, etc.)
# that the published Mintlify build actually serves. We drop a broken-link record
# ONLY when its target is a static asset whose resolved path EXISTS INSIDE the
# docs root — never a page link, and never a target that escapes the docs root,
# so genuine link rot (incl. .md links to files outside the published tree, the
# engdocs/ case) is preserved. Verified against live docs.gascityhall.com.

# _norm_path PATH -> lexically normalized path (collapse ./ and ../). A result
# that begins with ".." means the path escaped its starting root.
_norm_path() {
    awk -v p="$1" 'BEGIN{
        n=split(p,a,"/"); m=0
        for(i=1;i<=n;i++){ s=a[i]
            if(s=="."||s=="")continue
            if(s==".."){ if(m>0&&out[m]!="..")m--; else out[++m]=".."; continue }
            out[++m]=s }
        r=""; for(i=1;i<=m;i++) r=(r==""?out[i]:r"/"out[i]); print r }'
}

# _is_servable_asset SOURCE TARGET DOCS_ABS -> 0 iff TARGET is a static asset
# whose resolved path exists inside DOCS_ABS (so the published build serves it).
_is_servable_asset() {
    local src="$1" tgt="$2" docs_abs="$3"
    local t="${tgt%%#*}"; t="${t%%\?*}"                      # strip #frag and ?query
    [[ -z "$t" ]] && return 1
    case "$t" in http://*|https://*|//*|mailto:*|tel:*|ftp://*) return 1 ;; esac
    local ext="${t##*.}"; ext="$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')"
    case "$ext" in
        png|jpg|jpeg|gif|svg|webp|avif|ico|bmp|tif|tiff|pdf|mp4|webm|mov|mp3|wav|m4a|ogg|woff|woff2|ttf|otf|eot|zip) ;;
        *) return 1 ;;
    esac
    local resolved d
    if [[ "$t" == /* ]]; then
        resolved="${t#/}"                                    # absolute from docs root
    else
        d="$(dirname "$src")"; [[ "$d" == "." ]] && resolved="$t" || resolved="$d/$t"
    fi
    resolved="$(_norm_path "$resolved")"
    [[ -z "$resolved" || "$resolved" == ..* ]] && return 1   # escapes docs root
    [[ -f "$docs_abs/$resolved" ]]
}

# reconcile_assets RECS_FILE DOCS_ABS [DROPPED_OUT] -> kept "source<TAB>target"
# records on stdout (dropped servable-asset records appended to DROPPED_OUT). A
# pass-through when GC_MPR_DOCS_RENDER_ASSET_RECONCILE != 1.
reconcile_assets() {
    local recs="$1" docs_abs="$2" dropped="${3:-/dev/null}" src tgt
    if [[ "$ASSET_RECONCILE" != "1" ]]; then cat "$recs"; return 0; fi
    while IFS=$'\t' read -r src tgt; do
        [[ -z "$src" ]] && continue
        if _is_servable_asset "$src" "$tgt" "$docs_abs"; then
            printf '%s\t%s\n' "$src" "$tgt" >> "$dropped"
        else
            printf '%s\t%s\n' "$src" "$tgt"
        fi
    done < "$recs"
}

DOCS_ABS="$CHECKOUT_DIR/$DOCS_ROOT"

# --- phase 1: run all requested checks on the PR-head tree -----------------
declare -A HEAD_RC HEAD_OK HEAD_SUMMARY
HEAD_OUT_DIR="$WORK_TMP/head"; mkdir -p "$HEAD_OUT_DIR"
RAN_ANY="false"; HEAD_ANY_FAIL="false"
IFS=',' read -r -a CHECK_LIST <<< "$CHECKS_CSV"
CLEAN_CHECKS=()
for raw in "${CHECK_LIST[@]}"; do
    check="$(printf '%s' "$raw" | tr -d '[:space:]')"; [[ -z "$check" ]] && continue
    CLEAN_CHECKS+=("$check")
    out="$HEAD_OUT_DIR/$check.txt"
    run_mint "$check" "$DOCS_ABS" "$out"; rc=$?
    HEAD_RC[$check]=$rc
    if [[ "$rc" == "124" ]]; then
        HEAD_OK[$check]="null"; HEAD_SUMMARY[$check]="timed out after ${RENDER_TIMEOUT}s"
    else
        RAN_ANY="true"
        if [[ "$rc" -eq 0 ]]; then
            if [[ "$check" == "broken-links" ]] && broken_links_positive_count "$out"; then
                HEAD_OK[$check]="false"; HEAD_SUMMARY[$check]="broken links reported (exit 0 but output shows broken links)"
            else
                HEAD_OK[$check]="true"; HEAD_SUMMARY[$check]="ok"
            fi
        else
            HEAD_OK[$check]="false"; HEAD_SUMMARY[$check]="exited $rc"
        fi
        [[ "${HEAD_OK[$check]}" == "false" ]] && HEAD_ANY_FAIL="true"
    fi
done

# --- phase 2: baseline materialization (only if the head actually failed) --
BASELINE_COMPARED="false"
BASE_ABS=""
if [[ "$HEAD_ANY_FAIL" == "true" ]]; then
    base_tree="$WORK_TMP/base"; mkdir -p "$base_tree"
    base_resolved=""
    # Resolve a base tree-ish: fetch the named base ref into the checkout repo
    # (it already has origin), then archive just the docs subtree locally.
    if [[ -n "$BASE_REF" ]] && git -C "$CHECKOUT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        if git -C "$CHECKOUT_DIR" fetch --depth 1 --no-tags origin \
              "+refs/heads/${BASE_REF}:refs/remotes/origin/__mpr_docs_base" >/dev/null 2>&1; then
            if git -C "$CHECKOUT_DIR" archive refs/remotes/origin/__mpr_docs_base -- "$DOCS_ROOT" 2>/dev/null \
                  | tar -x -C "$base_tree" 2>/dev/null; then
                base_resolved="yes"
            fi
        fi
    fi
    if [[ "${base_resolved:-}" == "yes" ]]; then
        BASE_ABS="$base_tree/$DOCS_ROOT"
        [[ -d "$BASE_ABS" ]] || BASE_ABS="$base_tree"   # root-config archive
        BASELINE_COMPARED="true"
    fi
fi

# changed docs files (relative to DOCS_ROOT) — for the no-baseline fallback.
changed_under_docs() {
    local p
    while IFS= read -r p; do
        [[ -z "$p" ]] && continue
        if [[ "$DOCS_ROOT" == "." ]]; then echo "$p"; else case "$p" in "$DOCS_ROOT"/*) echo "${p#"$DOCS_ROOT"/}";; esac; fi
    done < "$FILES_TXT" | sort -u
}

# --- phase 3: classify each check as NET-NEW failure or pre-existing -------
CHECKS_JSON="[]"; FAILED_JSON="[]"; NET_NEW_FAIL="false"
for check in "${CLEAN_CHECKS[@]}"; do
    rc="${HEAD_RC[$check]}"; ok="${HEAD_OK[$check]}"; summary="${HEAD_SUMMARY[$check]}"
    ran="true"; [[ "$ok" == "null" ]] && ran="false"
    new_json="[]"; baseline_json="[]"; reconciled_json="[]"; newly_fails="false"
    head_out="$HEAD_OUT_DIR/$check.txt"
    head_excerpt="$(normalize "$head_out" | tail -c 4000)"

    if [[ "$ok" == "false" ]]; then
        if [[ "$check" == "broken-links" ]]; then
            head_recs="$WORK_TMP/head-bl.txt"; recon_drop="$WORK_TMP/head-bl-recon.txt"; : > "$recon_drop"
            normalize "$head_out" | parse_broken_records > "$WORK_TMP/head-bl-raw.txt"
            # Reflect the published build: drop in-tree static-asset records the
            # live Mintlify site serves but the CLI over-reports (header note).
            reconcile_assets "$WORK_TMP/head-bl-raw.txt" "$DOCS_ABS" "$recon_drop" | sort -u > "$head_recs"
            reconciled_json="$(jq -R . "$recon_drop" | jq -sc 'map(select(length>0))')"
            if [[ "$BASELINE_COMPARED" == "true" ]]; then
                base_bl="$WORK_TMP/base-bl.out"; run_mint broken-links "$BASE_ABS" "$base_bl" || true
                normalize "$base_bl" | parse_broken_records > "$WORK_TMP/base-bl-raw.txt"
                base_recs="$WORK_TMP/base-bl.txt"; reconcile_assets "$WORK_TMP/base-bl-raw.txt" "$BASE_ABS" | sort -u > "$base_recs"
                # NET-NEW = head records absent from base records.
                comm -23 "$head_recs" "$base_recs" > "$WORK_TMP/new-bl.txt" || true
                new_json="$(jq -R . "$WORK_TMP/new-bl.txt" | jq -sc 'map(select(length>0))')"
                baseline_json="$(comm -12 "$head_recs" "$base_recs" 2>/dev/null | jq -R . | jq -sc 'map(select(length>0))')"
            else
                # No base: keep only broken links whose SOURCE is a changed file
                # (catches #1260-style edits; suppresses unrelated baseline links).
                changed_under_docs > "$WORK_TMP/changed.txt"
                : > "$WORK_TMP/new-bl.txt"
                while IFS=$'\t' read -r src tgt; do
                    [[ -z "$src" ]] && continue
                    if grep -qxF "$src" "$WORK_TMP/changed.txt"; then printf '%s\t%s\n' "$src" "$tgt" >> "$WORK_TMP/new-bl.txt"; fi
                done < "$head_recs"
                new_json="$(jq -R . "$WORK_TMP/new-bl.txt" | jq -sc 'map(select(length>0))')"
            fi
            [[ "$(jq 'length' <<<"$new_json")" -gt 0 ]] && newly_fails="true"
        else
            # validate (and any other check): binary. NET-NEW iff base passes.
            if [[ "$BASELINE_COMPARED" == "true" ]]; then
                base_v="$WORK_TMP/base-$check.out"; run_mint "$check" "$BASE_ABS" "$base_v"; brc=$?
                if [[ "$brc" -eq 0 ]]; then newly_fails="true"; else newly_fails="false"; baseline_json="$(jq -nc '["pre-existing on base"]')"; fi
            else
                newly_fails="true"   # can't prove pre-existing without a base
            fi
        fi
        [[ "$newly_fails" == "true" ]] && NET_NEW_FAIL="true"
    fi

    CHECKS_JSON="$(jq -c \
        --arg name "$check" --argjson ran "$ran" --argjson ok "$ok" \
        --argjson exit_code "$rc" --arg summary "$summary" \
        --argjson newly_fails "$newly_fails" --argjson new "$new_json" \
        --argjson baseline "$baseline_json" --argjson reconciled "$reconciled_json" --arg excerpt "$head_excerpt" \
        '. + [{name:$name, ran:$ran, ok:$ok, newly_fails:$newly_fails, exit_code:$exit_code, summary:$summary, new:$new, baseline:$baseline, reconciled:$reconciled, output_excerpt:$excerpt}]' \
        <<< "$CHECKS_JSON")"
    [[ "$newly_fails" == "true" ]] && FAILED_JSON="$(jq -c --arg n "$check" '. + [$n]' <<< "$FAILED_JSON")"
done

# --- aggregate -------------------------------------------------------------
if [[ "$NET_NEW_FAIL" == "true" ]]; then
    failed_names="$(jq -r 'join(", ")' <<< "$FAILED_JSON")"
    base_note="vs base"; [[ "$BASELINE_COMPARED" == "true" ]] || base_note="changed-files-scoped (no base ref)"
    emit_json "fail" "$DOCS_ROOT" "$CONFIG_REL" "$BASELINE_COMPARED" "$CHECKS_JSON" "$FAILED_JSON" \
        "docs render REGRESSION: PR introduces failures in $failed_names ($base_note) — pre-existing baseline breakage is suppressed"
elif [[ "$RAN_ANY" == "true" ]]; then
    note="docs render clean on the PR-head tree"
    [[ "$HEAD_ANY_FAIL" == "true" ]] && note="docs render OK: PR introduces no net-new breakage (pre-existing baseline and published-build-served in-tree assets suppressed)"
    emit_json "pass" "$DOCS_ROOT" "$CONFIG_REL" "$BASELINE_COMPARED" "$CHECKS_JSON" "[]" "$note"
else
    emit_json "error" "$DOCS_ROOT" "$CONFIG_REL" "$BASELINE_COMPARED" "$CHECKS_JSON" "[]" \
        "docs render unverified: no check produced a verdict (timeout or CLI failure)"
fi
exit 0
