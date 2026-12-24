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
#   7. The AI bot workflows ran the model in a job whose checkout persisted
#      the job's write token into .git/config, which the model's read-only
#      Read tool could quote into a public comment.
#   8. The release ran `npm ci` (third-party install scripts) in the job that
#      held id-token and contents: write, i.e. the job that signs releases.
#
# Each rule matches the *shape* of its regression, not the exact spelling the
# regression first wore. The fixtures in scripts/ci/cli_smoke.sh ("ci gate
# meta-check ...") hold that line: they re-introduce each regression in a
# different spelling and assert this script still fails.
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

# Emits "<file>:<lineno>:<text>" for every line under $workflows, with
# comments removed. A "#" at the start of a line, or one preceded by
# whitespace, begins a comment -- which covers YAML comments and shell
# comments inside a `run:` block scalar alike. This is why rule 1 no longer
# needs a special case for fuzz.yml's comment explaining the ban, and why
# commenting the cli_smoke step out no longer satisfies rule 2.
stripped_workflow_lines() {
  find "$workflows" -type f -print0 | while IFS= read -r -d '' wf; do
    awk -v fn="$wf" '
      {
        line = $0
        if (match(line, /(^|[ \t])#/)) line = substr(line, 1, RSTART - 1)
        printf "%s:%d:%s\n", fn, NR, line
      }
    ' "$wf"
  done
}

# Materialised ONCE, deliberately: re-running the producer per rule spawns one
# awk per workflow file per rule, and whichever rule reads it must not be able
# to stop reading early. See the `-q` note on rule 2 below.
all_workflow_lines="$(stripped_workflow_lines)"

# No reader in this file may exit before its writer has finished.
#
# `<producer> | grep -q <pat>` is a SIGPIPE trap under `set -o pipefail`:
# `grep -q` exits on its FIRST match, the writer dies on EPIPE, the pipeline
# status becomes 141, and `if ! <pipeline>` then turns that into a *true*
# branch -- the rule reports a failure it never detected. It is also
# order-dependent, so it fired on Linux (where `find` enumerated ci.yml early
# enough for the match to land in grep's first read chunk) and passed on macOS
# (where ci.yml came last and the writer finished first).
#
# Materialising the lines first is NOT sufficient: `printf` is a builtin, but
# bash runs it in a pipeline subshell with SIGPIPE at its default disposition,
# so once the payload outgrows the pipe buffer `printf ... | grep -q` returns
# 141 exactly like awk did. Reproduced with a 15 MB payload: status 141, and
# the `if !` branch claimed "no match" on a string that contained the match.
#
# So: match with a grep that DRAINS its input (no `-q`, output discarded), and
# use `sed -n '1p'` rather than `head -n 1`, which also exits early.
lines_match() { # lines_match <extended-regex> -- reads $all_workflow_lines
  printf '%s\n' "$all_workflow_lines" | grep -E "$1" >/dev/null
}

# ---------------------------------------------------------------- 1. zig test
# A bare `zig test <path>` roots the module at that path's directory and never
# configures the `zcode_runtime` module every shim imports. Tests and fuzz
# harnesses must be built through build.zig.
#
# The target is matched as "any token ending in .zig, or any src/ or tests/
# path", with any number of flags allowed in between, so
# `zig test ./src/mcp/fuzz_tests.zig` and
# `zig test -femit-bin=/tmp/f src/mcp/fuzz_tests.zig` are caught as well as
# the verbatim `zig test src/mcp/fuzz_tests.zig` that kept the nightly fuzz
# job red for ~40 nights.
bare_zig_test="$(printf '%s\n' "$all_workflow_lines" |
  grep -E '(^|[^-[:alnum:]_])zig test[[:space:]]+[^;&|]*(\.zig([[:space:]]|$)|(^|[^[:alnum:]_])(src|tests)/)' || true)"
if [ -n "$bare_zig_test" ]; then
  fail "a workflow runs a bare 'zig test' on a path inside the module tree."
  echo "      Use a 'zig build' step instead (e.g. 'zig build fuzz-<target>')." >&2
  echo "$bare_zig_test" >&2
fi

# ------------------------------------------------------------- 2. cli_smoke.sh
# The suite must actually be *invoked* on a live line. Merely being named
# somewhere in the directory is not enough: a commented-out step used to keep
# this rule green.
# Accepted invocation shapes: `bash|sh|source <path>`, an absolute or `./`
# path, a path on the `run:` key itself, and a path alone on a line inside a
# `run: |` block scalar. A `name:` value mentioning the script is not one.
smoke_invocation='(^|[[:space:]])(bash|sh|source)[[:space:]]+[^[:space:]]*cli_smoke\.sh'
smoke_invocation="$smoke_invocation|(^|[[:space:]])\.?/[^[:space:]]*cli_smoke\.sh"
smoke_invocation="$smoke_invocation|run:[[:space:]]*[^[:space:]]*cli_smoke\.sh"
smoke_invocation="$smoke_invocation|^[^:]*:[0-9]+:[[:space:]]*[^[:space:]]*cli_smoke\.sh([[:space:]]|\$)"
if ! lines_match "$smoke_invocation"; then
  fail "no workflow invokes scripts/ci/cli_smoke.sh on a non-comment line."
fi

# --------------------------------------------------- 3. per-OS test exclusions
# Parsed per *step*, not per line. The previous version looked only at the one
# or two lines following an `if:`, so moving the guard below the `run:` key --
# byte-different, semantically identical YAML -- slipped through. A step that
# runs `zig build test` or `zig build test-integration` may not carry an
# OS-conditional `if:` anywhere in its block. A platform-specific *install*
# step is still fine: it runs no tests.
os_gated_test_steps="$(awk '
  function flush() {
    if (has_test && guard > 0)
      printf "%s:%d: step \"%s\"\n", FILENAME, guard, (name == "" ? "(unnamed)" : name)
    has_test = 0; guard = 0; name = ""
  }
  BEGIN { has_test = 0; guard = 0; name = "" }
  /^[ \t]*-[ \t]+[A-Za-z_-]+:/ { flush() }
  {
    if (name == "" && $0 ~ /(^|[ \t])name:[ \t]*[^ \t]/) {
      n = $0
      sub(/^.*name:[ \t]*/, "", n)
      name = n
    }
    if ($0 ~ /zig build[ \t]+test(-integration)?([ \t]|$)/) has_test = 1
    if ($0 ~ /(^|[ \t])if:/ && $0 ~ /(runner\.os|matrix\.os|RUNNER_OS)/) guard = FNR
  }
  END { flush() }
' "$workflows/ci.yml")"
if [ -n "$os_gated_test_steps" ]; then
  fail "ci.yml gates a test step on the runner OS; tests must run on every matrix OS."
  echo "      Skip an individual test by name in its own file instead." >&2
  echo "$os_gated_test_steps" >&2
fi

# --------------------------------------------------------- 4. toolchain pinning
declared="$(sed -n 's/.*\.minimum_zig_version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest" | sed -n '1p')"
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
    found="$(sed -n "$((lineno)),$((lineno + 6))p" "$file" | sed -n 's/.*version:[[:space:]]*"\{0,1\}\([0-9][0-9.]*\)"\{0,1\}.*/\1/p' | sed -n '1p')"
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

# ------------------------------------- 6. Linux sandbox backend is installed
# A Linux job that runs the test suite or the parity benchmark must install
# bubblewrap. bwrap is the ONLY enforced shell-sandbox backend on Linux: with
# it absent, `hasShellSandboxBackend` is false for every enforced profile, so
# the sandboxed-shell tests skip themselves and the benchmark's ~52
# Bash-dependent scenarios measure the unsandboxed fallback instead of the
# thing we ship. Both failures are silent -- a skip and a pass.
#
# This is rule 3's sibling. Rule 3 stops the ubuntu leg being told not to run
# the tests; this stops it running them with the backend missing, which looks
# green for the same reason.
#
# The parity-bench job scored for weeks on a bwrap that ubuntu-latest merely
# happened to ship, while the benchmark's Bash leg was failing outright for an
# unrelated reason -- a runner-image change could have swapped one silent
# failure for another with nothing to show it.
#
# Checked per JOB, not per file: a sibling job installing bubblewrap says
# nothing about this one.
sandboxless_linux_jobs="$(awk '
  function flush() {
    if (linux && needs && !has)
      printf "%s: job \"%s\"\n", FILENAME, job
    linux = 0; needs = 0; has = 0
  }
  BEGIN { linux = 0; needs = 0; has = 0; job = "" }
  {
    line = $0
    if (match(line, /(^|[ \t])#/)) line = substr(line, 1, RSTART - 1)

    # A key at exactly two-space indent starts the next job.
    if (line ~ /^  [A-Za-z0-9_-]+:[ \t]*$/) {
      flush()
      job = line
      sub(/^  /, "", job); sub(/:[ \t]*$/, "", job)
      next
    }
    if (line ~ /ubuntu/) linux = 1
    if (line ~ /zig build[ \t]+test(-integration)?([ \t]|$)/) needs = 1
    if (line ~ /bench\/(tui\/)?run\.sh/) needs = 1
    if (line ~ /bubblewrap/) has = 1
  }
  END { flush() }
' "$workflows/ci.yml")"
if [ -n "$sandboxless_linux_jobs" ]; then
  fail "a Linux ci.yml job runs tests or the benchmark without installing bubblewrap."
  echo "      bwrap is the only enforced shell-sandbox backend on Linux; without it" >&2
  echo "      the sandbox tests skip and the benchmark measures the fallback." >&2
  echo "$sandboxless_linux_jobs" >&2
fi

# --------------------------- 7 + 8. what privileged and model-driven jobs run
# Parsed per JOB, with the job's effective token permissions: its own
# `permissions:`, else the workflow's, else "undeclared" (the repository
# default, which may be write, so it counts as write here).
#
#   7. A job that runs a model -- it reads a provider API key secret, runs a
#      bot script in its `run` mode, or uses the ./.github/actions/zcode
#      action -- must
#      declare permissions with no `write` scope, must not reference a GitHub
#      token, and every actions/checkout in it must set
#      `persist-credentials: false`. The model's tools can read files; a
#      persisted checkout token is a file.
#   8. No job whose token has `id-token: write` or `contents: write` may run
#      a package manager (npm, npx, yarn, pnpm, pip). One compromised build
#      dependency in such a job can sign as the release workflow.
job_policy_violations="$(find "$workflows" -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | sort -z | xargs -0 awk '
  function perm_line(line,   k, v) {
    k = line; sub(/^[ \t]*/, "", k); v = k
    sub(/:.*/, "", k); sub(/^[^:]*:[ \t]*/, "", v); sub(/[ \t]+$/, "", v)
    if (k == "" || v == "") return
    if (v == "write") { pw = 1; if (k == "id-token") pid = 1; if (k == "contents") pcw = 1 }
  }
  function inline_perm(v) {
    if (v == "write-all") { pw = 1; pid = 1; pcw = 1 }
  }
  function flush(   ew, eid, ecw, where) {
    if (job != "" && !reusable) {
      if (jdecl) { ew = jw; eid = jid; ecw = jcw }
      else if (wdecl) { ew = ww; eid = wid; ecw = wcw }
      else { ew = 1; eid = 0; ecw = 1 }
      where = cur ": job \"" job "\""
      if (model) {
        if (!jdecl && !wdecl) print "7 " where ": runs a model but declares no permissions"
        else if (ew) print "7 " where ": runs a model with a write-scoped token"
        if (tokenref) print "7 " where ": runs a model with a GitHub token in reach (" tokenref ")"
        if (badco) print "7 " where ": runs a model after a checkout without persist-credentials: false"
      }
      if (pkg && (eid || ecw)) print "8 " where ": runs " pkg " with id-token: write or contents: write"
    }
    job = ""; reusable = 0; jdecl = 0; jw = 0; jid = 0; jcw = 0
    model = 0; tokenref = ""; badco = 0; inco = 0; coyes = 0; pkg = ""
  }
  function end_step() { if (inco && !coyes) badco = 1; inco = 0; coyes = 0 }
  FNR == 1 { if (NR != 1) { end_step(); flush() } cur = FILENAME; injobs = 0; wdecl = 0; ww = 0; wid = 0; wcw = 0; mode = "" }
  {
    line = $0
    if (match(line, /(^|[ \t])#/)) line = substr(line, 1, RSTART - 1)
    if (line ~ /^[ \t]*$/) next

    if (line ~ /^[A-Za-z]/) {
      mode = ""
      if (line ~ /^jobs:/) { injobs = 1; next }
      if (line ~ /^permissions:/) {
        wdecl = 1; v = line; sub(/^permissions:[ \t]*/, "", v)
        pw = 0; pid = 0; pcw = 0; inline_perm(v); ww = pw; wid = pid; wcw = pcw
        if (v == "") mode = "wperm"
      }
      next
    }
    if (mode == "wperm" && line ~ /^  [A-Za-z]/) { pw = ww; pid = wid; pcw = wcw; perm_line(line); ww = pw; wid = pid; wcw = pcw; next }
    if (!injobs) next

    if (line ~ /^  [A-Za-z0-9_-]+:[ \t]*$/) {
      end_step(); flush()
      job = line; sub(/^  /, "", job); sub(/:[ \t]*$/, "", job); mode = ""
      next
    }
    if (line ~ /^    [A-Za-z]/) mode = ""
    if (line ~ /^    uses:/) reusable = 1
    if (line ~ /^    permissions:/) {
      jdecl = 1; v = line; sub(/^    permissions:[ \t]*/, "", v)
      pw = 0; pid = 0; pcw = 0; inline_perm(v); jw = pw; jid = pid; jcw = pcw
      if (v == "") mode = "jperm"
      next
    }
    if (mode == "jperm" && line ~ /^      [A-Za-z]/) { pw = jw; pid = jid; pcw = jcw; perm_line(line); jw = pw; jid = pid; jcw = pcw; next }

    if (line ~ /^      - /) end_step()
    if (line ~ /uses:[ \t]*actions\/checkout@/) inco = 1
    if (line ~ /persist-credentials:[ \t]*false/) coyes = 1
    if (line ~ /secrets\.[A-Z0-9_]*API_KEY|(respond_to_mention|triage_issue|scheduled_review)\.sh[ \t]+run|review_pr\.sh|uses:[ \t]*\.\/\.github\/actions\/zcode/) model = 1
    if (match(line, /GH_TOKEN|GITHUB_TOKEN|github\.token/)) tokenref = substr(line, RSTART, RLENGTH)
    if (match(line, /(^|[ \t;&|(])(npm|npx|yarn|pnpm|pip3?)[ \t]/)) { pkg = substr(line, RSTART, RLENGTH); gsub(/[ \t;&|(]/, "", pkg) }
  }
  END { end_step(); flush() }
')"
if printf '%s\n' "$job_policy_violations" | grep '^7 ' >/dev/null; then
  fail "a job that runs a model can reach a GitHub write token."
  echo "      Give it permissions with no write scope, no GH_TOKEN/GITHUB_TOKEN, and" >&2
  echo "      persist-credentials: false on every checkout; post results from a separate job." >&2
  printf '%s\n' "$job_policy_violations" | sed -n 's/^7 /      /p' >&2
fi
if printf '%s\n' "$job_policy_violations" | grep '^8 ' >/dev/null; then
  fail "a job that can sign or write runs a package manager."
  echo "      Build with npm/pip in a separate contents: read job (npm ci --ignore-scripts)" >&2
  echo "      and pass the output as an artifact." >&2
  printf '%s\n' "$job_policy_violations" | sed -n 's/^8 /      /p' >&2
fi

if [ "$failures" -gt 0 ]; then
  echo "" >&2
  echo "$failures CI gate problem(s). The documented gate set and the enforced" >&2
  echo "gate set must be the same list." >&2
  exit 1
fi

echo "CI gate wiring verified (toolchain $declared)"
