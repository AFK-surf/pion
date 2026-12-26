#!/bin/sh
# `String::split("")` splits into UTF-8 scalars (Go `strings.Split(s, "")`);
# malformed bytes step as 1-byte parts. Native dev/release + ASan/LSan,
# Wasm32 dev/release (Node + Web hosts, pure-Wasm slow path) and Wasm32
# `--profile=alloc` / `--profile=rc` (host `pion_str_split`) must all agree.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
SRC="$ROOT_DIR/tests/e2e/str_split_empty_utf8/main.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CC_BIN="${CC:-cc}"

EXP="[][1,1,1][1,2][3,3][1,4,1][2,2,3,3,4,4][1][1,1][1,1,1][1,1,1,1,1][1,1,1][1,1][1,1,1,1][1,1,1][1,1,1,1][1,1,1,3][1,1,1,1][1,1,1,1,1][1,1,1]"

fail() {
  echo "FAIL: str_split_empty_utf8 $1" >&2
  exit 1
}

# check <label> <output-file>: the command already succeeded; its first line must be $EXP.
check() {
  GOT="$(head -n 1 "$2")"
  [ "$GOT" = "$EXP" ] || fail "$1: got '$GOT', want '$EXP'"
  echo "str_split_empty_utf8 $1 ok"
}

for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG -o "$TMP_DIR/bin_$MODE" "$SRC" || fail "native $MODE build"
  "$TMP_DIR/bin_$MODE" > "$TMP_DIR/out" || fail "native $MODE exited $?"
  check "native $MODE" "$TMP_DIR/out"
done

ASAN_LIB="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -z "$ASAN_LIB" ] || [ ! -f "$ASAN_LIB" ]; then
  ASAN_LIB=""
  if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_DIR/libpionrt_asan.a"; then
    ASAN_LIB="$TMP_DIR/libpionrt_asan.a"
  fi
fi
if [ -n "$ASAN_LIB" ]; then
  if [ "$(uname -s)" = "Linux" ]; then
    ASAN_OPTS="detect_leaks=1:halt_on_error=1"
  else
    ASAN_OPTS="detect_leaks=0:halt_on_error=1"
  fi
  for MODE in "" --release; do
    "$PIONC" build $MODE --emit-obj "$TMP_DIR/be.o" "$SRC" || fail "ASan ${MODE:-dev} build"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/be.o" "$ASAN_LIB" -lm -lpthread -o "$TMP_DIR/be_asan" || fail "ASan ${MODE:-dev} link"
    ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/be_asan" > "$TMP_DIR/out" || fail "ASan ${MODE:-dev} exited $?"
    check "ASan ${MODE:-dev}" "$TMP_DIR/out"
  done
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  fail "ASan required (PION_REQUIRE_SANITIZERS=1) but unavailable"
else
  echo "NOTE: cc -fsanitize=address unavailable; skipping str_split_empty_utf8 ASan check"
fi

web_run() {
  node --input-type=module -e '
    import fs from "node:fs";
    import { pathToFileURL } from "node:url";
    const { createPionRuntime } = await import(pathToFileURL(process.argv[2]).href);
    const out = [];
    const rt = createPionRuntime({ print: (s) => out.push(s), println: (s) => out.push(s + "\n") });
    const { instance } = await WebAssembly.instantiate(fs.readFileSync(process.argv[1]), rt.imports);
    rt.bindExports(instance.exports);
    if ((instance.exports.main(0, 0n) | 0) !== 0) process.exit(1);
    process.stdout.write(out.join(""));
  ' "$1" "$ROOT_DIR/runtime/pion_wasm_rt_web.mjs"
}

if command -v node >/dev/null 2>&1; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/w_$MODE.wasm" "$SRC" || fail "wasm32 $MODE build"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/w_$MODE.wasm" > "$TMP_DIR/out" || fail "wasm32 node $MODE exited $?"
    check "wasm32 node $MODE" "$TMP_DIR/out"
    web_run "$TMP_DIR/w_$MODE.wasm" > "$TMP_DIR/out" || fail "wasm32 web $MODE exited $?"
    check "wasm32 web $MODE" "$TMP_DIR/out"
  done
  # Profiled Wasm32 routes `pion_str_split` (alloc) or its slow path (rc) to the host;
  # `pionc run --profile` prints the program output first, then the profile summary.
  for PROF in alloc rc; do
    "$PIONC" run --target wasm32 --profile=$PROF --profile-out "$TMP_DIR/p_$PROF.json" "$SRC" > "$TMP_DIR/out" ||
      fail "wasm32 node --profile=$PROF exited $?"
    check "wasm32 node --profile=$PROF" "$TMP_DIR/out"
    "$PIONC" build --target wasm32 --profile=$PROF -o "$TMP_DIR/p_$PROF.wasm" "$SRC" || fail "wasm32 --profile=$PROF build"
    web_run "$TMP_DIR/p_$PROF.wasm" > "$TMP_DIR/out" || fail "wasm32 web --profile=$PROF exited $?"
    check "wasm32 web --profile=$PROF" "$TMP_DIR/out"
  done
fi

echo "PASS: str_split_empty_utf8"
