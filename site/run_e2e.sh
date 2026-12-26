#!/bin/sh
set -eu
PIONC="${1:?usage: sh site/run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/pion_site_e2e.XXXXXX")
trap 'rm -rf "$TMPD"' EXIT

cd "$ROOT_DIR"
"$PIONC" test site

# The code the page shows compiles, but for the race, and what the page says the compiler answered is what it answers.
mkdir -p "$TMPD/code"
cp site/data/code/*.pion "$TMPD/code/"
printf '[package]\nname = "json_sample"\nversion = "0.1.0"\n\n[dependencies]\njson = { path = "%s/std/json" }\n' "$ROOT_DIR" > "$TMPD/code/pion.toml"
for f in match errors threads json clamp; do
  mkdir "$TMPD/code/$f"
  mv "$TMPD/code/$f.pion" "$TMPD/code/$f/main.pion"
  cp "$TMPD/code/pion.toml" "$TMPD/code/$f/pion.toml"
  "$PIONC" check "$TMPD/code/$f" > "$TMPD/code/$f.said" || { echo "FAIL: site/data/code/$f.pion does not compile" >&2; cat "$TMPD/code/$f.said" >&2; exit 1; }
done
rm "$TMPD/code/pion.toml"
if (cd "$TMPD/code" && "$PIONC" check --json race.pion > race.said); then echo "FAIL: site/data/code/race.pion compiles" >&2; exit 1; fi
(cd "$TMPD/code" && "$PIONC" extract-lean "$ROOT_DIR/site/data/code/clamp.pion" --out lean > /dev/null)
node -e '
const fs = require("fs"), [said, page, lean, def] = process.argv.slice(1).map((f) => fs.readFileSync(f, "utf8"));
const d = JSON.parse(said).diagnostics;
if (d.length !== 1 || JSON.stringify(d[0]) !== JSON.stringify(JSON.parse(page))) { console.error("FAIL: site/data/code/race.json is not what pionc check --json says: " + said); process.exit(1); }
if (!lean.includes(def.trim())) { console.error("FAIL: site/data/code/clamp.lean is not what pionc extract-lean writes:\n" + lean); process.exit(1); }
' "$TMPD/code/race.said" site/data/code/race.json "$TMPD/code/lean/Clamp/Funs.lean" site/data/code/clamp.lean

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
  assets/invar-favicon.svg \
  assets/pion-icon.png \
  assets/invar-icon.png \
  favicon.ico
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
