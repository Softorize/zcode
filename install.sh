#!/bin/sh
# POSIX sh only. The documented install path is
# `curl -fsSL .../install.sh | sh` (docs/RELEASES.md), and /bin/sh is dash on
# Debian/Ubuntu, so bash arrays, `[[ ]]`, `set -o pipefail` and friends are all
# off limits here -- they are either a parse error or an "Illegal option" abort
# under dash. `bash -n install.sh` cannot see any of that; the POSIX gate is
# scripts/ci/check_install_sh.sh, which parses and runs this script under a
# real POSIX shell.
#
# Pin a version with `curl -fsSL .../install.sh | ZCODE_VERSION=X.Y.Z sh`:
# the variable has to be set for `sh`, not for `curl`.
set -eu

repo="${ZCODE_REPO:-Softorize/zcode}"
version="${ZCODE_VERSION:-}"
install_dir="${ZCODE_INSTALL_DIR:-$HOME/.local/bin}"
# Signature verification is required by default. The SHA256SUMS this script
# enforces is published from the same GitHub release as the binary, so it
# proves the download is intact but says nothing about where it came from;
# only the Sigstore bundles bind the artifacts to zcode's release workflow.
# ZCODE_ALLOW_UNSIGNED_INSTALL=1 is the documented escape hatch
# (ZCODE_INSTALL_REQUIRE_SIGNATURE=0 keeps working for existing automation).
require_signature="${ZCODE_INSTALL_REQUIRE_SIGNATURE:-1}"
if [ "${ZCODE_ALLOW_UNSIGNED_INSTALL:-0}" = "1" ]; then
  require_signature=0
fi
cosign_oidc_issuer="${ZCODE_INSTALL_COSIGN_OIDC_ISSUER:-https://token.actions.githubusercontent.com}"

detect_os() {
  case "$(uname -s)" in
    Darwin) echo "macos" ;;
    Linux) echo "linux" ;;
    *)
      echo "unsupported operating system: $(uname -s)" >&2
      exit 1
      ;;
  esac
}

detect_arch() {
  case "$(uname -m)" in
    arm64|aarch64) echo "aarch64" ;;
    x86_64|amd64) echo "x86_64" ;;
    *)
      echo "unsupported architecture: $(uname -m)" >&2
      exit 1
      ;;
  esac
}

# --proto/--proto-redir pin every hop to https, so a redirect cannot
# downgrade the download (or the checksum manifest) to cleartext. A function
# rather than an argument array: arrays are a bashism.
curl_https() {
  curl -fsSL --proto '=https' --proto-redir '=https' "$@"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "sha256sum or shasum is required" >&2
    exit 1
  fi
}

is_release_version() {
  printf '%s\n' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'
}

# cosign 2.4 is the first that reads the standard Sigstore bundle the release
# ships (`--new-bundle-format`); 3.x reads it by default. Sets cosign_problem
# when cosign is unusable, and cosign_bundle_flag for 2.x.
cosign_problem=""
cosign_bundle_flag=""
cosign_usable() {
  if ! command -v cosign >/dev/null 2>&1; then
    cosign_problem="cosign is not installed"
    return 1
  fi
  # `cosign version --json`: cosign has no `--version` flag.
  cv="$(cosign version --json 2>/dev/null | sed -n 's/.*"gitVersion"[^"]*"v\{0,1\}\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p' | sed -n '1p')"
  if [ -z "$cv" ]; then
    cosign_problem="the installed cosign did not report its version"
    return 1
  fi
  cv_major="${cv% *}"
  cv_minor="${cv#* }"
  if [ "$cv_major" -lt 2 ] || { [ "$cv_major" -eq 2 ] && [ "$cv_minor" -lt 4 ]; }; then
    cosign_problem="the installed cosign ($cv_major.$cv_minor) is older than 2.4 and cannot read the release's Sigstore bundles"
    return 1
  fi
  if [ "$cv_major" -eq 2 ]; then
    cosign_bundle_flag="--new-bundle-format"
  fi
  return 0
}

# Verify <blob> against <bundle> as the release workflow at tag v$version,
# exactly. An identity *pattern* (`refs/tags/v.*`) would accept any release
# ever signed, so an old signed binary could be served as a new one.
# ZCODE_INSTALL_COSIGN_IDENTITY (exact) and ZCODE_INSTALL_COSIGN_IDENTITY_RE
# (a pattern, an explicit choice to accept more) override it.
cosign_verify() {
  if [ -n "${ZCODE_INSTALL_COSIGN_IDENTITY_RE:-}" ]; then
    # shellcheck disable=SC2086 # cosign_bundle_flag is empty or one word
    cosign verify-blob $cosign_bundle_flag \
      --bundle "$2" \
      --certificate-identity-regexp "$ZCODE_INSTALL_COSIGN_IDENTITY_RE" \
      --certificate-oidc-issuer "$cosign_oidc_issuer" \
      "$1"
  else
    # shellcheck disable=SC2086
    cosign verify-blob $cosign_bundle_flag \
      --bundle "$2" \
      --certificate-identity "$cosign_identity" \
      --certificate-oidc-issuer "$cosign_oidc_issuer" \
      "$1"
  fi
}

refuse_unverified() {
  echo "$1, so this download cannot be verified; refusing to install" >&2
  echo "  install cosign 2.4 or newer (https://github.com/sigstore/cosign) and re-run this script," >&2
  echo "  or install unverified anyway with: ZCODE_ALLOW_UNSIGNED_INSTALL=1" >&2
  exit 1
}

os="$(detect_os)"
arch="$(detect_arch)"
asset="zcode-${os}-${arch}"

# Resolve the version BEFORE downloading anything, so every signature below
# can be checked against that exact tag. "latest" is resolved from GitHub's
# own /releases/latest redirect, not from a file inside the release.
if [ -n "$version" ]; then
  version="${version#v}"
else
  latest_url="$(curl_https -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest" 2>/dev/null)" || latest_url=""
  version="${latest_url##*/}"
  version="${version#v}"
  if [ -z "$latest_url" ] || [ "$version" = "latest" ]; then
    echo "could not resolve the latest zcode release of ${repo} (none published yet, or no network)" >&2
    echo "  pin a version instead: ... install.sh | ZCODE_VERSION=X.Y.Z sh" >&2
    exit 1
  fi
fi
if ! is_release_version "$version"; then
  echo "refusing to install: '$version' is not an X.Y.Z release version" >&2
  exit 1
fi
cosign_identity="${ZCODE_INSTALL_COSIGN_IDENTITY:-https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v${version}}"
base_url="https://github.com/${repo}/releases/download/v${version}"

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

asset_path="$tmpdir/$asset"
bundle_path="$tmpdir/$asset.sigstore.json"
checksums_path="$tmpdir/SHA256SUMS"
checksums_bundle_path="$tmpdir/SHA256SUMS.sigstore.json"

echo "Installing zcode v${version} ($asset) from ${repo}"
curl_https -o "$asset_path" "$base_url/$asset"
curl_https -o "$checksums_path" "$base_url/SHA256SUMS"
# An absent bundle must reach the policy checks below as a missing file, not
# as a `set -e` abort on curl's exit 22: the refusal text (and the
# ZCODE_ALLOW_UNSIGNED_INSTALL hint) lives there.
if ! curl_https -o "$bundle_path" "$base_url/$asset.sigstore.json" 2>/dev/null; then
  rm -f "$bundle_path"
fi
if ! curl_https -o "$checksums_bundle_path" "$base_url/SHA256SUMS.sigstore.json" 2>/dev/null; then
  rm -f "$checksums_bundle_path"
fi

# What was and was not established, printed at the end in plain words.
binary_signature="not verified"
sums_signature="not verified"

have_cosign=0
if cosign_usable; then
  have_cosign=1
fi
if [ "$require_signature" = "1" ]; then
  if [ ! -s "$bundle_path" ]; then
    echo "no Sigstore bundle published for $asset, so this download cannot be verified; refusing to install" >&2
    echo "  to install unverified anyway: ZCODE_ALLOW_UNSIGNED_INSTALL=1" >&2
    exit 1
  fi
  if [ "$have_cosign" = "0" ]; then
    refuse_unverified "$cosign_problem"
  fi
fi

# 1. SHA256SUMS: authenticate it before trusting any line in it.
if [ "$have_cosign" = "1" ] && [ -s "$checksums_bundle_path" ]; then
  echo "Verifying SHA256SUMS signature..."
  if ! cosign_verify "$checksums_path" "$checksums_bundle_path"; then
    echo "SHA256SUMS signature does not verify as ${cosign_identity}; refusing to install" >&2
    exit 1
  fi
  sums_signature="verified"
elif [ "$have_cosign" = "1" ]; then
  echo "Warning: this release publishes no SHA256SUMS.sigstore.json; SHA256SUMS is unauthenticated, so only files with their own signature are installed." >&2
fi

# 2. The binary: checksum, then its own signature.
expected_sha="$(awk -v asset="$asset" '
  $2 == asset { print $1; exit }
  $2 == "*" asset { print $1; exit }
' "$checksums_path")"

if [ -z "$expected_sha" ]; then
  echo "checksum entry for $asset not found in SHA256SUMS" >&2
  exit 1
fi

actual_sha="$(sha256_file "$asset_path")"
if [ "$actual_sha" != "$expected_sha" ]; then
  echo "checksum mismatch for $asset" >&2
  echo "expected: $expected_sha" >&2
  echo "actual:   $actual_sha" >&2
  exit 1
fi

if [ ! -s "$bundle_path" ]; then
  echo "Warning: signature bundle for $asset not found; installing on the checksum alone, which carries no authenticity." >&2
elif [ "$have_cosign" = "1" ]; then
  echo "Verifying Sigstore bundle for $asset..."
  if ! cosign_verify "$asset_path" "$bundle_path"; then
    echo "$asset signature does not verify as ${cosign_identity}; refusing to install" >&2
    exit 1
  fi
  binary_signature="verified"
else
  echo "Warning: ${cosign_problem}; installing on the checksum alone, which carries no authenticity." >&2
fi

mkdir -p "$install_dir"
install -m 0755 "$asset_path" "$install_dir/zcode"

echo "Installed zcode to $install_dir/zcode"

# Man page. The release ships zcode.1 as a release asset; place it next to the
# binary's prefix so `man zcode` works for an installed user.
#
# man(1)/groff input is not inert (`.so` includes, preprocessor escapes) and it
# lands in a shared man directory, so it goes through the same gates as the
# binary. It has no signature of its own; its authenticity comes from a
# SHA256SUMS whose signature verified. So, fail closed:
#
#   - hash mismatch against SHA256SUMS  -> abort the install
#   - no zcode.1 entry in SHA256SUMS    -> skip the page, warn, keep going
#   - SHA256SUMS not authenticated      -> skip the page, warn, keep going
#     (unless the operator chose ZCODE_ALLOW_UNSIGNED_INSTALL=1, in which case
#     the page installs on the checksum alone, exactly like the binary did)
#   - unwritable man directory          -> skip the page, warn, keep going
man_prefix="${ZCODE_MAN_DIR:-${install_dir%/bin}/share/man/man1}"
man_tmp="$tmpdir/zcode.1"
man_page="not installed"
if curl_https -o "$man_tmp" "$base_url/zcode.1" 2>/dev/null; then
  expected_man_sha="$(awk '
    $2 == "zcode.1" { print $1; exit }
    $2 == "*zcode.1" { print $1; exit }
  ' "$checksums_path")"
  actual_man_sha="$(sha256_file "$man_tmp")"
  if [ -z "$expected_man_sha" ]; then
    echo "Warning: SHA256SUMS has no entry for zcode.1; skipping man page." >&2
  elif [ "$actual_man_sha" != "$expected_man_sha" ]; then
    echo "checksum mismatch for zcode.1" >&2
    echo "expected: $expected_man_sha" >&2
    echo "actual:   $actual_man_sha" >&2
    exit 1
  elif [ "$sums_signature" != "verified" ] && [ "$require_signature" = "1" ]; then
    echo "Warning: SHA256SUMS is not authenticated, so zcode.1 cannot be; skipping man page." >&2
  elif mkdir -p "$man_prefix" 2>/dev/null && install -m 0644 "$man_tmp" "$man_prefix/zcode.1" 2>/dev/null; then
    echo "Installed man page to $man_prefix/zcode.1"
    if [ "$sums_signature" = "verified" ]; then
      man_page="installed, checksum from signed SHA256SUMS"
    else
      man_page="installed on an unsigned checksum"
    fi
  else
    echo "Warning: could not write $man_prefix/zcode.1; skipping man page." >&2
  fi
fi

echo "Verification summary for zcode v${version}:"
echo "  SHA-256 checksum of $asset: verified (against SHA256SUMS)"
echo "  Sigstore signature of $asset: ${binary_signature}"
echo "  Sigstore signature of SHA256SUMS: ${sums_signature}"
echo "  man page: ${man_page}"
if [ "$binary_signature" != "verified" ]; then
  echo "  WARNING: the binary's origin was NOT verified. A checksum from the same release proves integrity, not who built it." >&2
fi

"$install_dir/zcode" version || true
