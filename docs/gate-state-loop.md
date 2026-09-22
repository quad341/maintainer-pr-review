# Gate-state fix loop (gm-3fx1b2, Phase A)

> Make the mpr fix-merge executor as persistent as a careful human maintainer,
> so it stops escalating on *attempt count* ("executor failed twice") and instead
> loops on *gate state* — discovering and running the repo's OWN gates locally,
> fixing the complete failure set at root, and escalating only with a **specific
> named reason**.

**Status:** Phase A, **opt-in** behind `GC_MPR_GATE_STATE_LOOP=1`. Default OFF →
the live `run-pr` path is byte-for-byte the historical executor → verifier →
deep-review ladder. The flag is the pilot switch (operator-gated, per mayor mail
`gm-wisp-pxfrmn`): offline tests first, live pilot under operator control.

## Why

Historically, on a `fix-merge` / `cherry-pick`, `run-pr.sh` ran the fix executor
once, asked the qwen+codex verifier to *read* the change, and on a `block` ran a
deep-review + one more executor pass — then escalated with the count-based
`"executor failed twice"`. It never ran the repository's own gates (`make lint`,
`make test`, the pre-commit hook, the CI step invocations) locally. A careful
human maintainer does the opposite: reproduce the repo's gates locally, enumerate
*every* failure, fix each at root, re-run to catch cascades, and stop only when
green or at a real fork that needs human judgement.

The exemplar was gascity#2377, which fix-merged successfully purely by refusing
to stop until the repo's own gates were green locally. The failure cases were
gascity#2398/#2400 and OFClient#1717 — human-holds that said only "failed
twice."

## Shape

```
GC_MPR_GATE_STATE_LOOP=1  →  run_gate_state_loop()   (commands/run-pr.sh)

prepare clone (persistent: clone + gh pr checkout + contributor authorship + base merge)
loop, capped at GC_MPR_GATE_LOOP_CAP (backstop, NOT the escalation signal):
  run the COMPLETE discovered gate set locally          (scripts/gate-discovery-lib.sh)
  ├─ no runnable gates at all → fall back to verifier-only judgement (LOUDLY logged)
  ├─ green → verify-before-push (re-run gates) → explicit-lease push → verifier sanity
  │           → merge gate, OR typed hold (push_failed / verifier-blocked-after-green-gates)
  └─ red → STALL check (same fail set as last pass? → hold) → run executor over the
            COMPLETE fail set → BLOCKER emitted? → hold(named) → loop
cap exhausted → hold(gate-cap-hit)
```

Persistence lives in the **orchestration** (the deterministic loop, gate
discovery/run, and stop conditions — all unit-tested). Root-cause **judgement**
lives in the **prompt** (`fix-executor-prompt.txt` + `fix-executor-gate-addendum.txt`).

## Gate discovery & local runs (`scripts/gate-discovery-lib.sh`)

`discover_repo_gates <repo_dir>` emits an ordered, deduped gate list
(`name<TAB>class<TAB>command`), cheap-signal-first (fmt/lint/vet → build → unit
test → broader test) from:

- **Makefile** — only a curated safe-set of target names (`fmt`/`vet`/`lint`/
  `check`/`build`/`test`/`test-unit`/`test-acceptance`…). Arbitrary targets are
  **never** run (a Makefile can hold `deploy`, `clean-all`, …).
- **pre-commit** — `pre-commit run --all-files` when `.pre-commit-config.yaml` exists.
- **language-native** — `go vet/build/test`, `cargo clippy/build/test`,
  `npm run lint`/`build`/`test` (only scripts present in `package.json`),
  `ruff`/`pytest`.
- **workflow steps** — only single-line `.github/workflows/*.yml` `run:` steps that
  match a safe allowlist (e.g. `make test`, `go vet`, `golangci-lint`). Full
  workflow-step execution is **deferred to Phase B** — multi-line CI scripts assume
  the CI environment/secrets and are not run locally.

`run_gates_locally <repo_dir> <out_dir>` runs every **runnable** gate and writes
`gate-results.json`, `gate-summary.json`, and `fail-set.txt`. It guarantees:

- **Complete failure set** — it never stops at the first failure; the executor
  gets *every* failing gate in one pass.
- **Per-gate timeout** (`GC_MPR_GATE_PER_TIMEOUT`, default 300s) and a **total
  wall-clock budget** (`GC_MPR_GATE_TOTAL_BUDGET`, default 1200s).
- **Skip-on-secrets/network** — gates whose name/command match a conservative
  deny heuristic (`deploy`, `release`, `publish`, `e2e`, `docker-`, `aws`,
  `terraform`, …) or whose tool is missing are **skipped**.
- **No silent caps** (operator rule, `gm-wisp-pxfrmn`) — *every* skip is logged
  to stderr **and** recorded in `gate-results.json` with its reason
  (`needs-secrets-or-network:…`, `tool-missing:…`, `budget-exhausted:…`,
  `skip-pattern:…`). A skipped gate is never silently treated as passed; if
  **zero** gates are runnable the loop falls back to verifier-only judgement and
  says so out loud.

## Typed hold reasons

Escalation is always a **specific** reason, never an attempt count. The
`human_hold_reason` recorded by `escalate_to_human_hold` is one of:

| reason | meaning |
| --- | --- |
| `named-blocker: <one-line>` | the executor emitted `BLOCKER:` — a real design fork / missing capability needing human judgement |
| `stalled: gate '<x>' …` | a gate is still failing **unchanged** after a fix pass (no progress) |
| `gate-cap-hit: …` | hit the `GC_MPR_GATE_LOOP_CAP` backstop with gates still red |
| `push_failed: …` | gates green locally but the explicit-lease push was rejected (plumbing, not fix quality) |
| `oversized-input: …` | the fail-set + diff exceeded the executor prompt size cap |
| `verifier-blocked-after-green-gates: …` | local gates pass but the qwen+codex sanity verifier flagged a semantic concern |

## The executor addendum (`scripts/fix-executor-gate-addendum.txt`)

Appended to the base executor prompt **only** on the gate-loop path (the live
prompt is untouched when the flag is off). It tells the model it is in a loop,
hands it the COMPLETE fail set, and asks it to: fix **every** failure at root
(req2); root-cause **indirect** failures — read the code, distinguish
feature-broken from fixture/example-broken (req4); emit `BLOCKER: <one line>` on a
genuine fork instead of flailing (req3); and surface systemic gaps as
`FOLLOWUP:` notes that the orchestrator files as beads rather than hacking them
into the PR (req7).

## Tunables

| env | default | effect |
| --- | --- | --- |
| `GC_MPR_GATE_STATE_LOOP` | `0` | `1` enables the loop for fix-merge/cherry-pick |
| `GC_MPR_GATE_LOOP_CAP` | `6` | loop backstop (runaway guard, not the escalation signal) |
| `GC_MPR_GATE_PER_TIMEOUT` | `300` | per-gate timeout, seconds |
| `GC_MPR_GATE_TOTAL_BUDGET` | `1200` | total gate wall-clock budget, seconds |
| `GC_MPR_GATE_MAX` | `24` | max gates to run (truncation is logged) |
| `GC_MPR_GATE_SKIP_PATTERNS` | _(empty)_ | extra space-separated name/command substrings to skip |
| `GC_MPR_GATE_ALLOW_NETWORK` | `0` | `1` to NOT skip network/secret-suspected gates |
| `GC_MPR_GATE_MAX_PROMPT_BYTES` | `1500000` | oversized-input guard on the executor prompt |

## Tests

- `tests/test-gate-discovery.sh` — discovery parsing + the complete-failure-set,
  per-gate-timeout, logged-skip (no-silent-caps), and budget-exhausted guarantees.
  Hermetic (no `make`/`go`/network).
- `tests/test-gate-state-loop.sh` — drives `run_gate_state_loop` through every
  typed terminal state with stubbed helpers, plus static guards (flag-gating,
  lib sourced, `gsl_push` explicit-lease, typed-hold vocabulary, addendum wired).

## Not in Phase A (Phase B / follow-ups)

- **Mechanical-blockers-in-flow (req6)** — approve gated `action_required` CI on
  vetted PRs and dismiss confirmed false-positive code-scanning alerts in-flow,
  extending `scripts/ci-gate-lib.sh`.
- **Full workflow-step execution** — running multi-line CI `run:` blocks locally.
- **Promote-to-default** — once piloted, flip the loop on by default and remove
  the legacy attempt-counting ladder; the clone/push duplication between
  `run_fix_executor` and the `gsl_*` helpers collapses at that point.
