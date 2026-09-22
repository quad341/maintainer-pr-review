# maintainer-pr-review — vibe-maintainer PR workflow

City-local maintainer PR workflow following Steve Yegge's "vibe maintainer" philosophy: the default question is **"what's the path to ship this?"** — not "is this perfect?" Request-changes is the last resort. The maintainer absorbs integration work (mechanical fixes, missing test wiring, merge conflicts) so contributors don't bounce.

Canonical reference for the ethos: Steve Yegge, ["Vibe Maintainer"](https://steve-yegge.medium.com/vibe-maintainer-a2273a841040). The article's north-star — *"help contributors get to the finish line"* — and its diagnosis of *contributor starvation* (PRs that rebase-rot under a too-strict review gate) are the lens for every decision in this pack.

## Decision taxonomy

| Class | Meaning | Maintainer action |
|---|---|---|
| `auto-merge` | Clean and low-risk; ship as-is | Approve + (per policy) merge |
| `fix-merge` | Useful direction; mechanical fixes needed | Fix executor pushes to contributor branch with attribution; verifier double-checks; approve + (per policy) merge |
| `cherry-pick` | Parts useful, parts droppable | Still an **alias for fix-merge** — a scoped fix on the contributor's own branch. Deliberately unchanged: see the note below. |
| `request-changes` | Contributor input genuinely needed | Post specific, appreciative ask. Sparingly. |
| `close-superseded` | Replaced by another PR/commit | Comment + close with credit. Requires `--superseded-by`. |

> **The `cherry-pick` verdict is not the cherry-pick route.** There *is* now a
> real route that applies a contributor's work on a maintainer-owned branch —
> [`cherry-pick-pr`](#cherry-pick-pr--land-a-pr-we-cannot-push-to) — but it is
> reachable **only** by an explicit human/mayor command, never by an ensemble
> verdict. Taking custody of someone's work is a deliberate act. The verdict
> string therefore stays an alias of `fix-merge`, and a test asserts it.

## Standalone checkout: two holds don't work outside the full monorepo (`gm-cvluh`)

Two of this pack's runtime checks depend on sibling packs that live in this pack's private city monorepo and aren't part of this pack's own tree. Inside that monorepo both resolve as designed. In any standalone checkout of just this pack — including this pack's public export — both degrade, silently and differently:

- **Architectural-significance hold never fires.** `arch-hold-lib.sh` looks for the `arch-surfaces` detector through a resolution ladder (env override, sibling pack directory, city root) and returns failure when none of those find it. Outside the monorepo `arch-surfaces` doesn't exist, so the hold always resolves "not architecturally significant" — no error, no log line calling out the degradation. A net-new architectural change is not actually caught by this hold in a standalone checkout.

- **Commitment-debt is permanently `undetermined`, never a false `none`.** `commitment-debt-lib.sh` (shipped in full here) resolves its filing-promise classifier, `lib/jev.sh`, at a relative path into a sibling pack this tree doesn't carry. This half is fail-closed by design — its own header states the invariant: *"WHAT MUST NEVER HAPPEN: a FAILED jev call reading as 'no debt'. Absence of evidence is recorded as `undetermined`, never as `none`."* An unresolvable path is handled the same as a live jev call failing, so every run outside the monorepo reports `undetermined` rather than a wrong `none`. The cost is availability, not a false negative: the check never actually determines anything here, but it never lies about it either.

Both are functional gaps, not just missing test coverage, and closing either means vendoring the dependency into this pack's own tree or running the pack from inside the fuller checkout — neither has happened yet. `lib/jev.sh` in particular is not vendored here. Four of the five cross-pack integration tests this pack can't run standalone exist to cover exactly these two gaps (`test-arch-significance-hold.sh`, `test-arch-m1-netnew.sh`, `test-arch-hold-skips-nonship.sh` for the first; `test-commitment-debt.sh` for the second) — they pass inside the monorepo and cannot pass standalone by construction, which is why a standalone `tests/` directory won't contain them.

## Workflow shape

```
PR
 │
 ▼
[Intake — 3 parallel reviewers]
   Qwen + Claude(Opus 5) + Codex(gpt-5.6-sol)
   Each produces: category + reasoning + fix plan (if applicable) + draft.
 │
 ▼
[Synthesis — Opus 5]
   Reads all 3 reviews + the diff. Produces the FINAL decision and the
   actual appreciative contributor message.
 │
 ▼
[Action — branches once]
 ├─ auto-merge          → publish (approve + maybe merge)
 ├─ fix-merge           → fix executor on a checkout → verifier → publish
 │                          OR escalate to deep-review on verifier block
 ├─ cherry-pick         → same as fix-merge (V1)
 ├─ request-changes     → publish (specific, appreciative)
 └─ close-superseded    → publish (comment + close)

Escalation is one-way: fix-merge → deep-review → at most one more
fix-executor attempt → request-changes. PR enters at most two action
phases. No loops.
```

## Model role

| Step | Model | Why |
|---|---|---|
| Intake (3 parallel) | Qwen + Claude(Opus 5) + Codex(gpt-5.6-sol) | Ensemble diversity. Qwen is free + slow but runs in parallel with the others, so total wall time ≈ Qwen's time. |
| Synthesis | Opus 5 | Single decisive judgment. Replaces the previous awk-stitching with model-level reasoning. |
| Fix executor (fix-merge/cherry-pick) | Opus 5 | This is the work that ships. Worth the credits. |
| Verification | Qwen + Codex (parallel) | Free + fast sanity check that the fix is clean. |
| Deep-review fallback | Opus 5 | Reserved for the rare cases where the first fix attempt blocked. |

## Per-repo policy

Defined in `scripts/repo-policy.py`. Each repo gets a small config struct.

| Repo | Labels | Auto-merge | Notes |
|---|---|---|---|
| `gastownhall/gascity` | `status/reviewing`, `status/merge-queued`, `status/needs-review-auto`, `status/ready-to-merge` | enabled | Merge perms fixed 2026-05-11 |
| `OakfernStudios/OFClient` | (none — repo doesn't use the scheme) | enabled | No-op for all label calls |
| (any unknown repo) | (none) | disabled | Conservative default |

Adding a new repo = an entry in `POLICIES` in `repo-policy.py`.

## Commands

### `review-pr` — produce artifacts only

```bash
gc maintainer-pr-review review-pr --pr 1483
gc maintainer-pr-review review-pr --pr 1483 --repo OakfernStudios/OFClient
gc maintainer-pr-review review-pr --pr https://github.com/OakfernStudios/OFClient/pull/1483
```

Runs the intake ensemble + synthesis pass. Writes artifacts. Does NOT push, merge, or post to GitHub. Prints the run directory on stdout.

### `run-pr` — end-to-end

```bash
gc maintainer-pr-review run-pr --pr 1483
gc maintainer-pr-review run-pr --pr 1483 --repo OakfernStudios/OFClient
gc maintainer-pr-review run-pr --pr 1483 --no-merge       # skip merge step even where allowed
gc maintainer-pr-review run-pr --pr 1483 --superseded-by 1486
```

Runs `review-pr`, then takes the action implied by the category. On fix-merge / cherry-pick, runs the fix executor and verifier before publishing. On verifier block, runs deep-review fallback (at most one re-attempt). Honors `--no-merge` to force the human-merge stopgap regardless of repo policy.

#### `--use-verdict` — act on the side a human picked

```bash
gc maintainer-pr-review clear-hold --repo gastownhall/gascity --pr 3919
gc maintainer-pr-review run-pr --repo gastownhall/gascity --pr 3919 --use-verdict claude
```

When the ensemble splits, mpr escalates and holds — and until `gm-vg294` there was no way to *execute* the human's choice. `run-pr` always ran a **fresh** review, which on a genuinely split PR re-ran the same three models over the same diff and re-derived the same straddle; `clear-hold` un-holds but merges only an `auto-merge` verdict, since anything else needs fixups applied first. So a chosen `fix-merge` had to be written out **by hand** onto the contributor branch (`gascity#3919`), losing the attribution and verification the fix executor provides.

`--use-verdict <qwen|claude|codex>` loads that reviewer's **already-recorded** category and fix plan out of the last run dir that has them and enters the normal fix-executor → verifier → publish path. No intake, no synthesis, no model call before dispatch — nothing is generated, because the chosen verdict was already on disk in full.

A pin overrides the ensemble's **judgment** (category, confidence, fix plan, findings, test coverage, correctness risks, contributor draft) and leaves its recorded **facts** alone (CodeQL, docs-render, CI state, critical-path detection, `depends_on`, human-review state, repo policy) — a human choosing between reviewers is not choosing between measurements. It **forks** the source run rather than writing to it, so the ensemble's own record of the split survives; the fork gets a `pinned-verdict.json` carrying what the ensemble had decided, and the published body says a maintainer picked rather than reporting a consensus that did not happen.

Four hard refusals: the autonomous queue may never pin (no override — that would let the ensemble bless itself); the recorded head must match the live head (`--pin-stale-ok` overrides, and is recorded); a reviewer that failed or did not parse is not a verdict; and a `fix-merge`/`cherry-pick` with an empty fix plan is not dispatchable. `--pin-run-dir` pins from one exact run. Full design: [`docs/pinned-verdict.md`](docs/pinned-verdict.md).

### `clear-hold` — operator/mayor: lift a merge-block on our own PR

```bash
gc maintainer-pr-review clear-hold --repo gastownhall/gascity --pr 3194
gc maintainer-pr-review clear-hold --repo gastownhall/gascity --pr https://github.com/gastownhall/gascity/pull/3194
```

A human-hold on one of **our own** PRs blocks the autonomous merge pipeline and deliberately persists across force-pushes (`gm-nua2l`). This command is the explicit clear: it removes the per-PR merge-block + standing hold-notice markers so the next autonomous run may merge the PR if it decides to. It does **not** merge anything itself, and it is a no-op (exit 0) on a PR with no active block. See [`docs/human-hold-merge-block.md`](docs/human-hold-merge-block.md).

### `publish-review` — publish from existing artifacts

```bash
gc maintainer-pr-review publish-review --run-dir <dir> --category auto-merge
gc maintainer-pr-review publish-review --run-dir <dir> --category fix-merge
gc maintainer-pr-review publish-review --run-dir <dir> --category request-changes
gc maintainer-pr-review publish-review --run-dir <dir> --category close-superseded --superseded-by <pr-or-commit>
gc maintainer-pr-review publish-review --run-dir <dir> --category auto-merge --no-merge
gc maintainer-pr-review publish-review --run-dir <dir> --category auto-merge --dry-run
```

Applies the decision to GitHub using the repo policy.

### `pre-pr-check` — MOVED to the `beads-contributor` pack

Outbound PR pre-flight (mechanical checks before `gh pr create`) and its companion
`outbound-pr-rubric.md` were **re-homed to `packs/beads-contributor/`** (`gm-gul6d2`).
This pack is about PRs coming **at** us (us-as-maintainer); outbound *contributor*
quality is the inverse concern and now lives with the rest of the beads-contributor
guardrails. Use:

```bash
gc beads-contributor pre-pr-check --title="$(git log -1 --pretty=%s)" --body-file=/tmp/pr-body.md
```

`gc maintainer-pr-review pre-pr-check` still works via a deprecation shim that
forwards to the new command — update callers and the shim will be dropped.
See [`packs/beads-contributor/README.md`](../beads-contributor/README.md).

### `stack-review` — synthesize a whole stack as one change

```bash
gc maintainer-pr-review stack-review --pr <any-member-pr> --repo <owner/repo>
gc maintainer-pr-review stack-review --pr <any-member-pr> --repo <owner/repo> --force
```

Given any PR in a stack, ensures every member has fresh intake, runs ONE synthesis call against the full stack diff, and caches the stack-wide + per-PR sub-verdicts for `stack-publish` to consume. A stacked PR otherwise mis-classifies in isolation (bottom looks like dead scaffolding; middle looks like a no-op). The stack synthesis also answers `## Critical Path Change` **per PR**, which `stack-review` patches onto each member's decision — without it a stacked PR touching a high-blast-radius path was un-mergeable by construction, since the arch gate read the structurally-missing field as "the ensemble never answered" and re-ran the review forever (`gm-z7bfq`). Companion docs: [`docs/stack-aware-synthesis.md`](docs/stack-aware-synthesis.md), [`docs/critical-path-judgement.md`](docs/critical-path-judgement.md).

### `stack-publish` — bottom-up merge walker

```bash
gc maintainer-pr-review stack-publish --pr <member-pr> --repo <owner/repo> --dry-run
GC_MPR_STACK_PUBLISH_ENABLED=1 gc maintainer-pr-review stack-publish --pr <member-pr> --repo <owner/repo>
```

Walks the stack bottom-to-top, dispatching each member to `publish-review` with its stack-derived sub-verdict — landing what it can. A held member holds its own subtree but not its siblings (linear and branching/tree stacks both supported). Live runs require `GC_MPR_STACK_PUBLISH_ENABLED=1`; `--dry-run` bypasses the gate and writes no GitHub state. Companion doc: [`docs/stack-publish.md`](docs/stack-publish.md) — invocation, the live gate, exit codes, and the result-file schema.

### `extract-supersede` — human-run multi-way disposition executor

```bash
refs=$(cat <<'BD_FREETEXT'
<refs>
BD_FREETEXT
)
title=$(cat <<'BD_FREETEXT'
<title>
BD_FREETEXT
)
gc maintainer-pr-review extract-supersede --source-repo <owner/repo> --source-pr <N> \
  --include "<paths>" --attribute <login> --superseded-by "$refs" --title "$title" --dry-run
```

The executor half of **detect-and-escalate**: when a PR's correct disposition can't be expressed as one verdict (carry the clean subset, close the rest as superseded), a human runs this to execute the split repeatably. It carries the **source-PR-head** version of each `--include`d file (the contributor's real work) onto a fresh branch of `--target-repo` (default: source) with a `--path-map` for cross-repo moves and a `Co-Authored-By` credit, opens the new PR, and closes the source as superseded. Every `git push` / `gh` mutation is behind `--dry-run`, which renders the full plan + a machine-readable `extract-supersede.json` and exits 0. Companion doc: [`docs/detect-and-escalate.md`](docs/detect-and-escalate.md).

### `cherry-pick-pr` — land a PR we cannot push to

```bash
gc maintainer-pr-review cherry-pick-pr --repo <owner/repo> --pr <N> --dry-run
GC_MPR_CHERRY_PICK_ENABLED=1 gc maintainer-pr-review cherry-pick-pr --repo <owner/repo> --pr <N>
```

GitHub does **not** grant maintainers write access to **organization-owned
forks** — while still reporting `maintainerCanModify: true` on exactly those
PRs. mpr detects this before the ensemble runs and skips the whole pass rather
than deriving a `fix-merge` verdict it would then refuse (`gm-9m53s` caught it at
the fix executor; `gm-6tmhd` moved the gate above the ensemble — see
[`docs/org-fork-intake-gate.md`](docs/org-fork-intake-gate.md)). That stops the
waste, but it still left those PRs unable to land by any automated route at all.

This command replays the contributor's work — fetched via the read-only
`refs/pull/N/head`, which *does* work on an org fork — as **one
contributor-authored commit** on a maintainer-owned branch in the upstream repo,
optionally adds a maintainer fix as a **separate commit under our own identity**,
opens our PR crediting them on line 1, and merges it **with a merge commit**.

**Never a squash.** Live probes established that a squash merge takes its author
from the *PR creator* — us, on this route — so squashing would re-attribute the
contributor's entire change to a maintainer who wrote none of it.
`scripts/repo-policy.py` returns `squash` for every repo, so the method is a
pinned constant here and is re-checked immediately before `gh pr merge`; an
unsafe method is a hard exit, never a downgrade. Their PR is closed — with an
explanation of why GitHub says "closed" rather than "merged" — **only after ours
has actually landed**.

Explicit human command; live runs require `GC_MPR_CHERRY_PICK_ENABLED=1`. Per
`gm-hc2gv`, **ask the contributor first**, and try the three cheaper routes
documented in the companion doc before this one. Companion doc:
[`docs/cherry-pick-route.md`](docs/cherry-pick-route.md).

### `issue-xref` — cross-reference open issues a PR fixes/relates to

```bash
gc maintainer-pr-review issue-xref --pr 3693                 # write (default)
gc maintainer-pr-review issue-xref --pr 3693 --shadow        # eval beads only, no PR write
gc maintainer-pr-review issue-xref --pr 3693 --dry-run       # preview; writes nothing
```

When a PR doesn't link the open issue(s) it fixes/relates to, adds a
maintainer-attributed, **reference-only** "Related to #N" block to the PR
description **for** the contributor — never closing, never closing keywords.
Deep-confirms every candidate before any write; only HIGH-confidence,
not-already-linked matches are written; records one eval bead per evaluated
candidate. The identical logic also runs automatically as a per-PR step inside
`run-pr` (independent of the merge decision). Scope: `GC_MPR_ISSUE_XREF_REPOS`
(default `gastownhall/gascity`). Companion doc: [`docs/issue-xref.md`](docs/issue-xref.md).

### Human review is a first-class fact (`gm-yobdr`)

Synthesis used to report three **model** verdicts and say nothing about whether a
human had reviewed the PR. A human verdict is the highest-signal input available
and should not be invisible next to three model ones — and an ensemble straddle
with a human verdict on record is not the same situation as one where nobody has
looked, so it must not reach the operator as though it were.

`scripts/human-review-lib.sh` computes one deterministic summary from the review
list `review-pr.sh` already captures (no extra API calls). It is persisted to
`<run-dir>/human-review.json`, injected into synthesis's **ground-truth** block,
reported back under `## Human Review`, and carried on the `Human:` line of the
ambiguity escalation to the operator. One computation, several readers — the
point being that the straddle escalation and `stale-cr-reconcile.sh` should not
each rediscover this and disagree.

Three things it deliberately gets right:

- **Our own reviews do not count.** mpr publishes through `gh` as the
  authenticated user, into the same array as everyone else's. Counting those
  would make every PR mpr has reviewed report "a human reviewed this" — a
  tautology exactly where the answer matters. Exclusions are always *reported*
  (`excluded[]`), never silent: "nobody looked" and "only we looked" are
  different facts.
- **Latest submission wins.** GitHub keeps a reviewer's `CHANGES_REQUESTED`
  standing until they supersede or dismiss it, so `has_changes_requested` means
  "someone is blocking *now*", not "someone once objected".
- **Unavailable is not "none".** An unreadable review list reports
  `available: false`, so nothing infers "no human reviewed" from missing data.

`[bot]` accounts are excluded; add non-`[bot]` review bots via
`MPR_HUMAN_REVIEW_EXCLUDE` (comma-separated logins).

### `dep-version-check` — released versions only

```bash
gc maintainer-pr-review dep-version-check --base=origin/main    # what this change ADDS
gc maintainer-pr-review dep-version-check --all                 # audit the whole go.mod
gc maintainer-pr-review dep-version-check --all --check-releases # + which have a tag available
```

Enforces the operator's standing rule (`gm-mkijn`, 2026-08-04): **never bump a
dependency to anything but a released version.** Several of our repos are public
Go modules, and a pseudo-version in `go.mod` pins an untagged upstream commit for
every downstream consumer. We accept main-tracking risk for ourselves; exporting
it is a different act.

Default scope is what the diff **adds** — hermetic (no network, no `go` binary),
so it is safe in a pre-push hook or a bare CI container. Exit `0` clear, `1`
blocked. Three deliberate non-findings: `// indirect` requirements (the module
graph writes those), pseudo-versions already in `go.mod` (backlog, not this
change's fault), and modules that have **never tagged a release**, for which the
rule is unsatisfiable rather than violated — `--check-releases` demotes those to
`[WARN]`.

Note the pattern is transcribed verbatim from `golang.org/x/mod`: Go has three
pseudo-version forms and the obvious `vX.Y.Z-<timestamp>-<hash>` regex misses the
one that triggered the rule. Companion doc:
[`docs/released-versions-only.md`](docs/released-versions-only.md).

## Artifact layout

```
.gc/maintainer-pr-review/<owner>-<repo>/pr-<number>/runs/<timestamp>/
├── metadata.json                  PR data
├── files.json, files.txt          Changed files
├── reviews.json, comments.json    Existing reviews/comments
├── diff.patch                     PR diff
├── repo-policy.json               Effective repo policy
├── label-status.json              Result of any label ops at review start
├── ensemble-status.json           Per-reviewer status (completed/failed)
├── runner-status.json             Current phase
├── intake-input.md                Shared input to the 3 intake reviewers
├── intake/
│   ├── qwen-review.md
│   ├── claude-review.md
│   └── codex-review.md            (plus stderr files)
├── synthesis-input.md             Input to the synthesis pass
├── synthesis-output.md            Raw Opus synthesis output
├── review-decision.json           Final machine-parseable decision
├── review-summary.md              Human-readable summary
├── contributor-draft.md           The appreciative message body
├── gh-review-body.md              The body actually posted to GitHub
├── fix-plan.md                    Extracted fix plan (if fix-merge/cherry-pick)
├── fix-executor-input.md          Input to the fix executor
├── fix-executor-output.md         Executor's report
├── fix-executor.json              Executor status (applied/no_changes/error/etc.)
├── fix-executor-commit.sha        SHA of the maintainer commit
├── verification/
│   ├── verifier-input.md
│   ├── qwen-verify.md
│   ├── codex-verify.md            (plus stderr)
│   └── verification-summary.json  Verdict: clean/concern/block
├── deep-review-input.md           (only if deep-review fallback ran)
├── deep-review-output.md
└── publish-result.json            Final publish outcome
```

### Per-PR coordination files (and the one thing never to do to them)

Beside `runs/`, at the `pr-<number>/` level:

```
.gc/maintainer-pr-review/<owner>-<repo>/pr-<number>/
├── run.lock                       Per-PR run lock — at most one LIVE run-pr
├── hold-notice.json               Standing human-hold notice (dedup anchor)
└── merge-block.json               Merge block on a held PR of our own
```

`run.lock` is an **`flock(2)` anchor, not a PID file**. The lock lives on the open file
descriptor, so the kernel drops it when the run exits — including on crash and on
`timeout`/OOM `SIGKILL`. A leftover `run.lock` is therefore completely normal and blocks
nothing; the file is *supposed* to persist.

**Never `rm` a `run.lock`.** It does not "clear a stuck lock." The next run creates a fresh
file and locks *that* inode, so a genuine holder no longer excludes it and two runs can
execute concurrently on the same PR — the exact race the lock exists to prevent
(`gascity#1149`, `gm-68f0gw`). To find out whether a lock is really held:

```bash
flock -n <pr-dir>/run.lock -c true && echo FREE || echo HELD
fuser -v <pr-dir>/run.lock     # which live processes actually hold it
```

The refusal message names the **verified** holder, never the pid recorded inside the file.
The two differ when a run is killed and a child inherits its descriptor; the message then
says `inherited descriptor` and names the live survivor, instead of blaming a pid that is
already dead (`gm-9b1ej`). Do not reach for `/proc/locks` here — because acquisition goes
through `flock(1)` on an inherited FD, it records the transient helper's pid, which is
always dead even for a perfectly healthy lock.

### Orphaned locks reclaim themselves (`gm-uapvs`)

Inheritance has a sharper edge than a confusing diagnostic. The descriptor is inherited by
*every* child — it has to be, or `flock -n $fd` could not work at all — so when `run-pr` is
`SIGKILL`ed mid-run, a surviving child keeps the PR locked and **nothing bounds how long**.
Every later run on that PR exits 75, forever. The lock is doing exactly what it was asked
to; there is simply nobody left to release it.

Whether that is even a bug takes a moment's thought: while a child is still executing, the
PR arguably *is* still being worked on. What settles it is that the acquirer is dead — no
decision file will be written, nothing will publish, the dispatcher has moved on — so the
work is unclaimable by construction. mpr reclaims it, but only after
`MPR_RUN_LOCK_ORPHAN_MAX_AGE_S` (default `5400`, twice the queue order's 45m timeout), to
step around the "acquirer just died, child is mid-write" window rather than killing on sight.

A reclaim happens on the denial path and **refuses** unless every one of these holds — a
refusal is the normal outcome, and the run then bows out with the usual exit 75:

| Refuses when | Because |
|---|---|
| the lock is not actually held | nothing to reclaim |
| no holder is visible in `/proc` | another uid, or it exited mid-probe — nothing we can kill, and the anchor must not be removed |
| the recorded acquirer is alive **and** holding | an ordinary healthy in-flight run |
| the lock records no acquirer | healthy and orphaned become indistinguishable |
| the lock is younger than the bound | inside the mid-write window |
| any holder is this process, an ancestor, or a live `run-pr` | see below |

The kill set comes from the `/proc/<pid>/fd` inode sweep and **never** from the pid recorded
in the file, so a reused pid cannot redirect a kill onto a bystander. Killing every holder
also covers the whole orphan *tree* without walking it: a grandchild that inherited the
descriptor is itself a holder.

The "never kill a live `run-pr`" rule is absolute rather than a heuristic, and it is what
makes the recursion sites matter. A recursive `run-pr` for a stack parent is a full,
legitimate run for a *different* PR, and it would otherwise hold this PR's lock for its
entire lifetime — so those spawns go through `mpr_run_without_lock_fds`, which closes the
inherited descriptors. With that in place, a `run-pr` holding some *other* PR's lock can
only ever be legitimate work, so the reaper declines and says so.

The global concurrency slots leak the same way, with a worse ending: a leaked slot lowers
`MPR_MAX_CONCURRENT` permanently, and enough of them stop mpr citywide. The same reaper
sweeps them when the cap is hit.

Overrides: `GC_MPR_NO_RUN_LOCK=1` disables the per-PR lock; `MPR_MAX_CONCURRENT` (default
`2`) bounds total concurrent runs citywide, disabled with `GC_MPR_NO_GLOBAL_CAP=1`;
`GC_MPR_NO_LOCK_REAP=1` disables orphan reclamation for both.

## Order-driven queue

The pack ships an exec order `maintainer-pr-review-queue` that polls GitHub for open non-draft PRs on maintained repos and dispatches `run-pr` for each one whose head SHA hasn't been seen.

The previous `status/needs-review-auto` label gate was retired 2026-05-15: in practice it was applied manually by one contributor to his own PRs only, so it didn't function as a maintained queue signal.

**Author scope (gm-y06y6i0, 2026-05-19):** the historical author allowlist (`MAINTAINER_PR_REVIEW_AUTHORS`) is retired. mpr now reviews every non-bot, non-draft PR on a maintained repo by default. Specific authors can be excluded via `MAINTAINER_PR_REVIEW_DENY` (comma-separated GitHub logins). Default deny: `Octocat`.

State lives at:
```
.gc/state/maintainer-pr-review/order-queue-state.json
```

Defaults:
```
MAINTAINER_PR_REVIEW_REPOS=gastownhall/gascity
MAINTAINER_PR_REVIEW_DENY=Octocat
```

Both are comma-separated and overridable via env var:
```bash
MAINTAINER_PR_REVIEW_REPOS=owner/repo,owner/repo
MAINTAINER_PR_REVIEW_DENY=login1,login2     # REPLACES the default; include "Octocat" to keep it denied
```

Bots (`author.is_bot == true` in the gh JSON) are always excluded regardless of the denylist. Denied authors and bots are silently skipped — no review attempted, no error.

Manual test:
```bash
gc order run maintainer-pr-review-queue
```

### Out-of-band reviews are adopted, not re-bought (`gm-ct9y7f`)

`order-queue-state.json` has exactly one writer — `process_one`, the **dispatcher wrapper**. The programs that actually review (`run-pr.sh`, `review-pr.sh`, `stack-review.sh`) write a full run dir and never touch queue state. So a manual `run-pr`, the `mpr` skill, a `stack-review` member intake, or the winner of a run-lock race whose loser was the order tick, all leave **no entry** — and `first_due_pr` compares `seen.get("head_sha")` (`None`) against a real SHA, so an absent entry is indistinguishable from a new PR and the PR is due forever. Measured 2026-08-22: **342 PRs with run dirs and no queue entry**, 199 of them carrying a complete verdict on disk; against the live queue a first pass **adopts 32 and drops the due count 161 -> 129** (17 `fix-merge`, 14 `auto-merge`, 1 `request-changes`) — finished 3-model ensembles the queue was re-buying every 30 minutes. A second pass adopts 0. The whole reconcile costs **47 ms**.

A real tick now reconciles from the artifacts **as a full pass** before the selection loop, writing the entry `process_one` would have written plus `"adopted": true` so an audit can tell inferred entries from supervised ones. The full pass is load-bearing: adopting *inside* the selection loop reconciles nothing, because that loop returns at the first due PR — measured live, an in-loop build adopted **zero** of the 32, blocked behind #5003, and would have gone on adopting zero every tick forever. Single-writer stays: `save_state` is a non-atomic whole-file write, so a second writer would need locking in four programs.

Adoption **suppresses** future review, so every condition is a refusal by default — the gate is `runner-status.json` `phase == "completed"`, **not** the decision's own `status`, because the CodeQL veto and the human-review hold both mutate `category` *after* synthesis writes it and `write_runner_status "completed"` is the last status written, after both. Adopting an interrupted run would record a pre-veto category **and** mark the PR not-due. It also scans back past a same-head failed retry (the `gm-iv92na` quota class — #5384/#5387/#5398 have a complete review one stamp behind a `runs/latest` that points at a quota death), but never across a head boundary. `--check` stays side-effect-free: `adopt` defaults to off and only a real tick turns it on. Full design, the measured tables, and the negative controls: [`docs/out-of-band-adoption.md`](docs/out-of-band-adoption.md).

## Reviewer availability policy

- All three reviewers are run by default.
- Any single reviewer may fail; we proceed degraded and note coverage in the published body.
- If all three fail, the run errors out.
- Qwen latency is acceptable. Default budget: 20 minutes.

## Vibe-maintainer principles, codified

These are embedded in every model prompt in this pack:

1. Default question: "what's the path to ship this?"
2. Request-changes is the **last resort** — only when contributor input is genuinely needed.
3. For everything else, prefer fix-merge with attribution.
4. Preserve contributor intent. Preserve their credit.
5. Velocity + inclusion is how we keep contributors.

The synthesis pass enforces this voice for the contributor message. The fix executor enforces it for the actual code-change scope (no unrelated cleanup, preserve intent, narrow patch).

### CI-gated merge action

When synthesis picks `auto-merge` (or a `fix-merge`/`cherry-pick` run lands a clean/concern verifier), the orchestrator routes through `attempt_merge_with_ci_gate` instead of calling `publish-review` blind. This enforces the "we'll merge when it's green" promise that synthesis's contributor draft makes (bead `gm-t2v1ab`, fixture: gastownhall/gascity PR #2053).

The gate's decisions:

| Current CI rollup | Synthesis-time CI snapshot | Action |
|---|---|---|
| passing / none | — | Publish (merge per repo policy) |
| pending | — | Wait up to `CI_WAIT_TIMEOUT` (default 600s), re-classify, then route |
| failing | `failing` (synthesis pre-classified) | Rerun failed workflow runs once, wait up to `CI_RERUN_TIMEOUT` (default 900s), merge if green, escalate if still red |
| failing | passing/pending/none (regression since synthesis) | Escalate to human-hold — no `gh pr merge`, no `gh pr review` |
| unknown (canonically a lone `CANCELLED`) | — | Publish and hand off to GitHub **native** auto-merge — evidence is missing, and native auto-merge lands only on green (`gm-24k8`, `gm-zon4pj`) |

Bypasses:
- `--no-merge` → publish without merging (existing stopgap label path)
- per-repo `auto_merge_enabled=false` → publish without merging
- category becomes `request-changes` or `close-superseded` after deep-review → publish as that category

The merge call itself lives in `publish-review.sh` and honors the per-repo `merge_method` (squash/merge/rebase). The gate decides *whether* to call `publish`, never *how* to merge.

A CI-failure escalation (the "escalate" rows above) is routed per the [Human-hold escalation](#human-hold-escalation) rules: an our-own work-branch PR goes to its rig's `builder`; a contributor PR goes to the mayor.

#### Reading the rollup — one rule, and it may decline to answer (`gm-zon4pj`)

Both CI reads — the synthesis-time one that fills `pr_state.ci_status` and the gate-time `classify_ci_state` — go through a single function, `mpr_classify_rollup` in [`scripts/ci-state-lib.sh`](scripts/ci-state-lib.sh). That sharing is load-bearing, not tidiness: the gate treats **any delta between those two reads as a regression**, so while the rule was copy-pasted into both files, drift between the copies *was* a false-regression generator.

Two properties, both deliberate:

- **`pending` outranks `failing`.** If any check is still queued or running, the answer is `pending` even when another has already gone red — the caller waits and re-asks, so the verdict lands on a finished run rather than a snapshot. Costs up to `CI_WAIT_TIMEOUT` of extra latency on a genuine failure that shares a run with a pending check; that is the price of not freezing partial reads into verdicts.
- **`CANCELLED` is neither failure nor pass.** A cancelled job is usually a concurrency-group cancellation (a newer push superseded the run), so it says nothing about the code — but its evidence is *missing*, which is not green either. It classifies as `unknown` and takes the safe lane above. `TIMED_OUT` stays a failure: a hung test is real signal.

This shipped after mpr held `gastownhall/gascity#5003` — an **external** contributor's macOS test fix — as a "regression" against a run that was still `in_progress` and had recorded **zero** failures, on the strength of one cancelled job. The hold went out 24 seconds after that job's `completedAt`.

Every CI hold reason now also carries a census — `[CI: 54 SUCCESS / 1 FAILURE / 1 CANCELLED / 28 SKIPPED / 0 pending; failing: CI / required]` — because the `#5003` hold said "CI is failing now" and named nothing, so establishing that there were no failures at all took a human reading the API by hand.

Full design, the measured timeline, the reverse-direction trap (`rerun_failed_checks` still *does* rerun cancelled runs, on purpose), and why no test caught this: [`docs/ci-state-classification.md`](docs/ci-state-classification.md).

### Test evidence — a second, orthogonal axis over the same rollup

The classifier above answers **is anything red?**, and counts a `SKIPPED` check as
a success. That is correct for its question and useless as an answer to **was this
code evaluated?** — so `mpr_test_evidence` answers the second one separately, and
`review-decision.json` carries it as `pr_state.test_evidence`.

It exists because `gastownhall/gascity#4967` — a 44-file, +5303-line change to
session reconciliation — reached all three reviewers reading
`ci status (rollup): passing` over 16 checks of which **not one** built, linted or
tested the code (`ci.yml` never ran; it is a fork PR). The seven "successes" were
label and docs bots. The ensemble split three ways and none of the three keyed on
it. The prompt already said "count the check-runs" — as bullet 3 of 4, asking the
model to tally a 16-element array while a deterministic line above it said
`passing`. Instruction lost to ground truth, which is why the fix is a second
deterministic fact rather than louder prose.

Eight states, none of which a skip can forge into a green: `passed`, `failing`,
`pending`, `not-run-opt-in`, `not-run-not-applicable`, `not-run-absent`, `none`,
`undeclared`. A non-`passed` state does **not** block the PR and is not a veto —
it removes "the tests pass" from the table and the synthesis must show where that
left it. `undeclared` is deliberately not `passed` and not silence.

**Which checks count is declared per repo** (`scripts/repo-policy.py`,
`test_evidence`), never inferred from names: gascity's real suites are named
`Integration / packages-core-1-of-4`, `cmd/gc process / shard 7 of 12`,
`Worker core phase 2 summary`, and a `/test|spec|suite|e2e/` heuristic finds 4 of
the 62 genuine evidence checks on a real PR — a false alarm on essentially every
PR, and a signal that cries wolf gets ignored within a day. Aggregates (`Check`,
`CI / required`) are excluded because they can go green over an all-skipped graph.

Full design, the declaration's derivation, the precedence that was written
backwards first, and the known stack-synthesis gap:
[`docs/test-evidence.md`](docs/test-evidence.md).

### Post-merge silencer

`publish-review.sh` checks `gh pr view --json state` immediately before any GitHub mutation. If the PR is `MERGED` or `CLOSED`, the publish is skipped — `publish-result.json` records `status=skipped_pr_merged` (or `_closed`) so the audit trail is preserved and the order queue treats the head SHA as terminal. Closes the second-approval-after-merge gap in the PR #2053 timeline.

### Rebase-before-hold (phantom merge-ref clear)

When an approved, non-`CONFLICTING` PR's immediate `gh pr merge` is blocked, `publish-review.sh` tries **one** server-side `gh pr update-branch --rebase` before falling back to native auto-merge or a human hold (bead `gm-7yo02r`). A stale CodeQL alert pinned to an out-of-date `refs/pull/N/merge`, an "out of date with base" state, or an ambiguous mergeable computation is usually a *phantom* block: regenerating the merge ref forces GitHub to re-evaluate merge-time checks against current `main`, and the retry merge then succeeds. It is cheap, authorship-preserving (GitHub rebases server-side), and gated by `auto_merge_enabled` so it only fires where we already hold merge authority. A genuine conflict makes `update-branch` fail, so the run falls through to the unchanged hold path — the rebase never papers over a real conflict (that is the dedicated `blocked_on_rebase` path).

The outcome is recorded in `publish-result.json`:

- `rebase_clear_attempted` (bool) — whether the rebase was tried
- `rebase_clear_result` — one of `not_attempted` · `merged_after_rebase` · `auto_merge_queued_after_rebase` · `merge_failed_after_rebase` · `rebase_no_op` (update-branch could not apply)

The post-rebase poll budget is `MPR_REBASE_CLEAR_POLL_SECS` (default 30s); it waits only for GitHub's quick mergeable recompute, not for slow merge-time checks — if those are still pending, native auto-merge lands the PR on the fresh ref once they pass.

### Conflict-rebase routing (park, don't dispatch)

When a PR's base has moved and `attempt_rebase_against_base` hits a *real* (non-trivial) conflict it won't auto-resolve, it files a bead recording "PR #N needs a manual rebase." These are typically contributor forks with semantic conflicts that need a human. The bead is **parked** under the non-routed label `mpr-needs-rebase` (query with `bd list --label mpr-needs-rebase`); it is deliberately *not* labeled `needs-investigation` and *not* slung to an agent, because investigator agents can't action a contributor-fork rebase — doing so piled ~50–90 un-actionable beads into investigator queues (bead `gm-prezv` / `gm-wisp-hkukbq`). Set `GC_MPR_REBASE_ROUTE_TO=<rig>/<agent>` to opt back into an explicit sling.

### Throwaway clone work-root

The stack rebase, conflict rebase, and fix-merge executor each `git clone` the repo into a throwaway `gc-maintainer-{rebase,rebase-conflict,fix}.<pr>.XXXXXX` directory. These default to a **non-tmpfs** partition (`/var/tmp`) rather than `/tmp`: on a city where `/tmp` is tmpfs, memory pressure can reap a clone mid-build and abort an otherwise-good fix-merge (bead `gm-jfqqz` / `gm-wisp-y2laps`, fixture: gastownhall/gascity#1824). Each clone is removed by its creator on completion; a run *killed* mid-build (a SIGKILL can't be trapped) can still leak its dir, so a once-per-process sweep reaps stale `gc-maintainer-*` dirs at startup.

| Knob | Values (default) | Effect |
|---|---|---|
| `MPR_WORK_ROOT` | path (`/var/tmp`) | Root for throwaway clones. The same knob `extract-supersede` uses. |
| `GC_MPR_WORK_TTL_MIN` | minutes (`720`) | Age past which the startup sweep reaps a leftover `gc-maintainer-*` clone dir. |

### Human-hold escalation

The orchestrator does **not** silently override synthesis's `fix-merge` → `request-changes`. When the escalation budget (fix-executor → verifier → deep-review → second fix-executor → verifier) is exhausted and the run still can't ship cleanly, the run holds in a `human-hold` state instead of publishing request-changes back to the contributor.

A human-hold run:

- Records `human_hold: true`, `human_hold_reason: <state>`, and `synthesis_category: <preserved>` in `review-decision.json`
- Writes `human-hold.json` and `publish-result.json` (with `status: human_hold`) to the run directory
- Notifies the human escalation target and files a tracking bead — by **default the mayor** (mail + a `needs-human-review`/`mpr-human-hold` bead); see the CI-failure routing note below for the our-own-PR exception
- Does NOT post anything to GitHub
- For one of **our own** PRs, **blocks merge** — not just notifies (see below)
- Notifies **once** per hold-state, not every cycle (see below)

The operator (or any maintainer) resolves a human-hold by reading the artifacts, deciding the right call, and running `publish-review` manually with the chosen category. The reasoning lives in bead `gm-jqhba5` and the principles comment in `commands/run-pr.sh` above `escalate_to_human_hold`.

**A hold BLOCKS merge of our own PRs (not just notify).** Previously a human-hold was advisory: a GitHub-**native** auto-merge enabled by an earlier run (`publish-review.sh` falls back to `gh pr merge --auto` when an immediate merge is blocked) still landed the PR on green *out-of-band*, and a later autonomous run had no memory of the hold — so `#3151`/`#3194` auto-merged despite being held (one landed a ~700-line undocumented feature under a CI-fix title; `gm-nua2l`). Now, when a hold fires on one of **our own** PRs, `escalate_to_human_hold` persists a per-PR **merge-block marker** (`<artifact_root>/<owner>-<repo>/pr-<N>/merge-block.json`, beside `hold-notice.json`); the autonomous merge chokepoints — `attempt_merge_with_ci_gate` (auto-merge + post-fix fix-merge) and `merge_after_fix_with_docs_revalidation` (also the `gm-xhc25` no-op auto-close) — refuse to act while the marker exists, so the hold **wins over** `synthesis=fix-merge` and a docs-render fix-merge directive alike. **Marker scope: our pipeline only** — it is written exclusively for our-own PRs (author login in `GC_MPR_OWN_AUTHORS`; `gm-8pbn9s`: allowlist-only, no same-repo fallback), so a contributor's PR is *never* blocked by it (operator: "from us; other reviewers can do what they want"). The block deliberately **persists across force-pushes** — only an explicit operator/mayor clear re-enables the autonomous merge: `gc maintainer-pr-review clear-hold --repo <owner/repo> --pr <n>` (an operator running `publish-review` directly already bypasses the orchestrator gate). Separately, on **every** hold/request-changes/close-superseded transition — contributor PRs included — mpr also runs `gh pr merge --disable-auto` and removes `status/merge-queued` to cancel any pending native auto-merge; unlike the marker, this is unconditional and not gated by the kill-switch below (`gm-y4gs6z`: a contributor PR's already-armed auto-merge otherwise still lands it on green through a hold or a request-changes review, since the main branch's approval rule can be `0`). Kill-switch `GC_MPR_HOLD_BLOCKS_MERGE=0` restores the old notify-only behavior for the marker + chokepoint block. Full design: [`docs/human-hold-merge-block.md`](docs/human-hold-merge-block.md).

**Single standing notice (no per-cycle re-spam).** The order-queue re-checks a parked PR every cooldown; without a guard, each re-check re-mailed the mayor + re-filed the bead for an *unchanged* hold. mpr now flags a hold **once** and stays quiet until the hold-**state** changes (a different hold signature, or the head moved) or it's resolved — the human-hold analog of the re-review delta (`gm-h1g5y` FIX #1). The standing notice is anchored in an on-disk per-PR marker (`<artifact_root>/<owner>-<repo>/pr-<N>/hold-notice.json`, beside `run.lock`) — **not** a GitHub comment, since a held PR posts nothing to GitHub. The match key is `(signature, head_sha)`, where the signature is the escalation reason **code** for the mayor-escalation triggers (the model-generated reason text isn't byte-stable) and the reason **text** for the deterministic mechanical vetoes. The queue-terminal artifacts are still written every run (the dedup gates only the notification); fail-open on an unreadable marker / unknown head; disable with `GC_MPR_HOLD_NOTICE_DEDUP=0`. Full design: [`docs/human-hold-dedup.md`](docs/human-hold-dedup.md).

**Red CI on our own PR routes to the builder, not the mayor.** A human-hold triggered specifically by failing/regressed CI (the `attempt_merge_with_ci_gate` holds) is "make the build green," not a maintainer judgement call. For one of *our own* work-branch PRs — author login in `GC_MPR_OWN_AUTHORS` (`gm-8pbn9s`: allowlist-only; same-repo-ness alone is never sufficient, since an upstream maintainer can push a same-repo branch too) on a repo that maps to a rig — the hold is filed as an `mpr-ci-fix` bead and slung to that rig's `builder` instead of mailing the mayor (bead `gm-qkman` / `gm-wisp-pn2ok3`). Contributor PRs, genuine classification ambiguity, and repos with no rig mapping still escalate to the mayor, unchanged. If `bd` is unavailable the builder route falls back to a mayor mail, so a hold is never silent.

| Knob | Values (default) | Effect |
|---|---|---|
| `GC_MPR_CI_HOLD_ROUTE_BUILDER` | `1`/`0` (`1`) | Master switch. `0` sends *all* CI-failure holds to the mayor (pre-change behavior). |
| `GC_MPR_REPO_RIG_MAP` | csv `owner/repo=rig,…` (empty) | Extends/overrides the built-in repo→rig map (`gastownhall/beads=beads`, `gastownhall/gascity=gascity`, `OakfernStudios/OFClient=OFClient`). |
| `GC_MPR_OWN_AUTHORS` | csv (empty) | Author logins that are "ours" (`gm-8pbn9s`: the *sole* determinant — same-repo-ness is never checked, on a fork or off). Empty means no PR is ever "ours." |
| `GC_MPR_HOLD_NOTICE_DEDUP` | `1`/`0` (`1`) | Single standing hold-notice. `0` re-notifies on *every* cycle (pre-change behavior). See [`docs/human-hold-dedup.md`](docs/human-hold-dedup.md). |
| `GC_MPR_HOLD_BLOCKS_MERGE` | `1`/`0` (`1`) | A human-hold on one of *our own* PRs blocks the autonomous merge (`gm-nua2l`). `0` = old notify-only behavior for that block. Does **not** gate the native-auto-merge cancel, which is unconditional across our own and contributor PRs alike (`gm-y4gs6z`). Clear a block with `gc maintainer-pr-review clear-hold`. See [`docs/human-hold-merge-block.md`](docs/human-hold-merge-block.md). |

The one orchestrator-side override that *is* allowed is `auto-merge` → `fix-merge` when GitHub reports `mergeable=CONFLICTING`. That path records `orchestrator_overrode_synthesis: true` for audit.

### Ambiguous-intent escalation

Some PRs aren't a clean fit for *any* of the five classes — the right call is a genuine judgement the operator should weigh in on. Rather than force such a PR into a verdict and act on it, the orchestrator **holds the run and escalates to mayor** for a quick operator discussion *before* any action. This is a new *trigger* on the existing human-hold *mechanism* (same artifacts, audit flags, and tracking bead), distinguished by the reason code `ambiguous-needs-discussion`.

Escalate if **any** of three signals fire (broad by design — operator 2026-05-23, "broad is good; we can always adjust"):

1. **Scope / intent mismatch** — synthesis self-flags `## Ambiguous: yes` (the diff bundles unrelated concerns or sprawls beyond its stated purpose).
2. **Ensemble consensus straddle** — the three intake reviewers split across the ship/hold boundary (e.g. one `fix-merge`, one `request-changes`). A within-family split (`auto-merge` vs `fix-merge`) is normal and does *not* escalate.
3. **Low synthesis confidence** — `## Confidence: low`, **corroborated** by signal 1 or 2 (so `low` alone stays quiet unless you opt into the broad form).

`review-pr` computes the signals into `.ambiguity` in `review-decision.json`; `run-pr` reads `.ambiguity.escalate` (after the CodeQL-veto gate, before publish dispatch) and, if set, holds the run, writes an `ambiguity-signals.json` dossier, and sends mayor a **rich** mail with the ensemble split and proposed options (merge-as-is / split into separate PRs / request-changes) for a fast mayor↔operator decision. The hold is never throttled — an ambiguous PR always holds (never auto-acts).

Tuning knobs (all optional; defaults follow the "broad is good" stance, so tuning needs no code change):

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_AMBIGUITY_ENABLE` | `1` / `0` (default `1`) | Master switch. `0` disables the whole gate. |
| `GC_MPR_AMBIGUITY_CONSENSUS` | `family` / `any-distinct` / `all-distinct` (default `family`) | Reviewer-split rule. `family` (rarest) escalates only on a ship/hold straddle. |
| `GC_MPR_AMBIGUITY_CONFIDENCE` | `corroborated` / `alone` / `off` (default `corroborated`) | How `## Confidence: low` counts. `corroborated` requires signal 1 or 2; `alone` lets low escalate by itself; `off` ignores it. |
| `GC_MPR_AMBIGUITY_MAX_PER_DAY` | integer (default `0` = unlimited) | Caps the **rich** follow-up mail per repo per UTC day so a freshly-tuned threshold can't spam mayor. The hold + terse mail are never capped. |

Full design and rationale: [`docs/ambiguity-escalation.md`](docs/ambiguity-escalation.md). Stacks honor signal 1 (the stack synthesis's scope/intent self-flag) via the same `.ambiguity` object; the per-PR reviewer straddle (signal 2) is single-PR only for now.

### Out-of-diff escalation (defer-human)

A sibling trigger on the **same** escalation seam. Some PRs have a correct disposition that depends on facts *outside the diff* — most sharply, **an unresolved non-bot review** (a human left `CHANGES_REQUESTED`). Naive automation can "win the race" against a live human and act wrongly. So `review-pr` checks the already-fetched reviews **before the model ensemble** (zero model spend): if any non-bot, non-author reviewer's *latest* review is `CHANGES_REQUESTED`, it emits a terminal `defer-human` decision (`.out_of_diff`) and short-circuits. `run-pr` holds the run *before* any rebase (so a yielded branch is never touched) and sends mayor a rich mail naming the reviewer(s) and a ready-to-edit `extract-supersede --dry-run` invocation. Yielding to a human is never harmful, only slower — so the gate can only *add* a hold, never cause an action.

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_DEFER_HUMAN_ENABLE` | `1` / `0` (default `1`) | Master switch for the out-of-diff yield gate. |
| `GC_MPR_DEFER_HUMAN_BOTS` | csv (default empty) | Extra reviewer logins to treat as bots, on top of the automatic `*[bot]` suffix match (case-insensitive). |
| `GC_MPR_ESCALATION_MAX_PER_DAY` | integer (default `0` = unlimited) | Generalized cap on the **rich** follow-up mail, per reason-code per repo per UTC day, shared by both the ambiguity and defer-human triggers. Falls back to `GC_MPR_AMBIGUITY_MAX_PER_DAY`. The hold + terse mail are never capped. |

This ships **signal (d)** only — the hard gate. Soft out-of-diff signals (base far behind, since-merged file overlap, relocated trees, age+CONFLICTING) are documented follow-ups. The executor a human runs after yielding is [`extract-supersede`](#extract-supersede--human-run-multi-way-disposition-executor). Full design: [`docs/detect-and-escalate.md`](docs/detect-and-escalate.md). The shared seam (reason-code registry + dossier envelope + mayor composer) lives in `scripts/escalation-lib.sh`.

### Diff size ceiling (pre-ensemble, `gm-l0q35u`)

The pre-existing `skip-too-large` guard (`gm-ck1a6n`) sets `too_large` **only from GitHub's error response** (HTTP 406 / `exceeded the maximum number of lines`). A diff that *succeeds* was never size-checked, so an oversized-but-fetchable diff was assembled into `intake-input.md` and handed to all three reviewers, which failed on it every run, forever. Measured on `gastownhall/gascity#5255`: a 4,099,169-byte / 59,021-line diff became a 4.36 MB prompt; **190 runs, 184 of them completing zero of three reviewers**, 63 in the last 24 h — `qwen` `400 Bad Request`, `claude` session-limit, `codex` 4.3 MB of stderr, deterministically, every time. So `review-pr.sh` now measures the diff it actually received, **after** the local-git fallback (which resets status to `ok`, and would silently undo a check placed before it), and on breach sets `too_large` so the run flows into the existing terminal `skip-too-large` decision — no new outcome type, no new publish path.

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_MAX_DIFF_LINES` | int (`20000`) | Skip when `diff.patch` exceeds this many lines. `0` disables this dimension. |
| `GC_MPR_MAX_DIFF_BYTES` | int (`1000000`) | Skip when `diff.patch` exceeds this many bytes — catches minified/generated blobs that are few lines and still unreviewable. `0` disables this dimension. |

**The defaults are measured, not guessed.** Across all 4,094 run dirs on this host, counting a run *usable* at `>=2 of 3` reviewers completing: `>20k` lines is **0% usable (n=253)** while 15–20k is still 80%; `>1M` bytes is **0% usable (n=547)** while 500–750k is 88%. The largest run that ever reached 2 of 3 was 17,434 lines / 792,699 bytes. The byte ceiling is deliberately **1 MB, not 2 MB** — the 1M–2M band alone is 314 runs at a 0% usable rate, and `tests/test-large-diff.sh` pins the corrected default behaviourally so raising it back goes red. Cost of the ceiling, stated plainly: of 264 over-ceiling runs, 19 did produce a decision (9 distinct PRs), every one from a lone surviving reviewer — below this pack's own consensus bar. Set both knobs to `0` to force a review anyway. Full design, the per-bucket tables, and the placement guard: [`docs/diff-size-ceiling.md`](docs/diff-size-ceiling.md).

### CodeQL / code-scanning veto — scoped to the PR's own diff

`review-pr.sh` ground-truths open code-scanning alerts before synthesis (`scripts/codeql-precheck.sh`) and, if synthesis still picked a merge class, records `codeql.veto_applied`; `run-pr.sh` routes that record to `escalate_to_human_hold`, never a silent request-changes flip (`gm-jqhba5`, `gm-5r46go`).

**The trigger is the in-scope count, not the raw one (`ga-nlpq9q`).** `code-scanning/alerts` is a **repo-wide** feed, so keying the veto on "any open alert" held every PR forever: measured live 2026-08-19, 6 of the 8 open gascity PRs carried the same 4 govulncheck advisories against `go.mod` on their merge ref and **not one of them changed `go.mod`** (the repo-wide figure on `main` was 66 — Trivy 46, Scorecard 15, govulncheck 4, CodeQL 1). What made it survive is that each individual hold looked correct — it cited a real, open, unfixed alert; the defect is only visible in aggregate, and nothing reports an aggregate. An alert counts iff its `location.path` exactly matches one of the PR's changed files **and** (on the default `net-new` rung, `gm-k79i1u`) it is absent from the base ref, so a pre-existing advisory in a file the PR happens to touch no longer holds it. The path half is tool-agnostic by construction: CodeQL source findings and a PR's own `go.mod` bump still hold, while container-image CVEs and repo-posture checks structurally cannot. If the changed-file set can't be established the scope is **unknown**, every alert is treated as in scope, and the veto reason says so — an unknown scope is never read as "nothing in scope."

| Knob | Values (default) | Effect |
|---|---|---|
| `GC_MPR_CODEQL_VETO_SCOPE` | `net-new`/`changed-files`/`repo-wide` (`net-new`) | Three rungs, narrowest first. `net-new` (**the default**, `gm-k79i1u`): veto only on in-diff alerts **absent from the base ref** — ones this PR actually introduced. `changed-files` (`ga-nlpq9q`): any open alert whose path is in the PR's diff, introduced or not. `repo-wide` is the full rollback: **any** open alert on the ref vetoes, as before `ga-nlpq9q`. An unrecognized value logs and takes `net-new`. All three counts are recorded whichever rung is set. See [`docs/codeql-veto-scope.md`](docs/codeql-veto-scope.md). |

**A hold has to be drainable, not just correct (`gm-ackexu`).** A vetoed run records `processed` — terminal — so `first_due_pr` skipped it forever on an unchanged head, and the only re-entry tier needed an arch-hold marker a CodeQL-held PR never has. Measured 2026-08-19: **17 open PRs held with nothing able to re-queue them**, oldest since 2026-06-07 — the same shape as `gm-3ktt7`, where a marker-level fix reached none of the ~24 PRs it was written for. The re-derive tier is now the **mechanical-hold** tier: a CodeQL hold is due again when its recorded alerts leave the repo's open set, *or* when the veto rule's own content hash changes. Both are needed — measured over the backlog, 9 of the 17 were reachable only by the first and 8 only by the second. Held PRs drain automatically (the condition is backfilled from the run's `review-decision.json`), one per `MPR_QUEUE_REDERIVE_MIN_INTERVAL_SECONDS`, still strictly lowest-priority so a drain can never displace ordinary work.

Full design, the artifact contract, the fail-safes, the drain, and the `--include`/`--paginate` parsing hazard: [`docs/codeql-veto-scope.md`](docs/codeql-veto-scope.md).

### Docs-render gate (Mintlify)

mpr reviews the markdown diff, never how it RENDERS on Mintlify — so render-only breakage (a broken internal link, bad frontmatter, a malformed `docs.json` nav entry) is invisible to the ensemble. gastownhall/gascity#1260 ("Fixing link in quickstart") looked like a valid link fix on GitHub but would have broken a live link; @devondocs caught it by hand and asked for a guardrail (bead `gm-mk95b`).

When a PR touches a Mintlify docs project, `review-pr.sh` runs `scripts/docs-render-precheck.sh` against the PR-head checkout (`mint broken-links` + `mint validate` via `npx mint`), injects the result into synthesis as a ground-truth fact, and — if the render fails and synthesis still picked a merge category — records `docs_render.veto_applied`. `run-pr.sh` routes a recorded veto to `escalate_to_human_hold` (preserving synthesis's category, never a silent request-changes flip — the same `gm-jqhba5` principle as the CodeQL veto).

**fix-merge self-repair (`gm-eo3rj`) — live by default (`gm-xhc25`, operator-blessed 2026-06-07).** The default veto scope is `auto-merge-only`; `merge-classes` (pre-holds every broken-render merge class for a human) is the conservative rollback. Under the default a broken-render `fix-merge`/`cherry-pick` is **not** pre-held — it flows to the fix executor, and `run-pr.sh` then re-runs the **same** precheck against the **post-fix** checkout (`revalidate_docs_render_after_fix`). If the fix actually repaired the render it merges; if it's still broken (or the fix introduced new breakage) it holds for a human; and if the fix **emptied** the PR (the render-breaking edit was the contributor's only change), the **no-op guardrail** (`gm-xhc25`, `GC_MPR_DOCS_RENDER_NOOP_GUARD`) closes the PR with a kind, appreciative note rather than merging an empty diff or silently holding a no-op. This keeps the invariants "a fix-merge never merges net-new broken docs" *and* "never merges/holds an empty no-op" while letting vibe-maintainer absorb a link fix instead of bouncing it. `auto-merge` (no fix step) stays pre-held under either scope.

**Baseline-aware.** gascity's live docs already carry pre-existing broken links, so a naive "fail on any broken link" gate would hold every docs PR. The precheck materializes the **base** docs tree (`git archive` of the base ref's docs subtree, local) and blocks only on **net-new** breakage the PR introduces; pre-existing baseline breakage is recorded but never vetoes. The base comparison runs only when the head actually fails, so clean PRs stay one fast pass. The only hard runtime dependency is **Node** (npx fetches `mint`).

**Reflects the published build.** `mint broken-links` over-reports bare-relative in-tree **asset** refs (images, PDFs, fonts) that the live site serves fine — verified against `docs.gascityhall.com` (`mayor-*.png` flagged by the CLI yet HTTP 200 live). The precheck **reconciles** those away (drops a record iff its target is a static asset whose resolved path exists *inside* the docs root) so a PR that merely adds a screenshot isn't falsely held — while **never** reconciling page links or out-of-tree targets, so genuine link rot (a `.md` link to a file outside the published tree, which 404s on live) still blocks. Dropped records are reported under `.checks[].reconciled`.

Tuning knobs (all optional):

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_DOCS_RENDER_ENABLE` | `1`/`0` (`1`) | Master switch. |
| `GC_MPR_DOCS_RENDER_VETO_SCOPE` | `auto-merge-only` / `merge-classes` / `none` (`auto-merge-only`) | Which categories the PRE-action render `fail` veto holds. `auto-merge-only` (**default**, gm-xhc25 — operator-blessed) pre-holds only `auto-merge` and lets a link-repairing `fix-merge`/`cherry-pick` through to post-fix re-validation. `merge-classes` (rollback) pre-holds all three broken-render merge classes for a human. `none` = **shadow mode** (record the fact + inform synthesis, never deterministically hold). |
| `GC_MPR_DOCS_RENDER_REVALIDATE` | `fix-fail` / `docs-touch` / `off` (`fix-fail`) | When to re-run the precheck on the POST-FIX checkout. `fix-fail` (default): only when the original precheck failed. `docs-touch`: also re-check a clean docs fix-merge (catches executor-introduced breakage). `off`: never. |
| `GC_MPR_DOCS_RENDER_NOOP_GUARD` | `close` / `hold` / `off` (`close`) | Post-fix **no-op guardrail** (gm-xhc25): after a re-validation pass, if the render fix left no net change vs base, `close` (default) closes the PR with a kind note (`closed_docs_noop`); `hold` human-holds instead of auto-closing; `off` disables (an empty diff flows to the merge). An indeterminate net-change reading always holds, never closes. |
| `GC_MPR_DOCS_RENDER_STRICT` | `1`/`0` (`0`) | If `1`, an UNVERIFIED render (no Node / no checkout / timeout) also vetoes (fail-closed) and holds an un-re-verifiable post-fix render. Default fail-open. |
| `GC_MPR_MINT_CMD` | str (`npx --yes mint@latest`) | Mintlify CLI invocation; pin a version or use a global install. |
| `GC_MPR_MINT_VALIDATE_ARGS` / `GC_MPR_MINT_BROKEN_LINKS_ARGS` | str (`--disable-openapi` / empty) | Extra args per check (e.g. `--check-external`). |
| `GC_MPR_DOCS_RENDER_ROOT` / `GC_MPR_DOCS_RENDER_CHECKS` / `GC_MPR_DOCS_RENDER_TIMEOUT` | path / csv / secs | Explicit docs root · checks to run · per-check timeout (`180`). |
| `GC_MPR_DOCS_RENDER_ASSET_RECONCILE` | `1`/`0` (`1`) | Reconcile in-tree static-asset refs the published build serves but `mint broken-links` over-reports. `0` trusts the raw CLI verdict. |

Full design, output schema, and follow-ups: [`docs/docs-render-gate.md`](docs/docs-render-gate.md).

### Delta re-review (re-push anti-spam)

The order-queue re-reviews a PR on every push. Re-posting the *entire* synthesis each time stacks N approvals + N walls of text — the "approved 3×" look on gastownhall/gascity#2928 (bead `gm-h1g5y`). Fix: every mpr post carries an invisible marker `<!-- mpr-review head=<oid> verdict=<category> -->`, and `publish-review.sh` (the single posting chokepoint) reads the PR's own reviews+comments back to choose a post mode — `full` (first review, or the verdict changed), `delta` (re-push, same verdict → a one-line "re-reviewed N new commits, prior review stands" note), or `skip` (same head already reviewed → post nothing). On a `delta` it keeps a **single standing approval** (comment-only if one is already active; otherwise one concise re-approval), and never re-files the self-review bead. The **ensemble compute stays full** every run (regression safety) — only the *posting* is deltaed. The merge ladder is unchanged in all modes.

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_DELTA_REVIEW_ENABLE` | `1`/`0` (`1`) | Master switch. `0` forces a full re-post every run (pre-fix behavior). |

Self-contained on GitHub (no local state; robust to ephemeral run dirs). On any failure reading prior state it defaults to `full` — a redundant post is harmless, a wrong skip is not. Full design: [`docs/re-review-policy.md`](docs/re-review-policy.md).

### Stale-CR reconciliation

GitHub never auto-dismisses a human's `CHANGES_REQUESTED` when the author pushes fixes. The out-of-diff gate already *stops blocking* on a provably-stale CR (reviewed commit != head), but the red ✗ lingers and the contributor is stuck. `scripts/stale-cr-reconcile.sh` (invoked from `run-pr.sh` for an approve-class verdict carrying a stale CR) closes the loop — **conservatively**, because acting on a human's review is the exact over-reach surface that has burned the operator publicly (bead `gm-h1g5y`).

It **per-concern-verifies** that the reviewer's *specific* ask is met by the commits since the review (a focused model judgment; only a literal `yes` counts — `no`/`uncertain` route to a human), then acts by mode:

| `GC_MPR_STALE_CR_RECONCILE` | Action when addressed | Touches PR? | Touches the human review? |
|---|---|---|---|
| `off` | nothing | no | no |
| **`surface`** (default) | mail mayor a dossier | **no** | **no** |
| `acknowledge` | + a deduped acknowledgment comment | comment | no |
| `dismiss` | + dismiss the stale review via the dismissals API (hard-gated: requires `gate_outcome=proceed`, plus maintained repo, not our/the author's review) | comment | yes |

The default is **`surface`** — mail mayor, write nothing to the PR — deliberately one notch more conservative than acknowledge-only, honoring the standing order *"do not touch a live human review until the operator nods."* `acknowledge` is deduped by an invisible marker so a re-push can't re-spam; `dismiss` is hard-gated (`gate_outcome=proceed`, maintained repo, not our/the author's review) and downgrades to `surface` on any gate failure. Fail-open — never alters the publish/merge flow.

> ⚠ **Policy (gm-cc3js, 2026-06-08; re-decided for the *verified* case by `gm-j46u9o`, operator ruling 2026-09-21 13:53Z).** The authoritative merge-flow decision is the **fail-closed 3-way gate** (`gate_outcome` = `proceed`/`drop`/`hold`, computed in `stale-cr-reconcile.sh` and acted on by `run-pr.sh`). `dismiss` may act **only** when `gate_outcome=proceed` — never on `hold`, `drop`, `uncertain`, or `no`. This is enforced structurally, not by convention: the gate is computed from *every* candidate's verify result before any candidate's action is decided (the script's PASS 1 → PASS 2 → PASS 3 split), so a candidate that is itself `yes` can no longer be dismissed while a sibling stale CR on the same PR is still unresolved — the exact over-reach the 2026-06-08 policy forbade and `gm-92dqd` was filed to redesign around. `gm-92dqd` itself was auto-closed by the reaper with no decision; this ruling supersedes it. The 2026-06-08 no-auto-dismiss default still holds for every case short of full verification — this is a narrow, gated carve-out, not a reversal. `acknowledge` is unaffected: it posts a comment and touches no review state, so it stays gated per-candidate exactly as before.

Full design: [`docs/re-review-policy.md`](docs/re-review-policy.md).

### Gate-state fix loop (opt-in, `GC_MPR_GATE_STATE_LOOP=1`)

Phase A of bead `gm-3fx1b2`. When enabled, `fix-merge`/`cherry-pick` runs route through `run_gate_state_loop` instead of the attempt-counting ladder: the orchestrator discovers the repo's OWN gates (`make lint`/`test`, pre-commit, `go vet`/`test`, allowlisted CI steps), runs the COMPLETE set locally, feeds every failure back to the executor, and loops until green or a **specific named reason** — escalating with a TYPED hold (`named-blocker` / `stalled` / `gate-cap-hit` / `push_failed` / `oversized-input` / `verifier-blocked-after-green-gates`) rather than "executor failed twice". Local gate runs are bounded (per-gate timeout + total budget) and skip-on-secrets/network, with **every skip logged** (no silent caps). Default OFF → the path above is unchanged. See [`docs/gate-state-loop.md`](docs/gate-state-loop.md) for the full design, tunables, and the Phase B follow-ups.

### Resource-census autofix (`gm-y56ajm`)

When `fx_gate_check`'s local gate check is still red after baseline
narrowing on **exactly** one failing gate — gascity's
`TestRepositoryLedgerMatchesCensusAndDocumentation` resource-census growth
ratchet, reporting a "grew" (not "stale") message and no other failing test
— the failure message already fully specifies its own one-line repair:
old baseline, new actual count, per scope/resource. `fx_gate_check` now
attempts that repair mechanically, **once**, instead of escalating a
one-line edit to a human hold: `scripts/census-autofix.py` parses the log,
finds the single matching row in `test/test-resources.toml` and its mirror
struct literal in `internal/testpolicy/resourcecensus/census.go`, bumps
both, and `go test -update` regenerates `TESTING.md`'s ledger table. Any
ambiguity, a mixed failure, or a "stale" (reduction) message declines
untouched; a clean gate re-run is required to keep the fix, otherwise all
three files are reverted (`git checkout --`) and the run falls through to
the unchanged human-hold path exactly as before. Kill-switch
`GC_MPR_CENSUS_AUTOFIX=0` restores the old always-escalate behavior. Full
design: [`docs/census-autofix.md`](docs/census-autofix.md).

### Issue cross-reference (reference-only, `gm-tkpor`)

A per-PR step that runs **after** intake/synthesis and is **independent of the merge decision** — it fires for every in-scope PR (even ones we hold or don't merge). When a PR doesn't link the open issue(s) it fixes/relates to, mpr adds a maintainer-attributed, **reference-only** "Related to #N" block to the PR description **for** the contributor. It **never** closes an issue and **never** uses closing keywords. Scope: `GC_MPR_ISSUE_XREF_REPOS` (default `gastownhall/gascity`).

Two stages, because the repo has hundreds of open issues: a cheap **match** over the open-issue digest produces a small candidate set, then a **mandatory deep-confirm** reads each candidate's full body against the PR diff (title/summary matching alone is insufficient — the gate that catches false positives and overclaims). Only a HIGH-confidence, not-already-linked match is written; idempotency is checked **both directions** (PR body mention, issue↔PR timeline cross-reference, our own marker block). One eval bead per evaluated candidate (label `mpr-issue-ref`, parent `gm-tkpor`) records every outcome for precision scoring. Fail-open: nothing it does can break the merge pipeline.

The **autonomous order queue ships in `shadow`** (deep-confirm + eval beads, no PR write) so the operator reviews match quality before it writes to contributor PRs unattended; a human running `run-pr`/`issue-xref` by hand defaults to `write`. The mode is set explicitly on the order's `exec` line (`orders/maintainer-pr-review-queue.toml`) — flip that one token `shadow` → `write` to take the queue live.

| Knob | Values (default) | Effect |
|---|---|---|
| `GC_MPR_ISSUE_XREF_ENABLE` | `1`/`0` (`1`) | Master switch. |
| `GC_MPR_ISSUE_XREF_MODE` | `write`/`shadow`/`off` (`write`; queue ships `shadow`) | Write the block, observe-only, or skip. |
| `GC_MPR_ISSUE_XREF_REPOS` | csv (`gastownhall/gascity`) | Maintained repos in scope. |
| `GC_MPR_ISSUE_XREF_MODEL` | str (`claude-opus-5[1m]`) | Model for both stages. |
| `GC_MPR_ISSUE_XREF_PARENT` / `_LABEL` | bead-id (`gm-tkpor`) / str (`mpr-issue-ref`) | Eval-bead parent / label. |
| `GC_MPR_ISSUE_XREF_EVAL_BEADS` | `1`/`0` (`1`) | Record eval beads. |
| `GC_MPR_ISSUE_XREF_MAX_CANDIDATES` | int (`5`) | Cap deep-confirm candidates per PR. |

Full design, the write format, the rollout, and all knobs: [`docs/issue-xref.md`](docs/issue-xref.md).
