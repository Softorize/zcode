#!/usr/bin/env bash
# check_airgap_bundle.sh - run an air-gap tarball's installer the way an
# operator would, with no network and controlled verifier tools, and check
# that it fails closed.
#
# Usage: check_airgap_bundle.sh <zcode-X.Y.Z-<os>-<arch>-airgap.tar.gz>
#
# Asserts:
#   1. the bundle-local SHA256SUMS covers install.sh and VERIFY.md;
#   2. with neither cosign nor gh on PATH, install.sh refuses and installs
#      nothing;
#   3. with ZCODE_AIRGAP_ALLOW_UNVERIFIED=1 it installs, and says nothing was
#      verified;
#   4. with a cosign on PATH whose verification fails, it refuses even with
#      ZCODE_AIRGAP_ALLOW_UNVERIFIED=1 -- break-glass covers a missing tool,
#      never a failed check;
#   5. a binary swapped inside the bundle fails the SHA256SUMS step, even with
#      ZCODE_AIRGAP_ALLOW_UNVERIFIED=1.
# Real offline cryptographic verification (cosign --trusted-root, gh
# attestation verify --custom-trusted-root) needs real signatures, which only
# a tag build has; this exercises everything around it. Runs in the release
# dry run against the assembled bundle, and in cli_smoke.sh against a fixture.
set -euo pipefail

tarball="${1:?usage: check_airgap_bundle.sh <airgap tarball>}"
[ -f "$tarball" ] || { echo "FAIL: not found: $tarball" >&2; exit 1; }
case "$tarball" in /*) ;; *) tarball="$PWD/$tarball" ;; esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "check_airgap_bundle: FAIL: $*" >&2; exit 1; }

tar -xzf "$tarball" -C "$work"
dir="$(find "$work" -mindepth 1 -maxdepth 1 -type d | sed -n '1p')"
[ -x "$dir/install.sh" ] || fail "no executable install.sh in the bundle"

for f in install.sh VERIFY.md; do
  grep -E "[[:space:]]\*?(\./)?$f\$" "$dir/SHA256SUMS" >/dev/null || fail "bundle SHA256SUMS does not cover $f"
done
echo "ok: bundle SHA256SUMS covers install.sh and VERIFY.md"

# A PATH with the tools install.sh needs and no cosign, gh or network client.
tools="$work/tools"
mkdir -p "$tools"
for t in bash sh env dirname sha256sum shasum sed grep mkdir install cat head; do
  p="$(command -v "$t" 2>/dev/null)" || continue
  ln -s "$p" "$tools/$t"
done
cosign_fail="$work/cosign-fail"
mkdir -p "$cosign_fail"
cat >"$cosign_fail/cosign" <<'STUB'
#!/bin/sh
if [ "$1" = version ]; then printf '{"gitVersion": "v3.1.7"}\n'; exit 0; fi
echo "Error: none of the expected identities matched what was in the certificate" >&2
exit 1
STUB
chmod +x "$cosign_fail/cosign"

run() { # run <name> <PATH> [VAR=value ...] -> rc in $work/<name>.rc
  local name="$1" path="$2" rc=0
  shift 2
  rm -rf "$work/dest"
  env -i PATH="$path" HOME="$work/home" ZCODE_INSTALL_DIR="$work/dest" \
    HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 "$@" \
    "$dir/install.sh" >"$work/$name.out" 2>&1 || rc=$?
  echo "$rc" >"$work/$name.rc"
}

run none "$tools"
[ "$(cat "$work/none.rc")" != 0 ] || fail "installed with no verifier on PATH: $(cat "$work/none.out")"
grep -q "refusing air-gap install" "$work/none.out" || fail "no-verifier refusal message missing: $(cat "$work/none.out")"
[ ! -e "$work/dest/zcode" ] || fail "refused install still wrote the binary"
echo "ok: no verifier on PATH refuses"

run breakglass "$tools" ZCODE_AIRGAP_ALLOW_UNVERIFIED=1
[ "$(cat "$work/breakglass.rc")" = 0 ] || fail "break-glass install failed: $(cat "$work/breakglass.out")"
grep -q "no signature or provenance was verified" "$work/breakglass.out" || fail "break-glass did not say nothing was verified"
[ -x "$work/dest/zcode" ] || fail "break-glass did not install the binary"
echo "ok: ZCODE_AIRGAP_ALLOW_UNVERIFIED=1 installs and says nothing was verified"

run badsig "$cosign_fail:$tools" ZCODE_AIRGAP_ALLOW_UNVERIFIED=1
[ "$(cat "$work/badsig.rc")" != 0 ] || fail "a failed cosign verification still installed: $(cat "$work/badsig.out")"
grep -q "does not verify as the v" "$work/badsig.out" || fail "failed-verification message missing: $(cat "$work/badsig.out")"
[ ! -e "$work/dest/zcode" ] || fail "a failed verification still wrote the binary"
echo "ok: a failed signature check refuses, break-glass or not"

binary="$(sed -n 's/^[0-9a-f]\{64\}[[:space:]]\{1,2\}\*\{0,1\}\(\.\/\)\{0,1\}\(zcode-[a-z]*-[a-z0-9_]*\)$/\2/p' "$dir/SHA256SUMS" | sed -n '1p')"
[ -n "$binary" ] || fail "could not find the binary in the bundle SHA256SUMS"
printf 'tampered\n' >>"$dir/$binary"
run tampered "$tools" ZCODE_AIRGAP_ALLOW_UNVERIFIED=1
[ "$(cat "$work/tampered.rc")" != 0 ] || fail "a swapped binary was installed"
[ ! -e "$work/dest/zcode" ] || fail "a swapped binary was written"
echo "ok: a swapped binary fails the bundle checksum, break-glass or not"

echo "check_airgap_bundle: $(basename "$tarball") passed"
