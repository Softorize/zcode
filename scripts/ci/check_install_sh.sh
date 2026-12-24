#!/usr/bin/env bash
# Gate for install.sh: it must be POSIX sh, and its signature-policy
# branches must actually be reachable.
#
# Why this exists: the documented install path is
# `curl -fsSL .../install.sh | sh` (docs/RELEASES.md), and /bin/sh is dash on
# Debian/Ubuntu. `bash -n install.sh` -- the only shell check CI used to run --
# parses the file with bash, so it is blind to every bashism:
#
#   * a bash array (`curl_https=(curl -fsSL ...)`) is a *parse error* in dash,
#   * `set -o pipefail` is an "Illegal option" abort at line 1,
#
# and either one breaks the install path for every Debian/Ubuntu user while CI
# stays green.
#
# It also exercises the script end-to-end against a stub `curl`, because the
# interesting failure in the signature-required default is a control-flow one
# (`set -e` killing the script before the refusal message is printed), which no
# syntax check can see.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
install_sh="$repo_root/install.sh"
work_pre="$(mktemp -d)"
trap 'rm -rf "$work_pre"' EXIT

fail() {
  echo "check_install_sh: $*" >&2
  exit 1
}

# --- 1. POSIX syntax ---------------------------------------------------------
#
# Prefer a genuinely POSIX shell. dash is the one Debian/Ubuntu ship as
# /bin/sh; busybox ash and NetBSD/Almquist-derived shells behave the same way
# for the constructs that matter here. `bash --posix` is NOT a substitute: it
# still accepts arrays.
posix_sh=""
for candidate in dash /bin/dash /usr/bin/dash busybox; do
  if command -v "$candidate" >/dev/null 2>&1; then
    posix_sh="$candidate"
    break
  fi
done

if [ -n "$posix_sh" ]; then
  if [ "$(basename "$posix_sh")" = "busybox" ]; then
    posix_sh="$posix_sh sh"
  fi
  # shellcheck disable=SC2086
  $posix_sh -n "$install_sh" || fail "install.sh is not valid POSIX sh ($posix_sh -n failed)"
  echo "ok: $posix_sh -n install.sh"
else
  echo "warning: no dash/busybox found; skipping the POSIX parse check" >&2
fi

# Comment-stripped copy, so the prose in install.sh's own header (which names
# the constructs it must avoid) does not trip the pattern checks below.
code="$work_pre/install.code.sh"
grep -v '^[[:space:]]*#' "$install_sh" >"$code" || true

# `set -o pipefail` parses fine everywhere but aborts dash at line 1, so grep
# for it explicitly rather than relying on the parser.
if grep -Eq '^[[:space:]]*set[[:space:]].*pipefail' "$code"; then
  fail "install.sh uses 'set -o pipefail', which dash rejects as an illegal option"
fi
# Bash array assignment: `name=( ... )` at the start of a command.
if grep -Eq '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=\(' "$code"; then
  fail "install.sh assigns a bash array, which is a syntax error in dash"
fi
if grep -q '\[\[' "$code"; then
  fail "install.sh uses a bash conditional expression, which dash does not implement"
fi

# --- 1b. every fetch goes through curl_https ---------------------------------
#
# curl_https pins --proto/--proto-redir to https, so a redirect cannot
# downgrade a hop to cleartext. A download added later is easy to write as a
# bare `curl -fsSL`, which quietly opts that one asset out of the guarantee --
# the man-page fetch shipped exactly that way, alongside three siblings that
# did use the helper. The helper's own body is the only place bare `curl`
# belongs, so anything else is a regression. (`curl_https` itself does not
# match: the `_` is excluded from the character after `curl`.)
bare_curl="$(awk '
  /^[[:space:]]*curl_https\(\)/ { in_helper = 1; next }
  in_helper && /^[[:space:]]*}/ { in_helper = 0; next }
  in_helper { next }
  $0 ~ /curl[^A-Za-z0-9_]/ || $0 ~ /curl$/ { printf "  %s\n", $0 }
' "$code")"
if [ -n "$bare_curl" ]; then
  fail "install.sh calls curl directly instead of curl_https, so --proto-redir '=https' is not enforced on:
$bare_curl"
fi
echo "ok: every curl invocation goes through curl_https"

# --- 2. Runtime behaviour against a stub curl and a stub cosign -------------
#
# The stub curl serves files out of $ZCODE_FAKE_RELEASE by URL basename, logs
# every URL to $ZCODE_FAKE_LOG, and exits 22 (curl's "HTTP error") for anything
# missing, exactly as `curl -f` does on a 404. Asked for `-w '%{url_effective}'`
# (how install.sh resolves "latest" from GitHub's redirect), it prints
# $ZCODE_FAKE_LATEST_URL.
#
# The stub cosign reports version $FAKE_COSIGN_VERSION, logs each verify-blob
# argv to $FAKE_COSIGN_LOG, and fails verification for a blob whose basename is
# $FAKE_COSIGN_FAIL.
work="$(mktemp -d)"
trap 'rm -rf "$work_pre" "$work"' EXIT

mkdir -p "$work/bin" "$work/cosignbin" "$work/release" "$work/dest"

cat >"$work/bin/curl" <<'STUB'
#!/bin/sh
out=""
url=""
write=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) write="$2"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
[ -z "${ZCODE_FAKE_LOG:-}" ] || printf '%s\n' "$url" >>"$ZCODE_FAKE_LOG"
if [ "$write" = '%{url_effective}' ]; then
  printf '%s' "${ZCODE_FAKE_LATEST_URL:-https://github.com/Softorize/zcode/releases/tag/v1.2.3}"
  exit 0
fi
name="${url##*/}"
src="$ZCODE_FAKE_RELEASE/$name"
if [ ! -f "$src" ]; then
  echo "curl: (22) The requested URL returned error: 404" >&2
  exit 22
fi
if [ -n "$out" ]; then cp "$src" "$out"; else cat "$src"; fi
STUB
chmod +x "$work/bin/curl"

cat >"$work/cosignbin/cosign" <<'STUB'
#!/bin/sh
if [ "$1" = version ]; then
  printf '{\n  "gitVersion": "v%s",\n  "gitCommit": "stub"\n}\n' "${FAKE_COSIGN_VERSION:-3.1.7}"
  exit 0
fi
[ -z "${FAKE_COSIGN_LOG:-}" ] || printf '%s\n' "$*" >>"$FAKE_COSIGN_LOG"
for last in "$@"; do :; done
if [ -n "${FAKE_COSIGN_FAIL:-}" ] && [ "${last##*/}" = "$FAKE_COSIGN_FAIL" ]; then
  echo "Error: none of the expected identities matched" >&2
  exit 1
fi
echo "Verified OK" >&2
STUB
chmod +x "$work/cosignbin/cosign"

# The "binary" the installer installs and then runs with `zcode version`.
printf '#!/bin/sh\necho "zcode 0.0.0-stub"\n' >"$work/release/payload"

os="$(uname -s)"
case "$os" in
  Darwin) os_slug="macos" ;;
  Linux) os_slug="linux" ;;
  *) echo "check_install_sh: unsupported host $os; skipping the runtime check" >&2; exit 0 ;;
esac
case "$(uname -m)" in
  arm64 | aarch64) arch_slug="aarch64" ;;
  x86_64 | amd64) arch_slug="x86_64" ;;
  *) echo "check_install_sh: unsupported host arch; skipping the runtime check" >&2; exit 0 ;;
esac
asset="zcode-${os_slug}-${arch_slug}"

sha() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}
cp "$work/release/payload" "$work/release/$asset"
printf '.TH ZCODE 1\n' >"$work/release/zcode.1"
write_sums() {
  {
    printf '%s  %s\n' "$(sha "$work/release/$asset")" "$asset"
    printf '%s  %s\n' "$(sha "$work/release/zcode.1")" "zcode.1"
  } >"$work/release/SHA256SUMS"
}
write_sums

# PATH without any real cosign, so "no cosign" is what the host has too.
no_cosign_path="$work/bin:/usr/bin:/bin"
run_install() {
  # Run through `sh` so the real `curl | sh` path is what gets exercised, not
  # whatever the shebang happens to say.
  env PATH="$no_cosign_path" \
    ZCODE_FAKE_RELEASE="$work/release" \
    ZCODE_INSTALL_DIR="$work/dest" \
    ZCODE_MAN_DIR="$work/man" \
    "$@" sh "$install_sh" 2>&1
}
run_install_cosign() {
  run_install env PATH="$work/cosignbin:$no_cosign_path" FAKE_COSIGN_LOG="$work/cosign.log" "$@"
}
reset_dest() { rm -rf "$work/dest" "$work/man" "$work/cosign.log" "$work/urls.log"; mkdir -p "$work/dest"; }

# 2a. No bundle published + signature required (the DEFAULT configuration):
#     the script must refuse with its own message, not die on curl's 404.
set +e
out="$(run_install env)"
status="$?"
set -e
[ "$status" -ne 0 ] || fail "no-bundle install succeeded with require_signature defaulting to 1"
case "$out" in
  *"no Sigstore bundle published"*) ;;
  *) fail "no-bundle refusal message missing; got: $out" ;;
esac
case "$out" in
  *"ZCODE_ALLOW_UNSIGNED_INSTALL=1"*) ;;
  *) fail "no-bundle refusal did not name the escape hatch; got: $out" ;;
esac
[ ! -e "$work/dest/zcode" ] || fail "refused install still wrote $work/dest/zcode"
echo "ok: missing bundle refuses with the documented message"

# 2b. The documented escape hatch installs, with a warning, and says plainly
#     what was not verified.
set +e
out="$(run_install env ZCODE_ALLOW_UNSIGNED_INSTALL=1)"
status="$?"
set -e
[ "$status" -eq 0 ] || fail "ZCODE_ALLOW_UNSIGNED_INSTALL=1 install failed: $out"
case "$out" in
  *"carries no authenticity"*) ;;
  *) fail "unsigned install did not warn; got: $out" ;;
esac
case "$out" in
  *"Sigstore signature of $asset: not verified"*"Sigstore signature of SHA256SUMS: not verified"*) ;;
  *) fail "unsigned install did not say what was not verified; got: $out" ;;
esac
[ -x "$work/dest/zcode" ] || fail "unsigned install did not write $work/dest/zcode"
echo "ok: ZCODE_ALLOW_UNSIGNED_INSTALL=1 installs with a warning naming what was not verified"

# 2c. A checksum mismatch is still fatal on the escape-hatch path.
reset_dest
printf '%s  %s\n' "0000000000000000000000000000000000000000000000000000000000000000" "$asset" \
  >"$work/release/SHA256SUMS"
set +e
out="$(run_install env ZCODE_ALLOW_UNSIGNED_INSTALL=1)"
status="$?"
set -e
[ "$status" -ne 0 ] || fail "checksum mismatch did not fail the install"
case "$out" in
  *"checksum mismatch"*) ;;
  *) fail "checksum mismatch message missing; got: $out" ;;
esac
[ ! -e "$work/dest/zcode" ] || fail "checksum mismatch still installed the binary"
echo "ok: checksum mismatch refuses"
write_sums

# 2d. ZCODE_VERSION pins the download URL and the signing identity. The
#     documented pin used to be `ZCODE_VERSION=X curl ... | sh`, which sets the
#     variable for curl and installs latest; the variable has to reach `sh`.
reset_dest
printf '{}\n' >"$work/release/$asset.sigstore.json"
printf '{}\n' >"$work/release/SHA256SUMS.sigstore.json"
set +e
out="$(run_install_cosign ZCODE_VERSION=0.6.37 ZCODE_FAKE_LOG="$work/urls.log")"
status="$?"
set -e
[ "$status" -eq 0 ] || fail "pinned signed install failed: $out"
grep -q "/releases/download/v0.6.37/$asset\$" "$work/urls.log" || fail "ZCODE_VERSION=0.6.37 did not download from v0.6.37: $(cat "$work/urls.log")"
if grep -q "/releases/latest" "$work/urls.log"; then fail "a pinned install still asked for latest"; fi
case "$out" in
  *"Installing zcode v0.6.37"*) ;;
  *) fail "pinned install did not print the resolved version; got: $out" ;;
esac
grep -q -- "--certificate-identity https://github.com/Softorize/zcode/.github/workflows/release.yml@refs/tags/v0.6.37 " "$work/cosign.log" \
  || fail "cosign was not bound to the exact pinned tag: $(cat "$work/cosign.log")"
if grep -q -- "certificate-identity-regexp" "$work/cosign.log"; then fail "cosign was given an identity pattern"; fi
echo "ok: ZCODE_VERSION pins the download and the exact signing identity"

# 2e. "latest" is resolved from GitHub's redirect before anything is fetched,
#     and the identity is that tag's; SHA256SUMS is verified before use, and the
#     man page installs only because it was.
reset_dest
set +e
out="$(run_install_cosign ZCODE_FAKE_LATEST_URL=https://github.com/Softorize/zcode/releases/tag/v2.3.4 ZCODE_FAKE_LOG="$work/urls.log")"
status="$?"
set -e
[ "$status" -eq 0 ] || fail "latest signed install failed: $out"
grep -q "/releases/download/v2.3.4/$asset\$" "$work/urls.log" || fail "latest did not resolve to v2.3.4: $(cat "$work/urls.log")"
grep -q -- "refs/tags/v2.3.4 .*SHA256SUMS\$" "$work/cosign.log" || fail "SHA256SUMS was not verified as v2.3.4: $(cat "$work/cosign.log")"
case "$out" in
  *"Sigstore signature of $asset: verified"*"Sigstore signature of SHA256SUMS: verified"*) ;;
  *) fail "signed install summary wrong; got: $out" ;;
esac
[ -f "$work/man/zcode.1" ] || fail "man page not installed although SHA256SUMS verified"
echo "ok: latest resolves to one tag and everything is verified as that tag"

# 2f. A SHA256SUMS whose signature does not verify stops the install before
#     any file is written.
reset_dest
set +e
out="$(run_install_cosign FAKE_COSIGN_FAIL=SHA256SUMS)"
status="$?"
set -e
[ "$status" -ne 0 ] || fail "an unverifiable SHA256SUMS signature did not fail the install"
case "$out" in
  *"SHA256SUMS signature does not verify"*) ;;
  *) fail "SHA256SUMS signature refusal missing; got: $out" ;;
esac
[ ! -e "$work/dest/zcode" ] || fail "a bad SHA256SUMS signature still installed the binary"
echo "ok: a bad SHA256SUMS signature refuses"

# 2g. A binary whose signature does not verify is refused.
reset_dest
set +e
out="$(run_install_cosign FAKE_COSIGN_FAIL="$asset")"
status="$?"
set -e
[ "$status" -ne 0 ] || fail "a binary with a bad signature was installed"
[ ! -e "$work/dest/zcode" ] || fail "a bad binary signature still wrote the binary"
echo "ok: a bad binary signature refuses"

# 2h. No SHA256SUMS signature published: the binary (which has its own) still
#     installs, but the man page -- authenticated only through SHA256SUMS -- is
#     skipped, and the summary says SHA256SUMS was not verified.
reset_dest
rm -f "$work/release/SHA256SUMS.sigstore.json"
set +e
out="$(run_install_cosign)"
status="$?"
set -e
[ "$status" -eq 0 ] || fail "install without a SHA256SUMS signature failed: $out"
[ -x "$work/dest/zcode" ] || fail "binary not installed without a SHA256SUMS signature"
[ ! -e "$work/man/zcode.1" ] || fail "man page installed on an unauthenticated SHA256SUMS"
case "$out" in
  *"Sigstore signature of SHA256SUMS: not verified"*) ;;
  *) fail "summary did not say SHA256SUMS was unverified; got: $out" ;;
esac
echo "ok: an unsigned SHA256SUMS keeps the man page out"
printf '{}\n' >"$work/release/SHA256SUMS.sigstore.json"

# 2i. cosign older than 2.4 cannot read the bundle: refused, and said why.
reset_dest
set +e
out="$(run_install_cosign FAKE_COSIGN_VERSION=2.2.4)"
status="$?"
set -e
[ "$status" -ne 0 ] || fail "cosign 2.2 was accepted as a verifier"
case "$out" in
  *"older than 2.4"*) ;;
  *) fail "old-cosign refusal did not say why; got: $out" ;;
esac
echo "ok: cosign older than 2.4 is refused"

# 2j. cosign 2.4-2.x is told to read the standard bundle format.
reset_dest
set +e
out="$(run_install_cosign FAKE_COSIGN_VERSION=2.5.0)"
status="$?"
set -e
[ "$status" -eq 0 ] || fail "cosign 2.5 install failed: $out"
grep -q -- "--new-bundle-format" "$work/cosign.log" || fail "cosign 2.x was not passed --new-bundle-format"
echo "ok: cosign 2.x gets --new-bundle-format"

# 2k. A version that is not X.Y.Z is refused before any download.
reset_dest
set +e
out="$(run_install_cosign ZCODE_VERSION='1.2.3/../../evil' ZCODE_FAKE_LOG="$work/urls.log")"
status="$?"
set -e
[ "$status" -ne 0 ] || fail "a malformed ZCODE_VERSION was accepted"
[ ! -s "$work/urls.log" ] || fail "a malformed ZCODE_VERSION still downloaded: $(cat "$work/urls.log")"
echo "ok: a malformed version is refused before downloading"

echo "check_install_sh: all checks passed"
