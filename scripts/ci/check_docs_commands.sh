#!/usr/bin/env bash
# check_docs_commands.sh - Fail when the generated command reference drifts
# from the shipped CLI.
#
# docs/reference/cli.md and docs/reference/slash-commands.md are rendered from
# `zcode --help` and src/cli/repl_help.zig respectively. Without this gate they
# rot exactly the way README.md did: 43 of 175 slash commands listed, and half
# the subcommands and flags documented nowhere.
#
# Requires a built binary (zig-out/bin/zcode, or $ZCODE_BINARY).
#
# Usage: check_docs_commands.sh
set -euo pipefail

exec bash scripts/generate_docs_reference.sh --check docs/reference
