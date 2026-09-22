# CodeQL veto scope — why an open alert is not, by itself, an objection

Bead: `ga-nlpq9q` (fix), `ga-5vh1ct` (diagnosis).
Prior art in the same shape: [`docs/docs-render-gate.md`](docs-render-gate.md) § baseline-aware.

## The failure

`review-pr.sh` runs `scripts/codeql-precheck.sh` before synthesis and, after
synthesis picks a category, vetoes any merge class (`auto-merge`, `fix-merge`,
`cherry-pick`) when the precheck reports open code-scanning alerts. The veto is
recorded, never a silent category flip (`gm-5r46go`), and `run-pr.sh` turns the
record into a human hold. All of that is correct and unchanged.

What was wrong was the trigger. `code-scanning/alerts` is a **repo-wide** feed:
everything wired into GHAS lands in it, and most of what lands is
content-independent of any particular diff. Measured live on
`gastownhall/gascity`, 2026-08-19:

| Where you look | Open alerts | What they are |
|---|---|---|
| `refs/heads/main` | 66 | Trivy 46, Scorecard 15, govulncheck 4, CodeQL 1 |
| a typical PR's merge ref | 4 | the same four govulncheck advisories against `go.mod` |

Six of the eight open PRs sampled that day carried exactly those four `go.mod`
advisories. **Not one of them changed `go.mod`.** Every one was vetoed into a
human hold, and would have been on every subsequent run, forever, regardless of
what the PR contained — confirmed against three PRs with disjoint file sets.

The reason this survived is worth naming: **each individual veto looked
correct.** A hold cites a real, open, unfixed security alert. Nothing in the
run's artifacts is false. The defect is only visible in aggregate — "this fires
for every PR" — and nothing in the pipeline reports an aggregate. A gate that
holds everything and a gate that holds the right things produce the same
per-run evidence.

## The rule

> An alert is in scope for a PR **iff** its `location.path` exactly matches one
> of the PR's changed-file paths.

That is the whole rule. One comparison, no per-tool branching, and it is
correct for every tool in the feed by construction rather than by coincidence:

| Tool | Path it reports | Consequence |
|---|---|---|
| CodeQL | a real source location | matches iff the PR touches that file — the originally-motivating `gm-4als58` case still fires |
| govulncheck | the manifest (`go.mod`) | matches iff the PR changes dependencies. A PR that bumps into a known-vulnerable dep is still held; a PR that never opens the manifest is not |
| Trivy | a path **inside a built image** (`usr/bin/gh`, `library/gc-mcp-mail`) | structurally cannot intersect a repo diff, so it never vetoes |
| Scorecard | the workflow/Dockerfile for file-level checks; a sentinel for repo-level ones | file-level checks match iff the PR touches that exact file; repo-level checks structurally never match |

**The sentinel.** GitHub gives a path-less alert the literal string
`no file associated with this alert` where a path belongs — 4 of gascity's 15
Scorecard alerts carry it. It is prose, not a path, so it could never match a
real file; the precheck rejects it *explicitly* anyway, so the case is
documented at the point of use and a repo containing a file of that name cannot
scope itself in by accident.

**Rejected alternative: filter to `tool == "CodeQL"`.** Strictly weaker. It is a
tool allowlist wearing a scope rule's clothes, and it would silently drop the
one case a dependency scanner exists for — this PR's own `go.mod` bump pulling
in a CVE.

### Single responsibility

`codeql-precheck.sh` answers "is this alert about a file this PR changed?" and
nothing else. It does not rank tools, weight severities, allowlist rules, or
decide dispositions — every one of those is a policy question, and policy
belongs to synthesis and to `review-pr.sh`'s guard. Keeping the seam there is
what stops this growing back into an outage one reasonable-looking special case
at a time.

## Fail-safe

If the changed-file set cannot be established, the scope is **unknown**, and an
unknown scope is never read as "nothing in scope." Every alert is marked in
scope, the veto behaves exactly as it did before `ga-nlpq9q`, and the veto
reason says the scoping degraded so the hold is not mistaken for a genuine
in-diff finding. Over-holding on a tooling hiccup is the deliberate trade.

`changed_files_status` carries which case you are in:

| Value | Meaning | Effect on the veto |
|---|---|---|
| `ok` | fetched, non-empty — `in_scope` is a real answer | scoped |
| `empty` | fetched, but listed no files | fail-safe (all in scope) |
| `error` | the fetch failed | fail-safe (all in scope) |
| `skipped` | nothing to scope (no open alerts, or alerts unavailable) | n/a |

`empty` is a fail-safe rather than "no files, so nothing matches" because
`review-pr.sh` has already exited on an empty diff long before the precheck
runs. A PR that reaches here always has changed files, so a `200` listing none
is inconsistent rather than informative.

## Where the changed files come from

`repos/{owner}/{repo}/pulls/{n}/files`, not `gh pr diff --name-only`. It is
`base...head` computed by GitHub over the PR resource itself, so it neither
depends on a local checkout nor drifts from whichever ref the alerts fetch
actually landed on (the merge ref, or the head-ref fallback). That removes the
TOCTOU between "the ref the alerts describe" and "the files we compared them
to" rather than merely narrowing it.

Comparison is exact string equality — no case folding, no normalization. Both
sides come from the same `gh api` surface for the same PR, so any "helpful"
normalization would only widen what an alert path can be spelled as in order to
match a file the PR never touched.

## Pagination

Both fetches pass `--paginate`. Without it the alerts query silently truncated
at `per_page=100`: a short array is indistinguishable from a clean repo, so the
failure was invisible **and** failed open — the worst pairing available. At 66
open alerts, gascity was one bad week from a gate reading "no alerts" off a page
it never requested.

`--include` and `--paginate` compose, but `gh` emits a **full header block per
page** — 33 of them against the live repo at `per_page=2`. "Everything after the
first blank line" therefore splices page 2's headers into the JSON, so the
precheck strips head blocks per page and merges the per-page arrays. There is a
regression test for this (`case_multipage_include_parses`) driven by a stub that
emits two blocks, because `tests/lib/fake-gh.sh` answers once and cannot
reproduce it.

## Artifact contract

`codeql-alerts.json` in the run dir. Additive to the pre-`ga-nlpq9q` shape;
`open_alert_count` keeps its old meaning (the **total** on the ref), which is
what `scripts/ci-failure-classifier.py` reads to decide whether a red CodeQL
aggregate is dismissable.

```jsonc
{
  "status": "ok" | "unavailable" | "error",
  "open_alert_count": 4,            // TOTAL open on the ref
  "in_scope_alert_count": 0,        // of those, in this PR's diff
  "alerts": [
    { "number": 316, "rule_id": "GO-2026-6180", "severity": "note",
      "path": "go.mod", "tool": "govulncheck", "state": "open",
      "in_scope": false }
  ],
  "changed_files": ["cmd/gc/cmd_nudge.go"],   // what in_scope was computed against
  "changed_files_status": "ok",
  "ref_queried": "refs/pull/5408/merge",
  "reason": "4 open alert(s), none in this PR's changed files (repo-scoped findings)"
}
```

Invariant, whenever `status == "ok"`:

```
in_scope_alert_count == ([.alerts[] | select(.in_scope)] | length)
```

It holds under the fail-safe too — that is why the fail-safe marks every alert
`in_scope: true` rather than leaving the flag false and quietly overriding the
count. A consumer counting `select(.in_scope)` and one reading
`.in_scope_alert_count` must never disagree, because only one of them gates a
merge.

`tool` is new on each alert (`FR5`). It was in every API response and was being
discarded; it is what lets a human reading a hold tell a real CodeQL source
finding from a Trivy container CVE at a glance. **It is for the reader, never a
branch** — the gate stays tool-agnostic.

`review-decision.json` gains `codeql.veto_scope` alongside the existing
`veto_applied` / `veto_reason`, so an artifact records which rule produced its
verdict.

`changed_files` is elided to a count when the JSON is embedded in the synthesis
prompt: it is the PR's own file list, the synthesizer already has the diff, and
pasting it back grows with PR size for no added signal. The file on disk keeps
the full list as the audit trail.

## The knob

| Knob | Values (default) | Effect |
|---|---|---|
| `GC_MPR_CODEQL_VETO_SCOPE` | `net-new` / `changed-files` / `repo-wide` (`net-new`) | `net-new` (default, `gm-k79i1u`): veto only when an in-diff alert is **absent from the base ref**, i.e. this PR introduced it. `changed-files` (`ga-nlpq9q`): veto when an open alert is in this PR's diff, whether or not the PR introduced it. `repo-wide`: pre-`ga-nlpq9q` behavior — **any** open alert on the ref vetoes. |

An unrecognized value logs to stderr and takes the default (`net-new`): a typo'd
env var must not silently turn a security gate off, and must not silently
restore the outage either.

The rungs are ordered narrowest to widest, so escalating one rung is always the
conservative direction. `repo-wide` is the full rollback lever: it restores
pre-`ga-nlpq9q` behavior without a code change.

The precheck records both counts under either setting, so the artifact is
identical and only the decision moves. That is deliberate — a rollback should
change what the pipeline *does*, not what it can *see* afterward.

## What did not change

- The veto still only **records** (`codeql.veto_applied` / `veto_reason`) and
  leaves `CATEGORY` untouched. No silent request-changes flip (`gm-jqhba5`,
  `gm-5r46go`).
- `run-pr.sh` still routes a recorded veto to `escalate_to_human_hold`,
  unmodified.
- `unavailable` / `error` from the code-scanning API still means no veto —
  `in_scope_alert_count` is `null` there, not `0`, because "we could not look"
  and "we looked and found none in scope" must not be the same value.
- A run dir written by a pre-`ga-nlpq9q` precheck has no `in_scope_alert_count`;
  the read defaults to `-1`, which fails the guard's numeric test the same way
  `unavailable` does. Old artifacts degrade to no-veto, never to a wrong veto.

## Draining a hold (gm-ackexu)

A veto that is correct and a veto that can never be lifted are the same thing to
a contributor, and until `gm-ackexu` this gate only had the first half.

A vetoed run exits 0 with a run dir, so the queue records `last_status:
processed` — **terminal**. `first_due_pr` skips any terminal entry on an
unchanged head, and the only re-entry tier (`rederive_due`) filtered on
`arch_hold_stale`, which opens an arch-hold marker file a CodeQL-held PR never
has. So nothing re-queued a held PR when the alert state changed, ever.
Measured on the live queue state 2026-08-19: **17 open PRs** in exactly that
state, the oldest since 2026-06-07.

This is not a new failure mode — it is the same one, in the sibling class. From
`arch_hold_stale`'s own history (`gm-3ktt7`): a marker-level fix reached none of
the ~24 PRs it was written for, because this dispatcher's cache sits in front of
it. The re-derive tier was built to fix precisely that, for arch-holds only.

### Two conditions invalidate a CodeQL hold, and both are needed

`gm-ackexu` offered them as alternatives. Measured against the live backlog,
neither drains it alone:

| Condition | Test | Drained |
|---|---|---|
| the vetoing alerts were fixed or dismissed | a recorded alert id is no longer in the repo's open set | 9 of 17 |
| the veto **rule** itself changed | the stamped `veto_version` differs from the current one | 8 of 17 |

The two sets are disjoint by construction — an alert that is still open cannot
be cleared by the first test, and a rule that has not changed cannot be caught
by the second. Implementing one leaves the other half trapped exactly as they
are today. Both are cheap and share one filter, so the tier does both.

`veto_version` hashes **both** veto sources (`codeql-precheck.sh` and
`review-pr.sh`), because the veto is split across them: the precheck decides
*which* alerts count, the guard decides *whether* they veto, and `ga-nlpq9q`
changed both. Hashing one would leave the other's fixes inert — the exact
failure this tier exists to prevent, which is why
`codeql.version_covers_both_sources` is the load-bearing case.

The version stamp is **self-limiting**, not churn: a version change makes every
recorded hold stale exactly once, each re-derive re-stamps at the current
version, and the tier goes quiet until the next change. Simulated against the
live state, a post-migration pass leaves 9 due (genuinely resolved alerts) and 8
quiet.

### Fail-safes

- The repo's open-alert set is **one memoized API call per repo per process**,
  and it is repo-wide rather than per-merge-ref on purpose: the question is "was
  this alert resolved?", and a fixed or dismissed alert leaves `state=open`
  entirely.
- A failed fetch is `None` = **unknown**, never "no alerts are open" — the
  latter would mark every recorded hold stale at once and re-derive the whole
  held population off a single rate-limit blip. The version test still runs, so
  a transient API failure cannot block a rule-change drain either.
- A recorded hold with **no alert ids** is treated as stale (fails toward
  review). A hold whose condition cannot be verified must not also be permanent
  — that is the whole defect class.
- The tier remains **strictly lowest-priority**, so a drain can never displace
  ordinary work. Asserted directly for this class, not inherited from the arch
  case.

### The already-trapped PRs

They drain automatically; no migration script and no one-time command. Entries
written before this shipped carry no `codeql_hold`, but they do carry `run_dir`,
so the condition is read back from that run's own `review-decision.json`. A
backfilled hold records `veto_version: ""` — **unknown**, deliberately not "the
version I am running now", which would compare equal to the current rule and
make the version test unable to fire on exactly the PRs the backfill exists to
reach. `""` differs from any real version, so a legacy hold re-derives once and
is then stamped for real. Same one-shot migration as an unversioned arch marker.

Pacing is the existing tier's: one PR per `REDERIVE_MIN_INTERVAL_SECONDS`
(default 3600), and only on a tick where nothing ordinary is due. So the 17
drain over ~17 idle hours rather than at once. To drain deliberately faster,
lower `MPR_QUEUE_REDERIVE_MIN_INTERVAL_SECONDS` for a few ticks; there is no
separate override, and adding one would just be a second rate limit to reason
about.

**Interaction with `gm-ct9y7f`:** that bead reports 156 open PRs with no queue
entry at all, which the ordinary tier reads as "never processed". While that is
true the ordinary tier will usually have work, and this tier — deliberately last
— will rarely be reached. The drain is correct but will be slow until
`gm-ct9y7f` lands. That is a sequencing fact, not a defect in either fix.

## Tests

- `tests/test-codeql-precheck.sh` — the scoping matrix end to end against a fake
  `gh`: match, non-match, sibling-path near-miss, sentinel, mixed set, both
  fail-safes, the skipped fetch, `--paginate` on the wire, the multi-page
  `--include` parse, and the emitted invariant.
- `tests/test-queue-rederive.sh` § 5 — the drain. Both invalidating conditions,
  the no-churn direction, the head-moved and unknown-alert-state fail-safes, the
  run-dir backfill, and end-to-end through the tier including the starvation
  guarantee. The cases live here rather than in `test-codeql-veto.sh` (which
  `gm-ackexu` named) because the logic is Python and this is where the module
  harness is; `test-codeql-veto.sh` carries the pointer and asserts the
  recording half of the seam.
- `tests/test-codeql-veto.sh` — the guard mirror. Pins **both** directions: a
  repo-scoped alert must not veto (the outage), and an in-diff alert still must
  (the half a lazy fix would drop, silently). Also the knob, the unknown-knob
  fallback, the legacy artifact, and a seam check that every field
  `review-pr.sh` reads is one the precheck actually emits — every read carries a
  `// default`, so a renamed key would not error, it would quietly stop the gate
  from firing.
