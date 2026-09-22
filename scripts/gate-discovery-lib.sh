#!/usr/bin/env bash
#
# gate-discovery-lib.sh — discover and run a repo's OWN gates locally for the
# maintainer-pr-review gate-STATE fix loop (bead gm-3fx1b2, Phase A).
#
# Sourced unconditionally by commands/run-pr.sh — both the gate-STATE fix loop
# (GC_MPR_GATE_STATE_LOOP=1) and the default fix-executor's fx_gate_check
# preflight (gm-a14wl4) use it — and by tests/test-gate-discovery.sh.
# DEFINING-ONLY: sourcing this file must not run any gate, emit output, or
# mutate state.
#
# Why this exists (gm-3fx1b2): the fix-merge executor historically escalated to a
# human-hold on attempt COUNT ("executor failed twice") and never ran the repo's
# OWN gates locally — it round-tripped remote CI or guessed. A careful human
# maintainer instead discovers the repo's gates (make lint / make test /
# pre-commit / go vet / …), runs the COMPLETE set locally, fixes every failure at
# root, and re-runs to catch cascades — looping until green or a *named* blocker.
# This library is the deterministic, testable substrate for that behaviour.
#
# Two responsibilities:
#   1. discover_repo_gates <repo_dir>
#        Emit an ordered, deduped gate list, one per line:
#            <name><TAB><class><TAB><command>
#        Sources: Makefile targets, .pre-commit-config.yaml, language-native
#        toolchains (go / npm / python / cargo), and safe-allowlisted
#        .github/workflows/*.yml `run:` steps. Ordered cheap-signal-first
#        (fmt/lint/vet → build → unit test → broader test).
#
#   2. run_gates_locally <repo_dir> <out_dir> [prefer_affected=1]
#        Run every discovered RUNNABLE gate, capture the COMPLETE failure set
#        (never stop at the first failure), enforce a per-gate timeout AND a
#        total wall-clock budget, and SKIP gates that need secrets/network or
#        whose tool is missing — LOGGING every skip with its reason. No silent
#        caps (operator rule, mayor mail gm-wisp-pxfrmn): a skipped gate is
#        recorded, never silently treated as passed. Writes gate-results.json,
#        gate-summary.json, and fail-set.txt into <out_dir>. Returns 0 iff no
#        gate FAILED (pass + skip only); non-zero if any gate failed/timed out.
#
# Tunables (env, with defaults):
#   GC_MPR_GATE_PER_TIMEOUT    per-gate timeout, seconds, non-test classes (default 300)
#   GC_MPR_GATE_TEST_TIMEOUT   per-gate timeout, seconds, class=="test"    (default 1200)
#   GC_MPR_GATE_TOTAL_BUDGET   total wall-clock budget, seconds           (default 2400)
#   GC_MPR_GATE_MAX            max gates to run (backstop)                (default 24)
#   GC_MPR_GATE_SKIP_PATTERNS  extra space-separated name/command substrings to skip
#   GC_MPR_GATE_ALLOW_NETWORK  "1" => do NOT skip network/secret-suspected gates
#
# gm-azd0go: a flat 300s cap was far shorter than real full-test-suite runtimes
# (gascity's own `make test`/`test-acceptance-*` targets run 15m-90m), so
# test-class gates get their own, larger, timeout instead of sharing the
# fast-signal (fmt/lint/vet/build) budget. GC_MPR_GATE_TOTAL_BUDGET is raised
# proportionally so one legitimately-slow test gate doesn't itself exhaust the
# whole run and starve the cheap gates after it.
#
# This file sets no shell options; it inherits the caller's. All functions are
# written to be safe under `set -euo pipefail` (the run-pr.sh caller): every
# grep/command whose non-match or non-zero exit is expected is guarded.

: "${GC_MPR_GATE_PER_TIMEOUT:=300}"
: "${GC_MPR_GATE_TEST_TIMEOUT:=1200}"
: "${GC_MPR_GATE_TOTAL_BUDGET:=2400}"
: "${GC_MPR_GATE_MAX:=24}"
: "${GC_MPR_GATE_SKIP_PATTERNS:=}"
: "${GC_MPR_GATE_ALLOW_NETWORK:=0}"

_gate_log() { printf '[gate] %s\n' "$*" >&2; }

# Sanitize a gate name into a filesystem-safe token for log filenames.
_gate_slug() {
    printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '_' | sed -E 's/_+/_/g; s/^_//; s/_$//'
}

# _gate_tool_present <tool> — 0 if the tool is on PATH.
_gate_tool_present() { command -v "$1" >/dev/null 2>&1; }

# --- network/secret heuristic --------------------------------------------------
#
# Conservative substring denylist of gate names/commands that typically need
# secrets, a network round-trip, external services, or are side-effecting in a
# way local runs must not trigger (deploy/release/publish). We SKIP these and
# LOG the reason rather than run them blind. The list is deliberately broad on
# the "don't run it locally" side — a skipped-and-logged gate is safe; a
# wrongly-run deploy is not. Override with GC_MPR_GATE_ALLOW_NETWORK=1 (pilot
# tuning) or extend with GC_MPR_GATE_SKIP_PATTERNS.
_GATE_NETWORK_PATTERNS='deploy release publish upload push-images bench benchmark e2e end-to-end smoke-live integration-live testcontainers docker-compose docker- aws gcloud azure terraform kubectl helm fly.io render.com sonar codecov coveralls notify slack discord'

# _gate_skip_reason <name> <class> <command> — echo a non-empty reason if the
# gate should be SKIPPED (not run), else echo nothing. Pure + testable.
#   tool-missing:<tool>            primary tool not on PATH
#   needs-secrets-or-network:<hit> matched the network/secret heuristic
#   skip-pattern:<hit>             matched an operator-supplied skip pattern
#   unexpanded-matrix:<expr>       workflow step still has a literal ${{ }} (Finding D)
_gate_skip_reason() {
    local name="$1" class="$2" command="$3"
    local hay tok
    hay="$(printf '%s %s' "$name" "$command" | tr '[:upper:]' '[:lower:]')"

    # Operator-supplied extra skip patterns always win.
    for tok in $GC_MPR_GATE_SKIP_PATTERNS; do
        [[ -n "$tok" ]] || continue
        if [[ "$hay" == *"$(printf '%s' "$tok" | tr '[:upper:]' '[:lower:]')"* ]]; then
            printf 'skip-pattern:%s' "$tok"; return 0
        fi
    done

    # Finding D (gascity#6100 third probe, mayor mail 20:36Z): a workflow
    # `run:` step is lifted verbatim from CI YAML text — we never run it
    # through GitHub Actions' own templating, so a matrix step like
    # "CMD_GC_COVER_SHARD=${{ matrix.shard }}" keeps that literal "${{ ... }}"
    # forever. That is never a valid shard number/value, so the gate fails on
    # EVERY tree it's run against, indistinguishable from a real defect
    # without this check (observed: workflow-12/workflow-18 were the ENTIRE
    # fail_set on an otherwise-clean fixup). Skip and name the expression
    # rather than guess a shard — a wrong guess (which shard, 0- or 1-based)
    # can false-negative-pass while the untested shards still hide a bug.
    if [[ "$command" == *'${{'* ]]; then
        local expr
        expr="$(printf '%s' "$command" | grep -oE '\$\{\{[^}]*\}\}' | head -1)"
        # A brace-laden default inline (${expr:-...}) is a bash parser trap:
        # literal `}` inside the default word closes the expansion early and
        # leaks the rest as literal text. Plain assignment sidesteps it.
        [[ -n "$expr" ]] || expr='(unexpanded-template)'
        printf 'unexpanded-matrix:%s' "$expr"; return 0
    fi

    # Finding B (gascity#6100 re-run, mayor mail gm-wisp-06w5dh): gc init's
    # supervisor step hard-refuses a HOME override ("platform supervisor
    # requires the real HOME ... use GC_HOME for isolated runs" —
    # TestCitiesCommand, TestRegisterUnregister, TestSessionDefaultNamedSession)
    # so a run launched from a non-primary account (e.g. a mayor session,
    # HOME=/home/operator/mayor-claude) can never pass an acceptance-class gate
    # — not a real failure of the fix under test, just an account mismatch.
    # getent against this uid's OS-registered home, not a hardcoded path, so
    # this is correct on any host.
    if [[ "$hay" == *acceptance* ]]; then
        local real_home
        real_home="$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)"
        if [[ -n "$real_home" && -n "${HOME:-}" && "$HOME" != "$real_home" ]]; then
            printf 'skipped:home-override'; return 0
        fi
    fi

    # Network/secret heuristic (unless explicitly allowed).
    if [[ "$GC_MPR_GATE_ALLOW_NETWORK" != "1" ]]; then
        for tok in $_GATE_NETWORK_PATTERNS; do
            if [[ "$hay" == *"$tok"* ]]; then
                printf 'needs-secrets-or-network:%s' "$tok"; return 0
            fi
        done
    fi

    # Primary-tool presence. The first whitespace token of the command is the
    # tool (e.g. "make", "go", "npm", "pre-commit", "pytest", "cargo").
    local tool="${command%% *}"
    if [[ -n "$tool" ]] && ! _gate_tool_present "$tool"; then
        printf 'tool-missing:%s' "$tool"; return 0
    fi

    # Not skipped.
    return 0
}

# --- discovery sources ---------------------------------------------------------

# Emit "<name>\t<class>\t<command>" for each known-safe Makefile target present.
# We do NOT run arbitrary targets — only a curated, ordered safe-set — because a
# repo's Makefile can contain destructive targets (clean-all, deploy, …). Target
# presence is detected by a `^target:` rule line.
_discover_makefile_gates() {
    local repo_dir="$1"
    local prefer_affected="${2:-1}"
    local mf=""
    if [[ -f "$repo_dir/Makefile" ]]; then mf="$repo_dir/Makefile"
    elif [[ -f "$repo_dir/makefile" ]]; then mf="$repo_dir/makefile"
    elif [[ -f "$repo_dir/GNUmakefile" ]]; then mf="$repo_dir/GNUmakefile"
    else return 0; fi

    # gm-azd0go Ask 3: when a repo already exposes a scoped-to-changed-files
    # variant of a target (e.g. gascity's real `lint-affected`, driven by its
    # own scripts/ci-static-select), prefer THAT over the full-repo target —
    # full-repo lint/test are exactly the gates most likely to blow the
    # per-gate timeout on a large repo, and a repo that already built a fast
    # variant is telling us the full target isn't meant for a tight loop. The
    # base target is suppressed (not merely reordered) so we don't pay for
    # both. No-op for a repo with no such target (e.g. no *-affected/-changed
    # rule line matches).
    #
    # gm-cyxxl: that preference is exactly backwards for a caller re-verifying
    # a commit that was JUST made (fx_gate_check's preflight) — an -affected/
    # -changed target computes its scope from a diff against the current
    # tree, which is empty right after that commit lands, so it passes
    # vacuously instead of actually re-checking anything. gascity pr-5840
    # shipped a fix commit that `make lint-changed` waved through clean, and
    # GitHub CI then failed on lint findings in that very commit.
    # prefer_affected=0 forces the full, unscoped target instead for exactly
    # that caller; every other caller (discovery for a human's own broader
    # loop) keeps the default affected-preferred behavior unchanged.
    local -A suppress=()
    if [[ "$prefer_affected" != "0" ]]; then
        local pref pref_t pref_rest pref_cls pref_base
        for pref in 'lint-affected:lint:lint' 'lint-changed:lint:lint' \
                    'test-affected:test:test' 'test-changed:test:test'
        do
            pref_t="${pref%%:*}"; pref_rest="${pref#*:}"
            pref_cls="${pref_rest%%:*}"; pref_base="${pref_rest##*:}"
            if grep -qE "^${pref_t}[[:space:]]*:" "$mf" 2>/dev/null; then
                printf 'make-%s\t%s\tmake %s\n' "$pref_t" "$pref_cls" "$pref_t"
                suppress[$pref_base]=1
            fi
        done
    fi

    # Ordered cheap-signal-first. class drives ordering + reporting only.
    local spec t cls
    for spec in \
        'fmt-check:fmt' 'gofmt:fmt' 'check-fmt:fmt' 'fmt:fmt' \
        'vet:vet' 'lint:lint' 'golangci-lint:lint' 'staticcheck:lint' \
        'check:check' \
        'build:build' \
        'test-unit:test' 'unit:test' 'test:test' 'test-short:test' \
        'test-acceptance:test' 'acceptance:test'
    do
        t="${spec%%:*}"; cls="${spec##*:}"
        [[ -n "${suppress[$t]:-}" ]] && continue
        # `^<t>:` (optionally with prereqs) — a real rule, not a variable.
        if grep -qE "^${t}[[:space:]]*:" "$mf" 2>/dev/null; then
            printf 'make-%s\t%s\tmake %s\n' "$t" "$cls" "$t"
        fi
    done
}

# pre-commit: the repo's own multi-linter gate. Needs the binary; first run may
# need network to install hooks (the skip heuristic + tool-missing handle that).
_discover_precommit_gate() {
    local repo_dir="$1"
    if [[ -f "$repo_dir/.pre-commit-config.yaml" || -f "$repo_dir/.pre-commit-config.yml" ]]; then
        printf 'pre-commit\tprecommit\tpre-commit run --all-files\n'
    fi
}

# Language-native gates, emitted with class for ordering. The run-step dedups by
# command string, so a repo that already exposes `make test` AND go.mod gets both
# discovered but `make test` (the repo's own gate) is preferred by ordering; the
# native `go test` is a distinct command and may still run unless the operator
# narrows. Kept conservative: vet/build/clippy/lint before the (slower) test.
_discover_native_gates() {
    local repo_dir="$1"
    # Go
    if [[ -f "$repo_dir/go.mod" ]]; then
        printf 'go-vet\tvet\tgo vet ./...\n'
        printf 'go-build\tbuild\tgo build ./...\n'
        printf 'go-test\ttest\tgo test ./...\n'
    fi
    # Rust
    if [[ -f "$repo_dir/Cargo.toml" ]]; then
        printf 'cargo-clippy\tlint\tcargo clippy --all-targets\n'
        printf 'cargo-build\tbuild\tcargo build\n'
        printf 'cargo-test\ttest\tcargo test\n'
    fi
    # Node — only the scripts that actually exist in package.json.
    if [[ -f "$repo_dir/package.json" ]]; then
        if grep -qE '"lint"[[:space:]]*:' "$repo_dir/package.json" 2>/dev/null; then
            printf 'npm-lint\tlint\tnpm run lint --silent\n'
        fi
        if grep -qE '"build"[[:space:]]*:' "$repo_dir/package.json" 2>/dev/null; then
            printf 'npm-build\tbuild\tnpm run build --silent\n'
        fi
        if grep -qE '"test"[[:space:]]*:' "$repo_dir/package.json" 2>/dev/null; then
            printf 'npm-test\ttest\tnpm test --silent\n'
        fi
    fi
    # Python
    if [[ -f "$repo_dir/pyproject.toml" || -f "$repo_dir/setup.py" || -f "$repo_dir/setup.cfg" ]]; then
        if [[ -f "$repo_dir/ruff.toml" ]] || grep -qiE '(^|[^a-z])ruff([^a-z]|$)' "$repo_dir/pyproject.toml" 2>/dev/null; then
            printf 'ruff\tlint\truff check .\n'
        fi
        printf 'pytest\ttest\tpytest -q\n'
    fi
}

# Workflow `run:` steps. Executing arbitrary CI steps locally is unsafe (they
# assume the CI environment, services, and secrets), so we extract ONLY steps
# whose command matches a safe allowlist of well-known gate invocations and that
# aren't redundant. Everything else is intentionally NOT discovered here; the
# run-step never silently drops them because they were never claimed as runnable.
# Full workflow-step execution is deferred to Phase B (gm-3fx1b2 notes).
_GATE_WORKFLOW_ALLOW='make lint|make vet|make test|make check|go vet|go build|go test|golangci-lint|npm test|npm run lint|pytest|ruff check|cargo test|cargo clippy'
_discover_workflow_gates() {
    local repo_dir="$1"
    local wfdir="$repo_dir/.github/workflows"
    [[ -d "$wfdir" ]] || return 0
    local f line cmd n=0
    # Enumerate the workflow files with `find`, NOT a shell glob: an unmatched
    # `"$wfdir"/*.yaml` glob is a FATAL error under zsh (`nomatch`) and bash
    # `failglob`, and this is a *source-able* lib — the caller's shell is
    # whatever sourced it (e.g. an interactive zsh, or a future consumer that
    # set `failglob`). A repo with only `.yml` workflows (e.g. beads) would
    # otherwise abort discovery mid-scan. `find` is shell-agnostic; `sort`
    # makes the order deterministic instead of locale/filesystem-dependent.
    while IFS= read -r f; do
        [[ -f "$f" ]] || continue
        # Single-line `run:` steps only (multi-line `run: |` blocks are skipped
        # for safety — they're usually multi-command scripts needing CI env).
        while IFS= read -r line; do
            cmd="$(printf '%s' "$line" | sed -E 's/^[[:space:]]*-?[[:space:]]*run:[[:space:]]*//; s/[[:space:]]+$//')"
            [[ -n "$cmd" ]] || continue
            if printf '%s' "$cmd" | grep -qE "($_GATE_WORKFLOW_ALLOW)" 2>/dev/null; then
                n=$((n + 1))
                printf 'workflow-%d\tworkflow\t%s\n' "$n" "$cmd"
            fi
        done < <(grep -E '^[[:space:]]*-?[[:space:]]*run:[[:space:]]*[^|>[:space:]]' "$f" 2>/dev/null || true)
    done < <(find "$wfdir" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null | sort || true)
}

# discover_repo_gates <repo_dir> [prefer_affected=1] — the public discovery
# entry point. Concatenates all sources in cheap-signal-first order, dedups by
# COMMAND (so `make test` discovered twice collapses), and caps the count at
# GC_MPR_GATE_MAX (logging any truncation — no silent cap). prefer_affected=0
# forces the full Makefile target even when a scoped -affected/-changed
# variant exists (gm-cyxxl; see _discover_makefile_gates).
discover_repo_gates() {
    local repo_dir="$1"
    local prefer_affected="${2:-1}"
    [[ -d "$repo_dir" ]] || { _gate_log "discover: '$repo_dir' is not a directory"; return 0; }

    local all
    all="$(
        _discover_makefile_gates "$repo_dir" "$prefer_affected"
        _discover_precommit_gate "$repo_dir"
        _discover_native_gates "$repo_dir"
        _discover_workflow_gates "$repo_dir"
    )"

    # Dedup by the command field (3rd, tab-separated), preserving first-seen
    # order. Then cap at GC_MPR_GATE_MAX.
    local deduped total
    deduped="$(printf '%s\n' "$all" | awk -F'\t' 'NF>=3 && !seen[$3]++')"
    total="$(printf '%s\n' "$deduped" | grep -c . || true)"
    if (( total > GC_MPR_GATE_MAX )); then
        _gate_log "discover: $total gates found; capping at GC_MPR_GATE_MAX=$GC_MPR_GATE_MAX (dropping $((total - GC_MPR_GATE_MAX)); raise the cap to include them)"
        printf '%s\n' "$deduped" | grep . | head -n "$GC_MPR_GATE_MAX"
    else
        printf '%s\n' "$deduped" | grep . || true
    fi
}

# --- running -------------------------------------------------------------------

# mpr_timeout_reap <secs> <extra_env> -- CMD... — same external contract as
# `env $extra_env timeout --foreground <secs> CMD...` (rc=124 on timeout,
# otherwise CMD's own exit code), plus one addition: after CMD exits, by ANY
# path, it reaps every descendant of CMD still carrying its kill-tag.
#
# Why --foreground is still here (gm-l8u7vy): WITHOUT it, timeout puts CMD in
# a NEW process group, separate from ours — an order-level kill scoped to a
# shared group (not a PID-tree walk) then misses it, letting a retry finish
# silently long after the order that launched it gave up (PR #6100: 27 minutes
# late). --foreground keeps CMD in OUR group so that external kill still
# reaches it. This function must never move CMD or its descendants into a
# different process group/session (no setsid, no job-control backgrounding) —
# that would silently reintroduce the exact bug --foreground fixed.
#
# Why --foreground alone is not enough (gm-m55h8u): staying in our group is
# what lets an EXTERNAL kill reach CMD, but it also means timeout's OWN
# internal expiry no longer signals a whole group — GNU timeout only creates
# and group-kills a group when --foreground is absent. On its own internal
# rc=124, timeout (even with --kill-after) only escalates CMD's own PID from
# TERM to KILL; any grandchild CMD forked (e.g. model-router's own model
# subprocess) is invisible to that, can survive, keep running past the
# timeout, and corrupt whatever CMD was writing into (reproduced with
# `timeout --foreground 2 bash -c 'sleep 30 & wait'` — the sleep survives).
#
# Why the reap is UNCONDITIONAL, not gated on rc=124 (gm-7fad27): an mpr intake
# reviewer backgrounded 8 CPU-burn busy-loops itself while "verifying" a flake,
# then exited its OWN review step normally (rc=0) without joining them —
# timeout's internal expiry never fired at all; CMD just returned success with
# live children still behind it. A reap gated on rc==124 is structurally blind
# to that shape, since it never takes that branch. A correctly-behaved bounded
# step has zero live tagged descendants by the time it returns, on ANY exit
# path — success, ordinary failure, or timeout — so any survivor found once
# CMD has exited is by definition the orphan this bead is about, not something
# to filter by rc first.
#
# The fix is tag-based, not group-based: every call gets a fresh unique tag
# exported into CMD's environment. Env vars propagate through fork AND exec at
# any depth CMD itself forks/execs through — unlike a ppid chain, which breaks
# the instant an intermediate process exits and its children reparent to PID
# 1 / a subreaper. After CMD exits, mpr_reap_tagged_descendants walks
# /proc/*/environ for that tag and kills whatever it finds, at any depth,
# without touching process groups at all.
#
# <extra_env> is the same space-separated "KEY=VAL KEY2=VAL2..." string
# run_one_gate has always accepted (empty is a safe no-op). It's threaded
# through an internal `env`, not a bash-native `VAR=val` prefix, because this
# is a shell function, not an external binary: an external `env $extra_env`
# WRAPPING this call could never invoke a function at all, and bash does not
# re-parse a variable's already-expanded text as assignment words (`x="A=1";
# $x cmd` runs a command literally named "A=1"; it does not set A=1 — verified
# before relying on this).
mpr_timeout_reap() {
    local secs="$1" extra_env="${2:-}"
    shift 2
    [[ "${1:-}" == "--" ]] && shift
    local tag="mpr_kt_$$_${RANDOM}${RANDOM}"
    MPR_KILL_TAG="$tag" env $extra_env timeout --foreground --kill-after=10 "$secs" "$@"
    local rc=$?
    mpr_reap_tagged_descendants "$tag" "$rc"
    return "$rc"
}

# mpr_reap_tagged_descendants <tag> [rc] — SIGTERM (then, after a grace
# period, SIGKILL) every live process whose environment carries
# MPR_KILL_TAG=<tag>. Called unconditionally after mpr_timeout_reap's CMD
# exits, on any rc — see the gm-7fad27 note on mpr_timeout_reap above for why
# gating this on rc=124 alone left an incident-shaped gap. [rc] is cosmetic
# only (folded into the log line below so a non-timeout reap doesn't
# misreport itself as "rc=124"); it defaults to 124 so the single-argument
# direct call in tests/test-gate-discovery.sh (written before this parameter
# existed) keeps its original log text unchanged. Logs what it reaps to
# stderr so a reap is visible in the run's own diagnostics, not silent.
mpr_reap_tagged_descendants() {
    local tag="$1" rc="${2:-124}"
    [[ -n "$tag" ]] || return 0
    local pid found=0
    for pid in /proc/[0-9]*; do
        pid="${pid#/proc/}"
        [[ -r "/proc/$pid/environ" ]] || continue
        if grep -qaz "MPR_KILL_TAG=$tag" "/proc/$pid/environ" 2>/dev/null; then
            echo "[mpr_timeout_reap] rc=$rc orphan pid=$pid tag=$tag -- SIGTERM" >&2
            kill -TERM "$pid" 2>/dev/null && found=1
        fi
    done
    (( found )) || return 0
    sleep 1
    for pid in /proc/[0-9]*; do
        pid="${pid#/proc/}"
        [[ -r "/proc/$pid/environ" ]] || continue
        if grep -qaz "MPR_KILL_TAG=$tag" "/proc/$pid/environ" 2>/dev/null; then
            echo "[mpr_timeout_reap] pid=$pid survived SIGTERM -- SIGKILL" >&2
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done
}

# run_one_gate <repo_dir> <command> <per_timeout> <logfile> [extra_env] — run a
# single gate with cwd=repo_dir under mpr_timeout_reap. extra_env (optional;
# from _gate_toolchain_env) is a space-separated "KEY=VAL KEY2=VAL2..." string
# spliced into `env` ahead of the command — an empty/omitted extra_env makes
# `env` a no-op prefix, so every existing caller/test that doesn't pass a 5th
# arg is unaffected. Echo "pass" | "fail" | "timeout". Never aborts the
# caller (set -e safe): the run is in an `if` condition.
#
# Strips BEADS_DIR/BEADS_DOLT_SERVER_PORT/BEADS_DOLT_SERVER_HOST/
# BEADS_DOLT_AUTO_START/GC_BEADS_SCOPE_ROOT before the gate command runs
# (gm-am9mg0, gap 1 of gm-m3n37s's P1: a beads-rig test run rewrote the LIVE
# beads workspace's version marker via ambient env vars). Unlike
# reviewer/builder/deployer's own equivalent fix
# (packs/actual/all/scripts/isolated-test-run.sh), this repo_dir is already a
# disposable `git clone` of the PR's repo (run-pr.sh's own mktemp clone, never
# a worktree of a live local checkout), so there is no shared-.beads-via-
# worktree path for a clone-based isolation wrapper to close here — env-
# scrubbing alone is the complete fix for this call site. `unset` (not
# `env -u`) because mpr_timeout_reap is a shell function, not an external
# binary — an external `env` prefix wrapping this call could never invoke it
# (see the extra_env note above run_one_gate's header) — so the vars are
# removed from this subshell's own environment instead, which every exec
# inside it (mpr_timeout_reap's internal `env $extra_env timeout ...` down to
# the gate's `bash -c "$command"`) then inherits already-absent.
run_one_gate() {
    local repo_dir="$1" command="$2" per_timeout="$3" logfile="$4" extra_env="${5:-}"
    local rc=0
    if ( cd "$repo_dir" && unset BEADS_DIR BEADS_DOLT_SERVER_PORT BEADS_DOLT_SERVER_HOST BEADS_DOLT_AUTO_START GC_BEADS_SCOPE_ROOT && mpr_timeout_reap "$per_timeout" "$extra_env" -- bash -c "$command" ) >"$logfile" 2>&1; then
        rc=0
    else
        rc=$?
    fi
    if (( rc == 124 )); then printf 'timeout'
    elif (( rc == 0 )); then printf 'pass'
    else printf 'fail'; fi
}

# _gate_timeout_for_class <class> — echo the per-gate timeout (seconds) to use.
# gm-azd0go: full test suites legitimately run far longer than fmt/lint/vet/
# build, so class=="test" gets its own, larger, timeout instead of sharing the
# fast-signal classes' budget. Single source of truth, shared by
# run_gates_locally's main loop and fx_gate_check's baseline re-check
# (commands/run-pr.sh) so the mapping never drifts between the two callers.
#
# gm-7z2cnx: class=="check" gets the same test-sized budget. `check` is a
# repo's own aggregate target (_discover_makefile_gates maps Makefile `check:`
# to class=check) and an aggregate is at least as expensive as its most
# expensive dependency — on gascity, `make check` depends on `test`, which
# alone needs the full GC_MPR_GATE_TEST_TIMEOUT. A flat 300s cap there isn't a
# tighter check, it's a guaranteed timeout on every run, on every PR.
_gate_timeout_for_class() {
    local cls="$1"
    if [[ "$cls" == "test" || "$cls" == "check" ]]; then
        printf '%s' "$GC_MPR_GATE_TEST_TIMEOUT"
    else
        printf '%s' "$GC_MPR_GATE_PER_TIMEOUT"
    fi
}

# --- pinned-toolchain isolation (gm-azd0go Ask 2, mayor redirect) --------------
#
# Root cause: many repos (gascity included) resolve their pinned lint tool via
# a Makefile file-target rule like:
#     BIN_DIR := $(shell go env GOPATH)/bin        # HOST-shared, not per-checkout
#     GOLANGCI_LINT := $(BIN_DIR)/golangci-lint
#     $(GOLANGCI_LINT): ; go install .../golangci-lint@v$(GOLANGCI_LINT_VERSION)
# Make's file-target freshness check is existence-only: that rule fires when
# the binary is MISSING, never when a version-pin bump makes an
# already-installed binary stale. Because the path is host-shared, a binary
# installed by an earlier run/repo/pin silently persists and gets trusted by
# every later `make lint` on the same host — observed directly on gascity#6116
# (host had 2.13.2, repo pinned 2.12.0; same head, held at 17:06Z, merged clean
# at 18:47Z once the host binary was realigned — same tree, only the linter
# version differed).
#
# REDIRECT: an earlier version of this fix deleted the host-shared binary
# ($(go env GOPATH)/bin/golangci-lint) to force a reinstall. Mayor's review
# (gm-azd0go notes) forbade that: live builder/reviewer sessions use that same
# file for their own `make lint`, so a gate deleting it mid-run races those
# sessions ("no such file" in someone else's make), and two repos with
# different pins alternating through the queue would thrash
# install/delete/install on every run. Isolation instead of comparison: give
# each PIN its own GOPATH, so the repo's OWN file-target recipe installs into
# a directory that only that pin ever occupies — there is no drift left to
# detect, and the host-shared binary is never read or written by this file.

# _mpr_toolchain_root — base directory for per-pin toolchain installs. Mirrors
# mpr_work_root's own default (commands/run-pr.sh) WITHOUT calling it: this
# file is also sourced standalone by tests/test-gate-discovery.sh, where
# run-pr.sh (and its mpr_work_root) is never loaded, and the header contract
# above requires that sourcing this file alone never fails or has side
# effects. Same MPR_WORK_ROOT override, so a caller that sets one gets both
# roots on the same filesystem; unset, prefers non-tmpfs /var/tmp for the same
# reason mpr_work_root does (survives reboots/memory pressure) — without that
# function's mkdir/sweep side effects, which belong to a command, not to a
# defining-only library.
_mpr_toolchain_root() {
    local root="${MPR_WORK_ROOT:-}"
    if [[ -z "$root" ]]; then
        if [[ -d /var/tmp && -w /var/tmp ]]; then root="/var/tmp"; else root="${TMPDIR:-/tmp}"; fi
    fi
    printf '%s/mpr-toolchains' "${root%/}"
}

# _golangci_lint_pinned_version <repo_dir> — print the repo's own
# GOLANGCI_LINT_VERSION Makefile pin, or nothing if there's no Makefile or no
# such variable. Pure: no `go`, no filesystem writes.
_golangci_lint_pinned_version() {
    local repo_dir="$1"
    local mf=""
    if [[ -f "$repo_dir/Makefile" ]]; then mf="$repo_dir/Makefile"
    elif [[ -f "$repo_dir/makefile" ]]; then mf="$repo_dir/makefile"
    elif [[ -f "$repo_dir/GNUmakefile" ]]; then mf="$repo_dir/GNUmakefile"
    else return 0; fi
    grep -E '^[[:space:]]*GOLANGCI_LINT_VERSION[[:space:]]*[:?]?=' "$mf" 2>/dev/null \
        | head -1 | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+$//' || true
}

# _golangci_lint_toolchain_gopath <pin> — the per-pin GOPATH directory. Long-
# lived and reused across every run that shares this exact pin string; never
# deleted or mutated by this file — only the repo's own Makefile install
# recipe ever populates it, lazily, on first use (via its file-target rule
# for $(BIN_DIR)/golangci-lint, where BIN_DIR is computed from `go env GOPATH`
# at Makefile-parse time and so picks up this override automatically). A pin
# directory can only ever hold that one version, so correctness comes from
# isolation, not from comparing an installed version against the pin.
_golangci_lint_toolchain_gopath() {
    local pin="$1"
    printf '%s/golangci-lint-%s/gopath' "$(_mpr_toolchain_root)" "$pin"
}

# _gate_toolchain_env <repo_dir> <lint_cache_dir> — print a space-separated
# KEY=VAL... string to splice into `env $extra_env` (run_one_gate's 5th arg).
# Empty repo (no pin, no cache dir) prints an empty string, a safe no-op.
#
#   GOPATH             per-pin (see above), only set when repo_dir pins a
#                       version — an unpinned repo's gate commands run with
#                       the caller's ambient GOPATH, unchanged.
#   GOMODCACHE/GOCACHE  captured from the AMBIENT environment (the shared
#                       host locations) BEFORE GOPATH is overridden, because
#                       both caches' *defaults* derive from GOPATH — capturing
#                       first keeps the module/build caches shared across
#                       pins and runs instead of silently forking a new, empty
#                       cache per pin. Both are env-overridable per the
#                       Makefile's own contract, so this does not duplicate
#                       them.
#   GOLANGCI_LINT_CACHE per RUN (lint_cache_dir, caller-supplied — the run's
#                       own gate_dir, never a path shared across runs).
#                       Finding A (gascity#6100 re-run, mayor mail
#                       gm-wisp-06w5dh): golangci-lint's cache is content-keyed
#                       but stores ABSOLUTE file paths, and its path-based
#                       exclusion processors re-read those paths at output
#                       time. Every mpr run lints inside a fresh /var/tmp
#                       clone that is deleted afterward, so a cache SHARED
#                       across runs eventually hits an entry naming a
#                       since-deleted clone; the processor can't stat that
#                       path, and the unfiltered raw issues leak into the
#                       verdict (observed: 322 issues attributed to a
#                       worktree deleted an hour earlier). A per-run cache
#                       directory makes that impossible — nothing is ever in
#                       it that wasn't written by a tree that still exists —
#                       and there is deliberately no log-scan fallback to
#                       reclassify "Failed to get line ... for file" warnings:
#                       a cache that starts empty every run and is never
#                       shared cannot produce that warning in the first place,
#                       so the fallback would be dead code guarding against a
#                       structurally-eliminated failure mode. Safe to share
#                       this ONE cache across both the fixup tree and a
#                       baseline worktree WITHIN a single run (fx_gate_check's
#                       baseline re-check also uses this function): both trees
#                       coexist on disk for the run's whole lifetime, so a hit
#                       naming either tree's absolute path stays resolvable
#                       until the run ends.
_gate_toolchain_env() {
    local repo_dir="$1" lint_cache_dir="$2"
    local pin gopath modcache gocache out=""
    pin="$(_golangci_lint_pinned_version "$repo_dir")"
    if [[ -n "$pin" ]]; then
        gopath="$(_golangci_lint_toolchain_gopath "$pin")"
        mkdir -p "$gopath" 2>/dev/null || true
        modcache="$(go env GOMODCACHE 2>/dev/null)" || modcache=""
        gocache="$(go env GOCACHE 2>/dev/null)" || gocache=""
        out+=" GOPATH=$gopath"
        [[ -n "$modcache" ]] && out+=" GOMODCACHE=$modcache"
        [[ -n "$gocache" ]] && out+=" GOCACHE=$gocache"
    fi
    if [[ -n "$lint_cache_dir" ]]; then
        mkdir -p "$lint_cache_dir" 2>/dev/null || true
        out+=" GOLANGCI_LINT_CACHE=$lint_cache_dir"
    fi
    printf '%s' "${out# }"
}

# _gate_log_toolchain_used <repo_dir> — mayor ask: "log the version actually
# used on every gate run." Checked AFTER the caller's gate loop, not when
# _gate_toolchain_env computed the GOPATH override: the first time a given
# pin is ever used, the binary doesn't exist yet at that path until the
# repo's own Makefile recipe installs it lazily during whichever lint-class
# gate runs first — logging any earlier would only ever report "missing".
_gate_log_toolchain_used() {
    local repo_dir="$1"
    local pin; pin="$(_golangci_lint_pinned_version "$repo_dir")"
    [[ -n "$pin" ]] || return 0
    local gopath="$(_golangci_lint_toolchain_gopath "$pin")"
    local bin="$gopath/bin/golangci-lint"
    if [[ -x "$bin" ]]; then
        local actual; actual="$("$bin" version 2>&1 | tr '\n' ' ' | head -c 200)"
        _gate_log "toolchain: golangci-lint pin=$pin gopath=$gopath actual='$actual'"
    else
        _gate_log "toolchain: golangci-lint pin=$pin gopath=$gopath — binary not installed this run (no lint-class gate ran)"
    fi
}

# _gate_strip_leaked_node_modules <repo_dir> — remove untracked, gitignored
# node_modules directories left NESTED under repo_dir before any gate runs
# (gm-houl0t): a fix-executor dashboard rebuild (npm install in
# internal/api/dashboardspa/web) leaves node_modules/flatted/golang/pkg/
# flatted/flatted.go — a Go file shipped inside an npm package — sitting in
# the tree. A lint-class gate (`golangci-lint run ./...`) then lints code we
# did not write and fails on it; GitHub CI never sees this because
# node_modules is gitignored there too, so only our local gate run trips.
#
# Two deliberate narrowings, both load-bearing:
#   - mindepth 2: repo_dir/node_modules itself (depth 1) is NEVER touched.
#     discover_repo_gates's Node branch (_discover_native_gates, above) only
#     ever reads repo_dir/package.json and can emit npm-lint/npm-build/
#     npm-test gates that need repo_dir/node_modules already installed —
#     stripping it out from under a legitimate root-level Node gate would
#     trade one false failure for another. The leak this bead fixes is
#     always a NESTED subproject's node_modules (here, 3 levels down), never
#     the repo's own top-level toolchain, so excluding depth 1 costs nothing
#     against the actual failure mode while protecting every root-Node repo.
#   - check-ignore AND no tracked files beneath: only removes a node_modules
#     that is both gitignored (so CI, which never checks it out, is
#     unaffected) and carries no tracked content (so a repo that
#     deliberately commits a nested node_modules — unusual, but not this
#     fix's call to override — is left alone). Either check alone is not
#     enough: check-ignore matches by pattern regardless of tracked state.
#
# -prune stops find from descending into a matched node_modules (they nest
# deeply in JS projects) — cheaper, and avoids emitting an already-removed
# path once the parent is deleted mid-loop.
_gate_strip_leaked_node_modules() {
    local repo_dir="$1"
    git -C "$repo_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    local nm
    while IFS= read -r -d '' nm; do
        if git -C "$repo_dir" check-ignore -q "$nm" 2>/dev/null \
           && [[ -z "$(git -C "$repo_dir" ls-files -- "$nm" 2>/dev/null)" ]]; then
            rm -rf "$nm"
            _gate_log "stripped leaked node_modules: ${nm#"$repo_dir"/}"
        fi
    done < <(find "$repo_dir" -mindepth 2 -type d -name node_modules -prune -print0 2>/dev/null)
}

# run_gates_locally <repo_dir> <out_dir> [prefer_affected=1] — run the
# COMPLETE discovered gate set. prefer_affected is passed straight through to
# discover_repo_gates (0 forces full Makefile targets instead of scoped
# -affected/-changed variants — gm-cyxxl, used by fx_gate_check's
# just-committed-tree preflight; see _discover_makefile_gates's doc comment).
# Writes:
#   <out_dir>/gate-results.json   array of {name,class,command,status,reason,log}
#   <out_dir>/gate-summary.json   {discovered,ran,passed,failed,skipped,timed_out,
#                                   runnable,fail_set:[...],budget_exhausted}
#   <out_dir>/fail-set.txt        human-readable failing-gate names + log tails
# Returns 0 iff no gate FAILED or TIMED OUT (pass+skip only).
run_gates_locally() {
    local repo_dir="$1" out_dir="$2" prefer_affected="${3:-1}"
    mkdir -p "$out_dir"

    _gate_strip_leaked_node_modules "$repo_dir"

    # gm-azd0go Ask 2 (redirect): per-pin GOPATH + Finding A's per-run lint
    # cache, computed once for the whole loop — repo_dir/out_dir are constant
    # across every gate this call runs. See _gate_toolchain_env's header.
    local toolchain_env
    toolchain_env="$(_gate_toolchain_env "$repo_dir" "$out_dir/golangci-lint-cache")"

    local gates
    gates="$(discover_repo_gates "$repo_dir" "$prefer_affected")"

    local results="[]"
    local discovered=0 ran=0 passed=0 failed=0 skipped=0 timed_out=0
    local fail_set=() budget_exhausted="false" make_test_seen_pass=0
    local started elapsed name cls cmd status reason logf slug gate_timeout
    started="$(date +%s 2>/dev/null || echo 0)"

    : > "$out_dir/fail-set.txt"

    if [[ -z "$gates" ]]; then
        _gate_log "no local gates discovered in $repo_dir (no Makefile targets, pre-commit, native toolchain, or allowlisted workflow steps) — gate loop will fall back to verifier-only judgement"
    fi

    while IFS=$'\t' read -r name cls cmd; do
        [[ -n "$name" && -n "$cmd" ]] || continue
        discovered=$((discovered + 1))
        slug="$(_gate_slug "$name")"
        logf="$out_dir/gate-${slug}.log"

        # Budget check BEFORE running the next gate. Remaining gates are recorded
        # as skipped:budget-exhausted — never silently dropped.
        elapsed=$(( $(date +%s 2>/dev/null || echo 0) - started ))
        if (( elapsed >= GC_MPR_GATE_TOTAL_BUDGET )); then
            budget_exhausted="true"
            status="skip"; reason="budget-exhausted:${elapsed}s>=${GC_MPR_GATE_TOTAL_BUDGET}s"
            skipped=$((skipped + 1))
            _gate_log "SKIP $name ($reason)"
            results="$(printf '%s' "$results" | jq -c \
                --arg n "$name" --arg c "$cls" --arg cmd "$cmd" \
                --arg s "$status" --arg r "$reason" --arg l "" \
                '. + [{name:$n,class:$c,command:$cmd,status:$s,reason:$r,log:$l}]')"
            continue
        fi

        reason="$(_gate_skip_reason "$name" "$cls" "$cmd")"
        # Finding C (gascity#6100 re-run, mayor mail gm-wisp-06w5dh): a bare
        # `go test ./...` gate assumes no live gc city on the host, which is
        # never true here (examples/bd/dolt, examples/gastown probe managed
        # runtime ports and find the real thing) — pre-existing on every
        # tree, so Ask 1's baseline comparison classifies it correctly, but
        # that costs a whole second full-suite run. Cheaper: when the repo's
        # OWN test-class Makefile gate (make-test, make-test-unit, ...) has
        # already PASSED earlier in this same pass — discovery always orders
        # Makefile gates before native ones, so "earlier" is guaranteed for
        # go-test specifically — the native go-test gate is redundant with it
        # and is skipped rather than re-run. This is dynamic/order-dependent,
        # so it lives here rather than in _gate_skip_reason, which is pure
        # and context-free by contract.
        if [[ -z "$reason" && "$name" == "go-test" && "$make_test_seen_pass" == "1" ]]; then
            reason="redundant:make-test-passed"
        fi
        if [[ -n "$reason" ]]; then
            status="skip"
            skipped=$((skipped + 1))
            _gate_log "SKIP $name ($reason) — '$cmd'"
            results="$(printf '%s' "$results" | jq -c \
                --arg n "$name" --arg c "$cls" --arg cmd "$cmd" \
                --arg s "$status" --arg r "$reason" --arg l "" \
                '. + [{name:$n,class:$c,command:$cmd,status:$s,reason:$r,log:$l}]')"
            continue
        fi

        gate_timeout="$(_gate_timeout_for_class "$cls")"
        _gate_log "RUN  $name — '$cmd' (timeout ${gate_timeout}s)"
        status="$(run_one_gate "$repo_dir" "$cmd" "$gate_timeout" "$logf" "$toolchain_env")"
        ran=$((ran + 1))
        case "$status" in
            pass)
                passed=$((passed + 1)); _gate_log "PASS $name"
                if [[ "$cls" == "test" && "$name" == make-* ]]; then make_test_seen_pass=1; fi
                ;;
            timeout)
                timed_out=$((timed_out + 1)); fail_set+=("$name")
                _gate_log "TIMEOUT $name (>${gate_timeout}s)"
                { echo "### $name (TIMEOUT after ${gate_timeout}s): $cmd"; tail -n 40 "$logf" 2>/dev/null; echo; } >> "$out_dir/fail-set.txt"
                ;;
            *)  # fail
                failed=$((failed + 1)); fail_set+=("$name")
                _gate_log "FAIL $name — '$cmd'"
                { echo "### $name (FAILED): $cmd"; tail -n 60 "$logf" 2>/dev/null; echo; } >> "$out_dir/fail-set.txt"
                ;;
        esac
        reason=""
        results="$(printf '%s' "$results" | jq -c \
            --arg n "$name" --arg c "$cls" --arg cmd "$cmd" \
            --arg s "$status" --arg r "$reason" --arg l "$logf" \
            '. + [{name:$n,class:$c,command:$cmd,status:$s,reason:$r,log:$l}]')"
    done <<< "$gates"

    printf '%s' "$results" | jq '.' > "$out_dir/gate-results.json"

    # fail_set as a JSON array.
    local fail_json="[]"
    if (( ${#fail_set[@]} > 0 )); then
        fail_json="$(printf '%s\n' "${fail_set[@]}" | jq -R . | jq -sc .)"
    fi
    local runnable="false"
    (( ran > 0 )) && runnable="true"

    jq -n \
        --argjson discovered "$discovered" \
        --argjson ran "$ran" \
        --argjson passed "$passed" \
        --argjson failed "$failed" \
        --argjson skipped "$skipped" \
        --argjson timed_out "$timed_out" \
        --arg runnable "$runnable" \
        --argjson fail_set "$fail_json" \
        --arg budget_exhausted "$budget_exhausted" \
        '{
            discovered:$discovered, ran:$ran, passed:$passed, failed:$failed,
            skipped:$skipped, timed_out:$timed_out,
            runnable:($runnable=="true"),
            fail_set:$fail_set,
            budget_exhausted:($budget_exhausted=="true")
        }' > "$out_dir/gate-summary.json"

    _gate_log "summary: discovered=$discovered ran=$ran passed=$passed failed=$failed timed_out=$timed_out skipped=$skipped (fail_set=${fail_set[*]:-none})"
    _gate_log_toolchain_used "$repo_dir"

    (( failed == 0 && timed_out == 0 ))
}
