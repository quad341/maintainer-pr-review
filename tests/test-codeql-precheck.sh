#!/usr/bin/env bash
#
# test-codeql-precheck.sh — assert scripts/codeql-precheck.sh handles the
# three states synthesis needs to distinguish:
#   1. open alerts on merge ref  → ok / open_alert_count > 0
#   2. no open alerts on merge ref → ok / open_alert_count == 0
#   3. code scanning unavailable   → unavailable / open_alert_count == null
#
# ...and, since ga-nlpq9q, the SCOPING axis layered on top of them: which of
# those open alerts are about a file this PR actually changed. That axis is
# what stands between the pack and the failure it was filed for — a repo-wide
# alert feed vetoing every PR forever — so the cases below assert both
# directions (a matching path DOES veto; a non-matching one does NOT) and,
# with equal weight, that every way of NOT KNOWING the changed-file set falls
# back to the old behavior rather than to "nothing is in scope."
#
# Beads: gm-4als58 (origin), ga-nlpq9q (scoping, tool field, pagination).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
PRECHECK="$PACK_DIR/scripts/codeql-precheck.sh"
FAKE_GH_BIN="$TEST_DIR/lib/fake-gh.sh"
FAKE_GC_BIN="$TEST_DIR/lib/fake-gc.sh"
GASCITY="gastownhall/gascity"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

with_fake_gh() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    printf '%s' "$bin_dir"
}

# --- case 1: one open alert on merge ref ---
case_open_alert() {
    local bin_dir
    bin_dir="$(with_fake_gh)"
    local out
    out="$(
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$bin_dir/log" \
        FAKE_GH_CODEQL_STATUS=200 \
        FAKE_GH_CODEQL_BODY='[{"number":14,"rule":{"id":"go/allocation-size-overflow","severity":"high"},"most_recent_instance":{"location":{"path":"internal/molecule/molecule.go"}},"state":"open"}]' \
        "$PRECHECK" test-owner/test-repo 2145
    )"
    if ! status_val="$(jq -r '.status' <<<"$out")" || [[ "$status_val" != "ok" ]]; then
        record_fail "case_open_alert" "expected status=ok, got '$status_val' (raw: $out)"
        return
    fi
    local count
    count="$(jq -r '.open_alert_count' <<<"$out")"
    if [[ "$count" != "1" ]]; then
        record_fail "case_open_alert" "expected open_alert_count=1, got '$count'"
        return
    fi
    local rule_id
    rule_id="$(jq -r '.alerts[0].rule_id' <<<"$out")"
    if [[ "$rule_id" != "go/allocation-size-overflow" ]]; then
        record_fail "case_open_alert" "expected rule_id=go/allocation-size-overflow, got '$rule_id'"
        return
    fi
    record_pass "case_open_alert"
}

# --- case 2: empty alerts list (no findings) ---
case_no_alerts() {
    local bin_dir
    bin_dir="$(with_fake_gh)"
    local out
    out="$(
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$bin_dir/log" \
        FAKE_GH_CODEQL_STATUS=200 \
        FAKE_GH_CODEQL_BODY='[]' \
        "$PRECHECK" test-owner/test-repo 2145
    )"
    local status_val count
    status_val="$(jq -r '.status' <<<"$out")"
    count="$(jq -r '.open_alert_count' <<<"$out")"
    if [[ "$status_val" != "ok" || "$count" != "0" ]]; then
        record_fail "case_no_alerts" "expected status=ok,count=0; got status='$status_val' count='$count'"
        return
    fi
    record_pass "case_no_alerts"
}

# --- case 3: 404 from both merge and head (code scanning disabled) ---
case_unavailable() {
    local bin_dir
    bin_dir="$(with_fake_gh)"
    local out
    out="$(
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$bin_dir/log" \
        FAKE_GH_CODEQL_STATUS=404 \
        "$PRECHECK" test-owner/test-repo 2145
    )"
    local status_val count
    status_val="$(jq -r '.status' <<<"$out")"
    count="$(jq -r '.open_alert_count' <<<"$out")"
    if [[ "$status_val" != "unavailable" || "$count" != "null" ]]; then
        record_fail "case_unavailable" "expected status=unavailable,count=null; got status='$status_val' count='$count'"
        return
    fi
    record_pass "case_unavailable"
}

# --- case 4: 403 (auth/private without scope) ---
case_forbidden() {
    local bin_dir
    bin_dir="$(with_fake_gh)"
    local out
    out="$(
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$bin_dir/log" \
        FAKE_GH_CODEQL_STATUS=403 \
        "$PRECHECK" test-owner/test-repo 2145
    )"
    # 403 falls into the same unavailable bucket; we don't need a separate
    # category — the post-synthesis guard treats unavailable as "no veto."
    local status_val
    status_val="$(jq -r '.status' <<<"$out")"
    if [[ "$status_val" != "unavailable" ]]; then
        record_fail "case_forbidden" "expected status=unavailable on 403; got '$status_val'"
        return
    fi
    record_pass "case_forbidden"
}

# --- case 5: usage error (missing args) ---
case_usage_error() {
    if "$PRECHECK" 2>/dev/null; then
        record_fail "case_usage_error" "expected nonzero exit on missing args"
        return
    fi
    record_pass "case_usage_error"
}

# ---------------------------------------------------------------------------
# ga-nlpq9q — scoping, the `tool` field, and pagination
# ---------------------------------------------------------------------------

# One alert on internal/molecule/molecule.go, reused across the scope cases so
# each differs only in the changed-file set it is scoped against.
ALERT_MOLECULE='[{"number":14,"rule":{"id":"go/allocation-size-overflow","severity":"high"},"tool":{"name":"CodeQL"},"most_recent_instance":{"location":{"path":"internal/molecule/molecule.go"}},"state":"open"}]'

# The live shape that motivated the bead: a govulncheck advisory pinned to the
# dependency manifest. Content-independent of any PR that does not open go.mod.
ALERT_GOMOD='[{"number":316,"rule":{"id":"GO-2026-6180","severity":"note"},"tool":{"name":"govulncheck"},"most_recent_instance":{"location":{"path":"go.mod"}},"state":"open"}]'

# A repo-level Scorecard check. GitHub gives these a sentence where a path
# belongs; it is not a path and must never scope in.
ALERT_SENTINEL='[{"number":70,"rule":{"id":"VulnerabilitiesID","severity":"error"},"tool":{"name":"Scorecard"},"most_recent_instance":{"location":{"path":"no file associated with this alert"}},"state":"open"}]'

# Mint a fresh fake-gh environment and publish its log path. This MUST run in
# the case body, not inside run_precheck: every call site captures stdout with
# `$(...)`, which is a subshell, so an assignment made in there is discarded —
# and the log assertions below would read an unset variable rather than a stale
# one, which at least fails loudly under `set -u`.
new_gh_env() {
    PRECHECK_BIN_DIR="$(with_fake_gh)"
    LAST_GH_LOG="$PRECHECK_BIN_DIR/log"
}

# Run the precheck against the current fake-gh env (call new_gh_env first).
# $1 alerts body, $2 changed-files body, $3 (optional) changed-files exit code.
run_precheck() {
    local alerts_body="$1" files_body="$2" files_rc="${3:-0}"
    local bin_dir="$PRECHECK_BIN_DIR"
    PATH="$bin_dir:$PATH" \
    FAKE_GH_LOG="$bin_dir/log" \
    FAKE_GH_CODEQL_STATUS=200 \
    FAKE_GH_CODEQL_BODY="$alerts_body" \
    FAKE_GH_PR_FILES="$files_body" \
    FAKE_GH_PR_FILES_RC="$files_rc" \
    "$PRECHECK" test-owner/test-repo 2145
}

# Every scoped emission must satisfy this, or a downstream consumer counting
# `select(.in_scope)` and one reading `.in_scope_alert_count` disagree — and
# only one of them gates a merge.
assert_invariant() {
    local name="$1" out="$2"
    local holds
    holds="$(jq -r '.in_scope_alert_count == ([.alerts[] | select(.in_scope)] | length)' <<<"$out" 2>/dev/null)"
    if [[ "$holds" != "true" ]]; then
        record_fail "$name" "invariant broken: in_scope_alert_count != count of in_scope alerts (raw: $out)"
        return 1
    fi
    return 0
}

# --- case 6: the `tool` field survives normalization (FR5) ---
case_tool_field_kept() {
    new_gh_env
    local out tool
    out="$(run_precheck "$ALERT_MOLECULE" '[{"filename":"README.md"}]')"
    tool="$(jq -r '.alerts[0].tool' <<<"$out")"
    if [[ "$tool" != "CodeQL" ]]; then
        record_fail "case_tool_field_kept" "expected alerts[0].tool=CodeQL, got '$tool' (raw: $out)"
        return
    fi
    # An alert the API returned with no tool block must still carry the key —
    # an absent field and "unknown" read differently to anyone filtering on it.
    out="$(run_precheck '[{"number":1,"rule":{"id":"x"},"most_recent_instance":{"location":{"path":"a.go"}},"state":"open"}]' '[{"filename":"a.go"}]')"
    tool="$(jq -r '.alerts[0].tool' <<<"$out")"
    if [[ "$tool" != "unknown" ]]; then
        record_fail "case_tool_field_kept" "expected tool=unknown when absent, got '$tool'"
        return
    fi
    record_pass "case_tool_field_kept"
}

# --- case 7: an alert on a changed file IS in scope (the gate still fires) ---
# The originally-motivating CodeQL case (gm-4als58) must survive the scoping
# change; a fix that only ever suppresses is not a fix.
case_in_scope_match() {
    new_gh_env
    local out
    out="$(run_precheck "$ALERT_MOLECULE" '[{"filename":"internal/molecule/molecule.go"},{"filename":"README.md"}]')"
    local in_scope count files_status
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    count="$(jq -r '.open_alert_count' <<<"$out")"
    files_status="$(jq -r '.changed_files_status' <<<"$out")"
    if [[ "$in_scope" != "1" || "$count" != "1" || "$files_status" != "ok" ]]; then
        record_fail "case_in_scope_match" \
            "expected in_scope=1 open=1 files_status=ok; got in_scope=$in_scope open=$count files_status=$files_status (raw: $out)"
        return
    fi
    assert_invariant "case_in_scope_match" "$out" || return
    record_pass "case_in_scope_match"
}

# --- case 8: an alert on an untouched file is NOT in scope ---
# The live failure verbatim: a govulncheck advisory against go.mod on a PR
# that changes two Go files and never opens the manifest.
case_in_scope_no_match() {
    new_gh_env
    local out
    out="$(run_precheck "$ALERT_GOMOD" '[{"filename":"cmd/gc/cmd_nudge.go"},{"filename":"cmd/gc/nudge_test.go"}]')"
    local in_scope count alert_flag
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    count="$(jq -r '.open_alert_count' <<<"$out")"
    alert_flag="$(jq -r '.alerts[0].in_scope' <<<"$out")"
    if [[ "$in_scope" != "0" || "$count" != "1" || "$alert_flag" != "false" ]]; then
        record_fail "case_in_scope_no_match" \
            "expected in_scope=0 open=1 alerts[0].in_scope=false; got $in_scope/$count/$alert_flag (raw: $out)"
        return
    fi
    assert_invariant "case_in_scope_no_match" "$out" || return
    record_pass "case_in_scope_no_match"
}

# --- case 9: a partial match is not a match ---
# Exact string comparison, deliberately: a prefix/suffix/substring rule would
# let an alert on `internal/molecule/molecule.go` be scoped in by a PR that
# only touches `internal/molecule/molecule_test.go`, and vice versa.
case_exact_path_match_only() {
    new_gh_env
    local out in_scope
    out="$(run_precheck "$ALERT_MOLECULE" '[{"filename":"internal/molecule/molecule_test.go"}]')"
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    if [[ "$in_scope" != "0" ]]; then
        record_fail "case_exact_path_match_only" "sibling test file must not scope the alert in; got in_scope=$in_scope"
        return
    fi
    out="$(run_precheck '[{"number":1,"rule":{"id":"x"},"most_recent_instance":{"location":{"path":"molecule.go"}},"state":"open"}]' '[{"filename":"internal/molecule/molecule.go"}]')"
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    if [[ "$in_scope" != "0" ]]; then
        record_fail "case_exact_path_match_only" "basename must not match a longer path; got in_scope=$in_scope"
        return
    fi
    record_pass "case_exact_path_match_only"
}

# --- case 10: the no-file sentinel never scopes in ---
# Fed a changed-file list that literally CONTAINS the sentinel string, so this
# proves the sentinel is special-cased rather than merely never colliding.
case_sentinel_never_in_scope() {
    new_gh_env
    local out in_scope alert_flag
    out="$(run_precheck "$ALERT_SENTINEL" '[{"filename":"no file associated with this alert"},{"filename":"README.md"}]')"
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    alert_flag="$(jq -r '.alerts[0].in_scope' <<<"$out")"
    if [[ "$in_scope" != "0" || "$alert_flag" != "false" ]]; then
        record_fail "case_sentinel_never_in_scope" \
            "sentinel path must never be in scope; got in_scope=$in_scope alerts[0].in_scope=$alert_flag (raw: $out)"
        return
    fi
    # Same for an alert with no path at all.
    out="$(run_precheck '[{"number":2,"rule":{"id":"y"},"most_recent_instance":{"location":{}},"state":"open"}]' '[{"filename":"README.md"}]')"
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    if [[ "$in_scope" != "0" ]]; then
        record_fail "case_sentinel_never_in_scope" "empty path must never be in scope; got in_scope=$in_scope"
        return
    fi
    record_pass "case_sentinel_never_in_scope"
}

# --- case 11: mixed set — only the matching alert counts ---
case_mixed_scope() {
    new_gh_env
    local body out
    body='[{"number":14,"rule":{"id":"go/allocation-size-overflow","severity":"high"},"tool":{"name":"CodeQL"},"most_recent_instance":{"location":{"path":"internal/molecule/molecule.go"}},"state":"open"},
           {"number":316,"rule":{"id":"GO-2026-6180","severity":"note"},"tool":{"name":"govulncheck"},"most_recent_instance":{"location":{"path":"go.mod"}},"state":"open"},
           {"number":70,"rule":{"id":"VulnerabilitiesID","severity":"error"},"tool":{"name":"Scorecard"},"most_recent_instance":{"location":{"path":"no file associated with this alert"}},"state":"open"},
           {"number":88,"rule":{"id":"CVE-2026-1","severity":"high"},"tool":{"name":"Trivy"},"most_recent_instance":{"location":{"path":"usr/bin/gh"}},"state":"open"}]'
    out="$(run_precheck "$body" '[{"filename":"internal/molecule/molecule.go"}]')"
    local in_scope count
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    count="$(jq -r '.open_alert_count' <<<"$out")"
    if [[ "$count" != "4" || "$in_scope" != "1" ]]; then
        record_fail "case_mixed_scope" "expected open=4 in_scope=1; got open=$count in_scope=$in_scope (raw: $out)"
        return
    fi
    local matched
    matched="$(jq -r '[.alerts[] | select(.in_scope) | .number] | join(",")' <<<"$out")"
    if [[ "$matched" != "14" ]]; then
        record_fail "case_mixed_scope" "expected only alert 14 in scope, got '$matched'"
        return
    fi
    assert_invariant "case_mixed_scope" "$out" || return
    record_pass "case_mixed_scope"
}

# --- case 12: a FAILED changed-files fetch falls back to the old behavior ---
# The security property: an unknown changed-file set must never read as
# "nothing in scope." Over-holding on a tooling hiccup is the intended trade.
case_files_fetch_error_fails_safe() {
    new_gh_env
    local out
    out="$(run_precheck "$ALERT_GOMOD" '[]' 22)"
    local in_scope count files_status alert_flag
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    count="$(jq -r '.open_alert_count' <<<"$out")"
    files_status="$(jq -r '.changed_files_status' <<<"$out")"
    alert_flag="$(jq -r '.alerts[0].in_scope' <<<"$out")"
    if [[ "$files_status" != "error" || "$in_scope" != "$count" || "$alert_flag" != "true" ]]; then
        record_fail "case_files_fetch_error_fails_safe" \
            "expected files_status=error, in_scope==open, alert in_scope=true; got status=$files_status in_scope=$in_scope open=$count flag=$alert_flag (raw: $out)"
        return
    fi
    assert_invariant "case_files_fetch_error_fails_safe" "$out" || return
    record_pass "case_files_fetch_error_fails_safe"
}

# --- case 13: an EMPTY changed-files list is also unknown, not "no scope" ---
# review-pr.sh has already exited on an empty diff before the precheck runs, so
# a PR reaching here always has changed files. A 200 that lists none is
# therefore inconsistent rather than informative, and takes the same fail-safe.
case_files_empty_fails_safe() {
    new_gh_env
    local out in_scope count files_status
    out="$(run_precheck "$ALERT_GOMOD" '[]')"
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    count="$(jq -r '.open_alert_count' <<<"$out")"
    files_status="$(jq -r '.changed_files_status' <<<"$out")"
    if [[ "$files_status" != "empty" || "$in_scope" != "$count" ]]; then
        record_fail "case_files_empty_fails_safe" \
            "expected files_status=empty and in_scope==open; got status=$files_status in_scope=$in_scope open=$count (raw: $out)"
        return
    fi
    assert_invariant "case_files_empty_fails_safe" "$out" || return
    record_pass "case_files_empty_fails_safe"
}

# --- case 14: zero alerts skips the changed-files call entirely ---
# Nothing to scope means the second API call is pure cost. `skipped` says so in
# the artifact instead of leaving a reader to infer it from an empty array that
# also means two other things.
case_no_alerts_skips_files_fetch() {
    new_gh_env
    local out
    out="$(run_precheck '[]' '[{"filename":"README.md"}]')"
    local files_status in_scope
    files_status="$(jq -r '.changed_files_status' <<<"$out")"
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    if [[ "$files_status" != "skipped" || "$in_scope" != "0" ]]; then
        record_fail "case_no_alerts_skips_files_fetch" \
            "expected files_status=skipped in_scope=0; got $files_status/$in_scope (raw: $out)"
        return
    fi
    if grep -q '/files' "$LAST_GH_LOG" 2>/dev/null; then
        record_fail "case_no_alerts_skips_files_fetch" \
            "changed-files endpoint was called despite there being no alerts to scope"
        return
    fi
    record_pass "case_no_alerts_skips_files_fetch"
}

# --- case 15: both fetches paginate (FR6) ---
# Without --paginate the alerts fetch silently truncated at 100. A short array
# is indistinguishable from a clean repo, so the failure is invisible AND
# fails open — the worst pair. Assert the flag is actually on the wire rather
# than trusting the source to still say so.
case_paginate_on_both_fetches() {
    new_gh_env
    local out
    out="$(run_precheck "$ALERT_GOMOD" '[{"filename":"go.mod"}]')"
    local alerts_line files_line
    alerts_line="$(grep 'code-scanning/alerts' "$LAST_GH_LOG" | head -1)"
    files_line="$(grep '/files' "$LAST_GH_LOG" | head -1)"
    if [[ "$alerts_line" != *"--paginate"* ]]; then
        record_fail "case_paginate_on_both_fetches" "alerts fetch is missing --paginate: $alerts_line"
        return
    fi
    if [[ "$files_line" != *"--paginate"* ]]; then
        record_fail "case_paginate_on_both_fetches" "changed-files fetch is missing --paginate: $files_line"
        return
    fi
    record_pass "case_paginate_on_both_fetches"
}

# --- case 16: multi-page --include output parses ---
# `--include` and `--paginate` compose, but gh emits a FULL header block per
# PAGE. "Everything after the first blank line" therefore splices page 2's
# headers into the JSON — measured at 33 header blocks against the live repo at
# per_page=2. fake-gh cannot express this (it answers once), so this case
# drives a purpose-built stub that emits two head+body blocks, and asserts the
# alerts from BOTH pages survive.
case_multipage_include_parses() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh-multipage)"
    cat > "$bin_dir/gh" <<'STUB'
#!/usr/bin/env bash
full=" $* "
if [[ "$full" == *"code-scanning/alerts"* ]]; then
    printf 'HTTP/2 200\nContent-Type: application/json\n\n'
    printf '[{"number":1,"rule":{"id":"page-one"},"tool":{"name":"CodeQL"},"most_recent_instance":{"location":{"path":"a.go"}},"state":"open"}]\n'
    printf 'HTTP/2 200\nContent-Type: application/json\n\n'
    printf '[{"number":2,"rule":{"id":"page-two"},"tool":{"name":"CodeQL"},"most_recent_instance":{"location":{"path":"b.go"}},"state":"open"}]\n'
    exit 0
fi
if [[ "$full" == *"/files"* ]]; then
    printf '[{"filename":"b.go"}]\n'
    exit 0
fi
exit 0
STUB
    chmod +x "$bin_dir/gh"
    local out
    out="$(PATH="$bin_dir:$PATH" "$PRECHECK" test-owner/test-repo 2145)"
    local status_val count rules
    status_val="$(jq -r '.status' <<<"$out" 2>/dev/null)"
    count="$(jq -r '.open_alert_count' <<<"$out" 2>/dev/null)"
    rules="$(jq -r '[.alerts[].rule_id] | join(",")' <<<"$out" 2>/dev/null)"
    if [[ "$status_val" != "ok" || "$count" != "2" || "$rules" != "page-one,page-two" ]]; then
        record_fail "case_multipage_include_parses" \
            "expected both pages merged (ok/2/page-one,page-two); got $status_val/$count/$rules (raw: $out)"
        return
    fi
    # ...and scoping still runs over the merged set.
    local in_scope
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    if [[ "$in_scope" != "1" ]]; then
        record_fail "case_multipage_include_parses" "expected in_scope=1 (b.go) over the merged pages, got $in_scope"
        return
    fi
    record_pass "case_multipage_include_parses"
}

# --- case 17: unavailable carries no scope claim ---
# `null`, not 0: "we could not look" and "we looked and found none in scope"
# must not be the same value, or the guard's numeric test cannot tell them
# apart — and one of them is a reason to hold.
case_unavailable_in_scope_is_null() {
    local bin_dir out
    bin_dir="$(with_fake_gh)"
    out="$(
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$bin_dir/log" \
        FAKE_GH_CODEQL_STATUS=404 \
        "$PRECHECK" test-owner/test-repo 2145
    )"
    local in_scope files_status
    in_scope="$(jq -r '.in_scope_alert_count' <<<"$out")"
    files_status="$(jq -r '.changed_files_status' <<<"$out")"
    if [[ "$in_scope" != "null" || "$files_status" != "skipped" ]]; then
        record_fail "case_unavailable_in_scope_is_null" \
            "expected in_scope=null files_status=skipped on unavailable; got $in_scope/$files_status (raw: $out)"
        return
    fi
    record_pass "case_unavailable_in_scope_is_null"
}

# ---------------------------------------------------------------------------
# gm-p6pkzr — scanner advisory exception (parity with gm-qq561t)
# ---------------------------------------------------------------------------
#
# These three cases need gastownhall/gascity, not test-owner/test-repo: it is
# the repo with real scanner_advisory_checks / scanner_advisory_alert_tools /
# branch_protection_ruleset_id policy data (repo-policy.py), matching
# test-scanner-advisory.sh's own GASCITY convention. That means run_precheck
# above cannot be reused as-is (it hardcodes test-owner/test-repo, which has
# no advisory policy at all) — hence the parallel with_fake_gh_and_gc /
# new_gh_gc_env / run_precheck_gascity trio below, and fake-gc.sh joins
# fake-gh.sh on PATH for the first time in this file, since these are the
# first cases here whose code path files a bead (mpr_sa_ensure_fix_bead).
#
# ALERT_GOMOD (defined above) is reused unchanged: a govulncheck alert on
# go.mod is exactly gm-qq561t's motivating shape, and "Go module
# vulnerabilities" -> govulncheck.yml is declared for gastownhall/gascity in
# both repo-policy.py maps. FAKE_GH_CODEQL_BASE_BODY is left at fake-gh.sh's
# default ([]), so the alert is genuinely net_new BEFORE the exemption is
# even considered in all three cases -- what differs between them is only
# whether the exemption's own checks (a)/(b)+(c) then grant it.

with_fake_gh_and_gc() {
    local bin_dir
    bin_dir="$(mpr_test_tmpdir gh-gc)"
    ln -s "$FAKE_GH_BIN" "$bin_dir/gh"
    ln -s "$FAKE_GC_BIN" "$bin_dir/gc"
    printf '%s' "$bin_dir"
}

# Mint a fresh fake-gh+fake-gc environment. Same subshell caveat as
# new_gh_env above: must run in the case body, not inside run_precheck_gascity.
new_gh_gc_env() {
    PRECHECK_BIN_DIR="$(with_fake_gh_and_gc)"
    LAST_GH_LOG="$PRECHECK_BIN_DIR/log"
    LAST_GC_LOG="$PRECHECK_BIN_DIR/gc-log"
    ARTIFACT_DIR="$PRECHECK_BIN_DIR/artifacts"
    mkdir -p "$ARTIFACT_DIR"
}

# Run the precheck against gastownhall/gascity. Call new_gh_gc_env first.
# $1 alerts body, $2 changed-files body, $3 changed-files exit code, then any
# number of KEY=VALUE env overrides (FAKE_GH_*/FAKE_GC_*) -- the same fixture
# recipes test-scanner-advisory.sh uses to drive the four-property mechanism
# directly, applied here on top of codeql-precheck.sh's own scoping/baseline
# fetch so both mechanisms are exercised together, end to end.
run_precheck_gascity() {
    local alerts_body="$1" files_body="$2" files_rc="${3:-0}"
    shift 3
    local bin_dir="$PRECHECK_BIN_DIR"
    env \
        PATH="$bin_dir:$PATH" \
        FAKE_GH_LOG="$bin_dir/log" \
        FAKE_GH_CODEQL_STATUS=200 \
        FAKE_GH_CODEQL_BODY="$alerts_body" \
        FAKE_GH_PR_FILES="$files_body" \
        FAKE_GH_PR_FILES_RC="$files_rc" \
        FAKE_GC_LOG="$bin_dir/gc-log" \
        ARTIFACT_ROOT="$ARTIFACT_DIR" \
        CI_POLL_INTERVAL=0 \
        GC_MPR_SA_TRIGGER_TIMEOUT=5 \
        "$@" \
        "$PRECHECK" "$GASCITY" 9999
}

# --- case 18: a reproducing advisory is exempted and a fix bead is filed ---
# Not required by the live ruleset (fake-gh's default {"rules":[]} already
# says "false" for any check name); reproduces on base (workflow-dispatch
# re-scan of base fails, PR is zero-behind); a repo-wide fix bead gets filed.
# All four properties hold, so net_new must flip and advisory_exempt/
# advisory_fix_bead must appear -- but in_scope_alert_count and
# open_alert_count must NOT move: the exception narrows net_new only.
case_scanner_advisory_exempts_reproducing_finding() {
    new_gh_gc_env
    local out
    out="$(run_precheck_gascity "$ALERT_GOMOD" '[{"filename":"go.mod"}]' 0 \
        FAKE_GH_AHEAD_BY=0 \
        FAKE_GH_SA_RUN_ID_SEQ=100,200 \
        FAKE_GH_SA_RUN_STATUS=completed \
        FAKE_GH_SA_RUN_CONCLUSION=failure \
        FAKE_GC_BEAD_ID=gm-newfix1)"
    local net_new advisory_exempt fix_bead net_new_count open_count in_scope_count
    net_new="$(jq -r '.alerts[0].net_new' <<<"$out")"
    advisory_exempt="$(jq -r '.alerts[0].advisory_exempt' <<<"$out")"
    fix_bead="$(jq -r '.alerts[0].advisory_fix_bead' <<<"$out")"
    net_new_count="$(jq -r '.net_new_alert_count' <<<"$out")"
    open_count="$(jq -r '.open_alert_count' <<<"$out")"
    in_scope_count="$(jq -r '.in_scope_alert_count' <<<"$out")"
    if [[ "$net_new" != "false" || "$advisory_exempt" != "true" || "$fix_bead" != "gm-newfix1" || "$net_new_count" != "0" ]]; then
        record_fail "case_scanner_advisory_exempts_reproducing_finding" \
            "expected net_new=false advisory_exempt=true fix_bead=gm-newfix1 net_new_alert_count=0; got net_new=$net_new advisory_exempt=$advisory_exempt fix_bead=$fix_bead net_new_count=$net_new_count (raw: $out)"
        return
    fi
    if [[ "$open_count" != "1" || "$in_scope_count" != "1" ]]; then
        record_fail "case_scanner_advisory_exempts_reproducing_finding" \
            "the exemption must never move open/in_scope counts; got open=$open_count in_scope=$in_scope_count (raw: $out)"
        return
    fi
    if ! grep -q 'bd --rig gascity create' "$LAST_GC_LOG" 2>/dev/null; then
        record_fail "case_scanner_advisory_exempts_reproducing_finding" \
            "expected the repo-wide fix bead to be filed via gc bd --rig gascity create (log: $(cat "$LAST_GC_LOG" 2>/dev/null))"
        return
    fi
    assert_invariant "case_scanner_advisory_exempts_reproducing_finding" "$out" || return
    record_pass "case_scanner_advisory_exempts_reproducing_finding"
}

# --- case 19: a diff-caused finding (does not reproduce on base) still blocks ---
# Same eligible tool/check as case 18, but the base re-scan comes back clean
# (FAKE_GH_SA_RUN_CONCLUSION=success): this PR's diff, not the scanner DB, is
# why it is red. Property (b)+(c) fails, so the exemption must be withheld
# entirely -- net_new stays true and no fix bead is ever filed.
case_scanner_advisory_does_not_exempt_diff_caused_finding() {
    new_gh_gc_env
    local out
    out="$(run_precheck_gascity "$ALERT_GOMOD" '[{"filename":"go.mod"}]' 0 \
        FAKE_GH_AHEAD_BY=0 \
        FAKE_GH_SA_RUN_ID_SEQ=100,200 \
        FAKE_GH_SA_RUN_STATUS=completed \
        FAKE_GH_SA_RUN_CONCLUSION=success \
        FAKE_GC_BEAD_ID=gm-shouldnotfile1)"
    local net_new advisory_exempt net_new_count
    net_new="$(jq -r '.alerts[0].net_new' <<<"$out")"
    advisory_exempt="$(jq -r '.alerts[0].advisory_exempt // false' <<<"$out")"
    net_new_count="$(jq -r '.net_new_alert_count' <<<"$out")"
    if [[ "$net_new" != "true" || "$advisory_exempt" != "false" || "$net_new_count" != "1" ]]; then
        record_fail "case_scanner_advisory_does_not_exempt_diff_caused_finding" \
            "expected net_new=true advisory_exempt=false net_new_alert_count=1 (still blocks); got net_new=$net_new advisory_exempt=$advisory_exempt net_new_count=$net_new_count (raw: $out)"
        return
    fi
    if grep -q 'create' "$LAST_GC_LOG" 2>/dev/null; then
        record_fail "case_scanner_advisory_does_not_exempt_diff_caused_finding" \
            "no fix bead should be filed for a finding that does not reproduce on base (log: $(cat "$LAST_GC_LOG" 2>/dev/null))"
        return
    fi
    assert_invariant "case_scanner_advisory_does_not_exempt_diff_caused_finding" "$out" || return
    record_pass "case_scanner_advisory_does_not_exempt_diff_caused_finding"
}

# --- case 20: an ambiguous (failed) ruleset read fails closed ---
# The base re-scan WOULD reproduce (same fixture as case 18), isolating that
# it is specifically the ruleset ambiguity withholding the exemption here,
# not a coincidental base non-reproduction. mpr_sa_check_is_required must
# treat a fetch failure as "required" (never confirmed otherwise), so the
# exemption is never reached and no fix bead is filed.
case_scanner_advisory_fails_closed_on_ambiguous_ruleset() {
    new_gh_gc_env
    local out
    out="$(run_precheck_gascity "$ALERT_GOMOD" '[{"filename":"go.mod"}]' 0 \
        FAKE_GH_RULESET_RC=1 \
        FAKE_GH_AHEAD_BY=0 \
        FAKE_GH_SA_RUN_ID_SEQ=100,200 \
        FAKE_GH_SA_RUN_STATUS=completed \
        FAKE_GH_SA_RUN_CONCLUSION=failure \
        FAKE_GC_BEAD_ID=gm-shouldnotfile2)"
    local net_new advisory_exempt net_new_count
    net_new="$(jq -r '.alerts[0].net_new' <<<"$out")"
    advisory_exempt="$(jq -r '.alerts[0].advisory_exempt // false' <<<"$out")"
    net_new_count="$(jq -r '.net_new_alert_count' <<<"$out")"
    if [[ "$net_new" != "true" || "$advisory_exempt" != "false" || "$net_new_count" != "1" ]]; then
        record_fail "case_scanner_advisory_fails_closed_on_ambiguous_ruleset" \
            "expected net_new=true advisory_exempt=false net_new_alert_count=1 (fails closed); got net_new=$net_new advisory_exempt=$advisory_exempt net_new_count=$net_new_count (raw: $out)"
        return
    fi
    if grep -q 'create' "$LAST_GC_LOG" 2>/dev/null; then
        record_fail "case_scanner_advisory_fails_closed_on_ambiguous_ruleset" \
            "no fix bead should be filed when required-ness could not be confirmed (log: $(cat "$LAST_GC_LOG" 2>/dev/null))"
        return
    fi
    assert_invariant "case_scanner_advisory_fails_closed_on_ambiguous_ruleset" "$out" || return
    record_pass "case_scanner_advisory_fails_closed_on_ambiguous_ruleset"
}

case_open_alert
case_no_alerts
case_unavailable
case_forbidden
case_usage_error
case_tool_field_kept
case_in_scope_match
case_in_scope_no_match
case_exact_path_match_only
case_sentinel_never_in_scope
case_mixed_scope
case_files_fetch_error_fails_safe
case_files_empty_fails_safe
case_no_alerts_skips_files_fetch
case_paginate_on_both_fetches
case_multipage_include_parses
case_unavailable_in_scope_is_null
case_scanner_advisory_exempts_reproducing_finding
case_scanner_advisory_does_not_exempt_diff_caused_finding
case_scanner_advisory_fails_closed_on_ambiguous_ruleset

echo
echo "codeql-precheck tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
