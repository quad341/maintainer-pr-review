# Out-of-band review adoption (`gm-ct9y7f`)

A review that ran by any path other than an order tick left **no queue entry**,
and `first_due_pr` reads an absent entry as a new PR — so the queue re-picked it
forever and paid for the same ensemble again.

## The mechanism, in one line

`order-queue-state.json` has exactly one writer: `process_one()` in
`scripts/order-review-queue.py` — the **dispatcher wrapper**, not the reviewer.
The programs that actually perform a review (`run-pr.sh`, `review-pr.sh`,
`stack-review.sh`) write a complete run dir under
`ARTIFACT_ROOT/<owner>-<repo>/pr-<N>/runs/<stamp>/` and never touch queue state.

```python
seen = state.get("prs", {}).get(pr_key, {})       # -> {} when there is no entry
if seen.get("head_sha") != pr.get("headRefOid"):  # None != <sha> -> DUE
```

`None` never equals a real SHA, so **"no entry" is indistinguishable from "new
PR"**. That is the whole defect.

Four spawn paths leave no entry:

| Path | Why the dispatcher never sees it |
|---|---|
| `gc maintainer-pr-review run-pr` (manual/agent) | never goes through `process_one` |
| the `mpr` skill | same |
| `stack-review.sh` per-member intakes | the only setter of `GC_MPR_INTAKE_ONLY` |
| the winner of a run-lock race whose loser was the order tick | `SKIP_DUPLICATE_RUN` returns 0 and records nothing |

That last one used to be asserted in the code as safe — the comment at the
`SKIP_DUPLICATE_RUN` branch said *"the winning run records the real outcome"*.
It does not. The winning run records **artifacts**. Unless the winner was itself
an order tick, nothing recorded anything.

## Measured (2026-08-22, this host)

**On disk**, sweeping every artifact tree against `order-queue-state.json`:

| | |
|---|---|
| PRs with a run dir and **no** queue entry | **342** |
| …whose newest head-matched run is a complete verdict | **199** |
| …intake-only stubs (paid intake, no synthesis) | 118 |
| …completed but with an empty category | 4 |
| …failed / intake / skipped | 21 |

**Against the live queue** — the number that actually matters, since only open
PRs at their current head are candidates. Simulated against a copy of live state
(the real file was left untouched):

| | |
|---|---|
| adopted on the first pass | **32** — 17 `fix-merge`, 14 `auto-merge`, 1 `request-changes` |
| due count | **161 → 129** |
| carrying a `codeql_hold` | 13 |
| adopted on a second pass | **0** (idempotent) |

The gap between 199 and 32 is not loss: most of the 199 are **closed** PRs (not
in the candidate list at all) or have since been force-pushed, and a verdict of
a superseded head is correctly refused. The 32 are finished 3-model ensembles
the queue was re-buying on a 30-minute cycle.

Their recorded `publish_status` is itself the argument for adopting rather than
re-reviewing: 9 `published`, 7 `held_for_deploy_gate`, 5 `human_hold`, 3
`blocked_on_rebase`. Those are real dispositions that had been invisible to the
queue.

### Cost

**47 ms** for the whole reconcile pass, measured with the candidate fetch
hoisted out of the timing. The 30-minute tick already pays a ~16 s GitHub fetch;
adoption adds local disk reads to it and removes ensemble runs from the other
side of the ledger.

## The fix

`first_due_pr(state, adopt=True)` runs `reconcile_out_of_band()` over the whole
candidate list **before** the selection loop. For each PR whose recorded head
differs from the live head it calls `adopt_completed_run()`, which writes the
entry `process_one` would have written, plus `"adopted": true`.

### It has to be a full pass, and that is not obvious

The natural implementation adopts *inside* the selection loop, just before
returning a PR as due. It reconciles **nothing**, because that loop `return`s at
the first due PR and never examines anything behind it.

Measured live before this was split out: the first due PR is gascity **#5003**,
which has no adoptable run, and the recoverable verdicts are almost all numbered
above it (the queue is ordered by PR number). In-loop adoption adopted **zero**,
and would have kept adopting zero every 30 minutes for as long as #5003 stayed
unreviewed — a fix that runs forever and fixes nothing, which is the same
silent-no-op shape as the defect it closes.

Reconciling first also gives the selection loop accurate input: a PR adopted
this pass is no longer due, so the tick dispatches a genuinely-unreviewed PR
instead of one it already holds a verdict for. `fullpass.adopts_behind_the_blocker`
in the test suite is the guard, and it has been confirmed to fail against an
in-loop build.

Single-writer is preserved deliberately. Making the four reviewers write queue
state instead would need locking and an atomic rename in each of them, because
`save_state()` is a non-atomic whole-file write of a ~767KB document.

### `--check` stays side-effect-free

`adopt` defaults to **False**, and `main()` passes `adopt=not args.check`. The
cheap "is work due?" probe therefore performs no adoption and no state write by
construction rather than by a caller remembering to ask — the same discipline
that already skips `prune_closed_failed_entries` under `--check`.

## What makes a run adoptable

Adoption **suppresses future review**, so a wrong adoption is strictly worse
than the bug it fixes: a duplicate review costs money, a wrong adoption loses a
verdict silently. Every condition below is a refusal by default.

1. **`runner-status.json` `phase == "completed"`** — see below.
2. The run's `metadata.json` `headRefOid` equals the PR's **current** head.
3. `review-decision.json` exists, and its `pr_number`/`repo` match this PR.
4. Its category is non-empty and not `intake-only`.

### Why the gate is `runner-status.json`, not the decision's own `status`

Two post-synthesis gates **mutate `category`** in `review-decision.json` after
synthesis first writes it: the CodeQL veto and the human-review hold.
`write_runner_status "completed"` (`commands/review-pr.sh:2111`) is the **last**
status written, after both.

So a run interrupted between synthesis and the veto has a decision that says
`"status": "completed"` while carrying a **pre-veto category**. Adopting it
would record a verdict the veto would have held *and* mark the PR not-due —
nothing would ever revisit it.

This is the same gate `mpr_salvage_completed_run()`
(`scripts/review-failure-lib.sh`) and `classify_dead_letter()` already apply. A
fourth, weaker predicate for "is this run adoptable" would drift from the other
three; `tests/test-dead-letter-recovery.sh` exists because that drift is a
known failure mode here.

Measured across all 3,601 run dirs on this host, the two signals currently agree
**exactly** (2,184 both, 0 either-way). The stricter gate therefore costs
nothing in coverage today and is the one that stays correct under interruption.

### Why it scans back instead of reading only the newest run

`latest_run_dir_for()` answers *"the newest run that exists"* — the right
question for dead-letter recovery, the wrong one here.

When a retry dies before writing a verdict — the `gm-iv92na` quota class, where
synthesis accepts an exhausted account's 76-byte refusal as its output —
`runs/latest` points at the **failure** while a complete review of the **same
head** sits one stamp back. Measured 2026-08-22: gascity **#5384, #5387, #5398**
are in exactly that shape. Newest-only would discard all three paid-for verdicts
and re-review forever, which is this defect wearing a different hat.

The head match is what keeps the scan safe: an older run on a different head
reviewed a different diff and is never adopted, however complete it is.

## The adopted entry carries the veto hold

`gm-ackexu`'s re-derive tier can only unstick a CodeQL-vetoed PR if the entry
records **what** it is held on (`codeql_hold`). An adopted entry without it is
terminal on this head with no way back — which would permanently strand exactly
the PRs the `net-new` veto scope (`gm-k79i1u`) was built to release. Adoption
therefore runs the same `codeql_hold_from_decision()` that `process_one` does,
and omits the key entirely when no veto was recorded.

## Auditing adoptions

`"adopted": true` is the one key `process_one` does not write, so the two are
always separable:

```bash
jq -r '.prs | to_entries[] | select(.value.adopted) | "\(.key)\t\(.value.decision)"' \
   .gc/state/maintainer-pr-review/order-queue-state.json
```

Only an adopted entry can be wrong about a run the dispatcher did not supervise,
which is why the distinction is kept rather than normalised away.

Each adoption also logs one stderr line naming the PR, the category, the head
and the run dir it came from.

## Deliberately out of scope

- **Intake-only stubs are not adopted** (118 PRs). They need real synthesis; the
  `stack-review` path stopping after member intakes is a separate defect.
- **Human-hold re-queue semantics are unchanged** — that is `gm-ackexu`.
- **Queue ordering and the one-PR-per-tick throughput are unchanged.** Adoption
  shrinks the due set; it does not reorder it.
- **`skip-too-large` runs (`phase=skipped`) are not adopted** (2 PRs). They stay
  due and are recorded properly by the next tick that dispatches them.
- **No hand-editing of `order-queue-state.json`** — the backfill happens through
  the same predicate the queue uses, or not at all.

## Tests

`tests/test-queue-out-of-band-run.sh` — 39 checks. The negative controls are the
substance: intake-only stub, superseded head, `phase != completed`, missing
`runner-status.json`, empty category, foreign `pr_number`, scan-back across a
head boundary, `adopt=False` writing nothing, and an existing dispatcher-written
entry never being overwritten or re-marked.

Two checks guard seams the rest of the suite cannot see:

- `main.adopt_off_under_check_on_for_real_run` captures the kwarg `main()`
  passes. Without it the feature could be entirely dead in production — `adopt`
  defaults to False — with a fully green suite.
- `nowrite.decline_does_not_save` pins that a pass adopting nothing does not pay
  the ~767KB whole-file `save_state` write.

Both are carried over from an earlier draft of this file recovered from the city
root, preserved at `refs/rescue/gm-ct9y7f-prior-session-test`.

Set `ORQ_SCRIPT=<path>` to run the suite against a variant build — how the
`fullpass.*` guard was shown to actually fail on the in-loop design.
