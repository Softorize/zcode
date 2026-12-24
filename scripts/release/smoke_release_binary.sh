#!/usr/bin/env bash
# smoke_release_binary.sh - run the exact bytes that will be published.
#
# Usage: smoke_release_binary.sh <binary> <version>
#
# CI only ever tested a native, glibc, Debug or ReleaseSafe build of the host;
# three of the four published binaries (static musl aarch64 Linux, Intel
# macOS, and the explicit-target x86_64 Linux build) were executed nowhere
# before publishing. The release build runs each target on a matching hosted
# runner and calls this on the finished artifact -- after macOS codesigning,
# so the signed bytes are the ones tested -- before anything is
# Sigstore-signed or published.
#
# Checks: it executes, reports exactly <version>, and passes the CLI smoke
# suite (scripts/ci/cli_smoke.sh) with ZCODE_BIN pointing at it.
set -euo pipefail

bin="${1:?usage: smoke_release_binary.sh <binary> <version>}"
version="${2:?usage: smoke_release_binary.sh <binary> <version>}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

case "$bin" in /*) ;; *) bin="$PWD/$bin" ;; esac
[ -x "$bin" ] || { echo "FAIL: $bin is not an executable file" >&2; exit 1; }

reported="$(HOME="$(mktemp -d)" ZCODE_KEYCHAIN_BACKEND=file "$bin" --version 2>&1)" || {
  echo "FAIL: $bin --version exited non-zero: $reported" >&2
  exit 1
}
case "$reported" in
  "zcode $version") echo "ok: $(basename "$bin") reports $reported" ;;
  *)
    echo "FAIL: $(basename "$bin") reports '$reported', expected version $version" >&2
    exit 1
    ;;
esac

cd "$repo_root"
# stdin from /dev/null: `--print` reads piped stdin, so an inherited pipe that
# never closes would make the headless cases wait for it.
ZCODE_BIN="$bin" bash scripts/ci/cli_smoke.sh </dev/null
