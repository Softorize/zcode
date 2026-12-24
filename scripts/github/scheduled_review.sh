#!/usr/bin/env bash
# scheduled_review.sh - the weekday review of recent commits, in two halves.
#
# Usage:
#   scheduled_review.sh run <outdir>    MODEL job: picks the range of commits
#                                       since ZCODE_SCHEDULED_REVIEW_SINCE
#                                       (default "1 day ago"), reviews it with
#                                       read-only tools and no GitHub token,
#                                       and writes <outdir>/review.md and
#                                       <outdir>/range.txt. No commits in the
#                                       window -> no files, exit 0. A failed
#                                       model call (missing or rejected key,
#                                       wrong model) fails the job.
#   scheduled_review.sh post <outdir>   POST job: needs GH_TOKEN, runs no
#                                       model; updates the ONE open issue
#                                       titled "zcode scheduled review",
#                                       creating it only if none is open.
#
# This used to review `working` -- the uncommitted changes of a fresh CI
# checkout, i.e. nothing -- with the default model (an Anthropic model id) sent
# to the OpenAI provider, and `zcode review` exited 0 when that failed, so the
# workflow opened a new issue of error text every weekday.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT_DIR}"
# shellcheck source=scripts/github/bot_common.sh
source "${ROOT_DIR}/scripts/github/bot_common.sh"

MODE="${1:-}"
OUTDIR="${2:-}"
if [[ "${MODE}" != "run" && "${MODE}" != "post" ]] || [[ -z "${OUTDIR}" ]]; then
  echo "usage: $0 run|post <outdir>" >&2
  exit 2
fi

ROLLING_TITLE="zcode scheduled review"

if [[ "${MODE}" == "post" ]]; then
  file="${OUTDIR}/review.md"
  if [[ ! -s "${file}" ]]; then
    echo "No review in ${file}; nothing to post."
    exit 0
  fi
  truncate_for_github "${file}"
  range="$(cat "${OUTDIR}/range.txt" 2>/dev/null || echo "unknown range")"
  body="## zcode scheduled review"$'\n\n'"Range: \`${range}\` (updated $(date -u +%Y-%m-%d))"$'\n\n'"$(cat "${file}")"
  : "${GH_TOKEN:?GH_TOKEN is required to post}"
  repo="${GITHUB_REPOSITORY:?}"
  existing="$(gh api --paginate "repos/${repo}/issues?state=open&creator=github-actions%5Bbot%5D&per_page=100" \
    --jq ".[] | select(.pull_request == null) | select(.title == \"${ROLLING_TITLE}\") | .number" | sed -n '1p')"
  if [[ -n "${existing}" ]]; then
    gh api --method PATCH "repos/${repo}/issues/${existing}" -f body="${body}" >/dev/null
    echo "Updated #${existing}"
  else
    gh api --method POST "repos/${repo}/issues" -f title="${ROLLING_TITLE}" -f body="${body}" >/dev/null
    echo "Opened the rolling '${ROLLING_TITLE}' issue"
  fi
  exit 0
fi

BIN="${ZCODE_BIN:-./zig-out/bin/zcode}"
SINCE="${ZCODE_SCHEDULED_REVIEW_SINCE:-1 day ago}"

head_sha="$(git rev-parse HEAD)"
base_sha="$(git rev-list -1 --before="${SINCE}" HEAD || true)"
if [[ -z "${base_sha}" ]]; then
  # The whole history is inside the window: review from the root.
  base_sha="$(git rev-list --max-parents=0 HEAD | tail -n 1)"
fi
if [[ "${base_sha}" == "${head_sha}" ]]; then
  echo "No commits since ${SINCE}; nothing to review."
  exit 0
fi
range="${base_sha:0:12}..${head_sha:0:12}"

if [[ ! -x "${BIN}" ]]; then
  zig build -Doptimize=ReleaseSafe
fi

mkdir -p "${OUTDIR}"
zcode_bot_cmd "${BIN}"
# `review branch <base>` reviews HEAD against <base>: exactly the new commits.
response="$(zcode_model "${BOT_CMD[@]}" review branch "${base_sha}" </dev/null)"
require_model_output "${response}"
printf '%s\n' "${response}" >"${OUTDIR}/review.md"
printf '%s\n' "${range}" >"${OUTDIR}/range.txt"
echo "Wrote ${OUTDIR}/review.md for ${range}"
