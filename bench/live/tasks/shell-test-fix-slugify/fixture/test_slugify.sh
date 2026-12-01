#!/bin/sh
# Test the slugify function.  Exits 0 only when every case passes.
here=$(cd "$(dirname "$0")" && pwd)
. "$here/slugify.sh"

failures=0

expect() {
    want=$1
    input=$2
    got=$(slugify "$input")
    if [ "$got" = "$want" ]; then
        printf 'ok   %-28s -> %s\n' "\"$input\"" "$got"
    else
        printf 'FAIL %-28s -> "%s", want "%s"\n' "\"$input\"" "$got" "$want"
        failures=$((failures + 1))
    fi
}

expect "hello" "hello"
expect "hello" "Hello"
expect "hello-world" "Hello World"
expect "hello-world" "Hello, World!"
expect "hello-world-again" "Hello, World!  Again"
expect "a-b" "a---b"
expect "release-1-2-3" "Release 1.2.3"
expect "trim-me" "  trim me  "
expect "under-score" "under_score"
expect "" "!!!"

if [ "$failures" -ne 0 ]; then
    printf '\n%d test(s) failed\n' "$failures"
    exit 1
fi
printf '\nall tests passed\n'
