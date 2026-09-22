# The org-fork intake gate (`gm-6tmhd`)

Why the organization-owned-fork check runs **before** the ensemble, and what it
does instead of refusing.

## The problem it fixes is not the one you'd guess

`gm-9m53s` already knew everything factual about this failure: GitHub refuses
maintainer pushes to organization-owned forks, reports `maintainerCanModify:
true` on exactly those PRs, and no retry can ever succeed. It added a preflight,
wrote an honest hold reason, and its own header comment concluded that the
scheduled queue "will not re-pick these on its own."

That conclusion was wrong in both of its clauses, and the wrongness was
expensive:

- **The head does move.** These are live PRs with active contributors. Every
  push is a new head, and a new head is a fresh full-ensemble review.
- **A re-pick at an *unchanged* head happens too.** `gastownhall/gascity#3961`
  ran two complete ensembles — `runner-status.json` shows qwen, claude, and
  codex all `completed` — on the identical head `07905067c8`, 57 minutes apart
  (`runs/20260804T190320Z`, `runs/20260804T200023Z`). Both terminated in the same
  `push-denied (PERMANENT, preflight)` hold. No human retried anything.

The root cause is **placement, not logic**. `run-pr.sh` called the preflight from
inside:

```sh
case "$CATEGORY" in
    fix-merge|cherry-pick)
```

and `CATEGORY` is read from `review-decision.json` — the *output* of
`run_review()`, which is the whole ensemble plus synthesis. So the check could
only ever fire after four model runs had already been paid for. It saved the
fix-executor pass and nothing before it.

This is a general lesson worth keeping: **a check that consumes a verdict cannot
prevent the cost of producing that verdict.** The preflight looked like a
guard because it was named like one.

## What the gate does

It sits beside the arch-hold short-circuit near the top of `run-pr.sh`, before
`handle_stack` / fetch / review — the same placement, for the same reason, as
`gm-zgdcz` (added after `OFClient#1943` ran 8 ensembles in ~27h on one head).

```
                     mpr_maintainer_push_available
                                 │
        ┌────────────────────────┼────────────────────────┐
   available / unknown    unavailable_org_fork      (hold on file,
        │                        │                   fork now pushable)
   normal review          ┌──────┴──────┐                 │
                    head UNCHANGED   head MOVED      clear the marker,
                          │              │            normal review
                   skip the ensemble,  full review with
                   reuse prior run     fix-merge WITHDRAWN
```

**Unchanged head → skip.** Nothing a re-review could discover has changed, so
two cheap `gh` calls replace four model runs. The marker is re-affirmed and the
prior run dir is echoed, exactly as the arch-hold skip does.

**Moved head → review anyway, with the category withdrawn.** This is the half
that matters for the contributor, and it is deliberately *not* the cheap option.
New commits are new code and deserve a real review even on a fork we cannot push
to. What changes is the *disposition*: `run-pr.sh` exports
`MPR_FIX_MERGE_UNAVAILABLE=1`, and `review-pr.sh` injects
`mpr_fix_merge_unavailable_guidance` into the **GROUND-TRUTH FACTS** block, where
the synthesis prompt already promises deterministic facts override reviewer
reasoning.

## Why withdrawing the category was necessary

The synthesis prompt tells the model, correctly and in strong terms, to prefer
`fix-merge` and to treat `request-changes` as *contributor starvation*. On an
org-owned fork that preference is unsatisfiable, so the model reliably picked a
verdict the orchestrator then refused — and the contributor got **neither a merge
nor a review they could act on**. That is strictly worse for them than an honest
answer, and it is the state `#3961` was left in.

So the guidance does two things, and the second is the load-bearing one:

1. Removes `fix-merge` / `cherry-pick` from the category list (keeping
   `auto-merge`, which needs no push to their fork and works normally).
2. **Obliges the contributor draft to carry the fix in full** — exact file, exact
   edit, as a diff or copy-pasteable snippet — plus a plain statement that we are
   asking only because we cannot push to an org-owned fork, that it is a GitHub
   limitation rather than a problem with their work, and that ticking "Allow
   edits by maintainers" will not change it.

Withdrawing the category *without* (2) would just convert a held PR into a bare
"changes requested", which is the contributor starvation the prompt warns about.
The whole point is that this is the one case where `request-changes` is not
starvation — it is the only channel that still reaches them — and that privilege
comes with the obligation to send everything we would have applied ourselves.

## The marker

`push-hold.json`, per PR, alongside the other per-PR markers:

```
<artifact_root>/<owner>-<repo>/pr-<N>/push-hold.json
```

```json
{
  "push_hold": true,
  "reason_code": "org_fork",
  "head_sha": "07905067c8430f40df817b96f88d04ce6089c1c9",
  "fork_owner": "Larkspur_Collective",
  "first_held_ts": "2026-08-04T19:03:20Z",
  "last_held_ts": "2026-08-04T20:00:23Z"
}
```

It mirrors `arch-hold.json` on purpose — same directory, same atomic write, same
first/last timestamp pair — because `run-pr.sh` consults both at the same point
for the same reason. A reader who knows one knows the other.

**It is a separate marker, not a field on `arch-hold.json`,** because the two
holds have different clear conditions and must not clear each other. An arch-hold
is cleared by a human blessing or a superseding gate version; a push-hold is
cleared *only* by the head fork's ownership changing. Folding them together would
let an arch-bless silently re-enable a `fix-merge` that GitHub will still refuse.

`first_held_ts` is not decoration: it is how long this PR has been structurally
unmergeable, which is the number that tells an operator when to reach for the
cherry-pick route (`docs/cherry-pick-route.md` puts that at roughly a week of
contributor silence).

## Failure discipline

Every uncertain input falls through to the **expensive, correct** path — a real
review:

| Condition | Result |
|---|---|
| probe returns `unknown` (flaky API) | normal review; no marker, no steer |
| empty live head or fork owner | no skip |
| marker missing, or missing `fork_owner` | no skip |
| head moved | no skip (review runs, steer applied) |
| fork owner changed | no skip, **and** the stale marker is cleared |

A flaky lookup must never be able to silence a contributor's PR. This is the same
rule `mpr_maintainer_push_available` uses for `unknown`, and it is why the gate
cannot become a mute button for org-fork contributors.

The fix-executor preflight from `gm-9m53s` is **retained** below the ensemble as
a backstop — for `GC_MPR_PUSH_PREFLIGHT=0`, for `GC_MPR_NO_ORGFORK_GATE=1`, and
for the `unknown`-then-actually-denied path. It now also writes the marker, so a
run that reaches it teaches the intake gate to skip next time.

## Knobs

| Env var | Default | Effect |
|---|---|---|
| `GC_MPR_NO_ORGFORK_GATE` | `0` | `1` disables the intake gate entirely (pre-`gm-6tmhd` behavior: ensemble first, refuse later). |
| `GC_MPR_PUSH_PREFLIGHT` | `1` | `0` disables the executor-level backstop (`gm-9m53s`). |

## What this does not do

It does not close, reject, or deprioritize org-fork PRs. The change may be
perfectly good; only our ability to push to the branch is missing, and nothing
about that is the contributor's fault. Landing one still goes through
[`docs/cherry-pick-route.md`](cherry-pick-route.md) — and its cheaper routes
first, starting with simply asking the contributor.

## Tests

`tests/test-org-fork-intake-gate.sh` — marker lifecycle, the skip truth table,
the guidance contract, and an **ordering assertion** that the gate appears before
`run_review` in `run-pr.sh`. That last one is the point of the file: asserting the
check merely *exists* would have passed against the broken tree, because
`gm-9m53s`'s preflight was present and working — just 2,350 lines too late.
