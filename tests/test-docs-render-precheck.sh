#!/usr/bin/env bash
#
# test-docs-render-precheck.sh — unit tests for scripts/docs-render-precheck.sh
# (gm-mk95b). Fully hermetic: a file-marker-driven FAKE mint (no real CLI, no
# network) emits mint's exact human output format, and a LOCAL git "remote"
# lets the real base-fetch + `git archive` + `comm` net-new delta run offline.
#
# The fake mint derives its verdict from the docs tree it is run in:
#   - a line `BROKENLINK:<target>` in any *.md/*.mdx -> one broken link record
#     for that file, printed in mint's real format (source header at col 0, the
#     target indented under a box glyph), exit 1.
#   - a line `VALIDATEERR` in any *.md/*.mdx -> `mint validate` exits 1.
# So base vs head trees that differ in their markers exercise the true delta.

set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="$(cd "$TEST_DIR/.." && pwd)"
PRECHECK="$PACK_DIR/scripts/docs-render-precheck.sh"
source "$TEST_DIR/lib/tmp.sh"

pass=0; fail=0
ok()   { echo "  ok   $1"; pass=$((pass+1)); }
bad()  { echo "  FAIL $1 — $2"; fail=$((fail+1)); }

ROOT="$(mpr_test_tmpdir)"

# --- fake mint (real output format, marker-driven) -------------------------
FAKE="$ROOT/fake-mint"
cat > "$FAKE" <<'FAKE_EOF'
#!/usr/bin/env bash
sub="${1:-}"; shift || true
case "$sub" in
  broken-links)
    found=0; out=""
    while IFS= read -r f; do
      rel="${f#./}"
      while IFS= read -r t; do
        [[ -z "$t" ]] && continue
        if [[ "$out" != *"#$rel#"* ]]; then out+="#$rel#"; printf '%s\n' "$rel"; fi
        # real mint indents targets with NON-BREAKING spaces (U+00A0) around the
        # box glyph (U+23BF): NBSP glyph NBSP NBSP target. Reproduce it exactly
        # so the parser is tested against the real format (gm-mk95b).
        printf '\xc2\xa0\xe2\x8e\xbf\xc2\xa0\xc2\xa0%s\n' "$t"
        found=$((found+1))
      done < <(grep -hoE 'BROKENLINK:[^[:space:]]+' "$f" 2>/dev/null | sed 's/BROKENLINK://')
    done < <(find . -type f \( -name '*.md' -o -name '*.mdx' \) | sort)
    if [[ "$found" -gt 0 ]]; then echo "found $found broken links"; exit 1; fi
    echo "0 broken links found"; exit 0 ;;
  validate)
    if grep -rqE 'VALIDATEERR' --include='*.md' --include='*.mdx' . 2>/dev/null; then
      echo "Error: validation failed"; exit 1
    fi
    echo "Validation passed."; exit 0 ;;
  *) echo "unknown: $sub"; exit 0 ;;
esac
FAKE_EOF
chmod +x "$FAKE"
export GC_MPR_MINT_CMD="$FAKE"

# run_precheck CHECKOUT FILES [BASE_REF] -> JSON on stdout (status captured by caller)
run_precheck() { "$PRECHECK" "$1" "$2" "owner/repo" "${3:-}" 2>/dev/null; }

# Build a flat (non-git) checkout with a docs.json and given quickstart content.
flat_checkout() { # $1=dir $2=quickstart-body
  mkdir -p "$1/docs"; echo '{}' > "$1/docs/docs.json"; printf '%s\n' "$2" > "$1/docs/quickstart.mdx"
}

# Build a git remote (base) + checkout (PR head) for true baseline-delta tests.
# $1=workdir  $2=base quickstart body  $3=head quickstart body  -> echoes checkout dir
git_baseline() {
  local w="$1" base_body="$2" head_body="$3"
  local remote="$w/remote" co="$w/checkout"
  git init -q -b main "$remote"
  mkdir -p "$remote/docs"; echo '{}' > "$remote/docs/docs.json"
  printf '%s\n' "$base_body" > "$remote/docs/quickstart.mdx"
  git -C "$remote" add -A
  git -C "$remote" -c user.email=t@t -c user.name=t commit -qm base
  git init -q -b prhead "$co"
  git -C "$co" remote add origin "$remote"
  mkdir -p "$co/docs"; echo '{}' > "$co/docs/docs.json"
  printf '%s\n' "$head_body" > "$co/docs/quickstart.mdx"
  echo "$co"
}

assert_status() { # label expected_status json
  local st; st="$(jq -r '.status' <<<"$3" 2>/dev/null)"
  [[ "$st" == "$2" ]] && ok "$1" || bad "$1" "expected status=$2 got=$st :: $(jq -c '{status,failed_checks,reason}' <<<"$3" 2>/dev/null)"
}
assert_exit0() { local label="$1"; shift; "$@" >/dev/null 2>&1; [[ $? -eq 0 ]] && ok "$label (exit 0)" || bad "$label" "nonzero exit"; }

echo "=== docs-render-precheck unit tests ==="

# 1. master switch
d="$ROOT/c1"; flat_checkout "$d" "ok"; printf 'docs/quickstart.mdx\n' > "$ROOT/f1.txt"
assert_status "disabled" "disabled" "$(GC_MPR_DOCS_RENDER_ENABLE=0 run_precheck "$d" "$ROOT/f1.txt")"

# 2. missing checkout
assert_status "missing-checkout" "unavailable" "$(run_precheck "$ROOT/nope" "$ROOT/f1.txt")"

# 3. no config
d="$ROOT/c3"; mkdir -p "$d/src"; printf 'src/x.go\n' > "$ROOT/f3.txt"
assert_status "no-config" "not-applicable" "$(run_precheck "$d" "$ROOT/f3.txt")"

# 4. config present but docs not touched
d="$ROOT/c4"; flat_checkout "$d" "ok"; printf 'src/x.go\n' > "$ROOT/f4.txt"
assert_status "docs-untouched" "not-applicable" "$(run_precheck "$d" "$ROOT/f4.txt")"

# 5. CLI unavailable
d="$ROOT/c5"; flat_checkout "$d" "ok"; printf 'docs/quickstart.mdx\n' > "$ROOT/f5.txt"
assert_status "cli-missing" "unavailable" "$(GC_MPR_MINT_CMD=/no/such/mint run_precheck "$d" "$ROOT/f5.txt")"

# 6. clean head -> pass (no base needed)
d="$ROOT/c6"; flat_checkout "$d" "all good, no markers"; printf 'docs/quickstart.mdx\n' > "$ROOT/f6.txt"
assert_status "clean-pass" "pass" "$(run_precheck "$d" "$ROOT/f6.txt")"

# 7. BASELINE: head broken link is ALSO in base (pre-existing) -> pass
w="$ROOT/c7"; co="$(git_baseline "$w" "BROKENLINK:/old" "BROKENLINK:/old")"; printf 'docs/quickstart.mdx\n' > "$ROOT/f7.txt"
j="$(run_precheck "$co" "$ROOT/f7.txt" main)"
assert_status "baseline-preexisting-suppressed" "pass" "$j"
[[ "$(jq -r '.baseline_compared' <<<"$j")" == "true" ]] && ok "baseline_compared=true (case7)" || bad "baseline_compared (case7)" "got $(jq -c .baseline_compared <<<"$j")"

# 8. BASELINE: head adds a NEW broken link -> fail, lists it
w="$ROOT/c8"; co="$(git_baseline "$w" "BROKENLINK:/old" "BROKENLINK:/old\nBROKENLINK:/brand-new")"
# (printf interprets \n in git_baseline body via %s; emulate two lines)
printf 'docs/quickstart.mdx\n' > "$ROOT/f8.txt"
# rewrite head with two real lines
printf 'BROKENLINK:/old\nBROKENLINK:/brand-new\n' > "$co/docs/quickstart.mdx"
j="$(run_precheck "$co" "$ROOT/f8.txt" main)"
assert_status "baseline-netnew-fail" "fail" "$j"
if jq -e '.failed_checks == ["broken-links"] and (.checks[]|select(.name=="broken-links").new|any(test("/brand-new")))' <<<"$j" >/dev/null 2>&1; then
  ok "netnew-lists-new-link"; else bad "netnew-lists-new-link" "new=$(jq -c '.checks[]|select(.name=="broken-links").new' <<<"$j")"; fi

# 9. BASELINE: validate fails on head AND base -> suppressed (pass)
w="$ROOT/c9"; co="$(git_baseline "$w" "VALIDATEERR" "VALIDATEERR")"; printf 'docs/quickstart.mdx\n' > "$ROOT/f9.txt"
assert_status "validate-preexisting-suppressed" "pass" "$(run_precheck "$co" "$ROOT/f9.txt" main)"

# 10. BASELINE: validate fails on head, passes on base -> net-new fail
w="$ROOT/c10"; co="$(git_baseline "$w" "clean" "VALIDATEERR")"; printf 'docs/quickstart.mdx\n' > "$ROOT/f10.txt"
assert_status "validate-netnew-fail" "fail" "$(run_precheck "$co" "$ROOT/f10.txt" main)"

# 11. NO-BASE FALLBACK: broken link in a CHANGED file -> fail
d="$ROOT/c11"; flat_checkout "$d" "BROKENLINK:/x"; printf 'docs/quickstart.mdx\n' > "$ROOT/f11.txt"
assert_status "nobase-changed-file-fail" "fail" "$(run_precheck "$d" "$ROOT/f11.txt")"

# 12. NO-BASE FALLBACK: broken link only in an UNCHANGED file -> pass
d="$ROOT/c12"; mkdir -p "$d/docs"; echo '{}' > "$d/docs/docs.json"
printf 'BROKENLINK:/x\n' > "$d/docs/other.mdx"        # broken, but NOT changed
printf 'clean\n' > "$d/docs/quickstart.mdx"           # changed, clean
printf 'docs/quickstart.mdx\n' > "$ROOT/f12.txt"
assert_status "nobase-unchanged-file-pass" "pass" "$(run_precheck "$d" "$ROOT/f12.txt")"

# 13. always exit 0 (even on fail)
assert_exit0 "exit0-on-fail" "$PRECHECK" "$ROOT/c11" "$ROOT/f11.txt" "owner/repo" ""

# 14. parser sanity: real mint-format output -> source<TAB>target records
norm_parse() { # feed raw mint output -> records (mirrors the script's two fns)
  sed -E 's/\xc2\xa0/ /g; s/\x1b\[[0-9;?]*[A-Za-z]//g; s/\r//g' \
    | grep -vaiE 'npm warn|deprecated|checking for broken links|validating build|^[[:space:]]*$' \
    | awk '
        /^[Ff]ound .* broken/ { next }
        /^[[:space:]]/ { l=$0; sub(/^[[:space:]]+/,"",l); sub(/^[^[:alnum:]._\/]+[[:space:]]*/,"",l); if(l!=""&&src!="")print src"\t"l; next }
        /[^[:space:]]/ { src=$0 }'
}
# input below uses the real NBSP+glyph indentation (U+00A0 / U+23BF)
recs="$(printf 'found 4 broken links in 2 files\n\nrunbooks/x.md\n\xc2\xa0\xe2\x8e\xbf\xc2\xa0\xc2\xa0../a.md\n\xc2\xa0\xe2\x8e\xbf\xc2\xa0\xc2\xa0../a.md\n\ntutorials/y.md\n\xc2\xa0\xe2\x8e\xbf\xc2\xa0\xc2\xa0img.png\n' | norm_parse | sort -u)"
expected="$(printf 'runbooks/x.md\t../a.md\ntutorials/y.md\timg.png\n' | sort -u)"
[[ "$recs" == "$expected" ]] && ok "parser-extracts-records" || bad "parser-extracts-records" "got: $(echo "$recs" | tr '\n' '|')"

# --- asset reconciliation (gm-mk95b operator ask: reflect the PUBLISHED build) ---
# `mint broken-links` over-reports bare-relative in-tree asset refs the live site
# actually serves (verified: tutorials/03-sessions.md's mayor-*.png serve 200 on
# docs.gascityhall.com). The gate reconciles those away — but ONLY static assets
# whose resolved target EXISTS INSIDE the docs root; never page links, never
# out-of-tree targets (so the engdocs-style .md 404 stays caught).

# 15. asset ref whose file EXISTS in-tree -> reconciled away -> pass (no base)
d="$ROOT/c15"; flat_checkout "$d" "BROKENLINK:logo.png"; : > "$d/docs/logo.png"
printf 'docs/quickstart.mdx\n' > "$ROOT/f15.txt"
j="$(run_precheck "$d" "$ROOT/f15.txt")"
assert_status "asset-in-tree-reconciled-pass" "pass" "$j"
if jq -e '.checks[]|select(.name=="broken-links").reconciled|any(test("logo.png"))' <<<"$j" >/dev/null 2>&1; then
  ok "asset-listed-in-reconciled"; else bad "asset-listed-in-reconciled" "reconciled=$(jq -c '.checks[]|select(.name=="broken-links").reconciled' <<<"$j")"; fi

# 16. asset ref whose file is MISSING on disk -> not reconciled -> fail
d="$ROOT/c16"; flat_checkout "$d" "BROKENLINK:ghost.png"   # no ghost.png written
printf 'docs/quickstart.mdx\n' > "$ROOT/f16.txt"
assert_status "asset-missing-still-fail" "fail" "$(run_precheck "$d" "$ROOT/f16.txt")"

# 17. PAGE link (.md) whose file exists -> NEVER reconciled -> fail (engdocs guard)
d="$ROOT/c17"; flat_checkout "$d" "BROKENLINK:other.md"; printf 'x\n' > "$d/docs/other.md"
printf 'docs/quickstart.mdx\n' > "$ROOT/f17.txt"
assert_status "page-link-not-reconciled-fail" "fail" "$(run_precheck "$d" "$ROOT/f17.txt")"

# 18. asset target that ESCAPES the docs root -> not reconciled -> fail
d="$ROOT/c18"; flat_checkout "$d" "BROKENLINK:../escape.png"; : > "$d/escape.png"   # outside docs/
printf 'docs/quickstart.mdx\n' > "$ROOT/f18.txt"
assert_status "asset-escapes-docroot-fail" "fail" "$(run_precheck "$d" "$ROOT/f18.txt")"

# 19. reconcile knob OFF -> an in-tree asset is NOT reconciled -> fail
d="$ROOT/c19"; flat_checkout "$d" "BROKENLINK:logo.png"; : > "$d/docs/logo.png"
printf 'docs/quickstart.mdx\n' > "$ROOT/f19.txt"
assert_status "reconcile-disabled-fail" "fail" "$(GC_MPR_DOCS_RENDER_ASSET_RECONCILE=0 run_precheck "$d" "$ROOT/f19.txt")"

# 20. subdir asset resolves RELATIVE TO ITS SOURCE DIR -> reconciled (the real case)
d="$ROOT/c20"; mkdir -p "$d/docs/tutorials"; echo '{}' > "$d/docs/docs.json"
printf 'BROKENLINK:mayor.png\n' > "$d/docs/tutorials/03.mdx"; : > "$d/docs/tutorials/mayor.png"
printf 'docs/tutorials/03.mdx\n' > "$ROOT/f20.txt"
assert_status "subdir-asset-reconciled-pass" "pass" "$(run_precheck "$d" "$ROOT/f20.txt")"

# 21. BASELINE: a PR that ADDS a new in-tree asset ref -> net-new but reconciled
#     -> pass. This is the operator scenario: "a PR that adds a screenshot must
#     not be falsely blocked just because the CLI over-reports the bare path."
w="$ROOT/c21"; co="$(git_baseline "$w" "clean" "BROKENLINK:shot.png")"; : > "$co/docs/shot.png"
printf 'docs/quickstart.mdx\n' > "$ROOT/f21.txt"
assert_status "baseline-netnew-asset-reconciled-pass" "pass" "$(run_precheck "$co" "$ROOT/f21.txt" main)"
# 21b. same input, reconcile OFF -> the net-new asset DOES block (reconcile is the cause)
assert_status "baseline-netnew-asset-blocks-when-off" "fail" "$(GC_MPR_DOCS_RENDER_ASSET_RECONCILE=0 run_precheck "$co" "$ROOT/f21.txt" main)"

echo
echo "docs-render-precheck tests: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
