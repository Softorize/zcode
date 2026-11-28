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

# --- 2. Runtime behaviour against a stub curl --------------------------------
#
# The stub serves files out of $ZCODE_FAKE_RELEASE and exits 22 (curl's
# "HTTP error") for anything missing, exactly as `curl -f` does on a 404.
work="$(mktemp -d)"
trap 'rm -rf "$work_pre" "$work"' EXIT

mkdir -p "$work/bin" "$work/release" "$work/dest"

cat >"$work/bin/curl" <<'STUB'
#!/bin/sh
out=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
name="${url##*/}"
src="$ZCODE_FAKE_RELEASE/$name"
if [ ! -f "$src" ]; then
  echo "curl: (22) The requested URL returned error: 404" >&2
  exit 22
fi
if [ -n "$out" ]; then cp "$src" "$out"; else cat "$src"; fi
STUB
chmod +x "$work/bin/curl"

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

cp "$work/release/payload" "$work/release/$asset"
if command -v sha256sum >/dev/null 2>&1; then
  sum="$(sha256sum "$work/release/$asset" | awk '{print $1}')"
else
  sum="$(shasum -a 256 "$work/release/$asset" | awk '{print $1}')"
fi
printf '%s  %s\n' "$sum" "$asset" >"$work/release/SHA256SUMS"

run_install() {
  # Run through `sh` so the real `curl | sh` path is what gets exercised, not
  # whatever the shebang happens to say.
  env PATH="$work/bin:$PATH" \
    ZCODE_FAKE_RELEASE="$work/release" \
    ZCODE_INSTALL_DIR="$work/dest" \
    "$@" sh "$install_sh" 2>&1
}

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

# 2b. The documented escape hatch installs, with a warning.
set +e
out="$(run_install env ZCODE_ALLOW_UNSIGNED_INSTALL=1)"
status="$?"
set -e
[ "$status" -eq 0 ] || fail "ZCODE_ALLOW_UNSIGNED_INSTALL=1 install failed: $out"
case "$out" in
  *"carries no authenticity"*) ;;
  *) fail "unsigned install did not warn; got: $out" ;;
esac
[ -x "$work/dest/zcode" ] || fail "unsigned install did not write $work/dest/zcode"
echo "ok: ZCODE_ALLOW_UNSIGNED_INSTALL=1 installs with a warning"

# 2c. A checksum mismatch is still fatal on the escape-hatch path.
rm -f "$work/dest/zcode"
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

echo "check_install_sh: all checks passed"
