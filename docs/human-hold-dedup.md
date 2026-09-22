# Single standing human-hold notice (gm-i3ou0)

mpr re-reviews a parked PR every order-queue cooldown (30m). On each re-check of
a PR that is **held for a human**, `escalate_to_human_hold` ran end-to-end again
and **re-emitted the same notification** — the terse `[mpr] human-hold …` mail,
the tracking bead, and (for the two mayor-escalation triggers) the rich
`[mpr] ambiguous PR — operator discussion …` / `[mpr] out-of-diff yield …`
follow-up mail. Nothing about the hold had changed; the mayor/operator just got
the same two mails again every cycle.

Observed on `OakfernStudios/OFClient` #1825 and #1838 (mayor mail
`gm-wisp-mrrqro`): each looping ~2 mails/cycle, a steady spam stream.

This is the **human-hold analog of the re-review delta** (`gm-h1g5y` FIX #1, see
[`re-review-policy.md`](./re-review-policy.md)): flag a hold **once**, then stay
quiet until the hold-**state** changes or it's resolved. FIX #1 killed the same
re-post spam for re-*reviews*; this applies the same philosophy to human-*holds*.

---

## What it does

`escalate_to_human_hold` is the chokepoint **every** human-hold flows through —
the mechanical vetoes (CI red, CodeQL, docs-render, executor-too-large) **and**
the two mayor-escalation triggers (ambiguous-intent, out-of-diff defer-human).
It records a per-PR **standing-notice marker**; on the next hold for the **same
state** it suppresses the re-notification.

| Outcome | When | What happens |
|---|---|---|
| **notify** | first hold · the hold **signature changed** · the **head moved** · head unknown · marker unreadable | mail + bead (+ rich mail) as before, and the marker is (re)written |
| **suppress** | a re-check at the **same signature + same head** already notified | **nothing sent** — the standing notice already covers it; the marker's `seen_count` is bumped and one line is logged to the queue runner |

The PR is **always still HELD** — the queue-terminal artifacts
(`review-decision.json` / `human-hold.json` / `publish-result.json`,
`status: human_hold`) are written on **every** run, exactly as before. The dedup
gates only the *notification*, never the hold itself, so a suppressed re-check is
invisible to the order queue (it still treats the PR as terminal-on-this-head).

## Match key = (signature, head_sha)

A standing notice is keyed on two things:

- **`head_sha`** — the PR's `headRefOid`. A new head is a genuinely new state and
  earns one fresh notice. (An empty head can't be deduped safely → **notify**.)
- **`signature`** — the *stable* identity of the hold reason:
  - For the two registered mayor-escalation triggers the signature is the reason
    **code** (`ambiguous-needs-discussion` / `defer-human`). The escalation reason
    **text** is synthesis/model-generated and is **not** byte-stable across
    re-runs on the same head, so keying on the text would dedup nothing —
    precisely the flagged case. "This PR@head is ambiguous, operator please
    decide" is one notice regardless of how synthesis phrases the ambiguity line
    that run; the full text + dossier still ride along in the marker + the bead.
  - For mechanical holds there is no code, so the signature is the reason
    **text**, which *is* deterministic for a given head (the CodeQL veto reason,
    the docs-render veto reason, the fixed orchestrator failure strings).

  The code is detected by a leading `^<code>: ` prefix validated against the
  shared registry (`mpr_is_escalation_code`, `scripts/escalation-lib.sh`).

## Why an on-disk marker (not a GitHub comment, unlike FIX #1)

FIX #1 anchored its delta marker on a **GitHub PR comment** because it was
already *posting* a review comment — the marker rode along for free and survived
even a wiped local tree. A human-hold **posts nothing to GitHub** by invariant
(`escalate_to_human_hold` never calls `publish-review`): posting on a *held*
contributor PR is the exact over-reach that has burned the operator publicly
(memory `actual-templates-no-pr-overreach`; the stale-CR `surface` default that
writes zero to any PR). So the standing-notice marker is anchored **on disk**:

```
<artifact_root>/<owner>-<repo>/pr-<N>/hold-notice.json
```

co-located with `run.lock` (`run-lock-lib.sh`) and the `escalation-throttle`
counter (`mpr_escalate_to_mayor`). Those already trust this cross-run per-PR
location to dedup mayor mail, so the marker survives ephemeral run dirs + queue
restarts the same way FIX #1 wanted a durable anchor to — without writing a byte
to the contributor's PR.

### Marker shape

```json
{
  "signature": "ambiguous-needs-discussion",
  "reason": "ambiguous-needs-discussion: bundles unrelated refactor + feature",
  "reason_code": "ambiguous-needs-discussion",
  "head_sha": "aaa111…",
  "first_flagged_ts": "2026-06-07T08:00:00Z",
  "last_notified_ts": "2026-06-07T08:00:00Z",
  "last_seen_ts":     "2026-06-07T08:30:00Z",
  "notify_count": 1,
  "seen_count": 2
}
```

`reason`/`reason_code` are diagnostic only (not part of the match key).
`notify_count` should stay `1` while the dedup is working (one mail per state);
`seen_count` counts every re-check of the parked PR — so the marker doubles as a
"how long has this been parked / how much spam did we avoid" record.

## Fail-open

Any unreadable/corrupt marker, or an empty `head_sha`, yields **notify**. A
redundant notice is harmless; a wrongly-suppressed *first* notice is not — the
same stance as FIX #1 defaulting to a full post on any read failure. If the
`.gc` tree is wiped, at most one redundant standing notice is re-sent.

## Resolution needs no cleanup

When the operator resolves the hold (merges, closes, or re-reviews so it acts),
the run leaves the hold path entirely — no marker update, no mail. A stale marker
just sits in the per-PR dir (tiny, beside the run dirs). If the same PR later
hits a *different* hold, the signature or head differs → one fresh notice.

> This is the hold *notice* marker. A **separate** co-located marker
> (`merge-block.json`) makes a hold actually **block merge** of our own PRs and —
> unlike this one — needs an explicit `clear-hold` to lift (it persists across
> force-pushes by design). See [`human-hold-merge-block.md`](human-hold-merge-block.md)
> (`gm-nua2l`).

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_HOLD_NOTICE_DEDUP` | `1`/`0` (`1`) | Master switch. `0` forces a notification on **every** hold (pre-fix every-cycle behavior) — the safety hatch. |

## Relationship to the throttle

`mpr_escalate_to_mayor` already had a per-`(reason-code, repo, UTC day)` throttle
(`GC_MPR_ESCALATION_MAX_PER_DAY`) on the **rich** follow-up mail. That caps *many
distinct* escalations per day; this dedup suppresses *repeats of the same* hold.
They compose: the dedup short-circuits the rich mail first (unchanged state),
and the throttle still bounds a day's worth of genuinely-new escalations.

## File rollout (as-built)

- `scripts/hold-notice-lib.sh` — new. Pure helpers: `mpr_hold_notice_path`,
  `mpr_hold_notice_should_emit`, `mpr_hold_notice_write`. No output / no state on
  source; the only side effect is the explicit (atomic) marker write.
- `commands/run-pr.sh` — source the lib; in `escalate_to_human_hold` compute the
  `(signature, head)` decision after writing the queue-terminal artifacts and
  before the route dispatch, suppressing the mail/bead (both routes) on an
  unchanged state and setting `MPR_HOLD_NOTICE_EMIT`; in `mpr_escalate_to_mayor`
  suppress the rich follow-up mail on the same flag.
- `tests/test-hold-notice-dedup.sh` — new. Unit (lib decision + counter
  accounting + fail-open) + contract (run-pr wiring: artifacts-before-gate,
  gate-before-notify, rich-mail gated, knob honored).

## Follow-ups (not in this version)

- The marker is never proactively GC'd; a merged-PR marker is harmless dead
  weight. A periodic sweep of `pr-<N>/` dirs for closed PRs could reclaim it
  (the run dirs have the same property today).
- `seen_count` is a natural signal for an "this PR has been parked N cycles —
  nudge?" escalation; deliberately not wired here.
