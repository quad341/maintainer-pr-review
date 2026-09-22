# Ambiguous-intent escalation (design spec)

> Status: **IMPLEMENTED 2026-06-03** (bead gm-rah973, operator-approved with
> recommended defaults). Shipped behind `GC_MPR_AMBIGUITY_*` env knobs. See the
> [As-built](#as-built-2026-06-03) section at the end for the resolved open
> questions and the deviations from this original sketch. Sibling spec to
> [`detect-and-escalate.md`](./detect-and-escalate.md) — same mechanism,
> different trigger. (As of this writing `detect-and-escalate.md` and its
> executor `extract-supersede.sh` are stranded unmerged on branch
> `builder/ga-4gecl9-mpr-large-diff`; see "Relationship" below.)

## Problem

mpr forces every PR into one clean 5-class verdict
(auto-merge | fix-merge | cherry-pick | request-changes | close-superseded).
Some PRs are **ambiguous in intent** — the right disposition is a genuine
judgement call the operator should weigh in on, not something to jam into a
verdict and act on. The operator (2026-05-23) asked: when a PR is ambiguous,
mpr should **escalate to mayor** (who relays to the operator) *before* forcing a
decision. Operator chose the BROAD trigger set: "broad is good; we can always
adjust."

This is distinct from the existing **mechanical** human-hold (CI-unknown,
executor-failed) and from `detect-and-escalate`'s **out-of-diff** signals
(unresolved human review, supersession). Same escalation *mechanism*; new
*trigger* + *reason code* (`ambiguous-needs-discussion`), so it stays auditable
and distinguishable.

## Triggers — escalate if ANY fire (broad by design)

1. **Scope / intent mismatch (synthesis self-flag).** The diff bundles unrelated
   concerns or exceeds the stated PR purpose. Synthesis (Opus) is the right judge
   — it already reads metadata + diff + all three reviews. Add a new orthogonal
   output field to the synthesis prompts and let the model raise it.
2. **Low ensemble consensus.** The three intake reviewers (Qwen / Opus / Codex)
   land on materially different decision classes. Mechanically computed from the
   per-reviewer `## Category` already required by `intake-prompt.txt`.
3. **Low synthesis confidence.** Synthesis already emits `## Confidence
   high|medium|low`. Wire `low` (corroborated — see thresholds) into the signal
   set instead of letting it pass silently.

## Mechanism — reuse, don't rebuild

Everything routes through the existing `escalate_to_human_hold()`
(`commands/run-pr.sh:1430`). It already: patches `review-decision.json`
(`human_hold:true`, `human_hold_reason`, `orchestrator_overrode_synthesis:false`),
writes `human-hold.json` + a queue-terminal `publish-result.json`, logs a stderr
block, **mails mayor**, and files a tracking bead. The bead asks only that the
*trigger* and *reason* change — so we add a thin wrapper, not a parallel path.

### Field additions (operator-facing surfaces = first-class)

- **`scripts/synthesis-prompt.txt` AND `scripts/synthesis-prompt-stack.txt`**
  (keep parity — phase-2b stack synthesis already mirrors these): add one new
  required section, orthogonal to `## Category` so `valid_category()`
  (`run-pr.sh:873`) is untouched:

  ```
  ## Ambiguous
  one of: no | yes
  If yes, one line: the specific intent ambiguity (scope creep / bundled
  unrelated concerns / genuine disposition judgement call). Otherwise: no
  ```

  Synthesis still picks a best-guess `## Category` (no silent downgrade), but a
  `yes` here diverts to escalation instead of publish. This is trigger #1.

### Consensus computation (trigger #2)

`intake-prompt.txt` already mandates `## Category` per reviewer; the intake
outputs are on disk at `$RUN_DIR/intake/{qwen,claude,codex}-review.md`
(`run-pr.sh:591-596`). Hoist the existing `extract_single_line()` helper
(`run-pr.sh:1354`, currently function-local) to script scope (or
`scripts/ci-gate-lib.sh`) and pull each reviewer's category.

Keep escalation **rare** by comparing decision *families*, not raw classes:

- ship-family   = { auto-merge, fix-merge, cherry-pick }
- hold-family   = { request-changes, close-superseded }

Escalate on a **family straddle** — the reviewers split across the ship/hold
boundary (e.g. one `fix-merge`, one `request-changes`). Do NOT escalate on
within-family disagreement (`auto-merge` vs `fix-merge` is normal and both
ship). Failed reviewers are dropped; only escalate if ≥2 reviewers produced a
category and they straddle. (Threshold tunable — see Open questions.)

### The wrapper

`escalate_ambiguous_to_mayor()`:
1. Build `ambiguity-signals.json` dossier (mirrors detect-and-escalate's
   `out-of-diff-signals.json`): which triggers fired, the three reviewer
   categories, synthesis `category` + `confidence`, the synthesis ambiguity
   line, and the proposed options.
2. Compose a **rich** mayor mail body (the bead requires this for a fast
   mayor↔operator decision): the specific ambiguity reason, a concise diff
   summary, the ensemble split (who said what), and **PROPOSED OPTIONS**
   — merge-as-is / split into separate PRs / request-changes.
3. Delegate artifact-writing + bead-filing to
   `escalate_to_human_hold "ambiguous-needs-discussion: <reason>"` (so the
   queue-terminal, audit flags, and tracking bead come for free), then send the
   rich body as a follow-up `gc mail send mayor` (the base mail is terse by
   design; the dossier is the human-facing artifact).

### Placement

A new gate in `run-pr.sh` **after synthesis + after the CodeQL veto**
(`run-pr.sh:~930`) and **before publish dispatch** (`~1156`): if any ambiguity
signal fired, call `escalate_ambiguous_to_mayor` and return — skipping publish,
exactly as the mechanical human-hold paths (`~1632-1738`) already do.

## Test

`tests/test-ambiguity-escalation.sh` (wire into `tests/run-all.sh`):
- Fixture: synthesis output with `## Ambiguous: yes` (bundled unrelated changes)
  ⇒ escalation fires, publish is NOT called, reason is
  `ambiguous-needs-discussion`, `ambiguity-signals.json` written.
- Fixture: three intake categories straddling ship/hold ⇒ escalates.
- Negative: within-family disagreement (auto-merge vs fix-merge), `## Ambiguous:
  no`, confidence `high` ⇒ does NOT escalate (guards against routine stall).

## Smallest first increment

Ship trigger #1 only (the synthesis `## Ambiguous` self-flag → wrapper →
`escalate_to_human_hold`). It needs zero new model spend (one new prompt field),
reuses all the human-hold plumbing, and directly answers the operator's
motivating case (scope/intent mismatch). Add triggers #2 and #3 once #1 is
proven, behind the tunable thresholds below.

## Over-build risks to refuse

- **No sixth *acting* verdict.** Ambiguity is a non-acting escalation flag
  (like detect-and-escalate's `defer-human`), not a new category. `valid_category()`
  and the 5-class space stay intact.
- **Confidence `low` alone does not escalate.** Synthesis reports `low` fairly
  often; require corroboration (low **and** a family straddle, or low **and** the
  synthesis ambiguity flag) unless the operator explicitly wants the broad form.
- **Compute consensus lazily** — only parse intake categories when synthesis did
  not already flag ambiguity, so the common clean PR pays nothing.
- **Honor `mpr-orchestrator-no-silent-override`**: record the reason, never
  silently downgrade the synthesis category.

## Relationship to `detect-and-escalate`

These are two triggers of **one escalation family**, both reusing
`escalate_to_human_hold()`:

| Spec | Trigger | Reason code | Dossier |
|---|---|---|---|
| detect-and-escalate | out-of-diff facts (unresolved human review, supersession, relocated tree) | `defer-human` / `stand-down` | `out-of-diff-signals.json` |
| ambiguity-escalation (this) | in-diff/decision ambiguity (scope, consensus, confidence) | `ambiguous-needs-discussion` | `ambiguity-signals.json` |

**Recommendation:** port `detect-and-escalate.md` (and the built executor
`extract-supersede.sh` + tests) off the abandoned `ga-4gecl9` branch to main, and
implement both triggers against a single shared escalation seam — one reason-code
registry, one dossier convention, one mayor-mail composer. Building gm-rah973 in
isolation risks divergent conventions from a sibling that is already designed and
coded.

## Open questions for the operator (thresholds)

1. **Consensus rule.** Family-straddle (proposed default — rarest) vs any two
   reviewers in distinct classes vs all-three-distinct?
2. **Confidence.** Does synthesis `low` escalate on its own (broad, possibly
   noisy), or only when corroborated by a straddle / the ambiguity flag?
3. **Unify now or ship standalone?** Merge with detect-and-escalate into one
   escalation surface, or land the ambiguity trigger first?
4. **Throttle.** Cap ambiguity escalations per repo per day so a noisy threshold
   can't spam mayor before we tune it?

Defaults, pending answers, follow the operator's "broad is good" stance, exposed
as `GC_MPR_AMBIGUITY_*` env knobs so tuning needs no code change.

## As-built (2026-06-03)

Implemented for gm-rah973 after operator approval ("go, with your input" →
ship with the recommended defaults). All three triggers shipped on the per-PR
path; the four open questions resolved to their recommended defaults, exposed
as env knobs so no code change is needed to re-tune.

### Resolved open questions

1. **Consensus rule** → `GC_MPR_AMBIGUITY_CONSENSUS=family` (default). Escalate
   only on a ship/hold family straddle. `any-distinct` and `all-distinct` are
   selectable knobs.
2. **Confidence** → `GC_MPR_AMBIGUITY_CONFIDENCE=corroborated` (default). `low`
   escalates only alongside trigger #1 or #2. `alone` (broad) and `off` are
   selectable.
3. **Unify with `detect-and-escalate` now, or ship standalone?** → **Standalone,
   on a reusable seam.** Rescuing the ~590-line `extract-supersede.sh` + spec
   off the abandoned `builder/ga-4gecl9-mpr-large-diff` branch is a materially
   larger, separately-reviewable change. This shipped a clean, reusable
   escalation seam (one reason code `ambiguous-needs-discussion`, one dossier
   convention `ambiguity-signals.json`, one mayor-mail composer) that the
   detect-and-escalate trigger can later adopt without rework. **Follow-up
   DONE (gm-a73w, 2026-06-03):** detect-and-escalate was ported onto this seam.
   The seam is now `scripts/escalation-lib.sh` (reason-code registry +
   `mpr_escalation_dossier_json` shared envelope) plus run-pr's
   `mpr_escalate_to_mayor` composer; `escalate_ambiguous_to_mayor` is now a thin
   wrapper on it, alongside the new `escalate_deferred_to_mayor`. The
   `ambiguity-signals.json` dossier kept its filename (greppability) but now uses
   the shared envelope (its payload moved from `.ambiguity` to `.signals`). See
   [`detect-and-escalate.md`](./detect-and-escalate.md) "As-built".
4. **Throttle** → `GC_MPR_AMBIGUITY_MAX_PER_DAY=0` (unlimited, default). When
   set `>0` it caps only the **rich** follow-up mail per repo per UTC day; the
   hold itself and the terse hold mail are never throttled, so a noisy
   threshold can never cause an ambiguous PR to silently auto-act. *(gm-a73w:
   generalized to `GC_MPR_ESCALATION_MAX_PER_DAY`, now keyed per reason-code per
   repo per day so the two triggers throttle independently;
   `GC_MPR_AMBIGUITY_MAX_PER_DAY` is still honored as a fallback.)*

### Deviations from the sketch above (with reasons)

- **Computed in `review-pr.sh`, not `run-pr.sh`.** The sketch put the consensus
  parse in `run-pr.sh` (hoisting `extract_single_line`). On close reading,
  `review-pr.sh` already parses synthesis output, already has
  `extract_single_line`/`valid_category`, and has the three intake files local
  to it. So the signals are computed there and recorded as `.ambiguity` in
  `review-decision.json`; `run-pr.sh` stays the pure actor (reads
  `.ambiguity.escalate`, calls `escalate_ambiguous_to_mayor`). No helper hoist
  needed; parsing lives with the other synthesis parsing.
- **Logic extracted to `scripts/ambiguity-lib.sh`.** A pure, side-effect-free
  library (matching the pack's `ci-gate-lib.sh` / `run-lock-lib.sh` convention)
  holds the decision logic, so it is unit-tested directly
  (`tests/test-ambiguity-escalation.sh`, 34 assertions) rather than only
  through the full pipeline. Sourced by both `review-pr.sh` (per-PR) and
  `stack-review.sh` (stack), so the `.ambiguity` object shape is single-sourced.
- **Stack path: trigger #1 only.** Stacks honor the scope/intent self-flag (the
  stack synthesis emits `## Ambiguous`, parsed in `stack-synthesis-lib.py`,
  overlaid onto each member's `.ambiguity` by `stack-review.sh`). The
  3-reviewer straddle (#2) is a single-PR notion and is **not** modelled at the
  stack level yet — a noted follow-up. `run-pr.sh`'s gate is null-safe
  (`.ambiguity.escalate // false`), so any run dir without the field is a no-op.

### File rollout (as-built)

- `scripts/ambiguity-lib.sh` — new. Pure signal/decision logic + JSON shape.
- `scripts/synthesis-prompt.txt`, `scripts/synthesis-prompt-stack.txt` — new
  `## Ambiguous` output field + scope/intent check instruction.
- `commands/review-pr.sh` — source the lib; parse `## Ambiguous`; pull the three
  reviewer categories; record `.ambiguity` in `review-decision.json`.
- `commands/run-pr.sh` — `escalate_ambiguous_to_mayor()` (dossier + rich mail +
  throttle) and the gate after the CodeQL veto, before publish dispatch.
- `scripts/stack-synthesis-lib.py` — `parse_output` emits `ambiguous` +
  `ambiguity_line`.
- `commands/stack-review.sh` — source the lib; compute the stack-wide
  `.ambiguity`; overlay it onto each member's decision in the patch loop.
- `tests/test-ambiguity-escalation.sh` — new. Unit (lib) + shape + contract.

### Follow-ups filed

- Port `detect-and-escalate` onto the shared escalation seam (open question 3).
- Stack-path trigger #2 (per-member reviewer straddle), if it proves wanted.
