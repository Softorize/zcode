#!/usr/bin/env bash
# assemble_release.sh - the publish half of a release, one phase at a time.
#
# The release workflow (publish job) and the release dry run run the SAME
# phases in the same order, so a broken release is found on the pull request
# that breaks it rather than on the tag. The only differences are the signer
# (ZCODE_RELEASE_SIGNER=cosign vs dummy) and where the attestation bundles come
# from (actions/attest vs `dummy-attest`).
#
# Usage: assemble_release.sh <phase> <version> <dist_dir> [arg]
#
#   sign                 stage install.sh and zcode.1; sign every binary, SBOM
#                        and the VSIX (<file>.sigstore.json)
#   collect-attestation <bundle.json>
#                        append one attestation bundle (the actions/attest
#                        `bundle-path` output) to zcode-attestations.jsonl
#   dummy-attest <label> dry run only: append a placeholder attestation
#   trusted-root         dry run only: write a placeholder trusted_root.jsonl
#                        (the real one comes from `gh attestation trusted-root`)
#   airgap               build and sign the four air-gap tarballs
#   finalize             move build-only files out of <dist_dir>, write the
#                        manifest, formula and SHA256SUMS, sign SHA256SUMS,
#                        audit the whole set, and write the release notes
#
# Env: ZCODE_RELEASE_SIGNER (see sign_artifact.sh), ZCODE_RELEASE_PRERELEASE,
#      ZCODE_RELEASE_DRY_RUN=1 for the dry run, GITHUB_REPOSITORY.
set -euo pipefail

phase="${1:?usage: assemble_release.sh <phase> <version> <dist_dir> [arg]}"
version="${2:?usage: assemble_release.sh <phase> <version> <dist_dir> [arg]}"
dist="${3:?usage: assemble_release.sh <phase> <version> <dist_dir> [arg]}"
arg="${4:-}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$here/../.." && pwd)"
repo="${GITHUB_REPOSITORY:-Softorize/zcode}"
targets="linux-x86_64 linux-aarch64 macos-x86_64 macos-aarch64"
dry_run="${ZCODE_RELEASE_DRY_RUN:-0}"

[ -d "$dist" ] || { echo "dist directory not found: $dist" >&2; exit 1; }
# Build-only files (trust roots for the air-gap bundles, unsigned-macOS
# markers) are parked here, outside the published set.
meta="$(cd "$dist/.." && pwd)/release-meta"
mkdir -p "$meta"

compact_json_line() { # one JSON document -> one line, for JSON-lines files
  python3 -I -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), separators=(",", ":")))' "$1"
}

case "$phase" in
  sign)
    cp "$repo_root/install.sh" "$dist/install.sh"
    # The committed page's header carries whatever version it was generated
    # at; the released one names this release.
    sed -E "1s/^(\.TH ZCODE 1 \"[^\"]*\") \"[^\"]*\"/\1 \"zcode $version\"/" "$repo_root/docs/man/zcode.1" >"$dist/zcode.1"
    head -n 1 "$dist/zcode.1" | grep -qF "\"zcode $version\"" || { echo "FAIL: could not stamp the man page with $version" >&2; exit 1; }
    files=()
    for t in $targets; do
      files+=("$dist/zcode-$t" "$dist/zcode-$t.cdx.json")
    done
    shopt -s nullglob
    vsix=("$dist"/zcode-vscode-*.vsix)
    shopt -u nullglob
    [ "${#vsix[@]}" -eq 1 ] || { echo "FAIL: expected exactly one VSIX in $dist, found ${#vsix[@]}" >&2; exit 1; }
    files+=("${vsix[0]}")
    bash "$here/sign_artifact.sh" "${files[@]}"
    ;;

  collect-attestation)
    [ -f "$arg" ] || { echo "FAIL: attestation bundle not found: '$arg'" >&2; exit 1; }
    compact_json_line "$arg" >>"$dist/zcode-attestations.jsonl"
    echo "collected $(basename "$arg") into zcode-attestations.jsonl"
    ;;

  dummy-attest)
    [ "$dry_run" = "1" ] || { echo "FAIL: dummy-attest is for the dry run only" >&2; exit 1; }
    printf '{"zcode-dry-run-dummy-attestation":"%s"}\n' "${arg:-unnamed}" >>"$dist/zcode-attestations.jsonl"
    ;;

  trusted-root)
    [ "$dry_run" = "1" ] || { echo "FAIL: placeholder trusted roots are for the dry run only" >&2; exit 1; }
    printf '{"zcode-dry-run-dummy-trusted-root":"sigstore-public-good"}\n{"zcode-dry-run-dummy-trusted-root":"github"}\n' >"$dist/trusted_root.jsonl"
    ;;

  airgap)
    [ -s "$dist/zcode-attestations.jsonl" ] || { echo "FAIL: collect the build attestation before building air-gap bundles" >&2; exit 1; }
    [ -s "$dist/trusted_root.jsonl" ] || { echo "FAIL: trusted_root.jsonl is missing (gh attestation trusted-root)" >&2; exit 1; }
    for t in $targets; do
      bash "$here/airgap_bundle.sh" "$version" "$t" "$dist" "$dist"
    done
    shopt -s nullglob
    tarballs=("$dist"/zcode-"$version"-*-airgap.tar.gz)
    shopt -u nullglob
    bash "$here/sign_artifact.sh" "${tarballs[@]}"
    ;;

  finalize)
    mv "$dist/trusted_root.jsonl" "$meta/trusted_root.jsonl"
    shopt -s nullglob
    for marker in "$dist"/*.unsigned-macos; do
      mv "$marker" "$meta/"
    done
    shopt -u nullglob
    bash "$here/generate_release_metadata.sh" "$version" "$repo" "$dist"
    bash "$here/sign_artifact.sh" "$dist/SHA256SUMS"
    if [ "$dry_run" = "1" ]; then
      ZCODE_AUDIT_ALLOW_DUMMY_SIGNATURES=1 bash "$here/audit_release_artifacts.sh" "$dist"
    else
      bash "$here/audit_release_artifacts.sh" "$dist"
    fi
    bash "$here/release_notes.sh" "$version" "${ZCODE_RELEASE_PRERELEASE:-false}" "$meta" "$meta/RELEASE_NOTES.md"
    ;;

  *)
    echo "unknown phase: $phase" >&2
    exit 2
    ;;
esac
