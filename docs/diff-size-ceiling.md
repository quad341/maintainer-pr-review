# The diff size ceiling: don't spend the ensemble on a prompt no model can read (`gm-l0q35u`)

`review-pr.sh` refuses to run the three-model ensemble when the diff it fetched
is too large to review, and emits the existing terminal `skip-too-large`
decision instead. Two dimensions, both env-overridable, either one disabled by
setting it to `0`:

| Env var | Default | Effect |
|---|---|---|
| `GC_MPR_MAX_DIFF_LINES` | `20000` | Skip when `diff.patch` exceeds this many lines. `0` disables the line dimension. |
| `GC_MPR_MAX_DIFF_BYTES` | `1000000` | Skip when `diff.patch` exceeds this many bytes. Catches minified/generated blobs that are few lines and still unreviewable. `0` disables the byte dimension. |

## The hole this closes

A `skip-too-large` guard already existed (`gm-ck1a6n`) and is well tested. But it
sets `DIFF_FETCH_STATUS=too_large` **only from GitHub's error response** — HTTP
406, or the string `exceeded the maximum number of lines`. A diff that *succeeds*
was never size-checked at all.

So an oversized-but-fetchable diff went straight into `intake-input.md` and out
to all three reviewers, which then failed on it — every run, forever, because
nothing about the failure was terminal.

Measured on `gastownhall/gascity#5255` (2026-08-21):

| | |
|---|---|
| `diff.patch` | 4,099,169 bytes / 59,021 lines |
| assembled `intake-input.md` | 4,358,084 bytes |
| total runs | 190 |
| runs completing **zero** of three reviewers | 184 |
| runs in the last 24 h | 63 |

The three failures were deterministic and identical every time: `qwen` returned
`400 Client Error: Bad Request` (local llama.cpp rejecting the prompt), `claude`
returned `You've hit your session limit`, and `codex` produced 4.3 MB of stderr.

59,021 lines sailed through a guard whose own comment cites a 20,000-line
ceiling, because nothing measured the bytes we actually received.

## Why the defaults are what they are

They are measured, not guessed. Across all **4,094** run directories on this
host, scoring each run by how many of the three reviewers completed — and
counting a run **usable** at `>= 2 of 3`, since one surviving reviewer is not a
consensus:

| lines | n | usable |
|---|---|---|
| < 2.5k | 2274 | 93.9% |
| 2.5–5k | 231 | 73.2% |
| 5–7.5k | 255 | 27.8% |
| 7.5–10k | 88 | 75.0% |
| 10–15k | 61 | 75.4% |
| 15–20k | 10 | 80.0% |
| **> 20k** | **253** | **0.0%** |

| bytes | n | usable |
|---|---|---|
| < 250k | 2372 | 97.4% |
| 250–500k | 171 | 78.9% |
| 500–750k | 50 | 88.0% |
| 750k–1M | 32 | 15.6% |
| **1–1.5M** | **68** | **0.0%** |
| **1.5–2M** | **246** | **0.0%** |
| **> 2M** | **233** | **0.0%** |

The largest run that ever reached 2 of 3 was **17,434 lines / 792,699 bytes**.
Nothing above 20k lines or 1M bytes ever has, across roughly 800 attempts. Both
ceilings sit just above the observed ceiling of success, so the set we skip is
the set that cannot succeed.

**The byte ceiling is deliberately 1 MB and not 2 MB.** An earlier draft of this
change used 2,000,000, which reads like a round safe number and is not: the
1M–2M band alone is **314 runs at a 0% usable rate** — pure spend, every one of
them. `tests/test-large-diff.sh` pins the corrected default behaviourally
(`default_byte_ceiling.*`), so raising it back turns the suite red.

The line ceiling stays at 20,000 because that is also the number GitHub's diff
API documents, so the local guard and the 406 guard agree on where "too large"
starts — and because 15–20k is still 80% usable, i.e. the boundary is real.

## What the ceiling costs

Not nothing, and the number is small but worth stating plainly. Of 264
over-ceiling runs, **19 did** produce a `review-decision.json`: ten
`needs-architectural-review`, four `fix-merge`, two `defer-human`, two
`intake-only`, one `request-changes`.

Every one of those came from a run where a **single** reviewer of three
completed. That is below this pack's own consensus bar — `needs-architectural-
review` and `defer-human` are holds rather than ships, and a lone-reviewer
`fix-merge` is exactly the kind of unaccompanied verdict the ensemble exists to
avoid. Nine distinct PRs are affected in total.

If you want one of them reviewed anyway, that is what the knobs are for:

```bash
GC_MPR_MAX_DIFF_LINES=0 GC_MPR_MAX_DIFF_BYTES=0 \
  gc maintainer-pr-review review-pr --repo owner/repo --pr 5255
```

## Where the check lives, and why the placement is load-bearing

In `review-pr.sh`, immediately **after** the local-git fallback block, at the
point where `DIFF_BYTES` is recomputed — not before it.

The pre-existing `too_large` branch runs `fetch_local_git_diff` and, on success,
resets `DIFF_FETCH_STATUS` back to `ok`. A ceiling checked before that block
would therefore be **silently undone** by the fallback. Post-fallback placement
is also what covers the real `#5255` shape: a 406 from the API, then a local
fallback that succeeds and hands back the same oversized diff.
`tests/test-large-diff.sh::ceiling_after_fallback` guards exactly this ordering.

On breach the check sets `DIFF_FETCH_STATUS=too_large` and lets the existing,
already-tested terminal path at `review-pr.sh` handle it. **No new outcome type
and no new publish path** — `publish-review.sh` already accepts `skip-too-large`
as a no-op.

## What this does NOT fix

`#5255` has **no order-queue entry at all**, which is why its terminal state was
never recorded even on the two runs that did write a decision. That is a
different mechanism — `order-queue-state.json` is written only by
`process_one()` in `order-review-queue.py`, so any review that runs by another
path leaves no entry, and `first_due_pr` treated an absent entry as a new PR and
re-queued it forever.

That half is now fixed by `gm-ct9y7f`: a real tick adopts a completed
out-of-band verdict off disk instead of re-reviewing it. Note it does **not**
rescue `#5255` itself — an over-ceiling run records `phase=skipped` with
`category=skip-too-large`, which adoption deliberately refuses (it is not a
verdict an ensemble produced), so such a PR stays due until a tick dispatches it
and `process_one` records the skip properly. See
[`out-of-band-adoption.md`](out-of-band-adoption.md).

This change stops the **ensemble spend**. `gm-ct9y7f` stops the **re-pick**.
