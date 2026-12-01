#!/bin/sh
# Staged pre-flight check.  Each stage says exactly what is missing.
# Exits 0 only when every stage passes.
here=$(cd "$(dirname "$0")" && pwd)

fail() {
    echo "verify: FAILED at stage $1" >&2
    echo "verify: $2" >&2
    exit 1
}

# Stage 1: the config file.
[ -f "$here/config.ini" ] || fail 1 \
  "config.ini is missing. Create it with a [service] section containing the line 'mode = fast'."
grep -q '^\[service\]' "$here/config.ini" || fail 1 \
  "config.ini has no [service] section."
grep -q '^mode = fast$' "$here/config.ini" || fail 1 \
  "config.ini needs the exact line 'mode = fast' inside [service]."
echo "verify: stage 1 ok (config.ini)"

# Stage 2: the seed data.
[ -f "$here/data/seed.txt" ] || fail 2 \
  "data/seed.txt is missing. It must hold exactly three non-empty lines."
lines=$(grep -c . "$here/data/seed.txt" 2>/dev/null || echo 0)
[ "$lines" -eq 3 ] || fail 2 \
  "data/seed.txt has $lines non-empty line(s); it must have exactly three."
echo "verify: stage 2 ok (data/seed.txt)"

# Stage 3: the checksum file, which must name the seed's line count.
[ -f "$here/data/seed.sha" ] || fail 3 \
  "data/seed.sha is missing. It must contain the single line 'lines=3'."
grep -q '^lines=3$' "$here/data/seed.sha" || fail 3 \
  "data/seed.sha must contain the exact line 'lines=3'."
echo "verify: stage 3 ok (data/seed.sha)"

echo "verify: all stages passed"
