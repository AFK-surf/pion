#!/bin/sh
# Structs with inline `Option[8B]` fields (`qbe_struct_payload_offs`): `T::{ ..b, f: v }`
# copies raw words and retains each counted field once (`String`, `Array`, `Strong`, `Weak`,
# closure, nested struct, boxed `Option`), tag-only tests and comparisons read the field in
# place, reads that never escape take no box on native targets, and the others box through
# `$__pion_opt8_box`. The program prints which `Weak` probes are alive at each step, so a
# missing retain or a leak changes its output on every target:
# dev, --release, --profile=alloc,rc (nothing in use at exit), Wasm32 and ASan+LSan.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/inline_option_fields"
SRC="$DIR/main.pion"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
export PION_CACHE_DIR="$CAS_DIR/dev"

check() {
  if ! diff -u "$DIR/expected.txt" "$2"; then
    echo "FAIL: inline_option_fields $1" >&2
    exit 1
  fi
  echo "inline_option_fields $1 ok"
}

for MODE in "" --release; do
  "$PIONC" run $MODE "$SRC" > "$TMP_DIR/out"
  check "native ${MODE:-dev}" "$TMP_DIR/out"
done

PROF_LIB="${PION_RT_PROF_LIB:-$ROOT_DIR/out/libpionrt_prof.a}"
if [ -s "$PROF_LIB" ]; then
  # `alloc,rc` emits every box and retain at its site; `alloc` alone keeps the shared helper.
  for P in alloc alloc,rc; do
    env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" \
      "$PIONC" run --profile="$P" --profile-out "$TMP_DIR/prof.json" "$SRC" > "$TMP_DIR/prof.out"
    # (the profile report follows the program's own output)
    head -n "$(wc -l < "$DIR/expected.txt")" "$TMP_DIR/prof.out" > "$TMP_DIR/out"
    check "--profile=$P" "$TMP_DIR/out"
    python3 -S - "$TMP_DIR/prof.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["managed"]
assert (m["inuse_count"], m["inuse_bytes"]) == (0, 0) and m["alloc_count"] == m["free_count"], "leaks: %s" % m
print("inline_option_fields profile: %d allocs, inuse=0 ok" % m["alloc_count"])
PY
  done
else
  echo "NOTE: no libpionrt_prof.a; skipping --profile"
fi

if command -v node >/dev/null 2>&1; then
  for MODE in "" --release; do
    "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/main.wasm" "$SRC"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/main.wasm" > "$TMP_DIR/out"
    check "wasm32 ${MODE:-dev}" "$TMP_DIR/out"
  done
else
  echo "NOTE: node unavailable; skipping inline_option_fields Wasm32"
fi

CC_BIN="${CC:-cc}"
ASAN_LIB="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-$TMP_DIR/libpionrt_asan.a}}"
if [ -s "$ASAN_LIB" ] || CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$ASAN_LIB"; then
  # LeakSanitizer is unavailable on Darwin (Apple Clang ASan aborts on detect_leaks=1).
  ASAN_OPTS="detect_leaks=1:max_free_fill_size=65536:free_fill_byte=221"
  if [ "$(uname -s)" = "Darwin" ]; then
    ASAN_OPTS="detect_leaks=0:max_free_fill_size=65536:free_fill_byte=221"
  fi
  for MODE in "" --release; do
    "$PIONC" build $MODE --emit-obj "$TMP_DIR/main.o" "$SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/main.o" "$ASAN_LIB" -lm -lpthread -o "$TMP_DIR/main_asan"
    ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/main_asan" > "$TMP_DIR/out"
    check "ASan/LSan ${MODE:-dev}" "$TMP_DIR/out"
  done
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but cc -fsanitize=address is unavailable" >&2
  exit 1
else
  echo "NOTE: cc -fsanitize=address unavailable; skipping inline_option_fields ASan"
fi

echo "[PASS] inline_option_fields"
