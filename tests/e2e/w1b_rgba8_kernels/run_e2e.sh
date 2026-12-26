#!/bin/sh
# End-to-end verification for Track W1-B: Five RGBA8 Batch Rasterization Kernels.
# Verifies:
#   1. Exact bit-for-bit parity across Native (dev & release)
#      and Wasm32 (+simd128) for all 5 kernels across lengths 0..1024, unaligned offsets,
#      exhaustive 65,536 (a, m) pairs, contract counterexamples, non-premultiplied wrap,
#      solid==buffer identity, in-place src==dst, and disjoint/read-only aliasing.
#   2. Pre-write bounds, 4*n overflow, and partial/mask overlap traps leaving dst untouched.
#   3. Standalone Wasm32 binary invariants: 0 pion_rt.* imports (--wasm-trap-panic),
#      v128/0xFD present, 0 relaxed-simd opcodes, non-SIMD 0-byte invariant.
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_w1b_rgba8_e2e.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

if [ ! -x "$PIONC" ]; then
  echo "error: pionc binary not found or not executable: $PIONC" >&2
  exit 1
fi

# ── 1. Full functional parity test program (Native + Wasm32) ─────────────────
cat > "$TMP_DIR/parity.pion" <<'EOF'
fn ref_d(v : Int) -> Int {
  let u = v & 65535
  ((u + 255) & 65535) >> 8
}

fn ref_fill(dst : FixedArray[Byte], d_off : Int, n : Int, rgba : UInt) -> Unit {
  let r = (rgba & 255U).to_int().to_byte()
  let g = ((rgba >> 8) & 255U).to_int().to_byte()
  let b = ((rgba >> 16) & 255U).to_int().to_byte()
  let a = ((rgba >> 24) & 255U).to_int().to_byte()
  let mut i = 0
  while i < n {
    let p = d_off + i * 4
    dst[p] = r
    dst[p + 1] = g
    dst[p + 2] = b
    dst[p + 3] = a
    i = i + 1
  }
}

fn ref_over_solid(dst : FixedArray[Byte], d_off : Int, n : Int, rgba : UInt) -> Unit {
  let sr = (rgba & 255U).to_int()
  let sg = ((rgba >> 8) & 255U).to_int()
  let sb = ((rgba >> 16) & 255U).to_int()
  let sa = ((rgba >> 24) & 255U).to_int()
  let inv_a = 255 - sa
  let mut i = 0
  while i < n {
    let p = d_off + i * 4
    let dr = dst[p].to_int()
    let dg = dst[p + 1].to_int()
    let db = dst[p + 2].to_int()
    let da = dst[p + 3].to_int()
    dst[p] = ((sr + ref_d(dr * inv_a)) & 255).to_byte()
    dst[p + 1] = ((sg + ref_d(dg * inv_a)) & 255).to_byte()
    dst[p + 2] = ((sb + ref_d(db * inv_a)) & 255).to_byte()
    dst[p + 3] = ((sa + ref_d(da * inv_a)) & 255).to_byte()
    i = i + 1
  }
}

fn ref_over(dst : FixedArray[Byte], d_off : Int, src : FixedArray[Byte], s_off : Int, n : Int) -> Unit {
  let mut i = 0
  while i < n {
    let p = d_off + i * 4
    let q = s_off + i * 4
    let sr = src[q].to_int()
    let sg = src[q + 1].to_int()
    let sb = src[q + 2].to_int()
    let sa = src[q + 3].to_int()
    let dr = dst[p].to_int()
    let dg = dst[p + 1].to_int()
    let db = dst[p + 2].to_int()
    let da = dst[p + 3].to_int()
    let inv_a = 255 - sa
    dst[p] = ((sr + ref_d(dr * inv_a)) & 255).to_byte()
    dst[p + 1] = ((sg + ref_d(dg * inv_a)) & 255).to_byte()
    dst[p + 2] = ((sb + ref_d(db * inv_a)) & 255).to_byte()
    dst[p + 3] = ((sa + ref_d(da * inv_a)) & 255).to_byte()
    i = i + 1
  }
}

fn ref_over_solid_mask(dst : FixedArray[Byte], d_off : Int, mask : FixedArray[Byte], m_off : Int, n : Int, rgba : UInt) -> Unit {
  let sr = (rgba & 255U).to_int()
  let sg = ((rgba >> 8) & 255U).to_int()
  let sb = ((rgba >> 16) & 255U).to_int()
  let sa = ((rgba >> 24) & 255U).to_int()
  let mut i = 0
  while i < n {
    let p = d_off + i * 4
    let mv = mask[m_off + i].to_int()
    let dr = dst[p].to_int()
    let dg = dst[p + 1].to_int()
    let db = dst[p + 2].to_int()
    let da = dst[p + 3].to_int()
    let k = 255 - ref_d(sa * mv)
    dst[p] = ref_d(dr * k + sr * mv).to_byte()
    dst[p + 1] = ref_d(dg * k + sg * mv).to_byte()
    dst[p + 2] = ref_d(db * k + sb * mv).to_byte()
    dst[p + 3] = ref_d(da * k + sa * mv).to_byte()
    i = i + 1
  }
}

fn ref_over_mask(dst : FixedArray[Byte], d_off : Int, src : FixedArray[Byte], s_off : Int, mask : FixedArray[Byte], m_off : Int, n : Int) -> Unit {
  let mut i = 0
  while i < n {
    let p = d_off + i * 4
    let q = s_off + i * 4
    let mv = mask[m_off + i].to_int()
    let sr = src[q].to_int()
    let sg = src[q + 1].to_int()
    let sb = src[q + 2].to_int()
    let sa = src[q + 3].to_int()
    let dr = dst[p].to_int()
    let dg = dst[p + 1].to_int()
    let db = dst[p + 2].to_int()
    let da = dst[p + 3].to_int()
    let k = 255 - ref_d(sa * mv)
    dst[p] = ref_d(dr * k + sr * mv).to_byte()
    dst[p + 1] = ref_d(dg * k + sg * mv).to_byte()
    dst[p + 2] = ref_d(db * k + sb * mv).to_byte()
    dst[p + 3] = ref_d(da * k + sa * mv).to_byte()
    i = i + 1
  }
}

fn fill_pattern(buf : FixedArray[Byte], seed : Int) -> Unit {
  let mut s = seed
  let mut i = 0
  while i < buf.length() {
    s = (s * 1103515245 + 12345) & 2147483647
    buf[i] = ((s >> 16) & 255).to_byte()
    i = i + 1
  }
}

fn check_eq(a : FixedArray[Byte], b : FixedArray[Byte], label : String) -> Unit {
  if a.length() != b.length() {
    panic(label + ": len mismatch")
  }
  let mut i = 0
  while i < a.length() {
    if a[i] != b[i] {
      panic(label + ": mismatch at byte " + i.to_string() + " got=" + a[i].to_int().to_string() + " want=" + b[i].to_int().to_string())
    }
    i = i + 1
  }
}

fn main(w : World) -> Unit {
  // 1. Contract counterexamples: (s,a,d,m) = (3,5,213,255) and (7,64,5,40)
  // Unmasked (3,5,213) -> 212; masked (3,5,213,255) -> 211 (NO m==255 shortcut!)
  // Masked (7,64,5,40) -> 6
  let d1 = FixedArray::make(20, (0).to_byte())
  let s1 = FixedArray::make(20, (0).to_byte())
  let m1 = FixedArray::make(5, (0).to_byte())
  let mut pi = 0
  while pi < 5 {
    // pixel 0..3 hit vector loop, pixel 4 hits scalar tail
    d1[pi * 4] = (213).to_byte()
    d1[pi * 4 + 1] = (213).to_byte()
    d1[pi * 4 + 2] = (213).to_byte()
    d1[pi * 4 + 3] = (213).to_byte()
    s1[pi * 4] = (3).to_byte()
    s1[pi * 4 + 1] = (3).to_byte()
    s1[pi * 4 + 2] = (3).to_byte()
    s1[pi * 4 + 3] = (5).to_byte()
    m1[pi] = (255).to_byte()
    pi = pi + 1
  }
  let rgba_ce1 : UInt = 3U | (3U << 8) | (3U << 16) | (5U << 24)
  let d1_unm = d1.copy()
  simd_over_solid_rgba8(d1_unm, 0, 5, rgba_ce1)
  if d1_unm[0].to_int() != 212 || d1_unm[16].to_int() != 212 {
    panic("ce1 unmasked solid failed")
  }
  let d1_unm_buf = d1.copy()
  simd_over_rgba8(d1_unm_buf, 0, s1, 0, 5)
  check_eq(d1_unm, d1_unm_buf, "ce1 unmasked solid==buf")

  let d1_msk = d1.copy()
  simd_over_solid_mask_rgba8(d1_msk, 0, m1, 0, 5, rgba_ce1)
  if d1_msk[0].to_int() != 211 || d1_msk[16].to_int() != 211 {
    panic("ce1 masked m=255 solid failed: got " + d1_msk[0].to_int().to_string() + "," + d1_msk[16].to_int().to_string())
  }
  let d1_msk_buf = d1.copy()
  simd_over_mask_rgba8(d1_msk_buf, 0, s1, 0, m1, 0, 5)
  check_eq(d1_msk, d1_msk_buf, "ce1 masked m=255 solid==buf")

  // Counterexample 2: (s,a,d,m) = (7,64,5,40) -> 6
  let d2 = FixedArray::make(20, (5).to_byte())
  let s2 = FixedArray::make(20, (7).to_byte())
  let m2 = FixedArray::make(5, (40).to_byte())
  pi = 0
  while pi < 5 {
    s2[pi * 4 + 3] = (64).to_byte()
    pi = pi + 1
  }
  let rgba_ce2 : UInt = 7U | (7U << 8) | (7U << 16) | (64U << 24)
  let d2_sm = d2.copy()
  simd_over_solid_mask_rgba8(d2_sm, 0, m2, 0, 5, rgba_ce2)
  if d2_sm[0].to_int() != 6 || d2_sm[16].to_int() != 6 {
    panic("ce2 masked solid failed: got " + d2_sm[0].to_int().to_string() + "," + d2_sm[16].to_int().to_string())
  }
  let d2_bm = d2.copy()
  simd_over_mask_rgba8(d2_bm, 0, s2, 0, m2, 0, 5)
  check_eq(d2_sm, d2_bm, "ce2 masked solid==buf")

  // 2. Non-premultiplied wrap-around inputs (both mod 256 unmasked & mod 65536 masked)
  let d_wrap = FixedArray::make(24, (255).to_byte())
  let s_wrap = FixedArray::make(24, (250).to_byte())
  let m_wrap = FixedArray::make(6, (255).to_byte())
  pi = 0
  while pi < 6 {
    s_wrap[pi * 4 + 3] = (0).to_byte() // a=0 -> inv_a=255, k=255 -> d*k+s*m = 255*255+250*255 > 65535!
    pi = pi + 1
  }
  let rgba_wrap : UInt = 250U | (250U << 8) | (250U << 16) | (0U << 24)
  let dw1 = d_wrap.copy()
  let dw1_ref = d_wrap.copy()
  simd_over_solid_rgba8(dw1, 0, 6, rgba_wrap)
  ref_over_solid(dw1_ref, 0, 6, rgba_wrap)
  check_eq(dw1, dw1_ref, "wrap unmasked solid")

  let dw2 = d_wrap.copy()
  let dw2_ref = d_wrap.copy()
  simd_over_rgba8(dw2, 0, s_wrap, 0, 6)
  ref_over(dw2_ref, 0, s_wrap, 0, 6)
  check_eq(dw2, dw2_ref, "wrap unmasked buf")

  let dw3 = d_wrap.copy()
  let dw3_ref = d_wrap.copy()
  simd_over_solid_mask_rgba8(dw3, 0, m_wrap, 0, 6, rgba_wrap)
  ref_over_solid_mask(dw3_ref, 0, m_wrap, 0, 6, rgba_wrap)
  check_eq(dw3, dw3_ref, "wrap masked solid")

  let dw4 = d_wrap.copy()
  let dw4_ref = d_wrap.copy()
  simd_over_mask_rgba8(dw4, 0, s_wrap, 0, m_wrap, 0, 6)
  ref_over_mask(dw4_ref, 0, s_wrap, 0, m_wrap, 0, 6)
  check_eq(dw4, dw4_ref, "wrap masked buf")

  // 3. Exhaustive 65,536 (a, m) pairs (256 * 256)
  let n_ex = 65536
  let d_ex = FixedArray::make(n_ex * 4, (0).to_byte())
  let s_ex = FixedArray::make(n_ex * 4, (0).to_byte())
  let m_ex = FixedArray::make(n_ex, (0).to_byte())
  let mut a_i = 0
  while a_i < 256 {
    let mut m_i = 0
    while m_i < 256 {
      let idx = a_i * 256 + m_i
      let p = idx * 4
      d_ex[p] = ((a_i * 7 + m_i * 13) & 255).to_byte()
      d_ex[p + 1] = ((a_i * 3 + m_i * 17 + 19) & 255).to_byte()
      d_ex[p + 2] = (213).to_byte()
      d_ex[p + 3] = ((255 - a_i) & 255).to_byte()
      s_ex[p] = ((a_i + m_i) & 255).to_byte()
      s_ex[p + 1] = (3).to_byte()
      s_ex[p + 2] = (255).to_byte()
      s_ex[p + 3] = a_i.to_byte()
      m_ex[idx] = m_i.to_byte()
      m_i = m_i + 1
    }
    a_i = a_i + 1
  }
  let d_ex_got = d_ex.copy()
  let d_ex_ref = d_ex.copy()
  simd_over_mask_rgba8(d_ex_got, 0, s_ex, 0, m_ex, 0, n_ex)
  ref_over_mask(d_ex_ref, 0, s_ex, 0, m_ex, 0, n_ex)
  check_eq(d_ex_got, d_ex_ref, "exhaustive 65536 (a,m) over_mask")

  // 4. All lengths & unaligned offsets for all 5 kernels (includes n=9 per contract)
  let ns = [0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 1024]
  let offs = [0, 1, 2, 3, 5, 7]
  let mut ni = 0
  while ni < ns.length() {
    let n = ns[ni]
    let d_off = offs[ni % offs.length()]
    let s_off = offs[(ni + 2) % offs.length()]
    let m_off = offs[(ni + 4) % offs.length()]
    let buf_len = n * 4 + 16
    let m_len = n + 16
    let d_base = FixedArray::make(buf_len, (0).to_byte())
    let s_base = FixedArray::make(buf_len, (0).to_byte())
    let m_base = FixedArray::make(m_len, (0).to_byte())
    fill_pattern(d_base, 101 + ni * 7)
    fill_pattern(s_base, 202 + ni * 11)
    fill_pattern(m_base, 303 + ni * 13)
    let rgba : UInt = 0x89ABCDEFU

    // fill
    let df1 = d_base.copy()
    let df2 = d_base.copy()
    simd_fill_rgba8(df1, d_off, n, rgba)
    ref_fill(df2, d_off, n, rgba)
    check_eq(df1, df2, "fill n=" + n.to_string())

    // over_solid
    let dos1 = d_base.copy()
    let dos2 = d_base.copy()
    simd_over_solid_rgba8(dos1, d_off, n, rgba)
    ref_over_solid(dos2, d_off, n, rgba)
    check_eq(dos1, dos2, "over_solid n=" + n.to_string())

    // over
    let do1 = d_base.copy()
    let do2 = d_base.copy()
    simd_over_rgba8(do1, d_off, s_base, s_off, n)
    ref_over(do2, d_off, s_base, s_off, n)
    check_eq(do1, do2, "over n=" + n.to_string())

    // over_solid_mask
    let dosm1 = d_base.copy()
    let dosm2 = d_base.copy()
    simd_over_solid_mask_rgba8(dosm1, d_off, m_base, m_off, n, rgba)
    ref_over_solid_mask(dosm2, d_off, m_base, m_off, n, rgba)
    check_eq(dosm1, dosm2, "over_solid_mask n=" + n.to_string())

    // over_mask
    let dom1 = d_base.copy()
    let dom2 = d_base.copy()
    simd_over_mask_rgba8(dom1, d_off, s_base, s_off, m_base, m_off, n)
    ref_over_mask(dom2, d_off, s_base, s_off, m_base, m_off, n)
    check_eq(dom1, dom2, "over_mask n=" + n.to_string())

    // in-place dst == src, d_off == s_off (over & over_mask)
    let dip1 = d_base.copy()
    let dip2 = d_base.copy()
    simd_over_rgba8(dip1, d_off, dip1, d_off, n)
    ref_over(dip2, d_off, dip2, d_off, n)
    check_eq(dip1, dip2, "in-place over n=" + n.to_string())

    let dipm1 = d_base.copy()
    let dipm2 = d_base.copy()
    simd_over_mask_rgba8(dipm1, d_off, dipm1, d_off, m_base, m_off, n)
    ref_over_mask(dipm2, d_off, dipm2, d_off, m_base, m_off, n)
    check_eq(dipm1, dipm2, "in-place over_mask n=" + n.to_string())

    ni = ni + 1
  }

  // 5. Allowed aliasing: disjoint slices of same array & src/mask read-only overlap & n==0 at off==len
  let shared = FixedArray::make(80, (0).to_byte())
  fill_pattern(shared, 777)
  let sh_got = shared.copy()
  let sh_ref = shared.copy()
  // dst=[0..24) (6 px), src=[24..48) (6 px), mask=[24..30) (read-only overlap with src!)
  simd_over_mask_rgba8(sh_got, 0, sh_got, 24, sh_got, 24, 6)
  ref_over_mask(sh_ref, 0, sh_ref, 24, sh_ref, 24, 6)
  check_eq(sh_got, sh_ref, "disjoint dst + src/mask read-only overlap")

  // n == 0 at off == len (must succeed!)
  simd_fill_rgba8(sh_got, 80, 0, 0x11223344U)
  simd_over_solid_rgba8(sh_got, 80, 0, 0x11223344U)
  simd_over_rgba8(sh_got, 80, sh_got, 80, 0)
  simd_over_solid_mask_rgba8(sh_got, 80, sh_got, 80, 0, 0x11223344U)
  simd_over_mask_rgba8(sh_got, 80, sh_got, 80, sh_got, 80, 0)
  check_eq(sh_got, sh_ref, "n==0 at off==len untouched")

  io_println(w, "W1B_PARITY_OK")
}
EOF

echo "=== 1. Native (dev & release; libpionrt_simd.a + PION_RT_SIMD_LIB=0 scalar fallback) ==="
"$PIONC" build -o "$TMP_DIR/parity_dev" "$TMP_DIR/parity.pion"
OUT="$( "$TMP_DIR/parity_dev" )"
[ "$OUT" = "W1B_PARITY_OK" ] || { echo "FAIL nat_dev: $OUT" >&2; exit 1; }
"$PIONC" build --release -o "$TMP_DIR/parity_rel" "$TMP_DIR/parity.pion"
OUT="$( "$TMP_DIR/parity_rel" )"
[ "$OUT" = "W1B_PARITY_OK" ] || { echo "FAIL nat_rel: $OUT" >&2; exit 1; }
PION_RT_SIMD_LIB=0 "$PIONC" build --release -o "$TMP_DIR/parity_rel_scalar" "$TMP_DIR/parity.pion"
OUT="$( "$TMP_DIR/parity_rel_scalar" )"
[ "$OUT" = "W1B_PARITY_OK" ] || { echo "FAIL nat_rel_scalar: $OUT" >&2; exit 1; }

# Standalone --emit-staticlib must stay self-contained when host links only libpionrt.a
cat > "$TMP_DIR/sl_probe.pion" <<'EOF'
pub extern "C" fn sl_probe_rgba8() -> Int {
  let d = FixedArray::make(20, (213).to_byte())
  let m = FixedArray::make(5, (255).to_byte())
  simd_over_solid_mask_rgba8(d, 0, m, 0, 5, 0x05030303U)
  d[0].to_int() + d[16].to_int()
}
EOF
"$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libsl_probe.a" "$TMP_DIR/sl_probe.pion"
cat > "$TMP_DIR/sl_host.c" <<'EOF'
#include <stdio.h>
extern int sl_probe_rgba8(void);
int main(void) { printf("%d\n", sl_probe_rgba8()); return 0; }
EOF
RT_LIB_SL="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
cc -O2 "$TMP_DIR/sl_host.c" "$TMP_DIR/libsl_probe.a" "$RT_LIB_SL" -lm -lpthread -o "$TMP_DIR/sl_host"
SL_OUT="$("$TMP_DIR/sl_host")"
[ "$SL_OUT" = "422" ] || { echo "FAIL staticlib standalone: got $SL_OUT want 422" >&2; exit 1; }

SIMD_LIB_E2E="$(dirname "$RT_LIB_SL")/libpionrt_simd.a"
if [ -s "$SIMD_LIB_E2E" ] && command -v nm >/dev/null 2>&1; then
  PION_CACHE_DIR="$TMP_DIR/cas_simd" "$PIONC" build --release -o "$TMP_DIR/parity_simd_chk" "$TMP_DIR/parity.pion"
  PION_CACHE_DIR="$TMP_DIR/cas_scalar" PION_RT_SIMD_LIB=0 "$PIONC" build --release -o "$TMP_DIR/parity_scalar_chk" "$TMP_DIR/parity.pion"
  if ! nm "$TMP_DIR/cas_simd/obj/"*.o 2>/dev/null | grep -Eq ' U _?pion_simd_fill_rgba8$'; then
    echo "FAIL: default build did not leave pion_simd_fill_rgba8 external for libpionrt_simd.a" >&2
    exit 1
  fi
  if ! nm "$TMP_DIR/cas_scalar/obj/"*.o 2>/dev/null | grep -Eq ' [Tt] _?pion_simd_fill_rgba8$'; then
    echo "FAIL: PION_RT_SIMD_LIB=0 build did not emit scalar pion_simd_fill_rgba8 fallback" >&2
    exit 1
  fi
fi

echo "PASS: Native (dev, release SIMD, release scalar fallback, standalone --emit-staticlib) exact parity"

# ── 3. Native OOB / overflow / overlap trap checks (exact diagnostic + setjmp hook) ─
cat > "$TMP_DIR/traps.pion" <<'EOF'
fn main(w : World) -> Unit {
  let args = world_args(w)
  let mode = if args.length() > 1 { args[1] } else { "" }
  let d = FixedArray::make(16, (0x5A).to_byte())
  let s = FixedArray::make(16, (0x33).to_byte())
  let m = FixedArray::make(16, (0x77).to_byte())
  if mode == "oob_end_20" {
    simd_fill_rgba8(d, 0, 5, 0xFFFFFFFFU)
  } else if mode == "neg_n" {
    simd_fill_rgba8(d, 0, -1, 0xFFFFFFFFU)
  } else if mode == "min_n" {
    simd_fill_rgba8(d, 0, -2147483648, 0xFFFFFFFFU)
  } else if mode == "neg_off" {
    simd_over_solid_rgba8(d, -1, 1, 0xFFFFFFFFU)
  } else if mode == "off_gt_len_n0" {
    simd_fill_rgba8(d, 17, 0, 0xFFFFFFFFU)
  } else if mode == "src_off_neg_n0" {
    simd_over_rgba8(d, 0, s, -1, 0)
  } else if mode == "mask_off_gt_n0" {
    simd_over_mask_rgba8(d, 0, s, 0, m, 17, 0)
  } else if mode == "ovf_4n" {
    simd_fill_rgba8(d, 0, 1073741824, 0xFFFFFFFFU)
  } else if mode == "ovf_max" {
    simd_over_rgba8(d, 0, s, 0, 2147483647)
  } else if mode == "partial_ov_1" {
    simd_over_rgba8(d, 0, d, 4, 2)
  } else if mode == "partial_ov_2" {
    simd_over_rgba8(d, 4, d, 0, 2)
  } else if mode == "mask_ov_same" {
    simd_over_solid_mask_rgba8(d, 0, d, 0, 1, 0xFFFFFFFFU)
  } else if mode == "mask_ov_inside" {
    simd_over_solid_mask_rgba8(d, 0, d, 3, 1, 0xFFFFFFFFU)
  } else if mode == "mask_ov_cross" {
    simd_over_mask_rgba8(d, 1, s, 0, d, 0, 2)
  } else {
    io_println(w, "UNKNOWN_MODE")
  }
}
EOF
"$PIONC" build -o "$TMP_DIR/traps_bin" "$TMP_DIR/traps.pion"
OOB_ERR="$("$TMP_DIR/traps_bin" oob_end_20 2>&1 || true)"
case "$OOB_ERR" in
  *"index 20 out of bounds (len 16)"*) ;;
  *) echo "FAIL: expected 'index 20 out of bounds (len 16)' on stderr, got: $OOB_ERR" >&2; exit 1 ;;
esac
echo "PASS: Native OOB diagnostic exact byte-end ('index 20 out of bounds (len 16)')"

# Native setjmp/longjmp C harness: proves pion_panic_oob is entered with exact (idx, len)
# AND dst bytes remain 100% untouched before panic across all 15 trap modes.
cat > "$TMP_DIR/native_trap_probe.pion" <<'EOF'
pub extern "C" fn make_buf(len : Int, fill : Int) -> FixedArray[Byte] {
  FixedArray::make(len, fill.to_byte())
}

pub extern "C" fn check_dst_intact(d : FixedArray[Byte]) -> Int {
  let mut i = 0
  while i < 16 {
    if d[i].to_int() != 0x5A {
      return 0
    }
    i = i + 1
  }
  1
}

pub extern "C" fn run_trap(
  mode : Int,
  d : FixedArray[Byte],
  s : FixedArray[Byte],
  m : FixedArray[Byte],
  m_short : FixedArray[Byte],
) -> Unit {
  if mode == 1 {
    simd_fill_rgba8(d, 0, 5, 0xFFFFFFFFU)
  } else if mode == 2 {
    simd_fill_rgba8(d, 0, -1, 0xFFFFFFFFU)
  } else if mode == 3 {
    simd_fill_rgba8(d, 0, -2147483648, 0xFFFFFFFFU)
  } else if mode == 4 {
    simd_over_solid_rgba8(d, -1, 1, 0xFFFFFFFFU)
  } else if mode == 5 {
    simd_fill_rgba8(d, 17, 0, 0xFFFFFFFFU)
  } else if mode == 6 {
    simd_over_rgba8(d, 0, s, -1, 0)
  } else if mode == 7 {
    simd_over_mask_rgba8(d, 0, s, 0, m, 17, 0)
  } else if mode == 8 {
    simd_fill_rgba8(d, 0, 1073741824, 0xFFFFFFFFU)
  } else if mode == 9 {
    simd_over_rgba8(d, 0, s, 0, 2147483647)
  } else if mode == 10 {
    simd_over_rgba8(d, 0, d, 4, 2)
  } else if mode == 11 {
    simd_over_rgba8(d, 4, d, 0, 2)
  } else if mode == 12 {
    simd_over_solid_mask_rgba8(d, 0, d, 0, 1, 0xFFFFFFFFU)
  } else if mode == 13 {
    simd_over_solid_mask_rgba8(d, 0, d, 3, 1, 0xFFFFFFFFU)
  } else if mode == 14 {
    simd_over_mask_rgba8(d, 1, s, 0, d, 0, 2)
  } else if mode == 15 {
    // Last argument (mask) too short (len=2, n=4) -> dst must remain untouched!
    simd_over_mask_rgba8(d, 0, s, 0, m_short, 0, 4)
  }
}
EOF
cat > "$TMP_DIR/native_trap_harness.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <setjmp.h>

extern void *make_buf(int32_t len, int32_t fill);
extern int32_t check_dst_intact(void *d);
extern void run_trap(int32_t mode, void *d, void *s, void *m, void *m_short);

static jmp_buf g_jb;
static int g_caught = 0;
static int64_t g_idx = 0;
static int64_t g_len = 0;

void test_catch_oob(int64_t idx, int64_t len) {
  g_caught = 1;
  g_idx = idx;
  g_len = len;
  longjmp(g_jb, 1);
}

int main(void) {
  void *d = make_buf(16, 0x5A);
  void *s = make_buf(16, 0x33);
  void *m = make_buf(16, 0x77);
  void *m_short = make_buf(2, 0x77);
  if (check_dst_intact(d) != 1) {
    fprintf(stderr, "FAIL: initial dst check failed\n");
    return 1;
  }
  const int64_t want_idx[15] = {
    20, -1, -2147483648LL, -1, 17,
    -1, 17, 4294967296LL, 8589934588LL, 0,
    4, 0, 0, 1, 4
  };
  const int64_t want_len[15] = {
    16, 16, 16, 16, 16,
    16, 16, 16, 16, 2,
    2, 1, 1, 2, 2
  };
  for (int mode = 1; mode <= 15; mode++) {
    g_caught = 0;
    g_idx = -999999;
    g_len = -999999;
    if (setjmp(g_jb) == 0) {
      run_trap(mode, d, s, m, m_short);
    }
    if (!g_caught) {
      fprintf(stderr, "FAIL: native trap mode %d did not call pion_panic_oob\n", mode);
      return 1;
    }
    if (check_dst_intact(d) != 1) {
      fprintf(stderr, "FAIL: native trap mode %d mutated dst before panic\n", mode);
      return 1;
    }
    if (g_idx != want_idx[mode - 1] || g_len != want_len[mode - 1]) {
      fprintf(stderr, "FAIL: mode %d expected (%lld, %lld), got (%lld, %lld)\n",
              mode, (long long)want_idx[mode - 1], (long long)want_len[mode - 1],
              (long long)g_idx, (long long)g_len);
      return 1;
    }
  }
  printf("PASS: Native setjmp/longjmp traps (15/15) entered pion_panic_oob with exact (idx,len) & dst untouched\n");
  return 0;
}
EOF
QBE_BIN="${PION_QBE:-$ROOT_DIR/out/qbe}"
RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
"$PIONC" build --no-main "$TMP_DIR/native_trap_probe.pion" --emit-ssa "$TMP_DIR/native_trap_probe.ssa" >/dev/null
sed 's/call \$pion_panic_oob/call \$test_catch_oob/g' "$TMP_DIR/native_trap_probe.ssa" > "$TMP_DIR/native_trap_probe_hook.ssa"
"$QBE_BIN" -o "$TMP_DIR/native_trap_probe_hook.s" "$TMP_DIR/native_trap_probe_hook.ssa"
cc -O2 "$TMP_DIR/native_trap_harness.c" "$TMP_DIR/native_trap_probe_hook.s" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/native_trap_harness"
"$TMP_DIR/native_trap_harness"

# ── 4. Wasm32 (+simd128) parity + per-kernel bytecode decoder + dst-untouched traps
"$PIONC" build --target wasm32 --release -o "$TMP_DIR/parity.wasm" "$TMP_DIR/parity.pion"

# Standalone 0-import probe calling all 5 kernels
cat > "$TMP_DIR/probe_0imp.pion" <<'EOF'
pub extern "C" fn probe_all() -> Int {
  let dst = FixedArray::make(24, (213).to_byte())
  let src = FixedArray::make(24, (3).to_byte())
  let mask = FixedArray::make(6, (255).to_byte())
  let mut i = 0
  while i < 6 {
    src[i * 4 + 3] = (5).to_byte()
    i = i + 1
  }
  simd_fill_rgba8(dst, 0, 6, 0x05030303U)
  simd_over_solid_rgba8(dst, 0, 6, 0x05030303U)
  simd_over_rgba8(dst, 0, src, 0, 6)
  simd_over_solid_mask_rgba8(dst, 0, mask, 0, 6, 0x05030303U)
  simd_over_mask_rgba8(dst, 0, src, 0, mask, 0, 6)
  dst[0].to_int() + dst[20].to_int()
}
EOF
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/probe_0imp.wasm" "$TMP_DIR/probe_0imp.pion"

# Per-kernel standalone 0-import probes (proves EACH of the 5 kernels independently emits +simd128)
cat > "$TMP_DIR/probe_k1_fill.pion" <<'EOF'
pub extern "C" fn run_k() -> Int {
  let d = FixedArray::make(20, (0).to_byte())
  simd_fill_rgba8(d, 0, 5, 0x05030303U)
  d[0].to_int() + d[16].to_int()
}
EOF
cat > "$TMP_DIR/probe_k2_over_solid.pion" <<'EOF'
pub extern "C" fn run_k() -> Int {
  let d = FixedArray::make(20, (213).to_byte())
  simd_over_solid_rgba8(d, 0, 5, 0x05030303U)
  d[0].to_int() + d[16].to_int()
}
EOF
cat > "$TMP_DIR/probe_k3_over.pion" <<'EOF'
pub extern "C" fn run_k() -> Int {
  let d = FixedArray::make(20, (213).to_byte())
  let s = FixedArray::make(20, (3).to_byte())
  let mut i = 0
  while i < 5 { s[i * 4 + 3] = (5).to_byte(); i = i + 1 }
  simd_over_rgba8(d, 0, s, 0, 5)
  d[0].to_int() + d[16].to_int()
}
EOF
cat > "$TMP_DIR/probe_k4_over_solid_mask.pion" <<'EOF'
pub extern "C" fn run_k() -> Int {
  let d = FixedArray::make(20, (213).to_byte())
  let m = FixedArray::make(5, (255).to_byte())
  simd_over_solid_mask_rgba8(d, 0, m, 0, 5, 0x05030303U)
  d[0].to_int() + d[16].to_int()
}
EOF
cat > "$TMP_DIR/probe_k5_over_mask.pion" <<'EOF'
pub extern "C" fn run_k() -> Int {
  let d = FixedArray::make(20, (213).to_byte())
  let s = FixedArray::make(20, (3).to_byte())
  let m = FixedArray::make(5, (255).to_byte())
  let mut i = 0
  while i < 5 { s[i * 4 + 3] = (5).to_byte(); i = i + 1 }
  simd_over_mask_rgba8(d, 0, s, 0, m, 0, 5)
  d[0].to_int() + d[16].to_int()
}
EOF
for k in k1_fill k2_over_solid k3_over k4_over_solid_mask k5_over_mask; do
  "$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/probe_${k}.wasm" "$TMP_DIR/probe_${k}.pion"
done

# Non-SIMD probe containing i32.const 125 (SLEB128 encodes as 0x41 0xFD 0x00!) to test zero false positives
cat > "$TMP_DIR/hello.pion" <<'EOF'
pub extern "C" fn add125(x : Int) -> Int {
  x + 125
}
EOF
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/hello.wasm" "$TMP_DIR/hello.pion"

# Wasm32 dst-untouched trap probe (both trap-panic AND host-import diagnostic check)
cat > "$TMP_DIR/wasm_trap_probe.pion" <<'EOF'
let g_d : FixedArray[Byte] = FixedArray::make(16, (0x5A).to_byte())
let g_s : FixedArray[Byte] = FixedArray::make(16, (0x33).to_byte())
let g_m : FixedArray[Byte] = FixedArray::make(16, (0x77).to_byte())
let g_m_short : FixedArray[Byte] = FixedArray::make(2, (0x77).to_byte())

pub extern "C" fn check_dst_intact() -> Int {
  let mut i = 0
  while i < 16 {
    if g_d[i].to_int() != 0x5A {
      return 0
    }
    i = i + 1
  }
  1
}

pub extern "C" fn run_trap(mode : Int) -> Unit {
  if mode == 1 {
    simd_fill_rgba8(g_d, 0, 5, 0xFFFFFFFFU)
  } else if mode == 2 {
    simd_fill_rgba8(g_d, 0, -1, 0xFFFFFFFFU)
  } else if mode == 3 {
    simd_fill_rgba8(g_d, 0, 1073741824, 0xFFFFFFFFU)
  } else if mode == 4 {
    simd_over_rgba8(g_d, 0, g_d, 4, 2)
  } else if mode == 5 {
    simd_over_rgba8(g_d, 4, g_d, 0, 2)
  } else if mode == 6 {
    simd_over_solid_mask_rgba8(g_d, 0, g_d, 0, 1, 0xFFFFFFFFU)
  } else if mode == 7 {
    simd_over_solid_mask_rgba8(g_d, 0, g_d, 3, 1, 0xFFFFFFFFU)
  } else if mode == 8 {
    simd_over_mask_rgba8(g_d, 1, g_s, 0, g_d, 0, 2)
  } else if mode == 9 {
    simd_over_mask_rgba8(g_d, 0, g_s, 0, g_m, 17, 0)
  } else if mode == 10 {
    simd_over_mask_rgba8(g_d, 0, g_s, 0, g_m_short, 0, 4)
  }
}
EOF
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/wasm_trap_probe.wasm" "$TMP_DIR/wasm_trap_probe.pion"
"$PIONC" build --target wasm32 --no-main --release -o "$TMP_DIR/wasm_trap_diag.wasm" "$TMP_DIR/wasm_trap_probe.pion"

# Optional wasm-opt --enable-bulk-memory --enable-simd --disable-relaxed-simd check
WASM_OPT_BIN="${PION_WASM_OPT:-}"
if [ -z "$WASM_OPT_BIN" ]; then
  if command -v wasm-opt >/dev/null 2>&1; then
    WASM_OPT_BIN="$(command -v wasm-opt)"
  elif command -v moon-wasm-opt >/dev/null 2>&1; then
    WASM_OPT_BIN="$(command -v moon-wasm-opt)"
  elif [ -n "${HOME:-}" ] && [ -x "$HOME/.moon/bin/moon-wasm-opt" ]; then
    WASM_OPT_BIN="$HOME/.moon/bin/moon-wasm-opt"
  fi
fi
if [ -n "$WASM_OPT_BIN" ]; then
  "$WASM_OPT_BIN" -Oz --enable-bulk-memory --enable-sign-ext --enable-mutable-globals --enable-nontrapping-float-to-int --enable-simd --disable-relaxed-simd "$TMP_DIR/probe_0imp.wasm" -o "$TMP_DIR/probe_0imp_opt.wasm"
  echo "PASS: wasm-opt --enable-bulk-memory --enable-simd --disable-relaxed-simd -Oz"
fi

if command -v node >/dev/null 2>&1; then
  echo "=== 4a. Wasm32 Node execution ==="
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/parity.wasm")"
  [ "$WASM_OUT" = "W1B_PARITY_OK" ] || { echo "FAIL wasm parity: $WASM_OUT" >&2; exit 1; }
  echo "PASS: Wasm32 (+simd128) full parity"

  echo "=== 4b. Wasm32 instruction-boundary decoder, per-kernel SIMD & dst-untouched traps ==="
  node - "$TMP_DIR" <<'NODE_EOF'
const fs = require('fs');
const path = require('path');
const tmpDir = process.argv[2];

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

// 1. Decoder self-test negative cases:
//    (a) i32.const 125 (0x41 0xFD 0x00) must NOT be misclassified as 0xFD SIMD!
const negConstBody = Uint8Array.from([0x41, 0xfd, 0x00, 0x0b]);
const negConstDec = decodeBody(negConstBody, 0, negConstBody.length);
if (negConstDec.fdOps.length !== 0) {
  throw new Error('Decoder false positive on i32.const 125: ' + JSON.stringify(negConstDec));
}
//    (b) Synthetic relaxed-simd i8x16.relaxed_swizzle (0xFD 0x80 0x02 = sub_op 256) MUST be caught!
const negRelaxedBody = Uint8Array.from([0xfd, 0x80, 0x02, 0x0b]);
const negRelaxedDec = decodeBody(negRelaxedBody, 0, negRelaxedBody.length);
if (negRelaxedDec.relaxedOps.length !== 1 || negRelaxedDec.relaxedOps[0] !== 256) {
  throw new Error('Decoder missed relaxed-simd 0xFD 0x100: ' + JSON.stringify(negRelaxedDec));
}
console.log('PASS: Decoder self-test (i32.const 125 zero false positive; 0xFD 0x100 relaxed-simd caught)');

// 2. Non-SIMD hello.wasm (contains i32.const 125!) must have 0 imports, 0 v128, 0 0xFD
const hello = inspectWasm(fs.readFileSync(path.join(tmpDir, 'hello.wasm')));
if (hello.imports.length !== 0 || hello.v128Locals !== 0 || hello.fdOps.length !== 0) {
  throw new Error('hello.wasm must have 0 imports and 0 SIMD, got ' + JSON.stringify(hello));
}
console.log('PASS: hello.wasm (with i32.const 125) has 0 imports, 0 v128, 0 0xFD');

// 3. Combined 5-kernel 0-import probe (note: wasm-opt may stackify v128 locals, so gate on fdOps)
const probe = inspectWasm(fs.readFileSync(path.join(tmpDir, 'probe_0imp.wasm')));
if (probe.imports.length !== 0 || probe.fdOps.length === 0 || probe.relaxedOps.length !== 0) {
  throw new Error('probe_0imp failed invariant: ' + JSON.stringify(probe));
}
console.log(`PASS: probe_0imp.wasm imports=0, v128Locals=${probe.v128Locals}, fdOps=${probe.fdOps.length}, relaxedOps=0`);

// 4. Per-kernel independent verification (each of the 5 kernels must emit fixed-width +simd128!)
const kernels = [
  ['probe_k1_fill.wasm', 6],
  ['probe_k2_over_solid.wasm', 424],
  ['probe_k3_over.wasm', 424],
  ['probe_k4_over_solid_mask.wasm', 422],
  ['probe_k5_over_mask.wasm', 422],
];
for (const [fname, want] of kernels) {
  const bytes = fs.readFileSync(path.join(tmpDir, fname));
  const info = inspectWasm(bytes);
  if (info.imports.length !== 0) throw new Error(`${fname}: expected 0 imports, got ${JSON.stringify(info.imports)}`);
  if (info.fdOps.length === 0) throw new Error(`${fname}: missing fixed-width SIMD!`);
  if (info.relaxedOps.length !== 0) throw new Error(`${fname}: relaxed-simd detected: ${JSON.stringify(info.relaxedOps)}`);
  const inst = new WebAssembly.Instance(new WebAssembly.Module(bytes), {});
  const got = inst.exports.run_k();
  if (got !== want) throw new Error(`${fname}: run_k()=${got}, want ${want}`);
  console.log(`PASS: ${fname} imports=0, v128Locals=${info.v128Locals}, fdOps=${info.fdOps.length}, relaxed=0, run_k()=${got}`);
}

// 5. Wasm32 traps (10/10) with trap-panic: trap AND leave dst 100% untouched
const trapMod = new WebAssembly.Module(fs.readFileSync(path.join(tmpDir, 'wasm_trap_probe.wasm')));
const trapInst = new WebAssembly.Instance(trapMod, {});
if (typeof trapInst.exports.pion_init === 'function') trapInst.exports.pion_init();
if (trapInst.exports.check_dst_intact() !== 1) throw new Error('Wasm32 initial dst check failed!');
for (let m = 1; m <= 10; m++) {
  let trapped = false;
  try { trapInst.exports.run_trap(m); } catch (e) { trapped = true; }
  if (!trapped) throw new Error('Wasm32 trap mode ' + m + ' did not trap!');
  if (trapInst.exports.check_dst_intact() !== 1) throw new Error('Wasm32 trap mode ' + m + ' mutated dst!');
}
console.log('PASS: Wasm32 traps (10/10) trap and leave dst 100% untouched');

// 6. Wasm32 exact OOB diagnostic parameters (mode 1: off=0, n=5, len=16 -> idx=20n, len=16n)
let diagGot = null;
const diagMod = new WebAssembly.Module(fs.readFileSync(path.join(tmpDir, 'wasm_trap_diag.wasm')));
const diagImps = {
  pion_rt: {
    __pion_rt_abi_v6() {},
    pion_panic_oob(idx, len) {
      diagGot = { idx, len };
      throw new Error('OOB_CAUGHT');
    },
  },
};
const diagInst = new WebAssembly.Instance(diagMod, diagImps);
if (typeof diagInst.exports.pion_init === 'function') diagInst.exports.pion_init();
try { diagInst.exports.run_trap(1); } catch (e) {}
if (!diagGot || diagGot.idx !== 20n || diagGot.len !== 16n) {
  throw new Error('Wasm32 mode 1 expected pion_panic_oob(20n, 16n), got ' + JSON.stringify(diagGot, (_, v) => typeof v === 'bigint' ? v.toString() + 'n' : v));
}
if (diagInst.exports.check_dst_intact() !== 1) throw new Error('Wasm32 diag mode 1 mutated dst!');
console.log('PASS: Wasm32 OOB diagnostic exact byte-end pion_panic_oob(20n, 16n) & dst untouched');
NODE_EOF
else
  echo "SKIP: node not found; skipped Wasm32 runtime checks"
fi

echo "=== 5. 4-row sparse-strip SIMD primitives (3-way bit-exact parity + OOB) ==="
cat > "$TMP_DIR/strip4_parity.pion" <<'EOF'
fn f32_hash_raw(h : UInt, v : Float) -> UInt {
  if v != v { panic("unexpected NaN in finite strip4 parity test") }
  (h ^ v.reinterpret_as_uint()) * 16777619U
}

fn f32_hash_allow_nan(h : UInt, v : Float) -> UInt {
  let bits = if v != v { 0x7FC00000U } else { v.reinterpret_as_uint() }
  (h ^ bits) * 16777619U
}

fn u8_hash(h : UInt, b : Byte) -> UInt {
  (h ^ b.to_int().reinterpret_as_uint()) * 16777619U
}

fn main(world : World) -> Unit {
  let loc : FixedArray[Float] = FixedArray::make(16, 0.0f)
  let acc : FixedArray[Float] = FixedArray::make(4, 0.0f)
  let lines : FixedArray[Float] = FixedArray::make(12, 0.0f)
  let out : FixedArray[Byte] = FixedArray::make(32, (0xA5).to_byte())
  let empty_f : FixedArray[Float] = FixedArray::make(0, 0.0f)
  let mut h : UInt = 2166136261U

  // 1. Horizontal lines (no-op, dir == 0)
  lines[0] = 0.0f; lines[1] = 1.5f; lines[2] = 4.0f; lines[3] = 1.5f
  if simd_strip_line4(loc, acc, lines, 0, 0.0f, 0.0f) != 0 { panic("horiz dir") }
  lines[1] = -0.0f; lines[3] = 0.0f
  if simd_strip_line4(loc, acc, lines, 0, 0.0f, 0.0f) != 0 { panic("neg zero horiz dir") }

  // 2. Exact integer-column vertical lines (0.0f * Inf = NaN -> vmax_precise 式 B)
  let vxs : Array[Float] = [0.0f, 1.0f, 2.0f, 3.0f, 4.0f, 1.375f, -2.5f, 6.25f]
  let mut vi = 0
  while vi < vxs.length() {
    let x = vxs[vi]
    let off = (vi % 3) * 4
    lines[off + 0] = x
    lines[off + 1] = if (vi % 2) == 0 { 0.25f } else { 3.75f }
    lines[off + 2] = x
    lines[off + 3] = if (vi % 2) == 0 { 3.75f } else { 0.25f }
    let d = simd_strip_line4(loc, acc, lines, off, 0.0f, 0.0f)
    let want_d = if (vi % 2) == 0 { -1 } else { 1 }
    if d != want_d { panic("vert dir") }
    h = (h ^ d.reinterpret_as_uint()) * 16777619U
    let mut k = 0
    while k < 16 {
      h = f32_hash_raw(h, loc[k])
      k = k + 1
    }
    k = 0
    while k < 4 {
      h = f32_hash_raw(h, acc[k])
      k = k + 1
    }
    vi = vi + 1
  }

  // 2b. Shallow x_slope = +Inf line matching vello_common 0.3.0 / strip_accum_line_nonfinite:
  //     base_yx = 0 * (-Inf) = NaN, so all 16/16 loc lanes become NaN and flush to alpha=0.
  let sh_loc : FixedArray[Float] = FixedArray::make(16, 0.5f)
  let sh_acc : FixedArray[Float] = FixedArray::make(4, 0.0f)
  let sh_line : FixedArray[Float] = [0.0f, 0.0f, 4.0f, Float::from_bits(0x00800000)]
  let sh_out : FixedArray[Byte] = FixedArray::make(16, (99).to_byte())
  if simd_strip_line4(sh_loc, sh_acc, sh_line, 0, 0.0f, 0.0f) != -1 { panic("shallow dir") }
  simd_strip_flush16(sh_loc, sh_out, 0, sh_acc, false, -1, false)
  let mut sk = 0
  while sk < 16 {
    if sh_loc[sk] == sh_loc[sk] { panic("shallow loc must be NaN") }
    if sh_out[sk].to_int() != 0 { panic("shallow alpha must be 0") }
    sk = sk + 1
  }

  // 2c. NaN contract: NaN x with finite y-diff returns dir=-1; NaN coverage saturates to v=0 so aliasing=0 yields 255
  let nan_v = Float::from_bits(0x7fc01234)
  let nan_loc : FixedArray[Float] = FixedArray::make(16, 0.0f)
  let nan_acc : FixedArray[Float] = FixedArray::make(4, 0.0f)
  let nan_line : FixedArray[Float] = [nan_v, 0.0f, 2.0f, 3.0f]
  let nan_out : FixedArray[Byte] = FixedArray::make(16, (0).to_byte())
  if simd_strip_line4(nan_loc, nan_acc, nan_line, 0, 0.0f, 0.0f) != -1 { panic("nan x dir must be -1") }
  nan_loc[0] = nan_v
  simd_strip_flush16(nan_loc, nan_out, 0, nan_acc, false, 0, false)
  if nan_out[0].to_int() != 255 { panic("nan with aliasing=0 must yield 255") }

  // 3. 200 pseudo-random lines + non-zero tile offsets
  let mut seed : UInt = 0x51A7F010U
  let mut step = 0
  while step < 200 {
    let mut k = 0
    while k < 4 {
      seed = seed ^ (seed << 13)
      seed = seed ^ (seed >> 17)
      seed = seed ^ (seed << 5)
      let rv = (seed % 1000U).reinterpret_as_int() - 300
      lines[k] = rv.to_float() * 0.01f
      k = k + 1
    }
    let tx = ((step % 7) - 3).to_float()
    let ty = (((step / 7) % 7) - 3).to_float()
    let d = simd_strip_line4(loc, acc, lines, 0, tx, ty)
    h = (h ^ d.reinterpret_as_uint()) * 16777619U
    step = step + 1
  }
  let mut k = 0
  while k < 16 { h = f32_hash_raw(h, loc[k]); k = k + 1 }
  k = 0
  while k < 4 { h = f32_hash_raw(h, acc[k]); k = k + 1 }

  // 4. Aliasing: loc == acc and lines == loc
  let alias_arr : FixedArray[Float] = FixedArray::make(16, 0.0f)
  k = 0
  while k < 16 { alias_arr[k] = (k % 5).to_float() * 0.75f; k = k + 1 }
  let ad = simd_strip_line4(alias_arr, alias_arr, alias_arr, 4, 0.0f, 0.0f)
  h = (h ^ ad.reinterpret_as_uint()) * 16777619U
  k = 0
  while k < 16 { h = f32_hash_raw(h, alias_arr[k]); k = k + 1 }

  // 5. Flush16 across extreme floats, even_odd, aliasing, reset_loc, out_off, and loc==acc
  let pos_inf = 1.0f / 0.0f
  let neg_inf = -1.0f / 0.0f
  let qnan = 0.0f / 0.0f
  let ext : FixedArray[Float] = [
    0.0f, -0.0f, 0.5f, -0.5f,
    1.0f, -1.0f, 1.5f, -1.5f,
    2.5f, -2.5f, 8388607.5f, -8388607.5f,
    8388608.0f, pos_inf, neg_inf, qnan
  ]
  let racc : FixedArray[Float] = [0.25f, -0.5f, 1.0f, -0.0f]
  let aliasings : Array[Int] = [-1, 0, 1, 128, 255, 256]
  let mut eo_i = 0
  while eo_i < 2 {
    let eo = eo_i != 0
    let mut ai = 0
    while ai < aliasings.length() {
      let mut rl_i = 0
      while rl_i < 2 {
        let rl = rl_i != 0
        let fl : FixedArray[Float] = FixedArray::make(16, 0.0f)
        k = 0
        while k < 16 { fl[k] = ext[k]; k = k + 1 }
        let acc_arg = if rl { racc } else { empty_f }
        simd_strip_flush16(fl, out, 3, acc_arg, eo, aliasings[ai], rl)
        k = 0
        while k < 32 { h = u8_hash(h, out[k]); k = k + 1 }
        k = 0
        while k < 16 { h = f32_hash_allow_nan(h, fl[k]); k = k + 1 }
        rl_i = rl_i + 1
      }
      ai = ai + 1
    }
    eo_i = eo_i + 1
  }

  // Flush16 with loc == acc and reset_loc == true
  simd_strip_flush16(alias_arr, out, 0, alias_arr, true, -1, true)
  k = 0
  while k < 16 { h = u8_hash(h, out[k]); h = f32_hash_raw(h, alias_arr[k]); k = k + 1 }

  io_println(world, "STRIP4_HASH=" + h.to_string())
}
EOF

PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$TMP_DIR/cas_strip_simd" "$PIONC" build --release -o "$TMP_DIR/strip4_simd" "$TMP_DIR/strip4_parity.pion"
PION_KEEP_NATIVE_SSA=1 PION_RT_SIMD_LIB=0 PION_CACHE_DIR="$TMP_DIR/cas_strip_scalar" "$PIONC" build --release -o "$TMP_DIR/strip4_scalar" "$TMP_DIR/strip4_parity.pion"
"$PIONC" build --target wasm32 --release -o "$TMP_DIR/strip4_wasm.wasm" "$TMP_DIR/strip4_parity.pion"

STRIP_SIMD_OUT="$("$TMP_DIR/strip4_simd")"
STRIP_SCALAR_OUT="$("$TMP_DIR/strip4_scalar")"
echo "Native SIMD:   $STRIP_SIMD_OUT"
echo "Native Scalar: $STRIP_SCALAR_OUT"
[ "$STRIP_SIMD_OUT" = "$STRIP_SCALAR_OUT" ] || { echo "FAIL: strip4 Native SIMD != Native Scalar!" >&2; exit 1; }
case "$STRIP_SIMD_OUT" in
  STRIP4_HASH=*) ;;
  *) echo "FAIL: unexpected strip4 output: $STRIP_SIMD_OUT" >&2; exit 1 ;;
esac

if [ -s "$SIMD_LIB_E2E" ]; then
  if ! grep -Eq 'call \$pion_simd_strip_line4\(' "$TMP_DIR/cas_strip_simd/ssa/"*.ssa 2>/dev/null ||
     grep -Eq '^function w \$pion_simd_strip_line4\(' "$TMP_DIR/cas_strip_simd/ssa/"*.ssa 2>/dev/null; then
    echo "FAIL: default build did not leave pion_simd_strip_line4 external for libpionrt_simd.a" >&2
    exit 1
  fi
fi
if ! grep -Eq '^function w \$pion_simd_strip_line4\(' "$TMP_DIR/cas_strip_scalar/ssa/"*.ssa 2>/dev/null; then
  echo "FAIL: PION_RT_SIMD_LIB=0 build did not emit scalar pion_simd_strip_line4 fallback" >&2
  exit 1
fi
if command -v nm >/dev/null 2>&1; then
  # Separate archive member gate: RGBA8-only binary must NOT pull pion_simd_strip_* symbols,
  # and strip4-only binary must NOT pull pion_simd_fill_rgba8!
  [ -f "$TMP_DIR/parity_rel" ] || { echo "FAIL: missing $TMP_DIR/parity_rel" >&2; exit 1; }
  if nm "$TMP_DIR/parity_rel" 2>/dev/null | grep -Eq ' _?pion_simd_strip_(line4|flush16)$'; then
    echo "FAIL: RGBA8-only binary pulled in pion_simd_strip_* symbols from libpionrt_simd.a!" >&2
    exit 1
  fi
  if ! nm "$TMP_DIR/strip4_simd" 2>/dev/null | grep -Eq ' [Tt] _?pion_simd_strip_line4$'; then
    echo "FAIL: strip4_simd missing linked pion_simd_strip_line4 symbol" >&2
    exit 1
  fi
  if nm "$TMP_DIR/strip4_simd" 2>/dev/null | grep -Eq ' _?pion_simd_fill_rgba8$'; then
    echo "FAIL: strip4-only binary pulled in pion_simd_fill_rgba8 from libpionrt_simd.a!" >&2
    exit 1
  fi
  echo "PASS: strip4 Native symbol external-vs-scalar fallback + separate archive member (+0 B RGBA8) verified"
fi

if command -v node >/dev/null 2>&1; then
  STRIP_WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/strip4_wasm.wasm")"
  echo "Wasm32 SIMD:   $STRIP_WASM_OUT"
  [ "$STRIP_WASM_OUT" = "$STRIP_SIMD_OUT" ] || { echo "FAIL: strip4 Wasm32 != Native SIMD!" >&2; exit 1; }
  echo "PASS: strip4 3-way bit-exact parity (Native SIMD == Native Scalar == Wasm32 +simd128)"
fi

# Standalone 0-import Wasm32 probe for strip4 (validates wasm-opt --enable-simd --disable-relaxed-simd)
cat > "$TMP_DIR/strip4_0imp.pion" <<'EOF'
pub extern "C" fn run_strip(mode : Int) -> Int {
  let loc : FixedArray[Float] = FixedArray::make(if mode == 1 { 15 } else { 16 }, 0.0f)
  let acc : FixedArray[Float] = FixedArray::make(if mode == 2 { 3 } else { 4 }, 0.0f)
  let acc_fl : FixedArray[Float] = if mode == 4 || mode == 6 { FixedArray::make(3, 0.0f) } else { acc }
  let lines : FixedArray[Float] = [1.0f, 0.25f, 1.0f, 3.75f]
  let out : FixedArray[Byte] = FixedArray::make(16, (0).to_byte())
  let line_off = if mode == 3 { 1 } else { 0 }
  let out_off = if mode == 5 { 1 } else { 0 }
  let d = simd_strip_line4(loc, acc, lines, line_off, 0.0f, 0.0f)
  simd_strip_flush16(loc, out, out_off, acc_fl, false, -1, mode != 6)
  d + out[4].to_int() * 1000 + out[5].to_int()
}
EOF
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/strip4_0imp.wasm" "$TMP_DIR/strip4_0imp.pion"
if [ -n "$WASM_OPT_BIN" ]; then
  "$WASM_OPT_BIN" -Oz --enable-bulk-memory --enable-sign-ext --enable-mutable-globals --enable-nontrapping-float-to-int --enable-simd --disable-relaxed-simd "$TMP_DIR/strip4_0imp.wasm" -o "$TMP_DIR/strip4_0imp_opt.wasm"
  echo "PASS: strip4 wasm-opt --enable-simd --disable-relaxed-simd -Oz"
fi
if command -v node >/dev/null 2>&1; then
  node - "$TMP_DIR/strip4_0imp.wasm" "$TMP_DIR/strip4_0imp_opt.wasm" <<'NODE_STRIP_EOF'
const fs = require('fs');
for (const p of process.argv.slice(2)) {
  if (!fs.existsSync(p)) continue;
  const bytes = fs.readFileSync(p);
  const mod = new WebAssembly.Module(bytes);
  const imps = WebAssembly.Module.imports(mod);
  if (imps.length !== 0) throw new Error(p + ': expected 0 imports, got ' + JSON.stringify(imps));
  const inst = new WebAssembly.Instance(mod, {});
  const r0 = inst.exports.run_strip(0);
  if (r0 !== 191254) throw new Error(p + ': run_strip(0) expected 191254, got ' + r0);
  const r6 = inst.exports.run_strip(6);
  if (r6 !== 191254) throw new Error(p + ': run_strip(6) expected 191254, got ' + r6);
  for (const m of [1, 2, 3, 4, 5]) {
    let trapped = false;
    try { inst.exports.run_strip(m); } catch (e) { trapped = true; }
    if (!trapped) throw new Error(p + ': run_strip(' + m + ') did not trap OOB!');
  }
}
console.log('PASS: strip4_0imp.wasm (+ wasm-opt) 0-import, ok(0,6)=191254, traps OOB(1..5)');
NODE_STRIP_EOF
fi

# User FFI symbol `__pion_strip_slice` must NOT collide with internal Wasm strip slice helper
cat > "$TMP_DIR/strip4_ffi_name.pion" <<'EOF'
pub extern "C" fn my_slice(a : Int) -> Int = "__pion_strip_slice" { a + 17 }
pub extern "C" fn run() -> Int {
  let loc : FixedArray[Float] = FixedArray::make(16, 0.0f)
  let acc : FixedArray[Float] = FixedArray::make(4, 0.0f)
  let xs : FixedArray[Float] = [0.0f, 0.0f, 2.0f, 3.0f]
  simd_strip_line4(loc, acc, xs, 0, 0.0f, 0.0f) + unsafe { my_slice(20) }
}
fn main(w : World) -> Unit { io_println(w, unsafe { run() }.to_string()) }
EOF
"$PIONC" build --release -o "$TMP_DIR/strip4_ffi_nat" "$TMP_DIR/strip4_ffi_name.pion"
"$PIONC" build --target wasm32 --release -o "$TMP_DIR/strip4_ffi.wasm" "$TMP_DIR/strip4_ffi_name.pion"
FFI_NAT_OUT="$("$TMP_DIR/strip4_ffi_nat")"
[ "$FFI_NAT_OUT" = "36" ] || { echo "FAIL: strip4 FFI native got $FFI_NAT_OUT (want 36)" >&2; exit 1; }
if command -v node >/dev/null 2>&1; then
  FFI_WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/strip4_ffi.wasm")"
  [ "$FFI_WASM_OUT" = "36" ] || { echo "FAIL: strip4 FFI wasm got $FFI_WASM_OUT (want 36)" >&2; exit 1; }
fi
echo "PASS: user FFI symbol __pion_strip_slice compiles and returns 36 on Native and Wasm32"

echo "=== W1-B RGBA8 + STRIP4 E2E ALL PASSED ==="
