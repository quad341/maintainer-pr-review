#!/usr/bin/env bash
#
# test-queue-deny-scope.sh — gm-7ro78
#
# repos_from_env() must drop DENIED repos from queue scope, not just
# non-maintained ones.
#
# THE BUG: a repo can be both maintained and denied. OakfernStudios/OFClient
# is exactly that — repo-policy.py reports is_maintained_repo=True AND
# is_denied_repo=True. The scope filter only tested is_maintained_repo, so the
# queue happily SELECTED OFClient PRs, then run-pr.sh's hard entry gate
# refused each one with exit 4 ("in the mpr DENY_REPOS list"). Five attempts
# later the PR dead-lettered.
#
# Cost: every denied PR burns 5 run-pr spawns against a shared quota pool to
# reach a refusal that was knowable before the first spawn. Observed 2026-07-30
# on OakfernStudios/OFClient#2266, with 5 entries in that state and 159 of the
# queue's 1156 tracked entries belonging to the denied repo. The pause that was
# meant to stop OFClient noise was generating it.
#
# Fail-safe direction: over-filtering here can only make the queue do LESS work.
# It can never cause a review to be skipped in a repo we do review, and never a
# bad merge — run-pr.sh's gate remains the hard stop either way. This is the
# layer-2 defense, mirroring gm-ar1hboe's non-maintained filter.
#
# Pure-function style (mirrors test-queue-diagnostics.sh): import
# scripts/order-review-queue.py via importlib; nothing shells out.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/order-review-queue.py"

echo "=== test-queue-deny-scope (gm-7ro78) ==="

python3 - "$SCRIPT" <<'PY'
import importlib.util, pathlib, sys, io, contextlib

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

passed = failed = 0
def ok(name, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1; print(f"  ok   {name}")
    else:
        failed += 1; print(f"  FAIL {name}{(' — ' + detail) if detail else ''}")

def scope(repos, maintained, denied):
    """Run repos_from_env() with a stubbed policy and captured stderr."""
    m.is_maintained_repo = lambda r: r in maintained
    m.is_denied_repo = lambda r: r in denied
    import os
    os.environ["MAINTAINER_PR_REVIEW_REPOS"] = ",".join(repos)
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        out = m.repos_from_env()
    return out, err.getvalue()

# The real-world case: maintained AND denied must be dropped.
out, err = scope(["o/keep", "o/denied"], {"o/keep", "o/denied"}, {"o/denied"})
ok("maintained-but-denied repo is dropped from scope", "o/denied" not in out,
   f"got {out}")
ok("the non-denied maintained repo survives", out == ["o/keep"], f"got {out}")
ok("the drop is explained on stderr", "o/denied" in err and "den" in err.lower(),
   f"stderr={err!r}")

# The pre-existing gm-ar1hboe behaviour must not regress.
out, _ = scope(["o/keep", "o/unmaintained"], {"o/keep"}, set())
ok("non-maintained repo still dropped (gm-ar1hboe)", out == ["o/keep"], f"got {out}")

# Both filters at once.
out, _ = scope(["o/keep", "o/unmaintained", "o/denied"], {"o/keep", "o/denied"}, {"o/denied"})
ok("both filters compose", out == ["o/keep"], f"got {out}")

# Emptying the scope must yield [] — a no-op order, never a silent fallback to
# the default repo. Same contract gm-ar1hboe established.
out, _ = scope(["o/denied"], {"o/denied"}, {"o/denied"})
ok("all-denied scope returns [] not a default fallback", out == [], f"got {out}")

# Guard the actual production policy, so this cannot silently rot if the
# DENY_REPOS list or OFClient's flags change.
spec2 = importlib.util.spec_from_file_location(
    "rp", pathlib.Path(sys.argv[1]).parent / "repo-policy.py")
rp = importlib.util.module_from_spec(spec2); spec2.loader.exec_module(rp)
p = rp.policy_for("OakfernStudios/OFClient")
ok("OFClient is still the maintained+denied case this guards",
   p.get("is_denied_repo") is True and p.get("is_maintained_repo") is True,
   f"policy={p.get('is_denied_repo')}/{p.get('is_maintained_repo')}")

print(f"\ndeny-scope: {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
