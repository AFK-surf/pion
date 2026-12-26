#!/bin/sh
# End-to-end verification for the `f32` batch primitives
# `simd_lerp_f32`, `simd_add_scaled_sum_f32`, `simd_floor_sum_update_f32` (SPEC.md §4.2).
# Verifies:
#   1. Every lane bit-for-bit equal to a literal per-element IEEE-754 binary32
#      Pion reference (independent bit-level floor) across n = 0..257 + 600,
#      -0.0 / subnormals / +-Inf / NaN payloads (canonical 0x7fc00000), the
#      anti-FMA discriminators, dst == base / l == r / dst == w aliasing and
#      partial dst/input overlap (forward element order), with the same hash on
#      Native libpionrt_simd.a (release), Native QBE scalar fallback
#      (PION_RT_SIMD_LIB=0), Native dev, and Wasm32 +simd128 dev and --release.
#   2. n < 0 panics (pion_panic_oob(n, 0)) on Native and traps on Wasm32 before
#      any write.
#   3. Separate archive member: only f32v callers link pion_simd_f32.o; Wasm32
#      0 imports with --wasm-trap-panic, v128 present, wasm-opt
#      --disable-relaxed-simd validates; a module without the primitives has no
#      SIMD instruction (structured decoder, not a byte search).
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_simd_f32v_e2e.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

if [ ! -x "$PIONC" ]; then
  echo "error: pionc binary not found or not executable: $PIONC" >&2
  exit 1
fi

cat > "$TMP_DIR/f32v.pion" <<'EOF'
fn fb(u : UInt) -> Float { u.reinterpret_as_float() }

fn bits(v : Float) -> UInt { v.reinterpret_as_uint() }

fn canon(v : Float) -> Float { if v.is_nan() { fb(0x7FC00000U) } else { v } }

// Independent bit-level floor (musl floorf).
fn ref_floor(x : Float) -> Float {
  let u = bits(x)
  let e = ((u >> 23) & 255U).reinterpret_as_int() - 127
  if e >= 23 { return x }
  if e >= 0 {
    let m = 0x007FFFFFU >> e
    if (u & m) == 0U { return x }
    let mut v = u
    if (u >> 31) != 0U { v = v + m }
    return fb(v & m.lnot())
  }
  if (u >> 31) == 0U { return fb(0U) }
  if (u << 1) != 0U { return fb(0xBF800000U) }
  x
}

fn ref_lerp(a : Float, b : Float, w : Float) -> Float {
  let u = a * fb(bits(w) ^ 0x80000000U)
  let v = a + u
  let z = b * w
  canon(v + z)
}

fn ref_scaled(base : Float, l : Float, r : Float, k : Float) -> Float {
  let s = l + r
  let t = s * k
  canon(base + t)
}

fn ref_floor_upd(base : Float, l : Float, r : Float, bias : Float, k : Float, sub : Bool) -> Float {
  let s = l + r
  let u = if (bits(bias) & 0x7FFFFFFFU) == 0U { s } else { s + bias }
  let t = ref_floor(u * k)
  let res = if sub { base - t } else { base + t }
  canon(res)
}

fn rng(seed : FixedArray[UInt]) -> UInt {
  let mut x = seed[0]
  x = x ^ (x << 13)
  x = x ^ (x >> 17)
  x = x ^ (x << 5)
  seed[0] = x
  x
}

fn edge(i : Int) -> Float {
  let es : FixedArray[UInt] = [
    0x00000000U, 0x80000000U, 0x3F800000U, 0xBF800000U, 0x3F000000U, 0xBF000000U,
    0x3FC00000U, 0xBFC00000U, 0x00000001U, 0x80000001U, 0x007FFFFFU, 0x807FFFFFU,
    0x00800000U, 0x80800000U, 0x7F7FFFFFU, 0xFF7FFFFFU, 0x7F800000U, 0xFF800000U,
    0x7FC00000U, 0xFFC00000U, 0x7F800001U, 0xFF800001U, 0x7FBFFFFFU, 0x7FC0DEADU,
    0x4AFFFFFEU, 0xCAFFFFFEU, 0x4AFFFFFFU, 0xCAFFFFFFU, 0x4B000000U, 0xCB000000U,
    0x3EFFFFFFU, 0xBEFFFFFFU, 0x3F7FFFFFU, 0xBF7FFFFFU, 0x3F800001U, 0x3F7FFFFEU,
  ]
  fb(es[i % es.length()])
}

fn rand_val(seed : FixedArray[UInt]) -> Float {
  let r = rng(seed)
  let sel = r & 7U
  if sel == 0U { return edge((r >> 8).reinterpret_as_int()) }
  if sel == 1U { return fb(rng(seed)) }
  let mant = rng(seed) & 0x007FFFFFU
  let ex = 100U + ((r >> 8) % 60U)
  fb(((r >> 31) << 31) | (ex << 23) | mant)
}

fn hash(h : UInt, v : Float) -> UInt { (h ^ bits(v)) * 16777619U }

fn check(got : FixedArray[Float], want : FixedArray[Float], what : String, round : Int) -> Unit {
  let mut i = 0
  while i < got.length() {
    if bits(got[i]) != bits(want[i]) {
      panic(what + " round " + round.to_string() + " lane " + i.to_string() + ": got " +
        bits(got[i]).to_string() + " want " + bits(want[i]).to_string())
    }
    i = i + 1
  }
}

fn copy_into(dst : FixedArray[Float], src : FixedArray[Float]) -> Unit {
  let mut i = 0
  while i < dst.length() { dst[i] = src[i]; i = i + 1 }
}

fn main(world : World) -> Unit {
  let cap = 600
  let a : FixedArray[Float] = FixedArray::make(cap, 0.0f)
  let b : FixedArray[Float] = FixedArray::make(cap, 0.0f)
  let w : FixedArray[Float] = FixedArray::make(cap, 0.0f)
  let d : FixedArray[Float] = FixedArray::make(cap, 0.0f)
  let r : FixedArray[Float] = FixedArray::make(cap, 0.0f)
  let buf : FixedArray[Float] = FixedArray::make(cap + 16, 0.0f)
  let rbuf : FixedArray[Float] = FixedArray::make(cap + 16, 0.0f)
  let pa = unsafe { fixed_array_data_ptr(a) }
  let pb = unsafe { fixed_array_data_ptr(b) }
  let pw = unsafe { fixed_array_data_ptr(w) }
  let pd = unsafe { fixed_array_data_ptr(d) }
  let pbuf = unsafe { fixed_array_data_ptr(buf) }
  let seed : FixedArray[UInt] = [0x9E3779B9U]
  let mut h : UInt = 2166136261U

  // Anti-FMA discriminators over 17 lanes (wide blocks + 4-lane blocks + tail).
  let mut i = 0
  while i < 17 {
    a[i] = -1.0f
    b[i] = fb(0x3F800001U)
    w[i] = 0.0f
    d[i] = fb(0xDEADBEEFU)
    i = i + 1
  }
  unsafe { simd_add_scaled_sum_f32(pd, pa, pb, pw, fb(0x3F7FFFFEU), 17) }
  i = 0
  while i < 17 {
    if bits(d[i]) != 0U { panic("add_scaled_sum anti-FMA lane " + i.to_string() + " = " + bits(d[i]).to_string()) }
    i = i + 1
  }
  i = 0
  while i < 17 {
    a[i] = fb(0x3F800001U)
    b[i] = 0.0f
    w[i] = fb(0x3F7FFFFEU)
    i = i + 1
  }
  unsafe { simd_lerp_f32(pd, pa, pb, pw, 17) }
  i = 0
  while i < 17 {
    if bits(d[i]) != 0x34000000U { panic("lerp anti-FMA lane " + i.to_string() + " = " + bits(d[i]).to_string()) }
    i = i + 1
  }

  // n == 0 touches nothing.
  unsafe { simd_lerp_f32(ptr_null(), ptr_null(), ptr_null(), ptr_null(), 0) }
  unsafe { simd_add_scaled_sum_f32(ptr_null(), ptr_null(), ptr_null(), ptr_null(), 1.0f, 0) }
  unsafe { simd_floor_sum_update_f32(ptr_null(), ptr_null(), ptr_null(), ptr_null(), 1.0f, 1.0f, true, 0) }

  let lens : FixedArray[Int] = [0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 32, 33, 257]
  let scalars : FixedArray[UInt] = [
    0x00000000U, 0x80000000U, 0x3F800000U, 0xBF800000U, 0x3F000000U, 0x41200000U,
    0x3DCCCCCDU, 0xC2C80000U, 0x00000001U, 0x7F800000U, 0xFF800000U, 0x7FC00000U,
    0x7F800001U, 0x7F7FFFFFU, 0x3F7FFFFEU, 0xBE99999AU,
  ]
  let shifts : FixedArray[Int] = [-5, -3, -1, 1, 2, 3, 4, 5]
  let mut lanes = 0
  let pairs : FixedArray[Int] = FixedArray::make(9, 0)
  let mut round = 0
  while round < 120 {
    let n = if round >= 100 { cap } else { lens[round % lens.length()] }
    i = 0
    while i < cap {
      a[i] = rand_val(seed)
      b[i] = rand_val(seed)
      w[i] = rand_val(seed)
      d[i] = fb(rng(seed))
      i = i + 1
    }
    let mut k = fb(scalars[(round / 3) % scalars.length()])
    let mut bias = fb(scalars[(round / 7) % scalars.length()])
    if round % 5 == 4 { k = rand_val(seed) }
    if round % 11 == 10 { bias = rand_val(seed) }
    let sub = (round % 2) == 1

    copy_into(r, d)
    i = 0
    while i < n { r[i] = ref_lerp(a[i], b[i], w[i]); i = i + 1 }
    unsafe { simd_lerp_f32(pd, pa, pb, pw, n) }
    check(d, r, "lerp", round)

    i = 0
    while i < n { r[i] = ref_scaled(a[i], b[i], w[i], k); i = i + 1 }
    unsafe { simd_add_scaled_sum_f32(pd, pa, pb, pw, k, n) }
    check(d, r, "add_scaled_sum", round)

    i = 0
    while i < n { r[i] = ref_floor_upd(a[i], b[i], w[i], bias, k, sub); i = i + 1 }
    unsafe { simd_floor_sum_update_f32(pd, pa, pb, pw, bias, k, sub, n) }
    check(d, r, "floor_sum_update", round)
    i = 0
    while i < n { r[i] = ref_floor_upd(a[i], b[i], w[i], bias, k, !sub); i = i + 1 }
    unsafe { simd_floor_sum_update_f32(pd, pa, pb, pw, bias, k, !sub, n) }
    check(d, r, "floor_sum_update(!sub)", round)
    i = 0
    while i < cap { h = hash(h, d[i]); i = i + 1 }

    // dst == base (old lane values) with mirrored l == r
    copy_into(d, a)
    copy_into(r, d)
    i = 0
    while i < n { r[i] = ref_floor_upd(a[i], b[i], b[i], bias, k, sub); i = i + 1 }
    unsafe { simd_floor_sum_update_f32(pd, pd, pb, pb, bias, k, sub, n) }
    check(d, r, "floor_sum_update(dst==base, l==r)", round)
    copy_into(d, a)
    copy_into(r, d)
    i = 0
    while i < n { r[i] = ref_scaled(a[i], b[i], b[i], k); i = i + 1 }
    unsafe { simd_add_scaled_sum_f32(pd, pd, pb, pb, k, n) }
    check(d, r, "add_scaled_sum(dst==base, l==r)", round)
    copy_into(d, w)
    copy_into(r, d)
    i = 0
    while i < n { r[i] = ref_lerp(a[i], b[i], w[i]); i = i + 1 }
    unsafe { simd_lerp_f32(pd, pa, pb, pd, n) }
    check(d, r, "lerp(dst==w)", round)
    i = 0
    while i < cap { h = hash(h, d[i]); i = i + 1 }

    // Partial dst/input overlap: forward element-by-element order; rounds
    // rotate all 9 (op, overlapped input slot) pairs.
    if n <= cap - 8 {
      let sh = shifts[round % 8]
      let op = round % 3
      let slot = (round / 3) % 3
      i = 0
      while i < cap + 16 { buf[i] = rand_val(seed); i = i + 1 }
      copy_into(rbuf, buf)
      let src = unsafe { ptr_offset(pbuf, 32L) }
      let dstp = unsafe { ptr_offset(pbuf, (32 + sh * 4).to_int64()) }
      let in0 = if slot == 0 { src } else { pa }
      let in1 = if slot == 1 { src } else { pb }
      let in2 = if slot == 2 { src } else { pw }
      i = 0
      while i < n {
        let s = rbuf[8 + i]
        let x0 = if slot == 0 { s } else { a[i] }
        let x1 = if slot == 1 { s } else { b[i] }
        let x2 = if slot == 2 { s } else { w[i] }
        let v = if op == 0 {
          ref_lerp(x0, x1, x2)
        } else if op == 1 {
          ref_scaled(x0, x1, x2, k)
        } else {
          ref_floor_upd(x0, x1, x2, bias, k, sub)
        }
        rbuf[8 + sh + i] = v
        i = i + 1
      }
      if op == 0 {
        unsafe { simd_lerp_f32(dstp, in0, in1, in2, n) }
      } else if op == 1 {
        unsafe { simd_add_scaled_sum_f32(dstp, in0, in1, in2, k, n) }
      } else {
        unsafe { simd_floor_sum_update_f32(dstp, in0, in1, in2, bias, k, sub, n) }
      }
      check(buf, rbuf, "partial overlap", round)
      pairs[op * 3 + slot] = pairs[op * 3 + slot] + 1
      i = 0
      while i < cap + 16 { h = hash(h, buf[i]); i = i + 1 }
    }
    lanes = lanes + 8 * n
    round = round + 1
  }
  i = 0
  while i < 9 {
    if pairs[i] == 0 { panic("partial overlap pair " + i.to_string() + " never exercised") }
    i = i + 1
  }
  io_println(world, "F32V_OK lanes=" + lanes.to_string() + " hash=" + h.to_string())
}
EOF

cat > "$TMP_DIR/f32v_neg.pion" <<'EOF'
fn main(world : World) -> Unit {
  let d : FixedArray[Float] = [1.5f, 2.5f, 3.5f, 4.5f]
  let p = unsafe { fixed_array_data_ptr(d) }
  io_println(world, "before")
  unsafe { simd_lerp_f32(p, p, p, p, -3) }
  io_println(world, "after " + d[0].to_string())
}
EOF

cat > "$TMP_DIR/f32v_0imp.pion" <<'EOF'
pub extern "C" fn run_f32v(mode : Int) -> Int {
  let d : FixedArray[Float] = [1.0f, 2.0f, 3.0f, 4.0f, 5.0f]
  let a : FixedArray[Float] = [0.5f, 0.25f, -0.0f, 7.0f, 8.0f]
  let p = unsafe { fixed_array_data_ptr(d) }
  let q = unsafe { fixed_array_data_ptr(a) }
  let n = if mode == 1 { -1 } else if mode == 2 { 1073741824 } else { 5 }
  unsafe { simd_lerp_f32(p, q, p, q, n) }
  unsafe { simd_add_scaled_sum_f32(p, p, q, q, 0.5f, n) }
  unsafe { simd_floor_sum_update_f32(p, p, q, p, -0.0f, 2.0f, true, n) }
  (d[0] * 1000.0f).to_int() + (d[4] * 10.0f).to_int()
}

pub extern "C" fn intact() -> Int { 1 }
EOF

cat > "$TMP_DIR/plain.pion" <<'EOF'
fn main(world : World) -> Unit {
  let xs : FixedArray[Float] = [1.0f, 2.0f]
  io_println(world, (xs[0] + xs[1]).to_string())
}
EOF

echo "=== 1. Native libpionrt_simd.a / QBE scalar fallback / dev + Wasm32 dev / release parity ==="
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$TMP_DIR/cas_simd" "$PIONC" build --release -o "$TMP_DIR/f32v_simd" "$TMP_DIR/f32v.pion"
PION_KEEP_NATIVE_SSA=1 PION_RT_SIMD_LIB=0 PION_CACHE_DIR="$TMP_DIR/cas_scalar" "$PIONC" build --release -o "$TMP_DIR/f32v_scalar" "$TMP_DIR/f32v.pion"
"$PIONC" build -o "$TMP_DIR/f32v_dev" "$TMP_DIR/f32v.pion"
"$PIONC" build --target wasm32 -o "$TMP_DIR/f32v_dev.wasm" "$TMP_DIR/f32v.pion"
"$PIONC" build --target wasm32 --release -o "$TMP_DIR/f32v_rel.wasm" "$TMP_DIR/f32v.pion"

SIMD_OUT="$("$TMP_DIR/f32v_simd")"
SCALAR_OUT="$("$TMP_DIR/f32v_scalar")"
DEV_OUT="$("$TMP_DIR/f32v_dev")"
echo "Native SIMD:   $SIMD_OUT"
echo "Native Scalar: $SCALAR_OUT"
echo "Native dev:    $DEV_OUT"
case "$SIMD_OUT" in
  F32V_OK*) ;;
  *) echo "FAIL: unexpected f32v output: $SIMD_OUT" >&2; exit 1 ;;
esac
[ "$SIMD_OUT" = "$SCALAR_OUT" ] || { echo "FAIL: f32v Native SIMD != Native QBE scalar" >&2; exit 1; }
[ "$SIMD_OUT" = "$DEV_OUT" ] || { echo "FAIL: f32v Native release != Native dev" >&2; exit 1; }

RT_LIB_E2E="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
SIMD_LIB_E2E="$(dirname "$RT_LIB_E2E")/libpionrt_simd.a"
if [ -s "$SIMD_LIB_E2E" ]; then
  if ! grep -Eq 'call \$pion_simd_lerp_f32\(' "$TMP_DIR/cas_simd/ssa/"*.ssa 2>/dev/null ||
     grep -Eq '^function \$pion_simd_lerp_f32\(' "$TMP_DIR/cas_simd/ssa/"*.ssa 2>/dev/null; then
    echo "FAIL: default build did not leave pion_simd_lerp_f32 external for libpionrt_simd.a" >&2
    exit 1
  fi
fi
for f in lerp_f32 add_scaled_sum_f32 floor_sum_update_f32; do
  if ! grep -Eq "^function \\\$pion_simd_$f\\(" "$TMP_DIR/cas_scalar/ssa/"*.ssa 2>/dev/null; then
    echo "FAIL: PION_RT_SIMD_LIB=0 build did not emit scalar pion_simd_$f fallback" >&2
    exit 1
  fi
done
if [ -s "$SIMD_LIB_E2E" ] && command -v nm >/dev/null 2>&1; then
  "$PIONC" build --release -o "$TMP_DIR/plain" "$TMP_DIR/plain.pion"
  for f in lerp_f32 add_scaled_sum_f32 floor_sum_update_f32; do
    nm "$TMP_DIR/f32v_simd" 2>/dev/null | grep -Eq " [Tt] _?pion_simd_$f\$" ||
      { echo "FAIL: f32v_simd missing linked pion_simd_$f" >&2; exit 1; }
    if nm "$TMP_DIR/plain" 2>/dev/null | grep -Eq " _?pion_simd_$f\$"; then
      echo "FAIL: plain binary pulled in pion_simd_$f" >&2
      exit 1
    fi
  done
  if nm "$TMP_DIR/f32v_simd" 2>/dev/null | grep -Eq ' _?pion_simd_(fill_rgba8|strip_line4|f32)$'; then
    echo "FAIL: f32v-only binary pulled in other libpionrt_simd.a members" >&2
    exit 1
  fi
  echo "PASS: f32v libpionrt_simd.a member linked only on demand (+0 B elsewhere)"
fi

if command -v node >/dev/null 2>&1; then
  WASM_DEV_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/f32v_dev.wasm")"
  WASM_REL_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/f32v_rel.wasm")"
  echo "Wasm32 dev:    $WASM_DEV_OUT"
  echo "Wasm32 rel:    $WASM_REL_OUT"
  [ "$WASM_DEV_OUT" = "$SIMD_OUT" ] || { echo "FAIL: f32v Wasm32 dev != Native" >&2; exit 1; }
  [ "$WASM_REL_OUT" = "$SIMD_OUT" ] || { echo "FAIL: f32v Wasm32 release != Native" >&2; exit 1; }
  echo "PASS: f32v 5-way bit-exact parity (Native SIMD == QBE scalar == Native dev == Wasm32 dev == Wasm32 release)"
fi

echo "=== 2. n < 0 fails closed ==="
"$PIONC" build -o "$TMP_DIR/f32v_neg" "$TMP_DIR/f32v_neg.pion"
PION_RT_SIMD_LIB=0 PION_CACHE_DIR="$TMP_DIR/cas_neg_scalar" "$PIONC" build -o "$TMP_DIR/f32v_neg_scalar" "$TMP_DIR/f32v_neg.pion"
for exe in f32v_neg f32v_neg_scalar; do
  if "$TMP_DIR/$exe" > "$TMP_DIR/$exe.out" 2> "$TMP_DIR/$exe.err"; then
    echo "FAIL: $exe did not panic on n < 0" >&2
    exit 1
  fi
  grep -q 'index -3 out of bounds (len 0)' "$TMP_DIR/$exe.err" ||
    { echo "FAIL: $exe wrong panic: $(cat "$TMP_DIR/$exe.err")" >&2; exit 1; }
  if grep -q after "$TMP_DIR/$exe.out"; then
    echo "FAIL: $exe continued after n < 0" >&2
    exit 1
  fi
done
echo "PASS: n < 0 -> pion_panic_oob(n, 0) (libpionrt_simd.a and QBE fallback)"

echo "=== 3. Wasm32 0-import +simd128 module, wasm-opt --disable-relaxed-simd, traps ==="
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/f32v_0imp.wasm" "$TMP_DIR/f32v_0imp.pion"
"$PIONC" build --target wasm32 --release -o "$TMP_DIR/plain.wasm" "$TMP_DIR/plain.pion"
WASM_OPT_BIN="${PION_WASM_OPT:-}"
if [ -z "$WASM_OPT_BIN" ] && command -v wasm-opt >/dev/null 2>&1; then
  WASM_OPT_BIN="$(command -v wasm-opt)"
fi
if [ -n "$WASM_OPT_BIN" ]; then
  "$WASM_OPT_BIN" -Oz --enable-bulk-memory --enable-sign-ext --enable-mutable-globals --enable-nontrapping-float-to-int --enable-simd --disable-relaxed-simd "$TMP_DIR/f32v_0imp.wasm" -o "$TMP_DIR/f32v_0imp_opt.wasm"
  echo "PASS: wasm-opt --enable-simd --disable-relaxed-simd -Oz validates"
fi
if command -v node >/dev/null 2>&1; then
  node - "$TMP_DIR/plain.wasm" "$TMP_DIR/f32v_0imp.wasm" "$TMP_DIR/f32v_0imp_opt.wasm" <<'NODE_EOF'
const fs = require('fs');
const [plain, ...mods] = process.argv.slice(2);

// Structured Wasm instruction decoder (same as tests/e2e/w1b_rgba8_kernels):
// only a real 0xFD opcode counts, never an immediate byte that happens to be 0xFD.
function readU32(buf, st) {
  let res = 0, shift = 0;
  while (true) {
    const b = buf[st.pos++];
    res |= (b & 0x7f) << shift;
    if ((b & 0x80) === 0) return res >>> 0;
    shift += 7;
  }
}

function skipSleb(buf, st) {
  while ((buf[st.pos++] & 0x80) !== 0) {}
}

// Strict Wasm instruction-boundary decoder for a single function body [pos..bodyEnd).
function decodeBody(buf, startPos, bodyEnd) {
  const st = { pos: startPos };
  const fdOps = [];
  const relaxedOps = [];
  while (st.pos < bodyEnd) {
    const op = buf[st.pos++];
    if (op === 0x02 || op === 0x03 || op === 0x04) {
      // block / loop / if: blocktype (0x40, valtype, or s33 typeidx)
      const bt = buf[st.pos];
      if (bt === 0x40 || bt === 0x7f || bt === 0x7e || bt === 0x7d || bt === 0x7c || bt === 0x7b) {
        st.pos++;
      } else {
        skipSleb(buf, st);
      }
    } else if (op === 0x0c || op === 0x0d || op === 0x10 || (op >= 0x20 && op <= 0x24)) {
      readU32(buf, st);
    } else if (op === 0x0e) {
      const n = readU32(buf, st);
      for (let i = 0; i <= n; i++) readU32(buf, st);
    } else if (op === 0x11) {
      readU32(buf, st); readU32(buf, st);
    } else if (op >= 0x28 && op <= 0x3e) {
      readU32(buf, st); readU32(buf, st); // memarg (align, offset)
    } else if (op === 0x3f || op === 0x40) {
      readU32(buf, st); // memory.size / memory.grow
    } else if (op === 0x41 || op === 0x42) {
      skipSleb(buf, st); // i32.const / i64.const
    } else if (op === 0x43) {
      st.pos += 4; // f32.const
    } else if (op === 0x44) {
      st.pos += 8; // f64.const
    } else if (op === 0xfc) {
      const sub = readU32(buf, st);
      if (sub === 8) { readU32(buf, st); readU32(buf, st); } // memory.init
      else if (sub === 9 || sub === 11) { readU32(buf, st); } // data.drop / memory.fill
      else if (sub === 10) { readU32(buf, st); readU32(buf, st); } // memory.copy
      else if (sub === 12 || sub === 14) { readU32(buf, st); readU32(buf, st); } // table.init/copy
      else if (sub >= 13 && sub <= 17) { readU32(buf, st); }
    } else if (op === 0xfd) {
      const sub = readU32(buf, st);
      fdOps.push(sub);
      if (sub >= 256) {
        relaxedOps.push(sub);
      } else if ((sub >= 0 && sub <= 11) || sub === 0x5c || sub === 0x5d) {
        readU32(buf, st); readU32(buf, st); // v128 load/store memarg
      } else if (sub >= 0x54 && sub <= 0x5b) {
        readU32(buf, st); readU32(buf, st); st.pos += 1; // v128 load/store_lane
      } else if (sub === 0x0c || sub === 0x0d) {
        st.pos += 16; // v128.const / i8x16.shuffle
      } else if (sub >= 0x15 && sub <= 0x22) {
        st.pos += 1; // extract_lane / replace_lane
      }
    }
    // All other single-byte opcodes (0x00, 0x01, 0x05, 0x0b, 0x0f, 0x1a, 0x1b, 0x45..0xc4) have no immediates
  }
  return { fdOps, relaxedOps };
}

function inspectWasm(buf) {
  const mod = new WebAssembly.Module(buf);
  const imports = WebAssembly.Module.imports(mod);
  const st = { pos: 8 };
  let v128Locals = 0;
  const allFdOps = [];
  const allRelaxedOps = [];
  while (st.pos < buf.length) {
    const secId = buf[st.pos++];
    const secLen = readU32(buf, st);
    const secEnd = st.pos + secLen;
    if (secId === 10) {
      const nFuncs = readU32(buf, st);
      for (let f = 0; f < nFuncs; f++) {
        const bodyLen = readU32(buf, st);
        const bodyEnd = st.pos + bodyLen;
        const nLocGroups = readU32(buf, st);
        for (let g = 0; g < nLocGroups; g++) {
          const cnt = readU32(buf, st);
          const vt = buf[st.pos++];
          if (vt === 0x7b) v128Locals += cnt;
        }
        const dec = decodeBody(buf, st.pos, bodyEnd);
        for (const op of dec.fdOps) allFdOps.push(op);
        for (const op of dec.relaxedOps) allRelaxedOps.push(op);
        st.pos = bodyEnd;
      }
    }
    st.pos = secEnd;
  }
  return { imports, v128Locals, fdOps: allFdOps, relaxedOps: allRelaxedOps };
}


const negConst = decodeBody(Uint8Array.from([0x41, 0xfd, 0x00, 0x0b]), 0, 4);
if (negConst.fdOps.length !== 0) throw new Error('decoder false positive on i32.const 125');
const negRelaxed = decodeBody(Uint8Array.from([0xfd, 0x80, 0x02, 0x0b]), 0, 4);
if (negRelaxed.relaxedOps.length !== 1) throw new Error('decoder missed relaxed-simd sub-op 256');

const p0 = inspectWasm(fs.readFileSync(plain));
if (p0.v128Locals !== 0 || p0.fdOps.length !== 0) throw new Error('plain module has SIMD: ' + JSON.stringify(p0));

// f32x4.neg / add / mul / floor, f32x4.eq + v128.bitselect (NaN canon), v128.xor (subtract), v128.load / store
const want = { 0xe1: 'f32x4.neg', 0xe4: 'f32x4.add', 0xe6: 'f32x4.mul', 0x68: 'f32x4.floor',
  0x41: 'f32x4.eq', 0x52: 'v128.bitselect', 0x51: 'v128.xor', 0x00: 'v128.load', 0x0b: 'v128.store' };
// d[0]: lerp 0.75 -> +a 1.25 -> 1.25 - floor((0.5 + 1.25) * 2) = -1.75; d[4]: -16 -> -8 -> -8 - 0 = -8
for (const p of mods) {
  if (!fs.existsSync(p)) continue;
  const bytes = fs.readFileSync(p);
  const info = inspectWasm(bytes);
  if (info.imports.length !== 0) throw new Error(p + ': expected 0 imports, got ' + JSON.stringify(info.imports));
  if (info.relaxedOps.length !== 0) throw new Error(p + ': relaxed-simd ops ' + JSON.stringify(info.relaxedOps));
  for (const [op, name] of Object.entries(want)) {
    if (!info.fdOps.includes(Number(op))) throw new Error(p + ': missing ' + name);
  }
  const inst = new WebAssembly.Instance(new WebAssembly.Module(bytes), {});
  const r0 = inst.exports.run_f32v(0);
  if (r0 !== -1830) throw new Error(p + ': run_f32v(0) = ' + r0 + ', want -1830');
  for (const m of [1, 2]) {
    let trapped = false;
    try { inst.exports.run_f32v(m); } catch (e) { trapped = true; }
    if (!trapped) throw new Error(p + ': run_f32v(' + m + ') did not trap');
  }
}
console.log('PASS: f32v Wasm32 0 imports, decoded f32x4.{neg,add,mul,floor,eq} + v128.{bitselect,xor,load,store}, 0 relaxed-simd, run_f32v(0) == -1830, n < 0 / n > 2^30 - 1 trap; plain module 0 v128 locals / 0 SIMD ops');
NODE_EOF
fi

echo "=== SIMD F32V E2E ALL PASSED ==="
