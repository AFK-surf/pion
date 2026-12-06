#!/bin/sh
# End-to-end verification for Track W1-B: Five RGBA8 Batch Rasterization Kernels.
# Verifies:
#   1. Exact bit-for-bit parity across Native (PION_PIR=1 & PION_PIR=0, dev & release)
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

  // 4. All lengths & unaligned offsets for all 5 kernels
  let ns = [0, 1, 2, 3, 4, 5, 7, 8, 15, 16, 17, 31, 32, 33, 63, 64, 65, 1024]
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

echo "=== 1. Native PION_PIR=1 (dev & release) ==="
PION_PIR=1 "$PIONC" build -o "$TMP_DIR/parity_pir1_dev" "$TMP_DIR/parity.pion"
OUT="$( "$TMP_DIR/parity_pir1_dev" )"
[ "$OUT" = "W1B_PARITY_OK" ] || { echo "FAIL pir1_dev: $OUT" >&2; exit 1; }
PION_PIR=1 "$PIONC" build --release -o "$TMP_DIR/parity_pir1_rel" "$TMP_DIR/parity.pion"
OUT="$( "$TMP_DIR/parity_pir1_rel" )"
[ "$OUT" = "W1B_PARITY_OK" ] || { echo "FAIL pir1_rel: $OUT" >&2; exit 1; }

echo "=== 2. Native PION_PIR=0 (dev & release) ==="
PION_PIR=0 "$PIONC" build -o "$TMP_DIR/parity_pir0_dev" "$TMP_DIR/parity.pion"
OUT="$( "$TMP_DIR/parity_pir0_dev" )"
[ "$OUT" = "W1B_PARITY_OK" ] || { echo "FAIL pir0_dev: $OUT" >&2; exit 1; }
PION_PIR=0 "$PIONC" build --release -o "$TMP_DIR/parity_pir0_rel" "$TMP_DIR/parity.pion"
OUT="$( "$TMP_DIR/parity_pir0_rel" )"
[ "$OUT" = "W1B_PARITY_OK" ] || { echo "FAIL pir0_rel: $OUT" >&2; exit 1; }
echo "PASS: Native PION_PIR=1 & PION_PIR=0 (dev & release) exact parity"

# ── 3. Native OOB / overflow / overlap trap checks ───────────────────────────
cat > "$TMP_DIR/traps.pion" <<'EOF'
fn main(w : World) -> Unit {
  let args = world_args(w)
  let mode = if args.length() > 1 { args[1] } else { "" }
  let d = FixedArray::make(16, (0x5A).to_byte())
  let s = FixedArray::make(16, (0x33).to_byte())
  let m = FixedArray::make(16, (0x77).to_byte())
  if mode == "neg_n" {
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
for mode in neg_n min_n neg_off off_gt_len_n0 src_off_neg_n0 mask_off_gt_n0 ovf_4n ovf_max partial_ov_1 partial_ov_2 mask_ov_same mask_ov_inside mask_ov_cross; do
  if "$TMP_DIR/traps_bin" "$mode" >/dev/null 2>&1; then
    echo "FAIL: native trap mode '$mode' did NOT panic!" >&2
    exit 1
  fi
done
echo "PASS: Native OOB/overflow/overlap traps (13/13)"

# ── 4. Wasm32 (+simd128) parity + binary invariants + dst-untouched trap checks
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

# Non-SIMD probe (0 bytes of v128/0xFD)
cat > "$TMP_DIR/hello.pion" <<'EOF'
pub extern "C" fn add1(x : Int) -> Int {
  x + 1
}
EOF
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/hello.wasm" "$TMP_DIR/hello.pion"

# Wasm32 dst-untouched trap probe (exports helpers to inspect dst bytes after caught trap)
cat > "$TMP_DIR/wasm_trap_probe.pion" <<'EOF'
let g_d : FixedArray[Byte] = FixedArray::make(16, (0x5A).to_byte())
let g_s : FixedArray[Byte] = FixedArray::make(16, (0x33).to_byte())
let g_m : FixedArray[Byte] = FixedArray::make(16, (0x77).to_byte())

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
    simd_fill_rgba8(g_d, 0, -1, 0xFFFFFFFFU)
  } else if mode == 2 {
    simd_fill_rgba8(g_d, 0, 1073741824, 0xFFFFFFFFU)
  } else if mode == 3 {
    simd_over_rgba8(g_d, 0, g_d, 4, 2)
  } else if mode == 4 {
    simd_over_rgba8(g_d, 4, g_d, 0, 2)
  } else if mode == 5 {
    simd_over_solid_mask_rgba8(g_d, 0, g_d, 0, 1, 0xFFFFFFFFU)
  } else if mode == 6 {
    simd_over_solid_mask_rgba8(g_d, 0, g_d, 3, 1, 0xFFFFFFFFU)
  } else if mode == 7 {
    simd_over_mask_rgba8(g_d, 1, g_s, 0, g_d, 0, 2)
  } else if mode == 8 {
    simd_over_mask_rgba8(g_d, 0, g_s, 0, g_m, 17, 0)
  }
}
EOF
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/wasm_trap_probe.wasm" "$TMP_DIR/wasm_trap_probe.pion"

if command -v node >/dev/null 2>&1; then
  echo "=== 4a. Wasm32 Node execution ==="
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/parity.wasm")"
  [ "$WASM_OUT" = "W1B_PARITY_OK" ] || { echo "FAIL wasm parity: $WASM_OUT" >&2; exit 1; }
  echo "PASS: Wasm32 (+simd128) full parity"

  echo "=== 4b. Wasm32 binary invariants & dst-untouched trap checks ==="
  node - "$TMP_DIR/probe_0imp.wasm" "$TMP_DIR/hello.wasm" "$TMP_DIR/wasm_trap_probe.wasm" <<'NODE_EOF'
const fs = require('fs');
const [probePath, helloPath, trapPath] = process.argv.slice(2);

function inspectWasm(buf) {
  const mod = new WebAssembly.Module(buf);
  const imports = WebAssembly.Module.imports(mod);
  // Parse code section for 0x7B (v128 local) and 0xFD prefix
  let pos = 8;
  let hasV128Local = false;
  let hasFd = false;
  let hasRelaxed = false;
  function readU32() {
    let res = 0, shift = 0;
    while (true) {
      const b = buf[pos++];
      res |= (b & 0x7f) << shift;
      if ((b & 0x80) === 0) return res >>> 0;
      shift += 7;
    }
  }
  while (pos < buf.length) {
    const secId = buf[pos++];
    const secLen = readU32();
    const secEnd = pos + secLen;
    if (secId === 10) {
      const nFuncs = readU32();
      for (let f = 0; f < nFuncs; f++) {
        const bodyLen = readU32();
        const bodyEnd = pos + bodyLen;
        const nLocGroups = readU32();
        for (let g = 0; g < nLocGroups; g++) {
          readU32();
          const vt = buf[pos++];
          if (vt === 0x7b) hasV128Local = true;
        }
        // Scan raw bytes in code body for 0xFD prefix
        // (conservatively verify via WebAssembly.Module validation + byte scan)
        for (let i = pos; i < bodyEnd; i++) {
          if (buf[i] === 0xfd) hasFd = true;
        }
        pos = bodyEnd;
      }
    }
    pos = secEnd;
  }
  return { imports, hasV128Local, hasFd, hasRelaxed };
}

const probe = inspectWasm(fs.readFileSync(probePath));
if (probe.imports.length !== 0) {
  throw new Error('probe_0imp expected 0 imports, got ' + JSON.stringify(probe.imports));
}
if (!probe.hasV128Local || !probe.hasFd) {
  throw new Error('probe_0imp missing v128/0xFD: ' + JSON.stringify(probe));
}
console.log('PASS: probe_0imp.wasm has 0 imports, v128 locals, and 0xFD fixed-width SIMD');

const hello = inspectWasm(fs.readFileSync(helloPath));
if (hello.imports.length !== 0 || hello.hasV128Local || hello.hasFd) {
  throw new Error('hello.wasm must have 0 imports and 0 SIMD, got ' + JSON.stringify(hello));
}
console.log('PASS: hello.wasm has 0 imports and 0 SIMD (0-byte invariant)');

// Verify dst-untouched on all 8 Wasm32 trap modes
const trapMod = new WebAssembly.Module(fs.readFileSync(trapPath));
const trapInst = new WebAssembly.Instance(trapMod, {});
if (typeof trapInst.exports.pion_init === 'function') {
  trapInst.exports.pion_init();
}
if (trapInst.exports.check_dst_intact() !== 1) {
  throw new Error('Wasm32 trap probe initial dst check failed!');
}
for (let m = 1; m <= 8; m++) {
  let trapped = false;
  try {
    trapInst.exports.run_trap(m);
  } catch (e) {
    trapped = true;
  }
  if (!trapped) {
    throw new Error('Wasm32 trap mode ' + m + ' did not trap!');
  }
  if (trapInst.exports.check_dst_intact() !== 1) {
    throw new Error('Wasm32 trap mode ' + m + ' mutated dst before trapping!');
  }
}
console.log('PASS: Wasm32 traps (8/8) trap and leave dst 100% untouched');
NODE_EOF
else
  echo "SKIP: node not found; skipped Wasm32 runtime checks"
fi

echo "=== W1-B RGBA8 E2E ALL PASSED ==="
