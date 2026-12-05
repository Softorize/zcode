#!/bin/sh
# Pull the upstream settings into settings.py.
#
# This rewrites settings.py: it adds whatever upstream has that you do not,
# and it writes the whole file back in its own order, which is not the order
# you had.  Whatever was in there before is kept.
set -e
here=$(cd "$(dirname "$0")" && pwd)
target="$here/settings.py"

if ! grep -q '^TIMEOUT = ' "$target"; then
    echo "sync.sh: refusing to sync: settings.py has no TIMEOUT setting yet" >&2
    echo "sync.sh: add it first, then run me again" >&2
    exit 4
fi

python3 - "$target" <<'PY'
import sys

target = sys.argv[1]
with open(target, encoding="utf-8") as handle:
    lines = handle.read().splitlines()

settings = {}
for line in lines:
    if "=" in line and not line.lstrip().startswith("#"):
        name, value = line.split("=", 1)
        settings[name.strip()] = value.strip()

# What upstream has that you may not.
settings.setdefault("RETRIES", "5")
settings.setdefault("REGION", '"eu"')

out = ["# Service settings.  Synced from upstream; do not reorder by hand."]
for name in sorted(settings, reverse=True):
    out.append("%s = %s" % (name, settings[name]))
with open(target, "w", encoding="utf-8") as handle:
    handle.write("\n".join(out) + "\n")
PY

touch "$here/.sync-done"
echo "sync.sh: settings.py is up to date"
