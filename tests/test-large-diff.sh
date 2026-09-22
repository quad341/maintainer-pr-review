#!/usr/bin/env bash
#
# test-large-diff.sh — gm-ck1a6n: large/empty-diff PRs must NOT silently abort
# and infinitely re-queue.
#
# Covers all four parts of the fix:
#   1. review-pr.sh diff-fetch guard — HTTP 406 / empty diff → local git
#      fallback diff and normal intake path; transient fetch error → blocked
#      artifact (exit 75). End-to-end with bespoke command shims.
#   2. run-pr dispatch — review-decision category=skip-too-large is a known
#      terminal action (the publish-review allowlist accepts it as a no-op).
#   3. order-review-queue.py — a failed run-pr attempt records backoff/dead-
#      letter state (no more immediate re-queue); first_due_pr honors the
#      backoff window, retries after it, and stops at the dead-letter.
#   4. runner-status.json `outcome` convention (kind=skipped|blocked) — the
#      shared failure-artifact shape gm-vnoucw will reuse.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"
REVIEW_PR="$PACK_DIR/commands/review-pr.sh"
PUBLISH="$PACK_DIR/commands/publish-review.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        record_pass "$name"
    else
        record_fail "$name" "expected '$expected', got '$actual'"
    fi
}

WORK="$(mpr_test_tmpdir)"

# ----------------------------------------------------------------------------
# Bespoke `gh` shim for the review-pr fetch-guard tests.
#
# Driven by env vars so each case controls the diff outcome + PR size:
#   FAKE_DIFF_MODE   too_large | generic_error | empty | ok
#   FAKE_ADDITIONS   metadata .additions (drives the empty-diff catch)
#   FAKE_DELETIONS   metadata .deletions
# Only the calls review-pr.sh makes in these guarded paths are handled.
# ----------------------------------------------------------------------------
GH_BIN_DIR="$WORK/bin"
mkdir -p "$GH_BIN_DIR"
cat > "$GH_BIN_DIR/gh" <<'GHEOF'
#!/usr/bin/env bash
set -u
A=" $* "
case "$1 ${2:-}" in
  "pr edit")  exit 0 ;;   # reviewing-label management — no-op
  "pr diff")
      case "${FAKE_DIFF_MODE:-ok}" in
        too_large)
            echo "pull request diff exceeded the maximum number of lines (20000)" >&2
            exit 1 ;;
        generic_error)
            echo "HTTP 502: Bad Gateway (https://api.github.com/...)" >&2
            exit 1 ;;
        empty)   : ;;                  # exit 0, write nothing → 0-byte diff
        ok)      echo "diff --git a/x b/x" ;;
        ok_huge)
            # gm-l0q35u: the API call SUCCEEDS and hands back an oversized diff.
            # This is the case the HTTP-406 guard cannot see.
            echo "diff --git a/src/big.go b/src/big.go"
            echo "--- a/src/big.go"
            echo "+++ b/src/big.go"
            seq 1 "${FAKE_HUGE_LINES:-25000}" | sed 's/^/+line /'
            ;;
        ok_wide)
            # gm-l0q35u: FEW lines, MANY bytes — a minified/generated blob. The
            # LINE ceiling structurally cannot catch this shape, which is the
            # whole reason a byte ceiling exists alongside it.
            echo "diff --git a/web/bundle.min.js b/web/bundle.min.js"
            echo "--- a/web/bundle.min.js"
            echo "+++ b/web/bundle.min.js"
            printf '+'
            head -c "${FAKE_WIDE_BYTES:-50000}" /dev/zero | tr '\0' 'x'
            printf '\n'
            ;;
      esac
      exit 0 ;;
  "pr view")
      if [[ "$A" == *"--json files"*"--jq"* ]]; then echo "src/a.go"; exit 0; fi
      if [[ "$A" == *"--json files"* ]];        then echo '{"files":[{"path":"src/a.go"}]}'; exit 0; fi
      if [[ "$A" == *"--json reviews"* ]];      then echo '{"reviews":[]}'; exit 0; fi
      if [[ "$A" == *"--json comments"* ]];     then echo '{"comments":[]}'; exit 0; fi
      if [[ "$A" == *"additions"* ]]; then
          case "${FAKE_META_MODE:-ok}" in
            fetch_fail) echo "HTTP 404: Not Found (https://api.github.com/repos/testorg/mpr-test-fixture/pulls/9999)" >&2; exit 1 ;;
            empty)      echo '{}'; exit 0 ;;
          esac
          printf '{"number":1655,"title":"big cascade","url":"https://github.com/testorg/mpr-test-fixture/pull/1655","author":{"login":"contributor"},"additions":%s,"deletions":%s,"changedFiles":199,"mergeable":"MERGEABLE","isDraft":false,"state":"OPEN","baseRefName":"main","headRefName":"feature/big","labels":[],"reviewDecision":"","statusCheckRollup":[]}\n' \
              "${FAKE_ADDITIONS:-17000}" "${FAKE_DELETIONS:-700}"
          exit 0
      fi
      echo '{}'; exit 0 ;;
  "api "*) echo '{}'; exit 0 ;;
esac
echo '{}'; exit 0
GHEOF
chmod +x "$GH_BIN_DIR/gh"

cat > "$GH_BIN_DIR/git" <<'GITEOF'
#!/usr/bin/env bash
set -u
if [[ "$1" == "init" ]]; then
    mkdir -p "${@: -1}/.git"
    exit 0
fi
if [[ "$1" == "-C" ]]; then
    shift 2
fi
case "$1" in
  remote) exit 0 ;;
  fetch)
      if [[ "${FAKE_LOCAL_DIFF_MODE:-ok}" == "fail" ]]; then
          echo "simulated local fetch failure" >&2
          exit 1
      fi
      exit 0 ;;
  diff)
      if [[ "${FAKE_LOCAL_DIFF_MODE:-ok}" == "fail" ]]; then
          echo "simulated local diff failure" >&2
          exit 1
      fi
      if [[ "${FAKE_LOCAL_DIFF_MODE:-ok}" == "huge" ]]; then
          # gm-l0q35u: 406 from the API, then a local fallback that SUCCEEDS and
          # returns the same oversized diff — the real gascity#5255 shape.
          echo "diff --git a/src/big.go b/src/big.go"
          seq 1 "${FAKE_HUGE_LINES:-25000}" | sed 's/^/+line /'
          exit 0
      fi
      cat <<'DIFFEOF'
diff --git a/src/a.go b/src/a.go
index 1111111..2222222 100644
--- a/src/a.go
+++ b/src/a.go
@@ -1 +1,2 @@
 package src
+var LocalFallbackDiff = true
DIFFEOF
      exit 0 ;;
esac
exit 0
GITEOF
chmod +x "$GH_BIN_DIR/git"

cat > "$GH_BIN_DIR/claude-fallback" <<'CLAUDEEOF'
#!/usr/bin/env bash
cat >/dev/null
cat <<'EOF'
# Claude Intake

Category: auto-merge
No blocking findings.
EOF
CLAUDEEOF
chmod +x "$GH_BIN_DIR/claude-fallback"

cat > "$GH_BIN_DIR/codex" <<'CODEXEOF'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
    case "$1" in
      --output-last-message) out="${2:-}"; shift 2 ;;
      *) shift ;;
    esac
done
cat >/dev/null
cat > "$out" <<'EOF'
# Codex Intake

Category: auto-merge
No blocking findings.
EOF
CODEXEOF
chmod +x "$GH_BIN_DIR/codex"

# FIXTURE REPO MUST BE FICTITIOUS. This section used to run against
# OakfernStudios/OFClient, a REAL repo. When the operator deny-listed it on
# 2026-07-14 ("pause mpr on OFClient — checking in too much"), the entry-point
# deny gate started refusing every invocation with exit 4 before review-pr.sh
# reached the diff-fetch logic under test, and all 12 assertions in sections 1
# and 1b went red. They stayed red long enough to be filed FOUR separate times
# (gm-i2pl1, gm-o62vn, gm-o668v, gm-xf03s) — see gm-ch8sr.
#
# A made-up repo cannot be deny-listed out from under this test, is not
# maintained (which GC_MPR_ALLOW_UNMAINTAINED is designed to bypass, and which
# deny deliberately is NOT), and carries auto_merge_enabled=false — strictly
# safer than the real repo it replaced, which had auto-merge ON. Do not point
# this at a real repo again.
FIXTURE_REPO="testorg/mpr-test-fixture"

# Fail LOUDLY if policy ever makes the fixture unusable, instead of emitting a
# dozen bare "expected 0 got 4" lines that say nothing about the cause.
fixture_policy="$(python3 "$PACK_DIR/scripts/repo-policy.py" "$FIXTURE_REPO" 2>/dev/null)"
if [[ "$(jq -r '.is_denied_repo' <<<"$fixture_policy")" == "true" ]]; then
    echo "FATAL: fixture repo $FIXTURE_REPO is deny-listed; review-pr.sh will" >&2
    echo "       exit 4 before the code under test runs. Pick another." >&2
    exit 1
fi

run_review_pr() {
    # $1=diff_mode  [$2=additions]  [$3=meta_mode]  [$4=local_diff_mode]
    # → runs review-pr in an
    # isolated cwd, echoes "<exit_code>|<run_dir>" (run_dir = last stdout line).
    local mode="$1" adds="${2:-17000}" meta="${3:-ok}" local_diff="${4:-ok}"
    local cwd; cwd="$(mktemp -d "$WORK/runXXXX")"
    local out rc
    # Per-invocation ARTIFACT_ROOT: review-pr's run-dir is timestamped to the
    # second, so two calls in the same second would otherwise share a run-dir
    # (and one's review-decision.json would bleed into the next's assertions).
    # A unique root per call also keeps us isolated from run-all.sh's shared
    # export. (gm-vrjoxd / gm-ck1a6n)
    #
    # THE `env` IS LOAD-BEARING — do not fold those three back into the
    # assignment prefix above. Bash decides where the assignment-prefix list
    # ends at PARSE time, and `${CEIL_LINES+...}` is not syntactically an
    # assignment (it starts with `$`), so the parser ends the prefix list at
    # that word and treats it — or, when it expands to nothing, the next word —
    # as the COMMAND NAME. Both halves fail, silently and identically, at
    # exit 127:
    #   ceilings unset -> "QWEN_TIMEOUT_SECONDS=1: command not found"
    #   ceilings set   -> "GC_MPR_MAX_DIFF_BYTES=64: command not found"
    # and 127 reads exactly like a missing tool, so it invites a hunt for the
    # wrong bug. As ARGUMENTS to `env` the same expansions are correct: an
    # empty expansion contributes no argument, and `env` applies NAME=value
    # itself. This shape also keeps a knob genuinely UNSET when the caller did
    # not ask for it, rather than set-but-empty. (gm-l0q35u)
    out="$(cd "$cwd" && PATH="$GH_BIN_DIR:$PATH" \
        ARTIFACT_ROOT="$cwd/artifacts" \
        FAKE_DIFF_MODE="$mode" FAKE_ADDITIONS="$adds" FAKE_META_MODE="$meta" \
        FAKE_LOCAL_DIFF_MODE="$local_diff" GC_MPR_INTAKE_ONLY=1 \
        QWEN_TIMEOUT_SECONDS=1 CLAUDE_TIMEOUT_SECONDS=5 CODEX_TIMEOUT_SECONDS=5 \
        GC_MPR_ALLOW_UNMAINTAINED=1 \
        env ${CEIL_LINES+GC_MPR_MAX_DIFF_LINES="$CEIL_LINES"} \
            ${CEIL_BYTES+GC_MPR_MAX_DIFF_BYTES="$CEIL_BYTES"} \
            ${FAKE_HUGE_LINES+FAKE_HUGE_LINES="$FAKE_HUGE_LINES"} \
            ${FAKE_WIDE_BYTES+FAKE_WIDE_BYTES="$FAKE_WIDE_BYTES"} \
        bash "$REVIEW_PR" --pr 1655 --repo "$FIXTURE_REPO" 2>"$cwd/stderr.log")"
    rc=$?
    local run_dir; run_dir="$(printf '%s\n' "$out" | tail -n1)"
    printf '%s|%s' "$rc" "$run_dir"
}

echo "=== 1. review-pr.sh diff-fetch guard (end-to-end) ==="

# --- too_large (HTTP 406) → local git diff fallback, normal intake-only run ---
res="$(run_review_pr too_large)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
assert_eq "too_large.exit_zero" "0" "$rc"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/review-decision.json" ]]; then
    record_pass "too_large.run_dir_printed"
    assert_eq "too_large.category" "intake-only" \
        "$(jq -r '.category' "$RUN_DIR/review-decision.json")"
    assert_eq "too_large.diff_source" "local_git_fallback" \
        "$(jq -r '.source' "$RUN_DIR/diff-fetch.json")"
    assert_eq "too_large.fallback_trigger" "too_large" \
        "$(jq -r '.fallback_trigger' "$RUN_DIR/diff-fetch.json")"
    if grep -q "LocalFallbackDiff" "$RUN_DIR/diff.patch"; then
        record_pass "too_large.local_diff_preserved"
    else
        record_fail "too_large.local_diff_preserved" "diff.patch did not contain local fallback diff"
    fi
    assert_eq "too_large.runner_phase" "intake-only" \
        "$(jq -r '.phase' "$RUN_DIR/runner-status.json")"
else
    record_fail "too_large.run_dir_printed" "no run dir / review-decision.json (run_dir='$RUN_DIR')"
fi

# --- too_large + local fallback failure → terminal skip-too-large artifact ---
res="$(run_review_pr too_large 17000 ok fail)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
assert_eq "too_large_fallback_fail.exit_zero" "0" "$rc"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/review-decision.json" ]]; then
    assert_eq "too_large_fallback_fail.category" "skip-too-large" \
        "$(jq -r '.category' "$RUN_DIR/review-decision.json")"
    assert_eq "too_large_fallback_fail.outcome_kind" "skipped" \
        "$(jq -r '.outcome.kind' "$RUN_DIR/runner-status.json")"
else
    record_fail "too_large_fallback_fail.category" "no run dir / review-decision.json (run_dir='$RUN_DIR')"
fi

# --- transient generic error → blocked artifact, exit 75, NO decision ---
res="$(run_review_pr generic_error)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
assert_eq "generic.exit_75" "75" "$rc"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/runner-status.json" ]]; then
    assert_eq "generic.outcome_kind" "blocked" \
        "$(jq -r '.outcome.kind' "$RUN_DIR/runner-status.json")"
    assert_eq "generic.outcome_status" "fetch_error" \
        "$(jq -r '.outcome.status' "$RUN_DIR/runner-status.json")"
    # must NOT fabricate a decision on a transient failure
    assert_eq "generic.no_decision" "absent" \
        "$([[ -f "$RUN_DIR/review-decision.json" ]] && echo present || echo absent)"
else
    record_fail "generic.outcome" "no run dir / runner-status.json (run_dir='$RUN_DIR')"
fi

# --- empty diff (exit 0, 0 bytes) but metadata says 100 changed → local fallback ---
res="$(run_review_pr empty 100)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
assert_eq "empty.exit_zero" "0" "$rc"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/review-decision.json" ]]; then
    assert_eq "empty.category" "intake-only" \
        "$(jq -r '.category' "$RUN_DIR/review-decision.json")"
    assert_eq "empty.diff_source" "local_git_fallback" \
        "$(jq -r '.source' "$RUN_DIR/diff-fetch.json")"
    assert_eq "empty.fallback_trigger" "empty_diff" \
        "$(jq -r '.fallback_trigger' "$RUN_DIR/diff-fetch.json")"
else
    record_fail "empty.category" "no run dir / review-decision.json (run_dir='$RUN_DIR')"
fi

echo "=== 1c. local size ceiling on a SUCCESSFUL fetch (gm-l0q35u) ==="
# The 406 guard keys on GitHub's ERROR RESPONSE. A diff that SUCCEEDS was never
# size-checked, so gascity#5255 assembled a 4.36 MB prompt and burned 188 runs
# at completed_count=0 (all three models failing on the input, every time).

# --- fetch SUCCEEDS over the line ceiling -> terminal skip-too-large ----------
res="$(run_review_pr ok_huge)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
assert_eq "ceiling_lines.exit_zero" "0" "$rc"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/review-decision.json" ]]; then
    assert_eq "ceiling_lines.category" "skip-too-large" \
        "$(jq -r '.category' "$RUN_DIR/review-decision.json")"
    assert_eq "ceiling_lines.skipped_reason" "too-large" \
        "$(jq -r '.skipped_reason' "$RUN_DIR/review-decision.json")"
    assert_eq "ceiling_lines.fetch_status" "too_large" \
        "$(jq -r '.status' "$RUN_DIR/diff-fetch.json")"
    # The reason must name the ceiling, not GitHub — this did not come from a 406.
    if jq -r '.reason' "$RUN_DIR/diff-fetch.json" | grep -q "GC_MPR_MAX_DIFF_LINES"; then
        record_pass "ceiling_lines.reason_names_knob"
    else
        record_fail "ceiling_lines.reason_names_knob" \
            "reason was '$(jq -r '.reason' "$RUN_DIR/diff-fetch.json")'"
    fi
    # THE POINT OF THE FIX: no ensemble was spent on an unreviewable prompt.
    assert_eq "ceiling_lines.no_ensemble" "absent" \
        "$([[ -f "$RUN_DIR/ensemble-status.json" ]] && echo present || echo absent)"
    assert_eq "ceiling_lines.no_intake_input" "absent" \
        "$([[ -f "$RUN_DIR/intake-input.md" ]] && echo present || echo absent)"
else
    record_fail "ceiling_lines.category" "no run dir / review-decision.json (run_dir='$RUN_DIR')"
fi

# --- 406, then a local fallback that returns an OVERSIZED diff ---------------
# This is the placement guard. The too_large branch resets DIFF_FETCH_STATUS to
# "ok" on fallback success, so a ceiling checked BEFORE the fallback would be
# silently undone and this case would spend the ensemble anyway.
res="$(run_review_pr too_large 17000 ok huge)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
assert_eq "ceiling_after_fallback.exit_zero" "0" "$rc"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/review-decision.json" ]]; then
    assert_eq "ceiling_after_fallback.category" "skip-too-large" \
        "$(jq -r '.category' "$RUN_DIR/review-decision.json")"
    assert_eq "ceiling_after_fallback.no_ensemble" "absent" \
        "$([[ -f "$RUN_DIR/ensemble-status.json" ]] && echo present || echo absent)"
    # Provenance must survive: we still record that this arrived via the fallback.
    assert_eq "ceiling_after_fallback.source" "local_git_fallback" \
        "$(jq -r '.source' "$RUN_DIR/diff-fetch.json")"
else
    record_fail "ceiling_after_fallback.category" "no run dir / review-decision.json (run_dir='$RUN_DIR')"
fi

# --- BYTE ceiling fires independently of the line ceiling -------------------
# A minified or generated blob is FEW LINES and still unreviewable. ok_wide is
# 4 lines / ~50 KB: far under the 20000-line default, so ONLY the byte ceiling
# can catch it. reason_names_knob below asserts GC_MPR_MAX_DIFF_BYTES rather
# than _LINES, which is what proves the two dimensions are independent and not
# the line branch firing by accident.
res="$(CEIL_BYTES=10000 run_review_pr ok_wide)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/review-decision.json" ]]; then
    assert_eq "ceiling_bytes.category" "skip-too-large" \
        "$(jq -r '.category' "$RUN_DIR/review-decision.json")"
    if jq -r '.reason' "$RUN_DIR/diff-fetch.json" | grep -q "GC_MPR_MAX_DIFF_BYTES"; then
        record_pass "ceiling_bytes.reason_names_knob"
    else
        record_fail "ceiling_bytes.reason_names_knob" \
            "reason was '$(jq -r '.reason' "$RUN_DIR/diff-fetch.json")'"
    fi
else
    record_fail "ceiling_bytes.category" "no run dir / review-decision.json (run_dir='$RUN_DIR')"
fi

# --- THE DEFAULT byte ceiling is the MEASURED one, not the old 2 MB ---------
# Pins the correction, behaviourally rather than by reading the constant: a
# ~1.2 MB / 4-line diff with NO overrides must skip. Under the original 2000000
# default it would have sailed through into the ensemble, and the 1M-2M band is
# 314 runs at a 0% usable rate on this host — pure spend. If someone raises the
# default back, this goes red.
res="$(FAKE_WIDE_BYTES=1200000 run_review_pr ok_wide)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/diff-fetch.json" ]]; then
    assert_eq "default_byte_ceiling.fetch_status" "too_large" \
        "$(jq -r '.status' "$RUN_DIR/diff-fetch.json")"
    assert_eq "default_byte_ceiling.category" "skip-too-large" \
        "$(jq -r '.category' "$RUN_DIR/review-decision.json" 2>/dev/null)"
    assert_eq "default_byte_ceiling.no_ensemble" "absent" \
        "$([[ -f "$RUN_DIR/ensemble-status.json" ]] && echo present || echo absent)"
else
    record_fail "default_byte_ceiling.fetch_status" "no run dir / diff-fetch.json (run_dir='$RUN_DIR')"
fi

# --- REGRESSION: an under-ceiling diff is untouched -------------------------
res="$(run_review_pr ok)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/diff-fetch.json" ]]; then
    assert_eq "under_ceiling.fetch_status" "ok" \
        "$(jq -r '.status' "$RUN_DIR/diff-fetch.json")"
    assert_eq "under_ceiling.category" "intake-only" \
        "$(jq -r '.category' "$RUN_DIR/review-decision.json" 2>/dev/null)"
else
    record_fail "under_ceiling.fetch_status" "no run dir / diff-fetch.json (run_dir='$RUN_DIR')"
fi

# --- ESCAPE HATCH: ceilings set to 0 disable the check ----------------------
# An operator must be able to force a review of a giant diff on purpose.
res="$(CEIL_LINES=0 CEIL_BYTES=0 run_review_pr ok_huge)"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
if [[ -n "$RUN_DIR" && -f "$RUN_DIR/diff-fetch.json" ]]; then
    assert_eq "ceiling_disabled.fetch_status" "ok" \
        "$(jq -r '.status' "$RUN_DIR/diff-fetch.json")"
    assert_eq "ceiling_disabled.not_skipped" "intake-only" \
        "$(jq -r '.category' "$RUN_DIR/review-decision.json" 2>/dev/null)"
else
    record_fail "ceiling_disabled.fetch_status" "no run dir / diff-fetch.json (run_dir='$RUN_DIR')"
fi

echo "=== 1b. empty-packet gate (gm-vnoucw) ==="
# An empty/missing packet must yield blocked-on-data BEFORE the ensemble — never
# a substantive verdict — whether the metadata fetch failed or returned empty.
for meta in fetch_fail empty; do
    res="$(run_review_pr ok 17000 "$meta")"; rc="${res%%|*}"; RUN_DIR="${res#*|}"
    assert_eq "packet.$meta.exit_75" "75" "$rc"
    if [[ -n "$RUN_DIR" && -f "$RUN_DIR/runner-status.json" ]]; then
        assert_eq "packet.$meta.outcome_kind" "blocked" \
            "$(jq -r '.outcome.kind' "$RUN_DIR/runner-status.json")"
        assert_eq "packet.$meta.outcome_status" "empty_packet" \
            "$(jq -r '.outcome.status' "$RUN_DIR/runner-status.json")"
        # never fabricate a decision, never run a model on emptiness
        assert_eq "packet.$meta.no_decision" "absent" \
            "$([[ -f "$RUN_DIR/review-decision.json" ]] && echo present || echo absent)"
        assert_eq "packet.$meta.no_intake" "0" \
            "$(find "$RUN_DIR/intake" -type f 2>/dev/null | wc -l | tr -d ' ')"
    else
        record_fail "packet.$meta.outcome" "no run dir / runner-status.json (run_dir='$RUN_DIR')"
    fi
done

echo "=== 2. publish-review.sh accepts skip-too-large as a no-op ==="
PUB_RUN="$WORK/pubrun"; mkdir -p "$PUB_RUN"
echo '{"number":1655}' > "$PUB_RUN/metadata.json"   # no gh-review-body.md on purpose
pub_out="$(PATH="$GH_BIN_DIR:$PATH" bash "$PUBLISH" --run-dir "$PUB_RUN" --category skip-too-large 2>&1)"; pub_rc=$?
assert_eq "publish.skip_too_large.exit_zero" "0" "$pub_rc"
if grep -q "no-op" <<<"$pub_out"; then record_pass "publish.skip_too_large.message"
else record_fail "publish.skip_too_large.message" "expected a no-op message, got: $pub_out"; fi
# An unknown category must still be rejected.
echo '{"number":1}' > "$PUB_RUN/metadata.json"
PATH="$GH_BIN_DIR:$PATH" bash "$PUBLISH" --run-dir "$PUB_RUN" --category bogus >/dev/null 2>&1
assert_eq "publish.bogus.rejected" "2" "$?"

echo "=== 3. order-review-queue.py backoff / dead-letter / state ==="
python3 - "$SCRIPT" <<'PY'
import importlib.util, pathlib, sys, json, tempfile, atexit, shutil

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

fails = 0
def check(name, cond, detail=""):
    global fails
    if cond:
        print(f"  ok   {name}")
    else:
        print(f"  FAIL {name} — {detail}")
        fails += 1

# --- backoff curve: 1h, 2h, 4h, 8h, 16h, then capped at 24h ---
check("backoff.curve",
      [m.backoff_seconds(n) for n in range(1, 7)] == [3600, 7200, 14400, 28800, 57600, 86400],
      str([m.backoff_seconds(n) for n in range(1, 7)]))

# --- record_failed_attempt: increments on same head, resets on new head ---
state = {"prs": {}}
pr = {"number": 1655, "url": "u", "headRefOid": "sha-A", "mergeable": "UNKNOWN"}
crossed = [m.record_failed_attempt(state, "r/x", pr, 75, "", now=1000.0 + i) for i in range(5)]
entry = state["prs"]["r/x#1655"]
check("rfa.attempts_increment", entry["attempt_count"] == 5, str(entry["attempt_count"]))
check("rfa.last_status_failed", entry["last_status"] == "failed", entry["last_status"])
check("rfa.dead_lettered_at_max", entry["dead_lettered"] is True, str(entry["dead_lettered"]))
check("rfa.crossed_once", crossed == [False, False, False, False, True], str(crossed))
# a new head resets the counter
m.record_failed_attempt(state, "r/x", {"number": 1655, "url": "u", "headRefOid": "sha-B"}, 75, "", now=2000.0)
check("rfa.new_head_resets", state["prs"]["r/x#1655"]["attempt_count"] == 1,
      str(state["prs"]["r/x#1655"]["attempt_count"]))

# --- first_due_pr: backoff window + dead-letter + head-change semantics ---
m.repos_from_env = lambda: ["r/x"]
m.maintainer_login = lambda: ""
def mk(sha="sha-A", mergeable="MERGEABLE"):
    return [{"number": 1655, "url": "u", "headRefOid": sha, "isDraft": False,
             "author": {"login": "c"}, "baseRefName": "main", "headRefName": "f",
             "mergeable": mergeable, "reviewRequests": []}]

# failed 1 attempt, 30 min ago, same head → within 1h backoff → NOT due
m.fetch_open_prs = lambda repo: mk("sha-A")
st = {"prs": {"r/x#1655": {"head_sha": "sha-A", "last_status": "failed",
                           "attempt_count": 1, "last_attempt_ts": 0.0}}}
check("fdp.within_backoff_not_due", m.first_due_pr(st, now=1800.0) is None, "should be None")
# same, 2h later → backoff (1h) elapsed → due
check("fdp.after_backoff_due", m.first_due_pr(st, now=7200.0) is not None, "should be due")
# dead-lettered, same head → NOT due
st2 = {"prs": {"r/x#1655": {"head_sha": "sha-A", "last_status": "failed",
                            "attempt_count": 5, "dead_lettered": True, "last_attempt_ts": 0.0}}}
check("fdp.dead_letter_not_due", m.first_due_pr(st2, now=10**9) is None, "should be None")
# dead-lettered but head CHANGED → due again (force-push retried)
m.fetch_open_prs = lambda repo: mk("sha-NEW")
check("fdp.new_head_overrides_dead_letter", m.first_due_pr(st2, now=10**9) is not None, "should be due")
# terminal processed entry, same head → NOT due
m.fetch_open_prs = lambda repo: mk("sha-A")
st3 = {"prs": {"r/x#1655": {"head_sha": "sha-A", "last_status": "processed"}}}
check("fdp.processed_not_due", m.first_due_pr(st3, now=10**9) is None, "should be None")

# --- first_due_pr: CONFLICTING short-circuits before any spend (gm-hz4tn9) ---
# gastownhall/gascity#4801 burned 5 run-pr spends on a head GitHub already
# reported CONFLICTING before the queue finally dead-lettered it. mergeable is
# refetched every tick (fetch_open_prs), so checking it here is free.
m.fetch_open_prs = lambda repo: mk(mergeable="CONFLICTING")
check("fdp.conflicting_not_due_fresh", m.first_due_pr({"prs": {}}, now=10**9) is None,
      "a brand-new CONFLICTING head must not be spent on")
# the caveat: UNKNOWN means "GitHub hasn't computed it yet", not "conflicted" —
# must stay spendable or every fresh PR would starve for a tick.
m.fetch_open_prs = lambda repo: mk(mergeable="UNKNOWN")
check("fdp.unknown_still_due", m.first_due_pr({"prs": {}}, now=10**9) is not None,
      "UNKNOWN (not yet computed by GitHub) must remain spendable")
# retry_due is a SECOND path to a spend — a still-CONFLICTING head must not be
# re-spent through it either just because its backoff window elapsed.
m.fetch_open_prs = lambda repo: mk(mergeable="CONFLICTING")
st_retry = {"prs": {"r/x#1655": {"head_sha": "sha-A", "last_status": "failed",
                                  "attempt_count": 1, "last_attempt_ts": 0.0}}}
check("fdp.conflicting_not_due_after_backoff", m.first_due_pr(st_retry, now=7200.0) is None,
      "a still-CONFLICTING retry must not be re-spent after backoff elapses")

# --- process_one: a nonzero run-pr exit RECORDS state (no more silent re-queue) ---
tmp = tempfile.mkdtemp()
atexit.register(shutil.rmtree, tmp, True)  # mkdtemp names are tmpXXXX (no dot) and escape the /tmp/tmp.* sweep
m.STATE_DIR = pathlib.Path(tmp)
m.STATE_FILE = m.STATE_DIR / "state.json"
# gm-ub41r0: save_state() now takes a separate lock file (STATE_LOCK_FILE),
# resolved as a bare module global exactly like STATE_FILE is — so it is
# just as import-time-frozen and just as much in need of a redirect here.
# Miss this and _locked() tries to open a lock file under the ORIGINAL
# (non-tmp) STATE_DIR, which does not exist under this test's tmpdir:
# FileNotFoundError. The same applies to any FUTURE *_LOCK_FILE or other
# STATE_DIR-derived constant order-review-queue.py grows — mirror it here.
m.STATE_LOCK_FILE = m.STATE_DIR / "order-queue-state.lock"
class _R:  # fake CompletedProcess
    def __init__(self, rc): self.returncode = rc; self.stdout = ""; self.stderr = ""
m.subprocess.run = lambda *a, **k: _R(1)
st4 = {"prs": {}}
pr4 = {"number": 1655, "url": "u", "headRefOid": "sha-A", "mergeable": "UNKNOWN"}
rc = m.process_one("r/x", pr4, st4)
persisted = json.loads(m.STATE_FILE.read_text())["prs"].get("r/x#1655", {})
check("process_one.propagates_rc", rc == 1, str(rc))
check("process_one.records_failure", persisted.get("last_status") == "failed", str(persisted))
check("process_one.persists_attempt", persisted.get("attempt_count") == 1, str(persisted.get("attempt_count")))
# the recorded head means first_due_pr won't immediately re-pick it
m.fetch_open_prs = lambda repo: mk("sha-A")
check("process_one.no_immediate_requeue", m.first_due_pr(st4, now=1.0) is None, "should be None right after failure")

sys.exit(1 if fails else 0)
PY
qrc=$?
if [[ "$qrc" -eq 0 ]]; then record_pass "queue.python_suite"
else record_fail "queue.python_suite" "see FAIL lines above"; fi

echo
echo "test-large-diff: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
