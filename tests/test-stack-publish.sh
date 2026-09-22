#!/usr/bin/env bash
#
# test-stack-publish.sh — orchestration tests for commands/stack-publish.sh
# (gm-b2hf31 phase 3a). Fakes `gh` for the live state probe and stubs
# `publish-review` via GC_MPR_PUBLISH_REVIEW_CMD so we exercise the walker
# without touching the network or running the real publish path.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
CMD="$PACK_DIR/commands/stack-publish.sh"
LIB="$PACK_DIR/scripts/stack-synthesis-lib.py"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

assert_file_exists() {
    local name="$1" path="$2"
    if [[ -f "$path" ]]; then record_pass "$name"; else record_fail "$name" "missing: $path"; fi
}

assert_eq() {
    local name="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then record_pass "$name"; else record_fail "$name" "got='$got' want='$want'"; fi
}

assert_contains() {
    local name="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        record_pass "$name"
    else
        record_fail "$name" "string '$needle' not in '$haystack'"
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

# ---------------- common environment ----------------

# Each scenario gets a fresh TMP so cache files / state / stubs don't leak.
make_env() {
    local tmp="$1"
    mkdir -p "$tmp/state" "$tmp/artifacts" "$tmp/bin" "$tmp/stub-results"

    # Fake gh: minimal surface (pr list, pr view, pr edit).
    cat > "$tmp/bin/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
    pr)
        case "\${2:-}" in
            list)
                cat "$tmp/pr-list.json"
                ;;
            view)
                # Args: pr view -R <repo> <num> --json mergeable --jq '.mergeable'
                pr=""
                for arg in "\$@"; do
                    if [[ "\$arg" =~ ^[0-9]+\$ ]]; then pr="\$arg"; fi
                done
                # Look up mergeable from the live override file if present,
                # otherwise from pr-list.json.
                live_file="$tmp/mergeable-live.json"
                if [[ -f "\$live_file" ]] && jq -e ".\\"\$pr\\"" "\$live_file" >/dev/null 2>&1; then
                    val="\$(jq -r ".\\"\$pr\\"" "\$live_file")"
                else
                    val="\$(jq -r ".[] | select(.number == \$pr) | .mergeable" "$tmp/pr-list.json")"
                fi
                echo "\$val"
                ;;
            edit)
                # Record the retarget for assertion: pr edit -R <repo> <pr> --base <base>
                pr=""; new_base=""
                while [[ \$# -gt 0 ]]; do
                    case "\$1" in
                        --base) new_base="\$2"; shift 2 ;;
                        *)
                            [[ "\$1" =~ ^[0-9]+\$ ]] && pr="\$1"
                            shift ;;
                    esac
                done
                echo "\$pr \$new_base" >> "$tmp/gh-edits.log"
                ;;
            *)
                echo "fake gh: unsupported pr subcommand \$2" >&2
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
    chmod +x "$tmp/bin/gh"
}

# Stub publish-review: respects --run-dir + --category + --dry-run. Writes a
# canned publish-result.json into the run dir per scenario instructions
# (planted ahead of the call as <run_dir>/canned-publish-result.json).
write_publish_stub() {
    local tmp="$1"
    cat > "$tmp/bin/publish-stub.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
RUN_DIR=""
CAT=""
DRY="false"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --run-dir) RUN_DIR="$2"; shift 2 ;;
        --category) CAT="$2"; shift 2 ;;
        --dry-run) DRY="true"; shift ;;
        --body-file|--superseded-by) shift 2 ;;
        --no-merge) shift ;;
        *) shift ;;
    esac
done
[[ -d "$RUN_DIR" ]] || { echo "stub: run-dir missing: $RUN_DIR" >&2; exit 2; }
canned="$RUN_DIR/canned-publish-result.json"
out="$RUN_DIR/publish-result.json"
if [[ -f "$canned" ]]; then
    cp "$canned" "$out"
else
    # Default: behave like publish-review --dry-run. jq uses if/then/else for
    # conditionals — `?` is the error-suppression operator, NOT a ternary.
    jq -n --arg c "$CAT" --arg d "$DRY" '{
        dry_run: ($d == "true"),
        category: $c,
        status: (if $d == "true" then "dry_run" else "published" end),
        merged: false
    }' > "$out"
fi
echo "$out"
STUB
    chmod +x "$tmp/bin/publish-stub.sh"
}

# Plant a run_dir for a PR (mirrors stack-review.sh's outputs).
plant_run_dir() {
    local tmp="$1" repo="$2" pr="$3" head_oid="$4"
    local owner="${repo%%/*}" name="${repo#*/}"
    local rd="$tmp/artifacts/${owner}-${name}/pr-${pr}/runs/20260523T000000Z"
    mkdir -p "$rd/intake"
    echo "{\"headRefOid\": \"$head_oid\", \"number\": $pr}" > "$rd/metadata.json"
    echo "stub body" > "$rd/gh-review-body.md"
    echo "$rd"
}

# Plant a cache file that mirrors stack-review.sh's output shape. The
# members file MAY include run_dir per-member (the cache embeds it in
# _meta.members), but the stack-synthesis-lib's `key` subcommand
# constructs StackMember(**item) which rejects unknown fields — so we
# strip run_dir before computing the cache key, matching what
# stack-review.sh does (it calls `LIB key` with the basic stack-derived
# members and folds run_dir in via jq AFTER).
plant_cache() {
    local tmp="$1" repo="$2" stack_id="$3" members_jsonl="$4" per_pr_jsonl="$5"
    local members_for_key
    members_for_key="$tmp/members-for-key.json"
    jq -c '[.[] | del(.run_dir)]' "$members_jsonl" > "$members_for_key"
    local key
    key="$(python3 "$LIB" key --repo "$repo" --stack-id "$stack_id" --members "$members_for_key")"
    local cp
    cp="$(python3 "$LIB" --state-root "$tmp/state" path --repo "$repo" --stack-id "$stack_id" --key "$key")"
    mkdir -p "$(dirname "$cp")"
    jq -n \
        --arg repo "$repo" \
        --argjson stack_id "$stack_id" \
        --arg key "$key" \
        --slurpfile members "$members_jsonl" \
        --slurpfile per_pr "$per_pr_jsonl" \
        '{
            stack_category: ($per_pr[0] | to_entries | .[0].value.category // "auto-merge"),
            confidence: "high",
            per_pr: $per_pr[0],
            _meta: {
                created_at: "2026-05-23T00:00:00Z",
                cache_key: $key,
                repo: $repo,
                stack_id: $stack_id,
                synthesis_model: "fake",
                members: $members[0]
            }
        }' > "$cp"
    echo "$cp"
}

# ---------------- scenario: happy path linear stack, both auto-merge ----------------

scenario_happy_path() {
    echo "-- scenario: happy_path (both auto-merge, both merge) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-happy.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 100, "title": "feat: A", "url": "https://github.com/$REPO/pull/100", "author": {"login": "alice"}, "baseRefName": "main", "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 101, "title": "feat: B", "url": "https://github.com/$REPO/pull/101", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_100="$(plant_run_dir "$TMP" "$REPO" 100 "oid-a")"
    rd_101="$(plant_run_dir "$TMP" "$REPO" 101 "oid-b")"

    # Canned publish results: both merged.
    cat > "$rd_100/canned-publish-result.json" <<JSON
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON
    cat > "$rd_101/canned-publish-result.json" <<JSON
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON

    members_jsonl="$TMP/members.jsonl"
    jq -nc \
        --arg rd100 "$rd_100" --arg rd101 "$rd_101" \
        '[
            {number: 100, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "feat: A", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd100},
            {number: 101, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "feat: B", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd101}
        ]' > "$members_jsonl"

    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"100":{"category":"auto-merge","source":"per-pr"},"101":{"category":"auto-merge","source":"per-pr"}}' > "$per_pr_jsonl"

    cache_path="$(plant_cache "$TMP" "$REPO" 100 "$members_jsonl" "$per_pr_jsonl")"

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"
    export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1
    export GC_MPR_STACK_PUBLISH_ENABLED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 100 --repo "$REPO" 2>"$TMP/stderr.log")"
    rc=$?

    if [[ "$rc" -ne 0 ]]; then
        cat "$TMP/stderr.log" >&2
        record_fail "happy.exit_code" "exit=$rc"
    else
        record_pass "happy.exit_code"
    fi
    assert_file_exists "happy.result_file" "$result_path"
    if [[ -f "$result_path" ]]; then
        assert_eq "happy.outcome"      "$(jq -r '.outcome' "$result_path")"       "walked"
        assert_eq "happy.merged_count" "$(jq -r '.merged_count' "$result_path")"  "2"
        assert_eq "happy.held_count"   "$(jq -r '.held_count' "$result_path")"    "0"
        assert_eq "happy.member_count" "$(jq -r '.members | length' "$result_path")" "2"
        assert_eq "happy.dry_run"      "$(jq -r '.dry_run' "$result_path")"       "false"
        assert_eq "happy.m0.merged"    "$(jq -r '.members[0].merged' "$result_path")" "true"
        assert_eq "happy.m1.merged"    "$(jq -r '.members[1].merged' "$result_path")" "true"
        assert_eq "happy.m1.held"      "$(jq -r '.members[1].held' "$result_path")"   "false"
    fi
    # Retarget side effect: after #100 merges, #101's base should have been
    # rewritten from feat/a -> main. Verify against the recorded log.
    if [[ -f "$TMP/gh-edits.log" ]]; then
        last_edit="$(tail -n1 "$TMP/gh-edits.log")"
        assert_eq "happy.retarget_101_to_main" "$last_edit" "101 main"
    else
        record_fail "happy.retarget_101_to_main" "no gh-edits.log produced"
    fi

    # No leakage between scenarios — clear env we set.
    unset GC_MPR_STACK_PUBLISH_ENABLED GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: bottom merges, top is request-changes ----------------

scenario_top_request_changes() {
    echo "-- scenario: top_request_changes (bottom merges, top holds) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-rc.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 200, "title": "feat: A", "url": "https://github.com/$REPO/pull/200", "author": {"login": "alice"}, "baseRefName": "main", "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 201, "title": "feat: B (rough)", "url": "https://github.com/$REPO/pull/201", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_200="$(plant_run_dir "$TMP" "$REPO" 200 "oid-a")"
    rd_201="$(plant_run_dir "$TMP" "$REPO" 201 "oid-b")"

    cat > "$rd_200/canned-publish-result.json" <<JSON
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON
    # 201 is request-changes — the walker should refuse to even invoke
    # publish (we hold instead). The canned file is unused here.

    members_jsonl="$TMP/members.jsonl"
    jq -nc \
        --arg rd200 "$rd_200" --arg rd201 "$rd_201" \
        '[
            {number: 200, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "feat: A",          author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd200},
            {number: 201, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "feat: B (rough)",  author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd201}
        ]' > "$members_jsonl"

    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"200":{"category":"auto-merge"},"201":{"category":"request-changes"}}' > "$per_pr_jsonl"

    cache_path="$(plant_cache "$TMP" "$REPO" 200 "$members_jsonl" "$per_pr_jsonl")"

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1; export GC_MPR_STACK_PUBLISH_ENABLED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 200 --repo "$REPO" 2>"$TMP/stderr.log")"
    rc=$?

    if [[ "$rc" -ne 0 ]]; then
        cat "$TMP/stderr.log" >&2
        record_fail "top_rc.exit_code" "exit=$rc"
    else
        record_pass "top_rc.exit_code"
    fi
    if [[ -f "$result_path" ]]; then
        assert_eq "top_rc.outcome"      "$(jq -r '.outcome' "$result_path")"      "stopped"
        assert_eq "top_rc.merged_count" "$(jq -r '.merged_count' "$result_path")" "1"
        assert_eq "top_rc.held_count"   "$(jq -r '.held_count' "$result_path")"   "1"
        assert_eq "top_rc.m0.merged"    "$(jq -r '.members[0].merged' "$result_path")" "true"
        assert_eq "top_rc.m1.held"      "$(jq -r '.members[1].held' "$result_path")"   "true"
        stop_reason="$(jq -r '.stop_reason' "$result_path")"
        assert_contains "top_rc.stop_reason_mentions_201"      "$stop_reason" "#201"
        assert_contains "top_rc.stop_reason_mentions_category" "$stop_reason" "request-changes"
    fi

    unset GC_MPR_STACK_PUBLISH_ENABLED GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: bottom is CONFLICTING ----------------

scenario_bottom_conflicting() {
    echo "-- scenario: bottom_conflicting --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-conflict.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 300, "title": "feat: A", "url": "https://github.com/$REPO/pull/300", "author": {"login": "alice"}, "baseRefName": "main", "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "CONFLICTING"},
  {"number": 301, "title": "feat: B", "url": "https://github.com/$REPO/pull/301", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_300="$(plant_run_dir "$TMP" "$REPO" 300 "oid-a")"
    rd_301="$(plant_run_dir "$TMP" "$REPO" 301 "oid-b")"
    # Canned publish-result for the CONFLICTING member — publish-review was
    # invoked (to post the approval body) but did not merge.
    cat > "$rd_300/canned-publish-result.json" <<JSON
{"dry_run": false, "status": "blocked_on_rebase", "merged": false, "category": "auto-merge", "mergeable": "CONFLICTING"}
JSON

    members_jsonl="$TMP/members.jsonl"
    jq -nc \
        --arg rd300 "$rd_300" --arg rd301 "$rd_301" \
        '[
            {number: 300, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "feat: A", author_login: "alice", mergeable: "CONFLICTING", run_dir: $rd300},
            {number: 301, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "feat: B", author_login: "alice", mergeable: "MERGEABLE",   run_dir: $rd301}
        ]' > "$members_jsonl"

    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"300":{"category":"auto-merge"},"301":{"category":"auto-merge"}}' > "$per_pr_jsonl"

    cache_path="$(plant_cache "$TMP" "$REPO" 300 "$members_jsonl" "$per_pr_jsonl")"

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1; export GC_MPR_STACK_PUBLISH_ENABLED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 300 --repo "$REPO" 2>"$TMP/stderr.log")"
    rc=$?
    assert_eq "conflict.exit_code" "$rc" "0"
    if [[ -f "$result_path" ]]; then
        assert_eq "conflict.outcome"      "$(jq -r '.outcome' "$result_path")"      "stopped"
        assert_eq "conflict.merged_count" "$(jq -r '.merged_count' "$result_path")" "0"
        assert_eq "conflict.held_count"   "$(jq -r '.held_count' "$result_path")"   "2"
        # The conflicting bottom still records what publish-review reported.
        assert_eq "conflict.m0.publish_status" "$(jq -r '.members[0].publish_status' "$result_path")" "blocked_on_rebase"
        assert_eq "conflict.m0.mergeable"      "$(jq -r '.members[0].mergeable_at_publish' "$result_path")" "CONFLICTING"
        stop_reason="$(jq -r '.stop_reason' "$result_path")"
        assert_contains "conflict.stop_reason_mentions_300"        "$stop_reason" "#300"
        assert_contains "conflict.stop_reason_mentions_conflicting" "$stop_reason" "CONFLICTING"
    fi

    unset GC_MPR_STACK_PUBLISH_ENABLED GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: bottom merges but immediate-merge blocked, auto-queued ----------------

scenario_auto_merge_queued() {
    echo "-- scenario: auto_merge_queued (bottom approved + queued, top holds) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-queued.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 400, "title": "feat: A", "url": "https://github.com/$REPO/pull/400", "author": {"login": "alice"}, "baseRefName": "main",   "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 401, "title": "feat: B", "url": "https://github.com/$REPO/pull/401", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_400="$(plant_run_dir "$TMP" "$REPO" 400 "oid-a")"
    rd_401="$(plant_run_dir "$TMP" "$REPO" 401 "oid-b")"
    cat > "$rd_400/canned-publish-result.json" <<JSON
{"dry_run": false, "status": "auto_merge_queued", "merged": false, "category": "auto-merge"}
JSON

    members_jsonl="$TMP/members.jsonl"
    jq -nc --arg rd400 "$rd_400" --arg rd401 "$rd_401" \
        '[
            {number: 400, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "feat: A", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd400},
            {number: 401, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "feat: B", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd401}
        ]' > "$members_jsonl"

    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"400":{"category":"auto-merge"},"401":{"category":"auto-merge"}}' > "$per_pr_jsonl"
    plant_cache "$TMP" "$REPO" 400 "$members_jsonl" "$per_pr_jsonl" >/dev/null

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1; export GC_MPR_STACK_PUBLISH_ENABLED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 400 --repo "$REPO" 2>"$TMP/stderr.log")"
    rc=$?
    assert_eq "queued.exit_code" "$rc" "0"
    if [[ -f "$result_path" ]]; then
        assert_eq "queued.outcome"      "$(jq -r '.outcome' "$result_path")"      "stopped"
        assert_eq "queued.merged_count" "$(jq -r '.merged_count' "$result_path")" "0"
        assert_eq "queued.held_count"   "$(jq -r '.held_count' "$result_path")"   "2"
        assert_eq "queued.m0.publish_status" "$(jq -r '.members[0].publish_status' "$result_path")" "auto_merge_queued"
        assert_eq "queued.m0.held"      "$(jq -r '.members[0].held' "$result_path")" "true"
    fi
    unset GC_MPR_STACK_PUBLISH_ENABLED GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: gate not set blocks live invocation ----------------

scenario_gate_off() {
    echo "-- scenario: gate_off (no GC_MPR_STACK_PUBLISH_ENABLED) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-gate.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<'JSON'
[{"number": 500, "title": "x", "url": "https://github.com/test-org/test-repo/pull/500", "author": {"login": "a"}, "baseRefName": "main", "headRefName": "x", "headRefOid": "oidx", "isDraft": false, "mergeable": "MERGEABLE"}]
JSON

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1
    unset GC_MPR_STACK_PUBLISH_ENABLED 2>/dev/null || true

    rc=0
    bash "$CMD" --pr 500 --repo "$REPO" >/dev/null 2>"$TMP/stderr.log" || rc=$?
    assert_eq "gate_off.exit_code" "$rc" "10"
    if grep -q "GC_MPR_STACK_PUBLISH_ENABLED=1" "$TMP/stderr.log"; then
        record_pass "gate_off.mentions_env_var"
    else
        record_fail "gate_off.mentions_env_var" "stderr did not mention the env var"
    fi
    unset ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: dry-run bypasses gate ----------------

scenario_dry_run_bypasses_gate() {
    echo "-- scenario: dry_run_bypasses_gate --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-dry.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 600, "title": "feat: A", "url": "https://github.com/$REPO/pull/600", "author": {"login": "alice"}, "baseRefName": "main",   "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 601, "title": "feat: B", "url": "https://github.com/$REPO/pull/601", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON
    rd_600="$(plant_run_dir "$TMP" "$REPO" 600 "oid-a")"
    rd_601="$(plant_run_dir "$TMP" "$REPO" 601 "oid-b")"
    members_jsonl="$TMP/members.jsonl"
    jq -nc --arg rd600 "$rd_600" --arg rd601 "$rd_601" \
        '[
            {number: 600, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "feat: A", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd600},
            {number: 601, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "feat: B", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd601}
        ]' > "$members_jsonl"
    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"600":{"category":"auto-merge"},"601":{"category":"auto-merge"}}' > "$per_pr_jsonl"
    plant_cache "$TMP" "$REPO" 600 "$members_jsonl" "$per_pr_jsonl" >/dev/null

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1
    unset GC_MPR_STACK_PUBLISH_ENABLED 2>/dev/null || true
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 600 --repo "$REPO" --dry-run 2>"$TMP/stderr.log")"
    rc=$?
    assert_eq "dry.exit_code" "$rc" "0"
    if [[ -f "$result_path" ]]; then
        assert_eq "dry.dry_run_flag"   "$(jq -r '.dry_run' "$result_path")"     "true"
        assert_eq "dry.outcome"        "$(jq -r '.outcome' "$result_path")"     "walked"
        assert_eq "dry.merged_count"   "$(jq -r '.merged_count' "$result_path")" "2"
    fi
    # Dry-run should NOT have invoked gh pr edit even if retargeting is on.
    if [[ -f "$TMP/gh-edits.log" ]]; then
        record_fail "dry.no_retarget_in_dry_run" "gh pr edit was invoked during dry-run"
    else
        record_pass "dry.no_retarget_in_dry_run"
    fi
    unset GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: standalone PR refused (size 1) ----------------

scenario_standalone() {
    echo "-- scenario: standalone --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-solo.XXXXXX)"
    make_env "$TMP"
    cat > "$TMP/pr-list.json" <<'JSON'
[{"number": 700, "title": "solo", "url": "https://github.com/test-org/test-repo/pull/700", "author": {"login": "a"}, "baseRefName": "main", "headRefName": "solo", "headRefOid": "oidsolo", "isDraft": false, "mergeable": "MERGEABLE"}]
JSON
    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1; export GC_MPR_STACK_PUBLISH_ENABLED=1
    rc=0
    bash "$CMD" --pr 700 --repo "test-org/test-repo" >/dev/null 2>"$TMP/stderr.log" || rc=$?
    assert_eq "solo.exit_code" "$rc" "5"
    unset GC_MPR_STACK_PUBLISH_ENABLED ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: PR not in open set ----------------

scenario_unknown_pr() {
    echo "-- scenario: unknown_pr --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-unk.XXXXXX)"
    make_env "$TMP"
    cat > "$TMP/pr-list.json" <<'JSON'
[{"number": 800, "title": "x", "url": "https://github.com/test-org/test-repo/pull/800", "author": {"login": "a"}, "baseRefName": "main", "headRefName": "x", "headRefOid": "oidx", "isDraft": false, "mergeable": "MERGEABLE"}]
JSON
    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1; export GC_MPR_STACK_PUBLISH_ENABLED=1
    rc=0
    bash "$CMD" --pr 9999 --repo "test-org/test-repo" >/dev/null 2>"$TMP/stderr.log" || rc=$?
    assert_eq "unknown.exit_code" "$rc" "4"
    unset GC_MPR_STACK_PUBLISH_ENABLED ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: cache miss auto-triggers stack-review ----------------

scenario_cache_miss_auto_review() {
    echo "-- scenario: cache_miss_auto_review --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-review.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 900, "title": "feat: A", "url": "https://github.com/$REPO/pull/900", "author": {"login": "alice"}, "baseRefName": "main",   "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 901, "title": "feat: B", "url": "https://github.com/$REPO/pull/901", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_900="$(plant_run_dir "$TMP" "$REPO" 900 "oid-a")"
    rd_901="$(plant_run_dir "$TMP" "$REPO" 901 "oid-b")"
    cat > "$rd_900/canned-publish-result.json" <<JSON
{"dry_run": true, "status": "dry_run", "merged": false, "category": "auto-merge"}
JSON
    cat > "$rd_901/canned-publish-result.json" <<JSON
{"dry_run": true, "status": "dry_run", "merged": false, "category": "auto-merge"}
JSON

    members_jsonl="$TMP/members.jsonl"
    jq -nc --arg rd900 "$rd_900" --arg rd901 "$rd_901" \
        '[
            {number: 900, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "feat: A", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd900},
            {number: 901, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "feat: B", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd901}
        ]' > "$members_jsonl"
    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"900":{"category":"auto-merge"},"901":{"category":"auto-merge"}}' > "$per_pr_jsonl"

    # DO NOT plant_cache yet — we want the auto-trigger to fire. Compute the
    # path so we can write the cache from the stubbed stack-review. Same
    # run_dir-strip rule as plant_cache: StackMember rejects unknown fields.
    members_for_key="$TMP/cm-members-for-key.json"
    jq -c '[.[] | del(.run_dir)]' "$members_jsonl" > "$members_for_key"
    key="$(python3 "$LIB" key --repo "$REPO" --stack-id 900 --members "$members_for_key")"
    cache_path="$(python3 "$LIB" --state-root "$TMP/state" path --repo "$REPO" --stack-id 900 --key "$key")"

    # Stub stack-review: writes the cache and exits 0.
    cat > "$TMP/bin/stack-review-stub.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "$(dirname "$cache_path")"
jq -n --slurpfile members "$members_jsonl" --slurpfile per_pr "$per_pr_jsonl" \\
    --arg key "$key" --arg repo "$REPO" --argjson stack_id 900 \\
    '{
        stack_category: "auto-merge",
        confidence: "high",
        per_pr: \$per_pr[0],
        _meta: {
            created_at: "2026-05-23T00:00:00Z",
            cache_key: \$key,
            repo: \$repo,
            stack_id: \$stack_id,
            synthesis_model: "stub",
            members: \$members[0]
        }
    }' > "$cache_path"
echo "$cache_path"
EOF
    chmod +x "$TMP/bin/stack-review-stub.sh"

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"
    export GC_MPR_STACK_REVIEW_CMD="$TMP/bin/stack-review-stub.sh"

    # Use --dry-run so we don't need the gate flag.
    result_path="$(bash "$CMD" --pr 900 --repo "$REPO" --dry-run 2>"$TMP/stderr.log")"
    rc=$?
    assert_eq "cache_miss.exit_code" "$rc" "0"
    if grep -q "auto-invoking stack-review" "$TMP/stderr.log"; then
        record_pass "cache_miss.auto_trigger_message"
    else
        record_fail "cache_miss.auto_trigger_message" "expected auto-invoking message in stderr"
    fi
    assert_file_exists "cache_miss.cache_written_by_stub" "$cache_path"
    assert_file_exists "cache_miss.result_file"           "$result_path"
    unset GC_MPR_PUBLISH_REVIEW_CMD GC_MPR_STACK_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: branching diamond (positive) ----------------
# gm-b2hf31 phase 3c part-2. Tree-shaped stack: bottom (#1100) has TWO
# children (#1101, #1102) — both auto-merge, both should merge, both
# should be retargeted from feat/a → main after #1100 lands.
scenario_branching_diamond_all_merge() {
    echo "-- scenario: branching_diamond_all_merge (3c-2) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-diamond.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 1100, "title": "A bottom", "url": "https://github.com/$REPO/pull/1100", "author": {"login": "alice"}, "baseRefName": "main",    "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 1101, "title": "B on A",   "url": "https://github.com/$REPO/pull/1101", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 1102, "title": "C on A",   "url": "https://github.com/$REPO/pull/1102", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/c", "headRefOid": "oid-c", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_1100="$(plant_run_dir "$TMP" "$REPO" 1100 "oid-a")"
    rd_1101="$(plant_run_dir "$TMP" "$REPO" 1101 "oid-b")"
    rd_1102="$(plant_run_dir "$TMP" "$REPO" 1102 "oid-c")"
    cat > "$rd_1100/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON
    cat > "$rd_1101/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON
    cat > "$rd_1102/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON

    members_jsonl="$TMP/members.jsonl"
    jq -nc --arg rd0 "$rd_1100" --arg rd1 "$rd_1101" --arg rd2 "$rd_1102" \
        '[
            {number: 1100, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "A bottom", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd0},
            {number: 1101, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "B on A",   author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd1},
            {number: 1102, head_oid: "oid-c", position: 1, base_ref: "feat/a", head_ref: "feat/c", title: "C on A",   author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd2}
        ]' > "$members_jsonl"
    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"1100":{"category":"auto-merge"},"1101":{"category":"auto-merge"},"1102":{"category":"auto-merge"}}' > "$per_pr_jsonl"
    plant_cache "$TMP" "$REPO" 1100 "$members_jsonl" "$per_pr_jsonl" >/dev/null

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1; export GC_MPR_STACK_PUBLISH_ENABLED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 1100 --repo "$REPO" 2>"$TMP/stderr.log")"
    rc=$?
    if [[ "$rc" -ne 0 ]]; then
        cat "$TMP/stderr.log" >&2
        record_fail "diamond.exit_code" "exit=$rc"
    else
        record_pass "diamond.exit_code"
    fi
    if [[ -f "$result_path" ]]; then
        assert_eq "diamond.walk_shape"   "$(jq -r '.walk_shape' "$result_path")"  "tree"
        assert_eq "diamond.outcome"      "$(jq -r '.outcome' "$result_path")"     "walked"
        assert_eq "diamond.merged_count" "$(jq -r '.merged_count' "$result_path")" "3"
        assert_eq "diamond.held_count"   "$(jq -r '.held_count' "$result_path")"   "0"
        assert_eq "diamond.member_count" "$(jq -r '.members | length' "$result_path")" "3"
        # All three merged
        assert_eq "diamond.bottom.merged"    "$(jq -r '.members[] | select(.number == 1100) | .merged' "$result_path")" "true"
        assert_eq "diamond.left.merged"      "$(jq -r '.members[] | select(.number == 1101) | .merged' "$result_path")" "true"
        assert_eq "diamond.right.merged"     "$(jq -r '.members[] | select(.number == 1102) | .merged' "$result_path")" "true"
        # Parent pointers are correct: bottom has null, both children point at 1100
        assert_eq "diamond.bottom.parent"    "$(jq -r '.members[] | select(.number == 1100) | .parent_num' "$result_path")" "null"
        assert_eq "diamond.left.parent"      "$(jq -r '.members[] | select(.number == 1101) | .parent_num' "$result_path")" "1100"
        assert_eq "diamond.right.parent"     "$(jq -r '.members[] | select(.number == 1102) | .parent_num' "$result_path")" "1100"
    fi
    # Both children should have been retargeted from feat/a -> main after #1100 merged.
    if [[ -f "$TMP/gh-edits.log" ]]; then
        if grep -q "^1101 main$" "$TMP/gh-edits.log"; then
            record_pass "diamond.retarget_1101"
        else
            record_fail "diamond.retarget_1101" "no '1101 main' in gh-edits.log: $(cat "$TMP/gh-edits.log")"
        fi
        if grep -q "^1102 main$" "$TMP/gh-edits.log"; then
            record_pass "diamond.retarget_1102"
        else
            record_fail "diamond.retarget_1102" "no '1102 main' in gh-edits.log: $(cat "$TMP/gh-edits.log")"
        fi
    else
        record_fail "diamond.retarget_1101" "no gh-edits.log produced"
        record_fail "diamond.retarget_1102" "no gh-edits.log produced"
    fi

    unset GC_MPR_STACK_PUBLISH_ENABLED GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: branch hold isolated from sibling ----------------
# Tree: 1200 ← {1201 (request-changes), 1202 (auto-merge)}. 1200 should
# merge, 1201 should hold ALONE, 1202 should merge independently.
scenario_branch_hold_isolated() {
    echo "-- scenario: branch_hold_isolated (3c-2) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-isolated.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 1200, "title": "A bottom",       "url": "https://github.com/$REPO/pull/1200", "author": {"login": "alice"}, "baseRefName": "main",    "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 1201, "title": "B on A (rough)", "url": "https://github.com/$REPO/pull/1201", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 1202, "title": "C on A",         "url": "https://github.com/$REPO/pull/1202", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/c", "headRefOid": "oid-c", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_1200="$(plant_run_dir "$TMP" "$REPO" 1200 "oid-a")"
    rd_1201="$(plant_run_dir "$TMP" "$REPO" 1201 "oid-b")"
    rd_1202="$(plant_run_dir "$TMP" "$REPO" 1202 "oid-c")"
    cat > "$rd_1200/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON
    cat > "$rd_1202/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON
    # 1201 is request-changes — walker holds it without invoking publish.

    members_jsonl="$TMP/members.jsonl"
    jq -nc --arg rd0 "$rd_1200" --arg rd1 "$rd_1201" --arg rd2 "$rd_1202" \
        '[
            {number: 1200, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "A bottom",       author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd0},
            {number: 1201, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "B on A (rough)", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd1},
            {number: 1202, head_oid: "oid-c", position: 1, base_ref: "feat/a", head_ref: "feat/c", title: "C on A",         author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd2}
        ]' > "$members_jsonl"
    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"1200":{"category":"auto-merge"},"1201":{"category":"request-changes"},"1202":{"category":"auto-merge"}}' > "$per_pr_jsonl"
    plant_cache "$TMP" "$REPO" 1200 "$members_jsonl" "$per_pr_jsonl" >/dev/null

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1; export GC_MPR_STACK_PUBLISH_ENABLED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 1200 --repo "$REPO" 2>"$TMP/stderr.log")"
    rc=$?
    assert_eq "isolated.exit_code" "$rc" "0"
    if [[ -f "$result_path" ]]; then
        assert_eq "isolated.walk_shape"   "$(jq -r '.walk_shape' "$result_path")"  "tree"
        assert_eq "isolated.outcome"      "$(jq -r '.outcome' "$result_path")"     "stopped"
        assert_eq "isolated.merged_count" "$(jq -r '.merged_count' "$result_path")" "2"
        assert_eq "isolated.held_count"   "$(jq -r '.held_count' "$result_path")"   "1"
        # 1200 merges, 1201 holds (request-changes), 1202 merges INDEPENDENTLY
        assert_eq "isolated.bottom.merged" "$(jq -r '.members[] | select(.number == 1200) | .merged' "$result_path")" "true"
        assert_eq "isolated.b.held"        "$(jq -r '.members[] | select(.number == 1201) | .held' "$result_path")"   "true"
        assert_eq "isolated.b.merged"      "$(jq -r '.members[] | select(.number == 1201) | .merged' "$result_path")" "false"
        assert_eq "isolated.c.merged"      "$(jq -r '.members[] | select(.number == 1202) | .merged' "$result_path")" "true"
        assert_eq "isolated.c.held"        "$(jq -r '.members[] | select(.number == 1202) | .held' "$result_path")"   "false"
        # The held sibling did NOT block the other sibling. Verify with a
        # check that 1202 has no held_by_ancestor (its parent merged fine).
        assert_eq "isolated.c.held_by_ancestor" "$(jq -r '.members[] | select(.number == 1202) | .held_by_ancestor' "$result_path")" "null"
    fi

    unset GC_MPR_STACK_PUBLISH_ENABLED GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: ancestor hold cascades to subtree but not siblings ----------------
# Tree: 1300 (bottom) ← {1301 (request-changes, has child 1303), 1302 (auto-merge)}.
# 1303's parent is 1301. Expected: 1300 merges, 1301 holds, 1303 holds via
# ancestor-cascade, 1302 merges (sibling of 1301 not affected by its hold).
scenario_ancestor_hold_cascades_subtree() {
    echo "-- scenario: ancestor_hold_cascades_subtree (3c-2) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-cascade.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 1300, "title": "A",        "url": "https://github.com/$REPO/pull/1300", "author": {"login": "alice"}, "baseRefName": "main",    "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 1301, "title": "B (rough)","url": "https://github.com/$REPO/pull/1301", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 1302, "title": "C",        "url": "https://github.com/$REPO/pull/1302", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/c", "headRefOid": "oid-c", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 1303, "title": "D on B",   "url": "https://github.com/$REPO/pull/1303", "author": {"login": "alice"}, "baseRefName": "feat/b", "headRefName": "feat/d", "headRefOid": "oid-d", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_1300="$(plant_run_dir "$TMP" "$REPO" 1300 "oid-a")"
    rd_1301="$(plant_run_dir "$TMP" "$REPO" 1301 "oid-b")"
    rd_1302="$(plant_run_dir "$TMP" "$REPO" 1302 "oid-c")"
    rd_1303="$(plant_run_dir "$TMP" "$REPO" 1303 "oid-d")"
    cat > "$rd_1300/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON
    cat > "$rd_1302/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON

    members_jsonl="$TMP/members.jsonl"
    jq -nc --arg rd0 "$rd_1300" --arg rd1 "$rd_1301" --arg rd2 "$rd_1302" --arg rd3 "$rd_1303" \
        '[
            {number: 1300, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "A",        author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd0},
            {number: 1301, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "B (rough)",author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd1},
            {number: 1302, head_oid: "oid-c", position: 1, base_ref: "feat/a", head_ref: "feat/c", title: "C",        author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd2},
            {number: 1303, head_oid: "oid-d", position: 2, base_ref: "feat/b", head_ref: "feat/d", title: "D on B",   author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd3}
        ]' > "$members_jsonl"
    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"1300":{"category":"auto-merge"},"1301":{"category":"request-changes"},"1302":{"category":"auto-merge"},"1303":{"category":"auto-merge"}}' > "$per_pr_jsonl"
    plant_cache "$TMP" "$REPO" 1300 "$members_jsonl" "$per_pr_jsonl" >/dev/null

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1; export GC_MPR_STACK_PUBLISH_ENABLED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 1300 --repo "$REPO" 2>"$TMP/stderr.log")"
    rc=$?
    assert_eq "cascade.exit_code" "$rc" "0"
    if [[ -f "$result_path" ]]; then
        assert_eq "cascade.walk_shape"   "$(jq -r '.walk_shape' "$result_path")"  "tree"
        assert_eq "cascade.outcome"      "$(jq -r '.outcome' "$result_path")"     "stopped"
        assert_eq "cascade.merged_count" "$(jq -r '.merged_count' "$result_path")" "2"
        assert_eq "cascade.held_count"   "$(jq -r '.held_count' "$result_path")"   "2"
        assert_eq "cascade.a.merged"     "$(jq -r '.members[] | select(.number == 1300) | .merged' "$result_path")" "true"
        assert_eq "cascade.b.held"       "$(jq -r '.members[] | select(.number == 1301) | .held' "$result_path")"   "true"
        assert_eq "cascade.c.merged"     "$(jq -r '.members[] | select(.number == 1302) | .merged' "$result_path")" "true"
        # 1303's hold is from ancestor (1301), not its own state
        assert_eq "cascade.d.held"       "$(jq -r '.members[] | select(.number == 1303) | .held' "$result_path")"   "true"
        assert_eq "cascade.d.ancestor"   "$(jq -r '.members[] | select(.number == 1303) | .held_by_ancestor' "$result_path")" "1301"
        d_reason="$(jq -r '.members[] | select(.number == 1303) | .hold_reason' "$result_path")"
        assert_contains "cascade.d.reason_mentions_1301" "$d_reason" "1301"
    fi

    unset GC_MPR_STACK_PUBLISH_ENABLED GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# NOTE: a "malformed shape" exit-6 scenario is not exercised here. The
# topology classifier (commands/stack-publish.sh) runs on STACK_JSON, which is
# produced by detect_stacks, and detect_stacks only ever emits two well-formed
# shapes for a multi-member component:
#   - base_head: exactly one transitive root (the cycle guard + root walk
#     guarantee a single-rooted tree) — exercised by the linear/branching
#     scenarios above;
#   - flattened: an all-roots dotted component (every member on the default
#     branch) — exercised by the flattened scenarios below.
# The remaining classifier outcomes (self_loop, "<k>_roots" with partial
# base→head edges, detached_or_cycle) are unreachable through real
# detect_stacks output and stay in stack-publish.sh purely as defense-in-depth
# against a stale/tampered cache. If a future change makes those active (e.g.
# cache-derived shape detection), add a regression test then.

# ---------------- scenario: flattened (dotted-branch) stack, both merge ----------------
# gm-b2hf31 flattened-stack support. quad341's gascity stacks put EVERY member
# on the default branch (base=main) with positional branch names "<root>.<N>" —
# there is NO base→head chain. detect_stacks(dotted_branch) groups them; the
# walker must classify them as `flattened`, order by detect_stacks position,
# and NOT retarget (members already sit on the destination branch). Uses
# REPO=gastownhall/gascity because that repo opts into
# stack_detection=dotted_branch in repo-policy — so the real detect_stacks the
# command invokes actually groups these PRs.
scenario_flattened_happy_path() {
    echo "-- scenario: flattened_happy_path (dotted stack, both merge, no retarget) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-flat.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="gastownhall/gascity"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 2001, "title": "feat: lifecycle", "url": "https://github.com/$REPO/pull/2001", "author": {"login": "quad341"}, "baseRefName": "main", "headRefName": "builder/ga-stacka.1-lifecycle", "headRefOid": "oid-f1", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 2002, "title": "feat: teardown",  "url": "https://github.com/$REPO/pull/2002", "author": {"login": "quad341"}, "baseRefName": "main", "headRefName": "builder/ga-stacka.2-teardown",  "headRefOid": "oid-f2", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_2001="$(plant_run_dir "$TMP" "$REPO" 2001 "oid-f1")"
    rd_2002="$(plant_run_dir "$TMP" "$REPO" 2002 "oid-f2")"
    cat > "$rd_2001/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON
    cat > "$rd_2002/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON

    # _meta.members mirror what detect_stacks(dotted) yields: ALL base=main,
    # positions from the dotted rank (.1 -> 0, .2 -> 1), stack_id = the .1 PR.
    members_jsonl="$TMP/members.jsonl"
    jq -nc --arg rd1 "$rd_2001" --arg rd2 "$rd_2002" \
        '[
            {number: 2001, head_oid: "oid-f1", position: 0, base_ref: "main", head_ref: "builder/ga-stacka.1-lifecycle", title: "feat: lifecycle", author_login: "quad341", mergeable: "MERGEABLE", run_dir: $rd1},
            {number: 2002, head_oid: "oid-f2", position: 1, base_ref: "main", head_ref: "builder/ga-stacka.2-teardown",  title: "feat: teardown",  author_login: "quad341", mergeable: "MERGEABLE", run_dir: $rd2}
        ]' > "$members_jsonl"
    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"2001":{"category":"auto-merge","source":"per-pr"},"2002":{"category":"auto-merge","source":"per-pr"}}' > "$per_pr_jsonl"
    plant_cache "$TMP" "$REPO" 2001 "$members_jsonl" "$per_pr_jsonl" >/dev/null

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_STACK_PUBLISH_ENABLED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    # Enter via a NON-bottom member (#2002) to prove the walker resolves the
    # whole stack and still starts at the bottom (#2001).
    result_path="$(bash "$CMD" --pr 2002 --repo "$REPO" 2>"$TMP/stderr.log")"
    rc=$?
    if [[ "$rc" -ne 0 ]]; then
        cat "$TMP/stderr.log" >&2
        record_fail "flat.exit_code" "exit=$rc"
    else
        record_pass "flat.exit_code"
    fi
    if [[ -f "$result_path" ]]; then
        assert_eq "flat.topology"     "$(jq -r '.topology' "$result_path")"     "flattened"
        assert_eq "flat.walk_shape"   "$(jq -r '.walk_shape' "$result_path")"   "linear"
        assert_eq "flat.outcome"      "$(jq -r '.outcome' "$result_path")"      "walked"
        assert_eq "flat.merged_count" "$(jq -r '.merged_count' "$result_path")" "2"
        assert_eq "flat.held_count"   "$(jq -r '.held_count' "$result_path")"   "0"
        assert_eq "flat.retarget"     "$(jq -r '.retarget' "$result_path")"     "false"
        # Bottom is the .1 PR; the .2 PR's parent is the .1 PR (position chain),
        # NOT a base→head edge — both have base=main.
        assert_eq "flat.bottom.parent" "$(jq -r '.members[] | select(.number==2001) | .parent_num' "$result_path")" "null"
        assert_eq "flat.top.parent"    "$(jq -r '.members[] | select(.number==2002) | .parent_num' "$result_path")" "2001"
        assert_eq "flat.bottom.merged" "$(jq -r '.members[] | select(.number==2001) | .merged' "$result_path")" "true"
        assert_eq "flat.top.merged"    "$(jq -r '.members[] | select(.number==2002) | .merged' "$result_path")" "true"
    fi
    # No retarget for flattened stacks — gh pr edit must NOT have been called.
    if [[ -f "$TMP/gh-edits.log" ]]; then
        record_fail "flat.no_retarget" "gh pr edit was invoked for a flattened stack: $(cat "$TMP/gh-edits.log")"
    else
        record_pass "flat.no_retarget"
    fi

    unset GC_MPR_STACK_PUBLISH_ENABLED GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT
    rm -rf "$TMP"
}

# ---------------- scenario: flattened stack, middle holds → cascade ----------------
# A 3-member flattened stack where the MIDDLE member is request-changes. The
# bottom-to-top ordering still matters for a flattened stack (the higher member
# logically builds on the lower one even though both are on main), so a hold at
# position 1 must cascade to position 2 — exactly as it does for a linear
# base→head stack. This is the key safety property: we never merge a higher
# member while a lower one is held.
scenario_flattened_mid_hold_cascade() {
    echo "-- scenario: flattened_mid_hold_cascade (middle request-changes, top cascades) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-flatc.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="gastownhall/gascity"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 3001, "title": "A base",        "url": "https://github.com/$REPO/pull/3001", "author": {"login": "quad341"}, "baseRefName": "main", "headRefName": "builder/ga-stackb.1-base",     "headRefOid": "oid-c1", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 3002, "title": "B mid (rough)",  "url": "https://github.com/$REPO/pull/3002", "author": {"login": "quad341"}, "baseRefName": "main", "headRefName": "builder/ga-stackb.2-mid",      "headRefOid": "oid-c2", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 3003, "title": "C top",          "url": "https://github.com/$REPO/pull/3003", "author": {"login": "quad341"}, "baseRefName": "main", "headRefName": "builder/ga-stackb.3-top",      "headRefOid": "oid-c3", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON

    rd_3001="$(plant_run_dir "$TMP" "$REPO" 3001 "oid-c1")"
    rd_3002="$(plant_run_dir "$TMP" "$REPO" 3002 "oid-c2")"
    rd_3003="$(plant_run_dir "$TMP" "$REPO" 3003 "oid-c3")"
    cat > "$rd_3001/canned-publish-result.json" <<'JSON'
{"dry_run": false, "status": "published", "merged": true, "category": "auto-merge"}
JSON
    # 3002 is request-changes → walker holds it without invoking publish.
    # 3003 is auto-merge but holds via ancestor-cascade (parent 3002 held).

    members_jsonl="$TMP/members.jsonl"
    jq -nc --arg rd1 "$rd_3001" --arg rd2 "$rd_3002" --arg rd3 "$rd_3003" \
        '[
            {number: 3001, head_oid: "oid-c1", position: 0, base_ref: "main", head_ref: "builder/ga-stackb.1-base", title: "A base",       author_login: "quad341", mergeable: "MERGEABLE", run_dir: $rd1},
            {number: 3002, head_oid: "oid-c2", position: 1, base_ref: "main", head_ref: "builder/ga-stackb.2-mid",  title: "B mid (rough)", author_login: "quad341", mergeable: "MERGEABLE", run_dir: $rd2},
            {number: 3003, head_oid: "oid-c3", position: 2, base_ref: "main", head_ref: "builder/ga-stackb.3-top",  title: "C top",         author_login: "quad341", mergeable: "MERGEABLE", run_dir: $rd3}
        ]' > "$members_jsonl"
    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"3001":{"category":"auto-merge"},"3002":{"category":"request-changes"},"3003":{"category":"auto-merge"}}' > "$per_pr_jsonl"
    plant_cache "$TMP" "$REPO" 3001 "$members_jsonl" "$per_pr_jsonl" >/dev/null

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_STACK_PUBLISH_ENABLED=1
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 3001 --repo "$REPO" 2>"$TMP/stderr.log")"
    rc=$?
    assert_eq "flatc.exit_code" "$rc" "0"
    if [[ -f "$result_path" ]]; then
        assert_eq "flatc.topology"     "$(jq -r '.topology' "$result_path")"     "flattened"
        assert_eq "flatc.outcome"      "$(jq -r '.outcome' "$result_path")"      "stopped"
        assert_eq "flatc.merged_count" "$(jq -r '.merged_count' "$result_path")" "1"
        assert_eq "flatc.held_count"   "$(jq -r '.held_count' "$result_path")"   "2"
        # 3001 merges; 3002 holds on its own request-changes; 3003 holds via
        # ancestor cascade (parent 3002), NOT its own state.
        assert_eq "flatc.a.merged"   "$(jq -r '.members[] | select(.number==3001) | .merged' "$result_path")" "true"
        assert_eq "flatc.b.held"     "$(jq -r '.members[] | select(.number==3002) | .held' "$result_path")"   "true"
        assert_eq "flatc.b.merged"   "$(jq -r '.members[] | select(.number==3002) | .merged' "$result_path")" "false"
        assert_eq "flatc.c.held"     "$(jq -r '.members[] | select(.number==3003) | .held' "$result_path")"   "true"
        assert_eq "flatc.c.ancestor" "$(jq -r '.members[] | select(.number==3003) | .held_by_ancestor' "$result_path")" "3002"
        c_reason="$(jq -r '.members[] | select(.number==3003) | .hold_reason' "$result_path")"
        assert_contains "flatc.c.reason_mentions_3002" "$c_reason" "3002"
    fi
    # 3003 never reached publish (held by ancestor), so it must not have merged.
    unset GC_MPR_STACK_PUBLISH_ENABLED GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT
    rm -rf "$TMP"
}

# ---------------- scenario: dry-run on a branching tree ----------------
# Make sure dry-run exercises the retarget path on branches too (no actual
# gh edit calls, but the walk continues through all members).
scenario_branching_dry_run() {
    echo "-- scenario: branching_dry_run (3c-2) --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-bdry.XXXXXX)"
    make_env "$TMP"; write_publish_stub "$TMP"

    local REPO="test-org/test-repo"
    cat > "$TMP/pr-list.json" <<JSON
[
  {"number": 1500, "title": "A", "url": "https://github.com/$REPO/pull/1500", "author": {"login": "alice"}, "baseRefName": "main",    "headRefName": "feat/a", "headRefOid": "oid-a", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 1501, "title": "B", "url": "https://github.com/$REPO/pull/1501", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/b", "headRefOid": "oid-b", "isDraft": false, "mergeable": "MERGEABLE"},
  {"number": 1502, "title": "C", "url": "https://github.com/$REPO/pull/1502", "author": {"login": "alice"}, "baseRefName": "feat/a", "headRefName": "feat/c", "headRefOid": "oid-c", "isDraft": false, "mergeable": "MERGEABLE"}
]
JSON
    rd_1500="$(plant_run_dir "$TMP" "$REPO" 1500 "oid-a")"
    rd_1501="$(plant_run_dir "$TMP" "$REPO" 1501 "oid-b")"
    rd_1502="$(plant_run_dir "$TMP" "$REPO" 1502 "oid-c")"
    members_jsonl="$TMP/members.jsonl"
    jq -nc --arg rd0 "$rd_1500" --arg rd1 "$rd_1501" --arg rd2 "$rd_1502" \
        '[
            {number: 1500, head_oid: "oid-a", position: 0, base_ref: "main",   head_ref: "feat/a", title: "A", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd0},
            {number: 1501, head_oid: "oid-b", position: 1, base_ref: "feat/a", head_ref: "feat/b", title: "B", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd1},
            {number: 1502, head_oid: "oid-c", position: 1, base_ref: "feat/a", head_ref: "feat/c", title: "C", author_login: "alice", mergeable: "MERGEABLE", run_dir: $rd2}
        ]' > "$members_jsonl"
    per_pr_jsonl="$TMP/per_pr.jsonl"
    echo '{"1500":{"category":"auto-merge"},"1501":{"category":"auto-merge"},"1502":{"category":"auto-merge"}}' > "$per_pr_jsonl"
    plant_cache "$TMP" "$REPO" 1500 "$members_jsonl" "$per_pr_jsonl" >/dev/null

    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1
    unset GC_MPR_STACK_PUBLISH_ENABLED 2>/dev/null || true
    export GC_MPR_PUBLISH_REVIEW_CMD="$TMP/bin/publish-stub.sh"

    result_path="$(bash "$CMD" --pr 1500 --repo "$REPO" --dry-run 2>"$TMP/stderr.log")"
    rc=$?
    assert_eq "bdry.exit_code"      "$rc" "0"
    if [[ -f "$result_path" ]]; then
        assert_eq "bdry.walk_shape"   "$(jq -r '.walk_shape' "$result_path")"  "tree"
        assert_eq "bdry.outcome"      "$(jq -r '.outcome' "$result_path")"     "walked"
        assert_eq "bdry.merged_count" "$(jq -r '.merged_count' "$result_path")" "3"
        assert_eq "bdry.dry_run"      "$(jq -r '.dry_run' "$result_path")"     "true"
    fi
    if [[ -f "$TMP/gh-edits.log" ]]; then
        record_fail "bdry.no_retarget_in_dry_run" "gh pr edit invoked during dry-run"
    else
        record_pass "bdry.no_retarget_in_dry_run"
    fi

    unset GC_MPR_PUBLISH_REVIEW_CMD ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- scenario: bad args ----------------

scenario_bad_args() {
    echo "-- scenario: bad_args --"
    local TMP; TMP="$(mktemp -d -t mpr-sp-args.XXXXXX)"
    make_env "$TMP"
    export PATH="$TMP/bin:$PATH"
    export ARTIFACT_ROOT="$TMP/artifacts"; export STATE_ROOT="$TMP/state"
    export GC_MPR_ALLOW_UNMAINTAINED=1; export GC_MPR_STACK_PUBLISH_ENABLED=1
    assert_status "args.requires_pr"   "2" bash "$CMD" --repo "test-org/test-repo"
    assert_status "args.requires_repo" "2" bash "$CMD" --pr 100
    assert_status "args.numeric_pr"    "2" bash "$CMD" --pr abc --repo "test-org/test-repo"
    unset GC_MPR_STACK_PUBLISH_ENABLED ARTIFACT_ROOT STATE_ROOT GC_MPR_ALLOW_UNMAINTAINED
    rm -rf "$TMP"
}

# ---------------- run all ----------------

scenario_happy_path
scenario_top_request_changes
scenario_bottom_conflicting
scenario_auto_merge_queued
scenario_gate_off
scenario_dry_run_bypasses_gate
scenario_standalone
scenario_unknown_pr
scenario_cache_miss_auto_review
# Phase 3c part-2: branching/tree-shaped stacks
scenario_branching_diamond_all_merge
scenario_branch_hold_isolated
scenario_ancestor_hold_cascades_subtree
scenario_branching_dry_run
# Flattened (dotted-branch) stacks — all members on the default branch
scenario_flattened_happy_path
scenario_flattened_mid_hold_cascade
scenario_bad_args

echo
echo "stack-publish: $pass passed, $fail failed"
exit "$fail"
