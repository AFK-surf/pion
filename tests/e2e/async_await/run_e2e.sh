#!/bin/sh
# `async fn`, async closures, `.await`, `async k`, `#try` (SPEC.md §3.8):
#   app      control flow; the same text whether waits answer at once, later or mixed.
#   handles  a named `Strong` is alive to the end of its block, and gone soon after it.
#   now      answers given inside the call, in what order things run, and cycles through
#            a callback kept by an object the waiting function holds.
#   loops    20,000 rounds, left by `break` / `continue` of both loops, 1 MB stack.
#   deep     functions that end by calling themselves stay loops (`--release` only).
#   owned    `move` parameters around waits, and a `Scope` between two of them.
#   places   fields, elements and variables given to `mut` parameters around waits.
#   raw      addresses taken from named values and read after waits.
#   keep_app gives closures and `dyn` values that hide a `Strong` to keep_lib, a package
#            without handles: they live to the end of their block there too.
#   gen_app  the same through generics of gen_lib, by way of gen_mid, both without handles: an
#            instance for a type that may hide one shares no code with the others.
#   auser    awaits what alib declares, through its interface.
#   order    constants that read one declared after them, in callbacks and after waits.
#   spots_app  runs the generics of spots_lib, which wait in every place an expression can be.
# The last two and gen_app are also built again after an edit of each of their packages, with the
# cache of the first build: the others are then read from their interfaces, and the program
# has to be the one an empty cache gives (its SSA: a linked file differs by its path on macOS).
#   twice    a callback answered twice stops with the `.await`'s place (not in `--release`).
# Native dev / `--release`, Wasm32 dev / `--release`, a 1 MB stack, and ASan + LSan
# (nothing leaks, nothing is used after it is freed).
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/async_await"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
e2e_seed_ccver "$PION_CACHE_DIR"

fail() {
  echo "FAIL: async_await $*" >&2
  exit 1
}
check_out() {
  if ! cmp -s "$DIR/$1/expected.txt" "$3"; then
    diff -u "$DIR/$1/expected.txt" "$3" >&2 || :
    fail "$1 $2 output mismatch"
  fi
  echo "async_await $1 $2 ok"
}

CC_BIN="${CC:-cc}"
ASAN_LIB="${PION_ASAN_RT_LIB:-}"
if [ -z "$ASAN_LIB" ] || [ ! -f "$ASAN_LIB" ]; then
  ASAN_LIB="$TMP_DIR/libpionrt_asan.a"
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$ASAN_LIB" || ASAN_LIB=""
fi
[ -n "$ASAN_LIB" ] || echo "NOTE: cc -fsanitize=address unavailable; skipping async_await ASan checks"
# Generated code is not instrumented, so ASan does not see it read freed memory. Freed memory
# is filled with 238 instead: what is read from it comes out wrong.
export ASAN_OPTIONS="max_free_fill_size=100000000:free_fill_byte=238"

OUT="$TMP_DIR/out.txt"
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = dev ] || FLAG="--release"
  APPS="app handles now loops owned places raw keep_app gen_app auser order spots_app"
  [ "$MODE" = dev ] || APPS="$APPS deep"
  for APP in $APPS; do
    BIN="$TMP_DIR/${APP}_$MODE"
    "$PIONC" build $FLAG -o "$BIN" "$DIR/$APP"
    (ulimit -s 1024 && "$BIN") > "$OUT" || fail "$APP native $MODE exits with $?"
    check_out "$APP" "native $MODE" "$OUT"
    if command -v node >/dev/null 2>&1; then
      "$PIONC" build $FLAG --target wasm32 -o "$BIN.wasm" "$DIR/$APP"
      node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$BIN.wasm" > "$OUT"
      check_out "$APP" "wasm32 $MODE" "$OUT"
    fi
    if [ -n "$ASAN_LIB" ]; then
      "$PIONC" build $FLAG --emit-staticlib "$BIN.a" "$DIR/$APP"
      "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$BIN.a" -Wl,--no-whole-archive "$ASAN_LIB" -lm -lpthread -o "$BIN.asan" 2>/dev/null \
        || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$BIN.a" "$ASAN_LIB" -lm -lpthread -o "$BIN.asan"
      "$BIN.asan" > "$OUT" || fail "$APP ASan/LSan $MODE reported an error"
      check_out "$APP" "ASan/LSan $MODE" "$OUT"
    fi
  done
  e2e_seed_ccver "$TMP_DIR/cas_canon_$MODE"
  PION_CACHE_DIR="$TMP_DIR/cas_canon_$MODE" PION_VERIFY_MONO_CANON=1 "$PIONC" build $FLAG -o "$TMP_DIR/canon" "$DIR/gen_app" \
    || fail "gen_app $MODE: instances that share code differ"
  "$PIONC" build $FLAG -o "$TMP_DIR/twice" "$DIR/twice"
  if "$TMP_DIR/twice" > "$OUT" 2>&1; then CODE=0; else CODE=$?; fi
  if [ "$MODE" = dev ]; then
    [ "$CODE" != 0 ] || fail "a second answer went unnoticed"
    grep -q 'main.pion:8.*called more than once' "$OUT" || fail "second answer reported as: $(cat "$OUT")"
  else
    [ "$CODE" = 0 ] || fail "twice --release exits with $CODE"
  fi
  echo "async_await twice $MODE ok"
done
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = dev ] || FLAG="--release"
  for SET in "gen_app gen_mid gen_lib" "spots_app spots_lib" order; do
    APP="${SET%% *}"
    W="$TMP_DIR/edit_${APP}_$MODE"
    mkdir -p "$W/src"
    for PKG in $SET; do cp -R "$DIR/$PKG" "$W/src/$PKG"; done
    export PION_CACHE_DIR="$W/used"
    e2e_seed_ccver "$W/used"
    "$PIONC" build $FLAG -o "$W/first" "$W/src/$APP"
    for PKG in $SET; do
      FILE="$W/src/$PKG/src/lib.pion"
      [ -f "$FILE" ] || FILE="$W/src/$PKG/src/main.pion"
      printf '\nfn edited(a : Int) -> Int { a * 3 }\n\npub fn edited_use(a : Int) -> Int { edited(a) + edited(a + 1) }\n' >> "$FILE"
      "$PIONC" build $FLAG --emit-ssa "$W/warm.ssa" -o "$W/warm" "$W/src/$APP" || fail "$APP $MODE: $PKG edited, used cache: no build"
      "$W/warm" > "$OUT" || fail "$APP $MODE: $PKG edited, used cache: exits with $?"
      check_out "$APP" "$MODE, $PKG edited" "$OUT"
      e2e_seed_ccver "$W/empty_$PKG"
      PION_CACHE_DIR="$W/empty_$PKG" "$PIONC" build $FLAG --emit-ssa "$W/cold.ssa" "$W/src/$APP"
      cmp "$W/warm.ssa" "$W/cold.ssa" || fail "$APP $MODE: $PKG edited: a used cache and an empty one give different programs"
    done
  done
done
export PION_CACHE_DIR="$TMP_DIR/cas"
PION_STRICT_STUB=1 "$PIONC" build -o "$TMP_DIR/stub" "$DIR/auser"
"$TMP_DIR/stub" > "$OUT"
check_out auser "strict stubs" "$OUT"
for APP in app handles now loops deep owned places raw keep_lib keep_app gen_lib gen_mid gen_app alib auser order spots_lib spots_app twice; do
  "$PIONC" lint "$DIR/$APP" >/dev/null 2>&1 || fail "lint $APP"
done
"$PIONC" fmt --check "$DIR/app/src/main.pion" "$DIR/handles/src/main.pion" "$DIR/now/src/main.pion" "$DIR/loops/src/main.pion" "$DIR/deep/src/main.pion" "$DIR/owned/src/main.pion" "$DIR/places/src/main.pion" "$DIR/raw/src/main.pion" "$DIR/keep_lib/src/lib.pion" "$DIR/keep_app/src/main.pion" "$DIR/gen_lib/src/lib.pion" "$DIR/gen_mid/src/lib.pion" "$DIR/gen_app/src/main.pion" "$DIR/alib/src/lib.pion" "$DIR/auser/src/main.pion" "$DIR/order/src/main.pion" "$DIR/order/src/rates.pion" "$DIR/spots_lib/src/lib.pion" "$DIR/spots_app/src/main.pion" "$DIR/twice/src/main.pion" >/dev/null || fail "fmt --check"
