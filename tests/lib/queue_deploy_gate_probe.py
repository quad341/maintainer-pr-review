"""Probe for test-queue-deploy-gate-retry.sh (ga-7c7fxy).

Drives order-review-queue.py::first_due_pr with a synthetic single-PR
candidate list and a stubbed gh commit-status call, to observe whether a PR
held for a deploy-gate publish (publish_status="held_for_deploy_gate",
last_status="processed" -- terminal under the pre-fix rule, which looks only
at last_status) becomes due again once release-gate/deploy-clearance goes to
success on its unchanged head.

argv: <order-review-queue.py> <cleared:yes|no> [author:fake-contributor]
prints two lines:
  DUE|NOT_DUE
  <number of gh status calls made>

The optional third arg overrides the PR's author login (default
"fake-contributor", which IS in GC_MPR_OWN_AUTHORS below -- i.e. "ours").
Pass a non-allowlisted login (e.g. "other-person") to simulate a PR that has
been reclassified as not-ours (gm-8pbn9s): deploy_gate_cleared() must then
short-circuit to cleared=True with ZERO status calls, regardless of the
`cleared` arg, so a held PR that is no longer ours becomes due again without
ever consulting a clearance status that was never meant for it.
"""
import importlib.util
import os
import pathlib
import sys
import types

# REDERIVE_ENABLED is captured from the environment at MODULE LOAD time (a
# module-level os.environ.get(...) assignment), so this must be set before
# exec_module. Disabling the arch-hold/CodeQL rederive tier keeps the probe
# scoped to the ordinary first_due_pr path — without it, first_due_pr falling
# through to rederive_due would also need arch_gate_version()/
# codeql_veto_version() stubbed for no reason relevant to this bug.
os.environ["MPR_QUEUE_REDERIVE"] = "0"

# GC_MPR_OWN_AUTHORS (gm-8pbn9s): deploy_gate_cleared() now short-circuits via
# is_our_own_pr() before ever looking at clearance status, so the probe must
# configure an allowlist for its "ours" cases (RED-1/RED-2) to keep exercising
# the same status/HEAD_OID logic they always have. Read fresh from the
# environment on every is_our_own_pr() call (unlike MPR_QUEUE_REDERIVE above),
# so setting it here before exec_module is only for tidiness, not a timing
# requirement.
os.environ["GC_MPR_OWN_AUTHORS"] = "fake-contributor"

spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

cleared = sys.argv[2] == "yes"
author = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else "fake-contributor"

REPO = "o/r"
HEAD_SHA = "deadbeef00"
PR = {
    "number": 42,
    "headRefOid": HEAD_SHA,
    "mergeable": "MERGEABLE",
    "url": "https://github.com/o/r/pull/42",
    "author": {"login": author},
}

status_calls = {"n": 0}


def fake_run(cmd, *a, **k):
    status_calls["n"] += 1
    body = (
        '{"statuses":[{"context":"release-gate/deploy-clearance","state":"success"}]}'
        if cleared
        else '{"statuses":[]}'
    )
    return types.SimpleNamespace(returncode=0, stdout=body, stderr="")


# Bypass fetch_open_prs/repos_from_env entirely with a synthetic candidate,
# and stub the shared run() helper (not global subprocess.run) so a real
# deploy_gate_cleared() implementation -- which must call run() to stay
# monkey-patchable -- is what gets exercised here.
m.queued_prs = lambda *a, **k: [(REPO, PR)]
m.run = fake_run

state = {
    "prs": {
        f"{REPO}#{PR['number']}": {
            "last_status": "processed",
            "publish_status": "held_for_deploy_gate",
            "publish_merged": False,
            "head_sha": HEAD_SHA,
        }
    }
}

result = m.first_due_pr(state, now=0)
print("DUE" if result is not None else "NOT_DUE")
print(status_calls["n"])
