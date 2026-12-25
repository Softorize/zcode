#!/usr/bin/env bash
# check_workflow_pins.sh - every third-party action is pinned to a commit SHA
# that exists upstream and is the commit its version comment names.
#
# Usage: check_workflow_pins.sh [--online] [dir ...]
#   dirs default to .github/workflows and .github/actions.
#
# Offline rules (always enforced, no network):
#   - `uses: ./...`            local action or reusable workflow: allowed.
#   - `uses: docker://...`     must be pinned by `@sha256:<64 hex>`.
#   - `uses: owner/repo[/path]@<ref>`
#                              <ref> must be a full 40-hex commit SHA, and the
#                              line must carry a `# vX.Y.Z` comment naming the
#                              exact release the SHA is.
#   Anything else -- a tag (`@v4`, `@v4.2.0`), a branch (`@main`, `@develop`),
#   a short SHA, a missing comment -- fails. The previous version of this gate
#   only rejected `@vN`, `@main` and `@master`, so `@v4.2.0` and `@develop`
#   passed, and it never looked a SHA up, which is how release.yml shipped a
#   pin to a softprops/action-gh-release commit that does not exist.
#
# Online rules (--online, or ZCODE_PIN_CHECK_ONLINE=1):
#   - the pinned SHA must exist in that repository
#       GET /repos/<o>/<r>/commits/<sha>     200 = exists, 404/422 = FAIL
#   - the commented tag must resolve to that same SHA
#       GET /repos/<o>/<r>/commits/<tag>     200 = compare, 404/422 = FAIL
#   A lookup that cannot complete (no network, timeout, 5xx, rate limit,
#   rejected token) is reported as a WARNING and skipped, never as a failure:
#   the gate has to be a clear failure for a missing SHA without being flaky
#   when api.github.com is slow. Set GITHUB_TOKEN or GH_TOKEN for the
#   authenticated rate limit.
set -euo pipefail

online="${ZCODE_PIN_CHECK_ONLINE:-0}"
dirs=()
for arg in "$@"; do
  case "$arg" in
    --online) online=1 ;;
    -*) echo "usage: $0 [--online] [dir ...]" >&2; exit 2 ;;
    *) dirs+=("$arg") ;;
  esac
done
if [ "${#dirs[@]}" -eq 0 ]; then
  dirs=(.github/workflows)
  [ -d .github/actions ] && dirs+=(.github/actions)
fi
for d in "${dirs[@]}"; do
  if [ ! -d "$d" ]; then
    echo "workflow directory not found: $d" >&2
    exit 2
  fi
done

failures=0
warnings=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
warn() { echo "WARN: $*" >&2; warnings=$((warnings + 1)); }

# "<file>\t<line>\t<uses value>\t<comment>" for every live `uses:` line
# (tab-separated: a docker:// value contains colons). A line that is itself a
# comment is skipped; quotes around the value are removed.
uses_lines() {
  find "${dirs[@]}" -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | sort -z |
    while IFS= read -r -d '' f; do
      awk -v fn="$f" '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*/ {
          line = $0
          sub(/^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*/, "", line)
          comment = ""
          if (match(line, /[[:space:]]+#/)) {
            comment = substr(line, RSTART + RLENGTH)
            line = substr(line, 1, RSTART - 1)
          }
          gsub(/^["\047]|["\047][[:space:]]*$/, "", line)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", comment)
          printf "%s\t%d\t%s\t%s\n", fn, NR, line, comment
        }
      ' "$f"
    done
}

# Unique "<owner>/<repo> <sha> <tag>" triples for the online pass.
to_resolve=()

while IFS= read -r entry; do
  [ -n "$entry" ] || continue
  IFS=$'\t' read -r file lineno value comment <<<"$entry"
  where="$file:$lineno"

  case "$value" in
    ./*) continue ;;
    docker://*)
      if ! printf '%s\n' "$value" | grep -Eq '@sha256:[0-9a-f]{64}$'; then
        fail "$where: $value is a container image without an @sha256: digest pin."
      fi
      continue
      ;;
  esac

  if ! printf '%s\n' "$value" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(/[^@[:space:]]+)?@[^@[:space:]]+$'; then
    fail "$where: cannot parse 'uses: $value' (expected owner/repo[/path]@<sha>)."
    continue
  fi
  ref="${value##*@}"
  action="${value%@*}"
  repo="$(printf '%s\n' "$action" | cut -d/ -f1-2)"

  if ! printf '%s\n' "$ref" | grep -Eq '^[0-9a-f]{40}$'; then
    fail "$where: $action is pinned to '$ref', which is a tag, branch or short SHA. Pin the full 40-character commit SHA and put the release in a comment: uses: $action@<sha> # vX.Y.Z"
    continue
  fi
  tag="$(printf '%s\n' "$comment" | sed -n 's/^\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*[-.A-Za-z0-9]*\).*/\1/p')"
  if [ -z "$tag" ]; then
    fail "$where: $action@$ref has no '# vX.Y.Z' comment naming the exact release (found: '${comment:-nothing}'). Without it nobody can tell what the SHA is, and the online check cannot confirm it."
    continue
  fi
  triple="$repo $ref $tag"
  seen=0
  for t in "${to_resolve[@]+"${to_resolve[@]}"}"; do
    [ "$t" = "$triple" ] && { seen=1; break; }
  done
  [ "$seen" -eq 1 ] || to_resolve+=("$triple")
done <<EOF
$(uses_lines)
EOF

# --- online pass -----------------------------------------------------------
api_get() { # api_get <path> <body_file> -> prints HTTP status, "000" if unreachable
  local path="$1" body="$2" token="${GITHUB_TOKEN:-${GH_TOKEN:-}}" code
  local auth=()
  [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
  code="$(curl -sS --max-time 20 --retry 2 --retry-delay 2 \
    -o "$body" -w '%{http_code}' \
    -H "Accept: application/vnd.github.sha" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${auth[@]+"${auth[@]}"}" \
    "https://api.github.com$path" 2>/dev/null)" || true
  printf '%s\n' "${code:-000}"
}

if [ "$online" = "1" ]; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  resolved=0
  for triple in "${to_resolve[@]+"${to_resolve[@]}"}"; do
    read -r repo sha tag <<<"$triple"

    code="$(api_get "/repos/$repo/commits/$sha" "$tmp/body")"
    case "$code" in
      200) ;;
      404 | 422)
        fail "$repo@$sha (# $tag) does not exist upstream (HTTP $code). GitHub resolves every 'uses:' before a job starts, so the job that names it can never run. The real $tag is: git ls-remote --tags https://github.com/$repo $tag"
        continue
        ;;
      *)
        warn "could not look up $repo@$sha (HTTP $code); skipped. This is a network or rate-limit problem, not a verdict."
        continue
        ;;
    esac

    code="$(api_get "/repos/$repo/commits/$tag" "$tmp/body")"
    case "$code" in
      200)
        actual="$(tr -d '[:space:]' <"$tmp/body")"
        if [ "$actual" != "$sha" ]; then
          fail "$repo is pinned to $sha with comment '# $tag', but $tag is $actual upstream. Fix the comment or the pin so they name the same release."
        else
          resolved=$((resolved + 1))
        fi
        ;;
      404 | 422)
        fail "$repo has no tag $tag (HTTP $code), so the comment on its pin $sha names a release that does not exist."
        ;;
      *)
        warn "could not resolve $repo tag $tag (HTTP $code); skipped."
        ;;
    esac
  done
  summary="online: $resolved of ${#to_resolve[@]} pins confirmed upstream"
  [ "$warnings" -gt 0 ] && summary="$summary; $warnings lookup(s) skipped, see WARN lines"
  echo "$summary"
fi

if [ "$failures" -gt 0 ]; then
  echo "" >&2
  echo "$failures workflow pin problem(s)." >&2
  exit 1
fi

echo "workflow action pins verified (${#to_resolve[@]} third-party pins$([ "$online" = "1" ] && echo ", online" || echo ", offline only"))"
