#!/usr/bin/env bash
#
# test-stack-review.sh — orchestration tests for commands/stack-review.sh
# (gm-b2hf31 phase 2). We fake `gh` and stub the synthesis call via the
# GC_MPR_STACK_SYNTHESIS_MOCK env var so the test never touches the
# network or burns LLM tokens.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
CMD="$PACK_DIR/commands/stack-review.sh"
LIB="$PACK_DIR/scripts/stack-synthesis-lib.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_file_exists() {
    local name="$1" path="$2"
    if [[ -f "$path" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected file not found: $path"
    fi
}

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "got='$got' want='$want'"
    fi
}

assert_status() {
    local name="$1" want="$2"; shift 2
    local status=0
    "$@" >/dev/null 2>&1 || status=$?
    if [[ "$status" == "$want" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "exit=$status want=$want for: $*"
    fi
}

# ---------------- environment ----------------

TMP="$(mktemp -d -t mpr-stack-review-test.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

REPO="test-org/test-repo"
OWNER="${REPO%%/*}"
REPO_NAME="${REPO#*/}"

mkdir -p "$TMP/state" "$TMP/artifacts" "$TMP/bin"

# Stack: PR #100 (base=main, head=feat/a), PR #101 (base=feat/a, head=feat/b)
# Two-member linear stack.
cat > "$TMP/pr-list.json" <<'JSON'
[
  {"number": 100, "title": "feat: A foundations", "url": "https://github.com/test-org/test-repo/pull/100", "author": {"login": "alice"}, "baseRefName": "main", "headRefName": "feat/a", "headRefOid": "oid-a-100", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 101, "title": "feat: B uses A", "url": "https://github.com/test-org/test-repo/pull/101", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b-101", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

cat > "$TMP/repo-info.json" <<'JSON'
{"default_branch": "main", "private": false, "archived": false}
JSON

cat > "$TMP/full-diff.patch" <<'DIFF'
diff --git a/a.py b/a.py
new file mode 100644
--- /dev/null
+++ b/a.py
@@ -0,0 +1,1 @@
+def a(): return 1
diff --git a/b.py b/b.py
new file mode 100644
--- /dev/null
+++ b/b.py
@@ -0,0 +1,1 @@
+from a import a; def b(): return a() + 1
DIFF

cat > "$TMP/synth-output.md" <<'MD'
## Category
auto-merge

## Confidence
high

## Per-PR Verdicts

- #100 — auto-merge — bottom of stack, clean
- #101 — auto-merge — depends on #100; lands after

## Dependencies
none

## Disagreement Notes
none

## Top Findings
- info (#100) Foundations module is small and well-tested
- info (#101) Wire-up cleanly imports the new module

## Test Coverage
Stack ships with smoke coverage on both modules.

## Fix Plan
none

## Contributor Draft
@alice — landing the whole stack: thanks for the layered structure!
MD

# ---------------- fake `gh` ----------------
#
# Routes the small set of subcommands stack-review.sh uses. Anything else
# is a hard fail so we notice when stack-review.sh starts depending on a
# new gh call.

cat > "$TMP/bin/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail

case "\${1:-}" in
    pr)
        case "\${2:-}" in
            list)
                cat "$TMP/pr-list.json"
                ;;
            view)
                # Don't currently need this for the happy path beyond
                # detect_stacks, but be permissive.
                echo "{}"
                ;;
            diff)
                cat "$TMP/full-diff.patch"
                ;;
            *)
                echo "fake gh: unsupported pr subcommand \$2" >&2
                exit 2
                ;;
        esac
        ;;
    api)
        # Either repos/<repo> for repo-info or compare/<base>...<head> for diff.
        target=""
        for arg in "\$@"; do
            case "\$arg" in
                repos/*) target="\$arg" ;;
            esac
        done
        case "\$target" in
            repos/$REPO)
                cat "$TMP/repo-info.json"
                ;;
            repos/$REPO/compare/*)
                cat "$TMP/full-diff.patch"
                ;;
            *)
                echo "fake gh: unsupported api target '\$target'" >&2
                exit 2
                ;;
        esac
        ;;
    *)
        echo "fake gh: unsupported subcommand \$1" >&2
        exit 2
        ;;
esac
EOF
chmod +x "$TMP/bin/gh"

# ---------------- prepared intake artifacts ----------------
#
# For each PR, plant a run dir whose metadata.json's headRefOid matches the
# fake gh's headRefOid for that PR. stack-review.sh's intake-reuse logic
# must see "fresh" and skip rerun.

prepare_run_dir() {
    local pr="$1" head_oid="$2" ci_status="${3:-passing}" test_evidence="${4:-passed}"
    local rd="$TMP/artifacts/${OWNER}-${REPO_NAME}/pr-${pr}/runs/20260521T000000Z"
    mkdir -p "$rd/intake"
    cat > "$rd/metadata.json" <<JSON
{"headRefOid": "$head_oid", "number": $pr}
JSON
    # MUST match the filenames review-pr.sh actually writes
    # (QWEN_OUT/CLAUDE_OUT/CODEX_OUT = <reviewer>-review.md). Planting the
    # wrong names here would mask an intake-harvest filename mismatch in
    # stack-review.sh — the exact bug this suite must guard against.
    echo "# qwen intake for PR #$pr (mocked)" > "$rd/intake/qwen-review.md"
    echo "# claude intake for PR #$pr (mocked)" > "$rd/intake/claude-review.md"
    echo "# codex intake for PR #$pr (mocked)" > "$rd/intake/codex-review.md"
    # Plant a stub review-decision.json with category="intake-only", same shape
    # review-pr.sh's intake-only short-circuit writes when invoked under
    # GC_MPR_INTAKE_ONLY=1 (pr_state included, ga-0i14tr). Phase 2b's per-member
    # sub-verdict patch in stack-review.sh should overwrite the category with
    # the stack-derived sub-verdict and stamp cache provenance.
    cat > "$rd/review-decision.json" <<JSON
{"category": "intake-only", "intake_only": true, "repo": "$REPO", "pr_number": $pr,
 "pr_state": {"mergeable": "MERGEABLE", "is_draft": false, "ci_status": "$ci_status", "test_evidence": "$test_evidence"}}
JSON
    # gm-moc1cj: stack-review.sh's per-member patch loop now reads these two
    # precheck artifacts via `jq --slurpfile` (fatal on a missing file, unlike
    # a plain `-r '.field // default'` read) — plant the clean-default shape
    # review-pr.sh's own prechecks always write, same as the fixture-JSON
    # test-codeql-veto.sh/test-docs-render-gate.sh already use for
    # mpr_codeql_veto/mpr_docs_render_veto's happy path.
    echo '{"status": "ok", "open_alert_count": 0, "in_scope_alert_count": 0, "changed_files_status": "ok", "net_new_alert_count": 0, "base_status": "ok", "base_ref": "main", "newest_alert_update": ""}' \
        > "$rd/codeql-alerts.json"
    echo '{"status": "pass", "failed_checks": []}' > "$rd/docs-render.json"
    # gm-voos0 Bug A: the patch loop also flips this file's .phase to
    # "completed" via a plain `jq FILTER FILE` (also fatal if absent) —
    # plant the shape review-pr.sh's write_runner_status "intake-only"
    # actually leaves on disk (qwen/claude/codex already "completed" by
    # that point; see finalize_reviewer + write_runner_status call order).
    echo '{"phase": "intake-only", "qwen": "completed", "claude": "completed", "codex": "completed"}' \
        > "$rd/runner-status.json"
}
prepare_run_dir 100 "oid-a-100" passing passed
prepare_run_dir 101 "oid-b-101" failing not-run-absent

# gm-moc1cj regression guard: give PR #101 alone a veto-triggering precheck
# result (both members synthesize to category=auto-merge below, so both
# gates are in scope under their live-default scopes: net-new for CodeQL,
# auto-merge-only for docs-render). #100 keeps the clean default from
# prepare_run_dir above. A same-value-everywhere assertion would not catch a
# regression to the pre-fix behavior (veto_applied unconditionally "false"
# for every stack member, real precheck data or not) — only this asymmetric
# per-member contrast does.
rd_101_pre="$TMP/artifacts/${OWNER}-${REPO_NAME}/pr-101/runs/20260521T000000Z"
cat > "$rd_101_pre/codeql-alerts.json" <<'JSON'
{"status": "ok", "open_alert_count": 1, "in_scope_alert_count": 1, "changed_files_status": "ok", "net_new_alert_count": 1, "base_status": "ok", "base_ref": "feat/a", "newest_alert_update": "2026-09-01T00:00:00Z"}
JSON
cat > "$rd_101_pre/docs-render.json" <<'JSON'
{"status": "fail", "failed_checks": ["broken-link:/docs/b"]}
JSON

# ---------------- run stack-review.sh ----------------

export PATH="$TMP/bin:$PATH"
export ARTIFACT_ROOT="$TMP/artifacts"
export STATE_ROOT="$TMP/state"
export GC_MPR_ALLOW_UNMAINTAINED=1
export GC_MPR_STACK_SYNTHESIS_MOCK="$TMP/synth-output.md"

cache_path="$(bash "$CMD" --pr 100 --repo "$REPO" 2>"$TMP/stderr.log")"
status=$?

if [[ "$status" -ne 0 ]]; then
    cat "$TMP/stderr.log" >&2
    record_fail "happy_path.run_succeeds" "stack-review.sh exit=$status"
else
    record_pass "happy_path.run_succeeds"
fi

# Cache file should exist and contain stack_category=auto-merge.
assert_file_exists "happy_path.cache_file_written" "$cache_path"
if [[ -f "$cache_path" ]]; then
    assert_eq "happy_path.stack_category" \
        "$(jq -r '.stack_category' "$cache_path")" "auto-merge"
    assert_eq "happy_path.per_pr.100" \
        "$(jq -r '.per_pr["100"].category' "$cache_path")" "auto-merge"
    assert_eq "happy_path.per_pr.101" \
        "$(jq -r '.per_pr["101"].category' "$cache_path")" "auto-merge"
    assert_eq "happy_path.meta.repo" \
        "$(jq -r '._meta.repo' "$cache_path")" "$REPO"
    assert_eq "happy_path.meta.stack_id" \
        "$(jq -r '._meta.stack_id' "$cache_path")" "100"
    # Members list captured in meta should be size 2.
    assert_eq "happy_path.meta.members_count" \
        "$(jq -r '._meta.members | length' "$cache_path")" "2"
fi

# Sidecar artifacts in the cache dir
art_dir="$(dirname "$cache_path")"
assert_file_exists "happy_path.synthesis_input_dumped"  "$art_dir/stack-synthesis-input.md"
assert_file_exists "happy_path.synthesis_output_dumped" "$art_dir/stack-synthesis-output.md"

# Regression guard (gm-b2hf31): the harvested per-PR intakes MUST reach the
# synthesis input. If stack-review.sh reads the wrong intake filenames, the
# build step emits "(no output)" instead and this assertion fails — which is
# exactly the bug that slipped through when the planted fixtures matched the
# reader's wrong names rather than review-pr.sh's real output.
if [[ -f "$art_dir/stack-synthesis-input.md" ]]; then
    if grep -q "qwen intake for PR #100" "$art_dir/stack-synthesis-input.md" \
       && grep -q "codex intake for PR #101" "$art_dir/stack-synthesis-input.md"; then
        record_pass "happy_path.intakes_reach_synthesis_input"
    else
        record_fail "happy_path.intakes_reach_synthesis_input" \
            "harvested intake text missing from synthesis input (filename mismatch?)"
    fi
fi

# ga-0i14tr: each member's ci_status/test_evidence — planted above in
# prepare_run_dir's review-decision.json.pr_state, exactly the shape
# review-pr.sh's GC_MPR_INTAKE_ONLY stub writes — must reach the synthesis
# input via the enriched MEMBERS_FILE, attributed to the RIGHT PR number.
# This is the end-to-end counterpart to stack-synthesis-lib's own
# build_input unit tests: those prove the python side formats correctly
# given a members.json that already has the fields; this proves
# stack-review.sh's bash side actually reads each member's own
# review-decision.json and populates those fields in the first place.
if [[ -f "$art_dir/stack-synthesis-input.md" ]]; then
    if grep -q "CI / TEST EVIDENCE PER MEMBER" "$art_dir/stack-synthesis-input.md"; then
        record_pass "happy_path.ci_block_present"
    else
        record_fail "happy_path.ci_block_present" \
            "no CI/test-evidence block in synthesis input"
    fi
    if grep -q "#100 (position 0): ci=passing; tests: passed" "$art_dir/stack-synthesis-input.md"; then
        record_pass "happy_path.ci_100_attributed"
    else
        record_fail "happy_path.ci_100_attributed" \
            "PR #100's planted ci_status=passing/test_evidence=passed not attributed correctly"
    fi
    if grep -q "#101 (position 1): ci=failing; tests: NOT RUN (no test suite executed on this head)" \
            "$art_dir/stack-synthesis-input.md"; then
        record_pass "happy_path.ci_101_attributed"
    else
        record_fail "happy_path.ci_101_attributed" \
            "PR #101's planted ci_status=failing/test_evidence=not-run-absent not attributed correctly"
    fi
fi

# Phase 2b: per-PR run_dir is folded into _meta.members so downstream
# consumers (run-pr.sh) can locate each member's run dir from the cache
# without re-discovering it via timestamp sort.
if [[ -f "$cache_path" ]]; then
    rd_100="$(jq -r '._meta.members[] | select(.number == 100) | .run_dir' "$cache_path")"
    rd_101="$(jq -r '._meta.members[] | select(.number == 101) | .run_dir' "$cache_path")"
    if [[ -n "$rd_100" && -d "$rd_100" ]]; then
        record_pass "happy_path.meta.members.run_dir_100"
    else
        record_fail "happy_path.meta.members.run_dir_100" "missing or invalid run_dir for #100: '$rd_100'"
    fi
    if [[ -n "$rd_101" && -d "$rd_101" ]]; then
        record_pass "happy_path.meta.members.run_dir_101"
    else
        record_fail "happy_path.meta.members.run_dir_101" "missing or invalid run_dir for #101: '$rd_101'"
    fi
fi

# Phase 2b: each member's review-decision.json should have its category
# rewritten from "intake-only" to the stack-derived sub-verdict, plus
# stack provenance fields stamped. This is what lets run-pr.sh later
# pick up the run_dir and treat its review-decision.json as authoritative
# without paying for a per-PR synthesis call.
if [[ -f "$cache_path" ]]; then
    rd_100="$(jq -r '._meta.members[] | select(.number == 100) | .run_dir' "$cache_path")"
    rd_101="$(jq -r '._meta.members[] | select(.number == 101) | .run_dir' "$cache_path")"
    if [[ -f "$rd_100/review-decision.json" ]]; then
        assert_eq "happy_path.sub_verdict.100.category" \
            "$(jq -r '.category' "$rd_100/review-decision.json")" "auto-merge"
        assert_eq "happy_path.sub_verdict.100.flag" \
            "$(jq -r '.stack_sub_verdict' "$rd_100/review-decision.json")" "true"
        assert_eq "happy_path.sub_verdict.100.stack_id" \
            "$(jq -r '.stack_id' "$rd_100/review-decision.json")" "100"
    else
        record_fail "happy_path.sub_verdict.100.present" "no review-decision.json at $rd_100"
    fi
    if [[ -f "$rd_101/review-decision.json" ]]; then
        assert_eq "happy_path.sub_verdict.101.category" \
            "$(jq -r '.category' "$rd_101/review-decision.json")" "auto-merge"
        assert_eq "happy_path.sub_verdict.101.flag" \
            "$(jq -r '.stack_sub_verdict' "$rd_101/review-decision.json")" "true"
    else
        record_fail "happy_path.sub_verdict.101.present" "no review-decision.json at $rd_101"
    fi

    # gm-moc1cj: prove the post-synthesis vetoes actually fired for #101
    # (planted net-new alert + docs-render failure above) and did NOT fire
    # for #100 (clean precheck fixtures) — the asymmetry is the point. A
    # same-value-everywhere assertion could not distinguish "genuinely
    # computed false" from "never computed, silently defaulted false", which
    # was the exact pre-fix bug (stack-review.sh's patch loop never touched
    # .codeql/.docs_render at all).
    if [[ -f "$rd_100/review-decision.json" ]]; then
        assert_eq "happy_path.veto.100.codeql_not_applied" \
            "$(jq -r '.codeql.veto_applied' "$rd_100/review-decision.json")" "false"
        assert_eq "happy_path.veto.100.docs_render_not_applied" \
            "$(jq -r '.docs_render.veto_applied' "$rd_100/review-decision.json")" "false"
    fi
    if [[ -f "$rd_101/review-decision.json" ]]; then
        assert_eq "happy_path.veto.101.codeql_applied" \
            "$(jq -r '.codeql.veto_applied' "$rd_101/review-decision.json")" "true"
        assert_eq "happy_path.veto.101.docs_render_applied" \
            "$(jq -r '.docs_render.veto_applied' "$rd_101/review-decision.json")" "true"
        if [[ -n "$(jq -r '.codeql.veto_reason' "$rd_101/review-decision.json")" ]]; then
            record_pass "happy_path.veto.101.codeql_reason_present"
        else
            record_fail "happy_path.veto.101.codeql_reason_present" "veto_reason empty despite veto_applied=true"
        fi
        if [[ -n "$(jq -r '.docs_render.veto_reason' "$rd_101/review-decision.json")" ]]; then
            record_pass "happy_path.veto.101.docs_render_reason_present"
        else
            record_fail "happy_path.veto.101.docs_render_reason_present" "veto_reason empty despite veto_applied=true"
        fi
    fi

    # gm-voos0 Bug A: runner-status.json's phase must be flipped to
    # "completed" for every stack member — order-review-queue.py's
    # adoptable_run_for() hard-gates adoption on phase=="completed" alone —
    # with the already-recorded per-model statuses preserved, not clobbered
    # (stack-review.sh's process never ran qwen/claude/codex itself and has
    # no values of its own to reconstruct them from).
    assert_eq "happy_path.runner_status.100.phase_completed" \
        "$(jq -r '.phase' "$rd_100/runner-status.json" 2>/dev/null)" "completed"
    assert_eq "happy_path.runner_status.101.phase_completed" \
        "$(jq -r '.phase' "$rd_101/runner-status.json" 2>/dev/null)" "completed"
    assert_eq "happy_path.runner_status.100.qwen_preserved" \
        "$(jq -r '.qwen' "$rd_100/runner-status.json" 2>/dev/null)" "completed"
    assert_eq "happy_path.runner_status.101.codex_preserved" \
        "$(jq -r '.codex' "$rd_101/runner-status.json" 2>/dev/null)" "completed"
fi

# ---------------- second run: cache HIT ----------------

# Capture the cache mtime before the second run. On a HIT, the file should
# NOT be rewritten — same mtime after.
mtime_before="$(stat -c %Y "$cache_path" 2>/dev/null)"
sleep 1.1   # ensure any rewrite would advance mtime by at least one whole second

cache_path2="$(bash "$CMD" --pr 101 --repo "$REPO" 2>"$TMP/stderr2.log")"
status2=$?
assert_eq "cache_hit.second_run_succeeds" "$status2" "0"
assert_eq "cache_hit.same_cache_path"     "$cache_path" "$cache_path2"

if grep -q "cache HIT" "$TMP/stderr2.log"; then
    record_pass "cache_hit.message_present"
else
    record_fail "cache_hit.message_present" "expected 'cache HIT' in stderr"
fi

mtime_after="$(stat -c %Y "$cache_path" 2>/dev/null)"
assert_eq "cache_hit.cache_not_rewritten" "$mtime_after" "$mtime_before"

# ---------------- --force bypasses cache ----------------

bash "$CMD" --pr 100 --repo "$REPO" --force >/dev/null 2>"$TMP/stderr-force.log"
fstatus=$?
assert_eq "force.run_succeeds" "$fstatus" "0"
if grep -q "cache HIT" "$TMP/stderr-force.log"; then
    record_fail "force.bypasses_cache" "--force should not log a cache HIT"
else
    record_pass "force.bypasses_cache"
fi

# ---------------- standalone PR is rejected ----------------

cat > "$TMP/pr-list-solo.json" <<'JSON'
[
  {"number": 200, "title": "solo PR", "url": "https://github.com/test-org/test-repo/pull/200", "author": {"login": "alice"}, "baseRefName": "main", "headRefName": "feat/solo", "headRefOid": "oid-solo-200", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

# Re-point fake gh's pr-list at the solo list by swapping the file.
cp "$TMP/pr-list.json" "$TMP/pr-list-2stack.bak"
cp "$TMP/pr-list-solo.json" "$TMP/pr-list.json"

solo_status=0
bash "$CMD" --pr 200 --repo "$REPO" >/dev/null 2>"$TMP/stderr-solo.log" || solo_status=$?
assert_eq "standalone_pr.exit_code_is_5" "$solo_status" "5"

# Put the multi-stack list back for any subsequent tests.
mv "$TMP/pr-list-2stack.bak" "$TMP/pr-list.json"

# ---------------- --no-intake refuses when missing ----------------

# Plant a head-oid mismatch on PR #100 so intake is "stale" and the
# --no-intake branch fires.
echo '{"headRefOid": "DIFFERENT-OID", "number": 100}' \
    > "$TMP/artifacts/${OWNER}-${REPO_NAME}/pr-100/runs/20260521T000000Z/metadata.json"

# Re-run with --no-intake; expect exit 6
ni_status=0
bash "$CMD" --pr 100 --repo "$REPO" --force --no-intake >/dev/null 2>"$TMP/stderr-noint.log" || ni_status=$?
assert_eq "no_intake.exit_code_is_6" "$ni_status" "6"

# ---------------- entry-PR not in open set ----------------

unk_status=0
bash "$CMD" --pr 9999 --repo "$REPO" >/dev/null 2>"$TMP/stderr-unk.log" || unk_status=$?
assert_eq "unknown_pr.exit_code_is_4" "$unk_status" "4"

# ---------------- bad arg handling ----------------

assert_status "args.requires_pr"   "2" bash "$CMD" --repo "$REPO"
assert_status "args.requires_repo" "2" bash "$CMD" --pr 100
assert_status "args.numeric_pr"    "2" bash "$CMD" --pr abc --repo "$REPO"

# ============================================================================
# FLATTENED-STACK DIFF COMPLETENESS (gm-b2hf31 synthesis-side flattened gap)
# ============================================================================
#
# quad341's gascity stacks are FLATTENED: every member's base is `main` and the
# member branches DIVERGE (the top head is NOT a superset of the lower members,
# verified live on #2762→#2770→#2777). stack-review must build the full diff as
# the per-member UNION — NOT compare/main...top.head, which silently omits whole
# members. This scenario reproduces the live-bug shape: the compare endpoint
# returns an INCOMPLETE diff (only the top member's file) while each member's
# own `gh pr diff` is complete. The fix routes flattened stacks to the union, so
# the bottom member's files — absent from the compare — MUST reach synthesis. If
# the fix regresses (flattened falls through to compare), the bottom-file
# assertions fail. REPO is gastownhall/gascity so the real repo-policy enables
# dotted-branch detection (same convention as test-stack-detect / -publish).

FREPO="gastownhall/gascity"
FOWNER="${FREPO%%/*}"
FREPO_NAME="${FREPO#*/}"
FTMP="$(mktemp -d -t mpr-stack-review-flat.XXXXXX)"
trap 'rm -rf "$TMP" "$FTMP"' EXIT
mkdir -p "$FTMP/state" "$FTMP/artifacts" "$FTMP/bin"

# Two flattened members: #500 (.1, bottom) and #501 (.2, top), same author, both
# base=main, dotted "<root>.<N>" heads → detect_stacks groups them as a stack.
cat > "$FTMP/pr-list.json" <<'JSON'
[
  {"number": 500, "title": "feat: foundation", "url": "https://github.com/gastownhall/gascity/pull/500", "author": {"login": "quad341"}, "baseRefName": "main", "headRefName": "builder/ga-flat9.1-foundation", "headRefOid": "oid-flat-500", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 501, "title": "feat: wireup", "url": "https://github.com/gastownhall/gascity/pull/501", "author": {"login": "quad341"}, "baseRefName": "main", "headRefName": "builder/ga-flat9.2-wireup", "headRefOid": "oid-flat-501", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

cat > "$FTMP/repo-info.json" <<'JSON'
{"default_branch": "main", "private": false, "archived": false}
JSON

# #500's OWN complete diff — release-gates/ga-bottom-gate.md is the file the
# INCOMPLETE compare omits (the live-bug fingerprint from the real stacks).
cat > "$FTMP/diff-500.patch" <<'DIFF'
diff --git a/foundation.go b/foundation.go
new file mode 100644
--- /dev/null
+++ b/foundation.go
@@ -0,0 +1,1 @@
+package foundation // bottom member
diff --git a/release-gates/ga-bottom-gate.md b/release-gates/ga-bottom-gate.md
new file mode 100644
--- /dev/null
+++ b/release-gates/ga-bottom-gate.md
@@ -0,0 +1,1 @@
+bottom member gate
DIFF

# #501's OWN complete diff (top member).
cat > "$FTMP/diff-501.patch" <<'DIFF'
diff --git a/wireup.go b/wireup.go
new file mode 100644
--- /dev/null
+++ b/wireup.go
@@ -0,0 +1,1 @@
+package wireup // top member
DIFF

# The INCOMPLETE compare the fix must NOT use for a flattened stack: ONLY the
# top member's file. If stack-review wrongly used it, foundation.go and the gate
# file would never reach synthesis (exactly the live silent-omission bug).
cat > "$FTMP/compare-incomplete.patch" <<'DIFF'
diff --git a/wireup.go b/wireup.go
new file mode 100644
--- /dev/null
+++ b/wireup.go
@@ -0,0 +1,1 @@
+package wireup // top member
DIFF

cat > "$FTMP/synth-output.md" <<'MD'
## Category
auto-merge

## Confidence
high

## Per-PR Verdicts

- #500 — auto-merge — bottom of flattened stack
- #501 — auto-merge — top, builds on #500

## Dependencies
none

## Disagreement Notes
none

## Top Findings
- info (#500) foundation module
- info (#501) wireup

## Test Coverage
smoke

## Fix Plan
none

## Contributor Draft
@quad341 — landing the whole flattened stack, thank you!
MD

cat > "$FTMP/bin/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
    pr)
        case "\${2:-}" in
            list) cat "$FTMP/pr-list.json" ;;
            view) echo "{}" ;;
            diff)
                prn=""
                for a in "\$@"; do [[ "\$a" =~ ^[0-9]+\$ ]] && prn="\$a"; done
                case "\$prn" in
                    500) cat "$FTMP/diff-500.patch" ;;
                    501) cat "$FTMP/diff-501.patch" ;;
                    *) echo "fake gh: unexpected pr diff '\$prn'" >&2; exit 2 ;;
                esac
                ;;
            *) echo "fake gh: unsupported pr subcommand \$2" >&2; exit 2 ;;
        esac
        ;;
    api)
        target=""
        for arg in "\$@"; do case "\$arg" in repos/*) target="\$arg" ;; esac; done
        case "\$target" in
            repos/$FREPO) cat "$FTMP/repo-info.json" ;;
            repos/$FREPO/compare/*) cat "$FTMP/compare-incomplete.patch" ;;
            *) echo "fake gh: unsupported api target '\$target'" >&2; exit 2 ;;
        esac
        ;;
    *) echo "fake gh: unsupported subcommand \$1" >&2; exit 2 ;;
esac
EOF
chmod +x "$FTMP/bin/gh"

# Plant fresh intakes for both members so stack-review reuses them (no rerun).
prepare_run_dir_flat() {
    local pr="$1" head_oid="$2"
    local rd="$FTMP/artifacts/${FOWNER}-${FREPO_NAME}/pr-${pr}/runs/20260530T000000Z"
    mkdir -p "$rd/intake"
    echo "{\"headRefOid\": \"$head_oid\", \"number\": $pr}" > "$rd/metadata.json"
    echo "# qwen intake for PR #$pr (mocked)"   > "$rd/intake/qwen-review.md"
    echo "# claude intake for PR #$pr (mocked)" > "$rd/intake/claude-review.md"
    echo "# codex intake for PR #$pr (mocked)"  > "$rd/intake/codex-review.md"
    echo "{\"category\": \"intake-only\", \"intake_only\": true, \"repo\": \"$FREPO\", \"pr_number\": $pr}" > "$rd/review-decision.json"
    # gm-moc1cj / gm-voos0 Bug A: same fixture requirement as prepare_run_dir
    # above — the patch loop's --slurpfile reads and phase-flip jq both
    # fatally error on a missing file.
    echo '{"status": "ok", "open_alert_count": 0, "in_scope_alert_count": 0, "changed_files_status": "ok", "net_new_alert_count": 0, "base_status": "ok", "base_ref": "main", "newest_alert_update": ""}' \
        > "$rd/codeql-alerts.json"
    echo '{"status": "pass", "failed_checks": []}' > "$rd/docs-render.json"
    echo '{"phase": "intake-only", "qwen": "completed", "claude": "completed", "codex": "completed"}' \
        > "$rd/runner-status.json"
}
prepare_run_dir_flat 500 "oid-flat-500"
prepare_run_dir_flat 501 "oid-flat-501"

export PATH="$FTMP/bin:$PATH"
export ARTIFACT_ROOT="$FTMP/artifacts"
export STATE_ROOT="$FTMP/state"
export GC_MPR_ALLOW_UNMAINTAINED=1
export GC_MPR_STACK_SYNTHESIS_MOCK="$FTMP/synth-output.md"

fcache="$(bash "$CMD" --pr 500 --repo "$FREPO" 2>"$FTMP/stderr.log")"
fstatus=$?

if [[ "$fstatus" -ne 0 ]]; then cat "$FTMP/stderr.log" >&2; fi
assert_eq "flattened.run_succeeds" "$fstatus" "0"

# stderr proves the flattened branch (per-member union) was taken.
if grep -q "per-member union" "$FTMP/stderr.log"; then
    record_pass "flattened.union_path_taken"
else
    record_fail "flattened.union_path_taken" "expected 'per-member union' in stderr"
fi

fart_dir="$(dirname "$fcache")"
fsynth="$fart_dir/stack-synthesis-input.md"
assert_file_exists "flattened.synthesis_input_dumped" "$fsynth"

if [[ -f "$fsynth" ]]; then
    # THE REGRESSION GUARD: the bottom member's files are absent from the
    # INCOMPLETE compare, so their presence proves the union path fed synthesis.
    if grep -q "foundation.go" "$fsynth"; then
        record_pass "flattened.bottom_member_code_reaches_synthesis"
    else
        record_fail "flattened.bottom_member_code_reaches_synthesis" \
            "foundation.go (bottom-only, omitted by compare) missing from synthesis input — diff INCOMPLETE"
    fi
    if grep -q "release-gates/ga-bottom-gate.md" "$fsynth"; then
        record_pass "flattened.bottom_member_gate_reaches_synthesis"
    else
        record_fail "flattened.bottom_member_gate_reaches_synthesis" \
            "bottom member's gate file (the live-bug fingerprint) missing from synthesis input"
    fi
    if grep -q "wireup.go" "$fsynth"; then
        record_pass "flattened.top_member_reaches_synthesis"
    else
        record_fail "flattened.top_member_reaches_synthesis" "wireup.go (top member) missing"
    fi
    # The diff is LABELLED accurately for the model (topology-aware label).
    if grep -q "per-member union" "$fsynth"; then
        record_pass "flattened.diff_label_accurate"
    else
        record_fail "flattened.diff_label_accurate" "synthesis input diff header not labelled 'per-member union'"
    fi
fi

# The synthesis verdict still parses + caches for the flattened stack.
if [[ -f "$fcache" ]]; then
    assert_eq "flattened.stack_category" "$(jq -r '.stack_category' "$fcache")" "auto-merge"
    assert_eq "flattened.members_count"  "$(jq -r '._meta.members | length' "$fcache")" "2"
fi

# ---------------- scenario: salvage stranded members on stack-blocked abort ----------------
#
# gm-y8sej6: a poisoned member (negative-cache blocked) must not strand its
# healthy siblings' already-paid intake at review-pr.sh's "intake-only" stub
# forever. 3-member linear stack: #700 (bottom, ENTRY_PR, healthy, fresh
# intake planted) / #701 (middle, POISONED — negative-cache blocked at its
# current head, never given a run dir at all) / #702 (top, healthy,
# non-entry, fresh intake planted — the one salvage must rescue).

STMP="$(mktemp -d -t mpr-stack-review-salvage-test.XXXXXX)"
SOWNER="salvage-org"
SREPO_NAME="salvage-repo"
SREPO="$SOWNER/$SREPO_NAME"

mkdir -p "$STMP/state" "$STMP/artifacts" "$STMP/bin"

cat > "$STMP/pr-list.json" <<JSON
[
  {"number": 700, "title": "bottom", "url": "https://github.com/$SREPO/pull/700", "author": {"login": "alice"}, "baseRefName": "main", "headRefName": "feat/700", "headRefOid": "oid-700", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 701, "title": "middle (poisoned)", "url": "https://github.com/$SREPO/pull/701", "author": {"login": "alice"}, "baseRefName": "feat/700", "headRefName": "feat/701", "headRefOid": "oid-701", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 702, "title": "top", "url": "https://github.com/$SREPO/pull/702", "author": {"login": "alice"}, "baseRefName": "feat/701", "headRefName": "feat/702", "headRefOid": "oid-702", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

cat > "$STMP/repo-info.json" <<JSON
{"default_branch": "main", "private": false, "archived": false}
JSON

cat > "$STMP/full-diff.patch" <<'DIFF'
diff --git a/x.py b/x.py
new file mode 100644
--- /dev/null
+++ b/x.py
@@ -0,0 +1,1 @@
+def x(): return 1
DIFF

cat > "$STMP/bin/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
    pr)
        case "\${2:-}" in
            list) cat "$STMP/pr-list.json" ;;
            view) echo "{}" ;;
            diff) cat "$STMP/full-diff.patch" ;;
            *) echo "fake gh: unsupported pr subcommand '\${2:-}'" >&2; exit 2 ;;
        esac
        ;;
    api)
        target=""
        for a in "\$@"; do case "\$a" in repos/*) target="\$a" ;; esac; done
        case "\$target" in
            repos/$SREPO) cat "$STMP/repo-info.json" ;;
            repos/$SREPO/compare/*) cat "$STMP/full-diff.patch" ;;
            *) echo "fake gh: unsupported api target '\$target'" >&2; exit 2 ;;
        esac
        ;;
    *) echo "fake gh: unsupported subcommand \${1:-}" >&2; exit 2 ;;
esac
EOF
chmod +x "$STMP/bin/gh"

# Fake `gc`: only the salvage trap calls this in this scenario (700/702 have
# fresh intake already planted below, so the main loop never needs a rerun for
# them; 701 is negative-cache-blocked and must NEVER reach this binary at all
# — that is the assertion that matters most). Records which PR it was called
# for, then overwrites that PR's review-decision.json category away from
# "intake-only" — simulating a real independent per-PR review landing.
cat > "$STMP/bin/gc" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "maintainer-pr-review" && "\${2:-}" == "review-pr" ]]; then
    pr="\${4:-}"
    echo "SPENT \$pr" >> "$STMP/spend.log"
    for rd in "$STMP/artifacts/${SOWNER}-${SREPO_NAME}/pr-\$pr/runs"/*; do
        [[ -f "\$rd/review-decision.json" ]] || continue
        jq '.category = "auto-merge" | .intake_only = false' \
            "\$rd/review-decision.json" > "\$rd/review-decision.json.tmp"
        mv -f "\$rd/review-decision.json.tmp" "\$rd/review-decision.json"
    done
    exit 0
fi
exit 0
EOF
chmod +x "$STMP/bin/gc"

prepare_run_dir_salvage() {
    local pr="$1" head_oid="$2"
    local rd="$STMP/artifacts/${SOWNER}-${SREPO_NAME}/pr-${pr}/runs/20260601T000000Z"
    mkdir -p "$rd/intake"
    echo "{\"headRefOid\": \"$head_oid\", \"number\": $pr}" > "$rd/metadata.json"
    echo "# qwen intake for PR #$pr (mocked)"   > "$rd/intake/qwen-review.md"
    echo "# claude intake for PR #$pr (mocked)" > "$rd/intake/claude-review.md"
    echo "# codex intake for PR #$pr (mocked)"  > "$rd/intake/codex-review.md"
    echo "{\"category\": \"intake-only\", \"intake_only\": true, \"repo\": \"$SREPO\", \"pr_number\": $pr}" > "$rd/review-decision.json"
}
prepare_run_dir_salvage 700 "oid-700"
prepare_run_dir_salvage 702 "oid-702"
# 701 gets NO run dir at all ("no prior run dir" is its needs_rerun reason).
# Only its negative-cache failure history is planted, at attempts >= the cap
# and matching its CURRENT head_oid, so mpr_intake_blocked finds it
# immediately (same fixture shape test-stack-intake-negative-cache.sh uses).
mkdir -p "$STMP/artifacts/${SOWNER}-${SREPO_NAME}/pr-701"
echo '{"head_oid":"oid-701","attempts":3}' > "$STMP/artifacts/${SOWNER}-${SREPO_NAME}/pr-701/intake-failures.json"

export PATH="$STMP/bin:$PATH"
export ARTIFACT_ROOT="$STMP/artifacts"
export STATE_ROOT="$STMP/state"
export GC_MPR_ALLOW_UNMAINTAINED=1
# Deliberately a nonexistent path, not unset: if code somehow reaches
# synthesis despite the blocked member, this fails fast (missing-mock exit 8)
# instead of risking a real claude-fallback call. salvage.blocked_before_synthesis
# below discriminates this from the exit-8 this scenario actually expects.
export GC_MPR_STACK_SYNTHESIS_MOCK="$STMP/nonexistent-synth.md"

bash "$CMD" --pr 700 --repo "$SREPO" >"$STMP/out.log" 2>"$STMP/err.log"
sstatus=$?

assert_eq "salvage.exit_code_is_8" "$sstatus" "8"

if grep -q "member(s) blocked" "$STMP/err.log"; then
    record_pass "salvage.blocked_before_synthesis"
else
    record_fail "salvage.blocked_before_synthesis" "exit 8 did not come from the post-loop blocked-member check — synthesis path may have been reached unexpectedly"
fi

if grep -qx "SPENT 701" "$STMP/spend.log" 2>/dev/null; then
    record_fail "salvage.poisoned_member_never_spent" "review-pr WAS invoked for the negative-cache-blocked member"
else
    record_pass "salvage.poisoned_member_never_spent"
fi

if grep -qx "SPENT 700" "$STMP/spend.log" 2>/dev/null; then
    record_fail "salvage.entry_pr_not_salvaged_here" "salvage called review-pr for the entry PR — that's run-pr.sh's own fallback's job, salvaging it here double-spends"
else
    record_pass "salvage.entry_pr_not_salvaged_here"
fi

if grep -qx "SPENT 702" "$STMP/spend.log" 2>/dev/null; then
    record_pass "salvage.stranded_sibling_salvaged"
else
    record_fail "salvage.stranded_sibling_salvaged" "healthy non-entry member #702 was never salvaged — its paid intake was stranded at category=intake-only"
fi

s700_rd="$STMP/artifacts/${SOWNER}-${SREPO_NAME}/pr-700/runs/20260601T000000Z/review-decision.json"
s702_rd="$STMP/artifacts/${SOWNER}-${SREPO_NAME}/pr-702/runs/20260601T000000Z/review-decision.json"

assert_eq "salvage.entry_pr_stays_intake_only" \
    "$(jq -r '.category' "$s700_rd" 2>/dev/null)" "intake-only"
assert_eq "salvage.stranded_sibling_category_updated" \
    "$(jq -r '.category' "$s702_rd" 2>/dev/null)" "auto-merge"

if grep -q "salvaging stranded member PR #702" "$STMP/err.log"; then
    record_pass "salvage.explains_itself"
else
    record_fail "salvage.explains_itself" "stderr did not mention salvaging PR #702"
fi

# --no-intake must skip salvage entirely, per its "no spending, ever" contract.
# Reset #702 back to intake-only (the prior run mutated it) and clear the
# spend log, then re-run with --no-intake.
echo "{\"category\": \"intake-only\", \"intake_only\": true, \"repo\": \"$SREPO\", \"pr_number\": 702}" > "$s702_rd"
rm -f "$STMP/spend.log"

bash "$CMD" --pr 700 --repo "$SREPO" --no-intake >"$STMP/out2.log" 2>"$STMP/err2.log"

if [[ -s "$STMP/spend.log" ]]; then
    record_fail "salvage.no_intake_skips_salvage" "review-pr was invoked under --no-intake: $(cat "$STMP/spend.log")"
else
    record_pass "salvage.no_intake_skips_salvage"
fi
assert_eq "salvage.no_intake_leaves_702_untouched" \
    "$(jq -r '.category' "$s702_rd" 2>/dev/null)" "intake-only"

rm -rf "$STMP"

# ---------------- summary ----------------

echo
echo "stack-review: $pass passed, $fail failed"
exit "$fail"
