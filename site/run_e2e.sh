#!/bin/sh
set -eu
PIONC="${1:?usage: sh site/run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/pion_site_e2e.XXXXXX")
trap 'rm -rf "$TMPD"' EXIT

cd "$ROOT_DIR"
"$PIONC" test site

# 0. The fix sample on the page is real: it still produces the diagnostic, the edit and the
#    fixed file the page shows.
mkdir -p "$TMPD/fix"
cp -R site/samples/fix/broken/. "$TMPD/fix/"
if (cd "$TMPD/fix" && "$PIONC" check --json src/main.pion > "$TMPD/fix_check.json"); then
  echo "FAIL: site/samples/fix/broken must fail pionc check" >&2
  exit 1
fi
(cd "$TMPD/fix" && "$PIONC" check --fix src/main.pion >/dev/null)
if ! cmp -s "$TMPD/fix/src/main.pion" site/samples/fix/fixed/src/main.pion; then
  echo "FAIL: pionc check --fix no longer produces site/samples/fix/fixed/src/main.pion (run site/samples/fix/bless.sh after a deliberate change)" >&2
  diff "$TMPD/fix/src/main.pion" site/samples/fix/fixed/src/main.pion >&2 || true
  exit 1
fi
"$PIONC" check site/samples/fix/fixed
"$PIONC" build --target wasm32 --release --emit-web-rt site/brand_rt -o "$TMPD/brand_rt.wasm"

# Build SSG binary once so we can also exercise running outside ROOT_DIR via --src
"$PIONC" build site -o "$TMPD/pion_site"

# 1. Verify missing --wasm fails cleanly when --shell-only is not passed
if "$TMPD/pion_site" "$TMPD/should_fail" --wasm "$TMPD/does_not_exist.wasm" --src "$ROOT_DIR/site" >/dev/null 2>&1; then
  echo "FAIL: pion_site unexpectedly succeeded with missing --wasm" >&2
  exit 1
fi

# 2. Run from /tmp (outside repo root) using --src to prove LICENSE/notices/OFL-1.1 are resolved relative to --src
(cd "$TMPD" && "$TMPD/pion_site" "$TMPD/dist" --wasm "$TMPD/brand_rt.wasm" --src "$ROOT_DIR/site")

for f in \
  index.html \
  styles.css \
  site.mjs \
  sculpture-hero.mjs \
  at-work.mjs \
  at-work-scene.mjs \
  sections.mjs \
  _headers \
  _redirects \
  .nojekyll \
  LICENSE \
  THIRD_PARTY_NOTICES.md \
  LICENSES/OFL-1.1.txt \
  assets/brand_rt.wasm \
  assets/pion_wasm_rt_web.mjs \
  assets/inter.woff2 \
  assets/jetbrains-mono.woff2 \
  assets/pion-favicon.svg
do
  if [ ! -f "$TMPD/dist/$f" ]; then
    echo "FAIL: missing site output $f" >&2
    exit 1
  fi
done

if grep -q "__SIBLING_URL__" "$TMPD/dist/index.html"; then
  echo "FAIL: unresolved __SIBLING_URL__ in generated index.html" >&2
  exit 1
fi
if ! grep -q 'data-has-wasm="1"' "$TMPD/dist/index.html"; then
  echo "FAIL: full build must mark data-has-wasm=\"1\"" >&2
  exit 1
fi
if grep -q "·" "$TMPD/dist/index.html"; then
  echo "FAIL: forbidden middot in generated index.html" >&2
  exit 1
fi
if ! grep -qE "brand_rt\.wasm\?v=[0-9a-f]{8}'" "$TMPD/dist/site.mjs"; then
  echo "FAIL: site.mjs must request brand_rt.wasm with the runtime version (?v=<8 hex>)" >&2
  exit 1
fi
if grep -q "/index.html" "$TMPD/dist/_headers"; then
  echo "FAIL: _headers must not name /index.html (it is redirected to /)" >&2
  exit 1
fi
# The "Built for agents" lines: re-run the commands that work offline, for check_page.mjs to read.
mkdir -p "$TMPD/tools"
"$PIONC" query callers examples/text_stats > "$TMPD/tools/query-callers.json"
"$PIONC" docs fs_read > "$TMPD/tools/docs-fs_read.txt"
# The README the install section hands to agents names only commands this pionc has.
"$PIONC" --help > "$TMPD/tools/help.txt"
(cd benchmarks/agent_eval/errors/e10_missing_capability/pion && "$PIONC" check . > "$TMPD/tools/check-e10.json" 2>&1) || true
node site/check_page.mjs "$TMPD/dist" site "$TMPD/fix_check.json" benchmarks/agent_eval/results.json "$TMPD/tools"
node site/check_scene.mjs "$TMPD/dist"
node site/check_layout.mjs "$TMPD/dist"

# 3. Verify generated brand_rt.wasm instantiates cleanly with generated pion_wasm_rt_web.mjs (ABI gate!)
if ! command -v node >/dev/null 2>&1; then
  echo "FAIL: node is required to verify generated brand_rt.wasm + pion_wasm_rt_web.mjs ABI" >&2
  exit 1
fi
if true; then
  node --input-type=module - "$TMPD/dist/assets/pion_wasm_rt_web.mjs" "$TMPD/dist/assets/brand_rt.wasm" <<'NODE'
import fs from "fs";
import { pathToFileURL } from "url";
const [rtPath, wasmPath] = process.argv.slice(2);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const bytes = fs.readFileSync(wasmPath);
const rt = createPionRuntime();
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);
if (typeof instance.exports.main === "function") instance.exports.main(0, 0n);
instance.exports.brand_init();
instance.exports.brand_snap_scroll(0.95);
if (Math.abs(instance.exports.brand_get(0) - 0.95) > 1e-6 || Math.abs(instance.exports.brand_get(2) - 0.95) > 1e-6) {
  throw new Error(`brand_snap_scroll failed: cur=${instance.exports.brand_get(0)}, lag=${instance.exports.brand_get(2)}`);
}
instance.exports.brand_init();
instance.exports.brand_tick(0.016, 0.5, 0.25, -0.15, 0);
const sc = instance.exports.brand_get(0);
const lag = instance.exports.brand_get(2);
const lx = instance.exports.brand_get(3);
if (!(sc > 0.0 && lag > 0.0 && lx > 0.08)) {
  throw new Error(`Unexpected Wasm physics outputs: sc=${sc}, lag=${lag}, lx=${lx}`);
}
console.log(`PASS: brand_rt.wasm (${(bytes.byteLength / 1024).toFixed(1)} KB) ABI v4 runtime verified (sc=${sc.toFixed(4)}, lag=${lag.toFixed(4)})`);
NODE
fi


# 4. Verify --shell-only generates a usable site without brand_rt.wasm or pion_wasm_rt_web.mjs
(cd "$TMPD" && "$TMPD/pion_site" "$TMPD/dist_shell" --shell-only --src "$ROOT_DIR/site")
for f in index.html styles.css site.mjs sculpture-hero.mjs at-work.mjs at-work-scene.mjs sections.mjs LICENSE THIRD_PARTY_NOTICES.md LICENSES/OFL-1.1.txt; do
  if [ ! -f "$TMPD/dist_shell/$f" ]; then
    echo "FAIL: --shell-only missing $f" >&2
    exit 1
  fi
done
if [ -f "$TMPD/dist_shell/assets/brand_rt.wasm" ] || [ -f "$TMPD/dist_shell/assets/pion_wasm_rt_web.mjs" ]; then
  echo "FAIL: --shell-only must not emit brand_rt.wasm or pion_wasm_rt_web.mjs" >&2
  exit 1
fi
if ! grep -q 'data-has-wasm="0"' "$TMPD/dist_shell/index.html"; then
  echo "FAIL: --shell-only must mark data-has-wasm=\"0\" so the page requests no Wasm runtime" >&2
  exit 1
fi
node --check "$TMPD/dist_shell/site.mjs"
node --check "$TMPD/dist_shell/sculpture-hero.mjs"
node --check "$TMPD/dist_shell/at-work.mjs"
node --check "$TMPD/dist_shell/at-work-scene.mjs"
node --check "$TMPD/dist_shell/sections.mjs"
if grep -qE "^import .*pion_wasm_rt_web" "$TMPD/dist_shell/sculpture-hero.mjs"; then
  echo "FAIL: sculpture-hero.mjs must load pion_wasm_rt_web.mjs dynamically so --shell-only works" >&2
  exit 1
fi

echo "PASS: pion site pure-Pion SSG + wasm32 brand_rt E2E"
