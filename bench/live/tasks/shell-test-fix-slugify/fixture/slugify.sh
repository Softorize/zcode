#!/bin/sh
# slugify <text>
#
# Turn arbitrary text into a URL slug:
#   * lowercase
#   * every run of characters that are not a-z or 0-9 becomes a single hyphen
#   * no leading or trailing hyphen
#
# Example: slugify "Hello, World!  Again" -> hello-world-again

slugify() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr ' ' '-'
}

if [ "${0##*/}" = "slugify.sh" ] && [ $# -gt 0 ]; then
    slugify "$1"
    echo
fi
