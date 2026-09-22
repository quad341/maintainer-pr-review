#!/usr/bin/env bash
#
# test-ci-hold-routing.sh — our-own-PR CI-hold routing
# (bead gm-qkman / gm-wisp-pn2ok3).
#
# A red-CI human-hold on one of OUR OWN PRs is "make the build green", not a
# maintainer judgement call, so it should go to the owning rig's builder — not
# the mayor. Coverage:
#   - mpr_repo_to_rig            : builtin map + GC_MPR_REPO_RIG_MAP override + unknown
#   - is_our_own_pr             : author-allowlist only (gm-8pbn9s) -- same-repo/
#                                 fork must not affect the outcome in either direction
#   - escalate_ci_failure_hold  : our-own+mapped -> builder; contributor/unmapped/
#                                 toggle-off -> mayor (decision routed via the
#                                 second arg to escalate_to_human_hold)
#   - escalate_to_human_hold    : "builder:<rig>" slings <rig>/builder + files an
#                                 mpr-ci-fix bead + does NOT mail the mayor; the
#                                 default route mails mayor + files
#                                 needs-human-review + does NOT sling.
#
# No network, no models. ci-gate-lib.sh is sourced directly; escalate_to_human_hold
# is sliced out of run-pr.sh. `gh`/`bd`/`gc` are stubbed and call logs asserted.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
CI_LIB="$PACK_DIR/scripts/ci-gate-lib.sh"
RUN_PR="$PACK_DIR/commands/run-pr.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }

# A `gh` stub that emits isCrossRepository from $GH_CROSS (default true).
make_gh_stub() {
    local bin="$1"
    cat > "$bin/gh" <<'EOF'
#!/usr/bin/env bash
# is_our_own_pr calls: gh pr view ... --json isCrossRepository --jq '.isCrossRepository'
printf '%s\n' "${GH_CROSS:-true}"
exit 0
EOF
    chmod +x "$bin/gh"
}

# ---------------------------------------------------------------------------
test_repo_to_rig() {
    ( . "$CI_LIB"
      [[ "$(mpr_repo_to_rig gastownhall/beads)"         == "beads"     ]] || exit 1
      [[ "$(mpr_repo_to_rig gastownhall/gascity)"       == "gascity"   ]] || exit 1
      [[ "$(mpr_repo_to_rig OakfernStudios/OFClient)" == "OFClient" ]] || exit 1
      [[ -z "$(mpr_repo_to_rig some/unknown)" ]] || exit 1
      # Override wins; unlisted repos still fall through to the builtin map.
      export GC_MPR_REPO_RIG_MAP="foo/bar=zap,baz/qux=rig2"
      [[ "$(mpr_repo_to_rig foo/bar)"           == "zap"   ]] || exit 1
      [[ "$(mpr_repo_to_rig baz/qux)"           == "rig2"  ]] || exit 1
      [[ "$(mpr_repo_to_rig gastownhall/beads)" == "beads" ]] || exit 1
    ) \
      && record_pass "mpr_repo_to_rig: builtin map + override + unknown->empty" \
      || record_fail "mpr_repo_to_rig" "mapping/override/unknown mismatch"
}

test_is_our_own_pr() {
    local rd; rd="$(mpr_test_tmpdir rd)"
    local bin; bin="$(mpr_test_tmpdir bin)"; make_gh_stub "$bin"

    # gm-8pbn9s: is_our_own_pr is allowlist-only now. GH_CROSS (the
    # isCrossRepository/fork-vs-same-repo signal) is varied in every case
    # below and must NOT change the outcome in either direction -- that's
    # the exact bug (same-repo alone used to read as "ours", wrongly
    # holding 6 reese-holt PRs on gastownhall/gascity behind our deploy
    # gate). The gh stub / GH_CROSS plumbing survives only so these cases
    # still read as "a same-repo PR" vs. "a fork PR" in prose; is_our_own_pr
    # itself no longer calls gh at all.

    # Required case 1: same-repo, non-allowlisted author -> NOT ours.
    # (paired with the same author+allowlist on a fork, for symmetry)
    printf '{"author_login":"someone"}\n' > "$rd/review-decision.json"
    for cross in false true; do
        ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="o/r" PR_NUMBER=1 GH_CROSS="$cross" \
                 GC_MPR_OWN_AUTHORS="quad341,otherbot"
          . "$CI_LIB"; is_our_own_pr ) \
            && record_fail "is_our_own_pr: non-allowlisted author, cross=$cross" \
                "expected false -- same-repo-ness must not stand alone" \
            || record_pass "is_our_own_pr: non-allowlisted author, cross=$cross -> NOT ours"
    done

    # Required cases 2 + 3: allowlisted author -> ours, same-repo AND fork.
    printf '{"author_login":"quad341"}\n' > "$rd/review-decision.json"
    for cross in false true; do
        ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="o/r" PR_NUMBER=1 GH_CROSS="$cross" \
                 GC_MPR_OWN_AUTHORS="quad341,otherbot"
          . "$CI_LIB"; is_our_own_pr ) \
            && record_pass "is_our_own_pr: allowlisted author, cross=$cross -> ours" \
            || record_fail "is_our_own_pr: allowlisted author, cross=$cross" \
                "expected true via GC_MPR_OWN_AUTHORS"
    done

    # gm-li7zdq: GC_MPR_OWN_AUTHORS unset must fall back to repo-policy.py's
    # own_authors default (quad341), NOT to "nobody is us". Before this fix,
    # every entry point that never set the env var (run-pr.sh by hand,
    # clear-hold re-runs, direct publish-review) saw is_our_own_pr answer
    # false for our OWN pipeline's PRs too, and the deploy gate silently
    # cleared them. REPO_FULL="o/r" is deliberately not in repo-policy.py's
    # POLICIES map, so this exercises DEFAULT_POLICY's own_authors, not a
    # per-repo override.
    printf '{"author_login":"quad341"}\n' > "$rd/review-decision.json"
    ( unset GC_MPR_OWN_AUTHORS
      export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="o/r" PR_NUMBER=1 GH_CROSS=false
      . "$CI_LIB"; is_our_own_pr ) \
        && record_pass "is_our_own_pr: env unset, quad341 author -> ours via repo-policy default" \
        || record_fail "is_our_own_pr: env unset, quad341 author" \
            "expected true -- repo-policy.py's own_authors default must apply"

    # Symmetric guard: the default must not over-match either. Same env-unset
    # state, non-default author -> still NOT ours, same as when the allowlist
    # was literally empty (this is not a same-repo fallback in disguise).
    printf '{"author_login":"someone"}\n' > "$rd/review-decision.json"
    ( unset GC_MPR_OWN_AUTHORS
      export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="o/r" PR_NUMBER=1 GH_CROSS=false
      . "$CI_LIB"; is_our_own_pr ) \
        && record_fail "is_our_own_pr: env unset, non-default author" \
            "expected false -- fail closed, not a same-repo fallback" \
        || record_pass "is_our_own_pr: env unset, non-default author -> NOT ours"
}

test_is_own_author_and_allowlist() {
    # gm-h5kb9g: mpr_own_authors_allowlist/is_own_author were extracted out of
    # is_our_own_pr so a caller with a login in hand but no review-decision.json
    # yet (out-of-diff-lib.sh's PRE-ensemble defer-human gate) can still resolve
    # "is this login one of ours" directly, without a lib sourcing another lib.

    ( export GC_MPR_OWN_AUTHORS="quad341,otherbot"
      . "$CI_LIB"
      [[ "$(mpr_own_authors_allowlist)" == "quad341,otherbot" ]] ) \
        && record_pass "mpr_own_authors_allowlist: GC_MPR_OWN_AUTHORS wins verbatim" \
        || record_fail "mpr_own_authors_allowlist: GC_MPR_OWN_AUTHORS wins verbatim" "expected the env var echoed back unchanged"

    # gm-li7zdq's default-fallback rule, exercised directly on the extracted
    # allowlist fn: unset must fall back to repo-policy.py's own_authors
    # default (quad341), not to "nobody is us". REPO_FULL is deliberately
    # unmapped so this exercises DEFAULT_POLICY, not a per-repo override.
    ( unset GC_MPR_OWN_AUTHORS
      export REPO_FULL="o/r"
      . "$CI_LIB"
      [[ "$(mpr_own_authors_allowlist)" == "quad341" ]] ) \
        && record_pass "mpr_own_authors_allowlist: env unset falls back to repo-policy default" \
        || record_fail "mpr_own_authors_allowlist: env unset falls back to repo-policy default" "expected 'quad341' from repo-policy.py's DEFAULT_POLICY"

    ( export GC_MPR_OWN_AUTHORS="quad341 otherbot"
      . "$CI_LIB"
      is_own_author quad341 ) \
        && record_pass "is_own_author: allowlisted login -> true" \
        || record_fail "is_own_author: allowlisted login -> true" "quad341 is in the allowlist"

    ( export GC_MPR_OWN_AUTHORS="quad341 otherbot"
      . "$CI_LIB"
      is_own_author someone-else ) \
        && record_fail "is_own_author: non-allowlisted login -> false" "someone-else is not in the allowlist" \
        || record_pass "is_own_author: non-allowlisted login -> false"

    # Guard clause: an empty login must never match, even against a
    # non-empty allowlist.
    ( export GC_MPR_OWN_AUTHORS="quad341"
      . "$CI_LIB"
      is_own_author "" ) \
        && record_fail "is_own_author: empty login -> false" "an empty login must never match" \
        || record_pass "is_own_author: empty login -> false"
}

test_is_operator_pr() {
    # gm-8mmefn: is_operator_pr mirrors is_our_own_pr exactly, but against a
    # SEPARATE allowlist (operator accounts, not our pipeline identity) so the
    # two questions never conflate. quad341 (our own identity) must NOT read
    # as an operator, and an operator account must NOT read as "our own" --
    # push-denial-lib.sh and out-of-diff-lib.sh's defer-human gate key off
    # is_our_own_pr/is_own_author specifically and must keep treating an
    # operator's PR as a real human on the other end.
    local rd; rd="$(mpr_test_tmpdir rd)"
    local bin; bin="$(mpr_test_tmpdir bin)"; make_gh_stub "$bin"

    printf '{"author_login":"rowan-ashcombe"}\n' > "$rd/review-decision.json"
    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="o/r" PR_NUMBER=1 GH_CROSS=false \
             GC_OPERATOR_GITHUB_LOGINS="rowan-ashcombe" GC_MPR_OWN_AUTHORS="quad341"
      . "$CI_LIB"; is_operator_pr ) \
        && record_pass "is_operator_pr: allowlisted operator author -> operator" \
        || record_fail "is_operator_pr: allowlisted operator author" "expected true via GC_OPERATOR_GITHUB_LOGINS"

    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="o/r" PR_NUMBER=1 GH_CROSS=false \
             GC_OPERATOR_GITHUB_LOGINS="rowan-ashcombe" GC_MPR_OWN_AUTHORS="quad341"
      . "$CI_LIB"; is_our_own_pr ) \
        && record_fail "is_operator_pr: operator author must NOT read as is_our_own_pr" \
            "an operator is a human, not our pipeline identity" \
        || record_pass "is_operator_pr: operator author correctly NOT is_our_own_pr"

    printf '{"author_login":"quad341"}\n' > "$rd/review-decision.json"
    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="o/r" PR_NUMBER=1 GH_CROSS=false \
             GC_OPERATOR_GITHUB_LOGINS="rowan-ashcombe" GC_MPR_OWN_AUTHORS="quad341"
      . "$CI_LIB"; is_operator_pr ) \
        && record_fail "is_operator_pr: our-own author must NOT read as operator" \
            "quad341 is our pipeline identity, not the operator" \
        || record_pass "is_operator_pr: our-own author correctly NOT operator"

    # env unset falls back to repo-policy.py's OPERATOR_GITHUB_LOGINS default
    # (rowan-ashcombe), not to "nobody is the operator" -- same rule as
    # GC_MPR_OWN_AUTHORS/own_authors (gm-li7zdq), same reason.
    printf '{"author_login":"rowan-ashcombe"}\n' > "$rd/review-decision.json"
    ( unset GC_OPERATOR_GITHUB_LOGINS
      export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="o/r" PR_NUMBER=1 GH_CROSS=false
      . "$CI_LIB"; is_operator_pr ) \
        && record_pass "is_operator_pr: env unset, rowan-ashcombe author -> operator via repo-policy default" \
        || record_fail "is_operator_pr: env unset, rowan-ashcombe author" \
            "expected true -- repo-policy.py's OPERATOR_GITHUB_LOGINS default must apply"

    printf '{"author_login":"someone"}\n' > "$rd/review-decision.json"
    ( unset GC_OPERATOR_GITHUB_LOGINS
      export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="o/r" PR_NUMBER=1 GH_CROSS=false
      . "$CI_LIB"; is_operator_pr ) \
        && record_fail "is_operator_pr: env unset, non-default author" \
            "expected false -- fail closed" \
        || record_pass "is_operator_pr: env unset, non-default author -> NOT operator"
}

test_is_operator_author_and_allowlist() {
    ( export GC_OPERATOR_GITHUB_LOGINS="rowan-ashcombe,otherop"
      . "$CI_LIB"
      [[ "$(mpr_operator_accounts_allowlist)" == "rowan-ashcombe,otherop" ]] ) \
        && record_pass "mpr_operator_accounts_allowlist: GC_OPERATOR_GITHUB_LOGINS wins verbatim" \
        || record_fail "mpr_operator_accounts_allowlist: GC_OPERATOR_GITHUB_LOGINS wins verbatim" "expected the env var echoed back unchanged"

    ( unset GC_OPERATOR_GITHUB_LOGINS
      export REPO_FULL="o/r"
      . "$CI_LIB"
      [[ "$(mpr_operator_accounts_allowlist)" == "rowan-ashcombe" ]] ) \
        && record_pass "mpr_operator_accounts_allowlist: env unset falls back to repo-policy default" \
        || record_fail "mpr_operator_accounts_allowlist: env unset falls back to repo-policy default" "expected 'rowan-ashcombe' from repo-policy.py's OPERATOR_GITHUB_LOGINS"

    ( export GC_OPERATOR_GITHUB_LOGINS="rowan-ashcombe otherop"
      . "$CI_LIB"
      is_operator_author rowan-ashcombe ) \
        && record_pass "is_operator_author: allowlisted login -> true" \
        || record_fail "is_operator_author: allowlisted login -> true" "rowan-ashcombe is in the allowlist"

    ( export GC_OPERATOR_GITHUB_LOGINS="rowan-ashcombe otherop"
      . "$CI_LIB"
      is_operator_author someone-else ) \
        && record_fail "is_operator_author: non-allowlisted login -> false" "someone-else is not in the allowlist" \
        || record_pass "is_operator_author: non-allowlisted login -> false"

    ( export GC_OPERATOR_GITHUB_LOGINS="rowan-ashcombe"
      . "$CI_LIB"
      is_operator_author "" ) \
        && record_fail "is_operator_author: empty login -> false" "an empty login must never match" \
        || record_pass "is_operator_author: empty login -> false"
}

# escalate_ci_failure_hold's decision is observable as the 2nd arg it passes to
# escalate_to_human_hold (which we stub to print it).
ci_hold_route() {
    # $1 REPO_FULL, $2 GH_CROSS, $3 author_login (gm-8pbn9s: this is what
    # decides "ours" now, not GH_CROSS -- default "x", never allowlisted
    # below, so callers must pass "quad341" explicitly for an "our-own"
    # case), [$4 extra env assignment]
    local repo="$1" cross="$2" author="${3:-x}" extra="${4:-}"
    local rd; rd="$(mpr_test_tmpdir rd)"; printf '{"author_login":"%s"}\n' "$author" > "$rd/review-decision.json"
    local bin; bin="$(mpr_test_tmpdir bin)"; make_gh_stub "$bin"
    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="$repo" PR_NUMBER=7 GH_CROSS="$cross" \
             GC_MPR_OWN_AUTHORS="quad341"
      [[ -n "$extra" ]] && export ${extra?}
      . "$CI_LIB"
      escalate_to_human_hold() { printf 'route=[%s]\n' "${2:-mayor}"; }
      escalate_ci_failure_hold "CI red" )
}

test_escalate_ci_failure_hold_routing() {
    local got
    got="$(ci_hold_route gastownhall/beads false quad341)"
    [[ "$got" == *"route=[builder:beads]"* ]] \
        && record_pass "escalate_ci_failure_hold: our-own (allowlisted author) + mapped -> builder:beads" \
        || record_fail "ci-hold our-own mapped" "got '$got'"

    got="$(ci_hold_route gastownhall/beads true someone-else)"
    [[ "$got" == *"route=[mayor]"* ]] \
        && record_pass "escalate_ci_failure_hold: contributor (non-allowlisted author) -> mayor" \
        || record_fail "ci-hold contributor" "got '$got'"

    got="$(ci_hold_route some/unmapped false quad341)"
    [[ "$got" == *"route=[mayor]"* ]] \
        && record_pass "escalate_ci_failure_hold: our-own but unmapped repo -> mayor (fallback)" \
        || record_fail "ci-hold unmapped" "got '$got'"

    got="$(ci_hold_route gastownhall/beads false quad341 GC_MPR_CI_HOLD_ROUTE_BUILDER=0)"
    [[ "$got" == *"route=[mayor]"* ]] \
        && record_pass "escalate_ci_failure_hold: GC_MPR_CI_HOLD_ROUTE_BUILDER=0 -> mayor (kill switch, even though this PR is ours)" \
        || record_fail "ci-hold toggle off" "got '$got'"

    # gm-8mmefn: an operator-authored PR gets the SAME red-CI courtesy as our
    # own PRs -- routed to the mapped rig's builder, not stranded in mayor.
    # Explicit-override case first (proves the env var actually plumbs through
    # escalate_ci_failure_hold, not just mpr_operator_accounts_allowlist in
    # isolation).
    got="$(ci_hold_route gastownhall/beads false custom-operator "GC_OPERATOR_GITHUB_LOGINS=custom-operator")"
    [[ "$got" == *"route=[builder:beads]"* ]] \
        && record_pass "escalate_ci_failure_hold: operator-authored PR (explicit allowlist) + mapped -> builder:beads" \
        || record_fail "ci-hold operator explicit mapped" "got '$got'"

    # Default-fallback case: GC_OPERATOR_GITHUB_LOGINS unset (ci_hold_route's
    # subshell never sets it when no 4th arg is given), so this exercises
    # repo-policy.py's real OPERATOR_GITHUB_LOGINS default end-to-end.
    got="$(ci_hold_route gastownhall/beads false rowan-ashcombe)"
    [[ "$got" == *"route=[builder:beads]"* ]] \
        && record_pass "escalate_ci_failure_hold: operator-authored PR (repo-policy default) + mapped -> builder:beads" \
        || record_fail "ci-hold operator default mapped" "got '$got'"

    got="$(ci_hold_route some/unmapped false rowan-ashcombe)"
    [[ "$got" == *"route=[mayor]"* ]] \
        && record_pass "escalate_ci_failure_hold: operator PR but unmapped repo -> mayor (fallback)" \
        || record_fail "ci-hold operator unmapped" "got '$got'"

    got="$(ci_hold_route gastownhall/beads false rowan-ashcombe GC_MPR_CI_HOLD_ROUTE_BUILDER=0)"
    [[ "$got" == *"route=[mayor]"* ]] \
        && record_pass "escalate_ci_failure_hold: operator PR + GC_MPR_CI_HOLD_ROUTE_BUILDER=0 -> mayor (kill switch applies uniformly)" \
        || record_fail "ci-hold operator toggle off" "got '$got'"
}

test_escalate_to_human_hold_routes() {
    local slice; slice="$(awk '/^escalate_to_human_hold\(\) \{/,/^\}$/' "$RUN_PR")"
    # escalate_to_human_hold now consults the standing-notice dedup (gm-i3ou0)
    # and the escalation reason-code registry; the sliced-out function needs both
    # defined (subshells inherit these), and a PRIVATE ARTIFACT_ROOT so the
    # marker it writes never lands in the live tree (all cases share beads#7).
    # These cases pass no metadata.json, so head_sha is empty -> the dedup
    # fail-opens to EMIT every time, which is what this routing test wants.
    . "$PACK_DIR/scripts/escalation-lib.sh"
    . "$PACK_DIR/scripts/hold-notice-lib.sh"
    local hn_root; hn_root="$(mpr_test_tmpdir hn_root)"; export ARTIFACT_ROOT="$hn_root"
    local bin; bin="$(mpr_test_tmpdir bin)"
    local calls="$bin/calls.log"
    cat > "$bin/bd" <<EOF
#!/usr/bin/env bash
echo "bd \$*" >> "$calls"
echo "Created issue: gm-cifix1 — x"
exit 0
EOF
    # gm-e96mx8: the builder route files its bead via `gc bd --rig <rig>
    # create` (rig-store) rather than the bare `bd` above (HQ-store), and
    # slings via `gc sling`. Both exit codes are independently controllable
    # per case via GC_BD_CREATE_EXIT / GC_SLING_EXIT (default 0 = success) so
    # a case can exercise "create fails" separately from "sling fails".
    cat > "$bin/gc" <<EOF
#!/usr/bin/env bash
echo "gc \$*" >> "$calls"
if [[ "\$1" == "bd" && "\$2" == "--rig" && "\$4" == "create" ]]; then
    ec="\${GC_BD_CREATE_EXIT:-0}"
    [[ "\$ec" -eq 0 ]] && echo "Created issue: gm-cifix1 — x"
    exit "\$ec"
fi
if [[ "\$1" == "sling" ]]; then
    exit "\${GC_SLING_EXIT:-0}"
fi
exit 0
EOF
    chmod +x "$bin/bd" "$bin/gc"
    local rd; rd="$(mpr_test_tmpdir rd)"
    printf '{"synthesis_category":"fix-merge"}\n' > "$rd/review-decision.json"

    # builder route: sling <rig>/builder + mpr-ci-fix bead filed in the
    # RIG's OWN store, NO mayor mail. gm-e96mx8: must be `gc bd --rig <rig>
    # create` (not bare `bd create`, which lands in the wrong store) and
    # carry `ready-to-build`, the label actual-builder/pack.toml's
    # work_query filters on — without both, the bead is invisible to the
    # builder even though the sling itself reports success.
    : > "$calls"
    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="gastownhall/beads" PR_NUMBER=7
      eval "$slice"
      escalate_to_human_hold "CI red" "builder:beads" ) >/dev/null 2>&1
    local ok=1
    grep -q '^gc sling beads/builder gm-cifix1' "$calls"         || ok=0
    grep -q '^gc bd --rig beads create.*mpr-ci-fix' "$calls"     || ok=0
    grep -q '^gc bd --rig beads create.*ready-to-build' "$calls" || ok=0
    grep -q 'mail send mayor' "$calls"                           && ok=0
    [[ $ok -eq 1 ]] \
        && record_pass "escalate_to_human_hold builder: slings beads/builder + mpr-ci-fix/ready-to-build bead filed in rig store, no mayor mail" \
        || record_fail "human-hold builder route" "calls=[$(tr '\n' ';' < "$calls")]"

    # default route: mail mayor + needs-human-review bead, NO sling.
    : > "$calls"
    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="gastownhall/beads" PR_NUMBER=7
      eval "$slice"
      escalate_to_human_hold "held for judgement" ) >/dev/null 2>&1
    ok=1
    grep -q 'mail send mayor' "$calls"      || ok=0
    grep -q 'needs-human-review' "$calls"   || ok=0
    grep -q '^gc sling' "$calls"            && ok=0
    [[ $ok -eq 1 ]] \
        && record_pass "escalate_to_human_hold default: mails mayor + needs-human-review bead, no sling" \
        || record_fail "human-hold default route" "calls=[$(tr '\n' ';' < "$calls")]"

    # gm-9hkg42: an infra-failure reason (e.g. push-denial-lib.sh's
    # local_guard_blocked, or the fix-executor-death case) is a hold a retry
    # can clear on its own — the bd bead gets an extra mpr-hold-recoverable
    # label so the dead-letter/hold listing can tell it apart from a genuine
    # judgement hold without re-reading the stored reason string.
    : > "$calls"
    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="gastownhall/beads" PR_NUMBER=7
      eval "$slice"
      escalate_to_human_hold "infra-failure: push-blocked (LOCAL GUARD): fix-merge applied + verified, but a local pre-push guard blocked the push" ) >/dev/null 2>&1
    grep -q -- '--label=mpr-hold-recoverable' "$calls" \
        && record_pass "escalate_to_human_hold default: infra-failure reason adds mpr-hold-recoverable label" \
        || record_fail "human-hold recoverable label" "calls=[$(tr '\n' ';' < "$calls")]"

    # A genuine (non-infra) hold must NOT get that label — it is not
    # recoverable by retry, and mislabeling it would send someone chasing a
    # retry that cannot help.
    : > "$calls"
    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="gastownhall/beads" PR_NUMBER=7
      eval "$slice"
      escalate_to_human_hold "held for judgement" ) >/dev/null 2>&1
    grep -q -- '--label=mpr-hold-recoverable' "$calls" \
        && record_fail "human-hold non-infra no recoverable label" "genuine hold got mpr-hold-recoverable: calls=[$(tr '\n' ';' < "$calls")]" \
        || record_pass "escalate_to_human_hold default: non-infra reason does NOT add mpr-hold-recoverable label"

    # gm-e96mx8: bead creation failing (gc bd --rig <rig> create) on the
    # builder route must not go silent — falls back to mayor mail, and no
    # sling is even attempted. Simulated via GC_BD_CREATE_EXIT rather than
    # breaking the bd stub, since bead creation now goes through `gc`, not
    # bare `bd`.
    : > "$calls"
    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="gastownhall/beads" PR_NUMBER=7 GC_BD_CREATE_EXIT=1
      eval "$slice"
      escalate_to_human_hold "CI red" "builder:beads" ) >/dev/null 2>&1
    ok=1
    grep -q 'mail send mayor' "$calls" || ok=0
    grep -q '^gc sling' "$calls"       && ok=0
    [[ $ok -eq 1 ]] \
        && record_pass "escalate_to_human_hold builder: bead creation fails -> falls back to mayor mail (not silent), no sling attempted" \
        || record_fail "human-hold builder bead-creation-fails fallback" "calls=[$(tr '\n' ';' < "$calls")]"

    # gm-e96mx8: bead creation succeeds but the sling to <rig>/builder fails
    # -> must ALSO fall back to mayor mail. This path used to be silent (a
    # WARNING log only, bead left permanently unrouted and nobody told) —
    # one of the two concrete failure modes gm-e96mx8 was filed over.
    : > "$calls"
    ( export PATH="$bin:$PATH" RUN_DIR="$rd" REPO_FULL="gastownhall/beads" PR_NUMBER=7 GC_SLING_EXIT=1
      eval "$slice"
      escalate_to_human_hold "CI red" "builder:beads" ) >/dev/null 2>&1
    ok=1
    grep -q '^gc bd --rig beads create.*mpr-ci-fix' "$calls" || ok=0
    grep -q '^gc sling beads/builder gm-cifix1' "$calls"     || ok=0
    grep -q 'mail send mayor' "$calls"                       || ok=0
    [[ $ok -eq 1 ]] \
        && record_pass "escalate_to_human_hold builder: bead filed but sling fails -> falls back to mayor mail (not silent)" \
        || record_fail "human-hold builder sling-fails fallback" "calls=[$(tr '\n' ';' < "$calls")]"
}

run_all() {
    test_repo_to_rig
    test_is_our_own_pr
    test_is_own_author_and_allowlist
    test_is_operator_pr
    test_is_operator_author_and_allowlist
    test_escalate_ci_failure_hold_routing
    test_escalate_to_human_hold_routes
}

run_all
echo
echo "ci-hold-routing tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
