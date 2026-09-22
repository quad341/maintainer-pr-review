# The per-PR denylist: seeing it, and why each entry is there (`ga-nosd7s`)

`denied-prs.txt` is a manual, per-PR "never touch this" list — for skips that
fit no other rule: author scope, a draft, a repo-policy call, a cost-control
stopgap. `queued_prs()` checks it before a PR ever enters the sweep:

```python
if is_pr_denied(repo, pr["number"]):
    continue
```

That `continue` used to be the entire trace. Nothing else in the system said a
PR was held back, or why — the only record was a comment in the file itself,
invisible to anything that didn't go read it by hand.

## This is not the dead-letter queue

A denied PR and a dead-lettered PR both stop appearing in the sweep, and it is
easy to conflate them. They are not the same mechanism, and this command does
not report on or touch the other one (see `gc maintainer-pr-review
dead-letters`):

| | denied | dead-lettered |
|---|---|---|
| cause | a human wrote an entry in `denied-prs.txt` | the queue **tried** the PR and failed 5 times on the same head |
| attempt made? | never | yes, repeatedly |
| where it's checked | `queued_prs()`, before the PR is even annotated | `first_due_pr()` / `rederive_due()`, against queue state |
| clears itself when | a human edits the file | the head SHA changes |
| recoverable via a command? | no — edit the file | yes — `dead-letters --recover` |

`ga-y3g5d7` (the design doc this follow-up was split from) is explicit that a
denial must not be folded into `too_large` or any other `fail_cause` — it is
cost/scope control, not a verdict about a review attempt, and synthesizing a
fake attempt/dead-letter entry for something that was never attempted would
blur a distinction the dead-letter machinery depends on being clean.

## Usage

```bash
gc maintainer-pr-review denied-prs          # list, with each reason
gc maintainer-pr-review denied-prs --json   # machine-readable
```

Read-only. There is no `--recover`, `--add`, or `--remove` — the file is
edited by hand, deliberately: a denial is a decision a human made, and
automating its removal was explicitly out of scope for this bead.

## Where the reason comes from

Every entry already in the file, as of this writing, carries a multi-line
human-written comment directly above its line — author, date, and often an
"undo when X" condition. Rather than requiring a new structured field (which
would mean rewriting every existing entry to match), the reason is parsed
out of that existing, already-universal convention: the contiguous run of
`#` lines immediately above an entry, trimmed to start at whichever line
first mentions that entry's own `owner/repo#N`. A generic file header never
repeats a specific PR ref, so it is never misattributed as somebody's reason.

If no line in the block mentions the entry, the reason is `None` — never
guessed. The same applies to an entry supplied via the
`MAINTAINER_PR_REVIEW_DENY_PRS` env override, which carries no file comment at
all.

## Also: the sweep itself is no longer silent

Every ordinary tick that skips at least one denied PR now writes one stderr
line naming the count and PR numbers (mirroring the existing stale-backlog
line just above it in `queued_prs()`), pointing at this command for the
reasons. A tick that denies nothing stays silent, as before.
