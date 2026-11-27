#!/usr/bin/env bash
# check_ci_gates.sh - Meta-gate: assert the documented gates are real gates.
#
# Every rule here exists because the thing it checks silently broke before:
#
#   1. The nightly Fuzz workflow ran `zig test src/<target>/fuzz_tests.zig`,
#      which roots the module at src/<target>/ and so cannot resolve
#      `@import("../core/...")`. The mcp leg failed to compile for ~40
#      consecutive nights and nobody noticed, because a red scheduled job is
#      invisible on PRs.
#   2. `scripts/ci/cli_smoke.sh` -- the largest behavioural suite in the repo
#      and the thing two of the three most recent fix commits were named after
#      -- was invoked by no workflow at all.
#   3. `zig build test` and `zig build test-integration` were guarded by
#      `if: runner.os != 'Linux'`, so the ubuntu leg ran zero tests on the one
#      platform with a distinct sandbox backend.
#   4. setup-zig's `version:` drifted from build.zig.zon's
#      `minimum_zig_version` (0.16.0 vs 0.17.1) across eight workflow files.
#   5. CONTRIBUTING.md listed pre-push commands that did not match CI, and
#      named gate scripts that did not exist in the tree.
#
# Usage: check_ci_gates.sh
set -euo pipefail

workflows=".github/workflows"
manifest="build.zig.zon"
failures=0

fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

[ -d "$workflows" ] || { echo "workflow directory not found: $workflows" >&2; exit 2; }
[ -f "$manifest" ] || { echo "manifest not found: $manifest" >&2; exit 2; }

# ---------------------------------------------------------------- 1. zig test
# A bare `zig test <path under src/>` roots the module at that path's directory
# and never configures the `zcode_runtime` module every shim imports. Tests and
# fuzz harnesses must be built through build.zig.
# `grep -v ':[[:space:]]*#'` drops YAML/shell comment lines, so the comment in
# fuzz.yml explaining why this is banned does not trip the rule.
bare_zig_test="$(grep -RnE '(^|[^-[:alnum:]_])zig test[[:space:]]+"?(src|tests)/' "$workflows" |
  grep -vE ':[0-9]+:[[:space:]]*#' || true)"
if [ -n "$bare_zig_test" ]; then
  fail "a workflow runs a bare 'zig test' on a path inside the module tree."
  echo "      Use a 'zig build' step instead (e.g. 'zig build fuzz-<target>')." >&2
  echo "$bare_zig_test" >&2
fi

# ------------------------------------------------------------- 2. cli_smoke.sh
if ! grep -Rq 'cli_smoke\.sh' "$workflows"; then
  fail "no workflow runs scripts/ci/cli_smoke.sh."
fi

# --------------------------------------------------- 3. per-OS test exclusions
os_skipped_tests="$(grep -nE "if:.*runner\.os" "$workflows/ci.yml" || true)"
if [ -n "$os_skipped_tests" ]; then
  # Only the test steps matter; a platform-specific *install* step is fine.
  while IFS= read -r line; do
    lineno="${line%%:*}"
    next="$(sed -n "$((lineno + 1)),$((lineno + 2))p" "$workflows/ci.yml")"
    if printf '%s' "$next" | grep -q 'zig build test'; then
      fail "ci.yml gates a test step on runner.os (line $lineno); tests must run on every matrix OS."
      echo "      Skip an individual test by name in its own file instead." >&2
    fi
  done <<EOF
$os_skipped_tests
EOF
fi

# --------------------------------------------------------- 4. toolchain pinning
declared="$(sed -n 's/.*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest" | head -n 1)"
if [ -z "$declared" ]; then
  fail "could not read .minimum_zig_version from $manifest."
else
  # Every `version:` that belongs to a setup-zig step must match the manifest.
  while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    file="${hit%%:*}"
    rest="${hit#*:}"
    lineno="${rest%%:*}"
    # setup-zig's `version:` is within the next few lines of the `uses:` line.
    found="$(sed -n "$((lineno)),$((lineno + 6))p" "$file" | sed -n 's/.*version:[[:space:]]*"\{0,1\}\([0-9][0-9.]*\)"\{0,1\}.*/\1/p' | head -n 1)"
    if [ -z "$found" ]; then
      fail "$file:$lineno pins setup-zig but declares no version."
    elif [ "$found" != "$declared" ]; then
      fail "$file:$lineno uses Zig $found but $manifest declares $declared."
    fi
  done <<EOF
$(grep -RnE 'uses:[[:space:]]*mlugg/setup-zig' "$workflows" .github/actions 2>/dev/null || true)
EOF
fi

# ------------------------------------------------- 5. documented gates exist
# Any scripts/ci/*.sh path named in contributor docs must be in the tree, and
# must be wired into a workflow. A documented gate nobody can run is worse
# than no gate: it teaches contributors the whole list is stale.
docs_to_scan="CONTRIBUTING.md CLAUDE.md docs/CONTRIBUTING.md"
for doc in $docs_to_scan; do
  [ -f "$doc" ] || continue
  while IFS= read -r script; do
    [ -n "$script" ] || continue
    if [ ! -f "$script" ]; then
      fail "$doc names $script, which does not exist in the tree."
      continue
    fi
    base="$(basename "$script")"
    if ! grep -Rq "$base" "$workflows"; then
      fail "$doc names $script as a gate, but no workflow runs it."
    fi
  done <<EOF
$(grep -oE 'scripts/ci/[A-Za-z0-9_./-]+\.sh' "$doc" | sort -u)
EOF
done

if [ "$failures" -gt 0 ]; then
  echo "" >&2
  echo "$failures CI gate problem(s). The documented gate set and the enforced" >&2
  echo "gate set must be the same list." >&2
  exit 1
fi

echo "CI gate wiring verified (toolchain $declared)"
