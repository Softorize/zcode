## Summary

- what changed
- why it changed
- any compatibility or migration impact

## Validation

- [ ] Ran the full **Pre-push checks** in [CONTRIBUTING.md](../CONTRIBUTING.md), in order: the security-scan block (SAST, dependency pin, workflow pins, CI gate wiring, gitleaks) and the build-and-test block (`zig fmt --check build.zig src tests tools`, script checks, ReleaseSafe build, `cli_smoke.sh` straight after it, man page and command reference checks, `zig build test`, `zig build test-integration`, the VS Code extension build)
- [ ] Changes to the release path (`.github/workflows/release*.yml`, `scripts/release/`, `install.sh`, `build.zig`, `extensions/vscode/`, `src/update.zig`): the **Release dry run** workflow is green on this PR
- [ ] docs/help text updated where needed

## Notes

- security-sensitive changes called out
- workflow changes checked with `actionlint` where available
