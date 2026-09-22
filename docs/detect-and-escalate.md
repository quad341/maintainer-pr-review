# Detect-and-escalate maintainer policy (design spec)

## Problem

mpr reviews a PR diff **in isolation** and emits one of five verdicts
(auto-merge | fix-merge | cherry-pick | request-changes | close-superseded).
Some PRs have a correct disposition that is **inexpressible as a single
verdict** and depends entirely on facts *outside the diff* — e.g. a follow-up
PR merged part of it, files moved to another repo, or an unresolved human
review exists. Naive automation can "win the race" against a live human and act
wrongly.

Motivating case (gastownhall/gascity#2332): correct disposition was
supersede 2 files (already in main via a reworked follow-up), retarget 1 file
(a prompt that moved to a sibling packs repo post-migration), cherry-pick 5
clean files, and close the original. A human maintainer had left a
`CHANGES_REQUESTED` review. No single verdict captures that, and acting
automatically would have overtaken the human.

This is the **intake half** of a policy whose **executor half ships** as
`commands/extract-supersede.sh`.

## 1. Detector — cheap out-of-diff signals

Most inputs are already on disk before intake runs (`review-pr.sh` fetches PR
metadata + reviews in one `gh pr view`), so the strongest signals cost zero
marginal calls.

| Signal | Detect | False-positive profile |
|---|---|---|
| **(d) Unresolved non-bot review, esp. `CHANGES_REQUESTED`** | Already-fetched reviews + `reviewDecision`. Filter to non-bot authors, keep latest per author; flag if any is `CHANGES_REQUESTED`. | **Very low.** A human asked for changes — that IS the out-of-diff fact. Yielding to a human is never harmful, only slower. **Strongest signal; ship first.** |
| **(a) Base far behind main** | One call: `compare/{base}...{default}` → `.behind_by`. Threshold ~50–100. | **Low–moderate.** Long-lived integration branches are legitimately behind; gate only when base IS the default branch. |
| **(b) Files overlap since-merged PRs (possible supersession)** | Search recently-merged PRs touching the same paths after this PR opened. | **Moderate** — costliest + noisiest. Two PRs touching one file ≠ supersession. **Escalate, never auto-act.** |
| **(c) Touches a migrated/relocated tree** | Static path-glob map in `repo-policy.py`. Pure string match, no network. | **Very low** and self-maintaining — only flags operator-marked moved paths. |
| **(e) PR age + DIRTY/CONFLICTING** | `createdAt` age + `mergeable == "CONFLICTING"`. Zero calls. | **Moderate alone**; valuable as a corroborator, not a standalone trigger. |

**Recommended set:** ship **(d)** as a hard gate; add **(c)** (near-free); add
**(a)** and **(b)** as soft signals that escalate, never act; use **(e)** as a
corroborating weight only. Emit fired signals into an `out-of-diff-signals.json`
artifact so escalation hands the human a ready-made dossier.

## 2. Yield rule — the hard guard

> If the PR carries an unresolved review from a non-bot author (any state, and
> unconditionally if `CHANGES_REQUESTED`), mpr takes **no mutating action** — no
> merge, no fix-merge push, no close, no request-changes — and hands the PR to a
> human with the gathered out-of-diff context.

**Where it slots:** the intake gate in `review-pr.sh`, immediately after
reviews/metadata are fetched and **before the intake ensemble** — mirroring the
existing empty-packet and too-large short-circuits. Cheapest, earliest, safest
seam: zero model budget, emits a real terminal `review-decision.json`
(new category, e.g. `defer-human` / `stand-down`) so the queue records the head
SHA and stops re-picking. Reuse the existing `escalate_to_human_hold()`
mechanism (write `human-hold.json`, mail the mayor, file a bead, post nothing
to GitHub); only the *trigger* and *reason* change.

## Executor: `extract-supersede.sh`

After yielding, a human reads the dossier and runs `extract-supersede.sh` to
express the multi-way disposition. It carries the **source-PR-head** version of
each chosen file (the contributor's real work), path-maps for cross-repo
targets, preserves credit via `Co-Authored-By`, opens the new PR, and closes
the source as superseded — all `--dry-run`-able first.

**Safety note (whole-file carry):** the command replaces the *entire* target
file with the source-PR-head version. This is only safe when the file has **not
diverged on the target's default branch since the PR forked** — otherwise it
silently reverts intervening work. Before a real run, verify each carried file
is absent from `compare/{forkpoint}...{default}`. For files that *have*
diverged across branches/repos (e.g. a prompt that exists in two repos with
different surrounding content), do **not** whole-file carry — apply the hunk
manually.

## Smallest first increment

Ship only the yield-on-unresolved-non-bot-review gate (signal (d)), reading the
already-fetched reviews, wired into the `review-pr.sh` intake short-circuit,
reusing the existing human-hold mechanism. Zero new network calls, zero new
model spend, one new terminal category + one artifact. This single gate would
have prevented the #2332 failure mode entirely.

## Over-build risks to refuse

- **No** sixth *acting* verdict for "supersede-N/retarget-M/cherry-pick-K." The
  disposition space is combinatorial; new states are **non-acting**
  (`defer-human`), and the human drives `extract-supersede`.
- **No** auto-`extract-supersede` path. Keep a human between detection and the
  cross-repo split.
- Signal (b) at most *escalates*; defer it until (d)+(c) are proven.
- Compute soft signals lazily, only after (d) or (c) fired, so the common clean
  PR pays nothing.

## Related directive: description quality

mpr should also detect weak PR descriptions and propose/apply an improved one
(crediting the contributor) so good code never ships under a bad description.
`extract-supersede.sh --body-file` / `--close-comment-file` are the seams for
landing a maintainer-authored description on a re-homed PR.

## As-built (gm-a73w, 2026-06-03)

Rescued off the abandoned `builder/ga-4gecl9-mpr-large-diff` branch and landed on
the **shared escalation seam** (`scripts/escalation-lib.sh`) that the ambiguity
trigger introduced — exactly the convergence
[`ambiguity-escalation.md`](./ambiguity-escalation.md) "Relationship" anticipated.
One reason-code registry, one dossier envelope, one mayor composer; the two
triggers differ only in detector + payload.

**Shipped (the "smallest first increment" from this spec):**

- **Executor** — `commands/extract-supersede.sh` + `tests/test-extract-supersede.sh`
  (31 assertions), registered as `gc maintainer-pr-review extract-supersede`.
  Unchanged from the branch: it was already standalone and `--dry-run`-guarded.
- **Detector — signal (d) only**, the hard gate. `scripts/out-of-diff-lib.sh`
  exposes the pure `out_of_diff_signals_json(reviews.json, pr_author)`: the LATEST
  review per non-bot, non-author reviewer; escalate iff any is
  `CHANGES_REQUESTED`. Bots = `*[bot]` suffix + the `GC_MPR_DEFER_HUMAN_BOTS` csv.
  Master switch `GC_MPR_DEFER_HUMAN_ENABLE` (default **1**).
- **Wiring.** `review-pr.sh` runs the detector PRE-ensemble (after the
  codeql-precheck, before the intake-input build) and, on a fire, emits a terminal
  `category=defer-human` decision with `.out_of_diff` + exits 0 — **zero model
  spend**, mirroring the `skip-too-large` short-circuit. `run-pr.sh` gates on
  `category=="defer-human"` BEFORE `maybe_rebase_on_conflict` (so a yielded branch
  is never touched) and calls `escalate_deferred_to_mayor`, the sibling of
  `escalate_ambiguous_to_mayor`. Both wrappers route through the one
  `mpr_escalate_to_mayor` composer (hold + throttle + rich mail) and the one
  `mpr_escalation_dossier_json` envelope.
- The rich mayor mail names the unresolved reviewer(s) and hands the operator a
  ready-to-edit `extract-supersede --dry-run` invocation as the "extract" option.

**Why signal (d) only.** Per this spec's "smallest first increment" + "over-build
risks to refuse": (d) alone would have prevented the #2332 failure mode, needs
zero new network/model calls, and exercises the whole seam end-to-end. The soft
signals are deferred, and `out_of_diff_signals_json` records which it computes in
a `checked` array so a later increment extends it truthfully:

- **(a) base far behind / (e) age+CONFLICTING** — cheap to add (metadata already
  on disk); soft signals that escalate, never act.
- **(b) since-merged file overlap** — costliest + noisiest; escalate only.
- **(c) relocated/migrated tree** — needs a path-glob map in `repo-policy.py`
  (absent on main today); add the map, then the signal.

**Safe-by-construction.** A fired signal only ever ADDS a human-hold; it can never
cause an automated action (yielding to a human is never harmful, only slower).
That is why `GC_MPR_DEFER_HUMAN_ENABLE` defaults on, matching the sibling
ambiguity feature and the operator's "broad is good" stance — flip to 0 for a
soak if preferred. Mail throttle: the generalized `GC_MPR_ESCALATION_MAX_PER_DAY`
(0 = unlimited) caps the rich follow-up mail per reason-code per repo per UTC day;
the legacy `GC_MPR_AMBIGUITY_MAX_PER_DAY` is honored as a fallback.
