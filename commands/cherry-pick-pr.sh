#!/usr/bin/env bash
#
# cherry-pick-pr.sh — land a PR we cannot push to, by replaying the
# contributor's work onto a maintainer-owned branch (gm-ubcxn).
#
# THE CASE THIS EXISTS FOR
#
# GitHub does not grant maintainers write access to ORGANIZATION-owned forks,
# whatever `maintainerCanModify` reports. gm-9m53s taught mpr to detect that up
# front (scripts/push-denial-lib.sh) and stop burning a full ensemble pass on a
# guaranteed 403 — but it left those PRs with no way to land at all.
# gastownhall/gascity#3961 and #4695 sat reviewed, fix prepared, and
# structurally unmergeable.
#
# `git fetch refs/pull/N/head` is READ-ONLY and works on an org-owned fork. That
# single fact is the whole reason this route is possible.
#
# NOT AUTOMATIC, ON PURPOSE
#
# Taking custody of someone's work is a deliberate act, so this is a command a
# human or the mayor runs — never a verdict the review ensemble can select. The
# `cherry-pick` decision string stays an alias of fix-merge everywhere it
# appears in the taxonomy; changing that would let the ensemble auto-select this
# route. The push-denial hold texts OFFER this command; they do not take it.
#
# Per gm-hc2gv the normal order is: ASK THE CONTRIBUTOR FIRST (push a ready
# branch and invite them to retarget, or just ask), and fall back to this after
# roughly a week of silence. docs/cherry-pick-route.md documents three cheaper
# routes that need no new machinery and should be tried before this one.
#
# THE GUARD THAT MATTERS
#
# A SQUASH merge takes its author from the PR CREATOR, not from the commits
# (verified by live probe, 2026-07-27). Since the PR here is ours, a squash
# would re-attribute the contributor's entire change to a maintainer who wrote
# none of it — the precise outcome this route exists to prevent. And
# scripts/repo-policy.py returns "squash" for EVERY repo. So the merge method is
# PINNED to `merge` and checked twice: at preflight, and immediately before
# `gh pr merge`. See scripts/cherry-pick-lib.sh for the full derivation.
#
# Every network/GitHub mutation (git push, gh pr create/merge/comment/close)
# lives in a dedicated do_* function reachable only past an explicit DRY_RUN
# guard, so the guard is auditable by reading main(). --dry-run renders the
# whole plan (branch, commits, identities, PR body, close comment) plus a
# machine-readable artifact, and exits 0 having touched no remote.
#
# Mirrors commands/extract-supersede.sh's structure and conventions.
#
set -euo pipefail

SCRIPT_NAME="$(basename "${0}")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=../scripts/cherry-pick-lib.sh
. "$PACK_DIR/scripts/cherry-pick-lib.sh"
# NB: scripts/contributor-identity-lib.sh is deliberately NOT sourced. Its
# export_contributor_identity derives the identity from HEAD, which on this
# route is our branch off the base — not the contributor's commit. The
# explicit-identity helper in cherry-pick-lib.sh is used instead; see its
# comment for the bug that taught us the difference.
# shellcheck source=../scripts/maintainer-identity-lib.sh
. "$PACK_DIR/scripts/maintainer-identity-lib.sh"
# shellcheck source=../scripts/authorship-check.sh
. "$PACK_DIR/scripts/authorship-check.sh"

# --------------------------------------------------------------------------- #
# Constants / environment
# --------------------------------------------------------------------------- #

GH_BIN="${MPR_GH_BIN:-gh}"
GIT_BIN="${MPR_GIT_BIN:-git}"
ARTIFACT_DIR="${MPR_ARTIFACT_DIR:-${PWD}}"
WORK_ROOT="${MPR_WORK_ROOT:-${TMPDIR:-/tmp}}"
PYTHON_BIN="${MPR_PYTHON_BIN:-python3}"

# The merge method. Overridable ONLY so the guard can be exercised by a test;
# any value other than `merge` is refused by mpr_cherry_pick_method_is_safe.
# This is not a tunable — see the header.
MERGE_METHOD="${MPR_CHERRY_PICK_MERGE_METHOD:-$(mpr_cherry_pick_merge_method)}"

log()  { printf '%s\n' "[$SCRIPT_NAME] $*" >&2; }
warn() { printf '%s\n' "[$SCRIPT_NAME] WARN: $*" >&2; }
die()  { printf '%s\n' "[$SCRIPT_NAME] ERROR: $*" >&2; exit 1; }

usage() {
  cat >&2 <<EOF
Usage: $SCRIPT_NAME --repo OWNER/REPO --pr N [options]

Land a PR whose head fork we cannot push to, by replaying the contributor's
work onto a maintainer-owned branch in the UPSTREAM repo and merging that with
a MERGE COMMIT (never a squash — a squash would re-attribute their work to us).

Try the cheaper routes first — see docs/cherry-pick-route.md. Per gm-hc2gv, ask
the contributor before taking custody of their work.

Required:
  --repo OWNER/REPO     The UPSTREAM repo (not the fork). Their PR lives here.
  --pr N                Their PR number.

Optional:
  --fix-patch FILE      A maintainer fix, applied as a SECOND commit under OUR
                        identity (theirs stays a clean, contributor-authored
                        commit). Most cases need no fix — see Route 1.
  --fix-message MSG     Subject for that commit. Default:
                        "chore(review): maintainer follow-up for #N"
  --base BRANCH         Branch to land on. Default: the repo's default branch.
  --branch NAME         Maintainer branch name. Default: mpr/pr-<N>-cherry-pick
  --no-merge            Push the branch and open our PR, then STOP. Nothing is
                        merged and their PR is left open.
  --finalize            Complete a run whose PR has since merged: verify their
                        commit landed with authorship intact, then close their
                        PR with the explanation. Use after --no-merge or after
                        an auto-merge landed.
  --dry-run             Do everything EXCEPT push / gh mutations. Renders the
                        plan + artifact and exits 0.
  -h, --help            Show this help.

Live runs additionally require GC_MPR_CHERRY_PICK_ENABLED=1 (--dry-run does
not). Taking custody of a contributor's work should not be one typo away.

Environment overrides:
  MPR_GH_BIN / MPR_GIT_BIN     Override the gh/git binaries (used by tests).
  MPR_ARTIFACT_DIR             Where to write cherry-pick.json (default: PWD).
  MPR_WORK_ROOT                Where to create the throwaway clone.
  MPR_MAINTAINER_NAME /
  MPR_MAINTAINER_EMAIL         Identity for OUR fix commit. Defaults to git
                               config, then the authenticated gh user.
EOF
}

# --------------------------------------------------------------------------- #
# Argument parsing
# --------------------------------------------------------------------------- #

REPO=""
PR=""
FIX_PATCH=""
FIX_MESSAGE=""
BASE_BRANCH=""
BRANCH=""
DRY_RUN="false"
NO_MERGE="false"
FINALIZE="false"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo)        REPO="${2:-}"; shift 2 ;;
    --pr)          PR="${2:-}"; shift 2 ;;
    --fix-patch)   FIX_PATCH="${2:-}"; shift 2 ;;
    --fix-message) FIX_MESSAGE="${2:-}"; shift 2 ;;
    --base)        BASE_BRANCH="${2:-}"; shift 2 ;;
    --branch)      BRANCH="${2:-}"; shift 2 ;;
    --no-merge)    NO_MERGE="true"; shift ;;
    --finalize)    FINALIZE="true"; shift ;;
    --dry-run)     DRY_RUN="true"; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             usage; die "unknown argument: $1" ;;
  esac
done

[ -n "$REPO" ] || { usage; die "--repo is required"; }
[ -n "$PR" ]   || { usage; die "--pr is required"; }

case "$PR" in
  ''|*[!0-9]*) die "--pr must be a positive integer, got: $PR" ;;
esac
case "$REPO" in
  */*) : ;;
  *)   die "--repo must be OWNER/REPO, got: $REPO" ;;
esac
if [ -n "$FIX_PATCH" ] && [ ! -f "$FIX_PATCH" ]; then
  die "--fix-patch not found: $FIX_PATCH"
fi

BRANCH="${BRANCH:-$(mpr_cherry_pick_branch "$PR")}"
FIX_MESSAGE="${FIX_MESSAGE:-chore(review): maintainer follow-up for #${PR}}"

# --------------------------------------------------------------------------- #
# Entry gates
# --------------------------------------------------------------------------- #

# Deny-list. The rest of the pack checks this before ANY mutation on a repo
# (run-pr / review-pr / stack-*), and this command mutates more than most —
# it opens a PR and merges it. Same gate, same precedence: deny wins over
# every other flag, and there is no override.
check_repo_not_denied() {
  local policy denied
  policy="$("$PYTHON_BIN" "$PACK_DIR/scripts/repo-policy.py" "$REPO" 2>/dev/null || true)"
  [ -n "$policy" ] || { warn "could not read repo policy for $REPO; proceeding"; return 0; }
  denied="$(printf '%s' "$policy" | jq -r '.is_denied_repo // false' 2>/dev/null || echo false)"
  if [ "$denied" = "true" ]; then
    die "$REPO is on the mpr deny-list (scripts/repo-policy.py DENY_REPOS). This command will not touch it."
  fi
}

# G1, first of two. Checked before any work so a misconfigured method costs
# nothing, and again immediately before the merge so nothing can change it in
# between.
assert_merge_method_safe() {
  if ! mpr_cherry_pick_method_is_safe "$MERGE_METHOD"; then
    die "$(mpr_cherry_pick_method_refusal "$MERGE_METHOD")"
  fi
}

assert_live_run_enabled() {
  [ "$DRY_RUN" = "true" ] && return 0
  if [ "${GC_MPR_CHERRY_PICK_ENABLED:-0}" != "1" ]; then
    die "live runs require GC_MPR_CHERRY_PICK_ENABLED=1 (use --dry-run to preview). This route takes custody of a contributor's work; it should not be one typo away."
  fi
}

# --------------------------------------------------------------------------- #
# PR metadata
# --------------------------------------------------------------------------- #

PR_TITLE=""
PR_AUTHOR=""
PR_STATE=""
PR_BASE=""

fetch_pr_metadata() {
  local view
  view="$("$GH_BIN" pr view -R "$REPO" "$PR" \
            --json number,title,state,baseRefName,author 2>/dev/null || true)"
  [ -n "$view" ] || die "could not read $REPO#$PR (gh pr view failed)"

  PR_TITLE="$(printf '%s' "$view"  | jq -r '.title // empty')"
  PR_AUTHOR="$(printf '%s' "$view" | jq -r '.author.login // empty')"
  PR_STATE="$(printf '%s' "$view"  | jq -r '.state // empty')"
  PR_BASE="$(printf '%s' "$view"   | jq -r '.baseRefName // empty')"

  [ -n "$PR_AUTHOR" ] || die "could not determine the author of $REPO#$PR — refusing to proceed without knowing who to credit"

  BASE_BRANCH="${BASE_BRANCH:-$PR_BASE}"
  log "PR $REPO#$PR by @$PR_AUTHOR ($PR_STATE) -> base ${BASE_BRANCH:-<default>}"
}

# --------------------------------------------------------------------------- #
# Throwaway clone
# --------------------------------------------------------------------------- #

WORKDIR=""
cleanup() {
  if [ -n "$WORKDIR" ] && [ -d "$WORKDIR" ]; then
    rm -rf "$WORKDIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

REPO_DIR=""

setup_clone() {
  WORKDIR="$(mktemp -d "${WORK_ROOT%/}/mpr-cherry-pick-XXXXXX")"
  REPO_DIR="$WORKDIR/repo"
  log "work root: $WORKDIR"

  log "cloning $REPO"
  "$GIT_BIN" clone --quiet "https://github.com/${REPO}.git" "$REPO_DIR" \
    || die "failed to clone $REPO"

  if [ -z "$BASE_BRANCH" ]; then
    BASE_BRANCH="$("$GIT_BIN" -C "$REPO_DIR" symbolic-ref --quiet --short HEAD 2>/dev/null || echo main)"
  fi
  log "base branch: $BASE_BRANCH"

  # READ-ONLY fetch of their PR head. This is the operation that works on an
  # org-owned fork when a push does not, and therefore the reason the whole
  # route exists.
  log "fetching refs/pull/${PR}/head (read-only)"
  "$GIT_BIN" -C "$REPO_DIR" fetch --quiet origin \
    "refs/pull/${PR}/head:refs/mpr/pr-head" \
    || die "failed to fetch refs/pull/${PR}/head from $REPO"

  "$GIT_BIN" -C "$REPO_DIR" checkout --quiet -B "$BRANCH" "origin/${BASE_BRANCH}" \
    || die "failed to create branch $BRANCH off origin/$BASE_BRANCH"

  # A committer identity must exist for `git commit` even though every commit
  # below overrides it via GIT_AUTHOR_*/GIT_COMMITTER_*: git still validates
  # config at startup in some versions, and a fresh clone on a CI box has no
  # global config ("Author identity unknown").
  "$GIT_BIN" -C "$REPO_DIR" config user.name  "maintainer-pr-review" || true
  "$GIT_BIN" -C "$REPO_DIR" config user.email "maintainer-pr-review@users.noreply.github.com" || true
  "$GIT_BIN" -C "$REPO_DIR" config commit.gpgsign false || true
}

# --------------------------------------------------------------------------- #
# Their commit: all of their work, squashed to one, under THEIR identity.
# --------------------------------------------------------------------------- #

CONTRIB_NAME=""
CONTRIB_EMAIL=""
CONTRIB_SHA=""

read_contributor_identity() {
  CONTRIB_NAME="$("$GIT_BIN" -C "$REPO_DIR" log -1 --format='%an' refs/mpr/pr-head 2>/dev/null || true)"
  CONTRIB_EMAIL="$("$GIT_BIN" -C "$REPO_DIR" log -1 --format='%ae' refs/mpr/pr-head 2>/dev/null || true)"
  [ -n "$CONTRIB_EMAIL" ] || die "could not read the contributor's identity from refs/pull/${PR}/head"
  log "contributor identity: $CONTRIB_NAME <$CONTRIB_EMAIL>"
}

squash_contributor_work() {
  local subject
  subject="$(mpr_cherry_pick_commit_subject "$PR_TITLE" "$PR")"

  # --squash stages their whole diff without recording a merge, so we can commit
  # it as ONE commit under their identity. A conflict here means their branch
  # genuinely does not apply to the current base: that is not something to
  # resolve on their behalf inside a custody-taking route, so we stop and say so.
  if ! "$GIT_BIN" -C "$REPO_DIR" merge --squash --no-commit refs/mpr/pr-head >/dev/null 2>&1; then
    "$GIT_BIN" -C "$REPO_DIR" merge --abort >/dev/null 2>&1 || true
    "$GIT_BIN" -C "$REPO_DIR" reset --hard --quiet >/dev/null 2>&1 || true
    die "their branch conflicts with ${BASE_BRANCH}. Resolve it WITH the contributor (ask them to rebase — see Route 3 in docs/cherry-pick-route.md) rather than resolving someone else's conflict on their behalf inside a route that takes custody of the result."
  fi

  if "$GIT_BIN" -C "$REPO_DIR" diff --cached --quiet; then
    die "nothing to land: their work is already present on ${BASE_BRANCH}. If it landed by another route, close $REPO#$PR by hand with a thank-you rather than opening an empty PR."
  fi

  # Their identity, and ONLY theirs, for this commit — taken from their branch
  # tip, NOT from HEAD (HEAD here is our branch off the base, so the pack's
  # usual export_contributor_identity would pin their commit to whoever last
  # touched the base branch; see the helper's comment).
  #
  # The subshell scoping is load-bearing: this and export_maintainer_identity
  # both export into the current shell, so whichever ran last would otherwise
  # win silently (see scripts/maintainer-identity-lib.sh CONTRACT).
  (
    cd "$REPO_DIR" || exit 1
    mpr_cherry_pick_export_contributor_identity "$CONTRIB_NAME" "$CONTRIB_EMAIL"
    "$GIT_BIN" -C "$REPO_DIR" commit --quiet -m "$subject" \
      -m "Contributed by @${PR_AUTHOR} in ${REPO}#${PR}." \
      || exit 1
  ) || die "failed to commit the contributor's work"

  CONTRIB_SHA="$("$GIT_BIN" -C "$REPO_DIR" rev-parse HEAD)"
  log "contributor commit: ${CONTRIB_SHA:0:12} — $subject"
}

# G2 — pre-publish authorship. Read back what git actually recorded, rather than
# trusting that the export took effect.
assert_contributor_commit_attribution() {
  local an ae cn ce verdict
  an="$("$GIT_BIN" -C "$REPO_DIR" log -1 --format='%an' "$CONTRIB_SHA")"
  ae="$("$GIT_BIN" -C "$REPO_DIR" log -1 --format='%ae' "$CONTRIB_SHA")"
  cn="$("$GIT_BIN" -C "$REPO_DIR" log -1 --format='%cn' "$CONTRIB_SHA")"
  ce="$("$GIT_BIN" -C "$REPO_DIR" log -1 --format='%ce' "$CONTRIB_SHA")"

  verdict="$(mpr_cherry_pick_identity_verdict "$CONTRIB_NAME" "$CONTRIB_EMAIL" "$an" "$ae" "$cn" "$ce")"
  if [ "$verdict" != "ok" ]; then
    die "$(mpr_cherry_pick_identity_refusal "$verdict" "$CONTRIB_NAME" "$CONTRIB_EMAIL" "$an" "$ae" "$cn" "$ce")"
  fi
  log "G2 ok: contributor commit is authored AND committed by $an <$ae>"
}

# --------------------------------------------------------------------------- #
# Our commit (optional): the maintainer fix, under OUR identity.
# --------------------------------------------------------------------------- #

FIX_SHA=""

apply_maintainer_fix() {
  [ -n "$FIX_PATCH" ] || return 0

  "$GIT_BIN" -C "$REPO_DIR" apply --index "$FIX_PATCH" \
    || die "failed to apply --fix-patch $FIX_PATCH onto the cherry-pick branch"

  if "$GIT_BIN" -C "$REPO_DIR" diff --cached --quiet; then
    warn "--fix-patch applied cleanly but changed nothing; skipping the fix commit"
    return 0
  fi

  (
    cd "$REPO_DIR" || exit 1
    export_maintainer_identity
    "$GIT_BIN" -C "$REPO_DIR" commit --quiet -m "$FIX_MESSAGE" \
      -m "Maintainer follow-up on top of @${PR_AUTHOR}'s work in ${REPO}#${PR}. Separate commit so blame credits each line to whoever wrote it." \
      || exit 1
  ) || die "failed to commit the maintainer fix"

  FIX_SHA="$("$GIT_BIN" -C "$REPO_DIR" rev-parse HEAD)"
  log "maintainer commit: ${FIX_SHA:0:12} — $FIX_MESSAGE"

  # The contributor's commit must remain untouched by ours.
  local an ae
  an="$("$GIT_BIN" -C "$REPO_DIR" log -1 --format='%an' "$CONTRIB_SHA")"
  ae="$("$GIT_BIN" -C "$REPO_DIR" log -1 --format='%ae' "$CONTRIB_SHA")"
  [ "$ae" = "$CONTRIB_EMAIL" ] \
    || die "applying the maintainer fix altered the contributor commit's author ($an <$ae>) — refusing to publish"
}

# --------------------------------------------------------------------------- #
# Rendering
# --------------------------------------------------------------------------- #

render_pr_body() {
  local fix_note=""
  [ -n "$FIX_SHA" ] && fix_note="A maintainer fix was needed on top of their change: ${FIX_MESSAGE}."
  mpr_cherry_pick_pr_body "$PR_AUTHOR" "$REPO" "$PR" "$PR_TITLE" "$fix_note"
}

render_close_comment() {
  mpr_cherry_pick_close_comment "$PR_AUTHOR" "${OUR_PR_REF:-}" "${CONTRIB_SHA:-}"
}

emit_artifact() {
  local mode="$1"
  local out="${ARTIFACT_DIR%/}/cherry-pick.json"
  mkdir -p "$ARTIFACT_DIR" 2>/dev/null || true

  local json tmp
  json="$(jq -n \
    --arg repo "$REPO" \
    --argjson pr "$PR" \
    --arg branch "$BRANCH" \
    --arg base "$BASE_BRANCH" \
    --arg title "$PR_TITLE" \
    --arg contributor "$PR_AUTHOR" \
    --arg contributor_name "$CONTRIB_NAME" \
    --arg contributor_email "$CONTRIB_EMAIL" \
    --arg contributor_sha "$CONTRIB_SHA" \
    --arg fix_sha "$FIX_SHA" \
    --arg fix_message "${FIX_SHA:+$FIX_MESSAGE}" \
    --arg merge_method "$MERGE_METHOD" \
    --arg our_pr "${OUR_PR_URL:-}" \
    --arg mode "$mode" \
    --arg created_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{
       repo: $repo,
       source_pr: $pr,
       branch: $branch,
       base: $base,
       source_title: $title,
       contributor: $contributor,
       contributor_name: $contributor_name,
       contributor_email: $contributor_email,
       contributor_sha: $contributor_sha,
       maintainer_fix_sha: $fix_sha,
       maintainer_fix_message: $fix_message,
       merge_method: $merge_method,
       maintainer_pr: $our_pr,
       mode: $mode,
       created_at: $created_at
     }')" || die "failed to render the artifact"

  tmp="${out}.tmp.$$"
  printf '%s\n' "$json" > "$tmp"
  mv -f "$tmp" "$out"
  log "artifact: $out"
  printf '%s' "$out"
}

# --------------------------------------------------------------------------- #
# Real-mode mutations. Each is reachable only past an explicit DRY_RUN guard in
# main(); keeping them in dedicated functions is what makes that auditable.
# --------------------------------------------------------------------------- #

OUR_PR_URL=""
OUR_PR_REF=""
OUR_PR_NUM=""

do_push() {
  log "pushing $BRANCH to $REPO"
  "$GIT_BIN" -C "$REPO_DIR" push --quiet origin "$BRANCH" \
    || die "failed to push $BRANCH to $REPO (we are supposed to have write access to the UPSTREAM repo — check permissions.push)"
}

do_create_pr() {
  local body_file="$1"
  log "opening our PR on $REPO from $BRANCH"
  OUR_PR_URL="$(
    "$GH_BIN" pr create \
      --repo "$REPO" \
      --base "$BASE_BRANCH" \
      --head "$BRANCH" \
      --title "$(mpr_cherry_pick_commit_subject "$PR_TITLE" "$PR")" \
      --body-file "$body_file"
  )" || die "gh pr create failed"
  OUR_PR_NUM="${OUR_PR_URL##*/}"
  case "$OUR_PR_NUM" in
    ''|*[!0-9]*) OUR_PR_REF="$OUR_PR_URL"; OUR_PR_NUM="" ;;
    *)           OUR_PR_REF="#${OUR_PR_NUM}" ;;
  esac
  log "opened $OUR_PR_URL"
}

# Returns 0 when the PR is merged now, 1 when auto-merge was armed instead.
do_merge() {
  # G1, second checkpoint. Deliberately re-read rather than trusting the
  # preflight: this is the last instruction before the irreversible one.
  assert_merge_method_safe

  local err="${WORKDIR}/gh-merge.stderr"
  log "merging $OUR_PR_REF with --$MERGE_METHOD (never a squash)"
  if "$GH_BIN" pr merge "${OUR_PR_NUM:-$OUR_PR_URL}" -R "$REPO" "--$MERGE_METHOD" 2>"$err"; then
    log "merged"
    return 0
  fi

  warn "immediate merge did not succeed:"
  sed 's/^/    /' "$err" >&2 2>/dev/null || true

  # Almost always "required checks are still pending". Native auto-merge lands
  # it on green with the SAME method, which keeps the authorship guarantee.
  # Their PR stays OPEN until ours actually lands — closing it on the strength
  # of a merge that has not happened is how a contributor ends up with a closed
  # PR and nothing merged.
  log "arming native auto-merge (--$MERGE_METHOD) instead"
  if "$GH_BIN" pr merge "${OUR_PR_NUM:-$OUR_PR_URL}" -R "$REPO" --auto "--$MERGE_METHOD" 2>>"$err"; then
    return 1
  fi
  die "could not merge $OUR_PR_REF and could not arm auto-merge. Their PR has been left open and untouched; our branch $BRANCH is pushed. See ${err}."
}

do_close_source() {
  local comment_file="$1"
  log "commenting + closing $REPO#$PR"
  "$GH_BIN" pr comment "$PR" --repo "$REPO" --body-file "$comment_file" \
    || die "gh pr comment failed — NOT closing their PR without the explanation attached"
  "$GH_BIN" pr close "$PR" --repo "$REPO" \
    || die "gh pr close failed"
}

# --------------------------------------------------------------------------- #
# G3 — post-merge. Their commit really is on the base branch, with the author
# field intact.
#
# The verdict logic lives in scripts/authorship-check.sh alongside its
# squash-only sibling, because that file is where "did the landed commit keep
# the right author?" is answered for the whole pack — and because its
# `skipped_method` verdict for non-squash merges is exactly the blind spot this
# route would otherwise fall into. Returns 0 only on preserved_cherry_pick:
# anything else must leave their PR open.
# --------------------------------------------------------------------------- #

verify_landed_authorship() {
  local our_pr="$1"
  local out="${WORKDIR:-${TMPDIR:-/tmp}}/cherry-pick-authorship.json"
  local verdict
  verdict="$(check_cherry_pick_landed_authorship \
               "$REPO" "$our_pr" "$CONTRIB_EMAIL" "$BASE_BRANCH" "$out" | tail -1)"

  case "$verdict" in
    preserved_cherry_pick)
      log "G3 ok: $(jq -r '.note // empty' "$out" 2>/dev/null || true)"
      return 0
      ;;
    *)
      warn "G3 verdict '$verdict': $(jq -r '.note // empty' "$out" 2>/dev/null || true)"
      warn "their PR is being left OPEN. Verdict artifact: $out"
      return 1
      ;;
  esac
}

# --------------------------------------------------------------------------- #
# --finalize: complete a run whose PR merged after we returned.
# --------------------------------------------------------------------------- #

run_finalize() {
  fetch_pr_metadata

  local ours
  ours="$("$GH_BIN" pr list -R "$REPO" --head "$BRANCH" --state all \
            --json number,state,url --limit 5 2>/dev/null || true)"
  [ -n "$ours" ] || die "could not find a PR for branch $BRANCH on $REPO"

  OUR_PR_NUM="$(printf '%s' "$ours" | jq -r 'first | .number // empty')"
  OUR_PR_URL="$(printf '%s' "$ours" | jq -r 'first | .url // empty')"
  local state
  state="$(printf '%s' "$ours" | jq -r 'first | .state // empty')"
  [ -n "$OUR_PR_NUM" ] || die "no PR found for branch $BRANCH on $REPO"
  OUR_PR_REF="#${OUR_PR_NUM}"

  if [ "$state" != "MERGED" ]; then
    die "$OUR_PR_REF is $state, not MERGED. Their PR stays open until ours lands — nothing to finalize yet."
  fi

  # The contributor identity is not available from a local clone here, so take
  # it from the merged PR's own first commit.
  local commits
  commits="$("$GH_BIN" api "repos/${REPO}/pulls/${OUR_PR_NUM}/commits" --paginate 2>/dev/null || true)"
  [ -n "$commits" ] || die "could not read the commits of $OUR_PR_REF"
  CONTRIB_NAME="$(printf '%s' "$commits" | jq -r 'first | .commit.author.name // empty')"
  CONTRIB_EMAIL="$(printf '%s' "$commits" | jq -r 'first | .commit.author.email // empty')"
  CONTRIB_SHA="$(printf '%s' "$commits" | jq -r 'first | .sha // empty')"

  if [ "$PR_STATE" != "OPEN" ]; then
    log "$REPO#$PR is already $PR_STATE — nothing to close. Done."
    return 0
  fi

  if ! verify_landed_authorship "$OUR_PR_NUM"; then
    die "post-merge authorship verification failed; $REPO#$PR left open. Investigate before closing it."
  fi

  local comment_file="${TMPDIR:-/tmp}/mpr-cherry-pick-close-$$.md"
  render_close_comment > "$comment_file"
  if [ "$DRY_RUN" = "true" ]; then
    printf '\n--- close comment that WOULD be posted on %s#%s ---\n' "$REPO" "$PR"
    cat "$comment_file"
    rm -f "$comment_file"
    log "dry-run: their PR was not closed."
    return 0
  fi
  do_close_source "$comment_file"
  rm -f "$comment_file"
  log "done: $REPO#$PR closed with the landed-commit explanation."
}

# --------------------------------------------------------------------------- #
# Main
# --------------------------------------------------------------------------- #

main() {
  check_repo_not_denied
  assert_merge_method_safe          # G1, checkpoint 1 of 2
  assert_live_run_enabled

  if [ "$FINALIZE" = "true" ]; then
    run_finalize
    return 0
  fi

  fetch_pr_metadata
  [ "$PR_STATE" = "OPEN" ] || die "$REPO#$PR is $PR_STATE, not OPEN. Use --finalize if our PR already merged and theirs still needs closing."

  setup_clone
  read_contributor_identity
  squash_contributor_work
  assert_contributor_commit_attribution   # G2
  apply_maintainer_fix

  local body_file mode artifact
  body_file="$WORKDIR/pr-body.md"
  render_pr_body > "$body_file"

  if [ "$DRY_RUN" = "true" ]; then mode="dry-run"; else mode="real"; fi
  artifact="$(emit_artifact "$mode")"

  printf '\n===== cherry-pick plan (%s) =====\n' "$mode"
  printf 'Their PR      : %s#%s — %s\n' "$REPO" "$PR" "$PR_TITLE"
  printf 'Contributor   : @%s <%s>\n' "$PR_AUTHOR" "$CONTRIB_EMAIL"
  printf 'Our branch    : %s (off %s)\n' "$BRANCH" "$BASE_BRANCH"
  printf 'Merge method  : %s  <- pinned; a squash would re-attribute their work to us\n' "$MERGE_METHOD"
  printf '\n--- commits on the branch ---\n'
  "$GIT_BIN" -C "$REPO_DIR" log --format='%h  %an <%ae>  |  %s' "origin/${BASE_BRANCH}..HEAD" || true
  printf '\n--- rendered PR body ---\n'
  cat "$body_file"
  printf '\n--- artifact ---\n%s\n' "$artifact"
  printf '=================================\n'

  if [ "$DRY_RUN" = "true" ]; then
    log "dry-run complete: nothing pushed, no PR opened, $REPO#$PR untouched."
    return 0
  fi

  # ---- Real mode only past this point. ---- #
  do_push
  do_create_pr "$body_file"
  emit_artifact "$mode" >/dev/null   # re-emit with our PR URL now known

  if [ "$NO_MERGE" = "true" ]; then
    log "--no-merge: opened $OUR_PR_URL and stopped. $REPO#$PR is untouched."
    log "when it merges, run: $SCRIPT_NAME --repo $REPO --pr $PR --finalize"
    return 0
  fi

  if do_merge; then
    if verify_landed_authorship "$OUR_PR_NUM"; then   # G3
      local comment_file="$WORKDIR/close-comment.md"
      render_close_comment > "$comment_file"
      do_close_source "$comment_file"
      log "done: @${PR_AUTHOR}'s work landed as ${CONTRIB_SHA:0:12} and $REPO#$PR is closed with the explanation."
    else
      warn "merged, but post-merge authorship verification did not pass. $REPO#$PR left OPEN deliberately — check the landed commit before closing it."
      return 1
    fi
  else
    log "auto-merge armed on $OUR_PR_URL; it will land on green."
    log "$REPO#$PR is deliberately still OPEN — it gets closed only once ours has actually landed."
    log "then run: $SCRIPT_NAME --repo $REPO --pr $PR --finalize"
  fi
}

main "$@"
