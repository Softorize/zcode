#!/usr/bin/env bash
# release_notes.sh - the body of the GitHub release.
#
# Usage: release_notes.sh <version> <prerelease true|false> <meta_dir> <output>
#
# Says, in plain words, what kind of release this is and what it does NOT
# have. A pre-release built without the Apple secrets leaves
# <asset>.unsigned-macos markers in <meta_dir>; they become a notice at the
# top of the notes. On a release (not a pre-release) a marker is an error:
# macos_sign_and_notarize.sh refuses to produce one, so finding one means the
# pipeline was bypassed. ZCODE_RELEASE_DRY_RUN=1 allows it, because the dry run
# never has the secrets.
set -euo pipefail

version="${1:?usage}"
prerelease="${2:?usage}"
meta="${3:?usage}"
out="${4:?usage}"

shopt -s nullglob
markers=("$meta"/*.unsigned-macos)
shopt -u nullglob

if [ "${#markers[@]}" -gt 0 ] && [ "$prerelease" != "true" ] && [ "${ZCODE_RELEASE_DRY_RUN:-0}" != "1" ]; then
  echo "FAIL: v$version is a release, but these macOS binaries are unsigned:" >&2
  for m in "${markers[@]}"; do echo "  $(basename "${m%.unsigned-macos}")" >&2; done
  exit 1
fi

{
  echo "zcode v$version"
  echo
  if [ "$prerelease" = "true" ]; then
    echo "**This is a pre-release.** It is not marked as the latest release, so \`zcode update\` and \`install.sh\` do not install it unless asked to."
    echo
  fi
  if [ "${#markers[@]}" -gt 0 ]; then
    echo "**The macOS binaries in this release are NOT Developer ID signed and NOT notarized.** Gatekeeper blocks them when they are downloaded with a quarantine attribute, and they cannot be allowlisted by Team ID. Their Sigstore signatures and provenance attestations are present as for every other asset:"
    echo
    for m in "${markers[@]}"; do
      echo "- \`$(basename "${m%.unsigned-macos}")\`"
    done
    echo
  fi
  echo "Verify before installing: see [docs/security/VERIFY_RELEASE.md](https://github.com/Softorize/zcode/blob/v$version/docs/security/VERIFY_RELEASE.md)."
  echo "Every file is listed in \`SHA256SUMS\`, which is signed (\`SHA256SUMS.sigstore.json\`) as"
  echo "\`https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v$version\`."
} >"$out"
echo "wrote $out"
