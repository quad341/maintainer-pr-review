# The dead-letter queue: seeing it, and draining it (`gm-cyzfs3`)

`order-review-queue.py` retries a failing PR with exponential backoff and, after
`MPR_QUEUE_MAX_FAIL_ATTEMPTS` (default 5) failures **on the same head**, marks it
`dead_lettered`. From that moment both `first_due_pr()` and `rederive_due()` skip
it. The only documented escape was *"its head SHA changes"* — which in practice
means the PR waits for a contributor to push, for unrelated reasons, forever.

Until this change that state left exactly **one** trace: a single mail, at the
moment of the drop, into an inbox with hundreds unread. No listing showed it, no
tick mentioned it, and there was no command to ask.

## What was measured

On 2026-08-20 the live queue held **19 dead-lettered PRs**. The mayor, actively
watching for them and filing this bead about them, could account for **2**.

Eleven of the nineteen had a **usable complete review already on disk** —
`review-decision.json`, `contributor-draft.md`, `gh-review-body.md` and
`publish-instructions.md` all written. One was `category=auto-merge`: the
ensemble had decided to merge it, and the verdict was discarded.

| | |
|---|---|
| dead-lettered | 19 |
| recoverable (complete review of the current head) | 11 |
| complete, but the review predates a force-push | 1 |
| genuinely incomplete (`intake-only`, `failed`) | 2 |
| no run dir at all | 5 |

## Why twelve finished reviews were thrown away

`review-pr.sh` is `set -euo pipefail` and its **final statement** is
`echo "$RUN_DIR"`. That echo is the only channel by which a finished review
reaches `run-pr`. `run-pr`'s `run_review()` captures stdout, takes `tail -n 1`,
and never inspects `review-pr`'s exit status.

So **any** non-zero exit after synthesis — including one raised after every
artifact is written and `write_runner_status "completed"` has already run — loses
the handoff. `run-pr` then reported:

```
review-pr did not return a run directory
```

exited 1, and the queue booked a **failed attempt against a review that had
actually succeeded**. Five of those and the PR was gone.

That is the same expensive-work-discarded shape `gm-l0q35u` measures from the
other side: the full ensemble cost is paid and the most valuable artifact is
dropped.

## The three parts of the fix, and why all three are needed

### 1. `run-pr` adopts a completed run instead of discarding it

`mpr_salvage_completed_run` (`scripts/review-failure-lib.sh`) resolves the newest
run dir and returns it **only** when the run reached `phase == "completed"`, left
a decision whose `pr_number`/`repo` match this PR with a non-empty `category`,
**and** reviewed the head we are about to act on. `run-pr` tries that before
reporting failure.

**`phase == "completed"` is a correctness gate, not a cheap heuristic.** Two
gates *mutate* `category` in `review-decision.json` after synthesis first writes
it — the CodeQL veto (`review-pr.sh`, the `codeql-veto-guard` block) and the
human-review hold. Adopting a run that stopped **before** them could act on a
pre-veto category and merge something the veto would have held.
`write_runner_status "completed"` is written after both, so "completed" means
*every gate that can change the verdict has already run*. An `intake-only` or
`failed` run is refused, and both were present in the live sweep.

**The head check is the one that is easy to leave out, and it is not optional.**
`mpr_latest_run_dir` returns the newest run dir that *exists*. When `review-pr`
fails early enough to create none this time, that is the run from a **previous
head** — and it can be `completed`, for the right PR, with a real category. Every
other condition passes. Adopting it would apply a review of one diff to another.

A verdict describes the code it read. This is the same invariant `--use-verdict`
enforces (`gm-vg294`), with one deliberate difference: there a human may override
it with `--pin-stale-ok`, because a human is present to judge. Here nobody is
watching, so there is no override, and a live head that cannot be resolved (`gh`
down, rate-limited) is a **refusal**, never a guess.

This is not hypothetical — it was live on the first measurement:
`gastownhall/gascity#3657` carries a completed review of head `bb1e3dce0` while
its queue entry is stuck on `1f5b6991f`. Without the check it would have been
reported recoverable and acted on.

Everything downstream of the adoption — CodeQL escalation, the
mergeable-category guard, publish policy, the human-hold stopgap — runs exactly
as it would have on the handoff that was lost. **No gate is shortcut.**

### 2. The queue is visible

```bash
gc maintainer-pr-review dead-letters          # listing, with per-PR recoverability
gc maintainer-pr-review dead-letters --json   # machine-readable
```

Ordered worst-loss-first: recoverable before unrecoverable (we are discarding
finished work), then `MERGEABLE` before `CONFLICTING` (a mergeable PR is one
nobody can see is stuck).

The column is `WAS-MERGEABLE` on purpose: it is the state **recorded when the PR
was dropped**, not a live reading. These entries are weeks old and a PR can have
gone conflicting since. That is not hypothetical — `gascity#3906` was listed as
`MERGEABLE` with an `auto-merge` verdict while GitHub had it `CONFLICTING`/dirty
since 2026-08-14, and it took a human checking by hand to catch it. Verify with
`gh` before treating any row as ready.

Pointed at a city root with no state file, this **fails with exit 2** naming the
path it looked at. It does not report an empty list. An empty listing from a
state file that is not there is the same failure-by-absence the feature exists to
remove — a confident, wrong, reassuring answer.

### 3. The queue is drainable

**Recovery is what makes part 1 matter to the PRs already stuck.** A
`dead_lettered` entry is skipped by both `first_due_pr()` and `rederive_due()`,
so it can never be re-picked and can never reach the fixed code path on its own.
Part 1 alone only prevents the twentieth.

```bash
gc maintainer-pr-review dead-letters --recover all-recoverable
gc maintainer-pr-review dead-letters --recover gastownhall/gascity#4933
gc maintainer-pr-review dead-letters --recover all-recoverable --dry-run
```

Recovery clears `dead_lettered`, resets `attempt_count`, and does nothing else.
It **never** merges, publishes, comments, or re-runs a review itself. The PR
becomes eligible again and takes the normal `run-pr` path on the next tick.

> The `attempt_count` reset is not cosmetic. `retry_due()`'s backoff is computed
> from it, so recovering with the count left at 5 would re-queue the PR straight
> into a 24-hour-capped backoff window — technically recovered, invisibly still
> stuck.

Recovering a PR with **no** reusable review is a legitimate operator action — it
is the "re-drive one without asking the contributor" escape hatch — but it buys a
**fresh ensemble run** rather than reusing a finished one. Because mpr already
burns real money re-reviewing unmergeable PRs (`gm-l0q35u`), that case prints a
warning saying so, and says when the PR is also `CONFLICTING`.

## Loud on a non-empty queue

Every ordinary tick now writes a warning to stderr while any PR is
dead-lettered, naming the count, how many are recoverable, how many of those are
mergeable, and the recovery command. A healthy city is silent.

This is the mayor's requirement on the bead, and it generalises past this bug:

> whatever surfaces this dead-letter should be loud on a **non-empty** queue, not
> merely correct when queried.

Five failures this fleet surfaced in a single day were invisible for the same
reason — a dead reaper timer, a drift guard nothing executed, four deacon routes
that had never once succeeded, 301 unread escalations, and this. Every one
reported normal while being broken, because its output was silence.

## Escalating a mergeable drop

A dead-lettered `CONFLICTING` PR could not have landed anyway. A dead-lettered
`MERGEABLE` one is work that was ready and is now invisible: not in the
human-hold queue, not failing checks, not blocked — gone. That case now gets its
own subject line rather than being one more identical mail:

```
[mpr] ALERT: dead-lettered a MERGEABLE PR — gastownhall/gascity#4933
```

and the body says whether the review is recoverable, names the run dir, and
gives the exact command to re-queue it.

## What a dead-letter is allowed to mean (INCIDENT 2026-08-22)

Everything above makes the queue visible and drainable. It does not stop the
queue *creating* an entry that should never have existed, and on 2026-08-23 it
did exactly that: `gastownhall/gascity#4878` — `MERGEABLE`, no conflicts, no
failing checks — was permanently ejected after five attempts. All five failed
for the same reason, and the reason was **ours**:

```
claude: [model-router] all accounts at weight 0 (rate-limited)      OURS
codex:  input_too_large, >1,048,576 chars                         partly ours
qwen:   400 from the local model server at 127.0.0.1:8080         OURS
```

A dead-letter is an assertion **about a pull request**. When every signal we
hold is an assertion about *us*, we have learned nothing about the PR and are
not entitled to make one. So a failed attempt is now classified by cause:

| cause | meaning | terminal? |
|---|---|---|
| `upstream_capacity` | our provider quota, or our own model server, was down | **never** — backs off and retries |
| `too_large` | the payload overflowed a provider limit | yes |
| `unknown` | nothing in the artifacts said why | yes |

Capacity **wins over** `too_large` when both appear. That precedence is the
whole rule, not a tiebreak: on #4878 codex genuinely reported `input_too_large`,
but two other legs were down on our side — and the payload was oversized partly
because *we* put generated files in it. A single leg failing for a reason of
ours is enough to make the whole attempt uninformative about the PR.

### Not spending twice to learn the same thing

Classification decides *terminality*. A second mechanism decides *spend*: intake
failures are cached against `head_oid` in `<artifact-root>/<owner>-<repo>/pr-<N>/
intake-failures.json`, and at `GC_MPR_MAX_INTAKE_ATTEMPTS` (default 3) the
review is refused with **zero model calls**. A new `head_oid` always resets it —
a force-push is genuinely different work.

The cache is cause-aware for the same reason the queue is. A permanent per-head
strike is right for `too_large` and `unknown`; for `upstream_capacity` it would
simply relocate the permanent ejection from the queue into the cache. Capacity
strikes therefore expire after `GC_MPR_CAPACITY_COOLDOWN_SECONDS` (default 1h)
and the PR gets another attempt.

When the cache declines to spend, `run-pr` exits **8**, and the queue books that
as *deferred*, not *failed* — counting a saving we chose toward the dead-letter
threshold would eject PRs for our own thrift.

### Two things that made the first attempt at this useless

Both are worth stating because they are the failure mode of any "detect the bad
state" mechanism — a check that cannot fire looks identical to a check that
finds nothing.

1. **A size test cannot see a failed intake.** `review-pr.sh` stubs a failed leg
   with `# <Reviewer> Intake Review / Status: failed / See stderr: <path>` — 191
   bytes, non-empty. The first version of this cache tested `! -s` on all three
   artifacts, so it was false on the only shape it existed to catch and recorded
   nothing. The authoritative signal is `ensemble-status.json`, which the
   producer writes about itself: `completed_count == 0`.
2. **The failure report read the wrong path.** It looked for
   `<run-dir>/claude-review.md`; the pipeline writes
   `<run-dir>/intake/claude-review.md`. Its model-cap branch could never fire,
   and its own fixture planted files at the same wrong path — so both sides
   agreed with each other and disagreed with production.

## Scope

Bounding or memoising `stack-review` — ask 4 on the bead, and the plausible cause
of many of the underlying failures — is **not** part of this change. It stays
with `gm-l0q35u`.

## Guarded by

- `tests/test-dead-letter-recovery.sh` (28) — the salvage gate: what is adopted,
  and the refusals that keep a pre-veto or stale-head verdict from being acted on.
- `tests/test-dead-letter-cause.sh` (19) — cause classification and its
  precedence, the negative cache's cooldown behavior, and an **inversion guard**:
  `mpr_intake_all_failed` must be correct in both directions on both its paths.
  Its first version returned a numeric flag directly, so `0` ("a leg succeeded")
  read as shell-true and inverted every answer — caught only by a fixture with
  no `ensemble-status.json`, because every run used to spot-check it had one.
- `tests/test-dead-letter-queue.sh` (47) — listing, recovery, escalation, loudness,
  and an **agreement check** that the Python classifier and the bash salvage gate
  return the same verdict on the same tree. They are two implementations of one
  rule; drift would mean the listing promises a recovery `run-pr` then refuses.
