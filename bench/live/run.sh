#!/usr/bin/env bash
# zcode LIVE benchmark entry point -- the real-model task tier.
#
#   bench/live/run.sh [--cli zcode|reference|both] [--task ID] [--json out.json]
#                     [--list] [--keep] [--probe] [--timeout SEC]
#
# Unlike bench/run.sh (scripted mock, deterministic, zero cost) this tier drives
# a REAL model through a real agent harness and scores the result on disk.  It
# therefore talks to a live inference endpoint, named only by the environment:
#
#   BENCH_LIVE_BASE_URL   base URL, default the loopback forwarder
#                         http://127.0.0.1:18080.  A trailing /v1 is accepted
#                         and stripped: both clients append the version segment
#                         themselves.
#   BENCH_LIVE_MODEL      model id to request (required, no default)
#
# No hostname or IP of the inference server is committed anywhere in this tree.
#
# The model is shared, so the runner sends exactly ONE request at a time: tasks
# run strictly sequentially and there is deliberately no --jobs flag.
#
# Portability: POSIX-ish bash (works on bash 3.2, the macOS system bash).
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
  echo "bench/live: no python3 on PATH (set BENCH_PYTHON to one)" >&2
  exit 2
fi

# -I isolates the interpreter from the environment and the cwd, so a stray
# json.py in a task fixture can never be imported instead of the stdlib.
exec "$py" -I "$here/runner.py" "$@"
