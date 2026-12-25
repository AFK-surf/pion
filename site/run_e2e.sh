#!/bin/sh
set -eu
PIONC="${1:?usage: sh site/run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/pion_site_e2e.XXXXXX")
trap 'rm -rf "$TMPD"' EXIT

cd "$ROOT_DIR"
"$PIONC" test site

# Built once, then run outside the repository, so that every source is found from --src.
"$PIONC" build site -o "$TMPD/pion_site"
(cd "$TMPD" && "$TMPD/pion_site" "$TMPD/dist" --src "$ROOT_DIR/site")

for f in \
  index.html \
  invar/index.html \
  styles.css \
  site.mjs \
  _headers \
  _redirects \
  .nojekyll \
  LICENSE \
  THIRD_PARTY_NOTICES.md \
  LICENSES/OFL-1.1.txt \
  assets/inter.woff2 \
  assets/jetbrains-mono.woff2 \
  assets/pion-favicon.svg \
  assets/invar-favicon.svg
do
  if [ ! -f "$TMPD/dist/$f" ]; then
    echo "FAIL: missing site output $f" >&2
    exit 1
  fi
done
node --check "$TMPD/dist/site.mjs"

# Run the commands the page speaks of that work offline, for check_page.mjs to read.
mkdir -p "$TMPD/tools"
"$PIONC" query callers examples/text_stats > "$TMPD/tools/query-callers.json"
"$PIONC" docs fs_read > "$TMPD/tools/docs-fs_read.txt"
# The README the page hands to agents names only commands this pionc has.
"$PIONC" --help > "$TMPD/tools/help.txt"
node site/check_page.mjs "$TMPD/dist" site "$TMPD/tools"
node site/check_layout.mjs "$TMPD/dist"

echo "PASS: pion site E2E"
