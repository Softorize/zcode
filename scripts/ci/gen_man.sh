#!/usr/bin/env bash
# gen_man.sh - Regenerate docs/man/zcode.1, or check it is current.
#
# The shipped man page went seven months and two minor versions stale
# (`.TH ZCODE 1 "2026-04-24" "zcode 0.10.362+246e91ee.dirty"` against a 0.12.x
# binary), missing a dozen subcommands and two dozen flags, because
# regeneration was a manual step somebody had to remember. This is the gate:
# `--check` fails CI when `zcode --help` and the man page disagree.
#
# The `.TH` header line is excluded from the comparison: it carries the build
# date and the git-suffixed build version, which differ on every build and
# would make the gate fire on every commit regardless of help-text drift.
#
# Requires a built binary (zig-out/bin/zcode, or $ZCODE_BINARY).
#
# Usage: gen_man.sh [--check]
set -euo pipefail

TARGET="docs/man/zcode.1"

if [ "${1:-}" != "--check" ]; then
  bash scripts/generate_manpage.sh "$(dirname "$TARGET")"
  exit 0
fi

if [ ! -f "$TARGET" ]; then
  echo "FAIL: $TARGET is missing. Run scripts/ci/gen_man.sh." >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

bash scripts/generate_manpage.sh "$tmp" >/dev/null

# Drop the volatile .TH line from both sides before comparing.
strip_th() { grep -v '^\.TH ZCODE ' "$1"; }

if ! diff -u <(strip_th "$TARGET") <(strip_th "$tmp/zcode.1"); then
  echo "FAIL: $TARGET is stale. Run 'bash scripts/ci/gen_man.sh' and commit the result." >&2
  exit 1
fi

echo "man page is current"
