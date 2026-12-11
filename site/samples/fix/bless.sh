#!/bin/sh
# Regenerates check.json and fixed/ from broken/ with the given pionc, after a deliberate change
# to the sample or to the compiler's diagnostics. site/run_e2e.sh fails until this is run.
set -eu
PIONC="${1:?usage: sh site/samples/fix/bless.sh <pionc>}"
DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pion_fix_bless.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
cp -R "$DIR/broken/." "$TMP/"
(cd "$TMP" && "$PIONC" check --json src/main.pion > "$DIR/check.json") || true
(cd "$TMP" && "$PIONC" check --fix src/main.pion >/dev/null)
mkdir -p "$DIR/fixed/src"
cp "$DIR/broken/pion.toml" "$DIR/fixed/pion.toml"
cp "$TMP/src/main.pion" "$DIR/fixed/src/main.pion"
"$PIONC" check "$DIR/fixed" >/dev/null
echo "blessed: $DIR/check.json and $DIR/fixed/src/main.pion"
