# Docs-render gate (Mintlify)

A deterministic guard that blocks a docs-touching PR from reaching a merge
category when it would **break the rendered Mintlify docs site**
(docs.gascityhall.com) — even though the markdown diff looks fine on GitHub.

Bead: `gm-mk95b`. Requested by @devondocs (docs owner) after
gastownhall/gascity#1260 ("Fixing link in quickstart") — a PR that looked like
a valid link fix in the GitHub diff but would have broken a currently-working
link on the live site. He caught it by hand and asked for a systemic guardrail.

## The problem

mpr reviews the raw markdown/diff. It never builds or renders the docs on
Mintlify, so **render-only breakage is invisible to the ensemble**:

- a broken internal link (the #1260 case),
- bad/missing frontmatter,
- a malformed `docs.json` navigation entry,
- a snippet/anchor that no longer resolves.

A green markdown diff sails straight through intake → synthesis → merge.

## The shape (mirrors the CodeQL gate)

This gate is a faithful sibling of the CodeQL alert gate
(`scripts/codeql-precheck.sh` + the post-synthesis veto). Same three-part
pattern:

1. **Precheck** (`scripts/docs-render-precheck.sh`) — a cheap, deterministic
   check that runs the Mintlify CLI against the contributor's actual files and
   emits a JSON fact. **Always exits 0**: tooling problems never hard-block the
   pipeline.
2. **Ground-truth fact into synthesis** — `review-pr.sh` injects the result
   into the synthesis prompt's GROUND-TRUTH section. Synthesis is told to treat
   a `fail` as override-the-reviewers truth and to name the specific broken
   link in the contributor draft (prefer `request-changes` or a link-repairing
   `fix-merge`).
3. **Deterministic post-synthesis veto** — if the render `fail`s and synthesis
   still picked a merge category, `review-pr.sh` *records* `docs_render.veto_applied`
   (it never silently rewrites the category — the no-silent-override principle,
   `gm-jqhba5`). `run-pr.sh` routes a recorded veto to `escalate_to_human_hold`,
   preserving synthesis's call and holding for a human.

Unlike CodeQL (a pure code-scanning API call), this needs the contributor's
files — so it runs `mint` against the **PR-head checkout mpr already makes**
(`checkout_pr_head`, decision B). No new fetch machinery.

## Post-fix re-validation (fix-merge self-repair, gm-eo3rj)

The base gate runs **once, before the fix executor**. So a `fix-merge` synthesis
picked *to repair* a broken link could not be render-verified: the verifier (Qwen
+ Codex on the diff) never re-runs `mint`, and the old pre-hold-everything default
(`merge-classes`) bounced **every** broken-render `fix-merge` to a human. That
defeats the point of a fix-merge.

gm-eo3rj closed the gap; **gm-xhc25 (operator-blessed 2026-06-07)** made it the
live default and added a no-op guardrail. `merge-classes` remains the conservative
**rollback** (`GC_MPR_DOCS_RENDER_VETO_SCOPE=merge-classes`).

1. **Veto scope `auto-merge-only` (live default).** A broken-render
   `fix-merge`/`cherry-pick` is no longer pre-vetoed (step 3 above), so it flows
   to the fix executor. `auto-merge` — which has no fix step — stays pre-vetoed.
   The `merge-classes` rollback restores the pre-hold-everything posture.
2. **Re-run the precheck after the fix.** Once the executor + verifier clear and
   *before* the merge, `run-pr.sh:revalidate_docs_render_after_fix` runs the
   **same** `docs-render-precheck.sh` against a fresh **post-fix** checkout
   (`refs/pull/N/head` after the executor's force-push, with a bounded
   propagation wait against `fix-executor-commit.sha`). The result is written to
   `docs-render-postfix.json` and recorded on the decision as
   `docs_render.{revalidated, postfix_status, postfix_verdict}`:
   - **`pass`** → the fix repaired the render → continue to step 3.
   - **`fail`** → the fix didn't repair it (or introduced new breakage) →
     `escalate_to_human_hold` (no silent category flip, `gm-jqhba5`).
   - **`unavailable`/`error`** → couldn't re-verify → fail-open (merge) unless
     `GC_MPR_DOCS_RENDER_STRICT=1` (hold).
3. **No-op guardrail (gm-xhc25).** The render now passes — but if repairing it
   undid the contributor's *only* change, the PR is now empty and merging would be
   a no-op. `merge_after_fix_with_docs_revalidation` reads the PR's post-fix net
   change vs base (the GitHub changed-file count) and applies
   `docs_render_noop_verdict` under `GC_MPR_DOCS_RENDER_NOOP_GUARD`:
   - **net change present** → **merge** (the substantive change survived).
   - **empty diff** (mode `close`, default) → **close the PR with a kind,
     appreciative note**. We do *not* merge an empty diff and do *not* human-hold a
     no-op. Recorded as `publish-result.status=closed_docs_noop` + `docs-noop.json`.
   - **empty diff** (mode `hold`) → human-hold instead of auto-closing
     (detect-only; the softer rollback).
   - **indeterminate** (diff/API error) → human-hold (the genuinely-ambiguous
     bucket; we never emit a false "empty", which would wrongly close a real PR).
   - **mode `off`** → guardrail disabled (legacy: an empty diff flows to the merge).

Steps 2–3 are the safety net that makes step 1 safe: narrowing the scope lets the
fix-merge through the pre-veto, the post-fix re-check keeps the invariant **"a
fix-merge never merges net-new broken docs,"** and the no-op guardrail keeps **"a
fix-merge never merges *or silently holds* an empty no-op."** The re-validation is
the *same gate, run again after the fix* — same script, same `files.txt`, same
base ref, only the checkout differs. `GC_MPR_DOCS_RENDER_REVALIDATE` selects how
aggressively to re-check (`fix-fail` default / `docs-touch` defensive / `off`);
the pure decisions are in `scripts/docs-render-revalidate-lib.sh` (unit-tested by
`tests/test-docs-render-revalidate.sh`).

## Baseline-aware: only NET-NEW breakage blocks

This is the load-bearing design decision, and it was forced by empirics. The
live gascity docs **already carry pre-existing broken links** (4 of them, in
`runbooks/managed-city-endpoints.md` and `tutorials/03-sessions.md`, as of
2026-06-06). A naive "fail on ANY broken link" gate would therefore hold
*every* docs PR — even one that never touches those files — and be disabled
within a day. The actual #1260 failure mode is a **regression**: a
working link broken by the diff.

So when the PR-head tree has broken links, the precheck materializes the
**base** docs tree and reports only the breakage the PR *introduces*:

- **With a base ref** (the normal path): fetch the base branch into the
  existing checkout repo (it already has an `origin` remote), `git archive`
  just the docs subtree locally (no second network checkout), run `mint` on it,
  and compute `head − base` at the broken-link-record level
  (`source → target`). Pre-existing baseline breakage is reported under
  `.checks[].baseline` but never triggers the veto.
- **Without a base ref** (degraded): keep only broken links whose **source file
  is one the PR changed**. Still baseline-FP-free for unrelated PRs; the only
  residual is that editing an already-broken file surfaces its existing links
  (worth a look anyway).

The base comparison runs **only when the head actually fails**, so clean docs
PRs stay a single fast pass.

## Reflecting the published build: asset reconciliation

The gate's source of truth is **how the docs render on the live Mintlify site**,
not the raw CLI verdict — and the two can disagree. `mint broken-links`
over-reports bare-relative **static-asset** references (images, PDFs, fonts)
that the *published* build serves perfectly well.

Verified against `docs.gascityhall.com` on 2026-06-06:

| Flagged by `mint broken-links` | On the live site | Verdict |
|---|---|---|
| `tutorials/03-sessions.md → mayor-session.png` | `/tutorials/mayor-session.png` → **200** | CLI false positive |
| `tutorials/03-sessions.md → mayor-nudge.png` | `/tutorials/mayor-nudge.png` → **200** | CLI false positive |
| `runbooks/managed-city-endpoints.md → ../../engdocs/…redesign.md` | `/engdocs/design/…` → **404** | genuine link rot |

So the precheck **reconciles** broken-link records before computing the net-new
delta: a record is dropped iff its target is a **static asset** whose resolved
path **exists inside the docs root**. That is exactly the set the published build
serves, so dropping it makes the local check track live. Two guards keep this
from masking real breakage — both proven by the table above:

- **Page links are never reconciled.** On-disk existence does *not* prove a page
  is published: the engdocs design doc *exists in the repo* yet 404s on the live
  site because it lives outside the published `docs/` tree. Only asset extensions
  (`.png .jpg .svg .pdf .woff …`) are eligible; `.md`/`.mdx`/`.html` page links
  always keep `mint`'s verdict.
- **Out-of-tree targets are never reconciled.** A target that resolves *above*
  the docs root (e.g. `../../assets/x.png`) stays broken — Mintlify won't publish
  assets outside the tree.

Why this matters for the gate (not just the incidental finding): without
reconciliation, a perfectly good PR that **adds a screenshot** with a bare
relative path (`![](shot.png)` beside a committed `shot.png`) would register as
*net-new* breakage and be held for a human — a false-positive block on the live
contributor pipeline. Reconciliation lets that PR through while still catching a
genuine new 404. Dropped records are reported under `.checks[].reconciled` for
auditability. Disable with `GC_MPR_DOCS_RENDER_ASSET_RECONCILE=0`.

## Which `mint` commands

| Command | Catches | Exit code | Run by default |
|---|---|---|---|
| `mint broken-links` | broken internal links (the #1260 case) | **1 on failure** (verified) | yes |
| `mint validate` | build / frontmatter / nav / OpenAPI (strict) | **non-zero on any warning/error** (documented) | yes (`--disable-openapi`) |
| `mint dev` | — (it's a long-running preview *server*) | — | **no** — wrong shape for a gate |

Both are orthogonal: in testing, gascity's docs **passed `validate` but failed
`broken-links`**. Running both is required to catch the link-rot case.

The CLI is invoked as `npx --yes mint@latest …` by default, so the only hard
runtime dependency is **Node** (npx fetches the `mint` package on first use and
caches it). Override with `GC_MPR_MINT_CMD` to pin a version or use a global
install.

## Output contract (`docs-render.json`)

```json
{
  "status": "pass | fail | not-applicable | unavailable | disabled | error",
  "docs_root": "docs",
  "config": "docs/docs.json",
  "baseline_compared": true,
  "checks": [
    { "name": "broken-links", "ran": true, "ok": false, "newly_fails": true,
      "exit_code": 1, "summary": "exited 1",
      "new": ["quickstart.mdx\t/old/path"],
      "baseline": ["runbooks/x.md\t../engdocs/y.md"],
      "reconciled": ["tutorials/03-sessions.md\tmayor-session.png"],
      "output_excerpt": "…" }
  ],
  "failed_checks": ["broken-links"],
  "reason": "docs render REGRESSION: PR introduces failures in broken-links …"
}
```

`status` semantics for the veto:

- `fail` — net-new breakage the PR caused → veto (per scope knob).
- `pass` — clean, or all breakage is pre-existing baseline → no objection.
- `not-applicable` — PR doesn't touch a Mintlify docs project → no objection.
- `unavailable` / `error` — couldn't verify (no checkout / no Node / timeout) →
  no veto **unless** `GC_MPR_DOCS_RENDER_STRICT=1`.
- `disabled` — gate switched off.

## Env knobs

| Env var | Values (default) | Effect |
|---|---|---|
| `GC_MPR_DOCS_RENDER_ENABLE` | `1`/`0` (`1`) | Master switch for the whole gate. |
| `GC_MPR_DOCS_RENDER_VETO_SCOPE` | `auto-merge-only` / `merge-classes` / `none` (`auto-merge-only`) | Which synthesis categories the deterministic PRE-action `fail` veto holds. `auto-merge-only` (**live default**, operator-blessed 2026-06-07 — `gm-xhc25`) pre-holds only `auto-merge` (no fix step) and lets synthesis keep a link-repairing `fix-merge`/`cherry-pick`, which is then re-validated **after** the fix (see "Post-fix re-validation" above) — this is what activates the self-repair flow. `merge-classes` is the conservative **rollback**: mirrors CodeQL (auto-merge + fix-merge + cherry-pick) — every broken-render merge class is pre-held for a human (the pre-hold-everything posture). `none` is **shadow mode**: the fact is still computed, recorded in `docs-render.json`, and injected into synthesis, but the deterministic veto never fires — use it to observe the gate on real PRs before letting it hold them. |
| `GC_MPR_DOCS_RENDER_REVALIDATE` | `fix-fail` / `docs-touch` / `off` (`fix-fail`) | When to re-run the precheck against the POST-FIX checkout (gm-eo3rj). `fix-fail` (default) re-validates only when the ORIGINAL precheck `fail`ed (the fix is meant to repair a broken render). `docs-touch` is the defensive superset: also re-validate a CLEAN docs `fix-merge`, so render breakage the *executor* introduces on a previously-green docs PR is caught too (costs a checkout + `mint` on every docs fix-merge). `off` skips re-validation entirely. |
| `GC_MPR_DOCS_RENDER_NOOP_GUARD` | `close` / `hold` / `off` (`close`) | The post-fix **no-op guardrail** (gm-xhc25). Runs only after a re-validation `pass` (step 3 of "Post-fix re-validation"): if the render fix left the PR with no net change vs base, merging would be a no-op. `close` (default) closes the PR with a kind, appreciative note (`closed_docs_noop` + `docs-noop.json`) — never merges an empty diff, never human-holds a no-op. `hold` detects the no-op but human-holds instead of auto-closing (softer rollback). `off` disables the check (legacy — an empty diff flows to the merge). An *indeterminate* net-change reading always human-holds, never closes (we never emit a false "empty" that would close a real PR). |
| `GC_MPR_DOCS_RENDER_STRICT` | `1`/`0` (`0`) | If `1`, an UNVERIFIED render (`unavailable`/`error`) also vetoes merge classes (fail-closed) AND holds a post-fix render that couldn't be re-verified. Default is fail-open. |
| `GC_MPR_DOCS_RENDER_ROOT` | path (auto) | Explicit docs root (rel. to checkout), skipping auto-detection of `docs.json`/`mint.json`. |
| `GC_MPR_DOCS_RENDER_CHECKS` | csv (`broken-links,validate`) | Which checks to run, in order. |
| `GC_MPR_DOCS_RENDER_ASSET_RECONCILE` | `1`/`0` (`1`) | Reconcile in-tree static-asset refs the published build serves but `mint broken-links` over-reports (see "Reflecting the published build"). `0` trusts the raw CLI verdict. |
| `GC_MPR_MINT_CMD` | str (`npx --yes mint@latest`) | The Mintlify CLI invocation. Tests point this at a fake mint. |
| `GC_MPR_MINT_VALIDATE_ARGS` | str (`--disable-openapi`) | Extra `mint validate` args. The default avoids networked OpenAPI fetches/flake; drop it to validate referenced specs. |
| `GC_MPR_MINT_BROKEN_LINKS_ARGS` | str (empty) | Extra `mint broken-links` args, e.g. `--check-external --check-anchors`. |
| `GC_MPR_DOCS_RENDER_TIMEOUT` | secs (`180`) | Per-check wall-clock cap. |

## Scope and generalization

The gate auto-activates on any repo whose checkout contains a Mintlify config
(`docs/docs.json`, repo-root `docs.json`, or the legacy `mint.json`) **and**
whose PR touches that docs tree. gascity is the first consumer; other
Mintlify-docs repos (e.g. another maintained repo) get the gate for free with
no per-repo code — just install Node in the executor.

## V1 limits / follow-ups

- **fix-merge doesn't re-validate.** ✅ **Shipped (gm-eo3rj) + live by default
  (gm-xhc25, operator-blessed 2026-06-07)** — see "Post-fix re-validation" above.
  The self-repair flow is the live default (`GC_MPR_DOCS_RENDER_VETO_SCOPE=auto-merge-only`);
  `merge-classes` is the conservative rollback. A broken-render
  `fix-merge`/`cherry-pick` flows to the fix executor and is re-checked against the
  post-fix tree; it merges only if the fix actually repaired the render, holds for
  a human otherwise, and — if the fix emptied the PR — is closed with a kind note
  by the no-op guardrail (`GC_MPR_DOCS_RENDER_NOOP_GUARD`) rather than merging
  empty or holding a no-op.
- **No machine-readable mint output.** `mint broken-links` has no `--json`, so
  the net-new delta parses human output (keyed off the non-breaking-space
  indentation mint uses — verified via `cat -A`). If a future mint changes the
  format, `tests/test-docs-render-precheck.sh` (which reproduces the real
  format with a fake mint) is the canary.
- **`mint validate` baseline is binary.** A pre-existing build break suppresses
  a head build break of any kind; it does not diff *which* validation errors are
  new. Broken-links is record-level; validate is whole-check-level.

## Tests

- `tests/test-docs-render-precheck.sh` — hermetic unit tests (fake mint + a
  local git "remote") covering every status, the true base-vs-head delta, the
  no-base changed-files fallback, validate suppression, and the parser.
- `tests/test-docs-render-gate.sh` — contract-greps `review-pr.sh`/`run-pr.sh`
  for the wiring, simulates the veto guard (scope + strict knobs, incl. the
  blessed `auto-merge-only` default and the `merge-classes` rollback), and asserts
  the run-pr human-hold routing — mirroring `tests/test-codeql-veto.sh`.
- `tests/test-docs-render-revalidate.sh` — unit-tests the post-fix decision core
  (`docs_render_should_revalidate` / `docs_render_postfix_verdict` across the
  status × scope × strict matrix, plus the `docs_render_noop_verdict` net-change ×
  guard-mode matrix) and contract-greps the run-pr.sh re-validation + no-op-guard
  wiring (3 post-fix merge sites → wrapper, hold-not-flip on a still-failing
  render, post-fix checkout of `refs/pull/N/head`, and the no-op close path).

## Incidental finding (verified against the live site, 2026-06-06)

Of the 4 links `mint broken-links` flagged in gascity's docs, live verification
against `docs.gascityhall.com` split them cleanly:

- **1 genuine 404** — `runbooks/managed-city-endpoints.md` (lines 10, 267) →
  `../../engdocs/design/beads-dolt-contract-redesign.md` renders as
  `/engdocs/design/beads-dolt-contract-redesign.md`, which **404s** on the live
  site (the target file exists in the repo but lives outside the published
  `docs/` tree). Filed as gascity bug **`ga-5ilm45`**.
- **2 false positives** — `tutorials/03-sessions.md` → `mayor-session.png` /
  `mayor-nudge.png` serve **HTTP 200** on the live site. These are `mint` CLI
  over-reports, now suppressed by asset reconciliation (above) — not bugs.

This split is *why* the gate reconciles assets: trusting the raw CLI count would
have mis-stated 2 of the 4. The content fix (`ga-5ilm45`) is gascity's, not this
pack's.
