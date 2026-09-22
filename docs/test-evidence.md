# "Tests passed" and "tests ran" are different questions (ga-4twfqq)

`mpr_classify_rollup` answers **is anything red?** It treats `SKIPPED` as a
success, which is right: a path-gated job that did not apply is not a failure.

That is also, exactly, why it cannot answer **was this code evaluated?** — and
for a while nothing else did either.

## The incident

gastownhall/gascity#4967: a 44-file, +5303-line change to session reconciliation.
About as critical-path as that repo gets. Its real rollup, captured and now
checked in as `tests/fixtures/rollup-pr4967.json`:

```
mpr_classify_rollup -> passing
mpr_rollup_counts   -> 7 SUCCESS / 0 FAILURE / 0 CANCELLED / 9 SKIPPED / 0 pending
```

All 16 checks, in full:

| conclusion | check |
|---|---|
| SKIPPED | `Dispatch requested suite` ×6, `[code]smith`, `remove-triage-label` |
| SUCCESS | `remove-label`, `remove-triage-label` ×4, `request-docs-review` ×2 |

Not one built, linted, or tested the code. `ci.yml` never ran at all — #4967 is a
fork PR. The seven "successes" are label and docs bots.

mpr's ensemble reviewed this PR and **split three ways** (qwen `auto-merge`,
claude `fix-merge`, codex `request-changes`). None of the three keyed on the fact
that no tests ran. The ambiguity report mentioned it only in passing, inside a
sentence about something else.

## Why the prompt fix alone would not have worked

The synthesis prompt *already* said, in the critical-path block:

> COUNT TOTAL CHECK-RUNS, not just failures … zero failures out of zero executed
> tests is a green light for nothing.

It was bullet 3 of 4, and it asked the model to tally a 16-element JSON array by
hand while a deterministic line directly above it said `ci status (rollup):
passing`. **Instruction lost to ground truth.** Writing that bullet louder would
have lost the same way.

So the fix is a second deterministic fact, not better prose:
`mpr_test_evidence` in `scripts/ci-state-lib.sh`, computed once in `review-pr.sh`
and surfaced to the ensemble, to the synthesis step, and into
`review-decision.json` as `pr_state.test_evidence`.

## Why it is declared per repo and not a name heuristic

The obvious implementation matches check names against `/test|spec|suite|e2e/`.
It does not survive contact with the repo it was written for. Real gascity test
checks are named:

```
Integration / packages-core-1-of-4     Contract / acceptance A (bd current)
Mac / acceptance (Tier A)              Preflight / unit cover (noncmdgc)
cmd/gc process / shard 7 of 12         Worker core phase 2 summary
```

Almost none contain the word "test". Measured on #5576, that regex finds **4** of
the **62** checks that are genuinely evidence — so the heuristic reports
"tests: not run" on a fully-tested PR. A false alarm on essentially every PR gets
the signal ignored within a day, and a signal that cries wolf is worse than no
signal, because this one's whole job is to be believed on the rare PR that needs
it. `tests/test-test-evidence.sh` asserts that ratio, so if a name heuristic ever
does become viable, the suite says so.

What makes a check real evidence is not its name; it is that **this** repository
runs it as a suite that evaluates the code. That is knowable only per repo, which
is the shape `generated_artifacts` already uses: declared per repo, derived from
the repo's own CI, empty by default, with the undeclared consequence stated
honestly rather than guessed.

**Aggregates are deliberately excluded.** `Check` and `CI / required` can conclude
SUCCESS while every job beneath them skipped — precisely the vacuous green this
axis exists to expose.

## The states

| state | meaning |
|---|---|
| `passed` | ≥1 declared evidence check concluded SUCCESS |
| `failing` | a declared evidence check failed — tests **did** run |
| `pending` | declared evidence checks still in flight |
| `not-run-opt-in` | every evidence check present is a declared opt-in suite, all skipped — nobody requested it |
| `not-run-not-applicable` | evidence checks present and all skipped, but ≥1 is **not** opt-in — the ordinary suites looked and declined |
| `not-run-absent` | checks ran, but **not one** declared evidence check is present. This is #4967 |
| `none` | the rollup is empty |
| `undeclared` | this repo declares no evidence checks |

`undeclared` is explicitly **not** `passed` and not silence (ga-4gm3g5 NFR-2:
ambiguous evidence state is untrusted, not green). The caller says the question is
unanswerable here rather than implying tests ran.

`pending` outranks `failing`, mirroring `mpr_classify_rollup`: the caller waits and
re-asks, so the verdict lands on a finished run.

### The precedence that was written backwards first

`not-run-not-applicable` outranks `not-run-opt-in`, and the reverse is what this
function was first built with. The naive rule — *any opt-in suite among the skips
→ opt-in* — makes `not-run-not-applicable` **unreachable** the moment a repo
declares an opt-in prefix at all, because gascity's `Mac / *` suites are skipped
on every ordinary PR (verified: 9–10 skipped `Mac / *` checks on #5003, #5576 and
#5580, PRs whose Linux suites all ran). A docs-only PR would then report
`tests: NOT RUN (opt-in suite, never requested)` — an alarming phrase for the most
benign case there is, on most such PRs. That is the same false-alarm death the
name-heuristic section rejects, arriving by a second road.

The discriminator is therefore whether a **non-opt-in** evidence check is present
and skipped. If one is, the repo's ordinary suites did look at these paths and
declined → `not-run-not-applicable`, the calm phrasing. Only when *every* evidence
check present is opt-in is "nobody requested it" both true and actionable.

`not-run-absent` is decided before the opt-in question is asked at all: with zero
evidence checks present there is nothing to ask it about.

**`Dispatch requested suite` is declared as neither.** It is a label dispatcher
(`if: label == 'needs-mac' || label == 'needs-review-formulas'`), so it skips on
essentially every label event on every PR — six such skips on #4967 alone.
Declaring it would fire this signal constantly.

## What it does *not* do

It does **not** replicate `ci.yml`'s path-category → job mapping (ga-4gm3g5
Mechanism A / ga-oaz41a). That rule lives in the gascity repo and would rot
silently if copied here. This reads only what the rollup reports.

A non-`passed` state does **not** block the PR, and is not a veto. It removes
"the tests pass" from the table; the synthesis must show where that left it.

## Keeping the declaration honest

If `ci.yml`'s job names change, `test_evidence.evidence_check_prefixes` **must
change with them**. A prefix left behind after a rename silently stops matching,
and the state decays to `not-run-absent` — which reads exactly like a real #4967.

That is why `mpr_test_evidence_detail` names the checks it counted, and why the
prompts surface it. A stale declaration then presents as a stale declaration
rather than as a false alarm. Same principle as `mpr_rollup_counts`, which exists
because the #5003 hold said "CI is failing" and named nothing.

`review-decision.json` also carries `test_evidence_echo` /
`test_evidence_echo_parse`: what the synthesis said when asked to copy the state,
and whether it agreed. Purely diagnostic — no gate reads it. It exists because
silent non-adoption of a prompt section looks identical to a prompt section that
works, and on a signal designed to fire rarely nobody would notice for months.

## Stack synthesis (ga-0i14tr)

`stack-review.sh` used to carry no CI state into the stack synthesis prompt at
all — not this axis and not `ci status (rollup)` either. Stack **members**
already got the test-evidence block, because their intakes are built by
`review-pr.sh` (`GC_MPR_INTAKE_ONLY=1`); the stack-wide synthesis did not.

Fixed by reading each member's state back off the `pr_state` that
`review-pr.sh`'s own intake pass already wrote into its
`review-decision.json` — one `jq` read per member, not a second derivation
from the raw rollup. That distinction matters: `ci-gate-lib.sh` and
`review-pr.sh` keeping two independently-maintained copies of the
classification rule is exactly what produced a false regression on
gascity#5003 (see `ci-state-lib.sh`'s header). `stack-review.sh` sources
`ci-state-lib.sh` only for `mpr_test_evidence_phrase`, the pure state→prose
lookup — never to reclassify a rollup itself.

The result folds into the same `members.json` that already feeds
`stack-synthesis-lib.py`'s `StackMember` dataclass (three new optional
fields — `ci_status`, `test_evidence`, `test_evidence_phrase` — picked up
automatically by its generic `StackMember(**item)` unpacking, no new CLI
flag needed), and `build_input()` renders it as its own prominent
"CI / TEST EVIDENCE PER MEMBER" prose block, per member, ahead of the diff —
not just buried in the JSON list. That placement is deliberate: burying a
deterministic reading inside a JSON blob the model must parse is the same
mistake #4967 made at the single-PR layer before the fix described above.
A member missing from the map (shouldn't happen — `stack-review.sh` only
reaches this code once every member has a `run_dir`) degrades to an
honestly-labelled `ci=unknown` / `tests: unknown`, never a hard failure.

Not part of `cache_key()`: a CI-only flip at a fixed `head_oid` does not
invalidate the cached stack verdict, matching the staleness the reused-intake
path already tolerated rather than introducing a new rule.

## Guarded by

`tests/test-test-evidence.sh`, which asserts an **orthogonality** rather than a
value: on the real #4967 rollup, `mpr_classify_rollup` must still say `passing`
**and** `mpr_test_evidence` must say `not-run-absent`. A change that makes those
two agree has destroyed the second axis, whichever direction it moved.

The stack-synthesis path (ga-0i14tr) above is guarded at two layers:
`tests/test-stack-synthesis.sh` (section 10) pins that `build_input()` renders
the per-member block, attributes each value to the right PR number, includes
both the JSON fields and the prose phrase, and degrades to honest `unknown`
defaults on a `members.json` that predates the fields — pure-function,
no `stack-review.sh` involved. `tests/test-stack-review.sh`
(`happy_path.ci_block_present`, `.ci_100_attributed`, `.ci_101_attributed`)
plants two members with *different* `pr_state.ci_status`/`test_evidence` in
their `review-decision.json` fixtures and asserts the real bash enrichment
path carries both through, correctly attributed, into the final
`stack-synthesis-input.md` — the end-to-end counterpart the pure-function
tests can't cover on their own.
