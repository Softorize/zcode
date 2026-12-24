#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------------------------
# Release artifact audit - validates binaries, VSIX, and release assets
# ---------------------------------------------------------------------------

if [ "$#" -lt 1 ]; then
  echo "usage: $0 <path> [<path>...]" >&2
  exit 1
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! command -v unzip >/dev/null 2>&1; then
  echo "unzip is required to audit VSIX contents" >&2
  exit 1
fi

# Size thresholds (bytes)
MAX_BINARY_SIZE=$((30 * 1024 * 1024))   # 30 MB hard fail
WARN_BINARY_SIZE=$((15 * 1024 * 1024))  # 15 MB warning
MAX_VSIX_SIZE=$((5 * 1024 * 1024))      # 5 MB hard fail
WARN_VSIX_SIZE=$((1 * 1024 * 1024))     # 1 MB warning

fail=0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

get_file_size() {
  wc -c < "$1" | tr -d ' '
}

# ---------------------------------------------------------------------------
# Size anomaly detection
# ---------------------------------------------------------------------------

check_size() {
  local path="$1"
  local max_size="$2"
  local warn_size="$3"
  local label="$4"
  local size
  size=$(get_file_size "$path")

  if [ "$size" -gt "$max_size" ]; then
    echo "FAIL: $label $(basename "$path") is ${size} bytes (max ${max_size})" >&2
    fail=1
    return 1
  fi
  if [ "$size" -gt "$warn_size" ]; then
    echo "WARN: $label $(basename "$path") is ${size} bytes (threshold ${warn_size})" >&2
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Debug symbol stripping verification
# ---------------------------------------------------------------------------

check_debug_symbols() {
  local path="$1"
  local sections=""
  local rc=0

  # The binary's own section table is the authority. The previous check
  # grepped `strings` output for ".debug_info"/"DW_AT_", which proves nothing
  # either way: it cannot see a Mach-O `__DWARF` segment by that spelling, and
  # a string literal naming a section is data, not debug info.
  # binary_sections.py reads ELF64 and Mach-O 64 section tables with the
  # Python standard library, so the answer is the same on the Linux and the
  # macOS release runners.
  if command -v python3 >/dev/null 2>&1; then
    sections="$(python3 -I "$script_dir/binary_sections.py" "$path" 2>/dev/null)" || rc=$?
    if [ "$rc" -eq 0 ]; then
      # Drain rather than `grep -q`: see check_secrets for the SIGPIPE trap.
      if printf '%s\n' "$sections" | grep -E '^\.z?debug_|^__DWARF,|,__debug_' >/dev/null; then
        echo "FAIL: debug sections present in $(basename "$path"):" >&2
        printf '%s\n' "$sections" | grep -E '^\.z?debug_|^__DWARF,|,__debug_' | sed 's/^/        /' >&2
        echo "      Build release assets with -Dstrip=true (scripts/release/build_release_asset.sh)." >&2
        fail=1
        return 1
      fi
      return 0
    fi
  fi

  # No python3, or a container binary_sections.py does not parse: fall back to
  # file(1), which prints "with debug_info" for an ELF that has it.
  if command -v file >/dev/null 2>&1; then
    if file "$path" 2>/dev/null | grep 'with debug_info' >/dev/null; then
      echo "FAIL: debug symbols detected in $(basename "$path") ($(file -b "$path"))" >&2
      fail=1
      return 1
    fi
    return 0
  fi

  # Fail closed: a release binary whose debug info nobody could inspect is not
  # an audited release binary.
  echo "FAIL: cannot inspect $(basename "$path") for debug info (need python3 or file)" >&2
  fail=1
  return 1
}

# ---------------------------------------------------------------------------
# Binary platform/architecture validation
# ---------------------------------------------------------------------------

check_binary_platform() {
  local path="$1"
  local basename
  basename=$(basename "$path")

  if ! command -v file >/dev/null 2>&1; then
    return 0  # Skip if file command unavailable
  fi

  local file_output
  file_output=$(file "$path" 2>/dev/null) || return 0

  case "$basename" in
    *linux*x86_64*)
      if ! echo "$file_output" | grep -qiE 'ELF.*x86.64|ELF.*x86-64'; then
        echo "FAIL: expected Linux x86_64 ELF for $basename, got: $file_output" >&2
        fail=1
      fi
      ;;
    *linux*aarch64*)
      if ! echo "$file_output" | grep -qiE 'ELF.*aarch64|ELF.*ARM aarch64'; then
        echo "FAIL: expected Linux aarch64 ELF for $basename, got: $file_output" >&2
        fail=1
      fi
      ;;
    *macos*x86_64*|*darwin*x86_64*)
      if ! echo "$file_output" | grep -qiE 'Mach-O.*x86_64'; then
        echo "FAIL: expected macOS x86_64 Mach-O for $basename, got: $file_output" >&2
        fail=1
      fi
      ;;
    *macos*aarch64*|*macos*arm64*|*darwin*aarch64*)
      if ! echo "$file_output" | grep -qiE 'Mach-O.*arm64'; then
        echo "FAIL: expected macOS arm64 Mach-O for $basename, got: $file_output" >&2
        fail=1
      fi
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Secrets scanning
# ---------------------------------------------------------------------------

check_secrets() {
  local path="$1"
  local label="$2"

  # Real credential SHAPES, not bare prefixes. `sk-ant-` alone matched the
  # help text that tells users what an Anthropic key looks like ("sk-ant-..."),
  # so the audit failed every genuine zcode binary while proving nothing about
  # leaked keys. Each pattern requires the key body that makes it a secret.
  local patterns=(
    'sk-ant-[A-Za-z0-9_-]{24,}'                       # Anthropic API / admin keys
    'sk-(proj-|svcacct-|admin-)?[A-Za-z0-9_-]{32,}'   # OpenAI-style keys
    'gh[pousr]_[A-Za-z0-9]{36}'                       # GitHub classic, OAuth, app tokens
    'github_pat_[A-Za-z0-9_]{60,}'                    # GitHub fine-grained tokens
    'AKIA[0-9A-Z]{16}'                                # AWS access key ids
    'xox[abposr]-[0-9A-Za-z-]{10,}'                   # Slack tokens
    '-----BEGIN ([A-Z0-9]+ )?PRIVATE KEY-----'        # PEM private keys
  )

  for pat in "${patterns[@]}"; do
    # `-e` before the pattern: the PEM pattern starts with "-", and without
    # it grep parsed the pattern as an option, exited 2, and the `if` read
    # that as "no secret found", so an embedded private key passed.
    #
    # `|| true` on the writer and a draining grep (no `-q`): a `grep -q` hit
    # exits early, SIGPIPEs `strings`, and under `pipefail` the 141 made the
    # `if` false, so a matching secret read as clean -- the one direction this
    # scan must never fail in.
    if { strings "$path" 2>/dev/null || true; } | grep -E -e "$pat" >/dev/null; then
      echo "FAIL: potential secret ($pat) found in $label $(basename "$path")" >&2
      fail=1
      return 1
    fi
  done

  return 0
}

# ---------------------------------------------------------------------------
# Binary checks (composite)
# ---------------------------------------------------------------------------

check_binary() {
  local path="$1"

  check_size "$path" "$MAX_BINARY_SIZE" "$WARN_BINARY_SIZE" "binary"
  check_debug_symbols "$path"
  check_binary_platform "$path"
  check_secrets "$path" "binary"
}

# ---------------------------------------------------------------------------
# Regular file check
# ---------------------------------------------------------------------------

check_regular_file() {
  local path="$1"
  # Classify by file NAME. The old `case "$path"` matched `*zcode*` against
  # the whole path, so on a checkout under .../zcode/ every file in dist/ --
  # SHA256SUMS, update.json, the formula -- was audited as a binary.
  case "$(basename "$path")" in
    *.map)
      echo "disallowed release artifact: $path" >&2
      fail=1
      ;;
    *.sig|*.pem|*.bundle|*.intoto.jsonl)
      # Cosign signatures, Fulcio certs, bundles, and SLSA provenance ride
      # with the binaries but are short text/JSON files; skip binary checks.
      ;;
    zcode|zcode-linux-x86_64|zcode-linux-aarch64|zcode-macos-x86_64|zcode-macos-aarch64)
      # The executables themselves: size, debug info, platform, secrets.
      check_binary "$path"
      ;;
    *)
      # Every other shipped file (manifest, formula, checksums, man page,
      # SBOM) is text a reader can see, so a credential that leaked into one
      # is as published as one in a binary.
      check_secrets "$path" "release file"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# VSIX checks
# ---------------------------------------------------------------------------

check_vsix() {
  local path="$1"
  local entry=""

  # ZIP integrity test
  if ! unzip -t "$path" >/dev/null 2>&1; then
    echo "FAIL: VSIX ZIP integrity check failed for $(basename "$path")" >&2
    fail=1
    return
  fi

  # Size check
  check_size "$path" "$MAX_VSIX_SIZE" "$WARN_VSIX_SIZE" "VSIX"

  # Required entries
  local listing
  listing=$(unzip -Z1 "$path" 2>/dev/null)

  if ! echo "$listing" | grep -q '\[Content_Types\].xml'; then
    echo "FAIL: VSIX missing [Content_Types].xml in $(basename "$path")" >&2
    fail=1
  fi

  # Check for disallowed entries
  while IFS= read -r entry; do
    case "$entry" in
      *.map|*.ts|*.tsx|*/src/*|*/tsconfig.json|*/package-lock.json)
        echo "disallowed VSIX entry in $(basename "$path"): $entry" >&2
        fail=1
        ;;
    esac
  done <<< "$listing"

  # JS output validation - check for sourceMapping URLs
  local js_content
  js_content=$(unzip -p "$path" "extension/out/extension.js" 2>/dev/null) || true
  if [ -n "$js_content" ]; then
    # Here-string rather than `echo |`: a compiled extension.js runs well past
    # the 64 KiB pipe buffer, so a `grep -q` hit could SIGPIPE the writer and
    # invert the test under `pipefail`. Matches the `<<<` already used for
    # "$listing" above.
    if grep -q 'sourceMappingURL' <<<"$js_content"; then
      echo "FAIL: sourceMappingURL found in compiled JS in $(basename "$path")" >&2
      fail=1
    fi
  fi

  # Secrets scan on extracted JS
  local tmpjs
  tmpjs=$(mktemp)
  unzip -p "$path" "extension/out/extension.js" > "$tmpjs" 2>/dev/null || true
  if [ -s "$tmpjs" ]; then
    check_secrets "$tmpjs" "VSIX JS"
  fi
  rm -f "$tmpjs"
}

# ---------------------------------------------------------------------------
# Complete release-set validation
# ---------------------------------------------------------------------------

require_release_file() {
  local path="$1"
  local label="$2"
  if [ ! -f "$path" ]; then
    echo "FAIL: missing required release artifact ($label): $path" >&2
    fail=1
  fi
}

require_checksum_entry() {
  local checksum_file="$1"
  local name="$2"
  if ! awk -v n="$name" '$2 == n { found=1 } END { exit found ? 0 : 1 }' "$checksum_file"; then
    echo "FAIL: SHA256SUMS missing entry for $name" >&2
    fail=1
  fi
}

check_release_set() {
  local root="$1"
  local checksum_file="$root/release/SHA256SUMS"
  local has_primary=0
  local asset=""

  for asset in zcode-linux-x86_64 zcode-linux-aarch64 zcode-macos-x86_64 zcode-macos-aarch64; do
    if [ -f "$root/$asset" ]; then
      has_primary=1
    fi
  done

  # Only enforce the complete release graph for release dist directories.
  # Single-file audits, such as VSIX-only CI checks, should stay lightweight.
  if [ "$has_primary" -eq 0 ]; then
    return
  fi

  for asset in zcode-linux-x86_64 zcode-linux-aarch64 zcode-macos-x86_64 zcode-macos-aarch64; do
    require_release_file "$root/$asset" "$asset binary"
    require_release_file "$root/$asset.sig" "$asset cosign signature"
    require_release_file "$root/$asset.pem" "$asset Fulcio certificate"
    require_release_file "$root/$asset.bundle" "$asset Sigstore bundle"
  done

  if ! compgen -G "$root/zcode-vscode-*.vsix" >/dev/null; then
    echo "FAIL: missing required release artifact: zcode-vscode-*.vsix" >&2
    fail=1
  fi

  require_release_file "$root/zcode.intoto.jsonl" "SLSA provenance"
  require_release_file "$root/release/update.json" "update manifest"
  require_release_file "$root/release/zcode.rb" "Homebrew formula"
  require_release_file "$checksum_file" "SHA256SUMS"
  require_release_file "$root/release/sbom.cdx.json" "CycloneDX SBOM"
  require_release_file "$root/release/sbom.cdx.json.sig" "SBOM cosign signature"
  require_release_file "$root/release/sbom.cdx.json.pem" "SBOM Fulcio certificate"
  require_release_file "$root/release/sbom.cdx.json.bundle" "SBOM Sigstore bundle"

  if [ -f "$checksum_file" ]; then
    for asset in zcode-linux-x86_64 zcode-linux-aarch64 zcode-macos-x86_64 zcode-macos-aarch64; do
      require_checksum_entry "$checksum_file" "$asset"
      require_checksum_entry "$checksum_file" "$asset.sig"
      require_checksum_entry "$checksum_file" "$asset.pem"
      require_checksum_entry "$checksum_file" "$asset.bundle"
    done
    require_checksum_entry "$checksum_file" "zcode.intoto.jsonl"
    require_checksum_entry "$checksum_file" "sbom.cdx.json"
    require_checksum_entry "$checksum_file" "sbom.cdx.json.sig"
    require_checksum_entry "$checksum_file" "sbom.cdx.json.pem"
    require_checksum_entry "$checksum_file" "sbom.cdx.json.bundle"
  fi
}

# ---------------------------------------------------------------------------
# Walk targets
# ---------------------------------------------------------------------------

walk_target() {
  local target="$1"
  local file=""

  if [ -d "$target" ]; then
    while IFS= read -r file; do
      case "$file" in
        *.vsix) check_vsix "$file" ;;
        *) check_regular_file "$file" ;;
      esac
    done < <(find "$target" -type f | sort)
    check_release_set "$target"
    return
  fi

  if [ ! -e "$target" ]; then
    echo "missing audit target: $target" >&2
    fail=1
    return
  fi

  case "$target" in
    *.vsix) check_vsix "$target" ;;
    *) check_regular_file "$target" ;;
  esac
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

for target in "$@"; do
  walk_target "$target"
done

if [ "$fail" -ne 0 ]; then
  exit 1
fi

echo "release artifact audit passed"
