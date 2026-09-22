#!/usr/bin/env python3
"""census-autofix — mechanically bump gascity's resource-census baselines
when a fix-executor's local gate check fails ONLY on a source-resource-census
growth ratchet (gm-y56ajm).

THE GAP THIS CLOSES
-------------------
gascity's internal/testpolicy/resourcecensus package ratchets a handful of
"you may not add more of resource X in scope Y" baselines, checked in TWO
places that must always agree byte-for-byte: the Go bootstrapPolicy literal
(internal/testpolicy/resourcecensus/census.go) and test/test-resources.toml.
A fix-executor commit that adds a new Go test file legitimately grows one of
these counts (e.g. one more os.Getwd() call), which makes
TestRepositoryLedgerMatchesCensusAndDocumentation fail with a precise,
mechanical message naming the exact scope/resource/old-baseline/new-actual
values. Today that failure is indistinguishable, downstream, from any other
gate failure: fx_gate_check (run-pr.sh) escalates to a human hold, discarding
the fix-executor's otherwise-correct work over what the error message itself
already fully specifies how to repair.

WHAT THIS SCRIPT DOES AND DOES NOT DO
--------------------------------------
This is the "cheapest stopgap" shape the bead's own author proposed and
ranked first: parse the failing gate's log for the ratchet's own
"<X> resource census grew: ..." lines, find the ONE row in test-resources.toml
those values must refer to, apply the identical bump to that row AND its
mirror entry in census.go's bootstrapPolicy literal, and report what it did.
It refuses (exits 2, writes nothing) rather than guess whenever:
  - any log line reports the OTHER ratchet direction ("baseline is stale" —
    an available *reduction*, which is a human/process call about whether to
    bank the improvement, never mechanical),
  - the log's failing-test set is anything other than exactly
    TestRepositoryLedgerMatchesCensusAndDocumentation (a mixed failure is not
    the narrow single-cause case this exists for),
  - a "grew" line's (scope, resource, old baseline_calls, old baseline_files)
    does not identify EXACTLY ONE row in test-resources.toml, or the matched
    TOML row's (family, owner_bead, old baseline_calls, old baseline_files)
    does not identify EXACTLY ONE mirrored struct literal in census.go.

Matching on the OLD baseline values (not just scope+resource) matters
because the same nominal (scope, resource) pair legitimately appears as
independent, independently-owned rows in more than one ledger category at
once (e.g. a `[[debt]]` row and a `[[small_debt]]` row can both cover
scope=cmd/gc+untagged resource=cwd) — scope+resource alone does not uniquely
identify a row, but scope+resource+old-baseline does in every case actually
observed, and the rare residual collision fails closed rather than patching
the wrong row.

Deliberately NOT attempted here: regenerating TESTING.md's checked ledger
table (a separate `go test -update` invocation — see census-autofix-lib.sh),
touching any row this script did not find already established with an
owner, or creating new rows. Both files are edited with the smallest
possible text substitution (two integer lines per matched row) — never a
structured re-serialization — so the resulting diff is exactly what a human
making this same fix by hand would have written.

CLI: ``python3 census-autofix.py apply --log LOG --census-go PATH --toml PATH``
reads LOG from disk, and on a fully-unambiguous match rewrites --census-go
and --toml in place and prints a JSON summary to stdout. Any ineligibility
or ambiguity exits 2 with a JSON {"eligible": false, "reason": ...} on
stdout and touches neither file. Exits 1 on a usage/IO error.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass, field

TEST_NAME = "TestRepositoryLedgerMatchesCensusAndDocumentation"

_FAIL_LINE_RE = re.compile(r"^--- FAIL: (\S+)", re.MULTILINE)

_STALE_RE = re.compile(r"(?:Small|source) resource census baseline is stale:")

_GREW_RE = re.compile(
    r"(?P<family>Small resource census|source resource census) grew: "
    r"scope=(?P<scope>\S+) resource=(?P<resource>\S+) "
    r"calls=(?P<calls>\d+) \(baseline (?P<base_calls>\d+)\), "
    r"files=(?P<files>\d+) \(baseline (?P<base_files>\d+)\)"
)

# test-resources.toml array-table names eligible for each message family.
# "source resource census grew" comes from validateBaseline, shared by BOTH
# the audit_baseline and debt loops in validateAgainstPolicy — the message
# text alone cannot tell them apart, so both are searched. "Small resource
# census grew" comes from the distinct validateSmallBaseline, called only
# for small_debt rows.
_CANDIDATE_TABLES = {
    "Small resource census": ["small_debt"],
    "source resource census": ["audit_baseline", "debt"],
}
# Mirrored Go slice field name (bootstrapPolicy = Ledger{...}) for each TOML
# array-table name.
_TOML_TABLE_TO_GO_FIELD = {
    "audit_baseline": "AuditBaseline",
    "debt": "Debt",
    "small_debt": "SmallDebt",
}


@dataclass
class GrowLine:
    small: bool
    scope: str
    resource: str
    new_calls: int
    old_calls: int
    new_files: int
    old_files: int


@dataclass
class Ineligible(Exception):
    reason: str


@dataclass
class TomlRow:
    table: str
    owner_bead: str
    baseline_calls: int
    baseline_files: int
    calls_line_idx: int  # 0-based index into the file's lines
    files_line_idx: int


@dataclass
class GoRow:
    field: str  # AuditBaseline | Debt | SmallDebt
    owner_bead: str
    baseline_calls: int
    baseline_files: int
    calls_line_idx: int
    files_line_idx: int


@dataclass
class Resolution:
    grow: GrowLine
    toml_row: TomlRow
    go_row: GoRow


def extract_failure_signal(log_text: str) -> list[GrowLine]:
    """Parse a gate log for census-autofix eligibility.

    Raises Ineligible with a human-readable reason on anything but a clean,
    growth-only, single-test failure. Returns the list of GrowLine matches
    (non-empty) on success.
    """
    fail_names = sorted(set(_FAIL_LINE_RE.findall(log_text)))
    if not fail_names:
        raise Ineligible("no '--- FAIL: <test>' line found in the gate log")
    if fail_names != [TEST_NAME]:
        raise Ineligible(f"failing test set is {fail_names}, not exactly [{TEST_NAME}]")
    if _STALE_RE.search(log_text):
        raise Ineligible("a 'baseline is stale' line is present — a reduction is a human call, not mechanical")
    grows = [
        GrowLine(
            small=m.group("family").startswith("Small"),
            scope=m.group("scope"),
            resource=m.group("resource"),
            new_calls=int(m.group("calls")),
            old_calls=int(m.group("base_calls")),
            new_files=int(m.group("files")),
            old_files=int(m.group("base_files")),
        )
        for m in _GREW_RE.finditer(log_text)
    ]
    if not grows:
        raise Ineligible("no 'resource census grew' line found in the gate log")
    return grows


# --- test-resources.toml row scanning -------------------------------------

_TOML_TABLE_HEADER_RE = re.compile(r'^\[\[(\w+)\]\]\s*$')
_TOML_FIELD_RE = {
    "scope": re.compile(r'^scope\s*=\s*"([^"]*)"\s*$'),
    "resource": re.compile(r'^resource\s*=\s*"([^"]*)"\s*$'),
    "baseline_calls": re.compile(r'^baseline_calls\s*=\s*(\d+)\s*$'),
    "baseline_files": re.compile(r'^baseline_files\s*=\s*(\d+)\s*$'),
    "owner_bead": re.compile(r'^owner_bead\s*=\s*"([^"]*)"\s*$'),
}


def scan_toml_rows(lines: list[str]) -> list[TomlRow]:
    """Scan test-resources.toml's lines into TomlRow entries.

    Only the fields this script needs are extracted. A row missing any of
    them is silently skipped (it simply cannot be matched against) rather
    than treated as a parse error — this script only ever needs to find
    rows, never validate the whole manifest (Validate() already does that).
    """
    rows: list[TomlRow] = []
    table = None
    current: dict = {}
    calls_idx = files_idx = None

    def flush():
        if table is None:
            return
        if (
            "baseline_calls" in current
            and "baseline_files" in current
            and "owner_bead" in current
            and calls_idx is not None
            and files_idx is not None
        ):
            rows.append(
                TomlRow(
                    table=table,
                    owner_bead=current["owner_bead"],
                    baseline_calls=current["baseline_calls"],
                    baseline_files=current["baseline_files"],
                    calls_line_idx=calls_idx,
                    files_line_idx=files_idx,
                )
            )

    for idx, raw in enumerate(lines):
        line = raw.rstrip("\n")
        header = _TOML_TABLE_HEADER_RE.match(line)
        if header:
            flush()
            table = header.group(1)
            current = {}
            calls_idx = files_idx = None
            continue
        if table is None:
            continue
        m = _TOML_FIELD_RE["baseline_calls"].match(line)
        if m:
            current["baseline_calls"] = int(m.group(1))
            calls_idx = idx
            continue
        m = _TOML_FIELD_RE["baseline_files"].match(line)
        if m:
            current["baseline_files"] = int(m.group(1))
            files_idx = idx
            continue
        m = _TOML_FIELD_RE["owner_bead"].match(line)
        if m:
            current["owner_bead"] = m.group(1)
            continue
    flush()
    return rows


# --- census.go row scanning -------------------------------------------------

_GO_SECTION_START_RE = re.compile(r'^\t(AuditBaseline|Debt|SmallDebt): \[\]Baseline\{\s*$')
_GO_ROW_OPEN_RE = re.compile(r'^\t\t\{\s*$')
_GO_ROW_CLOSE_RE = re.compile(r'^\t\t\},?\s*$')
_GO_FIELD_RE = {
    "BaselineCalls": re.compile(r'^\t\t\tBaselineCalls:\s+(\d+),\s*$'),
    "BaselineFiles": re.compile(r'^\t\t\tBaselineFiles:\s+(\d+),\s*$'),
    "OwnerBead": re.compile(r'^\t\t\tOwnerBead:\s+"([^"]*)",\s*$'),
}


def scan_go_rows(lines: list[str]) -> list[GoRow]:
    """Scan census.go's lines for Baseline{...} literals inside the three
    bootstrapPolicy slice fields this script cares about.

    Deliberately anchored on Go source TEXT (tab indentation, exact field
    layout confirmed by direct inspection), never on a Go parser — the goal
    is the smallest possible diff to an already-known-good file, not a
    general Go editor.
    """
    rows: list[GoRow] = []
    section = None
    in_row = False
    current: dict = {}
    calls_idx = files_idx = None

    def flush():
        if (
            section is not None
            and "BaselineCalls" in current
            and "BaselineFiles" in current
            and "OwnerBead" in current
            and calls_idx is not None
            and files_idx is not None
        ):
            rows.append(
                GoRow(
                    field=section,
                    owner_bead=current["OwnerBead"],
                    baseline_calls=current["BaselineCalls"],
                    baseline_files=current["BaselineFiles"],
                    calls_line_idx=calls_idx,
                    files_line_idx=files_idx,
                )
            )

    for idx, raw in enumerate(lines):
        line = raw.rstrip("\n")
        start = _GO_SECTION_START_RE.match(line)
        if start:
            section = start.group(1)
            in_row = False
            current = {}
            calls_idx = files_idx = None
            continue
        if section is None:
            continue
        # A field line at one-tab indentation (not two/three) that isn't a
        # recognized section start ends the current section — the slice
        # literal has closed.
        if line.startswith("\t") and not line.startswith("\t\t") and not start:
            section = None
            in_row = False
            continue
        if _GO_ROW_OPEN_RE.match(line):
            in_row = True
            current = {}
            calls_idx = files_idx = None
            continue
        if _GO_ROW_CLOSE_RE.match(line):
            if in_row:
                flush()
            in_row = False
            continue
        if not in_row:
            continue
        m = _GO_FIELD_RE["BaselineCalls"].match(line)
        if m:
            current["BaselineCalls"] = int(m.group(1))
            calls_idx = idx
            continue
        m = _GO_FIELD_RE["BaselineFiles"].match(line)
        if m:
            current["BaselineFiles"] = int(m.group(1))
            files_idx = idx
            continue
        m = _GO_FIELD_RE["OwnerBead"].match(line)
        if m:
            current["OwnerBead"] = m.group(1)
            continue
    return rows


def resolve(grow: GrowLine, toml_lines: list[str], go_lines: list[str]) -> Resolution:
    family = "Small resource census" if grow.small else "source resource census"
    candidate_tables = _CANDIDATE_TABLES[family]

    toml_rows = scan_toml_rows(toml_lines)
    toml_matches = [
        r
        for r in toml_rows
        if r.table in candidate_tables
        and r.baseline_calls == grow.old_calls
        and r.baseline_files == grow.old_files
    ]
    # scope/resource aren't tracked on TomlRow (matching is on table +
    # baseline values + owner_bead, which the scan already narrows enough
    # for every case observed) — but re-check scope/resource textually as
    # a cheap extra guard against a coincidental baseline-value collision.
    toml_matches = [
        r for r in toml_matches if _row_scope_resource_matches(toml_lines, r, grow)
    ]
    if len(toml_matches) != 1:
        raise Ineligible(
            f"{len(toml_matches)} test-resources.toml rows match scope={grow.scope} "
            f"resource={grow.resource} baseline_calls={grow.old_calls} "
            f"baseline_files={grow.old_files} in tables {candidate_tables} (need exactly 1)"
        )
    toml_row = toml_matches[0]

    go_field = _TOML_TABLE_TO_GO_FIELD[toml_row.table]
    go_rows = scan_go_rows(go_lines)
    go_matches = [
        r
        for r in go_rows
        if r.field == go_field
        and r.owner_bead == toml_row.owner_bead
        and r.baseline_calls == grow.old_calls
        and r.baseline_files == grow.old_files
    ]
    if len(go_matches) != 1:
        raise Ineligible(
            f"{len(go_matches)} census.go {go_field} rows match owner_bead={toml_row.owner_bead!r} "
            f"baseline_calls={grow.old_calls} baseline_files={grow.old_files} (need exactly 1)"
        )
    return Resolution(grow=grow, toml_row=toml_row, go_row=go_matches[0])


def _row_scope_resource_matches(toml_lines: list[str], row: TomlRow, grow: GrowLine) -> bool:
    # The row's [[table]] header is the nearest preceding header line; scope
    # and resource are the next two `key = "value"` lines after it in every
    # observed file (fixed field order). Re-scan locally rather than
    # threading scope/resource through TomlRow, to keep scan_toml_rows'
    # contract minimal.
    start = row.calls_line_idx
    # Walk backward to the enclosing [[table]] header.
    i = start
    while i >= 0 and not _TOML_TABLE_HEADER_RE.match(toml_lines[i].rstrip("\n")):
        i -= 1
    scope_val = resource_val = None
    for j in range(i + 1, min(start + 1, len(toml_lines))):
        line = toml_lines[j].rstrip("\n")
        m = _TOML_FIELD_RE["scope"].match(line)
        if m:
            scope_val = m.group(1)
        m = _TOML_FIELD_RE["resource"].match(line)
        if m:
            resource_val = m.group(1)
    return scope_val == grow.scope and resource_val == grow.resource


def apply_fix(census_go_path: str, toml_path: str, log_text: str) -> dict:
    grows = extract_failure_signal(log_text)

    with open(toml_path, encoding="utf-8") as f:
        toml_lines = f.readlines()
    with open(census_go_path, encoding="utf-8") as f:
        go_lines = f.readlines()

    resolutions = [resolve(g, toml_lines, go_lines) for g in grows]

    # All resolved — now apply every edit. Two-pass (resolve-then-apply) so
    # a later ambiguous line can never leave an earlier edit half-applied.
    applied = []
    for res in resolutions:
        toml_lines[res.toml_row.calls_line_idx] = _replace_int(
            toml_lines[res.toml_row.calls_line_idx], res.grow.new_calls
        )
        toml_lines[res.toml_row.files_line_idx] = _replace_int(
            toml_lines[res.toml_row.files_line_idx], res.grow.new_files
        )
        go_lines[res.go_row.calls_line_idx] = _replace_int(
            go_lines[res.go_row.calls_line_idx], res.grow.new_calls
        )
        go_lines[res.go_row.files_line_idx] = _replace_int(
            go_lines[res.go_row.files_line_idx], res.grow.new_files
        )
        applied.append(
            {
                "scope": res.grow.scope,
                "resource": res.grow.resource,
                "table": res.toml_row.table,
                "go_field": res.go_row.field,
                "owner_bead": res.toml_row.owner_bead,
                "baseline_calls": [res.grow.old_calls, res.grow.new_calls],
                "baseline_files": [res.grow.old_files, res.grow.new_files],
            }
        )

    with open(toml_path, "w", encoding="utf-8") as f:
        f.writelines(toml_lines)
    with open(census_go_path, "w", encoding="utf-8") as f:
        f.writelines(go_lines)

    return {"eligible": True, "applied": applied}


def _replace_int(line: str, new_value: int) -> str:
    return re.sub(r"\d+", str(new_value), line, count=1)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Bump gascity resource-census baselines from a gate log's own growth-ratchet message."
    )
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_apply = sub.add_parser("apply", help="Parse LOG and, if unambiguous, patch --census-go and --toml in place.")
    p_apply.add_argument("--log", required=True, help="Path to the failing gate's captured log.")
    p_apply.add_argument("--census-go", required=True, dest="census_go", help="Path to census.go.")
    p_apply.add_argument("--toml", required=True, help="Path to test-resources.toml.")
    args = parser.parse_args(argv)

    try:
        with open(args.log, encoding="utf-8", errors="replace") as f:
            log_text = f.read()
    except OSError as exc:
        sys.stderr.write(f"census-autofix: cannot read log {args.log}: {exc}\n")
        return 1

    try:
        result = apply_fix(args.census_go, args.toml, log_text)
    except Ineligible as exc:
        json.dump({"eligible": False, "reason": exc.reason}, sys.stdout)
        sys.stdout.write("\n")
        return 2
    except OSError as exc:
        sys.stderr.write(f"census-autofix: {exc}\n")
        return 1

    json.dump(result, sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
