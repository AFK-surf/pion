#!/bin/sh
# End-to-end verification for the byte / substring search primitives
# `simd_find_byte_{bytes,str}`, `simd_find_any2_{bytes,str}`, `simd_find_{bytes,str}`
# and the range primitives `simd_{mismatch,cmp}_bytes`, `simd_count_chars_bytes` and
# `simd_find_range_bytes`, and the bit count `simd_count_ones_u64` (SPEC.md §4.2). Verifies:
#   1. `sb.pion` (every result checked against a plain Pion loop: lengths
#      0..257, three alignments, 2- / 4- / 256-letter alphabets, both byte
#      extremes, needles of 0..64 bytes, periodic inputs that hand over to
#      Two-Way; for the comparisons lengths 0..100 with a difference at every
#      position and every operand type; for the character count random and
#      extreme bytes, and text cut at every byte) prints the same hash on Native libpionrt_simd.a (release),
#      the Native QBE scalar fallback (PION_RT_SIMD_LIB=0), Native dev, and
#      Wasm32 dev and --release.
#   2. A bad range panics with pion_panic_oob before any read (libpionrt_simd.a
#      and QBE fallback), and traps on Wasm32. Every operand type of the
#      range primitives, views made in the call included, costs 0 allocations and 0 RC.
#   3. Separate archive member: only callers link pion_simd_bytes.o (a binary
#      without the primitives, and one that only uses std/fs, carry none of
#      it); Wasm32 0 imports with --wasm-trap-panic, decoded i8x16.eq /
#      i8x16.bitmask / v128.and / v128.or, no relaxed-simd.
#   4. Eight C threads that make the first CRC call of a process together all get
#      the right value from the QBE fallback's lazily filled table, of which the
#      program holds one per polynomial.
#   5. std/fs `read_into` on a read-only `fs_mmap_ro` buffer traps before the read.
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_simd_bytes_e2e.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
SB="$ROOT_DIR/tests/e2e/simd_bytes/sb.pion"

if [ ! -x "$PIONC" ]; then
  echo "error: pionc binary not found or not executable: $PIONC" >&2
  exit 1
fi

echo "=== 1. Native libpionrt_simd.a / QBE scalar fallback / dev + Wasm32 dev / release parity ==="
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$TMP_DIR/cas_simd" "$PIONC" build --release -o "$TMP_DIR/sb_simd" "$SB"
PION_KEEP_NATIVE_SSA=1 PION_RT_SIMD_LIB=0 PION_CACHE_DIR="$TMP_DIR/cas_scalar" "$PIONC" build --release -o "$TMP_DIR/sb_scalar" "$SB"
"$PIONC" build -o "$TMP_DIR/sb_dev" "$SB"
"$PIONC" build --target wasm32 -o "$TMP_DIR/sb_dev.wasm" "$SB"
"$PIONC" build --target wasm32 --release -o "$TMP_DIR/sb_rel.wasm" "$SB"

SIMD_OUT="$("$TMP_DIR/sb_simd")"
SCALAR_OUT="$("$TMP_DIR/sb_scalar")"
DEV_OUT="$("$TMP_DIR/sb_dev")"
echo "Native SIMD:   $SIMD_OUT"
echo "Native Scalar: $SCALAR_OUT"
echo "Native dev:    $DEV_OUT"
case "$SIMD_OUT" in
  SB_OK*) ;;
  *) echo "FAIL: unexpected simd_bytes output: $SIMD_OUT" >&2; exit 1 ;;
esac
[ "$SIMD_OUT" = "$SCALAR_OUT" ] || { echo "FAIL: Native SIMD != Native QBE scalar" >&2; exit 1; }
[ "$SIMD_OUT" = "$DEV_OUT" ] || { echo "FAIL: Native release != Native dev" >&2; exit 1; }

RT_LIB_E2E="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
SIMD_LIB_E2E="$(dirname "$RT_LIB_E2E")/libpionrt_simd.a"
SYMS="crc32_ieee_bytes crc32c_bytes find_byte_bytes find_byte_str find_any2_bytes find_any2_str find_any3_bytes find_any3_str find_any4_bytes find_any4_str find_ascii_special2_bytes find_ascii_special2_str find_ctrl_or2_bytes find_ctrl_or2_str find_bytes find_str mismatch_bytes cmp_bytes count_chars_bytes find_range_bytes"
if [ -s "$SIMD_LIB_E2E" ]; then
  if ! grep -Eq 'call \$pion_simd_find_bytes\(' "$TMP_DIR/cas_simd/ssa/"*.ssa 2>/dev/null ||
     grep -Eq '^function w \$pion_simd_find_bytes\(' "$TMP_DIR/cas_simd/ssa/"*.ssa 2>/dev/null; then
    echo "FAIL: default build did not leave pion_simd_find_bytes external for libpionrt_simd.a" >&2
    exit 1
  fi
fi
for f in $SYMS; do
  if ! grep -Eq "^function w \\\$pion_simd_$f\\(" "$TMP_DIR/cas_scalar/ssa/"*.ssa 2>/dev/null; then
    echo "FAIL: PION_RT_SIMD_LIB=0 build did not emit scalar pion_simd_$f fallback" >&2
    exit 1
  fi
done
if ! grep -Eq '^function l \$pion_simd_count_ones_u64\(' "$TMP_DIR/cas_scalar/ssa/"*.ssa 2>/dev/null; then
  echo "FAIL: PION_RT_SIMD_LIB=0 build did not emit scalar pion_simd_count_ones_u64 fallback" >&2
  exit 1
fi

cat > "$TMP_DIR/plain.pion" <<'EOF'
fn main(world : World) -> Unit {
  let b = Bytes::new(4)
  b[1] = (10).to_byte()
  let mut i = 0
  while i < 4 && b[i] != b'\n' {
    i = i + 1
  }
  io_println(world, i.to_string())
}
EOF
if [ -s "$SIMD_LIB_E2E" ] && command -v nm >/dev/null 2>&1; then
  "$PIONC" build --release -o "$TMP_DIR/plain" "$TMP_DIR/plain.pion"
  for f in $SYMS; do
    nm "$TMP_DIR/sb_simd" 2>/dev/null | grep -Eq " [Tt] _?pion_simd_$f\$" ||
      { echo "FAIL: sb_simd missing linked pion_simd_$f" >&2; exit 1; }
    if nm "$TMP_DIR/plain" 2>/dev/null | grep -Eq " _?pion_simd_$f\$"; then
      echo "FAIL: plain binary pulled in pion_simd_$f" >&2
      exit 1
    fi
  done
  if nm "$TMP_DIR/sb_simd" 2>/dev/null | grep -Eq ' _?pion_simd_(fill_rgba8|strip_line4|f32|lerp_f32)$'; then
    echo "FAIL: simd_bytes-only binary pulled in other libpionrt_simd.a members" >&2
    exit 1
  fi
  cat > "$TMP_DIR/only_ieee.pion" <<'EOF'
fn main(world : World) -> Unit {
  let b = ImmBytes::from_string("123456789")
  io_println(world, simd_crc32_ieee_imm_bytes(0U, b, 0, 9).to_string())
}
EOF
  cat > "$TMP_DIR/only_crc32c.pion" <<'EOF'
fn main(world : World) -> Unit {
  let b = ImmBytes::from_string("123456789")
  io_println(world, simd_crc32c_imm_bytes(0U, b, 0, 9).to_string())
}
EOF
  "$PIONC" build --release -o "$TMP_DIR/only_ieee" "$TMP_DIR/only_ieee.pion"
  "$PIONC" build --release -o "$TMP_DIR/only_crc32c" "$TMP_DIR/only_crc32c.pion"
  IEEE_NM="$(nm "$TMP_DIR/only_ieee")"
  CRC32C_NM="$(nm "$TMP_DIR/only_crc32c")"
  printf '%s\n' "$IEEE_NM" | grep -Eq ' [Tt] _?pion_simd_crc32_ieee_bytes$' ||
    { echo "FAIL: only_ieee missing pion_simd_crc32_ieee_bytes" >&2; exit 1; }
  printf '%s\n' "$IEEE_NM" | grep -Eq ' [BbDdGgSs] _?pion_simd_crc32_level$' ||
    { echo "FAIL: only_ieee missing pion_simd_crc32_level (not from pion_simd_crc32.o)" >&2; exit 1; }
  if printf '%s\n' "$IEEE_NM" | grep -Eq ' _?pion_simd_crc32c_(bytes|level)$'; then
    echo "FAIL: IEEE-only binary pulled in pion_simd_crc32c symbols" >&2
    exit 1
  fi
  IEEE_OUT="$("$TMP_DIR/only_ieee")"
  [ "$IEEE_OUT" = "3421780262" ] || { echo "FAIL: only_ieee output=$IEEE_OUT, want 3421780262" >&2; exit 1; }
  printf '%s\n' "$CRC32C_NM" | grep -Eq ' [Tt] _?pion_simd_crc32c_bytes$' ||
    { echo "FAIL: only_crc32c missing pion_simd_crc32c_bytes" >&2; exit 1; }
  printf '%s\n' "$CRC32C_NM" | grep -Eq ' [BbDdGgSs] _?pion_simd_crc32c_level$' ||
    { echo "FAIL: only_crc32c missing pion_simd_crc32c_level (not from pion_simd_crc32c.o)" >&2; exit 1; }
  if printf '%s\n' "$CRC32C_NM" | grep -Eq ' _?pion_simd_crc32_(ieee_bytes|level)$'; then
    echo "FAIL: CRC32C-only binary pulled in pion_simd_crc32 IEEE symbols" >&2
    exit 1
  fi
  CRC32C_OUT="$("$TMP_DIR/only_crc32c")"
  [ "$CRC32C_OUT" = "3808858755" ] || { echo "FAIL: only_crc32c output=$CRC32C_OUT, want 3808858755" >&2; exit 1; }
  if command -v ar >/dev/null 2>&1; then
    cp "$SIMD_LIB_E2E" "$TMP_DIR/stale_simd.a"
    ar d "$TMP_DIR/stale_simd.a" pion_simd_crc32c.o
    ar s "$TMP_DIR/stale_simd.a"
    STALE_MEMBERS="$(ar t "$TMP_DIR/stale_simd.a")"
    if printf '%s\n' "$STALE_MEMBERS" | grep -Eq '^pion_simd_crc32c\.o$'; then
      echo "FAIL: stale_simd.a still contains pion_simd_crc32c.o" >&2
      exit 1
    fi
    PION_CACHE_DIR="$TMP_DIR/cas_stale_simd" PION_RT_SIMD_LIB="$TMP_DIR/stale_simd.a" \
      "$PIONC" build --release -o "$TMP_DIR/only_crc32c_stale" "$TMP_DIR/only_crc32c.pion"
    STALE_OUT="$("$TMP_DIR/only_crc32c_stale")"
    [ "$STALE_OUT" = "3808858755" ] || { echo "FAIL: only_crc32c_stale output=$STALE_OUT, want 3808858755" >&2; exit 1; }
    STALE_NM="$(nm "$TMP_DIR/only_crc32c_stale")"
    printf '%s\n' "$STALE_NM" | grep -Eq ' [Tt] _?pion_simd_crc32c_bytes$' ||
      { echo "FAIL: only_crc32c_stale missing scalar pion_simd_crc32c_bytes" >&2; exit 1; }
    if printf '%s\n' "$STALE_NM" | grep -Eq ' _?pion_simd_crc32c_level$'; then
      echo "FAIL: stale_simd.a build unexpectedly referenced pion_simd_crc32c_level" >&2
      exit 1
    fi
    echo "PASS: stale libpionrt_simd.a without pion_simd_crc32c.o falls back to QBE scalar"
  fi
  echo "PASS: pion_simd_bytes.o / pion_simd_crc32.o / pion_simd_crc32c.o linked only on demand (+0 B elsewhere)"
fi

if command -v node >/dev/null 2>&1; then
  WASM_DEV_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/sb_dev.wasm")"
  WASM_REL_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/sb_rel.wasm")"
  echo "Wasm32 dev:    $WASM_DEV_OUT"
  echo "Wasm32 rel:    $WASM_REL_OUT"
  [ "$WASM_DEV_OUT" = "$SIMD_OUT" ] || { echo "FAIL: Wasm32 dev != Native" >&2; exit 1; }
  [ "$WASM_REL_OUT" = "$SIMD_OUT" ] || { echo "FAIL: Wasm32 release != Native" >&2; exit 1; }
  echo "PASS: simd_bytes 5-way parity (Native SIMD == QBE scalar == Native dev == Wasm32 dev == Wasm32 release)"
fi

echo "=== 2. Bad ranges fail closed ==="
for expr in 'simd_find_bytes(b, 3, 11, Bytes::new(2))' 'simd_find_ctrl_or2_bytes(b, 3, 11, 34, 92)' 'simd_find_ctrl_or2_str("0123456789", 11, 9, 34, 92)' 'simd_crc32_ieee_bytes(0U, b, 3, 11)' 'simd_crc32_ieee_imm_bytes(0U, b.to_imm(), 3, 11)' 'simd_crc32c_bytes(0U, b, 3, 11)' 'simd_crc32c_imm_bytes(0U, b.to_imm(), 3, 11)' 'simd_mismatch_bytes(b, 0, 10, b.to_imm(), 3, 11)' 'simd_cmp_bytes(b.view(0, 10), 3, 11, "abc", 9, 9)' 'simd_find_range_bytes(b, 3, 11, b, 0, 0)' 'simd_find_range_bytes(b, 0, 2, "0123456789", 3, 11)' 'simd_count_chars_bytes(b, 3, 11)' 'simd_count_chars_bytes("0123456789", 11, 9)' 'simd_count_chars_bytes(b.view(0, 10), 0, 11)' 'simd_count_ones_u64(FixedArray::make(10, 1UL), 3, 11)' 'simd_count_ones_u64(FixedArray::make(10, 1UL), 11, 9)'; do
cat > "$TMP_DIR/sb_oob.pion" <<EOF
fn main(world : World) -> Unit {
  let b = Bytes::new(10)
  io_println(world, "before")
  let r = $expr
  io_println(world, "after " + r.to_string())
}
EOF
"$PIONC" build -o "$TMP_DIR/sb_oob" "$TMP_DIR/sb_oob.pion"
PION_RT_SIMD_LIB=0 PION_CACHE_DIR="$TMP_DIR/cas_oob_scalar" "$PIONC" build -o "$TMP_DIR/sb_oob_scalar" "$TMP_DIR/sb_oob.pion"
for exe in sb_oob sb_oob_scalar; do
  if "$TMP_DIR/$exe" > "$TMP_DIR/$exe.out" 2> "$TMP_DIR/$exe.err"; then
    echo "FAIL: $exe did not panic on end > length" >&2
    exit 1
  fi
  grep -q 'index 11 out of bounds (len 10)' "$TMP_DIR/$exe.err" ||
    { echo "FAIL: $exe wrong panic: $(cat "$TMP_DIR/$exe.err")" >&2; exit 1; }
  if grep -q after "$TMP_DIR/$exe.out"; then
    echo "FAIL: $exe continued after a bad range" >&2
    exit 1
  fi
done
done
echo "PASS: end > length -> pion_panic_oob(end, len) (libpionrt_simd.a and QBE fallback)"

cat > "$TMP_DIR/sb_rc.pion" <<'EOF'
fn cmp_all(a : Bytes, i : ImmBytes, s : String, v : BytesView, w : StrView) -> Int {
  let t = i.view(3, 23)
  simd_cmp_bytes(a, 0, 20, i, 0, 20) + simd_cmp_bytes(s, 0, 20, v, 0, 20) + simd_mismatch_bytes(w, 0, 20, a, 0, 20) +
    simd_cmp_bytes(t, 0, t.length(), a.view(3, 23), 0, 20) + simd_mismatch_bytes(s.view(0, 9), 0, 9, w.subview(0, 9), 0, 9) +
    simd_count_chars_bytes(a, 0, 20) + simd_count_chars_bytes(i, 0, 3) + simd_count_chars_bytes(s, 0, 9) +
    simd_count_chars_bytes(v, 0, 1) + simd_count_chars_bytes(w, 0, 26) + simd_count_chars_bytes(i.view(3, 23), 1, 2) +
    simd_find_range_bytes(a, 0, 26, s, 3, 5) + simd_find_range_bytes(i, 0, 26, v, 0, 5) + simd_find_range_bytes(w, 0, 26, a.view(3, 6), 1, 2)
}

fn ones_of(a : FixedArray[UInt64], s : Int) -> Int64 { simd_count_ones_u64(a, s, a.length()) }

bench "cmp_all" {
  let s = "abcdefghijklmnopqrstuvwxyz"
  let a = s.to_bytes()
  let i = a.to_imm()
  let v = a.view(0, 26)
  let w = s.view(0, 26)
  let ones : FixedArray[UInt64] = FixedArray::make(40, 3UL)
  bench_loop {
    if black_box(ones_of(ones, 1)) != 78L { panic("ones_of") }
    let r = black_box(cmp_all(a, i, s, v, w))
    if r != 96 { panic("cmp_all: got " + r.to_string()) }
  }
}
EOF
if command -v python3 >/dev/null 2>&1; then
  env -u PION_RT_LIB -u PION_RT_SIMD_LIB "$PIONC" bench --release --iters 1 --samples 1 --profile=alloc,rc --json "$TMP_DIR/sb_rc.pion" > "$TMP_DIR/sb_rc.json"
  python3 -SI - "$TMP_DIR/sb_rc.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
got = (d["managed"]["alloc_count"], d["rc"]["inc"], d["rc"]["dec"])
if got != (0, 0, 0):
    sys.exit(f"FAIL: byte range primitive operands cost (alloc, inc, dec) = {got}, want 0")
PY
  echo "PASS: every operand type of the byte range primitives costs 0 allocations and 0 RC"
fi

echo "=== 3. Wasm32 0-import +simd128 module, no relaxed-simd, traps ==="
cat > "$TMP_DIR/sb_0imp.pion" <<'EOF'
pub extern "C" fn run_crc(end : Int) -> UInt {
  let b = ImmBytes::from_string("123456789")
  simd_crc32_ieee_imm_bytes(0U, b, 0, end)
}

pub extern "C" fn run_crc32c(end : Int) -> UInt {
  let b = ImmBytes::from_string("123456789")
  simd_crc32c_imm_bytes(0U, b, 0, end)
}

pub extern "C" fn run_cmp(end : Int) -> Int {
  let a = Bytes::new(40)
  let b = Bytes::new(40)
  b[33] = (200).to_byte()
  let v = b.view(1, 40)
  simd_mismatch_bytes(a, 1, end, v, 0, 39) * 100 + simd_cmp_bytes(a, 1, end, v, 0, 39) * 10 + simd_cmp_bytes(v, 0, 5, a, 1, 5)
}

pub extern "C" fn run_find_range(end : Int) -> Int {
  let b = "0123456789abcdef0123456789abcdefXY".to_bytes()
  simd_find_range_bytes(b, 3, 34, b, 0, 4) * 100 + simd_find_range_bytes(b, 0, 34, b, 31, end)
}

pub extern "C" fn run_count(end : Int) -> Int {
  let b = "aé中🙂 0123456789 中中中 0123456789".to_bytes()
  let mut r = 0
  for s in 0..<13 {
    r = r * 3 + simd_count_chars_bytes(b, s, end) + simd_count_chars_bytes(b, s, s + s)
  }
  r
}

pub extern "C" fn run_ones(end : Int) -> Int {
  let a : FixedArray[UInt64] = FixedArray::make(9, 0xF000000000000001UL)
  simd_count_ones_u64(a, 2, end).to_int()
}

pub extern "C" fn run_ctrl(end : Int) -> Int {
  let s = "中文🙂中文🙂中文🙂中文\"\n"
  let b = s.to_bytes()
  simd_find_ctrl_or2_str(s, 0, end, 34, 92) * 10000 + simd_find_ctrl_or2_bytes(b, 0, end, 92, 92) * 100 +
    simd_find_ctrl_or2_bytes(b, 0, end, 240, 92)
}

pub extern "C" fn run_find(mode : Int) -> Int {
  let b = Bytes::new(40)
  let mut i = 0
  while i < 40 {
    b[i] = (97 + i % 3).to_byte()
    i = i + 1
  }
  b[33] = (122).to_byte()
  let nd = Bytes::new(2)
  nd[0] = (99).to_byte()
  nd[1] = (122).to_byte()
  let end = if mode == 1 { 41 } else { 40 }
  let s = b.to_string()
  simd_find_byte_bytes(b, 0, end, 122) * 1000000 + simd_find_any2_str(s, 1, 40, 122, 99) * 10000 +
    simd_find_any3_bytes(b, 3, 40, 122, 99, 120) * 100 +
    simd_find_any4_str(s, 4, 40, 122, 120, 121, 98) +
    simd_find_ascii_special2_bytes(b, 0, 40, 122, 120) +
    simd_find_bytes(b, 0, 40, nd) * 100 + simd_find_str(s, 0, 40, "bc")
}
EOF
cat > "$TMP_DIR/plain_lib.pion" <<'EOF'
pub extern "C" fn plain(x : Int) -> Int { x + 1 }
EOF
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/sb_0imp.wasm" "$TMP_DIR/sb_0imp.pion"
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/plain.wasm" "$TMP_DIR/plain_lib.pion"
WASM_OPT_BIN="${PION_WASM_OPT:-}"
if [ -z "$WASM_OPT_BIN" ] && command -v wasm-opt >/dev/null 2>&1; then
  WASM_OPT_BIN="$(command -v wasm-opt)"
fi
if [ -n "$WASM_OPT_BIN" ]; then
  "$WASM_OPT_BIN" -Oz --enable-bulk-memory --enable-sign-ext --enable-mutable-globals --enable-nontrapping-float-to-int --enable-simd --disable-relaxed-simd "$TMP_DIR/sb_0imp.wasm" -o "$TMP_DIR/sb_0imp_opt.wasm"
  echo "PASS: wasm-opt --enable-simd --disable-relaxed-simd -Oz validates"
fi
if command -v node >/dev/null 2>&1; then
  node - "$TMP_DIR/plain.wasm" "$TMP_DIR/sb_0imp.wasm" "$TMP_DIR/sb_0imp_opt.wasm" <<'NODE_EOF'
const fs = require('fs');
const [plain, ...mods] = process.argv.slice(2);

// Structured Wasm instruction decoder (same as tests/e2e/simd_f32v):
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
function decodeBody(buf, startPos, bodyEnd) {
  const st = { pos: startPos };
  const fdOps = [];
  const relaxedOps = [];
  while (st.pos < bodyEnd) {
    const op = buf[st.pos++];
    if (op === 0x02 || op === 0x03 || op === 0x04) {
      const bt = buf[st.pos];
      if (bt === 0x40 || bt === 0x7f || bt === 0x7e || bt === 0x7d || bt === 0x7c || bt === 0x7b) st.pos++;
      else skipSleb(buf, st);
    } else if (op === 0x0c || op === 0x0d || op === 0x10 || (op >= 0x20 && op <= 0x24)) {
      readU32(buf, st);
    } else if (op === 0x0e) {
      const n = readU32(buf, st);
      for (let i = 0; i <= n; i++) readU32(buf, st);
    } else if (op === 0x11) {
      readU32(buf, st); readU32(buf, st);
    } else if (op >= 0x28 && op <= 0x3e) {
      readU32(buf, st); readU32(buf, st);
    } else if (op === 0x3f || op === 0x40) {
      readU32(buf, st);
    } else if (op === 0x41 || op === 0x42) {
      skipSleb(buf, st);
    } else if (op === 0x43) {
      st.pos += 4;
    } else if (op === 0x44) {
      st.pos += 8;
    } else if (op === 0xfc) {
      const sub = readU32(buf, st);
      if (sub === 8) { readU32(buf, st); readU32(buf, st); }
      else if (sub === 9 || sub === 11) { readU32(buf, st); }
      else if (sub === 10) { readU32(buf, st); readU32(buf, st); }
      else if (sub === 12 || sub === 14) { readU32(buf, st); readU32(buf, st); }
      else if (sub >= 13 && sub <= 17) { readU32(buf, st); }
    } else if (op === 0xfd) {
      const sub = readU32(buf, st);
      fdOps.push(sub);
      if (sub >= 256) relaxedOps.push(sub);
      else if ((sub >= 0 && sub <= 11) || sub === 0x5c || sub === 0x5d) { readU32(buf, st); readU32(buf, st); }
      else if (sub >= 0x54 && sub <= 0x5b) { readU32(buf, st); readU32(buf, st); st.pos += 1; }
      else if (sub === 0x0c || sub === 0x0d) st.pos += 16;
      else if (sub >= 0x15 && sub <= 0x22) st.pos += 1;
    }
  }
  return { fdOps, relaxedOps };
}
function inspectWasm(buf) {
  const mod = new WebAssembly.Module(buf);
  const imports = WebAssembly.Module.imports(mod);
  const st = { pos: 8 };
  let v128Locals = 0;
  const fdOps = [];
  const relaxedOps = [];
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
        fdOps.push(...dec.fdOps);
        relaxedOps.push(...dec.relaxedOps);
        st.pos = bodyEnd;
      }
    }
    st.pos = secEnd;
  }
  return { imports, v128Locals, fdOps, relaxedOps };
}

const p0 = inspectWasm(fs.readFileSync(plain));
if (p0.v128Locals !== 0 || p0.fdOps.length !== 0) throw new Error('plain module has SIMD: ' + JSON.stringify(p0));
// i8x16.splat / eq / lt_s (as2) / lt_u (co2) / bitmask, v128.and (prefilter) / or (any2..4, as2, co2), v128.load
const want = { 0x0f: 'i8x16.splat', 0x23: 'i8x16.eq', 0x25: 'i8x16.lt_s', 0x26: 'i8x16.lt_u', 0x64: 'i8x16.bitmask', 0x4e: 'v128.and', 0x50: 'v128.or', 0x00: 'v128.load' };
// b = (abc)* with b[33] = 'z': byte z at 33, any2(z, c) from 1 -> 2, any3(z, c, x) from 3 -> 5, any4(z, x, y, b) from 4 -> 4, as2(z, x) from 0 -> 33, "cz" at 32, "bc" at 1
const expect = 33 * 1000000 + 2 * 10000 + 5 * 100 + 4 + 33 + 32 * 100 + 1;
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
  if ((inst.exports.run_crc(9) >>> 0) !== 0xcbf43926) throw new Error(p + ': CRC-32 mismatch');
  if ((inst.exports.run_crc32c(9) >>> 0) !== 0xe3069283) throw new Error(p + ': CRC-32C mismatch');
  let crcTrap = false;
  try { inst.exports.run_crc(10); } catch (e) { crcTrap = e instanceof WebAssembly.RuntimeError; }
  if (!crcTrap) throw new Error(p + ': bad CRC-32 range did not trap');
  let crc32cTrap = false;
  try { inst.exports.run_crc32c(10); } catch (e) { crc32cTrap = e instanceof WebAssembly.RuntimeError; }
  if (!crc32cTrap) throw new Error(p + ': bad CRC-32C range did not trap');
  // first difference at b[33] (32 into the ranges), 0 < 200, and 5 zero bytes against 4
  if (inst.exports.run_cmp(40) !== 32 * 100 - 10 + 1) throw new Error(p + ': run_cmp(40) = ' + inst.exports.run_cmp(40));
  let cmpTrap = false;
  try { inst.exports.run_cmp(41); } catch (e) { cmpTrap = e instanceof WebAssembly.RuntimeError; }
  if (!cmpTrap) throw new Error(p + ': bad simd_mismatch_bytes range did not trap');
  if (inst.exports.run_find_range(34) !== 16 * 100 + 31) throw new Error(p + ': run_find_range(34) = ' + inst.exports.run_find_range(34));
  let rangeTrap = false;
  try { inst.exports.run_find_range(35); } catch (e) { rangeTrap = e instanceof WebAssembly.RuntimeError; }
  if (!rangeTrap) throw new Error(p + ': bad simd_find_range_bytes needle range did not trap');
  const text = Buffer.from('aé中🙂 0123456789 中中中 0123456789');
  const chars = (s, e) => text.subarray(s, e).filter((c) => c < 0x80 || c > 0xbf).length;
  let count = 0;
  for (let s = 0; s < 13; s++) count = count * 3 + chars(s, text.length) + chars(s, s + s);
  if (inst.exports.run_count(text.length) !== count) throw new Error(p + ': run_count = ' + inst.exports.run_count(text.length) + ', want ' + count);
  let countTrap = false;
  try { inst.exports.run_count(text.length + 1); } catch (e) { countTrap = e instanceof WebAssembly.RuntimeError; }
  if (!countTrap) throw new Error(p + ': bad simd_count_chars_bytes range did not trap');
  if (inst.exports.run_ones(9) !== 35) throw new Error(p + ': run_ones(9) = ' + inst.exports.run_ones(9));
  let onesTrap = false;
  try { inst.exports.run_ones(10); } catch (e) { onesTrap = e instanceof WebAssembly.RuntimeError; }
  if (!onesTrap) throw new Error(p + ': bad simd_count_ones_u64 range did not trap');
  // 36 bytes of UTF-8, '"' at 36, '\n' at 37, and the first 0xF0 (240) at 6
  if (inst.exports.run_ctrl(38) !== 36 * 10000 + 37 * 100 + 6) throw new Error(p + ': run_ctrl(38) = ' + inst.exports.run_ctrl(38));
  let ctrlTrap = false;
  try { inst.exports.run_ctrl(39); } catch (e) { ctrlTrap = e instanceof WebAssembly.RuntimeError; }
  if (!ctrlTrap) throw new Error(p + ': bad simd_find_ctrl_or2_str range did not trap');
  const r0 = inst.exports.run_find(0);
  if (r0 !== expect) throw new Error(p + ': run_find(0) = ' + r0 + ', want ' + expect);
  let trapped = false;
  try { inst.exports.run_find(1); } catch (e) { trapped = true; }
  if (!trapped) throw new Error(p + ': run_find(1) (end > length) did not trap');
}
console.log('PASS: simd_bytes Wasm32 0 imports, decoded i8x16.{splat,eq,bitmask} + v128.{and,or,load}, 0 relaxed-simd, run_find(0) == ' + expect + ', end > length traps; plain module 0 v128 locals / 0 SIMD ops');
NODE_EOF
fi

echo "=== 4. C threads share the first CRC call of the QBE fallback ==="
CRC_APP="$TMP_DIR/crc_mt"
mkdir -p "$CRC_APP/src" "$CRC_APP/sub/src"
printf '[package]\nname = "crc_mt"\nversion = "0.1.0"\n\n[dependencies]\nsub = { path = "sub" }\n' > "$CRC_APP/pion.toml"
printf '[package]\nname = "sub"\nversion = "0.1.0"\n' > "$CRC_APP/sub/pion.toml"
cat > "$CRC_APP/sub/src/lib.pion" <<'EOF'
pub fn tail_crc(b : ImmBytes, from : Int) -> UInt {
  simd_crc32c_imm_bytes(simd_crc32_ieee_imm_bytes(0U, b, from, b.length()), b, from, b.length())
}
EOF
cat > "$CRC_APP/src/lib.pion" <<'EOF'
import "sub"

fn make_text() -> ImmBytes {
  let b = Bytes::new(2160)
  for i in 0..<2160 {
    b[i] = "0123456789abcdefghijklmnopqrstuvwxyz".code_unit_at(i % 36).to_byte()
  }
  b.to_imm()
}

let text : ImmBytes = make_text()

pub extern "C" fn crc_len() -> Int { text.length() }

pub extern "C" fn crc_c(n : Int) -> UInt { simd_crc32c_imm_bytes(0U, text, 0, n) }

pub extern "C" fn crc_i(n : Int) -> UInt { simd_crc32_ieee_imm_bytes(0U, text, 0, n) }

pub extern "C" fn crc_sub(from : Int) -> UInt { sub::tail_crc(text, from) }
EOF
cat > "$CRC_APP/main.c" <<'EOF'
/* Eight C threads, none known to the Pion runtime, make the first CRC calls of
 * the process together through exports that are not `#any_thread`. */
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
int32_t crc_len(void);
uint32_t crc_c(int32_t n), crc_i(int32_t n), crc_sub(int32_t from);
static atomic_int ready, bad;
static uint32_t slow(uint32_t poly, int32_t n) {
    uint32_t c = 0xFFFFFFFFu;
    for (int32_t i = 0; i < n; i++) {
        c ^= (uint32_t)"0123456789abcdefghijklmnopqrstuvwxyz"[i % 36];
        for (int k = 0; k < 8; k++) c = (c >> 1) ^ ((c & 1u) ? poly : 0u);
    }
    return ~c;
}
static void *run(void *arg) {
    const uint32_t *want = (const uint32_t *)arg;
    atomic_fetch_add(&ready, 1);
    while (atomic_load(&ready) < 8) {}
    if (crc_c(2160) != want[0] || crc_i(2160) != want[1]) atomic_fetch_add(&bad, 1);
    return NULL;
}
int main(void) {
    uint32_t want[2] = { slow(0x82F63B78u, 2160), slow(0xEDB88320u, 2160) };
    pthread_t t[8];
    if (crc_len() != 2160) return 2; /* `text` exists before the threads do */
    for (int i = 0; i < 8; i++) if (pthread_create(&t[i], NULL, run, want)) return 3;
    for (int i = 0; i < 8; i++) pthread_join(t[i], NULL);
    printf("bad=%d sub=%d\n", atomic_load(&bad), crc_sub(2160) == 0u);
    return 0;
}
EOF
(cd "$CRC_APP" && PION_RT_SIMD_LIB=0 PION_CACHE_DIR="$TMP_DIR/cas_scalar" "$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libcrc_mt.a" . >/dev/null)
${CC:-cc} -O1 "$CRC_APP/main.c" "$TMP_DIR/libcrc_mt.a" "$RT_LIB_E2E" -lpthread -lm -o "$TMP_DIR/crc_mt_c"
i=0
while [ "$i" -lt 40 ]; do
  OUT="$("$TMP_DIR/crc_mt_c")"
  [ "$OUT" = "bad=0 sub=1" ] || { echo "FAIL: C threads that share the first CRC call, run $i: $OUT" >&2; exit 1; }
  i=$((i + 1))
done
if command -v nm >/dev/null 2>&1; then
  N="$(nm "$TMP_DIR/crc_mt_c" | grep -Ec '__pion_rtw2_crc32c?_tbl16$')"
  [ "$N" = 2 ] || { echo "FAIL: two packages that use both CRCs link $N tables, want 2" >&2; exit 1; }
fi
echo "PASS: 8 C threads share the first CRC call (40 processes); one table per polynomial in the program"

echo "=== 5. std/fs: read_into traps on a read-only mapping; std/fs alone links no simd_bytes ==="
APP="$TMP_DIR/fsapp"
mkdir -p "$APP/src"
printf '[package]\nname = "fsapp"\nversion = "0.1.0"\n\n[dependencies]\nfs = { std = true }\n' > "$APP/pion.toml"
cat > "$APP/src/main.pion" <<'EOF'
import "fs"

pub fn main(world : World) -> Int {
  let path = world_args(world)[1]
  let f = match fs::open_read(world, path) {
    Ok(f) => f
    Err(e) => { io_println(world, "open: " + e.message); return 2 }
  }
  let r = fs::line_scanner(f, 0)
  let mut lines = 0
  while fs::scan_line(world, r) {
    lines = lines + 1
  }
  match fs::line_err(r) {
    Some(e) => { io_println(world, "read: " + e.message); return 3 }
    None => ()
  }
  let mm = match fs_mmap_ro(path) {
    Ok(b) => b
    Err(e) => { io_println(world, "mmap: " + e); return 4 }
  }
  io_println(world, "lines " + lines.to_string())
  let g = match fs::open_read(world, path) {
    Ok(f) => f
    Err(e) => { io_println(world, "reopen: " + e.message); return 5 }
  }
  let n = fs::read_into(world, g, mm, 0, 1)
  io_println(world, "after read_into " + (match n { Ok(k) => k.to_string(), Err(e) => e.message }))
  0
}
EOF
printf 'one\ntwo\r\nthree' > "$TMP_DIR/fs_in.txt"
"$PIONC" build --offline --release -o "$TMP_DIR/fsapp_bin" "$APP"
if "$TMP_DIR/fsapp_bin" "$TMP_DIR/fs_in.txt" > "$TMP_DIR/fsapp.out" 2> "$TMP_DIR/fsapp.err"; then
  echo "FAIL: read_into on a read-only mapping did not trap: $(cat "$TMP_DIR/fsapp.out")" >&2
  exit 1
fi
grep -q '^lines 3$' "$TMP_DIR/fsapp.out" || { echo "FAIL: fsapp output: $(cat "$TMP_DIR/fsapp.out")" >&2; exit 1; }
grep -q 'cannot mutate read-only mmap Bytes' "$TMP_DIR/fsapp.err" ||
  { echo "FAIL: fsapp wrong trap: $(cat "$TMP_DIR/fsapp.err")" >&2; exit 1; }
if grep -q 'after read_into' "$TMP_DIR/fsapp.out"; then
  echo "FAIL: read_into returned after a read-only mapping" >&2
  exit 1
fi
if command -v nm >/dev/null 2>&1 && nm "$TMP_DIR/fsapp_bin" 2>/dev/null | grep -Eq ' _?pion_simd_find_'; then
  echo "FAIL: a std/fs-only program linked pion_simd_find_*" >&2
  exit 1
fi
echo "PASS: read_into traps on fs_mmap_ro Bytes before reading; std/fs program links no pion_simd_find_*"

echo "=== 6. --emit-staticlib: on-demand hardware SIMD embedding (workspace, single-file cold/warm, non-SIMD, scalar fallback) ==="
SIMD_LIB_SL="$(dirname "$RT_LIB_E2E")/libpionrt_simd.a"
if [ -s "$SIMD_LIB_SL" ]; then
  SL_WS="$TMP_DIR/sl_simd_ws"
  SL_NO_WS="$TMP_DIR/sl_plain_ws"
  SL_CAS_WS="$TMP_DIR/cas_sl_ws"
  SL_CAS_SF="$TMP_DIR/cas_sl_sf"
  SL_CAS_NO="$TMP_DIR/cas_sl_no"
  SL_CAS_SC="$TMP_DIR/cas_sl_sc"
  mkdir -p "$SL_WS/src" "$SL_NO_WS/src"
  printf '[package]\nname = "sl_simd_ws"\nversion = "0.1.0"\n' > "$SL_WS/pion.toml"
  cat > "$SL_WS/src/lib.pion" <<'EOF'
pub extern "C" fn sl_ws_find() -> Int {
  let s = "0123456789abcdef\nxyz"
  simd_find_byte_str(s, 0, s.length(), 10)
}
EOF
  printf '[package]\nname = "sl_plain_ws"\nversion = "0.1.0"\n' > "$SL_NO_WS/pion.toml"
  cat > "$SL_NO_WS/src/lib.pion" <<'EOF'
pub extern "C" fn sl_plain_add(x : Int) -> Int { x + 7 }
EOF
  cat > "$TMP_DIR/sl_sf.pion" <<'EOF'
pub extern "C" fn sl_sf_find() -> Int {
  let s = "hello world\n!"
  simd_find_byte_str(s, 0, s.length(), 10)
}
EOF
  cat > "$TMP_DIR/sl_ws_host.c" <<'EOF'
#include <stdio.h>
extern int sl_ws_find(void);
int main(void) { printf("%d\n", sl_ws_find()); return 0; }
EOF
  cat > "$TMP_DIR/sl_sf_host.c" <<'EOF'
#include <stdio.h>
extern int sl_sf_find(void);
int main(void) { printf("%d\n", sl_sf_find()); return 0; }
EOF

  # Path A: workspace --emit-staticlib using simd_find_byte_str, linked ONLY with libpionrt.a
  PION_CACHE_DIR="$SL_CAS_WS" "$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libsl_ws.a" "$SL_WS"
  ${CC:-cc} -O1 "$TMP_DIR/sl_ws_host.c" "$TMP_DIR/libsl_ws.a" "$RT_LIB_E2E" -lpthread -lm -o "$TMP_DIR/sl_ws_host"
  [ "$("$TMP_DIR/sl_ws_host")" = "16" ] || { echo "FAIL: Path A workspace staticlib SIMD output mismatch" >&2; exit 1; }

  # Path B: single-file --emit-staticlib using simd_find_byte_str (cold + warm CAS hit)
  PION_CACHE_DIR="$SL_CAS_SF" "$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libsl_sf1.a" "$TMP_DIR/sl_sf.pion"
  PION_CACHE_DIR="$SL_CAS_SF" "$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libsl_sf2.a" "$TMP_DIR/sl_sf.pion"
  ${CC:-cc} -O1 "$TMP_DIR/sl_sf_host.c" "$TMP_DIR/libsl_sf1.a" "$RT_LIB_E2E" -lpthread -lm -o "$TMP_DIR/sl_sf_host1"
  ${CC:-cc} -O1 "$TMP_DIR/sl_sf_host.c" "$TMP_DIR/libsl_sf2.a" "$RT_LIB_E2E" -lpthread -lm -o "$TMP_DIR/sl_sf_host2"
  [ "$("$TMP_DIR/sl_sf_host1")" = "11" ] && [ "$("$TMP_DIR/sl_sf_host2")" = "11" ] || { echo "FAIL: Path B single-file staticlib SIMD output mismatch" >&2; exit 1; }

  # Path C: workspace --emit-staticlib without SIMD must embed zero extra members (+0 B)
  PION_CACHE_DIR="$SL_CAS_NO" "$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libsl_no.a" "$SL_NO_WS"

  # Path D: PION_RT_SIMD_LIB=0 disables SIMD embedding and falls back to scalar
  PION_RT_SIMD_LIB=0 PION_CACHE_DIR="$SL_CAS_SC" "$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libsl_sc.a" "$SL_WS"
  ${CC:-cc} -O1 "$TMP_DIR/sl_ws_host.c" "$TMP_DIR/libsl_sc.a" "$RT_LIB_E2E" -lpthread -lm -o "$TMP_DIR/sl_sc_host"
  [ "$("$TMP_DIR/sl_sc_host")" = "16" ] || { echo "FAIL: Path D scalar staticlib output mismatch" >&2; exit 1; }

  python3 -S - "$TMP_DIR/libsl_ws.a" "$TMP_DIR/libsl_sf1.a" "$TMP_DIR/libsl_sf2.a" "$TMP_DIR/libsl_no.a" "$TMP_DIR/libsl_sc.a" <<'PY'
import shutil, subprocess, sys
ws_a, sf1_a, sf2_a, no_a, sc_a = sys.argv[1:]

def ar_members(path):
    data = open(path, "rb").read()
    assert data[:8] == b"!<arch>\n", path
    out, pos = [], 8
    while pos + 60 <= len(data):
        hdr = data[pos:pos + 60]
        name = hdr[:16].decode("latin1").strip()
        sz = int(hdr[48:58].decode("latin1").strip())
        ext = 0
        if name.startswith("#1/"):
            ext = int(name[3:])
            name = data[pos + 60:pos + 60 + ext].rstrip(b"\0").decode("latin1")
        if name not in ("/", "//", "/SYM64/", "__.SYMDEF", "__.SYMDEF SORTED", "__.SYMDEF_64", "__.SYMDEF_64 SORTED", "__.SYMDEF/", "__.SYMDEF_64/"):
            out.append(name)
        pos += 60 + sz + (sz & 1)
    return out

assert len(ar_members(ws_a)) > 1, ar_members(ws_a)
assert len(ar_members(sf1_a)) > 1 and ar_members(sf1_a) == ar_members(sf2_a), (ar_members(sf1_a), ar_members(sf2_a))
assert ar_members(no_a) == ["pion0.o"] or ar_members(no_a) == ["pion0.o/"], ar_members(no_a)
assert ar_members(sc_a) == ["pion0.o"] or ar_members(sc_a) == ["pion0.o/"], ar_members(sc_a)
assert open(sf1_a, "rb").read() == open(sf2_a, "rb").read(), "single-file cold/warm staticlib bytes differ"

if shutil.which("nm"):
    def sym_sets(path):
        out = subprocess.check_output(["nm", path], text=True)
        undef, gdef = set(), set()
        for ln in out.splitlines():
            p = ln.strip().split()
            if len(p) < 2:
                continue
            sym = p[-1][1:] if p[-1].startswith("_pion_simd_") else p[-1]
            if not sym.startswith("pion_simd_"):
                continue
            if p[-2] == "U":
                undef.add(sym)
            elif p[-2] == "T":
                gdef.add(sym)
        return undef, gdef
    for p in (ws_a, sf1_a, sf2_a):
        u, gd = sym_sets(p)
        assert "pion_simd_find_byte_str" in gd, (p, gd)
        assert not (u - gd), (p, u, gd)
    assert sym_sets(no_a) == (set(), set()), sym_sets(no_a)
    assert sym_sets(sc_a) == (set(), set()), sym_sets(sc_a)
PY
  echo "PASS: --emit-staticlib embeds hardware SIMD on demand (paths A/B/C/D verified)"
fi

echo "=== SIMD BYTES E2E ALL PASSED ==="
