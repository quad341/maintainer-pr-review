#!/usr/bin/env bash
# push-denial-lib.sh — tell a PERMANENT push denial apart from a transient
# publish failure, and detect up front when maintainer edits are unavailable on
# the head fork (gm-9m53s).
#
# THE BUG THIS EXISTS TO FIX
#
# run-pr.sh's fix-merge path treated EVERY `push_failed` from the fix executor as
# a transient network hiccup on our side. It posted "we hit a transient
# network/publish issue ... we'll retry the merge shortly" to the PR and held with
# "publish-retry: ... Held for a maintainer-side merge retry".
#
# The actual failure on gastownhall/gascity#4695 and #3961:
#
#     remote: Permission to Larkspur_Collective/gascity.git denied to quad341.
#     fatal: unable to access 'https://github.com/Larkspur_Collective/gascity.git/':
#            The requested URL returned error: 403
#
# A 403 is not a blip. The mayor re-ran #3961 specifically to test this and got
# the IDENTICAL error — deterministic, not intermittent. No retry can succeed.
#
# WHY IT HAPPENS: GitHub does not grant maintainers write access to
# ORGANIZATION-owned forks, but the API still reports maintainerCanModify=true for
# them. Both failing PRs had forkOwner=Larkspur_Collective (an Organization) and
# maintainerCanModify=TRUE. Note that mpr never read that flag in the first place
# — it attempted the push unconditionally — so a preflight built the obvious way
# ("skip when maintainerCanModify is false") would not have helped either. The
# owner-type check is the one that actually discriminates.
#
# WHY IT MATTERS MORE THAN THE NOISE: the misclassification is optimistic in the
# worst direction. It tells a maintainer "done, just retry the merge", so the PR
# looks one click from landing while being structurally unmergeable by that route.
# And each futile retry re-runs the FULL ensemble (intake + synthesis +
# fix-executor + verifier) before failing at the same push — a complete review
# cycle of quota spent on a guaranteed failure. That is why the TEXT is part of
# the fix, not cosmetic.
#
# CORRECTION (gm-6tmhd, 2026-08-04). This header used to continue: "The scheduled
# queue will not re-pick these on its own (a human-hold at an unchanged head is
# queue-terminal, and the failed push means the head never moves), so the burn
# happens precisely when a human believes the hold text and retries." BOTH clauses
# are false, and believing them is why the burn went unmeasured for a week:
#
#   - The head DOES move. These are live PRs with active contributors; every
#     contributor push is a new head and a fresh full-ensemble review.
#   - A re-pick at an UNCHANGED head is observed. gascity#3961 ran two complete
#     ensembles (qwen + claude + codex all "completed") on the identical head
#     07905067c8, 57 minutes apart, each terminating in the same PERMANENT
#     preflight hold. No human retried anything.
#
# The deeper reason the burn survives this file's fix: the preflight below is a
# preflight for the FIX EXECUTOR, not for the ENSEMBLE. run-pr.sh calls it from
# inside `case "$CATEGORY" in fix-merge|cherry-pick)`, and CATEGORY is synthesis
# OUTPUT — so the ensemble has already run in full by the time we ask whether the
# push could ever land. It saves the executor pass and nothing before it. The
# ensemble-level gate is mpr_push_hold_skip_ensemble at the bottom of this file,
# which run-pr.sh consults at intake.
#
# WHAT THIS DELIBERATELY DOES NOT DO: route the PR to the "cherry-pick" category.
# That was the filed fix shape, but cherry-pick is an ALIAS for fix-merge
# throughout mpr (run-pr.sh's `fix-merge|cherry-pick)` branch, publish-review.sh's
# matching pairs, and publish-review.sh's own header: "cherry-pick -> approve +
# (maybe) merge (V1: treated as fix-merge variant)"). Switching the category would
# relabel the run and still push to the same fork and still 403. A genuinely
# distinct cherry-pick route — apply the contributor's work on a maintainer-owned
# branch, preserve authorship, redirect the PR — is a feature with its own
# attribution rules and is tracked separately.
#
# Sourced by commands/run-pr.sh; unit-tested directly by
# tests/test-push-denial.sh (no orchestrator run, no network).

# mpr_push_failure_class STDERR_FILE
#   Classify the fix executor's push failure from its captured stderr. Echoes:
#     protected_branch  — the ref is protected; a retry cannot help
#     permanent_denial  — 403 / permission denied / auth failure; a retry cannot help
#     stale_lease       — --force-with-lease refused: someone pushed since our
#                         checkout. A retry from a FRESH checkout genuinely can
#                         succeed, so this stays retryable.
#     transient         — anything else (network, RPC, timeouts, unknown)
#
#   Only the TAIL of the file is scanned. The executor appends every git step
#   (clone, checkout, commit, push) to one stderr file, so an unrelated earlier
#   403 from a fetch could otherwise misclassify a genuinely transient push
#   failure. The push is the last thing that runs, so its signature is at the end.
#   Unreadable/empty stderr classifies as transient: with no evidence of a
#   permanent denial we keep the old, retry-friendly behavior.
mpr_push_failure_class() {
    local stderr_file="${1:-}"
    local tail_lines="${MPR_PUSH_STDERR_TAIL:-40}"
    local blob=""
    if [[ -n "$stderr_file" && -r "$stderr_file" ]]; then
        blob="$(tail -n "$tail_lines" "$stderr_file" 2>/dev/null || true)"
    fi
    if [[ -z "$blob" ]]; then
        echo transient
        return 0
    fi

    # Protected branch first: GitHub's protected-branch rejection can also carry a
    # permission-flavored word, and the remedy differs (change the rule, not the
    # credentials), so it deserves its own class.
    if grep -qiE 'GH006|protected branch|refusing to allow|branch protection' <<<"$blob"; then
        echo protected_branch
        return 0
    fi
    if grep -qiE 'Permission to .* denied|returned error: 403|HTTP 403|error: 403|Authentication failed|could not read Username|Repository not found' <<<"$blob"; then
        echo permanent_denial
        return 0
    fi
    # ── LOCAL pre-push hook rejections (gm-rs9w6) ──────────────────────────────
    # The push never left the machine: our OWN hooks refused it. Checked before
    # stale_lease and before the transient fallback, because the trailing
    # "error: failed to push some refs" line is present in EVERY failure and
    # would otherwise let these fall through to `transient` — which promises a
    # retry that cannot help. Both were observed post-gm-9m53s (#4760, #4727),
    # so this is the gap that fix did not cover, not a regression of it.
    #
    # Guard first: a guard block is the more specific signature, and a guard can
    # fire in the same run as other noise.
    if grep -qiE '\-guard: BLOCKED|ownership-guard: BLOCKED' <<<"$blob"; then
        # Infrastructure, not code. bd/Dolt unreachable, a lease server down.
        # Genuinely retryable once the dependency returns — but the operator fix
        # is "restore the dependency", not "push again", so it must not be
        # described as a network/publish blip.
        echo local_guard_blocked
        return 0
    fi
    # A failing pre-push test gate means the FIX ITSELF is bad. Deterministic:
    # the same commit re-runs the same tests and fails identically. This is the
    # one class that must also invalidate the "verified" claim in the hold text.
    if grep -qiE 'make: \*\*\* .*Error [0-9]+|tests: [0-9]+ passed, [1-9][0-9]* failed|One or more fast jobs failed|pre-push .*(gate|hook) failed' <<<"$blob"; then
        echo local_gate_failed
        return 0
    fi

    # A refused lease means the contributor pushed since our checkout — retrying
    # from a fresh checkout is the CORRECT response, so this must not be swept
    # into permanent_denial.
    if grep -qiE 'stale info|fetch first|non-fast-forward|rejected.*behind' <<<"$blob"; then
        echo stale_lease
        return 0
    fi
    echo transient
}

# mpr_push_failure_fix_is_unverified CLASS
#   True (0) when the failure PROVES the fix itself is not good, so the hold text
#   must not claim it was "applied + verified".
#
#   Only local_gate_failed qualifies. Every other class means the fix was never
#   examined — the push was refused for reasons unrelated to its content (403,
#   protected branch, stale lease, unreachable store, network). Calling those
#   unverified would be as wrong in the other direction.
#
#   This exists because gascity#4760 held with "fix-merge applied + verified"
#   while its own pre-push gate had just reported 47 passed, 4 FAILED. The
#   verification step and the push gate did not run the same tests, and the hold
#   inherited the optimistic half.
mpr_push_failure_fix_is_unverified() {
    [[ "${1:-}" == "local_gate_failed" ]]
}

# mpr_push_failure_is_permanent CLASS
#   True (0) when no retry of the same operation can succeed.
mpr_push_failure_is_permanent() {
    case "${1:-}" in
        # local_gate_failed is permanent in the only sense that matters here:
        # re-running the identical commit against the identical gate produces the
        # identical failure. Unlike the others it is fixable by CHANGING THE FIX,
        # not by retrying the push — so offering a retry is the wrong advice.
        permanent_denial|protected_branch|local_gate_failed) return 0 ;;
        *) return 1 ;;
    esac
}

# mpr_maintainer_push_available REPO_FULL PR_NUMBER
#   Can we push a maintainer commit to this PR's head branch? Echoes:
#     available            — same-repo branch, or a personal fork (the normal case)
#     unavailable_org_fork — head fork is ORGANIZATION-owned; GitHub does not grant
#                            maintainer write access there, whatever
#                            maintainerCanModify claims
#     unknown              — a lookup failed; caller should PROCEED (never block a
#                            legitimate fix-merge on a flaky API call)
#
#   The same-repo check matters and is not incidental: when the PR head is a branch
#   in the upstream repo itself, headRepositoryOwner is our OWN org, and treating
#   "owner is an Organization" as disqualifying would refuse to push to a branch we
#   fully own. isCrossRepository is what separates those.
mpr_maintainer_push_available() {
    local repo="${1:-}" pr="${2:-}"
    if [[ -z "$repo" || -z "$pr" ]]; then
        echo unknown
        return 0
    fi

    local view
    view="$(gh pr view -R "$repo" "$pr" --json isCrossRepository,headRepositoryOwner 2>/dev/null || echo '')"
    if [[ -z "$view" ]]; then
        echo unknown
        return 0
    fi

    # `tostring`, NOT `// empty`: jq's alternative operator treats FALSE as absent,
    # so `.isCrossRepository // empty` yields "" for a same-repo PR — which would
    # fall through to `unknown` and silently drop the same-repo fast path.
    local cross
    cross="$(jq -r '.isCrossRepository | tostring' <<<"$view" 2>/dev/null || echo '')"
    if [[ "$cross" == "false" ]]; then
        echo available
        return 0
    fi
    if [[ "$cross" != "true" ]]; then
        echo unknown
        return 0
    fi

    local owner
    owner="$(jq -r '.headRepositoryOwner.login // empty' <<<"$view" 2>/dev/null || echo '')"
    if [[ -z "$owner" ]]; then
        echo unknown
        return 0
    fi

    local owner_type
    owner_type="$(gh api "users/$owner" --jq '.type // empty' 2>/dev/null || echo '')"
    case "$owner_type" in
        Organization) echo unavailable_org_fork ;;
        User)         echo available ;;
        *)            echo unknown ;;
    esac
}

# mpr_cherry_pick_offer [REPO] [PR]
#   The concrete way out of a permanent push denial (gm-ubcxn). Before this
#   existed, these notices named "the cherry-pick route" as if it were a thing
#   you could go and do — and it was not: `cherry-pick` was an ALIAS for
#   fix-merge throughout mpr, so selecting it relabelled the run and pushed to
#   the same fork and 403'd again. A reader following that advice found nothing
#   at the end of it. Now there is a real command, so the notice names it, with
#   the actual repo and PR substituted when the caller knows them.
#
#   The ordering in this text is not decoration. Per gm-hc2gv the normal
#   sequence is ASK THE CONTRIBUTOR FIRST and fall back to taking custody only
#   after roughly a week of silence — a notice that led with the command would
#   turn "we finished your work with you" into "we took your work", which is the
#   distinction the whole route was designed around.
mpr_cherry_pick_offer() {
    local repo="${1:-}" pr="${2:-}"
    local target
    if [[ -n "$repo" && -n "$pr" ]]; then
        target="--repo $repo --pr $pr"
    else
        target="--repo <owner/repo> --pr <number>"
    fi
    printf '%s' " HOW TO LAND IT: ask the contributor first — a comment inviting them to pull our change in, or to grant access, is the right opening move and usually the fastest (gm-hc2gv). If that goes unanswered for about a week, mpr can replay their work onto a maintainer-owned branch and merge that: 'gc maintainer-pr-review cherry-pick-pr $target --dry-run' to preview, then re-run with GC_MPR_CHERRY_PICK_ENABLED=1 to execute. It merges with a MERGE COMMIT so their authorship survives intact (a squash would re-attribute their work to us), and it closes their PR with an explanation only after ours has actually landed. See docs/cherry-pick-route.md — the three cheaper routes there need no new machinery and are worth trying first."
}

# mpr_push_denial_recovery_note BUNDLE HELD_DIR
#   gm-rs9w6: naming the maintainer commit by SHA is worthless once the throwaway
#   clone that held it is gone — `git cat-file -e` on #4760's 8ec8cdbf1a9e and
#   #4680's 04503cd244f9 both answer "malformed object name", because the commit
#   was never anywhere but a /var/tmp dir we deleted. A notice may only cite a SHA
#   if it also says where the object still LIVES. Emits that clause, or nothing
#   when the rescue failed — silence is correct there, since promising a recovery
#   artifact that does not exist is the same lie one level down.
mpr_push_denial_recovery_note() {
    local bundle="${1:-}" held="${2:-}"
    local out=""
    if [[ -n "$bundle" ]]; then
        out=" THE COMMIT IS RECOVERABLE: it is banked as a git bundle at $bundle — fetch it with 'git fetch $bundle HEAD' from a checkout of the contributor branch (do NOT go looking for the bare SHA; it exists in no repository)."
    fi
    if [[ -n "$held" ]]; then
        out+=" The working clone that produced it was RETAINED at $held instead of being deleted, but that is a convenience, not a second copy of record: it is swept like any other /var/tmp work dir (mpr's own reap after GC_MPR_HELD_TTL_MIN, or a host janitor pruning stranded dirs sooner — one #4976 clone was already gone within days). The bundle above is the durable artifact; recover from it, not by hunting for this clone."
    fi
    if [[ -z "$out" ]]; then
        out=" WARNING: the maintainer commit could NOT be banked and the clone that held it is gone — the SHA above resolves nowhere and the fix must be re-derived from scratch. Do not spend time hunting for the object."
    fi
    printf '%s' "$out"
}

# mpr_push_denial_hold_reason CLASS COMMIT [BUNDLE] [HELD_DIR] [REPO] [PR] [CATEGORY] [IS_OWN]
#   The escalate_to_human_hold reason. It must NOT start with "publish-retry:" for
#   a permanent class — that prefix is what tells a maintainer to retry, and the
#   retry is the futile full-ensemble burn.
#
#   IS_OWN (gm-h5kb9g) is the literal string "true" iff the PR is our OWN
#   pipeline's PR (ci-gate-lib.sh's is_our_own_pr) — e.g. gastownhall/gascity#4933,
#   quad341's own same-repo branch deploy/ga-w7a2xm-gate. Every class's text
#   otherwise assumes an outside contributor authored the held PR — "the
#   contributor branch", "the contributor's PR", a cherry-pick offer to land
#   someone else's work on a maintainer-owned branch — all of which are wrong,
#   and misled the mayor's hold triage into reading our own PR as a stranger's.
#   Optional; omitting it (every existing caller passes 7 or fewer args) defaults
#   to "false" and reproduces today's text byte-for-byte.
#
#   BUNDLE/HELD_DIR (gm-rs9w6) are where the unpushed maintainer commit was
#   rescued to. They are appended to every class: the commit is destroyed by the
#   same `rm -rf` regardless of WHY the push failed, so every one of these notices
#   was citing a dead SHA. Omitting both is allowed and yields an explicit
#   "could not be banked" warning rather than a bare SHA.
#
#   REPO/PR (gm-ubcxn) let the two PERMANENT classes name a runnable
#   cherry-pick-pr invocation instead of gesturing at "the cherry-pick route".
#   Both are optional and the text degrades to placeholders without them, so
#   existing callers keep working unchanged.
#
#   CATEGORY (gm-qrhtjm) is synthesis's verdict on the CONTRIBUTOR'S PR
#   (fix-merge/cherry-pick) as of this run. Threaded only into local_gate_failed's
#   text below, where naming it inline is what lets that notice tell "our fixup"
#   and "their PR" apart without a cross-reference. Optional; omitting it just
#   drops the parenthetical, so existing callers keep working unchanged.
mpr_push_denial_hold_reason() {
    local class="${1:-}" commit="${2:-}" bundle="${3:-}" held="${4:-}"
    local repo="${5:-}" pr="${6:-}" category="${7:-}" is_own="${8:-false}"
    local short="${commit:0:12}"
    local reason=""
    case "$class" in
        permanent_denial)
            if [[ "$is_own" == "true" ]]; then
                # gm-h5kb9g: no contributor to cherry-pick from and nothing to
                # ask them — this is already our own PR, so the offer below is
                # simply dropped rather than adapted.
                reason="push-denied (PERMANENT): fix-merge applied + verified${short:+ (commit $short)}, but pushing the maintainer commit to our own branch was DENIED (403 / permission). This is not transient, and it is NOT a contributor change request — this is already our own PR, so a permission denial here means our push credentials or the branch's own permissions need attention. DO NOT retry this run: a retry re-runs the full ensemble and fails at the same push."
            else
                reason="push-denied (PERMANENT): fix-merge applied + verified${short:+ (commit $short)}, but pushing the maintainer commit to the contributor branch was DENIED (403 / permission). This is not transient — GitHub does not grant maintainer write access to organization-owned forks, whatever maintainerCanModify reports. DO NOT retry this run: a retry re-runs the full ensemble and fails at the same push.$(mpr_cherry_pick_offer "$repo" "$pr")"
            fi
            ;;
        protected_branch)
            if [[ "$is_own" == "true" ]]; then
                reason="push-denied (PERMANENT): fix-merge applied + verified${short:+ (commit $short)}, but the target branch is PROTECTED and refused the push. Not transient — retrying cannot change a branch protection rule. This is already our own PR, so the only fix is a rule change — there is no separate contributor branch to fall back to."
            else
                reason="push-denied (PERMANENT): fix-merge applied + verified${short:+ (commit $short)}, but the target branch is PROTECTED and refused the push. Not transient — retrying cannot change a branch protection rule. Needs either a rule change or the contributor's work applied on a maintainer-owned branch.$(mpr_cherry_pick_offer "$repo" "$pr")"
            fi
            ;;
        stale_lease)
            local pushed_by="the contributor pushed"
            [[ "$is_own" == "true" ]] && pushed_by="another push landed on the branch"
            reason="publish-retry: fix-merge applied + verified${short:+ (commit $short)}; the push was refused because $pushed_by since our checkout. A fresh run re-checks out and can succeed — NOT a contributor change request."
            ;;
        local_gate_failed)
            # Deliberately never says "verified" and never offers a retry. This is
            # the ONE class where the failure is evidence about the fix itself:
            # our own pre-push gate ran the tests and they failed. gascity#4760
            # held as "applied + verified" while its gate reported 47 passed,
            # 4 FAILED — the verification step and the push gate do not run the
            # same suite, and the hold inherited the optimistic half.
            #
            # gm-qrhtjm: the label used to be "push-denied (FIX IS BAD)". On
            # gastownhall/gascity#5472 the operator read that as a verdict on the
            # CONTRIBUTOR's fix while synthesis had actually scored the PR a mild
            # fix-merge — the notice means our own maintainer-side fixup commit
            # failed our own gate, and the PR's review verdict never changed. Two
            # changes fix that: never say bare "fix" here (say "fixup" for OUR
            # commit, spell out "the contributor's PR" for theirs), and name the
            # untouched verdict inline so a reader is never left to cross-reference
            # synthesis_category elsewhere in the hold bead to tell the two apart.
            #
            # gm-h5kb9g: gastownhall/gascity#4933 was OUR OWN same-repo branch, so
            # "the contributor's PR" was never true there — is_own swaps in
            # ownership-neutral wording for both the category note and the
            # judgement clause below.
            local category_note=""
            if [[ -n "$category" ]]; then
                if [[ "$is_own" == "true" ]]; then
                    category_note=" (PR verdict unchanged: $category)"
                else
                    category_note=" (contributor PR verdict unchanged: $category)"
                fi
            fi
            local judgement_note="not a judgement on the contributor's PR"
            [[ "$is_own" == "true" ]] && judgement_note="not a judgement on the PR itself — this is our own PR, and only the fixup failed"
            reason="push-denied: OUR FIXUP UNVERIFIED${category_note} — a maintainer-side fixup commit was applied${short:+ (commit $short)}, but OUR OWN pre-push test gate rejected it: the gate ran the tests and they FAILED. This is a failure of OUR fixup, ${judgement_note}. The fixup is NOT verified, whatever the earlier verifier step reported — the two do not run the same suite. DO NOT retry the push and DO NOT use --no-verify — the same commit fails the same tests, and bypassing the gate would land known-broken code. The FIXUP has to change. See fix-executor.stderr.txt in the run dir for which tests failed."
            ;;
        local_guard_blocked)
            # gm-9hkg42: the "infra-failure: " prefix is not decoration — it is
            # the exact string order-review-queue.py's infra-shaped-human-hold
            # block (gm-8zz8qa) matches on to record this as a FAILED attempt
            # instead of "processed", so ordinary backoff retries it instead of
            # stranding it until a human runs clear-hold. Without the prefix
            # this hold was correctly diagnosed as retryable in prose and then
            # never actually retried — the exact bug that stranded #4772,
            # #4882, and #4976 as bundles nobody replayed. is_own must not
            # touch this prefix.
            local not_the_fault="NOT the fix and NOT the contributor"
            [[ "$is_own" == "true" ]] && not_the_fault="NOT the fix (this is our own PR — there is no contributor either way)"
            reason="infra-failure: push-blocked (LOCAL GUARD): fix-merge applied + verified${short:+ (commit $short)}, but a local pre-push guard blocked the push before it left the machine — typically the push-ownership-guard unable to reach bd/Dolt. This is infrastructure, $not_the_fault. A retry CAN succeed once the dependency is reachable again, so the action is to restore bd/Dolt and re-run — not to push harder. See fix-executor.stderr.txt for the guard's own message."
            ;;
        *)
            local branch_desc="the contributor branch"
            [[ "$is_own" == "true" ]] && branch_desc="our own branch"
            reason="publish-retry: fix-merge applied + verified${short:+ (commit $short)}; the push of the maintainer commit to $branch_desc failed (transient network/publish). Held for a maintainer-side merge retry — NOT a contributor change request."
            ;;
    esac
    printf '%s%s' "$reason" "$(mpr_push_denial_recovery_note "$bundle" "$held")"
}

# mpr_push_denial_preflight_reason OWNER [REPO] [PR]
#   The hold reason when we detect up front that we cannot push, and therefore do
#   not run the fix executor at all. Naming the owner makes the diagnosis checkable
#   without opening the run dir. REPO/PR are optional and only sharpen the
#   cherry-pick offer into a runnable command (gm-ubcxn).
mpr_push_denial_preflight_reason() {
    local owner="${1:-the head fork}" repo="${2:-}" pr="${3:-}"
    printf '%s' "push-denied (PERMANENT, preflight): the head fork is owned by '$owner', an ORGANIZATION. GitHub does not grant maintainers write access to organization-owned forks even when maintainerCanModify reports true, so a fix-merge push would be denied with a 403. Skipped the fix executor rather than burning a full ensemble pass on a guaranteed failure.$(mpr_cherry_pick_offer "$repo" "$pr")"
}

# ── THE ENSEMBLE-LEVEL GATE (gm-6tmhd) ───────────────────────────────────────
#
# Everything above saves the fix-executor pass. This section saves the ENSEMBLE,
# which is where the quota actually goes (4 model runs vs 1).
#
# The marker mirrors the arch-hold marker in hold-notice-lib.sh deliberately —
# same per-PR directory, same atomic-write discipline, same first/last timestamp
# pair, same "sourcing is silent, only _set writes" contract — because run-pr.sh
# consults both at the same point for the same reason (gm-zgdcz's pre-ensemble
# short-circuit, added after OFClient#1943 ran 8 ensembles in ~27h on one head).
# A reader who knows one knows the other.
#
# WHY A SEPARATE MARKER RATHER THAN REUSING arch-hold.json: the two holds have
# different clear conditions and must not clear each other. An arch-hold is
# cleared by a human blessing or a superseding gate version; a push-hold is
# cleared only by the head fork's OWNERSHIP changing, which no gate version and
# no human review can affect. Folding them together would let an arch-bless
# silently re-enable a fix-merge that GitHub will still refuse.

# mpr_push_hold_path ARTIFACT_ROOT OWNER REPO PR
#   Print the per-PR push-hold marker path, co-located with the other per-PR
#   markers under <artifact_root>/<owner>-<repo>/pr-<N>/. Creates the parent dir.
#   Same signature and layout as mpr_arch_hold_path.
mpr_push_hold_path() {
    local artifact_root="$1" owner="$2" repo="$3" pr="$4"
    local dir="${artifact_root}/${owner}-${repo}/pr-${pr}"
    mkdir -p "$dir" 2>/dev/null || true
    local abs
    abs="$(cd "$dir" 2>/dev/null && pwd)" || abs="$dir"
    printf '%s/push-hold.json\n' "$abs"
}

# mpr_push_hold_active MARKER_FILE
#   Pure read. Return 0 (HELD) iff a readable marker file exists, else 1.
mpr_push_hold_active() {
    local marker="$1"
    [[ -n "$marker" && -f "$marker" && -r "$marker" ]]
}

# mpr_push_hold_set MARKER_FILE HEAD_SHA FORK_OWNER [REASON_CODE]
#   Side-effecting (atomic write). Records/refreshes the push-hold. Preserves an
#   existing first_held_ts so the marker shows how long the PR has been
#   structurally unmergeable-by-fix-merge. Always returns 0 — a marker-write
#   failure must never abort the hold it is only describing.
#
#   fork_owner is the load-bearing field, not decoration: it is the ONLY thing
#   whose change can legitimately invalidate this hold, so skip_ensemble compares
#   it and a mismatch forces a real re-review.
mpr_push_hold_set() {
    local marker="$1" head="${2:-}" fork_owner="${3:-}" code="${4:-org_fork}"
    [[ -n "$marker" ]] || return 0
    local now first_ts=""
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -f "$marker" && -r "$marker" ]]; then
        first_ts="$(jq -r '.first_held_ts // empty' "$marker" 2>/dev/null || echo "")"
    fi
    [[ -n "$first_ts" ]] || first_ts="$now"
    local tmp="${marker}.tmp.$$"
    # The redirect is inside the group so an unwritable parent fails silently:
    # bash reports a failed `> file` on its own stderr BEFORE jq ever runs, and
    # this helper is called from the hold path, where a marker-write failure is
    # not something the operator needs to see mid-hold.
    if { jq -n \
        --arg head "$head" --arg owner "$fork_owner" --arg code "$code" \
        --arg first "$first_ts" --arg last "$now" \
        '{
            push_hold: true,
            reason_code: $code,
            head_sha: $head,
            fork_owner: $owner,
            first_held_ts: $first,
            last_held_ts: $last
        }' > "$tmp"; } 2>/dev/null; then
        mv -f "$tmp" "$marker" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
    else
        rm -f "$tmp" 2>/dev/null || true
    fi
    return 0
}

# mpr_push_hold_clear MARKER_FILE
#   Side-effecting. Remove the marker. Idempotent — a missing marker is success.
#   The legitimate caller is a fork-ownership change (or an operator forcing a
#   re-evaluation); returns 0 iff no marker remains.
mpr_push_hold_clear() {
    local marker="$1"
    [[ -n "$marker" ]] || return 0
    rm -f "$marker" 2>/dev/null || true
    [[ ! -e "$marker" ]]
}

# mpr_push_hold_skip_ensemble MARKER_FILE LIVE_SHA LIVE_FORK_OWNER
#   Return 0 iff re-running the ensemble on this PR cannot produce a different
#   outcome than the standing push-hold, so the whole 4-model pass can be skipped
#   and the prior run dir reused.
#
#   ALL THREE must hold:
#     1. a marker exists                  — nothing is held otherwise
#     2. the head is UNCHANGED            — new commits are new code and deserve a
#                                           real review, even on a fork we cannot
#                                           push to. This is the clause that keeps
#                                           the gate from silencing live PRs.
#     3. the fork owner is UNCHANGED      — the hold's entire cause. If the PR were
#                                           re-pointed at a personal fork, or the
#                                           org transferred the repo, fix-merge
#                                           becomes available again and the hold
#                                           must not outlive it.
#
#   Any missing/empty input returns 1 (do the real review). Failing toward the
#   expensive-but-correct path is the same discipline mpr_maintainer_push_available
#   uses for `unknown`, and for the same reason: a flaky lookup must never be able
#   to silence a contributor's PR.
mpr_push_hold_skip_ensemble() {
    local marker="$1" live="${2:-}" live_owner="${3:-}"
    [[ -n "$live" && -n "$live_owner" ]] || return 1
    mpr_push_hold_active "$marker" || return 1
    local prev prev_owner
    prev="$(jq -r '.head_sha // empty' "$marker" 2>/dev/null || echo "")"
    [[ -n "$prev" && "$prev" == "$live" ]] || return 1
    prev_owner="$(jq -r '.fork_owner // empty' "$marker" 2>/dev/null || echo "")"
    [[ -n "$prev_owner" && "$prev_owner" == "$live_owner" ]]
}

# mpr_push_hold_adopt_prior_run MARKER_FILE PREV_RUN_DIR LIVE_SHA FORK_OWNER
#   Bridge for PRs that were ALREADY held when this gate shipped. Returns 0 (and
#   writes the marker) iff the previous run ended in a push denial at this exact
#   head, so the standing hold can be honoured without re-deriving it.
#
#   WHY THIS IS NOT COSMETIC: the skip path needs a marker, and a marker is only
#   written by a run that reached the gate. Without this bridge, every PR already
#   sitting in a push-denied hold — the entire population this bead is about,
#   #3961 included — would pay one more full ensemble before the gate could ever
#   engage. That is precisely the cost we are here to remove, and it would be
#   spent re-deriving a verdict the prior run dir already records.
#
#   The evidence is the prior run's own human-hold.json: mpr wrote that reason,
#   the "push-denied" prefix is asserted by tests/test-push-denial.sh, and the
#   head is compared against the live SHA independently. The fork owner is
#   supplied by the caller's live probe, not read from the artifact — so this
#   never adopts a hold on a fork that has since become pushable.
#
#   Fails closed: any missing file, unreadable JSON, mismatched head, or a hold
#   reason that is not a push denial returns 1 and the ensemble runs normally.
mpr_push_hold_adopt_prior_run() {
    local marker="${1:-}" prev_run="${2:-}" live="${3:-}" owner="${4:-}"
    [[ -n "$marker" && -n "$prev_run" && -n "$live" && -n "$owner" ]] || return 1
    [[ -d "$prev_run" ]] || return 1
    local hold="$prev_run/human-hold.json"
    [[ -f "$hold" && -r "$hold" ]] || return 1

    local reason
    reason="$(jq -r '.reason // empty' "$hold" 2>/dev/null || echo "")"
    [[ "$reason" == push-denied* ]] || return 1

    # The hold must belong to THIS head. metadata.json is the run's own record of
    # what it reviewed; a run dir whose head we cannot read proves nothing.
    local prev_head
    prev_head="$(jq -r '.head_sha // empty' "$prev_run/metadata.json" 2>/dev/null || echo "")"
    [[ -n "$prev_head" && "$prev_head" == "$live" ]] || return 1

    mpr_push_hold_set "$marker" "$live" "$owner"
    return 0
}

# mpr_fix_merge_unavailable_guidance OWNER
#   The GROUND-TRUTH FACTS block review-pr.sh injects into the synthesis input when
#   the head fork is organization-owned (gm-6tmhd item 2).
#
#   Synthesis is otherwise instructed — correctly, and in bold — to PREFER
#   fix-merge and to treat request-changes as a last resort that starves
#   contributors. On these PRs that preference is unsatisfiable, and the result is
#   the worst of both: a fix-merge verdict the orchestrator refuses at the executor
#   gate, so the contributor gets neither a merge nor an actionable review. This
#   text removes the option and redirects the SAME maintainer-absorbs-the-work
#   instinct into the one channel that still reaches the contributor — a fix plan
#   written out for them to apply.
#
#   Deliberately does NOT tell synthesis to close, reject, or deprioritize the PR.
#   The change may be perfectly good; only our ability to push to the branch is
#   missing, and nothing about that is the contributor's fault.
mpr_fix_merge_unavailable_guidance() {
    local owner="${1:-the head fork}"
    cat <<EOF
- FIX-MERGE IS UNAVAILABLE ON THIS PR (deterministic, checked against the GitHub API this run).
  The head fork is owned by '$owner', an ORGANIZATION. GitHub does not grant maintainers
  write access to organization-owned forks, and it reports maintainerCanModify=true on exactly
  these PRs anyway — so that field is not evidence of anything here. Any maintainer commit we
  prepare would be rejected with a 403 at push time.
  THEREFORE: do NOT choose fix-merge or cherry-pick. They cannot land, and choosing one
  produces a held PR with no review the contributor can act on — strictly worse for them than
  an honest answer.
  INSTEAD:
    * If the change is shippable as-is, choose auto-merge — merging their branch needs no
      push to their fork and works normally.
    * If it needs work, choose request-changes and WRITE THE FIX OUT IN FULL in the
      contributor draft: the exact edit, file and line, as a diff or a copy-pasteable snippet.
      This is the one case where request-changes is NOT contributor starvation — it is the only
      channel left to us, so the draft must carry everything we would have applied ourselves.
      Be explicit that the ask exists because we cannot push to an org-owned fork, that it is a
      GitHub limitation and not a problem with their work, and that ticking "Allow edits by
      maintainers" will not change it.
EOF
}

# mpr_push_denial_contributor_note CLASS
#   The tail appended to the contributor-facing comment. For a permanent denial we
#   must NOT promise a retry — the old text said "nothing needed from you ... we'll
#   retry the merge shortly", which is false and leaves the contributor waiting on
#   something that will never happen. Say what is true and what would unblock it,
#   without blaming them for a fork setting that is usually their org's policy.
mpr_push_denial_contributor_note() {
    case "${1:-}" in
        permanent_denial)
            printf '%s' "_Heads-up: we prepared a small maintainer-side fix for this PR, but we cannot push it to your branch — GitHub does not grant maintainers write access to forks owned by an organization, so our push was denied. Nothing is wrong with your change. We will apply the work from our side instead; if you would rather push it yourself, ticking \"Allow edits by maintainers\" will not help here (it is an org-fork limitation), but you are very welcome to pull our suggested change in._"
            ;;
        protected_branch)
            printf '%s' "_Heads-up: we prepared a small maintainer-side fix for this PR, but your branch is protected and refused our push. Nothing is wrong with your change — we will apply the work from our side instead._"
            ;;
        local_gate_failed)
            # Our fix, our failing tests. Say so plainly and take it on ourselves;
            # the contributor must not read this as a request to change anything.
            printf '%s' "_Heads-up: we prepared a maintainer-side fix for this PR and our own pre-push test gate rejected it — the fault is in our fix, not in your change, and there is nothing for you to do. We are reworking it on our side and will follow up here._"
            ;;
        local_guard_blocked)
            printf '%s' "_Heads-up: a maintainer-side tooling check on our end blocked our push to this branch — an infrastructure issue of ours, nothing to do with your change and nothing needed from you. The review stands; we will land it once our tooling is back._"
            ;;
        *)
            printf '%s' "_Heads-up: we hit a transient network/publish issue pushing the one-line maintainer test-bound to this branch — nothing needed from you. The review stands; we'll retry the merge shortly._"
            ;;
    esac
}

# mpr_fix_diff_comment_block RUN_DIR COMMIT BUNDLE HELD_DIR
#
# Render the maintainer fix we could NOT push as a patch the contributor can
# actually apply, for appending to the push-denied PR comment.
#
# WHY (operator, 2026-08-05): "we really need to be publishing diffs if we can't
# push people's branches... saying we fixed something and not sharing it is a bit
# mean." mpr_push_denial_contributor_note already tells the contributor they are
# "very welcome to pull our suggested change in" — and then never showed it. The
# fix existed only as a local bundle nobody outside this machine could read.
#
# Worse, before gm-rs9w6 banked it, the commit was DESTROYED by the cleanup
# rm -rf. gastownhall/gascity#3961 was told "fix-merge applied + verified (commit
# d513d63f6)" and that SHA is unreachable today — we named a commit we had
# already deleted. Banking stopped the destruction; this stops the silence.
#
# Emits nothing (rc 1) when there is no recoverable artifact, so the caller can
# append unconditionally.
mpr_fix_diff_comment_block() {
    local run_dir="${1:-}" commit="${2:-}" bundle="${3:-}" held="${4:-}"
    local patch=""

    # Prefer the retained clone: the executor produces ONE maintainer commit, so
    # <commit>^..<commit> renders exactly the change and nothing of the
    # contributor's own work.
    if [[ -n "$held" && -d "$held/.git" && -n "$commit" ]]; then
        patch="$(git -C "$held" format-patch --stdout "${commit}^..${commit}" 2>/dev/null || true)"
    fi
    # Fall back to the bundle — the clone may already have been swept.
    #
    # CAVEAT, and it is the common case: mpr_bank_unpushed_commit creates the
    # bundle as `<base>..HEAD`, which is a THIN bundle — it records <base> as a
    # prerequisite instead of including it. An empty repo cannot unbundle that
    # ("does not have the prerequisite commits"), so this route only succeeds
    # for a self-contained bundle. That is a real limit of the banked artifact,
    # not of this renderer: the retained clone (held_dir) is the reliable route,
    # and it is retained precisely on push failure, which is when we get here.
    # We degrade to rc 1 rather than emit a broken block.
    if [[ -z "$patch" && -n "$bundle" && -s "$bundle" ]]; then
        local tmp
        tmp="$(mktemp -d 2>/dev/null)" || tmp=""
        if [[ -n "$tmp" ]]; then
            if git -C "$tmp" init -q 2>/dev/null \
               && git -C "$tmp" fetch -q "$bundle" 2>/dev/null; then
                patch="$(git -C "$tmp" format-patch --stdout FETCH_HEAD^..FETCH_HEAD 2>/dev/null || true)"
            fi
            rm -rf "$tmp" 2>/dev/null || true
        fi
    fi

    [[ -n "$patch" ]] || return 1

    # GitHub hard-caps a comment body at 65536 chars and the draft + denial note
    # already consume some of it. Truncate rather than lose the whole comment to
    # a 422 — a clipped patch plus the artifact path still beats silence.
    local limit=40000
    local clipped=""
    if [[ "${#patch}" -gt "$limit" ]]; then
        patch="${patch:0:$limit}"
        clipped=1
    fi

    printf '\n\n<details>\n<summary><b>The maintainer fix we could not push — apply it with <code>git am</code></b></summary>\n\n'
    printf 'Save this as `fix.patch` and run `git am fix.patch` on your branch, or apply the hunks by hand. Authorship of your own commits is untouched.\n\n'
    printf '```diff\n%s\n```\n' "$patch"
    if [[ -n "$clipped" ]]; then
        printf '\n_This patch was truncated at %s characters to fit a GitHub comment. Ask us and we will attach the full patch._\n' "$limit"
    fi
    printf '\n</details>\n'
    return 0
}
