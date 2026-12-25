# Contributing to zcode

Thanks for contributing.

## Getting started

Prerequisites:

- Zig `0.17.1`
- Node.js `22` for the VS Code extension
- Git

Bootstrap and verify the repo:

```bash
zig build
zig build test

cd extensions/vscode
npm ci --ignore-scripts
npm run compile
```

## Pre-push checks

This is the full gate set CI runs, in CI's order. Running a shorter list is
how branches go red on checks they never saw locally.

```bash
# --- security scan job ---------------------------------------------------
bash scripts/ci/zig_sast.sh src
bash scripts/ci/check_dependency_pin.sh build.zig.zon scripts/ci/allowed_dependencies.txt
GITHUB_TOKEN=$(gh auth token) bash scripts/ci/check_workflow_pins.sh --online
bash scripts/ci/check_install_sh.sh
bash scripts/ci/check_ci_gates.sh
gitleaks detect --source .                # if installed locally

# --- build-and-test job (this order matters) -----------------------------
zig fmt --check build.zig src tests tools
bash -n install.sh && find scripts -name '*.sh' -print0 | xargs -0 -n1 bash -n
zig build -Doptimize=ReleaseSafe
bash scripts/ci/cli_smoke.sh              # asserts exit codes against the
                                          # ReleaseSafe build shape
bash scripts/ci/gen_man.sh --check        # regenerate: drop --check
bash scripts/ci/check_docs_commands.sh    # regenerate:
                                          # scripts/generate_docs_reference.sh
bash scripts/ci/check_fleet_docs.sh       # docs/fleet examples must load
zig build test
zig build test-integration

cd extensions/vscode
npm ci --ignore-scripts
npm run compile
npm run package
```

**`cli_smoke.sh` must run immediately after the ReleaseSafe build.** It
asserts exit codes against the shipped build shape, and `zig build test`
reinstalls a *Debug* binary over `zig-out/bin/zcode`; run it after that and
assertions fail for reasons unrelated to your change.

Two gates drift silently as you work and need regenerating rather than just
checking: `scripts/ci/gen_man.sh` (after any `--help` change) and
`scripts/generate_docs_reference.sh` (after touching the help table or
`src/cli/repl_help.zig`).

`scripts/ci/check_ci_gates.sh` is the meta-gate: it fails if a documented gate
script is missing, if no workflow runs it, if a workflow skips tests per OS, if
a `setup-zig` pin drifts from `minimum_zig_version` in `build.zig.zon`, or if a
Linux job runs the test suite or the parity benchmark without installing
bubblewrap (`bwrap` is the only enforced shell-sandbox backend on Linux, and
without it the sandbox tests skip themselves and the benchmark silently
measures the unisolated fallback).

## Change scope

- Keep pull requests narrowly scoped.
- Do not mix refactors with behavior changes unless they are directly coupled.
- Update docs and help text when CLI flags, commands, config fields, or workflows change.
- Add or update tests for parser changes, protocol changes, and user-facing command flows.

## Project-specific notes

- Use the `mock` provider for deterministic CLI and REPL verification where possible.
- If you change release or GitHub automation scripts, validate them with `bash -n`.
- If you change `install.sh`, run `bash scripts/ci/check_install_sh.sh`. That
  file is piped into `sh`, so it must be POSIX (no arrays, no `[[ ]]`, no
  `set -o pipefail`); `bash -n` cannot see any of those.
- If you change MCP, session, or updater behavior, include a smoke test path in the PR description.
- Security-sensitive changes should document file-permission, auth, and failure-mode impacts.

## Pull requests

Before opening a PR, make sure:

- the branch builds cleanly
- tests pass locally
- new commands appear in `README.md` and REPL help where relevant
- migrations or compatibility behavior are called out explicitly

## Security issues

Do not open public issues for suspected vulnerabilities. Follow [SECURITY.md](SECURITY.md) instead.
