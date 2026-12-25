#!/bin/sh
# sign-control-plane-bundle.sh - make the ed25519-signed bundles a zcode
# control plane serves (see docs/fleet/CONTROL_PLANE.md).
#
#   sign-control-plane-bundle.sh keygen <private-key.pem>
#       Create an Ed25519 signing key (mode 0600) and print the value to put
#       in managed config as control_plane_bundle_pubkey.
#   sign-control-plane-bundle.sh pubkey <private-key.pem>
#       Print control_plane_bundle_pubkey for an existing key.
#   sign-control-plane-bundle.sh sign <policy|managed-settings> <payload.toml> <version> <expires_at> <private-key.pem>
#       Print the bundle JSON for GET /v1/policy/bundle (policy) or
#       GET /v1/settings/managed (managed-settings) on stdout. <version> is a
#       whole number that must never go down (`date +%s` works); <expires_at> is
#       a Unix time after which zcode refuses the bundle.
#
# Needs OpenSSL 3.0 or later (Ed25519 with `pkeyutl -rawin`). macOS ships
# LibreSSL as /usr/bin/openssl; point OPENSSL at a real OpenSSL there, e.g.
# OPENSSL=/opt/homebrew/bin/openssl. Keep the private key off the managed
# machines: only the public half is deployed.
set -eu

OPENSSL=${OPENSSL:-openssl}

die() {
  echo "sign-control-plane-bundle: $*" >&2
  exit 2
}

need_openssl3() {
  v=$("$OPENSSL" version 2>/dev/null) || die "cannot run '$OPENSSL'; set OPENSSL=/path/to/openssl"
  case "$v" in
    "OpenSSL "[3-9]* | "OpenSSL "[1-9][0-9]*) ;;
    *) die "needs OpenSSL 3.0 or later for Ed25519 signing (found: $v); set OPENSSL=/path/to/openssl" ;;
  esac
}

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

pubkey() {
  # The SubjectPublicKeyInfo DER of an Ed25519 key is a fixed 12-byte prefix
  # followed by the 32 raw key bytes zcode pins.
  "$OPENSSL" pkey -in "$1" -pubout -outform DER | tail -c 32 | base64 | tr -d '\n'
  echo
}

is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

cmd=${1:-}
case "$cmd" in
  keygen)
    [ $# -eq 2 ] || die "usage: $0 keygen <private-key.pem>"
    need_openssl3
    [ -e "$2" ] && die "$2 already exists; refusing to overwrite a signing key"
    (umask 077 && "$OPENSSL" genpkey -algorithm ed25519 -out "$2")
    printf 'control_plane_bundle_pubkey = "%s"\n' "$(pubkey "$2")"
    ;;
  pubkey)
    [ $# -eq 2 ] || die "usage: $0 pubkey <private-key.pem>"
    need_openssl3
    printf 'control_plane_bundle_pubkey = "%s"\n' "$(pubkey "$2")"
    ;;
  sign)
    [ $# -eq 6 ] || die "usage: $0 sign <policy|managed-settings> <payload.toml> <version> <expires_at> <private-key.pem>"
    kind=$2 payload=$3 version=$4 expires_at=$5 key=$6
    case "$kind" in
      policy) payload_key=policy_toml ;;
      managed-settings) payload_key=managed_toml ;;
      *) die "kind must be policy or managed-settings, not '$kind'" ;;
    esac
    is_uint "$version" || die "version must be a whole number"
    is_uint "$expires_at" || die "expires_at must be a Unix time in seconds"
    [ -f "$payload" ] || die "no such payload file: $payload"
    need_openssl3

    tmpd=$(mktemp -d)
    trap 'rm -rf "$tmpd"' EXIT INT TERM
    # Sign exactly the bytes that will be served: the file, with a final
    # newline added if it lacks one (the JSON encoding below emits one per
    # line).
    cp "$payload" "$tmpd/payload"
    if [ -s "$tmpd/payload" ] && [ -n "$(tail -c 1 "$tmpd/payload")" ]; then
      printf '\n' >>"$tmpd/payload"
    fi
    if LC_ALL=C grep -q "$(printf '[\001-\010\013-\037\177]')" "$tmpd/payload"; then
      die "$payload contains a control character; zcode refuses those in policy and config files"
    fi

    digest=$(sha256_hex "$tmpd/payload")
    printf 'zcode-control-plane-bundle-v1\nkind=%s\nversion=%s\nexpires_at=%s\nsha256=%s\n' \
      "$kind" "$version" "$expires_at" "$digest" >"$tmpd/message"
    "$OPENSSL" pkeyutl -sign -rawin -inkey "$key" -in "$tmpd/message" -out "$tmpd/signature"
    signature=$(base64 <"$tmpd/signature" | tr -d '\n')
    escaped=$(LC_ALL=C awk 'BEGIN { ORS = "" } { gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, "\\t"); gsub(/\r/, "\\r"); print $0 "\\n" }' "$tmpd/payload")
    printf '{"%s":"%s","version":%s,"expires_at":%s,"sha256":"%s","signature":"%s"}\n' \
      "$payload_key" "$escaped" "$version" "$expires_at" "$digest" "$signature"
    ;;
  *)
    die "usage: $0 keygen|pubkey|sign ... (see the comment at the top of this file)"
    ;;
esac
