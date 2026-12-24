#!/usr/bin/env bash
# check_docs_commands.sh - Fail when documented commands are wrong.
#
# 1. A `VAR=value curl ... | sh` install line. The assignment applies to curl,
#    not to the shell that runs the script, so the variable never reaches
#    install.sh: docs/RELEASES.md documented `ZCODE_VERSION=0.6.37 curl ... |
#    sh` as the version pin, and it installed the latest release. The working
#    form is `curl ... | VAR=value sh`.
#
# 2. docs/reference/cli.md and docs/reference/slash-commands.md are rendered
#    from `zcode --help` and src/cli/repl_help.zig respectively. Without this
#    gate they rot exactly the way README.md did: 43 of 175 slash commands
#    listed, and half the subcommands and flags documented nowhere.
#
# The second check requires a built binary (zig-out/bin/zcode, or
# $ZCODE_BINARY). `--lint-only [root]` runs only the first, against the
# Markdown under <root> (default: the repository), which is how the
# cli_smoke fixtures exercise it.
#
# Usage: check_docs_commands.sh [--lint-only [root]]
set -euo pipefail

lint_root="."
lint_only=0
if [ "${1:-}" = "--lint-only" ]; then
  lint_only=1
  lint_root="${2:-.}"
fi

# An env assignment (one or more) directly in front of `curl`, on a line that
# pipes into a shell. Matches `ZCODE_VERSION=1 curl -fsSL u | sh`,
# `A=1 B=2 curl u | bash` and `$ X=1 curl u | sudo sh`; leaves
# `curl u | ZCODE_VERSION=1 sh` alone.
misplaced='(^|[;&|`([:space:]])([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)+curl[[:space:]].*\|[[:space:]]*(sudo[[:space:]]+)?(env[[:space:]]+)?(ba|da|z)?sh([[:space:]]|$)'
hits="$(find "$lint_root" -name '*.md' -not -path '*/node_modules/*' -not -path '*/.zig-cache/*' -not -path '*/zig-out/*' -print0 |
  xargs -0 grep -nE "$misplaced" 2>/dev/null || true)"
if [ -n "$hits" ]; then
  echo "FAIL: an environment variable is set for curl instead of for the shell that runs the script:" >&2
  printf '%s\n' "$hits" | sed 's/^/  /' >&2
  echo "  Write it as: curl -fsSL <url> | VAR=value sh" >&2
  exit 1
fi

[ "$lint_only" -eq 1 ] && { echo "docs command lint passed"; exit 0; }

exec bash scripts/generate_docs_reference.sh --check docs/reference
