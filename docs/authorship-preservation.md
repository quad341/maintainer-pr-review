# Authorship preservation (gm-b2hf31 phase 3b)

When mpr lands a fix-merge or cherry-pick, it touches the contributor's
branch — a base merge, a model-applied fix, sometimes a templated commit. The
contributor must stay the author of what lands on the default branch; the
maintainer's mechanical work folds silently. This is **rule 4** of the stack
proposal (operator-confirmed 2026-05-17):

> **Preserve base authorship.** The original contributor stays the commit
> author. Maintainer touch-ups (rebase, lint fix, conflict resolve) do not add
> `Co-Authored-By` trailers — they fold silently.

Phase 3b makes that hold in two layers — **prevention** at commit time and
**detection** at publish time — and documents the audit behind both.

## The audit

### Per-repo merge method

`scripts/repo-policy.py` is the source of truth for how each repo merges:

| repo                         | merge_method | auto-merge | maintained |
| ---------------------------- | ------------ | ---------- | ---------- |
| `gastownhall/gascity`        | squash       | yes        | yes        |
| `OakfernStudios/OFClient`  | squash       | yes        | yes        |
| `gastownhall/beads`          | squash       | no         | no (contributor) |
| _default (unknown repo)_     | squash       | no         | no         |

**Every repo squashes.** No repo uses `merge` or `rebase` as its merge method.
That matters because the landed-authorship semantics differ sharply by method
(see below), and it means the "a maintainer commit lands on main verbatim,
authored by the maintainer" failure does **not** occur today. It would only
reappear if a repo were added with `merge_method` of `merge` or `rebase` — so
the detection layer is method-aware and flags those for manual review rather
than asserting squash semantics against them.

> **One route deliberately does not squash.** The cherry-pick route
> (`commands/cherry-pick-pr.sh`, `gm-ubcxn`) pins `merge_method=merge` and
> refuses to run under any other method. That is not an exception to this
> section — it is this section applied. Live probes (2026-07-27) established
> that a **squash takes its author from the PR creator, not from the commits**,
> so when *we* are the PR creator — which is the whole shape of that route — a
> squash re-attributes the contributor's entire change to us. `merge` is the
> only method that preserves their authorship there. See
> [cherry-pick-route.md](cherry-pick-route.md).

### How GitHub attributes a squash commit

Confirmed against GitHub's documented behavior:

- The **author** of the squash commit is the **pull-request creator**.
- Every *other* distinct identity among the squashed commits is added as a
  `Co-Authored-By` trailer — and that aggregation draws from BOTH the **author**
  and the **committer** of each commit, **not the author alone**.
- The committer of the squash commit itself (the merging app) is dropped — but
  the committers of the *individual squashed commits* are **not**: they feed the
  co-author list above.

So contributor authorship is preserved *by construction* on a squash merge —
**as long as the contributor is the only distinct identity (author *and*
committer) across the PR's commits.** The moment a second identity appears — a
maintainer-authored fix commit, *or a contributor-authored commit that mpr
merely re-committed (committer = maintainer)* — GitHub adds it as a co-author on
the landed commit. That is the rule-4 break this work closes.

### What the audit found wrong

**Phase 3b (initial)** set `GIT_AUTHOR_*` to the contributor in the fix-executor
subshell but left `GIT_COMMITTER_*` at the top-level **maintainer** default, on
the (wrong) assumption that "the squash discards the committer." It does not.
**`gm-v2icm`:** `gastownhall/gascity` #2902 (holloway-kry) and #3055
(thornbury-oss) both landed `Co-Authored-By: quad341` on the contributor's squash
commit — purely via the **committer** of an mpr fix/rebase commit (e.g. #3055
fix commit `232df435`: author = *Nadia Kessler* ✓, committer = *quad341* ✗, clean
message). Three paths shared the leak: the fix executor and the two rebase paths
(rebase-against-base and the stack `--onto` rebase) all replay/commit on the
contributor branch at `GIT_COMMITTER_*` = maintainer, then force-push.

## The fix

### Prevention — author AND committer as the contributor

`scripts/contributor-identity-lib.sh::export_contributor_identity` captures the
contributor's identity from their branch tip (HEAD, post-`gh pr checkout`) and
exports **all four** `GIT_AUTHOR_*` / `GIT_COMMITTER_*` for the duration of the
subshell:

```sh
export_contributor_identity() {
  local n e
  n="$(git log -1 --format='%an' HEAD 2>/dev/null || true)"
  e="$(git log -1 --format='%ae' HEAD 2>/dev/null || true)"
  export GIT_AUTHOR_NAME="${n:-${AUTHOR_LOGIN:-contributor}}"
  export GIT_AUTHOR_EMAIL="${e:-${AUTHOR_EMAIL:-contributor@users.noreply.github.com}}"
  export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"     # the load-bearing half (gm-v2icm)
  export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
}
```

It is called in **all three** contributor-branch subshells in `run-pr.sh` — the
fix executor, `attempt_rebase_against_base`, and the stack `--onto` rebase —
after the checkout and before any merge/rebase/commit. Now every commit mpr
makes has a **single identity** (the contributor) for both author and committer,
so the squash has nothing maintainer to co-author. The maintainer's involvement
is still recorded in the run-dir artifacts and the fix commit message; rule 4
wins on the *landed* commit. The explicit `Co-Authored-By` trailer is gone from
both `run-pr.sh` and `fix-executor-prompt.txt`.

The contributor keeps authorship *outright* — the strongest form of credit —
which is why dropping the trailer does not weaken attribution.

### Detection — verify the landed commit (`publish-review.sh`)

`scripts/authorship-check.sh` provides `check_landed_authorship`, called from
`publish-review.sh` right after a successful **immediate** merge. It fetches
the commit GitHub actually produced (`gh pr view --json mergeCommit`, then
`gh api .../commits/<sha>`), reads its GitHub-attributed author and any
`Co-Authored-By` trailers, and emits a verdict:

| verdict           | meaning |
| ----------------- | ------- |
| `preserved`       | landed author is the PR creator; maintainer absent |
| `violated`        | maintainer is the landed author **or** a co-author (rule-4 break) |
| `author_mismatch` | landed author is neither the PR creator nor the maintainer |
| `deferred`        | no merge commit yet (e.g. GitHub auto-merge still queued) |
| `skipped_method`  | `merge_method` is not squash — semantics differ, verify manually |
| `error`           | the merge commit could not be fetched |

For a **merge** commit the squash question above is meaningless, so
`check_landed_authorship` answers `skipped_method`. The cherry-pick route needs
a different question asked — *did their commit reach the base branch with its
author field intact?* — which
`scripts/authorship-check.sh::check_cherry_pick_landed_authorship` answers:

| verdict                     | meaning |
| --------------------------- | ------- |
| `preserved_cherry_pick`     | their commit is an ancestor of the base branch, author intact |
| `violated_author_rewritten` | it landed under a different author — contribution-graph credit likely lost. **Do not rewrite the email to compensate**; that makes the loss permanent |
| `violated_not_ancestor`     | it is not reachable from the base branch — the merge did not land what we think |
| `unknown` / `error`         | the lookup returned nothing usable |

Unlike its squash sibling this one is **not** purely advisory: the route uses it
to decide whether to close the contributor's PR, and anything other than
`preserved_cherry_pick` leaves their PR open.

On `violated`, `publish-review.sh` alerts on two channels — `notify-fanout`
(desktop/Discord/ntfy) and mail to the mayor — exactly like the stuck-merge
surfacing, so a leak is caught for fix-forward. The verdict is written to
`<run-dir>/authorship-check.json` and threaded into `publish-result.json` as
`authorship_verdict`.

Detection is **advisory, not a gate**: a squash commit only exists *after* the
merge, so the check cannot block. Prevention is the guarantee; detection is the
safety net and the audit trail. The same insertion point covers the stack
walker — `stack-publish.sh` merges each member through `publish-review.sh`, so
every stacked merge is checked too.

## Known limits

- **Auto-merge-queued PRs are `deferred`.** When CI is still pending,
  `publish-review.sh` enables GitHub native auto-merge and the commit doesn't
  exist at publish time, so the check records `deferred`. The PR lands later,
  unchecked. A periodic post-merge sweep (an order that re-checks recently
  merged PRs) would close this gap; deferred to a follow-up rather than built
  in 3b.
- **Non-squash repos are `skipped_method`.** There are none today. If one is
  added, the check flags it for manual review instead of asserting squash
  semantics — the prevention layer (contributor-authored commits) is still
  correct for a `merge`/`rebase` repo, but the landed-commit assertion would
  need method-specific logic first. The cherry-pick route is the one non-squash
  merge mpr performs, and it is **not** covered by this gap: it calls
  `check_cherry_pick_landed_authorship` instead, which asserts the property that
  actually applies to a merge commit.
- **Co-author matching is a substring match** on the maintainer login within
  the trailer lines (the login appears in GitHub noreply emails). Acceptable
  for an advisory check; a contributor whose name literally contains the
  maintainer login could in theory false-positive.

## An open question (substantive fixes)

Rule 4 lists *mechanical* touch-ups — rebase, lint, conflict-resolve — as the
things that fold silently, and 3b folds the maintainer for **all** fix-executor
commits, including substantive code fixes. In some maintainer cultures a
substantive fix earns an honest maintainer co-authorship. We implement
rule-4-literal (contributor as sole author) because it is operator-confirmed
and already promised in the synthesis prompt, and because the pack's north
star deprioritizes maintainer ego in favour of contributor credit and
velocity. The choice is reversible: re-add a `Co-Authored-By: <maintainer>`
trailer in the fix-executor's substantive-commit path if the operator prefers
honest co-authorship there.

## Files

- `scripts/contributor-identity-lib.sh` — `export_contributor_identity`: pins
  **author and committer** to the contributor (gm-v2icm)
- `scripts/authorship-check.sh` — `check_landed_authorship` verdict helper, plus
  `check_cherry_pick_landed_authorship` for the one route that merges rather
  than squashes (gm-ubcxn)
- `scripts/cherry-pick-lib.sh` / `scripts/maintainer-identity-lib.sh` — the
  cherry-pick route's guards and the deliberate inverse of
  `export_contributor_identity`; see [cherry-pick-route.md](cherry-pick-route.md)
- `commands/run-pr.sh` — calls `export_contributor_identity` in all three
  contributor-branch subshells (fix executor + both rebase paths)
- `scripts/fix-executor-prompt.txt` — no `Co-Authored-By` instruction
- `commands/publish-review.sh` — runs the check after a merge; alerts on
  `violated`; records `authorship_verdict` in `publish-result.json`
- `tests/test-authorship-check.sh` — detection: 16 assertions across 8 scenarios
- `tests/test-contributor-identity.sh` — prevention: author+committer pinning
