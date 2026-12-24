#!/usr/bin/env bash
# generate_release_metadata.sh - write update.json, the Homebrew formula and
# SHA256SUMS for a release directory.
#
# Usage: generate_release_metadata.sh <version> <repo> <dist_dir>
#
# Order matters:
#   1. update.json (binaries and VSIX, with their SHA-256) and zcode.rb are
#      written first,
#   2. then SHA256SUMS covers EVERY file in <dist_dir> -- binaries, Sigstore
#      bundles, SBOMs, the VSIX, the air-gap tarballs, the attestation bundle,
#      install.sh, zcode.1, update.json and zcode.rb.
# The release workflow then signs SHA256SUMS (SHA256SUMS.sigstore.json), so
# one signature authenticates every file that has no signature of its own.
# The air-gap tarballs used to be built after this step and appeared in no
# checksum at all.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: $0 <version> <repo> <dist_dir>" >&2
  exit 1
fi

version="$1"
repo="$2"
dist_dir="$3"

release_tag="v$version"
release_url="https://github.com/$repo/releases/tag/$release_tag"
download_base_url="https://github.com/$repo/releases/download/$release_tag"

[ -d "$dist_dir" ] || { echo "dist directory not found: $dist_dir" >&2; exit 1; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

declare_binary() { # declare_binary <asset> -> sets sha_<os>_<arch> / url_<os>_<arch>
  local name="$1" var
  var="$(printf '%s' "${name#zcode-}" | tr '-' '_')"
  if [ ! -f "$dist_dir/$name" ]; then
    echo "missing asset metadata for $name" >&2
    exit 1
  fi
  printf -v "sha_$var" '%s' "$(sha256_file "$dist_dir/$name")"
  printf -v "url_$var" '%s' "$download_base_url/$name"
}
for asset in zcode-macos-aarch64 zcode-macos-x86_64 zcode-linux-aarch64 zcode-linux-x86_64; do
  declare_binary "$asset"
done

assets_json=""
sep=""
add_update_asset() { # add_update_asset <name> <kind> <os> <arch>
  local sha
  sha="$(sha256_file "$dist_dir/$1")"
  assets_json+="${sep}    {
      \"name\": \"$1\",
      \"kind\": \"$2\",
      \"os\": \"$3\",
      \"arch\": \"$4\",
      \"url\": \"$download_base_url/$1\",
      \"sha256\": \"$sha\"
    }"
  sep=$',\n'
}
for asset in zcode-macos-aarch64 zcode-macos-x86_64 zcode-linux-aarch64 zcode-linux-x86_64; do
  tail="${asset#zcode-}"
  add_update_asset "$asset" binary "${tail%%-*}" "${tail#*-}"
done
shopt -s nullglob
for vsix in "$dist_dir"/zcode-vscode-*.vsix; do
  add_update_asset "$(basename "$vsix")" editor-vscode any any
done
shopt -u nullglob

cat >"$dist_dir/update.json" <<EOF
{
  "version": "$version",
  "release_url": "$release_url",
  "checksums_url": "$download_base_url/SHA256SUMS",
  "assets": [
$assets_json
  ]
}
EOF

# shellcheck disable=SC2154 # the sha_*/url_* names are set by declare_binary (printf -v)
cat >"$dist_dir/zcode.rb" <<EOF
class Zcode < Formula
  desc "Enterprise-first coding agent CLI written in Zig"
  homepage "https://github.com/$repo"
  version "$version"

  on_macos do
    if Hardware::CPU.arm?
      url "$url_macos_aarch64"
      sha256 "$sha_macos_aarch64"
    else
      url "$url_macos_x86_64"
      sha256 "$sha_macos_x86_64"
    end
  end

  on_linux do
    if Hardware::CPU.arm?
      url "$url_linux_aarch64"
      sha256 "$sha_linux_aarch64"
    else
      url "$url_linux_x86_64"
      sha256 "$sha_linux_x86_64"
    end
  end

  def install
    if OS.mac? && Hardware::CPU.arm?
      bin.install "zcode-macos-aarch64" => "zcode"
    elsif OS.mac? && Hardware::CPU.intel?
      bin.install "zcode-macos-x86_64" => "zcode"
    elsif OS.linux? && Hardware::CPU.arm?
      bin.install "zcode-linux-aarch64" => "zcode"
    elsif OS.linux? && Hardware::CPU.intel?
      bin.install "zcode-linux-x86_64" => "zcode"
    else
      odie "unsupported platform"
    end
  end

  test do
    assert_match "zcode", shell_output("#{bin}/zcode version")
  end
end
EOF

checksum_file="$dist_dir/SHA256SUMS"
tmp_sums="$(mktemp)"
find "$dist_dir" -maxdepth 1 -type f ! -name SHA256SUMS ! -name SHA256SUMS.sigstore.json -print |
  LC_ALL=C sort | while IFS= read -r path; do
  printf '%s  %s\n' "$(sha256_file "$path")" "$(basename "$path")"
done >"$tmp_sums"
mv "$tmp_sums" "$checksum_file"

echo "wrote $checksum_file ($(wc -l <"$checksum_file" | tr -d ' ') files)"
echo "wrote $dist_dir/update.json"
echo "wrote $dist_dir/zcode.rb"
