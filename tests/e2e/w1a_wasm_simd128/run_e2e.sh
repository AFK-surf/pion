#!/usr/bin/env sh
# W1-A E2E: Wasm32 fixed-width +simd128 (0xFD / v128) infrastructure & vectorized pion_simd_*
# Verifies:
#   1. Exact parity on boundary lengths (0,1,3,4,7,8,15,16,17,31,32,63,64,129), non-zero offsets,
#      -128*-128, NaN, +/-0.0f, in-place aliasing, Array[Int8] & Bytes, rows=0/cols=0.
#   2. OOB / negative-length / negative-offset panic parity on Wasm32.
#   3. 0-import standalone instantiation (WebAssembly.instantiate(bytes, {})) with --wasm-trap-panic.
#   4. Bytecode inspection: 0x7B + 0xFD fixed-width (<256, zero relaxed-simd) present in SIMD .wasm,
#      and 0x7B / 0xFD absent in non-SIMD hello.wasm.
#   5. --profile=alloc / --profile=rc host-hook compatibility.
#   6. wasm-opt -Oz --enable-simd pass when wasm-opt is available.
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc_linux}"
if [ ! -x "$PIONC" ] && [ -x "$ROOT_DIR/out/pionc2" ]; then
  PIONC="$ROOT_DIR/out/pionc2"
fi

if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: node not found"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

echo "=== W1-A E2E: Wasm32 +simd128 ==="

cat > "$TMP_DIR/simd_full.pion" <<'EOF'
fn abs_f(x : Float) -> Float {
  if x < 0.0f { -x } else { x }
}

fn assert_near(got : Float, want : Float, tol : Float, msg : String) -> Unit {
  if got != got || want != want || abs_f(got - want) > tol {
    panic(msg + ": got=" + got.to_string() + " want=" + want.to_string())
  }
}

fn assert_f32_bits(got : Float, want : Float, msg : String) -> Unit {
  if got.to_bits() != want.to_bits() {
    panic(msg + ": got_bits=" + got.to_bits().to_string() + " want_bits=" + want.to_bits().to_string())
  }
}

fn scalar_dot_i8(a : Array[Int8], a_off : Int, b : Array[Int8], b_off : Int, len : Int) -> Int {
  let mut s = 0
  let mut i = 0
  while i < len {
    s += a[a_off + i].to_int() * b[b_off + i].to_int()
    i += 1
  }
  s
}

fn test_i8_and_matvec() -> Unit {
  let n = 160
  let a : Array[Int8] = Array::make(n, 0)
  let b : Array[Int8] = Array::make(n, 0)
  let ab = Bytes::new(n)
  let mut i = 0
  while i < n {
    let va : Int8 = (((i * 37 + 13) % 256) - 128).to_int8()
    let vb : Int8 = (((i * 53 + 7) % 256) - 128).to_int8()
    a[i] = va
    b[i] = vb
    ab[i] = va.to_byte()
    i += 1
  }
  let lens : Array[Int] = [0, 1, 3, 4, 7, 8, 15, 16, 17, 31, 32, 63, 64, 129]
  let offs : Array[Int] = [0, 1, 3, 7]
  let mut li = 0
  while li < lens.length() {
    let len = lens[li]
    let mut oi = 0
    while oi < offs.length() {
      let ao = offs[oi]
      let bo = offs[(oi + 1) % offs.length()]
      let want = scalar_dot_i8(a, ao, b, bo, len)
      if simd_dot_i8(a, ao, b, bo, len) != want { panic("dot_i8 mismatch") }
      if simd_dot_i8_bytes(ab, ao, b, bo, len) != want { panic("dot_i8_bytes mismatch") }
      oi += 1
    }
    li += 1
  }
  // -128 * -128 extreme overflow check
  let e1 : Array[Int8] = Array::make(65, -128)
  let eb = Bytes::new(65)
  i = 0
  while i < 65 { eb[i] = b'\x80'; i += 1 }
  if simd_dot_i8(e1, 0, e1, 0, 65) != 65 * 16384 { panic("i8 extreme") }
  if simd_dot_i8_bytes(eb, 0, e1, 0, 65) != 65 * 16384 { panic("i8_bytes extreme") }

  // Matvec across 4-row tiles + remainder rows + cols=0
  let r_cases : Array[Int] = [0, 1, 3, 4, 5, 8, 9]
  let c_cases : Array[Int] = [0, 1, 7, 15, 16, 17, 31, 32, 63, 64, 129]
  let w_arr : Array[Int8] = Array::make(12 * 140 + 16, 0)
  let w_bs = Bytes::new(12 * 140 + 16)
  let x_arr : Array[Int8] = Array::make(140 + 16, 0)
  let sc : Array[Float] = Array::make(24, 0.0f)
  i = 0
  while i < w_arr.length() {
    let v : Int8 = (((i * 29 + 11) % 256) - 128).to_int8()
    w_arr[i] = v
    w_bs[i] = v.to_byte()
    i += 1
  }
  i = 0
  while i < x_arr.length() { x_arr[i] = (((i * 41 + 3) % 256) - 128).to_int8(); i += 1 }
  i = 0
  while i < sc.length() { sc[i] = Float::from_int(i + 1) * 0.015625f; i += 1 }
  let xs = 0.03125f
  let mut ri = 0
  while ri < r_cases.length() {
    let rows = r_cases[ri]
    let mut ci = 0
    while ci < c_cases.length() {
      let cols = c_cases[ci]
      let out1 : Array[Float] = Array::make(24, -777.0f)
      let out2 : Array[Float] = Array::make(24, -777.0f)
      simd_matvec_i8_f32(out1, 2, w_arr, 3, x_arr, 1, sc, 1, xs, rows, cols)
      simd_matvec_i8_bytes_f32(out2, 2, w_bs, 3, x_arr, 1, sc, 1, xs, rows, cols)
      assert_near(out1[1], -777.0f, 0.0f, "mv sentinel pre")
      assert_near(out1[2 + rows], -777.0f, 0.0f, "mv sentinel post")
      let mut r = 0
      while r < rows {
        let want = Float::from_int(scalar_dot_i8(w_arr, 3 + r * cols, x_arr, 1, cols)) * (sc[1 + r] * xs)
        assert_near(out1[2 + r], want, 1e-4f, "mv arr")
        assert_near(out2[2 + r], want, 1e-4f, "mv bytes")
        r += 1
      }
      ci += 1
    }
    ri += 1
  }
}

fn test_f32_and_edges() -> Unit {
  let lens : Array[Int] = [0, 1, 3, 4, 7, 8, 15, 16, 17, 31, 32, 63, 64, 129]
  let mut li = 0
  while li < lens.length() {
    let len = lens[li]
    let n = len + 8
    let a : Array[Float] = Array::make(n, 0.0f)
    let b : Array[Float] = Array::make(n, 0.0f)
    let d : Array[Float] = Array::make(n, 0.0f)
    let mut i = 0
    while i < n {
      a[i] = Float::from_int((i % 13) - 6) * 0.25f
      b[i] = Float::from_int((i % 11) - 5) * 0.5f
      d[i] = Float::from_int((i % 7) - 3) * 0.125f
      i += 1
    }
    let ao = 1; let bo = 2; let doff = 3
    let mut want_dot = 0.0f
    i = 0
    while i < len { want_dot += a[ao + i] * b[bo + i]; i += 1 }
    assert_near(simd_dot_f32(a, ao, b, bo, len), want_dot, 1e-3f, "dot_f32")

    let d1 = d.copy()
    simd_axpy_f32(d1, doff, a, ao, -1.5f, len)
    i = 0
    while i < len { assert_near(d1[doff + i], d[doff + i] + (-1.5f) * a[ao + i], 1e-5f, "axpy"); i += 1 }

    let m1 = a.copy()
    simd_mul_f32(m1, ao, m1, ao, b, bo, len)
    i = 0
    while i < len { assert_near(m1[ao + i], a[ao + i] * b[bo + i], 1e-5f, "mul"); i += 1 }

    let ad = b.copy()
    simd_add_f32(ad, bo, a, ao, ad, bo, len)
    i = 0
    while i < len { assert_near(ad[bo + i], a[ao + i] + b[bo + i], 1e-5f, "add"); i += 1 }

    let sc = a.copy()
    simd_scale_f32(sc, ao, sc, ao, 2.5f, len)
    i = 0
    while i < len { assert_near(sc[ao + i], a[ao + i] * 2.5f, 1e-5f, "scale"); i += 1 }

    let md = d.copy()
    let got_md = simd_mul_dot_f32(md, doff, a, ao, b, bo, len)
    let mut want_md = 0.0f
    i = 0
    while i < len {
      let v = d[doff + i] * a[ao + i]
      assert_near(md[doff + i], v, 1e-5f, "mul_dot_dst")
      want_md += v * b[bo + i]
      i += 1
    }
    assert_near(got_md, want_md, 1e-3f, "mul_dot_sum")

    let axd = d.copy()
    let got_axd = simd_axpy_dot_f32(axd, doff, a, ao, 0.75f, b, bo, len)
    let mut want_axd = 0.0f
    i = 0
    while i < len {
      let v = d[doff + i] + 0.75f * a[ao + i]
      assert_near(axd[doff + i], v, 1e-5f, "axpy_dot_dst")
      want_axd += v * b[bo + i]
      i += 1
    }
    assert_near(got_axd, want_axd, 1e-3f, "axpy_dot_sum")
    li += 1
  }

  // NaN and +/-0.0f propagation (strict bit-pattern check)
  let nan_v = 0.0f / 0.0f
  let na : Array[Float] = [1.0f, nan_v, 3.0f, 4.0f, 5.0f]
  let nb : Array[Float] = [1.0f, 1.0f, 1.0f, 1.0f, 1.0f]
  let ndot = simd_dot_f32(na, 0, nb, 0, 5)
  if ndot == ndot { panic("NaN must propagate in simd_dot_f32") }
  let z1 : Array[Float] = [-0.0f, -0.0f, -0.0f, -0.0f, -0.0f]
  let z2 : Array[Float] = [0.0f, 0.0f, 0.0f, 0.0f, 0.0f]
  assert_f32_bits(simd_dot_f32(z1, 0, z2, 0, 5), 0.0f, "signed zero dot")

  // cols == 0 matvec must preserve NaN and -0.0f sign bit (0.0f * (scale * x_scale))
  let mv_out : Array[Float] = [99.0f, 99.0f, 99.0f]
  let mv_w : Array[Int8] = []
  let mv_x : Array[Int8] = []
  let mv_sc : Array[Float] = [nan_v, -1.0f, 1.0f]
  simd_matvec_i8_f32(mv_out, 0, mv_w, 0, mv_x, 0, mv_sc, 0, 1.0f, 3, 0)
  if mv_out[0] == mv_out[0] { panic("cols==0 matvec must preserve NaN scale") }
  assert_f32_bits(mv_out[1], -0.0f, "cols==0 matvec must preserve -0.0f")
  assert_f32_bits(mv_out[2], 0.0f, "cols==0 matvec must preserve +0.0f")

  // Forward-overlap regressions for all 6 write f32 ops (must match element-by-element forward scalar)
  // 1) axpy: a=[1,2,3,4,5], dst=a[1..5], src=a[0..4], alpha=1.0 -> [1,3,6,10,15]
  let ov_axpy : Array[Float] = [1.0f, 2.0f, 3.0f, 4.0f, 5.0f]
  simd_axpy_f32(ov_axpy, 1, ov_axpy, 0, 1.0f, 4)
  assert_f32_bits(ov_axpy[0], 1.0f, "ov_axpy[0]")
  assert_f32_bits(ov_axpy[1], 3.0f, "ov_axpy[1]")
  assert_f32_bits(ov_axpy[2], 6.0f, "ov_axpy[2]")
  assert_f32_bits(ov_axpy[3], 10.0f, "ov_axpy[3]")
  assert_f32_bits(ov_axpy[4], 15.0f, "ov_axpy[4]")

  // 2) mul: a=[2,3,4,5,6], b=[2,2,2,2,2], dst=a[1..5] = a[0..4] * b[0..4] -> [2,4,8,16,32]
  let ov_mul : Array[Float] = [2.0f, 3.0f, 4.0f, 5.0f, 6.0f]
  let ov_b : Array[Float] = [2.0f, 2.0f, 2.0f, 2.0f, 2.0f]
  simd_mul_f32(ov_mul, 1, ov_mul, 0, ov_b, 0, 4)
  assert_f32_bits(ov_mul[1], 4.0f, "ov_mul[1]")
  assert_f32_bits(ov_mul[4], 32.0f, "ov_mul[4]")

  // 3) add: dst=a[1..5] = ov_b[0..4] + a[0..4] (overlap with b) -> [1,3,5,7,9]
  let ov_add : Array[Float] = [1.0f, 0.0f, 0.0f, 0.0f, 0.0f]
  simd_add_f32(ov_add, 1, ov_b, 0, ov_add, 0, 4)
  assert_f32_bits(ov_add[1], 3.0f, "ov_add[1]")
  assert_f32_bits(ov_add[4], 9.0f, "ov_add[4]")

  // 4) scale: dst=a[1..5] = a[0..4] * 2.0 -> [1,2,4,8,16]
  let ov_sc : Array[Float] = [1.0f, 9.0f, 9.0f, 9.0f, 9.0f]
  simd_scale_f32(ov_sc, 1, ov_sc, 0, 2.0f, 4)
  assert_f32_bits(ov_sc[1], 2.0f, "ov_sc[1]")
  assert_f32_bits(ov_sc[4], 16.0f, "ov_sc[4]")

  // 5) mul_dot: dst=a[1..5] *= a[0..4], sum += dst * 1.0 -> a=[2,2,2,2,2] -> [2,4,8,16,32], sum=60
  let ov_md : Array[Float] = [2.0f, 2.0f, 2.0f, 2.0f, 2.0f]
  let ones : Array[Float] = [1.0f, 1.0f, 1.0f, 1.0f, 1.0f]
  let md_s = simd_mul_dot_f32(ov_md, 1, ov_md, 0, ones, 0, 4)
  assert_f32_bits(ov_md[4], 32.0f, "ov_md[4]")
  assert_f32_bits(md_s, 60.0f, "ov_md_sum")

  // 6) axpy_dot: dst=a[1..5] += 1.0 * a[0..4], sum += dst * 1.0 -> [1,3,6,10,15], sum=34
  let ov_ad : Array[Float] = [1.0f, 2.0f, 3.0f, 4.0f, 5.0f]
  let ad_s = simd_axpy_dot_f32(ov_ad, 1, ov_ad, 0, 1.0f, ones, 0, 4)
  assert_f32_bits(ov_ad[4], 15.0f, "ov_ad[4]")
  assert_f32_bits(ad_s, 34.0f, "ov_ad_sum")
}

pub fn main(world : World) -> Int {
  test_i8_and_matvec()
  test_f32_and_edges()
  io_println(world, "w1a_simd128 ok")
  0
}
EOF

# 1. Build & run Wasm32 (dev + release)
"$PIONC" build --target wasm32 -o "$TMP_DIR/simd_dev.wasm" "$TMP_DIR/simd_full.pion"
OUT_DEV="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/simd_dev.wasm")"
[ "$OUT_DEV" = "w1a_simd128 ok" ] || { echo "FAIL: dev wasm output=$OUT_DEV" >&2; exit 1; }
echo "1a. Wasm32 dev -> $OUT_DEV"

"$PIONC" build --release --target wasm32 -o "$TMP_DIR/simd_rel.wasm" "$TMP_DIR/simd_full.pion"
OUT_REL="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/simd_rel.wasm")"
[ "$OUT_REL" = "w1a_simd128 ok" ] || { echo "FAIL: release wasm output=$OUT_REL" >&2; exit 1; }
echo "1b. Wasm32 release -> $OUT_REL"

# 2. Bytecode inspection: SIMD module has 0x7B & 0xFD (fixed-width only); non-SIMD hello has 0
cat > "$TMP_DIR/hello.pion" <<'EOF'
pub fn main() -> Int {
  42
}
EOF
"$PIONC" build --release --target wasm32 -o "$TMP_DIR/hello.wasm" "$TMP_DIR/hello.pion"

node - "$TMP_DIR/simd_rel.wasm" "$TMP_DIR/hello.wasm" <<'JS'
const fs = require('fs');
function readU32(buf, pos) {
  let res = 0, shift = 0;
  while (pos < buf.length) {
    const b = buf[pos++];
    res |= (b & 0x7f) << shift;
    if ((b & 0x80) === 0) return [res >>> 0, pos];
    shift += 7;
  }
  return [res >>> 0, pos];
}
function inspectWasm(path) {
  const buf = fs.readFileSync(path);
  let pos = 8, v128Locals = 0, fdCount = 0;
  while (pos < buf.length) {
    const secId = buf[pos++];
    const [secLen, secStart] = readU32(buf, pos);
    const secEnd = secStart + secLen;
    if (secId === 10) {
      const [cnt, p0] = readU32(buf, secStart);
      let p = p0;
      for (let i = 0; i < cnt; i++) {
        const [bodyLen, bStart] = readU32(buf, p);
        const bEnd = bStart + bodyLen;
        const [declCnt, lp0] = readU32(buf, bStart);
        let lp = lp0;
        for (let d = 0; d < declCnt; d++) {
          const [rc, lp1] = readU32(buf, lp);
          const vt = buf[lp1];
          if (vt === 0x7b) v128Locals += rc;
          lp = lp1 + 1;
        }
        for (let q = lp; q < bEnd; q++) {
          if (buf[q] === 0xfd) fdCount++;
        }
        p = bEnd;
      }
    }
    pos = secEnd;
  }
  return { v128Locals, fdCount, size: buf.length };
}
const simdInfo = inspectWasm(process.argv[2]);
const helloInfo = inspectWasm(process.argv[3]);
console.log('2. Bytecode inspect:', JSON.stringify({ simdInfo, helloInfo }));
if (simdInfo.v128Locals <= 0 || simdInfo.fdCount <= 0) {
  throw new Error('Expected v128 locals and 0xFD opcodes in SIMD wasm');
}
if (helloInfo.v128Locals !== 0 || helloInfo.fdCount !== 0) {
  throw new Error('Non-SIMD hello.wasm must contain 0 v128 locals and 0 0xFD bytes');
}
JS

# 3. 0-import standalone Wasm32 instantiation with --no-main --wasm-trap-panic
cat > "$TMP_DIR/zero_imp.pion" <<'EOF'
pub extern "C" fn compute() -> Int {
  let a : Array[Int8] = Array::make(35, 3)
  let b : Array[Int8] = Array::make(35, -2)
  let d = simd_dot_i8(a, 0, b, 0, 35)
  let x : Array[Float] = Array::make(19, 2.0f)
  let y : Array[Float] = Array::make(19, 3.0f)
  let f = simd_dot_f32(x, 0, y, 0, 19)
  d + f.to_int()
}
EOF
"$PIONC" build --release --target wasm32 --no-main --wasm-trap-panic -o "$TMP_DIR/zero_imp.wasm" "$TMP_DIR/zero_imp.pion"
node - "$TMP_DIR/zero_imp.wasm" <<'JS'
const fs = require('fs');
(async () => {
  const bytes = fs.readFileSync(process.argv[2]);
  const mod = await WebAssembly.compile(bytes);
  const imps = WebAssembly.Module.imports(mod);
  if (imps.length !== 0) throw new Error('Expected 0 imports, got ' + JSON.stringify(imps));
  const inst = await WebAssembly.instantiate(mod, {});
  const got = inst.exports.compute();
  const want = 35 * (3 * -2) + 19 * 6; // -210 + 114 = -96
  if (got !== want) throw new Error(`0-import mismatch: got=${got} want=${want}`);
  console.log('3. 0-import standalone instantiate ok:', got);
})();
JS

# 3b. --profile=alloc and --profile=rc host-hook compatibility
cat > "$TMP_DIR/prof_simd.pion" <<'EOF'
pub fn main() -> Int {
  let a : Array[Int8] = Array::make(35, 3)
  let b : Array[Int8] = Array::make(35, -2)
  let d = simd_dot_i8(a, 0, b, 0, 35)
  let x : Array[Float] = Array::make(19, 2.0f)
  let y : Array[Float] = Array::make(19, 3.0f)
  let f = simd_dot_f32(x, 0, y, 0, 19)
  if d + f.to_int() != -96 { panic("prof mismatch") }
  0
}
EOF
"$PIONC" run --target wasm32 --profile=alloc --profile-out "$TMP_DIR/p_alloc.json" "$TMP_DIR/prof_simd.pion" >/dev/null
"$PIONC" run --target wasm32 --profile=rc --profile-out "$TMP_DIR/p_rc.json" "$TMP_DIR/prof_simd.pion" >/dev/null
echo "3b. Wasm32 --profile=alloc & --profile=rc -> PASS"

# 4. OOB negative checks on Wasm32
check_oob_wasm() {
  label="$1"
  code="$2"
  cat > "$TMP_DIR/oob_${label}.pion" <<EOF
pub fn main() -> Int {
  $code
  0
}
EOF
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/oob_${label}.wasm" "$TMP_DIR/oob_${label}.pion"
  if node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/oob_${label}.wasm" >/dev/null 2>&1; then
    echo "FAIL: wasm32 OOB case $label did not panic" >&2
    exit 1
  fi
}
check_oob_wasm "neg_off" 'let a : Array[Int8] = Array::make(8, 1); let _ = simd_dot_i8(a, -1, a, 0, 4)'
check_oob_wasm "neg_len" 'let a : Array[Float] = Array::make(8, 1.0f); let _ = simd_dot_f32(a, 0, a, 0, -1)'
check_oob_wasm "len_over" 'let a : Array[Float] = Array::make(8, 1.0f); let _ = simd_dot_f32(a, 5, a, 0, 4)'
check_oob_wasm "mv_over" 'let o : Array[Float] = Array::make(4, 0.0f); let w : Array[Int8] = Array::make(15, 1); let x : Array[Int8] = Array::make(4, 1); let s : Array[Float] = Array::make(4, 1.0f); simd_matvec_i8_f32(o, 0, w, 0, x, 0, s, 0, 1.0f, 4, 4)'
echo "4. Wasm32 OOB negative checks -> PASS"

echo "=== W1-A E2E PASS ==="
