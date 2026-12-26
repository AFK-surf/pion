#!/bin/sh
# End-to-end verification for zero-byte-runtime integer `.to_string(radix=...)`:
#   1. All integer types (Int, Int64, UInt, UInt64, Int8) across bases 2..=36
#      including 0, negatives, INT32_MIN, INT64_MIN, 0xffffffffU, UINT64_MAX,
#      Int8(-128), `radix~` shorthand, runtime radix, string concat chains,
#      StringBuilder::write_string, and early return inside radix argument.
#   2. Multi-package linking (two packages both calling `.to_string(radix=...)`
#      compile and link with zero duplicate symbol errors).
#   3. Native dev & --release, Wasm32 (normal & --profile=alloc) byte-for-byte parity.
#   4. Runtime panic on invalid radix (< 2 or > 36) on Native and Wasm32.
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc}"
if [ ! -x "$PIONC" ]; then
  echo "missing pionc binary: $PIONC" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"

echo "=== E2E: p140_int_to_string_radix ==="

mkdir -p "$TMP_DIR/dep/src" "$TMP_DIR/app/src"

cat > "$TMP_DIR/dep/pion.toml" <<'TOML'
[package]
name = "raddep"
version = "0.1.0"
TOML

cat > "$TMP_DIR/dep/src/lib.pion" <<'PION'
pub fn hex_rgb(r : Int, g : Int, b : Int) -> String {
  let radix = 16
  "#" + r.to_string(radix=16) + g.to_string(radix~) + b.to_string(radix=radix)
}

pub fn fmt_u32(v : UInt, r : Int) -> String {
  v.to_string(radix=r)
}
PION

cat > "$TMP_DIR/app/pion.toml" <<'TOML'
[package]
name = "radapp"
version = "0.1.0"

[dependencies]
raddep = { path = "../dep" }
TOML

cat > "$TMP_DIR/app/src/main.pion" <<'PION'
import "raddep"

fn early_radix(n : Int, bail : Bool) -> String {
  let s = n.to_string(radix=if bail { return "early" } else { 16 })
  "hex=" + s
}

fn check_sb_and_concat(n : Int) -> String {
  let sb = StringBuilder()
  sb.write_string(n.to_string(radix=16))
  sb.write_string("|")
  sb.write_string(n.to_string())
  let c = "[" + n.to_string(radix=16) + ":" + n.to_string() + "]"
  sb.to_string() + " " + c
}

pub fn main(world : World) -> Int {
  let args = args_get(world)
  if args.length() > 1 {
    let mode = args[1]
    if mode == "bad_low" {
      let _ = (42).to_string(radix=1)
      return 0
    }
    if mode == "bad_high" {
      let _ = (42).to_string(radix=37)
      return 0
    }
    if mode == "bad_neg" {
      let r = -5
      let _ = (42).to_string(radix=r)
      return 0
    }
  }

  let i32_min : Int = -2147483647 - 1
  let i64_min : Int64 = -9223372036854775807L - 1L
  let u32_max : UInt = 4294967295U
  let u64_max : UInt64 = 18446744073709551615UL
  let i8_min : Int8 = (-128).to_int8()
  let radix = 16

  io_println(world, "rgb=" + raddep::hex_rgb(255, 204, 15))
  io_println(world, "u32=" + raddep::fmt_u32(u32_max, 16))
  io_println(world, "i_zero=" + (0).to_string(radix=16) + "," + (0).to_string(radix=2))
  io_println(world, "i_neg=" + (-255).to_string(radix~) + "," + i32_min.to_string(radix=16))
  io_println(world, "i64_min_16=" + i64_min.to_string(radix=16))
  io_println(world, "i64_min_2=" + i64_min.to_string(radix=2))
  io_println(world, "u64_max_16=" + u64_max.to_string(radix=16))
  io_println(world, "u64_max_2=" + u64_max.to_string(radix=2))
  io_println(world, "i8_min=" + i8_min.to_string(radix=16) + "," + i8_min.to_string(radix=2))
  io_println(world, "b36=" + (35).to_string(radix=36) + "," + (1295U).to_string(radix=36) + "," + (42).to_string(radix=2) + "," + (64).to_string(radix=8))
  io_println(world, "sb=" + check_sb_and_concat(255))
  io_println(world, "early=" + early_radix(255, true) + "," + early_radix(255, false))
  0
}
PION

cat > "$TMP_DIR/expected.txt" <<'TXT'
rgb=#ffccf
u32=ffffffff
i_zero=0,0
i_neg=-ff,-80000000
i64_min_16=-8000000000000000
i64_min_2=-1000000000000000000000000000000000000000000000000000000000000000
u64_max_16=ffffffffffffffff
u64_max_2=1111111111111111111111111111111111111111111111111111111111111111
i8_min=-80,-10000000
b36=z,zz,101010,100
sb=ff|255 [ff:255]
early=early,hex=ff
TXT

for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  BIN="$TMP_DIR/radapp_$MODE"
  "$PIONC" build $FLAG -o "$BIN" "$TMP_DIR/app"
  "$BIN" > "$TMP_DIR/out_$MODE.txt"
  cmp -s "$TMP_DIR/expected.txt" "$TMP_DIR/out_$MODE.txt" || {
    diff -u "$TMP_DIR/expected.txt" "$TMP_DIR/out_$MODE.txt" >&2 || true
    echo "FAIL: native $MODE output mismatch" >&2
    exit 1
  }
  for BAD in bad_low bad_high bad_neg; do
    set +e
    ( exec "$BIN" "$BAD" > "$TMP_DIR/bad.out" 2> "$TMP_DIR/bad.err" ) 2> /dev/null
    RC=$?
    set -e
    if [ "$RC" -eq 0 ]; then
      echo "FAIL: native $MODE $BAD did not trap" >&2
      exit 1
    fi
    grep -q "radix must be between 2 and 36" "$TMP_DIR/bad.err" || {
      cat "$TMP_DIR/bad.err" >&2
      echo "FAIL: native $MODE $BAD missing expected panic message" >&2
      exit 1
    }
  done
  echo "p140 native $MODE: OK (exact output + 3 radix trap cases)"
done

if command -v node >/dev/null 2>&1; then
  WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    WBIN="$TMP_DIR/radapp_$MODE.wasm"
    "$PIONC" build $FLAG --target wasm32 -o "$WBIN" "$TMP_DIR/app"
    node "$WASM_RT" "$WBIN" > "$TMP_DIR/wout_$MODE.txt"
    cmp -s "$TMP_DIR/expected.txt" "$TMP_DIR/wout_$MODE.txt" || {
      diff -u "$TMP_DIR/expected.txt" "$TMP_DIR/wout_$MODE.txt" >&2 || true
      echo "FAIL: wasm32 $MODE output mismatch" >&2
      exit 1
    }
    for BAD in bad_low bad_high bad_neg; do
      set +e
      node "$WASM_RT" "$WBIN" "$BAD" > "$TMP_DIR/wbad.out" 2> "$TMP_DIR/wbad.err"
      RC=$?
      set -e
      if [ "$RC" -eq 0 ]; then
        echo "FAIL: wasm32 $MODE $BAD did not trap" >&2
        exit 1
      fi
      grep -q "radix must be between 2 and 36" "$TMP_DIR/wbad.err" || {
        cat "$TMP_DIR/wbad.err" >&2
        echo "FAIL: wasm32 $MODE $BAD missing expected panic message" >&2
        exit 1
      }
    done
    echo "p140 wasm32 $MODE: OK (exact output + 3 radix trap cases)"
  done
  WPROF="$TMP_DIR/radapp_prof.wasm"
  "$PIONC" build --release --target wasm32 --profile=alloc -o "$WPROF" "$TMP_DIR/app"
  node "$WASM_RT" "$WPROF" > "$TMP_DIR/wout_prof.txt"
  cmp -s "$TMP_DIR/expected.txt" "$TMP_DIR/wout_prof.txt" || {
    diff -u "$TMP_DIR/expected.txt" "$TMP_DIR/wout_prof.txt" >&2 || true
    echo "FAIL: wasm32 --profile=alloc output mismatch" >&2
    exit 1
  }
  echo "p140 wasm32 --profile=alloc: OK (exact output)"
else
  echo "p140 wasm32: skipped (node not found)"
fi

echo "PASS: p140_int_to_string_radix"
