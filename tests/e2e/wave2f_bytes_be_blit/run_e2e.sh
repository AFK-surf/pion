#!/usr/bin/env sh
# Wave 2 PR F E2E: Bytes / BytesView full LE+BE binary readers and writers + blit_to / copy_from_string
# (Native dev & release + Wasm32 Node & Web + OOB/overflow/mmap_ro panics + Mutex frozen Bytes
# + wide reads in BCE-versioned loops).
set -eu
. "$(dirname -- "$0")/../lib.sh"

ROOT_DIR="$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc_linux}"
if [ ! -x "$PIONC" ] && [ -x "$ROOT_DIR/out/pionc2" ]; then
  PIONC="$ROOT_DIR/out/pionc2"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

echo "=== Wave 2 PR F E2E: Bytes / BytesView LE+BE Readers, Writers & Blit Primitives ==="

part_a() {
wf > "$TMP_DIR/main.pion" <<'EOF'
fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic("FAIL: " + msg)
  }
}

fn check_writers() -> Unit {
  let b = Bytes::new(10)
  b.write_i8(0, (-128).to_int8())
  b.write_u8(9, 0x1ff)
  b.write_i16_le(1, -32768)
  must(b.read_i16_le(1) == -32768, "i16 le")
  b.write_i16_be(1, -32767)
  must(b.read_i16_be(1) == -32767 && b.read_u8(1) == 128 && b.read_u8(2) == 1, "i16 be")
  b.write_u16_le(1, 0x11234)
  must(b.read_u16_le(1) == 0x1234, "u16 le truncation")
  b.write_u16_be(1, 0x123456)
  must(b.read_u16_be(1) == 0x3456 && b.read_u8(1) == 0x34 && b.read_u8(2) == 0x56, "u16 be truncation")
  b.write_i32_le(1, -2147483648)
  must(b.read_i32_le(1) == -2147483648, "i32 le")
  b.write_i32_be(1, -2147483647)
  must(b.read_i32_be(1) == -2147483647, "i32 be")
  b.write_u32_le(1, 0xffffffffU)
  must(b.read_u32_le(1) == 0xffffffffU, "u32 le")
  b.write_u32_be(1, 0x89abcdefU)
  must(b.read_u32_be(1) == 0x89abcdefU && b.read_u32_le(1) == 0xefcdab89U, "u32 be")
  b.write_i64_le(1, -9223372036854775808L)
  must(b.read_i64_le(1) == -9223372036854775808L, "i64 le")
  b.write_i64_be(1, -2L)
  must(b.read_i64_be(1) == -2L, "i64 be")
  b.write_u64_le(1, 0xffffffffffffffffUL)
  must(b.read_u64_le(1) == 0xffffffffffffffffUL, "u64 le")
  b.write_u64_be(1, 0x8123456789abcdefUL)
  must(b.read_u64_be(1) == 0x8123456789abcdefUL, "u64 be")
  let expected = [0x81, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef]
  let mut i = 0
  while i < expected.length() {
    must(b.read_u8(i + 1) == expected[i], "u64 be byte order")
    i += 1
  }
  for bits in [1, -2147483648, 0x7fc01234] {
    let v = Float::from_bits(bits)
    b.write_f32_le(1, v)
    must(b.read_f32_le(1).to_bits() == bits, "f32 le bits")
    b.write_f32_be(1, v)
    must(b.read_f32_be(1).to_bits() == bits, "f32 be bits")
  }
  for bits in [1L, -9223372036854775808L, 0x7ff8000000000001L] {
    let v = Double::from_bits(bits)
    b.write_f64_le(1, v)
    must(b.read_f64_le(1).to_bits() == bits, "f64 le bits")
    b.write_f64_be(1, v)
    must(b.read_f64_be(1).to_bits() == bits, "f64 be bits")
  }
  must(b.read_i8(0).to_int() == -128 && b.read_u8(9) == 255, "i8/u8 guards")
  Bytes::new(8).write_f64_be(0, 1.25)
}

fn make_test_buf() -> Bytes {
  // 32 bytes:
  // [0..1]   : 0x00, 0x7F, 0x80, 0xFF (i8/u8 edge values) -> offsets 0..3
  // [4..7]   : 0x12, 0x34, 0x80, 0x01 (i16/u16 BE & LE)
  // [8..11]  : 0x12, 0x34, 0x56, 0x78 (i32/u32 BE=0x12345678, LE=0x78563412)
  // [12..15] : 0x80, 0x00, 0x00, 0x01 (i32 BE=-2147483647, u32 BE=0x80000001)
  // [16..23] : 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08 (i64/u64 BE & LE)
  // [24..27] : 0x3F, 0xC0, 0x00, 0x00 (f32 BE = 1.5f)
  // [28..35] : 0x40, 0x09, 0x21, 0xFB, 0x54, 0x44, 0x2D, 0x18 (f64 BE = 3.141592653589793)
  // [36..39] : 0x00, 0x00, 0xC0, 0x3F (f32 LE = 1.5f)
  // [40..47] : 0x18, 0x2D, 0x44, 0x54, 0xFB, 0x21, 0x09, 0x40 (f64 LE = 3.141592653589793)
  // [48..55] : 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF (all-ones: -1 / max unsigned)
  // [56..59] : 0x80, 0x00, 0x00, 0x00 (f32 BE = -0.0f)
  // [60..67] : 0x7F, 0xF8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01 (f64 BE = qNaN payload 1)
  let b = Bytes::new(68)
  b[0] = b'\x00'
  b[1] = b'\x7f'
  b[2] = b'\x80'
  b[3] = b'\xff'
  b[4] = b'\x12'
  b[5] = b'\x34'
  b[6] = b'\x80'
  b[7] = b'\x01'
  b[8] = b'\x12'
  b[9] = b'\x34'
  b[10] = b'\x56'
  b[11] = b'\x78'
  b[12] = b'\x80'
  b[13] = b'\x00'
  b[14] = b'\x00'
  b[15] = b'\x01'
  b[16] = b'\x01'
  b[17] = b'\x02'
  b[18] = b'\x03'
  b[19] = b'\x04'
  b[20] = b'\x05'
  b[21] = b'\x06'
  b[22] = b'\x07'
  b[23] = b'\x08'
  b[24] = b'\x3f'
  b[25] = b'\xc0'
  b[26] = b'\x00'
  b[27] = b'\x00'
  b[28] = b'\x40'
  b[29] = b'\x09'
  b[30] = b'\x21'
  b[31] = b'\xfb'
  b[32] = b'\x54'
  b[33] = b'\x44'
  b[34] = b'\x2d'
  b[35] = b'\x18'
  b[36] = b'\x00'
  b[37] = b'\x00'
  b[38] = b'\xc0'
  b[39] = b'\x3f'
  b[40] = b'\x18'
  b[41] = b'\x2d'
  b[42] = b'\x44'
  b[43] = b'\x54'
  b[44] = b'\xfb'
  b[45] = b'\x21'
  b[46] = b'\x09'
  b[47] = b'\x40'
  let mut k = 48
  while k < 56 {
    b[k] = b'\xff'
    k += 1
  }
  b[56] = b'\x80'
  b[60] = b'\x7f'
  b[61] = b'\xf8'
  b[67] = b'\x01'
  b
}

fn check_readers_bytes(b : Bytes) -> Unit {
  must(b.read_i8(0).to_int() == 0, "b.read_i8(0)")
  must(b.read_i8(1).to_int() == 127, "b.read_i8(1)")
  must(b.read_i8(2).to_int() == -128, "b.read_i8(2)")
  must(b.read_i8(3).to_int() == -1, "b.read_i8(3)")

  must(b.read_u8(0) == 0, "b.read_u8(0)")
  must(b.read_u8(1) == 127, "b.read_u8(1)")
  must(b.read_u8(2) == 128, "b.read_u8(2)")
  must(b.read_u8(3) == 255, "b.read_u8(3)")

  must(b.read_u16_be(4) == 0x1234, "b.read_u16_be(4)")
  must(b.read_i16_be(4) == 0x1234, "b.read_i16_be(4)")
  must(b.read_u16_le(4) == 0x3412, "b.read_u16_le(4)")
  must(b.read_i16_le(4) == 0x3412, "b.read_i16_le(4)")
  must(b.read_u16_be(6) == 0x8001, "b.read_u16_be(6)")
  must(b.read_i16_be(6) == -32767, "b.read_i16_be(6)")
  must(b.read_u16_le(6) == 0x0180, "b.read_u16_le(6)")
  must(b.read_i16_be(48) == -1, "b.read_i16_be(48)")
  must(b.read_u16_be(48) == 65535, "b.read_u16_be(48)")
  must(b.read_i16_le(48) == -1, "b.read_i16_le(48)")
  must(b.read_u16_le(48) == 65535, "b.read_u16_le(48)")

  must(b.read_i32_be(8) == 0x12345678, "b.read_i32_be(8)")
  must(b.read_u32_be(8) == 0x12345678U, "b.read_u32_be(8)")
  must(b.read_i32_le(8) == 0x78563412, "b.read_i32_le(8)")
  must(b.read_u32_le(8) == 0x78563412U, "b.read_u32_le(8)")
  must(b.read_i32_be(12) == -2147483647, "b.read_i32_be(12)")
  must(b.read_u32_be(12) == 0x80000001U, "b.read_u32_be(12)")
  must(b.read_i32_be(48) == -1, "b.read_i32_be(48)")
  must(b.read_u32_be(48) == 0xFFFFFFFFU, "b.read_u32_be(48)")
  must(b.read_i32_le(48) == -1, "b.read_i32_le(48)")
  must(b.read_u32_le(48) == 0xFFFFFFFFU, "b.read_u32_le(48)")

  // Unaligned 32-bit BE/LE at offset 9: [0x34, 0x56, 0x78, 0x80]
  must(b.read_u32_be(9) == 0x34567880U, "b.read_u32_be unaligned")
  must(b.read_u32_le(9) == 0x80785634U, "b.read_u32_le unaligned")

  must(b.read_i64_be(16) == 0x0102030405060708L, "b.read_i64_be(16)")
  must(b.read_u64_be(16) == 0x0102030405060708UL, "b.read_u64_be(16)")
  must(b.read_i64_le(16) == 0x0807060504030201L, "b.read_i64_le(16)")
  must(b.read_u64_le(16) == 0x0807060504030201UL, "b.read_u64_le(16)")
  must(b.read_i64_be(48) == -1L, "b.read_i64_be(48)")
  must(b.read_u64_be(48) == 0xFFFFFFFFFFFFFFFFUL, "b.read_u64_be(48)")
  must(b.read_i64_le(48) == -1L, "b.read_i64_le(48)")
  must(b.read_u64_le(48) == 0xFFFFFFFFFFFFFFFFUL, "b.read_u64_le(48)")

  // Unaligned 64-bit BE at offset 17: [0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x3f]
  must(b.read_u64_be(17) == 0x020304050607083FUL, "b.read_u64_be unaligned")

  must(b.read_f32_be(24) == 1.5f, "b.read_f32_be(24)")
  must(b.read_f32_le(36) == 1.5f, "b.read_f32_le(36)")
  must(b.read_f32_be(56).to_bits() == -2147483648, "b.read_f32_be(-0.0f)")
  must(b.read_f64_be(28) == 3.141592653589793, "b.read_f64_be(28)")
  must(b.read_f64_le(40) == 3.141592653589793, "b.read_f64_le(40)")
  must(b.read_f64_be(60).is_nan(), "b.read_f64_be(60) is_nan")
  must(b.read_f64_be(60).to_bits() == 0x7FF8000000000001L, "b.read_f64_be(60) payload")
}

fn check_readers_view(b : Bytes) -> Unit {
  // Non-zero base offset slice (base = 4), plus nested subview!
  let v = b.view(4, 68)
  must(v.read_i8(0).to_int() == 0x12, "v.read_i8(0)")
  must(v.read_u8(2) == 0x80, "v.read_u8(2)")
  must(v.read_u16_be(0) == 0x1234, "v.read_u16_be(0)")
  must(v.read_i16_be(2) == -32767, "v.read_i16_be(2)")
  must(v.read_u16_le(0) == 0x3412, "v.read_u16_le(0)")
  must(v.read_i16_le(44) == -1, "v.read_i16_le(44)")
  must(v.read_i32_be(4) == 0x12345678, "v.read_i32_be(4)")
  must(v.read_u32_be(8) == 0x80000001U, "v.read_u32_be(8)")
  must(v.read_i32_le(4) == 0x78563412, "v.read_i32_le(4)")
  must(v.read_u32_le(44) == 0xFFFFFFFFU, "v.read_u32_le(44)")
  must(v.read_i64_be(12) == 0x0102030405060708L, "v.read_i64_be(12)")
  must(v.read_u64_be(12) == 0x0102030405060708UL, "v.read_u64_be(12)")
  must(v.read_i64_le(12) == 0x0807060504030201L, "v.read_i64_le(12)")
  must(v.read_u64_le(44) == 0xFFFFFFFFFFFFFFFFUL, "v.read_u64_le(44)")
  must(v.read_f32_be(20) == 1.5f, "v.read_f32_be(20)")
  must(v.read_f32_le(32) == 1.5f, "v.read_f32_le(32)")
  must(v.read_f64_be(24) == 3.141592653589793, "v.read_f64_be(24)")
  must(v.read_f64_le(36) == 3.141592653589793, "v.read_f64_le(36)")

  // Nested subview starting at byte 16 of b (offset 12 of v)
  let sv = v.subview(12, 32)
  must(sv.read_i64_be(0) == 0x0102030405060708L, "sv.read_i64_be(0)")
  must(sv.read_f32_be(8) == 1.5f, "sv.read_f32_be(8)")
  must(sv.read_f64_be(12) == 3.141592653589793, "sv.read_f64_be(12)")
}

fn check_blit_and_copy() -> Unit {
  let src = "0123456789ABCDEF".to_bytes()
  let dst = Bytes::new(16)
  // 1. Non-overlapping Bytes::blit_to
  src.blit_to(dst, 2, 4, 6)
  must(dst.slice(4, 10).to_string() == "234567", "Bytes::blit_to non-overlap")
  must(dst[3] == b'\x00' && dst[10] == b'\x00', "Bytes::blit_to untouched neighbors")

  // 2. Self-overlapping Bytes::blit_to (reverse: dst_off > src_off)
  let ov = "ABCDEFGH".to_bytes()
  ov.blit_to(ov, 0, 2, 5)
  must(ov.to_string() == "ABABCDEH", "Bytes::blit_to overlap right: " + ov.to_string())

  // 3. Self-overlapping Bytes::blit_to (forward: dst_off < src_off)
  ov.blit_to(ov, 2, 0, 5)
  must(ov.to_string() == "ABCDEDEH", "Bytes::blit_to overlap left check: " + ov.to_string())
  let ov2 = "ABCDEFGH".to_bytes()
  ov2.blit_to(ov2, 3, 1, 4)
  must(ov2.to_string() == "ADEFGFGH", "Bytes::blit_to overlap left: " + ov2.to_string())

  // 4. BytesView::blit_to (non-overlapping + overlapping into owner Bytes!)
  let v = src.view(4, 12) // "456789AB"
  let dst2 = Bytes::new(10)
  v.blit_to(dst2, 1, 2, 5) // "56789"
  must(dst2.slice(2, 7).to_string() == "56789", "BytesView::blit_to non-overlap")

  let own = "0123456789".to_bytes()
  let own_v = own.view(1, 7) // "123456"
  own_v.blit_to(own, 0, 3, 6) // copy own[1..7] to own[3..9] -> "0121234569"
  must(own.to_string() == "0121234569", "BytesView::blit_to overlap right: " + own.to_string())

  // 5. Bytes::copy_from_string (ASCII + UTF-8 + zero-length boundary)
  let sb = Bytes::new(12)
  sb.copy_from_string(2, "hello world!", 6, 5)
  must(sb.slice(2, 7).to_string() == "world", "copy_from_string slice")
  let utf8_s = "Hi中文!"
  let ub = Bytes::new(utf8_s.length())
  ub.copy_from_string(0, utf8_s, 0, utf8_s.length())
  must(ub.to_string() == "Hi中文!", "copy_from_string utf8")

  // 6. Zero-length valid boundary calls (including empty Bytes)
  let empty = Bytes::new(0)
  empty.blit_to(empty, 0, 0, 0)
  empty.as_view().blit_to(empty, 0, 0, 0)
  empty.copy_from_string(0, "", 0, 0)
  sb.blit_to(sb, 12, 12, 0)
  sb.copy_from_string(12, "abc", 3, 0)

  // 7. Bytes::copy_from_fixed_array + FixedArray::blit_to (Byte/Int/Int64/overlap) + simd_fill_rgba8_bytes
  let fa = FixedArray::makei(12, fn(i : Int) -> Byte { (48 + i).to_byte() }) // "0123456789:;"
  let fb = Bytes::new(10)
  fb.copy_from_fixed_array(2, fa, 3, 6) // "345678"
  must(fb.slice(2, 8).to_string() == "345678", "copy_from_fixed_array slice")
  let empty_fa : FixedArray[Byte] = FixedArray::make(0, b'\x00')
  empty.copy_from_fixed_array(0, empty_fa, 0, 0)
  fb.copy_from_fixed_array(10, fa, 12, 0)
  fb.fill(1, 3, b'Z')
  fb.fill(10, 0, b'!')
  empty.fill(0, 0, b'!')
  must(fb.slice(0, 5).to_string() == "\x00ZZZ5", "Bytes::fill partial")

  // FixedArray::blit_to overlap right & left (memmove on Native + memory.copy on Wasm32)
  let fa_ov = FixedArray::makei(10, fn(i : Int) -> Byte { (48 + i).to_byte() })
  fa_ov.blit_to(fa_ov, len=6, src_offset=1, dst_offset=3)
  let ov_b = Bytes::new(10)
  ov_b.copy_from_fixed_array(0, fa_ov, 0, 10)
  must(ov_b.to_string() == "0121234569", "FixedArray[Byte]::blit_to overlap right: " + ov_b.to_string())
  fa_ov.blit_to(fa_ov, len=5, src_offset=4, dst_offset=1)
  ov_b.copy_from_fixed_array(0, fa_ov, 0, 10)
  must(ov_b.to_string() == "0234564569", "FixedArray[Byte]::blit_to overlap left: " + ov_b.to_string())
  fa_ov.blit_to(fa_ov, len=0, src_offset=10, dst_offset=10)

  let ints = FixedArray::makei(8, fn(i : Int) -> Int { i + 10 })
  ints.blit_to(ints, len=4, src_offset=1, dst_offset=3)
  must(ints[3] == 11 && ints[4] == 12 && ints[5] == 13 && ints[6] == 14 && ints[7] == 17, "FixedArray[Int]::blit_to overlap")
  let longs = FixedArray::makei(6, fn(i : Int) -> Int64 { (i + 100).to_int64() })
  let longs_d = FixedArray::make(6, 0L)
  longs.blit_to(longs_d, len=4, src_offset=2, dst_offset=1)
  must(longs_d[0] == 0L && longs_d[1] == 102L && longs_d[4] == 105L && longs_d[5] == 0L, "FixedArray[Int64]::blit_to")

  // simd_fill_rgba8_bytes across vector + tail + unaligned offsets
  let px = Bytes::new(260)
  let mut k = 0
  while k < 260 {
    px[k] = b'\x5a'
    k += 1
  }
  simd_fill_rgba8_bytes(px, 3, 21, 0x11223344U)
  must(px[2] == b'\x5a' && px[3 + 21 * 4] == b'\x5a', "simd_fill_rgba8_bytes guards")
  must(px.read_u32_le(3) == 0x11223344U && px.read_u32_le(3 + 20 * 4) == 0x11223344U, "simd_fill_rgba8_bytes payload")
  simd_fill_rgba8_bytes(empty, 0, 0, 0xFFFFFFFFU)

  // Standard C memmove return value parity across Native and Wasm32 (even for len=0)
  let mp = unsafe { ptr_alloc(16L) }
  let ma = ptr_addr(mp)
  must(ma != 0L, "ptr_alloc non-null")
  let mret = unsafe { memmove(mp, mp, 0L) }
  must(ptr_addr(mret) == ma, "memmove(p, p, 0) must return dst pointer")
  unsafe { ptr_free(mp) }
}

extern "C" fn memmove(dst : Ptr, src : Ptr, n : Int64) -> Ptr

pub fn main(w : World) -> Int {
  let b = make_test_buf()
  check_writers()
  check_readers_bytes(b)
  check_readers_view(b)
  check_blit_and_copy()
  io_println(w, "wave2f_ok")
  0
}
EOF

# 1. Native dev + release
DEV_OUT="$("$PIONC" run "$TMP_DIR/main.pion")"
[ "$DEV_OUT" = "wave2f_ok" ] || { echo "FAIL: native dev output=$DEV_OUT" >&2; exit 1; }
"$PIONC" build --release -o "$TMP_DIR/main_rel" "$TMP_DIR/main.pion"
REL_OUT="$("$TMP_DIR/main_rel")"
[ "$REL_OUT" = "wave2f_ok" ] || { echo "FAIL: native release output=$REL_OUT" >&2; exit 1; }
PION_RT_SIMD_LIB=0 "$PIONC" build --release -o "$TMP_DIR/main_scalar" "$TMP_DIR/main.pion"
SCALAR_OUT="$("$TMP_DIR/main_scalar")"
[ "$SCALAR_OUT" = "wave2f_ok" ] || { echo "FAIL: native scalar fallback output=$SCALAR_OUT" >&2; exit 1; }
echo "1. Native dev, release & PION_RT_SIMD_LIB=0 scalar fallback -> OK"

# 2. Address-taken-only memmove in a separate module (no direct call $memmove):
# must register internal memmove in Wasm table (non-zero slot) and return original dst via indirect call.
wf > "$TMP_DIR/mm_addr_plug.pion" <<'EOF'
extern "C" fn memmove(dst : Ptr, src : Ptr, n : Int64) -> Ptr

pub extern "C" fn get_mm() -> Int64 = "get_mm" {
  ptr_addr(unsafe { c_fn_ptr(memmove) })
}
EOF

# 5a. Wide reads in versioned loops (PIR loop BCE: `while i + 8 <= len`,
#     `i <= len - 4`, `let limit = len - 7; while i < limit`, scaled / offset
#     indices, f32 / f64 NaN bit patterns, ImmBytes): Native dev & release equal
#     Wasm32 and the reference.
wf > "$TMP_DIR/bce_loops.pion" <<'EOF'
fn mix(acc : Int64, x : Int64) -> Int64 {
  acc * 1000003L + x
}

fn u64_le_step8(b : Bytes) -> Int64 {
  let len = b.length()
  let mut acc = 0L
  let mut i = 0
  while i + 8 <= len {
    acc = mix(acc, b.read_u64_le(i).reinterpret_as_int64())
    i = i + 8
  }
  acc
}

fn u32_be_le_minus(b : Bytes) -> Int64 {
  let len = b.length()
  let mut acc = 0L
  let mut i = 1
  while i <= len - 4 {
    acc = mix(acc, b.read_u32_be(i).to_int64())
    i = i + 3
  }
  acc
}

fn i64_be_limit(b : Bytes) -> Int64 {
  let len = b.length()
  let limit = len - 7
  let mut acc = 0L
  let mut i = 0
  while i < limit {
    acc = mix(acc, b.read_i64_be(i))
    i = i + 1
  }
  acc
}

fn u16_scaled(b : Bytes) -> Int64 {
  let n = (b.length() - 3) / 2
  let mut acc = 0L
  let mut i = 0
  while i < n {
    acc = mix(acc, b.read_u16_le(i * 2 + 1).to_int64() + b.read_i16_be(i * 2).to_int64())
    i = i + 1
  }
  acc
}

fn floats(b : Bytes) -> Int64 {
  let len = b.length()
  let mut acc = 0L
  let mut i = 2
  while i + 8 < len {
    acc = mix(acc, b.read_f64_le(i).to_bits() + b.read_f32_be(i + 4).to_bits().to_int64())
    i = i + 4
  }
  acc
}

fn bytes8(b : Bytes) -> Int64 {
  let len = b.length()
  let mut acc = 0L
  let mut i = 0
  while i < len {
    acc = mix(acc, b.read_i8(i).to_int().to_int64() + b.read_u8(i).to_int64())
    i = i + 1
  }
  acc
}

fn imm_u64_be(ib : ImmBytes) -> Int64 {
  let len = ib.length()
  let mut acc = 0L
  let mut i = 3
  while i + 8 <= len {
    acc = mix(acc, ib.read_u64_be(i).reinterpret_as_int64() + ib.read_i32_le(i + 4).to_int64())
    i = i + 5
  }
  acc
}

fn main(world : World) -> Unit {
  let n = 203
  let b = Bytes::new(n)
  let mut s = 12345
  let mut i = 0
  while i < n {
    s = s * 1103515245 + 12345
    b[i] = ((s >> 16) & 255).to_byte()
    i = i + 1
  }
  // A quiet NaN with payload, a signalling NaN pattern and -0.0 (f64 LE / f32 BE).
  b[10] = 1.to_byte(); b[11] = 0.to_byte(); b[12] = 0.to_byte(); b[13] = 0.to_byte()
  b[14] = 0.to_byte(); b[15] = 0.to_byte(); b[16] = 0xF4.to_byte(); b[17] = 0x7F.to_byte()
  b[18] = 0xFF.to_byte(); b[19] = 0x80.to_byte(); b[20] = 0.to_byte(); b[21] = 1.to_byte()
  let ib = b.to_imm()
  let r = [u64_le_step8(b), u32_be_le_minus(b), i64_be_limit(b), u16_scaled(b), floats(b), bytes8(b), imm_u64_be(ib)]
  let mut out = ""
  for x in r {
    out = out + x.to_string() + " "
  }
  io_println(world, out)
}
EOF
WANT_BCE="$(python3 -S - <<'PY'
import struct
M64=(1<<64)-1
def s64(x):
    x&=M64; return x-(1<<64) if x>>63 else x
def s32(x):
    x&=0xffffffff; return x-(1<<32) if x>>31 else x
def mix(a,x): return s64(a*1000003+x)
n=203; b=bytearray(n); s=12345
for i in range(n):
    s=s32(s*1103515245+12345); b[i]=(s>>16)&255
for k,v in zip(range(10,22),[1,0,0,0,0,0,0xF4,0x7F,0xFF,0x80,0,1]): b[k]=v
L=len(b)
def rd(fmt,i): return struct.unpack_from(fmt,b,i)[0]
r=[]
a=0;i=0
while i+8<=L: a=mix(a,s64(rd('<Q',i))); i+=8
r.append(a)
a=0;i=1
while i<=L-4: a=mix(a,rd('>I',i)); i+=3
r.append(a)
a=0;i=0
while i<L-7: a=mix(a,rd('>q',i)); i+=1
r.append(a)
a=0;i=0;nn=(L-3)//2
while i<nn: a=mix(a,rd('<H',i*2+1)+rd('>h',i*2)); i+=1
r.append(a)
a=0;i=2
while i+8<L:
    d=rd('<Q',i); f=rd('>I',i+4)
    a=mix(a,s64(d)+s32(f)); i+=4
r.append(a)
a=0;i=0
while i<L: a=mix(a,rd('<b',i)+rd('<B',i)); i+=1
r.append(a)
a=0;i=3
while i+8<=L: a=mix(a,s64(rd('>Q',i))+rd('<i',i+4)); i+=5
r.append(a)
print(" ".join(str(x) for x in r)+" ")
PY
)"
"$PIONC" build -o "$TMP_DIR/bce_dev" "$TMP_DIR/bce_loops.pion"
"$PIONC" build --release -o "$TMP_DIR/bce_rel" "$TMP_DIR/bce_loops.pion"
for run in "dev:$TMP_DIR/bce_dev" "release:$TMP_DIR/bce_rel"; do
  OUT="$(${run#*:})"
  [ "$OUT" = "$WANT_BCE" ] || { echo "FAIL: wide-read loops ${run%%:*} printed '$OUT', want '$WANT_BCE'" >&2; exit 1; }
done

if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/main.wasm" "$TMP_DIR/main.pion"
  "$PIONC" build --release --target wasm32 --wasm-plugin --wasm-trap-panic -o "$TMP_DIR/mm_addr_plug.wasm" "$TMP_DIR/mm_addr_plug.pion"
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/bce.wasm" "$TMP_DIR/bce_loops.pion"
  MM_SLOT="$(node --input-type=module -e '
    import fs from "node:fs";
    import { pathToFileURL } from "node:url";
    const [mainWasm, mmWasm, bceWasm, nodeRtPath, webRtPath, wantBce] = process.argv.slice(1);
    const nodeRt = await import(pathToFileURL(nodeRtPath).href);
    const webRt = await import(pathToFileURL(webRtPath).href);
    const mainBytes = fs.readFileSync(mainWasm);
    const mainMod = await WebAssembly.compile(mainBytes);
    for (const [label, create] of [["node", nodeRt.createPionRuntime], ["web", webRt.createPionRuntime]]) {
      const out = [];
      const rt = create({ print: (s) => out.push(s), println: (s) => out.push(s + "\n") });
      const inst = await WebAssembly.instantiate(mainMod, rt.imports);
      rt.bindExports(inst.exports);
      const rc = inst.exports.main(0, 0n);
      const got = out.join("").trim();
      if ((rc | 0) !== 0 || got !== "wave2f_ok") {
        console.error("FAIL: wasm32 " + label + " output=" + got + " rc=" + rc);
        process.exit(1);
      }
    }
    const mmMod = await WebAssembly.compile(fs.readFileSync(mmWasm));
    if (WebAssembly.Module.imports(mmMod).length !== 0) throw new Error("expected 0 imports");
    const mmInst = await WebAssembly.instantiate(mmMod, {});
    const slot = Number(mmInst.exports.get_mm());
    if (slot <= 0) throw new Error("expected non-zero table slot, got " + slot);
    const tbl = mmInst.exports.__indirect_function_table;
    if (!tbl || tbl.length <= slot) throw new Error("missing table entry for slot " + slot);
    const fn = tbl.get(slot);
    if (typeof fn !== "function") throw new Error("table slot is not a function");
    const ret = fn(128n, 128n, 0n);
    if (ret !== 128n) throw new Error("expected memmove(128,128,0) === 128n, got " + ret);

    const bceBytes = fs.readFileSync(bceWasm);
    const bceOut = [];
    const bceRt = nodeRt.createPionRuntime({
      fs, wasmBytes: bceBytes,
      print: (s) => bceOut.push(s),
      println: (s) => bceOut.push(s + "\n"),
    });
    const { instance: bceInst } = await WebAssembly.instantiate(bceBytes, bceRt.imports);
    bceRt.bindExports(bceInst.exports);
    const bceRc = bceInst.exports.main(0, 0n);
    const bceGot = bceOut.join("").replace(/\n$/, "");
    if ((bceRc | 0) !== 0 || bceGot !== wantBce) {
      console.error("FAIL: wide-read loops wasm32 printed " + JSON.stringify(bceGot) + ", want " + JSON.stringify(wantBce) + " (rc=" + bceRc + ")");
      process.exit(1);
    }
    process.stdout.write(String(slot));
  ' "$TMP_DIR/main.wasm" "$TMP_DIR/mm_addr_plug.wasm" "$TMP_DIR/bce.wasm" \
    "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$ROOT_DIR/runtime/pion_wasm_rt_web.mjs" "$WANT_BCE")"
  echo "2. Wasm32 Node & Web runtime parity -> OK"
  echo "2b. Wasm32 address-taken-only memmove table slot & return value (mm_plug_ok:$MM_SLOT) -> OK"
fi
echo "5a. Wide-read loop BCE: 7 loop forms (Native dev & release & Wasm32 = reference) -> OK"
}

part_b() {
# 3. Mutex[Bytes] lock-held mutation + read-only fs_mmap_ro trap (Native + Wasm32)
wf > "$TMP_DIR/mt_mmap.pion" <<'EOF'
pub fn main(w : World) -> Int {
  let m = Mutex::new("abcdefgh".to_bytes())
  let s = m.with_lock(fn(b : Bytes) -> String {
    let src = "XYZ".to_bytes()
    src.blit_to(b, 0, 2, 3)
    b.copy_from_string(5, "123", 0, 3)
    b.to_string()
  })
  if s != "abXYZ123" {
    panic("mutex bytes mismatch: " + s)
  }
  io_println(w, "mt_ok")
  0
}
EOF
MT_OUT="$("$PIONC" run "$TMP_DIR/mt_mmap.pion")"
[ "$MT_OUT" = "mt_ok" ] || { echo "FAIL: mutex bytes output=$MT_OUT" >&2; exit 1; }

printf 'hello-mmap-readonly' > "$TMP_DIR/ro.bin"
RO_PATH="$TMP_DIR/ro.bin"

wf > "$TMP_DIR/mmap_cases.pion" <<'EOF'
fn case_trap(ro_path : String) -> Unit {
  match fs_mmap_ro(ro_path) {
    Ok(ro) => {
      let src = "ABCD".to_bytes()
      src.blit_to(ro, 0, 0, 4)
    }
    Err(e) => panic("mmap failed: " + e)
  }
}

fn case_write(ro_path : String) -> Unit {
  match fs_mmap_ro(ro_path) {
    Ok(ro) => ro.write_u32_be(1, 1U)
    Err(e) => panic("mmap failed: " + e)
  }
}

fn case_copy_fa(ro_path : String) -> Unit {
  match fs_mmap_ro(ro_path) {
    Ok(ro) => {
      let src = FixedArray::make(4, b'A')
      ro.copy_from_fixed_array(0, src, 0, 4)
    }
    Err(e) => panic("mmap failed: " + e)
  }
}

fn case_fill_ro(ro_path : String) -> Unit {
  match fs_mmap_ro(ro_path) {
    Ok(ro) => ro.fill(0, 4, b'A')
    Err(e) => panic("mmap failed: " + e)
  }
}

fn case_fill_rgba8_simd(ro_path : String) -> Unit {
  match fs_mmap_ro(ro_path) {
    Ok(ro) => simd_fill_rgba8_bytes(ro, 0, 0, 0U)
    Err(e) => panic("mmap failed: " + e)
  }
}

pub fn main(w : World) -> Int {
  let args = args_get(w)
  let kind = if args.length() > 1 { args[1] } else { "" }
  let ro_path = if args.length() > 2 { args[2] } else { "" }
  if kind == "trap" { case_trap(ro_path) }
  else if kind == "write" { case_write(ro_path) }
  else if kind == "copy_fa" { case_copy_fa(ro_path) }
  else if kind == "fill_ro" { case_fill_ro(ro_path) }
  else if kind == "fill_rgba8_simd" { case_fill_rgba8_simd(ro_path) }
  else { panic("unknown mmap case: " + kind) }
  0
}
EOF
"$PIONC" build -o "$TMP_DIR/mmap_cases" "$TMP_DIR/mmap_cases.pion"

MMAP_RC=0
for kind in trap write copy_fa fill_ro fill_rgba8_simd; do
  set +e
  MERR="$("$TMP_DIR/mmap_cases" "$kind" "$RO_PATH" 2>&1)"
  MRC=$?
  set -e
  if [ "$kind" = trap ]; then
    MMAP_RC="$MRC"
  fi
  if [ "$MRC" -eq 0 ] || ! printf '%s' "$MERR" | grep -qi 'read-only mmap'; then
    echo "FAIL: expected mmap_ro $kind to trap with read-only mmap (rc=$MRC, err=$MERR)" >&2
    exit 1
  fi
  if [ "$kind" = write ]; then
    printf '%s' "$MERR" | grep -qF 'cannot mutate read-only mmap Bytes' || {
      echo "FAIL: expected mmap_ro write message, got '$MERR'" >&2
      exit 1
    }
  fi
done

wf > "$TMP_DIR/mmap_fill_rgba8_scalar.pion" <<'EOF'
pub fn main(w : World) -> Int {
  let args = args_get(w)
  let ro_path = if args.length() > 1 { args[1] } else { "" }
  match fs_mmap_ro(ro_path) {
    Ok(ro) => { simd_fill_rgba8_bytes(ro, 0, 0, 0U); 0 }
    Err(e) => { panic("mmap failed: " + e); 1 }
  }
}
EOF
PION_RT_SIMD_LIB=0 "$PIONC" build -o "$TMP_DIR/mmap_fill_rgba8_scalar" "$TMP_DIR/mmap_fill_rgba8_scalar.pion"
set +e
MERR="$("$TMP_DIR/mmap_fill_rgba8_scalar" "$RO_PATH" 2>&1)"
MRC=$?
set -e
if [ "$MRC" -eq 0 ] || ! printf '%s' "$MERR" | grep -qi 'read-only mmap'; then
  echo "FAIL: expected mmap_ro fill_rgba8_scalar to trap with read-only mmap (rc=$MRC, err=$MERR)" >&2
  exit 1
fi
echo "3. Mutex[Bytes] lock-held mutation & fs_mmap_ro write traps -> OK (rc=$MMAP_RC)"

# 4. 14 OOB / negative / INT_MAX overflow panic cases (single native dev + single wasm32 build)
wf > "$TMP_DIR/oob_cases.pion" <<'EOF'
fn case_u16_neg() -> Unit { let b = Bytes::new(8); let _ = b.read_u16_be(-1) }
fn case_u16_short() -> Unit { let b = Bytes::new(1); let _ = b.read_u16_be(0) }
fn case_u32_imax() -> Unit { let b = Bytes::new(16); let _ = b.read_u32_be(2147483647) }
fn case_u64_tail() -> Unit { let b = Bytes::new(12); let _ = b.read_u64_be(5) }
fn case_f64_view_tail() -> Unit { let b = Bytes::new(16); let v = b.view(4, 11); let _ = v.read_f64_be(0) }
fn case_blit_neg_len() -> Unit { let a = Bytes::new(8); let b = Bytes::new(8); a.blit_to(b, 0, 0, -1) }
fn case_blit_imax() -> Unit { let a = Bytes::new(8); let b = Bytes::new(8); a.blit_to(b, 4, 0, 2147483647) }
fn case_blit_dst_oob() -> Unit { let a = Bytes::new(8); let b = Bytes::new(4); a.blit_to(b, 0, 1, 4) }
fn case_cstr_oob() -> Unit { let b = Bytes::new(8); b.copy_from_string(0, "abc", 1, 3) }
fn case_cfa_oob() -> Unit { let b = Bytes::new(8); let a = FixedArray::make(3, b'x'); b.copy_from_fixed_array(0, a, 1, 3) }
fn case_fill_neg_off() -> Unit { Bytes::new(8).fill(-1, 1, b'x') }
fn case_fill_neg_len() -> Unit { Bytes::new(8).fill(0, -1, b'x') }
fn case_fill_oob() -> Unit { Bytes::new(8).fill(5, 4, b'x') }
fn case_fill_imax() -> Unit { Bytes::new(8).fill(4, 2147483647, b'x') }
fn case_fa_blit_neg() -> Unit { let a = FixedArray::make(8, b'x'); a.blit_to(a, len=-1) }
fn case_fa_blit_src_oob() -> Unit { let a = FixedArray::make(4, 0); let b = FixedArray::make(8, 0); a.blit_to(b, len=3, src_offset=2) }
fn case_fa_blit_dst_oob() -> Unit { let a = FixedArray::make(8, 0); let b = FixedArray::make(4, 0); a.blit_to(b, len=3, dst_offset=2) }
fn case_simd_fill_bytes_oob() -> Unit { let b = Bytes::new(12); simd_fill_rgba8_bytes(b, 4, 3, 0U) }

pub fn main(w : World) -> Int {
  let args = args_get(w)
  let label = if args.length() > 1 { args[1] } else { "" }
  if label == "u16_neg" { case_u16_neg() }
  else if label == "u16_short" { case_u16_short() }
  else if label == "u32_imax" { case_u32_imax() }
  else if label == "u64_tail" { case_u64_tail() }
  else if label == "f64_view_tail" { case_f64_view_tail() }
  else if label == "blit_neg_len" { case_blit_neg_len() }
  else if label == "blit_imax" { case_blit_imax() }
  else if label == "blit_dst_oob" { case_blit_dst_oob() }
  else if label == "cstr_oob" { case_cstr_oob() }
  else if label == "cfa_oob" { case_cfa_oob() }
  else if label == "fill_neg_off" { case_fill_neg_off() }
  else if label == "fill_neg_len" { case_fill_neg_len() }
  else if label == "fill_oob" { case_fill_oob() }
  else if label == "fill_imax" { case_fill_imax() }
  else if label == "fa_blit_neg" { case_fa_blit_neg() }
  else if label == "fa_blit_src_oob" { case_fa_blit_src_oob() }
  else if label == "fa_blit_dst_oob" { case_fa_blit_dst_oob() }
  else if label == "simd_fill_bytes_oob" { case_simd_fill_bytes_oob() }
  else { panic("unknown oob case: " + label) }
  0
}
EOF
"$PIONC" build -o "$TMP_DIR/oob_cases" "$TMP_DIR/oob_cases.pion"
OOB_LABELS="u16_neg u16_short u32_imax u64_tail f64_view_tail blit_neg_len blit_imax blit_dst_oob cstr_oob cfa_oob fill_neg_off fill_neg_len fill_oob fill_imax fa_blit_neg fa_blit_src_oob fa_blit_dst_oob simd_fill_bytes_oob"
for LABEL in $OOB_LABELS; do
  set +e
  NERR="$("$TMP_DIR/oob_cases" "$LABEL" 2>&1)"
  RC=$?
  set -e
  if [ "$RC" -eq 0 ] || ! printf '%s' "$NERR" | grep -qi 'out of bounds'; then
    echo "FAIL: native OOB case '$LABEL' did not trap with out of bounds (rc=$RC, err=$NERR)" >&2
    exit 1
  fi
done

# 5b. 6 exact loop + 4 write OOB panics (single dev + single release + single wasm32 build)
# Each loop stays in its own function so PIR loop BCE and dev/release codegen match standalone programs.
wf > "$TMP_DIR/oob_at_cases.pion" <<'EOF'
fn case_write_ro_tail(ro_path : String) -> Unit {
  match fs_mmap_ro(ro_path) {
    Ok(ro) => ro.write_u32_be(16, 1U)
    Err(e) => panic(e)
  }
}
fn case_write_neg() -> Unit { Bytes::new(8).write_u8(-1, 0) }
fn case_write_tail() -> Unit { Bytes::new(8).write_u64_be(1, 0UL) }
fn case_write_imax() -> Unit { Bytes::new(8).write_i32_le(2147483647, 0) }
fn case_u64_off1() -> Unit { let b = Bytes::new(20); let mut s = 0UL; let mut i = 0; while i + 8 <= b.length() { s = s ^ b.read_u64_le(i + 1); i = i + 4 }; let _ = s }
fn case_u32_scaled() -> Unit { let b = Bytes::new(10); let mut s = 0U; let mut i = 0; while i <= b.length() - 4 { s = s + b.read_u32_le(i * 2); i = i + 1 }; let _ = s }
fn case_u16_neg_start() -> Unit { let b = Bytes::new(12); let mut s = 0; let mut i = -3; while i + 2 <= b.length() { s = s + b.read_u16_be(i); i = i + 2 }; let _ = s }
fn case_u8_imax() -> Unit { let b = Bytes::new(16); let mut s = 0; let mut i = 2147483640; while i < 2147483647 { s = s + b.read_u8(i); i = i + 1 }; let _ = s }
fn case_f64_short() -> Unit { let b = Bytes::new(7); let mut s = 0.0; let mut i = 0; while i + 7 <= b.length() { s = s + b.read_f64_be(i); i = i + 8 }; let _ = s }
fn case_imm_i32_limit() -> Unit { let b = Bytes::new(9).to_imm(); let mut s = 0; let lim = b.length() - 2; let mut i = 0; while i < lim { s = s + b.read_i32_le(i); i = i + 3 }; let _ = s }

pub fn main(w : World) -> Int {
  let args = args_get(w)
  let label = if args.length() > 1 { args[1] } else { "" }
  let ro_path = if args.length() > 2 { args[2] } else { "" }
  // The range error must win over the read-only mapping error in write_ro_tail.
  if label == "write_ro_tail" { case_write_ro_tail(ro_path) }
  else if label == "write_neg" { case_write_neg() }
  else if label == "write_tail" { case_write_tail() }
  else if label == "write_imax" { case_write_imax() }
  else if label == "u64_off1" { case_u64_off1() }
  else if label == "u32_scaled" { case_u32_scaled() }
  else if label == "u16_neg_start" { case_u16_neg_start() }
  else if label == "u8_imax" { case_u8_imax() }
  else if label == "f64_short" { case_f64_short() }
  else if label == "imm_i32_limit" { case_imm_i32_limit() }
  else { panic("unknown oob_at case: " + label) }
  0
}
EOF
"$PIONC" build -o "$TMP_DIR/oob_at_cases_dev" "$TMP_DIR/oob_at_cases.pion"
"$PIONC" build --release -o "$TMP_DIR/oob_at_cases_release" "$TMP_DIR/oob_at_cases.pion"
OOB_AT_SPECS="write_ro_tail:16:19 write_neg:-1:8 write_tail:1:8 write_imax:2147483647:8 u64_off1:13:20 u32_scaled:8:10 u16_neg_start:-3:12 u8_imax:2147483640:16 f64_short:0:7 imm_i32_limit:6:9"
for mode in dev release; do
  BIN="$TMP_DIR/oob_at_cases_$mode"
  for SPEC in $OOB_AT_SPECS; do
    LABEL="${SPEC%%:*}"
    REST="${SPEC#*:}"
    IDX="${REST%%:*}"
    LEN="${REST#*:}"
    set +e
    NERR="$("$BIN" "$LABEL" "$RO_PATH" 2>&1)"
    RC=$?
    set -e
    if [ "$RC" -eq 0 ] || ! printf '%s' "$NERR" | grep -qF "index ${IDX} out of bounds (len ${LEN})"; then
      echo "FAIL: native $mode loop OOB '$LABEL' (rc=$RC, err=$NERR), want index ${IDX} len ${LEN}" >&2
      exit 1
    fi
  done
done

if command -v node >/dev/null 2>&1; then
  # The embedded setter traps with hlt. The allocation profiler uses
  # the Node host setter, which also supplies the diagnostic.
  "$PIONC" build --target wasm32 -o "$TMP_DIR/mmap_cases.wasm" "$TMP_DIR/mmap_cases.pion"
  "$PIONC" build --target wasm32 --profile=alloc -o "$TMP_DIR/mmap_cases_host.wasm" "$TMP_DIR/mmap_cases.pion"
  "$PIONC" build --target wasm32 -o "$TMP_DIR/oob_cases.wasm" "$TMP_DIR/oob_cases.pion"
  "$PIONC" build --target wasm32 -o "$TMP_DIR/oob_at_cases.wasm" "$TMP_DIR/oob_at_cases.pion"
  node --input-type=module -e '
    import fs from "node:fs";
    import crypto from "node:crypto";
    import { pathToFileURL } from "node:url";
    const [rtPath, mmapInlinePath, mmapHostPath, oobPath, oobAtPath, roPath, oobLabels, oobAtSpecs] = process.argv.slice(1);
    const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

    async function runCase(mod, wasmBytes, args) {
      let out = "";
      let err = "";
      let rc = 0;
      const rt = createPionRuntime({
        fs, crypto, args, wasmBytes,
        print: (s) => { out += s; },
        println: (s) => { out += s + "\n"; },
        eprintln: (s) => { err += s + "\n"; },
      });
      const instance = await WebAssembly.instantiate(mod, rt.imports);
      rt.bindExports(instance.exports);
      try {
        const ret = instance.exports.main(args.length | 0, 0n);
        rc = typeof ret === "number" ? ret | 0 : 0;
      } catch (e) {
        rc = 1;
        err += (e && e.stack ? e.stack : String(e)) + "\n";
      }
      return { rc, out, err };
    }

    for (const [mode, path, want] of [
      ["inline", mmapInlinePath, "unreachable"],
      ["host", mmapHostPath, "cannot mutate read-only mmap Bytes"],
    ]) {
      const bytes = fs.readFileSync(path);
      const mod = await WebAssembly.compile(bytes);
      const res = await runCase(mod, bytes, [path, "write", roPath]);
      if (res.rc === 0 || !res.err.includes(want)) {
        console.error("FAIL: wasm32 " + mode + " mmap write expected " + JSON.stringify(want) + ", got rc=" + res.rc + " err=" + JSON.stringify(res.err));
        process.exit(1);
      }
    }

    const oobBytes = fs.readFileSync(oobPath);
    const oobMod = await WebAssembly.compile(oobBytes);
    for (const label of oobLabels.split(" ")) {
      const res = await runCase(oobMod, oobBytes, [oobPath, label]);
      if (res.rc === 0 || !/out of bounds/i.test(res.err)) {
        console.error("FAIL: wasm32 OOB case " + JSON.stringify(label) + " did not trap with out of bounds (rc=" + res.rc + ", err=" + res.err + ")");
        process.exit(1);
      }
    }

    const oobAtBytes = fs.readFileSync(oobAtPath);
    const oobAtMod = await WebAssembly.compile(oobAtBytes);
    for (const spec of oobAtSpecs.split(" ")) {
      const [label, idx, len] = spec.split(":");
      const want = "idx=" + idx + ", len=" + len;
      const res = await runCase(oobAtMod, oobAtBytes, [oobAtPath, label, roPath]);
      if (res.rc === 0 || !res.err.includes(want)) {
        console.error("FAIL: wasm32 loop OOB " + JSON.stringify(label) + " (rc=" + res.rc + ", err=" + res.err + "), want " + want);
        process.exit(1);
      }
    }
  ' "$ROOT_DIR/runtime/pion_wasm_rt.mjs" \
    "$TMP_DIR/mmap_cases.wasm" "$TMP_DIR/mmap_cases_host.wasm" \
    "$TMP_DIR/oob_cases.wasm" "$TMP_DIR/oob_at_cases.wasm" \
    "$RO_PATH" "$OOB_LABELS" "$OOB_AT_SPECS"
fi
echo "4. 14 OOB / INT_MAX overflow panic cases (Native + Wasm32) -> OK"
echo "5b. 6 exact loop and 4 write OOB panics (Native dev & release + Wasm32) -> OK"
}

e2e_pair part_a part_b
echo "=== Wave 2 PR F E2E: ALL PASSED ==="
