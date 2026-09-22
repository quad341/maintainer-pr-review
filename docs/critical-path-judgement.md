# Where `critical_path_change` comes from — and what its absence means (gm-z7bfq)

The arch gate's scope layer reads one field, `critical_path_change`, and on a
high-blast-radius surface it will throw away a whole paid-for review and re-run it
when that field is empty. That is a correct response to *one* kind of emptiness and
a permanent retry loop for the others. This document is the map of which is which,
because the field has **four** producers and only one of them can be fixed by
asking again.

## The measurement that prompted this

Every `review-decision.json` on disk as of 2026-08-03 — 2558 runs, 0 unreadable —
joined to its `synthesis-output.md` and re-parsed with a faithful port of
`extract_section`:

| producer hypothesis | occurrences |
|---|---|
| synthesis ran, emitted no `## Critical Path Change` | **0** |
| heading mis-titled / bolded / on the wrong line | **0** |
| value present but unmatched by the case block | **0** |
| decision written by a path that never runs per-PR synthesis | **38 (all of them)** |

The suspected producer defect — a model dropping the section — **has never
happened.** The case block in `review-pr.sh` was never the bug and needs no
widening. Cut by prompt era, the rate was:

| era | n | absent |
|---|---|---|
| before the section existed (< 2026-07-03) | 1737 | 1735 (99.9%) |
| section present, soft ask (07-03 → 07-30) | 735 | 37 (5.0%) |
| section marked REQUIRED (≥ 07-30, `f2675d948`) | 86 | 1 (1.2%) |

A headline figure of ~55% absent had been circulating. It was ~99% legacy: runs
that predate `bd7aaf600` could not have carried a field that did not exist.

## The four producers

```
                          ┌───────────────────────────────────────────────┐
  review-pr.sh            │ 1. FULL SYNTHESIS                             │
  (normal path)           │    synthesis-prompt.txt asks the question;    │
                          │    the parse block records the answer.        │
                          │    "" here = a REAL producer defect ────────► │ re-run is right
                          └───────────────────────────────────────────────┘

                          ┌───────────────────────────────────────────────┐
  review-pr.sh            │ 2. PRE-ENSEMBLE TERMINAL YIELD                │
  short-circuits          │    defer-human / skip-too-large.              │
                          │    No model ran. By design, at zero spend.    │
                          │    "" here = nobody was ever asked ─────────► │ re-run is futile
                          └───────────────────────────────────────────────┘

                          ┌───────────────────────────────────────────────┐
  stack-review.sh         │ 3. STACK MEMBER                               │
  (GC_MPR_INTAKE_ONLY=1)  │    intake-only stub, then patched with the    │
                          │    stack sub-verdict. Until gm-z7bfq the      │
                          │    stack prompt never asked ────────────────► │ re-run is futile
                          └───────────────────────────────────────────────┘

                          ┌───────────────────────────────────────────────┐
  any run before          │ 4. LEGACY                                     │
  bd7aaf600               │    The field did not exist yet ─────────────► │ re-run is futile
                          └───────────────────────────────────────────────┘
```

Producers 2–4 are **structural** absences. Nothing about a second attempt differs
from the first, so the retry runs to `MPR_QUEUE_MAX_FAIL_ATTEMPTS` and dead-letters,
every time, deterministically.

## Why this was expensive rather than merely wrong

The re-run arm (`729de2d6f`, 2026-07-30) turns an empty field on a scope surface
into `exit 69` — a retryable failure — **after** the full ensemble has been paid
for. Two things made that worse than a wasted retry:

1. **Stacks could never pass.** `synthesis-prompt-stack.txt` had no
   `## Critical Path Change` section, and `stack-review.sh` patched `category`,
   `stack_id`, `has_fix_plan` and `ambiguity` back onto each member's decision but
   not `critical_path_change` — nor could it, since the question was never asked.
   Any stacked PR touching an M4 surface was therefore **un-mergeable by
   construction**, and the re-run replayed the same stack prompt to the same
   silence. 18 of 18 live non-deferred `absent` decisions were stack members.

2. **`defer-human` never reached its own handler.** The arch gate is run-pr.sh's
   *first* action gate; the `defer-human` terminal handler sits ~90 lines behind it.
   (The block earlier in the file is only the function *definition* —
   `escalate_deferred_to_mayor` is *called* from the handler.) So `exit 69`
   pre-empted the escalation entirely: the operator never received the out-of-diff
   dossier with its three options, and instead saw a generic queue dead-letter some
   15 hours of backoff later. The yield exists to hand a human a decision quickly,
   and the gate in front of it converted that into a slow, contentless failure.

Measured blast radius, running the real `arch_surfaces.py` over all 38: **6 runs**
carried a scope-role metric and so reached the scrutiny layer — 5 `defer-human`,
1 stack. All 6 predate the re-run arm, and no stack review has run since it landed,
so nothing had dead-lettered from this yet. The cost was entirely ahead of us.

## What changed

**Ask the question for stacks.** `synthesis-prompt-stack.txt` gains a
`## Critical Path Change` section with one bullet per PR — the judgement is per-PR
because stack members touch different code. It is a **separate section** rather
than a fourth field on the `## Per-PR Verdicts` bullet on purpose: a malformed
answer then degrades one field instead of corrupting category parsing for the whole
stack. `stack-synthesis-lib.py` parses it into `per_pr[n].critical_path_change`
(canonicalised by `_canon_critical_path`, which mirrors `review-pr.sh`'s case block
token-for-token), and `stack-review.sh` patches it onto each member's decision
alongside the sub-verdict.

An unlisted PR records `""`, deliberately — **not** a defaulted value. Inventing an
answer where the synthesizer stayed silent is the "silence as consent" move this
bead's parent explicitly rejected, and a genuine non-answer from a prompt that
*did* ask is exactly the case a re-run is for.

**Stop retrying what a retry cannot fix.** `mpr_decision_ran_ensemble` (in
`arch-hold-lib.sh`) reports whether any model ran for a decision, by category:
`defer-human`, `skip-too-large`, `intake-only` → no. Layer (c2) consults it before
the scrutiny, and on a pre-ensemble yield declines to re-run *and* declines to hold,
letting the decision fall through to its own terminal handler.

This is not a merge bypass, on two counts: each of those categories has a handler in
`run-pr.sh` that holds, escalates, or stops — so nothing can land — and reaching
that handler is the entire point. A missing or unreadable decision file is
**not** treated as a pre-ensemble yield: "no file" already means "no decision", and
the existing re-run on it is the safe default.

**Record why, separately from what.** `review-pr.sh` now writes
`critical_path_change_parse` on the full-synthesis path:

| value | meaning | remedy |
|---|---|---|
| `ok` | a canonical value parsed | — |
| `unparsed` | heading present, value matched nothing (with `critical_path_change_raw`) | widen the case block to the real spelling — a one-line fix |
| `missing-section` | synthesis ran, emitted no such heading | strengthen the prompt |

Its **absence** from a decision file is itself the signal that the run never reached
synthesis — producer 2, 3, or 4. The field is diagnostic only; no gate reads it, and
a test asserts that none does, so a debugging aid cannot quietly become
load-bearing.

## If you are here because the `absent` bucket is non-empty again

```bash
# Which producer? This is the query that used to require re-deriving 2558 runs.
jq -r '[.status, .category, (.critical_path_change // "<ABSENT>"),
        (.critical_path_change_parse // "<no-synthesis>")] | @tsv' \
   .gc/maintainer-pr-review/*/pr-*/runs/*/review-decision.json | sort | uniq -c | sort -rn
```

- `critical_path_change_parse = unparsed` → **a real producer defect, finally.**
  Read `critical_path_change_raw`, add the spelling to the case block in
  `review-pr.sh` *and* to `_canon_critical_path` in `stack-synthesis-lib.py` — they
  are required to agree, and `test-stack-synthesis.sh` pins that.
- `critical_path_change_parse = missing-section` → synthesis ran and skipped it
  despite the REQUIRED marking. A prompt problem.
- field absent entirely → the run never reached synthesis. Check `category` against
  the four producers above before assuming a model did anything wrong.

## Related

- `docs/arch-hold-invalidation.md` — the three caches that can keep a gate fix from
  ever reaching a held PR. Read it before concluding a gate change had no effect.
- `docs/stack-aware-synthesis.md` — the stack pipeline this hooks into.
- `docs/detect-and-escalate.md` — what `defer-human` is for, and the dossier the
  operator was not getting.
- Beads: `gm-z7bfq` (this), `gm-ehl3j` (Defect 1 — the collapsing-distinct-states
  lesson), `gm-21ld6` (the field's introduction), `gm-3ktt7` / `gm-bs7lq` (the
  rulings that produced the re-run arm).
