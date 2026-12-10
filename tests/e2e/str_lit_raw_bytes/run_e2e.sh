#!/bin/sh
# String literal bytes: `\xHH` is exactly one raw byte and never aliases a
# `U+E080`..`U+E0FF` scalar (`\u{...}`, source text, `#|` raw strings,
# interpolation segments, constants, patterns, `+` folding, `Char`), including
# across the `.pionstub` inlining boundary of a dependency package.
# 4-mode byte-exact output: Native dev/release + Wasm32 dev/release.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

WS="$TMP_DIR/ws"
mkdir -p "$WS/glyphs/src" "$WS/app/src"
printf '[workspace]\nmembers = ["glyphs", "app"]\n' > "$WS/pion.toml"
printf '[package]\nname = "glyphs"\nversion = "0.1.0"\n' > "$WS/glyphs/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nglyphs = { path = "../glyphs" }\n' > "$WS/app/pion.toml"
cp "$HERE/glyphs.pion" "$WS/glyphs/src/lib.pion"
cp "$HERE/main.pion" "$WS/app/src/main.pion"
EXP="$HERE/expected.txt"

check() {
  if ! cmp -s "$EXP" "$2"; then
    echo "FAIL: str_lit_raw_bytes $1 output differs:" >&2
    diff "$EXP" "$2" >&2 || true
    exit 1
  fi
  echo "str_lit_raw_bytes $1 ok"
}

for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG -o "$TMP_DIR/bin_$MODE" "$WS/app"
  "$TMP_DIR/bin_$MODE" > "$TMP_DIR/out_$MODE.txt"
  check "native $MODE" "$TMP_DIR/out_$MODE.txt"
done

if command -v node >/dev/null 2>&1; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/bin_$MODE.wasm" "$WS/app"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/bin_$MODE.wasm" > "$TMP_DIR/wout_$MODE.txt"
    check "wasm32 $MODE" "$TMP_DIR/wout_$MODE.txt"
  done
else
  echo "NOTE: node unavailable; skipping str_lit_raw_bytes wasm32 check"
fi

echo "PASS: str_lit_raw_bytes"
