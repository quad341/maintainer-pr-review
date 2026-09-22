# Released versions only

> "we should *never* upgrade to anything other than a released version. unless
> there's a very good reason which I am unsure exists, we should not be
> upgrading unless it's the next released version. we run main. that's our
> problem. for the love of god don't inflict that on others"
>
> — operator, 2026-08-04, on `gastownhall/gascity#4920`

Bead: `gm-mkijn`.

## The rule

Bump dependencies only to **tagged releases**, and prefer the **next** release
over a jump.

If the fix you need exists only on an upstream `main`, the correct move is to
**get a release cut upstream** — not to pseudo-version around it. Anyone
planning that work should treat "get upstream to tag a release" as a required
step, not an optional nicety.

## Why it matters, and why it is not pedantry

Several of our repos — `gascity` foremost — are **public Go modules other people
depend on**. A pseudo-version in `go.mod` propagates to every downstream
consumer, who then transitively pins an untagged upstream commit they never
chose and cannot reason about.

We accept main-tracking risk for ourselves deliberately. Exporting it to others
is a different act. That distinction is the whole rule.

## What triggered it

`gastownhall/gascity#4920` bumped:

```
github.com/steveyegge/beads v1.1.0
  ->  github.com/steveyegge/beads v1.1.1-0.20260802141721-eada50a0290b
```

and pulled `golang.org/x/net v0.54.0 -> v0.56.0`.

**The PR's goal was legitimate and is work we actually want.** `eada50a0290b`
was the same commit as the fleet's deployed `bd`, so the bump was an attempt to
make gascity's vendored beads agree with the `bd` we actually run — i.e. an
attempt at `ga-drlztz`'s co-upgradeability problem, which blocks a measured 159x
fix from reaching `gc` (`ga-3xnm74`). Right problem, disallowed mechanism.

So the path for `ga-drlztz` is narrower than it looked: co-upgradeability must be
achieved by cutting a **beads release** that contains what `gc` needs, then
bumping gascity to that tag.

Also in #4920, and separable from the version question: it dropped gc's
`.trivyignore` waivers for six `x/net` CVEs on the grounds that `go.mod` had moved
past `x/net v0.55.0`. That justification **depends on the disallowed bump** —
revert the bump and those waivers must stay, or the container scan starts failing
on a claim that is no longer true.

The PR is now closed. Nothing to revert; this is a prevention story.

## Enforcement

| Surface | What it does |
|---|---|
| [`scripts/pseudo-version-lib.sh`](../scripts/pseudo-version-lib.sh) | Pure, sourceable predicates. No side effects on source. |
| [`commands/dep-version-check.sh`](../commands/dep-version-check.sh) | The runnable check → `gc maintainer-pr-review dep-version-check`. |
| [`tests/test-pseudo-version.sh`](../tests/test-pseudo-version.sh) | 36 assertions, including the #4920 form-3 regression. |
| `released-versions-only` fragment | The prose rule, injected into every rig's `builder` and `reviewer` prompts. |

```bash
# what your change ADDS (hermetic: no network, no `go` binary needed)
gc maintainer-pr-review dep-version-check --base=origin/main

# audit a whole go.mod, and say which offenders have a release available
gc maintainer-pr-review dep-version-check --all --check-releases
```

Exit `0` = clear, `1` = at least one `[BLOCK]`, `2` = usage error — matching
`pre-pr-check.sh`.

## Three things that make this harder than a grep

### 1. The obvious regex misses the case that produced the rule

Go writes three pseudo-version forms, depending on what the base version was:

| Base | Form |
|---|---|
| none | `v0.0.0-20191202100458-e7afc7fbc510` |
| a prerelease | `v1.2.3-pre.0.20260802141721-eada50a0290b` |
| **a release** | `v1.1.1-0.20260802141721-eada50a0290b` |

Only the first matches the pattern people reach for first,
`vX.Y.Z-<14 digits>-<12 hex>`. Forms 2 and 3 put a `.` before the timestamp, not
a `-`.

**#4920 was form 3.** A guard built the obvious way would not have caught the
very PR that caused the rule to be written.

`IS_PSEUDO_VERSION_RE` is therefore transcribed **verbatim** from
`golang.org/x/mod/module/pseudo.go`, with Go's `\d` rewritten as `[0-9]` for
POSIX ERE. Do not simplify it. If it must change, change it to whatever `x/mod`
says — not to something that reads nicer. A hand-rolled attempt during this
work undercounted gascity at 32 total / 1 direct; the authoritative pattern
finds 43 / 3.

### 2. Indirect requirements are not governed

When this was written, gascity's `go.mod` carried **43 pseudo-versions and 40
were `// indirect`** — written by the module graph, not chosen by us, and not
fixable without upstream cutting releases.

A guard that reports all 43 is a guard that gets switched off within a week.
Only **direct** requirements are reported.

### 3. Some modules can never satisfy the rule

`github.com/google/shlex` has never tagged a release. A pseudo-version is the
only form that exists for it, so "bump to a released version" is *unsatisfiable*
rather than *violated*.

`--check-releases` separates this class, reporting it as `[WARN]` with the
reason, instead of crying wolf on a dependency nobody can fix. Do not "fix" one
of these by pinning something else.

## Diff scope is the default on purpose

A pseudo-version already in `go.mod` is a backlog item, not the current change's
fault. Blocking an unrelated PR on pre-existing debt is exactly how a guard earns
a reputation for noise. The default scope is what the diff **adds**; `--all` is
for a deliberate cleanup pass.

## Known state at authoring (2026-08-04)

`gascity` `go.mod`, direct requirements:

| Module | Version | Status |
|---|---|---|
| `github.com/gastownhall/gascity-packs` | `v0.3.1-0.20260617013242-33d3a430a67d` | **violation** — `v0.4.0` is released; our own org repo |
| `github.com/gorilla/websocket` | `v1.5.4-0.20250319132907-e064f32e3674` | **violation** — ahead of release `v1.5.3` |
| `github.com/google/shlex` | `v0.0.0-20191202100458-e7afc7fbc510` | exempt — never tagged a release |

Fixing the two violations is rig-side work, filed separately for
`gascity/builder`.

## Portability note

This fleet's `grep` is `ugrep`, which parses a leading `-` in a pattern as an
option. Every `grep` in the library uses `-- "$pattern"`, and the hot predicate
uses bash's own `[[ =~ ]]` rather than `grep` at all.
