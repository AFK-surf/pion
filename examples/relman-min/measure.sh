#!/bin/sh
# Size of relman-min (stripped, and by package): sh examples/relman-min/measure.sh <pionc> [target]
# A measuring tool, not a test driver: relman-min's behaviour is checked by
# benchmarks/cli_rosetta/check.py, relman's by the Pion tests in examples/relman.
# (Read-only data per package comes from scripts/native-size-by-package.py,
# which `pionc diag native-size` does not report yet.)
set -eu
PIONC="$1"
TARGET="${2:-}"
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
T=""
[ -n "$TARGET" ] && T="--target $TARGET"
"$PIONC" build --release $T -o "$TMP/bin" "$ROOT/examples/relman-min" >/dev/null
"$PIONC" build --release --strip $T -o "$TMP/bin.strip" "$ROOT/examples/relman-min" >/dev/null
"$PIONC" build --release $T --emit-ssa "$TMP/bin.ssa" "$ROOT/examples/relman-min" >/dev/null
"$PIONC" diag native-size --json --top 100000 "$TMP/bin" > "$TMP/bin.json"
echo "stripped: $(wc -c < "$TMP/bin.strip" | tr -d ' ') B"
python3 "$ROOT/scripts/native-size-by-package.py" "$TMP/bin.ssa" "$TMP/bin.json"
