#!/usr/bin/env bash
# zcode parity benchmark entry point.
#
#   bench/run.sh [--cli zcode|reference|both] [--category C] [--id ID]
#                [--jobs N] [--json out.json] [--list] [--keep]
#                [--check-baseline] [--write-baseline]
#                [--write-reference-status]
#
# Every CLI under test is driven against a scripted local mock of the public
# Anthropic Messages API: no real model, no network, no API spend.  See
# bench/README.md.
#
# Portability: POSIX-ish bash (works on bash 3.2, the macOS system bash), no
# arrays beyond "$@", no process substitution, no `pipefail` around a command
# whose reader exits early.
set -eu

here=$(cd "$(dirname "$0")" && pwd)

# Python 3 stdlib only -- no pip dependencies, by design.
py=${BENCH_PYTHON:-}
if [ -z "$py" ]; then
  for candidate in python3 python3.13 python3.12 python3.11 python; do
    if command -v "$candidate" >/dev/null 2>&1; then
      py=$candidate
      break
    fi
  done
fi
if [ -z "$py" ]; then
  echo "bench: no python3 on PATH (set BENCH_PYTHON to one)" >&2
  exit 2
fi

# -I isolates the interpreter from the environment and the cwd, so a stray
# json.py in a scenario fixture can never be imported instead of the stdlib.
# The bench modules live in $here, which runner.py puts on sys.path itself.
exec "$py" -I "$here/runner.py" "$@"
