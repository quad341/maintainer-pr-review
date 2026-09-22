# Arch-hold invalidation: why a gate fix could not reach a held PR (gm-ehl3j)

An arch-held PR sits behind **three independent "do not re-look" caches**. Each was
added for a good reason, each is invisible from the others, and a fix to the gate
logic reaches the PR only if *all three* agree to re-derive. Two separate attempts
to fix the M4 scope gate — bd7aaf600 (gm-21ld6, 2026-07-03) and Finding A of this
bead — landed correct logic that production never executed, because a cache in
front of them kept answering from a stale decision.

This document exists so the next person changing the gate can see all three at once.

```
contributor push? ──no──┐
                        ▼
   ┌────────────────────────────────────────────────────────────┐
   │ CACHE 1 — the QUEUE (order-review-queue.py, first_due_pr)   │
   │ same head + terminal outcome  ->  never re-picked           │
   │ an arch-hold run records last_status="processed" = terminal │
   └────────────────────────┬───────────────────────────────────┘
                            │ picked
                            ▼
   ┌────────────────────────────────────────────────────────────┐
   │ CACHE 2 — the SKIP (run-pr.sh, mpr_arch_hold_skip_ensemble) │
   │ marker present + same head  ->  reuse prior run, no ensemble │
   └────────────────────────┬───────────────────────────────────┘
                            │ ensemble runs
                            ▼
   ┌────────────────────────────────────────────────────────────┐
   │ CACHE 3 — layer (a) (arch-hold-lib.sh, standing marker)     │
   │ marker present  ->  re-hold, gate never consulted           │
   └────────────────────────┬───────────────────────────────────┘
                            │ falls through
                            ▼
              (c)/(c2) the CURRENT gate finally decides
```

## The rule, in one place

All three now consult the same predicate, `mpr_arch_hold_binding`
(`scripts/hold-notice-lib.sh`) — or, for the queue, its Python mirror
`arch_hold_stale` (`scripts/order-review-queue.py`):

| Marker class | Binds without re-derivation? | Why |
|---|---|---|
| **Any human-gated metric** — `M3` alone today; the set is `MPR_ARCH_HUMAN_GATED_METRICS` in `scripts/arch-hold-classes.env` | **Yes, unconditionally** | A human-gated hold, explicitly *not* ensemble-overridable. Re-running genuinely cannot change the outcome, so re-running is pure waste (gm-tiinr). |
| **Everything else** (`M1`, `M4`, any non-human-gated metric) | **Only while `gate_version` matches** | Not human-gated, so a fixed gate **can** change the answer — a marker stamped by a superseded gate must be re-derived. |
| **unrecorded class** (`metric_ids: []`) | Treated as non-human-gated (re-derivable) | Fails *toward* review. 34 live markers looked like this. |

> **M1 and M4 no longer hold anything.** gm-zodvo removed the M1 `gc.*`-field hold
> outright (M1 has no live branch left in `arch-hold-lib.sh`), and 729de2d6f released
> M4 for gm-bs7lq. In the gate we run today `fundamental`, `behavior-preserving` and
> `n/a` all **PROCEED** through the same arm of `mpr_arch_scope_scrutiny`; the only
> non-proceed outcome is **RE-RUN**, on an absent/unrecognised `critical_path_change`
> or a degraded ensemble. Do not carry over the older description — "M4 holds when the
> ensemble calls the change fundamental" was true of bd7aaf600 and has been false
> since. Membership above is read from the shared classes file precisely so this
> table cannot silently drift again.

`gate_version` is `sha256(arch-hold-lib.sh)[:16]`, stamped by `mpr_arch_hold_set`.
**Hashing the file rather than bumping a constant is the point:** every future gate
change invalidates its own stale markers, so this class of silent staleness cannot
recur through someone forgetting to bump a number.

## What each cache needed

- **Cache 2** — Finding A. Versioned the skip. Correct, but alone it is *worse than
  nothing*: the PR pays for a full ensemble run and then cache 3 hands back the
  stale verdict anyway.
- **Cache 3** — Finding D. Layer (a) now re-holds only from a marker that still
  binds. If it does not bind, the gate falls through and the **current** gate
  decides. When the re-derived gate declines to hold, `(c3)` removes the superseded
  marker — otherwise the PR would re-hold on the next cycle and stay permanently
  stale, re-running the ensemble forever. The removal is announced, not silent
  (gm-9uybmh): a one-time FYI to mayor, dedup'd per (PR, head) through the same
  standing-notice machinery (a1)/(d) use, naming the metric/summary that lapsed.
  A marker being releasable this way means only that the **gate implementation**
  changed since it was set — never that the original finding was re-checked and
  found fixed. For any class but `M3` (the only human-gated one today), that is
  currently the *only* way a hold ends: there is no way to bind a marker to "this
  defect is still open" independent of gate_version. gm-9uybmh proposes a fourth
  binding mode for that (keyed to a cited fix bead's open/closed status) but does
  not implement it — an architect ruling on that shape is still pending.
- **Cache 1** — Finding C. The queue learned the same rule as a **lowest-priority
  tier**: a terminal arch-hold whose gate version is superseded becomes due again.

## Two properties that must not be traded away

**1. No wipe tool.** Nothing here deletes a marker to force a re-look. The only
marker removal outside the operator's `clear-hold` is `(c3)`, and it fires *because
the gate ran and declined* — never to avoid running it. A "drop these markers so
they get re-reviewed" command would double as a review bypass, and the migration
does not need one: markers written before Finding A carry no `gate_version`, so
they re-derive on their own.

**2. Re-derivation cannot starve real work.** The queue tier is strictly last —
considered only on a tick when nothing else is due — so a migration can never
displace ordinary review work no matter how the knobs are set. This is structural,
not tuned. The interval knob below bounds *idle* burn only.

| Knob | Default | Effect |
|---|---|---|
| `MPR_QUEUE_REDERIVE` | `1` | `0` disables the re-derive tier entirely. |
| `MPR_QUEUE_REDERIVE_MIN_INTERVAL_SECONDS` | `3600` | Minimum seconds between re-derive dispatches. |

Within the tier, candidates are ordered `MERGEABLE` → `UNKNOWN` → `CONFLICTING`,
then by repo/number. `UNKNOWN` sits in the middle deliberately: GitHub computes
mergeability lazily, so it means "not computed yet", **not** "not mergeable".
Closed PRs cost nothing — `queued_prs()` only ever yields open PRs.

## Cross-language agreement is load-bearing

The gate version is computed in **bash** (`mpr_arch_gate_version`, which *stamps*
it) and in **Python** (`arch_gate_version`, which *compares* against it). If those
two ever disagree, every marker reads as stale and the tier re-derives the whole
population forever. `tests/test-queue-rederive.sh::gate_version.agrees_across_languages`
pins them together; treat a failure there as a production incident, not a test nit.

## Measured effect (2026-07-25)

| | Count |
|---|---|
| arch-hold markers on disk | 325 |
| would re-derive (M4-only + unclassed, unversioned) | 213 |
| …on **closed/merged** PRs — excluded for free | 131 |
| …on **open** PRs | 82 |
| live re-derive candidates after queue scope filters | **51** (35 mergeable, 16 conflicting) |

At the default one-per-idle-hour, 51 candidates drain in roughly two idle days,
and zero while the queue has ordinary work.

## Related

- [`critical-path-judgement.md`](critical-path-judgement.md) — the other way this
  gate can fail to reach a decision: the `critical_path_change` field it consults
  has four producers, and three of them are structurally empty, so the scope
  layer's "re-run and ask again" is a permanent retry loop for those. Read it
  before diagnosing an `absent` critical_path_change as a model failure (gm-z7bfq
  measured 2558 runs: it never once was).
