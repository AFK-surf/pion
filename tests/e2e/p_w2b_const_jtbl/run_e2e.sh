#!/bin/sh
# Step 3 W2B E2E: scalar named-const switch folding & 256-entry dense lookup tables.
# Verifies Native dev/release + Wasm32 dev/release runtime output parity against
# an independent Python oracle across:
#   1. Byte full 256-span (172 arms, 0..255) -> LUT, 0 const loads
#   2. Int8 full 256-span (152 arms, -128..127) -> LUT, negative bias
#   3. UInt with >INT32_MAX const (3000000000U) & high-bit inputs (2^31..2^32-1)
#   4. Char dense ASCII + U+4E2D + U+10FFFF -> BST
#   5. Wrapping/forward-ref derived Int consts (incl. 0xFFFFFFFF == -1 static l -1)
#   6. Span-257 (0..256) BST fallback + mut-alias if-chain
#   7. Multi-file package cross-unit derived consts
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
WASM_RT="${PION_WASM_RT:-$ROOT_DIR/runtime/pion_wasm_rt.mjs}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_QBE="$QBE"
export PION_RT_LIB="$RT_LIB"
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

python3 -S - "$TMP_DIR" <<'PYEOF'
import os, random, sys
random.seed(460)
out = sys.argv[1]
os.makedirs(out + "/app/src", exist_ok=True)
open(out + "/app/pion.toml", "w").write('[package]\nname = "w2badv"\nversion = "0.1.0"\n')
M, C, exp, calls = [], [], [], []
def wrap32(v):
    v &= 0xFFFFFFFF
    return v - (1 << 32) if v >= 1 << 31 else v
def pmod(s):
    q = abs(s) % 1000003
    return q if s >= 0 else -q

bk = sorted(set(random.sample(range(256), 170)) | {0, 255})
for k in bk: M.append(f"pub let BK_{k} : Byte = b'\\x{k:02x}'")
M.append("fn d_byte(b : Byte) -> Int {\n  match b {")
for k in bk: M.append(f"    BK_{k} => {k * 7 + 1}")
M.append("    _ => -1\n  }\n}")
calls.append(("byte", "let mut s = 0\n  let mut i = 0\n  while i < 256 { s = s * 31 + d_byte(i.to_byte()) + 3; s = s % 1000003; i = i + 1 }\n  s"))
s = 0
for i in range(256):
    s = pmod(s * 31 + (i * 7 + 1 if i in bk else -1) + 3)
exp.append(("byte", s))

ik = sorted(set(random.sample(range(-128, 128), 150)) | {-128, 127})
for k in ik: M.append(f"pub let I8_{'M' if k < 0 else 'P'}{abs(k)} : Int8 = {k}")
M.append("fn d_i8(x : Int8) -> Int {\n  match x {")
for k in ik: M.append(f"    I8_{'M' if k < 0 else 'P'}{abs(k)} => {k * 3 - 5}")
M.append("    _ => 999\n  }\n}")
calls.append(("i8", "let mut s = 0\n  let mut i = -128\n  while i < 128 { s = s * 31 + d_i8(i.to_int8()) + 3; s = s % 1000003; i = i + 1 }\n  s"))
s = 0
for i in range(-128, 128):
    s = pmod(s * 31 + (i * 3 - 5 if i in ik else 999) + 3)
exp.append(("i8", s))

M.append("pub let U0 : UInt = 0U\npub let U1 : UInt = 1U\npub let U2 : UInt = 2U\npub let UBIG : UInt = 3000000000U\npub let U3 : UInt = 3U\npub let U4 : UInt = 4U\npub let UMAXI : UInt = 2147483647U\npub let U5 : UInt = 5U")
M.append("fn d_u(x : UInt) -> Int {\n  match x {\n    U0 => 10\n    U1 => 11\n    U2 => 12\n    UBIG => 13\n    U3 => 14\n    U4 => 15\n    UMAXI => 16\n    U5 => 17\n    _ => 0\n  }\n}")
M.append("fn d_u2(x : UInt) -> Int {\n  match x {\n    U0 => 10\n    U1 => 11\n    U2 => 12\n    U3 => 14\n    U4 => 15\n    U5 => 17\n    _ => 0\n  }\n}")
uin = [0,1,2,3,4,5,6,2147483647,2147483648,3000000000,4294967295,4294967296-5]
calls.append(("u", "let xs : Array[UInt] = [" + ", ".join(f"{v}U" for v in uin) + "]\n  let mut s = 0\n  for x in xs { s = s * 100 + d_u(x) + d_u2(x); s = s % 1000003 }\n  s"))
d1 = {0:10,1:11,2:12,3000000000:13,3:14,4:15,2147483647:16,5:17}
d2 = {0:10,1:11,2:12,3:14,4:15,5:17}
s = 0
for v in uin: s = pmod(s * 100 + d1.get(v, 0) + d2.get(v, 0))
exp.append(("u", s))

# Literal patterns use the same switch machinery. Check every arm and a miss.
for name, ty, suffix, keys, miss in [
    ("lit_i8", "Int8", "", [-128, -127, -126, -125], 127),
    ("lit_i8max", "Int8", "", [127], -128),
    ("lit_u", "UInt", "U", [0, 1, 2, 3, 4], 4294967295),
    ("lit_umax", "UInt", "U", [4294967295], 0),
    ("lit_ul", "UInt64", "UL", [0, 1, 18446744073709551615], 2),
    ("lit_l", "Int64", "L", [-9223372036854775808, -1, 9223372036854775807], 0),
]:
    M.append(f"fn d_{name}(x : {ty}) -> Int {{\n  match x {{")
    for i, k in enumerate(keys, 1):
        M.append(f"    {k}{suffix} => {i}")
    M.append("    _ => 0\n  }\n}")
    for i, k in enumerate([miss] + keys):
        calls.append((f"{name}_{i}", f"d_{name}({k}{suffix})"))
        exp.append((f"{name}_{i}", i))

cs = [chr(c) for c in range(ord('A'), ord('Z') + 1)]
for c in cs: M.append(f"pub let CH_{c} : Char = '{c}'")
M.append("pub let CH_HI : Char = '\\u{10FFFF}'\npub let CH_ZH : Char = '\\u{4E2D}'")
M.append("fn d_ch(c : Char) -> Int {\n  match c {")
for c in cs: M.append(f"    CH_{c} => {ord(c)}")
M.append("    CH_HI => 7\n    CH_ZH => 8\n    _ => -2\n  }\n}")
cin = list(range(60, 95)) + [0x4E2D, 0x10FFFF, 0x10FFFE, 0]
calls.append(("ch", "let xs : Array[Int] = [" + ", ".join(map(str, cin)) + "]\n  let mut s = 0\n  for x in xs { s = s * 7 + d_ch(x.unsafe_to_char()); s = s % 1000003 }\n  s"))
dch = {ord(c): ord(c) for c in cs}; dch[0x10FFFF] = 7; dch[0x4E2D] = 8
s = 0
for v in cin: s = pmod(s * 7 + dch.get(v, -2))
exp.append(("ch", s))

M.append("pub let DA : Int = 1 << 31\npub let DB : Int = DA >> 31\npub let DC : Int = 0x7FFFFFFF + 1\npub let DD : Int = 65536 * 65536\npub let DE : Int = DD - 1\npub let DF : Int = 0xFFFFFFFF\npub let DG : Int = DH + 2\npub let DH : Int = DI * 3\npub let DI : Int = 5\npub let DJ : Int = 3 ^ 6\npub let DK : Int = 12 & 10\npub let DL : Int = -(-7)")
M.append("fn d_der(x : Int) -> Int {\n  match x {\n    DD => 1\n    DE => 2\n    DF => 3\n    DG => 4\n    DH => 5\n    DJ => 6\n    DK => 7\n    DL => 8\n    DA => 9\n    _ => 0\n  }\n}")
calls.append(("der", "let xs : Array[Int] = [0, -1, -2147483647 - 1, 17, 15, 5, 8, 7, 2, 1]\n  let mut s = 0\n  for x in xs { s = (s * 10 + d_der(x)) % 1000003 }\n  s + DA + DB + DC"))
dd = {}
for k, v in [(0,1),(-1,2),(-1,3),(17,4),(15,5),(5,6),(8,7),(7,8),(-2**31,9)]: dd.setdefault(k, v)
s = 0
for x in [0,-1,-2**31,17,15,5,8,7,2,1]: s = pmod(s * 10 + dd.get(x, 0))
s = wrap32(wrap32(s) + (-2**31) + (-1) + (-2**31))
exp.append(("der", s))

M.append("fn d_257(x : Int) -> Int {\n  match x {")
for k in range(257): M.append(f"    {k} => {k + 1000}")
M.append("    _ => -1\n  }\n}")
M.append("fn d_mut(x0 : Int) -> Int {\n  let mut x = x0\n  x = x - 1\n  if x == DI { 1 } else if x == DH { 2 } else if x == DG { 3 } else if x == DJ { 4 } else if x == DK { 5 } else { 0 }\n}")
calls.append(("s257", "let mut s = 0\n  let mut i = -3\n  while i < 262 { s = s * 31 + d_257(i) + d_mut(i); s = s % 1000003; i = i + 1 }\n  s"))
dm = {}
for k, v in [(5,1),(15,2),(17,3),(5,4),(8,5)]: dm.setdefault(k, v)
s = 0
for i in range(-3, 262): s = pmod(s * 31 + (i + 1000 if 0 <= i <= 256 else -1) + dm.get(i - 1, 0))
exp.append(("s257", s))

C.append("pub let XA : Int = 40\npub let XB : Byte = b'q'")
for k in range(8): C.append(f"pub let XK{k} : Int = XA + {k}")
M.append("pub let XC : Int = XA + 100")
M.append("fn d_x(x : Int) -> Int {\n  match x {")
for k in range(8): M.append(f"    XK{k} => {k}")
M.append("    XC => 50\n    _ => -1\n  }\n}")
M.append("fn d_xb(b : Byte) -> Int {\n  match b {\n    XB => 1\n    BK_0 => 2\n    BK_255 => 3\n    _ => 0\n  }\n}")
calls.append(("x", "let mut s = 0\n  let mut i = 35\n  while i < 145 { s = s * 3 + d_x(i); s = s % 1000003; i = i + 1 }\n  s * 10 + d_xb(b'q') + d_xb(b'r')"))
s = 0
for i in range(35, 145): s = pmod(s * 3 + ((i - 40) if 40 <= i < 48 else (50 if i == 140 else -1)))
exp.append(("x", s * 10 + 1))

# Each lookup has a negative lower bound, a hole at zero and two misses.
M.append("""#derive(Eq)
pub enum Hue { Red, Green, Blue, Gold }
pub let TONES : ImmArray[Hue] = [Hue::Blue, Hue::Gold, Hue::Red]
pub let FIXED : FixedArray[Hue] = [Hue::Red, Hue::Green]
pub let BASE : Hue = Hue::Gold
pub let ZERO : ImmArray[Hue] = ImmArray::new()
fn hue_next(x : Hue) -> Hue {
  match x { Hue::Red => Hue::Green; Hue::Green => Hue::Blue; Hue::Blue => Hue::Gold; Hue::Gold => Hue::Red }
}
fn dynamic(x : Int) -> Int {
  match x { 0 => 10; 1 => 11; 2 => 12; 4 => 14; _ => x + 20 }
}""")
calls.append(("tables", "if hue_next(TONES[0]) == BASE && FIXED[1] == Hue::Green && ZERO.length() == 0 { dynamic(3) } else { 0 }"))
exp.append(("tables", 23))
for name, ty, values in [
    ("bool", "Bool", ["false", "true", "false", "true", "true"]),
    ("byte", "Byte", ["b'a'", "b'b'", "b'c'", "b'd'", "b'e'"]),
    ("signed", "Int8", ["-128", "127", "-1", "0", "5"]),
    ("char", "Char", ["'a'", "'b'", "'c'", "'d'", "'e'"]),
    ("uint", "UInt", ["4294967295U", "0U", "1U", "2U", "3U"]),
    ("long", "Int64", ["-9223372036854775808L", "2L", "3L", "4L", "5L"]),
    ("ulong", "UInt64", ["18446744073709551615UL", "0UL", "1UL", "2UL", "3UL"]),
    ("float", "Float", ["-1.5f", "0.5f", "1.5f", "2.5f", "3.5f"]),
    ("double", "Double", ["-1.5", "0.5", "1.5", "2.5", "3.5"]),
    ("str", "String", ['"red"', '"green"', '"blue"', '"gold"', '"none"']),
    ("hue", "Hue", ["Hue::Red", "Hue::Blue", "Hue::Green", "Hue::Gold", "Hue::Blue"]),
    ("opt", "Option[Hue]", ["Some(Hue::Gold)", "None", "Some(Hue::Red)", "Some(Hue::Green)", "None"]),
]:
    keys = [-2, -1, 1, 2]
    arms = "; ".join(f"{k} => {v}" for k, v in zip(keys, values))
    M.append(f"fn lut_{name}(x : Int) -> {ty} {{ match x {{ {arms}; _ => {values[-1]} }} }}")
    body = []
    for k in range(-3, 4):
        v = values[keys.index(k) if k in keys else -1]
        body.append(f"let wanted_{k+3} : {ty} = {v}\n  if lut_{name}({k}) != wanted_{k+3} {{ return {k+4} }}")
    calls.append(("lut_" + name, "\n  ".join(body) + "\n  0"))
    exp.append(("lut_" + name, 0))

M.append("pub fn main(world : World) -> Int {")
for name, _ in calls: M.append(f'  io_println(world, "{name}=" + t_{name}().to_string())')
M.append("  0\n}")
for name, body in calls: M.append(f"fn t_{name}() -> Int {{\n  {body}\n}}")
open(out + "/app/src/main.pion", "w").write("\n".join(M) + "\n")
open(out + "/app/src/consts.pion", "w").write("\n".join(C) + "\n")
open(out + "/expected.txt", "w").write("".join(f"{n}={v}\n" for n, v in exp))
PYEOF

for M in dev release; do
  F=""
  [ "$M" = release ] && F="--release"
  "$PIONC" build $F -o "$TMP_DIR/n_$M" "$TMP_DIR/app"
  "$TMP_DIR/n_$M" > "$TMP_DIR/o_$M.txt"
  diff -u "$TMP_DIR/expected.txt" "$TMP_DIR/o_$M.txt"
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build $F --target wasm32 -o "$TMP_DIR/w_$M.wasm" "$TMP_DIR/app"
    node "$WASM_RT" "$TMP_DIR/w_$M.wasm" > "$TMP_DIR/wo_$M.txt"
    diff -u "$TMP_DIR/expected.txt" "$TMP_DIR/wo_$M.txt"
  fi
done

# 1. Raw dir (--emit-ssa on app/src) AND 2. Warm CAS (populated by n_release without .ssa) on pion.toml package dir (app)
"$PIONC" build --release --emit-ssa "$TMP_DIR/rel_src.ssa" -o "$TMP_DIR/n_ssa_src" "$TMP_DIR/app/src"
grep -q 'data \$pion_const_DF = align 8 { l -1 }' "$TMP_DIR/rel_src.ssa" || { echo "FAIL: raw-dir DF not static l -1"; exit 1; }
"$PIONC" build --release --emit-ssa "$TMP_DIR/rel.ssa" -o "$TMP_DIR/n_ssa" "$TMP_DIR/app"
[ -s "$TMP_DIR/rel.ssa" ] || { echo "FAIL: --emit-ssa on pion.toml dir did not write rel.ssa"; exit 1; }
"$TMP_DIR/n_ssa" > "$TMP_DIR/o_ssa.txt"
diff -u "$TMP_DIR/expected.txt" "$TMP_DIR/o_ssa.txt"
grep -q 'data \$pion_pkg_w2badv_const_DF = align 8 { l -1 }' "$TMP_DIR/rel.ssa" || { echo "FAIL: DF not static l -1"; exit 1; }
for fn in d_byte d_i8 d_u2 hue_next lut_bool lut_byte lut_signed lut_char lut_uint lut_long lut_ulong lut_float lut_double lut_str lut_hue lut_opt; do
  body=$(awk -v f="\$pion_pkg_w2badv_fn_${fn}(" 'index($0, "function") > 0 && index($0, f) > 0 {p=1} p {print} p && /^}/ {p=0}' "$TMP_DIR/rel.ssa")
  echo "$body" | grep -q '@lut_hit' || { echo "FAIL: $fn missing constant lookup"; exit 1; }
  echo "$body" | grep -q '\$pion_pkg_w2badv_const_' && { echo "FAIL: $fn loaded global const"; exit 1; }
done
body_der=$(awk -v f='$pion_pkg_w2badv_fn_d_der(' 'index($0, "function") > 0 && index($0, f) > 0 {p=1} p {print} p && /^}/ {p=0}' "$TMP_DIR/rel.ssa")
[ -n "$body_der" ] || { echo "FAIL: d_der missing from SSA"; exit 1; }
echo "$body_der" | grep -q '\$pion_pkg_w2badv_const_' && { echo "FAIL: d_der loaded global const"; exit 1; }
body_257=$(awk -v f='$pion_pkg_w2badv_fn_d_257(' 'index($0, "function") > 0 && index($0, f) > 0 {p=1} p {print} p && /^}/ {p=0}' "$TMP_DIR/rel.ssa")
[ -n "$body_257" ] || { echo "FAIL: d_257 missing from SSA"; exit 1; }
echo "$body_257" | grep -q 'jtbl ' && { echo "FAIL: d_257 emitted jtbl for span 257"; exit 1; }

# Multi-package workspace native --emit-ssa / --emit-asm (cold, warm HIT, warm-without-SSA re-emit, & wasm32 --emit-asm reject)
mkdir -p "$TMP_DIR/ws/dep/src" "$TMP_DIR/ws/ws_app/src"
cat > "$TMP_DIR/ws/dep/pion.toml" <<'EOF'
[package]
name = "wdep"
version = "0.1.0"
EOF
cat > "$TMP_DIR/ws/dep/src/lib.pion" <<'EOF'
pub fn dep_magic(x : Int) -> Int { x * 3 + 7 }
EOF
cat > "$TMP_DIR/ws/ws_app/pion.toml" <<'EOF'
[package]
name = "wapp"
version = "0.1.0"

[dependencies]
wdep = { path = "../dep" }
EOF
cat > "$TMP_DIR/ws/ws_app/src/main.pion" <<'EOF'
import "wdep"
pub fn app_magic(x : Int) -> Int { wdep::dep_magic(x) + 1 }
pub fn main(world : World) -> Int {
  io_println(world, app_magic(10).to_string())
  0
}
EOF
WS_CAS="$TMP_DIR/ws_cas"
mkdir -p "$WS_CAS"
PION_CACHE_DIR="$WS_CAS" "$PIONC" build --release -o "$TMP_DIR/ws_bin0" "$TMP_DIR/ws/ws_app"
[ "$("$TMP_DIR/ws_bin0")" = "38" ] || { echo "FAIL: ws_bin0 output"; exit 1; }
PION_CACHE_DIR="$WS_CAS" "$PIONC" build --release --emit-ssa "$TMP_DIR/ws_re.ssa" --emit-asm "$TMP_DIR/ws_re.s" "$TMP_DIR/ws/ws_app"
[ -s "$TMP_DIR/ws_re.ssa" ] && [ -s "$TMP_DIR/ws_re.s" ] || { echo "FAIL: workspace --emit-ssa/--emit-asm missing output"; exit 1; }
grep -q 'dep_magic' "$TMP_DIR/ws_re.ssa" && grep -q 'app_magic' "$TMP_DIR/ws_re.ssa" || { echo "FAIL: workspace SSA missing dep/app symbols"; exit 1; }
grep -q 'dep_magic' "$TMP_DIR/ws_re.s" && grep -q 'app_magic' "$TMP_DIR/ws_re.s" || { echo "FAIL: workspace ASM missing dep/app symbols"; exit 1; }
PION_CACHE_DIR="$WS_CAS" "$PIONC" build --release --emit-ssa "$TMP_DIR/ws_hit.ssa" --emit-asm "$TMP_DIR/ws_hit.s" "$TMP_DIR/ws/ws_app"
cmp -s "$TMP_DIR/ws_re.ssa" "$TMP_DIR/ws_hit.ssa" || { echo "FAIL: warm HIT workspace SSA differs"; exit 1; }
cmp -s "$TMP_DIR/ws_re.s" "$TMP_DIR/ws_hit.s" || { echo "FAIL: warm HIT workspace ASM differs"; exit 1; }
for f in "$TMP_DIR"/ws_re.s.tmp.* "$TMP_DIR"/ws_hit.s.tmp.*; do
  [ -e "$f" ] && { echo "FAIL: leaked temp asm file $f"; exit 1; }
done
if PION_CACHE_DIR="$WS_CAS" "$PIONC" build --target wasm32 --emit-asm "$TMP_DIR/wasm_bad.s" "$TMP_DIR/ws/ws_app" 2>/dev/null; then
  echo "FAIL: --target wasm32 --emit-asm must fail" >&2
  exit 1
fi
[ ! -e "$TMP_DIR/wasm_bad.s" ] || { echo "FAIL: wasm_bad.s must not exist"; exit 1; }

# Text-only workspace --emit-ssa/--emit-asm must emit self-contained scalar SIMD fallback (no external libpionrt_simd.a required!)
mkdir -p "$TMP_DIR/ws_simd/src"
cat > "$TMP_DIR/ws_simd/pion.toml" <<'EOF'
[package]
name = "wsimd"
version = "0.1.0"
EOF
cat > "$TMP_DIR/ws_simd/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let buf : FixedArray[Byte] = FixedArray::make(16, b'\x00')
  simd_fill_rgba8(buf, 0, 4, 0x11223344U)
  io_println(world, buf[0].to_int().to_string())
  0
}
EOF
PION_CACHE_DIR="$WS_CAS" "$PIONC" build --release --emit-ssa "$TMP_DIR/wsimd.ssa" --emit-asm "$TMP_DIR/wsimd.s" "$TMP_DIR/ws_simd"
grep -q 'function \$pion_simd_fill_rgba8(' "$TMP_DIR/wsimd.ssa" || { echo "FAIL: text-only workspace SSA missing self-contained scalar SIMD fallback"; exit 1; }
CC_BIN="${CC:-cc}"
"$CC_BIN" -o "$TMP_DIR/wsimd_bin" "$TMP_DIR/wsimd.s" "$RT_LIB" -lm -lpthread
[ "$("$TMP_DIR/wsimd_bin")" = "68" ] || { echo "FAIL: standalone linked wsimd.s output mismatch"; exit 1; }

echo "[PASS] p_w2b_const_jtbl"
