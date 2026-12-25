#!/usr/bin/env bash
# release_gate.sh - decide whether a pushed tag may become a release.
#
# The release workflow used to publish a signed, attested release for ANY
# `v*` tag on ANY commit: `vfoo` and `v1.0` would ship (and then compare
# lexicographically in the updater), `v1.0.0-rc.1` would become "latest" and
# move every self-updating user onto it, a tag that disagreed with
# build.zig.zon still shipped, and an unmerged branch carrying its own
# release.yml could be tagged. This runs first; every other release job needs
# it.
#
# Usage: release_gate.sh <tag> <sha> [--dry-run]
#
# Checks, in order:
#   1. <tag> is vMAJOR.MINOR.PATCH, optionally -alpha.N / -beta.N / -rc.N,
#      with no leading zeros and nothing else.
#   2. <tag> without the v equals `.version` in build.zig.zon at this checkout.
#   3. (not --dry-run) the checkout is <sha>, and <sha> is an ancestor of
#      main ($ZCODE_RELEASE_MAIN_REF, default refs/remotes/origin/main), i.e.
#      the commit was merged before it was tagged.
#
# Prints, and appends to $GITHUB_OUTPUT when set:
#   version=<X.Y.Z[-pre]>  prerelease=<true|false>  make_latest=<true|false>
# A pre-release is published as a pre-release and never as "latest", which is
# what `zcode update` and install.sh follow.
set -euo pipefail

usage() { echo "usage: $0 <tag> <sha> [--dry-run]" >&2; exit 2; }
[ "$#" -ge 2 ] || usage
tag="$1"
sha="$2"
dry_run=0
[ "${3:-}" = "--dry-run" ] && dry_run=1

manifest="${ZCODE_RELEASE_MANIFEST:-build.zig.zon}"
main_ref="${ZCODE_RELEASE_MAIN_REF:-refs/remotes/origin/main}"

die() {
  echo "release gate: $*" >&2
  exit 1
}

num='(0|[1-9][0-9]*)'
if ! printf '%s\n' "$tag" | grep -Eq "^v$num\.$num\.$num(-(alpha|beta|rc)\.$num)?\$"; then
  die "tag '$tag' is not vMAJOR.MINOR.PATCH (optionally -alpha.N, -beta.N or -rc.N). Delete it and tag the release version."
fi
version="${tag#v}"

[ -f "$manifest" ] || die "cannot read $manifest"
declared="$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest" | sed -n '1p')"
[ -n "$declared" ] || die "no .version in $manifest"
if [ "$declared" != "$version" ]; then
  die "tag $tag does not match $manifest .version = \"$declared\". Bump the manifest (or fix the tag) so the shipped binary reports the version it is released as."
fi

if [ "$dry_run" -eq 0 ]; then
  head="$(git rev-parse HEAD 2>/dev/null)" || die "not a git checkout"
  [ "$head" = "$sha" ] || die "checkout is $head, not the tagged commit $sha"
  git rev-parse --verify --quiet "$main_ref^{commit}" >/dev/null ||
    die "$main_ref is not available; fetch main with full history (actions/checkout fetch-depth: 0)"
  if ! git merge-base --is-ancestor "$sha" "$main_ref"; then
    die "$sha is not on main ($main_ref). Only merged commits are released: merge the change, then tag the merge commit."
  fi
fi

case "$version" in
  *-*) prerelease=true; make_latest=false ;;
  *) prerelease=false; make_latest=true ;;
esac

{
  echo "version=$version"
  echo "prerelease=$prerelease"
  echo "make_latest=$make_latest"
} | tee -a "${GITHUB_OUTPUT:-/dev/null}"
echo "release gate passed for $tag ($sha)$([ "$dry_run" -eq 1 ] && echo ', dry run: ancestry not checked')" >&2
