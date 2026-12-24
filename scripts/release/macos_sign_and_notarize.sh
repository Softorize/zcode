#!/usr/bin/env bash
# macos_sign_and_notarize.sh - Developer ID sign and notarize a macOS release
# binary, and prove both happened.
#
# Usage: macos_sign_and_notarize.sh <asset_path>
#
# Env:
#   APPLE_DEVELOPER_ID_APPLICATION, APPLE_SIGNING_CERT_B64,
#   APPLE_SIGNING_CERT_PASSWORD           signing identity and its .p12
#   APPLE_NOTARY_APPLE_ID, APPLE_NOTARY_TEAM_ID, APPLE_NOTARY_PASSWORD
#                                         notarytool credentials
#   ZCODE_RELEASE_PRERELEASE=true|false   from the release gate
#   ZCODE_MACOS_SIGNING=required|skip     `skip` is for the release dry run,
#                                         which never has the secrets
#
# This used to print "leaving ... unsigned" and exit 0 when the secrets were
# absent, and skip notarization silently, so a release tag would have shipped
# un-notarized macOS binaries from a green run. Now:
#   - a release (not a pre-release) without the signing AND notary secrets
#     fails, with what to configure;
#   - a pre-release, or the dry run, may ship unsigned: it writes
#     <asset>.unsigned-macos, and release_notes.sh puts that in the release
#     notes in plain words (and refuses the marker on a non-pre-release);
#   - after signing, codesign must report a Team ID and the hardened runtime,
#     and notarytool must report status "Accepted" -- its exit status alone
#     does not say that.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 <asset_path>" >&2; exit 1; }
asset_path="$1"
[ -f "$asset_path" ] || { echo "asset not found: $asset_path" >&2; exit 1; }
[ "$(uname -s)" = "Darwin" ] || { echo "macos signing only runs on Darwin" >&2; exit 1; }

prerelease="${ZCODE_RELEASE_PRERELEASE:-false}"
mode="${ZCODE_MACOS_SIGNING:-required}"
marker="${asset_path}.unsigned-macos"
rm -f "$marker"

missing=""
for var in APPLE_DEVELOPER_ID_APPLICATION APPLE_SIGNING_CERT_B64 APPLE_SIGNING_CERT_PASSWORD \
  APPLE_NOTARY_APPLE_ID APPLE_NOTARY_TEAM_ID APPLE_NOTARY_PASSWORD; do
  eval "value=\${$var:-}"
  # shellcheck disable=SC2154 # assigned by the eval above
  [ -n "$value" ] || missing="$missing $var"
done

if [ "$mode" = "skip" ] || [ -n "$missing" ]; then
  if [ "$mode" != "skip" ] && [ "$prerelease" != "true" ]; then
    echo "FAIL: this is a release tag, and a release must ship Developer ID signed and notarized macOS binaries." >&2
    echo "      Missing secrets:$missing" >&2
    echo "      Add them to the repository (see docs/RELEASES.md, 'macOS signing'), or tag a pre-release (vX.Y.Z-rc.N)" >&2
    echo "      if an unsigned macOS build is acceptable; its release notes will say it is unsigned." >&2
    exit 1
  fi
  reason="pre-release built without Apple signing secrets"
  [ "$mode" = "skip" ] && reason="release dry run: macOS signing skipped"
  printf '%s is NOT Developer ID signed or notarized (%s).\n' "$(basename "$asset_path")" "$reason" >"$marker"
  echo "WARNING: leaving $asset_path unsigned ($reason); wrote $marker" >&2
  exit 0
fi

tmpdir="$(mktemp -d)"
keychain_name=""
cleanup() {
  if [ -n "$keychain_name" ]; then
    security delete-keychain "$keychain_name" >/dev/null 2>&1 || true
  fi
  rm -rf "$tmpdir"
}
trap cleanup EXIT

cert_path="$tmpdir/signing-cert.p12"
printf '%s' "$APPLE_SIGNING_CERT_B64" | python3 -c 'import base64,sys; sys.stdout.buffer.write(base64.b64decode(sys.stdin.buffer.read()))' >"$cert_path"

keychain_name="zcode-release-$(uuidgen).keychain-db"
keychain_password="$(uuidgen)"

security create-keychain -p "$keychain_password" "$keychain_name"
security set-keychain-settings -lut 21600 "$keychain_name"
security unlock-keychain -p "$keychain_password" "$keychain_name"
security import "$cert_path" \
  -k "$keychain_name" \
  -P "$APPLE_SIGNING_CERT_PASSWORD" \
  -T /usr/bin/codesign \
  -T /usr/bin/security
security set-key-partition-list \
  -S apple-tool:,apple:,codesign: \
  -s \
  -k "$keychain_password" \
  "$keychain_name"
security list-keychains -d user -s "$keychain_name" login.keychain-db

codesign --force --options runtime --timestamp --sign "$APPLE_DEVELOPER_ID_APPLICATION" "$asset_path"
codesign --verify --strict --verbose=2 "$asset_path"

# Prove what was produced: a Team ID (so managed Macs can allowlist by it)
# and the hardened runtime (required for notarization).
details="$(codesign -dv --verbose=4 "$asset_path" 2>&1)"
team="$(printf '%s\n' "$details" | sed -n 's/^TeamIdentifier=//p')"
if [ -z "$team" ] || [ "$team" = "not set" ]; then
  echo "FAIL: $asset_path has no TeamIdentifier after signing:" >&2
  printf '%s\n' "$details" >&2
  exit 1
fi
if ! printf '%s\n' "$details" | grep -E '^CodeDirectory .*flags=0x[0-9a-f]*\(.*runtime' >/dev/null; then
  echo "FAIL: $asset_path is not signed with the hardened runtime:" >&2
  printf '%s\n' "$details" >&2
  exit 1
fi

zip_path="$tmpdir/$(basename "$asset_path").zip"
ditto -c -k --keepParent "$asset_path" "$zip_path"
result="$tmpdir/notary.json"
xcrun notarytool submit "$zip_path" \
  --apple-id "$APPLE_NOTARY_APPLE_ID" \
  --team-id "$APPLE_NOTARY_TEAM_ID" \
  --password "$APPLE_NOTARY_PASSWORD" \
  --wait \
  --output-format json >"$result" || true
status="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' "$result" 2>/dev/null || true)"
if [ "$status" != "Accepted" ]; then
  echo "FAIL: notarization of $asset_path ended with status '${status:-unknown}':" >&2
  cat "$result" >&2 || true
  id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' "$result" 2>/dev/null || true)"
  if [ -n "$id" ]; then
    xcrun notarytool log "$id" \
      --apple-id "$APPLE_NOTARY_APPLE_ID" \
      --team-id "$APPLE_NOTARY_TEAM_ID" \
      --password "$APPLE_NOTARY_PASSWORD" >&2 || true
  fi
  exit 1
fi

echo "signed and notarized $asset_path (Team ID $team)"
