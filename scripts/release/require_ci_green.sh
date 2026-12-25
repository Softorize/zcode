#!/usr/bin/env bash
# require_ci_green.sh - refuse to release a commit whose required checks did
# not all pass.
#
# "Protect main" has no required status checks, and the release workflow ran
# no tests, so a tag on a commit with red CI produced a signed release every
# verifier accepts. This asks the Checks API about the exact tagged commit.
#
# Usage: require_ci_green.sh <owner/repo> <sha>
#   Required check names: one per line in $ZCODE_RELEASE_REQUIRED_CHECKS_FILE
#   (default scripts/release/required_checks.txt). For each name, the most
#   recent check run reported by GitHub Actions for <sha> must have completed
#   with conclusion "success". A missing check fails too: CI that never ran on
#   the commit is not CI that passed.
#   Needs GH_TOKEN with `checks: read`.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: $0 <owner/repo> <sha>" >&2; exit 2; }
repo="$1"
sha="$2"
list="${ZCODE_RELEASE_REQUIRED_CHECKS_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/required_checks.txt}"
[ -f "$list" ] || { echo "required checks list not found: $list" >&2; exit 2; }

runs="$(gh api --paginate "repos/$repo/commits/$sha/check-runs?per_page=100" \
  --jq '.check_runs[] | select(.app.slug == "github-actions") | [.id, .name, .status, (.conclusion // "")] | @tsv')" || {
  echo "FAIL: could not read check runs for $sha from $repo. Refusing to release on unknown CI state." >&2
  exit 1
}

failures=0
while IFS= read -r name; do
  case "$name" in '' | '#'*) continue ;; esac
  latest="$(printf '%s\n' "$runs" | awk -F '\t' -v n="$name" '$2 == n && $1 > best { best = $1; line = $0 } END { print line }')"
  if [ -z "$latest" ]; then
    echo "FAIL: required check '$name' never ran on $sha." >&2
    failures=$((failures + 1))
    continue
  fi
  status="$(printf '%s\n' "$latest" | cut -f3)"
  conclusion="$(printf '%s\n' "$latest" | cut -f4)"
  if [ "$status" != "completed" ] || [ "$conclusion" != "success" ]; then
    echo "FAIL: required check '$name' on $sha is $status/${conclusion:-none}." >&2
    failures=$((failures + 1))
  else
    echo "ok: $name"
  fi
done <"$list"

if [ "$failures" -gt 0 ]; then
  echo "" >&2
  echo "$failures required check(s) not green on $sha. Tag a commit whose CI passed." >&2
  exit 1
fi
echo "all required checks passed on $sha"
