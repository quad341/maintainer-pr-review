# Human-hold blocks merge of our own PRs (`gm-nua2l`)

An open mpr **human-hold** on one of *our own* PRs must **prevent merge**, not just
notify. Operator-blessed 2026-06-07.

## The bug

A human-hold was advisory. `escalate_to_human_hold` wrote run-dir artifacts +
the standing notice ([`human-hold-dedup.md`](human-hold-dedup.md)) and mailed the
mayor — but nothing stopped the PR from merging:

1. **GitHub-native auto-merge fires out-of-band.** When an immediate `gh pr merge`
   is blocked (e.g. a required check still pending), `publish-review.sh` falls back
   to `gh pr merge --auto` so the PR lands when checks pass. That enablement lives
   **on GitHub**, not in our process. A *later* mpr run that human-holds the PR
   never cancels it, so GitHub merges on green regardless of the hold.
2. **A later autonomous run has no memory of the hold.** The hold artifacts are
   per-run (in an ephemeral run dir). A new head (force-push) makes the order-queue
   re-pick the PR; that fresh run re-evaluates from scratch and may pick
   `auto-merge`/`fix-merge` and merge.

Observed: `gastownhall/gascity#3151` and `#3194` were both human-held (scope /
bundling) yet auto-merged on green. `#3194` landed a ~700-line undocumented
retention feature under a CI-fix title (since reverted).

> "refinery" is the gastown factory's term for the work cycle, **not** a separate
> merge path. The only executable PR merge in the city is mpr's
> `publish-review.sh` → `gh pr merge`, so the fix lives entirely in this pack.

## The fix

Three coordinated moves. Moves #1 and #3 are **scoped to our own PRs**
(`is_our_own_pr`: author login in `GC_MPR_OWN_AUTHORS` — `gm-8pbn9s`:
allowlist-only, same-repo-ness is never checked): the marker is never
written for a contributor's PR, and the merge chokepoints never block one
either (operator: *"from us; other reviewers can do what they want"*). Kill-switch
`GC_MPR_HOLD_BLOCKS_MERGE=0` restores the old notify-only behavior for these
two.

Move #2 (cancel pending native auto-merge) is **unconditional — contributor
PRs included, and not gated by the kill-switch** (`gm-y4gs6z`). See its
section below for why.

### 1. A persistent per-PR merge-block marker

`escalate_to_human_hold`, on a hold for one of our PRs, writes
`<artifact_root>/<owner>-<repo>/pr-<N>/merge-block.json` (beside `run.lock` and
`hold-notice.json`). Helpers live in `scripts/hold-notice-lib.sh`:

| Helper | Role |
|---|---|
| `mpr_merge_block_path ROOT OWNER REPO PR` | the marker path (creates the parent dir) |
| `mpr_merge_block_active MARKER` | pure read — marker exists ⟹ **ours + held** (no `gh` call) |
| `mpr_merge_block_set MARKER HEAD REASON CODE [VERDICT]` | atomic write; preserves `first_blocked_ts`, `verdict` on an empty arg (`gm-0yv9h`), and `origin_reason`/`origin_code` always (`gm-givwkh`, see below) |
| `mpr_merge_block_origin_reason MARKER` / `mpr_merge_block_origin_code MARKER` | pure read — the FROZEN original cause/code, empty if none was ever recorded |
| `mpr_merge_block_clear MARKER` | remove (idempotent) |

It is a **separate** marker from `hold-notice.json` on purpose: the notice marker
is a write-every-hold dedup record (keyed by `signature`+`head`, never cleared);
this is a **gate** with an explicit set/clear lifecycle. Because the marker is
written *only* for our-own holds, the merge chokepoints just check "does it exist"
— cheap, and scope-correct by construction.

It deliberately **persists across head changes.** A force-push does **not** clear a
hold; only an explicit operator/mayor clear does. That is the safety property —
once a human is flagged, a mere re-push can't silently re-enable the autonomous
merge.

### 2. Cancel pending native auto-merge

`escalate_to_human_hold` calls a shared helper, `mpr_disarm_pending_merge`
(`scripts/ci-gate-lib.sh`): `gh pr merge --disable-auto` (best-effort; a no-op
if none is enabled), then `gh pr edit --remove-label status/merge-queued` if a
label was passed. This closes move #1 of the bug — GitHub will not land the PR
on green while it's held. **This is load-bearing:** blocking our own code
paths is insufficient on its own, because a previously-enabled native
auto-merge merges entirely outside them.

**Unlike moves #1 and #3, this call is NOT scoped to `is_our_own_pr` and NOT
gated by `GC_MPR_HOLD_BLOCKS_MERGE`** (`gm-y4gs6z`). It sits immediately after
— but deliberately outside — the `is_our_own_pr` block that sets the marker.
Rationale: a contributor PR can carry a real GitHub-native auto-merge armed by
an earlier mpr run (e.g. after a `fix-merge` publish) just as easily as one of
our own, and the main branch's approval rule can be `0` — a `request-changes`
review alone does not stop a green build from merging. Observed live on
`gastownhall/gascity#5569`: the operator's request-changes ruling on a
contributor PR would have been overridden by an already-armed auto-merge if
the mayor's agent hadn't disabled it by hand. `publish-review.sh`'s
`request-changes` and `close-superseded` arms call the same helper for the
same reason — a hold isn't the only disposition that needs to retract a
pending auto-merge.

### 3. Block the autonomous merge chokepoints

When the marker is active, the two autonomous merge seams refuse to act and
re-assert the hold (never silently overriding the category — `gm-jqhba5`):

- `attempt_merge_with_ci_gate` (`scripts/ci-gate-lib.sh`) — every merge-intent
  category (`auto-merge`, and `fix-merge`/`cherry-pick` after the fix) funnels
  here; the check is the first thing it does, before any CI poll or `publish`.
- `merge_after_fix_with_docs_revalidation` (`commands/run-pr.sh`) — also guards
  the `gm-xhc25` no-op auto-close, so a held PR isn't auto-*closed* either.

So the hold **wins over** `synthesis=fix-merge` **and** a docs-render fix-merge
directive.

### Re-asserting without becoming unfalsifiable (`gm-givwkh`)

`escalate_to_human_hold` always overwrites the marker's `reason`/`reason_code`
with whatever it's called with — including its own re-assertion message — so a
naive re-check that quoted the marker's *current* `.reason` back into a new
"Original cause: ..." wrapper would compound: each re-check would re-wrap the
previous re-check's own derived text, forever. `mpr_merge_block_set` instead
also writes `origin_reason`/`origin_code`, set **once** from whatever `reason`/
`reason_code` held the first time the marker was set (mirroring the
`first_blocked_ts` preserve-forever pattern) and never touched again. The
`ci-gate-lib.sh` re-assertion reads *only* `origin_reason`/`origin_code`
(`mpr_merge_block_origin_reason`/`_code`), so the message it hands back to
`escalate_to_human_hold` always quotes the TRUE original cause inline — e.g.
`Original cause: "scope/bundling concern" [ambiguous-needs-discussion]` — no
matter how many times the gate has already re-checked. A marker written before
this field existed has no `origin_reason` yet; it adopts whatever `reason`/
`reason_code` it already held the first time it's re-`set` under this version,
and a marker somehow active with no recorded cause at all falls back to saying
so explicitly rather than fabricating one.

`escalate_to_human_hold` also takes an optional third `EXPLICIT_CODE` arg so a
caller that already knows the cause's code (like this re-assertion, quoting
`origin_code`) can pass it straight through into `human-hold.json`'s
`reason_code` field instead of relying on the historical regex-inference over
`reason` text (which only recognizes the two registered mayor-escalation
codes and would otherwise come up empty for a mechanical/re-asserted hold).

### Extending the pattern: arch-hold and the second merge chokepoint (`gm-3yl88u`)

Two more self-referential call sites shared this exact defect and were fixed
the same way. `attempt_merge_with_ci_gate`'s **arch-hold** branch (right below
the merge-block branch above) used to hand `escalate_to_human_hold` a fixed
"Architectural-significance hold stands on this PR" string on every
re-assertion — true, but uninformative, and structurally the same
restate-your-own-existence defect `gm-givwkh` fixed for merge-block. Unlike
merge-block, arch-hold's `summary`/`metric_ids` need **no** origin-freeze:
`mpr_arch_significance_hold`'s standing-marker branch reads `summary` back
from the existing marker unchanged, and every other branch derives it freshly
from the real detector signal — it is never fabricated from the hold's own
re-assertion text the way merge-block's plain `.reason` could be. So
`mpr_arch_hold_summary`/`mpr_arch_hold_metric_ids` are plain pure-read
helpers (no `_origin_*` pair needed), and the re-assertion just quotes the
latest value directly: `Original cause: "M3 subprocess-baseline-grew
(scope=all)" [M3]`.

`run-pr.sh`'s `merge_after_fix_with_docs_revalidation` — the post-fix-executor
merge chokepoint for the docs-render repair path — is a near-exact structural
twin of `attempt_merge_with_ci_gate`, with the same two branches in the same
order, and had carried the same two self-referential messages since before
`gm-givwkh` (out of scope at the time — see that bead's notes). Both are now
fixed identically: the merge-block branch quotes
`mpr_merge_block_origin_reason`/`_origin_code` and threads the code through
`escalate_to_human_hold`'s explicit-code arg; the arch-hold branch quotes
`mpr_arch_hold_summary`/`_metric_ids`. Wording stays "the post-fix
docs-render path" / "the post-fix path", matching this call site's existing
phrasing rather than the CI-gate's "the autonomous pipeline".

## Clearing a hold

```bash
gc maintainer-pr-review clear-hold --repo <owner/repo> --pr <number-or-url>
```

Removes the merge-block marker (and resets the standing hold-notice, so a
genuinely new hold re-notifies), then **completes the blessed merge** (`gm-0yv9h`).
It's a no-op (exit 0) on a PR with no active block.

### Why clear-hold must finish the merge (`gm-0yv9h`)

Clearing the marker alone stranded the PR OPEN *forever*. Two autonomous merge
paths are both dead after a clear:

1. **Native auto-merge is off.** `escalate_to_human_hold` ran `gh pr merge
   --disable-auto` (move #2 below), so `autoMergeRequest: null`. Nothing re-enabled
   it — GitHub had nothing to land on green.
2. **The order-queue skips a held head.** `order-review-queue.py::first_due_pr`
   treats a recorded `human_hold` on the current head as terminal and skips it;
   clearing the marker doesn't change the queue state.

So a CLEAN, mergeable, auto-merge-verdict PR (observed: `gascity#3261`) sat OPEN
until a human ran `gh pr merge` by hand — *every* bless needed one.

### What clear-hold does now

The merge-block marker records the **synthesis verdict** in play when the hold
fired (`merge-block.json.verdict`). On a clear, when **all** of these hold:

- the recorded verdict is `auto-merge`,
- the PR is OPEN and mergeable (`MERGEABLE`/`UNKNOWN`) on the **same head** the
  verdict was recorded against, and
- the repo's policy allows auto-merge (`repo-policy.py auto_merge_enabled`),

clear-hold re-enables native auto-merge, mirroring `publish-review.sh`: an
immediate `gh pr merge --<method>`, falling back to `gh pr merge --auto --<method>`
so GitHub lands it on green. It uses the **EXISTING verdict** — it never re-runs
`run-pr`, which would re-detect the arch/M-gate and re-hold (the load-bearing
constraint). See [below](#why-clear-hold-must-also-release-the-queue-gm-nbtvc)
for what a clear does to the order-queue state — it is *not* the unconditional
no-op it once was.

A **fix-merge** verdict (or any non-`auto-merge` verdict) is **not** merged — a
fix-merge still needs its fixups applied via a `run-pr` fix-merge pass first. A PR
whose **head moved** since the hold is not merged either: the blessed diff changed,
so the queue re-reviews the new head. In those cases `clear-hold` un-holds and lets
the autonomous pipeline reconsider, exactly as before.

An operator running `publish-review` directly is unaffected by the gate — the block
lives at the **orchestrator** layer (`run-pr.sh` / the CI gate), so a deliberate
operator publish is operator authority and bypasses it.

### Why clear-hold must also release the queue (`gm-nbtvc`)

Finishing the merge above still left one path stranded: a PR blessed via
**arch-hold alone**, or via a **fix-merge**/other non-`auto-merge` verdict, whose
head never moves again. `order-review-queue.py::first_due_pr` treats an
unchanged head with `last_status="processed"` as terminal — the *only* way back
to "due" on that same head is a retryable `last_status="failed"` or a
gate-version/CodeQL re-derivation (`rederive_due`, see
[`arch-hold-invalidation.md`](arch-hold-invalidation.md)). Neither covers a
human clearing a hold, so the PR sat invisible to the autonomous queue until
some unrelated push happened to bump its head — a blessed PR with nothing left
to do but wait for a stray push that might never come.

`clear-hold` now calls `order-review-queue.py --release-hold <owner/repo>#<N>`
after every hold it actually clears, dropping that PR's queue-state entry
outright. This routes it through the **same** head-mismatch path a fresh push
would: unconditionally due on the queue's next tick, so every downstream gate
(arch-hold re-derivation, CodeQL, the mergeable guard, publish policy) still
runs exactly as it would for any other pick. This is safe specifically because
a durable arch-bless at the current head (`gm-vhy1v`) is what stops a fresh
review from re-arming the *same* hold — releasing the entry only touches Cache
1 (the queue's own bookkeeping), never the hold-decision markers (Cache 3); see
the three-cache model in
[`arch-hold-invalidation.md`](arch-hold-invalidation.md). A missing entry is a
harmless no-op, not an error — the queue may never have recorded the PR (e.g.
cleared before its first autonomous run).

**Skipped when the merge already completed or armed** (`MB_MERGE_COMPLETED`):
if `complete_auto_merge` above just merged the PR directly, or enabled native
auto-merge to land it on green, the PR either isn't open anymore or is about to
merge out-of-band. A queue re-pick in that gap would run a full fresh `run-pr`
review and risk re-arming the very hold this run just cleared — the original,
narrower "queue's terminal-skip is correct here" reasoning still applies to
exactly this one case. Every *other* outcome of a clear — arch-hold alone, a
fix-merge/other verdict, a policy-disallowed or do-not-merge PR, a
moved/conflicting head, or a failed merge attempt — releases the entry.

## Knobs

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_HOLD_BLOCKS_MERGE` | `1`/`0` (`1`) | Master switch for moves #1/#3 (our-own-PR marker + merge-chokepoint block). `0` = old notify-only behavior for those two. Does **not** gate move #2 — cancelling a pending native auto-merge runs unconditionally regardless of this knob (`gm-y4gs6z`). |
| `GC_MPR_CLEAR_HOLD_AUTOMERGE` | `1`/`0` (`1`) | `gm-0yv9h`. `0` = `clear-hold` only removes the markers and never completes the merge (the pre-`gm-0yv9h` behavior). |
| `GC_MPR_OWN_AUTHORS` | csv (empty) | Author logins that are "ours" (`gm-8pbn9s`: the *sole* determinant, same-repo-ness is never checked; shared with the CI-hold routing). |
| `GC_MPR_ARTIFACT_ROOT` | path (`.gc/maintainer-pr-review`) | Where the per-PR marker dir lives (shared with `run.lock` / `hold-notice.json`). |

## Scope boundary

This covers the **mpr autonomous pipeline** only. The `actual/` side-lane
`deployer` / `reviewer` prompts mention `gh pr merge` but are separate agent roles
governed by their own merge-authority rules (`actual/tests/test-merge-authority.sh`),
not the mpr auto-pipeline this bead is about.

## Tests

`tests/test-human-hold-blocks-merge.sh` — the pure marker lifecycle
(path/active/set/clear, `first_blocked_ts` preserved, head refreshed), the verdict
the marker now carries (`gm-0yv9h`: recorded, preserved on an empty re-set,
overwritten otherwise), a `clear-hold` round-trip (clears the marker + resets the
notice; idempotent; usage errors), the **merge-completion** path with `gh` stubbed
(an `auto-merge` verdict on a current/mergeable head merges; fix-merge, a moved
head, the `GC_MPR_CLEAR_HOLD_AUTOMERGE=0` kill-switch, and a policy that disallows
auto-merge each do *not*; a blocked immediate merge falls back to `--auto`), and
contract-greps that `escalate_to_human_hold` sets the marker + records the verdict
+ `--disable-auto` under `is_our_own_pr` + the kill-switch, that both chokepoints
consult the marker (with the block *preceding* publish in the CI gate), that
`clear-hold` completes the merge from the recorded verdict (gated, policy-aware),
and that `clear-hold` is registered. Also: `origin_reason`/`origin_code`
(`gm-givwkh`) are set on first write, preserved byte-for-byte across any number
of later re-assertions while `reason`/`reason_code` keep updating normally, a
legacy marker with no `origin_reason` yet adopts its existing `reason` the
first time it's re-`set`, and the read-only origin helpers agree with direct
marker reads and degrade to empty (not an error) on a missing marker; plus
contract-greps that `escalate_to_human_hold` accepts an explicit code and
writes `reason_code`, and that the CI-gate re-assertion reads
`mpr_merge_block_origin_reason`/`_code` (not raw `.reason`) and threads the
code through to `escalate_to_human_hold`.

A FUNCTIONAL section (`gm-y4gs6z`) slices `escalate_to_human_hold` out of
`run-pr.sh` (as `test-ci-hold-routing.sh` does) but additionally sources
`ci-gate-lib.sh` for real and routes `gh` through `tests/lib/fake-gh.sh`, so
`is_our_own_pr` and `mpr_disarm_pending_merge` both run unmocked. "Ours" is
decided by `GC_MPR_OWN_AUTHORS` + the PR's author login (`gm-8pbn9s`), not by
`FAKE_GH_CROSS_REPO` — the case sets both an author and a matching/foreign
`FAKE_GH_CROSS_REPO` value together so the scenario stays realistically
shaped (our own pushes are same-repo, a contributor's is a fork) without
implying `isCrossRepository` drives the outcome. A non-allowlisted author:
holding it still reaches `gh pr merge --disable-auto` + the label removal
while the merge-block marker correctly stays unset. An allowlisted author (an
own PR): both the disarm and the marker fire. The CONTRACT layer was split
accordingly: separate checks that the marker stays gated on `is_our_own_pr`
+ the kill-switch, that the disarm call is present in the function's full
body, that it is specifically ABSENT from the `is_our_own_pr`-gated
sub-block (proving it's unconditional), and that the shared helper itself
contains both real `gh` flags — plus two case-arm greps confirming
`publish-review.sh`'s `request-changes` and `close-superseded` arms call the
same helper.

`tests/test-ci-gate.sh` — every other scenario there stubs
`mpr_merge_block_active` to always return false, so it separately exercises the
"marker already active" branch for real: with the real `hold-notice-lib.sh`
sourced and a marker whose `.reason`/`.reason_code` have already been
overwritten by a prior re-assertion, `attempt_merge_with_ci_gate` must still
quote the original `origin_reason`/`origin_code` — not that stale latest
text — when it re-asserts. A sibling real-marker scenario there
(`gm-3yl88u`) does the same for arch-hold: a real marker set once via
`mpr_arch_hold_set`, and the re-assertion must quote its `summary`/
`metric_ids` inline.

`tests/test-arch-significance-hold.sh` — the marker-lifecycle unit block
covers `mpr_arch_hold_summary`/`mpr_arch_hold_metric_ids` (`gm-3yl88u`)
alongside the rest of the marker lifecycle: both agree with a direct `jq`
read, a later `_set` changes the value returned (no freeze, unlike
merge-block's origin fields), and both degrade to empty — not an error — once
the marker is cleared. `tests/test-human-hold-blocks-merge.sh`'s CONTRACT
layer additionally pins that `attempt_merge_with_ci_gate`'s arch-hold branch
references both helpers, and that `merge_after_fix_with_docs_revalidation`'s
body references all four helpers across its two branches
(`mpr_merge_block_origin_reason`/`_origin_code` and
`mpr_arch_hold_summary`/`_metric_ids`) — the same defect, the same fix,
pinned at the second call site.
