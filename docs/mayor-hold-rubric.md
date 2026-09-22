# Mayor hold disposition rubric (gm-n5tp9p, piece 3)

> Operator, 2026-09-10 (mayor docket, while ruling on the #6217 hold
> gm-k65sai): approved taking this rubric out of DRAFT, so the MAY-RULE
> classes are live authority for mayor. Piece 1 (`commands/run-pr.sh`,
> `escalate_to_human_hold` / `handle_skip_too_large`) already routes holds to
> mayor and cites this file by this exact path; piece 2
> (`scripts/obe-hold-sweep.py`) already auto-closes holds whose PR resolved
> upstream before mayor ever needs to look. This file is the third leg: what
> mayor is trusted to decide alone, once a hold is actually looked at.

## Why this exists

Operator, 2026-09-01: the human-hold queue was 114 PRs deep and not moving.
Not every hold needs the operator personally — most are mechanical or
low-stakes — but *silently* letting mayor rule on everything would trade a
slow queue for an unaudited one. This rubric is the line: narrow enough that
a wrong call is cheap to notice and reverse, logged clearly enough that it
always is noticed.

**Default when a hold doesn't clearly match a MAY-RULE class below: treat it
as ALWAYS OPERATOR.** The cost of an unnecessary operator ping is small; the
cost of mayor quietly ruling on something it shouldn't have is not.

## MAYOR MAY RULE

Mayor may decide these classes alone, subject to the audit trail below on
every ruling.

1. **`ambiguous-needs-discussion` where the recorded blast radius is
   zero/local.** This is the reason code `mpr_escalate_to_mayor` writes for
   synthesis-flagged ambiguity (see
   [`docs/ambiguity-escalation.md`](ambiguity-escalation.md)). "Blast
   radius" means what synthesis already recorded about the change's reach —
   if the run dir's `review-decision.json` / synthesis output describes the
   change as self-contained (no public API, no cross-cutting effect), mayor
   may resolve the ambiguity directly instead of relaying to the operator.
   Anything synthesis flagged as reaching beyond the local change is
   ALWAYS OPERATOR by the blast-radius carve-out below, regardless of this
   item.

2. **CI-mechanical.** A rerun, or a comment asking the contributor to
   rebase — not a judgment call about the PR's content, just unsticking a
   mechanical blocker. Distinct from an *our-own* CI-red hold, which
   `escalate_to_human_hold` already routes to `$rig/builder`, never to
   mayor at all (`commands/run-pr.sh` ~line 2977) — that class doesn't reach
   this rubric because it never reaches mayor.

3. **`push-denied`, classified FIX-IS-BAD.** When a push denial is
   classified as the *fix itself* being wrong (as opposed to a permissions
   or plumbing denial — see the `push-denied` classification around
   `commands/run-pr.sh:4426`), mayor may route a follow-up fix bead or
   publish `request-changes` directly.

4. **`skip-too-large`, after manual summary review, when the diff is
   under ~3k lines of real code.** Note this is a *different* number from
   the ensemble's own size ceiling
   (`GC_MPR_MAX_DIFF_LINES`, default 20000 — see
   [`docs/diff-size-ceiling.md`](diff-size-ceiling.md)): a diff can fail
   that ceiling and still be mostly vendored/generated/lockfile noise
   underneath. Mayor may personally skim the run dir's diff, and if the
   *real* (non-generated) change is under ~3k lines, rule on it directly
   instead of leaving it parked. If mayor can't tell what's generated noise
   and what isn't from a skim, that's a sign to fall through to ALWAYS
   OPERATOR, not to guess.

## ALWAYS OPERATOR

Never a mayor call, regardless of how small or mechanical it looks in the
moment.

1. **CodeQL / security policy, and any undeferral of a prior security
   decision.** See [`docs/codeql-veto-scope.md`](codeql-veto-scope.md) for
   why an open alert alone isn't disqualifying — but the *policy* judgment
   of whether to proceed past one is never mayor's to make.
2. **Public API surface or compatibility guarantees.** Anything that
   changes what downstream consumers can rely on.
3. **Licensing or community policy.** Contributor agreements, license
   headers, code-of-conduct calls — anything that sets precedent beyond
   this one PR.
4. **Anything credential- or money-adjacent.** Secrets, auth, billing,
   infrastructure spend — no exceptions for how small the diff looks.

## Every mayor ruling, without exception

1. **A PR comment naming the disposition.** Not just an action taken
   silently — the contributor and any future reviewer should be able to
   read, on the PR itself, what was decided and (briefly) why.
2. **A closed triage bead with a work record.** The `mpr-hold-triage` bead
   piece 1 filed for this hold gets closed with a `--reason` describing
   what mayor decided and did — the same audit shape
   `scripts/obe-hold-sweep.py` already uses for its own OBE closes, just
   with mayor's judgment in the reason instead of "PR resolved upstream."
   A ruling with no closed bead did not happen, as far as the audit trail
   in [`docs/human-hold-dedup.md`](human-hold-dedup.md) and the weekly
   digest below are concerned.

## Weekly digest (piece 3b, `scripts/mayor-hold-digest.py`)

A weekly order mails the operator every `mpr-hold-triage` bead mayor closed
in the last 7 days (title, disposition reason, PR link) — the trust-ladder
audit the operator asked for ("weekly digest mail to operator listing
rulings"). It deliberately excludes `obe-hold-sweep.py`'s own auto-closes
(every one of those reasons starts with the literal prefix `OBE:`): those
are PR-resolved-itself housekeeping, not a mayor judgment call, and mixing
the two would bury the rulings this digest exists to surface inside routine
noise — the same "dead holds bury live ones" problem gm-n5tp9p opened with,
one level up.

## Open questions for the operator (do not resolve unilaterally)

- Is "~3k lines of real code" a hint or a hard ceiling? Written as
  approximate on purpose; if the operator wants a hard, env-overridable
  number here (mirroring `GC_MPR_MAX_DIFF_LINES`'s pattern), that's a small
  follow-up once this file is no longer a draft.
- Should a mayor ruling under class 1 (ambiguous, zero/local blast radius)
  require synthesis to have said so explicitly, or is mayor trusted to make
  that read from the run dir directly when synthesis didn't call it out
  either way?
- Candidate 5th MAY-RULE class: infra-failure-after-retry. `run_fix_executor`
  now retries once on a `clone_failed`/`model_failed` death before holding
  (gm-x6r19t), and a hold that still fires after that retry is labeled
  `infra-failure: ...` with exit/signal class, last phase, and stderr tail
  attached (see the bead's own evidence: PR #4812 and PR #5122 both died
  silently mid-run with zero diagnostics, and in both cases the only ruling
  mayor could make was "run it again" — the retry alone would have closed
  both without ever reaching a human). If that pattern holds up over a few
  more real occurrences, mayor may rule "retry again" or "resume the run"
  directly on this class without deep-review synthesis, the same way class
  1-4 rulings don't require it today.
