#!/usr/bin/env bash
# sign_sbom.sh - Keyless-sign a CycloneDX SBOM with cosign + Sigstore.
# Thin wrapper over sign_artifact.sh so SBOM and binary signing share
# one code path and one audit trail.
#
# Usage: sign_sbom.sh <sbom_path> [<sbom_path> ...]
set -euo pipefail

[ "$#" -ge 1 ] || { echo "Usage: sign_sbom.sh <sbom_path> [<sbom_path> ...]" >&2; exit 2; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
exec bash "$SCRIPT_DIR/sign_artifact.sh" "$@"
