#!/bin/sh
# P146 E2E cross-platform IEEE-754 directed float/double rounding test:
# Verifies Native (--release + dev) and Wasm32 (Node runtime) produce bit-for-bit
# identical results across signed zeros, subnormals, sub-integer fractions, exact
# integers, 2^23 / 2^52 boundaries, MAX, +-Inf, dynamic & folded sNaN/qNaN quiet
# bit + payload preservation, zero FE_INVALID/SIGFPE on large inputs/+-Inf, live
# loop/flag preservation, per-op RV64 instruction & fold verification, and ZERO
# libm floor/ceil/trunc PLT calls in assembly.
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
  // Runtime-derived 1 prevents compile-time constant folding of dynamic sNaN cases.
  let dyn1_u32 = world_args(world).length() as UInt
  let dyn1_u64 = world_args(world).length() as UInt64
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
  sb.write_string(check_f32("+qnan", 0x7fc00000U + dyn1_u32, 0x7fc00001U, 0x7fc00001U, 0x7fc00001U) + "\n")
  sb.write_string(check_f32("-qnan", 0xffc00000U + dyn1_u32, 0xffc00001U, 0xffc00001U, 0xffc00001U) + "\n")
  sb.write_string(check_f32("+snan", 0x7f800000U + dyn1_u32, 0x7fc00001U, 0x7fc00001U, 0x7fc00001U) + "\n")
  sb.write_string(check_f32("-snan", 0xff800000U + dyn1_u32, 0xffc00001U, 0xffc00001U, 0xffc00001U) + "\n")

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
  sb.write_string(check_f64("+qnan", 0x7ff8000000000000UL + dyn1_u64, 0x7ff8000000000001UL, 0x7ff8000000000001UL, 0x7ff8000000000001UL) + "\n")
  sb.write_string(check_f64("-qnan", 0xfff8000000000000UL + dyn1_u64, 0xfff8000000000001UL, 0xfff8000000000001UL, 0xfff8000000000001UL) + "\n")
  sb.write_string(check_f64("+snan", 0x7ff0000000000000UL + dyn1_u64, 0x7ff8000000000001UL, 0x7ff8000000000001UL, 0x7ff8000000000001UL) + "\n")
  sb.write_string(check_f64("-snan", 0xfff0000000000000UL + dyn1_u64, 0xfff8000000000001UL, 0xfff8000000000001UL, 0xfff8000000000001UL) + "\n")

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

# Literal, constant-expression & runtime sNaN/qNaN parity test
cat <<'EOF' > "$TMP_DIR/p146_const_nan.pion"
fn is_qnan_f32(u : UInt) -> Bool {
  (u & 0x7fc00000U) == 0x7fc00000U
}
fn is_qnan_f64(u : UInt64) -> Bool {
  (u & 0x7ff8000000000000UL) == 0x7ff8000000000000UL
}
fn main(world : World) -> Unit {
  let argc = world_args(world).length()
  // Native runs pass 0 extra args (argc == 1 -> strict bit-for-bit dynamic NaN check).
  // Wasm runs pass 1 extra arg (argc == 2 -> runtime NaN checks quiet NaN per Wasm aux-nans,
  // while compile-time folded literal & expression NaNs remain bit-for-bit exact).
  let wasm_dyn = argc > 1
  let d1_u32 = (if wasm_dyn { argc - 1 } else { argc }) as UInt
  let d1_u64 = (if wasm_dyn { argc - 1 } else { argc }) as UInt64

  let dyn_f32_p = (0x7f800000U + d1_u32).reinterpret_as_float()
  let dyn_f32_n = (0xff800000U + d1_u32).reinterpret_as_float()
  let dyn_f64_p = (0x7ff0000000000000UL + d1_u64).reinterpret_as_double()
  let dyn_f64_n = (0xfff0000000000000UL + d1_u64).reinterpret_as_double()

  let lit_f32_p = 0x7f800001U.reinterpret_as_float()
  let lit_f32_n = 0xff800001U.reinterpret_as_float()
  let lit_f64_p = 0x7ff0000000000001UL.reinterpret_as_double()
  let lit_f64_n = 0xfff0000000000001UL.reinterpret_as_double()

  let ef32p = 0x7fc00001U
  let ef32n = 0xffc00001U
  let ef64p = 0x7ff8000000000001UL
  let ef64n = 0xfff8000000000001UL

  let chk32 = fn(got : UInt, exp : UInt) -> Bool {
    if wasm_dyn { is_qnan_f32(got) } else { got == exp }
  }
  let chk64 = fn(got : UInt64, exp : UInt64) -> Bool {
    if wasm_dyn { is_qnan_f64(got) } else { got == exp }
  }

  if !chk32(dyn_f32_p.floor().reinterpret_as_uint(), ef32p) || lit_f32_p.floor().reinterpret_as_uint() != ef32p { panic("f32 +sNaN floor") }
  if !chk32(dyn_f32_p.ceil().reinterpret_as_uint(), ef32p) || lit_f32_p.ceil().reinterpret_as_uint() != ef32p { panic("f32 +sNaN ceil") }
  if !chk32(dyn_f32_p.trunc().reinterpret_as_uint(), ef32p) || lit_f32_p.trunc().reinterpret_as_uint() != ef32p { panic("f32 +sNaN trunc") }
  if !chk32(dyn_f32_n.floor().reinterpret_as_uint(), ef32n) || lit_f32_n.floor().reinterpret_as_uint() != ef32n { panic("f32 -sNaN floor") }
  if !chk32(dyn_f32_n.ceil().reinterpret_as_uint(), ef32n) || lit_f32_n.ceil().reinterpret_as_uint() != ef32n { panic("f32 -sNaN ceil") }
  if !chk32(dyn_f32_n.trunc().reinterpret_as_uint(), ef32n) || lit_f32_n.trunc().reinterpret_as_uint() != ef32n { panic("f32 -sNaN trunc") }

  if !chk64(dyn_f64_p.floor().reinterpret_as_uint64(), ef64p) || lit_f64_p.floor().reinterpret_as_uint64() != ef64p { panic("f64 +sNaN floor") }
  if !chk64(dyn_f64_p.ceil().reinterpret_as_uint64(), ef64p) || lit_f64_p.ceil().reinterpret_as_uint64() != ef64p { panic("f64 +sNaN ceil") }
  if !chk64(dyn_f64_p.trunc().reinterpret_as_uint64(), ef64p) || lit_f64_p.trunc().reinterpret_as_uint64() != ef64p { panic("f64 +sNaN trunc") }
  if !chk64(dyn_f64_n.floor().reinterpret_as_uint64(), ef64n) || lit_f64_n.floor().reinterpret_as_uint64() != ef64n { panic("f64 -sNaN floor") }
  if !chk64(dyn_f64_n.ceil().reinterpret_as_uint64(), ef64n) || lit_f64_n.ceil().reinterpret_as_uint64() != ef64n { panic("f64 -sNaN ceil") }
  if !chk64(dyn_f64_n.trunc().reinterpret_as_uint64(), ef64n) || lit_f64_n.trunc().reinterpret_as_uint64() != ef64n { panic("f64 -sNaN trunc") }

  // Constant-expression sNaN (folded by Pion before external wasm-opt): bit-for-bit quiet across all 6 ops.
  let expr_f32_p = (0x7f800000U | 1U).reinterpret_as_float()
  let expr_f32_n = (0xff800000U | 1U).reinterpret_as_float()
  let expr_f64_p = (0x7ff0000000000000UL | 1UL).reinterpret_as_double()
  let expr_f64_n = (0xfff0000000000000UL | 1UL).reinterpret_as_double()
  let add_f32_p = (0x7f800000U + 1U).reinterpret_as_float()
  let add_f64_p = (0x7ff0000000000000UL + 1UL).reinterpret_as_double()
  if expr_f32_p.floor().reinterpret_as_uint() != ef32p { panic("expr f32 +sNaN floor") }
  if expr_f32_p.ceil().reinterpret_as_uint() != ef32p { panic("expr f32 +sNaN ceil") }
  if expr_f32_p.trunc().reinterpret_as_uint() != ef32p { panic("expr f32 +sNaN trunc") }
  if expr_f32_n.floor().reinterpret_as_uint() != ef32n { panic("expr f32 -sNaN floor") }
  if expr_f32_n.ceil().reinterpret_as_uint() != ef32n { panic("expr f32 -sNaN ceil") }
  if expr_f32_n.trunc().reinterpret_as_uint() != ef32n { panic("expr f32 -sNaN trunc") }
  if expr_f64_p.floor().reinterpret_as_uint64() != ef64p { panic("expr f64 +sNaN floor") }
  if expr_f64_p.ceil().reinterpret_as_uint64() != ef64p { panic("expr f64 +sNaN ceil") }
  if expr_f64_p.trunc().reinterpret_as_uint64() != ef64p { panic("expr f64 +sNaN trunc") }
  if expr_f64_n.floor().reinterpret_as_uint64() != ef64n { panic("expr f64 -sNaN floor") }
  if expr_f64_n.ceil().reinterpret_as_uint64() != ef64n { panic("expr f64 -sNaN ceil") }
  if expr_f64_n.trunc().reinterpret_as_uint64() != ef64n { panic("expr f64 -sNaN trunc") }
  if add_f32_p.floor().reinterpret_as_uint() != ef32p { panic("add f32 +sNaN floor") }
  if add_f64_p.floor().reinterpret_as_uint64() != ef64p { panic("add f64 +sNaN floor") }

  io_println(world, "const_nan_ok")
}
EOF

# 1. Native --release + dev (both exhaustive boundaries + literal/dynamic sNaN)
"$PIONC" build --release "$TMP_DIR/p146_round.pion" -o "$TMP_DIR/p146_rel"
"$TMP_DIR/p146_rel" > "$TMP_DIR/out_rel.txt"

"$PIONC" build "$TMP_DIR/p146_round.pion" -o "$TMP_DIR/p146_dev"
"$TMP_DIR/p146_dev" > "$TMP_DIR/out_dev.txt"
cmp -s "$TMP_DIR/out_rel.txt" "$TMP_DIR/out_dev.txt" || {
  echo "FAIL: native dev != release output"
  diff -u "$TMP_DIR/out_rel.txt" "$TMP_DIR/out_dev.txt" || true
  exit 1
}

"$PIONC" build --release "$TMP_DIR/p146_const_nan.pion" -o "$TMP_DIR/p146_cn_rel"
[ "$("$TMP_DIR/p146_cn_rel")" = "const_nan_ok" ] || { echo "FAIL: native release const sNaN parity"; exit 1; }
"$PIONC" build "$TMP_DIR/p146_const_nan.pion" -o "$TMP_DIR/p146_cn_dev"
[ "$("$TMP_DIR/p146_cn_dev")" = "const_nan_ok" ] || { echo "FAIL: native dev const sNaN parity"; exit 1; }

# 2. Verify native assembly has ZERO libm floor/ceil/trunc calls (and ARM64 uses frintm/p/z)
"$PIONC" build --release --emit-asm "$TMP_DIR/p146.s" "$TMP_DIR/p146_round.pion"
if grep -E '(bl|callq?)[[:space:]]+_?(floor|ceil|trunc|pion_math_floor|pion_math_ceil)f?([^A-Za-z0-9_]|$)' "$TMP_DIR/p146.s"; then
  echo "FAIL: native asm still emits libm floor/ceil/trunc call!"
  exit 1
fi
"$PIONC" build --release --target arm64 --emit-asm "$TMP_DIR/p146_arm64.s" "$TMP_DIR/p146_round.pion"
grep -q 'frintm' "$TMP_DIR/p146_arm64.s" || { echo "FAIL: ARM64 asm missing frintm"; exit 1; }
grep -q 'frintp' "$TMP_DIR/p146_arm64.s" || { echo "FAIL: ARM64 asm missing frintp"; exit 1; }
grep -q 'frintz' "$TMP_DIR/p146_arm64.s" || { echo "FAIL: ARM64 asm missing frintz"; exit 1; }
if grep -E 'bl[[:space:]]+_?(floor|ceil|trunc|pion_math_floor|pion_math_ceil)f?([^A-Za-z0-9_]|$)' "$TMP_DIR/p146_arm64.s"; then
  echo "FAIL: ARM64 asm still emits libm floor/ceil/trunc call!"
  exit 1
fi

# 3. C host FE_INVALID / feenableexcept(FE_INVALID) gate on native staticlib (all 6 ops)
cat <<'EOF' > "$TMP_DIR/p146_ops.pion"
extern "C" fn p146_host_named(x : Double) -> Double = "__qbe_fp_floor_d"
pub fn p146_host_ffi_call(x : Double) -> Double { p146_host_named(x) }
pub fn p146_f32_floor(x : Float) -> Float { x.floor() }
pub fn p146_f32_ceil(x : Float) -> Float { x.ceil() }
pub fn p146_f32_trunc(x : Float) -> Float { x.trunc() }
pub fn p146_f64_floor(x : Double) -> Double { x.floor() }
pub fn p146_f64_ceil(x : Double) -> Double { x.ceil() }
pub fn p146_f64_trunc(x : Double) -> Double { x.trunc() }
pub fn p146_rv_fold_check() -> UInt64 {
  let a = (-1.5f).floor().reinterpret_as_uint() as UInt64
  let b = (-0.5f).ceil().reinterpret_as_uint() as UInt64
  let c = (-0.0f).trunc().reinterpret_as_uint() as UInt64
  let d = 0x7ff0000000000001UL.reinterpret_as_double().floor().reinterpret_as_uint64()
  a ^ (b << 1) ^ (c << 2) ^ d
}
pub fn p146_dense64_floor(x : Double) -> Double {
  let mut y = x
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y
}
EOF

if command -v cc >/dev/null 2>&1; then
  "$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libp146ops.a" "$TMP_DIR/p146_ops.pion"
  cat <<'EOF' > "$TMP_DIR/p146_fenv.c"
#define _GNU_SOURCE
#include <fenv.h>
#include <float.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern float pion_fn_p146_f32_floor(float);
extern float pion_fn_p146_f32_ceil(float);
extern float pion_fn_p146_f32_trunc(float);
extern double pion_fn_p146_f64_floor(double);
extern double pion_fn_p146_f64_ceil(double);
extern double pion_fn_p146_f64_trunc(double);
extern double pion_fn_p146_dense64_floor(double);
extern double pion_fn_p146_host_ffi_call(double);

double __qbe_fp_floor_d(double x) { return x + 100.0; }

static uint32_t f32b(float x) { uint32_t u; memcpy(&u, &x, 4); return u; }
static float b2f32(uint32_t u) { float x; memcpy(&x, &u, 4); return x; }
static uint64_t f64b(double x) { uint64_t u; memcpy(&u, &x, 8); return u; }
static double b2f64(uint64_t u) { double x; memcpy(&x, &u, 8); return x; }

int main(void) {
  float (*volatile ff_fl)(float) = pion_fn_p146_f32_floor;
  float (*volatile ff_ce)(float) = pion_fn_p146_f32_ceil;
  float (*volatile ff_tr)(float) = pion_fn_p146_f32_trunc;
  double (*volatile fd_fl)(double) = pion_fn_p146_f64_floor;
  double (*volatile fd_ce)(double) = pion_fn_p146_f64_ceil;
  double (*volatile fd_tr)(double) = pion_fn_p146_f64_trunc;

  const uint32_t f32_in[] = {
    0x00000000u, 0x80000000u, 0x3f000000u, 0xbf000000u,
    0x4affffffu, 0xcaffffffu, 0x4b000000u, 0xcb000000u,
    0x4f000000u, 0xcf000000u, 0x71800000u, 0xf1800000u,
    0x7f7fffffu, 0xff7fffffu, 0x7f800000u, 0xff800000u
  };
  const uint64_t f64_in[] = {
    0x0000000000000000ULL, 0x8000000000000000ULL,
    0x3fe0000000000000ULL, 0xbfe0000000000000ULL,
    0x432fffffffffffffULL, 0xc32fffffffffffffULL,
    0x4330000000000000ULL, 0xc330000000000000ULL,
    0x43e0000000000000ULL, 0xc3e0000000000000ULL,
    0x4630000000000000ULL, 0xc630000000000000ULL,
    0x7fefffffffffffffULL, 0xffefffffffffffffULL,
    0x7ff0000000000000ULL, 0xfff0000000000000ULL
  };

#if defined(__GLIBC__) && defined(FE_INVALID) && (defined(__x86_64__) || defined(__i386__))
  feenableexcept(FE_INVALID);
#endif
  for (size_t i = 0; i < sizeof(f32_in)/sizeof(f32_in[0]); i++) {
    float x = b2f32(f32_in[i]);
    feclearexcept(FE_ALL_EXCEPT);
    uint32_t g1 = f32b(ff_fl(x));
    if (fetestexcept(FE_INVALID)) { fprintf(stderr, "FE_INVALID f32 floor 0x%08x\n", f32_in[i]); return 1; }
    feclearexcept(FE_ALL_EXCEPT);
    uint32_t g2 = f32b(ff_ce(x));
    if (fetestexcept(FE_INVALID)) { fprintf(stderr, "FE_INVALID f32 ceil 0x%08x\n", f32_in[i]); return 2; }
    feclearexcept(FE_ALL_EXCEPT);
    uint32_t g3 = f32b(ff_tr(x));
    if (fetestexcept(FE_INVALID)) { fprintf(stderr, "FE_INVALID f32 trunc 0x%08x\n", f32_in[i]); return 3; }
    if (g1 != f32b(floorf(x)) || g2 != f32b(ceilf(x)) || g3 != f32b(truncf(x))) {
      fprintf(stderr, "f32 libm mismatch on 0x%08x\n", f32_in[i]);
      return 4;
    }
  }
  for (size_t i = 0; i < sizeof(f64_in)/sizeof(f64_in[0]); i++) {
    double x = b2f64(f64_in[i]);
    feclearexcept(FE_ALL_EXCEPT);
    uint64_t g1 = f64b(fd_fl(x));
    if (fetestexcept(FE_INVALID)) { fprintf(stderr, "FE_INVALID f64 floor 0x%016llx\n", (unsigned long long)f64_in[i]); return 5; }
    feclearexcept(FE_ALL_EXCEPT);
    uint64_t g2 = f64b(fd_ce(x));
    if (fetestexcept(FE_INVALID)) { fprintf(stderr, "FE_INVALID f64 ceil 0x%016llx\n", (unsigned long long)f64_in[i]); return 6; }
    feclearexcept(FE_ALL_EXCEPT);
    uint64_t g3 = f64b(fd_tr(x));
    if (fetestexcept(FE_INVALID)) { fprintf(stderr, "FE_INVALID f64 trunc 0x%016llx\n", (unsigned long long)f64_in[i]); return 7; }
    if (g1 != f64b(floor(x)) || g2 != f64b(ceil(x)) || g3 != f64b(trunc(x))) {
      fprintf(stderr, "f64 libm mismatch on 0x%016llx\n", (unsigned long long)f64_in[i]);
      return 8;
    }
  }
  double (*volatile fd_dense)(double) = pion_fn_p146_dense64_floor;
  const uint64_t dense_in[] = {
    0x0000000000000000ULL, 0x3ff4000000000000ULL, 0xbfe0000000000000ULL,
    0x4630000000000000ULL, 0x7ff0000000000000ULL, 0xfff0000000000000ULL
  };
  for (size_t i = 0; i < sizeof(dense_in)/sizeof(dense_in[0]); i++) {
    double x = b2f64(dense_in[i]);
    double exp = x;
    for (int k = 0; k < 64; k++) exp = floor(exp + 0.125);
    feclearexcept(FE_ALL_EXCEPT);
    uint64_t got = f64b(fd_dense(x));
    if (fetestexcept(FE_INVALID)) { fprintf(stderr, "FE_INVALID dense64 0x%016llx\n", (unsigned long long)dense_in[i]); return 9; }
    if (got != f64b(exp)) { fprintf(stderr, "dense64 mismatch on 0x%016llx\n", (unsigned long long)dense_in[i]); return 10; }
  }
  if (f64b(pion_fn_p146_host_ffi_call(2.5)) != f64b(102.5)) {
    fprintf(stderr, "FFI collision: __qbe_fp_floor_d shadowed by backend helper\n");
    return 11;
  }
  return 0;
}
EOF
  cc -O2 "$TMP_DIR/p146_fenv.c" "$TMP_DIR/libp146ops.a" -lm -o "$TMP_DIR/p146_fenv"
  "$TMP_DIR/p146_fenv"

  # 3a. Two-object FFI non-collision regression: even if user Pion code exports and imports
  # the exact internal helper spelling `.Lqbe.fp.floor.d` across two objects, private symbol
  # identity in direct --obj keeps user FFI and backend helper 100% distinct (both fn orders).
  cat <<'EOF' > "$TMP_DIR/p146_ffi_provider.pion"
extern "C" fn provided(x : Double) -> Double = ".Lqbe.fp.floor.d" { x + 100.0 }
EOF
  cat <<'EOF' > "$TMP_DIR/p146_ffi_caller.pion"
extern "C" fn named(x : Double) -> Double = ".Lqbe.fp.floor.d"
pub fn dense_before(x : Double) -> Double {
  let mut y = x
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y
}
pub fn host_call(x : Double) -> Double { named(x) }
pub fn dense_after(x : Double) -> Double {
  let mut y = x
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y = (y + 0.125).floor()
  y
}
EOF
  cat <<'EOF' > "$TMP_DIR/p146_ffi_show.c"
#include <stdio.h>
extern double pion_fn_host_call(double), pion_fn_dense_before(double), pion_fn_dense_after(double);
int main(void) {
  double h = pion_fn_host_call(2.5);
  double b = pion_fn_dense_before(2.5);
  double a = pion_fn_dense_after(2.5);
  if (h != 102.5 || b != 2.0 || a != 2.0) {
    fprintf(stderr, "two-obj FFI collision: host=%g before=%g after=%g\n", h, b, a);
    return 1;
  }
  return 0;
}
EOF
  "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/p146_ffi_provider.o" "$TMP_DIR/p146_ffi_provider.pion"
  "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/p146_ffi_caller.o" "$TMP_DIR/p146_ffi_caller.pion"
  cc -O2 "$TMP_DIR/p146_ffi_show.c" "$TMP_DIR/p146_ffi_caller.o" "$TMP_DIR/p146_ffi_provider.o" -lm -o "$TMP_DIR/p146_ffi_show"
  "$TMP_DIR/p146_ffi_show"
fi

# 3b. Verify x86_64 dense64 uses TU-local assembler-private helper (bounded code size, 0 libm calls, no C-symbol collision)
"$PIONC" build --release --target amd64_sysv --emit-asm "$TMP_DIR/p146_x64_ops.s" "$TMP_DIR/p146_ops.pion"
if grep -E 'callq?[[:space:]]+_?(floor|ceil|trunc|pion_math_floor|pion_math_ceil)f?([^A-Za-z0-9_]|$)' "$TMP_DIR/p146_x64_ops.s"; then
  echo "FAIL: x86_64 asm still emits libm floor/ceil/trunc call!"
  exit 1
fi
grep -q '^\.Lqbe\.fp\.floor\.d:' "$TMP_DIR/p146_x64_ops.s" || { echo "FAIL: x86_64 dense64 missing TU-local .Lqbe.fp.floor.d helper"; exit 1; }
if grep -Eq '\.globl[[:space:]]+\.Lqbe\.fp\.floor\.d' "$TMP_DIR/p146_x64_ops.s"; then
  echo "FAIL: .Lqbe.fp.floor.d must be TU-local (not .globl)"
  exit 1
fi
grep -Eq 'callq?[[:space:]]+\.Lqbe\.fp\.floor\.d' "$TMP_DIR/p146_x64_ops.s" || { echo "FAIL: x86_64 dense64 did not call .Lqbe.fp.floor.d"; exit 1; }

# 4. Persistent per-operation RV64 gate (distinguishes floor vs ceil vs trunc + operand order + sNaN fold)
"$PIONC" build --release --target rv64 --emit-asm "$TMP_DIR/p146_rv64_ops.s" "$TMP_DIR/p146_ops.pion"
if grep -E '(call|tail)[[:space:]]+_?(floor|ceil|trunc|pion_math_floor|pion_math_ceil)f?([^A-Za-z0-9_]|$)' "$TMP_DIR/p146_rv64_ops.s"; then
  echo "FAIL: RV64 asm still emits libm floor/ceil/trunc call!"
  exit 1
fi
awk '
function check_fn(name, body,    reg, adj) {
  if (name == "pion_fn_p146_f32_floor") {
    if (body !~ /fcvt\.w\.s/ || body !~ /fcvt\.s\.w/ || body !~ /fgt\.s/ || body !~ /subw/ || body !~ /sltu/ || body !~ /fmv\.w\.x/) { print "FAIL: rv64 f32_floor missing ops"; exit 1 }
    if (match(body, /fcvt\.s\.w[ \t]+([a-z0-9]+)/)) {
      reg = substr(body, RSTART, RLENGTH); sub(/^fcvt\.s\.w[ \t]+/, "", reg)
      if (!match(body, "fgt\\.s[ \t]+[a-z0-9]+,[ \t]*" reg ",")) { print "FAIL: rv64 f32_floor fgt.s operand order wrong"; exit 1 }
      adj = substr(body, RSTART, RLENGTH); sub(/^fgt\.s[ \t]+/, "", adj); sub(/,.*$/, "", adj)
      if (body !~ ("subw[ \t]+[a-z0-9]+,[ \t]*[a-z0-9]+,[ \t]*" adj "([^a-z0-9]|$)")) { print "FAIL: rv64 f32_floor missing subw adj"; exit 1 }
    }
    seen_f32_fl = 1
  } else if (name == "pion_fn_p146_f32_ceil") {
    if (body !~ /fcvt\.w\.s/ || body !~ /fcvt\.s\.w/ || body !~ /fgt\.s/ || body !~ /addw/ || body !~ /sltu/ || body !~ /fmv\.w\.x/) { print "FAIL: rv64 f32_ceil missing ops"; exit 1 }
    if (match(body, /fcvt\.s\.w[ \t]+([a-z0-9]+)/)) {
      reg = substr(body, RSTART, RLENGTH); sub(/^fcvt\.s\.w[ \t]+/, "", reg)
      if (!match(body, "fgt\\.s[ \t]+[a-z0-9]+,[ \t]*[a-z0-9]+,[ \t]*" reg "([^a-z0-9]|$)")) { print "FAIL: rv64 f32_ceil fgt.s operand order wrong"; exit 1 }
      adj = substr(body, RSTART, RLENGTH); sub(/^fgt\.s[ \t]+/, "", adj); sub(/,.*$/, "", adj)
      if (body !~ ("addw[ \t]+[a-z0-9]+,[ \t]*[a-z0-9]+,[ \t]*" adj "([^a-z0-9]|$)")) { print "FAIL: rv64 f32_ceil missing addw adj"; exit 1 }
    }
    seen_f32_ce = 1
  } else if (name == "pion_fn_p146_f32_trunc") {
    if (body !~ /fcvt\.w\.s/ || body !~ /fcvt\.s\.w/ || body !~ /sltu/ || body !~ /fmv\.w\.x/) { print "FAIL: rv64 f32_trunc missing ops"; exit 1 }
    if (body ~ /fgt\.s/ || body ~ /addw/) { print "FAIL: rv64 f32_trunc must not emit fgt.s/addw"; exit 1 }
    seen_f32_tr = 1
  } else if (name == "pion_fn_p146_f64_floor") {
    if (body !~ /fcvt\.l\.d/ || body !~ /fcvt\.d\.l/ || body !~ /fgt\.d/ || body !~ /sub[ \t]/ || body !~ /sltu/ || body !~ /fmv\.d\.x/) { print "FAIL: rv64 f64_floor missing ops"; exit 1 }
    if (match(body, /fcvt\.d\.l[ \t]+([a-z0-9]+)/)) {
      reg = substr(body, RSTART, RLENGTH); sub(/^fcvt\.d\.l[ \t]+/, "", reg)
      if (!match(body, "fgt\\.d[ \t]+[a-z0-9]+,[ \t]*" reg ",")) { print "FAIL: rv64 f64_floor fgt.d operand order wrong"; exit 1 }
      adj = substr(body, RSTART, RLENGTH); sub(/^fgt\.d[ \t]+/, "", adj); sub(/,.*$/, "", adj)
      if (body !~ ("sub[ \t]+[a-z0-9]+,[ \t]*[a-z0-9]+,[ \t]*" adj "([^a-z0-9]|$)")) { print "FAIL: rv64 f64_floor missing sub adj"; exit 1 }
    }
    seen_f64_fl = 1
  } else if (name == "pion_fn_p146_f64_ceil") {
    if (body !~ /fcvt\.l\.d/ || body !~ /fcvt\.d\.l/ || body !~ /fgt\.d/ || body !~ /add[ \t]/ || body !~ /sltu/ || body !~ /fmv\.d\.x/) { print "FAIL: rv64 f64_ceil missing ops"; exit 1 }
    if (match(body, /fcvt\.d\.l[ \t]+([a-z0-9]+)/)) {
      reg = substr(body, RSTART, RLENGTH); sub(/^fcvt\.d\.l[ \t]+/, "", reg)
      if (!match(body, "fgt\\.d[ \t]+[a-z0-9]+,[ \t]*[a-z0-9]+,[ \t]*" reg "([^a-z0-9]|$)")) { print "FAIL: rv64 f64_ceil fgt.d operand order wrong"; exit 1 }
      adj = substr(body, RSTART, RLENGTH); sub(/^fgt\.d[ \t]+/, "", adj); sub(/,.*$/, "", adj)
      if (body !~ ("add[ \t]+[a-z0-9]+,[ \t]*[a-z0-9]+,[ \t]*" adj "([^a-z0-9]|$)")) { print "FAIL: rv64 f64_ceil missing add adj"; exit 1 }
    }
    seen_f64_ce = 1
  } else if (name == "pion_fn_p146_f64_trunc") {
    if (body !~ /fcvt\.l\.d/ || body !~ /fcvt\.d\.l/ || body !~ /sltu/ || body !~ /fmv\.d\.x/) { print "FAIL: rv64 f64_trunc missing ops"; exit 1 }
    if (body ~ /fgt\.d/) { print "FAIL: rv64 f64_trunc must not emit fgt.d"; exit 1 }
    seen_f64_tr = 1
  } else if (name == "pion_fn_p146_rv_fold_check") {
    if (body ~ /fcvt/ || body !~ /9221120253147217921/) { print "FAIL: rv64 constant fold check failed"; exit 1 }
    seen_fold = 1
  }
}
/^pion_fn_p146_.*:/ {
  if (cur != "") check_fn(cur, buf)
  cur = $1; sub(/:$/, "", cur); buf = ""
  next
}
/^\.size[ \t]/ {
  if (cur != "") { check_fn(cur, buf); cur = ""; buf = "" }
  next
}
{ if (cur != "") buf = buf "\n" $0 }
END {
  if (cur != "") check_fn(cur, buf)
  if (!seen_f32_fl || !seen_f32_ce || !seen_f32_tr || !seen_f64_fl || !seen_f64_ce || !seen_f64_tr || !seen_fold) {
    print "FAIL: missing one or more RV64 p146_ops functions"
    exit 1
  }
}
' "$TMP_DIR/p146_rv64_ops.s"

# Optional RV64 QEMU execution when riscv64 cross-gcc + qemu-riscv64 are installed
if command -v riscv64-linux-gnu-gcc >/dev/null 2>&1 && command -v qemu-riscv64 >/dev/null 2>&1; then
  cat <<'EOF' > "$TMP_DIR/p146_rv64_run.c"
#include <fenv.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern float pion_fn_p146_f32_floor(float);
extern float pion_fn_p146_f32_ceil(float);
extern float pion_fn_p146_f32_trunc(float);
extern double pion_fn_p146_f64_floor(double);
extern double pion_fn_p146_f64_ceil(double);
extern double pion_fn_p146_f64_trunc(double);
extern double pion_fn_p146_dense64_floor(double);
extern double pion_fn_p146_host_ffi_call(double);

double __qbe_fp_floor_d(double x) { return x + 100.0; }
static uint32_t f32b(float x) { uint32_t u; memcpy(&u, &x, 4); return u; }
static float b2f32(uint32_t u) { float x; memcpy(&x, &u, 4); return x; }
static uint64_t f64b(double x) { uint64_t u; memcpy(&u, &x, 8); return u; }
static double b2f64(uint64_t u) { double x; memcpy(&x, &u, 8); return x; }
int main(void) {
  const uint32_t s_in[] = {0x00000000u, 0x80000000u, 0x3f000000u, 0xbf000000u, 0x3fc00000u, 0xbfc00000u, 0x4b000000u, 0x71800000u, 0x7f800000u, 0xff800000u};
  for (size_t i = 0; i < sizeof(s_in)/4; i++) {
    float x = b2f32(s_in[i]);
    feclearexcept(FE_ALL_EXCEPT);
    if (f32b(pion_fn_p146_f32_floor(x)) != f32b(floorf(x)) || fetestexcept(FE_INVALID)) return 1;
    feclearexcept(FE_ALL_EXCEPT);
    if (f32b(pion_fn_p146_f32_ceil(x)) != f32b(ceilf(x)) || fetestexcept(FE_INVALID)) return 2;
    feclearexcept(FE_ALL_EXCEPT);
    if (f32b(pion_fn_p146_f32_trunc(x)) != f32b(truncf(x)) || fetestexcept(FE_INVALID)) return 3;
  }
  if (f32b(pion_fn_p146_f32_floor(b2f32(0x7f800001u))) != 0x7fc00001u) return 4;
  if (f32b(pion_fn_p146_f32_ceil(b2f32(0xff800001u))) != 0xffc00001u) return 5;
  if (f64b(pion_fn_p146_f64_floor(b2f64(0x7ff0000000000001ULL))) != 0x7ff8000000000001ULL) return 6;
  if (f64b(pion_fn_p146_f64_trunc(b2f64(0xfff0000000000001ULL))) != 0xfff8000000000001ULL) return 7;
  const uint64_t d_in[] = {0x0000000000000000ULL, 0x8000000000000000ULL, 0x3fe0000000000000ULL, 0xbfe0000000000000ULL, 0x3ff8000000000000ULL, 0xbff8000000000000ULL, 0x4630000000000000ULL, 0x7ff0000000000000ULL, 0xfff0000000000000ULL};
  for (size_t i = 0; i < sizeof(d_in)/8; i++) {
    double x = b2f64(d_in[i]);
    feclearexcept(FE_ALL_EXCEPT);
    if (f64b(pion_fn_p146_f64_floor(x)) != f64b(floor(x)) || fetestexcept(FE_INVALID)) return 8;
    feclearexcept(FE_ALL_EXCEPT);
    if (f64b(pion_fn_p146_f64_ceil(x)) != f64b(ceil(x)) || fetestexcept(FE_INVALID)) return 9;
    feclearexcept(FE_ALL_EXCEPT);
    if (f64b(pion_fn_p146_f64_trunc(x)) != f64b(trunc(x)) || fetestexcept(FE_INVALID)) return 10;
  }
  return 0;
}
EOF
  riscv64-linux-gnu-gcc -static -O2 "$TMP_DIR/p146_rv64_run.c" "$TMP_DIR/p146_rv64_ops.s" -lm -o "$TMP_DIR/p146_rv64_bin"
  qemu-riscv64 "$TMP_DIR/p146_rv64_bin"
fi

# 5. Wasm32 parity (if node is available)
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 --release "$TMP_DIR/p146_round.pion" -o "$TMP_DIR/p146.wasm"
  node "$WASM_RT" "$TMP_DIR/p146.wasm" > "$TMP_DIR/out_wasm.txt"
  cmp -s "$TMP_DIR/out_rel.txt" "$TMP_DIR/out_wasm.txt" || {
    echo "FAIL: native != wasm32 output"
    diff -u "$TMP_DIR/out_rel.txt" "$TMP_DIR/out_wasm.txt" || true
    exit 1
  }
  # Also verify Wasm32 dev + DEFAULT release (with wasm-opt) + no-wasm-opt release parity on literal+expr+dynamic sNaN
  "$PIONC" build --target wasm32 "$TMP_DIR/p146_const_nan.pion" -o "$TMP_DIR/p146_cn_dev.wasm"
  [ "$(node "$WASM_RT" "$TMP_DIR/p146_cn_dev.wasm" --wasm)" = "const_nan_ok" ] || { echo "FAIL: wasm32 dev const sNaN parity"; exit 1; }
  "$PIONC" build --target wasm32 --release "$TMP_DIR/p146_const_nan.pion" -o "$TMP_DIR/p146_cn_rel_opt.wasm"
  [ "$(node "$WASM_RT" "$TMP_DIR/p146_cn_rel_opt.wasm" --wasm)" = "const_nan_ok" ] || { echo "FAIL: wasm32 default release (wasm-opt) const sNaN parity"; exit 1; }
  PION_NO_WASM_OPT=1 "$PIONC" build --target wasm32 --release "$TMP_DIR/p146_const_nan.pion" -o "$TMP_DIR/p146_cn_rel.wasm"
  [ "$(node "$WASM_RT" "$TMP_DIR/p146_cn_rel.wasm" --wasm)" = "const_nan_ok" ] || { echo "FAIL: wasm32 release (no-wasm-opt) const sNaN parity"; exit 1; }
  echo "PASS: p146_fp_round_native_wasm (Native dev+rel == Wasm32 bit-for-bit, default wasm-opt sNaN quiet parity, 0 FE_INVALID, dense64, RV64 per-op gate, 0 libm calls)"
else
  echo "PASS: p146_fp_round_native_wasm (Native dev+rel bit-for-bit, sNaN quiet parity, 0 FE_INVALID, RV64 per-op gate, 0 libm calls; node unavailable)"
fi
