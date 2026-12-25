#!/bin/sh
# Package-level literal tables are static data and dependency `init_consts` follow
# real `import` edges (SPEC.md §3.2, top-level `let`):
#   1. `[...].to_imm()`, `FixedArray` literals / `FixedArray::from_array([...])`,
#      `Double::from_bits` / `Float::from_bits` / `(n).to_byte()` elements: exact
#      output (including in-place mutation of the static `FixedArray`s before and
#      after threads start) on native dev / --release and Wasm32 dev / --release,
#      in a workspace and in a multi-path unit build; ASan/LSan and TSan when the
#      sanitizer runtimes are available.
#      A static `FixedArray` written by a later initializer is seen patched by an
#      export a C host calls first; init order over an import graph stays the
#      global Kahn order.
#   2. A program calling only a table-free function of a package carries none of
#      that package's large `ImmArray` / `FixedArray` tables (native symbols and
#      size, Wasm32 size), and a declared but never imported dependency contributes
#      no symbols at all (its `init_consts` is never called).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CC_BIN="${CC:-cc}"

# ---------------------------------------------------------------------------
# Part 1: correctness
# ---------------------------------------------------------------------------
W="$TMP_DIR/ws"
mkdir -p "$W/lib/src" "$W/app/src" "$W/unused/src" "$W/unit"
printf '[package]\nname = "lib"\nversion = "0.1.0"\n' > "$W/lib/pion.toml"
printf '[package]\nname = "unused"\nversion = "0.1.0"\n' > "$W/unused/pion.toml"
cat > "$W/app/pion.toml" << 'TOML'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib = { path = "../lib" }
unused = { path = "../unused" }
TOML
cat > "$W/lib/src/lib.pion" << 'PION'
let neg_hex : ImmArray[Int] = [
  0x61, -32, 0x7FFFFFFF, -2147483648, 0,
].to_imm()
let imm_s : ImmArray[String] = ["a", "βγ", ""].to_imm()
let imm_e : ImmArray[Int] = [].to_imm()
pub let fx_i : FixedArray[Int] = [1, -2, 0x30]
let fx_u : FixedArray[UInt] = [4294967295U, 0U, 7U]
let fx_i64 : FixedArray[Int64] = [-9223372036854775807L, 5L]
let fx_u64 : FixedArray[UInt64] = [18446744073709551615UL, 1UL, 0UL]
let fx_d : FixedArray[Double] = [1.5, -0.25, 1e300]
let fx_f : FixedArray[Float] = [2.5f, -1.0f]
let fx_b : FixedArray[Byte] = [b'a', b'\xFF', b'\x00']
let fx_i8 : FixedArray[Int8] = [-128, 127]
let fx_bool : FixedArray[Bool] = [true, false, true]
let fx_c : FixedArray[Char] = ['x', 'é', '🙂']
pub let fx_s : FixedArray[String] = ["one", "двa", "three"]
let fx_fa : FixedArray[Int] = FixedArray::from_array([9, 8, 7])
let fx_e : FixedArray[Int] = []
let fx_bits : FixedArray[Double] = [Double::from_bits(0x3FF0000000000000L), Double::from_bits(0xBFC999999998EBC4L), -2.5]
let fx_fbits : FixedArray[Float] = [Float::from_bits(0x40490FDB), Float::from_bits(-1077342245), 0.5f]
let fx_tb : FixedArray[Byte] = [(48).to_byte(), (255).to_byte()]

pub fn imm_sum() -> Int {
  let mut s = 0
  for v in neg_hex { s = s + v }
  s + imm_s.length() * 1000 + imm_e.length()
}

pub fn imm_str() -> String {
  imm_s[0] + imm_s[1] + imm_s[2]
}

pub fn mutate(k : Int) -> Unit {
  fx_i[0] = fx_i[0] + k
  fx_u[1] = fx_u[1] + 3U
  fx_i64[1] = fx_i64[1] * 2L
  fx_u64[2] = fx_u64[2] + 11UL
  fx_d[0] = fx_d[0] * 2.0
  fx_f[1] = fx_f[1] - 0.5f
  fx_b[2] = fx_b[2] + b'\x01'
  fx_i8[0] = fx_i8[0] + 1
  fx_bool[1] = !fx_bool[1]
  fx_c[0] = 'y'
  fx_s[1] = fx_s[1] + "+" + k.to_string()
  fx_fa.swap(0, 2)
  fx_bits[2] = fx_bits[2] + 1.0
  fx_tb[0] = fx_tb[0] + b'\x01'
}

pub fn dump() -> String {
  let sb = StringBuilder()
  for v in fx_i { sb.write_string(v.to_string() + ",") }
  for v in fx_u { sb.write_string(v.to_string() + ",") }
  for v in fx_i64 { sb.write_string(v.to_string() + ",") }
  for v in fx_u64 { sb.write_string(v.to_string() + ",") }
  for v in fx_d { sb.write_string(v.to_string() + ",") }
  for v in fx_f { sb.write_string(v.to_string() + ",") }
  for v in fx_b { sb.write_string(v.to_int().to_string() + ",") }
  for v in fx_i8 { sb.write_string(v.to_int().to_string() + ",") }
  for v in fx_bool { sb.write_string(if v { "T," } else { "F," }) }
  for v in fx_c { sb.write_string(v.to_string() + ",") }
  for v in fx_s { sb.write_string(v + ",") }
  for v in fx_fa { sb.write_string(v.to_string() + ",") }
  for v in fx_bits { sb.write_string(v.to_bits().to_string() + ",") }
  for v in fx_fbits { sb.write_string(v.to_bits().to_string() + ",") }
  for v in fx_tb { sb.write_string(v.to_int().to_string() + ",") }
  sb.write_string(fx_e.length().to_string())
  sb.to_string()
}
PION
cat > "$W/unused/src/unused.pion" << 'PION'
fn mk() -> Array[Int] {
  let a : Array[Int] = []
  let mut i = 0
  while i < 300 { a.push(i * 7); i = i + 1 }
  a
}

let UNUSED_RUNTIME_TABLE : Array[Int] = mk()

pub fn get(i : Int) -> Int {
  UNUSED_RUNTIME_TABLE[i]
}
PION
cat > "$W/app/src/main.pion" << 'PION'
import "lib"

fn main(w : World) -> Int {
  io_println(w, lib::imm_sum().to_string() + " " + lib::imm_str())
  io_println(w, lib::dump())
  lib::mutate(5)
  lib::fx_i[2] = lib::fx_i[2] + 100
  lib::fx_s[0] = "uno"
  io_println(w, lib::dump())
  let snap = lib::fx_s.copy()
  lib::mutate(1)
  io_println(w, snap[1] + " | " + lib::fx_s[1])
  let total = AtomicInt::new(0)
  scope(w, fn(s : Scope) -> Unit {
    let mut t = 0
    while t < 4 {
      spawn(s, fn() -> Unit {
        let _ = total.fetch_add(lib::imm_sum() + lib::imm_str().length())
      })
      t = t + 1
    }
  })
  let n = total.load()
  io_println(w, n.to_string())
  lib::fx_s[2] = "after-mt-" + n.to_string()
  io_println(w, lib::dump())
  0
}
PION
cat > "$TMP_DIR/expected.txt" << 'OUT'
3064 aβγ
1,-2,48,4294967295,0,7,-9223372036854775807,5,18446744073709551615,1,0,1.5,-0.25,1e+300,2.5,-1,97,255,0,-128,127,T,F,T,x,é,🙂,one,двa,three,9,8,7,4607182418800017408,-4626998257160492092,-4610560118520545280,1078530011,-1077342245,1056964608,48,255,0
6,-2,148,4294967295,3,7,-9223372036854775807,10,18446744073709551615,1,11,3,-0.25,1e+300,2.5,-1.5,97,255,1,-127,127,T,T,T,y,é,🙂,uno,двa+5,three,7,8,9,4607182418800017408,-4626998257160492092,-4613937818241073152,1078530011,-1077342245,1056964608,49,255,0
двa+5 | двa+5+1
12276
7,-2,148,4294967295,6,7,-9223372036854775807,20,18446744073709551615,1,22,6,-0.25,1e+300,2.5,-2,97,255,2,-126,127,T,F,T,y,é,🙂,uno,двa+5+1,after-mt-12276,9,8,7,4607182418800017408,-4626998257160492092,-4620693217682128896,1078530011,-1077342245,1056964608,50,255,0
OUT
# The same program as a multi-path unit build (`pionc build a.pion b.pion`).
cp "$W/lib/src/lib.pion" "$W/unit/tables.pion"
sed '/^import "lib"/d; s/lib:://g; s/^fn main/pub fn main/' "$W/app/src/main.pion" > "$W/unit/main.pion"

check_out() {
  if ! cmp -s "$1" "$TMP_DIR/expected.txt"; then
    echo "FAIL: p_pkg_const_dead_strip $2 output mismatch" >&2
    diff "$TMP_DIR/expected.txt" "$1" >&2 || true
    exit 1
  fi
  echo "p_pkg_const_dead_strip $2: OK"
}

for MODE in "" --release; do
  "$PIONC" run $MODE "$W/app" > "$TMP_DIR/out.txt"
  check_out "$TMP_DIR/out.txt" "native ${MODE:-dev}"
  "$PIONC" run --target wasm32 $MODE "$W/app" > "$TMP_DIR/out.txt"
  check_out "$TMP_DIR/out.txt" "wasm32 ${MODE:-dev}"
  "$PIONC" build $MODE -o "$TMP_DIR/unit_bin" "$W/unit/tables.pion" "$W/unit/main.pion"
  "$TMP_DIR/unit_bin" > "$TMP_DIR/out.txt"
  check_out "$TMP_DIR/out.txt" "unit ${MODE:-dev}"
done

ASAN_RT="${PION_ASAN_RT_LIB:-${PION_RT_ASAN_LIB:-}}"
TSAN_RT="${PION_TSAN_RT_LIB:-}"
[ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ] || ASAN_RT=""
[ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ] || TSAN_RT=""
if [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  [ -n "$ASAN_RT" ] || { echo "FAIL: p_pkg_const_dead_strip ASan required (PION_REQUIRE_SANITIZERS=1) but PION_ASAN_RT_LIB is unavailable" >&2; exit 1; }
  [ -n "$TSAN_RT" ] || { echo "FAIL: p_pkg_const_dead_strip TSan required (PION_REQUIRE_SANITIZERS=1) but PION_TSAN_RT_LIB is unavailable" >&2; exit 1; }
fi
[ -n "$ASAN_RT" ] || echo "p_pkg_const_dead_strip ASan/LSan: SKIP (no PION_ASAN_RT_LIB)"
[ -n "$TSAN_RT" ] || echo "p_pkg_const_dead_strip TSan: SKIP (no PION_TSAN_RT_LIB)"
if [ -n "$ASAN_RT" ] || [ -n "$TSAN_RT" ]; then
  cat "$W/lib/src/lib.pion" "$W/unit/main.pion" > "$TMP_DIR/single.pion"
  if [ "$(uname -s)" = "Linux" ]; then
    ASAN_OPTS="detect_leaks=1:halt_on_error=1"
  else
    ASAN_OPTS="detect_leaks=0:halt_on_error=1"
  fi
  for MODE in "" --release; do
    "$PIONC" build $MODE --emit-obj "$TMP_DIR/single.o" "$TMP_DIR/single.pion"
    if [ -n "$ASAN_RT" ]; then
      "$CC_BIN" -fsanitize=address "$TMP_DIR/single.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/single_asan"
      ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/single_asan" > "$TMP_DIR/out.txt"
      check_out "$TMP_DIR/out.txt" "ASan/LSan ${MODE:-dev}"
    fi
    if [ -n "$TSAN_RT" ]; then
      "$CC_BIN" -fsanitize=thread "$TMP_DIR/single.o" "$TSAN_RT" -lm -lpthread -o "$TMP_DIR/single_tsan"
      TSAN_OPTIONS="halt_on_error=1" "$TMP_DIR/single_tsan" > "$TMP_DIR/out.txt"
      check_out "$TMP_DIR/out.txt" "TSan ${MODE:-dev}"
    fi
  done
fi

# A static `FixedArray` that a later initializer writes: an export reading it must
# still run `init_consts` first (host calls it before anything else).
cat > "$TMP_DIR/ffi.pion" << 'PION'
pub let TBL : FixedArray[Int] = [1, 2, 3]

fn patch() -> Int {
  TBL[0] = 99
  42
}

let PATCHED : Int = patch()

pub extern "C" fn read_tbl0() -> Int = "pkc_read_tbl0" {
  TBL[0]
}

pub extern "C" fn read_patched() -> Int = "pkc_read_patched" {
  PATCHED
}
PION
cat > "$TMP_DIR/ffi_host.c" << 'C'
#include <stdint.h>
#include <stdio.h>
extern int32_t pkc_read_tbl0(void);
extern int32_t pkc_read_patched(void);
int main(void) {
  int32_t before = pkc_read_tbl0();
  int32_t patched = pkc_read_patched();
  int32_t after = pkc_read_tbl0();
  printf("before=%d patched=%d after=%d\n", before, patched, after);
  return 0;
}
C
FFI_RT="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
[ -f "$FFI_RT" ] || FFI_RT="$ROOT_DIR/runtime/pion_rt.c"
for MODE in "" --release; do
  "$PIONC" build $MODE --no-main --emit-obj "$TMP_DIR/ffi.o" "$TMP_DIR/ffi.pion"
  "$CC_BIN" -I"$ROOT_DIR/runtime" "$TMP_DIR/ffi_host.c" "$TMP_DIR/ffi.o" "$FFI_RT" -lm -lpthread -o "$TMP_DIR/ffi_host"
  FFI_OUT="$("$TMP_DIR/ffi_host")"
  [ "$FFI_OUT" = "before=99 patched=42 after=99" ] || { echo "FAIL: FixedArray export before init: '$FFI_OUT'" >&2; exit 1; }
  echo "p_pkg_const_dead_strip FixedArray export init ${MODE:-dev}: OK"
done

# Initialization order across an import graph stays the global Kahn order
# (state <- aa <- xx, state <- bb <- yy; unused declared, never imported).
K="$TMP_DIR/kahn"
python3 -S - "$K" << 'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
def pkg(n, deps, s):
    p = root / n
    (p / "src").mkdir(parents=True)
    (p / "pion.toml").write_text('[package]\nname = "' + n + '"\nversion = "0.1.0"\n\n[dependencies]\n' + "".join(f'{d} = {{ path = "../{d}" }}\n' for d in deps))
    (p / "src/main.pion").write_text(s + "\n")
pkg("state", [], "let seq : Array[Int] = [0]\npub fn note(k : Int) -> Int { seq[0] = seq[0] * 10 + k; seq[0] }\npub fn get() -> Int { seq[0] }")
pkg("unused", [], "fn mk() -> Array[Int] { [1, 2] }\nlet UNUSED_KAHN : Array[Int] = mk()\npub fn get() -> Int { UNUSED_KAHN[0] }")
for k, (n, ds) in enumerate([("aa", []), ("bb", []), ("xx", ["aa"]), ("yy", ["bb"])], 1):
    pkg(n, ["state"] + ds, 'import "state"\n' + "".join(f'import "{d}"\n' for d in ds) + f"pub let VALUE : Int = state::note({k})")
pkg("app", ["state", "xx", "yy", "unused"], 'import "state"\nimport "xx"\nimport "yy"\nfn main(w : World) -> Int { io_println(w, state::get().to_string()); 0 }')
PY
for FLAGS in "" "--release" "--target wasm32" "--release --target wasm32"; do
  KOUT="$("$PIONC" run $FLAGS "$K/app")"
  [ "$KOUT" = "1234" ] || { echo "FAIL: Kahn init order ($FLAGS): '$KOUT' (want 1234)" >&2; exit 1; }
done
"$PIONC" build --release -o "$TMP_DIR/kahn_bin" "$K/app"
if command -v nm > /dev/null 2>&1 && nm "$TMP_DIR/kahn_bin" | grep -E 'unused|UNUSED' > "$TMP_DIR/leak.txt"; then
  echo "FAIL: unimported package linked:" >&2
  cat "$TMP_DIR/leak.txt" >&2
  exit 1
fi
echo "p_pkg_const_dead_strip Kahn init order (dev / --release / wasm32): OK"

# ---------------------------------------------------------------------------
# Part 2: unreferenced tables and unimported packages leave 0 bytes
# ---------------------------------------------------------------------------
S="$TMP_DIR/size"
mkdir -p "$S/big/src" "$S/plain/src" "$S/table/src"
cp -R "$W/unused" "$S/unused"
printf '[package]\nname = "big"\nversion = "0.1.0"\n' > "$S/big/pion.toml"
python3 -S - "$S/big/src/big.pion" << 'PY'
import sys
imm = ", ".join(str((i * 2654435761) % 100000 - 50000) for i in range(4096))
fx = ", ".join("%dUL" % ((i * 0x9E3779B97F4A7C15) & 0xFFFFFFFFFFFFFFFF) for i in range(4096))
open(sys.argv[1], "w").write(f"""let BIG_IMM_TABLE : ImmArray[Int] = [{imm}].to_imm()
let BIG_FIXED_TABLE : FixedArray[UInt64] = [{fx}]

pub fn table_sum(n : Int) -> Int {{
  let mut s = 0
  let mut i = 0
  while i < n {{
    s = s + BIG_IMM_TABLE[i % BIG_IMM_TABLE.length()] + (BIG_FIXED_TABLE[i % 4096] % 1000UL).to_int()
    i = i + 1
  }}
  s
}}

pub fn plain(x : Int) -> Int {{
  x * 3 + 1
}}
""")
PY
for APP in plain table; do
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\nbig = { path = "../big" }\nunused = { path = "../unused" }\n' "$APP" > "$S/$APP/pion.toml"
done
cat > "$S/plain/src/main.pion" << 'PION'
import "big"

fn main(w : World) -> Int {
  io_println(w, big::plain(14).to_string())
  0
}
PION
cat > "$S/table/src/main.pion" << 'PION'
import "big"

fn main(w : World) -> Int {
  io_println(w, big::table_sum(10000).to_string())
  0
}
PION
EXP_SUM=$(python3 -S - << 'PY'
imm = [(i * 2654435761) % 100000 - 50000 for i in range(4096)]
fx = [(i * 0x9E3779B97F4A7C15) & 0xFFFFFFFFFFFFFFFF for i in range(4096)]
print(sum(imm[i % 4096] + fx[i % 4096] % 1000 for i in range(10000)))
PY
)
for MODE in "" --release; do
  [ "$("$PIONC" run $MODE "$S/plain")" = "43" ] || { echo "FAIL: plain ${MODE:-dev} output" >&2; exit 1; }
  [ "$("$PIONC" run $MODE "$S/table")" = "$EXP_SUM" ] || { echo "FAIL: table ${MODE:-dev} output" >&2; exit 1; }
  [ "$("$PIONC" run --target wasm32 $MODE "$S/table")" = "$EXP_SUM" ] || { echo "FAIL: table wasm32 ${MODE:-dev} output" >&2; exit 1; }
done
"$PIONC" build --release -o "$TMP_DIR/plain_bin" "$S/plain"
"$PIONC" build --release -o "$TMP_DIR/table_bin" "$S/table"
if command -v nm > /dev/null 2>&1; then
  if nm "$TMP_DIR/plain_bin" | grep -E '__pion_imm_|unused|UNUSED' > "$TMP_DIR/leak.txt"; then
    echo "FAIL: the table-free program still links table / unimported-package symbols:" >&2
    cat "$TMP_DIR/leak.txt" >&2
    exit 1
  fi
fi
PLAIN_SZ=$(wc -c < "$TMP_DIR/plain_bin" | tr -d ' ')
TABLE_SZ=$(wc -c < "$TMP_DIR/table_bin" | tr -d ' ')
[ $((TABLE_SZ - PLAIN_SZ)) -ge 32768 ] || { echo "FAIL: native size plain=$PLAIN_SZ table=$TABLE_SZ (tables not dropped)" >&2; exit 1; }
echo "p_pkg_const_dead_strip native size: plain=$PLAIN_SZ table=$TABLE_SZ: OK"
"$PIONC" build --release --target wasm32 -o "$TMP_DIR/plain.wasm" "$S/plain"
"$PIONC" build --release --target wasm32 -o "$TMP_DIR/table.wasm" "$S/table"
PLAIN_W=$(wc -c < "$TMP_DIR/plain.wasm" | tr -d ' ')
TABLE_W=$(wc -c < "$TMP_DIR/table.wasm" | tr -d ' ')
[ $((TABLE_W - PLAIN_W)) -ge 32768 ] || { echo "FAIL: wasm32 size plain=$PLAIN_W table=$TABLE_W (tables not dropped)" >&2; exit 1; }
echo "p_pkg_const_dead_strip wasm32 size: plain=$PLAIN_W table=$TABLE_W: OK"
echo "p_pkg_const_dead_strip: ALL OK"
