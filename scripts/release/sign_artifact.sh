#!/usr/bin/env bash
# sign_artifact.sh - keyless-sign release files with cosign.
#
# Usage: sign_artifact.sh <file> [<file> ...]
#
# Writes <file>.sigstore.json: a standard Sigstore bundle (signature, Fulcio
# certificate, transparency-log proof). It is the only signature file a
# release ships; `cosign verify-blob --bundle` (2.4+), `zcode update` and
# install.sh all read it. The signing identity is this workflow's OIDC
# identity, `https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/vX.Y.Z`,
# which is why every verifier can demand the exact tag.
#
# ZCODE_RELEASE_SIGNER selects the signer:
#   cosign (default)  real keyless signing; needs cosign 3.x and an OIDC token
#   dummy             placeholder bundles for the release dry run, which has
#                     no id-token. Refused on a tag ref, so a real release can
#                     never carry them; audit_release_artifacts.sh also
#                     rejects them unless ZCODE_AUDIT_ALLOW_DUMMY_SIGNATURES=1.
set -euo pipefail

[ "$#" -ge 1 ] || { echo "usage: $0 <file> [<file> ...]" >&2; exit 2; }
signer="${ZCODE_RELEASE_SIGNER:-cosign}"

case "$signer" in
  cosign)
    command -v cosign >/dev/null 2>&1 || { echo "FAIL: cosign not on PATH." >&2; exit 1; }
    ;;
  dummy)
    case "${GITHUB_REF:-}" in
      refs/tags/*)
        echo "FAIL: dummy signatures requested on $GITHUB_REF; a tag build must sign for real." >&2
        exit 1
        ;;
    esac
    ;;
  *)
    echo "FAIL: unknown ZCODE_RELEASE_SIGNER '$signer' (cosign or dummy)" >&2
    exit 2
    ;;
esac

for artifact in "$@"; do
  [ -f "$artifact" ] || { echo "FAIL: artifact not found: $artifact" >&2; exit 1; }
  bundle="${artifact}.sigstore.json"
  if [ "$signer" = "dummy" ]; then
    printf '{"zcode-dry-run-dummy-signature":true,"artifact":"%s"}\n' "$(basename "$artifact")" >"$bundle"
  else
    COSIGN_YES=true cosign sign-blob --yes --bundle "$bundle" "$artifact"
  fi
  echo "signed $artifact -> $bundle ($signer)"
done
