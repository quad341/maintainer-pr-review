# The cherry-pick route (`gm-ubcxn`)

How mpr lands a PR whose head branch it **cannot push to**, without losing the
contributor's authorship.

> **Try the cheaper routes first.** Three of them need no new machinery, and two
> of them are strictly better for the contributor relationship. They are at the
> bottom of this page and they are not a formality — Route 1 is what
> `gastownhall/gascity#3961` actually needed.

## The problem

GitHub does **not** grant maintainers write access to **organization-owned
forks**. It also reports `maintainerCanModify: true` on exactly those PRs, which
is why this took a while to diagnose. The result:

```
remote: Permission to Larkspur_Collective/gascity.git denied to quad341.
fatal: unable to access 'https://github.com/Larkspur_Collective/gascity.git/': ... error: 403
```

`gm-9m53s` taught mpr to detect this (`scripts/push-denial-lib.sh`) and fixed the
misleading "we'll retry the merge shortly" text — but it left those PRs with
**no way to land at all**. `#3961` and `#4695` sat reviewed, fix prepared, and
structurally unmergeable.

> **It did not stop the ensemble burn, despite claiming to** (`gm-6tmhd`). That
> check ran inside `case "$CATEGORY" in fix-merge|cherry-pick)`, and `CATEGORY`
> is synthesis *output* — so the full four-model pass had already been spent
> before it fired. `#3961` ran two complete ensembles on the identical head
> `07905067c8`, 57 minutes apart. The gate that actually prevents this lives at
> intake: [`docs/org-fork-intake-gate.md`](org-fork-intake-gate.md).

Before this route, `cherry-pick` was an **alias for fix-merge** everywhere in the
pack (`run-pr.sh`'s `fix-merge|cherry-pick)` branch, `publish-review.sh`'s
matching pairs, and its header: *"cherry-pick -> approve + (maybe) merge (V1:
treated as fix-merge variant)"*). Selecting it relabelled the run and pushed to
the same fork and 403'd again.

**`git fetch refs/pull/N/head` is read-only and works on an org-owned fork.**
That single fact is what makes this route possible.

## The constraint that shaped everything

Measured, not assumed — four probe PRs on `quad341/gascity`, 2026-07-27:

| probe | branch                                        | merge method | landed author   |
| ----- | --------------------------------------------- | ------------ | --------------- |
| 1     | ONE commit, contributor is author + committer | squash       | **quad341**     |
| 2     | two commits, both contributor                 | squash       | **quad341**     |
| 3     | contributor commit + maintainer commit        | squash       | **quad341**     |
| 4     | one contributor commit                        | **merge**    | **CONTRIBUTOR** |

**A squash merge takes its author from the PR creator, not from the commits.**
Probe 1 is the decisive one: we touched nothing, every identity field on the
branch was the contributor's, and the landed commit was still authored by
quad341 with the contributor demoted to `Co-authored-by`.

So the obvious shape of this route — *we open a PR from a branch we own, the
repo squashes it* — **destroys contributor authorship by construction**.
Operator constraint, 2026-07-27: *"we CANNOT lose the contributor's
authorship."*

`merge_method=merge` preserves it outright (probe 4: author **and** committer on
the landed commit are the contributor; only the merge bubble is ours). Rebase
merge — the textbook answer — is unavailable: `gastownhall/gascity` has
`allow_rebase_merge=false` and we are not admin.

And `scripts/repo-policy.py` returns `merge_method: "squash"` for **every** repo,
including the default. The wrong behavior is therefore always one plausible
refactor away, which is why the method here is a pinned constant and not a
policy lookup, and why refusing a squash is the most heavily tested thing in the
feature.

## What lands

```
*   Merge pull request #NNNN from mpr/pr-3961-cherry-pick   [maintainer]
|\
| * chore(review): maintainer follow-up for #3961          [maintainer]   <- optional
| * Shared sleep helper (#3961)                            [CONTRIBUTOR]
|/
*   (base branch)
```

Their commits are squashed into **one contributor-authored commit** on our
branch; our fix, if any, is a **separate commit under our own identity**.

That second half is a deliberate departure from rule-4-literal, which everywhere
else folds maintainer touch-ups into the contributor's commit. Rule 4 exists to
stop GitHub's **squash** aggregating the maintainer into the contributor's
landed commit (`gm-v2icm`: #2902 and #3055 both leaked `Co-Authored-By: quad341`
purely via the *committer* of an mpr fix commit). This route never squashes at
GitHub, so there is no aggregation to leak into — and `git blame` then credits
each line to whoever actually wrote it. Operator call, 2026-07-27.

## Trigger: explicit, never automatic

Taking custody of someone's work is a deliberate act, so this is a **command a
human or the mayor runs** — never a verdict the ensemble can select. The
`cherry-pick` decision string **stays an alias of fix-merge** in the taxonomy;
changing it would let the ensemble auto-select this route, which is precisely
what the spec forbids. A test asserts the alias is still there.

The push-denial hold texts now **offer** the command (with the real repo and PR
substituted) instead of gesturing at "the cherry-pick route" — but they lead with
*ask the contributor first*. Per `gm-hc2gv` the normal order is Route 3, and this
route only after roughly a week of silence.

## Usage

```bash
# Preview everything. Touches no remote, exits 0.
gc maintainer-pr-review cherry-pick-pr --repo gastownhall/gascity --pr 3961 --dry-run

# Execute (opt-in required).
GC_MPR_CHERRY_PICK_ENABLED=1 \
  gc maintainer-pr-review cherry-pick-pr --repo gastownhall/gascity --pr 3961

# With a maintainer fix as a separate, maintainer-authored commit.
GC_MPR_CHERRY_PICK_ENABLED=1 \
  gc maintainer-pr-review cherry-pick-pr --repo gastownhall/gascity --pr 3961 \
    --fix-patch /tmp/fix.patch --fix-message "chore(review): drop the ratchet by one"

# Open our PR and stop, to eyeball it before merging.
GC_MPR_CHERRY_PICK_ENABLED=1 \
  gc maintainer-pr-review cherry-pick-pr --repo gastownhall/gascity --pr 3961 --no-merge

# Once ours has merged: verify their commit landed, then close theirs.
GC_MPR_CHERRY_PICK_ENABLED=1 \
  gc maintainer-pr-review cherry-pick-pr --repo gastownhall/gascity --pr 3961 --finalize
```

`--dry-run` renders the branch, both commits with their identities, the PR body
and the artifact, and exits without touching a remote. Live runs additionally
require `GC_MPR_CHERRY_PICK_ENABLED=1` — this should not be one typo away.

### Mechanics

1. `git fetch refs/pull/N/head` — read-only, works on org-owned forks.
2. Branch `mpr/pr-<N>-cherry-pick` in the **UPSTREAM** repo, not a personal fork:
   we have `permissions.push=true` there and the ruleset protects only `main` and
   release tags. A same-repo PR also means mpr's own push preflight returns
   `available` via the `isCrossRepository` fast path, and CI runs with full
   permissions and secrets.
3. `git merge --squash` their head → **one** commit, author **and** committer the
   contributor, subject `<their title> (#N)`. The `(#N)` is what makes GitHub
   render a backlink from the landed commit to their PR.
4. Optional `--fix-patch` → a **second** commit at our identity.
5. Our PR, crediting them by handle on line 1.
6. Merge with `--merge`. **Never squash.**
7. Close theirs with a comment linking the merge and explaining the
   closed-vs-merged wording — **only after ours has actually landed**.

If checks are still pending at step 6, native auto-merge is armed with the same
method and the command returns; **their PR is left open**. Closing a
contributor's PR on the strength of a merge that has not happened is the worst
outcome this route has. Run `--finalize` once ours lands.

## The guards

| # | Guard | Where | What it prevents |
| - | ----- | ----- | ---------------- |
| **G1** | Merge method must be `merge` | preflight **and** immediately before `gh pr merge` | A squash re-attributing the contributor's entire PR to us. `repo-policy.py` says `squash` for every repo, so this is the guard that stands between the route and its own worst outcome. |
| **G2** | Their commit is authored **and** committed by them, checked by reading git back | before we push | Publishing work under the wrong name. The committer half is the one that leaked in #2902/#3055. |
| **G3** | Their commit is reachable from the base branch with its author field intact | after the merge, before closing theirs | Closing their PR when the merge did not land what we think it did. |

G3 lives in `scripts/authorship-check.sh` as
`check_cherry_pick_landed_authorship`, next to its squash-only sibling. That
sibling returns `skipped_method` for any non-squash merge — which would have made
the one route built specifically to preserve authorship the one route whose
authorship is never verified.

**G2 earned its keep on the first run.** The pack's usual
`export_contributor_identity` derives the identity from `git log -1 HEAD`, which
is correct after `gh pr checkout` — but on this route HEAD is *our* branch off
the base, so it pinned the contributor's commit to whoever last touched the base
branch. `cherry-pick-lib.sh` has an explicit-identity helper instead, and a test
asserts the HEAD-probing one is not used here.

**Never rewrite the author email.** GitHub contribution-graph credit depends on
it mapping to their account. Their own commits already satisfy this. If G3 
reports `violated_author_rewritten`, investigate — do not "fix" it by rewriting,
which makes the loss permanent.

## Try these first

### Route 0 — merge theirs unchanged, fix afterwards

If the fix is not needed for green: merge **their** PR as-is (they are the PR
creator, so a squash attributes it to them correctly) and land our fix as an
independent follow-up PR. Zero attribution risk, zero new machinery.

### Route 1 — land ours first, then merge theirs untouched

If the fix is required for green but expressible against **base** rather than
against their diff: land ours first, then merge theirs unchanged. Pure ordering.

This is exactly `gastownhall/gascity#3961` — the shared sleep helper drops the
ratchet by one so his `+1` fits.

> **Caveat.** GitHub will not re-run their checks without a push we cannot make,
> so we must verify green **ourselves**: merge their head onto the new base in a
> scratch clone and run the gates (`gate-discovery-lib.sh` already does this).
> Do not report a stale green as fresh.

### Route 3 — push the branch and ask them to retarget

Push the ready branch and ask the contributor to retarget or bless it.
**Preferred over the cherry-pick route whenever the contributor is still
active** — it is the difference between *"we finished your work with you"* and
*"we took your work"*.

## Files

- `commands/cherry-pick-pr.sh` — the route. Every mutation sits in a `do_*`
  function past an explicit `DRY_RUN` guard.
- `scripts/cherry-pick-lib.sh` — G1/G2/G3 verdicts, branch/subject naming, the
  PR body and close comment, the explicit-identity helper. Pure; no git, no
  network.
- `scripts/maintainer-identity-lib.sh` — `export_maintainer_identity`, the exact
  inverse of `contributor-identity-lib.sh`, for our own fix commit.
- `scripts/authorship-check.sh` — `check_cherry_pick_landed_authorship` (G3).
- `scripts/push-denial-lib.sh` — `mpr_cherry_pick_offer`; the two PERMANENT hold
  texts now name a runnable command.
- `tests/test-cherry-pick-route.sh` — guards, identity scoping, contributor text,
  and a mocked end-to-end dry run. No network.

## Known limits (V1)

- **The maintainer fix arrives as `--fix-patch`, not from the fix executor.** On
  the org-fork path the preflight skips the fix executor entirely
  (`push-denial-lib.sh`), so there is no prepared fix commit to reuse — and
  `#3961`, the live case, needs no fix on his branch at all. Re-entering the
  executor here would double the blast radius for a case that does not need it.
  A fix-executor-integrated variant is V2.
- **A conflicting branch stops the route.** If their work does not apply to the
  current base, the command refuses rather than resolving someone else's conflict
  inside a route that takes custody of the result. Ask them to rebase (Route 3).
- **`--finalize` is manual.** When auto-merge is armed, someone has to come back
  and run it. A queue-driven finalizer would close this; it is not built.
