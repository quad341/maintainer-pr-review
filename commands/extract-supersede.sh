#!/usr/bin/env bash
#
# extract-supersede.sh — extract a clean SUBSET of files from a source PR into a
# fresh PR on a target repo, then (real mode only) close the source PR as
# superseded.
#
# This is the executor half of a "detect-and-escalate" maintainer policy: a human
# decides which files of a bundled/conflicting PR are worth carrying, and this
# command executes that split repeatably. It takes the SOURCE-PR-HEAD version of
# each included file (so we carry the contributor's actual work, conflicts and
# all upstream churn notwithstanding), lands them on a fresh branch of the target
# repo with proper attribution, opens a PR, and closes the original as superseded.
#
# Network/GitHub mutations (git push, gh pr create/comment/close) are performed
# ONLY in real mode and are each individually guarded so --dry-run can never reach
# them. --dry-run renders everything (branch, file list, PR body, close comment)
# and emits a machine-readable artifact, then exits 0 without touching any remote.
#
# Mirrors conventions from review-pr.sh (local-git-fetch-into-worktree fallback,
# diff-fetch.json artifact style) and publish-review.sh (gh PR-creation +
# attribution patterns).
#
set -euo pipefail

# --------------------------------------------------------------------------- #
# Constants / environment
# --------------------------------------------------------------------------- #

SCRIPT_NAME="$(basename "${0}")"

# Allow tests / callers to override the tool binaries and the artifact dir.
GH_BIN="${MPR_GH_BIN:-gh}"
GIT_BIN="${MPR_GIT_BIN:-git}"
ARTIFACT_DIR="${MPR_ARTIFACT_DIR:-${PWD}}"
# Where to create the throwaway worktree/clone. Overridable for tests.
WORK_ROOT="${MPR_WORK_ROOT:-${TMPDIR:-/tmp}}"

# The close-without-merge signal (ga-hg59ct). This command closes the source PR
# after extracting from it, and until now left no machine-readable pointer to
# the PR that replaced it. Pure helpers; sourcing posts nothing. Routed through
# MPR_GH_BIN like everything else here.
# shellcheck source=../scripts/close-disposition-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd)/close-disposition-lib.sh"

# --------------------------------------------------------------------------- #
# Logging helpers
# --------------------------------------------------------------------------- #

log()  { printf '%s\n' "[$SCRIPT_NAME] $*" >&2; }
warn() { printf '%s\n' "[$SCRIPT_NAME] WARN: $*" >&2; }
die()  { printf '%s\n' "[$SCRIPT_NAME] ERROR: $*" >&2; exit 1; }

usage() {
  cat >&2 <<EOF
Usage: $SCRIPT_NAME --source-repo OWNER/REPO --source-pr N --include "p1,p2,..." \\
         --attribute LOGIN --superseded-by "#N,#M" --title "..." [options]

Required:
  --source-repo OWNER/REPO   Repo the source PR lives in.
  --source-pr N              Source PR number.
  --include "p1,p2,..."      Comma-separated repo-relative paths to CARRY,
                             taken from the SOURCE PR head version.
  --attribute LOGIN          Contributor GitHub login: gets a Co-Authored-By
                             trailer and a credit line in the PR body.
  --superseded-by "#N,#M"    Comma-separated references used in the source-close
                             comment (e.g. the already-merged rework + the new PR).
  --title "..."              Title for the new PR (and the commit subject).

Optional:
  --exclude "p1,p2,..."      Paths to drop even if matched by --include.
  --target-repo OWNER/REPO   Repo to open the new PR against. Default: source-repo.
  --path-map "s=d,s2=d2,..." Rewrite a source path to a different destination path
                             in the target repo (for cross-repo extraction).
  --body-file PATH           File whose contents become the PR body prefix.
                             A standard attribution/provenance footer is appended.
  --close-comment-file PATH  File whose contents become the source-close comment.
                             A {{NEW_PR}} placeholder is substituted with the new
                             PR reference once it is created. Falls back to a
                             generated comment when omitted.
  --branch NAME              Branch name on the target repo. Default is derived
                             deterministically from the source PR: mpr/extract-pr<N>.
  --dry-run                  Do everything EXCEPT git push and gh mutations.
                             Renders the plan + artifact and exits 0.
  -h, --help                 Show this help.

Environment overrides:
  MPR_GH_BIN / MPR_GIT_BIN       Override the gh/git binaries (used by tests).
  MPR_ARTIFACT_DIR               Where to write extract-supersede.json (default: PWD).
  MPR_WORK_ROOT                  Where to create the throwaway worktree (default: \$TMPDIR).
  MPR_COMMITTER_NAME /
  MPR_COMMITTER_EMAIL            Committer identity for the throwaway worktree. The
                                 CONTRIBUTOR is always credited via Co-Authored-By;
                                 this is just the committer of record (default: a
                                 neutral maintainer-pr-review bot identity).
EOF
}

# --------------------------------------------------------------------------- #
# Argument parsing
# --------------------------------------------------------------------------- #

SOURCE_REPO=""
SOURCE_PR=""
INCLUDE_RAW=""
EXCLUDE_RAW=""
TARGET_REPO=""
PATH_MAP_RAW=""
ATTRIBUTE=""
SUPERSEDED_BY=""
TITLE=""
BODY_FILE=""
CLOSE_FILE=""
BRANCH=""
DRY_RUN="false"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --source-repo)   SOURCE_REPO="${2:-}"; shift 2 ;;
    --source-pr)     SOURCE_PR="${2:-}"; shift 2 ;;
    --include)       INCLUDE_RAW="${2:-}"; shift 2 ;;
    --exclude)       EXCLUDE_RAW="${2:-}"; shift 2 ;;
    --target-repo)   TARGET_REPO="${2:-}"; shift 2 ;;
    --path-map)      PATH_MAP_RAW="${2:-}"; shift 2 ;;
    --attribute)     ATTRIBUTE="${2:-}"; shift 2 ;;
    --superseded-by) SUPERSEDED_BY="${2:-}"; shift 2 ;;
    --title)         TITLE="${2:-}"; shift 2 ;;
    --body-file)     BODY_FILE="${2:-}"; shift 2 ;;
    --close-comment-file) CLOSE_FILE="${2:-}"; shift 2 ;;
    --branch)        BRANCH="${2:-}"; shift 2 ;;
    --dry-run)       DRY_RUN="true"; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               usage; die "unknown argument: $1" ;;
  esac
done

# --------------------------------------------------------------------------- #
# Validation
# --------------------------------------------------------------------------- #

[ -n "$SOURCE_REPO" ]   || { usage; die "--source-repo is required"; }
[ -n "$SOURCE_PR" ]     || { usage; die "--source-pr is required"; }
[ -n "$INCLUDE_RAW" ]   || { usage; die "--include is required"; }
[ -n "$ATTRIBUTE" ]     || { usage; die "--attribute is required"; }
[ -n "$SUPERSEDED_BY" ] || { usage; die "--superseded-by is required"; }
[ -n "$TITLE" ]         || { usage; die "--title is required"; }

case "$SOURCE_PR" in
  ''|*[!0-9]*) die "--source-pr must be a positive integer, got: $SOURCE_PR" ;;
esac

case "$SOURCE_REPO" in
  */*) : ;;
  *)   die "--source-repo must be OWNER/REPO, got: $SOURCE_REPO" ;;
esac

# Default target-repo to source-repo.
TARGET_REPO="${TARGET_REPO:-$SOURCE_REPO}"
case "$TARGET_REPO" in
  */*) : ;;
  *)   die "--target-repo must be OWNER/REPO, got: $TARGET_REPO" ;;
esac

if [ -n "$BODY_FILE" ] && [ ! -f "$BODY_FILE" ]; then
  die "--body-file not found: $BODY_FILE"
fi

if [ -n "$CLOSE_FILE" ] && [ ! -f "$CLOSE_FILE" ]; then
  die "--close-comment-file not found: $CLOSE_FILE"
fi

# Deterministic default branch name derived solely from the source PR number.
# No timestamps / randomness so re-runs are idempotent and reviewable.
BRANCH="${BRANCH:-mpr/extract-pr${SOURCE_PR}}"

# --------------------------------------------------------------------------- #
# Parse comma-separated lists into newline-delimited streams.
# Trims surrounding whitespace; drops empty entries.
# --------------------------------------------------------------------------- #

split_csv() {
  # $1: comma-separated string. Emits one trimmed, non-empty item per line.
  printf '%s' "${1:-}" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' || true
}

INCLUDE_LIST="$(split_csv "$INCLUDE_RAW")"
EXCLUDE_LIST="$(split_csv "$EXCLUDE_RAW")"

[ -n "$INCLUDE_LIST" ] || die "--include resolved to an empty file list"

# Build the carried set = include minus exclude, preserving include order.
# Uses a simple line-membership check against the exclude list.
is_excluded() {
  # $1: candidate path. Returns 0 if it is in EXCLUDE_LIST.
  [ -n "$EXCLUDE_LIST" ] || return 1
  printf '%s\n' "$EXCLUDE_LIST" | grep -Fxq -- "$1"
}

CARRIED_LIST=""
while IFS= read -r path; do
  [ -n "$path" ] || continue
  if is_excluded "$path"; then
    continue
  fi
  CARRIED_LIST="${CARRIED_LIST}${path}
"
done <<EOF
$INCLUDE_LIST
EOF
# Strip the trailing newline.
CARRIED_LIST="$(printf '%s' "$CARRIED_LIST" | grep -v '^$' || true)"

[ -n "$CARRIED_LIST" ] || die "after applying --exclude, no files remain to carry"

# --------------------------------------------------------------------------- #
# Path-map lookup. Format: "src=dst,src2=dst2". Same-repo callers omit it.
# --------------------------------------------------------------------------- #

map_dest_path() {
  # $1: source path. Echoes the destination path (mapped or identity).
  local src="$1"
  if [ -z "$PATH_MAP_RAW" ]; then
    printf '%s' "$src"
    return 0
  fi
  local pair k v
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    k="${pair%%=*}"
    v="${pair#*=}"
    # Trim whitespace around key/value.
    k="$(printf '%s' "$k" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    v="$(printf '%s' "$v" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    if [ "$k" = "$src" ]; then
      printf '%s' "$v"
      return 0
    fi
  done <<EOF
$(printf '%s' "$PATH_MAP_RAW" | tr ',' '\n')
EOF
  # No mapping for this path: identity.
  printf '%s' "$src"
}

# --------------------------------------------------------------------------- #
# JSON helpers (no jq dependency — mirror review-pr.sh's hand-rolled emitters).
# --------------------------------------------------------------------------- #

json_escape() {
  # Escape a string for embedding in a JSON double-quoted value.
  # Handles backslash, double-quote, newline, carriage-return, tab.
  printf '%s' "$1" \
    | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
    | awk 'BEGIN{ORS=""} {if (NR>1) printf "\\n"; printf "%s", $0}' \
    | sed -e 's/\r/\\r/g' -e 's/\t/\\t/g'
}

json_array_from_lines() {
  # Convert a newline-delimited stream ($1) into a JSON array of strings.
  local items="$1" first=1 out="["
  if [ -n "$items" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      if [ "$first" -eq 1 ]; then first=0; else out="${out},"; fi
      out="${out}\"$(json_escape "$line")\""
    done <<EOF
$items
EOF
  fi
  out="${out}]"
  printf '%s' "$out"
}

# --------------------------------------------------------------------------- #
# Local-fetch-into-worktree (mirrors the fallback added to review-pr.sh in
# ab47806). We never assume a pre-existing local clone of the target repo: we
# create a fresh throwaway clone of target-repo main, then fetch the SOURCE PR
# head ref into it so `git show <head>:path` can read the contributor's files.
#
# In dry-run we still want a real checkout so we can READ the source files and
# show exactly what would be carried — but we never push from it.
# --------------------------------------------------------------------------- #

WORKDIR=""
cleanup() {
  if [ -n "$WORKDIR" ] && [ -d "$WORKDIR" ]; then
    rm -rf "$WORKDIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

setup_worktree() {
  WORKDIR="$(mktemp -d "${WORK_ROOT%/}/mpr-extract-XXXXXX")"
  log "worktree: $WORKDIR"

  local target_url source_url
  target_url="https://github.com/${TARGET_REPO}.git"
  source_url="https://github.com/${SOURCE_REPO}.git"

  # Fresh shallow-ish clone of the TARGET repo default branch.
  log "cloning target $TARGET_REPO (fresh, from origin)"
  "$GIT_BIN" clone --quiet "$target_url" "$WORKDIR/repo" \
    || die "failed to clone target repo $TARGET_REPO"

  # Determine the default branch we just checked out (origin/HEAD).
  TARGET_DEFAULT_BRANCH="$(
    "$GIT_BIN" -C "$WORKDIR/repo" symbolic-ref --quiet --short HEAD 2>/dev/null \
      || echo main
  )"
  log "target default branch: $TARGET_DEFAULT_BRANCH"

  # Fetch the SOURCE PR head. When source and target are the SAME repo, origin
  # already has it; otherwise add the source as a second remote and fetch the
  # PR head ref from there.
  if [ "$SOURCE_REPO" = "$TARGET_REPO" ]; then
    log "fetching source PR head refs/pull/${SOURCE_PR}/head from origin"
    "$GIT_BIN" -C "$WORKDIR/repo" fetch --quiet origin \
      "refs/pull/${SOURCE_PR}/head:refs/mpr/source-head" \
      || die "failed to fetch PR #$SOURCE_PR head from $SOURCE_REPO"
  else
    log "adding source remote $SOURCE_REPO and fetching PR head"
    "$GIT_BIN" -C "$WORKDIR/repo" remote add mpr-source "$source_url" \
      || die "failed to add source remote"
    "$GIT_BIN" -C "$WORKDIR/repo" fetch --quiet mpr-source \
      "refs/pull/${SOURCE_PR}/head:refs/mpr/source-head" \
      || die "failed to fetch PR #$SOURCE_PR head from $SOURCE_REPO"
  fi

  # Create the deterministic working branch off the target default branch.
  "$GIT_BIN" -C "$WORKDIR/repo" checkout --quiet -b "$BRANCH" \
    || die "failed to create branch $BRANCH"

  # Guarantee a committer identity on the throwaway worktree so `git commit`
  # never depends on ambient global git config (which is absent in CI / a fresh
  # machine / a sandbox — there it fails with "Author identity unknown"). This
  # repo-local identity is the maintainer-bot committer; the CONTRIBUTOR is
  # credited via the Co-Authored-By trailer, which is the authorship model the
  # pack uses elsewhere (see scripts/authorship-check.sh). Honor an override so
  # a caller can set a real maintainer identity; default to a neutral bot.
  "$GIT_BIN" -C "$WORKDIR/repo" config user.name  "${MPR_COMMITTER_NAME:-maintainer-pr-review}" \
    || die "failed to set worktree user.name"
  "$GIT_BIN" -C "$WORKDIR/repo" config user.email "${MPR_COMMITTER_EMAIL:-maintainer-pr-review@users.noreply.github.com}" \
    || die "failed to set worktree user.email"
}

# --------------------------------------------------------------------------- #
# Carry the files: take each included file from the source PR head and write it
# into the (path-mapped) destination inside the worktree, then stage it.
# --------------------------------------------------------------------------- #

DEST_CARRIED_LIST=""   # destination paths actually written (for the artifact)

carry_files() {
  local src dst dstdir
  while IFS= read -r src; do
    [ -n "$src" ] || continue
    dst="$(map_dest_path "$src")"

    # Verify the file exists in the source PR head before trying to carry it.
    if ! "$GIT_BIN" -C "$WORKDIR/repo" cat-file -e "refs/mpr/source-head:${src}" 2>/dev/null; then
      die "source PR #$SOURCE_PR head does not contain file: $src"
    fi

    dstdir="$(dirname "$dst")"
    mkdir -p "$WORKDIR/repo/$dstdir"

    # Materialize the SOURCE-PR-HEAD blob at the destination path.
    "$GIT_BIN" -C "$WORKDIR/repo" show "refs/mpr/source-head:${src}" \
      > "$WORKDIR/repo/$dst" \
      || die "failed to read $src from PR head"

    "$GIT_BIN" -C "$WORKDIR/repo" add -- "$dst" \
      || die "failed to stage $dst"

    log "carried: $src -> $dst"
    DEST_CARRIED_LIST="${DEST_CARRIED_LIST}${dst}
"
  done <<EOF
$CARRIED_LIST
EOF
  DEST_CARRIED_LIST="$(printf '%s' "$DEST_CARRIED_LIST" | grep -v '^$' || true)"
}

# --------------------------------------------------------------------------- #
# Render the commit message, PR body, and source-close comment.
# These are PUBLIC-facing: no internal identifiers, warm credit to contributor.
# --------------------------------------------------------------------------- #

# Co-Authored-By trailer. GitHub matches by the noreply email; we use the
# id+login form when the caller's login looks like a bare login. If the caller
# already passed an email-ish value, we keep it verbatim.
coauthor_trailer() {
  local who="$ATTRIBUTE"
  case "$who" in
    *@*) printf 'Co-Authored-By: %s <%s>' "${who%%@*}" "$who" ;;
    *)   printf 'Co-Authored-By: %s <%s@users.noreply.github.com>' "$who" "$who" ;;
  esac
}

render_commit_message() {
  # Commit subject = PR title; body credits the source PR + contributor and
  # carries the Co-Authored-By trailer (blank line before trailers).
  printf '%s\n' "$TITLE"
  printf '\n'
  printf 'Extracted from %s#%s (by @%s).\n' "$SOURCE_REPO" "$SOURCE_PR" "$ATTRIBUTE"
  printf '\n'
  printf '%s\n' "$(coauthor_trailer)"
}

render_pr_body() {
  # Optional caller-supplied prefix, then a standard provenance/credit footer.
  if [ -n "$BODY_FILE" ]; then
    cat "$BODY_FILE"
    printf '\n'
  fi
  printf -- '---\n'
  printf 'Extracted the clean subset of %s#%s, with thanks to @%s for the original work.\n' \
    "$SOURCE_REPO" "$SOURCE_PR" "$ATTRIBUTE"
  printf '\n'
  printf 'Files carried:\n'
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    printf -- '- `%s`\n' "$p"
  done <<EOF
$DEST_CARRIED_LIST
EOF
}

render_close_comment() {
  # Prefer a maintainer-supplied close comment (a quality artifact; it may
  # contain a {{NEW_PR}} placeholder that is substituted with the created PR
  # reference at close time). Fall back to a generated comment otherwise.
  if [ -n "$CLOSE_FILE" ]; then
    cat "$CLOSE_FILE"
    return 0
  fi
  printf 'Superseded by %s.\n' "$SUPERSEDED_BY"
  printf '\n'
  printf 'Thanks again @%s — the clean files from this PR have been carried forward and the rest is already in main. Closing this one as superseded.\n' \
    "$ATTRIBUTE"
}

# --------------------------------------------------------------------------- #
# Artifact emitter (mirrors diff-fetch.json style from review-pr.sh).
# --------------------------------------------------------------------------- #

emit_artifact() {
  local mode="$1"
  local out="${ARTIFACT_DIR%/}/extract-supersede.json"
  mkdir -p "$ARTIFACT_DIR" 2>/dev/null || true

  local files_carried files_excluded
  files_carried="$(json_array_from_lines "$DEST_CARRIED_LIST")"
  files_excluded="$(json_array_from_lines "$EXCLUDE_LIST")"

  # Build the whole document in one buffer and write it atomically (tmp + mv).
  # A brace-group redirect (`{ ...; } > "$out"`) re-runs in a way that, combined
  # with command substitutions inside it, has produced partially/duplicated
  # content here; assembling once and moving into place removes that hazard and
  # guarantees a single well-formed artifact even on re-invocation.
  local json
  json="$(
    printf '{\n'
    printf '  "source_repo": "%s",\n'   "$(json_escape "$SOURCE_REPO")"
    printf '  "source_pr": %s,\n'       "$SOURCE_PR"
    printf '  "target_repo": "%s",\n'   "$(json_escape "$TARGET_REPO")"
    printf '  "branch": "%s",\n'        "$(json_escape "$BRANCH")"
    printf '  "files_carried": %s,\n'   "$files_carried"
    printf '  "files_excluded": %s,\n'  "$files_excluded"
    printf '  "superseded_by": "%s",\n' "$(json_escape "$SUPERSEDED_BY")"
    printf '  "attribute": "%s",\n'     "$(json_escape "$ATTRIBUTE")"
    printf '  "mode": "%s"\n'           "$(json_escape "$mode")"
    printf '}\n'
  )"
  local tmp_art="${out}.tmp.$$"
  printf '%s\n' "$json" > "$tmp_art"
  mv -f "$tmp_art" "$out"

  log "artifact: $out"
  printf '%s' "$out"
}

# --------------------------------------------------------------------------- #
# Real-mode mutations. EVERY one of these is reachable only after an explicit
# DRY_RUN guard at the call site below. Keeping them in dedicated functions makes
# the guard auditable.
# --------------------------------------------------------------------------- #

do_push() {
  log "pushing branch $BRANCH to $TARGET_REPO"
  "$GIT_BIN" -C "$WORKDIR/repo" push --quiet origin "$BRANCH" \
    || die "failed to push branch $BRANCH"
}

NEW_PR_URL=""
NEW_PR_REF=""
do_create_pr() {
  local body_file="$1"
  log "creating PR on $TARGET_REPO from $BRANCH"
  NEW_PR_URL="$(
    "$GH_BIN" pr create \
      --repo "$TARGET_REPO" \
      --base "$TARGET_DEFAULT_BRANCH" \
      --head "$BRANCH" \
      --title "$TITLE" \
      --body-file "$body_file"
  )" || die "gh pr create failed"
  # Derive a #<number> reference from the trailing segment of the PR URL.
  local num="${NEW_PR_URL##*/}"
  case "$num" in
    ''|*[!0-9]*) NEW_PR_REF="$NEW_PR_URL" ;;   # unexpected: fall back to full URL
    *)           NEW_PR_REF="#${num}" ;;
  esac
  log "created PR: ${NEW_PR_URL} (${NEW_PR_REF})"
}

do_close_source() {
  local comment_file="$1"
  # Substitute the {{NEW_PR}} placeholder with the freshly-created PR reference.
  if [ -n "${NEW_PR_REF:-}" ] && grep -q '{{NEW_PR}}' "$comment_file"; then
    local subst="${comment_file}.subst"
    sed "s|{{NEW_PR}}|${NEW_PR_REF}|g" "$comment_file" > "$subst"
    comment_file="$subst"
  fi
  log "commenting + closing source PR $SOURCE_REPO#$SOURCE_PR"
  # Capture the head SHA BEFORE the close so the disposition status is keyed to
  # the revision that was actually extracted from.
  local source_head_sha
  source_head_sha="$(pr_head_sha "$SOURCE_REPO" "$SOURCE_PR")"
  "$GH_BIN" pr comment "$SOURCE_PR" \
    --repo "$SOURCE_REPO" \
    --body-file "$comment_file" \
    || die "gh pr comment failed"
  "$GH_BIN" pr close "$SOURCE_PR" \
    --repo "$SOURCE_REPO" \
    || die "gh pr close failed"

  # Durable successor pointer (ga-hg59ct). This site previously posted NO
  # structured signal at all, so a needs-deploy bead on the source PR had
  # nothing to follow. Prefer the PR we actually just created (NEW_PR_REF,
  # qualified with the target repo since --target-repo may differ from the
  # source) over the freeform --superseded-by, which is caller-supplied and may
  # name several refs. Best-effort by contract; never `die`s.
  local disposition_ref="${SUPERSEDED_BY}"
  if [ -n "${NEW_PR_REF:-}" ]; then
    case "$NEW_PR_REF" in
      \#*) disposition_ref="${TARGET_REPO}${NEW_PR_REF}" ;;
      *)   disposition_ref="$NEW_PR_REF" ;;
    esac
  fi
  post_close_disposition "$SOURCE_REPO" "$SOURCE_PR" "$source_head_sha" \
    superseded "$disposition_ref"
}

# --------------------------------------------------------------------------- #
# Main
# --------------------------------------------------------------------------- #

main() {
  log "source: $SOURCE_REPO#$SOURCE_PR  target: $TARGET_REPO  branch: $BRANCH  dry-run: $DRY_RUN"

  setup_worktree
  carry_files

  # Commit the carried files with the contributor trailer.
  local commit_msg_file pr_body_file close_comment_file
  commit_msg_file="$WORKDIR/commit-msg.txt"
  pr_body_file="$WORKDIR/pr-body.md"
  close_comment_file="$WORKDIR/close-comment.md"

  render_commit_message > "$commit_msg_file"
  render_pr_body        > "$pr_body_file"
  render_close_comment  > "$close_comment_file"

  "$GIT_BIN" -C "$WORKDIR/repo" commit --quiet -F "$commit_msg_file" \
    || die "git commit failed (nothing staged?)"

  local mode artifact
  if [ "$DRY_RUN" = "true" ]; then
    mode="dry-run"
  else
    mode="real"
  fi

  artifact="$(emit_artifact "$mode")"

  # ---- Human-readable plan (always printed) ---- #
  printf '\n===== extract-supersede plan (%s) =====\n' "$mode"
  printf 'Source PR     : %s#%s (by @%s)\n' "$SOURCE_REPO" "$SOURCE_PR" "$ATTRIBUTE"
  printf 'Target repo   : %s\n' "$TARGET_REPO"
  printf 'Planned branch: %s\n' "$BRANCH"
  printf '\n--- files carried (%s) ---\n' "$(printf '%s\n' "$DEST_CARRIED_LIST" | grep -c . || true)"
  printf '%s\n' "$DEST_CARRIED_LIST"
  if [ -n "$EXCLUDE_LIST" ]; then
    printf '\n--- files excluded ---\n'
    printf '%s\n' "$EXCLUDE_LIST"
  fi
  printf '\n--- rendered PR body ---\n'
  cat "$pr_body_file"
  printf '\n--- rendered source-close comment ---\n'
  cat "$close_comment_file"
  printf '\n--- artifact ---\n%s\n' "$artifact"
  printf '=========================================\n'

  if [ "$DRY_RUN" = "true" ]; then
    log "dry-run complete: no branch pushed, no PR created, source PR untouched."
    return 0
  fi

  # ---- Real mode only past this point. Each mutation is behind this guard. ---- #
  do_push
  do_create_pr "$pr_body_file"
  do_close_source "$close_comment_file"

  log "done: opened PR on $TARGET_REPO and closed $SOURCE_REPO#$SOURCE_PR as superseded."
}

main "$@"
