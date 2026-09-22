# Re-review policy: delta posting + stale-CR reconciliation (gm-h1g5y)

mpr re-reviews a PR every time its head moves (the order-queue tracks `head_sha`
and re-queues on any push). Two failure modes follow from re-reviewing naively:

1. **Re-post spam.** Re-posting the *entire* synthesis review on every push stacks
   N approvals and N walls of text on a PR. On gastownhall/gascity#2928 this looked
   like "approved 3×" and reads as broken/silly to the contributor.
2. **Stale human CHANGES_REQUESTED.** GitHub never auto-dismisses a human's
   `CHANGES_REQUESTED` when the author pushes fixes. mpr already *stops blocking* on
   a provably-stale CR (it no longer hard-yields — see the out-of-diff gate), but it
   never tells anyone the concern looks addressed, so the red ✗ lingers.

This pack splits the fix in two. **FIX #1** (delta posting) is implemented and on by
default. **FIX #2** (stale-CR reconciliation) is built but ships conservative — see
its section below.

---

## FIX #1 — Delta re-review on re-push

**Where:** `commands/publish-review.sh` (the single GitHub-posting chokepoint —
every category, including merge-class via `attempt_merge_with_ci_gate`, publishes
through here).

**State lives on GitHub, not on disk.** Every mpr post carries an invisible marker:

```
<!-- mpr-review head=<oid> verdict=<category> -->
```

A later run reads the PR's own reviews + issue comments back, finds the latest
marker, and compares it to the current head + verdict. No local state file means
this survives ephemeral run dirs, queue restarts, and even a changed authenticated
identity (we match the marker *text*, which is unique to mpr, not the author).

**Three post modes:**

| Mode | When | What posts |
|---|---|---|
| `full` | first review · verdict **changed** (e.g. `request-changes` → `auto-merge`) · head unknown | the whole synthesis body, with the marker appended |
| `delta` | re-push (**new** head), **same** verdict | a one-line note: *"Re-reviewed `a1b2c3`..`d4e5f6` (N new commits): no new concerns — the prior review stands."* + marker |
| `skip` | **same** head already reviewed at this verdict (a re-run on an unchanged SHA) | nothing — the standing review already covers it |

**Single standing approval.** On a `delta` for an approve-class verdict, if our last
formal review is still an active `APPROVED`, the delta is posted as a plain **comment**
— no second approval is stacked. Only if no standing approval exists (e.g. branch
protection dismissed it on push) do we submit **one** concise approval to re-establish
it. So the PR shows *one* approval + short re-review notes, not a pile of approvals.

For `request-changes`, a `delta` posts a concise comment and does **not** re-submit a
formal `--request-changes` (the standing review persists) or re-file the self-review
bead (the first full pass already did) — both would be the same spam.

**Compute stays full (Q1).** The delta is about *posting*, not *computing*. The ensemble
still reviews the full PR each run, so a regression introduced elsewhere in the stack is
still caught. Delta-scoping the *compute* to just the new commit is a deliberate
follow-up, not this change.

**The merge ladder is untouched.** `skip`/`delta`/`full` only change what text is
posted; the approve → immediate-merge → rebase-clear → native-auto-merge ladder runs
exactly as before in every mode (so an approved-but-unmerged PR still lands on a re-run
even when nothing new is posted).

**`publish-result.json`** gains `post_mode`, `posted` (bool), `prior_head`,
`prior_verdict` for auditability.

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_DELTA_REVIEW_ENABLE` | `1`/`0` (`1`) | Master switch. `0` forces `full` on every run (pre-fix behavior) — the safety hatch. |

On any failure reading prior state (network, a non-array payload), the mode defaults to
`full`: a redundant full post is harmless; a wrong `skip` would drop a needed review.

---

## FIX #2 — Stale-CR reconciliation

**Where:** `scripts/stale-cr-reconcile.sh`, invoked from `run-pr.sh` after the
holds and before publish, only for an approve-class verdict that carries a
recorded stale CR. `review-pr.sh` threads `out_of_diff` (which already carries
`stale_reviews`) into the normal-path `review-decision.json`.

**The problem.** GitHub never auto-dismisses a human's `CHANGES_REQUESTED` when the
author pushes fixes. The out-of-diff gate already *stops blocking* on a provably-stale
CR (reviewed commit != head — see [Out-of-diff escalation](../README.md#out-of-diff-escalation-defer-human)),
but it never says the concern looks resolved, so the red ✗ lingers and the contributor
is stuck.

**Over-reach is the hazard.** Acting on a human's review on a contributor PR is the
exact surface that has burned the operator publicly. So this is built maximally
conservative:

1. **Per-concern verification (Q3).** "The author pushed commits + the ensemble
   re-review is clean" is *not* sufficient. A focused model judgment reads the
   reviewer's specific ask (review body + inline thread) against the diff of
   everything pushed *since* that review, and must return a literal **`yes`** that the
   concern is addressed. `no`/`uncertain`/verify-error all route to a human — never an
   action. This mirrors how the Julian/#2688 stale-CR case was actually cleared
   (the reviewer's *specific* architectural ask was verified met, not merely "commits
   landed"). The verifier is injectable via `GC_MPR_STALE_CR_VERIFY_CMD` (default: local
   qwen, zero cloud cost).

2. **Mode knob `GC_MPR_STALE_CR_RECONCILE`** — what happens when a concern is `yes`:

   | Mode | Action when addressed | Touches the PR? | Touches the human review? |
   |---|---|---|---|
   | `off` | nothing | no | no |
   | **`surface`** (default) | mail mayor a dossier | **no** | **no** |
   | `acknowledge` | surface + a respectful, deduped acknowledgment comment | comment only | no |
   | `dismiss` | acknowledge + dismiss the stale review via the dismissals API | comment | **yes** |

**Why `surface` is the default** (one notch more conservative than the acknowledge-only
default mayor endorsed): the standing order is *"do not touch a live human review until
the operator nods; #2928 stays HELD"* (mail `gm-wisp-4qai9w` / `gm-wisp-bbag1i`).
`surface` mails mayor and writes **zero** to any PR, so it cannot post on a held PR
before that nod. The acknowledge + dismiss machinery is fully built and tested but
dormant.

> ⚠ **Policy update (gm-cc3js, operator 2026-06-08).** The authoritative merge-flow
> decision for a stale human `CHANGES_REQUESTED` is now a **fail-closed 3-way gate**
> (`gate_outcome` = `proceed`/`drop`/`hold`, computed by `stale-cr-reconcile.sh` and
> acted on in `run-pr.sh`): **proceed** = every concern verified addressed, clear the
> hold; **drop** = a concern is unresolved *and* mpr never engaged this PR, so back off
> (the human reviewer owns it); **hold** = a concern is unresolved *and* mpr is already
> part of the review, so escalate to a human. Crucially, the gate **never auto-dismisses
> a human review.** The mode knob above governs only the *PR-side* action and is computed
> **independently** of this gate — so enabling `dismiss` would dismiss a human review
> *even when the gate returns `hold`* (dismiss the review **and** escalate it, for the
> same review), the exact over-reach the operator forbids (the #4084 disavowal). The
> `acknowledge`/`dismiss` modes are therefore **policy-orphaned**: flipping to them is
> **no longer a clean one-env-var change** — do not enable them without re-deciding the
> no-auto-dismiss policy with the operator. Disposition (remove vs hard-disable vs keep)
> tracked in **`gm-92dqd`**.

> ⚠ **Policy update (gm-j46u9o, operator 2026-09-21).** The no-auto-dismiss policy
> above is re-decided for the **verified** case only, ending `dismiss`'s orphan status
> for that case. Verbatim: *"we can dismiss changes requested when we've verified that
> the changes are in. this should come from mpr though we've had some problems with it
> continuing to hold unfortunately."* `dismiss` may now act on a candidate, but only
> when `gate_outcome=proceed` — i.e. only when *every* stale CR on the PR verified
> `yes`, not just the candidate under consideration. A candidate that is itself `yes`
> while a sibling stale CR on the same PR is `hold` or `drop` is still never dismissed
> (PASS 2 computes the gate from all candidates before PASS 3 decides any single one's
> action). The FIX #2 hard gates — maintained repo, not our own review, not the PR
> author's review — are unchanged and still apply on top of this. A dismissal's comment
> states briefly and appreciatively what was verified; it is never silent about why the
> review is being cleared. `acknowledge` is untouched by this ruling — it posts a
> comment and changes no review state, so it was never in the no-auto-dismiss policy's
> scope. This ruling narrows `gm-92dqd`'s open disposition question to `acknowledge` and
> to the never-verified (`hold`/`drop`) case for `dismiss`; it does not close it.

**Guards:**
- Fires only for an approve-class verdict (`auto-merge`/`fix-merge`/`cherry-pick`). If
  synthesis itself wants `request-changes`, we agree changes are needed — nothing to clear.
- `acknowledge` is deduped by an invisible marker `<!-- mpr-stale-cr-ack reviewer=<login>
  commit=<oid> -->` keyed on the *reviewed* commit (stable across head re-pushes), so a
  re-push can't re-spam the acknowledgment.
- `dismiss` is hard-gated: maintained repo **and** a matched REST review id **and** the
  reviewer is neither us nor the PR author. Any gate failure downgrades to `surface` —
  never a silent skip.
- Fail-open: the script always exits 0 and never alters the publish/merge flow; a
  tooling/model/network failure just records and surfaces.
- **Since-diff scoping (`gm-w5d64v`).** The diff handed to the verifier is scoped to
  files the PR itself currently touches, not a raw `cr_commit...HEAD_OID` compare —
  once a contributor merges/rebases the base branch into their PR branch after the
  review, that raw range balloons to include everything the base branch changed too
  (`merge-base(cr_commit, HEAD_OID)` stays `cr_commit`, so the compare walks all of it).
  Measured 2026-09-13: 49/53 runs overflowed the local model's context/timeout this
  way; 0 ever returned `yes`. The scoped diff is also size-capped
  (`GC_MPR_STALE_CR_MAX_DIFF_FILES` / `GC_MPR_STALE_CR_MAX_DIFF_CHARS`); a since-diff
  still too large after scoping fails to `uncertain` — the verifier is never invoked —
  rather than truncating the diff or guessing.

**`stale-cr-reconcile.json`** records every candidate (`author`, `reviewed_commit`,
`review_id`, `addressed`, `verify_status`, `action`, `action_detail`, `reasoning`) plus
`counts`.

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_STALE_CR_RECONCILE` | `off`/`surface`/`acknowledge`/`dismiss` (`surface`) | Reconciliation mode (see table). `dismiss` is gated in code on `gate_outcome=proceed` per the gm-j46u9o ruling (see callout above); it is still not the default. `acknowledge`, and `dismiss` outside the verified/`proceed` case, remain **policy-orphaned** — do not enable beyond that without re-deciding the no-auto-dismiss policy (`gm-92dqd`). |
| `GC_MPR_STALE_CR_VERIFY_CMD` | shell cmd (qwen-local) | Per-concern verifier: reads the prompt on stdin, writes a verdict with a `## Addressed` line. |
| `GC_MPR_STALE_CR_VERIFY_TIMEOUT` | secs (`120`) | Per-concern verify timeout. |
| `GC_MPR_STALE_CR_MAX_DIFF_FILES` | int (`40`) | Cap on since-review file count (after PR-file scoping) before failing to `uncertain` instead of calling the verifier. |
| `GC_MPR_STALE_CR_MAX_DIFF_CHARS` | int (`20000`) | Cap on since-review patch bytes (after PR-file scoping) before failing to `uncertain` instead of calling the verifier. |

**Follow-ups (not in this version):** verdict-change delta *compute* (FIX #1 keeps full
compute); per-reviewer-commit dedup for `surface` mailing (today it surfaces once per new
head, the natural per-push cadence, gated by the queue's `head_sha` tracking).
