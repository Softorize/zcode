#!/usr/bin/env bash
# generate_docs_reference.sh - Render the CLI and slash-command reference pages.
#
# Both pages are generated, never hand-edited, because the hand-written
# version drifted badly: README.md documented 43 slash commands against a
# 150-entry catalogue, and roughly half the shipped subcommands and flags
# (keychain, doctor, skills, ps/attach/logs, --print, --sandbox, --worktree,
# --output-format, ...) appeared nowhere in the docs at all.
#
#   docs/reference/cli.md             <- `zcode --help`
#   docs/reference/slash-commands.md  <- src/cli/repl_help.zig GROUPS
#
# `--check` regenerates into a temp dir and diffs instead of writing, which is
# what CI runs (scripts/ci/check_docs_commands.sh).
#
# Usage: generate_docs_reference.sh [--check] [output_dir]
set -euo pipefail

CHECK=0
if [ "${1:-}" = "--check" ]; then
  CHECK=1
  shift
fi

OUTPUT_DIR="${1:-docs/reference}"
BINARY="${ZCODE_BINARY:-./zig-out/bin/zcode}"
HELP_SOURCE="src/cli/repl_help.zig"

if [ ! -x "$BINARY" ]; then
  echo "FAIL: $BINARY not found or not executable. Run 'zig build' first or set ZCODE_BINARY." >&2
  exit 1
fi
if [ ! -f "$HELP_SOURCE" ]; then
  echo "FAIL: $HELP_SOURCE not found (run from the repo root)." >&2
  exit 1
fi

write_cli_reference() {
  cat <<'MARKDOWN'
# CLI reference

Generated from `zcode --help` by `scripts/generate_docs_reference.sh`. Do not
edit by hand -- `scripts/ci/check_docs_commands.sh` fails CI when this file and
the binary disagree.

Per-subcommand help is available by running the subcommand with no arguments,
for example `zcode config`, `zcode keychain`, `zcode mcp`.

See also:

- [Getting started](../getting-started.md)
- [Slash-command reference](slash-commands.md)
- [Configuration reference](configuration.md)

## `zcode --help`

```text
MARKDOWN
  "$BINARY" --help
  cat <<'MARKDOWN'
```
MARKDOWN
}

write_slash_reference() {
  cat <<'MARKDOWN'
# Slash-command reference

Generated from the `GROUPS` table in `src/cli/repl_help.zig` by
`scripts/generate_docs_reference.sh`. Do not edit by hand --
`scripts/ci/check_docs_commands.sh` fails CI when this file and the source
table disagree.

These are the commands available at the interactive prompt. Inside a session,
`/help` shows the same catalogue, `/help all` includes the entries marked
*extra* below, and `/help keys` shows the keyboard reference.

Entries marked *extra* are zcode-only commands (or alternative spellings of a
canonical command). They are fully dispatchable; they are just hidden from the
default `/help` screen to keep it scannable.

MARKDOWN

  # Pull the ordered (title -> array name) list out of GROUPS, then dump each
  # referenced HelpEntry array in order.
  awk '
    /^pub const GROUPS = \[_\]HelpGroup\{/ { in_groups = 1; next }
    in_groups && /^\};/ { in_groups = 0; next }
    in_groups {
      if (match($0, /\.title = "[^"]*"/)) {
        title = substr($0, RSTART + 10, RLENGTH - 11)
        if (match($0, /\.entries = &[A-Za-z0-9_]+/)) {
          name = substr($0, RSTART + 12, RLENGTH - 12)
          order[++n] = name
          titles[name] = title
        }
      }
      next
    }
    /^const [A-Za-z0-9_]+ = \[_\]HelpEntry\{/ {
      split($0, parts, " ")
      current = parts[2]
      next
    }
    current && /^\};/ { current = ""; next }
    current && /\.usage = "/ {
      if (match($0, /\.usage = "[^"]*"/)) {
        usage = substr($0, RSTART + 10, RLENGTH - 11)
        desc = ""
        if (match($0, /\.desc = "[^"]*"/)) desc = substr($0, RSTART + 9, RLENGTH - 10)
        hidden = ($0 ~ /\.is_hidden = true/) ? " *(extra)*" : ""
        rows[current] = rows[current] sprintf("| `%s` | %s%s |\n", usage, desc, hidden)
      }
      next
    }
    END {
      for (i = 1; i <= n; i++) {
        name = order[i]
        printf "## %s\n\n", titles[name]
        print "| Command | Description |"
        print "| --- | --- |"
        printf "%s", rows[name]
        print ""
      }
    }
  ' "$HELP_SOURCE"
}

write_config_keys_reference() {
  cat <<'MARKDOWN'
# Accepted configuration keys

Generated from `zcode config schema` by `scripts/generate_docs_reference.sh`.
Do not edit by hand -- `scripts/ci/check_docs_commands.sh` fails CI when this
file and the binary disagree.

This page is the complete list of keys `config.toml` and the in-session `/config set`
accept; unknown keys are reported as a warning and ignored. For what the keys
*mean*, which file to put them in, and the precedence between files, see
[Configuration](configuration.md).

MARKDOWN

  # `config schema` emits one property per line, e.g.
  #   "approval_mode": { "type": "string", "enum": ["tiered-auto", "manual"] },
  local tmp_home
  tmp_home="$(mktemp -d)"
  ZCODE_HOME="$tmp_home" "$BINARY" config schema 2>/dev/null | awk '
    BEGIN {
      print "| Key | Type | Allowed values |"
      print "| --- | --- | --- |"
    }
    /^[[:space:]]*"[a-z0-9_]+":[[:space:]]*\{/ {
      match($0, /"[a-z0-9_]+":/)
      key = substr($0, RSTART + 1, RLENGTH - 3)
      # Skip the schema envelope wrapper line: "properties": {
      if (key == "properties") next
      type = "-"
      if (match($0, /"type":[[:space:]]*"[a-z]+"/)) {
        t = substr($0, RSTART, RLENGTH)
        match(t, /"[a-z]+"$/)
        type = substr(t, RSTART + 1, RLENGTH - 2)
      }
      allowed = "any"
      if (match($0, /"enum":[[:space:]]*\[[^]]*\]/)) {
        e = substr($0, RSTART, RLENGTH)
        gsub(/"enum":[[:space:]]*\[/, "", e)
        gsub(/\]/, "", e)
        gsub(/"/, "`", e)
        allowed = e
      }
      printf "| `%s` | %s | %s |\n", key, type, allowed
      count++
    }
    END { printf "\n%d keys accepted.\n", count }
  '
  rm -rf "$tmp_home"
}

emit() {
  local dir="$1"
  mkdir -p "$dir"
  write_cli_reference >"$dir/cli.md"
  write_slash_reference >"$dir/slash-commands.md"
  write_config_keys_reference >"$dir/configuration-keys.md"
}

if [ "$CHECK" -eq 1 ]; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  emit "$tmp"
  status=0
  for page in cli.md slash-commands.md configuration-keys.md; do
    if [ ! -f "$OUTPUT_DIR/$page" ]; then
      echo "FAIL: $OUTPUT_DIR/$page is missing. Run scripts/generate_docs_reference.sh." >&2
      status=1
      continue
    fi
    if ! diff -u "$OUTPUT_DIR/$page" "$tmp/$page"; then
      echo "FAIL: $OUTPUT_DIR/$page is stale. Run scripts/generate_docs_reference.sh." >&2
      status=1
    fi
  done
  if [ "$status" -ne 0 ]; then
    exit 1
  fi
  echo "command reference pages are current"
  exit 0
fi

emit "$OUTPUT_DIR"
echo "Wrote $OUTPUT_DIR/cli.md, $OUTPUT_DIR/slash-commands.md and $OUTPUT_DIR/configuration-keys.md."
