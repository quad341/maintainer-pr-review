#!/usr/bin/env python3
"""Stack-aware synthesis support — gm-b2hf31 phase 2.

Pure-function helpers consumed by stack-review.sh and run-pr.sh. No
gh/git/claude calls happen here — this module only:

  - builds the synthesis input file (prompt + stack context)
  - parses the synthesis output into per-PR sub-verdicts
  - computes the cache key + path for a given stack
  - reads/writes the synthesis cache JSON

The actual LLM invocation lives in stack-review.sh (which writes the
input via `build_input`, runs claude-fallback, then calls `parse_output`
on the result). This split keeps the test surface deterministic — tests
exercise build/parse/cache directly with fixtures, no network.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

VALID_CATEGORIES = {
    "auto-merge",
    "fix-merge",
    "cherry-pick",
    "request-changes",
    "close-superseded",
}

# gm-z7bfq: the per-PR critical-path judgement the arch gate reads. Kept in
# lockstep with the case block in review-pr.sh (search CRITICAL_PATH_CHANGE) —
# same three canonical values, same leading-token match so a trailing rationale
# ("behavior-preserving — refactor only") still resolves. An unlisted or
# unrecognised PR yields "", which the gate reads as "no judgement recorded".
VALID_CRITICAL_PATH = ("behavior-preserving", "fundamental", "n/a")


@dataclass(frozen=True)
class StackMember:
    """One PR's slot in a stack. Only fields the synthesizer / cache need.

    `head_oid` is what changes when the contributor pushes — it gates
    cache invalidation. `position` is the 0-indexed depth from the
    stack bottom (set by phase 1's detect_stacks).
    """
    number: int
    head_oid: str
    position: int
    title: str = ""
    author_login: str = ""
    base_ref: str = ""
    head_ref: str = ""
    mergeable: str = ""
    # ga-0i14tr: read from this member's own review-decision.json.pr_state by
    # the bash caller, not derived here. "" means the caller didn't supply it
    # (older members.json, or a test fixture) — distinct from a real "unknown"/
    # "undeclared" state, which build_input applies as the display fallback.
    ci_status: str = ""
    test_evidence: str = ""
    test_evidence_phrase: str = ""


def cache_key(repo: str, stack_id: int, members: Iterable[StackMember]) -> str:
    """SHA-256 of the sorted (pr_number, head_oid) pairs. Any push to any
    member changes the hash. Returns a 16-char hex prefix (collision risk
    is negligible at the per-stack scope)."""
    pairs = sorted((m.number, m.head_oid) for m in members)
    payload = json.dumps([repo, stack_id, pairs], sort_keys=True).encode()
    return hashlib.sha256(payload).hexdigest()[:16]


def cache_path(state_root: Path, repo: str, stack_id: int, key: str) -> Path:
    """Cache location under the mpr state root. Layout:

        <state_root>/stacks/<repo_slug>/<stack_id>/<key>/synthesis.json

    `repo_slug` replaces '/' with '__' so the path is filesystem-safe
    on any OS.
    """
    repo_slug = repo.replace("/", "__")
    return state_root / "stacks" / repo_slug / str(stack_id) / key / "synthesis.json"


def build_input(
    prompt_text: str,
    repo: str,
    stack_id: int,
    members: list[StackMember],
    full_stack_diff: str,
    repo_info: dict,
    per_pr_intakes: dict[int, str],
    topology: str = "base_head",
) -> str:
    """Assemble the stack synthesis input file content.

    `prompt_text` is the contents of synthesis-prompt-stack.txt.
    `members` MUST be sorted bottom-first (position 0 first).
    `per_pr_intakes[pr_number]` is the concatenated 3-reviewer intake
    block for that PR (the caller assembles it; this function does not
    re-fetch).

    `topology` ("base_head" | "flattened") only controls how the diff is
    LABELLED for the model: a base_head stack's diff is the cumulative
    bottom.base...top.head; a flattened stack's diff is the per-member
    union (the caller built whichever one matches). An accurate label
    matters because the members all sit on the default branch in a
    flattened stack, so "cumulative bottom.base...top.head" would be a
    false description.

    `members[*].ci_status` / `.test_evidence` / `.test_evidence_phrase`
    (ga-0i14tr) are whatever the bash caller read off each member's own
    review-decision.json at build time — same staleness contract as the
    reused-intake text they travel alongside (a member reused because its
    head_oid didn't change carries whatever CI reading its last run saw).
    Not part of cache_key(): a CI-only flip at a fixed head_oid does not
    invalidate the cached verdict today, matching the pre-existing intake
    reuse behavior rather than adding a new staleness rule.

    Output is a single string ready to be redirected to claude-fallback's
    stdin.
    """
    parts: list[str] = [prompt_text.rstrip(), ""]
    parts.append(f"STACK ID: {stack_id} (bottom PR number)")
    parts.append(f"REPO: {repo}")
    parts.append(f"STACK SIZE: {len(members)}")
    parts.append("")
    parts.append("STACK MEMBERS (bottom → top)")
    parts.append("```json")
    parts.append(json.dumps(
        [
            {
                "position": m.position,
                "number": m.number,
                "title": m.title,
                "author": m.author_login,
                "head_oid": m.head_oid,
                "base_ref": m.base_ref,
                "head_ref": m.head_ref,
                "mergeable": m.mergeable,
                "ci_status": m.ci_status,
                "test_evidence": m.test_evidence,
            }
            for m in members
        ],
        indent=2,
    ))
    parts.append("```")
    parts.append("")
    parts.append("CI / TEST EVIDENCE PER MEMBER (deterministic — not model output, trust this)")
    for m in members:
        ci = m.ci_status or "unknown"
        te_phrase = m.test_evidence_phrase or "tests: unknown"
        parts.append(f"- #{m.number} (position {m.position}): ci={ci}; {te_phrase}")
    parts.append(
        "This is a SEPARATE question from the diff/intake content below. \"ci\" is "
        "whether anything is red on that member's own head (a SKIPPED check "
        "counts as success there); the tests reading is whether this code was "
        "actually exercised — a member can be all-green and completely "
        "untested. A stack verdict must not let a clean overall diff paper "
        "over one member's red CI or missing test evidence: name the specific "
        "PR number in ## Per-PR Verdicts and let it bear on THAT member's own "
        "category, even when the rest of the stack is fine."
    )
    parts.append("")
    parts.append("REPO INFO")
    parts.append("```json")
    parts.append(json.dumps(repo_info, indent=2))
    parts.append("```")
    parts.append("")
    if topology == "flattened":
        parts.append(
            "FULL STACK DIFF (per-member union — each member branches off the "
            "default branch; one section per PR, bottom → top)"
        )
    else:
        parts.append("FULL STACK DIFF (cumulative: bottom.base ... top.head)")
    parts.append("```diff")
    parts.append(full_stack_diff.rstrip())
    parts.append("```")
    parts.append("")

    for m in members:
        intake = per_pr_intakes.get(m.number, "(no intake captured for this PR)")
        parts.append(f"=== PR #{m.number} INTAKE (position {m.position}) ===")
        parts.append(intake.rstrip())
        parts.append("")

    return "\n".join(parts) + "\n"


_PER_PR_LINE = re.compile(
    r"^\s*-\s*#(?P<num>\d+)\s*[—\-]+\s*(?P<cat>[a-z\-]+)\s*[—\-]+\s*(?P<rationale>.*\S)?\s*$",
)

# gm-z7bfq: `- #1234 — behavior-preserving`. Deliberately looser than
# _PER_PR_LINE: the rationale is optional (the prompt asks for value only), and
# everything after the dash is captured raw so _canon_critical_path can do the
# leading-token match rather than the regex rejecting a trailing explanation.
_PER_PR_CPC_LINE = re.compile(
    r"^\s*-\s*#(?P<num>\d+)\s*[—\-:]+\s*(?P<value>\S.*?)\s*$",
)


def _canon_critical_path(raw: str) -> str:
    """Canonicalise one critical-path answer to "" or a VALID_CRITICAL_PATH token.

    Mirrors review-pr.sh's case block exactly, including its ordering
    subtlety: `behavior-preserving` is tested BEFORE `fundamental` so that
    neither prefix-shadows the other, and the `n/a` arm also accepts the
    bare `na` / `none` spellings the single-PR parser accepts. Anything
    else — including an empty string — collapses to "", which the arch gate
    reads as "no judgement recorded".
    """
    val = (raw or "").strip().lower().lstrip("*`_ ").strip()
    if val.startswith("behavior-preserving"):
        return "behavior-preserving"
    if val.startswith("fundamental"):
        return "fundamental"
    if val.startswith("n/a") or val in {"na", "none"}:
        return "n/a"
    return ""


def _extract_section(text: str, heading: str) -> str:
    """Pull the body of a `## <heading>` section (everything up to the
    next `## `). Returns "" if the heading isn't present."""
    pattern = re.compile(
        rf"(?:^|\n)##\s+{re.escape(heading)}\s*\n(.*?)(?=\n##\s|\Z)",
        re.DOTALL,
    )
    m = pattern.search(text)
    return m.group(1).strip() if m else ""


def parse_output(output_text: str, stack_members: list[StackMember]) -> dict:
    """Parse a stack synthesis output into a structured verdict.

    Returns a dict:
      {
        "stack_category": "auto-merge"|"fix-merge"|...,
        "confidence": "high"|"medium"|"low"|"",
        "ambiguous": "yes"|"no",            # scope/intent self-flag (gm-rah973)
        "ambiguity_line": "<one-line reason when ambiguous=yes, else ''>",
        "per_pr": {
            <pr_number>: {
                "category": "<cat>",
                "rationale": "<one-liner>",
                "source": "synthesis" | "fallback-to-stack-category",
                # gm-z7bfq: "" when the synthesizer did not answer for this PR.
                "critical_path_change": "fundamental"|"behavior-preserving"|"n/a"|"",
            },
            ...
        },
        "dependencies": ["#1234", ...],
        "disagreement_notes": "...",
        "top_findings": "...",
        "test_coverage": "...",
        "fix_plan": "...",
        "contributor_draft": "...",
        "raw_per_pr_verdicts": "<the ## Per-PR Verdicts section body verbatim>",
      }

    For any stack member not mentioned in `## Per-PR Verdicts`, its
    sub-verdict falls back to the stack-wide category (per the design
    doc — section "Parser rules").
    """
    stack_category_raw = _extract_section(output_text, "Category").strip().lower()
    stack_category = stack_category_raw.splitlines()[0].strip() if stack_category_raw else ""
    if stack_category not in VALID_CATEGORIES:
        # Best-effort: try to find a valid category token on the first line.
        for tok in stack_category.split():
            if tok in VALID_CATEGORIES:
                stack_category = tok
                break
        else:
            stack_category = ""

    confidence_raw = _extract_section(output_text, "Confidence").strip().lower()
    confidence = confidence_raw.splitlines()[0].strip() if confidence_raw else ""
    if confidence not in {"high", "medium", "low"}:
        confidence = ""

    # Scope/intent self-flag (gm-rah973). First non-blank line is the yes/no
    # flag; remainder is the one-line reason. A leading "yes" (optionally with
    # an inline reason) flags the stack as a genuine operator-discussion case.
    ambiguous_lines = [
        ln.strip()
        for ln in _extract_section(output_text, "Ambiguous").splitlines()
        if ln.strip()
    ]
    if ambiguous_lines and ambiguous_lines[0].lower().startswith("yes"):
        ambiguous = "yes"
        first_rest = ambiguous_lines[0][3:].lstrip(" \t-—:.")
        rest = ([first_rest] if first_rest else []) + ambiguous_lines[1:]
        ambiguity_line = " ".join(rest).strip()
    else:
        ambiguous = "no"
        ambiguity_line = ""

    per_pr_section = _extract_section(output_text, "Per-PR Verdicts")
    per_pr: dict[int, dict] = {}
    for line in per_pr_section.splitlines():
        match = _PER_PR_LINE.match(line)
        if not match:
            continue
        num = int(match.group("num"))
        cat = match.group("cat").strip()
        if cat not in VALID_CATEGORIES:
            continue
        per_pr[num] = {
            "category": cat,
            "rationale": (match.group("rationale") or "").strip(),
            "source": "synthesis",
        }

    # gm-z7bfq: per-PR critical-path judgement, parsed from its own section.
    # A SEPARATE section rather than a fourth field on the verdict bullet, so
    # that a synthesizer omitting it degrades to today's behaviour ("" => the
    # gate re-runs) instead of breaking category parsing for the whole stack.
    cpc_by_pr: dict[int, str] = {}
    for line in _extract_section(output_text, "Critical Path Change").splitlines():
        match = _PER_PR_CPC_LINE.match(line)
        if not match:
            continue
        canon = _canon_critical_path(match.group("value"))
        if canon:
            cpc_by_pr[int(match.group("num"))] = canon

    # Fallback: every stack member must appear. Missing → use stack category.
    for m in stack_members:
        if m.number not in per_pr:
            per_pr[m.number] = {
                "category": stack_category or "request-changes",
                "rationale": (
                    "fallback: synthesizer did not list this PR; using "
                    "stack-wide category."
                ),
                "source": "fallback-to-stack-category",
            }

    # Attach the critical-path answer to every member, including the ones that
    # fell back above. NOT defaulted to a canonical value when the synthesizer
    # stayed silent: "" is the honest record of a question that went unanswered,
    # and inventing an answer here is precisely the "silence as consent" move
    # this bead exists to avoid.
    for m in stack_members:
        per_pr[m.number]["critical_path_change"] = cpc_by_pr.get(m.number, "")

    dependencies_block = _extract_section(output_text, "Dependencies").strip()
    if dependencies_block.lower() == "none":
        dependencies: list[str] = []
    else:
        dependencies = [
            ln.strip()
            for ln in dependencies_block.splitlines()
            if ln.strip().startswith("#")
        ]

    return {
        "stack_category": stack_category,
        "confidence": confidence,
        "ambiguous": ambiguous,
        "ambiguity_line": ambiguity_line,
        "per_pr": per_pr,
        "dependencies": dependencies,
        "disagreement_notes": _extract_section(output_text, "Disagreement Notes"),
        "top_findings": _extract_section(output_text, "Top Findings"),
        "test_coverage": _extract_section(output_text, "Test Coverage"),
        "fix_plan": _extract_section(output_text, "Fix Plan"),
        "contributor_draft": _extract_section(output_text, "Contributor Draft"),
        "raw_per_pr_verdicts": per_pr_section,
    }


def read_cache(state_root: Path, repo: str, stack_id: int, key: str) -> dict | None:
    """Return cached parsed verdict dict, or None on miss / corrupt JSON."""
    p = cache_path(state_root, repo, stack_id, key)
    if not p.exists():
        return None
    try:
        return json.loads(p.read_text())
    except (OSError, json.JSONDecodeError):
        return None


def write_cache(state_root: Path, repo: str, stack_id: int, key: str, verdict: dict) -> Path:
    """Persist the parsed verdict to the cache. Returns the file path
    written."""
    p = cache_path(state_root, repo, stack_id, key)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(verdict, indent=2, sort_keys=True) + "\n")
    return p


# ---------------- CLI shim ----------------
#
# `stack-review.sh` shells out to this module rather than re-implementing
# the cache layout in bash. Subcommands:
#
#   key      — print the cache_key for a stack
#   path     — print the absolute cache_path for a (repo, stack_id, key)
#   parse    — parse a stack synthesis output file → JSON verdict on stdout
#   build    — build the synthesis input file → stdout
#   cache-get — print cache JSON if hit, exit nonzero if miss
#   cache-put — write cache from verdict JSON on stdin
#
# Subcommands take their structured inputs as JSON files (stack members,
# repo info, intakes) rather than long argv to avoid ARG_MAX. Output
# goes to stdout / files as documented per subcommand.


def _load_members(path: Path) -> list[StackMember]:
    raw = json.loads(path.read_text())
    members = [StackMember(**item) for item in raw]
    members.sort(key=lambda m: m.position)
    return members


def _cli() -> int:
    p = argparse.ArgumentParser(description="Stack-synthesis helper (gm-b2hf31 phase 2)")
    p.add_argument("--state-root", type=Path,
                   help="Absolute path to .gc/state/maintainer-pr-review/")
    sub = p.add_subparsers(dest="cmd", required=True)

    sp_key = sub.add_parser("key", help="print cache key for a stack")
    sp_key.add_argument("--repo", required=True)
    sp_key.add_argument("--stack-id", type=int, required=True)
    sp_key.add_argument("--members", type=Path, required=True,
                        help="JSON file: list of {number, head_oid, position, ...}")

    sp_path = sub.add_parser("path", help="print absolute cache path")
    sp_path.add_argument("--repo", required=True)
    sp_path.add_argument("--stack-id", type=int, required=True)
    sp_path.add_argument("--key", required=True)

    sp_build = sub.add_parser("build", help="build synthesis input, print to stdout")
    sp_build.add_argument("--prompt", type=Path, required=True)
    sp_build.add_argument("--repo", required=True)
    sp_build.add_argument("--stack-id", type=int, required=True)
    sp_build.add_argument("--topology", default="base_head",
                          help="stack shape: base_head (cumulative top.head "
                               "diff) or flattened (per-member union diff). "
                               "Controls only how the diff is LABELLED for the "
                               "model — the caller builds the actual diff.")
    sp_build.add_argument("--members", type=Path, required=True)
    sp_build.add_argument("--full-diff", type=Path, required=True)
    sp_build.add_argument("--repo-info", type=Path, required=True)
    sp_build.add_argument("--intakes", type=Path, required=True,
                          help="JSON file: {pr_number_string: intake_text}")

    sp_parse = sub.add_parser("parse", help="parse synthesis output → verdict JSON")
    sp_parse.add_argument("--members", type=Path, required=True)
    sp_parse.add_argument("--output", type=Path, required=True,
                          help="Synthesis output markdown file")

    sp_get = sub.add_parser("cache-get", help="print cache JSON on hit; exit 1 on miss")
    sp_get.add_argument("--repo", required=True)
    sp_get.add_argument("--stack-id", type=int, required=True)
    sp_get.add_argument("--key", required=True)

    sp_put = sub.add_parser("cache-put", help="write cache from verdict JSON on stdin")
    sp_put.add_argument("--repo", required=True)
    sp_put.add_argument("--stack-id", type=int, required=True)
    sp_put.add_argument("--key", required=True)

    args = p.parse_args()

    state_root = args.state_root
    if state_root is None and args.cmd in {"path", "cache-get", "cache-put"}:
        print("--state-root is required for path/cache-* subcommands", file=sys.stderr)
        return 2

    if args.cmd == "key":
        members = _load_members(args.members)
        print(cache_key(args.repo, args.stack_id, members))
        return 0

    if args.cmd == "path":
        print(str(cache_path(state_root, args.repo, args.stack_id, args.key)))
        return 0

    if args.cmd == "build":
        members = _load_members(args.members)
        prompt_text = args.prompt.read_text()
        full_diff = args.full_diff.read_text()
        repo_info = json.loads(args.repo_info.read_text())
        intakes_raw = json.loads(args.intakes.read_text())
        intakes = {int(k): v for k, v in intakes_raw.items()}
        sys.stdout.write(build_input(
            prompt_text, args.repo, args.stack_id, members,
            full_diff, repo_info, intakes, topology=args.topology,
        ))
        return 0

    if args.cmd == "parse":
        members = _load_members(args.members)
        output_text = args.output.read_text()
        verdict = parse_output(output_text, members)
        json.dump(verdict, sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
        return 0

    if args.cmd == "cache-get":
        v = read_cache(state_root, args.repo, args.stack_id, args.key)
        if v is None:
            return 1
        json.dump(v, sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
        return 0

    if args.cmd == "cache-put":
        verdict = json.load(sys.stdin)
        p = write_cache(state_root, args.repo, args.stack_id, args.key, verdict)
        print(str(p))
        return 0

    return 2


if __name__ == "__main__":
    sys.exit(_cli())
