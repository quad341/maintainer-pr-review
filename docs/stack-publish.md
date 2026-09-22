# Stack publish — bottom-up merge walker (gm-b2hf31 phases 3a + 3c part-2)

The final phase of stack support. Phases 1–2 detect stacks and synthesize
them as one logical change (see [`stack-aware-synthesis.md`](stack-aware-synthesis.md));
this command *acts* on that synthesis. Given any PR in a stack, it walks the
stack from the bottom up and merges each member as its own gates pass —
landing what it can and holding only what it must.

It implements three of the operator-confirmed rules from the epic:

> **Merge bottom-to-top, ship as gates pass.** Each PR merges as soon as its
> own merge gates pass — don't wait for the rest of the stack. *(rule 2)*

> **No "atomic" hold.** Even if a PR appears to be scaffolding that only its
> descendants use, ship it. *(rule 3)*

> **A blocked PR in the middle doesn't block the rest.** *(rule 5)*

Authorship preservation (rule 4) is handled downstream by `publish-review`'s
authorship-check helper — see [`authorship-preservation.md`](authorship-preservation.md).

## Where it sits in the pipeline

```
detect_stacks (order-review-queue.py)   → groups open PRs into stacks
        │
stack-review.sh                         → ONE synthesis call on the full
        │                                  stack diff; caches stack-wide +
        │                                  per-PR sub-verdicts
        ▼
stack-publish.sh   ◄── you are here      → walks the stack bottom-up,
        │                                  dispatching each member to…
        ▼
publish-review.sh                        → applies the per-member decision
        │                                  to GitHub (merge / approve / …)
        ▼
authorship-check.sh                      → post-merge verdict: did the
                                           contributor stay the author?
```

`stack-publish` never reviews or synthesizes itself — it auto-invokes
`stack-review` if no cache exists, then orchestrates `publish-review` per
member. It is pure orchestration over already-decided sub-verdicts.

## Invocation

```bash
# Dry run — no GitHub state changes, no env gate needed. Inspect the plan.
gc maintainer-pr-review stack-publish --pr <bottom-pr> --repo <owner/repo> --dry-run

# Live merge — requires the explicit per-invocation opt-in.
GC_MPR_STACK_PUBLISH_ENABLED=1 \
gc maintainer-pr-review stack-publish --pr <any-member-pr> --repo <owner/repo>
```

`--pr` may be **any** member of the stack — the walker resolves the whole
stack from the cache and always starts at the bottom. Flags:

| flag | effect |
| ---- | ------ |
| `--dry-run` | pass `--dry-run` to every `publish-review`; **bypasses the live gate**; no GitHub writes |
| `--force-stack-review` | force a fresh synthesis read even if a cache exists |
| `--no-retarget` | skip base-ref retargeting after each merge (see *Retargeting* below) |

Prints the path to `stack-publish-result.json` on stdout.

## The live gate (and why it exists)

Live runs **require `GC_MPR_STACK_PUBLISH_ENABLED=1`**. Without it (and
without `--dry-run`) the command exits **10** with a message naming the
variable. Stack-aware merges are new and high-blast-radius — a single
invocation can land several PRs to a default branch — so the gate keeps an
accidental or automated run from triggering merges. It is a deliberate
human-in-the-loop checkpoint, not a config knob.

> **Auto-triggering this from the unattended queue is phase 3c part-1, and is
> on hold pending an operator decision** — removing the per-invocation opt-in
> is an autonomy/safety posture change that intersects per-repo `auto_merge`
> policy and the `standing-order-no-agent-merges-upstream` rule. Today the
> command is operator-invoked only.

## Topology: base→head trees and flattened stacks

`detect_stacks` emits a multi-member stack in one of two shapes, and the walker
classifies which (recorded as `topology` in the result):

**`base_head`** — members chained by base→head refs (`B.base_ref ==
A.head_ref`). A GitHub PR has exactly **one** base ref, so each non-bottom
member has exactly one parent and the component is always a **tree**
(single-parent DAG) — never a general DAG with join nodes:

- **Linear chain** `A ← B ← C` — bottom merges, the rest follow in order.
- **Branching tree** `A ← {B, C}`, `B ← D` — each subtree is independent.

Because there are no join nodes, a position-ordered (BFS) walk is always a
valid topological order.

**`flattened`** — every member sits on the default branch (`base=main`) with
positional `"<root>.<N>"` branch names; `detect_stacks`'s dotted-branch pass
groups them by shared author + root, ordered by `N` (gm-b2hf31). quad341's
gascity stacks are this shape. There is **no base→head chain**: the ordering
comes entirely from the `detect_stacks` position, and the walker treats the
stack as a linear chain where each member's parent is the immediately-lower
member by position. A hold still cascades bottom-to-top (the higher member
logically builds on the lower even though both are on `main`), but **no
retargeting happens** — the members already sit on the destination branch (see
*Retargeting* below).

A flattened component is *all-roots* by construction (no member's base is any
member's head), and the dotted pass only regroups PRs the base→head pass left
standalone, so the two shapes never mix within one `stack_id`. Any other shape
— some-but-not-all roots, a self-loop, or a member unreachable from the root —
is rejected as malformed (exit 6).

## Hold propagation: subtree, not siblings

A member **holds** when it is not safe to merge: a `request-changes` /
non-publishable category, `CONFLICTING` mergeability, a missing run dir, or
"published but did not merge" (e.g. queued for auto-merge). When a member
holds:

- its **own subtree** (itself + all descendants) is held — descendants record
  `held_by_ancestor: <parent number>` with reason `"ancestor #N held"`;
- **siblings and independent subtrees keep going** — this is rule 5. A
  request-changes in one branch of a diamond does not stop the other branch.

In a pure linear stack this reduces to the original behavior: a hold at
position *k* stops everything from *k* upward (they're all descendants).

## Retargeting

After a member merges, the walker retargets the **next member's base ref**
from its parent's head branch to the bottom-of-stack base ref (typically
`main`). This is on by default; `--no-retarget` disables it.

It is necessary because `publish-review` merges with `--delete-branch=false`,
so GitHub's automatic base-retarget (which fires only on branch deletion)
does **not** happen. Without explicit retargeting, a child PR would try to
merge into its now-already-merged parent's head branch instead of the stack's
true destination. In a tree, each child retargets off **its own** parent's
merged head — not "the last thing merged," which is the wrong reference once
branches exist.

Retargeting applies only to `base_head` stacks. A **flattened** stack's
members already sit on the destination branch (`base=main`), so there is no
parent head ref to retarget off and rewriting `main → main` would be a no-op;
the walker skips retargeting entirely for them (and the result's `retarget`
field reports `false`).

## Exit codes

| code | meaning |
| ---- | ------- |
| `0`  | walked (all reachable members processed) or stopped cleanly with a recorded reason |
| `2`  | argument error — missing/invalid `--pr` or `--repo`, unknown flag |
| `3`  | repo not in maintained scope |
| `4`  | `--pr` is not in the repo's open-PR set |
| `5`  | standalone PR (`stack_size == 1`) — use `run-pr` instead |
| `6`  | **malformed stack shape** — multiple roots, a cycle, or a detached member; indicates a stale cache or a contributor mid-rebase, neither safe to merge through |
| `7`  | underlying `stack-review` invocation failed |
| `8`  | cache missing or malformed |
| `9`  | a `publish-review` invocation failed |
| `10` | live invocation without `GC_MPR_STACK_PUBLISH_ENABLED=1` |

Exit `6` was *"branching stack refused"* before phase 3c part-2 (branching is
now supported), and *"any all-roots stack refused"* before flattened-stack
support (the all-roots shape is now classified `flattened` and walked). It is
now reserved for genuinely malformed shapes — a mix of base→head edges and
disconnected roots, a self-loop, or a detached member / cycle. In normal
operation `detect_stacks` emits only well-formed `base_head` trees or
`flattened` all-roots stacks, so this path is dormant — defense-in-depth
against a stale or tampered cache.

## Result file

The walker writes `stack-publish-result.json` as a sibling of the stack cache
and echoes its path on stdout.

**Top level:**

| field | type | notes |
| ----- | ---- | ----- |
| `walked_at` | string | ISO-8601 UTC timestamp |
| `repo` | string | `owner/repo` |
| `stack_id`, `stack_size`, `cache_key`, `cache_path` | — | stack identity, mirrored from the cache |
| `bottom_base_ref` | string | the stack's true destination (e.g. `main`) |
| `topology` | string | `"base_head"` (base→head chain/tree) or `"flattened"` (all members on the default branch, ordered by position) |
| `walk_shape` | string | `"linear"` or `"tree"` (a `flattened` stack is always `"linear"`) |
| `dry_run` | bool | true when invoked with `--dry-run` |
| `retarget` | bool | false when `--no-retarget` was passed **or** the stack is `flattened` (which never retargets) |
| `outcome` | string | `"walked"` or `"stopped"` |
| `stop_reason` | string | set when a (linear) walk stopped early |
| `merged_count`, `held_count` | int | tallies |
| `members` | array | per-member records, bottom-first |

**Per-member record:**

| field | type | notes |
| ----- | ---- | ----- |
| `number`, `position` | int | PR number; position in the stack |
| `category` | string | the per-PR sub-verdict from synthesis |
| `run_dir` | string | the member's review run directory |
| `mergeable_at_publish` | string | GitHub mergeability at publish time |
| `publish_status` | string | result of the `publish-review` call |
| `merged` | bool | did this member actually land |
| `publish_result_path` | string | path to the member's `publish-result.json` |
| `held` | bool | true if the member was held |
| `hold_reason` | string | why it was held |
| `parent_num` | int \| null | parent PR number; `null` for the stack root |
| `held_by_ancestor` | int \| null | the ancestor PR number whose hold cascaded here |

## Phase status

| phase | scope | status |
| ----- | ----- | ------ |
| 3a | bottom-up walker, linear stacks, per-invocation gate | shipped (commit `ecb0078`) |
| 3b | authorship preservation (rule 4) | shipped — see [`authorship-preservation.md`](authorship-preservation.md) |
| 3c part-2 | tree/branching walker, subtree holds, per-parent retarget | shipped (commit `0297462`) |
| 3c part-1 | queue auto-trigger | **on hold** — operator decision on the autonomy/safety gate |
| done-when #5 | pilot on a live stack on a maintained repo | pending operator + a live stack |

### Pilot procedure (when a real stack lands)

1. `--dry-run` first; read `stack-publish-result.json` and confirm the plan
   (shape, order, which members would hold and why).
2. Then a live run with `GC_MPR_STACK_PUBLISH_ENABLED=1`.
3. Surface anything that surprises us — it informs whether part-1
   (auto-trigger) is safe to enable and on which repos.

## Tests

`tests/test-stack-publish.sh` — 114 assertions across 16 scenarios (linear
happy-path, mid-stack hold, conflicting bottom, queued-but-unmerged, gate on/
off, dry-run bypass, standalone, unknown PR, cache miss → auto stack-review,
diamond merge, branch-hold isolation, ancestor-cascade-but-not-siblings,
branching dry-run, **flattened happy-path** (dotted stack, both merge, no
retarget, position-derived parents), and **flattened mid-hold cascade**).
Runs under `tests/run-all.sh`. The genuinely-malformed-shape rejections
(self-loop, mixed-roots, detached/cycle → exit 6) are unreachable through
real `detect_stacks` output and remain untested-by-construction defense-in-
depth — see the NOTE in the test file.

## Related

- [`stack-aware-synthesis.md`](stack-aware-synthesis.md) — phases 1–2, the
  synthesis this command consumes.
- [`authorship-preservation.md`](authorship-preservation.md) — rule 4, applied
  downstream by `publish-review`.
- Epic `gm-b2hf31`; sibling mpr work `gm-7yo02r` (rebase-as-default),
  `gm-4als58` (synthesis CodeQL), `gm-azd1ly` (flake-rerun budget).
