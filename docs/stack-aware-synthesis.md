# Stack-aware synthesis (gm-b2hf31 phases 2 + 2b)

Phase 2 of stack support. Builds on phase 1 (stack detection and metadata in
the queue) by changing the synthesis pass so it sees the **whole stack** as
one logical change, not the bottom PR in isolation. Phase 2b (this doc, plus
the run-pr.sh consumer) wires the stack-aware cache into the queue's per-PR
runs, so a stacked PR's per-PR synthesis call is replaced with a sub-verdict
read from the stack-wide synthesis cache.

## What "stack-aware synthesis" means

When the queue selects a PR that's part of a multi-member stack
(`stack_size > 1`), the synthesis pass runs ONCE for the whole stack, with:

- the **full stack diff** (cumulative diff from `bottom.base` to `top.head`)
- each stack member's intake (qwen + claude + codex) outputs
- the per-PR metadata so the synthesizer can map sub-verdicts back

The synthesis output carries a stack-wide category PLUS a
`## Per-PR Verdicts` block mapping each PR number to its own sub-verdict.
Phase 3 (bottom-to-top publish) consumes those sub-verdicts to merge each
PR in order as its gates pass.

For `stack_size == 1` (a standalone PR), nothing changes — the existing
per-PR synthesis pipeline runs unchanged.

## Why this matters

Per-PR synthesis on a stacked PR mis-classifies the change:

- The bottom PR looks like dead scaffolding (no callers on main yet).
- The middle PR looks like a no-op (its consumer is in the top PR).
- The top PR's review demands files only the bottom PR adds.

The synthesis prompt already includes vibe-maintainer language about
*never blaming the contributor for stacking correctly* (synthesis-prompt.txt
sections 74-95), but it can only act on that when it can SEE the whole
change.

## Architecture

```
queue picks a PR in a stack
   │
   ▼
run-pr.sh: handle_stack (existing — recursive parent processing)
   │
   ▼
run-pr.sh: attempt_stack_aware_review
   │
   ├── invoke stack-review.sh --pr N --repo R
   │     │
   │     ├── detect_stacks → multi-member? If not, exit 5 (standalone)
   │     ├── cache hit (same (number, head_oid) set across members)
   │     │     → emit cache path, exit 0 (no LLM calls)
   │     └── cache miss
   │           ├── for each member: refresh intake via
   │           │     GC_MPR_INTAKE_ONLY=1 review-pr.sh
   │           │     (the 3 ensemble intakes run; per-PR synthesis is skipped)
   │           ├── single stack-wide synthesis pass with full stack diff
   │           │     + all per-PR intakes, using synthesis-prompt-stack.txt
   │           ├── parse `## Per-PR Verdicts` into a per-PR map
   │           ├── persist to:
   │           │     .gc/state/maintainer-pr-review/stacks/
   │           │       <repo>/<stack_id>/<key>/synthesis.json
   │           ├── patch each member's run_dir/review-decision.json with the
   │           │     stack-derived sub-verdict (category, stack_sub_verdict,
   │           │     stack_id, stack_cache_key)
   │           └── exit 0 (emit cache path)
   │
   ├── exit 5 (standalone) → return 1; run-pr.sh runs the per-PR review-pr path
   ├── exit 0 (multi-member) → read this PR's run_dir from
   │                            cache._meta.members[number==N].run_dir;
   │                            adopt as $RUN_DIR
   └── other exit            → log warning, return 1, fall back to per-PR path
   │
   ▼
run-pr.sh: refresh_locals_from_run_dir + ci-gate + publish (as before)
```

The stack run_dir's review-decision.json already carries the sub-verdict
category and stack provenance, so the downstream pipeline (ci-gate,
publish, deep-review, etc.) consumes it exactly as if review-pr.sh had
produced it.

## Cache key

`<repo>/<stack_id>/<sha_hash>` where `sha_hash` is the SHA-256 of the
sorted `(pr_number, head_oid)` tuples for every PR in the stack. Any
push to any stack member changes the hash and forces a re-synthesis.

`stack_id` is the bottom PR number (set in phase 1).

## Per-PR sub-verdict shape

The stack synthesis output's `## Per-PR Verdicts` block follows this
contract:

```
## Per-PR Verdicts

- #1234 — auto-merge — bottom of stack, clean, ready
- #1235 — fix-merge — depends on #1234; needs base rebase after #1234 lands
- #1236 — request-changes — substantive design question for contributor
```

Parser rules:

- Each line begins with `- #<number> — <category> — <one-line rationale>`.
- `<category>` is one of: `auto-merge | fix-merge | cherry-pick |
  request-changes | close-superseded`.
- If the synthesizer omits a PR, the per-PR sub-verdict defaults to the
  stack-wide `## Category`.

Phase 3 (publish) reads these sub-verdicts in stack-position order
(bottom-to-top) and merges each PR as its own gates pass; a blocked
mid-stack PR holds itself but does NOT block independent peers.

## Cost amortization

For a 5-PR stack going through the queue, phase 2b drops the number of
synthesis calls from 5 (one per-PR each) to 1 (one stack-wide). The
ensemble intakes still run per PR — 15 calls — but the stack-wide
synthesis sees the whole change once.

| stack size | per-PR synth before | per-PR synth after | stack synth | total LLM calls |
|------------|---------------------|--------------------|-----------:|----------------:|
| 1          | 1                   | 1                  |          0  |            4    |
| 2          | 2                   | 0                  |          1  |            7    |
| 5          | 5                   | 0                  |          1  |           16    |

The first PR in a stack to enter the queue pays the full cost
(intakes for all members + stack synth). Subsequent PRs in the same
stack cache-hit on every member's intake AND on the synthesis cache,
so they read their sub-verdict for free.

## INTAKE_ONLY mode

`GC_MPR_INTAKE_ONLY=1` makes review-pr.sh exit cleanly after the
ensemble intake stage, writing a stub `review-decision.json` with
`category: "intake-only"` and `intake_only: true`. stack-review.sh sets
the env when it invokes review-pr.sh to refresh a stack member's intake
artifacts — the per-PR synthesis pass is wasted work because
stack-review computes its own with the full stack diff. The stub
review-decision.json gets overwritten with the real stack-derived
sub-verdict in stack-review.sh's post-synthesis patch step.

Direct INTAKE_ONLY invocations are also useful for cheap intake refresh
when only the intake artifacts are needed (e.g. a reviewer wanting the
ensemble's per-PR opinions without paying for synthesis).

## What this phase does NOT do

- Phase 3 (bottom-to-top publish loop) is separate. This phase
  produces the per-PR sub-verdicts and wires them into each PR's
  run_dir, but the existing per-PR `publish-review.sh` flow is what
  acts on the sub-verdict. No new merge strategy yet.
- The phase still works when the stack is a single PR — exit 5 falls
  back to the existing per-PR synthesis path with no behavior change.
- No new merge strategy. Authorship preservation (rule 4 of the bead)
  is enforced by phase 3.

## Stack detection modes (gm-b2hf31)

`detect_stacks` (scripts/order-review-queue.py) supports two per-repo modes,
selected by the `stack_detection` key in `scripts/repo-policy.py`:

- **`base_ref`** (default — every repo unless opted out) — walk `base→head`
  ref chains: PR B is stacked on PR A when `B.baseRefName == A.headRefName`.
  Correct for stacks submitted with chained bases.

- **`dotted_branch`** (opt-in; enabled for gascity) — ALSO reconstruct stacks
  whose members were all flattened onto the default branch (`base=main` on
  every member) but carry positional branch names `<root>.<N>` — e.g.
  `ga-ihrikr.1` / `.3` / `.4`. This is how quad341 submits stacks on gascity:
  the stack relationship lives in the branch naming + PR body, NOT the base
  refs, so `base→head` walking sees only standalone PRs and misses the stack
  entirely. (This was the root cause of the long-standing "no live stack to
  pilot" conclusion — the stacks were open the whole time, just invisible to
  base-ref detection.)

  The dotted pass is **strictly additive**: it only regroups PRs the
  `base→head` pass left standalone (`size==1`), so it never alters a genuine
  `base→head` stack and a repo on `base_ref` behaves exactly as before.
  Candidates are grouped by `(author_login, root)` — **same author required**,
  so two unrelated PRs that merely share a root token never merge. A group
  needs ≥2 members; positions are renumbered 0-indexed (gaps from a
  merged-out member like `.2` collapse) and the lowest position becomes the
  bottom (`stack_id`).

  Limitation: a flattened stack with a mid-chain PR by a *different* author
  won't fully merge under the same-author guard (quad341's stacks are
  single-author, so this doesn't bite the pilot). Robustness follow-ups —
  PR-body "stacked behind #N" parsing, gascity bead-dep cross-check (the
  "and/or bead deps" half of done-when #1), or commit-ancestry — can layer on
  later without changing this contract.

## Pilot stack availability

**Update 2026-05-29 (root cause found).** The bead specifies "pilot against a
real quad341 stack." Earlier scans (2026-05-21/28/29) concluded "no quad341
stacks are open" — but that rested on `base_ref`-only detection. quad341
submits stacks on gascity flattened onto `main` (see "Stack detection modes"
above), so `base→head` walking saw only standalone PRs. The stacks were open
the whole time.

With `stack_detection="dotted_branch"` enabled for gascity, mpr now detects
them. As of 2026-05-29 the live gascity queue surfaces three multi-PR stacks:

- `#2762 → #2770 → #2777` (ga-ihrikr.1/.3/.4) — 3-PR quad341 stack (dotted)
- `#2774 → #2778` (ga-yxnz9x.2/.3) — 2-PR quad341 stack (dotted)
- `#2750 → #2751` (reese-holt's drain/*) — 2-PR base→head stack the default
  detector already handled

The fixture tests (test-stack-detect.sh — +8 dotted/policy cases) cover the
detection logic without network. The live SYNTHESIS pilot (review a stack as
one unit) can now run on any of the above. The live PUBLISH half stays
operator-gated (`GC_MPR_STACK_PUBLISH_ENABLED` + held 3c part-1).

## Test surface

`tests/test-stack-synthesis.sh` (36 assertions) covers the parsing /
caching library:

- Stack-aware synthesis input builder produces the expected sections
  (full stack diff, per-PR intakes labelled).
- Per-PR Verdicts parser extracts the mapping correctly.
- Missing PR in Per-PR Verdicts falls back to the stack-wide category.
- Cache key changes when any member's head_oid changes.

`tests/test-stack-review.sh` (30 assertions) covers the orchestrator:

- Happy path: cache file written, per-PR sub-verdicts present, cache
  metadata (repo, stack_id, members[*].run_dir) populated.
- Cache hit: second run reuses cache without re-synthesizing (mtime
  unchanged).
- `--force` bypasses cache.
- Standalone PR → exit 5, no synthesis.
- Unknown PR → exit 4.
- Each member's review-decision.json is patched with the stack
  sub-verdict + provenance fields.

`tests/test-run-pr-stack-aware.sh` (12 assertions) covers the run-pr.sh
consumer (via fragment extraction + `gc` shim):

- Happy path: stack-review exit 0 with valid cache → RUN_DIR adopted.
- Standalone PR (exit 5) → fall back to per-PR review.
- Generic failure (exit 7, arbitrary non-zero/non-5 via the `gc` shim) → fall
  back with warning. (stack-review.sh itself no longer emits exit 7 as of
  gm-y8sej6 — member-level intake failures now fall through to exit 8 after
  the full member loop runs, with the entry PR's own fallback and a
  stranded-member salvage pass covering what used to be lost. This test's
  exit code is fabricated by the shim to exercise run-pr.sh's catch-all
  fallback and stays valid regardless.)
- Missing cache file, missing member entry, missing sub-verdict flag
  each fall back without claiming a corrupted RUN_DIR.

No live `claude-fallback` call anywhere in the test surface — the
synthesis step is mocked with a fixture output file (test-stack-review),
the gc stack-review shim emits a controlled exit code + cache JSON
(test-run-pr-stack-aware), and the library tests work on JSON fixtures
(test-stack-synthesis).

## Cross-refs

- Phase 1 (stack detection / queue grouping): commit `6aa1161`, gm-b2hf31.
- Phase 2 (stack synthesis lib + stack-review.sh orchestrator):
  commits `f028e97` + `33495e7`, plus intake-harvest filename fix in
  `5e8c4b1`.
- Phase 2b (intake-only short-circuit + per-PR cache wiring + run-pr.sh
  consumer): commits `6220df7` + `0842e74`.
- Phase 3 (bottom-to-top publish, base-authorship preservation):
  queued under gm-b2hf31.
- Synthesis prompt: `scripts/synthesis-prompt.txt`.
- Stack variant prompt: `scripts/synthesis-prompt-stack.txt`.
- `feedback_path_to_shipping` — "land what we can, only reject what we
  absolutely have to reject."
