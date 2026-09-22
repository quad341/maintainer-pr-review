# Resource-census autofix (`gm-y56ajm`)

A fix-executor commit that legitimately adds one more tracked resource call
(e.g. one more Go test file calling `os.Getwd()`) must not be escalated to a
human hold over a one-line, mechanically-specified edit.

## The bug

gascity's `internal/testpolicy/resourcecensus` package ratchets a handful of
"you may not add more of resource X in scope Y" baselines, checked in TWO
places that must always agree byte-for-byte: the Go `bootstrapPolicy` literal
(`internal/testpolicy/resourcecensus/census.go`) and `test/test-resources.toml`
— plus a generated `TESTING.md` ledger table that must match both. When a
fix-executor's change legitimately grows one of these counts,
`TestRepositoryLedgerMatchesCensusAndDocumentation` fails with a precise,
mechanical message that already names the exact scope, resource, old
baseline, and new actual values — e.g.:

```
source resource census grew: scope=all resource=subprocess calls=551 (baseline 549), files=45 (baseline 42)
```

`fx_gate_check` (`commands/run-pr.sh`) previously treated this exactly like
any other local gate failure: red gate ⟹ human hold, discarding the
fix-executor's otherwise-correct work over an error message that already
fully specifies its own repair.

## The fix

A mechanical auto-remediation, attempted **once**, only on the exact narrow
shape this exists for. Three layers:

### 1. `scripts/census-autofix.py` — parse, match, bump

`python3 census-autofix.py apply --log LOG --census-go PATH --toml PATH`
reads the failing gate's log and, on a fully-unambiguous match, rewrites both
files in place and prints a JSON summary. It refuses (exit 2, writes
neither file, `{"eligible": false, "reason": ...}` on stdout) rather than
guess whenever:

- any log line reports the *other* ratchet direction ("baseline is stale" —
  an available *reduction*, which is a human/process call about whether to
  bank the improvement, never mechanical),
- the log's failing-test set is anything other than **exactly**
  `TestRepositoryLedgerMatchesCensusAndDocumentation` (a mixed failure is not
  the narrow single-cause case this exists for — something else is also
  broken and needs a human/normal fix-executor pass),
- a "grew" line's `(scope, resource, old baseline_calls, old baseline_files)`
  does not identify **exactly one** row in `test-resources.toml`, or that
  row's `(family, owner_bead, old baseline_calls, old baseline_files)` does
  not identify **exactly one** mirrored struct literal in `census.go`.

Matching on the **old baseline values**, not just scope+resource, matters
because the same nominal `(scope, resource)` pair can legitimately be an
independently-owned row in more than one ledger category at once (e.g. both
a `[[debt]]` row and a `[[small_debt]]` row can cover
`scope=cmd/gc+untagged resource=cwd`) — scope+resource alone does not
uniquely identify a row, but scope+resource+old-baseline does in every case
observed, and the rare residual collision fails closed rather than patch the
wrong row.

Both files are edited with the smallest possible text substitution — one
integer replaced per matched line, never a structured re-serialization — so
the diff is exactly what a human making this same fix by hand would have
written. A batch of multiple "grew" lines in one log (e.g. a fixup that
touches two tracked resources at once) is resolved in a first pass, fully,
**before** any file is opened for writing — if any one line in the batch is
ambiguous or unmatched, nothing is written for the whole batch, not just the
line that failed.

Deliberately **not** attempted here: regenerating `TESTING.md` (a separate
`go test -update` invocation, see below), touching any row not already
established with an owner, or creating new rows.

### 2. `scripts/census-autofix-lib.sh` — orchestration and the TESTING.md leg

`_fx_census_autofix(gate_dir)` is the seam `fx_gate_check` calls. In order:

1. Kill switch (`GC_MPR_CENSUS_AUTOFIX=0` → decline).
2. Exactly **one** gate must be failing (`gate-summary.json`'s `fail_set`
   length `== 1`) — a mixed failure declines immediately, before Python is
   ever invoked, so a genuinely-broken fixup is never partially patched.
3. Resolve that gate's **full**, non-truncated log via `gate-results.json`
   (not `fail-set.txt`'s tail-60 excerpt, which can cut off a census message
   buried under other test output).
4. Confirm a gascity-shaped checkout (`census.go` / `test-resources.toml` /
   `TESTING.md` all present relative to cwd, which `run_gates_locally` always
   sets to the repo root).
5. Invoke `census-autofix.py apply`. A decline or error reverts defensively
   (`git checkout --` on all three paths — a checkout of an untouched, clean
   file is a free no-op) and returns 1.
6. On a Python success, regenerate `TESTING.md`'s checked ledger block via
   `go test ./internal/testpolicy/resourcecensus -run
   '^TestRepositoryLedgerMatchesCensusAndDocumentation$' -update` — the only
   supported way to produce it, per the failure message's own text. A
   failure here reverts **all three** files (census.go/toml are bumped but
   TESTING.md isn't — left mutually inconsistent is worse than left alone)
   and returns 1.
7. On success, prints the three touched paths to stdout (one per line) and
   returns 0.

### 3. `fx_gate_check` — one attempt, then a clean re-run or revert

`commands/run-pr.sh`'s `fx_gate_check`, on a still-red local gate check after
baseline narrowing, calls `_fx_census_autofix` exactly once. A success is
**not** trusted on its own — the gates are re-run from scratch, and only a
fully clean re-run (`failed == 0 && timed_out == 0`) earns the fixup a pass.
If the re-run is still red for any reason (the census fix didn't actually
close the gap, or something else was also broken), the three touched paths
are reverted via `git checkout --` and control falls through to the
unchanged human-hold escalation path, using whatever `gate_dir` the re-run
left behind — from that point on, this mechanism is invisible; the ordinary
failure report is written exactly as if autofix had never run.

## Knobs

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_CENSUS_AUTOFIX` | `1`/`0` (`1`) | Master switch. `0` restores the old behavior: the ratchet falls straight through to human-hold escalation, exactly as before this bead. |

## Scope boundary

Fires only inside `fx_gate_check`'s existing red-gate path, and only after
the existing baseline-narrowing step has already run — this is strictly a
narrower, safer resolution of a failure that would otherwise already be
escalated, never a new trigger. It touches no other gate, no other failure
shape, and nothing about a contributor's PR (`fx_gate_check` only runs on
our own fix-executor commits).

## Tests

`tests/test-census-autofix.sh` — three layers, since
`tests/test-fix-executor-gate-check.sh` tests `fx_gate_check`'s own dispatch
(when it calls `_fx_census_autofix`, how it reacts to success/decline)
entirely against a **stubbed** `_fx_census_autofix`, by design, so that
suite can pin the orchestrator's behavior without depending on gascity's
exact file layout — nothing there runs this mechanism's real body.

- **Python** — imports `census-autofix.py` directly (`importlib`) and
  exercises every pure function: log parsing (`extract_failure_signal`, all
  eight decline/accept branches), `test-resources.toml`/`census.go` row
  scanning (including the section-boundary logic that stops a scan from
  bleeding across `AuditBaseline`/`Debt`/`SmallDebt`), row resolution and its
  ambiguity guards (the scope/resource disambiguation walk-back, zero- and
  two-match declines on both files), the two-pass all-or-nothing `apply_fix`
  (a later unresolvable line leaves an earlier resolvable one unwritten
  too), and `_replace_int`'s first-occurrence-only replacement.
- **CLI** — real subprocess calls to `census-autofix.py apply`: the success
  exit code and JSON shape with both files actually bumped on disk, the
  ineligible exit code (2) with neither file touched, and the usage/IO-error
  exit code (1) on a missing log.
- **Shell** — `_fx_census_autofix` itself, sourced for real and called
  against a real one-commit git repo fixture (so its `git checkout --`
  reverts run for real) with a faked `go` binary on `PATH` (no real Go
  toolchain / gascity checkout is available in this pack's own test
  environment): the kill switch, a full success that bumps all three files
  and prints their paths (with the fake `go` proving `-update` was actually
  invoked), a mixed-failure decline before Python ever runs, a Python-level
  decline (stale message) leaving files untouched, and — the most
  load-bearing case — a `go test -update` failure reverting Python's
  **real, already-written** bumps, confirmed by grepping the preserved
  `census-autofix-update.log` for the fake failure (proving the revert
  fired after real writes, not via some earlier, vacuous decline path) and
  by an empty `git status --porcelain` after the call.
