#!/usr/bin/env bash
#
# test-census-autofix.sh — gm-y56ajm: census-autofix.py and its shell wrapper
# _fx_census_autofix (census-autofix-lib.sh), the mechanical repair for
# gascity's resource-census growth ratchet firing on a legitimate
# fix-executor commit. See both scripts' own module/header docstrings for
# the full detection/matching contract this exercises; this file does not
# repeat it.
#
# fx_gate_check's OWN dispatch logic (when it calls _fx_census_autofix, how
# it reacts to success/decline) is tested separately in
# test-fix-executor-gate-check.sh, entirely against a STUBBED
# _fx_census_autofix — by design, so that suite can pin fx_gate_check's own
# behavior without depending on gascity's exact file layout. Nothing there
# ever runs this mechanism's own body. Three layers here do exactly that,
# from the inside out:
#
#   PYTHON — imports scripts/census-autofix.py via importlib (mirrors
#            test-queue-diagnostics.sh's style) and exercises every pure
#            function directly: log parsing, TOML/Go row scanning, row
#            resolution and its ambiguity guards, and the two-pass apply.
#   CLI    — subprocess-level: the real `census-autofix.py apply` argv/exit
#            code/stdout-JSON contract, against real temp files.
#   SHELL  — _fx_census_autofix itself (census-autofix-lib.sh), sourced for
#            real and called directly against a real one-commit git repo
#            fixture (so its git-checkout-on-failure reverts run for real)
#            and a faked `go` binary on PATH (no real Go toolchain/gascity
#            checkout is available here). This closes a gap the other two
#            layers can't: the wrapper's own jq-based guards, its
#            gascity-shape file check, its `go test -update` invocation, and
#            its revert behavior had zero prior test coverage.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PACK_DIR/scripts/census-autofix.py"
CENSUS_LIB="$PACK_DIR/scripts/census-autofix-lib.sh"

echo "=== test-census-autofix (gm-y56ajm) ==="

# ===========================================================================
# PYTHON layer — pure-function tests via importlib
# ===========================================================================
python3 - "$SCRIPT" <<'PY'
import importlib.util
import os
import shutil
import sys
import tempfile

SCRIPT = sys.argv[1]
spec = importlib.util.spec_from_file_location("census_autofix", SCRIPT)
m = importlib.util.module_from_spec(spec)
# census-autofix.py's dataclasses (GrowLine, TomlRow, ...) resolve
# cls.__module__ via sys.modules.get(...) internally (e.g. for KW_ONLY
# sentinel checks) — that lookup returns None and crashes unless the module
# is registered in sys.modules before exec_module runs. This mirrors the
# canonical importlib "import a module from a path" recipe; without it, a
# freshly-loaded module containing @dataclass fails at decoration time.
sys.modules["census_autofix"] = m
spec.loader.exec_module(m)

fails = 0


def check(name, cond, detail=""):
    global fails
    if cond:
        print(f"  ok   {name}")
    else:
        fails += 1
        print(f"  FAIL {name} — {detail}")


TOML_BASE = (
    '[[audit_baseline]]\n'
    'scope = "all"\n'
    'resource = "subprocess"\n'
    'baseline_calls = 549\n'
    'baseline_files = 42\n'
    'owner_bead = "gm-abc111"\n'
    '\n'
    '[[debt]]\n'
    'scope = "cmd/gc+untagged"\n'
    'resource = "cwd"\n'
    'baseline_calls = 12\n'
    'baseline_files = 5\n'
    'owner_bead = "gm-def222"\n'
    '\n'
    '[[small_debt]]\n'
    'scope = "internal/api"\n'
    'resource = "fixed_sleep"\n'
    'baseline_calls = 404\n'
    'baseline_files = 112\n'
    'owner_bead = "gm-ghi333"\n'
)
TOML_BASE_LINES = TOML_BASE.splitlines(keepends=True)

GO_BASE = "\n".join(
    [
        "package resourcecensus",
        "",
        "var bootstrapPolicy = Ledger{",
        "\tVersion: 2,",
        "\tAuditBaseline: []Baseline{",
        "\t\t{",
        "\t\t\tScope:           ScopeAll,",
        "\t\t\tResource:        ResourceSubprocess,",
        "\t\t\tBaselineCalls:   549,",
        "\t\t\tBaselineFiles:   42,",
        '\t\t\tOwnerBead:       "gm-abc111",',
        "\t\t},",
        "\t},",
        "\tDebt: []Baseline{",
        "\t\t{",
        "\t\t\tScope:           ScopeCmdGCUntagged,",
        "\t\t\tResource:        ResourceCwd,",
        "\t\t\tBaselineCalls:   12,",
        "\t\t\tBaselineFiles:   5,",
        '\t\t\tOwnerBead:       "gm-def222",',
        "\t\t},",
        "\t},",
        "\tSmallDebt: []Baseline{",
        "\t\t{",
        "\t\t\tScope:           ScopeInternalAPI,",
        "\t\t\tResource:        ResourceFixedSleep,",
        "\t\t\tBaselineCalls:   404,",
        "\t\t\tBaselineFiles:   112,",
        '\t\t\tOwnerBead:       "gm-ghi333",',
        "\t\t},",
        "\t},",
        "}",
        "",
    ]
)
GO_BASE_LINES = GO_BASE.splitlines(keepends=True)

LOG_SINGLE_SOURCE_GROW = (
    "--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)\n"
    "    census_test.go:123: source resource census grew: scope=all resource=subprocess "
    "calls=551 (baseline 549), files=45 (baseline 42)\n"
    "FAIL\n"
)
LOG_SINGLE_SMALL_GROW = (
    "--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)\n"
    "    census_test.go:200: Small resource census grew: scope=internal/api resource=fixed_sleep "
    "calls=406 (baseline 404), files=113 (baseline 112)\n"
    "FAIL\n"
)
LOG_MULTI_GROW_ALL_THREE = (
    "--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)\n"
    "    census_test.go:123: source resource census grew: scope=all resource=subprocess "
    "calls=551 (baseline 549), files=45 (baseline 42)\n"
    "    census_test.go:140: source resource census grew: scope=cmd/gc+untagged resource=cwd "
    "calls=13 (baseline 12), files=6 (baseline 5)\n"
    "    census_test.go:200: Small resource census grew: scope=internal/api resource=fixed_sleep "
    "calls=406 (baseline 404), files=113 (baseline 112)\n"
    "FAIL\n"
)
LOG_STALE = (
    "--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)\n"
    "    census_test.go:150: source resource census baseline is stale: scope=all resource=subprocess "
    "calls=500 (baseline 549)\n"
    "FAIL\n"
)
LOG_NO_FAIL_LINE = "PASS\nok  \tgascity/internal/testpolicy/resourcecensus\t0.012s\n"
LOG_WRONG_TEST = (
    "--- FAIL: TestSomethingElseEntirely (0.00s)\n"
    "    some_test.go:10: assertion failed\n"
    "FAIL\n"
)
LOG_MIXED_FAILURE = (
    "--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)\n"
    "    census_test.go:123: source resource census grew: scope=all resource=subprocess "
    "calls=551 (baseline 549), files=45 (baseline 42)\n"
    "--- FAIL: TestSomethingElseEntirely (0.00s)\n"
    "    some_test.go:10: assertion failed\n"
    "FAIL\n"
)
LOG_FAIL_NO_GROW = (
    "--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)\n"
    "    census_test.go:99: some unrelated assertion failed\n"
    "FAIL\n"
)
LOG_FIRST_OK_SECOND_UNRESOLVABLE = (
    "--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)\n"
    "    census_test.go:123: source resource census grew: scope=all resource=subprocess "
    "calls=551 (baseline 549), files=45 (baseline 42)\n"
    "    census_test.go:140: source resource census grew: scope=nonexistent resource=nothing "
    "calls=99 (baseline 88), files=99 (baseline 88)\n"
    "FAIL\n"
)

# --- extract_failure_signal ------------------------------------------------

grows = m.extract_failure_signal(LOG_SINGLE_SOURCE_GROW)
check("extract.single_source_grow.count", len(grows) == 1, f"len={len(grows)}")
if grows:
    g = grows[0]
    check(
        "extract.single_source_grow.fields",
        (g.small, g.scope, g.resource, g.new_calls, g.old_calls, g.new_files, g.old_files)
        == (False, "all", "subprocess", 551, 549, 45, 42),
        str(g),
    )

grows = m.extract_failure_signal(LOG_SINGLE_SMALL_GROW)
check("extract.single_small_grow.count", len(grows) == 1, f"len={len(grows)}")
if grows:
    g = grows[0]
    check(
        "extract.single_small_grow.fields",
        (g.small, g.scope, g.resource, g.new_calls, g.old_calls, g.new_files, g.old_files)
        == (True, "internal/api", "fixed_sleep", 406, 404, 113, 112),
        str(g),
    )

grows = m.extract_failure_signal(LOG_MULTI_GROW_ALL_THREE)
check("extract.multi_grow_all_three.count", len(grows) == 3, f"len={len(grows)}")
if len(grows) == 3:
    check(
        "extract.multi_grow_all_three.order_and_families",
        [g.small for g in grows] == [False, False, True]
        and [g.scope for g in grows] == ["all", "cmd/gc+untagged", "internal/api"],
        str(grows),
    )

try:
    m.extract_failure_signal(LOG_STALE)
    check("extract.stale_present_declines", False, "did not raise")
except m.Ineligible as e:
    check("extract.stale_present_declines", "stale" in e.reason, e.reason)

try:
    m.extract_failure_signal(LOG_NO_FAIL_LINE)
    check("extract.no_fail_line_declines", False, "did not raise")
except m.Ineligible as e:
    check("extract.no_fail_line_declines", "no '--- FAIL" in e.reason, e.reason)

try:
    m.extract_failure_signal(LOG_WRONG_TEST)
    check("extract.wrong_test_only_declines", False, "did not raise")
except m.Ineligible as e:
    check("extract.wrong_test_only_declines", "not exactly" in e.reason, e.reason)

try:
    m.extract_failure_signal(LOG_MIXED_FAILURE)
    check("extract.mixed_failure_declines", False, "did not raise")
except m.Ineligible as e:
    check(
        "extract.mixed_failure_declines",
        "not exactly" in e.reason
        and "TestRepositoryLedgerMatchesCensusAndDocumentation" in e.reason
        and "TestSomethingElseEntirely" in e.reason,
        e.reason,
    )

try:
    m.extract_failure_signal(LOG_FAIL_NO_GROW)
    check("extract.fail_matches_no_grow_declines", False, "did not raise")
except m.Ineligible as e:
    check("extract.fail_matches_no_grow_declines", "no 'resource census grew'" in e.reason, e.reason)

# --- scan_toml_rows ----------------------------------------------------------

toml_rows = m.scan_toml_rows(TOML_BASE_LINES)
check("toml.parses_three_rows.count", len(toml_rows) == 3, f"len={len(toml_rows)}")
expected_toml = [
    ("audit_baseline", "gm-abc111", 549, 42),
    ("debt", "gm-def222", 12, 5),
    ("small_debt", "gm-ghi333", 404, 112),
]
actual_toml = [(r.table, r.owner_bead, r.baseline_calls, r.baseline_files) for r in toml_rows]
check("toml.parses_three_rows.fields", actual_toml == expected_toml, str(actual_toml))
check(
    "toml.parses_three_rows.line_indices",
    all(
        TOML_BASE_LINES[r.calls_line_idx].startswith("baseline_calls")
        and TOML_BASE_LINES[r.files_line_idx].startswith("baseline_files")
        for r in toml_rows
    ),
    str([(r.calls_line_idx, r.files_line_idx) for r in toml_rows]),
)

TOML_INCOMPLETE_ROW = (
    '[[audit_baseline]]\n'
    'scope = "all"\n'
    'resource = "subprocess"\n'
    'baseline_calls = 549\n'
    'baseline_files = 42\n'
).splitlines(keepends=True)
rows = m.scan_toml_rows(TOML_INCOMPLETE_ROW)
check("toml.skips_incomplete_row", len(rows) == 0, f"len={len(rows)}")

# --- scan_go_rows --------------------------------------------------------------

go_rows = m.scan_go_rows(GO_BASE_LINES)
check("go.parses_three_rows.count", len(go_rows) == 3, f"len={len(go_rows)}")
expected_go = [
    ("AuditBaseline", "gm-abc111", 549, 42),
    ("Debt", "gm-def222", 12, 5),
    ("SmallDebt", "gm-ghi333", 404, 112),
]
actual_go = [(r.field, r.owner_bead, r.baseline_calls, r.baseline_files) for r in go_rows]
check("go.parses_three_rows.fields", actual_go == expected_go, str(actual_go))
check(
    "go.parses_three_rows.line_indices",
    all(
        "BaselineCalls:" in GO_BASE_LINES[r.calls_line_idx]
        and "BaselineFiles:" in GO_BASE_LINES[r.files_line_idx]
        for r in go_rows
    ),
    str([(r.calls_line_idx, r.files_line_idx) for r in go_rows]),
)
check("go.section_boundary_no_bleed", len({r.field for r in go_rows}) == 3, str(go_rows))

GO_INCOMPLETE_ROW = "\n".join(
    [
        "package resourcecensus",
        "",
        "var bootstrapPolicy = Ledger{",
        "\tAuditBaseline: []Baseline{",
        "\t\t{",
        "\t\t\tBaselineCalls:   549,",
        "\t\t\tBaselineFiles:   42,",
        "\t\t},",
        "\t},",
        "}",
        "",
    ]
).splitlines(keepends=True)
rows = m.scan_go_rows(GO_INCOMPLETE_ROW)
check("go.skips_incomplete_row", len(rows) == 0, f"len={len(rows)}")

# --- resolve -------------------------------------------------------------------

grow_ok = m.GrowLine(
    small=False, scope="all", resource="subprocess", new_calls=551, old_calls=549, new_files=45, old_files=42
)
res = m.resolve(grow_ok, TOML_BASE_LINES, GO_BASE_LINES)
check(
    "resolve.clean_unambiguous_match",
    res.toml_row.table == "audit_baseline"
    and res.toml_row.owner_bead == "gm-abc111"
    and res.go_row.field == "AuditBaseline"
    and res.go_row.owner_bead == "gm-abc111",
    f"toml_row={res.toml_row} go_row={res.go_row}",
)

TOML_DUP_SCOPE_LINES = (
    '[[audit_baseline]]\n'
    'scope = "all"\n'
    'resource = "subprocess"\n'
    'baseline_calls = 549\n'
    'baseline_files = 42\n'
    'owner_bead = "gm-abc111"\n'
    '\n'
    '[[audit_baseline]]\n'
    'scope = "other-scope"\n'
    'resource = "other-resource"\n'
    'baseline_calls = 549\n'
    'baseline_files = 42\n'
    'owner_bead = "gm-other999"\n'
).splitlines(keepends=True)
res = m.resolve(grow_ok, TOML_DUP_SCOPE_LINES, GO_BASE_LINES)
check(
    "resolve.scope_resource_guard_disambiguates",
    res.toml_row.owner_bead == "gm-abc111",
    f"picked owner_bead={res.toml_row.owner_bead}",
)

TOML_AMBIGUOUS_LINES = (
    '[[audit_baseline]]\n'
    'scope = "all"\n'
    'resource = "subprocess"\n'
    'baseline_calls = 549\n'
    'baseline_files = 42\n'
    'owner_bead = "gm-abc111"\n'
    '\n'
    '[[audit_baseline]]\n'
    'scope = "all"\n'
    'resource = "subprocess"\n'
    'baseline_calls = 549\n'
    'baseline_files = 42\n'
    'owner_bead = "gm-dup222"\n'
).splitlines(keepends=True)
try:
    m.resolve(grow_ok, TOML_AMBIGUOUS_LINES, GO_BASE_LINES)
    check("resolve.toml_ambiguous_declines", False, "did not raise")
except m.Ineligible as e:
    check("resolve.toml_ambiguous_declines", "2 test-resources.toml rows match" in e.reason, e.reason)

grow_no_match = m.GrowLine(
    small=False, scope="all", resource="subprocess", new_calls=9999, old_calls=9999, new_files=9999, old_files=9999
)
try:
    m.resolve(grow_no_match, TOML_BASE_LINES, GO_BASE_LINES)
    check("resolve.toml_zero_match_declines", False, "did not raise")
except m.Ineligible as e:
    check("resolve.toml_zero_match_declines", "0 test-resources.toml rows match" in e.reason, e.reason)

GO_DUP_LINES = "\n".join(
    [
        "package resourcecensus",
        "",
        "var bootstrapPolicy = Ledger{",
        "\tAuditBaseline: []Baseline{",
        "\t\t{",
        "\t\t\tBaselineCalls:   549,",
        "\t\t\tBaselineFiles:   42,",
        '\t\t\tOwnerBead:       "gm-abc111",',
        "\t\t},",
        "\t\t{",
        "\t\t\tBaselineCalls:   549,",
        "\t\t\tBaselineFiles:   42,",
        '\t\t\tOwnerBead:       "gm-abc111",',
        "\t\t},",
        "\t},",
        "}",
        "",
    ]
).splitlines(keepends=True)
try:
    m.resolve(grow_ok, TOML_BASE_LINES, GO_DUP_LINES)
    check("resolve.go_ambiguous_declines", False, "did not raise")
except m.Ineligible as e:
    check("resolve.go_ambiguous_declines", "2 census.go AuditBaseline rows match" in e.reason, e.reason)

GO_WRONG_OWNER_LINES = "\n".join(
    [
        "package resourcecensus",
        "",
        "var bootstrapPolicy = Ledger{",
        "\tAuditBaseline: []Baseline{",
        "\t\t{",
        "\t\t\tBaselineCalls:   549,",
        "\t\t\tBaselineFiles:   42,",
        '\t\t\tOwnerBead:       "gm-different000",',
        "\t\t},",
        "\t},",
        "}",
        "",
    ]
).splitlines(keepends=True)
try:
    m.resolve(grow_ok, TOML_BASE_LINES, GO_WRONG_OWNER_LINES)
    check("resolve.go_zero_match_declines", False, "did not raise")
except m.Ineligible as e:
    check("resolve.go_zero_match_declines", "0 census.go AuditBaseline rows match" in e.reason, e.reason)

# --- apply_fix -----------------------------------------------------------------

_tmp_dirs = []


def make_fixture_dir(toml_text, go_text):
    d = tempfile.mkdtemp(prefix="census-autofix-pytest-")
    _tmp_dirs.append(d)
    toml_path = os.path.join(d, "test-resources.toml")
    go_path = os.path.join(d, "census.go")
    with open(toml_path, "w", encoding="utf-8") as f:
        f.write(toml_text)
    with open(go_path, "w", encoding="utf-8") as f:
        f.write(go_text)
    return toml_path, go_path


toml_path, go_path = make_fixture_dir(TOML_BASE, GO_BASE)
result = m.apply_fix(go_path, toml_path, LOG_SINGLE_SOURCE_GROW)
check("apply.success_bumps_both_files_and_reports.eligible", result["eligible"] is True, str(result))
check(
    "apply.success_bumps_both_files_and_reports.applied_shape",
    result["applied"]
    == [
        {
            "scope": "all",
            "resource": "subprocess",
            "table": "audit_baseline",
            "go_field": "AuditBaseline",
            "owner_bead": "gm-abc111",
            "baseline_calls": [549, 551],
            "baseline_files": [42, 45],
        }
    ],
    str(result["applied"]),
)
with open(toml_path, encoding="utf-8") as f:
    new_toml = f.read()
with open(go_path, encoding="utf-8") as f:
    new_go = f.read()
check(
    "apply.success_bumps_both_files_and_reports.toml_bumped",
    "baseline_calls = 551" in new_toml and "baseline_files = 45" in new_toml,
    new_toml,
)
check(
    "apply.success_bumps_both_files_and_reports.go_bumped",
    "BaselineCalls:   551," in new_go and "BaselineFiles:   45," in new_go,
    new_go,
)
check(
    "apply.success_bumps_both_files_and_reports.unrelated_rows_untouched",
    "baseline_calls = 12" in new_toml and "baseline_calls = 404" in new_toml,
    new_toml,
)

toml_path, go_path = make_fixture_dir(TOML_BASE, GO_BASE)
result = m.apply_fix(go_path, toml_path, LOG_MULTI_GROW_ALL_THREE)
check("apply.multi_row_all_applied_together.eligible", result["eligible"] is True, str(result))
check("apply.multi_row_all_applied_together.count", len(result["applied"]) == 3, str(result["applied"]))
with open(toml_path, encoding="utf-8") as f:
    new_toml = f.read()
with open(go_path, encoding="utf-8") as f:
    new_go = f.read()
check(
    "apply.multi_row_all_applied_together.toml_all_bumped",
    all(
        s in new_toml
        for s in [
            "baseline_calls = 551",
            "baseline_files = 45",
            "baseline_calls = 13",
            "baseline_files = 6",
            "baseline_calls = 406",
            "baseline_files = 113",
        ]
    ),
    new_toml,
)
check(
    "apply.multi_row_all_applied_together.go_all_bumped",
    all(
        s in new_go
        for s in [
            "BaselineCalls:   551,",
            "BaselineFiles:   45,",
            "BaselineCalls:   13,",
            "BaselineFiles:   6,",
            "BaselineCalls:   406,",
            "BaselineFiles:   113,",
        ]
    ),
    new_go,
)

toml_path, go_path = make_fixture_dir(TOML_BASE, GO_BASE)
with open(toml_path, encoding="utf-8") as f:
    toml_before = f.read()
with open(go_path, encoding="utf-8") as f:
    go_before = f.read()
try:
    m.apply_fix(go_path, toml_path, LOG_FIRST_OK_SECOND_UNRESOLVABLE)
    check("apply.two_pass_safety_no_partial_write_on_later_ambiguity.raised", False, "did not raise")
except m.Ineligible:
    check("apply.two_pass_safety_no_partial_write_on_later_ambiguity.raised", True)
with open(toml_path, encoding="utf-8") as f:
    toml_after = f.read()
with open(go_path, encoding="utf-8") as f:
    go_after = f.read()
check(
    "apply.two_pass_safety_no_partial_write_on_later_ambiguity.toml_untouched",
    toml_after == toml_before,
    "toml changed despite an unresolvable later grow line",
)
check(
    "apply.two_pass_safety_no_partial_write_on_later_ambiguity.go_untouched",
    go_after == go_before,
    "census.go changed despite an unresolvable later grow line",
)

for _d in _tmp_dirs:
    shutil.rmtree(_d, ignore_errors=True)

# --- _replace_int --------------------------------------------------------------

check(
    "replace_int.toml_line",
    m._replace_int("baseline_calls = 549\n", 551) == "baseline_calls = 551\n",
    m._replace_int("baseline_calls = 549\n", 551),
)
check(
    "replace_int.go_line_preserves_alignment_and_comma",
    m._replace_int("\t\t\tBaselineCalls:   549,\n", 551) == "\t\t\tBaselineCalls:   551,\n",
    repr(m._replace_int("\t\t\tBaselineCalls:   549,\n", 551)),
)
check(
    "replace_int.only_first_occurrence",
    m._replace_int("x 42 y 42\n", 7) == "x 7 y 42\n",
    m._replace_int("x 42 y 42\n", 7),
)

print()
print(f"census-autofix (python): {fails} failed")
sys.exit(1 if fails else 0)
PY
py_rc=$?

# ===========================================================================
# Bash harness (CLI + SHELL layers)
# ===========================================================================
pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() {
    if [[ "$3" == "$2" ]]; then
        record_pass "$1"
    else
        record_fail "$1" "want '$2' got '$3'"
    fi
}
new_dir() { mktemp -d "${TMPDIR:-/tmp}/gc-census-test.XXXXXX"; }

write_single_row_fixture() {
    local d="$1"
    printf 'package resourcecensus\n\nvar bootstrapPolicy = Ledger{\n\tVersion: 2,\n\tAuditBaseline: []Baseline{\n\t\t{\n\t\t\tScope:           ScopeAll,\n\t\t\tResource:        ResourceSubprocess,\n\t\t\tBaselineCalls:   549,\n\t\t\tBaselineFiles:   42,\n\t\t\tOwnerBead:       "gm-abc111",\n\t\t},\n\t},\n}\n' > "$d/census.go"
    cat > "$d/test-resources.toml" <<'TOML'
[[audit_baseline]]
scope = "all"
resource = "subprocess"
baseline_calls = 549
baseline_files = 42
owner_bead = "gm-abc111"
TOML
}

# ---------------------------------------------------------------------------
# CLI layer — subprocess-level `census-autofix.py apply` contract
# ---------------------------------------------------------------------------

test_cli_success_writes_both_files_and_prints_eligible_json() {
    local d; d="$(new_dir)"
    write_single_row_fixture "$d"
    cat > "$d/gate.log" <<'LOG'
--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)
    census_test.go:123: source resource census grew: scope=all resource=subprocess calls=551 (baseline 549), files=45 (baseline 42)
FAIL
LOG

    local out rc
    out="$(python3 "$SCRIPT" apply --log "$d/gate.log" --census-go "$d/census.go" --toml "$d/test-resources.toml")"
    rc=$?
    assert_eq "cli.success.rc" "0" "$rc"

    local eligible
    eligible="$(jq -r '.eligible' <<<"$out")"
    assert_eq "cli.success.json_eligible" "true" "$eligible"

    if grep -q 'baseline_calls = 551' "$d/test-resources.toml" && grep -q 'baseline_files = 45' "$d/test-resources.toml"; then
        record_pass "cli.success.toml_bumped"
    else
        record_fail "cli.success.toml_bumped" "toml not bumped as expected"
    fi
    if grep -q 'BaselineCalls:   551,' "$d/census.go" && grep -q 'BaselineFiles:   45,' "$d/census.go"; then
        record_pass "cli.success.go_bumped"
    else
        record_fail "cli.success.go_bumped" "census.go not bumped as expected"
    fi
    rm -rf "$d"
}

test_cli_ineligible_exits_2_touches_neither_file() {
    local d; d="$(new_dir)"
    write_single_row_fixture "$d"
    cat > "$d/gate.log" <<'LOG'
--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)
    census_test.go:150: source resource census baseline is stale: scope=all resource=subprocess calls=500 (baseline 549)
FAIL
LOG
    local go_before toml_before
    go_before="$(cat "$d/census.go")"
    toml_before="$(cat "$d/test-resources.toml")"

    local out rc
    out="$(python3 "$SCRIPT" apply --log "$d/gate.log" --census-go "$d/census.go" --toml "$d/test-resources.toml")"
    rc=$?
    assert_eq "cli.ineligible.rc" "2" "$rc"

    local eligible reason
    eligible="$(jq -r '.eligible' <<<"$out")"
    reason="$(jq -r '.reason' <<<"$out")"
    assert_eq "cli.ineligible.json_eligible" "false" "$eligible"
    case "$reason" in
        *stale*) record_pass "cli.ineligible.reason_mentions_stale" ;;
        *) record_fail "cli.ineligible.reason_mentions_stale" "reason='$reason'" ;;
    esac

    assert_eq "cli.ineligible.go_untouched" "$go_before" "$(cat "$d/census.go")"
    assert_eq "cli.ineligible.toml_untouched" "$toml_before" "$(cat "$d/test-resources.toml")"
    rm -rf "$d"
}

test_cli_io_error_on_missing_log_exits_1() {
    local d; d="$(new_dir)"
    write_single_row_fixture "$d"

    local err rc
    err="$(python3 "$SCRIPT" apply --log "$d/does-not-exist.log" --census-go "$d/census.go" --toml "$d/test-resources.toml" 2>&1 1>/dev/null)"
    rc=$?
    assert_eq "cli.io_error.rc" "1" "$rc"
    case "$err" in
        *"cannot read log"*) record_pass "cli.io_error.stderr_message" ;;
        *) record_fail "cli.io_error.stderr_message" "stderr='$err'" ;;
    esac
    rm -rf "$d"
}

# ---------------------------------------------------------------------------
# SHELL layer — _fx_census_autofix itself, sourced for real
# ---------------------------------------------------------------------------

. "$CENSUS_LIB"
_gate_log() { printf '[gate] %s\n' "$*" >&2; }

write_fake_go_ok() {
    local p="$1"
    cat > "$p" <<'SH'
#!/bin/sh
if [ "$1" = "test" ]; then
    printf 'REGENERATED\n' >> TESTING.md
    exit 0
fi
exit 0
SH
    chmod +x "$p"
}

write_fake_go_fail() {
    local p="$1"
    cat > "$p" <<'SH'
#!/bin/sh
if [ "$1" = "test" ]; then
    echo "fake go: forced failure" >&2
    exit 1
fi
exit 0
SH
    chmod +x "$p"
}

make_gascity_fixture_repo() {
    local d; d="$(new_dir)"
    git -C "$d" init -q
    git -C "$d" config user.email test@example.com
    git -C "$d" config user.name test
    mkdir -p "$d/internal/testpolicy/resourcecensus" "$d/test"
    printf 'package resourcecensus\n\nvar bootstrapPolicy = Ledger{\n\tVersion: 2,\n\tAuditBaseline: []Baseline{\n\t\t{\n\t\t\tScope:           ScopeAll,\n\t\t\tResource:        ResourceSubprocess,\n\t\t\tBaselineCalls:   549,\n\t\t\tBaselineFiles:   42,\n\t\t\tOwnerBead:       "gm-abc111",\n\t\t},\n\t},\n}\n' \
        > "$d/internal/testpolicy/resourcecensus/census.go"
    cat > "$d/test/test-resources.toml" <<'TOML'
[[audit_baseline]]
scope = "all"
resource = "subprocess"
baseline_calls = 549
baseline_files = 42
owner_bead = "gm-abc111"
TOML
    printf 'ORIGINAL TESTING.md\n' > "$d/TESTING.md"
    git -C "$d" add -A
    git -C "$d" commit -q -m baseline
    printf '%s' "$d"
}

# write_gate_dir <gate_dir> <fail_set_len 1|2> <log_text> — builds
# gate-summary.json (fail_set length 1, or 2 to simulate a mixed failure and
# exercise _fx_census_autofix's OWN "exactly one failing gate" guard) and
# gate-results.json pointing at a real log file holding <log_text>.
write_gate_dir() {
    local gate_dir="$1" fail_set_len="$2" log_text="$3"
    mkdir -p "$gate_dir"
    printf '%s' "$log_text" > "$gate_dir/census.log"
    if [[ "$fail_set_len" == "1" ]]; then
        printf '{"fail_set": ["TestRepositoryLedgerMatchesCensusAndDocumentation"]}\n' > "$gate_dir/gate-summary.json"
    else
        printf '{"fail_set": ["TestRepositoryLedgerMatchesCensusAndDocumentation", "TestSomethingElseFailed"]}\n' > "$gate_dir/gate-summary.json"
    fi
    cat > "$gate_dir/gate-results.json" <<JSON
[{"name": "TestRepositoryLedgerMatchesCensusAndDocumentation", "log": "$gate_dir/census.log"}]
JSON
}

GROW_LOG=$'--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)\n    census_test.go:123: source resource census grew: scope=all resource=subprocess calls=551 (baseline 549), files=45 (baseline 42)\nFAIL\n'
STALE_LOG=$'--- FAIL: TestRepositoryLedgerMatchesCensusAndDocumentation (0.00s)\n    census_test.go:150: source resource census baseline is stale: scope=all resource=subprocess calls=500 (baseline 549)\nFAIL\n'

test_shell_kill_switch_declines_immediately() {
    local repo; repo="$(make_gascity_fixture_repo)"
    local gate_dir; gate_dir="$(new_dir)"
    write_gate_dir "$gate_dir" 1 "$GROW_LOG"

    local rc
    ( cd "$repo" && GC_MPR_CENSUS_AUTOFIX=0 _fx_census_autofix "$gate_dir" ) > "$gate_dir/stdout.txt"
    rc=$?

    assert_eq "shell.kill_switch.rc" "1" "$rc"
    if [[ ! -s "$gate_dir/stdout.txt" ]]; then
        record_pass "shell.kill_switch.no_stdout"
    else
        record_fail "shell.kill_switch.no_stdout" "stdout: $(cat "$gate_dir/stdout.txt")"
    fi
    rm -rf "$repo" "$gate_dir"
}

test_shell_success_bumps_all_three_files_and_prints_paths() {
    local repo; repo="$(make_gascity_fixture_repo)"
    local gate_dir; gate_dir="$(new_dir)"
    write_gate_dir "$gate_dir" 1 "$GROW_LOG"
    local fakebin; fakebin="$(new_dir)"
    write_fake_go_ok "$fakebin/go"

    local rc
    ( cd "$repo" && PATH="$fakebin:$PATH" _fx_census_autofix "$gate_dir" ) > "$gate_dir/stdout.txt"
    rc=$?
    assert_eq "shell.success.rc" "0" "$rc"

    printf '%s\n' "internal/testpolicy/resourcecensus/census.go" "test/test-resources.toml" "TESTING.md" \
        > "$gate_dir/expected-stdout.txt"
    if diff -q "$gate_dir/expected-stdout.txt" "$gate_dir/stdout.txt" >/dev/null 2>&1; then
        record_pass "shell.success.stdout_paths"
    else
        record_fail "shell.success.stdout_paths" "$(diff "$gate_dir/expected-stdout.txt" "$gate_dir/stdout.txt" 2>&1)"
    fi

    if grep -q 'baseline_calls = 551' "$repo/test/test-resources.toml"; then
        record_pass "shell.success.toml_bumped"
    else
        record_fail "shell.success.toml_bumped" "toml not bumped"
    fi
    if grep -q 'BaselineCalls:   551,' "$repo/internal/testpolicy/resourcecensus/census.go"; then
        record_pass "shell.success.go_bumped"
    else
        record_fail "shell.success.go_bumped" "census.go not bumped"
    fi
    if grep -q 'REGENERATED' "$repo/TESTING.md"; then
        record_pass "shell.success.testing_md_regenerated"
    else
        record_fail "shell.success.testing_md_regenerated" "TESTING.md not regenerated (fake go -update not invoked?)"
    fi

    rm -rf "$repo" "$gate_dir" "$fakebin"
}

test_shell_mixed_failure_declines_before_python_and_untouched() {
    local repo; repo="$(make_gascity_fixture_repo)"
    local gate_dir; gate_dir="$(new_dir)"
    write_gate_dir "$gate_dir" 2 "$GROW_LOG"

    local census_before toml_before testing_before
    census_before="$(cat "$repo/internal/testpolicy/resourcecensus/census.go")"
    toml_before="$(cat "$repo/test/test-resources.toml")"
    testing_before="$(cat "$repo/TESTING.md")"

    local rc
    ( cd "$repo" && _fx_census_autofix "$gate_dir" ) > "$gate_dir/stdout.txt"
    rc=$?

    assert_eq "shell.mixed_failure.rc" "1" "$rc"
    if [[ ! -s "$gate_dir/stdout.txt" ]]; then
        record_pass "shell.mixed_failure.no_stdout"
    else
        record_fail "shell.mixed_failure.no_stdout" "stdout: $(cat "$gate_dir/stdout.txt")"
    fi
    assert_eq "shell.mixed_failure.census_untouched" "$census_before" "$(cat "$repo/internal/testpolicy/resourcecensus/census.go")"
    assert_eq "shell.mixed_failure.toml_untouched" "$toml_before" "$(cat "$repo/test/test-resources.toml")"
    assert_eq "shell.mixed_failure.testing_untouched" "$testing_before" "$(cat "$repo/TESTING.md")"

    rm -rf "$repo" "$gate_dir"
}

test_shell_python_decline_leaves_files_untouched() {
    local repo; repo="$(make_gascity_fixture_repo)"
    local gate_dir; gate_dir="$(new_dir)"
    write_gate_dir "$gate_dir" 1 "$STALE_LOG"

    local census_before toml_before testing_before
    census_before="$(cat "$repo/internal/testpolicy/resourcecensus/census.go")"
    toml_before="$(cat "$repo/test/test-resources.toml")"
    testing_before="$(cat "$repo/TESTING.md")"

    local rc
    ( cd "$repo" && _fx_census_autofix "$gate_dir" ) > "$gate_dir/stdout.txt"
    rc=$?

    assert_eq "shell.python_decline.rc" "1" "$rc"
    if [[ ! -s "$gate_dir/stdout.txt" ]]; then
        record_pass "shell.python_decline.no_stdout"
    else
        record_fail "shell.python_decline.no_stdout" "stdout: $(cat "$gate_dir/stdout.txt")"
    fi
    assert_eq "shell.python_decline.census_untouched" "$census_before" "$(cat "$repo/internal/testpolicy/resourcecensus/census.go")"
    assert_eq "shell.python_decline.toml_untouched" "$toml_before" "$(cat "$repo/test/test-resources.toml")"
    assert_eq "shell.python_decline.testing_untouched" "$testing_before" "$(cat "$repo/TESTING.md")"

    rm -rf "$repo" "$gate_dir"
}

test_shell_go_update_failure_reverts_pythons_real_writes() {
    local repo; repo="$(make_gascity_fixture_repo)"
    local gate_dir; gate_dir="$(new_dir)"
    write_gate_dir "$gate_dir" 1 "$GROW_LOG"
    local fakebin; fakebin="$(new_dir)"
    write_fake_go_fail "$fakebin/go"

    local census_before toml_before testing_before
    census_before="$(cat "$repo/internal/testpolicy/resourcecensus/census.go")"
    toml_before="$(cat "$repo/test/test-resources.toml")"
    testing_before="$(cat "$repo/TESTING.md")"

    local rc
    ( cd "$repo" && PATH="$fakebin:$PATH" _fx_census_autofix "$gate_dir" ) > "$gate_dir/stdout.txt"
    rc=$?

    assert_eq "shell.go_update_failure.rc" "1" "$rc"
    if [[ ! -s "$gate_dir/stdout.txt" ]]; then
        record_pass "shell.go_update_failure.no_stdout"
    else
        record_fail "shell.go_update_failure.no_stdout" "stdout: $(cat "$gate_dir/stdout.txt")"
    fi

    # The decisive check: census-autofix-update.log only exists if python
    # succeeded (real bumped writes happened) and `go test -update` was
    # actually invoked and failed — proving this exercised the revert-after-
    # real-writes path, not a vacuous pass via an earlier decline.
    if grep -q 'fake go: forced failure' "$gate_dir/census-autofix-update.log" 2>/dev/null; then
        record_pass "shell.go_update_failure.reached_go_update_step"
    else
        record_fail "shell.go_update_failure.reached_go_update_step" "census-autofix-update.log missing or wrong content"
    fi

    assert_eq "shell.go_update_failure.census_reverted" "$census_before" "$(cat "$repo/internal/testpolicy/resourcecensus/census.go")"
    assert_eq "shell.go_update_failure.toml_reverted" "$toml_before" "$(cat "$repo/test/test-resources.toml")"
    assert_eq "shell.go_update_failure.testing_untouched" "$testing_before" "$(cat "$repo/TESTING.md")"

    local status_after
    status_after="$(git -C "$repo" status --porcelain)"
    if [[ -z "$status_after" ]]; then
        record_pass "shell.go_update_failure.git_status_clean"
    else
        record_fail "shell.go_update_failure.git_status_clean" "git status: $status_after"
    fi

    rm -rf "$repo" "$gate_dir" "$fakebin"
}

# ===========================================================================
# Run
# ===========================================================================
test_cli_success_writes_both_files_and_prints_eligible_json
test_cli_ineligible_exits_2_touches_neither_file
test_cli_io_error_on_missing_log_exits_1

test_shell_kill_switch_declines_immediately
test_shell_success_bumps_all_three_files_and_prints_paths
test_shell_mixed_failure_declines_before_python_and_untouched
test_shell_python_decline_leaves_files_untouched
test_shell_go_update_failure_reverts_pythons_real_writes

echo
echo "  $pass passed, $fail failed"
(( py_rc == 0 && fail == 0 ))
