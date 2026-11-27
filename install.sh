#!/bin/sh
# POSIX sh only. The documented install path is
# `curl -fsSL .../install.sh | sh` (docs/RELEASES.md), and /bin/sh is dash on
# Debian/Ubuntu, so bash arrays, `[[ ]]`, `set -o pipefail` and friends are all
# off limits here -- they are either a parse error or an "Illegal option" abort
# under dash. `bash -n install.sh` cannot see any of that; the POSIX gate is
# scripts/ci/check_install_sh.sh, which parses and runs this script under a
# real POSIX shell.
set -eu

repo="${ZCODE_REPO:-Softorize/zcode}"
version="${ZCODE_VERSION:-}"
install_dir="${ZCODE_INSTALL_DIR:-$HOME/.local/bin}"
# Signature verification is required by default. The SHA256SUMS this script
# enforces is published from the same GitHub release as the binary, so it
# proves the download is intact but says nothing about where it came from;
# only the cosign/Sigstore bundle binds the artifact to zcode's release
# workflow. ZCODE_ALLOW_UNSIGNED_INSTALL=1 is the documented escape hatch
# (ZCODE_INSTALL_REQUIRE_SIGNATURE=0 keeps working for existing automation).
require_signature="${ZCODE_INSTALL_REQUIRE_SIGNATURE:-1}"
if [ "${ZCODE_ALLOW_UNSIGNED_INSTALL:-0}" = "1" ]; then
  require_signature=0
fi
cosign_identity_re="${ZCODE_INSTALL_COSIGN_IDENTITY_RE:-^https://github.com/Softorize/zcode/\\.github/workflows/release\\.yml@refs/tags/v.*$}"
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
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print $1}'
  else
    echo "sha256sum or shasum is required" >&2
    exit 1
  fi
}

verify_signature_if_available() {
  local asset_path="$1"
  local bundle_path="$2"

  if [ ! -s "$bundle_path" ]; then
    if [ "$require_signature" = "1" ]; then
      echo "no Sigstore bundle published for $asset, so this download cannot be verified; refusing to install" >&2
      echo "  to install unverified anyway: ZCODE_ALLOW_UNSIGNED_INSTALL=1" >&2
      exit 1
    fi
    echo "Warning: signature bundle for $asset not found; installing on the checksum alone, which carries no authenticity." >&2
    return 0
  fi

  if ! command -v cosign >/dev/null 2>&1; then
    if [ "$require_signature" = "1" ]; then
      echo "cosign is not installed, so this download cannot be verified; refusing to install" >&2
      echo "  install cosign (https://github.com/sigstore/cosign) and re-run this script," >&2
      echo "  or install unverified anyway with: ZCODE_ALLOW_UNSIGNED_INSTALL=1" >&2
      exit 1
    fi
    echo "Warning: cosign not found; installing on the checksum alone, which carries no authenticity." >&2
    return 0
  fi

  echo "Verifying Sigstore bundle..."
  cosign verify-blob \
    --bundle "$bundle_path" \
    --certificate-identity-regexp "$cosign_identity_re" \
    --certificate-oidc-issuer "$cosign_oidc_issuer" \
    "$asset_path"
}

os="$(detect_os)"
arch="$(detect_arch)"
asset="zcode-${os}-${arch}"

if [ -n "$version" ]; then
  base_url="https://github.com/${repo}/releases/download/v${version}"
else
  base_url="https://github.com/${repo}/releases/latest/download"
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

asset_path="$tmpdir/$asset"
bundle_path="$tmpdir/$asset.bundle"
checksums_path="$tmpdir/SHA256SUMS"

echo "Downloading $asset..."
curl_https -o "$asset_path" "$base_url/$asset"
curl_https -o "$checksums_path" "$base_url/SHA256SUMS"
# An absent `.bundle` asset must reach verify_signature_if_available as an
# empty/missing file, not as a `set -e` abort on curl's exit 22: the refusal
# text (and the ZCODE_ALLOW_UNSIGNED_INSTALL hint) lives there, and with
# require_signature defaulting to 1 an unguarded download made that message
# unreachable -- the operator saw only curl's 404.
if ! curl_https -o "$bundle_path" "$base_url/$asset.bundle" 2>/dev/null; then
  rm -f "$bundle_path"
fi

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

verify_signature_if_available "$asset_path" "$bundle_path"

mkdir -p "$install_dir"
install -m 0755 "$asset_path" "$install_dir/zcode"

echo "Installed zcode to $install_dir/zcode"

# Man page. The release ships zcode.1 as a release asset; place it next to the
# binary's prefix so `man zcode` works for an installed user. Nothing used to
# install it, so the shipped page was unreachable.
#
# It goes through the same checksum gate as the binary. man(1)/groff input is
# not inert (`.so` includes, preprocessor escapes), it lands in a shared man
# directory, and this script's whole contract -- the one
# docs/security/VERIFY_RELEASE.md describes to operators -- is
# verify-before-install. So, fail closed:
#
#   - hash mismatch against SHA256SUMS  -> abort the install
#   - no zcode.1 entry in SHA256SUMS    -> skip the page, warn, keep going
#     (that is every release cut before zcode.1 was hashed into SHA256SUMS;
#     skipping loses `man zcode`, installing would land unverified bytes)
#   - unwritable man directory          -> skip the page, warn, keep going
man_prefix="${ZCODE_MAN_DIR:-${install_dir%/bin}/share/man/man1}"
man_tmp="$tmpdir/zcode.1"
if curl -fsSL -o "$man_tmp" "$base_url/zcode.1" 2>/dev/null; then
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
  elif mkdir -p "$man_prefix" 2>/dev/null && install -m 0644 "$man_tmp" "$man_prefix/zcode.1" 2>/dev/null; then
    echo "Installed man page to $man_prefix/zcode.1"
  else
    echo "Warning: could not write $man_prefix/zcode.1; skipping man page." >&2
  fi
fi

"$install_dir/zcode" version || true
