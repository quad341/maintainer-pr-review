# CI state classification — one rule, and why it may not answer early

**Bead:** `gm-zon4pj`  **Shipped:** 2026-08-22
**Code:** [`scripts/ci-state-lib.sh`](../scripts/ci-state-lib.sh)
**Tests:** [`tests/test-ci-state-classify.sh`](../tests/test-ci-state-classify.sh)

## What this is

Every read of a PR's CI — the synthesis-time one that fills
`pr_state.ci_status`, and the gate-time one in `classify_ci_state` — goes
through a single function, `mpr_classify_rollup`, which turns a GitHub
`statusCheckRollup` into exactly one of:

| verdict | meaning |
|---|---|
| `none` | the repo reported no checks at all — nothing to gate on |
| `pending` | at least one check is still queued or running — **no verdict yet** |
| `failing` | some check concluded `FAILURE`, `ERROR`, `TIMED_OUT` or `ACTION_REQUIRED` |
| `passing` | every check concluded `SUCCESS`, `NEUTRAL` or `SKIPPED` |
| `unknown` | none of the above — canonically, a lone `CANCELLED` |

Two properties of that list are load-bearing and neither is obvious.

## 1. `pending` outranks `failing`

The branches are evaluated **pending first**. If anything is still in flight,
the answer is `pending` even when another check has already gone red.

That looks like it throws away information, and it is the whole point. The
caller (`wait_for_ci_completion`) already knows what to do with `pending`: wait
and re-ask. So the verdict gets reached on a finished run instead of on a
snapshot. When the run settles, the same rule returns `failing` and the
flake-rerun path runs exactly as before.

The old rule evaluated `failing` first, so one terminal-looking check
short-circuited the read while others were still `IN_PROGRESS`, and a partial
read became a final verdict.

**The cost, stated plainly:** a genuine failure sitting alongside a
still-pending check now waits up to `CI_WAIT_TIMEOUT` (600s, existing tunable)
before reaching the rerun path. That is bounded latency, paid to stop
fabricating verdicts.

## 2. `CANCELLED` is not a failure — and not a pass either

A cancelled job is most often a **concurrency-group cancellation**: a newer push
superseded the run. Sometimes it is an interrupted runner. Either way it carries
no signal about the code, so it cannot be `failing`.

It is equally not `passing`. The job's evidence is **missing**, and missing is
not green. So it lands in `unknown`, which routes to the lane the operator
ratified in `gm-24k8`: publish and hand off to GitHub **native** auto-merge,
which lands only when required checks pass and never on red. A superseded run
therefore parks safely instead of either merging on absent evidence or accusing
the contributor of a regression.

`TIMED_OUT` stays a failure. A hung test is real signal about the code.

## The incident this came from

`gastownhall/gascity#5003` — an **external** contributor (`vega-contrib`,
`isCrossRepository=true`) fixing our macOS test infrastructure. What CI actually
said when the mayor checked:

```
SUCCESS    48
SKIPPED    28
CANCELLED   1     <- cmd/gc product metrics testhook
pending     3     <- 2 still IN_PROGRESS
FAILURE     0     <- ZERO
```

`gh run view 32570611323` → `status: in_progress`. Both defects fired at once,
and mpr held the PR with:

> "CI is failing now but synthesis saw 'passing'; treating as regression rather
> than known-flake."

The hold mail was timestamped **24 seconds** after the cancelled job's
`completedAt`, with two checks still running.

A later re-measurement is worth recording, because it looks at first like a
contradiction and is not. Once the run finished it showed `1 FAILURE` — but the
failing check was `CI / required`, the aggregate gate job, which ran for **three
seconds** and failed because its dependencies were cancelled. The workflow run's
own conclusion was `cancelled`. There was still no genuine test failure. The
right verdict on that PR was never "regression"; it was "this run was
superseded, re-evaluate on the run for the current head."

## Why two copies of the rule was the actual mechanism

The rule used to be copy-pasted as a jq program in two files:
`scripts/ci-gate-lib.sh` (gate-time) and `commands/review-pr.sh`
(synthesis-time). The gate then treats **any delta between those two reads** as
a regression:

```bash
if [[ "$synth_ci" != "failing" ]]; then
    escalate_ci_failure_hold "CI is failing now but synthesis saw '$synth_ci'; ..."
```

So two independently-maintained copies of one rule are not a tidiness problem —
they are a false-regression generator. Deduplicating them is part of the fix,
not cleanup alongside it. `tests/test-ci-state-classify.sh` guard (A) fails the
build if a second copy reappears.

## Every CI hold now carries a census

The `#5003` hold said "CI is failing now" and named nothing, which is why it took
a human reading the API by hand to discover there were no failures at all. Every
CI hold reason now has the counts and the failing check names appended:

```
... [CI: 54 SUCCESS / 1 FAILURE / 1 CANCELLED / 28 SKIPPED / 0 pending; failing: CI / required]
```

Appended at the end, so existing substring assertions on the reason prefix keep
matching.

## The trap: do NOT "fix" the reverse direction

`rerun_failed_checks()` and `failing_check_names()` in `ci-gate-lib.sh`
deliberately **do** include cancelled runs. They answer *"what is worth
re-running"*, not *"is this a failure"* — and a superseded run is precisely the
thing you want to re-run.

The two questions look identical and have opposite right answers. A future
reader tidying `cancelled` out of them for consistency with this change would be
reintroducing the bug from the other side. Guard (D) in the test file locks
both.

## Why no test caught the original defect

`tests/lib/fake-gh.sh` answered `gh pr view --json statusCheckRollup` with the
**already-classified word** (`passing`/`failing`/…), ignoring the `--jq` program
it was handed. So the classifier had never been executed by any test in the
suite — every ci-gate test asserted *the branch taken given a verdict*, and
nothing asked whether the verdict was right. There was not one `CANCELLED`
assertion in 40+ test files.

The shim now emits real rollup JSON, so all of the existing ci-gate cases run
through the production rule. `FAKE_GH_CI_STATE` still accepts the shorthand
words, plus a bare conclusion token (`TIMED_OUT`, …) or raw rollup JSON for
tests that need an exact payload.

## Known limit

A required aggregate check that fails *because* upstream jobs were cancelled —
`CI / required` on `#5003` — still classifies as `failing`, because a required
check is genuinely red. Discounting derived failures would mean correlating each
check back to its workflow run's conclusion, and getting that wrong suppresses
real failures. The census above is the mitigation: a maintainer reading
`1 FAILURE (CI / required) / 1 CANCELLED` sees what happened in one line.
Follow-up: `gm-1tvx0w`.
