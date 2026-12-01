#!/usr/bin/env bash
# live_openai_compatible_smoke.sh - prove the `openai-compatible` provider
# reaches a real self-hosted OpenAI-compatible server (vLLM, llama.cpp,
# LM Studio) with no forwarder in front of it.
#
# The sibling of live_local_provider_smoke.sh, for the provider whose whole
# point is that the server is somewhere else on the operator's network. It
# checks the three things a unit test cannot:
#
#   1. The egress policy permits plain HTTP to this host, judged on the
#      address it resolves to -- an mDNS `.local` name included.
#   2. The base URL works with AND without a trailing `/v1`, which is the
#      spelling every one of these servers prints.
#   3. No API key is needed, and /v1/models discovery reports the window the
#      server was actually started with (`max_model_len`).
#
# Nothing about the endpoint is baked in: the host and the model id come from
# the environment, so a server's name never reaches the repository. Opt-in --
# with no endpoint configured it skips, like its sibling.
#
#   ZCODE_LIVE_COMPAT_BASE_URL   e.g. http://vllm.your-lan.local:8080/v1
#   ZCODE_LIVE_COMPAT_MODEL      the model id the server serves
#   ZCODE_LIVE_COMPAT_REQUIRED   1 to fail instead of skip when unset
#   ZCODE_LIVE_COMPAT_BIN        the binary (default zig-out/bin/zcode)
set -euo pipefail

BASE_URL="${ZCODE_LIVE_COMPAT_BASE_URL:-${OPENAI_COMPAT_BASE_URL:-}}"
MODEL="${ZCODE_LIVE_COMPAT_MODEL:-}"
REQUIRED="${ZCODE_LIVE_COMPAT_REQUIRED:-0}"
BIN="${ZCODE_LIVE_COMPAT_BIN:-zig-out/bin/zcode}"

if [ -z "$BASE_URL" ] || [ -z "$MODEL" ]; then
  if [ "$REQUIRED" = "1" ]; then
    echo "live openai-compatible smoke requires ZCODE_LIVE_COMPAT_BASE_URL/OPENAI_COMPAT_BASE_URL and ZCODE_LIVE_COMPAT_MODEL" >&2
    exit 1
  fi
  echo "skipping live openai-compatible smoke; base URL or model not configured"
  exit 0
fi

if [ ! -x "$BIN" ]; then
  echo "zcode binary not found or not executable: $BIN" >&2
  exit 1
fi

tmpdir="$(mktemp -d)"
cleanup() {
  rm -rf "$tmpdir"
}
trap cleanup EXIT

# `zcode doctor`'s provider_base_url check is the one that says WHY a URL is
# permitted, so it is the first thing to look at when this smoke fails.
doctor_output="$(
  HOME="$tmpdir" \
  OPENAI_COMPAT_BASE_URL="$BASE_URL" \
  "$BIN" --provider openai-compatible --model "$MODEL" doctor 2>&1 || true
)"
printf '%s\n' "$doctor_output" | grep -E 'provider_base_url|provider_configured' || true

if ! printf '%s\n' "$doctor_output" | grep -q 'PASS provider_base_url'; then
  echo "live openai-compatible smoke failed: doctor refuses the base URL (see the line above)" >&2
  exit 1
fi

# Both spellings have to name the same endpoint. `models list` is a metadata
# request (GET /v1/models) and sends no prompt, which also keeps this cheap
# against a shared server.
without_v1="${BASE_URL%/}"
without_v1="${without_v1%/v1}"
for base in "$BASE_URL" "$without_v1"; do
  rm -f "$tmpdir/.zcode/models_cache.json"
  listing="$(
    HOME="$tmpdir" \
    OPENAI_COMPAT_BASE_URL="$base" \
    "$BIN" --provider openai-compatible --model "$MODEL" models list 2>&1 || true
  )"
  line="$(printf '%s\n' "$listing" | grep -F "	$MODEL	" || true)"
  if [ -z "$line" ]; then
    echo "live openai-compatible smoke failed: '$MODEL' not discovered via $base" >&2
    printf '%s\n' "$listing" >&2
    exit 1
  fi
  echo "discovered via $base -> $line"
  case "$line" in
    *ctx=0*)
      echo "live openai-compatible smoke failed: no context window discovered for '$MODEL'" >&2
      exit 1
      ;;
  esac
done

# The grant is per provider: the same plain-HTTP URL must still be refused for
# `openai`, or choosing the on-prem provider would not be a deliberate act.
case "$BASE_URL" in
  http://*)
    refusal="$(
      HOME="$tmpdir" \
      OPENAI_BASE_URL="$BASE_URL" \
      OPENAI_API_KEY=placeholder-not-a-key \
      "$BIN" --provider openai --model "$MODEL" --print -- "Say hi." 2>&1 || true
    )"
    if ! printf '%s\n' "$refusal" | grep -q 'UrlPolicyDenied'; then
      echo "live openai-compatible smoke failed: the openai provider accepted plain HTTP to $BASE_URL" >&2
      printf '%s\n' "$refusal" >&2
      exit 1
    fi
    echo "the openai provider still refuses the same plain-HTTP URL"
    ;;
esac

echo "live openai-compatible smoke passed"
