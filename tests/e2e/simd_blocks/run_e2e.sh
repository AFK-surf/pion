#!/bin/sh
# End-to-end verification for the block primitives `simd_blake3_hash4_chunks`,
# `simd_teddy_find1_bytes`, `simd_teddy_find2_bytes` and `simd_csv_masks_bytes`
# (SPEC.md §4.2). Verifies:
#   1. `blk.pion` (every result checked against a plain Pion loop, BLAKE3 also
#      against its published vectors) prints the same lines on Native
#      libpionrt_simd.a (release), the Native QBE scalar fallback
#      (PION_RT_SIMD_LIB=0), Native dev, and Wasm32 dev and --release.
#   2. `oob.pion`: each bad range or short container panics with the same
#      (index, length) on libpionrt_simd.a and on the fallback, and traps on
#      Wasm32; the calls next to each limit return.
#   3. A Wasm32 --wasm-trap-panic module has 0 imports and, decoded, uses
#      fixed-width SIMD and no relaxed-simd instruction.
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc}"
HERE="$ROOT_DIR/tests/e2e/simd_blocks"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_simd_blocks_e2e.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

if [ ! -x "$PIONC" ]; then
  echo "error: pionc binary not found or not executable: $PIONC" >&2
  exit 1
fi

echo "=== 1. Native libpionrt_simd.a / QBE scalar fallback / dev + Wasm32 dev / release parity ==="
"$PIONC" build --release -o "$TMP_DIR/simd" "$HERE/blk.pion"
PION_KEEP_NATIVE_SSA=1 PION_RT_SIMD_LIB=0 PION_CACHE_DIR="$TMP_DIR/cas_scalar" "$PIONC" build --release -o "$TMP_DIR/scalar" "$HERE/blk.pion"
"$PIONC" build -o "$TMP_DIR/dev" "$HERE/blk.pion"
"$PIONC" build --target wasm32 -o "$TMP_DIR/dev.wasm" "$HERE/blk.pion"
"$PIONC" build --target wasm32 --release -o "$TMP_DIR/rel.wasm" "$HERE/blk.pion"
for f in blake3_hash4_chunks blake3_hash4_chunks_batch teddy_find1_bytes teddy_find2_bytes csv_masks_bytes; do
  grep -Eq "^function (w )?\\\$pion_simd_$f\\(" "$TMP_DIR/cas_scalar/ssa/"*.ssa 2>/dev/null ||
    { echo "FAIL: PION_RT_SIMD_LIB=0 build did not emit scalar pion_simd_$f fallback" >&2; exit 1; }
done
# BLAKE3 of `i % 251`, plain and keyed, from the published test vectors.
cat > "$TMP_DIR/vectors" <<'VEC'
b3 4096 015094013f57a5277b59d8475c0501042c0b642e531b0a1c8f58d2163229e969
b3 8192 aae792484c8efe4f19e2ca7d371d8c467ffb10748d8a5a1ae579948f718a2a63
b3 16384 f875d6646de28985646f34ee13be9a576fd515f76b5b0a26bb324735041ddde4
b3 keyed 4096 befc660aea2f1718884cd8deb9902811d332f4fc4a38cf7c7300d597a081bfc0
b3 keyed 16384 9e9fc4eb7cf081ea7c47d1807790ed211bfec56aa25bb7037784c13c4b707b0d
VEC
"$TMP_DIR/simd" > "$TMP_DIR/simd.out"
grep '^b3 .*[0-9] [0-9a-f]\{64\}$' "$TMP_DIR/simd.out" > "$TMP_DIR/simd.b3" || true
cmp -s "$TMP_DIR/vectors" "$TMP_DIR/simd.b3" || { echo "FAIL: BLAKE3 vectors: $(cat "$TMP_DIR/simd.out")" >&2; exit 1; }
grep -q '^BLK_OK ' "$TMP_DIR/simd.out" || { echo "FAIL: simd_blocks output: $(cat "$TMP_DIR/simd.out")" >&2; exit 1; }
same() {
  cfg="$1"; shift
  "$@" > "$TMP_DIR/$cfg.out" 2>&1 || { echo "FAIL: $cfg: $(cat "$TMP_DIR/$cfg.out")" >&2; exit 1; }
  cmp -s "$TMP_DIR/simd.out" "$TMP_DIR/$cfg.out" ||
    { echo "FAIL: $cfg != Native SIMD: $(cat "$TMP_DIR/$cfg.out")" >&2; exit 1; }
}
same scalar "$TMP_DIR/scalar"
same dev "$TMP_DIR/dev"
if command -v node >/dev/null 2>&1; then
  same wasm_dev node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/dev.wasm"
  same wasm_rel node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/rel.wasm"
fi
echo "PASS: simd_blocks parity: $(tail -1 "$TMP_DIR/simd.out")"

echo "=== 2. Bad ranges fail closed ==="
# `index:length` of the panic of each case, or `=result`.
WANT="8:7 8:0 32:31 32:0 -1:4096 1:4096 0:4095 0:0 -2147483648:4096 2147483647:4096 4097:8192 =0 -5:100 50:100
200:100 8:7 32:31 8:7 =0 905:5000 4096:4096 4097:4096 -1:10 11:10 11:10 4:10 11:10 2147483647:10
-2147483648:10 -2147483648:10 2147483647:10 -2147483648:10 32:31 32:0 32:31 -1:10 4:10 =-1 32:0 1:0 1:0 =-1
=-1 -1:10 11:10 11:10 4:10 11:10 2147483647:10 -2147483648:10 -2147483648:10 2147483647:10 -2147483648:10
64:63 64:0 64:63 -1:10 4:10 =-1 64:0 1:0 1:0 =-1 =-1 -1:100 101:100 101:100 4:100 101:100 2147483647:100
-2147483648:100 -2147483648:100 2147483647:100 101:100 -1:100 =0 =0 =0 =0 =0 =0 =0 =1 =1
-1:0 -2147483648:0 8:7 -1:0 1:0 =0 64:63 0:8191 1:8192 =0 68719476704:0 2147483647:8192"
"$PIONC" build -o "$TMP_DIR/oob_simd" "$HERE/oob.pion"
PION_RT_SIMD_LIB=0 PION_CACHE_DIR="$TMP_DIR/cas_scalar" "$PIONC" build -o "$TMP_DIR/oob_scalar" "$HERE/oob.pion"
n=0
for want in $WANT; do
  for exe in oob_simd oob_scalar; do
    got="$("$TMP_DIR/$exe" "$n" 2>&1 || true)"
    case "$want" in
      =*) ok="ret ${want#=}" ;;
      *) ok="index ${want%:*} out of bounds (len ${want#*:})" ;;
    esac
    case "$got" in
      *"$ok"*) ;;
      *) echo "FAIL: $exe case $n: want $ok, got $got" >&2; exit 1 ;;
    esac
  done
  n=$((n + 1))
done
echo "PASS: $n cases panic with the same index and length, or return, on libpionrt_simd.a and the QBE fallback"

echo "=== 3. Wasm32 0-import +simd128 module, traps ==="
"$PIONC" build --target wasm32 --no-main --wasm-trap-panic --release -o "$TMP_DIR/oob.wasm" "$HERE/oob.pion"
if command -v node >/dev/null 2>&1; then
  node - "$TMP_DIR/oob.wasm" $WANT <<'NODE'
const [file, ...want] = process.argv.slice(2);
const buf = require("fs").readFileSync(file);
const m = new WebAssembly.Module(buf);
const imports = WebAssembly.Module.imports(m);
if (imports.length !== 0) throw new Error("imports: " + JSON.stringify(imports));

// Decode every instruction, as tests/e2e/simd_bytes does: a relaxed-simd one is 0xFD with a
// sub-opcode of 0x100 or more. (wasm-opt --disable-relaxed-simd does not refuse them.)
let pos = 8;
const u32 = () => {
  let r = 0, s = 0, b;
  do { b = buf[pos++]; r |= (b & 127) << s; s += 7; } while (b & 128);
  return r >>> 0;
};
const skip = (n) => { while (n-- > 0) u32(); };
const simd = new Set();
const decode = (end) => {
  while (pos < end) {
    const op = buf[pos++];
    if (op >= 0x02 && op <= 0x04) u32();
    else if (op === 0x0c || op === 0x0d || op === 0x10 || (op >= 0x20 && op <= 0x26)) u32();
    else if (op === 0x0e) skip(u32() + 1);
    else if (op === 0x1c) skip(u32());
    else if (op === 0x11 || (op >= 0x28 && op <= 0x3e)) skip(2);
    else if (op >= 0x3f && op <= 0x42) u32();
    else if (op === 0x43) pos += 4;
    else if (op === 0x44) pos += 8;
    else if (op === 0xfc) {
      const sub = u32();
      skip([8, 10, 12, 14].includes(sub) ? 2 : sub > 8 ? 1 : 0);
    } else if (op === 0xfd) {
      const sub = u32();
      simd.add(sub);
      if (sub <= 0x0b || (sub >= 0x54 && sub <= 0x5d)) skip(2);
      if (sub === 0x0c || sub === 0x0d) pos += 16;
      if ((sub >= 0x15 && sub <= 0x22) || (sub >= 0x54 && sub <= 0x5b)) pos += 1;
    }
  }
  if (pos !== end) throw new Error("body decoded past its end");
};
while (pos < buf.length) {
  const id = buf[pos++], end = u32() + pos;
  if (id === 10) {
    for (let n = u32(); n > 0; n--) {
      const bodyEnd = u32() + pos;
      for (let g = u32(); g > 0; g--) { u32(); pos++; }
      decode(bodyEnd);
    }
  }
  pos = end;
}
if (simd.size === 0) throw new Error("no SIMD instruction");
const relaxed = [...simd].filter((sub) => sub >= 0x100);
if (relaxed.length !== 0) throw new Error("relaxed-simd: " + relaxed);

want.forEach((w, n) => {
  const { blk_case } = new WebAssembly.Instance(m).exports;
  let got;
  try { got = "=" + blk_case(n); } catch (e) {
    if (!(e instanceof WebAssembly.RuntimeError)) throw e;
    got = "trap";
  }
  if (got !== (w[0] === "=" ? w : "trap")) throw new Error(`case ${n}: want ${w}, got ${got}`);
});
console.log(`PASS: ${want.length} cases on a Wasm32 module with 0 imports, ${simd.size} SIMD opcodes up to 0x${Math.max(...simd).toString(16)}, no relaxed-simd`);
NODE
fi
