#!/usr/bin/env bash
#
# issue-xref.sh — standalone maintainer issue cross-reference for one PR.
#
# During (or after) an mpr review, link the open issue(s) a PR fixes/relates to
# FOR the contributor: a clearly maintainer-attributed, REFERENCE-ONLY block on
# the PR description. Never closes; never uses closing keywords. Scope: a
# maintained-repo allowlist (gascity only, for now).
#
# This is the human-in-the-loop entry point — it mirrors how the prototype was
# run by hand. The SAME logic runs automatically as a per-PR step inside
# `run-pr` (see commands/run-pr.sh); both call issue_xref_run in
# scripts/issue-xref-lib.sh. See docs/issue-xref.md for the full design.
#
# Usage:
#   gc maintainer-pr-review issue-xref --pr <number-or-url> [--repo owner/repo]
#                                      [--write | --shadow | --dry-run]
#
#   --write    (default) deep-confirm, write the PR block, record eval beads.
#   --shadow   deep-confirm + eval beads, but DO NOT write to the PR.
#   --dry-run  preview only: deep-confirm, write nothing and record no beads.
#
# Prints the step's record directory on stdout.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
export PACK_DIR

# gate-discovery-lib.sh must be sourced before issue-xref-lib.sh: it defines
# mpr_timeout_reap, which _issue_xref_model() uses for its model call
# (gm-7fad27 — every shell-capable mpr model invocation must be reaped).
# shellcheck source=../scripts/gate-discovery-lib.sh
. "$PACK_DIR/scripts/gate-discovery-lib.sh"
# shellcheck source=../scripts/issue-xref-lib.sh
. "$PACK_DIR/scripts/issue-xref-lib.sh"

usage() {
    cat <<'EOF'
Usage:
  gc maintainer-pr-review issue-xref --pr <number-or-url> [--repo owner/repo]
                                     [--write | --shadow | --dry-run]

Adds a maintainer-attributed, reference-only "Related to #N" block to a PR for
the open issue(s) it fixes/relates to. Deep-confirms every candidate before any
write; only HIGH-confidence, not-already-linked matches are written. Records one
eval bead per evaluated candidate. Scope: GC_MPR_ISSUE_XREF_REPOS (default
gastownhall/gascity). Prints the record directory on stdout.

  --write    (default) write the PR block + record eval beads.
  --shadow   eval beads only; do NOT write to the PR.
  --dry-run  preview only; write nothing and record no beads.
EOF
}

PR_ARG=""
REPO_ARG="gastownhall/gascity"
MODE_FLAG=""
ARTIFACT_ROOT="${ARTIFACT_ROOT:-.gc/maintainer-pr-review}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pr) PR_ARG="${2:-}"; shift 2 ;;
        --repo) REPO_ARG="${2:-}"; shift 2 ;;
        --write) MODE_FLAG="write"; shift ;;
        --shadow) MODE_FLAG="shadow"; shift ;;
        --dry-run) MODE_FLAG="dry-run"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[[ -n "$PR_ARG" ]] || { echo "--pr is required" >&2; exit 2; }

# Resolve PR target (number or full URL), mirroring review-pr.sh.
OWNER=""; REPO_NAME=""; PR_NUMBER=""
if [[ "$PR_ARG" =~ ^https://github\.com/([^/]+)/([^/]+)/pull/([0-9]+)$ ]]; then
    OWNER="${BASH_REMATCH[1]}"; REPO_NAME="${BASH_REMATCH[2]}"; PR_NUMBER="${BASH_REMATCH[3]}"
else
    [[ "$PR_ARG" =~ ^[0-9]+$ ]] || { echo "--pr must be a PR number or full PR URL" >&2; exit 2; }
    PR_NUMBER="$PR_ARG"; OWNER="${REPO_ARG%%/*}"; REPO_NAME="${REPO_ARG#*/}"
fi
REPO_FULL="$OWNER/$REPO_NAME"

# Translate the CLI mode flag into the lib's mode + knobs.
MODE_ARG=()
case "$MODE_FLAG" in
    write|"")  MODE_ARG=(--mode write) ;;
    shadow)    MODE_ARG=(--mode shadow) ;;
    dry-run)   MODE_ARG=(--mode shadow); export GC_MPR_ISSUE_XREF_EVAL_BEADS=0 ;;
esac

TS="$(date -u +%Y%m%dT%H%M%SZ)"
RECORD_DIR="$ARTIFACT_ROOT/${OWNER}-${REPO_NAME}/pr-${PR_NUMBER}/issue-xref/${TS}"
mkdir -p "$RECORD_DIR"

issue_xref_run --repo "$REPO_FULL" --pr "$PR_NUMBER" --record-dir "$RECORD_DIR" "${MODE_ARG[@]}"
