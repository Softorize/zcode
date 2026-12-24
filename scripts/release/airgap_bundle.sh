#!/usr/bin/env bash
# airgap_bundle.sh - Produce a self-contained installation bundle for
# air-gapped environments.
#
# A bundle contains:
#   - the release binary and its Sigstore bundle (<binary>.sigstore.json)
#   - the binary's CycloneDX SBOM and its Sigstore bundle
#   - zcode-attestations.jsonl: the GitHub build-provenance attestations
#   - trusted_root.json / trusted_root.jsonl: the Sigstore and GitHub trust
#     roots the offline verifiers need, captured at release time
#   - install.sh, which verifies before copying, and VERIFY.md
#   - SHA256SUMS over every other file in the bundle, written LAST so it
#     covers install.sh and VERIFY.md too
#
# What it does and does not protect against: the bundled install.sh
# re-verifies the binary offline (cosign with --trusted-root, and/or
# `gh attestation verify --bundle --custom-trusted-root`), so a binary that was
# corrupted or swapped inside an otherwise intact bundle is refused. It cannot
# vouch for itself: whoever can replace the whole tarball can replace
# install.sh. The tarball is therefore signed and attested as a release asset
# and listed in the signed SHA256SUMS, and docs/security/VERIFY_RELEASE.md
# says to verify the TARBALL on the connected side before transfer.
#
# Usage: airgap_bundle.sh <version> <os_arch> <source_dir> <output_dir>
#   version:    e.g. 0.10.334 (no v-prefix)
#   os_arch:    e.g. linux-x86_64, macos-aarch64
#   source_dir: directory holding the signed release files (dist/)
#   output_dir: where to write the bundle tarball
set -euo pipefail

VERSION="${1:?Usage: airgap_bundle.sh <version> <os_arch> <source_dir> <output_dir>}"
OS_ARCH="${2:?Usage: airgap_bundle.sh <version> <os_arch> <source_dir> <output_dir>}"
SOURCE_DIR="${3:?Usage: airgap_bundle.sh <version> <os_arch> <source_dir> <output_dir>}"
OUTPUT_DIR="${4:?Usage: airgap_bundle.sh <version> <os_arch> <source_dir> <output_dir>}"

BINARY="zcode-${OS_ARCH}"
BUNDLE_NAME="zcode-${VERSION}-${OS_ARCH}-airgap"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

if [ ! -d "$SOURCE_DIR" ]; then
  echo "FAIL: source directory not found: $SOURCE_DIR" >&2
  exit 1
fi
SOURCE_DIR="$(cd "$SOURCE_DIR" && pwd)"
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

sha256_line() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1"
  else
    echo "FAIL: sha256sum or shasum required." >&2
    exit 1
  fi
}

mkdir -p "$STAGE/$BUNDLE_NAME"
cd "$STAGE/$BUNDLE_NAME"

# --- Required files -----------------------------------------------------
for f in "$BINARY" "$BINARY.sigstore.json" \
  "$BINARY.cdx.json" "$BINARY.cdx.json.sigstore.json"; do
  [ -f "$SOURCE_DIR/$f" ] || { echo "FAIL: missing required artifact: $SOURCE_DIR/$f" >&2; exit 1; }
  cp "$SOURCE_DIR/$f" "./$f"
done
for f in zcode-attestations.jsonl trusted_root.jsonl; do
  [ -f "$SOURCE_DIR/$f" ] || { echo "FAIL: missing required supply-chain artifact: $f" >&2; exit 1; }
  cp "$SOURCE_DIR/$f" "./$f"
done
# cosign takes ONE trusted root; the first line of `gh attestation
# trusted-root` is the Sigstore public-good instance, which signs both the
# cosign bundles and this public repository's attestations.
sed -n '1p' trusted_root.jsonl >trusted_root.json
[ -s trusted_root.json ] || { echo "FAIL: trusted_root.jsonl is empty" >&2; exit 1; }

# --- Install script (verifies before copying) --------------------------
# The version is baked in, so the signature is checked against exactly the
# release this bundle claims to be.
cat >install.sh <<INSTALL_EOF
#!/usr/bin/env bash
# Offline, verifying installer for zcode ${VERSION} (${OS_ARCH}).
# Verify the tarball this came from BEFORE running it: see VERIFY.md.
set -euo pipefail

VERSION="${VERSION}"
BINARY="${BINARY}"
INSTALL_EOF
cat >>install.sh <<'INSTALL_EOF'
IDENTITY="https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v${VERSION}"
ISSUER="https://token.actions.githubusercontent.com"

HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"
allow_unverified="${ZCODE_AIRGAP_ALLOW_UNVERIFIED:-0}"

echo "Step 1/3: SHA256SUMS (bundle intact as transferred)"
if command -v sha256sum >/dev/null 2>&1; then
  sha256sum -c SHA256SUMS
elif command -v shasum >/dev/null 2>&1; then
  shasum -a 256 -c SHA256SUMS
else
  echo "FAIL: sha256sum or shasum required." >&2
  exit 1
fi

verified_by=""

cosign_flag=""
cosign_ok=0
if command -v cosign >/dev/null 2>&1; then
  cv="$(cosign version --json 2>/dev/null | sed -n 's/.*"gitVersion"[^"]*"v\{0,1\}\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p' | sed -n '1p')"
  major="${cv% *}"; minor="${cv#* }"
  if [ -n "$cv" ] && { [ "$major" -gt 2 ] || { [ "$major" -eq 2 ] && [ "$minor" -ge 4 ]; }; }; then
    cosign_ok=1
    [ "$major" -eq 2 ] && cosign_flag="--new-bundle-format"
  else
    echo "Step 2/3: cosign ${cv:-of unknown version} is older than 2.4 and cannot verify offline; skipping it."
  fi
fi
if [ "$cosign_ok" -eq 1 ]; then
  echo "Step 2/3: cosign verify-blob, offline (binary and SBOM as v${VERSION})"
  for f in "$BINARY" "$BINARY.cdx.json"; do
    # shellcheck disable=SC2086
    if ! cosign verify-blob $cosign_flag \
      --trusted-root trusted_root.json \
      --bundle "$f.sigstore.json" \
      --certificate-identity "$IDENTITY" \
      --certificate-oidc-issuer "$ISSUER" \
      "$f"; then
      echo "FAIL: $f does not verify as the v${VERSION} release; refusing air-gap install." >&2
      exit 1
    fi
  done
  verified_by="cosign"
elif ! command -v cosign >/dev/null 2>&1; then
  echo "Step 2/3: cosign not on PATH; skipped."
fi

if command -v gh >/dev/null 2>&1 && gh attestation verify --help 2>/dev/null | grep -q -- '--custom-trusted-root'; then
  echo "Step 3/3: gh attestation verify, offline (build provenance from v${VERSION})"
  if ! gh attestation verify "$BINARY" \
    --repo Softorize/zcode \
    --signer-workflow Softorize/zcode/.github/workflows/release.yml \
    --source-ref "refs/tags/v${VERSION}" \
    --deny-self-hosted-runners \
    --bundle zcode-attestations.jsonl \
    --custom-trusted-root trusted_root.jsonl; then
    echo "FAIL: no build-provenance attestation for $BINARY from the v${VERSION} release workflow verifies; refusing air-gap install." >&2
    exit 1
  fi
  verified_by="${verified_by:+$verified_by and }gh attestation"
else
  echo "Step 3/3: gh with offline attestation support not on PATH; skipped."
fi

if [ -z "$verified_by" ]; then
  if [ "$allow_unverified" = "1" ]; then
    echo "WARNING: no signature or provenance was verified (neither cosign 2.4+ nor gh is on PATH); installing on the bundle checksum alone because ZCODE_AIRGAP_ALLOW_UNVERIFIED=1." >&2
  else
    echo "FAIL: neither cosign 2.4+ nor gh is on PATH, so nothing can verify this binary; refusing air-gap install." >&2
    echo "      Put cosign or gh on the host, or set ZCODE_AIRGAP_ALLOW_UNVERIFIED=1 only for emergency break-glass installs." >&2
    exit 1
  fi
else
  echo "Verified by: $verified_by"
fi

DEST="${ZCODE_INSTALL_DIR:-$HOME/.local/bin}"
mkdir -p "$DEST"
install -m 0755 "$BINARY" "$DEST/zcode"
echo "Installed to $DEST/zcode"
INSTALL_EOF
chmod +x install.sh

# --- Operator-facing verification walkthrough --------------------------
cat >VERIFY.md <<VERIFY_EOF
# zcode ${VERSION} air-gapped bundle (${OS_ARCH})

## Before you transfer or run anything: verify the tarball

\`install.sh\` checks the binary, but it cannot check itself: anyone who can
replace this tarball can replace the installer. On the connected side, verify
the tarball you downloaded, with either tool:

\`\`\`sh
cosign verify-blob \\
  --bundle ${BUNDLE_NAME}.tar.gz.sigstore.json \\
  --certificate-identity 'https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v${VERSION}' \\
  --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' \\
  ${BUNDLE_NAME}.tar.gz

gh attestation verify ${BUNDLE_NAME}.tar.gz --repo Softorize/zcode \\
  --signer-workflow Softorize/zcode/.github/workflows/release.yml \\
  --source-ref refs/tags/v${VERSION}
\`\`\`

or check it against the release \`SHA256SUMS\` after verifying
\`SHA256SUMS.sigstore.json\` the same way. Record that SHA-256 and pin it in
your deployment tooling.

## Install

\`\`\`sh
./install.sh
\`\`\`

\`install.sh\` runs, offline:

1. \`SHA256SUMS\` over every file in the bundle, including itself and this file;
2. \`cosign verify-blob --trusted-root trusted_root.json\` on the binary and
   its SBOM, as exactly the v${VERSION} release (cosign 2.4 or newer);
3. \`gh attestation verify --bundle zcode-attestations.jsonl
   --custom-trusted-root trusted_root.jsonl\` on the binary.

It runs every verifier that is on PATH and refuses to install if any of them
fails, or if neither cosign nor gh is available. \`ZCODE_AIRGAP_ALLOW_UNVERIFIED=1\`
installs on the checksum alone, for emergency break-glass only. Override the
destination with \`ZCODE_INSTALL_DIR=/opt/bin\`.

The trust roots in this bundle were captured when v${VERSION} was released.
Offline verification cannot see a key revocation that happened after that.

See \`docs/security/VERIFY_RELEASE.md\` in the zcode repository for the
verification theory of operation.

Contents:
$(ls -1)
SHA256SUMS
VERIFY_EOF

# --- SHA256SUMS, last, over everything else ----------------------------
for f in ./*; do
  [ -f "$f" ] || continue
  [ "$(basename "$f")" = "SHA256SUMS" ] && continue
  sha256_line "$f"
done >"$STAGE/SHA256SUMS.tmp"
mv "$STAGE/SHA256SUMS.tmp" SHA256SUMS

# --- Package -----------------------------------------------------------
cd "$STAGE"
tar -czf "$OUTPUT_DIR/${BUNDLE_NAME}.tar.gz" "$BUNDLE_NAME"

echo "Air-gap bundle written to $OUTPUT_DIR/${BUNDLE_NAME}.tar.gz"
sha256_line "$OUTPUT_DIR/${BUNDLE_NAME}.tar.gz"
