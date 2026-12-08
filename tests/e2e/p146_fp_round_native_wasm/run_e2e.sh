#!/bin/sh
# P146 E2E cross-platform IEEE-754 directed float/double rounding test:
# Verifies Native (--release + dev) and Wasm32 (Node runtime) produce bit-for-bit
# identical results across signed zeros, subnormals, sub-integer fractions, exact
# integers, 2^23 / 2^52 boundaries, MAX, +-Inf, NaN, constant folding, and live
# loop/flag preservation, with ZERO libm floor/ceil/trunc PLT calls in assembly.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

cat <<'EOF' > "$TMP_DIR/p146_round.pion"
fn f32_from_bits(u : UInt) -> Float {
  u.reinterpret_as_float()
}

fn f64_from_bits(u : UInt64) -> Double {
  u.reinterpret_as_double()
}

fn f32_to_u32(x : Float) -> UInt {
  x.reinterpret_as_uint()
}

fn f64_to_u64(x : Double) -> UInt64 {
  x.reinterpret_as_uint64()
}

fn tile_span_f32(x : Float) -> Int {
  let lo = x.floor().to_int()
  let hi = x.ceil().to_int()
  let tr = x.trunc().to_int()
  lo * 3 + hi * 5 + tr * 7
}

fn check_f32(tag : String, bits : UInt, exp_fl : UInt, exp_ce : UInt, exp_tr : UInt) -> String {
  let x = f32_from_bits(bits)
  let fl = x.floor()
  let ce = x.ceil()
  let tr = x.trunc()
  if x.is_nan() {
    if !fl.is_nan() || !ce.is_nan() || !tr.is_nan() {
      panic("F32 NaN " + tag)
    }
    return tag + ":nan"
  }
  let gfl = f32_to_u32(fl)
  let gce = f32_to_u32(ce)
  let gtr = f32_to_u32(tr)
  if gfl != exp_fl || gce != exp_ce || gtr != exp_tr {
    panic("F32 " + tag + " fl=" + gfl.to_string() + "/" + exp_fl.to_string() + " ce=" + gce.to_string() + "/" + exp_ce.to_string() + " tr=" + gtr.to_string() + "/" + exp_tr.to_string())
  }
  tag + ":" + gfl.to_string() + "," + gce.to_string() + "," + gtr.to_string()
}

fn check_f64(tag : String, bits : UInt64, exp_fl : UInt64, exp_ce : UInt64, exp_tr : UInt64) -> String {
  let x = f64_from_bits(bits)
  let fl = x.floor()
  let ce = x.ceil()
  let tr = x.trunc()
  let mfl = math_floor(x)
  let mce = math_ceil(x)
  let mtr = math_trunc(x)
  if x.is_nan() {
    if !fl.is_nan() || !ce.is_nan() || !tr.is_nan() || !mfl.is_nan() || !mce.is_nan() || !mtr.is_nan() {
      panic("F64 NaN " + tag)
    }
    return tag + ":nan"
  }
  let gfl = f64_to_u64(fl)
  let gce = f64_to_u64(ce)
  let gtr = f64_to_u64(tr)
  let gmfl = f64_to_u64(mfl)
  let gmce = f64_to_u64(mce)
  let gmtr = f64_to_u64(mtr)
  if gfl != exp_fl || gce != exp_ce || gtr != exp_tr || gmfl != exp_fl || gmce != exp_ce || gmtr != exp_tr {
    panic("F64 " + tag + " fl=" + gfl.to_string() + "/" + exp_fl.to_string() + " ce=" + gce.to_string() + "/" + exp_ce.to_string() + " tr=" + gtr.to_string() + "/" + exp_tr.to_string())
  }
  tag + ":" + gfl.to_string() + "," + gce.to_string() + "," + gtr.to_string()
}

fn main(world : World) -> Unit {
  let sb = StringBuilder()
  // Float32 exhaustive boundaries
  sb.write_string(check_f32("+0", 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U) + "\n")
  sb.write_string(check_f32("-0", 0x80000000U, 0x80000000U, 0x80000000U, 0x80000000U) + "\n")
  sb.write_string(check_f32("+sub", 0x00000001U, 0x00000000U, 0x3f800000U, 0x00000000U) + "\n")
  sb.write_string(check_f32("-sub", 0x80000001U, 0xbf800000U, 0x80000000U, 0x80000000U) + "\n")
  sb.write_string(check_f32("+submax", 0x007fffffU, 0x00000000U, 0x3f800000U, 0x00000000U) + "\n")
  sb.write_string(check_f32("-submax", 0x807fffffU, 0xbf800000U, 0x80000000U, 0x80000000U) + "\n")
  sb.write_string(check_f32("+0.5", 0x3f000000U, 0x00000000U, 0x3f800000U, 0x00000000U) + "\n")
  sb.write_string(check_f32("-0.5", 0xbf000000U, 0xbf800000U, 0x80000000U, 0x80000000U) + "\n")
  sb.write_string(check_f32("+1-ulp", 0x3f7fffffU, 0x00000000U, 0x3f800000U, 0x00000000U) + "\n")
  sb.write_string(check_f32("-1+ulp", 0xbf7fffffU, 0xbf800000U, 0x80000000U, 0x80000000U) + "\n")
  sb.write_string(check_f32("+1.0", 0x3f800000U, 0x3f800000U, 0x3f800000U, 0x3f800000U) + "\n")
  sb.write_string(check_f32("-1.0", 0xbf800000U, 0xbf800000U, 0xbf800000U, 0xbf800000U) + "\n")
  sb.write_string(check_f32("+1.5", 0x3fc00000U, 0x3f800000U, 0x40000000U, 0x3f800000U) + "\n")
  sb.write_string(check_f32("-1.5", 0xbfc00000U, 0xc0000000U, 0xbf800000U, 0xbf800000U) + "\n")
  sb.write_string(check_f32("+3.5", 0x40600000U, 0x40400000U, 0x40800000U, 0x40400000U) + "\n")
  sb.write_string(check_f32("-3.5", 0xc0600000U, 0xc0800000U, 0xc0400000U, 0xc0400000U) + "\n")
  sb.write_string(check_f32("+2p23-.5", 0x4affffffU, 0x4afffffeU, 0x4b000000U, 0x4afffffeU) + "\n")
  sb.write_string(check_f32("-2p23+.5", 0xcaffffffU, 0xcb000000U, 0xcafffffeU, 0xcafffffeU) + "\n")
  sb.write_string(check_f32("+2p23", 0x4b000000U, 0x4b000000U, 0x4b000000U, 0x4b000000U) + "\n")
  sb.write_string(check_f32("-2p23", 0xcb000000U, 0xcb000000U, 0xcb000000U, 0xcb000000U) + "\n")
  sb.write_string(check_f32("+2p23+1", 0x4b000001U, 0x4b000001U, 0x4b000001U, 0x4b000001U) + "\n")
  sb.write_string(check_f32("-2p23-1", 0xcb000001U, 0xcb000001U, 0xcb000001U, 0xcb000001U) + "\n")
  sb.write_string(check_f32("+max", 0x7f7fffffU, 0x7f7fffffU, 0x7f7fffffU, 0x7f7fffffU) + "\n")
  sb.write_string(check_f32("-max", 0xff7fffffU, 0xff7fffffU, 0xff7fffffU, 0xff7fffffU) + "\n")
  sb.write_string(check_f32("+inf", 0x7f800000U, 0x7f800000U, 0x7f800000U, 0x7f800000U) + "\n")
  sb.write_string(check_f32("-inf", 0xff800000U, 0xff800000U, 0xff800000U, 0xff800000U) + "\n")
  sb.write_string(check_f32("+nan", 0x7fc00000U, 0U, 0U, 0U) + "\n")
  sb.write_string(check_f32("-nan", 0xffc00000U, 0U, 0U, 0U) + "\n")

  // Float64 exhaustive boundaries
  sb.write_string(check_f64("+0", 0x0000000000000000UL, 0x0000000000000000UL, 0x0000000000000000UL, 0x0000000000000000UL) + "\n")
  sb.write_string(check_f64("-0", 0x8000000000000000UL, 0x8000000000000000UL, 0x8000000000000000UL, 0x8000000000000000UL) + "\n")
  sb.write_string(check_f64("+sub", 0x0000000000000001UL, 0x0000000000000000UL, 0x3ff0000000000000UL, 0x0000000000000000UL) + "\n")
  sb.write_string(check_f64("-sub", 0x8000000000000001UL, 0xbff0000000000000UL, 0x8000000000000000UL, 0x8000000000000000UL) + "\n")
  sb.write_string(check_f64("+0.5", 0x3fe0000000000000UL, 0x0000000000000000UL, 0x3ff0000000000000UL, 0x0000000000000000UL) + "\n")
  sb.write_string(check_f64("-0.5", 0xbfe0000000000000UL, 0xbff0000000000000UL, 0x8000000000000000UL, 0x8000000000000000UL) + "\n")
  sb.write_string(check_f64("+1.5", 0x3ff8000000000000UL, 0x3ff0000000000000UL, 0x4000000000000000UL, 0x3ff0000000000000UL) + "\n")
  sb.write_string(check_f64("-1.5", 0xbff8000000000000UL, 0xc000000000000000UL, 0xbff0000000000000UL, 0xbff0000000000000UL) + "\n")
  sb.write_string(check_f64("+2p52-.5", 0x432fffffffffffffUL, 0x432ffffffffffffeUL, 0x4330000000000000UL, 0x432ffffffffffffeUL) + "\n")
  sb.write_string(check_f64("-2p52+.5", 0xc32fffffffffffffUL, 0xc330000000000000UL, 0xc32ffffffffffffeUL, 0xc32ffffffffffffeUL) + "\n")
  sb.write_string(check_f64("+2p52", 0x4330000000000000UL, 0x4330000000000000UL, 0x4330000000000000UL, 0x4330000000000000UL) + "\n")
  sb.write_string(check_f64("-2p52", 0xc330000000000000UL, 0xc330000000000000UL, 0xc330000000000000UL, 0xc330000000000000UL) + "\n")
  sb.write_string(check_f64("+2p52+1", 0x4330000000000001UL, 0x4330000000000001UL, 0x4330000000000001UL, 0x4330000000000001UL) + "\n")
  sb.write_string(check_f64("-2p52-1", 0xc330000000000001UL, 0xc330000000000001UL, 0xc330000000000001UL, 0xc330000000000001UL) + "\n")
  sb.write_string(check_f64("+max", 0x7fefffffffffffffUL, 0x7fefffffffffffffUL, 0x7fefffffffffffffUL, 0x7fefffffffffffffUL) + "\n")
  sb.write_string(check_f64("-max", 0xffefffffffffffffUL, 0xffefffffffffffffUL, 0xffefffffffffffffUL, 0xffefffffffffffffUL) + "\n")
  sb.write_string(check_f64("+inf", 0x7ff0000000000000UL, 0x7ff0000000000000UL, 0x7ff0000000000000UL, 0x7ff0000000000000UL) + "\n")
  sb.write_string(check_f64("-inf", 0xfff0000000000000UL, 0xfff0000000000000UL, 0xfff0000000000000UL, 0xfff0000000000000UL) + "\n")
  sb.write_string(check_f64("+nan", 0x7ff8000000000000UL, 0UL, 0UL, 0UL) + "\n")
  sb.write_string(check_f64("-nan", 0xfff8000000000000UL, 0UL, 0UL, 0UL) + "\n")

  // Constant folding + live register/flag preservation in a tight loop
  let cf_fl = f32_to_u32((-1.5f).floor())
  let cf_ce = f64_to_u64((-0.5).ceil())
  let cf_tr = f64_to_u64((-3.75).trunc())
  if cf_fl != 0xc0000000U || cf_ce != 0x8000000000000000UL || cf_tr != 0xc008000000000000UL {
    panic("const fold mismatch")
  }
  let mut acc = 0
  let mut i = -20
  while i <= 20 {
    let f = i.to_float() * 0.25f
    let cond = i > 0
    let s = tile_span_f32(f)
    acc = acc + if cond { s } else { -s }
    i = i + 1
  }
  sb.write_string("loop_acc:" + acc.to_string() + "\n")
  io_println(world, sb.to_string())
}
EOF

# 1. Native --release + dev
"$PIONC" build --release "$TMP_DIR/p146_round.pion" -o "$TMP_DIR/p146_rel"
"$TMP_DIR/p146_rel" > "$TMP_DIR/out_rel.txt"

"$PIONC" build "$TMP_DIR/p146_round.pion" -o "$TMP_DIR/p146_dev"
"$TMP_DIR/p146_dev" > "$TMP_DIR/out_dev.txt"
cmp -s "$TMP_DIR/out_rel.txt" "$TMP_DIR/out_dev.txt" || {
  echo "FAIL: native dev != release output"
  diff -u "$TMP_DIR/out_rel.txt" "$TMP_DIR/out_dev.txt" || true
  exit 1
}

# 2. Verify native assembly has ZERO libm floor/ceil/trunc calls (and ARM64 uses frintm/p/z)
"$PIONC" build --release --emit-asm "$TMP_DIR/p146.s" "$TMP_DIR/p146_round.pion"
if grep -E '(bl|callq?)[[:space:]]+_?(floor|ceil|trunc|pion_math_floor|pion_math_ceil)f?([^A-Za-z0-9_]|$)' "$TMP_DIR/p146.s"; then
  echo "FAIL: native asm still emits libm floor/ceil/trunc call!"
  exit 1
fi
# Also verify cross-target arm64 & rv64 asm emission (0 libm calls, ARM64 uses frintm/p/z)
"$PIONC" build --release --target arm64 --emit-asm "$TMP_DIR/p146_arm64.s" "$TMP_DIR/p146_round.pion"
grep -q 'frintm' "$TMP_DIR/p146_arm64.s" || { echo "FAIL: ARM64 asm missing frintm"; exit 1; }
grep -q 'frintp' "$TMP_DIR/p146_arm64.s" || { echo "FAIL: ARM64 asm missing frintp"; exit 1; }
grep -q 'frintz' "$TMP_DIR/p146_arm64.s" || { echo "FAIL: ARM64 asm missing frintz"; exit 1; }
if grep -E 'bl[[:space:]]+_?(floor|ceil|trunc|pion_math_floor|pion_math_ceil)f?([^A-Za-z0-9_]|$)' "$TMP_DIR/p146_arm64.s"; then
  echo "FAIL: ARM64 asm still emits libm floor/ceil/trunc call!"
  exit 1
fi
"$PIONC" build --release --target rv64 --emit-asm "$TMP_DIR/p146_rv64.s" "$TMP_DIR/p146_round.pion"
[ -s "$TMP_DIR/p146_rv64.s" ] || { echo "FAIL: RV64 asm empty"; exit 1; }

# 3. Wasm32 parity (if node is available)
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 --release "$TMP_DIR/p146_round.pion" -o "$TMP_DIR/p146.wasm"
  node "$WASM_RT" "$TMP_DIR/p146.wasm" > "$TMP_DIR/out_wasm.txt"
  cmp -s "$TMP_DIR/out_rel.txt" "$TMP_DIR/out_wasm.txt" || {
    echo "FAIL: native != wasm32 output"
    diff -u "$TMP_DIR/out_rel.txt" "$TMP_DIR/out_wasm.txt" || true
    exit 1
  }
  echo "PASS: p146_fp_round_native_wasm (Native dev+rel == Wasm32 bit-for-bit identical, 0 libm calls)"
else
  echo "PASS: p146_fp_round_native_wasm (Native dev+rel bit-for-bit identical, 0 libm calls; node unavailable)"
fi
