#!/usr/bin/env bash
# generate_sbom.sh - CycloneDX SBOM for one zcode release binary.
#
# Usage: generate_sbom.sh <version> <target> <binary> <output>
#   target: x86_64-linux | aarch64-linux | x86_64-macos | aarch64-macos
#
# Runs where the binary was built, so `zig` is the toolchain that built it.
# It fails rather than write "unknown": the previous SBOM was generated in a
# job with no Zig and recorded the toolchain as "unknown", listed no musl for
# the statically linked Linux binaries, and carried no hash, so nothing tied it
# to any shipped file. The musl version is read from the copy Zig bundles
# (lib/libc/musl/src/internal/version.h), which is the copy that is linked.
# scripts/release/sbom.py does the writing and `sbom.py check` the checking.
set -euo pipefail

VERSION="${1:?usage: generate_sbom.sh <version> <target> <binary> <output>}"
TARGET="${2:?usage: generate_sbom.sh <version> <target> <binary> <output>}"
BINARY="${3:?usage: generate_sbom.sh <version> <target> <binary> <output>}"
OUTPUT="${4:?usage: generate_sbom.sh <version> <target> <binary> <output>}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ -f "$BINARY" ] || { echo "FAIL: binary not found: $BINARY" >&2; exit 1; }
command -v zig >/dev/null 2>&1 || { echo "FAIL: zig is not on PATH; the SBOM must name the toolchain that built $BINARY" >&2; exit 1; }
zig_version="$(zig version)"
[ -n "$zig_version" ] || { echo "FAIL: zig version printed nothing" >&2; exit 1; }

musl_version="-"
case "$TARGET" in
  *-linux)
    lib_dir="$(zig env | sed -n 's/^[[:space:]]*\.lib_dir = "\(.*\)",$/\1/p' | sed -n '1p')"
    version_h="$lib_dir/libc/musl/src/internal/version.h"
    musl_version="$(sed -n 's/^#define VERSION "\([^"]*\)"/\1/p' "$version_h" 2>/dev/null | sed -n '1p')"
    [ -n "$musl_version" ] || { echo "FAIL: could not read the musl version from $version_h" >&2; exit 1; }
    ;;
esac

mkdir -p "$(dirname "$OUTPUT")"
python3 -I "$script_dir/sbom.py" generate "$VERSION" "$TARGET" "$BINARY" "$zig_version" "$musl_version" "$OUTPUT"
python3 -I "$script_dir/sbom.py" check "$OUTPUT" "$BINARY"
echo "SBOM written to $OUTPUT"
