# Maintainer issue cross-reference (`issue-xref`)

> Epic `gm-tkpor` · build `gm-tkpor.7`. A vibe-maintainer step: when a PR
> doesn't link the issue(s) it fixes or relates to, mpr adds the
> cross-reference **for** the contributor — a clearly maintainer-attributed,
> **reference-only** block on the PR description. It **never** closes an issue
> and **never** uses closing keywords. Scope: a maintained-repo allowlist
> (`gastownhall/gascity` only, for now).

## Why

Contributors routinely open a PR without wiring it to the issue it addresses.
The issue then rots in triage and the PR looks context-free. The vibe-maintainer
move is to do that small linking work *for* the contributor, so the tracker
stays honest and a reviewer can see the connection — without making the
contributor push another commit. The link is informational: it adds a GitHub
cross-reference for visibility, nothing more.

This was prototyped live on `gastownhall/gascity` by the mayor before being
baked in here. Those runs set the gates encoded below:

| PR → issue | outcome | lesson |
|---|---|---|
| #3693 → #1857 | written (fixes-partial) | honest partial wording: "Bug 2; Bug 1 still open" |
| #3310 → #1920 | written (related) | deep-confirm downgraded an overclaimed *fixes* to *related* |
| #3777 → #3754, #3313 → #1250 | written (related) | clean related links |
| #3318 → #3364, #3275 → #2803 | skipped | already linked from the issue side (both-direction idempotency) |
| #3773 → #1249 | held | deep-confirm **refuted** a title-level false positive |

## Where in the flow

A per-PR step that runs **after** intake/synthesis and is **independent of the
merge decision** — it fires for *every* in-scope PR, before any hold/exit gate,
so a held / request-changes / superseded PR still gets its cross-reference.

```
review-pr (intake + synthesis) → refresh_locals → process_content_dependencies
   → [issue-xref step]  ← here (fail-open; reuses the run dir's diff + metadata)
   → arch-hold / deps / CodeQL / docs-render / ambiguity / defer-human gates
   → rebase / mergeable guard / stale-CR
   → publish / fix-executor / merge
```

The step is wrapped so nothing it does — a model call, a `gh` write, a `bd`
create — can break the merge pipeline. Anything that fails is logged and the run
continues unchanged.

## The two-stage matcher

The repo has hundreds of open issues (gascity ≈ 330), so we can never feed every
full body to a model. Two stages:

1. **MATCH** (cheap, one call). The PR (title / body / diff) plus a *digest* of
   open issues (number / title / labels) → a small candidate set with a
   provisional class + confidence. High recall, sane precision; an empty result
   is normal and fine. Capped at `GC_MPR_ISSUE_XREF_MAX_CANDIDATES` (default 5).
2. **DEEP-CONFIRM** (mandatory, one call per candidate). The candidate's **full
   issue body** plus the PR diff/body → `match` (true/false), final class,
   confidence, and the public one-liner. **Title/summary matching alone is
   insufficient** — this gate is what caught the #3773 false positive and the
   #3310 overclaim. Only a `match=true`, `confidence=high`, not-already-linked
   verdict is eligible to write.

Both stages default to Opus 5 (`GC_MPR_ISSUE_XREF_MODEL`) via the same
`claude-fallback` idiom as synthesis and the fix executor.

### Classification

`related` | `fixes-full` | `fixes-partial`. GitHub has no "fixes-without-close",
so partial fixes are expressed publicly as **"Related to"** — the class is
recorded internally (eval beads) but the public block always uses the
non-closing form. The nuance lives in the honest one-liner, e.g. *"addresses the
runner UID mismatch (Bug 2 of that issue); Bug 1 is separate and still open."*

## Idempotency (both directions)

A candidate is **skipped** (recorded, not written) if *any* holds:

- **(a)** the PR body already mentions `#N` (computed *after* stripping our own
  block, so we don't self-match);
- **(b)** the issue ↔ PR timeline already carries a cross-reference
  (`gh api repos/O/R/issues/<PR#>/timeline`, `event=="cross-referenced"`, real
  issues only — a sibling-PR mention doesn't suppress an issue link);
- **(c)** our marker block already lists `#N`.

In the prototype, the two cleanest matches were already linked from the issue
side and would have been redundant — (b) is not optional.

**Eval-bead idempotency** is a fourth axis: we never create a second
`(repo, pr, issue)` eval bead. This matters because the order queue re-reviews a
PR on every push; without it, the eval dataset would flood with duplicates.

## The on-PR block

Appended to the PR **description** (not a comment) under a stable marker so
re-runs refresh in place. Exact shape (the blessed prototype format):

```
<!-- mpr:issue-refs v1 -->
---
🔗 **Maintainer cross-reference** — added by the gascity maintainers, no action needed from you:
- Related to #1857 — addresses the runner UID mismatch (Bug 2 of that issue); Bug 1 is separate and still open.

<sub>Linked for triage visibility — not auto-closing. If this looks off, just delete this block.</sub>
<!-- /mpr:issue-refs -->
```

Write rules (enforced in code + prompt):

- **Never** closing keywords (fix/fixes/fixed/close/closes/closed/resolve/…).
- Each issue `#` appears **exactly once** per block. A second reference uses
  "that issue" / "the filed issue"; `issue_xref_sanitize_line` strips any leaked
  re-mention so a double cross-reference can't happen.
- Minimal public footprint: **no** confidence, internal bead IDs, or reasoning
  on GitHub — that lives only in the eval bead.
- The contributor's body is preserved exactly: fetch it, strip any prior block,
  append, write back via `gh pr edit --body-file`. A re-run with a changed match
  set refreshes the block (carrying forward still-valid links) without
  duplicating it.
- The byline derives from the repo (`the <reponame> maintainers`), overridable
  with `GC_MPR_ISSUE_XREF_MAINTAINER_PHRASE`.

## Eval beads (the dataset)

One bead per **evaluated** candidate (deep-confirmed; not the stage-1 rejects),
for **every** outcome — `written` · `shadow-would-write` · `skipped-already-linked` ·
`low-confidence` · `refuted`. Label `mpr-issue-ref`, parent `gm-tkpor` (both
knob-configurable). Fields: repo, PR#, issue#, class, confidence, outcome,
public wording, and the internal reasoning. This is the dataset the operator
uses to score precision later (did the `fixes` ones actually resolve?). Bead
recording is fail-open and idempotent; `bd` writes are paired with an export
(beads don't persist to JSONL otherwise).

**`written` vs `shadow-would-write`.** These are the same gate — a clean,
high-confidence, not-already-linked match — separated only by mode. `written`
means a block was actually posted to the PR (a live `write`-mode run, i.e. the
human-in-the-loop standalone path or the queue once flipped live).
`shadow-would-write` means the autonomous queue, running in `shadow`, *would*
have posted it but suppressed the write. The split is deliberate: when scoring
the dataset, `shadow-would-write` is exactly the set the unattended matcher
would have pushed to contributor PRs, which the operator must be able to grade
in isolation from genuine writes before flipping the queue to `write`. Filter
with `mpr.xref.outcome == "shadow-would-write"` (metadata) to isolate that set.

**Promotion (the only in-place outcome change).** Idempotency is otherwise
create-once, but when a pair already has a `shadow-would-write` bead and a later
**live** `write` run posts the block (the blessed *shadow → review → promote via
the standalone command* flow, or the concurrent backfill racing the queue), the
bead is upgraded in place to `written` (metadata + title refreshed, a promotion
note appended) so the dataset never freezes at the would-write. `written` is
otherwise sticky, and a `shadow-would-write` that a **third party** later links
is left as-is — the queue independently spotting the same link is a precision
signal, not noise to overwrite.

## Modes & rollout

`GC_MPR_ISSUE_XREF_MODE`:

- **`write`** — deep-confirm, write the PR block, record eval beads.
- **`shadow`** — deep-confirm + eval beads, **no** PR write (observe only).
- **`off`** — skip the step entirely (also `GC_MPR_ISSUE_XREF_ENABLE=0`).

**Staged rollout.** The prototype was human-in-the-loop. The **autonomous order
queue ships in `shadow`** so eval beads accrue for operator review before the
queue writes to contributor PRs unattended. A human running
`gc maintainer-pr-review run-pr` / `issue-xref` by hand still defaults to
`write`. The mode is set explicitly on the order's `exec` line in
`orders/maintainer-pr-review-queue.toml` (orders run under `sh -c`, so the env
prefix takes effect and is authoritative); `scripts/order-review-queue.py` keeps
a matching `setdefault` only as a fallback for a direct run outside the order.
**Flip the queue live** by changing that one token `shadow` → `write` on the
order's `exec` line.

## Standalone command

```bash
gc maintainer-pr-review issue-xref --pr <number-or-url> [--repo owner/repo]
                                   [--write | --shadow | --dry-run]
```

`--write` (default) writes + beads; `--shadow` beads only; `--dry-run` previews
(writes nothing, no beads). Prints the record directory, which holds
`issue-xref.json` (summary), `records.json` (per-candidate outcomes),
`verdicts.json`, and the per-stage model inputs/outputs for audit. The identical
logic runs automatically inside `run-pr`.

## Tuning knobs

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_ISSUE_XREF_ENABLE` | `1`/`0` (`1`) | Master switch. |
| `GC_MPR_ISSUE_XREF_MODE` | `write`/`shadow`/`off` (`write`; queue ships `shadow`) | Write the PR block, observe-only, or skip. |
| `GC_MPR_ISSUE_XREF_REPOS` | csv (`gastownhall/gascity`) | Maintained repos in scope. |
| `GC_MPR_ISSUE_XREF_MODEL` | str (`claude-opus-5[1m]`) | Model for both stages. |
| `GC_MPR_ISSUE_XREF_PARENT` | bead-id (`gm-tkpor`; empty = none) | Eval-bead parent. |
| `GC_MPR_ISSUE_XREF_LABEL` | str (`mpr-issue-ref`) | Eval-bead label. |
| `GC_MPR_ISSUE_XREF_EVAL_BEADS` | `1`/`0` (`1`) | Record eval beads. |
| `GC_MPR_ISSUE_XREF_MAX_CANDIDATES` | int (`5`) | Cap deep-confirm candidates per PR. |
| `GC_MPR_ISSUE_XREF_MAX_ISSUES` | int (`500`) | Cap the open-issue digest. |
| `GC_MPR_ISSUE_XREF_MAINTAINER_PHRASE` | str (`the <reponame> maintainers`) | Public byline. |
| `GC_MPR_ISSUE_XREF_TIMEOUT` | secs (`240`) | Per model call. |
| `GC_MPR_ISSUE_XREF_MODEL_CMD` | cmd | **Test hook** — stdin→stdout model stub. |
| `GC_MPR_ISSUE_XREF_INJECT` | path | **Test hook** — inject deep-confirm verdicts. |

## Failure model

Fail-open throughout. A failed match call → no candidates. A failed deep-confirm
→ that candidate is recorded `refuted`, never written. A failed `gh pr edit` →
the records/beads are still kept; no block is posted. A failed `bd` → swallowed.
The step always returns success to `run-pr`.

## Deferred (do not build yet)

- **`completes-partial` detection** — a partial fix that *completes* an
  already-partial issue (→ a genuine close-candidate). When built, source the
  fix history from GitHub's issue timeline (every maintainer's linked PRs), not
  our eval beads — we are not the only maintainer, so our beads are a partial
  view.
- **Auto-closing** — explicitly out of scope. This step is reference-only.
- The **PR-vs-issue filing-time race** — accepted as imperfect.
