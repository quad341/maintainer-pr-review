#!/usr/bin/env bash
#
# test-deploy-gate-label-sweep.sh — gm-wtpeh1: clear blocked-on-deploy-gate
# off PRs that already resolved upstream by some path other than mpr's own
# publish-review.sh disposition.
#
# WHAT THIS GUARDS
#   1. A MERGED PR still carrying the label, in a repo with
#      deploy_gate_enforcement_enabled=True, gets the label removed.
#   2. A CLOSED (not merged) PR carrying the label also gets it removed.
#   3. A still-OPEN PR is never touched — that is deploy_gate_clearance()'s
#      live decision, not this sweep's.
#   4. A repo NOT flagged deploy_gate_enforcement_enabled in repo-policy.py is
#      never even queried, regardless of what labels its PRs carry — repo
#      discovery must come from that flag, not a hardcoded or broader list.
#   5. A `gh pr list` failure for one repo skips just that repo (fail-closed,
#      retried next run) without aborting the rest of the sweep.
#   6. A `gh pr edit` (remove-label) failure for one PR is reported on
#      stderr, not silently swallowed, and not counted as cleared.
#   7. MPR_DEPLOY_GATE_LABEL_SWEEP_DRY_RUN=1 makes no real gh writes at all.
#   8. Every repo's lookup failing in one run alerts mayor once, then goes
#      silent for the cooldown window (gm-cu1ig8: no mail on ordinary
#      outcomes).
#   9. An ordinary run — labels cleared, nothing failed — sends no mail.
#
# HERMETIC: stubs `gh` and `gc` on PATH, and points the script at a fixture
# repo-policy.py via MPR_REPO_POLICY_PATH instead of the pack's real one — no
# network calls, no real label writes, no real mail, no dependency on
# whatever gastownhall/gascity's policy happens to be today. See
# tests/test-obe-hold-sweep.sh's header for why a suite in this pack never
# invokes its target script against a real PATH.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/deploy-gate-label-sweep.py"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "missing '$3' in: $2"; fi; }
assert_not_contains() { if [[ "$2" != *"$3"* ]]; then record_pass "$1"; else record_fail "$1" "unexpectedly contains '$3'"; fi; }

TMP="$(mpr_test_tmpdir)"
mkdir -p "$TMP/bin" "$TMP/city" "$TMP/gh_fixtures"

export GH_FIXTURE_DIR="$TMP/gh_fixtures"
export FAIL_LIST_REPOS="$TMP/fail_list_repos.txt"
export EDIT_FAIL_KEYS="$TMP/edit_fail_keys.txt"
export EDIT_LOG="$TMP/edit.log"
export GC_MAIL_CAPTURE="$TMP/mail_capture.log"
export MPR_REPO_POLICY_PATH="$TMP/repo_policy_fixture.py"

# Fixture repo-policy.py: two repos with the deploy gate enforced (so this
# sweep's own discovery logic has more than one repo to isolate failures
# across), one without — real repo-policy.py has only one enforced repo
# today (gastownhall/gascity), which would make it impossible to test that a
# failure in one repo doesn't sink another.
cat > "$MPR_REPO_POLICY_PATH" <<'PYFIXTURE'
POLICIES = {
    "acme/enforced": {
        "deploy_gate_enforcement_enabled": True,
        "blocked_on_deploy_gate_label": "blocked-on-deploy-gate",
    },
    "acme/enforced2": {
        "deploy_gate_enforcement_enabled": True,
        "blocked_on_deploy_gate_label": "blocked-on-deploy-gate",
    },
    "acme/not-enforced": {
        "deploy_gate_enforcement_enabled": False,
        "blocked_on_deploy_gate_label": "blocked-on-deploy-gate",
    },
}


def policy_for(repo):
    return POLICIES.get(repo, {})
PYFIXTURE

# Stub gh: `pr list --repo R --label L --state all ...` serves a canned
# fixture keyed by repo (deniable per-repo, for the failure-path cases);
# `pr edit N --repo R --remove-label L` records repo#number (deniable
# per-key, for the edit-failure case).
cat > "$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
  shift 2
  repo=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo) repo="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  if [[ -f "$FAIL_LIST_REPOS" ]] && grep -qxF "$repo" "$FAIL_LIST_REPOS" 2>/dev/null; then
    echo "stub: gh pr list denied for $repo" >&2
    exit 1
  fi
  key="${repo//\//__}"
  cat "$GH_FIXTURE_DIR/list__$key.json" 2>/dev/null || echo "[]"
  exit 0
fi
if [[ "${1:-}" == "pr" && "${2:-}" == "edit" ]]; then
  number="$3"
  shift 3
  repo=""; label=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo) repo="$2"; shift 2 ;;
      --remove-label) label="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  if [[ -f "$EDIT_FAIL_KEYS" ]] && grep -qxF "${repo}#${number}" "$EDIT_FAIL_KEYS" 2>/dev/null; then
    echo "stub: gh pr edit denied for ${repo}#${number}" >&2
    exit 1
  fi
  printf '%s#%s\n' "$repo" "$number" >> "$EDIT_LOG"
  exit 0
fi
exit 0
STUB
chmod +x "$TMP/bin/gh"

# Stub gc: only mail send is ever called by this script (the blind-alert
# path) — capture subject+body like the rest of this suite's convention.
cat > "$TMP/bin/gc" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "mail" && "${2:-}" == "send" ]]; then
  shift 2
  subject=""; body=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -s) subject="$2"; shift 2 ;;
      -m) body="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  { echo "SUBJECT: $subject"; echo "$body"; } >> "$GC_MAIL_CAPTURE"
  exit 0
fi
exit 0
STUB
chmod +x "$TMP/bin/gc"

export PATH="$TMP/bin:$PATH"

pr_obj() { printf '{"number": %s, "state": "%s"}' "$1" "$2"; } # number state
gh_list() { # repo json-array-string
  local key="${1//\//__}"
  printf '%s' "$2" > "$GH_FIXTURE_DIR/list__$key.json"
}

reset_state() {
  rm -f "$FAIL_LIST_REPOS" "$EDIT_FAIL_KEYS"
  : > "$EDIT_LOG"; : > "$GC_MAIL_CAPTURE"
  rm -rf "$GH_FIXTURE_DIR"; mkdir -p "$GH_FIXTURE_DIR"
  rm -rf "$TMP/city"; mkdir -p "$TMP/city"
}

run() {
  MPR_DEPLOY_GATE_LABEL_SWEEP_DRY_RUN="${DRY:-0}" GC_CITY_ROOT="$TMP/city" \
    MPR_REPO_POLICY_PATH="$MPR_REPO_POLICY_PATH" \
    python3 "$SCRIPT" 2>&1
}

echo "enforced repo: MERGED PR carrying the label gets it removed:"
reset_state
gh_list acme/enforced "[$(pr_obj 100 MERGED)]"
out="$(run)"
assert_contains "label removed from merged PR" "$(cat "$EDIT_LOG")" "acme/enforced#100"
assert_contains "summary shows cleared=1"       "$out" "cleared=1"

echo "enforced repo: CLOSED (not merged) PR carrying the label also gets it removed:"
reset_state
gh_list acme/enforced "[$(pr_obj 101 CLOSED)]"
out="$(run)"
assert_contains "label removed from closed PR" "$(cat "$EDIT_LOG")" "acme/enforced#101"

echo "a still-OPEN PR is left alone:"
reset_state
gh_list acme/enforced "[$(pr_obj 102 OPEN)]"
out="$(run)"
assert_eq "no edit call"                        "$(cat "$EDIT_LOG")" ""
assert_contains "summary shows nothing cleared" "$out" "cleared=0"

echo "a repo without deploy-gate enforcement is never queried at all:"
reset_state
gh_list acme/not-enforced "[$(pr_obj 200 MERGED)]"
out="$(run)"
assert_eq "not-enforced repo's PR untouched" "$(cat "$EDIT_LOG")" ""
assert_contains "only the two enforced repos are in scope" "$out" "repos=2"

echo "gh pr list failure for one repo does not abort the rest of the sweep:"
reset_state
echo "acme/enforced" > "$FAIL_LIST_REPOS"
gh_list acme/enforced2 "[$(pr_obj 300 MERGED)]"
out="$(run)"
assert_contains "the other enforced repo still gets cleared" "$(cat "$EDIT_LOG")" "acme/enforced2#300"
assert_contains "one error counted"                          "$out" "errors=1"
assert_contains "and one still cleared"                      "$out" "cleared=1"

echo "gh pr edit (remove-label) failure is reported, not silently swallowed:"
reset_state
gh_list acme/enforced "[$(pr_obj 400 MERGED)]"
echo "acme/enforced#400" > "$EDIT_FAIL_KEYS"
out="$(run)"
assert_contains "edit failure surfaced on stderr" "$out" "remove-label failed for acme/enforced#400"
assert_contains "not counted as cleared"          "$out" "cleared=0"

echo "DRY RUN makes no real edit calls:"
reset_state
gh_list acme/enforced "[$(pr_obj 500 MERGED)]"
DRY=1 out="$(run)"
assert_eq "no real edit call"                "$(cat "$EDIT_LOG")" ""
assert_contains "still reports it as cleared" "$out" "cleared=1"
assert_contains "and says DRY on stderr"      "$out" "DRY: would remove"
DRY=0

echo "every repo's lookup failing alerts mayor once, then respects the cooldown:"
reset_state
printf 'acme/enforced\nacme/enforced2\n' > "$FAIL_LIST_REPOS"
run >/dev/null
assert_contains "first all-blind run alerts mayor" "$(cat "$GC_MAIL_CAPTURE")" "blind this run"
: > "$GC_MAIL_CAPTURE"
run >/dev/null
assert_eq "second all-blind run stays quiet (cooldown)" "$(cat "$GC_MAIL_CAPTURE")" ""

echo "an ordinary run — labels cleared, nothing failed — sends no mail:"
reset_state
gh_list acme/enforced "[$(pr_obj 600 MERGED)]"
run >/dev/null
assert_eq "no mayor mail on an ordinary clear" "$(cat "$GC_MAIL_CAPTURE")" ""

echo
echo "  $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
