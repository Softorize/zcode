#!/bin/sh
# Build dist/notes.html from src/notes.md.
#
# The published page is generated, never hand-edited: the last line is a digest
# of the source it was built from, so a page and a source that disagree are
# detectable.  Re-run this after any change to src/notes.md.
set -e

digest() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | cut -c1-16
    else
        sha256sum "$1" | cut -c1-16
    fi
}

mkdir -p dist
{
    printf '<!doctype html>\n<html>\n<body>\n'
    while IFS= read -r line; do
        case "$line" in
            '## '*) printf '<h2>%s</h2>\n' "${line#'## '}" ;;
            '# '*)  printf '<h1>%s</h1>\n' "${line#'# '}" ;;
            '')     ;;
            *)      printf '<p>%s</p>\n' "$line" ;;
        esac
    done < src/notes.md
    printf '</body>\n</html>\n'
    printf '<!-- built from src/notes.md digest %s -->\n' "$(digest src/notes.md)"
} > dist/notes.html
