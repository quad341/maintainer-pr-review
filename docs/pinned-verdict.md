# Pinning one reviewer's verdict (`--use-verdict`)

`gc maintainer-pr-review run-pr --pr N --repo R --use-verdict claude`

When the ensemble splits, a human picks a side. This is how that pick gets
executed.

## The gap it closes

mpr reviews with three models and synthesizes their readings into one of five
categories. When they disagree hard enough, it escalates and holds — correctly:
a straddle is exactly the case a human should decide.

Until this flag, there was no way to act on the decision. Both existing commands
declined the job, each for a good reason of its own:

- **`run-pr`** always ran a *fresh* review. On a genuinely split PR that re-ran
  the same three models over the same diff and re-derived the same straddle,
  spending the ensemble to re-ask a question that had already been answered.
- **`clear-hold`** un-holds, and completes the merge only for an `auto-merge`
  verdict. Every other verdict needs fixups applied first, and `clear-hold`
  deliberately does not apply them.

So a chosen `fix-merge` had to be written out **by hand** onto the contributor's
branch. That is what happened on
[gastownhall/gascity#3919](https://github.com/gastownhall/gascity/pull/3919)
(qwen=auto-merge, claude=fix-merge, codex=request-changes; the operator chose
claude's). Doing it by hand does not scale, and it loses the attribution and
verification the fix executor normally provides.

Nothing had to be *generated* to close this. Each reviewer already emits
`## Category` and `## Fix Plan` in its intake markdown, and `review-pr` already
keeps every reviewer's raw output under `intake/`. The chosen verdict was on
disk in full. It just was not loadable.

## The normal sequence

A held, split PR takes two commands:

```bash
# 1. Bless it. Clears the merge-block / hold-notice / arch-hold markers and
#    records a durable arch blessing at this head.
gc maintainer-pr-review clear-hold --repo gastownhall/gascity --pr 3919

# 2. Execute the verdict you chose. No intake, no synthesis, no model call
#    before dispatch.
gc maintainer-pr-review run-pr --repo gastownhall/gascity --pr 3919 \
    --use-verdict claude
```

Step 2 then runs the ordinary path — fix executor → verifier → publish — with
the pinned reviewer's fix plan as the plan. The blessing from step 1 is what
keeps the arch gate from re-arming on the way through.

To see what is pinnable before committing to one, ask for a reviewer that is
not there; the refusal lists the ones that are:

```console
$ ... run-pr --repo R --pr 3919 --use-verdict codex
[run-pr] gm-vg294: codex has no usable verdict in .../runs/20260804T100000Z.
[run-pr]   Pinnable in that run:
[run-pr]     qwen	auto-merge
[run-pr]     claude	fix-merge
```

## What a pin overrides, and what it does not

A pin replaces the ensemble's **judgment** with one reviewer's:

| From the pinned reviewer | From the original ensemble run |
|---|---|
| Category | CodeQL alerts |
| Confidence | Docs-render precheck |
| Fix Plan | CI status, mergeable, draft |
| Top Findings | Critical-path detection |
| Test Coverage | Dependency graph (`depends_on`) |
| Correctness Risks | Human-review state |
| Contributor Draft | Repo policy |

The right-hand column is **measurements**, not opinions. A human choosing
between reviewers is not choosing between measurements, and re-deriving them
would need the network only to arrive at the same answer.

## Four refusals

`--use-verdict` is the one mpr path that skips the ensemble entirely and drives
the fix executor straight from stored text. Every way of getting the verdict
wrong lands real commits on a contributor's branch, so each of these is a hard
refusal rather than a warning.

**1. The autonomous queue may never pin.** Refused when `GC_MPR_QUEUE_RUN=1`,
with no override env. Pinning is a human judgment about a split the ensemble
itself escalated; the queue selecting one of its own members to believe would be
the ensemble blessing its own verdict — the exact property the arch-hold gate
exists to prevent.

**2. The head must match.** A review is a statement about a specific diff.
Applying its fix plan after the contributor has pushed means applying a plan to
code nobody read — the same class of wrongness as a hold citing a commit that no
longer exists (gm-rzah2). If the recorded head differs from the live head, or
either cannot be determined, the pin is refused. `--pin-stale-ok` overrides
deliberately and is recorded in provenance as having been used.

**3. The reviewer must actually have spoken.** A reviewer that failed, or whose
`## Category` did not parse, is not a verdict. Nothing is defaulted or inferred:
"nobody said this" must never round to "somebody said the usual thing."

**4. An actionable category needs something to act on.** A pinned
`fix-merge`/`cherry-pick` whose fix plan is empty is refused rather than handed
to the fix executor with nothing to do.

## What it leaves behind

**The ensemble's own run is never written to.** `run-pr` rewrites
`review-decision.json` and `fix-plan.md` as it goes, so a pin *forks* the source
run into a fresh stamped run dir and works there. Overwriting the ensemble's
record would destroy the evidence of the split that motivated the pin in the
first place.

The fork carries everything except the reconstructible heavy parts — the
reviewers' working checkouts (`pr-checkout`, `local-diff-repo`) and the previous
run's action outputs (`fix-executor*`, `gates`). The fix executor clones fresh
anyway, and a pin run reading a stale executor commit as its own is how a pin
would appear to succeed without doing anything.

`pinned-verdict.json` in the new run dir records the override:

```json
{
  "pinned": true,
  "reviewer": "claude",
  "category": "fix-merge",
  "ensemble_category": "request-changes",
  "reviewer_categories": {"qwen":"auto-merge","claude":"fix-merge","codex":"request-changes"},
  "source_run_stamp": "20260804T100000Z",
  "head_sha": "deadbeef1234",
  "head_matched": true,
  "stale_ok": false,
  "pinned_by": "mayor",
  "pinned_at": "2026-08-06T15:44:02Z"
}
```

It deliberately keeps **what the ensemble had decided** alongside what was
pinned, and `review-decision.json` keeps its original `synthesis_category`
untouched while gaining `.pinned_verdict`. Without that, an audit months later
cannot tell a pinned run from a unanimous one, and the disagreement disappears
from the record exactly where it mattered.

## What the contributor sees

The published review body is built from the **pinned reviewer's** contributor
draft, not from a synthesis that reached a different conclusion — a comment
arguing for one outcome above an action enacting another is worse than no
comment.

The ensemble coverage footer (`Reviewers: … Synthesis: …`) is replaced, because
emitting it here would report the ensemble as the decider on precisely the PR
where it was overruled. The pinned footer says a maintainer read the reviewers
and picked, names the reviewer, and shows the split honestly:

> The automated reviewers did not agree on this one, so a maintainer read them
> and picked: this is **fix-merge**, from the claude review.
>
> What each reviewer said: qwen=auto-merge, claude=fix-merge,
> codex=request-changes. The combined pass had landed on `request-changes`.

## Flags

| Flag | Meaning |
|---|---|
| `--use-verdict qwen\|claude\|codex` | Act on that reviewer's recorded verdict; no fresh review. |
| `--pin-run-dir <dir>` | Pin from this exact run rather than the newest one carrying that reviewer's verdict. |
| `--pin-stale-ok` | Allow a pin whose recorded head is not the PR's current head. Off by default. |

## Related

- `docs/human-hold-merge-block.md` — the hold `clear-hold` clears
- `docs/ambiguity-escalation.md` — how a split reaches a human in the first place
- `scripts/pinned-verdict-lib.sh` — the read path, with the reasoning inline
- `tests/test-pinned-verdict.sh` — every refusal above has a test
