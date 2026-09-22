# maintainer-pr-review tests

Smoke tests for the silencer (`publish-review.sh`) and the CI-gated merge action (`scripts/ci-gate-lib.sh`).

## Running

```bash
bash packs/maintainer-pr-review/tests/run-all.sh
```

Each test file is self-contained and can also be run directly:

```bash
bash packs/maintainer-pr-review/tests/test-publish-silencer.sh
bash packs/maintainer-pr-review/tests/test-ci-gate.sh
```

## Test design

`lib/fake-gh.sh` is a minimal `gh` shim driven by env vars. Tests put it on `PATH` as `gh` and assert based on:

- Exit status of the script under test
- Contents of `publish-result.json` (for silencer) or the test's `_branch.txt` stub recorder (for CI gate)
- The fake gh invocation log (`$FAKE_GH_LOG`) — useful for "did the script try to publish?"

CI-gate tests source `scripts/ci-gate-lib.sh` directly and stub `publish`/`escalate_to_human_hold` as bash functions that record which branch was taken. This avoids running the full orchestrator.

`fixtures/run-dir/` is the minimum run directory `publish-review.sh` will accept — `metadata.json`, `repo-policy.json`, `review-decision.json`, `gh-review-body.md`, `ensemble-status.json`. Tests copy it to a fresh tmpdir and mutate the fields they care about.

### Temp directories: use `lib/tmp.sh`, never bare `mktemp -d`

```bash
source "$TEST_DIR/lib/tmp.sh"
run_dir="$(mpr_test_tmpdir rundir)"   # instead of  mktemp -d
log="$(mpr_test_tmpfile ghlog)"       # instead of  mktemp
```

Both mint inside one per-script root (`$MPR_TEST_TMPROOT`, named `mpr-test.XXXXXX`)
that is removed by a single `EXIT` trap, so nothing needs its own cleanup. Pass a
label — anything that ever escapes cleanup is then greppable back to the site that
made it. To inspect fixtures after a failure:

```bash
MPR_TEST_KEEP_TMP=1 bash tests/test-ci-gate.sh   # keeps the root, prints its path
```

`tests/test-tmp-hygiene.sh` enforces this. It grandfathers the legacy files that
still use the bare form but were measured not leaking; that list is a ratchet
(a new bare `mktemp -d` fails, and so does a stale entry) so it can only shrink.

## What's covered

| Concern | Test |
|---|---|
| publish-review skips publishing to MERGED PRs | `test-publish-silencer.sh::test_silencer_merged` |
| publish-review skips publishing to CLOSED PRs | `test-publish-silencer.sh::test_silencer_closed` |
| publish-review proceeds when state=OPEN | `test-publish-silencer.sh::test_open_proceeds` |
| `--no-merge` short-circuits the CI gate | `test-ci-gate.sh::test_no_merge_flag` |
| `auto_merge_enabled=false` short-circuits the gate | `test-ci-gate.sh::test_auto_merge_disabled` |
| Non-merge category short-circuits the gate | `test-ci-gate.sh::test_non_merge_category` |
| CI green publishes | `test-ci-gate.sh::test_green_publishes` |
| No checks publishes | `test-ci-gate.sh::test_no_checks_publishes` |
| CI failing without pre-classification → escalate | `test-ci-gate.sh::test_failing_without_preclassification` |
| CI failing pre-classified, no runs to rerun → escalate | `test-ci-gate.sh::test_failing_preclassified_no_runs_to_rerun` |
| CI failing pre-classified, rerun → green → publish | `test-ci-gate.sh::test_failing_preclassified_rerun_then_green` |
| CI failing pre-classified, rerun → still red → escalate | `test-ci-gate.sh::test_failing_preclassified_rerun_still_red` |
| CI pending → settles green → publish | `test-ci-gate.sh::test_pending_then_green` |
| CI pending persists past timeout → escalate | `test-ci-gate.sh::test_pending_persists_escalates` |
| Executor pushes use `--force-with-lease` (deterministic-push fix) | `test-rebase-resolve.sh::test_executor_push_uses_force_with_lease` |
| No bare `--force` push anywhere in run-pr.sh | `test-rebase-resolve.sh::test_push_never_bare_force` |
| Rebase force-push uses `--force-with-lease` | `test-rebase-resolve.sh::test_rebase_push_uses_force_with_lease` |
| Plain push rejected, force-with-lease lands a rebase (integration) | `test-rebase-resolve.sh::test_force_with_lease_lands_rebase_plain_rejected` |
| Trivial conflict: identical hunk → take one | `test-rebase-resolve.sh::test_resolve_identical_takes_one`, `::test_git_identical_take_one` |
| Trivial conflict: one-side-empty → take non-empty | `test-rebase-resolve.sh::test_resolve_one_side_empty_takes_nonempty`, `::test_git_one_side_empty_resolves` |
| Trivial conflict: disjoint additions → keep both | `test-rebase-resolve.sh::test_git_disjoint_keepboth_source` |
| Trivial conflict: both add tests → keep both | `test-rebase-resolve.sh::test_resolve_both_add_kept_when_allowed`, `::test_git_both_add_tests_keepboth` |
| Both-add in source code → refuse (route, don't guess) | `test-rebase-resolve.sh::test_resolve_both_add_refused_when_not_allowed` |
| Real semantic conflict → refuse, abort, route (bead, no push, no comment) | `test-rebase-resolve.sh::test_git_real_conflict_refused`, `::test_rebase_real_conflict_routes_no_push_no_comment` |
| Structural conflict (delete/modify) → refuse + route | `test-rebase-resolve.sh::test_git_delete_modify_refused` |
| Additive-file path classification (tests/docs/fixtures vs source) | `test-rebase-resolve.sh::test_additive_path_classification` |
| Malformed conflict markers → refuse | `test-rebase-resolve.sh::test_resolve_malformed_markers_refused` |
| fix-executor no-op: `## Status: partial` (publish-only / CI-rerun plan) counts as success, not a false human-hold (gm-5r2s) | `test-fix-executor-noop-status.sh::accept_set_is_applied_or_partial`, `::policy.partial_is_success` |
| fix-executor no-op: `## Status: plan_complete_no_edits` (plan is entirely off-repo/maintainer-side, verified ready) counts as success on its own exit code, not folded into "applied" and not a false human-hold (gm-31onxy) | `test-fix-executor-noop-status.sh::plan_complete_no_edits_predicate_present`, `::plan_complete_no_edits_ordered_before_exit3`, `::exit9_maps_plan_complete_no_edits_return0`, `::exit9_never_reports_applied`, `::policy.plan_complete_no_edits_is_success` |
| fix-executor no-op: a real abort (`aborted`/`error`/empty/garbled) still fails | `test-fix-executor-noop-status.sh::policy.aborted_is_failure`, `::policy.garbled_is_failure` |
| fix-executor no-op: success only when nothing is staged + conflict/model-failure guards precede it | `test-fix-executor-noop-status.sh::noop_inside_cached_quiet_then_exit3`, `::conflict_guard_before_noop` |
| fix-executor `## Status` parser: own-line value, case-fold, section-bleed, blanks | `test-fix-executor-noop-status.sh::parse.*` |
| `rebase-resolve-lib.sh` carries no bash-only construct and no local named after a zsh special parameter | `test-shell-portability.sh::test_static_no_bashisms` |
| …and the static scanner actually fires on the known-bad pre-fix code (guards against a scanner that silently passes everything) | `test-shell-portability.sh::test_static_scanner_has_teeth` |
| Conflict classification is IDENTICAL under bash and zsh, and correct under zsh | `test-shell-portability.sh::test_zsh_parity` |
| A zsh caller survives the call instead of being torn down mid-run (crn-k1hw fail-dead regression) | `test-shell-portability.sh::test_zsh_caller_survives_the_call` |
| Trivial conflict actually auto-resolves under a zsh caller, end-to-end against a real repo | `test-shell-portability.sh::test_zsh_end_to_end_resolution` |
| A nested git repo left in the clone is unstaged, not committed onto the contributor's PR branch (gm-g218c) | `test-nested-repo-guard.sh` §A1, §A2 |
| …including paths with spaces, non-ASCII paths, nested paths, and several at once | `test-nested-repo-guard.sh` §A4–§A7 |
| An EXISTING submodule's bump is left alone (mpr runs against repos that legitimately have submodules) | `test-nested-repo-guard.sh` §A8 |
| The guard fails CLOSED — no commit — when a gitlink cannot be unstaged | `test-nested-repo-guard.sh` §A10 |
| Both `git add -A` sites in `run-pr.sh` call the guard before their commit, scanned rather than hardcoded so a third site cannot slip past | `test-nested-repo-guard.sh` §B4 |
| …and the two wrong implementations (naive; `git rm --cached`) are rebuilt and shown to commit the poison | `test-nested-repo-guard.sh` §C1, §C2 |
| The executor's own `.claude/**` config is never published to the contributor's PR branch under the contributor's name (gm-hio4x2) | `test-agent-config-guard.sh` §A1 |
| …including the rewrite of an ALREADY-TRACKED config file, which the sibling gitlink guard's `--diff-filter=A` is structurally blind to | `test-agent-config-guard.sh` §A2 |
| …and a nested `sub/.claude/`, a staged DELETION, and a rename OUT of `.claude/` (which git's rename detection hides) | `test-agent-config-guard.sh` §A6, §A8, §A9 |
| Look-alikes are NOT refused — `.claudeignore`, `docs/claude.md`, `my.claude/`, and a plain `.claude` FILE are contributor content | `test-agent-config-guard.sh` §A7 |
| The guard is idempotent across the `gsl` loop's re-entry, and fails CLOSED — no commit — when a path cannot be unstaged | `test-agent-config-guard.sh` §A13, §A14 |
| Both `git add -A` sites call the agent-config guard before their commit, scanned rather than hardcoded so a third site cannot slip past | `test-agent-config-guard.sh` §B6, §B7 |
| …and the three wrong implementations (`--diff-filter=A`; `git rm --cached`, which DELETES the contributor's config; rename-detecting) are rebuilt and shown broken | `test-agent-config-guard.sh` §C1–§C3 |
| A run lock held only by orphaned children of a dead run is reclaimed, and the PR becomes runnable again (gm-uapvs) | `test-run-lock-orphan-reap.sh` §B |
| …taking the whole orphan TREE (a grandchild that inherited the descriptor), without ever removing the anchor file | `test-run-lock-orphan-reap.sh` §B.tree_*, §B.anchor_not_removed |
| A HEALTHY run is never reaped, however old its lock is | `test-run-lock-orphan-reap.sh` §A2, §F2 |
| Orphaned but too young / no recorded acquirer / no visible holder → refused, holder survives | `test-run-lock-orphan-reap.sh` §A3, §A4, §A1 |
| A live `run-pr` holding another PR's lock is never killed (it can only be a run for a different PR) | `test-run-lock-orphan-reap.sh` §A5 |
| The kill set comes from the /proc inode sweep, so a REUSED pid recorded in the file cannot redirect the kill onto a bystander | `test-run-lock-orphan-reap.sh` §F1 |
| Every recursive `run-pr` spawn closes the inherited lock descriptors, scanned rather than hardcoded so a third site cannot slip past | `test-run-lock-orphan-reap.sh` §E1 |
| …and `mpr_run_without_lock_fds` still runs the command when the FD vars are empty (`{EMPTY}>&-` is a fatal ambiguous redirect) | `test-run-lock-orphan-reap.sh` §C6 |
| A global concurrency slot leaked by an orphan is reclaimed instead of lowering the citywide cap forever | `test-run-lock-orphan-reap.sh` §D |
| No NEW bare `mktemp -d` in `tests/` (known-clean files grandfathered) | `test-tmp-hygiene.sh::test_no_new_bare_mktemp_d` |
| …and the grandfather list has no stale entries, so the ratchet can only shrink | `test-tmp-hygiene.sh::test_no_new_bare_mktemp_d` |
| The formerly-leaking test files leave a private `TMPDIR` completely empty | `test-tmp-hygiene.sh::test_files_leave_no_tmp_residue` |
| `lib/tmp.sh` removes its root on EXIT, and `MPR_TEST_KEEP_TMP=1` preserves it | `test-tmp-hygiene.sh::test_tmproot_removed_on_exit`, `::test_keep_tmp_preserves_root` |

### Why shell portability has its own test file

`rebase-resolve-lib.sh` is **sourced**, never executed, so its `#!/usr/bin/env bash`
shebang is inert — it runs in whatever shell the caller happens to be, which in this
fleet is routinely zsh. `zsh -n` does not catch the failure (it is a runtime
expansion fault, not a parse error), merely sourcing the file does not catch it
(it fires only on call), and when it does fire zsh tears the calling script down
*with exit status 0* — so the failure is both fail-dead and falsely-green.
`test-shell-portability.sh` is the only test that executes the library under a real
zsh; the other suites all run it under bash and cannot see this class of bug.

### Why tmp hygiene has its own test file

A leaking test is *invisible to itself*: every assertion passes, the run is green,
and the only evidence is a directory in `/tmp` nobody looks at. This suite leaked
~100 dirs per run for weeks and had put **5029 orphaned `/tmp/tmp.*` directories**
(plus 843 files) on the host by 2026-08-04 — 2752 fake-`gh` stub dirs and 2200
fixture run-dirs. It was first misfiled as leaked Go build caches
(`mpr-a8k2j`, filed when `/tmp` hit 58G), which is why it survived
three reconciliations: `GOCACHE` already points at `~/.cache/go-build`, so the
prescribed fix would have changed nothing.

The structural cause is worth knowing before "fixing" it a different way. Temp dirs
here are minted by factory functions that return a path on stdout:

```bash
bin_dir="$(with_fake_gh)"      # runs in a $( ) subshell
```

so the dir must outlive the function — a `RETURN` trap or in-function `rm -rf` is
wrong — and a registry array appended inside that command substitution dies with
the subshell, so the parent's `EXIT` trap never learns about it. Only a
*filesystem* registry survives both: one root, cleaned once. That is `lib/tmp.sh`.

The test carries a static half and a dynamic half because neither suffices. The
static scan catches a bad pattern in files this run never executed; the dynamic
half runs the ten formerly-leaking files under a private `TMPDIR` and asserts it
is empty afterwards, catching real leaks no regex can describe. The private
`TMPDIR` also makes it immune to the concurrent suite runs this fleet does several
times a day, which a `/tmp` snapshot diff would flap on.

Three of those ten leak from **Python**, not shell: `tempfile.mkdtemp()` in
`lib/queue_incomplete_probe.py` and in two inline heredocs. Python names its temp
dirs `tmpXXXXXXXX` with **no dot**, so they never matched the `/tmp/tmp.*` pattern
that both the original bug report and every cleanup sweep keyed on — they survived
an audit that was specifically looking for leaked temp dirs. The static scan cannot
see them either. They are the concrete reason the dynamic layer is not redundant.

## Out of scope

These tests cover the gate + silencer only. The full orchestrator (intake reviewers, synthesis, fix-executor, verifier, deep-review) is not exercised here — those subprocesses depend on external models (Claude, Qwen, Codex) and stubbing them would be a much larger test infrastructure project.
