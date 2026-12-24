#!/usr/bin/env bash
# review_pr.sh - review the current branch against its base with read-only
# tools and no GitHub token (see bot_common.sh). Prints the review; exits
# non-zero when the model call fails, so a caller never posts error text.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT_DIR}"
# shellcheck source=scripts/github/bot_common.sh
source "${ROOT_DIR}/scripts/github/bot_common.sh"

BIN="${ZCODE_BIN:-./zig-out/bin/zcode}"
BASE="${ZCODE_GITHUB_BASE:-${GITHUB_BASE_REF:-main}}"

if [[ ! -x "${BIN}" ]]; then
  zig build -Doptimize=ReleaseSafe
fi

zcode_bot_cmd "${BIN}"
response="$(zcode_model "${BOT_CMD[@]}" review branch "${BASE}" </dev/null)"
require_model_output "${response}"
printf '%s\n' "${response}"
