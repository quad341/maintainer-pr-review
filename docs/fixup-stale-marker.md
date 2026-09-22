# Outstanding-fixup stale alarm (gm-qgc5yg)

`gm-dfvz4j`'s `fix_pending()` gate stops `publish-review.sh` from ever claiming
"ready to merge" when a fix-merge/cherry-pick run's fix-executor never recorded
a pushed commit. But that gate is purely reactive **within a single run**: if a
review publishes with `fix_pending=true` (the fix wasn't ready yet at publish
time) and no later run ever re-publishes with the fix applied, nothing notices
that the PR is sitting there indefinitely with its promised follow-up commit
never delivered.

That silence is exactly the shape that let `gastownhall/gascity#5010` sit
merge-adjacent for 11 days — and three more live instances surfaced in the same
sweep: `#5341` (brackenholt), `#5614` (brookhaven-dev), `#3181` (harbor-lin). Mayor's ask (on
`gm-dfvz4j`, 2026-09-13): "record an outstanding-fixup marker when a fix-merge
review is published without a pushed fix, and alarm when it goes stale (for
example 48h)."

This adds a **5th marker family** to `scripts/hold-notice-lib.sh`, alongside
`hold-notice.json`/`merge-block.json`/`arch-hold.json`+`arch-bless.json`/
`executor-death.json` (see [`human-hold-dedup.md`](./human-hold-dedup.md) for
the general per-PR marker convention), plus a new periodic sweep,
`scripts/fixup-stale-alarm.py`, modeled directly on `scripts/obe-hold-sweep.py`.

---

## What it does

Two halves: `publish-review.sh` writes/clears the marker at publish time; the
sweep (`orders/fixup-stale-alarm.toml`, every 24h) reads it later and decides
whether to self-clear or alarm.

| Outcome | When | What happens |
|---|---|---|
| **marker set/refreshed** | a fix-merge/cherry-pick review publishes with `fix_pending()` true (no pushed fix commit at publish time) | `fixup-pending.json` is written/updated in the per-PR dir |
| **marker cleared (writer)** | any other publish outcome for that PR — auto-merge, request-changes, close-superseded, or a fix-merge/cherry-pick that *did* have a pushed commit | `fixup-pending.json` is removed if present |
| **marker cleared (sweep, fix landed)** | a later run's fix-executor recorded `status=applied` with a non-empty commit for that PR | removed, no alarm |
| **marker cleared (sweep, PR resolved)** | the PR is no longer `open` upstream (closed/merged/superseded) | removed, no alarm |
| **quiet** | marker exists, still open upstream, no applied fix, age < 48h | nothing sent — visible only in the sweep's own stderr summary line |
| **alarm** | age ≥ 48h, not already alarmed for this episode | one mayor mail; `alarmed_at` is stamped so the same episode won't re-alarm |

## `(PR, head_sha)` episode identity — the opposite of merge-block on purpose

The marker *lives* at a per-`(owner, repo, pr_number)` path, but the **episode**
its timestamps track is `(PR, head_sha)`. When `publish-review.sh` re-observes
the same still-pending head, `first_flagged_ts`/`alarmed_at` are preserved —
it's the same outstanding promise, just seen again. When the head differs (or
there's no prior marker), that's a **new episode**: `first_flagged_ts` resets
to now and `alarmed_at` resets to empty.

This is deliberately the **opposite** of `merge-block.json`
([`human-hold-merge-block.md`](./human-hold-merge-block.md)), which persists
**across** head changes on purpose — a force-push must not silently lift an
operator's hold. Here a new head means the specific promised fixup commit that
went stale is *gone*; whatever replaced it is a fresh promise and earns its own
clock. This is also what makes "re-arm after clearing" free: a new episode is
just a freshly-written marker with `alarmed_at` already reset, so if it too
goes stale it alarms again on its own schedule — no dedicated re-arm code
needed.

## Why an on-disk marker (not just `publish-result.json`)

`publish-result.json` is per-run, written into the ephemeral `runs/<timestamp>/`
dir; nothing outside that run reads it and nothing preserves it once the run
rotates out of relevance. The marker has to answer a question a single run
cannot: "did *any* later run ever come back and finish this?" So
`fixup-pending.json` sits directly under `pr-<N>/`, beside the other durable
per-PR markers:

```
<artifact_root>/<owner>-<repo>/pr-<N>/fixup-pending.json
```

### Marker shape

```json
{
  "pending": true,
  "repo": "gastownhall/gascity",
  "pr_number": "5010",
  "head_sha": "aaa111…",
  "category": "fix-merge",
  "first_flagged_ts": "2026-09-01T08:00:00Z",
  "last_seen_ts": "2026-09-03T08:00:00Z",
  "alarmed_at": ""
}
```

`repo`/`pr_number` are stored explicitly rather than recovered by parsing the
`<owner>-<repo>` directory name, which is ambiguous whenever the owner or repo
itself contains a hyphen.

## Two self-clear checks, cheapest first

The sweep never trusts a single signal to decide a marker is done. Before it
even looks at age, it runs two independent checks, in this order:

1. **`fix_applied(pr_dir)`** — a local filesystem scan of `pr-<N>/runs/*/
   fix-executor.json` (skipping the `latest` symlink) for any run with
   `status=="applied"` and a non-empty `commit`. No network call. This is the
   common case — most `fixup-pending` markers clear here within one publish
   cycle — and it doubles as defense-in-depth against a crash between the
   fix-executor recording success and `publish-review.sh` clearing the marker
   itself: if that clear never happened, the sweep still catches it on the very
   next tick instead of waiting out the full 48h.
2. **`upstream_state(repo, number)`** — one `gh api repos/{repo}/issues/
   {number}` call, only reached if step 1 didn't already clear the marker. If
   the PR is no longer `open`, the marker clears with no alarm. This fills a
   gap [`human-hold-dedup.md`](./human-hold-dedup.md) documents for its own
   sibling marker under "Follow-ups (not in this version)" (a merged-PR
   hold-notice marker is never proactively GC'd) — `fixup-pending` doesn't
   inherit that gap.

Only after both checks fail to clear the marker does the sweep look at age.

## Alarm once per stale episode

Same shape as `gm-vi6tow`'s loop-guard convention named in the original ask:
trip once, stay quiet on repeats, re-arm automatically once the underlying
condition resets. Concretely: `age = now - first_flagged_ts`; below
`STALE_THRESHOLD` (48h) is quiet; at/above it, an already-set `alarmed_at`
means "the mayor already knows about this exact episode" and stays quiet; an
empty `alarmed_at` means mail the mayor once and stamp `alarmed_at`
immediately in the same pass (atomic tmp+`os.replace`, same discipline as the
marker's own writer).

Re-arming needs no dedicated code, per the episode-identity design above: a new
episode is a freshly-written marker with `alarmed_at` already reset to `""`.

## Fail-open / never mails on ordinary outcomes

Consistent with the operator ruling on `gm-cu1ig8` (routine sweep outcomes
don't generate mayor mail — only exceptions do): a fresh marker, a cleared
marker, and an already-alarmed episode are all silent outcomes, visible only in
the sweep's one stderr summary line per run. A single `gh api` failure skips
just that marker for that run — fail-closed on that one PR (no clear, no
alarm), not fail-open into a false alarm — and never aborts the rest of the
sweep.

The one exception: if **every** `gh` lookup this run failed (`checked > 0 and
errors >= checked`), that reads as GitHub itself being unreachable rather than
routine per-PR noise, and `maybe_alert_blind` mails the mayor once, then
enforces its own 24h cooldown via a dedicated state file
(`.gc/state/mpr-fixup-stale-sweep/blind-alert.json`) so a prolonged outage
doesn't itself become a spam source.

| Env var | Values (default) | Effect |
|---|---|---|
| `ARTIFACT_ROOT` | path (`.gc/maintainer-pr-review`, relative to `GC_CITY_ROOT`) | Where markers are read from — same resolution convention as the rest of mpr (`order-review-queue.py`, `hold-notice-lib.sh`). |
| `GC_CITY_ROOT` | path (`cwd`) | Base for the default `ARTIFACT_ROOT` and for resolving a relative override. |
| `MPR_FIXUP_ALARM_DRY_RUN` | `1`/unset | `1` logs every clear/alarm/stamp it would perform instead of doing it — no marker writes, no mail sent. |

`STALE_THRESHOLD` (48h) and the blind-alert cooldown (24h) are hardcoded
module constants, not env-tunable — matching `obe-hold-sweep.py`'s own
precedent: these are sweep-tuning knobs pack-author changes in code, not
per-deployment configuration.

## File rollout (as-built)

- `scripts/hold-notice-lib.sh` — 5th marker family: `mpr_fixup_pending_path`,
  `mpr_fixup_pending_set`, `mpr_fixup_pending_clear`. No `_active` getter —
  nothing gates a merge on this marker; the sweep and tests read the file
  directly.
- `commands/publish-review.sh` — unconditional-clear-then-conditional-set hook
  right after the final `write_result "$PUBLISH_STATUS" "$MERGED"` call
  (mirroring the `gm-8pbn9s` label idiom already used twice in this file): set
  the marker when `fix_pending()` is true for a fix-merge/cherry-pick publish,
  clear it otherwise. Not inside `write_result()` itself, since that function
  is also called from the dry-run short-circuit and the `skipped_pr_state`
  silencer — neither is a real publish.
- `scripts/fixup-stale-alarm.py` — new. The periodic sweep, modeled directly on
  `scripts/obe-hold-sweep.py` (`ARTIFACT_ROOT` resolution copied from
  `order-review-queue.py`'s convention, same fail-closed-on-`gh`-error
  discipline, same mayor-mail-on-blindness safety net).
- `orders/fixup-stale-alarm.toml` — new. `cooldown` trigger, 24h interval (two
  checks per 48h threshold window), 20m timeout — same shape as
  `orders/obe-hold-sweep.toml` and `orders/stale-pr-triage.toml`. No
  `pack.toml` `[[commands]]` entry: sweeps are automated orders in this pack,
  never user-invocable commands.
- `tests/test-fixup-pending-marker.sh` — new. Drives `publish-review.sh`
  through `fake-gh` across every category/state, asserting the marker is
  written/cleared/preserved/reset exactly as designed.
- `tests/test-fixup-stale-alarm.sh` — new. Hermetic `bd`/`gh`/`gc`-stub harness
  (modeled on `tests/test-obe-hold-sweep.sh`) driving the sweep directly,
  covering both self-clear checks, the age gate, alarm-once, re-arm, a single
  lookup failure staying isolated to its own marker, and the blind-alert
  cooldown.

## Follow-ups (not in this version)

- No `pack.toml` command wraps the sweep for a human to run on demand; it is
  order-only. A `--check`/manual-run mode (mirroring `obe-hold-sweep.py`'s own
  shape, if it grows one) is a natural follow-up if the mayor wants to force a
  sweep out of cadence.
- The four PRs that motivated this (`gastownhall/gascity` `#5010` `#5341`
  `#5614` `#3181`) are not backfilled with a marker — the sweep only sees
  `fixup-pending.json` files written by a `publish-review.sh` run going
  forward. Whether any of those four still needs a manual mayor mail today is
  outside this bead's scope.
