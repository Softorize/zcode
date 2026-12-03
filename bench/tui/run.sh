#!/usr/bin/env bash
# zcode INTERACTIVE parity benchmark entry point.
#
#   bench/tui/run.sh [--cli zcode|reference|both] [--id ID] [--json out.json]
#                    [--jobs N] [--list] [--keep] [--verbose] [--repeat N]
#                    [--check-baseline] [--write-baseline]
#                    [--write-reference-status]
#
# Each CLI is driven through a real pseudo-terminal against the same scripted
# local mock of the public Anthropic Messages API that bench/run.sh uses: no
# real model, no network, no API spend.  See bench/tui/README.md.
#
# Portability: POSIX-ish bash (works on bash 3.2, the macOS system bash).
set -eu

here=$(cd "$(dirname "$0")" && pwd)

# Python 3 stdlib only -- no pip dependencies, by design.
py=${BENCH_PYTHON:-}
if [ -z "$py" ]; then
  for candidate in python3 python3.14 python3.13 python3.12 python3.11 python; do
    if command -v "$candidate" >/dev/null 2>&1; then
      py=$candidate
      break
    fi
  done
fi
if [ -z "$py" ]; then
  echo "bench/tui: no python3 on PATH (set BENCH_PYTHON to one)" >&2
  exit 2
fi

# -I isolates the interpreter from the environment and the cwd, so a stray
# json.py in a fixture can never be imported instead of the stdlib.  The tier's
# own modules live in $here, which runner.py puts on sys.path itself, and
# bench/ is appended by clis.py for mockapi and the scripted adapters.
exec "$py" -I "$here/runner.py" "$@"
