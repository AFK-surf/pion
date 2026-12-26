#!/bin/sh
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

WS="$TMP_DIR/ws"
CAS="$TMP_DIR/cas"
mkdir -p "$WS/extlib/src" "$WS/extlib/csrc" "$WS/mid/src" "$WS/decoy/src" "$WS/app/src" "$CAS"

cat > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["extlib", "mid", "decoy", "app"]
EOF

cat > "$WS/extlib/csrc/ext_ops.c" <<'EOF'
#include <stdint.h>
#include <stddef.h>

static int32_t g_void_acc = 0;

int32_t ext_add_i32(int32_t a, int32_t b) { return a + b; }
uint32_t ext_add_u32(uint32_t a, uint32_t b) { return a + b; }
int64_t ext_mul_i64(int64_t a, int64_t b) { return a * b; }
double ext_fma_f64(double a, double b, double c) { return a * b + c; }
float ext_add_f32(float a, float b) { return a + b; }
int32_t ext_is_pos(int32_t x) { return x > 0 ? 1 : 0; }
uint8_t ext_xor_u8(uint8_t a, uint8_t b) { return (uint8_t)(a ^ b); }
int8_t ext_sub_i8(int8_t a, int8_t b) { return (int8_t)(a - b); }
uint64_t ext_add_u64(uint64_t a, uint64_t b) { return a + b; }
void ext_bump_void(int32_t delta) { g_void_acc += delta; }
int32_t ext_get_void_acc(void) { return g_void_acc; }
void *ext_ptr_id(void *p) { return p; }
EOF

cat > "$WS/extlib/pion.toml" <<'EOF'
[package]
name = "extlib"
version = "0.1.0"

[link]
c_sources = ["csrc/ext_ops.c"]
EOF

cat > "$WS/extlib/src/lib.pion" <<'EOF'
pub extern "C" fn c_add_i32(a : Int, b : Int) -> Int = "ext_add_i32"
pub extern "C" fn c_add_u32(a : UInt, b : UInt) -> UInt = "ext_add_u32"
pub extern "C" fn c_mul_i64(a : Int64, b : Int64) -> Int64 = "ext_mul_i64"
pub extern "C" fn c_fma_f64(a : Double, b : Double, c : Double) -> Double = "ext_fma_f64"
pub extern "C" fn c_add_f32(a : Float, b : Float) -> Float = "ext_add_f32"
pub extern "C" fn c_is_pos(x : Int) -> Bool = "ext_is_pos"
pub extern "C" fn c_xor_u8(a : Byte, b : Byte) -> Byte = "ext_xor_u8"
pub extern "C" fn c_sub_i8(a : Int8, b : Int8) -> Int8 = "ext_sub_i8"
pub extern "C" fn c_add_u64(a : UInt64, b : UInt64) -> UInt64 = "ext_add_u64"
pub extern "C" fn c_bump_void(delta : Int) -> Unit = "ext_bump_void"
pub extern "C" fn c_get_void_acc() -> Int = "ext_get_void_acc"
pub extern "C" fn c_ptr_id(p : Ptr) -> Ptr = "ext_ptr_id"
pub extern "C" fn cb_next_char(c : Char) -> Char = "pion_cb_next_char" {
  if c == 'A' { 'B' } else { c }
}
pub extern "C" fn cb_echo_str(s : String) -> String = "pion_cb_echo_str" {
  s + "!"
}

pub fn apply_via_mono_pkg[T](x : T, y : T, f : (T, T) -> T) -> T {
  let _ = c_bump_void
  f(x, y)
}

pub fn run_mono_extern_val[T](_tag : T, a : Int, b : Int) -> Int {
  let f : (Int, Int) -> Int = c_add_i32
  let bump : (Int) -> Unit = c_bump_void
  bump(3)
  f(a, b)
}
#![allow_unsafe]
EOF

cat > "$WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
extlib = { path = "../extlib" }
EOF

cat > "$WS/mid/src/lib.pion" <<'EOF'
import "extlib" as e

pub fn run_def(a : Int, b : Int, f : (Int, Int) -> Int = e::c_add_i32) -> Int {
  f(a, b)
}
#![allow_unsafe]
EOF

cat > "$WS/decoy/pion.toml" <<'EOF'
[package]
name = "decoy"
version = "0.1.0"
EOF

cat > "$WS/decoy/src/lib.pion" <<'EOF'
pub fn decoy_val() -> Int { 7 }
EOF

cat > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
extlib = { path = "../extlib" }
mid = { path = "../mid" }
decoy = { path = "../decoy" }
EOF

cat > "$WS/app/src/main.pion" <<'EOF'
import "extlib" as ext
import "mid"
import "decoy" as e

extern "C" fn local_add_i32(a : Int, b : Int) -> Int = "ext_add_i32"
extern "C" fn local_bump_void(delta : Int) -> Unit = "ext_bump_void"
extern "C" fn local_sub_i8(a : Int8, b : Int8) -> Int8 = "ext_sub_i8"

fn apply1[A, B](f : (A) -> B, a : A) -> B { f(a) }
fn apply2[A, B, C](f : (A, B) -> C, a : A, b : B) -> C { f(a, b) }
fn apply3[A, B, C, D](f : (A, B, C) -> D, a : A, b : B, c : C) -> D { f(a, b, c) }

fn main(world : World) -> Unit {
  // Local extern "C" fn values: let binding, HOF, closure body
  let f_i32 : (Int, Int) -> Int = local_add_i32
  let r_i32 = f_i32(-50, 8)
  debug_assert(r_i32 == -42, "local i32 neg")
  let k = 10
  let clo_local = fn(x : Int) -> Int { apply2(local_add_i32, x, k) }
  debug_assert(clo_local(5) == 15, "local closure")

  // Cross-package extern "C" fn values across all C ABI types
  let r_u32 = apply2(ext::c_add_u32, 0x80000000U, 7U)
  debug_assert(r_u32 == 0x80000007U, "u32 high bit extuw")

  let r_i64 = apply2(ext::c_mul_i64, -1000000L, 1000000L)
  debug_assert(r_i64 == -1000000000000L, "i64")

  let r_f64 = apply3(ext::c_fma_f64, 2.5, 4.0, 1.25)
  debug_assert(r_f64 == 11.25, "f64")

  let f_f32 : (Float, Float) -> Float = ext::c_add_f32
  let r_f32 = f_f32((1.5).to_float(), (2.25).to_float())
  debug_assert(r_f32 == (3.75).to_float(), "f32")

  let f_bool : (Int) -> Bool = ext::c_is_pos
  debug_assert(f_bool(9) == true && f_bool(-1) == false, "bool")

  let r_byte = apply2(ext::c_xor_u8, 0xF0.to_byte(), 0x0A.to_byte())
  debug_assert(r_byte.to_int() == 0xFA, "byte extub")

  let r_i8 = apply2(local_sub_i8, (10).to_int8(), (52).to_int8())
  debug_assert(r_i8.to_int() == -42, "i8 extsb")

  let r_i8_ext = apply2(ext::c_sub_i8, (-10).to_int8(), (5).to_int8())
  debug_assert(r_i8_ext.to_int() == -15, "xpkg i8 extsb")

  let r_u64 = apply2(ext::c_add_u64, 1000000000000UL, 42UL)
  debug_assert(r_u64 == 1000000000042UL, "u64")

  // Char & String extern "C" fn (with body) as first-class function values
  let f_ch : (Char) -> Char = ext::cb_next_char
  debug_assert(f_ch('A') == 'B' && apply1(ext::cb_next_char, 'Z') == 'Z', "char extuw")
  let f_str : (String) -> String = ext::cb_echo_str
  debug_assert(f_str("pion") == "pion!" && apply1(ext::cb_echo_str, "ok") == "ok!", "string extern fn val")

  // Three-package default argument referencing third-party extern "C" fn under conflicting caller alias `e`
  debug_assert(e::decoy_val() == 7, "decoy alias")
  debug_assert(mid::run_def(19, 23) == 42, "3-pkg default arg @canon extern fn val")

  // Unit/void return via both local and cross-package extern fn values
  let _ = apply1(local_bump_void, 7)
  let _ = apply1(ext::c_bump_void, 11)
  let clo_void = fn(d : Int) -> Unit {
    let g : (Int) -> Unit = ext::c_bump_void
    g(d)
  }
  clo_void(4)

  // Ptr round-trip
  let f_ptr : (Ptr) -> Ptr = ext::c_ptr_id
  let p0 = ptr_null()
  debug_assert(f_ptr(p0) == p0, "ptr")

  // mono_pkg != "" path (generic in extlib referencing its own extern fn value)
  let r_mono = ext::run_mono_extern_val(1, 20, 22)
  debug_assert(r_mono == 42, "mono_pkg extern fn val")
  let r_mono2 = ext::apply_via_mono_pkg(100, 23, ext::c_add_i32)
  debug_assert(r_mono2 == 123, "apply_via_mono_pkg")

  let acc = ext::c_get_void_acc()
  debug_assert(acc == 25, "void acc should be 7+11+4+3=25")
  io_println(world, "extern_fn_value ok acc=" + acc.to_string())
}
#![allow_unsafe]
EOF

PION_CACHE_DIR="$CAS" "$PIONC" build -o "$TMP_DIR/app_bin" "$WS/app"
OUT="$("$TMP_DIR/app_bin" | tr -d '\r')"
[ "$OUT" = "extern_fn_value ok acc=25" ] || {
  echo "FAIL: extern_fn_value output mismatch: '$OUT'" >&2
  exit 1
}
echo "PASS: extern_fn_value ($OUT)"

# A `Bool` from C is 0 or 1 whatever the bits above its low 8 hold (c_bool/src/main.pion).
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
RUNTIME="$HERE/../../../runtime/pion_wasm_rt.mjs"
WANT="$(printf '0 0 0 0 0 0 0 0\n255 255 255 255 255 255 255 255')"
for m in "" --release; do
  PION_CACHE_DIR="$CAS" "$PIONC" build $m -o "$TMP_DIR/c_bool" "$HERE/c_bool"
  GOT="$("$TMP_DIR/c_bool" | tr -d '\r')"
  [ "$GOT" = "$WANT" ] || { echo "FAIL: c_bool ${m:-dev}: $GOT" >&2; exit 1; }
  command -v node >/dev/null 2>&1 || continue
  PION_CACHE_DIR="$CAS" "$PIONC" build $m --target wasm32 -o "$TMP_DIR/c_bool.wasm" "$HERE/c_bool/src/main.pion"
  GOT="$(node "$HERE/c_bool/host.mjs" "$RUNTIME" "$TMP_DIR/c_bool.wasm")"
  [ "$GOT" = "$WANT" ] || { echo "FAIL: c_bool wasm32 ${m:-dev}: $GOT" >&2; exit 1; }
done
echo "PASS: c_bool"

# C keeps the closure past the call and the frame that built it.
SRC="$HERE/closure/src/main.pion"
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ] && [ ! -f "$ASAN_RT" ]; then
  echo "FAIL: missing shared ASan runtime" >&2
  exit 1
fi
check_closure() {
  got="$(tr -d '\r' < "$TMP_DIR/result")"
  [ "$got" = "42 46 43" ] || { echo "FAIL: closure $1 ${m:-dev}: $got" >&2; exit 1; }
  echo "PASS: closure $1 ${m:-dev}"
}
export PION_CACHE_DIR="$CAS"
for m in "" --release; do
  "$PIONC" build $m -o "$TMP_DIR/closure" "$HERE/closure"
  "$TMP_DIR/closure" > "$TMP_DIR/result"
  check_closure native
  if [ -f "$ASAN_RT" ]; then
    "$PIONC" build $m --emit-obj "$TMP_DIR/closure.o" "$SRC"
    "${CC:-cc}" -fsanitize=address -I"$HERE/../../../runtime" "$HERE/closure/csrc/keep.c" \
      "$TMP_DIR/closure.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/closure_asan"
    opts="detect_leaks=1:${PION_ASAN_FAST_OPTS:-}"
    if [ "$(uname -s)" = Darwin ]; then opts="detect_leaks=0:symbolize=0"; fi
    ASAN_OPTIONS="$opts:halt_on_error=1:max_free_fill_size=65536:free_fill_byte=221" \
      "$TMP_DIR/closure_asan" > "$TMP_DIR/result"
    check_closure ASan
  fi
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/closure.wasm" "$SRC"
    node "$HERE/closure/host.mjs" "$RUNTIME" "$TMP_DIR/closure.wasm" > "$TMP_DIR/result"
    check_closure wasm32
  fi
done
