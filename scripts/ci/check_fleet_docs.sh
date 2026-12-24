#!/usr/bin/env bash
# check_fleet_docs.sh - the fleet playbooks must work when copied verbatim.
#
# Every managed-file example in docs/fleet/*.md that is preceded by a marker
#
#     <!-- fleet-check: <SET> <file> -->       one fenced block = one file
#     <!-- fleet-check: <SET> heredocs -->     a shell script; every
#                                              cat > "$dir/<file>" <<'EOF' ... EOF
#                                              in it is one file
#
# is extracted into a per-SET managed directory and then:
#
#   1. checked statically: every critical key READINESS.md tells fleets to
#      lock is set, and egress_allowlist covers control_plane_url's host;
#   2. given SHA-256 sidecars exactly as the playbooks write them;
#   3. loaded through the real binary with ZCODE_MANAGED_CONFIG pointing at it
#      and a throwaway HOME: `config show` (strict managed parse),
#      `policy validate` (administrator policy.toml), `--settings
#      managed-settings.json config show` (settings.json loader), and
#      `doctor enterprise --json`, whose managed_critical_locks must pass and
#      which may fail nothing except the checks this harness itself causes
#      (see allowed_fail below);
#   4. heredoc scripts are syntax-checked with `sh -n`.
#
# The runtime step replaces control_plane_url with a closed loopback port so CI
# makes no outbound request; the static step checks the URL as written.
#
# When an OpenSSL 3 is available it also signs a bundle with
# docs/fleet/sign-control-plane-bundle.sh and proves zcode accepts the
# signature and rejects a tampered copy.
#
# Usage: check_fleet_docs.sh [path/to/zcode]
set -euo pipefail

BIN=${1:-zig-out/bin/zcode}
[ -x "$BIN" ] || { echo "zcode binary not found or not executable: $BIN" >&2; exit 2; }
BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
command -v python3 >/dev/null 2>&1 || { echo "python3 is required to read doctor --json" >&2; exit 2; }

docs_dir=docs/fleet
readiness=docs/enterprise/READINESS.md
[ -d "$docs_dir" ] && [ -f "$readiness" ] || { echo "run from the repository root" >&2; exit 2; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# Checks a run of this harness fails by construction: the managed tier comes
# from ZCODE_MANAGED_CONFIG on a host with nothing deployed, and there is no
# control plane to reach.
allowed_fail="managed_config_override policy_sync managed_settings_sync"

# ------------------------------------------------------------------ extract
for doc in "$docs_dir"/*.md; do
  awk -v out="$work/sets" -v doc="$doc" '
    function open_target(set, rel,   path) {
      path = out "/" set "/" rel
      sub(/\/[^\/]*$/, "", path)
      system("mkdir -p \"" path "\"")
      return out "/" set "/" rel
    }
    /^<!-- fleet-check: [A-Za-z0-9_.-]+ [A-Za-z0-9_.\/-]+ -->$/ {
      set = $3; target = $4; pending = 1; next
    }
    /^```/ {
      if (in_block) { in_block = 0; if (file != "") close(file); file = ""; next }
      if (pending) {
        in_block = 1; pending = 0; heredoc = (target == "heredocs")
        if (!(set in seen)) { seen[set] = 1; from = open_target(set, ".from"); print doc > from; close(from) }
        if (heredoc) file = open_target(set, "script.sh")
        else if (target == "managed-settings.json") file = open_target(set, target)
        else file = open_target(set, "etc/" target)
        next
      }
      next
    }
    in_block && heredoc {
      print > (out "/" set "/script.sh")
      if (match($0, /^cat > "\$[a-z_]+\/[^"]+" <<.EOF.$/)) {
        spec = $3; gsub(/"/, "", spec)
        var = spec; sub(/\/.*/, "", var); rel = spec; sub(/^[^\/]*\//, "", rel)
        doc_file = (var == "$dir") ? open_target(set, "etc/" rel) : open_target(set, rel)
        in_heredoc = 1; next
      }
      if (in_heredoc && $0 == "EOF") { in_heredoc = 0; close(doc_file); next }
      if (in_heredoc) print > doc_file
      next
    }
    in_block { print > file; next }
  ' "$doc"
done

[ -d "$work/sets" ] || { fail "no <!-- fleet-check: ... --> examples found under $docs_dir"; exit 1; }

# The critical keys READINESS.md tells fleets to lock.
# They are the keys of the ```toml block under "## Required baseline", the
# same block the doctor's unit test loads.
critical="$(awk '
  /^## / { on = ($0 == "## Required baseline") }
  on && /^```/ { if (block) exit; block = 1; next }
  on && block { print }
' "$readiness" | sed -nE 's/^([a-z_]+)[[:space:]]*=.*/\1/p' | sort -u)"
[ -n "$critical" ] || fail "could not read the critical-lock list from $readiness"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

run_zcode() {
  local home="$1"
  shift
  env -i PATH="$PATH" TERM=dumb HOME="$home" ZCODE_KEYCHAIN_BACKEND=file ZCODE_NO_UPDATE_CHECK=1 \
    ZCODE_SESSION_KEY=hex:0000000000000000000000000000000000000000000000000000000000000001 \
    ZCODE_MANAGED_CONFIG="$managed" "$BIN" "$@"
}

managed_value() { # key file...
  local key="$1"
  shift
  cat "$@" 2>/dev/null | sed -n "s/^[[:space:]]*$key[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"#]*\)\"\{0,1\}.*/\1/p" | tail -n 1
}

for set_dir in "$work"/sets/*/; do
  set_name="$(basename "$set_dir")"
  etc="$set_dir/etc"
  managed="$etc/managed.toml"
  echo "== $set_name ($(cat "$set_dir/.from" 2>/dev/null || echo "?"))"

  if [ -f "$set_dir/script.sh" ] && ! sh -n "$set_dir/script.sh"; then
    fail "$set_name: the playbook script does not parse (sh -n)"
  fi
  if [ ! -f "$managed" ]; then
    fail "$set_name: no managed.toml example"
    continue
  fi
  managed_files=("$managed")
  if [ -d "$etc/managed.d" ]; then
    while IFS= read -r f; do managed_files+=("$f"); done < <(find "$etc/managed.d" -name '*.toml' | sort)
  fi

  # 1. static
  for key in $critical; do
    if ! grep -qE "^[[:space:]]*$key[[:space:]]*=" "${managed_files[@]}"; then
      fail "$set_name: critical key $key (from $readiness) is not set in its managed files"
    fi
  done
  cp_url="$(managed_value control_plane_url "${managed_files[@]}")"
  allow="$(managed_value egress_allowlist "${managed_files[@]}")"
  if [ -n "$cp_url" ]; then
    host="$(printf '%s' "$cp_url" | sed -E 's#^[a-z]+://##; s#[/:?].*##')"
    covered=0
    IFS=',' read -r -a entries <<<"$allow"
    for e in "${entries[@]}"; do
      e="$(printf '%s' "$e" | tr -d '[:space:]')"
      case "$e" in
        "$host") covered=1 ;;
        "*."*) case "$host" in *"${e#\*}") covered=1 ;; esac ;;
      esac
    done
    [ -z "$allow" ] || [ "$covered" = 1 ] || fail "$set_name: egress_allowlist ($allow) does not cover control_plane_url host $host"
    if grep -qE '^[[:space:]]*control_plane_token[[:space:]]*=' "${managed_files[@]}"; then
      fail "$set_name: control_plane_token is in a world-readable managed file"
    fi
  fi

  # 2. sidecars, the way the playbooks write them, after pointing the control
  # plane at a closed loopback port (see the header).
  if [ -n "$cp_url" ]; then
    for f in "${managed_files[@]}"; do
      sed -i.orig 's#^control_plane_url[[:space:]]*=.*#control_plane_url = "http://127.0.0.1:9"#' "$f" && rm -f "$f.orig"
    done
  fi
  for f in "${managed_files[@]}" "$etc/policy.toml"; do
    if [ -f "$f" ]; then sha256_of "$f" >"$f.sha256"; fi
  done

  # 3. runtime
  home="$work/home-$set_name"
  mkdir -p "$home"
  out="$work/out-$set_name"
  if ! (cd "$home" && run_zcode "$home" config show >"$out.config" 2>"$out.config.err"); then
    fail "$set_name: \`zcode config show\` rejected the managed files: $(grep -v 'warn default' "$out.config.err" | head -3)"
  fi
  if [ -f "$etc/policy.toml" ] && ! (cd "$home" && run_zcode "$home" policy validate >/dev/null 2>"$out.policy.err"); then
    fail "$set_name: \`zcode policy validate\` rejected policy.toml: $(grep -v 'warn default' "$out.policy.err" | head -3)"
  fi
  if [ -f "$set_dir/managed-settings.json" ] &&
    ! (cd "$home" && run_zcode "$home" --settings "$set_dir/managed-settings.json" config show >/dev/null 2>"$out.settings.err"); then
    fail "$set_name: managed-settings.json does not load: $(grep -v 'warn default' "$out.settings.err" | head -3)"
  fi
  (cd "$home" && run_zcode "$home" doctor enterprise --json >"$out.doctor" 2>/dev/null) || true
  if ! report="$(python3 -I - "$out.doctor" "$allowed_fail" "$etc" <<'PY'
import json, os, sys
path, allowed, etc = sys.argv[1], set(sys.argv[2].split()), sys.argv[3]
try:
    checks = json.load(open(path))["checks"]
except Exception as e:
    print(f"doctor enterprise --json did not print JSON ({e})")
    sys.exit(1)
status = {}
for c in checks:
    status.setdefault(c["id"], []).append((c["status"], c["message"]))
problems = []
for cid, results in status.items():
    for st, msg in results:
        if st == "fail" and cid not in allowed:
            problems.append(f"{cid} fails: {msg}")
def need(cid, why):
    got = [st for st, _ in status.get(cid, [])]
    if "pass" not in got:
        problems.append(f"{cid} should pass ({why}); got {got or 'nothing'}")
need("managed_critical_locks", "the playbook claims the READINESS baseline")
need("managed_config_hash", "the sidecar was written as the playbook does")
if os.path.isdir(os.path.join(etc, "managed.d")):
    need("managed_dropin_hash", "drop-in sidecars were written")
if os.path.exists(os.path.join(etc, "policy.toml")):
    need("admin_policy", "policy.toml is deployed")
if os.path.exists(os.path.join(etc, "policy_plugins.json")):
    need("plugin_policy", "policy_plugins.json is deployed")
print("\n".join(problems))
sys.exit(1 if problems else 0)
PY
  )"; then
    while IFS= read -r line; do [ -n "$line" ] && fail "$set_name: $line"; done <<<"$report"
  fi
done

# ------------------------------------------------- signing script round trip
sign_script="$docs_dir/sign-control-plane-bundle.sh"
openssl_bin="${OPENSSL:-openssl}"
if "$openssl_bin" version 2>/dev/null | grep -qE '^OpenSSL ([3-9]|[1-9][0-9])'; then
  echo "== signing round trip ($("$openssl_bin" version))"
  rt="$work/roundtrip"
  mkdir -p "$rt/etc" "$rt/home/.zcode/policy/control-plane"
  pub_line="$(OPENSSL="$openssl_bin" sh "$sign_script" keygen "$rt/key.pem")"
  {
    echo 'control_plane_url = "http://127.0.0.1:9"'
    echo 'control_plane_policy_sync = true'
    echo "$pub_line"
  } >"$rt/etc/managed.toml"
  printf 'blocked_tool = "WebFetch"\n' >"$rt/payload.toml"
  now="$(date +%s)"
  OPENSSL="$openssl_bin" sh "$sign_script" sign policy "$rt/payload.toml" "$now" "$((now + 3600))" "$rt/key.pem" \
    >"$rt/home/.zcode/policy/control-plane/policy-bundle.json"
  managed="$rt/etc/managed.toml"
  if ! (cd "$rt/home" && run_zcode "$rt/home" policy show 2>/dev/null) | grep -q '^blocked_tool = WebFetch$'; then
    fail "a bundle signed by $sign_script was not accepted by zcode"
  fi
  sed -i.orig 's/WebFetch/WebSearch/' "$rt/home/.zcode/policy/control-plane/policy-bundle.json"
  if (cd "$rt/home" && run_zcode "$rt/home" policy show 2>/dev/null) | grep -q '^blocked_tool = '; then
    fail "zcode accepted a tampered signed bundle"
  fi
else
  echo "== signing round trip skipped: no OpenSSL 3 (set OPENSSL=/path/to/openssl)"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures fleet-doc problem(s)." >&2
  exit 1
fi
echo "fleet docs verified: $(ls "$work/sets" | wc -l | tr -d ' ') example set(s) load through $BIN"
