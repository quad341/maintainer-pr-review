#!/usr/bin/env bash
#
# test-arch-hold-class-lockstep.sh — gm-3ktt7: the MARKER CLASS RULE has two
# implementations in two languages, and they must never disagree.
#
# WHAT THE RULE IS
#   An arch-hold marker records the arch-surfaces metric ids that produced it. Two
#   independent code paths ask the same question about that marker:
#
#     "is this hold HUMAN-GATED — only a human can clear it, so re-running the
#      ensemble is pure waste — or is it ensemble-informed, so a fixed gate could
#      reach a different answer and it is due for a re-derive?"
#
#     bash    hold-notice-lib.sh   mpr_arch_hold_binding
#             (feeding mpr_arch_hold_skip_ensemble and layer (a) of the gate)
#     python  order-review-queue.py arch_hold_stale
#             (the queue's lowest-priority re-derive tier)
#
# WHY THIS TEST EXISTS
#   The two used to hardcode the rule SEPARATELY, as the negation `any metric other
#   than M4`, with a comment on each asking the other to stay in agreement. Prose
#   is not a constraint, and this pack has already paid for that twice:
#
#     - gm-ehl3j Finding A shipped with the skip versioned and the gate layer not,
#       so a PR paid for a full ensemble run and got the stale verdict handed back.
#     - the negation form went silently WRONG the moment a ruling changed a
#       metric's class: when gm-zodvo removed the M1 hold, `!= "M4"` still called
#       every M1 marker human-gated, which would have stranded ~24 PRs that could
#       never re-derive and had to be cleared by hand.
#
#   So the membership now lives POSITIVELY in scripts/arch-hold-classes.env and
#   both sides read it. This test is what makes that structural rather than
#   aspirational — it is named in the bead's acceptance criteria.
#
# THE INVARIANT
#   For an ACTIVE marker on an IDLE PR (head unchanged) and a non-empty current
#   gate version, the two functions are exact negations:
#
#       arch_hold_stale(...)  ==  NOT mpr_arch_hold_binding(...)
#
#   A marker that BINDS is one the gate may re-hold from without re-deriving; a
#   marker that is STALE is one the queue must re-derive. Every marker is exactly
#   one of those, so any input where both say the same thing is a real defect: both
#   true means a PR is re-derived forever and re-held from the stale marker each
#   time (the Finding A loop); both false means it is neither re-derived nor
#   re-held, i.e. stranded exactly as the ~24 M1 PRs were.
#
# COVERAGE
#   §1 the invariant over metric-set × gate-version vectors, including ids absent
#      from the class file and an unknown id from a future arch-surfaces.
#   §2 both sides genuinely READ the shared file — proven by running both against a
#      COPY of scripts/ whose class file declares a different membership. If either
#      side were still hardcoding, its answers would not move and §1 would fail
#      under the copy.
#   §3 the fallbacks match the shipped file, so an unreadable class file degrades to
#      today's behaviour rather than to "nothing is human-gated" (which would mark
#      every marker in the fleet re-derivable at once).

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPTS_DIR="$PACK_DIR/scripts"
CLASSES_FILE="$SCRIPTS_DIR/arch-hold-classes.env"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
record_pass() { echo "  ok   $1"; pass=$((pass + 1)); }
record_fail() { echo "  FAIL $1 — $2"; fail=$((fail + 1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then record_pass "$1"; else record_fail "$1" "expected '$3' got '$2'"; fi; }

ROOT="$(mpr_test_tmpdir)"

# The vector. Deliberately includes ids that are NOT in the class file (M4), ids
# that were RECLASSIFIED by a ruling (M1), the empty set a pre-metric-ids marker
# carries, and an id from a hypothetical future arch-surfaces (M9) — the point is
# that the two sides agree on inputs nobody thought about, not just the listed ones.
METRIC_SETS=(
    '[]'
    '["M1"]'
    '["M3"]'
    '["M4"]'
    '["M1","M4"]'
    '["M3","M4"]'
    '["M1","M3"]'
    '["M9"]'
    '["M4","M9"]'
    '["M1","M3","M4"]'
)
# gate_version states a marker can be in: written by the gate we run, written by a
# superseded gate, and written before the field existed at all.
GATE_STATES=(current stale absent)

# ── the two implementations, each as a one-line yes/no ───────────────────────────

bash_binds() {  # $1=scripts-dir  $2=marker-path -> "yes"/"no"
    local sdir="$1" marker="$2"
    bash -c '
        set -uo pipefail
        . "$1/hold-notice-lib.sh" >/dev/null 2>&1
        if mpr_arch_hold_binding "$2" >/dev/null 2>&1; then echo yes; else echo no; fi
    ' _ "$sdir" "$marker"
}

py_stale() {  # $1=scripts-dir  $2=artifact-root  $3=repo  $4=pr  $5=head  $6=gate-version -> "yes"/"no"
    ARTIFACT_ROOT="$2" python3 - "$1/order-review-queue.py" "$3" "$4" "$5" "$6" <<'PY' 2>/dev/null
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("orq", pathlib.Path(sys.argv[1]))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
repo, num, head, gv = sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
print("yes" if m.arch_hold_stale(repo, {"number": num, "headRefOid": head}, gv) else "no")
PY
}

# ── §1 + §2: the invariant, under the SHIPPED class file and under a mutated copy ─
#
# The copy is what proves neither side is hardcoding. It swaps the membership to
# {M4} — the exact inverse of today's {M3} over the ids that matter — so every
# assertion in the vector has to move for the copy to stay in lockstep. Both
# readers resolve the class file relative to their OWN location (bash via
# BASH_SOURCE, python via __file__), so a copied scripts/ dir picks up the copied
# class file with no env plumbing.
COPY="$ROOT/alt/scripts"
mkdir -p "$COPY"
cp "$SCRIPTS_DIR"/*.sh "$SCRIPTS_DIR"/*.py "$SCRIPTS_DIR"/*.env "$COPY/" 2>/dev/null
printf 'MPR_ARCH_HUMAN_GATED_METRICS="M4"\n' > "$COPY/arch-hold-classes.env"

# The gate version is the sha256 of arch-hold-lib.sh, so it is the same in the copy
# (the file is byte-identical); read it once from the real tree.
GV="$(bash -c '. "$1/hold-notice-lib.sh" >/dev/null 2>&1; mpr_arch_gate_version' _ "$SCRIPTS_DIR")"
if [[ -n "$GV" ]]; then record_pass "gate_version_readable"
else record_fail "gate_version_readable" "mpr_arch_gate_version returned empty — the rest of this file cannot be trusted"; fi

check_vector() {  # $1=label  $2=scripts-dir
    local label="$1" sdir="$2" mset gstate marker art repo="octo/lockrepo" pr=0 head="shaIDLE"
    local binds stale expect_stale disagreements=0 human_gated=0
    art="$ROOT/art-$label"
    for mset in "${METRIC_SETS[@]}"; do
        for gstate in "${GATE_STATES[@]}"; do
            pr=$((pr + 1))
            marker="$art/octo-lockrepo/pr-$pr/arch-hold.json"
            mkdir -p "$(dirname "$marker")"
            case "$gstate" in
                current) jq -n --argjson M "$mset" --arg G "$GV" \
                    '{arch_hold:true, head_sha:"shaIDLE", summary:"s", metric_ids:$M, gate_version:$G}' > "$marker" ;;
                stale)   jq -n --argjson M "$mset" \
                    '{arch_hold:true, head_sha:"shaIDLE", summary:"s", metric_ids:$M, gate_version:"superseded-gate-hash"}' > "$marker" ;;
                absent)  jq -n --argjson M "$mset" \
                    '{arch_hold:true, head_sha:"shaIDLE", summary:"s", metric_ids:$M}' > "$marker" ;;
            esac

            binds="$(bash_binds "$sdir" "$marker")"
            stale="$(py_stale "$sdir" "$art" "$repo" "$pr" "$head" "$GV")"
            [[ "$binds" == "yes" ]] && expect_stale="no" || expect_stale="yes"
            if [[ "$stale" != "$expect_stale" ]]; then
                record_fail "lockstep[$label] $mset/$gstate" \
                    "bash binds=$binds so python stale should be $expect_stale, got $stale"
                disagreements=$((disagreements + 1))
            fi
            # Track that the vector actually exercises BOTH answers under this
            # membership — a vector where everything binds would satisfy the
            # invariant trivially and prove nothing.
            [[ "$binds" == "yes" && "$gstate" != "current" ]] && human_gated=$((human_gated + 1))
        done
    done
    if [[ "$disagreements" -eq 0 ]]; then
        record_pass "lockstep_invariant[$label] (${#METRIC_SETS[@]}x${#GATE_STATES[@]} vectors)"
    fi
    if [[ "$human_gated" -gt 0 ]]; then
        record_pass "lockstep_vector_is_discriminating[$label] ($human_gated human-gated hits)"
    else
        record_fail "lockstep_vector_is_discriminating[$label]" \
            "no vector bound on class alone — the invariant held vacuously and would not catch a drift"
    fi
}

check_vector "shipped" "$SCRIPTS_DIR"
check_vector "mutated" "$COPY"

# §2b: the mutation must actually CHANGE the answers, not merely keep them in step.
# If both sides ignored the file, the copy would return identical answers and the
# lockstep above would pass while proving nothing at all.
MM="$ROOT/mm/octo-lockrepo/pr-1/arch-hold.json"; mkdir -p "$(dirname "$MM")"
jq -n '{arch_hold:true, head_sha:"shaIDLE", summary:"s", metric_ids:["M3"], gate_version:"superseded-gate-hash"}' > "$MM"
assert_eq "shipped_m3_binds"  "$(bash_binds "$SCRIPTS_DIR" "$MM")" "yes"
assert_eq "mutated_m3_frees"  "$(bash_binds "$COPY" "$MM")"        "no"
jq -n '{arch_hold:true, head_sha:"shaIDLE", summary:"s", metric_ids:["M4"], gate_version:"superseded-gate-hash"}' > "$MM"
assert_eq "shipped_m4_frees"  "$(bash_binds "$SCRIPTS_DIR" "$MM")" "no"
assert_eq "mutated_m4_binds"  "$(bash_binds "$COPY" "$MM")"        "yes"
# ...and the same on the python side, so §2 covers both readers and not just bash.
MMART="$ROOT/mm"
jq -n '{arch_hold:true, head_sha:"shaIDLE", summary:"s", metric_ids:["M3"], gate_version:"superseded-gate-hash"}' > "$MM"
assert_eq "py_shipped_m3_not_stale" "$(py_stale "$SCRIPTS_DIR" "$MMART" "octo/lockrepo" 1 "shaIDLE" "$GV")" "no"
assert_eq "py_mutated_m3_stale"     "$(py_stale "$COPY"        "$MMART" "octo/lockrepo" 1 "shaIDLE" "$GV")" "yes"

# ── §3: the hardcoded fallbacks match the shipped file ──────────────────────────
# Both readers keep a hardcoded fallback for an unreadable class file. The fallback
# is only correct while it EQUALS the file; if someone edits the file and not the
# fallbacks, an unreadable file silently applies a stale rule. This asserts all
# three agree today.
SHIPPED_MEMBERSHIP="$(sed -n 's/^[[:space:]]*MPR_ARCH_HUMAN_GATED_METRICS[[:space:]]*=[[:space:]]*"\{0,1\}\([^"#]*\)"\{0,1\}.*/\1/p' "$CLASSES_FILE" | head -n1 | xargs)"
assert_eq "classes_file_parses" "$SHIPPED_MEMBERSHIP" "M3"

BASH_FALLBACK="$(grep -oE 'local MPR_ARCH_HUMAN_GATED_METRICS="[^"]*"' "$SCRIPTS_DIR/hold-notice-lib.sh" \
    | head -n1 | sed 's/.*="\([^"]*\)"/\1/')"
assert_eq "bash_fallback_matches_file" "$BASH_FALLBACK" "$SHIPPED_MEMBERSHIP"

PY_FALLBACK="$(python3 - "$SCRIPTS_DIR/order-review-queue.py" <<'PY' 2>/dev/null
import re, sys
src = open(sys.argv[1]).read()
m = re.search(r'def human_gated_metrics.*?fallback\s*=\s*\{([^}]*)\}', src, re.S)
print(" ".join(sorted(t.strip().strip('"\'') for t in m.group(1).split(",") if t.strip())) if m else "")
PY
)"
assert_eq "python_fallback_matches_file" "$PY_FALLBACK" "$SHIPPED_MEMBERSHIP"

# The fallback must never be empty: "no class is human-gated" would mark every
# marker in the fleet stale at once and re-derive the whole backlog in one wave.
if [[ -n "$BASH_FALLBACK" && -n "$PY_FALLBACK" ]]; then
    record_pass "fallbacks_non_empty"
else record_fail "fallbacks_non_empty" "an empty fallback would re-derive every marker in the fleet at once"; fi

# ── §4: the class file is the only place the membership is written ──────────────
# A future edit that reintroduces `!= "M4"` (or any other inline class test) on
# either side is the exact regression this whole file exists to prevent.
#
# CODE ONLY. Both files legitimately DISCUSS the old negation at length — that
# history is why the shared file exists and deleting it would be a loss — so the
# check strips shell comments, python comments, and python DOCSTRINGS (the python
# mention lives in arch_hold_stale's docstring). A naive grep flags the
# documentation and pressures a future author to delete the explanation.
#
# Docstrings only, NOT all string literals: the thing being searched for IS a
# string literal (`!= "M4"`), so stripping every STRING token would make this check
# silently unable to ever fire. Verified by injecting the rule back into a copy of
# both files and confirming each is caught.
INLINE_HITS="$(python3 - "$SCRIPTS_DIR/hold-notice-lib.sh" "$SCRIPTS_DIR/order-review-queue.py" <<'PY' 2>/dev/null
import io, re, sys, tokenize

def strip_sh(path):
    out = []
    for line in open(path):
        out.append("" if re.match(r'\s*#', line) else line)
    return "".join(out)

def strip_py(path):
    src = open(path).read()
    # triple-quoted blocks (docstrings) first, then # comments via tokenize
    src = re.sub(r'"""(?:.|\n)*?"""|\'\'\'(?:.|\n)*?\'\'\'', '', src)
    out = []
    try:
        for tok in tokenize.generate_tokens(io.StringIO(src).readline):
            if tok.type == tokenize.COMMENT:
                continue
            out.append(tok.string)
    except (tokenize.TokenError, IndentationError):
        return src
    return " ".join(out)

pat = re.compile(r'!=\s*["\']M4["\']')
hits = []
for path, strip in ((sys.argv[1], strip_sh), (sys.argv[2], strip_py)):
    if pat.search(strip(path)):
        hits.append(path)
print(" ".join(hits))
PY
)"
if [[ -n "$INLINE_HITS" ]]; then
    record_fail "no_inline_class_rule" "an inline 'metric != M4' class test is back in: $INLINE_HITS — the shared class file is no longer the single source"
else record_pass "no_inline_class_rule"; fi
# Both sides must reference the shared file by name.
if grep -q 'arch-hold-classes.env' "$SCRIPTS_DIR/hold-notice-lib.sh" \
   && grep -q 'arch-hold-classes.env' "$SCRIPTS_DIR/order-review-queue.py"; then
    record_pass "both_sides_reference_shared_file"
else record_fail "both_sides_reference_shared_file" "one side no longer names arch-hold-classes.env"; fi

echo "[test-arch-hold-class-lockstep] passed=$pass failed=$fail"
[[ "$fail" -eq 0 ]]
