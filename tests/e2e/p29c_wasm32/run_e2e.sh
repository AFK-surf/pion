#!/bin/sh
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

if ! command -v node >/dev/null 2>&1; then
  echo "NOTE: node not found; skipping p29c_wasm32 E2E"
  exit 0
fi

# Timings are informational: GNU date prints milliseconds without starting
# Python; elsewhere (BSD date) fall back to Python.
case "$(date +%s%3N 2>/dev/null)" in
  ""|*[!0-9]*) now_ms() { python3 -S -c 'import time; print(int(time.time()*1000))'; } ;;
  *) now_ms() { date +%s%3N; } ;;
esac

CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
export PION_CACHE_DIR="$CAS_DIR"
export PION_WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"

PION_WASM_RT_WEB="$ROOT_DIR/runtime/pion_wasm_rt_web.mjs"
# One Node process runs an ESM check against both runtimes (`each_rt.mjs`:
# `@RT@` takes each runtime's path; the check is a fresh module per runtime).
# Inside a section subshell with EACH_RT_BATCH set, checks queue up and run in
# one Node process at `flush_each_rt`.
EACH_RT="$ROOT_DIR/tests/e2e/p29c_wasm32/each_rt.mjs"
node_each_rt() {
  if [ -n "${EACH_RT_BATCH:-}" ]; then
    _ERB_N=$(( ${_ERB_N:-0} + 1 ))
    _ERB_FILE="$EACH_RT_BATCH/$(printf '%04d' "$_ERB_N").rec"
    printf '%s\0' "$PION_WASM_RT" "$PION_WASM_RT_WEB" "$@" > "$_ERB_FILE"
  else
    node "$EACH_RT" "$PION_WASM_RT" "$PION_WASM_RT_WEB" -- "$@"
  fi
}
flush_each_rt() {
  if [ -n "${EACH_RT_BATCH:-}" ] && [ "${_ERB_N:-0}" -gt 0 ]; then
    node "$EACH_RT" --batch "$EACH_RT_BATCH"
    rm -f "$EACH_RT_BATCH"/*.rec
    _ERB_N=0
  fi
}

echo "=== P29-C host runtime memory safety (bytes_copy_to_ptr, map_get, str_from_cstr, mutex) ==="
# No module: a bare memory and a stub table (slot 1 is a drop function) drive each runtime's imports.
node_each_rt '
import { pathToFileURL } from "node:url";
const [rtPath] = process.argv.slice(1);
const name = rtPath.split("/").pop();
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const rt = createPionRuntime({ println() {}, eprintln() {} });
const memory = new WebAssembly.Memory({ initial: 64 });
let onDrop = null;
rt.bindExports({ memory, __heap_base: 0x220000, __indirect_function_table: { get: (i) => (i === 1 ? (p) => onDrop(p) : null) } });
const R = rt.imports.pion_rt;
const u8 = () => new Uint8Array(memory.buffer);
const dv = () => new DataView(memory.buffer);
let bad = 0;
const ok = (c, what) => { if (!c) { bad++; console.error("FAIL (" + name + "): " + what); } };
const traps = (f, re, what) => {
  let e = null;
  try { f(); } catch (x) { e = x; }
  ok(e !== null && re.test(String(e.message)), what + ": want a panic matching " + re + ", got " + (e ? e.message : "no panic"));
};

// bytes_copy_to_ptr: the source range is checked against the length, dst against null.
const src = 1024n, dst = 4096;
u8().set([1, 2, 3, 4], Number(src));
const b = R.pion_bytes_from_ptr(src, 4n);
const clean = () => { u8().fill(0xee, dst - 8, dst + 16); };
const untouched = () => u8().subarray(dst - 8, dst + 16).every((x) => x === 0xee);
const I64_MAX = 0x7fffffffffffffffn;
for (const [off, len] of [[0n, 5n], [1n, 4n], [5n, 0n], [-1n, 2n], [0n, -1n], [4n, 1n], [1n, I64_MAX], [I64_MAX, 1n]]) {
  clean();
  traps(() => R.pion_bytes_copy_to_ptr(b, off, BigInt(dst), len), /oob|out of bounds/, "bytes_copy_to_ptr off=" + off + " len=" + len);
  ok(untouched(), "bytes_copy_to_ptr off=" + off + " len=" + len + " wrote to dst");
}
traps(() => R.pion_bytes_copy_to_ptr(b, 0n, 0n, 1n), /null dst/, "bytes_copy_to_ptr null dst");
traps(() => R.pion_bytes_copy_to_ptr(0n, 0n, BigInt(dst), 1n), /oob|out of bounds/, "bytes_copy_to_ptr null source");
// dst outside memory: no write counted from the end, no copy cut short.
const top = BigInt(memory.buffer.byteLength);
const tail = () => u8().subarray(Number(top) - 8);
for (const d of [-4n, -1n, top - 3n, top, 0x100000000n, 0x100001000n, I64_MAX]) {
  tail().fill(0xee);
  clean();
  traps(() => R.pion_bytes_copy_to_ptr(b, 0n, d, 4n), /oob|out of bounds/, "bytes_copy_to_ptr dst=" + d);
  ok(untouched() && tail().every((x) => x === 0xee), "bytes_copy_to_ptr dst=" + d + " wrote to memory");
}
R.pion_bytes_copy_to_ptr(b, 0n, top - 4n, 4n);
ok(tail().subarray(4).join() === "1,2,3,4", "bytes_copy_to_ptr up to the end of memory");
clean();
R.pion_bytes_copy_to_ptr(b, 4n, 0n, 0n);
R.pion_bytes_copy_to_ptr(b, 1n, BigInt(dst), 3n);
ok([...u8().subarray(dst - 1, dst + 4)].join() === "238,2,3,4,238", "bytes_copy_to_ptr in-range copy");

// map_get: a missing key panics, a present one (0 included) reads back.
const m = R.pion_map_new(0);
const k = R.pion_str_from_cstr(src, 4n), k2 = R.pion_str_from_cstr(src, 3n);
traps(() => R.pion_map_get(m, k), /map key not found/, "map_get on an empty map");
R.pion_map_set(m, k, 0n);
ok(R.pion_map_get(m, k) === 0n, "map_get present key");
traps(() => R.pion_map_get(m, k2), /map key not found/, "map_get missing key");

// map_new_cap: boundary sizing, empty fallback on non-positive or oversized cap, and 0 grows on fit.
for (const [cap, want] of [[-5n, 0n], [0n, 0n], [1n, 16n], [11n, 16n], [12n, 32n], [22n, 32n], [23n, 64n], [1024n, 2048n], [23488103n, 0n], [1n << 60n, 0n], [I64_MAX, 0n]]) {
  for (let fl = 0; fl < 4; fl++) {
    const mc = R.pion_map_new_cap(fl, cap);
    const mp = Number(mc);
    ok(dv().getBigInt64(mp + 8, true) === want, "map_new_cap cap=" + cap + " fl=" + fl + " wrong cap");
    ok((dv().getBigInt64(mp + 24, true) !== 0n) === (want > 0n), "map_new_cap cap=" + cap + " fl=" + fl + " entries");
    ok(dv().getInt32(mp + 16, true) === (fl & 1) && dv().getInt32(mp + 20, true) === ((fl >> 1) & 1), "map_new_cap flags");
    R.pion_rc_dec(mc);
  }
}
{
  const mp = R.pion_map_new_cap(0, 1024n);
  const p = Number(mp), origE = dv().getBigInt64(p + 24, true);
  for (let i = 0; i < 1024; i++) {
    const ki = R.pion_int_to_str(BigInt(i));
    R.pion_map_set(mp, ki, BigInt(i));
    R.pion_rc_dec(ki);
  }
  ok(dv().getBigInt64(p, true) === 1024n && dv().getBigInt64(p + 8, true) === 2048n && dv().getBigInt64(p + 24, true) === origE,
    "map_new_cap(1024) rehashed during 1024 inserts");
  R.pion_rc_dec(mp);
}

// str_from_cstr: a negative length gives "" and never reaches the header of the
// new object or a neighbour.
for (const len of [-1n, -9n, -32n, -1000n]) {
  const before = R.pion_str_from_cstr(src, 4n);
  const s = R.pion_str_from_cstr(src, len);
  const h = Number(s) - 24;
  ok(R.pion_str_len(s) === 0n && u8()[Number(s) + 8] === 0, "str_from_cstr len=" + len + " is not empty");
  ok(dv().getUint32(h, true) === 1 && dv().getUint32(h + 4, true) === 1 && dv().getUint16(h + 12, true) === 1,
    "str_from_cstr len=" + len + " damaged its header");
  ok(R.pion_str_len(before) === 4n && u8()[Number(before) + 8 + 3] === 4, "str_from_cstr len=" + len + " damaged a neighbour");
}
ok(R.pion_str_len(R.pion_str_from_cstr(0n, 4n)) === 0n, "str_from_cstr of a null pointer is not empty");

// mutex_set_and_unlock: the old value is dropped after the new one is stored
// and the lock released; without the lock it panics and changes nothing.
const oldV = R.pion_alloc(8, 4, 1n), newV = R.pion_alloc(8, 4, 0n);
const mu = R.pion_mutex_new(oldV, 1);
R.pion_rc_dec(oldV); // the mutex holds the only reference
let seen = null;
onDrop = (p) => {
  const val = dv().getBigInt64(Number(mu), true), locked = dv().getInt32(Number(mu) + 12, true);
  seen = { p: p === oldV, val: val === newV, locked };
};
traps(() => R.pion_mutex_set_and_unlock(mu, newV), /without holding lock/, "set_and_unlock without the lock");
ok(seen === null && dv().getBigInt64(Number(mu), true) === oldV, "set_and_unlock without the lock changed the value");
ok(R.pion_mutex_lock(mu) === oldV, "mutex_lock value");
traps(() => R.pion_mutex_lock(mu), /mutex reentry/, "mutex_lock of a held mutex");
const order = [];
const setVal = DataView.prototype.setBigInt64, setI32 = DataView.prototype.setInt32;
DataView.prototype.setBigInt64 = function (a, v, e) { if (a === Number(mu)) order.push("store"); return setVal.call(this, a, v, e); };
DataView.prototype.setInt32 = function (a, v, e) { if (a === Number(mu) + 12) order.push("unlock"); return setI32.call(this, a, v, e); };
const drop0 = onDrop;
onDrop = (p) => { order.push("drop"); drop0(p); };
try { R.pion_mutex_set_and_unlock(mu, newV); } finally {
  DataView.prototype.setBigInt64 = setVal;
  DataView.prototype.setInt32 = setI32;
}
ok(order.join() === "store,unlock,drop", "set_and_unlock order: " + order.join());
ok(seen && seen.p && seen.val && seen.locked === 0, "set_and_unlock state at the drop: " + JSON.stringify(seen));
if (bad) process.exit(1);
console.log("  host runtime memory safety (" + name + "): OK");
' @RT@

# The sections are independent (own files in $TMP_DIR, shared CAS): run them as
# four concurrent groups; a failing group prints its log and fails the suite.
SEG_PIDS=""
cleanup() {
  for P in $SEG_PIDS; do
    kill "$P" 2>/dev/null || true
    wait "$P" 2>/dev/null || true
  done
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

(
EACH_RT_BATCH="$TMP_DIR/erb1"; _ERB_N=0; mkdir -p "$EACH_RT_BATCH"
echo "=== P29-C [1/5] pionc build --target wasm32 + WebAssembly.validate() ==="
HELLO_WASM="$TMP_DIR/hello.wasm"
T0=$(now_ms)
"$PIONC" build --target wasm32 -o "$HELLO_WASM" "$ROOT_DIR/tests/e2e/hello.pion"
T1=$(now_ms)
HELLO_BYTES=$(wc -c < "$HELLO_WASM" | tr -d ' ')
node -e '
const fs = require("node:fs");
const bytes = fs.readFileSync(process.argv[1]);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL: WebAssembly.validate() returned false");
  process.exit(1);
}
console.log("  WebAssembly.validate(hello.wasm): OK (" + bytes.length + " bytes)");
' "$HELLO_WASM"
echo "  hello.wasm: compile=$((T1 - T0))ms size=${HELLO_BYTES}B"

echo "=== P29-C [2/5] pionc run --target wasm32 hello.pion ==="
HELLO_OUT=$("$PIONC" run --target wasm32 "$ROOT_DIR/tests/e2e/hello.pion")
echo "  hello (wasm32) -> $HELLO_OUT"
if [ "$HELLO_OUT" != "hello pion" ]; then
  echo "FAIL: hello.pion wasm32 output mismatch: '$HELLO_OUT'" >&2
  exit 1
fi

echo "=== P29-C [3/5] pionc run --target wasm32 p27a_ergonomics_bug4.pion ==="
T0=$(now_ms)
P27A_WASM="$TMP_DIR/p27a.wasm"
"$PIONC" build --target wasm32 -o "$P27A_WASM" "$ROOT_DIR/tests/e2e/p27a_ergonomics_bug4.pion"
T1=$(now_ms)
P27A_OUT=$(node "$PION_WASM_RT" "$P27A_WASM")
T2=$(now_ms)
P27A_BYTES=$(wc -c < "$P27A_WASM" | tr -d ' ')
echo "  p27a (wasm32): compile=$((T1 - T0))ms run=$((T2 - T1))ms size=${P27A_BYTES}B out='$P27A_OUT'"
if [ "$P27A_OUT" != "p27a_ergonomics_bug4 ok" ]; then
  echo "FAIL: p27a_ergonomics_bug4 wasm32 output mismatch: '$P27A_OUT'" >&2
  exit 1
fi

echo "=== P29-C [4/5] Float + UInt/UInt64 + FixedArray + Map[Int/String, String] + #derive(Eq) + Generic Closure ==="
cat > "$TMP_DIR/full_features.pion" <<'EOF'
#derive(Eq)
struct Pixel {
  r : Float
  g : Float
  rgba : UInt
  tag : UInt64
}

fn make_adder[T](x : T, bonus : Int) -> (Int) -> Int {
  fn(v : Int) -> Int {
    let _keep = x
    v + bonus
  }
}

pub fn main(world : World) -> Int {
  // Float (f32)
  let a : Float = 1.5f
  let b : Float = 2.5f
  debug_assert(a + b == 4.0f, "f32 add")
  debug_assert((b - a) * 3.0f == 3.0f, "f32 sub mul")
  debug_assert(-a == -1.5f, "f32 neg")
  debug_assert((9.0f).sqrt() == 3.0f, "f32 sqrt")
  debug_assert((1.5f).to_bits() == 0x3FC00000, "f32 to_bits")
  debug_assert(Float::from_bits(0x3FC00000) == 1.5f, "f32 from_bits")
  debug_assert((1.5f).to_string() == "1.5", "f32 to_string")

  // UInt & UInt64
  let umax : UInt = 0xFFFF_FFFFU
  let uhi : UInt = 0x8000_0000U
  debug_assert(umax > uhi && uhi > 1U, "u32 cmp")
  debug_assert(umax / 2U == 0x7FFF_FFFFU, "u32 udiv")
  debug_assert(umax % 10U == 5U, "u32 urem")
  debug_assert(uhi >> 1 == 0x4000_0000U, "u32 shr")
  debug_assert(umax.to_string() == "4294967295", "u32 to_string")

  let u64max : UInt64 = 0xFFFF_FFFF_FFFF_FFFFUL
  let u64hi : UInt64 = 0x8000_0000_0000_0000UL
  debug_assert(u64max > u64hi && u64hi > 1UL, "u64 cmp")
  debug_assert(u64max / 2UL == 0x7FFF_FFFF_FFFF_FFFFUL, "u64 udiv")
  debug_assert(u64max % 10UL == 5UL, "u64 urem")
  debug_assert(u64hi >> 1 == 0x4000_0000_0000_0000UL, "u64 shr")
  debug_assert(u64max.to_string() == "18446744073709551615", "u64 to_string")

  // FixedArray
  let fa : FixedArray[Int] = FixedArray::make(5, 10)
  fa[2] = 99
  debug_assert(fa.length() == 5 && fa[0] == 10 && fa[2] == 99, "FixedArray")
  fa.fill(7)
  debug_assert(fa[4] == 7, "FixedArray::fill")

  // Map[Int, String] & Map[String, String]
  let mi : Map[Int, String] = Map::new()
  mi.set(0, "zero")
  mi.set(42, "answer")
  debug_assert(mi.length() == 2, "Map[Int, String] len")
  match mi.get(42) {
    Some(v) => debug_assert(v == "answer", "Map[Int, String] get")
    None => debug_assert(false, "Map[Int, String] missing")
  }
  let ms : Map[String, String] = Map::new()
  ms.set("lang", "pion")
  ms.set("target", "wasm32")
  debug_assert(ms.contains("target"), "Map[String, String] contains")
  ms.remove("lang")
  debug_assert(ms.length() == 1 && !ms.contains("lang"), "Map[String, String] remove")

  // #derive(Eq)
  let p1 = Pixel::{ r: 1.5f, g: 2.5f, rgba: 0x11223344U, tag: 99UL }
  let p2 = Pixel::{ r: 1.5f, g: 2.5f, rgba: 0x11223344U, tag: 99UL }
  let p3 = Pixel::{ r: 1.5f, g: 3.5f, rgba: 0x11223344U, tag: 99UL }
  debug_assert(p1 == p2 && p1 != p3, "derive Eq")

  // Generic closures (value & object captures)
  let f1 = make_adder(100, 5)
  let f2 = make_adder("captured-str", 7)
  debug_assert(f1(10) + f2(20) == 42, "generic closures")

  io_println(world, "p29c_full_features ok")
  0
}
EOF

T0=$(now_ms)
FULL_WASM="$TMP_DIR/full_features.wasm"
"$PIONC" build --target wasm32 -o "$FULL_WASM" "$TMP_DIR/full_features.pion"
T1=$(now_ms)
FULL_OUT=$(node "$PION_WASM_RT" "$FULL_WASM")
T2=$(now_ms)
FULL_BYTES=$(wc -c < "$FULL_WASM" | tr -d ' ')
echo "  full_features (wasm32): compile=$((T1 - T0))ms run=$((T2 - T1))ms size=${FULL_BYTES}B out='$FULL_OUT'"
if [ "$FULL_OUT" != "p29c_full_features ok" ]; then
  echo "FAIL: full_features wasm32 output mismatch: '$FULL_OUT'" >&2
  exit 1
fi

echo "=== P29-C [5/5] 4 V1 Benchmarks Checksum Verification (Wasm32 in Node.js) ==="
verify_wasm_bench() {
  name="$1"
  expected="$2"
  wasm_out="$TMP_DIR/${name}.wasm"
  tb0=$(now_ms)
  "$PIONC" build --release --target wasm32 -o "$wasm_out" "$ROOT_DIR/benchmarks/pion/${name}.pion"
  tb1=$(now_ms)
  got=$(node "$PION_WASM_RT" "$wasm_out")
  tb2=$(now_ms)
  sz=$(wc -c < "$wasm_out" | tr -d ' ')
  echo "  WASM32 ${name}: compile=$((tb1 - tb0))ms run=$((tb2 - tb1))ms size=${sz}B out='${got}'"
  if [ "$got" != "$expected" ]; then
    echo "FAIL: wasm32 ${name} checksum mismatch! expected='${expected}' got='${got}'" >&2
    exit 1
  fi
}

verify_wasm_bench nbody "-0.169075164 -0.169083134"
verify_wasm_bench binarytrees "stretch=262143 long=131071 total=14592688"
verify_wasm_bench fannkuchredux "73196 38"
verify_wasm_bench hashmap_str "200000 208681440 205599 815496841"

echo "=== P29-C [6/6] Multi-Package Closure call_indirect Isolation Regression ==="
MP_DIR="$TMP_DIR/mp_clo"
mkdir -p "$MP_DIR/pkg_a/src" "$MP_DIR/pkg_b/src" "$MP_DIR/app/src"
cat > "$MP_DIR/pkg_a/pion.toml" <<'EOF'
[package]
name = "pkg_a"
version = "0.1.0"
EOF
cat > "$MP_DIR/pkg_a/src/lib.pion" <<'EOF'
pub fn make_unary(k : Int) -> (Int) -> Int {
  fn(x : Int) -> Int { x + k }
}
pub fn label() -> String { "pkg_a_ok" }
EOF
cat > "$MP_DIR/pkg_b/pion.toml" <<'EOF'
[package]
name = "pkg_b"
version = "0.1.0"
EOF
cat > "$MP_DIR/pkg_b/src/lib.pion" <<'EOF'
pub fn make_binary(scale : Int) -> (Int, Int) -> Int {
  fn(a : Int, b : Int) -> Int { (a + b) * scale }
}
pub fn label() -> String { "pkg_b_ok" }
EOF
cat > "$MP_DIR/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
pkg_a = { path = "../pkg_a" }
pkg_b = { path = "../pkg_b" }
EOF
cat > "$MP_DIR/app/src/main.pion" <<'EOF'
import "pkg_a"
import "pkg_b"

pub fn main(world : World) -> Int {
  let f1 = pkg_a::make_unary(10)
  let f2 = pkg_b::make_binary(3)
  let r = f1(5) + f2(4, 5)
  io_println(world, pkg_a::label() + ":" + pkg_b::label() + ":" + r.to_string())
  0
}
EOF
MP_WASM="$TMP_DIR/mp_clo.wasm"
"$PIONC" build --release --target wasm32 -o "$MP_WASM" "$MP_DIR/app"
MP_OUT=$(node "$PION_WASM_RT" "$MP_WASM")
echo "  mp_clo (wasm32) -> '$MP_OUT'"
if [ "$MP_OUT" != "pkg_a_ok:pkg_b_ok:42" ]; then
  echo "FAIL: mp_clo wasm32 output mismatch: '$MP_OUT'" >&2
  exit 1
fi
# Verify zero leaked internal exports (no pion_pkg_* / pion_drop_* / pion_clo_* in export section)
# and verify auto wasm-opt -Oz shrinks --release output when wasm-opt is on PATH
MP_RAW="$TMP_DIR/mp_clo_noopt.wasm"
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 -o "$MP_RAW" "$MP_DIR/app"
node -e '
const fs = require("node:fs");
const optBytes = fs.readFileSync(process.argv[1]);
const rawBytes = fs.readFileSync(process.argv[2]);
const hasWopt = process.argv[3] === "1";
const mod = new WebAssembly.Module(optBytes);
const exps = WebAssembly.Module.exports(mod).filter(e => e.kind === "function").map(e => e.name);
const leaked = exps.filter(n => n.startsWith("pion_pkg_") || n.startsWith("pion_drop_") || n.startsWith("pion_clo_") || n.startsWith("pion_init_"));
if (leaked.length > 0) {
  console.error("FAIL: leaked internal exports:", leaked);
  process.exit(1);
}
if (hasWopt && optBytes.length >= rawBytes.length) {
  console.error("FAIL: expected auto wasm-opt -Oz to shrink mp_clo:", optBytes.length, ">=", rawBytes.length);
  process.exit(1);
}
console.log("  mp_clo export check OK:", exps, "raw=" + rawBytes.length + "B opt=" + optBytes.length + "B");
' "$MP_WASM" "$MP_RAW" "$(command -v wasm-opt >/dev/null 2>&1 && echo 1 || echo 0)"

echo "=== P29-C [7/7] Large-Block Recycling (> 2048B) & Double-Free Guard Regression ==="
cat > "$TMP_DIR/large_recycle.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let mut sum : Double = 0.0
  let mut i = 0
  while i < 4000 {
    let a : Array[Double] = Array::make(512, 1.5)
    sum = sum + a[0] + a[511]
    i = i + 1
  }
  let mut j = 0
  while j < 500 {
    let b : Array[Double] = Array::make(8192, 2.5)
    sum = sum + b[0] + b[8191]
    j = j + 1
  }
  let mut k = 0
  while k < 50 {
    let c : Array[Double] = Array::make(65536, 3.5)
    sum = sum + c[0] + c[65535]
    k = k + 1
  }
  io_println(world, sum.to_string())
  0
}
EOF
LARGE_WASM="$TMP_DIR/large_recycle.wasm"
"$PIONC" build --release --target wasm32 -o "$LARGE_WASM" "$TMP_DIR/large_recycle.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const outLines = [];
const rt = createPionRuntime({
  print: (s) => outLines.push(s),
  println: (s) => outLines.push(s + "\n"),
});
const bytes = fs.readFileSync(wasmPath);
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
if ((rc | 0) !== 0) {
  console.error("FAIL (" + rtLabel + "): large_recycle exited with", rc);
  process.exit(1);
}
const out = outLines.join("").trim();
if (out !== "14850") {
  console.error("FAIL (" + rtLabel + "): large_recycle checksum mismatch: expected 14850, got", JSON.stringify(out));
  process.exit(1);
}
const memBytes = instance.exports.memory.buffer.byteLength;
const limitBytes = 16 * 1024 * 1024;
if (memBytes > limitBytes) {
  console.error("FAIL (" + rtLabel + "): large_recycle linear memory grew too large:", memBytes, ">", limitBytes);
  process.exit(1);
}

// Verify double-free guard does not duplicate free-list entries or corrupt subsequent reuse
const { pion_ptr_alloc, pion_ptr_free } = rt.imports.pion_rt;
const p1 = pion_ptr_alloc(4096n);
const p2 = pion_ptr_alloc(4096n);
pion_ptr_free(p1);
pion_ptr_free(p1); // double-free of free-listed block
const q1 = pion_ptr_alloc(4096n);
const q2 = pion_ptr_alloc(4096n);
if (q1 !== p1) {
  console.error("FAIL (" + rtLabel + "): expected q1 to reuse p1:", q1, "!==", p1);
  process.exit(1);
}
if (q2 === q1) {
  console.error("FAIL (" + rtLabel + "): double-free duplicated p1 in free-list:", q1, "===", q2);
  process.exit(1);
}
// Also double-free a heap-top LIFO block and confirm clean subsequent alloc
pion_ptr_free(q2);
pion_ptr_free(q2);
const q3 = pion_ptr_alloc(4096n);
if (q3 !== q2) {
  console.error("FAIL (" + rtLabel + "): expected q3 to reuse LIFO-shrunk q2:", q3, "!==", q2);
  process.exit(1);
}
pion_ptr_free(q3);
pion_ptr_free(q1);
pion_ptr_free(p2);

console.log("  large_recycle (" + rtLabel + "): out=" + out + " mem=" + (memBytes / (1024 * 1024)).toFixed(2) + "MiB (<=16MiB) double-free=OK");
' "$LARGE_WASM" @RT@

echo "=== P29-C [8/8] Map/Array Read Zero RC Leak Regression (Node + Web Runtimes) ==="
cat > "$TMP_DIR/rc_read_leak.pion" <<'EOF'
struct Box {
  payload : Array[Int]
}

pub fn main(world : World) -> Int {
  let mut checksum : Int = 0
  let mut r = 0
  while r < 200 {
    let ms : Map[String, Box] = Map::new()
    let mi : Map[Int, Box] = Map::new()
    let arr : Array[Box] = Array::new()
    let mut i = 0
    while i < 16 {
      let key = "k" + i.to_string()
      ms.set(key, Box::{ payload: Array::make(512, r + i) })
      mi.set(i, Box::{ payload: Array::make(512, r + i + 1) })
      arr.push(Box::{ payload: Array::make(512, r + i + 2) })
      i = i + 1
    }
    let mut j = 0
    while j < 16 {
      let key = "k" + j.to_string()
      match ms.get(key) {
        Some(b) => { checksum = checksum + b.payload[0] }
        None => { checksum = checksum - 1000000 }
      }
      let bs = ms[key]
      checksum = checksum + bs.payload[511]
      match mi.get(j) {
        Some(b) => { checksum = checksum + b.payload[0] }
        None => { checksum = checksum - 1000000 }
      }
      let bi = mi[j]
      checksum = checksum + bi.payload[511]
      let ba = arr[j]
      checksum = checksum + ba.payload[0] + ba.payload[511]
      j = j + 1
    }
    ms.clear()
    mi.clear()
    arr.clear()
    r = r + 1
  }
  io_println(world, checksum.to_string())
  0
}
EOF
RC_LEAK_WASM="$TMP_DIR/rc_read_leak.wasm"
"$PIONC" build --release --target wasm32 -o "$RC_LEAK_WASM" "$TMP_DIR/rc_read_leak.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const outLines = [];
const rt = createPionRuntime({
  print: (s) => outLines.push(s),
  println: (s) => outLines.push(s + "\n"),
});

let allocStructs = 0;
let freedStructs = 0;
let memRef = null;
const prt = rt.imports.pion_rt;
const origAlloc = prt.pion_alloc;
const origAllocUninit = prt.pion_alloc_uninit;
const origRcDecSlow = prt.pion_rc_dec_slow;

prt.pion_alloc = (sz, tag, dropFn) => {
  if ((tag & 0xffff) === 4) allocStructs++;
  return origAlloc(sz, tag, dropFn);
};
prt.pion_alloc_uninit = (sz, tag, dropFn) => {
  if ((tag & 0xffff) === 4) allocStructs++;
  return origAllocUninit(sz, tag, dropFn);
};
prt.pion_rc_dec_slow = (obj) => {
  const p = Number(obj);
  if (p !== 0 && memRef) {
    const tag = new DataView(memRef.buffer).getUint16(p - 24 + 12, true);
    if (tag === 4) freedStructs++;
  }
  return origRcDecSlow(obj);
};

const bytes = fs.readFileSync(wasmPath);
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);
memRef = instance.exports.memory;

const rc = instance.exports.main(0, 0n);
if ((rc | 0) !== 0) {
  console.error("FAIL (" + rtLabel + "): rc_read_leak exited with", rc);
  process.exit(1);
}
const out = outLines.join("").trim();
if (out !== "2073600") {
  console.error("FAIL (" + rtLabel + "): rc_read_leak checksum mismatch: expected 2073600, got", JSON.stringify(out));
  process.exit(1);
}
const memBytes = memRef.buffer.byteLength;
const limitBytes = 16 * 1024 * 1024;
if (memBytes > limitBytes) {
  console.error("FAIL (" + rtLabel + "): rc_read_leak linear memory grew too large:", memBytes, ">", limitBytes);
  process.exit(1);
}
// Verify ZERO live TAG_STRUCT blocks remain in linear memory (pure-Wasm pion_arr_clear frees directly via slab without JS pion_rc_dec_slow)
const expectedStructs = 200 * 16 * 3;
if (!instance.exports.__pion_slab_ctl && freedStructs !== expectedStructs) {
  console.error("FAIL (" + rtLabel + "): expected freedStructs=" + expectedStructs + ", got " + freedStructs + " (jsAlloc=" + allocStructs + ")");
  process.exit(1);
}
let liveStructs = 0;
if (instance.exports.__pion_slab_ctl) {
  const dv = new DataView(memRef.buffer);
  const ctl = instance.exports.__pion_slab_ctl.value;
  const hp = dv.getUint32(ctl + 36, true);
  const hb = dv.getUint32(ctl + 44, true);
  for (let b = hb; b < hp; ) {
    const asz = dv.getUint32(b, true);
    const mg = dv.getUint32(b + 4, true);
    if (asz < 16 || b + asz > hp) {
      console.error("FAIL (" + rtLabel + "): corrupt heap block at " + b + " asz=" + asz + " hp=" + hp);
      process.exit(1);
    }
    if (mg === 0x50494f4e && dv.getUint16(b + 8 + 12, true) === 4) {
      liveStructs++;
    }
    b += asz;
  }
} else {
  liveStructs = allocStructs - freedStructs;
}
if (liveStructs !== 0) {
  console.error("FAIL (" + rtLabel + "): TAG_STRUCT RC leak detected: jsAlloc=" + allocStructs + " freed=" + freedStructs + " live=" + liveStructs);
  process.exit(1);
}

// Direct pion_arr_get check: must NOT increment element local_rc
const arrPtr = prt.pion_arr_new(1n, 1);
const elemPtr = origAlloc(16, 4, 0n);
prt.pion_arr_push(arrPtr, elemPtr);
const rcBefore = new DataView(memRef.buffer).getUint32(Number(elemPtr) - 24 + 4, true);
const gotPtr = prt.pion_arr_get(arrPtr, 0n);
const rcAfter = new DataView(memRef.buffer).getUint32(Number(elemPtr) - 24 + 4, true);
if (gotPtr !== elemPtr) {
  console.error("FAIL (" + rtLabel + "): pion_arr_get returned wrong ptr:", gotPtr, "!==", elemPtr);
  process.exit(1);
}
if (rcAfter !== rcBefore) {
  console.error("FAIL (" + rtLabel + "): pion_arr_get mutated element local_rc:", rcBefore, "->", rcAfter);
  process.exit(1);
}
prt.pion_rc_dec(elemPtr);
prt.pion_rc_dec(arrPtr);

console.log("  rc_read_leak (" + rtLabel + "): out=" + out + " mem=" + (memBytes / (1024 * 1024)).toFixed(2) + "MiB (<=16MiB) freedStructs=" + freedStructs + " liveStructs=" + liveStructs + " jsAlloc=" + allocStructs + " arr_get_rc=" + rcBefore + "->" + rcAfter + " OK");
' "$RC_LEAK_WASM" @RT@

echo "=== P29-C [9/9] Library-Mode (No main, extern \"C\" exports) Export Hygiene & Built-in DCE Regression ==="
WL_DIR="$TMP_DIR/web_lib"
mkdir -p "$WL_DIR/lib_pkg/src" "$WL_DIR/web_app/src"
cat > "$WL_DIR/lib_pkg/pion.toml" <<'EOF'
[package]
name = "lib_pkg"
version = "0.1.0"
EOF
cat > "$WL_DIR/lib_pkg/src/lib.pion" <<'EOF'
pub fn live_calc(x : Int) -> Int {
  x * 3 + 7
}

pub fn dead_leaf(n : Int) -> String {
  let s = "P33A_DEAD_SENTINEL_STRING_DO_NOT_EMIT"
  s + ":" + n.to_string()
}

pub fn dead_big_helper(x : Int) -> String {
  let mut acc = dead_leaf(x)
  let mut i = 0
  while i < 8 {
    acc = acc + "|" + dead_leaf(x + i)
    i = i + 1
  }
  acc
}
EOF
cat > "$WL_DIR/web_app/pion.toml" <<'EOF'
[package]
name = "web_app"
version = "0.1.0"

[dependencies]
lib_pkg = { path = "../lib_pkg" }
EOF
cat > "$WL_DIR/web_app/src/main.pion" <<'EOF'
import "lib_pkg"

pub extern "C" fn web_calc(x : Int) -> Int {
  lib_pkg::live_calc(x)
}

pub extern "C" fn web_tag() -> Int {
  3301
}
EOF
WL_RAW="$TMP_DIR/web_app_raw.wasm"
WL_OPT="$TMP_DIR/web_app_opt.wasm"
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 -o "$WL_RAW" "$WL_DIR/web_app"
"$PIONC" build --release --target wasm32 -o "$WL_OPT" "$WL_DIR/web_app"
node --input-type=module -e '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const rawPath = process.argv[1];
const optPath = process.argv[2];
const rtPaths = [process.argv[3], process.argv[4]];

const rawBytes = fs.readFileSync(rawPath);
const optBytes = fs.readFileSync(optPath);
if (!WebAssembly.validate(rawBytes)) {
  console.error("FAIL: web_app raw.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const mod = new WebAssembly.Module(rawBytes);
const fnExports = WebAssembly.Module.exports(mod)
  .filter(e => e.kind === "function")
  .map(e => e.name)
  .sort();
const expected = ["web_calc", "web_tag"];
if (JSON.stringify(fnExports) !== JSON.stringify(expected)) {
  console.error("FAIL: web_app raw.wasm function exports mismatch! expected=" + JSON.stringify(expected) + " got=" + JSON.stringify(fnExports));
  process.exit(1);
}
const sentinel = Buffer.from("P33A_DEAD_SENTINEL_STRING_DO_NOT_EMIT", "utf8");
if (rawBytes.includes(sentinel)) {
  console.error("FAIL: dead sentinel string survived in raw.wasm (built-in DCE failed for no-main library)");
  process.exit(1);
}

for (const rtPath of rtPaths) {
  const rtLabel = path.basename(rtPath);
  const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
  const rt = createPionRuntime({});
  const { instance } = await WebAssembly.instantiate(rawBytes, rt.imports);
  rt.bindExports(instance.exports);
  const c = instance.exports.web_calc(20);
  const t = instance.exports.web_tag();
  if ((c | 0) !== 67 || (t | 0) !== 3301) {
    console.error("FAIL (" + rtLabel + "): web_app return mismatch: web_calc(20)=" + c + " web_tag()=" + t);
    process.exit(1);
  }
}
console.log("  web_app (no-main library): exports=" + JSON.stringify(fnExports) + " dead_sentinel=ELIMINATED raw=" + rawBytes.length + "B opt=" + optBytes.length + "B (Node+Web OK)");
' "$WL_RAW" "$WL_OPT" "$PION_WASM_RT" "$PION_WASM_RT_WEB"

echo "=== P29-C [10/10] mem2reg Stack-Slot Promotion + Dead Zero-Init + Const Copy Inlining Regression ==="
cat > "$TMP_DIR/mem2reg_pure.pion" <<'EOF'
pub extern "C" fn clamp_u8(x : Double) -> Int {
  let mut v = x * 255.0 + 0.5
  if v < 0.0 {
    v = 0.0
  } else if v > 255.0 {
    v = 255.0
  }
  v.to_int()
}

pub extern "C" fn signed_loop(n : Int, seed : Int) -> Int64 {
  let mut acc : Int64 = 0L
  let mut i = 0
  let mut neg = -seed
  while i < n {
    let step : Int = if i % 2 == 0 { neg + i } else { i * 3 - 7 }
    acc = acc + step.to_int64()
    neg = neg + 1
    i = i + 1
  }
  acc
}
EOF
M2R_PURE_RAW="$TMP_DIR/mem2reg_pure_raw.wasm"
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 -o "$M2R_PURE_RAW" "$TMP_DIR/mem2reg_pure.pion"

cat > "$TMP_DIR/mem2reg_mix.pion" <<'EOF'
struct Pair {
  a : Int
  b : Float
}

fn make_mul(k : Int) -> (Int) -> Int {
  let bias = k * 2
  fn(x : Int) -> Int { x * k + bias }
}

pub fn main(world : World) -> Int {
  // 1. Float local (storel + loads mixed-type slot -> safely stays on shadow stack)
  let mut f : Float = 1.25f
  let mut i = 0
  while i < 4 {
    f = f + 0.5f
    i = i + 1
  }
  // f = 3.25f -> to_bits = 0x40500000
  let fbits = f.to_bits()

  // 2. Signed Int -> Int64 extension + loop mutation of promoted locals
  let mut acc : Int64 = 0L
  let mut j = -5
  while j < 5 {
    let v : Int = j * 3 - 2
    acc = acc + v.to_int64()
    j = j + 1
  }
  // sum_{j=-5..4} (3*j - 2) = 3*(-5) - 20 = -35

  // 3. Struct + Array + Closure mixed with promoted locals
  let arr : Array[Pair] = Array::new()
  arr.push(Pair::{ a: 10, b: f })
  arr.push(Pair::{ a: 20, b: 2.5f })
  let mul = make_mul(3)
  let total = mul(arr[0].a) + arr[1].a + (arr[0].b + arr[1].b).to_int()
  // mul(10)=36, +20=56, +(3.25+2.5=5.75).to_int()=5 => 61

  io_println(world, fbits.to_string() + ":" + acc.to_string() + ":" + total.to_string())
  0
}
EOF
M2R_MIX_RAW="$TMP_DIR/mem2reg_mix_raw.wasm"
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 -o "$M2R_MIX_RAW" "$TMP_DIR/mem2reg_mix.pion"

node --input-type=module -e '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const purePath = process.argv[1];
const mixPath = process.argv[2];
const rtPaths = [process.argv[3], process.argv[4]];

const pureBytes = fs.readFileSync(purePath);
const mixBytes = fs.readFileSync(mixPath);
if (!WebAssembly.validate(pureBytes)) {
  console.error("FAIL: mem2reg_pure_raw.wasm failed WebAssembly.validate()");
  process.exit(1);
}
if (!WebAssembly.validate(mixBytes)) {
  console.error("FAIL: mem2reg_mix_raw.wasm failed WebAssembly.validate()");
  process.exit(1);
}

// Parse Code Section (id=10) of pureBytes and assert ZERO shadow-stack prologue `global.get 0` (0x23 0x00)
let off = 8;
let codeSec = null;
while (off < pureBytes.length) {
  const id = pureBytes[off++];
  let sz = 0, shift = 0;
  while (true) {
    const b = pureBytes[off++];
    sz |= (b & 0x7f) << shift;
    if ((b & 0x80) === 0) break;
    shift += 7;
  }
  if (id === 10) {
    codeSec = pureBytes.subarray(off, off + sz);
    break;
  }
  off += sz;
}
if (!codeSec) {
  console.error("FAIL: Code section not found in mem2reg_pure_raw.wasm");
  process.exit(1);
}
const hasGlobalGet0 = codeSec.includes(Buffer.from([0x23, 0x00]));
if (hasGlobalGet0) {
  console.error("FAIL: mem2reg_pure_raw.wasm still emits shadow-stack global.get 0 (0x23 0x00)!");
  process.exit(1);
}

for (const rtPath of rtPaths) {
  const rtLabel = path.basename(rtPath);
  const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

  // Test pure promoted module
  const rt1 = createPionRuntime({});
  const { instance: inst1 } = await WebAssembly.instantiate(pureBytes, rt1.imports);
  rt1.bindExports(inst1.exports);
  const c0 = inst1.exports.clamp_u8(-0.2);
  const c1 = inst1.exports.clamp_u8(0.5);
  const c2 = inst1.exports.clamp_u8(1.5);
  const sl = inst1.exports.signed_loop(10, 5);
  // i=0,2,4,6,8: neg=-5,-3,-1,1,3 -> neg+i = -5,-1,3,7,11 -> sum=15
  // i=1,3,5,7,9: i*3-7 = -4,2,8,14,20 -> sum=40 => total=55n
  if ((c0 | 0) !== 0 || (c1 | 0) !== 128 || (c2 | 0) !== 255 || sl !== 55n) {
    console.error("FAIL (" + rtLabel + "): mem2reg_pure mismatch:", { c0, c1, c2, sl });
    process.exit(1);
  }

  // Test mixed Float + signed Int64 + Struct/Array/Closure module
  const lines = [];
  const rt2 = createPionRuntime({
    print: (s) => lines.push(s),
    println: (s) => lines.push(s + "\n"),
  });
  const { instance: inst2 } = await WebAssembly.instantiate(mixBytes, rt2.imports);
  rt2.bindExports(inst2.exports);
  const rc = inst2.exports.main(0, 0n);
  const out = lines.join("").trim();
  if ((rc | 0) !== 0 || out !== "1078984704:-35:61") {
    console.error("FAIL (" + rtLabel + "): mem2reg_mix mismatch: rc=" + rc + " out=" + JSON.stringify(out));
    process.exit(1);
  }
}
console.log("  mem2reg (pure+mix): zero_shadow_stack=OK pure_raw=" + pureBytes.length + "B mix_raw=" + mixBytes.length + "B (Node+Web OK)");
' "$M2R_PURE_RAW" "$M2R_MIX_RAW" "$PION_WASM_RT" "$PION_WASM_RT_WEB"

echo "=== P29-C [11/11] Pure-Wasm In-Memory Slab (<=512B) + Mixed Wasm/JS Alloc-Free & Tree Recycling ==="
cat > "$TMP_DIR/slab_mix.pion" <<'EOF'
enum Tree {
  Leaf
  Node(Tree, Tree)
}

fn make_tree(d : Int) -> Tree {
  if d == 0 {
    Tree::Leaf
  } else {
    Tree::Node(make_tree(d - 1), make_tree(d - 1))
  }
}

fn check_tree(t : Tree) -> Int {
  match t {
    Tree::Leaf => 1
    Tree::Node(l, r) => 1 + check_tree(l) + check_tree(r)
  }
}

pub fn main(world : World) -> Int {
  let mut total = 0
  let mut i = 0
  while i < 80 {
    let t = make_tree(10)
    total = total + check_tree(t)
    // Mix Wasm-allocated structs/closures with JS-allocated strings & maps
    let s = "iter:" + i.to_string()
    if i % 10 == 0 {
      total = total + s.length()
    }
    i = i + 1
  }
  io_println(world, total.to_string())
  0
}
EOF
SLAB_WASM="$TMP_DIR/slab_mix.wasm"
"$PIONC" build --release --target wasm32 -o "$SLAB_WASM" "$TMP_DIR/slab_mix.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + rtLabel + "): slab_mix.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

if (!instance.exports.__pion_slab_ctl) {
  console.error("FAIL (" + rtLabel + "): missing __pion_slab_ctl export");
  process.exit(1);
}

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
// 80 * (2^11 - 1 = 2047) = 163760; i=0 -> len("iter:0")=6, i=10..70 (7 times) -> len=7 => 6+49=55 => 163815
if ((rc | 0) !== 0 || out !== "163815") {
  console.error("FAIL (" + rtLabel + "): slab_mix mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const memBytes = instance.exports.memory.buffer.byteLength;
const limitBytes = 4 * 1024 * 1024;
if (memBytes > limitBytes) {
  console.error("FAIL (" + rtLabel + "): slab_mix linear memory leaked:", memBytes, ">", limitBytes);
  process.exit(1);
}

// Cross-boundary check: JS pion_alloc_uninit + pion_rc_dec on small slab classes
const { pion_alloc_uninit, pion_rc_dec } = rt.imports.pion_rt;
const p1 = pion_alloc_uninit(16, 4, 0n);
const p2 = pion_alloc_uninit(16, 4, 0n);
pion_rc_dec(p1);
const p3 = pion_alloc_uninit(16, 4, 0n);
if (p3 !== p1) {
  console.error("FAIL (" + rtLabel + "): expected slab freelist reuse p3 === p1:", p3, "!==", p1);
  process.exit(1);
}
pion_rc_dec(p3);
pion_rc_dec(p2);

console.log("  slab_mix (" + rtLabel + "): out=" + out + " mem=" + (memBytes / (1024 * 1024)).toFixed(2) + "MiB (<=4MiB) slab_reuse=OK");
' "$SLAB_WASM" @RT@
flush_each_rt
) > "$TMP_DIR/seg1.log" 2>&1 &
SEG_PIDS="$SEG_PIDS $!"

(
EACH_RT_BATCH="$TMP_DIR/erb2"; _ERB_N=0; mkdir -p "$EACH_RT_BATCH"
echo "=== P29-C [12/12] Pure-Wasm String & HashMap Hot Paths (INT64_MIN, str_eq, concat_n, Map grow + RC) ==="
cat > "$TMP_DIR/str_map_fast.pion" <<'EOF'
fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

pub fn main(world : World) -> Int {
  // 1. pion_int_to_str: 0, positive, negative, INT64_MIN, INT64_MAX
  let i64_min : Int64 = -9223372036854775807L - 1L
  let i64_max : Int64 = 9223372036854775807L
  must((0L).to_string() == "0", "0L")
  must((-1L).to_string() == "-1", "-1L")
  must((42L).to_string() == "42", "42L")
  must(i64_min.to_string() == "-9223372036854775808", "INT64_MIN")
  must(i64_max.to_string() == "9223372036854775807", "INT64_MAX")

  // 2. pion_str_eq: empty, short, 8B-aligned, long, mismatch
  must("" == "", "empty eq")
  must(("" + "x") == "x", "empty concat eq")
  must("a" != "b", "short ne")
  must("12345678" == "12345678", "8B eq")
  must("12345678" != "12345679", "8B ne")
  must("abcdefghijklmnop123" == "abcdefghijklmnop123", "long eq")
  must("abcdefghijklmnop123" != "abcdefghijklmnop124", "long tail ne")

  // 3. pion_str_concat + pion_str_concat_n
  let c2 = "hello" + "_world"
  let c4 = "k_" + (123).to_string() + "_" + (-45).to_string()
  must(c2 == "hello_world", "concat2")
  must(c4 == "k_123_-45", "concat4")

  // 4. Map[String, Int] across multiple mapGrow resizes
  let msi : Map[String, Int] = Map::new()
  let mut i = 0
  while i < 400 {
    let k = "key_" + i.to_string() + "_" + (i * 7).to_string()
    msi.set(k, i * 3 + 1)
    i = i + 1
  }
  // Overwrite subset
  let mut j = 0
  while j < 100 {
    let k = "key_" + j.to_string() + "_" + (j * 7).to_string()
    msi.set(k, j * 5 + 2)
    j = j + 1
  }
  let mut sum_si = 0
  let mut q = 0
  while q < 400 {
    let k = "key_" + q.to_string() + "_" + (q * 7).to_string()
    must(msi.contains(k), "msi contains")
    match msi.get(k) {
      Some(v) => { sum_si = sum_si + v }
      None => { must(false, "msi missing") }
    }
    must(!msi.contains("nope_" + q.to_string()), "msi miss")
    q = q + 1
  }
  msi.remove("key_10_70")
  must(!msi.contains("key_10_70") && msi.length() == 399, "msi remove")

  // 5. Map[String, String] (val_is_obj=1) with repeated overwrites, self-assignment + clear (RC leak check)
  let mss : Map[String, String] = Map::new()
  mss.set("a", "self_" + (99).to_string())
  match mss.get("a") {
    Some(same_v) => { mss.set("a", same_v) }
    None => { must(false, "mss self missing") }
  }
  must(mss["a"] == "self_99", "mss self-assign")
  mss.remove("a")
  let mut r = 0
  while r < 200 {
    let k = "s_" + (r % 32).to_string()
    let v = "val_" + r.to_string() + "_" + (r * 13).to_string()
    mss.set(k, v)
    r = r + 1
  }
  must(mss.length() == 32, "mss len")
  must(mss["s_0"] == "val_192_2496", "mss overwrite")
  mss.clear()

  // 6. Map[Int, String] (key_is_int=1) across mapGrow + negative keys + remove
  let mis : Map[Int, String] = Map::new()
  let mut t = -150
  while t < 150 {
    mis.set(t, "n" + t.to_string())
    t = t + 1
  }
  must(mis.length() == 300, "mis len")
  must(mis[-150] == "n-150" && mis[0] == "n0" && mis[149] == "n149", "mis get")
  mis.remove(0)
  must(!mis.contains(0) && mis.length() == 299, "mis remove")

  io_println(world, sum_si.to_string() + ":" + c4)
  0
}
EOF
STR_MAP_WASM="$TMP_DIR/str_map_fast.wasm"
STR_MAP_DEV_WASM="$TMP_DIR/str_map_fast_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$STR_MAP_WASM" "$TMP_DIR/str_map_fast.pion"
"$PIONC" build --target wasm32 -o "$STR_MAP_DEV_WASM" "$TMP_DIR/str_map_fast.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): str_map_fast.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
// sum_{0..99}(5j+2) = 5*4950+200 = 24950; sum_{100..399}(3q+1) = 3*(79800-4950)+300 = 224850 => 249800
if ((rc | 0) !== 0 || out !== "249800:k_123_-45") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): str_map_fast mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const memBytes = instance.exports.memory.buffer.byteLength;
if (memBytes > 4 * 1024 * 1024) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): str_map_fast linear memory leaked:", memBytes);
  process.exit(1);
}
console.log("  str_map_fast (" + mode + "/" + rtLabel + "): out=" + out + " mem=" + (memBytes / (1024 * 1024)).toFixed(2) + "MiB OK");
' "$STR_MAP_WASM" @RT@ "release" -- "$STR_MAP_DEV_WASM" @RT@ "dev"

echo "=== P29-C [13/13] Pure-Wasm Array / StringBuilder / String::slice+cmp+affix / Ptr Hot Paths ==="
cat > "$TMP_DIR/arr_sb_ptr_fast.pion" <<'EOF'
fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

pub fn main(world : World) -> Int {
  // 1. Array::new (cap=0, small slab cap<=60, large cap>60), push, pop, set (incl. self-assign & grow)
  let a0 : Array[Int] = Array::new()
  must(a0.length() == 0, "a0 len")
  let mut i = 0
  while i < 120 {
    a0.push(i * 3 + 1)
    i = i + 1
  }
  must(a0.length() == 120 && a0[0] == 1 && a0[119] == 358, "a0 grow")
  a0[10] = 999
  must(a0[10] == 999, "a0 set")
  match a0.pop() {
    Some(popped) => must(popped == 358 && a0.length() == 119, "a0 pop")
    None => must(false, "a0 pop none")
  }

  let a_small : Array[Int] = Array::make(12, 7)
  must(a_small.length() == 12 && a_small[0] == 7 && a_small[11] == 7, "a_small make")
  let a_big : Array[Int] = Array::make(80, 5)
  must(a_big.length() == 80 && a_big[79] == 5, "a_big make")

  // Object Array with self-assignment + repeated overwrite (RC zero leak)
  let ao : Array[String] = Array::new()
  let mut k = 0
  while k < 40 {
    ao.push("item_" + k.to_string())
    k = k + 1
  }
  ao[5] = ao[5]
  must(ao[5] == "item_5", "ao self-assign")
  ao[5] = "replaced_" + (55).to_string()
  must(ao[5] == "replaced_55", "ao overwrite")
  match ao.pop() {
    Some(pstr) => must(pstr == "item_39" && ao.length() == 39, "ao pop")
    None => must(false, "ao pop none")
  }

  // 2. StringBuilder: ASCII + CJK UTF-8 + long grow + reset + to_string
  let sb = StringBuilder::new()
  sb.write_string("hi:")
  sb.write_char('A')
  sb.write_char('中')
  sb.write_char('文')
  let mut n = 0
  while n < 40 {
    sb.write_string("0123456789")
    n = n + 1
  }
  let s1 = sb.to_string()
  must(s1.starts_with("hi:A中文0123456789"), "sb starts_with")
  must(s1.ends_with("0123456789"), "sb ends_with")
  must(s1.length() == 3 + 1 + 6 + 400, "sb len")
  sb.reset()
  sb.write_string("ok")
  must(sb.to_string() == "ok", "sb reset")

  // 3. String::slice (normal, boundary, empty) + cmp + starts_with + ends_with
  let base = "abcdef"
  must(base.slice(1, 4) == "bcd", "slice mid")
  must(base.slice(0, 2) == "ab", "slice start")
  must(base.slice(4, 6) == "ef", "slice end")
  must(base.slice(2, 2) == "", "slice empty mid")
  must(base.slice(6, 6) == "", "slice empty end")
  must("abc" < "abd" && "abd" > "abc" && "ab" < "abc" && "abc" <= "abc", "str cmp")
  must(base.starts_with("abc") && !base.starts_with("abd") && base.starts_with(""), "starts_with")
  must(base.ends_with("def") && !base.ends_with("cef") && base.ends_with(""), "ends_with")
  must(!"ab".starts_with("abc") && !"ab".ends_with("abc"), "affix longer")

  // 4. Ptr offset + u8 / i32 / i64 / ptr read/write
  let buf = unsafe { ptr_alloc(64L) }
  let p1 = unsafe { ptr_offset(buf, 8L) }
  unsafe { ptr_write_u8(buf, 0L, 0xAB) }
  unsafe { ptr_write_i32(buf, 4L, -123456) }
  unsafe { ptr_write_i64(p1, 0L, 0x1122334455667788L) }
  unsafe { ptr_write_ptr(buf, 16L, p1) }
  must(unsafe { ptr_read_u8(buf, 0L) } == 0xAB, "ptr u8")
  must(unsafe { ptr_read_i32(buf, 4L) } == -123456, "ptr i32")
  must(unsafe { ptr_read_i64(buf, 8L) } == 0x1122334455667788L, "ptr i64")
  let rp = unsafe { ptr_read_ptr(buf, 16L) }
  must(unsafe { ptr_read_i64(rp, 0L) } == 0x1122334455667788L, "ptr read_ptr")
  unsafe { ptr_free(buf) }

  io_println(world, a0.length().to_string() + ":" + s1.length().to_string() + ":" + base.slice(1, 4))
  0
}
EOF
ASP_REL_WASM="$TMP_DIR/arr_sb_ptr_rel.wasm"
ASP_DEV_WASM="$TMP_DIR/arr_sb_ptr_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$ASP_REL_WASM" "$TMP_DIR/arr_sb_ptr_fast.pion"
"$PIONC" build --target wasm32 -o "$ASP_DEV_WASM" "$TMP_DIR/arr_sb_ptr_fast.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): arr_sb_ptr_fast.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "119:410:bcd") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): arr_sb_ptr_fast mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const memBytes = instance.exports.memory.buffer.byteLength;
if (memBytes > 4 * 1024 * 1024) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): arr_sb_ptr_fast linear memory leaked:", memBytes);
  process.exit(1);
}
console.log("  arr_sb_ptr_fast (" + mode + "/" + rtLabel + "): out=" + out + " mem=" + (memBytes / (1024 * 1024)).toFixed(2) + "MiB OK");
' "$ASP_REL_WASM" @RT@ "release" -- "$ASP_DEV_WASM" @RT@ "dev"

echo "=== P29-C [14/14] Pure-Wasm Bytes / arr.clear + TBytes & Immut-Field Loop BCE Regression ==="
cat > "$TMP_DIR/bytes_clear_fast.pion" <<'EOF'
fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

struct ImgBuf {
  rgba : Bytes
  lut : FixedArray[Int]
}

fn main(world : World) -> Int {
  // 1. Array::clear on Int and String arrays (verify zero RC leak over 500 cycles)
  let ai : Array[Int] = [1, 2, 3, 4]
  ai.clear()
  must(ai.length() == 0, "ai clear len")
  ai.push(42)
  must(ai.length() == 1 && ai[0] == 42, "ai reuse after clear")

  let as_arr : Array[String] = []
  let mut iter = 0
  while iter < 500 {
    let mut k = 0
    while k < 16 {
      as_arr.push("row_" + iter.to_string() + "_" + k.to_string())
      k = k + 1
    }
    must(as_arr.length() == 16, "as_arr len before clear")
    as_arr.clear()
    must(as_arr.length() == 0, "as_arr len after clear")
    iter = iter + 1
  }

  // 2. Bytes::new (0, 16, 496 slab max, 497 & 1024 JS slow path) + zero-init + slice + str conv
  let b0 = Bytes::new(0)
  must(b0.length() == 0, "b0 len")
  let b16 = Bytes::new(16)
  must(b16.length() == 16 && b16[0].to_int() == 0 && b16[15].to_int() == 0, "b16 zero")
  let b496 = Bytes::new(496)
  must(b496.length() == 496 && b496[0].to_int() == 0 && b496[495].to_int() == 0, "b496 slab")
  let mut i = 0
  while i < b496.length() {
    b496[i] = ((i * 13 + 7) & 255).to_byte()
    i = i + 1
  }
  let mut chk496 = 0
  i = 0
  while i < b496.length() {
    chk496 = chk496 + b496[i].to_int()
    i = i + 1
  }
  let b497 = Bytes::new(497)
  must(b497.length() == 497 && b497[496].to_int() == 0, "b497 slow")
  let b1024 = Bytes::new(1024)
  i = 0
  while i < b1024.length() {
    b1024[i] = (i & 255).to_byte()
    i = i + 1
  }
  let sl_mid = b496.slice(10, 26)
  must(sl_mid.length() == 16 && sl_mid[0] == b496[10] && sl_mid[15] == b496[25], "bytes slice mid")
  let sl_neg = b496.slice(-5, 4)
  must(sl_neg.length() == 4 && sl_neg[0] == b496[0] && sl_neg[3] == b496[3], "bytes slice neg")
  let sl_oob = b496.slice(490, 999)
  must(sl_oob.length() == 6 && sl_oob[5] == b496[495], "bytes slice oob")
  let sl_rev = b496.slice(20, 10)
  must(sl_rev.length() == 0, "bytes slice rev")
  let sl_big = b1024.slice(100, 700)
  must(sl_big.length() == 600 && sl_big[0].to_int() == 100 && sl_big[599].to_int() == (699 & 255), "bytes slice big")

  let s_orig = "hello:中文:123"
  let sb_bytes = s_orig.to_bytes()
  must(sb_bytes.length() == s_orig.length(), "str_to_bytes len")
  must(sb_bytes.to_string() == s_orig, "bytes_to_str roundtrip")
  must("".to_bytes().length() == 0 && Bytes::new(0).to_string() == "", "empty bytes/str roundtrip")

  // 3. Immutable struct Bytes + FixedArray field hoisting + BCE
  let img = ImgBuf::{ rgba: Bytes::new(64), lut: FixedArray::make(64, 0) }
  i = 0
  while i < img.rgba.length() {
    img.rgba[i] = ((i * 3 + 1) & 255).to_byte()
    i = i + 1
  }
  i = 0
  while i < img.lut.length() {
    img.lut[i] = i * 2
    i = i + 1
  }
  let mut img_sum = 0
  i = 0
  while i < img.lut.length() {
    img_sum = img_sum + img.lut[i] + img.rgba[i].to_int()
    i = i + 1
  }

  io_println(world, chk496.to_string() + ":" + img_sum.to_string() + ":" + sb_bytes.to_string())
  0
}
EOF
BC_REL_WASM="$TMP_DIR/bytes_clear_rel.wasm"
BC_DEV_WASM="$TMP_DIR/bytes_clear_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$BC_REL_WASM" "$TMP_DIR/bytes_clear_fast.pion"
"$PIONC" build --target wasm32 -o "$BC_DEV_WASM" "$TMP_DIR/bytes_clear_fast.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): bytes_clear_fast.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "62840:10144:hello:中文:123") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): bytes_clear_fast mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const memBytes = instance.exports.memory.buffer.byteLength;
if (memBytes > 4 * 1024 * 1024) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): bytes_clear_fast linear memory leaked:", memBytes);
  process.exit(1);
}
console.log("  bytes_clear_fast (" + mode + "/" + rtLabel + "): out=" + out + " mem=" + (memBytes / (1024 * 1024)).toFixed(2) + "MiB OK");
' "$BC_REL_WASM" @RT@ "release" -- "$BC_DEV_WASM" @RT@ "dev"

echo "=== P29-C [15/15] HOF Closure Inline Specialization + Pure-Wasm strbuf_push_int & Short-Lit Fast Path ==="
cat > "$TMP_DIR/hof_strbuf_fast.pion" <<'EOF'
fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn fold_items(
  items : Array[Int],
  m : (Int) -> Int,
  keep : (Int) -> Bool,
  step : (Int, Int) -> Int,
) -> Int {
  let mut acc = 0
  let len = items.length()
  let mut i = 0
  while i < len {
    let y = m(items[i])
    if keep(y) {
      acc = step(acc, y)
    }
    i = i + 1
  }
  acc
}

fn main(world : World) -> Int {
  let xs : Array[Int] = []
  let mut i = 0
  while i < 100 {
    xs.push(i)
    i = i + 1
  }
  let r = 3
  let total = fold_items(
    xs,
    fn(x : Int) -> Int { x * 2 + r },
    fn(y : Int) -> Bool {
      if y < 10 {
        return false
      }
      y % 3 == 0
    },
    fn(a : Int, y : Int) -> Int { a + y },
  )
  // Verify StringBuilder::write_string(int.to_string()) + 1..8B literal fast path + grow past 32B
  let sb = StringBuilder()
  sb.write_string("v=")
  sb.write_string((0).to_string())
  sb.write_string(",")
  sb.write_string((-42).to_string())
  sb.write_string(",")
  let min64 : Int64 = -9223372036854775807L - 1L
  sb.write_string(min64.to_string())
  sb.write_string(";")
  i = 0
  while i < 20 {
    sb.write_string("item-")
    sb.write_string(i.to_string())
    sb.write_string(";")
    i = i + 1
  }
  let s = sb.to_string()
  must(s.starts_with("v=0,-42,-9223372036854775808;item-0;item-1;"), "sb prefix")
  must(s.ends_with("item-19;"), "sb suffix")
  io_println(world, total.to_string() + ":" + s.length().to_string())
  0
}
EOF
HS_REL_WASM="$TMP_DIR/hof_strbuf_rel.wasm"
HS_DEV_WASM="$TMP_DIR/hof_strbuf_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$HS_REL_WASM" "$TMP_DIR/hof_strbuf_fast.pion"
"$PIONC" build --target wasm32 -o "$HS_DEV_WASM" "$TMP_DIR/hof_strbuf_fast.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): hof_strbuf_fast.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "3456:179") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): hof_strbuf_fast mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
console.log("  hof_strbuf_fast (" + mode + "/" + rtLabel + "): out=" + out + " OK");
' "$HS_REL_WASM" @RT@ "release" -- "$HS_DEV_WASM" @RT@ "dev"

echo "=== P29-C [16/16] Pure-Wasm Container Destructors (Array/Map/Bytes/StrBuf) & String::split Regression ==="
cat > "$TMP_DIR/container_drop_split.pion" <<'EOF'
fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn drop_containers_round(r : Int) -> Int {
  // Nested Array[Array[String]] (both small <=512B slab and large >512B backing buffer)
  let outer : Array[Array[String]] = []
  let mut i = 0
  while i < 8 {
    let inner : Array[String] = []
    let mut j = 0
    while j < 4 {
      inner.push("a_" + r.to_string() + "_" + i.to_string() + "_" + j.to_string())
      j = j + 1
    }
    outer.push(inner)
    i = i + 1
  }
  let big_arr : Array[String] = []
  i = 0
  while i < 80 {
    big_arr.push("b_" + i.to_string())
    i = i + 1
  }

  // Map[String, Array[String]] (small + large)
  let m : Map[String, Array[String]] = Map([])
  i = 0
  while i < 6 {
    let v : Array[String] = ["v0_" + i.to_string(), "v1_" + r.to_string()]
    m.set("k_" + i.to_string(), v)
    i = i + 1
  }

  // Bytes & StringBuilder (small slab + >512B large buffer)
  let bs_small = Bytes::new(64)
  bs_small[0] = (r & 255).to_byte()
  let bs_big = Bytes::new(1024)
  bs_big[1023] = ((r + 1) & 255).to_byte()

  let sb = StringBuilder::new()
  sb.write_string("hdr:")
  i = 0
  while i < 32 {
    sb.write_string("chunk_" + i.to_string() + ";")
    i = i + 1
  }
  let built = sb.to_string()

  outer.length() + big_arr.length() + m.length() + bs_small[0].to_int() + bs_big[1023].to_int() + built.length()
}

fn main(world : World) -> Int {
  // 1. 500 rounds of nested container allocation & drop (assert linear memory <= 4 MiB, zero leak)
  let mut acc = 0
  let mut r = 0
  while r < 500 {
    acc = acc + drop_containers_round(r)
    r = r + 1
  }

  // 2. String::split edge cases (1-byte, multi-byte, empty sep, UTF-8)
  let p1 = ",a,,b,".split(",")
  must(p1.length() == 5, "split ,a,,b, len")
  must(p1[0] == "" && p1[1] == "a" && p1[2] == "" && p1[3] == "b" && p1[4] == "", "split ,a,,b, vals")

  let p2 = "".split(",")
  must(p2.length() == 1 && p2[0] == "", "split empty str")

  let p3 = "abc".split(",")
  must(p3.length() == 1 && p3[0] == "abc", "split no match")

  let p4 = "a::b::::c".split("::")
  must(p4.length() == 4, "split :: len")
  must(p4[0] == "a" && p4[1] == "b" && p4[2] == "" && p4[3] == "c", "split :: vals")

  let p5 = "::".split("::")
  must(p5.length() == 2 && p5[0] == "" && p5[1] == "", "split exact multi-byte")

  let p6 = "h\u{F1}\u{4E2D}\u{1F680}".split("")
  must(p6.length() == 4 && p6[0] == "h" && p6[1] == "\u{F1}" && p6[2] == "\u{4E2D}" && p6[3] == "\u{1F680}", "split empty sep")
  must("".split("").length() == 0, "split empty sep on empty")

  let p7 = "甲、乙、、丙".split("、")
  must(p7.length() == 4, "split utf8 len")
  must(p7[0] == "甲" && p7[1] == "乙" && p7[2] == "" && p7[3] == "丙", "split utf8 vals")

  // Larger 1-byte split (>60 parts -> JS slow arr_new, pure-Wasm 2-pass fill + pure-Wasm array drop)
  let sb_words = StringBuilder::new()
  let mut w = 0
  while w < 100 {
    if w > 0 {
      sb_words.write_string(" ")
    }
    sb_words.write_string("w" + w.to_string())
    w = w + 1
  }
  let words = sb_words.to_string().split(" ")
  must(words.length() == 100 && words[0] == "w0" && words[99] == "w99", "split 100 words")

  io_println(world, acc.to_string() + ":" + p1.length().to_string() + ":" + p4.length().to_string() + ":" + p7.length().to_string() + ":" + words.length().to_string())
  0
}
EOF
CDS_REL_WASM="$TMP_DIR/container_drop_split_rel.wasm"
CDS_DEV_WASM="$TMP_DIR/container_drop_split_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$CDS_REL_WASM" "$TMP_DIR/container_drop_split.pion"
"$PIONC" build --target wasm32 -o "$CDS_DEV_WASM" "$TMP_DIR/container_drop_split.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): container_drop_split.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || !out.endsWith(":5:4:4:100")) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): container_drop_split mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const memBytes = instance.exports.memory.buffer.byteLength;
if (memBytes > 4 * 1024 * 1024) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): container_drop_split linear memory leaked:", memBytes);
  process.exit(1);
}
console.log("  container_drop_split (" + mode + "/" + rtLabel + "): out=" + out + " mem=" + (memBytes / (1024 * 1024)).toFixed(2) + "MiB OK");
' "$CDS_REL_WASM" @RT@ "release" -- "$CDS_DEV_WASM" @RT@ "dev"

echo "[17/18] P38-B Compact 1-Byte Array/FixedArray[Bool|Byte] Regression (release+dev x Node+Web)"
cat > "$TMP_DIR/p38b_compact_u8.pion" <<'EOF'
fn id_arr[T](a : Array[T]) -> Array[T] {
  a
}

fn first_elem[T](a : Array[T]) -> T {
  a[0]
}

pub fn main(world : World) -> Int {
  let n = 10000
  let flags = Array::make(n, true)
  flags[0] = false
  flags[1] = false
  let mut i = 2
  while i * i < n {
    if flags[i] {
      let mut j = i * i
      while j < n {
        flags[j] = false
        j = j + i
      }
    }
    i = i + 1
  }
  let mut primes = 0
  let mut k = 0
  while k < n {
    if flags[k] {
      primes = primes + 1
    }
    k = k + 1
  }

  let bs : Array[Byte] = Array::new()
  let mut m = 0
  while m < 600 {
    bs.push(((m * 37 + 11) & 255).to_byte())
    m = m + 1
  }
  let popped = match bs.pop() {
    Some(v) => v.to_int()
    None => -1
  }
  let bs_cp = bs.copy()
  bs_cp[0] = (254).to_byte()
  let bs_lit : Array[Byte] = [(200).to_byte(), (5).to_byte(), (255).to_byte(), (42).to_byte()]
  bs_lit.reverse()
  let g0 = first_elem(id_arr(bs_lit)).to_int()

  let fb = FixedArray::make(32, false)
  fb.fill(true)
  fb[7] = false
  let fb2 = FixedArray::makei(16, fn(x : Int) -> Bool { x % 3 == 0 })
  let fby = FixedArray::makei(10, fn(x : Int) -> Byte { (x * 20 + 3).to_byte() })
  let fby2 = FixedArray::make(10, (0).to_byte())
  fby.blit_to(fby2, len=5, src_offset=1, dst_offset=2)
  fby.blit_to(fby, len=4, src_offset=0, dst_offset=3)
  let ok_b = if !flags[0] && flags[9973] && bs_cp.contains((254).to_byte()) && !fb[7] && fb2[6] && !fb2[7] { 1 } else { 0 }

  io_println(
    world,
    primes.to_string() + ":" + popped.to_string() + ":" + g0.to_string() + ":" + fby2[2].to_int().to_string() + ":" + fby[6].to_int().to_string() + ":" + ok_b.to_string(),
  )
  0
}
EOF
P38B_REL_WASM="$TMP_DIR/p38b_rel.wasm"
P38B_DEV_WASM="$TMP_DIR/p38b_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P38B_REL_WASM" "$TMP_DIR/p38b_compact_u8.pion"
"$PIONC" build --target wasm32 -o "$P38B_DEV_WASM" "$TMP_DIR/p38b_compact_u8.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p38b_compact_u8.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "1229:158:42:23:63:1") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p38b_compact_u8 mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
console.log("  p38b_compact_u8 (" + mode + "/" + rtLabel + "): out=" + out + " OK");
' "$P38B_REL_WASM" @RT@ "release" -- "$P38B_DEV_WASM" @RT@ "dev"

echo "[18/18] P38-C Flat POD Struct Arrays & HOF Fusion Regression (release+dev x Node+Web)"
cat > "$TMP_DIR/flat_pod_arr.pion" <<'EOF'
#derive(Eq)
val struct Pt2 { x : Int64, y : Int64 }
val struct Vec3 { x : Double, y : Double, z : Double }
val struct Rect4 { x : Int, y : Int, w : Int, h : Int }
struct MutBody { mut x : Int, mut y : Int }
val struct Named { id : Int, label : String }

fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn esc_pt(a : Array[Pt2], i : Int) -> Pt2 { a[i] }

fn map_pts(pts : Array[Pt2], f : (Pt2) -> Pt2) -> Array[Pt2] {
  let len = pts.length()
  let out : Array[Pt2] = Array::with_capacity(len)
  let mut i = 0
  while i < len {
    out.push(f(pts[i]))
    i = i + 1
  }
  out
}

pub fn main(world : World) -> Int {
  let pts : Array[Pt2] = Array::new()
  let mut i = 0
  while i < 100 {
    pts.push(Pt2::{ x: i.to_int64(), y: (i * 3).to_int64() })
    i = i + 1
  }
  let mapped = map_pts(pts, fn(p : Pt2) -> Pt2 { Pt2::{ x: p.x + 1L, y: p.y + 2L } })
  must(mapped[0].x == 1L && mapped[99].y == 299L, "pt2 hof map")
  let cp = pts.copy()
  cp.reverse()
  must(cp[0].x == 99L && cp[99].x == 0L, "pt2 reverse")
  let popped = match cp.pop() {
    Some(p) => p.x + p.y
    None => -1L
  }
  must(popped == 0L && cp.length() == 99, "pt2 pop")
  let e = esc_pt(pts, 42)
  must(e.x == 42L && e.y == 126L, "pt2 escape")
  must(pts.contains(Pt2::{ x: 50L, y: 150L }), "pt2 contains")
  pts[10] = Pt2::{ x: 1000L, y: 2000L }
  let mut s2 = 0L
  i = 0
  while i < pts.length() {
    let p = pts[i]
    s2 = s2 + p.x + p.y
    i = i + 1
  }

  let v3 = FixedArray::makei(8, fn(k : Int) -> Vec3 {
    Vec3::{ x: k.to_double(), y: (k * 2).to_double(), z: (k * 4).to_double() }
  })
  let v3b = FixedArray::make(8, Vec3::{ x: 0.0, y: 0.0, z: 0.0 })
  v3.blit_to(v3b, len=4, src_offset=3, dst_offset=2)
  must(v3b[2].x.to_int() == 3 && v3b[5].z.to_int() == 24, "vec3 blit")
  v3b.fill(Vec3::{ x: 1.0, y: 2.0, z: 3.0 })
  let s3 = (v3b[0].x + v3b[7].z).to_int()

  let r4 : Array[Rect4] = Array::new()
  i = 0
  while i < 16 {
    r4.push(Rect4::{ x: i, y: i + 1, w: i + 2, h: i + 3 })
    i = i + 1
  }
  r4.reverse()
  let s4 = r4[0].x + r4[0].h + r4[15].h

  let mb : Array[MutBody] = [MutBody::{ x: 5, y: 6 }]
  let m0 = mb[0]
  m0.x = 77
  must(mb[0].x == 77, "mut alias")
  let nm : Array[Named] = [Named::{ id: 1, label: "ok" }]
  nm.push(Named::{ id: 2, label: "go" })
  nm.reverse()
  io_println(world, s2.to_string() + ":" + s3.to_string() + ":" + s4.to_string() + ":" + mb[0].x.to_string() + ":" + nm[0].label)
  0
}
EOF
FP_REL_WASM="$TMP_DIR/flat_pod_rel.wasm"
FP_DEV_WASM="$TMP_DIR/flat_pod_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$FP_REL_WASM" "$TMP_DIR/flat_pod_arr.pion"
"$PIONC" build --target wasm32 -o "$FP_DEV_WASM" "$TMP_DIR/flat_pod_arr.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): flat_pod_arr.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "22760:4:36:77:go") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): flat_pod_arr mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const memBytes = instance.exports.memory.buffer.byteLength;
if (memBytes > 4 * 1024 * 1024) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): flat_pod_arr linear memory leaked:", memBytes);
  process.exit(1);
}
console.log("  flat_pod_arr (" + mode + "/" + rtLabel + "): out=" + out + " mem=" + (memBytes / (1024 * 1024)).toFixed(2) + "MiB OK");
' "$FP_REL_WASM" @RT@ "release" -- "$FP_DEV_WASM" @RT@ "dev"

echo "[19/19] Web Runtime Single-Threaded Concurrency Primitives Regression (release+dev x Node+Web)"
cat > "$TMP_DIR/web_concurrency.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let mx : Mutex[Int] = Mutex::new(10)
  let v0 = mx.lock()
  mx.set(v0 + 5)
  mx.unlock()
  let v1 = mx.lock()
  mx.unlock()

  let smx : Mutex[String] = Mutex::new("init")
  let s0 = smx.lock()
  smx.set(s0 + "_ok")
  smx.unlock()
  let s1 = smx.lock()
  smx.unlock()

  let at = AtomicInt::new(1)
  at.store(10)
  let prev = at.fetch_add(7)
  let cur = at.load()

  let ch : Channel[String] = Channel::new(4)
  scope(world, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let _ = ch.send("alpha")
      let _ = ch.send("beta")
    })
  })
  let r1 = match ch.recv() {
    Some(s) => s
    None => "none"
  }
  let r2 = match ch.recv() {
    Some(s) => s
    None => "none"
  }
  ch.close()
  let closed_send = if ch.send("gamma") { 1 } else { 0 }
  let r3 = match ch.recv() {
    Some(s) => s
    None => "empty"
  }

  io_println(world, v1.to_string() + ":" + s1 + ":" + prev.to_string() + ":" + cur.to_string() + ":" + r1 + ":" + r2 + ":" + closed_send.to_string() + ":" + r3)
  0
}
EOF
WC_REL_WASM="$TMP_DIR/web_concurrency_rel.wasm"
WC_DEV_WASM="$TMP_DIR/web_concurrency_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$WC_REL_WASM" "$TMP_DIR/web_concurrency.pion"
"$PIONC" build --target wasm32 -o "$WC_DEV_WASM" "$TMP_DIR/web_concurrency.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): web_concurrency.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "15:init_ok:10:17:alpha:beta:0:empty") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): web_concurrency mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
console.log("  web_concurrency (" + mode + "/" + rtLabel + "): out=" + out + " OK");
' "$WC_REL_WASM" @RT@ "release" -- "$WC_DEV_WASM" @RT@ "dev"

echo "[20/20] P41-A flat RC struct arrays (release + dev x Node + Web, leaked=0)"
cat > "$TMP_DIR/flat_rc_arr.pion" <<'EOF'
val struct Pair {
  key : String
  nums : ImmArray[Int]
}

val struct Rec {
  id : Int64
  name : String
  active : Bool
  score : Int64
  tags : ImmArray[String]
}

pub fn main(world : World) -> Int {
  let mut checksum : Int64 = 0L
  let mut round = 0
  while round < 300 {
    let ps : Array[Pair] = Array::with_capacity(4)
    ps.push(Pair::{ key: "a" + round.to_string(), nums: [1, 2] })
    ps.push(Pair::{ key: "b" + round.to_string(), nums: [3, 4, 5] })
    ps[0] = ps[0]
    ps[1] = Pair::{ key: ps[1].key + "x", nums: [9] }
    let cp = ps.copy()
    cp.reverse()
    let pop_len = match cp.pop() {
      Some(v) => v.key.length().to_int64() + v.nums.length().to_int64()
      None => 0L
    }
    cp.clear()
    let rs : Array[Rec] = Array::with_capacity(2)
    rs.push(Rec::{ id: round.to_int64(), name: "u" + round.to_string(), active: round % 2 == 0, score: 10L, tags: ["t0", "t1"] })
    let r = rs[0]
    checksum = checksum + pop_len + r.score + r.tags.length().to_int64()
    round = round + 1
  }
  io_println(world, checksum.to_string())
  0
}
EOF
FRC_REL_WASM="$TMP_DIR/flat_rc_arr_rel.wasm"
FRC_DEV_WASM="$TMP_DIR/flat_rc_arr_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$FRC_REL_WASM" "$TMP_DIR/flat_rc_arr.pion"
"$PIONC" build --target wasm32 -o "$FRC_DEV_WASM" "$TMP_DIR/flat_rc_arr.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): flat_rc_arr.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
const memBytes = instance.exports.memory.buffer.byteLength;
if ((rc | 0) !== 0 || out !== "5290") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): flat_rc_arr mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
if (memBytes > 4 * 1024 * 1024) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): flat_rc_arr linear memory leaked:", memBytes);
  process.exit(1);
}
console.log("  flat_rc_arr (" + mode + "/" + rtLabel + "): out=" + out + " mem=" + memBytes + "B OK");
' "$FRC_REL_WASM" @RT@ "release" -- "$FRC_DEV_WASM" @RT@ "dev"
flush_each_rt
) > "$TMP_DIR/seg2.log" 2>&1 &
SEG_PIDS="$SEG_PIDS $!"

(
EACH_RT_BATCH="$TMP_DIR/erb3"; _ERB_N=0; mkdir -p "$EACH_RT_BATCH"
echo "[21/21] P42-C Wasm32 memarg.offset + jnz NaN/int cmp + const div/rem strength reduction (release+dev x Node+Web)"
cat > "$TMP_DIR/p42c_wasm_opts.pion" <<'EOF'
struct Box4 {
  mut a : Int
  mut b : Int64
  mut c : Double
  mut d : Int
}

fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn ref_div32(x : Int, d : Int) -> Int {
  let dd = d
  x / dd
}

fn ref_rem32(x : Int, d : Int) -> Int {
  let dd = d
  x % dd
}

fn ref_div64(x : Int64, d : Int64) -> Int64 {
  let dd = d
  x / dd
}

fn ref_rem64(x : Int64, d : Int64) -> Int64 {
  let dd = d
  x % dd
}

fn check_i32_divrem(x : Int) -> Unit {
  must(x / 2 == ref_div32(x, 2) && x % 2 == ref_rem32(x, 2), "i32 /2")
  must(x / 3 == ref_div32(x, 3) && x % 3 == ref_rem32(x, 3), "i32 /3")
  must(x / 4 == ref_div32(x, 4) && x % 4 == ref_rem32(x, 4), "i32 /4")
  must(x / 5 == ref_div32(x, 5) && x % 5 == ref_rem32(x, 5), "i32 /5")
  must(x / 7 == ref_div32(x, 7) && x % 7 == ref_rem32(x, 7), "i32 /7")
  must(x / 8 == ref_div32(x, 8) && x % 8 == ref_rem32(x, 8), "i32 /8")
  must(x / 10 == ref_div32(x, 10) && x % 10 == ref_rem32(x, 10), "i32 /10")
  must(x / 1000 == ref_div32(x, 1000) && x % 1000 == ref_rem32(x, 1000), "i32 /1000")
  must(x / 100003 == ref_div32(x, 100003) && x % 100003 == ref_rem32(x, 100003), "i32 /100003")
  must(x / 1000003 == ref_div32(x, 1000003) && x % 1000003 == ref_rem32(x, 1000003), "i32 /1000003")
}

fn check_i64_divrem(x : Int64) -> Unit {
  must(x / 2L == ref_div64(x, 2L) && x % 2L == ref_rem64(x, 2L), "i64 /2")
  must(x / 4L == ref_div64(x, 4L) && x % 4L == ref_rem64(x, 4L), "i64 /4")
  must(x / 8L == ref_div64(x, 8L) && x % 8L == ref_rem64(x, 8L), "i64 /8")
  must(x / 1024L == ref_div64(x, 1024L) && x % 1024L == ref_rem64(x, 1024L), "i64 /1024")
}

pub fn main(world : World) -> Int {
  // 1. Struct & Array memarg.offset read/write
  let bx = Box4::{ a: 11, b: 222L, c: 3.5, d: 44 }
  bx.a = bx.a + 1
  bx.b = bx.b + 10L
  bx.c = bx.c + 0.5
  bx.d = bx.d + 2
  must(bx.a == 12 && bx.b == 232L && bx.c == 4.0 && bx.d == 46, "struct offset")

  let arr : Array[Int] = [10, 20, 30, 40]
  arr[2] = arr[1] + arr[3]
  must(arr.length() == 4 && arr[2] == 60, "arr offset")

  // 2. jnz integer comparison + float NaN comparison semantics
  let zero_d : Double = 0.0
  let nan_d : Double = zero_d / zero_d
  let mut nan_flags = 0
  if nan_d < 1.0 { nan_flags = nan_flags + 1 }
  if nan_d > 1.0 { nan_flags = nan_flags + 2 }
  if nan_d <= 1.0 { nan_flags = nan_flags + 4 }
  if nan_d >= 1.0 { nan_flags = nan_flags + 8 }
  if nan_d == nan_d { nan_flags = nan_flags + 16 }
  if nan_d != nan_d { nan_flags = nan_flags + 32 }
  if !(nan_d < 1.0) { nan_flags = nan_flags + 64 }
  must(nan_flags == 96, "nan jnz")

  // 3. Signed i32 constant div/rem boundaries (incl. INT32_MIN / INT32_MAX)
  let imin32 : Int = -2147483647 - 1
  let imax32 : Int = 2147483647
  let cases32 : Array[Int] = [
    0, 1, -1, 2, -2, 3, -3, 4, -4, 5, -5, 6, -6, 7, -7, 8, -8, 9, -9, 10, -10, 11, -11,
    999, 1000, 1001, -999, -1000, -1001,
    100002, 100003, 100004, -100002, -100003, -100004,
    1000002, 1000003, 1000004, -1000002, -1000003, -1000004,
    imax32, imax32 - 1, imin32, imin32 + 1
  ]
  let mut i = 0
  while i < cases32.length() {
    check_i32_divrem(cases32[i])
    i = i + 1
  }

  // 4. Signed i64 power-of-2 div/rem boundaries (incl. INT64_MIN / INT64_MAX)
  let imin64 : Int64 = -9223372036854775807L - 1L
  let imax64 : Int64 = 9223372036854775807L
  let cases64 : Array[Int64] = [0L, 1L, -1L, 2L, -2L, 3L, -3L, 7L, -7L, 8L, -8L, 1023L, -1023L, 1024L, -1024L, imax64, imin64]
  i = 0
  while i < cases64.length() {
    check_i64_divrem(cases64[i])
    i = i + 1
  }

  // 5. Unsigned udiv/urem power-of-2
  let u32 : UInt = 0xFFFF_FFFDU
  must(u32 / 8U == 0x1FFF_FFFFU && u32 % 8U == 5U, "u32 pow2")
  let u64 : UInt64 = 0xFFFF_FFFF_FFFF_FFFDUL
  must(u64 / 16UL == 0x0FFF_FFFF_FFFF_FFFFUL && u64 % 16UL == 13UL, "u64 pow2")

  io_println(world, "p42c_wasm_opts ok:" + bx.b.to_string() + ":" + arr[2].to_string() + ":" + nan_flags.to_string())
  0
}
EOF
P42C_REL_WASM="$TMP_DIR/p42c_opts_rel.wasm"
P42C_DEV_WASM="$TMP_DIR/p42c_opts_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P42C_REL_WASM" "$TMP_DIR/p42c_wasm_opts.pion"
"$PIONC" build --target wasm32 -o "$P42C_DEV_WASM" "$TMP_DIR/p42c_wasm_opts.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p42c_wasm_opts.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "p42c_wasm_opts ok:232:60:96") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p42c_wasm_opts mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
console.log("  p42c_wasm_opts (" + mode + "/" + rtLabel + "): out=" + out + " OK");
' "$P42C_REL_WASM" @RT@ "release" -- "$P42C_DEV_WASM" @RT@ "dev"

echo "=== P44-A: Inline FLAG_SLAB Free + Recursive drop_fn + Container Mix + >512B Fallback (Node + Web leaked=0) ==="
cat > "$TMP_DIR/p44a_slab_inline_free.pion" <<'EOF'
enum Tree {
  Leaf(Int)
  Branch(Tree, Tree, String)
}

struct Holder {
  tag : String
  tree : Tree
  nums : Array[Int]
}

fn build_tree(depth : Int, seed : Int) -> Tree {
  if depth <= 0 {
    Tree::Leaf(seed)
  } else {
    let l = build_tree(depth - 1, seed + 1)
    let r = build_tree(depth - 1, seed + 2)
    Tree::Branch(l, r, "n" + seed.to_string())
  }
}

fn sum_tree(t : Tree) -> Int {
  match t {
    Tree::Leaf(v) => v
    Tree::Branch(l, r, s) => sum_tree(l) + sum_tree(r) + s.length()
  }
}

pub fn main(world : World) -> Int {
  let mut acc = 0
  // 1. High-volume alloc/free/reuse of TAG_STRING, TAG_STRUCT, TAG_ENUM (with recursive drop_fn)
  let mut i = 0
  while i < 60 {
    let t = build_tree(8, i)
    let h = Holder::{ tag: "h:" + i.to_string(), tree: t, nums: [i, i + 1, i + 2, i + 3] }
    acc = acc + sum_tree(h.tree) + h.tag.length() + h.nums[3]
    i = i + 1
  }

  // 2. Container mix (Array[String] + Map[String, Holder]) exercising slab + container drop
  let m : Map[String, Holder] = Map::new()
  let arr : Array[String] = []
  let mut j = 0
  while j < 40 {
    let k = "k_" + j.to_string()
    arr.push(k)
    m.set(k, Holder::{ tag: k, tree: build_tree(4, j), nums: [j, j * 2] })
    j = j + 1
  }
  acc = acc + m.length() + arr.length()

  // 3. Large >512B String & Array objects falling back to JS slow path
  let mut k = 0
  while k < 30 {
    let sb = StringBuilder()
    let mut c = 0
    while c < 120 {
      sb.write_string("0123456789")
      c = c + 1
    }
    let big_s = sb.to_string() // 1200B (>512B)
    let big_a : Array[Int] = Array::make(256, k) // 2048B (>512B)
    acc = acc + big_s.length() + big_a[0]
    k = k + 1
  }

  io_println(world, "p44a_slab_ok:" + acc.to_string())
  0
}
EOF
P44A_REL_WASM="$TMP_DIR/p44a_slab_rel.wasm"
P44A_DEV_WASM="$TMP_DIR/p44a_slab_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P44A_REL_WASM" "$TMP_DIR/p44a_slab_inline_free.pion"
"$PIONC" build --target wasm32 -o "$P44A_DEV_WASM" "$TMP_DIR/p44a_slab_inline_free.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p44a_slab failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || !out.startsWith("p44a_slab_ok:")) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p44a_slab bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const memBytes = instance.exports.memory.buffer.byteLength;
if (memBytes > 4 * 1024 * 1024) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p44a_slab memory grew too large:", memBytes);
  process.exit(1);
}
// Walk linear memory heap from heap_base to heap_ptr and verify 0 leaked non-immortal blocks
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb;
let leaked = 0;
let freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz, "hp=", hp);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    // Check FLAG_IMMORTAL (2) at hdr+14 (cur+22) if block holds a PionHeader
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p44a_slab leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p44a_slab (" + mode + "/" + rtLabel + "): " + out + " mem=" + (memBytes / (1024 * 1024)).toFixed(2) + "MiB freed=" + freed + " leaked=0 OK");
' "$P44A_REL_WASM" @RT@ "release" -- "$P44A_DEV_WASM" @RT@ "dev"

echo "=== P45-A: Nested Loop Outlining (0/1/3 live_out, break/continue, float+array) + strbuf_push_int Zero-Div Boundaries + Small Struct Inline Slab (Node + Web leaked=0) ==="
cat > "$TMP_DIR/p45a_wasm_turbo.pion" <<'EOF'
struct Pair {
  a : Int64
  b : Int64
}

fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

pub fn main(world : World) -> Int {
  // 1. Nested loop outlining with 0 live_out (array mutation only)
  let grid : Array[Int] = Array::make(128, 0)
  let mut r = 0
  while r < 8 {
    let mut c = 0
    while c < 16 {
      let idx = r * 16 + c
      grid[idx] = (r + 1) * (c + 2)
      c = c + 1
    }
    r = r + 1
  }
  must(grid[0] == 2 && grid[127] == 8 * 17, "0 live_out")

  // 2. Nested loop outlining with 1 live_out + float + continue + early break
  let mut fsum : Double = 0.0
  let mut y = 0
  while y < 12 {
    let mut x = 0
    while x < 20 {
      if x == 3 {
        x = x + 1
        continue
      }
      if x == 15 {
        break
      }
      fsum = fsum + (y.to_double() + 0.5) * (x.to_double() + 1.0)
      x = x + 1
    }
    y = y + 1
  }
  // y=0..11 => sum(y+0.5) = 66 + 6 = 72.0; x=0..14 except 3 => sum(x+1) = 120 - 4 = 116.0 => 72 * 116 = 8352.0
  must(fsum == 8352.0, "1 live_out float break/continue")

  // 3. Nested loop outlining with 3 live_out (s1, s2, s3) + outer variable update
  let mut s1 : Int64 = 0L
  let mut s2 : Int = 0
  let mut s3 : Double = 0.0
  let mut o = 0
  while o < 6 {
    let mut k = 0
    while k < 10 {
      let v = grid[o * 16 + k]
      s1 = s1 + v.to_int64()
      s2 = s2 + (v % 7)
      s3 = s3 + v.to_double() * 0.25
      k = k + 1
    }
    o = o + 1
  }
  must(s1 > 0L && s2 > 0 && s3 == s1.to_double() * 0.25, "3 live_out")

  // 4. StringBuilder::write_string(v.to_string()) zero-division boundary values
  let sb = StringBuilder()
  let imin32 : Int = -2147483647 - 1
  let imax64 : Int64 = 9223372036854775807L
  let imin64 : Int64 = -9223372036854775807L - 1L
  sb.write_string((0).to_string()); sb.write_string(",")
  sb.write_string((9).to_string()); sb.write_string(",")
  sb.write_string((10).to_string()); sb.write_string(",")
  sb.write_string((99999999).to_string()); sb.write_string(",")
  sb.write_string((4294967295L).to_string()); sb.write_string(",")
  sb.write_string((4294967296L).to_string()); sb.write_string(",")
  sb.write_string((-1).to_string()); sb.write_string(",")
  sb.write_string(imin32.to_string()); sb.write_string(",")
  sb.write_string(imax64.to_string()); sb.write_string(",")
  sb.write_string(imin64.to_string())
  let got_s = sb.to_string()
  let exp_s = "0,9,10,99999999,4294967295,4294967296,-1,-2147483648,9223372036854775807,-9223372036854775808"
  must(got_s == exp_s, "strbuf_push_int boundaries: " + got_s)

  // 5. High-frequency small struct (size=16 -> cls=1) inline slab alloc/free reuse
  let mut psum : Int64 = 0L
  let mut it = 0
  while it < 2000 {
    let p = Pair::{ a: it.to_int64(), b: (it * 3).to_int64() }
    psum = psum + p.a + p.b
    it = it + 1
  }
  // sum(4 * it for it in 0..1999) = 4 * 1999 * 2000 / 2 = 7996000
  must(psum == 7996000L, "small struct inline slab")

  io_println(world, "p45a_ok:" + s1.to_string() + ":" + psum.to_string())
  0
}
EOF
P45A_REL_WASM="$TMP_DIR/p45a_rel.wasm"
P45A_DEV_WASM="$TMP_DIR/p45a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P45A_REL_WASM" "$TMP_DIR/p45a_wasm_turbo.pion"
"$PIONC" build --target wasm32 -o "$P45A_DEV_WASM" "$TMP_DIR/p45a_wasm_turbo.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p45a failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || !out.startsWith("p45a_ok:") || !out.endsWith(":7996000")) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p45a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p45a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p45a (" + mode + "/" + rtLabel + "): " + out + " freed=" + freed + " leaked=0 OK");
' "$P45A_REL_WASM" @RT@ "release" -- "$P45A_DEV_WASM" @RT@ "dev"

echo "=== P46-A: map_hint ABA + str_split (0..20B) + str_eq (0..32B) + Zero-Drop Leaf Inline rc_dec (Node + Web leaked=0) ==="
cat > "$TMP_DIR/p46a_wasm_opt.pion" <<'EOF'
struct Leaf {
  x : Int64
  y : Int64
}

fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn drop_temp_map() -> Int {
  let tmp : Map[String, Int] = Map([])
  tmp.set("k1", 10)
  tmp.set("k2", 20)
  let v = tmp.get("k1")
  match v {
    Some(n) => n
    None => 0
  }
}

pub fn main(world : World) -> Int {
  // 1. map_hint ABA safety: get->set hit, remove, clear, grow, drop-and-reuse, String + Int keys
  let sm : Map[String, Int] = Map([])
  sm.set("alpha", 1)
  sm.set("beta", 2)
  must(sm.contains("alpha"), "contains alpha")
  sm.set("alpha", 11)
  match sm.get("alpha") {
    Some(v) => must(v == 11, "hint update after contains")
    None => must(false, "missing alpha")
  }
  sm.set("alpha", 111)
  match sm.get("alpha") {
    Some(v) => must(v == 111, "hint update after get")
    None => must(false, "missing alpha 2")
  }
  // Invalidate via remove, then re-set
  let _ = sm.get("beta")
  sm.remove("beta")
  sm.set("beta", 22)
  match sm.get("beta") {
    Some(v) => must(v == 22, "after remove")
    None => must(false, "missing beta")
  }
  // Invalidate via grow (>16 entries)
  let _ = sm.get("alpha")
  let mut gi = 0
  while gi < 40 {
    let k = "key_" + gi.to_string()
    sm.set(k, gi)
    gi = gi + 1
  }
  sm.set("alpha", 999)
  match sm.get("alpha") {
    Some(v) => must(v == 999, "after grow")
    None => must(false, "missing alpha after grow")
  }
  // Invalidate via clear
  let _ = sm.get("alpha")
  sm.clear()
  sm.set("alpha", 7)
  must(sm.length() == 1, "len after clear+set")
  match sm.get("alpha") {
    Some(v) => must(v == 7, "val after clear+set")
    None => must(false, "missing alpha after clear")
  }
  // Invalidate via TAG_MAP drop + new map at recycled address
  must(drop_temp_map() == 10, "drop_temp_map")
  let sm2 : Map[String, Int] = Map([])
  sm2.set("k1", 77)
  match sm2.get("k1") {
    Some(v) => must(v == 77, "new map after drop")
    None => must(false, "missing k1")
  }
  // Int-keyed map hint + remove + grow
  let im : Map[Int, Int] = Map([])
  let mut ii = 0
  while ii < 32 {
    im.set(ii, ii * 2)
    ii = ii + 1
  }
  ii = 0
  while ii < 32 {
    match im.get(ii) {
      Some(v) => im.set(ii, v + 1)
      None => must(false, "missing int key")
    }
    ii = ii + 1
  }
  im.remove(5)
  im.set(5, 555)
  match im.get(5) {
    Some(v) => must(v == 555, "int key after remove")
    None => must(false, "missing int key 5")
  }

  // 2. str_split covering seg_len = 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 20 + high-freq short token reuse
  let sample = "|a|bc|def|ghij|klmno|pqrstu|vwxyz12|abcdefgh|123456789|0123456789abcdefghij|"
  let parts = sample.split("|")
  must(parts.length() == 12, "split len")
  must(parts[0] == "", "len 0 head")
  must(parts[1] == "a", "len 1")
  must(parts[2] == "bc", "len 2")
  must(parts[3] == "def", "len 3")
  must(parts[4] == "ghij", "len 4")
  must(parts[5] == "klmno", "len 5")
  must(parts[6] == "pqrstu", "len 6")
  must(parts[7] == "vwxyz12", "len 7")
  must(parts[8] == "abcdefgh", "len 8")
  must(parts[9] == "123456789", "len 9")
  must(parts[10] == "0123456789abcdefghij", "len 20")
  must(parts[11] == "", "len 0 tail")

  let mut tok_sum = 0
  let mut rep = 0
  while rep < 300 {
    let ws = "a bb ccc dddd eeeee ffffff ggggggg".split(" ")
    tok_sum = tok_sum + ws.length()
    rep = rep + 1
  }
  must(tok_sum == 2100, "short token reuse")

  // 3. str_eq covering 0..32 bytes equal and last-byte-diff
  let full32 = "0123456789abcdefghijklmnopqrstuv"
  let mut ln = 0
  while ln <= 32 {
    let a = full32.slice(0, ln)
    let b = full32.slice(0, ln)
    must(a == b, "str_eq equal len=" + ln.to_string())
    if ln > 0 {
      let c = full32.slice(0, ln - 1) + "Z"
      must(a != c, "str_eq last-byte diff len=" + ln.to_string())
    }
    ln = ln + 1
  }

  // 4. Zero-drop_fn leaf struct & short string inline rc_dec free
  let mut lsum : Int64 = 0L
  let mut li = 0
  while li < 2000 {
    let lf = Leaf::{ x: li.to_int64(), y: (li + 7).to_int64() }
    lsum = lsum + lf.x + lf.y
    li = li + 1
  }
  must(lsum == 4012000L, "leaf inline rc_dec")

  io_println(world, "p46a_ok:" + tok_sum.to_string() + ":" + lsum.to_string())
  0
}
EOF
P46A_REL_WASM="$TMP_DIR/p46a_rel.wasm"
P46A_DEV_WASM="$TMP_DIR/p46a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P46A_REL_WASM" "$TMP_DIR/p46a_wasm_opt.pion"
"$PIONC" build --target wasm32 -o "$P46A_DEV_WASM" "$TMP_DIR/p46a_wasm_opt.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p46a failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "p46a_ok:2100:4012000") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p46a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p46a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p46a (" + mode + "/" + rtLabel + "): " + out + " freed=" + freed + " leaked=0 OK");
' "$P46A_REL_WASM" @RT@ "release" -- "$P46A_DEV_WASM" @RT@ "dev"

echo "=== P47-A: Tagged Slot-Mask Zero-call_indirect Tail-Loop Destructor + Deep List + Tree + Multi-Slot (Node + Web leaked=0) ==="
cat > "$TMP_DIR/p47a_slot_mask_drop.pion" <<'EOF'
struct TreeNode {
  left : Option[TreeNode]
  right : Option[TreeNode]
}

struct ListNode {
  item_val : Int64
  next : Option[ListNode]
}

struct MultiSlot {
  a : Int64
  s1 : String
  b : Int64
  s2 : String
  next : Option[MultiSlot]
}

fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn make_tree(depth : Int) -> TreeNode {
  if depth == 0 {
    TreeNode::{ left: None, right: None }
  } else {
    TreeNode::{ left: Some(make_tree(depth - 1)), right: Some(make_tree(depth - 1)) }
  }
}

fn check_tree(n : TreeNode) -> Int {
  match n.left {
    Some(l) => match n.right {
      Some(r) => 1 + check_tree(l) + check_tree(r)
      None => 1 + check_tree(l)
    }
    None => 1
  }
}

fn build_deep_list(len : Int) -> Option[ListNode] {
  let mut cur : Option[ListNode] = None
  let mut i = 0
  while i < len {
    cur = Some(ListNode::{ item_val: i.to_int64(), next: cur })
    i = i + 1
  }
  cur
}

fn build_multi_chain(len : Int) -> Option[MultiSlot] {
  let mut cur : Option[MultiSlot] = None
  let mut i = 0
  while i < len {
    cur = Some(MultiSlot::{
      a: i.to_int64(),
      s1: "p_" + i.to_string(),
      b: (i * 3).to_int64(),
      s2: "q_" + i.to_string(),
      next: cur,
    })
    i = i + 1
  }
  cur
}

pub fn main(world : World) -> Int {
  // 1. Binary tree (depth=12 -> 8191 nodes, mixed internal + zero-drop leaf)
  let t = make_tree(12)
  let tc = check_tree(t)
  must(tc == 8191, "tree check")

  // 2. Deep singly-linked list (100_000 nodes -> would overflow Wasm call stack if not tail-looped!)
  let lst = build_deep_list(100000)
  let mut head_v : Int64 = -1L
  match lst {
    Some(n) => head_v = n.item_val
    None => ()
  }
  must(head_v == 99999L, "deep list head")

  // 3. Multi-slot struct chain (non-contiguous pointer slots + leaf strings + tail-loop)
  let mc = build_multi_chain(500)
  let mut mc_ok = false
  match mc {
    Some(m) => mc_ok = m.s1 == "p_499" && m.s2 == "q_499"
    None => ()
  }
  must(mc_ok, "multi-slot chain")

  io_println(world, "p47a_ok:" + tc.to_string() + ":" + head_v.to_string())
  0
}
EOF
P47A_REL_WASM="$TMP_DIR/p47a_rel.wasm"
P47A_DEV_WASM="$TMP_DIR/p47a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P47A_REL_WASM" "$TMP_DIR/p47a_slot_mask_drop.pion"
"$PIONC" build --target wasm32 -o "$P47A_DEV_WASM" "$TMP_DIR/p47a_slot_mask_drop.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p47a failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "p47a_ok:8191:99999") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p47a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p47a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p47a (" + mode + "/" + rtLabel + "): " + out + " freed=" + freed + " leaked=0 OK");
' "$P47A_REL_WASM" @RT@ "release" -- "$P47A_DEV_WASM" @RT@ "dev"

echo "=== P48-A Outlined Nested Loop with hlt Trap Block (Normal + OOB Trap) ==="
cat > "$TMP_DIR/p48a_outline_hlt_ok.pion" <<'EOF'
fn run_nested(limit : Int) -> Int {
  let a = Array::make(16, 0)
  let mut k = 0
  while k < 16 {
    a[k] = k + 1
    k = k + 1
  }
  let mut total = 0
  let mut outer = 0
  while outer < 6 {
    let mut mid = 0
    while mid < limit {
      let mut inner = 0
      let mut acc = 0
      while inner < 4 {
        let idx = (mid + inner) % 16
        acc = acc + a[idx]
        inner = inner + 1
      }
      // Dynamic index that passes when limit <= 16 and traps when limit > 16
      total = total + a[mid] + acc
      mid = mid + 1
    }
    outer = outer + 1
  }
  total
}

pub fn main(world : World) -> Int {
  let r = run_nested(12)
  io_println(world, "p48a_ok:" + r.to_string())
  0
}
EOF
cat > "$TMP_DIR/p48a_outline_hlt_trap.pion" <<'EOF'
fn run_nested(limit : Int) -> Int {
  let a = Array::make(16, 0)
  let mut k = 0
  while k < 16 {
    a[k] = k + 1
    k = k + 1
  }
  let mut total = 0
  let mut outer = 0
  while outer < 6 {
    let mut mid = 0
    while mid < limit {
      let mut inner = 0
      let mut acc = 0
      while inner < 4 {
        let idx = (mid + inner) % 16
        acc = acc + a[idx]
        inner = inner + 1
      }
      // Dynamic index that traps when mid == 16
      total = total + a[mid] + acc
      mid = mid + 1
    }
    outer = outer + 1
  }
  total
}

pub fn main(world : World) -> Int {
  let r = run_nested(20)
  io_println(world, "p48a_should_not_reach:" + r.to_string())
  0
}
EOF
P48A_OK_WASM="$TMP_DIR/p48a_ok.wasm"
P48A_TRAP_WASM="$TMP_DIR/p48a_trap.wasm"
"$PIONC" build --release --target wasm32 -o "$P48A_OK_WASM" "$TMP_DIR/p48a_outline_hlt_ok.pion"
"$PIONC" build --release --target wasm32 -o "$P48A_TRAP_WASM" "$TMP_DIR/p48a_outline_hlt_trap.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const okPath = process.argv[1];
const trapPath = process.argv[2];
const rtPath = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

// 1. Normal path
const okBytes = fs.readFileSync(okPath);
if (!WebAssembly.validate(okBytes)) {
  console.error("FAIL (" + rtLabel + "): p48a_ok failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt1 = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance: inst1 } = await WebAssembly.instantiate(okBytes, rt1.imports);
rt1.bindExports(inst1.exports);
const rc1 = inst1.exports.main(0, 0n);
const out1 = lines.join("").trim();
// Expected: mid in 0..11, a[mid]=mid+1 (sum=78); acc(mid)=sum_{j=0..3} ((mid+j)%16 + 1) => total_acc=384 => (78+384)*6 = 2772
if ((rc1 | 0) !== 0 || out1 !== "p48a_ok:2772") {
  console.error("FAIL (" + rtLabel + "): p48a_ok bad output: rc=" + rc1 + " out=" + JSON.stringify(out1));
  process.exit(1);
}

// 2. OOB trap path inside outlined loop
const trapBytes = fs.readFileSync(trapPath);
if (!WebAssembly.validate(trapBytes)) {
  console.error("FAIL (" + rtLabel + "): p48a_trap failed WebAssembly.validate()");
  process.exit(1);
}
let trapped = false;
let trapMsg = "";
const rt2 = createPionRuntime({
  print: () => {},
  println: () => {},
});
const { instance: inst2 } = await WebAssembly.instantiate(trapBytes, rt2.imports);
rt2.bindExports(inst2.exports);
try {
  inst2.exports.main(0, 0n);
} catch (e) {
  trapped = true;
  trapMsg = String(e && e.message ? e.message : e);
}
if (!trapped) {
  console.error("FAIL (" + rtLabel + "): p48a_trap did NOT trap on OOB inside outlined loop!");
  process.exit(1);
}
console.log("  p48a (" + rtLabel + "): " + out1 + " + OOB trap OK (" + trapMsg.slice(0, 60) + ")");
' "$P48A_OK_WASM" "$P48A_TRAP_WASM" @RT@

echo "=== P49-A Flat-Array, Cap0-Push, Short-Slice, StrBuf-Slice & 64-bit Seeded Hash Consistency ==="
cat > "$TMP_DIR/p49a_fast_paths.pion" <<'EOF'
val struct FlatPair {
  label : String
  a : Int
  b : Int
}

fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn make_key(n : Int) -> String {
  let sb = StringBuilder::with_capacity(n + 4)
  let mut i = 0
  while i < n {
    let ch = 97 + ((i * 7 + n * 3) % 26)
    sb.write_byte(ch.to_byte())
    i = i + 1
  }
  sb.to_string()
}

pub fn main(world : World) -> Int {
  // 1. Array[FlatPair]::with_capacity(5) (flags > 2 pure-Wasm slab alloc + drop)
  let mut flat_sum = 0
  let mut iter = 0
  while iter < 100 {
    let fields : Array[FlatPair] = Array::with_capacity(5)
    fields.push(FlatPair::{ label: "k" + iter.to_string(), a: iter, b: iter * 2 })
    fields.push(FlatPair::{ label: "v" + iter.to_string(), a: iter + 1, b: iter * 3 })
    flat_sum = flat_sum + fields[0].a + fields[1].b + fields[0].label.length()
    iter = iter + 1
  }

  // 2. [].push(...) (cap == 0 pure-Wasm initial slab alloc for scalar, obj, compact byte)
  let mut empty_sum = 0
  let mut j = 0
  while j < 50 {
    let ai : Array[Int] = []
    let mut k = 0
    while k < 12 {
      ai.push(j + k)
      k = k + 1
    }
    let as_arr : Array[String] = []
    as_arr.push("s" + j.to_string())
    as_arr.push("t" + j.to_string())
    let ab : Array[Byte] = []
    ab.push((j % 251).to_byte())
    ab.push(((j + 7) % 251).to_byte())
    empty_sum = empty_sum + ai[0] + ai[11] + as_arr[1].length() + ab[0].to_int()
    j = j + 1
  }

  // 3. str.slice(a, b) for lengths 0..20 + boundaries
  let src = "0123456789abcdefghijklmno"
  let expect_prefix = "23456789abcdefghijklmno"
  let mut slice_sum = 0
  let mut sl = 0
  while sl <= 20 {
    let sub = src.slice(2, 2 + sl)
    must(sub.length() == sl, "slice len")
    must(expect_prefix.starts_with(sub), "slice content")
    slice_sum = slice_sum + sub.length()
    sl = sl + 1
  }
  must(src.slice(0, 3) == "012", "slice start")
  must(src.slice(22, 25) == "mno", "slice end")
  must(src.slice(10, 10) == "", "slice empty")

  // 4. sb.write_substring + write_string + write_string(int.to_string()) (short 0..16B + >16B + grow)
  let sb = StringBuilder::with_capacity(8)
  sb.write_substring(src, 0, 0)
  sb.write_substring(src, 0, 1)
  sb.write_substring(src, 1, 3)
  sb.write_substring(src, 3, 6)
  sb.write_substring(src, 6, 10)
  sb.write_substring(src, 10, 18)
  sb.write_substring(src, 18, 25)
  sb.write_string(":")
  sb.write_string((-1234567890).to_string())
  let built = sb.to_string()
  must(built == "0123456789abcdefghijklmno:-1234567890", "sb build mismatch: " + built)

  // 5. Cross-Wasm/JS 64-bit seeded hash consistency over lengths 0,1,2,3,4,5,6,7,8,9,15,16,17,31,32,33,64 + mapGrow + remove
  let m : Map[String, Int] = Map::new()
  let lens : Array[Int] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 31, 32, 33, 64]
  let mut li = 0
  while li < lens.length() {
    let k = make_key(lens[li])
    m.set(k, lens[li] * 100 + 7)
    li = li + 1
  }
  // Force multiple JS mapGrow rehashes
  let mut g = 0
  while g < 60 {
    m.set("grow_key_" + g.to_string(), g * 13 + 1)
    g = g + 1
  }
  // Verify every length key survived JS mapGrow and matches Wasm map_find/map_get
  let mut map_sum = 0
  li = 0
  while li < lens.length() {
    let k = make_key(lens[li])
    must(m.contains(k), "m missing len key")
    match m.get(k) {
      Some(v) => {
        must(v == lens[li] * 100 + 7, "m val mismatch")
        map_sum = map_sum + v
      }
      None => { must(false, "m get none") }
    }
    li = li + 1
  }
  // Remove & re-insert via JS/Wasm
  let k7 = make_key(7)
  let k16 = make_key(16)
  m.remove(k7)
  m.remove(k16)
  must(!m.contains(k7) && !m.contains(k16), "m remove failed")
  m.set(k7, 777)
  must(m.contains(k7) && m[k7] == 777, "m reinsert failed")

  io_println(world, "p49a_ok:" + flat_sum.to_string() + ":" + empty_sum.to_string() + ":" + slice_sum.to_string() + ":" + map_sum.to_string())
  0
}
EOF
P49A_REL_WASM="$TMP_DIR/p49a_rel.wasm"
P49A_DEV_WASM="$TMP_DIR/p49a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P49A_REL_WASM" "$TMP_DIR/p49a_fast_paths.pion"
"$PIONC" build --target wasm32 -o "$P49A_DEV_WASM" "$TMP_DIR/p49a_fast_paths.pion"
PION_HASH_SEED=0x123456789abcdef0 node "$EACH_RT" "$PION_WASM_RT" "$PION_WASM_RT_WEB" -- '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p49a failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

// Verify slabCtl+64 seed was initialized (for Node rt, must equal PION_HASH_SEED)
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const seedVal = dv.getBigUint64(ctl + 64, true);
if (rtLabel === "pion_wasm_rt.mjs" && seedVal !== 0x123456789abcdef0n) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): PION_HASH_SEED mismatch:", seedVal.toString(16));
  process.exit(1);
}

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || !out.startsWith("p49a_ok:")) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p49a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
// Heap leak check (re-read buffer in case memory grew)
const dv2 = new DataView(instance.exports.memory.buffer);
const hp = dv2.getUint32(ctl + 36, true);
const hb = dv2.getUint32(ctl + 44, true);
let cur = hb, leaked = 0;
while (cur + 8 <= hp) {
  const sz = dv2.getUint32(cur, true);
  const magic = dv2.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv2.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p49a leaked=" + leaked);
  process.exit(1);
}
console.log("  p49a (" + mode + "/" + rtLabel + "): " + out + " seed=0x" + seedVal.toString(16) + " leaked=0 OK");
' "$P49A_REL_WASM" @RT@ "release" -- "$P49A_DEV_WASM" @RT@ "dev"

echo "=== P50-A 2-Slot Fast Tail-Loop (100k Left/Right Skewed Trees + Leaf Inline Recycle) + sz=40 Struct Slab ==="
cat > "$TMP_DIR/p50a_2slot_slab.pion" <<'EOF'
struct BinNode {
  left : Option[BinNode]
  right : Option[BinNode]
}

struct Rec40 {
  id : Int
  name : String
  active : Bool
  score : Int
  tag : String
}

fn make_tree(d : Int) -> BinNode {
  if d == 0 {
    BinNode::{ left: None, right: None }
  } else {
    BinNode::{ left: Some(make_tree(d - 1)), right: Some(make_tree(d - 1)) }
  }
}

fn count_tree(n : BinNode) -> Int {
  let l = match n.left {
    Some(x) => count_tree(x)
    None => 0
  }
  let r = match n.right {
    Some(x) => count_tree(x)
    None => 0
  }
  1 + l + r
}

fn test_skewed_left(n : Int) -> Int {
  let mut cur : Option[BinNode] = None
  let mut i = 0
  while i < n {
    cur = Some(BinNode::{ left: cur, right: None })
    i = i + 1
  }
  match cur {
    Some(_) => n
    None => 0
  }
}

fn test_skewed_right(n : Int) -> Int {
  let mut cur : Option[BinNode] = None
  let mut i = 0
  while i < n {
    cur = Some(BinNode::{ left: None, right: cur })
    i = i + 1
  }
  match cur {
    Some(_) => n
    None => 0
  }
}

fn test_rec40(n : Int) -> Int {
  let mut sum = 0
  let mut i = 0
  while i < n {
    let r = Rec40::{
      id: i,
      name: "r" + i.to_string(),
      active: (i % 2) == 0,
      score: i * 3,
      tag: "t" + (i % 10).to_string(),
    }
    sum = sum + r.id + r.score + r.name.length() + r.tag.length()
    i = i + 1
  }
  sum
}

pub fn main(world : World) -> Int {
  let t = make_tree(12)
  let tc = count_tree(t)
  let sl = test_skewed_left(100000)
  let sr = test_skewed_right(100000)
  let rs = test_rec40(2000)
  io_println(world, "p50a_ok:" + tc.to_string() + ":" + sl.to_string() + ":" + sr.to_string() + ":" + rs.to_string())
  0
}
EOF
P50A_REL_WASM="$TMP_DIR/p50a_rel.wasm"
P50A_DEV_WASM="$TMP_DIR/p50a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P50A_REL_WASM" "$TMP_DIR/p50a_2slot_slab.pion"
"$PIONC" build --target wasm32 -o "$P50A_DEV_WASM" "$TMP_DIR/p50a_2slot_slab.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p50a failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || !out.startsWith("p50a_ok:8191:100000:100000:")) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p50a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p50a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p50a (" + mode + "/" + rtLabel + "): " + out + " freed=" + freed + " leaked=0 OK");
' "$P50A_REL_WASM" @RT@ "release" -- "$P50A_DEV_WASM" @RT@ "dev"

echo "=== P51-A Regression: Chunked SWAR str.split + Inline map_hash/str_eq_fast + Inline Bump alloc_uninit + Entry non_promoted_allocs ==="
cat > "$TMP_DIR/p51a_wasm_opt.pion" <<'EOF'
struct P51Box {
  a : Int64
  b : Int64
  c : Int64
}

fn nested_entry_struct(n : Int) -> Int64 {
  let mut st = P51Box::{ a: 1L, b: 2L, c: 3L }
  let mut acc : Int64 = 0L
  let mut i = 0
  while i < n {
    let mut j = 0
    while j < 10 {
      acc = acc + st.a + st.b + st.c + (i + j).to_int64()
      j = j + 1
    }
    st = P51Box::{ a: st.a + 1L, b: st.b, c: st.c }
    i = i + 1
  }
  acc
}

pub fn main(world : World) -> Int {
  // 1. Multi-chunk (> 10KB, > 2x 4096B chunks) str.split(" ") with adjacent 0x01/0x20/0x21 bytes
  let sb = StringBuilder()
  let mut i = 0
  while i < 2000 {
    if i > 0 { sb.write_string(" ") }
    if i % 17 == 0 {
      sb.write_string("!") // 0x21 adjacent to space 0x20 (exercises borrow-free SWAR)
    } else if i % 13 == 0 {
      sb.write_string("") // consecutive spaces
    } else {
      sb.write_string("w" + (i % 97).to_string())
    }
    i = i + 1
  }
  let big = sb.to_string()
  let parts = big.split(" ")
  let mut empty_cnt = 0
  let mut bang_cnt = 0
  let mut pi = 0
  while pi < parts.length() {
    if parts[pi] == "" { empty_cnt = empty_cnt + 1 }
    if parts[pi] == "!" { bang_cnt = bang_cnt + 1 }
    pi = pi + 1
  }

  // 2. Map[String, Int64] across key lengths 0..16 with fresh-pointer get+set (map_hint + str_eq_fast)
  let m : Map[String, Int64] = Map([])
  let mut mi = 0
  while mi < parts.length() {
    let k = parts[mi]
    let cur = match m.get(k) { Some(v) => v; None => 0L }
    m.set(k, cur + 1L)
    mi = mi + 1
  }
  let long_keys = ["", "a", "ab", "abc", "abcd", "abcde", "abcdef", "abcdefg", "abcdefgh", "abcdefghijkl", "0123456789abcdef"]
  let mut li = 0
  while li < long_keys.length() {
    let lk = long_keys[li]
    m.set(lk, (li + 100).to_int64())
    li = li + 1
  }
  let mut long_sum : Int64 = 0L
  li = 0
  while li < long_keys.length() {
    let fresh = (long_keys[li] + "_").slice(0, long_keys[li].length())
    let v = match m.get(fresh) { Some(x) => x; None => -1L }
    m.set(fresh, v + 1L)
    long_sum = long_sum + (match m.get(fresh) { Some(x) => x; None => -1L })
    li = li + 1
  }

  // 3. Inline bump-pointer alloc_uninit (> 5000 live allocations across cls 0..3) + nested entry struct
  let boxes : Array[P51Box] = Array::with_capacity(5000)
  let mut bi = 0
  while bi < 5000 {
    boxes.push(P51Box::{ a: bi.to_int64(), b: (bi * 2).to_int64(), c: (bi * 3).to_int64() })
    bi = bi + 1
  }
  let bsum = boxes[4999].a + boxes[4999].b + boxes[4999].c
  let nsum = nested_entry_struct(50)

  io_println(world, "p51a_ok:" + parts.length().to_string() + ":" + empty_cnt.to_string() + ":" + bang_cnt.to_string() + ":" + long_sum.to_string() + ":" + bsum.to_string() + ":" + nsum.to_string())
  0
}
EOF
P51A_REL_WASM="$TMP_DIR/p51a_rel.wasm"
P51A_DEV_WASM="$TMP_DIR/p51a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P51A_REL_WASM" "$TMP_DIR/p51a_wasm_opt.pion"
"$PIONC" build --target wasm32 -o "$P51A_DEV_WASM" "$TMP_DIR/p51a_wasm_opt.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p51a failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "p51a_ok:2000:144:118:1166:29994:29750") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p51a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p51a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p51a (" + mode + "/" + rtLabel + "): " + out + " freed=" + freed + " leaked=0 OK");
' "$P51A_REL_WASM" @RT@ "release" -- "$P51A_DEV_WASM" @RT@ "dev"

echo "=== P52-A Regression: Tight 2-slot/1-slot RC-1 Drop + DAG Shared Nodes + Deep Chains + Mixed Array Drop & Push Grow ==="
cat > "$TMP_DIR/p52a_rc_tree_arr.pion" <<'EOF'
struct P52Node {
  left : Option[P52Node]
  right : Option[P52Node]
}

enum P52Val {
  VInt(Int64)
  VStr(String)
  VArr(Array[P52Val])
}

struct P52Pair {
  k : String
  v : P52Val
}

// Non-Slab (>480B: 65 fields = 520B) struct with bitmap drop_idx to verify JS slow-path fallback does not double-drop
struct P52BigNonSlab {
  s0 : String
  s1 : String
  f0 : Int64; f1 : Int64; f2 : Int64; f3 : Int64; f4 : Int64; f5 : Int64; f6 : Int64; f7 : Int64
  f8 : Int64; f9 : Int64; f10 : Int64; f11 : Int64; f12 : Int64; f13 : Int64; f14 : Int64; f15 : Int64
  f16 : Int64; f17 : Int64; f18 : Int64; f19 : Int64; f20 : Int64; f21 : Int64; f22 : Int64; f23 : Int64
  f24 : Int64; f25 : Int64; f26 : Int64; f27 : Int64; f28 : Int64; f29 : Int64; f30 : Int64; f31 : Int64
  f32 : Int64; f33 : Int64; f34 : Int64; f35 : Int64; f36 : Int64; f37 : Int64; f38 : Int64; f39 : Int64
  f40 : Int64; f41 : Int64; f42 : Int64; f43 : Int64; f44 : Int64; f45 : Int64; f46 : Int64; f47 : Int64
  f48 : Int64; f49 : Int64; f50 : Int64; f51 : Int64; f52 : Int64; f53 : Int64; f54 : Int64; f55 : Int64
  f56 : Int64; f57 : Int64; f58 : Int64; f59 : Int64; f60 : Int64; f61 : Int64; f62 : Int64
}

fn drop_big_non_slab(shared_s : String, n : Int) -> Int64 {
  let uniq_s = "big_uniq_" + n.to_string()
  let b = P52BigNonSlab::{
    s0: uniq_s, s1: shared_s,
    f0: 0L, f1: 1L, f2: 2L, f3: 3L, f4: 4L, f5: 5L, f6: 6L, f7: 7L,
    f8: 8L, f9: 9L, f10: 10L, f11: 11L, f12: 12L, f13: 13L, f14: 14L, f15: 15L,
    f16: 16L, f17: 17L, f18: 18L, f19: 19L, f20: 20L, f21: 21L, f22: 22L, f23: 23L,
    f24: 24L, f25: 25L, f26: 26L, f27: 27L, f28: 28L, f29: 29L, f30: 30L, f31: 31L,
    f32: 32L, f33: 33L, f34: 34L, f35: 35L, f36: 36L, f37: 37L, f38: 38L, f39: 39L,
    f40: 40L, f41: 41L, f42: 42L, f43: 43L, f44: 44L, f45: 45L, f46: 46L, f47: 47L,
    f48: 48L, f49: 49L, f50: 50L, f51: 51L, f52: 52L, f53: 53L, f54: 54L, f55: 55L,
    f56: 56L, f57: 57L, f58: 58L, f59: 59L, f60: 60L, f61: 61L, f62: 62L
  }
  b.f62 + b.s0.length().to_int64() + b.s1.length().to_int64()
}

fn make_balanced(d : Int) -> P52Node {
  if d == 0 {
    P52Node::{ left: None, right: None }
  } else {
    P52Node::{ left: Some(make_balanced(d - 1)), right: Some(make_balanced(d - 1)) }
  }
}

fn count_nodes(n : P52Node) -> Int64 {
  match n.left {
    None =>
      match n.right {
        None => 1L
        Some(r) => 1L + count_nodes(r)
      }
    Some(l) =>
      match n.right {
        None => 1L + count_nodes(l)
        Some(r) => 1L + count_nodes(l) + count_nodes(r)
      }
  }
}

fn make_deep_spine(d : Int) -> P52Node {
  let mut cur = P52Node::{ left: None, right: None }
  let mut i = 0
  while i < d {
    let side = make_balanced(2)
    if i % 2 == 0 {
      cur = P52Node::{ left: Some(cur), right: Some(side) }
    } else {
      cur = P52Node::{ left: Some(side), right: Some(cur) }
    }
    i = i + 1
  }
  cur
}

fn make_chain(n : Int, left_side : Bool) -> P52Node {
  let mut cur = P52Node::{ left: None, right: None }
  let mut i = 0
  while i < n {
    if left_side {
      cur = P52Node::{ left: Some(cur), right: None }
    } else {
      cur = P52Node::{ left: None, right: Some(cur) }
    }
    i = i + 1
  }
  cur
}

pub fn main(world : World) -> Int {
  // 1. Balanced tree (depth 12 = 8191 nodes) + deep spine (depth 72 > 64)
  let b12 = count_nodes(make_balanced(12))
  let spine72 = count_nodes(make_deep_spine(72))

  // 2. Left-leaning & right-leaning 100k chains (O(1) stack)
  let lc = make_chain(100000, true)
  let rc_chain = make_chain(100000, false)
  let chain_ok = match lc.left { Some(_) => 1; None => 0 } + (match rc_chain.right { Some(_) => 1; None => 0 })

  // 3. Shared DAG tree (rc > 1 on both ev0 and ev1 cold paths)
  let shared_leaf = make_balanced(3) // 15 nodes
  let shared_mid = P52Node::{ left: Some(shared_leaf), right: Some(shared_leaf) }
  let dag_root = P52Node::{ left: Some(shared_mid), right: Some(shared_mid) }
  let dag_cnt = count_nodes(dag_root) // 1 + 2*(1 + 2*15) = 63

  // 4. Mixed leaf/non-leaf Array[P52Val] + flat struct Array[P52Pair] + arr_push_owned growth + str.slice short/long/full
  let src = "abcdefghijklmno"
  let s_short = src.slice(1, 5)   // "bcde" (4B, cls=1 fast path)
  let s_empty = src.slice(3, 3)   // "" (0B, cls=1 fast path)
  let s_long = src.slice(0, 12)   // "abcdefghijkl" (12B)
  let s_full = src.slice(0, 15)   // "abcdefghijklmno" (full)

  let vals : Array[P52Val] = []
  let pairs : Array[P52Pair] = []
  let mut i = 0
  while i < 2000 {
    if i % 3 == 0 {
      vals.push(VInt(i.to_int64()))
      pairs.push(P52Pair::{ k: s_short, v: VInt(i.to_int64()) })
    } else if i % 3 == 1 {
      let tok = src.slice(i % 7, (i % 7) + 4)
      vals.push(VStr(tok))
      pairs.push(P52Pair::{ k: tok, v: VStr(s_long) })
    } else {
      let inner : Array[P52Val] = [VStr(s_short), VInt(7L)]
      vals.push(VArr(inner))
      pairs.push(P52Pair::{ k: s_full, v: VArr([VStr(s_empty), VStr(s_short)]) })
    }
    i = i + 1
  }

  // 5. Non-Slab (>480B) struct with bitmap drop_idx: verify JS slow-path fallback does not double-drop shared/unique strings
  let keep_big = "shared_big_" + (42).to_string()
  let big_res = drop_big_non_slab(keep_big, 7)
  let churn = "churn_over_" + (99).to_string()
  if keep_big != "shared_big_42" {
    panic("non-slab double-drop corrupted shared string")
  }

  io_println(world, "p52a_ok:" + b12.to_string() + ":" + spine72.to_string() + ":" + chain_ok.to_string() + ":" + dag_cnt.to_string() + ":" + vals.length().to_string() + ":" + pairs.length().to_string() + ":" + s_short + ":" + s_full.length().to_string() + ":" + big_res.to_string() + ":" + keep_big + ":" + churn.length().to_string())
  0
}
EOF
P52A_REL_WASM="$TMP_DIR/p52a_rel.wasm"
P52A_DEV_WASM="$TMP_DIR/p52a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P52A_REL_WASM" "$TMP_DIR/p52a_rc_tree_arr.pion"
"$PIONC" build --target wasm32 -o "$P52A_DEV_WASM" "$TMP_DIR/p52a_rc_tree_arr.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p52a failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "p52a_ok:8191:577:2:63:2000:2000:bcde:15:85:shared_big_42:13") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p52a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p52a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p52a (" + mode + "/" + rtLabel + "): " + out + " freed=" + freed + " leaked=0 OK");
' "$P52A_REL_WASM" @RT@ "release" -- "$P52A_DEV_WASM" @RT@ "dev"
flush_each_rt
) > "$TMP_DIR/seg3.log" 2>&1 &
SEG_PIDS="$SEG_PIDS $!"

(
EACH_RT_BATCH="$TMP_DIR/erb4"; _ERB_N=0; mkdir -p "$EACH_RT_BATCH"
echo "=== P53-A Regression: Selective Hot-Site Inlining (80 Cold Branches Size Cap + Hot Loop & Self-Rec Correctness) ==="
{
  cat <<'EOF'
enum P53Node {
  Leaf(Int64)
  Pair(Int64, Int64)
}

struct P53Tree {
  left : Option[P53Tree]
  right : Option[P53Tree]
}

fn hot_rec_tree(d : Int) -> P53Tree {
  if d == 0 {
    P53Tree::{ left: None, right: None }
  } else {
    P53Tree::{ left: Some(hot_rec_tree(d - 1)), right: Some(hot_rec_tree(d - 1)) }
  }
}

fn count_p53_tree(t : P53Tree) -> Int64 {
  match t.left {
    None =>
      match t.right {
        None => 1L
        Some(r) => 1L + count_p53_tree(r)
      }
    Some(l) =>
      match t.right {
        None => 1L + count_p53_tree(l)
        Some(r) => 1L + count_p53_tree(l) + count_p53_tree(r)
      }
  }
}

fn cold_dispatch(k : Int, out : Array[P53Node]) -> Int64 {
EOF
  i=0
  while [ "$i" -lt 80 ]; do
    if [ "$i" -eq 0 ]; then
      printf '  if k == %d { let x = Pair(%dL, %dL); out.push(x); return %dL }\n' "$i" "$i" "$((i + 1))" "$((2 * i + 1))"
    else
      printf '  else if k == %d { let x = Pair(%dL, %dL); out.push(x); return %dL }\n' "$i" "$i" "$((i + 1))" "$((2 * i + 1))"
    fi
    i=$((i + 1))
  done
  cat <<'EOF'
  else { let x = Pair(999L, 1L); out.push(x); return 1000L }
}

fn hot_loop_build(n : Int) -> Int64 {
  let arr : Array[P53Node] = []
  let mut i = 0
  let mut sum = 0L
  while i < n {
    if i == -1 {
      let err_box = Pair(777L, 888L)
      arr.push(err_box)
      return 777L
    }
    let bx = Pair(i.to_int64(), (i * 2).to_int64())
    arr.push(bx)
    sum = sum + (i * 3).to_int64()
    i = i + 1
  }
  sum + arr.length().to_int64()
}

pub fn main(world : World) -> Int {
  let cold_out : Array[P53Node] = []
  let c0 = cold_dispatch(0, cold_out)
  let c37 = cold_dispatch(37, cold_out)
  let c79 = cold_dispatch(79, cold_out)
  let cdef = cold_dispatch(999, cold_out)
  let hloop = hot_loop_build(200)
  let htree = count_p53_tree(hot_rec_tree(10))
  io_println(world, "p53a_ok:" + (c0 + c37 + c79 + cdef).to_string() + ":" + cold_out.length().to_string() + ":" + hloop.to_string() + ":" + htree.to_string())
  0
}
EOF
} > "$TMP_DIR/p53a_cold_bloat.pion"
P53A_REL_WASM="$TMP_DIR/p53a_rel.wasm"
P53A_DEV_WASM="$TMP_DIR/p53a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P53A_REL_WASM" "$TMP_DIR/p53a_cold_bloat.pion"
"$PIONC" build --target wasm32 -o "$P53A_DEV_WASM" "$TMP_DIR/p53a_cold_bloat.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p53a failed WebAssembly.validate()");
  process.exit(1);
}
// Unconditional inline of 80 cold alloc+push branches bloats release wasm to ~34KB+; selective inline keeps it <23KB (~19.5KB)
if (mode === "release" && bytes.length > 23000) {
  console.error("FAIL (release/" + rtLabel + "): p53a_cold_bloat.wasm bloated to " + bytes.length + "B (>23000B)");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
// c0=1, c37=75, c79=159, cdef=1000 => 1235; cold_out.len=4; hloop=3*(199*200/2)+200=59900; htree=2047
if ((rc | 0) !== 0 || out !== "p53a_ok:1235:4:59900:2047") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p53a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p53a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p53a (" + mode + "/" + rtLabel + "): " + out + " size=" + bytes.length + "B freed=" + freed + " leaked=0 OK");
' "$P53A_REL_WASM" @RT@ "release" -- "$P53A_DEV_WASM" @RT@ "dev"

echo "=== P56-A Regression: pion_drop_s2 Hetero/Shared/100k-Chains + int_to_str(0..9/neg/MIN/MAX) + str_concat/str_slice(0..16B) + strbuf 1B + Array::with_capacity ==="
cat > "$TMP_DIR/p56a_opt_suite.pion" <<'EOF'
struct P56Tree {
  left : Option[P56Tree]
  right : Option[P56Tree]
}

struct P56Hetero {
  tag_str : String
  child : Option[P56Tree]
}

val struct P56Flat {
  a : Int64
  b : Int64
  c : String
}

fn make_p56_tree(d : Int) -> P56Tree {
  if d == 0 {
    P56Tree::{ left: None, right: None }
  } else {
    P56Tree::{ left: Some(make_p56_tree(d - 1)), right: Some(make_p56_tree(d - 1)) }
  }
}

fn count_p56_tree(t : P56Tree) -> Int64 {
  match t.left {
    None =>
      match t.right {
        None => 1L
        Some(r) => 1L + count_p56_tree(r)
      }
    Some(l) =>
      match t.right {
        None => 1L + count_p56_tree(l)
        Some(r) => 1L + count_p56_tree(l) + count_p56_tree(r)
      }
  }
}

fn make_p56_chain(n : Int, is_left : Bool) -> P56Tree {
  let mut cur = P56Tree::{ left: None, right: None }
  let mut i = 0
  while i < n {
    if is_left {
      cur = P56Tree::{ left: Some(cur), right: None }
    } else {
      cur = P56Tree::{ left: None, right: Some(cur) }
    }
    i = i + 1
  }
  cur
}

fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

pub fn main(world : World) -> Int {
  // 1. pion_drop_s2: balanced tree, shared DAG (rc > 1), hetero (String + Tree), 100k left & right chains
  let t12 = count_p56_tree(make_p56_tree(12))
  let shared = make_p56_tree(4)
  let dag = P56Tree::{ left: Some(shared), right: Some(shared) }
  let dag_cnt = count_p56_tree(dag)
  let hetero = P56Hetero::{ tag_str: "het_" + (7).to_string(), child: Some(make_p56_tree(5)) }
  must(hetero.tag_str == "het_7", "hetero str")
  let lchain = make_p56_chain(100000, true)
  let rchain = make_p56_chain(100000, false)
  let ch_ok = match lchain.left { Some(_) => 1; None => 0 } + (match rchain.right { Some(_) => 1; None => 0 })

  // 2. int_to_str: 0, 1..9 fast path, -1, multi-digit, INT64_MIN, INT64_MAX
  let mut digits = ""
  let mut d = 0
  while d < 10 {
    let ds = d.to_string()
    must(ds.length() == 1, "digit len")
    digits = digits + ds
    d = d + 1
  }
  must(digits == "0123456789", "0..9 digits")
  must((-1).to_string() == "-1", "-1")
  must((1234567890L).to_string() == "1234567890", "10-digit")
  let i64_min : Int64 = -9223372036854775807L - 1L
  let i64_max : Int64 = 9223372036854775807L
  must(i64_min.to_string() == "-9223372036854775808", "INT64_MIN")
  must(i64_max.to_string() == "9223372036854775807", "INT64_MAX")

  // 3. str_concat: 0B, 1B, 7B, 16B, 32B
  must("" + "" == "", "c0")
  must("a" + "" == "a", "c1a")
  must("" + "b" == "b", "c1b")
  must("user" + (9).to_string() == "user9", "c5")
  must("1234567" + "890123456" == "1234567890123456", "c16")
  let s32 = "0123456789abcdef" + "fedcba9876543210"
  must(s32.length() == 32 && s32 == "0123456789abcdeffedcba9876543210", "c32")

  // 4. str_slice: 0B, 1B, 7B (cls=1), 8B, 10B, 15B (cls=2), 16B, start/end boundaries
  let base = "0123456789abcdefghijklmnopqrstuvwxyz"
  must(base.slice(5, 5) == "", "sl0")
  must(base.slice(3, 4) == "3", "sl1")
  must(base.slice(1, 8) == "1234567", "sl7")
  must(base.slice(2, 10) == "23456789", "sl8")
  must(base.slice(0, 10) == "0123456789", "sl10")
  must(base.slice(5, 20) == "56789abcdefghij", "sl15")
  must(base.slice(0, 16) == "0123456789abcdef", "sl16")
  must(base.slice(0, 4) == "0123", "sl_start")
  must(base.slice(32, 36) == "wxyz", "sl_end")

  // 5. strbuf_push_str: 1B fast path repeated + grow trigger
  let sb = StringBuilder::new()
  let mut k = 0
  while k < 300 {
    sb.write_string("\"")
    sb.write_string("x")
    sb.write_string(",")
    k = k + 1
  }
  let sb_out = sb.to_string()
  must(sb_out.length() == 900 && sb_out.slice(0, 6) == "\"x,\"x,", "sb 1B")

  // 6. Array::with_capacity (no dead memory.fill): scalar, ref, flat struct + partial fill
  let a0 : Array[Int64] = Array::with_capacity(0)
  let a5 : Array[String] = Array::with_capacity(5)
  a5.push("u" + (1).to_string())
  a5.push("u" + (2).to_string())
  let af : Array[P56Flat] = Array::with_capacity(8)
  af.push(P56Flat::{ a: 10L, b: 20L, c: "f" + (3).to_string() })
  af.push(P56Flat::{ a: 30L, b: 40L, c: "f" + (4).to_string() })
  must(a0.length() == 0 && a5.length() == 2 && a5[1] == "u2" && af.length() == 2 && af[1].c == "f4", "arr cap")

  io_println(world, "p56a_ok:" + t12.to_string() + ":" + dag_cnt.to_string() + ":" + ch_ok.to_string() + ":" + sb_out.length().to_string() + ":" + af.length().to_string())
  0
}
EOF
P56A_REL_WASM="$TMP_DIR/p56a_rel.wasm"
P56A_DEV_WASM="$TMP_DIR/p56a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P56A_REL_WASM" "$TMP_DIR/p56a_opt_suite.pion"
"$PIONC" build --target wasm32 -o "$P56A_DEV_WASM" "$TMP_DIR/p56a_opt_suite.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p56a failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "p56a_ok:8191:63:2:900:2") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p56a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p56a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p56a (" + mode + "/" + rtLabel + "): " + out + " freed=" + freed + " leaked=0 OK");
' "$P56A_REL_WASM" @RT@ "release" -- "$P56A_DEV_WASM" @RT@ "dev"

echo "=== P57-A Regression: Exponential memory.grow (<=12 grows for 24MB) + drop_s2 Homo/Hetero/100k-Chains + Sparse Flat-Struct Array ctz Drop ==="
cat > "$TMP_DIR/p57a_regression.pion" <<'EOF'
struct P57Node {
  left : Option[P57Node]
  right : Option[P57Node]
}

struct P57Hetero {
  label : String
  sub : Option[P57Node]
}

val struct P57Sparse {
  id : Int64
  name : String
  score : Int64
  flags : Int64
  tags : ImmArray[String]
}

fn make_p57_tree(d : Int) -> P57Node {
  if d == 0 {
    P57Node::{ left: None, right: None }
  } else {
    P57Node::{ left: Some(make_p57_tree(d - 1)), right: Some(make_p57_tree(d - 1)) }
  }
}

fn count_p57_tree(t : P57Node) -> Int64 {
  match t.left {
    None =>
      match t.right {
        None => 1L
        Some(r) => 1L + count_p57_tree(r)
      }
    Some(l) =>
      match t.right {
        None => 1L + count_p57_tree(l)
        Some(r) => 1L + count_p57_tree(l) + count_p57_tree(r)
      }
  }
}

fn make_p57_chain(n : Int, is_left : Bool) -> P57Node {
  let mut cur = P57Node::{ left: None, right: None }
  let mut i = 0
  while i < n {
    if is_left {
      cur = P57Node::{ left: Some(cur), right: None }
    } else {
      cur = P57Node::{ left: None, right: Some(cur) }
    }
    i = i + 1
  }
  cur
}

pub fn main(world : World) -> Int {
  // 1. Multi-MB live allocation (~24MB) to verify exponential memory.grow (<= 12 grows instead of ~24)
  let big : Array[Int64] = Array::with_capacity(3000000)
  let mut bi = 0
  while bi < 1000 {
    big.push(bi.to_int64())
    bi = bi + 1
  }
  let big_chk = big[0] + big[999]

  // 2. pion_drop_s2 homomorphic + heteromorphic mixed tree + 100k left & right chains
  let t13 = count_p57_tree(make_p57_tree(13))
  let h = P57Hetero::{ label: "p57_" + (42).to_string(), sub: Some(make_p57_tree(6)) }
  if h.label != "p57_42" {
    panic("hetero mismatch")
  }
  let lc = make_p57_chain(100000, true)
  let rc = make_p57_chain(100000, false)
  let ch_ok = match lc.left { Some(_) => 1; None => 0 } + (match rc.right { Some(_) => 1; None => 0 })

  // 3. Sparse RC-bitmap flat struct array (5 fields, only slots 1 & 4 are RC: mask = 0b10010)
  let recs : Array[P57Sparse] = []
  let mut i = 0
  while i < 500 {
    let ts : ImmArray[String] = ["t" + (i % 7).to_string(), "g" + (i % 5).to_string()]
    recs.push(P57Sparse::{ id: i.to_int64(), name: "u" + i.to_string(), score: (i * 3).to_int64(), flags: 7L, tags: ts })
    i = i + 1
  }
  let r_chk = recs[499].id + recs[499].name.length().to_int64() + recs[499].tags.length().to_int64()

  io_println(world, "p57a_ok:" + big_chk.to_string() + ":" + t13.to_string() + ":" + ch_ok.to_string() + ":" + r_chk.to_string())
  0
}
EOF
P57A_REL_WASM="$TMP_DIR/p57a_rel.wasm"
P57A_DEV_WASM="$TMP_DIR/p57a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P57A_REL_WASM" "$TMP_DIR/p57a_regression.pion"
"$PIONC" build --target wasm32 -o "$P57A_DEV_WASM" "$TMP_DIR/p57a_regression.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p57a failed WebAssembly.validate()");
  process.exit(1);
}
let growCount = 0;
const origGrow = WebAssembly.Memory.prototype.grow;
WebAssembly.Memory.prototype.grow = function(delta) {
  growCount++;
  return origGrow.call(this, delta);
};
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
WebAssembly.Memory.prototype.grow = origGrow;
const out = lines.join("").trim();
// big_chk=999, t13=16383, ch_ok=2, r_chk=499+len("u499")(=4)+2=505
if ((rc | 0) !== 0 || out !== "p57a_ok:999:16383:2:505") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p57a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
if (growCount > 18) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p57a expected <=18 memory.grow calls, got " + growCount);
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p57a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p57a (" + mode + "/" + rtLabel + "): " + out + " grows=" + growCount + " freed=" + freed + " leaked=0 OK");
' "$P57A_REL_WASM" @RT@ "release" -- "$P57A_DEV_WASM" @RT@ "dev"

echo "=== P58-A Regression: Container Slab Header Inline Recycle (Array/Bytes/StrBuf/Map x2000) ==="
cat > "$TMP_DIR/p58a_regression.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < 2000 {
    let ai : Array[Int] = [i, i + 1, i + 2, i + 3]
    let as_ : Array[String] = ["k" + i.to_string(), "v" + (i % 13).to_string()]
    let bs = Bytes::new(40)
    let sb = StringBuilder::new()
    sb.write_string("p58_")
    sb.write_string(i.to_string())
    let s = sb.to_string()
    let m : Map[String, Int] = Map::new()
    m.set("a", i)
    m.set("b", i + 1)
    acc = acc + ai.length() + as_.length() + bs.length() + s.length() + m.length()
    i = i + 1
  }
  io_println(world, "p58a_ok:" + acc.to_string())
  0
}
EOF
P58A_REL_WASM="$TMP_DIR/p58a_rel.wasm"
P58A_DEV_WASM="$TMP_DIR/p58a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P58A_REL_WASM" "$TMP_DIR/p58a_regression.pion"
"$PIONC" build --target wasm32 -o "$P58A_DEV_WASM" "$TMP_DIR/p58a_regression.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p58a failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "p58a_ok:110890") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p58a bad output: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p58a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p58a (" + mode + "/" + rtLabel + "): " + out + " freed=" + freed + " leaked=0 OK");
' "$P58A_REL_WASM" @RT@ "release" -- "$P58A_DEV_WASM" @RT@ "dev"

echo "=== P59-FIX Regression: Cross-Package Release Inline Enum/Struct Shadowing (4 modes) + Symlink CLI Entrypoint ==="
P59_DIR="$TMP_DIR/p59fix_ws"
mkdir -p "$P59_DIR/xlib/src" "$P59_DIR/xapp/src"
cat > "$P59_DIR/xlib/pion.toml" <<'EOF'
[package]
name = "xlib"
version = "0.1.0"
EOF
cat > "$P59_DIR/xlib/src/lib.pion" <<'EOF'
pub enum Op {
  A
  B
  C
}

pub enum Flag {
  Unset
  Set(Bool)
}

pub enum Payload {
  Empty
  Text(String)
}

pub struct Frame {
  op : Op
  tag : Int
}

pub struct Header {
  magic : Int
  ver : Int
}

pub fn mk_op() -> Op {
  Op::C
}

pub fn mk_frame(t : Int) -> Frame {
  Frame::{ op: Op::C, tag: t }
}

pub fn mk_flag_true() -> Flag {
  Flag::Set(true)
}

pub fn mk_flag(b : Bool) -> Flag {
  Flag::Set(b)
}

pub fn mk_payload(s : String) -> Payload {
  Payload::Text(s)
}

pub fn mk_header(m : Int) -> Header {
  Header::{ magic: m, ver: 7 }
}
EOF
cat > "$P59_DIR/xapp/pion.toml" <<'EOF'
[package]
name = "xapp"
version = "0.1.0"

[dependencies]
xlib = { path = "../xlib" }
EOF
cat > "$P59_DIR/xapp/src/main.pion" <<'EOF'
import "xlib" as xlib

enum Op {
  C
  B
  A
}

struct Header {
  label : String
  magic : Int
  ver : Int
}

fn op_to_int(o : xlib::Op) -> Int {
  match o {
    xlib::Op::A => 1
    xlib::Op::B => 2
    xlib::Op::C => 3
  }
}

fn local_op_to_int(o : Op) -> Int {
  match o {
    Op::C => 10
    Op::B => 20
    Op::A => 30
  }
}

pub fn main(world : World) -> Int {
  let o = xlib::mk_op()
  let fr = xlib::mk_frame(42)
  let fl1 = xlib::mk_flag_true()
  let dyn_b = (fr.tag == 99)
  let fl2 = xlib::mk_flag(dyn_b)
  let pl = xlib::mk_payload("hi_" + (9).to_string())
  let h = xlib::mk_header(99)
  let lo = Op::C
  let lh = Header::{ label: "app", magic: 1, ver: 2 }
  let b1 = match fl1 {
    xlib::Flag::Set(v) => if v { 1 } else { 0 }
    xlib::Flag::Unset => -1
  }
  let b2 = match fl2 {
    xlib::Flag::Set(v) => if v { 1 } else { 0 }
    xlib::Flag::Unset => -1
  }
  let txt = match pl {
    xlib::Payload::Text(s) => s
    xlib::Payload::Empty => ""
  }
  let res = op_to_int(o).to_string() + ":" + op_to_int(fr.op).to_string() + ":" + fr.tag.to_string() + ":" + b1.to_string() + ":" + b2.to_string() + ":" + txt + ":" + h.magic.to_string() + ":" + h.ver.to_string() + ":" + local_op_to_int(lo).to_string() + ":" + lh.ver.to_string()
  io_println(world, res)
  0
}
EOF
P59_EXPECTED="3:3:42:1:0:hi_9:99:7:10:2"
P59_NAT_DEV="$TMP_DIR/p59_nat_dev"
P59_NAT_REL="$TMP_DIR/p59_nat_rel"
P59_WASM_DEV="$TMP_DIR/p59_wasm_dev.wasm"
P59_WASM_REL="$TMP_DIR/p59_wasm_rel.wasm"
"$PIONC" build -o "$P59_NAT_DEV" "$P59_DIR/xapp"
"$PIONC" build --release -o "$P59_NAT_REL" "$P59_DIR/xapp"
"$PIONC" build --target wasm32 -o "$P59_WASM_DEV" "$P59_DIR/xapp"
"$PIONC" build --release --target wasm32 -o "$P59_WASM_REL" "$P59_DIR/xapp"

for bin_spec in "native-dev:$P59_NAT_DEV" "native-rel:$P59_NAT_REL"; do
  label="${bin_spec%%:*}"
  bin_p="${bin_spec#*:}"
  got=$("$bin_p")
  if [ "$got" != "$P59_EXPECTED" ]; then
    echo "FAIL ($label): expected '$P59_EXPECTED', got '$got'"
    exit 1
  fi
  echo "  p59fix ($label): $got OK"
done

for wasm_spec in "wasm32-dev:$P59_WASM_DEV" "wasm32-rel:$P59_WASM_REL"; do
  label="${wasm_spec%%:*}"
  wasm_p="${wasm_spec#*:}"
  got=$(node "$PION_WASM_RT" "$wasm_p")
  if [ "$got" != "$P59_EXPECTED" ]; then
    echo "FAIL ($label): expected '$P59_EXPECTED', got '$got'"
    exit 1
  fi
  echo "  p59fix ($label): $got OK"
done

# Symlink CLI entrypoint regression (simulates macOS /tmp -> /private/tmp)
P59_SYMLINK="/tmp/p59_wasm_rt_link_$$.mjs"
ln -sf "$PION_WASM_RT" "$P59_SYMLINK"
got_sym=$(node "$P59_SYMLINK" "$P59_WASM_REL")
rm -f "$P59_SYMLINK"
if [ "$got_sym" != "$P59_EXPECTED" ]; then
  echo "FAIL (wasm32-symlink-cli): expected '$P59_EXPECTED', got '$got_sym'"
  exit 1
fi
echo "  p59fix (wasm32-symlink-cli): $got_sym OK"

# P61-FIX: Cross-package inlining must not shadow bare Option/Result constructors
# (None/Some/Ok/Err) with imported package custom enum variants of the same name.
P61_DIR="$TMP_DIR/p61_xpkg_enum_shadow"
mkdir -p "$P61_DIR/minilib/src" "$P61_DIR/app/src"
cat > "$P61_DIR/minilib/pion.toml" <<'EOF'
[package]
name = "minilib"
version = "0.1.0"
EOF
cat > "$P61_DIR/minilib/src/lib.pion" <<'EOF'
pub struct Caps {
  hay : String
  slots : Array[Int]
}

pub enum Pf {
  None
  Lit(Array[Int])
}

pub enum MyWrap {
  Some(Int)
  Ok(Int)
  Err(String)
}

pub fn mk_none(text : String) -> Option[Caps] {
  if text.length() == 999 {
    return Some(Caps::{ hay: text, slots: [1] })
  }
  None
}

pub fn mk_none2() -> Option[Caps] {
  None
}

pub fn mk_some(text : String) -> Option[Caps] {
  Some(Caps::{ hay: text, slots: [2] })
}

pub fn mk_ok(x : Int) -> Result[Int, String] {
  Ok(x)
}

pub fn mk_err(s : String) -> Result[Int, String] {
  Err(s)
}

pub fn mk_pf() -> Pf {
  Pf::None
}
EOF
cat > "$P61_DIR/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
minilib = { path = "../minilib" }
EOF
cat > "$P61_DIR/app/src/main.pion" <<'EOF'
import "minilib" as minilib

pub fn main(world : World) -> Int {
  let n1 = minilib::mk_none("abc").is_some()
  let n2 = minilib::mk_none2().is_some()
  let s1 = minilib::mk_some("hi").is_some()
  let okv = match minilib::mk_ok(7) {
    Ok(v) => v
    Err(_) => -1
  }
  let errv = match minilib::mk_err("e") {
    Ok(_) => ""
    Err(msg) => msg
  }
  let pfv = match minilib::mk_pf() {
    minilib::Pf::None => 1
    minilib::Pf::Lit(_) => 2
  }
  let b_str = fn(b : Bool) -> String { if b { "true" } else { "false" } }
  let res = b_str(n1) + ":" + b_str(n2) + ":" + b_str(s1) + ":" + okv.to_string() + ":" + errv + ":" + pfv.to_string()
  io_println(world, res)
  0
}
EOF
P61_EXPECTED="false:false:true:7:e:1"
P61_NAT_DEV="$TMP_DIR/p61_nat_dev"
P61_NAT_REL="$TMP_DIR/p61_nat_rel"
P61_WASM_DEV="$TMP_DIR/p61_wasm_dev.wasm"
P61_WASM_REL="$TMP_DIR/p61_wasm_rel.wasm"
"$PIONC" build -o "$P61_NAT_DEV" "$P61_DIR/app"
"$PIONC" build --release -o "$P61_NAT_REL" "$P61_DIR/app"
"$PIONC" build --target wasm32 -o "$P61_WASM_DEV" "$P61_DIR/app"
"$PIONC" build --release --target wasm32 -o "$P61_WASM_REL" "$P61_DIR/app"

for bin_spec in "native-dev:$P61_NAT_DEV" "native-rel:$P61_NAT_REL"; do
  label="${bin_spec%%:*}"
  bin_p="${bin_spec#*:}"
  got=$("$bin_p")
  if [ "$got" != "$P61_EXPECTED" ]; then
    echo "FAIL p61fix ($label): expected '$P61_EXPECTED', got '$got'"
    exit 1
  fi
  echo "  p61fix ($label): $got OK"
done

for wasm_spec in "wasm32-dev:$P61_WASM_DEV" "wasm32-rel:$P61_WASM_REL"; do
  label="${wasm_spec%%:*}"
  wasm_p="${wasm_spec#*:}"
  got=$(node "$PION_WASM_RT" "$wasm_p")
  if [ "$got" != "$P61_EXPECTED" ]; then
    echo "FAIL p61fix ($label): expected '$P61_EXPECTED', got '$got'"
    exit 1
  fi
  echo "  p61fix ($label): $got OK"
done

cat > "$TMP_DIR/p61a_regression.pion" <<'EOF'
fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn run_p61a() -> String {
  // 1. strbuf_push_int all boundary values (P63-A unified 0..99,999,999 fast path + 32-bit 2-digit loop + >32-bit + negative + INT64_MIN/MAX)
  let sb = StringBuilder()
  let min64 : Int64 = -9223372036854775807L - 1L
  let vals : Array[Int64] = [
    0L, 1L, 9L, 10L, 11L, 99L, 100L, 101L,
    999L, 1000L, 9999L, 10000L, 50020L, 99999L,
    100000L, 100001L, 100010L, 100100L, 999999L,
    1000000L, 1000009L, 6999999L, 9999999L,
    10000000L, 99999999L, 100000000L,
    2147483647L, 4294967295L,
    -1L, -9L, -10L, -99L, -100L, -99999L,
    min64, 9223372036854775807L,
  ]
  let mut i = 0
  while i < vals.length() {
    if i > 0 {
      sb.write_string(",")
    }
    sb.write_string(vals[i].to_string())
    i = i + 1
  }
  let got_nums = sb.to_string()
  let exp_nums = "0,1,9,10,11,99,100,101,999,1000,9999,10000,50020,99999,100000,100001,100010,100100,999999,1000000,1000009,6999999,9999999,10000000,99999999,100000000,2147483647,4294967295,-1,-9,-10,-99,-100,-99999,-9223372036854775808,9223372036854775807"
  must(got_nums == exp_nums, "strbuf_push_int mismatch: " + got_nums)

  // Also test exact capacity boundaries (initial cap=32; test remaining 5/6/7/8 bytes triggering slow/fast path)
  let mut pad = 24
  while pad <= 27 {
    let sbc = StringBuilder()
    let mut k_pad = 0
    while k_pad < pad {
      sbc.write_string("a")
      k_pad = k_pad + 1
    }
    sbc.write_string((1000009L).to_string())
    let sc = sbc.to_string()
    must(sc.length() == pad + 7 && sc.ends_with("1000009"), "cap boundary pad=" + pad.to_string())
    pad = pad + 1
  }
  let sb2 = StringBuilder()
  let mut j = 0
  while j < 40 {
    sb2.write_string((j * 2501).to_string())
    sb2.write_string(";")
    j = j + 1
  }
  let s2 = sb2.to_string()
  must(s2.starts_with("0;2501;5002;7503;10004;"), "sb2 prefix")
  must(s2.ends_with("95038;97539;"), "sb2 suffix")

  // 2. Empty Map[String, Int64] & Map[Int, String] keys()
  let em_s : Map[String, Int64] = Map([])
  must(em_s.keys().length() == 0, "empty str map keys")
  let em_i : Map[Int, String] = Map([])
  must(em_i.keys().length() == 0, "empty int map keys")

  // 3. Map[String, Int64] with deletes (tombstones) + 5000-entry grow + keys() + try_get
  let ms : Map[String, Int64] = Map([])
  let mut k = 0
  while k < 5000 {
    ms.set("k" + k.to_string(), k.to_int64() * 3L)
    k = k + 1
  }
  // Delete every 5th key (1000 tombstones, 4000 live)
  k = 0
  while k < 5000 {
    if k % 5 == 0 {
      ms.remove("k" + k.to_string())
    }
    k = k + 1
  }
  let ks_s = ms.keys()
  must(ks_s.length() == 4000, "str map keys len after remove")
  let mut sum_s : Int64 = 0L
  k = 0
  while k < ks_s.length() {
    let v = match ms.get(ks_s[k]) {
      Some(x) => x
      None => -1L
    }
    must(v >= 0L, "str map key must exist")
    sum_s = sum_s + v
    k = k + 1
  }
  // Verify deleted key returns None via inline map_try_get
  let miss = match ms.get("k0") {
    Some(_) => 1
    None => 0
  }
  must(miss == 0, "deleted key k0 must miss")

  // 4. Map[Int, String] with deletes + 5000-entry grow + keys() + try_get
  let mi : Map[Int, String] = Map([])
  k = 0
  while k < 5000 {
    mi.set(k, "v" + k.to_string())
    k = k + 1
  }
  k = 0
  while k < 5000 {
    if k % 4 == 0 {
      mi.remove(k)
    }
    k = k + 1
  }
  let ks_i = mi.keys()
  must(ks_i.length() == 3750, "int map keys len after remove")
  let mut sum_i : Int64 = 0L
  k = 0
  while k < ks_i.length() {
    let key = ks_i[k]
    let ok = match mi.get(key) {
      Some(sv) => sv == "v" + key.to_string()
      None => false
    }
    must(ok, "int map key mismatch")
    sum_i = sum_i + key.to_int64()
    k = k + 1
  }
  let miss_i = match mi.get(0) {
    Some(_) => 1
    None => 0
  }
  must(miss_i == 0, "deleted int key 0 must miss")

  sum_s.to_string() + ":" + sum_i.to_string()
}

pub fn main(world : World) -> Int {
  let res = run_p61a()
  io_println(world, res)
  0
}
EOF
P61A_REL_WASM="$TMP_DIR/p61a_rel.wasm"
P61A_DEV_WASM="$TMP_DIR/p61a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P61A_REL_WASM" "$TMP_DIR/p61a_regression.pion"
"$PIONC" build --target wasm32 -o "$P61A_DEV_WASM" "$TMP_DIR/p61a_regression.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p61a_regression.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const mod = new WebAssembly.Module(bytes);
const imps = WebAssembly.Module.imports(mod).map((x) => x.name);
if (imps.includes("pion_map_keys")) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): pion_map_keys must be pure-Wasm, not imported! imports=" + JSON.stringify(imps));
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const instance = await WebAssembly.instantiate(mod, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
// sum_s: 3 * (sum(0..4999) - sum(0,5,..,4995)) = 3 * (12497500 - 2497500) = 30000000
// sum_i: sum(0..4999) - sum(0,4,..,4996) = 12497500 - 3122500 = 9375000
if ((rc | 0) !== 0 || out !== "30000000:9375000") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p61a mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): p61a corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p61a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p61a (" + mode + "/" + rtLabel + "): " + out + " no-import(pion_map_keys) freed=" + freed + " leaked=0 OK");
' "$P61A_REL_WASM" @RT@ "release" -- "$P61A_DEV_WASM" @RT@ "dev"

echo "=== P62-A Regression: SWAR/ctz str_split1_emit + ABA-safe Zero-str_eq map_hint + No-BigInt mapGrow ==="
cat > "$TMP_DIR/p62a_regression.pion" <<'EOF'
fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn join_sep(xs : Array[String], sep : String) -> String {
  let sb = StringBuilder()
  let mut i = 0
  while i < xs.length() {
    if i > 0 {
      sb.write_string(sep)
    }
    sb.write_string(xs[i])
    i = i + 1
  }
  sb.to_string()
}

fn check_split_roundtrip(s : String, expected_count : Int) -> Unit {
  let parts = s.split(" ")
  must(parts.length() == expected_count, "split count mismatch for len=" + s.length().to_string())
  must(join_sep(parts, " ") == s, "split roundtrip mismatch for len=" + s.length().to_string())
}

fn make_probe_key(prefix : String, n : Int) -> String {
  // Forces fresh heap allocation of identical-size short string
  let sb = StringBuilder()
  sb.write_string(prefix)
  sb.write_string(n.to_string())
  sb.to_string()
}

fn run_p62a() -> String {
  // 1. split single-byte delimiter all boundaries: empty, no delim, 16 spaces, len 0..33,
  //    8B boundaries (0/7/8/15/16), multiple delims inside one 8B word, >4096B chunk boundary
  check_split_roundtrip("", 1)
  check_split_roundtrip("nodelim", 1)
  check_split_roundtrip("nodelim_longer_than_16_bytes", 1)
  check_split_roundtrip("                ", 17) // 16 consecutive spaces
  check_split_roundtrip("a b c d e f g h ", 9)  // multiple delims inside each 8B word
  check_split_roundtrip(" 1234567 1234567 1234567", 4) // delims at 0, 8, 16
  check_split_roundtrip("0123456 89abcde fghijkl", 3)   // delims at 7, 15

  // Length 0..33 with delimiters at every position mod 4
  let mut ln = 0
  while ln <= 33 {
    let sb = StringBuilder()
    let mut delims = 0
    let mut j = 0
    while j < ln {
      if j % 4 == 0 {
        sb.write_string(" ")
        delims = delims + 1
      } else {
        sb.write_string("x")
      }
      j = j + 1
    }
    check_split_roundtrip(sb.to_string(), delims + 1)
    ln = ln + 1
  }

  // > 4096B chunk boundary split (crosses 4096B and 8192B chunk boundaries)
  let big_sb = StringBuilder()
  let mut bi = 0
  while bi < 1200 {
    if bi > 0 {
      big_sb.write_string(" ")
    }
    big_sb.write_string("tok_")
    big_sb.write_string(bi.to_string())
    bi = bi + 1
  }
  let big_str = big_sb.to_string()
  must(big_str.length() > 9000, "big_str > 9000B")
  let big_parts = big_str.split(" ")
  must(big_parts.length() == 1200, "big_parts len == 1200")
  must(big_parts[0] == "tok_0" && big_parts[511] == "tok_511" && big_parts[1199] == "tok_1199", "big_parts ends")

  // 2. Map hint ABA stress: 64 rounds of try_get hit -> drop old key -> same-size new key reuses slab -> set/get
  let m : Map[String, Int64] = Map([])
  let mut r = 0
  while r < 64 {
    let ka = make_probe_key("ab_", 100 + r)
    let kb = make_probe_key("cd_", 100 + r)
    m.set(ka, r.to_int64() * 10L + 1L)
    m.set(kb, r.to_int64() * 10L + 2L)
    // Populate map_hint with a temporary key that is immediately dropped before allocating a same-size different key
    let mut got_a : Int64 = -1L
    {
      let tmp_a = make_probe_key("ab_", 100 + r)
      got_a = match m.get(tmp_a) {
        Some(v) => v
        None => -1L
      }
    }
    must(got_a == r.to_int64() * 10L + 1L, "aba got_a")
    // Now tmp_a is freed back to slab; allocate same-size tmp_b ("cd_...") which reuses tmp_a's slab address!
    {
      let tmp_b = make_probe_key("cd_", 100 + r)
      m.set(tmp_b, r.to_int64() * 10L + 9L)
    }
    // Verify ka was NOT overwritten by stale map_hint!
    let check_a = match m.get(ka) {
      Some(v) => v
      None => -1L
    }
    let check_b = match m.get(kb) {
      Some(v) => v
      None => -1L
    }
    must(check_a == r.to_int64() * 10L + 1L, "aba ka corrupted!")
    must(check_b == r.to_int64() * 10L + 9L, "aba kb wrong!")
    r = r + 1
  }

  // remove + re-set + clear + re-set
  let kr = make_probe_key("ab_", 105)
  let _ = m.get(kr)
  m.remove(kr)
  must(match m.get(kr) { Some(_) => false; None => true }, "removed key must miss")
  m.set(kr, 777L)
  must(match m.get(kr) { Some(v) => v == 777L; None => false }, "re-set after remove")
  let _ = m.get(kr)
  m.clear()
  must(m.length() == 0, "map len 0 after clear")
  m.set(kr, 888L)
  must(match m.get(kr) { Some(v) => v == 888L; None => false }, "re-set after clear")

  // 3. Multi-grow (0 -> 16 -> 32 -> ... -> 4096) for both Map[String, Int64] and Map[Int, String]
  let ms : Map[String, Int64] = Map([])
  let mut i = 0
  while i < 2048 {
    // Test short keys of lengths 1..10 (overlapping 4B/2B/1B hash + 8B loop)
    let ks = "k" + i.to_string()
    ms.set(ks, i.to_int64() * 5L)
    i = i + 1
  }
  let mut sum_s : Int64 = 0L
  i = 0
  while i < 2048 {
    let ks = "k" + i.to_string()
    let v = match ms.get(ks) {
      Some(x) => x
      None => -1L
    }
    must(v == i.to_int64() * 5L, "ms grow lookup mismatch")
    sum_s = sum_s + v
    i = i + 1
  }

  let mi : Map[Int, String] = Map([])
  i = 0
  while i < 2048 {
    mi.set(i * 17, "v" + i.to_string())
    i = i + 1
  }
  let mut ok_i = 0
  i = 0
  while i < 2048 {
    let hit = match mi.get(i * 17) {
      Some(s) => s == "v" + i.to_string()
      None => false
    }
    must(hit, "mi grow lookup mismatch")
    ok_i = ok_i + 1
    i = i + 1
  }

  sum_s.to_string() + ":" + ok_i.to_string() + ":" + big_parts.length().to_string()
}

pub fn main(world : World) -> Int {
  let res = run_p62a()
  io_println(world, res)
  0
}
EOF
P62A_REL_WASM="$TMP_DIR/p62a_rel.wasm"
P62A_DEV_WASM="$TMP_DIR/p62a_dev.wasm"
"$PIONC" build --release --target wasm32 -o "$P62A_REL_WASM" "$TMP_DIR/p62a_regression.pion"
"$PIONC" build --target wasm32 -o "$P62A_DEV_WASM" "$TMP_DIR/p62a_regression.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p62a_regression.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);

const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
// sum_s: 5 * (2047 * 2048 / 2) = 10480640
if ((rc | 0) !== 0 || out !== "10480640:2048:1200") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p62a mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0, freed = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + mode + "/" + rtLabel + "): p62a corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  } else if (magic === 0x46524545) {
    freed++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): p62a leaked=" + leaked + " (freed=" + freed + ")");
  process.exit(1);
}
console.log("  p62a (" + mode + "/" + rtLabel + "): " + out + " freed=" + freed + " leaked=0 OK");
' "$P62A_REL_WASM" @RT@ "release" -- "$P62A_DEV_WASM" @RT@ "dev"

echo "=== P65-A: --wasm-names Custom Section (Function Names) & CAS Isolation ==="
P65A_DIR="$TMP_DIR/p65a_ws"
mkdir -p "$P65A_DIR/p65a_lib/src" "$P65A_DIR/p65a_app/src"
cat > "$P65A_DIR/p65a_lib/pion.toml" <<'EOF'
[package]
name = "p65a_lib"
version = "0.1.0"
EOF
cat > "$P65A_DIR/p65a_lib/src/lib.pion" <<'EOF'
pub fn compute_mix(n : Int) -> String {
  let m : Map[String, Int] = Map([])
  let mut acc = 0
  let mut i = 0
  while i < n {
    let k = "k" + i.to_string()
    m.set(k, i * 3 + 1)
    acc = acc + match m.get(k) {
      Some(v) => v
      None => 0
    }
    i = i + 1
  }
  "mix:" + acc.to_string() + ":" + m.length().to_string()
}
EOF
cat > "$P65A_DIR/p65a_app/pion.toml" <<'EOF'
[package]
name = "p65a_app"
version = "0.1.0"

[dependencies]
p65a_lib = { path = "../p65a_lib" }
EOF
cat > "$P65A_DIR/p65a_app/src/main.pion" <<'EOF'
import "p65a_lib"

pub fn main(world : World) -> Int {
  let s = p65a_lib::compute_mix(32)
  io_println(world, s)
  0
}
EOF

P65A_NONAMES_1="$TMP_DIR/p65a_nonames_1.wasm"
P65A_NAMES_1="$TMP_DIR/p65a_names_1.wasm"
P65A_NONAMES_2="$TMP_DIR/p65a_nonames_2.wasm"
P65A_NAMES_2="$TMP_DIR/p65a_names_2.wasm"
"$PIONC" build --release --target wasm32 -o "$P65A_NONAMES_1" "$P65A_DIR/p65a_app"
"$PIONC" build --release --target wasm32 --wasm-names -o "$P65A_NAMES_1" "$P65A_DIR/p65a_app"
"$PIONC" build --release --target wasm32 -o "$P65A_NONAMES_2" "$P65A_DIR/p65a_app"
"$PIONC" build --release --target wasm32 --wasm-names -o "$P65A_NAMES_2" "$P65A_DIR/p65a_app"

P65A_RUN_OUT=$("$PIONC" run --release --target wasm32 --wasm-names "$P65A_DIR/p65a_app")
if [ "$P65A_RUN_OUT" != "mix:1520:32" ]; then
  echo "FAIL: pionc run --wasm-names output mismatch: '$P65A_RUN_OUT'" >&2
  exit 1
fi

node --input-type=module -e '
import fs from "node:fs";
import { pathToFileURL } from "node:url";

const [nonames1Path, names1Path, nonames2Path, names2Path, rtPath] = process.argv.slice(1);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

const bNo1 = fs.readFileSync(nonames1Path);
const bYes1 = fs.readFileSync(names1Path);
const bNo2 = fs.readFileSync(nonames2Path);
const bYes2 = fs.readFileSync(names2Path);

for (const [label, b] of [["nonames1", bNo1], ["names1", bYes1], ["nonames2", bNo2], ["names2", bYes2]]) {
  if (!WebAssembly.validate(b)) {
    console.error("FAIL: WebAssembly.validate() failed for " + label);
    process.exit(1);
  }
}

// CAS isolation checks
if (!bNo1.equals(bNo2)) {
  console.error("FAIL: nonames1 and nonames2 differ (CAS pollution)");
  process.exit(1);
}
if (!bYes1.equals(bYes2)) {
  console.error("FAIL: names1 and names2 differ (CAS pollution)");
  process.exit(1);
}

const modNo = new WebAssembly.Module(bNo1);
const modYes = new WebAssembly.Module(bYes1);
const secsNo = WebAssembly.Module.customSections(modNo, "name");
const secsYes = WebAssembly.Module.customSections(modYes, "name");
if (secsNo.length !== 0) {
  console.error("FAIL: expected 0 name sections without --wasm-names, got " + secsNo.length);
  process.exit(1);
}
if (secsYes.length !== 1) {
  console.error("FAIL: expected 1 name section with --wasm-names, got " + secsYes.length);
  process.exit(1);
}

// Count total functions (imports + defined) from binary to verify bounds
function readU32(u8, st) {
  let res = 0, shift = 0;
  while (true) {
    const byte = u8[st.off++];
    res |= (byte & 0x7f) << shift;
    if ((byte & 0x80) === 0) break;
    shift += 7;
  }
  return res >>> 0;
}

let definedFuncCount = 0;
{
  const st = { off: 8 };
  while (st.off < bYes1.length) {
    const id = bYes1[st.off++];
    const sz = readU32(bYes1, st);
    const end = st.off + sz;
    if (id === 3) {
      definedFuncCount = readU32(bYes1, st);
    }
    st.off = end;
  }
}
const importFuncCount = WebAssembly.Module.imports(modYes).filter(i => i.kind === "function").length;
const totalFuncs = importFuncCount + definedFuncCount;

// Parse name custom section subsection 1 (Function Names)
const nameBytes = new Uint8Array(secsYes[0]);
const st = { off: 0 };
let foundSub1 = false;
const fnNames = [];
while (st.off < nameBytes.length) {
  const subId = nameBytes[st.off++];
  const subLen = readU32(nameBytes, st);
  const subEnd = st.off + subLen;
  if (subId === 1) {
    foundSub1 = true;
    const cnt = readU32(nameBytes, st);
    if (cnt === 0) {
      console.error("FAIL: name subsection 1 has 0 entries");
      process.exit(1);
    }
    let prevIdx = -1;
    for (let k = 0; k < cnt; k++) {
      const idx = readU32(nameBytes, st);
      if (idx <= prevIdx || idx >= totalFuncs) {
        console.error("FAIL: invalid func_idx in name section: idx=" + idx + " prev=" + prevIdx + " total=" + totalFuncs);
        process.exit(1);
      }
      prevIdx = idx;
      const nlen = readU32(nameBytes, st);
      const name = Buffer.from(nameBytes.subarray(st.off, st.off + nlen)).toString("utf8");
      st.off += nlen;
      if (name.length === 0) {
        console.error("FAIL: empty function name at idx=" + idx);
        process.exit(1);
      }
      fnNames.push({ idx, name });
    }
    if (st.off !== subEnd) {
      console.error("FAIL: trailing bytes in name subsection 1:", st.off, "!==", subEnd);
      process.exit(1);
    }
  }
  st.off = subEnd;
}
if (!foundSub1) {
  console.error("FAIL: name custom section missing subsection 1 (Function Names)");
  process.exit(1);
}
const hasUserFn = fnNames.some(e => e.name.includes("compute_mix") || e.name === "main");
const hasRtFn = fnNames.some(e => e.name.startsWith("pion_") || e.name.startsWith("__pion_"));
if (!hasUserFn || !hasRtFn) {
  console.error("FAIL: expected user and runtime names in name section, got:", fnNames.slice(0, 20));
  process.exit(1);
}

// Run both modules and verify identical output and zero RC leak
async function runAndCheck(bytes, label) {
  const lines = [];
  const rt = createPionRuntime({
    print: (s) => lines.push(s),
    println: (s) => lines.push(s + "\n"),
  });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  const out = lines.join("").trim();
  if ((rc | 0) !== 0 || out !== "mix:1520:32") {
    console.error("FAIL (" + label + "): mismatch rc=" + rc + " out=" + JSON.stringify(out));
    process.exit(1);
  }
  const dv = new DataView(instance.exports.memory.buffer);
  const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
  const hp = dv.getUint32(ctl + 36, true);
  const hb = dv.getUint32(ctl + 44, true);
  let cur = hb, leaked = 0;
  while (cur + 8 <= hp) {
    const sz = dv.getUint32(cur, true);
    const magic = dv.getUint32(cur + 4, true);
    if (sz < 16 || cur + sz > hp) {
      console.error("FAIL (" + label + "): corrupt heap block at", cur, "sz=", sz);
      process.exit(1);
    }
    if (magic === 0x50494f4e) {
      const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
      if ((flags & 2) === 0) leaked++;
    }
    cur += sz;
  }
  if (leaked !== 0) {
    console.error("FAIL (" + label + "): leaked=" + leaked);
    process.exit(1);
  }
  return out;
}
await runAndCheck(bNo1, "nonames");
await runAndCheck(bYes1, "names");
console.log("  p65a_wasm_names: OK (nonames=" + bNo1.length + "B, names=" + bYes1.length + "B, entries=" + fnNames.length + "/" + totalFuncs + ", leaked=0)");
' "$P65A_NONAMES_1" "$P65A_NAMES_1" "$P65A_NONAMES_2" "$P65A_NAMES_2" "$PION_WASM_RT"

echo "=== P66-A: Array with_capacity(>480B) rawAlloc + Map Hint Single-Branch Fast-Path ==="
cat > "$TMP_DIR/p66a_regression.pion" <<'EOF'
struct Point {
  x : Double
  y : Double
}

fn test_large_arrays() -> Int64 {
  // > 480 B capacity forces JS pion_arr_new path (rawAlloc without zero-fill)
  let ai : Array[Int] = Array::with_capacity(2000)
  let as_ : Array[String] = Array::with_capacity(2000)
  let ap : Array[Point] = Array::with_capacity(2000)
  let mut i = 0
  while i < 2000 {
    ai.push(i * 3 + 1)
    as_.push("s" + i.to_string())
    ap.push(Point::{ x: i.to_double() * 0.5, y: i.to_double() * 1.5 })
    i = i + 1
  }
  let mut sum : Int64 = 0L
  i = 0
  while i < 2000 {
    sum = sum + ai[i].to_int64() + as_[i].length().to_int64() + (ap[i].x + ap[i].y).to_int().to_int64()
    i = i + 1
  }
  sum
}

fn run_map_hint_round(ms : Map[String, Int64], mo : Map[String, String], r : Int) -> Int64 {
  let mut acc : Int64 = 0L
  let mut i = 0
  while i < 128 {
    let k = "key_" + i.to_string()
    // get populates map_hint; immediate set hits map_hint fast path
    let cur = match ms.get(k) { Some(v) => v; None => 0L }
    ms.set(k, cur + 10L)
    let old_s = match mo.get(k) { Some(s) => s; None => "" }
    mo.set(k, "v" + r.to_string() + "_" + i.to_string())
    acc = acc + cur + old_s.length().to_int64()
    i = i + 1
  }
  acc
}

fn test_map_hint_paths() -> Int64 {
  // Scalar value Map (val_is_obj == 0) + Object value Map (val_is_obj == 1)
  let ms : Map[String, Int64] = Map([])
  let mo : Map[String, String] = Map([])
  let mut i = 0
  while i < 128 {
    let k = "key_" + i.to_string()
    ms.set(k, i.to_int64())
    mo.set(k, "val_" + i.to_string())
    i = i + 1
  }
  let mut acc : Int64 = 0L
  acc = acc + run_map_hint_round(ms, mo, 0)
  acc = acc + run_map_hint_round(ms, mo, 1)
  acc = acc + run_map_hint_round(ms, mo, 2)
  acc = acc + run_map_hint_round(ms, mo, 3)
  i = 0
  while i < 128 {
    let k = "key_" + i.to_string()
    acc = acc + match ms.get(k) { Some(v) => v; None => 0L }
    acc = acc + match mo.get(k) { Some(s) => s.length().to_int64(); None => 0L }
    i = i + 1
  }
  acc
}

pub fn main(world : World) -> Int {
  let arr_sum = test_large_arrays()
  let map_sum = test_map_hint_paths()
  io_println(world, arr_sum.to_string() + ":" + map_sum.to_string())
  0
}
EOF
P66A_WASM="$TMP_DIR/p66a_regression.wasm"
"$PIONC" build --release --target wasm32 -o "$P66A_WASM" "$TMP_DIR/p66a_regression.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const [wasmPath, rtPath] = process.argv.slice(1);
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + rtLabel + "): p66a_regression.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);
const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out.split(":").length !== 2) {
  console.error("FAIL (" + rtLabel + "): p66a unexpected output rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
const [arrSum, mapSum] = out.split(":");
// arrSum: sum_{i=0..1999} (3i+1 + len("s"+i) + 2i) = 10005890
if (arrSum !== "10005890") {
  console.error("FAIL (" + rtLabel + "): p66a arrSum mismatch: expected 10005890, got " + arrSum);
  process.exit(1);
}
// mapSum: 5 * sum(0..127) + (0+10+20+30+40)*128 + len_sum
// sum(0..127)=8128; 5*8128 + 100*128 = 40640 + 12800 = 53440
// old_s lengths: r=0 ("val_i": 10*5+90*6+28*7=786), r=1..3 + final (4 * "vR_i": 4*(10*4+90*5+28*6)=4*658=2632) => 53440+786+2632 = 56858
if (mapSum !== "56858") {
  console.error("FAIL (" + rtLabel + "): p66a mapSum mismatch: expected 56858, got " + mapSum);
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + rtLabel + "): p66a corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + rtLabel + "): p66a leaked=" + leaked);
  process.exit(1);
}
console.log("  p66a (" + rtLabel + "): out=" + out + " leaked=0 OK");
' "$P66A_WASM" @RT@

# ── P69-A: 8B SWAR str_split1_emit + hoisted Slab bump & Map try_get/set + ABA safety ──
echo "=== P69-A: SWAR str_split1_emit (>9000B multi-chunk, 0..16B, edges) + Map try_get/set & ABA (Node + Web leaked=0) ==="
P69A_SRC="$TMP_DIR/p69a_regression.pion"
P69A_WASM="$TMP_DIR/p69a_regression.wasm"
cat > "$P69A_SRC" << 'P69A_EOF'
fn make_key(a : String, b : String) -> String {
  a + b
}

fn trigger_aba_probe(m : Map[String, Int64]) -> Int64 {
  let s1 = make_key("k0", "01")
  match m.get(s1) {
    Some(v) => v
    None => -1L
  }
}

pub fn main(world : World) -> Int {
  // 1. Edge cases: consecutive delims, leading/trailing delims, lengths 0..16
  let edge = ",a,,bc,def,ghij,klmno,pqrstu,vwxyz01,23456789,abcdefghi,0123456789,abcdefghijk,0123456789ab,abcdefghijklm,0123456789abcd,abcdefghijklmno,0123456789abcdef,"
  let eparts = edge.split(",")
  let mut elen_sum = 0
  let mut ei = 0
  while ei < eparts.length() {
    elen_sum = elen_sum + eparts[ei].length()
    ei = ei + 1
  }

  // 2. Multi-chunk (>9000B, crosses 4096B chunk boundary twice) with 0..16B segments
  let sb = StringBuilder::new()
  let mut r = 0
  while r < 60 {
    sb.write_string(edge)
    r = r + 1
  }
  let big = sb.to_string()
  let bparts = big.split(",")
  let mut blen_sum = 0
  let mut bi = 0
  while bi < bparts.length() {
    blen_sum = blen_sum + bparts[bi].length()
    bi = bi + 1
  }

  // 3. Map[String, Int64] try_get -> set hint hit, first-time insert, and ABA key reuse
  let m : Map[String, Int64] = Map::new()
  m.set("k001", 100L)
  let probed = trigger_aba_probe(m)
  // s1 ("k001") was just freed to cls=1 freelist; allocate same-size s2 ("k999")
  let s2 = make_key("k9", "99")
  m.set(s2, 200L)
  let v1 = match m.get("k001") { Some(v) => v; None => -1L }
  let v2 = match m.get("k999") { Some(v) => v; None => -1L }
  let mlen_aba = m.length()

  // Word-count style try_get -> set loop (short + long keys)
  let wc : Map[String, Int64] = Map::new()
  let mut wi = 0
  while wi < bparts.length() {
    let w = bparts[wi]
    let cur = match wc.get(w) { Some(v) => v; None => 0L }
    wc.set(w, cur + 1L)
    wi = wi + 1
  }
  let mut wc_sum = 0L
  let wkeys = wc.keys()
  let mut ki = 0
  while ki < wkeys.length() {
    wc_sum = wc_sum + match wc.get(wkeys[ki]) { Some(v) => v; None => 0L }
    ki = ki + 1
  }

  // 4. Map[String, String] object value update via hint + non-hint
  let ms : Map[String, String] = Map::new()
  let mut si = 0
  while si < 32 {
    let k = "key_" + si.to_string()
    ms.set(k, "v0_" + si.to_string())
    si = si + 1
  }
  let mut slen_sum = 0
  si = 0
  while si < 32 {
    let k = "key_" + si.to_string()
    match ms.get(k) {
      Some(old_v) => {
        slen_sum = slen_sum + old_v.length()
        ms.set(k, "v1_" + si.to_string())
      }
      None => ()
    }
    si = si + 1
  }
  si = 0
  while si < 32 {
    let k = "key_" + si.to_string()
    match ms.get(k) {
      Some(v) => slen_sum = slen_sum + v.length()
      None => ()
    }
    si = si + 1
  }

  io_println(
    world,
    eparts.length().to_string() + ":" + elen_sum.to_string() + ":" +
    bparts.length().to_string() + ":" + blen_sum.to_string() + ":" +
    probed.to_string() + ":" + v1.to_string() + ":" + v2.to_string() + ":" +
    mlen_aba.to_string() + ":" + wc.length().to_string() + ":" +
    wc_sum.to_string() + ":" + slen_sum.to_string(),
  )
  0
}
P69A_EOF
"$PIONC" build --release --target wasm32 -o "$P69A_WASM" "$P69A_SRC"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const [wasmPath, rtPath] = process.argv.slice(1);
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + rtLabel + "): p69a_regression.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);
const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
// edge: 18 commas => 19 parts, sum(1..16)=136
// big = 60 * edge: 60*18=1080 commas => 1081 parts, sum = 60*136 = 8160
// ABA: probed=100, v1=100, v2=200, mlen_aba=2
// wc: 17 distinct keys (empty + 16 non-empty), wc_sum = 1081
// ms: 32 keys ("v0_0".."v0_31" + "v1_0".."v1_31"): 2 * (10*4 + 22*5) = 2 * 150 = 300
const expected = "19:136:1081:8160:100:100:200:2:17:1081:300";
if ((rc | 0) !== 0 || out !== expected) {
  console.error("FAIL (" + rtLabel + "): p69a mismatch: expected=" + expected + " got=" + JSON.stringify(out) + " rc=" + rc);
  process.exit(1);
}
const dv = new DataView(instance.exports.memory.buffer);
const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
const hp = dv.getUint32(ctl + 36, true);
const hb = dv.getUint32(ctl + 44, true);
let cur = hb, leaked = 0;
while (cur + 8 <= hp) {
  const sz = dv.getUint32(cur, true);
  const magic = dv.getUint32(cur + 4, true);
  if (sz < 16 || cur + sz > hp) {
    console.error("FAIL (" + rtLabel + "): p69a corrupt heap block at", cur, "sz=", sz);
    process.exit(1);
  }
  if (magic === 0x50494f4e) {
    const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
    if ((flags & 2) === 0) leaked++;
  }
  cur += sz;
}
if (leaked !== 0) {
  console.error("FAIL (" + rtLabel + "): p69a leaked=" + leaked);
  process.exit(1);
}
console.log("  p69a (" + rtLabel + "): out=" + out + " leaked=0 OK");
' "$P69A_WASM" @RT@
flush_each_rt
) > "$TMP_DIR/seg4.log" 2>&1 &
SEG_PIDS="$SEG_PIDS $!"

SEG_N=0
SEG_RC=0
for P in $SEG_PIDS; do
  SEG_N=$((SEG_N + 1))
  wait "$P" || { SEG_RC=1; echo "FAIL: P29-C section group $SEG_N" >&2; }
  cat "$TMP_DIR/seg$SEG_N.log"
done
SEG_PIDS=""
[ "$SEG_RC" = 0 ]

# Reuses the full_features program built by section [4/5].
FULL_WASM="$TMP_DIR/full_features.wasm"


# Wave 2 sections are independent (Wave 1 completed and full_features.{pion,wasm} exist).
# Run them as four concurrent groups sharing the CAS.
(
EACH_RT_BATCH="$TMP_DIR/erb5"; _ERB_N=0; mkdir -p "$EACH_RT_BATCH"
echo "=== P82-C: Wasm32 Bidirectional Runtime ABI Handshake (PION_WASM_RT_ABI = 6, dev + --release) ==="
FULL_REL_WASM="$TMP_DIR/full_features_rel.wasm"
"$PIONC" build --release --target wasm32 -o "$FULL_REL_WASM" "$TMP_DIR/full_features.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const [wasmPath, rtPath, modeLabel] = process.argv.slice(1);
const rtLabel = path.basename(rtPath) + "/" + modeLabel;
const mod = await import(pathToFileURL(rtPath).href);
const { createPionRuntime, PION_WASM_RT_ABI } = mod;
if (PION_WASM_RT_ABI !== 6) {
  console.error("FAIL (" + rtLabel + "): expected PION_WASM_RT_ABI === 6, got", PION_WASM_RT_ABI);
  process.exit(1);
}
const bytes = fs.readFileSync(wasmPath);

// 1. Normal instantiation & ABI export check
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
const abiExp = instance.exports.__pion_wasm_rt_abi;
if (!abiExp || abiExp.value !== 6) {
  console.error("FAIL (" + rtLabel + "): expected __pion_wasm_rt_abi.value === 6, got", abiExp);
  process.exit(1);
}
rt.bindExports(instance.exports);
const rc = instance.exports.main(0, 0n);
if ((rc | 0) !== 0 || lines.join("").trim() !== "p29c_full_features ok") {
  console.error("FAIL (" + rtLabel + "): normal run failed: rc=" + rc + " out=" + JSON.stringify(lines.join("")));
  process.exit(1);
}

// 2a. Forward guard: forged mismatched ABI versions (v1..v5) must throw in bindExports
for (const badVer of [1, 2, 3, 4, 5]) {
  const rtBad = createPionRuntime();
  const forged = { ...instance.exports, __pion_wasm_rt_abi: { value: badVer } };
  let threw = false;
  try {
    rtBad.bindExports(forged);
  } catch (err) {
    threw = String(err && err.message ? err.message : err).includes("Pion Wasm runtime ABI mismatch");
  }
  if (!threw) {
    console.error("FAIL (" + rtLabel + "): bindExports did not throw ABI mismatch for forged v" + badVer);
    process.exit(1);
  }
}

// 2b. Forward guard: missing __pion_wasm_rt_abi (legacy .wasm) must throw in bindExports
{
  const rtLegacy = createPionRuntime();
  const legacyExp = { ...instance.exports };
  delete legacyExp.__pion_wasm_rt_abi;
  let threw = false;
  try {
    rtLegacy.bindExports(legacyExp);
  } catch (err) {
    threw = String(err && err.message ? err.message : err).includes("Pion Wasm runtime ABI mismatch");
  }
  if (!threw) {
    console.error("FAIL (" + rtLabel + "): bindExports did not throw ABI mismatch for missing __pion_wasm_rt_abi");
    process.exit(1);
  }
}

// 3a. Reverse guard (v6 module + stale v5 host): missing __pion_rt_abi_v6 must fail instantiate with WebAssembly.LinkError
{
  const rtStale = createPionRuntime();
  const staleImports = { ...rtStale.imports, pion_rt: { ...rtStale.imports.pion_rt, __pion_rt_abi_v5: () => {} } };
  delete staleImports.pion_rt.__pion_rt_abi_v6;
  let okLinkErr = false;
  try {
    await WebAssembly.instantiate(bytes, staleImports);
  } catch (err) {
    okLinkErr = (err instanceof WebAssembly.LinkError) && String(err.message || err).includes("__pion_rt_abi_v6");
  }
  if (!okLinkErr) {
    console.error("FAIL (" + rtLabel + "): stale v5 runtime did not throw WebAssembly.LinkError mentioning __pion_rt_abi_v6");
    process.exit(1);
  }
}

// 3b. Cross-direction guard (legacy v5 module + v6 host): module importing pion_rt.__pion_rt_abi_v5 must fail with WebAssembly.LinkError
{
  const v3ModBytes = new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
    0x02, 0x1c, 0x01,
      0x07, 0x70, 0x69, 0x6f, 0x6e, 0x5f, 0x72, 0x74,
      0x10, 0x5f, 0x5f, 0x70, 0x69, 0x6f, 0x6e, 0x5f, 0x72, 0x74, 0x5f, 0x61, 0x62, 0x69, 0x5f, 0x76, 0x35,
      0x00, 0x00,
  ]);
  const rtNew = createPionRuntime();
  let okV3LinkErr = false;
  try {
    await WebAssembly.instantiate(v3ModBytes, rtNew.imports);
  } catch (err) {
    okV3LinkErr = (err instanceof WebAssembly.LinkError) && String(err.message || err).includes("__pion_rt_abi_v5");
  }
  if (!okV3LinkErr) {
    console.error("FAIL (" + rtLabel + "): v6 runtime did not reject legacy v5 module with WebAssembly.LinkError");
    process.exit(1);
  }
}

// 4. P82-E rawAlloc / pion_arr_new int32 overflow guard: 1n << 28n elements x 8B must throw exceeds wasm32 limit
{
  let threwOverflow = false;
  try {
    rt.imports.pion_rt.pion_arr_new(1n << 28n, 0);
  } catch (err) {
    threwOverflow = String(err && err.message ? err.message : err).includes("exceeds wasm32 limit");
  }
  if (!threwOverflow) {
    console.error("FAIL (" + rtLabel + "): pion_arr_new(1n << 28n, 0) did not throw exceeds wasm32 limit");
    process.exit(1);
  }
}

console.log("  p82c ABI handshake (" + rtLabel + "): v3 ok + forward v1/v2/missing guard + reverse/v2 LinkError + P82-E overflow guard OK");
' "$FULL_WASM" @RT@ "dev" -- "$FULL_REL_WASM" @RT@ "release"

echo "=== Wave 2 PR-E: wasm-opt / moon-wasm-opt / PION_WASM_OPT Discovery, CAS Fingerprint & Doctor ==="
WOPT_DIR="$TMP_DIR/wopt_discovery"
WOPT_CAS="$WOPT_DIR/cas"
WOPT_PATH_BIN="$WOPT_DIR/path_bin"
WOPT_HOME="$WOPT_DIR/fake_home"
mkdir -p "$WOPT_CAS" "$WOPT_PATH_BIN" "$WOPT_HOME/.moon/bin" "$WOPT_DIR/pkg/src"
cat > "$WOPT_DIR/pkg/pion.toml" <<'EOF'
[package]
name = "wopt_probe"
version = "0.1.0"
EOF
cat > "$WOPT_DIR/pkg/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, "wopt_probe_ok")
  0
}
EOF

make_fake_wopt() {
  _dst="$1"
  _ver="$2"
  _log="$3"
  cat > "$_dst" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  echo "$_ver"
  exit 0
fi
IN=""
OUT=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) OUT="\$2"; shift 2 ;;
    -*) shift ;;
    *) IN="\$1"; shift ;;
  esac
done
printf '%s\n' "$_ver" >> "$_log"
cp "\$IN" "\$OUT"
EOF
  chmod +x "$_dst"
}

WOPT_LOG="$WOPT_DIR/calls.log"
: > "$WOPT_LOG"
make_fake_wopt "$WOPT_HOME/.moon/bin/moon-wasm-opt" "moon-wasm-opt-home-v1" "$WOPT_LOG"

# 1. Fallback to $HOME/.moon/bin/moon-wasm-opt when PATH has neither wasm-opt nor moon-wasm-opt
DOC_HOME=$(HOME="$WOPT_HOME" PATH="$WOPT_PATH_BIN" PION_WASM_OPT="" PION_NO_WASM_OPT="" "$PIONC" doctor --json || true)
printf '%s' "$DOC_HOME" | grep -q "moon-wasm-opt" || {
  echo "FAIL: doctor did not discover \$HOME/.moon/bin/moon-wasm-opt: $DOC_HOME" >&2
  exit 1
}
HOME="$WOPT_HOME" PATH="$WOPT_PATH_BIN:/usr/bin:/bin" PION_WASM_OPT="" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_home.wasm" "$WOPT_DIR/pkg" >/dev/null
grep -q "moon-wasm-opt-home-v1" "$WOPT_LOG" || {
  echo "FAIL: build --release did not invoke \$HOME/.moon/bin/moon-wasm-opt" >&2
  exit 1
}

# 2. PATH moon-wasm-opt overrides $HOME fallback; PATH wasm-opt overrides moon-wasm-opt
make_fake_wopt "$WOPT_PATH_BIN/moon-wasm-opt" "moon-wasm-opt-path-v1" "$WOPT_LOG"
DOC_PATH_MOON=$(HOME="$WOPT_HOME" PATH="$WOPT_PATH_BIN" PION_WASM_OPT="" PION_NO_WASM_OPT="" "$PIONC" doctor --json || true)
printf '%s' "$DOC_PATH_MOON" | grep -q "$WOPT_PATH_BIN/moon-wasm-opt" || {
  echo "FAIL: doctor did not prefer PATH moon-wasm-opt: $DOC_PATH_MOON" >&2
  exit 1
}
make_fake_wopt "$WOPT_PATH_BIN/wasm-opt" "wasm-opt-path-v1" "$WOPT_LOG"
DOC_PATH_WOPT=$(HOME="$WOPT_HOME" PATH="$WOPT_PATH_BIN" PION_WASM_OPT="" PION_NO_WASM_OPT="" "$PIONC" doctor --json || true)
printf '%s' "$DOC_PATH_WOPT" | grep -q "$WOPT_PATH_BIN/wasm-opt" || {
  echo "FAIL: doctor did not prefer PATH wasm-opt over moon-wasm-opt: $DOC_PATH_WOPT" >&2
  exit 1
}

# 3. PION_WASM_OPT override + CAS fingerprint invalidation on version/content change at same path
WOPT_CUSTOM="$WOPT_DIR/custom_wopt"
make_fake_wopt "$WOPT_CUSTOM" "custom-wopt-v1" "$WOPT_LOG"
DOC_CUSTOM=$(PION_WASM_OPT="$WOPT_CUSTOM" PION_NO_WASM_OPT="" "$PIONC" doctor --json || true)
printf '%s' "$DOC_CUSTOM" | grep -q "$WOPT_CUSTOM" || {
  echo "FAIL: doctor did not reflect PION_WASM_OPT: $DOC_CUSTOM" >&2
  exit 1
}
printf '%s' "$DOC_CUSTOM" | grep -q '"wasm_opt_version":"custom-wopt-v1"' || {
  echo "FAIL: doctor --json did not report the wasm-opt --version output: $DOC_CUSTOM" >&2
  exit 1
}
PION_WASM_OPT="$WOPT_CUSTOM" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_c1.wasm" "$WOPT_DIR/pkg" >/dev/null
C1_RUNS=$(grep -c "custom-wopt-v1" "$WOPT_LOG" || true)
[ "$C1_RUNS" -eq 1 ] || { echo "FAIL: expected 1 invocation of custom-wopt-v1, got $C1_RUNS" >&2; exit 1; }
# Second build with identical optimizer hits CAS (still 1 invocation)
PION_WASM_OPT="$WOPT_CUSTOM" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_c1b.wasm" "$WOPT_DIR/pkg" >/dev/null
C1B_RUNS=$(grep -c "custom-wopt-v1" "$WOPT_LOG" || true)
[ "$C1B_RUNS" -eq 1 ] || { echo "FAIL: expected CAS hit for unchanged custom-wopt-v1, got $C1B_RUNS" >&2; exit 1; }
# Upgrade optimizer in-place (same path, new version) -> must NOT hit old CAS entry!
make_fake_wopt "$WOPT_CUSTOM" "custom-wopt-v2-upgraded" "$WOPT_LOG"
PION_WASM_OPT="$WOPT_CUSTOM" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_c2.wasm" "$WOPT_DIR/pkg" >/dev/null
C2_RUNS=$(grep -c "custom-wopt-v2-upgraded" "$WOPT_LOG" || true)
[ "$C2_RUNS" -eq 1 ] || { echo "FAIL: upgraded wasm-opt at same path collided in CAS (runs=$C2_RUNS)" >&2; exit 1; }

# 3b. The wasm-opt tag is its content (+ `--version`), never its path or timestamps.
#     (A) Cross-runner reuse: the same optimizer restored into another directory
#     (new path, new inode, new ctime, another mtime) hits the module the first copy
#     shaped in the same CAS. (B) A different binary at the same path, size and
#     mtime, printing the same `--version`, must miss and run again.
WOPT_X_CAS="$WOPT_DIR/cas_xrunner"
mkdir -p "$WOPT_X_CAS" "$WOPT_DIR/runner_a" "$WOPT_DIR/runner_b"
make_fake_wopt "$WOPT_DIR/runner_a/wasm-opt" "xrunner-wopt-v1" "$WOPT_LOG"
cp "$WOPT_DIR/runner_a/wasm-opt" "$WOPT_DIR/runner_b/wasm-opt"
chmod +x "$WOPT_DIR/runner_b/wasm-opt"
touch -t 202001010000 "$WOPT_DIR/runner_b/wasm-opt"
PION_WASM_OPT="$WOPT_DIR/runner_a/wasm-opt" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_X_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_xa.wasm" "$WOPT_DIR/pkg" >/dev/null
PION_WASM_OPT="$WOPT_DIR/runner_b/wasm-opt" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_X_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_xb.wasm" "$WOPT_DIR/pkg" >/dev/null
XR_RUNS=$(grep -c "xrunner-wopt-v1" "$WOPT_LOG" || true)
[ "$XR_RUNS" -eq 1 ] || { echo "FAIL: same wasm-opt in another directory missed the CAS (runs=$XR_RUNS, want 1)" >&2; exit 1; }
cmp -s "$WOPT_DIR/out_xa.wasm" "$WOPT_DIR/out_xb.wasm" || { echo "FAIL: cross-directory wasm-opt CAS hit returned different bytes" >&2; exit 1; }
make_fake_wopt_marker() {
  cat > "$1" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  echo "same-ver-wopt"
  exit 0
fi
IN=""
OUT=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) OUT="\$2"; shift 2 ;;
    -*) shift ;;
    *) IN="\$1"; shift ;;
  esac
done
printf '%s\n' "$2" >> "$WOPT_LOG"
cp "\$IN" "\$OUT"
EOF
  chmod +x "$1"
}
WOPT_SAME="$WOPT_DIR/runner_a/wasm-opt-same"
make_fake_wopt_marker "$WOPT_SAME" "content-wopt-b1"
touch -t 202001010000 "$WOPT_SAME"
PION_WASM_OPT="$WOPT_SAME" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_X_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_sb1.wasm" "$WOPT_DIR/pkg" >/dev/null
SB1_SIZE=$(wc -c < "$WOPT_SAME")
make_fake_wopt_marker "$WOPT_SAME" "content-wopt-b2"
touch -t 202001010000 "$WOPT_SAME"
SB2_SIZE=$(wc -c < "$WOPT_SAME")
[ "$SB1_SIZE" -eq "$SB2_SIZE" ] || { echo "FAIL: test setup: content variants differ in size ($SB1_SIZE vs $SB2_SIZE)" >&2; exit 1; }
PION_WASM_OPT="$WOPT_SAME" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_X_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_sb2.wasm" "$WOPT_DIR/pkg" >/dev/null
SB2_RUNS=$(grep -c "content-wopt-b2" "$WOPT_LOG" || true)
[ "$SB2_RUNS" -eq 1 ] || { echo "FAIL: changed wasm-opt content at same path/size/mtime/version reused the CAS (runs=$SB2_RUNS, want 1)" >&2; exit 1; }
echo "  wasm-opt CAS tag: cross-directory copy HIT (1 run), same path/size/mtime/version with new content MISS -> OK"

# Single-file builds share the final module across output paths. Use a large
# include_bytes value so the backend has to emit a separate data symbol.
(
  case "$PIONC" in /*) ;; */*) PIONC="$PWD/$PIONC" ;; esac
  cd "$WOPT_DIR"
  export PION_WASM_OPT="$PWD/opt-a" PION_NO_WASM_OPT="" PION_CAS_TRACE=1
  make_fake_wopt "$PWD/opt-a" single-a "$PWD/single.log"
  make_fake_wopt "$PWD/opt-b" single-b "$PWD/single.log"
  cat > single.pion <<'EOF'
let DATA : ImmBytes = include_bytes("payload.bin")

fn main(w : World) -> Unit {
  io_println(w, DATA[0].to_int().to_string())
}
EOF
  payload() { python3 -S -c 'import sys; open("payload.bin", "wb").write(sys.argv[1].encode() * 4096)' "$1"; }
  single_build() {
    expected=$1
    calls=$2
    shift 2
    "$PIONC" build --release --target wasm32 single.pion "$@" 2>trace || { cat trace >&2; exit 1; }
    grep -Fq "[cas-wasm-bin] $expected key=" trace && [ "$(wc -l < single.log)" -eq "$calls" ] || {
      echo "FAIL: expected $expected and $calls optimizer calls" >&2
      cat trace single.log >&2
      exit 1
    }
  }
  payload A
  export PION_CACHE_DIR="$PWD/single-cas"
  single_build MISS 1 -o a.wasm
  single_build HIT 1 -o nested/b.wasm --diag-compile=hot.json
  python3 -S - <<'CHECK'
import json
report = json.load(open("hot.json"))
assert report["cas"]["hit"] == 1 and report["cas"]["miss"] == 0, report
assert report["critical_path"]["wasm_compile"] is None, report
CHECK
  cmp a.wasm nested/b.wasm
  single_build HIT 1
  cmp a.wasm single-cas/prov/prov_*.wasm
  # The reusable optimizer output is bare. Its digest must describe
  # the original module, including on a hit after a comment-only edit.
  single_build HIT 1 --no-provenance -o bare.wasm
  cmp bare.wasm single-cas/bin/single_*.wasm
  cp single.pion original
  printf '\n// different source bytes\n' >>single.pion
  single_build HIT 1 -o comment.wasm
  "$PIONC" provenance --json -- "$PWD/a.wasm" >old.json
  "$PIONC" provenance --json -- "$PWD/comment.wasm" >new.json
  python3 -S - <<'CHECK'
import hashlib, json
old, new = (json.load(open(f)) for f in ("old.json", "new.json"))
assert old["packages"] != new["packages"]
assert old["layer1_sha256"] == new["layer1_sha256"] == hashlib.sha256(open("bare.wasm", "rb").read()).hexdigest()
CHECK
  mv original single.pion
  export PION_CACHE_DIR="$PWD/implicit-cas"
  single_build MISS 2
  single_build HIT 2
  cmp a.wasm implicit-cas/prov/prov_*.wasm
  payload B
  single_build MISS 3 -o changed.wasm
  python3 -S - <<'PY'
from pathlib import Path
assert b"A" * 4096 in Path("a.wasm").read_bytes()
assert b"B" * 4096 in Path("changed.wasm").read_bytes()
PY
  (export PION_WASM_OPT="$PWD/opt-b"; single_build MISS 4)
  (export PION_CACHE_SALT=single-salted; single_build MISS 5)
  (export PION_NO_WASM_OPT=1; single_build MISS 5)
  (export PION_NO_WASM_OPT=1; single_build HIT 5)
  single_build MISS 6 --profile=alloc -o prof.wasm
  single_build HIT 6 --profile=alloc -o again.wasm
  cmp prof.wasm.syms again.wasm.syms
  rm implicit-cas/bin/*.wasm.syms
  single_build MISS 7 --profile=alloc
  # A failed CAS rename must still deliver the private staged output to -o.
  export PION_CACHE_DIR="$PWD/single-cas"
  payload A
  module=$(echo single-cas/bin/single_*.wasm)
  rm "$module"
  mkdir "$module"
  single_build MISS 8 -o fallback.wasm
  cmp a.wasm fallback.wasm
  echo "  single-file Wasm CAS: named and implicit outputs, blobs, optimizer, salt and symbols OK"
)

# 4. PION_NO_WASM_OPT=1 disables optimization even when PION_WASM_OPT is set
DOC_OFF=$(PION_WASM_OPT="$WOPT_CUSTOM" PION_NO_WASM_OPT=1 "$PIONC" doctor --json || true)
printf '%s' "$DOC_OFF" | grep -q '"wasm_opt":""' || {
  echo "FAIL: PION_NO_WASM_OPT=1 did not disable wasm_opt in doctor: $DOC_OFF" >&2
  exit 1
}
printf '%s' "$DOC_OFF" | grep -q '"wasm_opt_version":""' || {
  echo "FAIL: doctor --json must report wasm_opt_version=\"\" without a wasm-opt: $DOC_OFF" >&2
  exit 1
}
PION_WASM_OPT="$WOPT_CUSTOM" PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WOPT_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_off.wasm" "$WOPT_DIR/pkg" >/dev/null
C2_AFTER_OFF=$(grep -c "custom-wopt-v2-upgraded" "$WOPT_LOG" || true)
[ "$C2_AFTER_OFF" -eq 1 ] || { echo "FAIL: PION_NO_WASM_OPT=1 still ran wasm-opt" >&2; exit 1; }

# 5. PION_WASM_OPT pointing to nonexistent or non-executable path must fail-closed (never silently fall back to raw)
set +e
ERR_MISS=$(PION_WASM_OPT="/nonexistent/pion-wasm-opt" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_miss.wasm" "$WOPT_DIR/pkg" 2>&1)
RC_MISS=$?
set -e
[ "$RC_MISS" -ne 0 ] || { echo "FAIL: nonexistent PION_WASM_OPT must fail-closed" >&2; exit 1; }
printf '%s' "$ERR_MISS" | grep -q "PION_WASM_OPT" || {
  echo "FAIL: nonexistent PION_WASM_OPT error must mention PION_WASM_OPT: $ERR_MISS" >&2
  exit 1
}
DOC_MISS=$(PION_WASM_OPT="/nonexistent/pion-wasm-opt" PION_NO_WASM_OPT="" "$PIONC" doctor --json || true)
printf '%s' "$DOC_MISS" | grep -q '"wasm_opt":""' || {
  echo "FAIL: doctor --json must keep wasm_opt=\"\" on PION_WASM_OPT error: $DOC_MISS" >&2
  exit 1
}
printf '%s' "$DOC_MISS" | grep -q '"wasm_opt_error":' || {
  echo "FAIL: doctor --json must report wasm_opt_error on invalid PION_WASM_OPT: $DOC_MISS" >&2
  exit 1
}

# 6. Auto-discovery skips leading wasm-opt/ directory and chmod -x file on PATH
BAD_DIR1="$WOPT_DIR/bad_path_dir"
BAD_DIR2="$WOPT_DIR/bad_path_noexec"
GOOD_DIR="$WOPT_DIR/good_path"
EMPTY_HOME="$WOPT_DIR/empty_home"
mkdir -p "$BAD_DIR1/wasm-opt" "$BAD_DIR2" "$GOOD_DIR" "$EMPTY_HOME"
printf '#!/bin/sh\necho bad\n' > "$BAD_DIR2/wasm-opt"
chmod -x "$BAD_DIR2/wasm-opt"
make_fake_wopt "$GOOD_DIR/wasm-opt" "good-fallback-v1" "$WOPT_LOG"
# 6a. Skips dir + non-exec and hits trailing executable wasm-opt
HOME="$EMPTY_HOME" PATH="$BAD_DIR1:$BAD_DIR2:$GOOD_DIR:/usr/bin:/bin" PION_WASM_OPT="" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_skip_ok.wasm" "$WOPT_DIR/pkg" >/dev/null 2>&1
grep -q "good-fallback-v1" "$WOPT_LOG" || {
  echo "FAIL: auto-discovery did not skip dir/noexec to reach trailing good wasm-opt" >&2
  exit 1
}
# 6b. When only dir + non-exec exist on a controlled PATH (excluding system dirs where
#     a real `/usr/bin/wasm-opt` might be installed) and no HOME fallback, gracefully
#     degrades to raw with exit 0 and emits an explicit stderr warning (silenced by PION_NO_WASM_OPT=1).
DEGRADE_ERR=$(HOME="$EMPTY_HOME" PATH="$BAD_DIR1:$BAD_DIR2" PION_WASM_OPT="" PION_NO_WASM_OPT="" PION_CACHE_DIR="$WOPT_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_degrade.wasm" "$WOPT_DIR/pkg" 2>&1 >/dev/null)
printf '%s' "$DEGRADE_ERR" | grep -q "wasm-opt not found" || {
  echo "FAIL: missing wasm-opt in --release --target wasm32 did not emit stderr warning: $DEGRADE_ERR" >&2
  exit 1
}
DEGRADE_SILENT=$(HOME="$EMPTY_HOME" PATH="$BAD_DIR1:$BAD_DIR2" PION_WASM_OPT="" PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WOPT_CAS" \
  "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/out_degrade_silent.wasm" "$WOPT_DIR/pkg" 2>&1 >/dev/null)
if printf '%s' "$DEGRADE_SILENT" | grep -q "wasm-opt not found"; then
  echo "FAIL: PION_NO_WASM_OPT=1 still emitted missing wasm-opt warning: $DEGRADE_SILENT" >&2
  exit 1
fi
OUT_DEGRADE=$(node "$PION_WASM_RT" "$WOPT_DIR/out_degrade.wasm")
[ "$OUT_DEGRADE" = "wopt_probe_ok" ] || {
  echo "FAIL: degraded raw wasm output mismatch: $OUT_DEGRADE" >&2
  exit 1
}
echo "  wasm-opt discovery (PION_WASM_OPT fail-closed / dir+noexec skip / PATH / HOME fallback / CAS version key / missing-opt warning / doctor): OK"

# 7. Wave 2 PR-E execution regression: cast bit-pattern const folding (-0.0, neg, NaN, subnormal),
#    non-const cast forwarding, phi jnz/jtbl, nested loop break, forward jump to loop header,
#    and shadow-stack frame trailing return elision (dev + release on Node)
cat > "$WOPT_DIR/size_opts_exec.pion" <<'EOF'
fn cast_bits_const() -> Int64 {
  let nz : Double = -0.0
  let neg : Double = -12.5
  let sub : Double = Double::from_bits(1L)
  let nan_p : Double = Double::from_bits(0x7FF8_0000_0000_0042L)
  nz.to_bits() ^ neg.to_bits() ^ sub.to_bits() ^ nan_p.to_bits()
}

fn cast_bits_dyn(x : Double, f : Float) -> Int64 {
  let b64 = (x + 1.25).to_bits()
  let b32 = (f + 0.5f).to_bits().to_int64()
  b64 ^ (b32 << 1)
}

fn cfg_phi_jtbl_loops(mode : Int, n : Int) -> Int {
  let mut acc = 0
  // Forward jump into loop header via branch + phi
  let start = if mode == 0 { 1 } else if mode == 1 { 2 } else { 3 }
  let mut i = start
  while i < n {
    let mut j = 0
    while j < n {
      let step = match (i + j) % 5 {
        0 => 1
        1 => 3
        2 => 7
        3 => 11
        _ => 17
      }
      acc = acc + step
      if acc > 500 {
        break
      }
      j = j + 1
    }
    if acc > 500 {
      break
    }
    i = i + 1
  }
  acc
}

fn frame_trailing_ret(a : Int, b : Int) -> Int {
  let arr = [a, b, a + b, a * b]
  arr[0] + arr[1] + arr[2] + arr[3]
}

pub fn main(world : World) -> Int {
  let c1 = cast_bits_const()
  let c2 = cast_bits_dyn(-3.5, -1.25f)
  let c3 = cfg_phi_jtbl_loops(0, 12) + cfg_phi_jtbl_loops(1, 12) + cfg_phi_jtbl_loops(2, 12)
  let c4 = frame_trailing_ret(7, 9)
  io_println(world, c1.to_string() + ":" + c2.to_string() + ":" + c3.to_string() + ":" + c4.to_string())
  0
}
EOF
"$PIONC" build -o "$WOPT_DIR/size_opts_nat" "$WOPT_DIR/size_opts_exec.pion"
NAT_SO=$("$WOPT_DIR/size_opts_nat")
PION_NO_WASM_OPT=1 "$PIONC" build --target wasm32 -o "$WOPT_DIR/size_opts_dev.wasm" "$WOPT_DIR/size_opts_exec.pion"
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 -o "$WOPT_DIR/size_opts_rel.wasm" "$WOPT_DIR/size_opts_exec.pion"
WASM_SO_DEV=$(node "$PION_WASM_RT" "$WOPT_DIR/size_opts_dev.wasm")
WASM_SO_REL=$(node "$PION_WASM_RT" "$WOPT_DIR/size_opts_rel.wasm")
[ "$NAT_SO" = "$WASM_SO_DEV" ] && [ "$NAT_SO" = "$WASM_SO_REL" ] || {
  echo "FAIL: size_opts_exec mismatch native='$NAT_SO' dev='$WASM_SO_DEV' rel='$WASM_SO_REL'" >&2
  exit 1
}
echo "  Wave 2 PR-E execution regression (cast bits/CFG/phi/jtbl/frame ret, native==wasm dev==rel): $NAT_SO OK"

echo "=== Plain struct pointer identity vs val struct flat inline arrays (Wasm32 dev+release x Node+Web) ==="
cat > "$WOPT_DIR/val_struct_array_identity.pion" <<'EOF'
struct Handle {
  id : Int
}

struct Box {
  tag : Int
}

struct Entry[T] {
  a : Handle
  b : Array[T]
  c : Box
  d : String
}

struct Pair {
  a : Int
  b : Int
}

val struct FlatPod {
  a : Int
  b : Int
}

val struct FlatRc {
  label : String
  nums : ImmArray[Int]
}

fn search_by[T](xs : Array[T], pred : (T) -> Bool) -> Int {
  let mut i = 0
  while i < xs.length() {
    if pred(xs[i]) {
      return i
    }
    i = i + 1
  }
  -1
}

fn search_by_fixed[T](xs : FixedArray[T], pred : (T) -> Bool) -> Int {
  let mut i = 0
  while i < xs.length() {
    if pred(xs[i]) {
      return i
    }
    i = i + 1
  }
  -1
}

fn search_by_imm[T](xs : ImmArray[T], pred : (T) -> Bool) -> Int {
  let mut i = 0
  while i < xs.length() {
    if pred(xs[i]) {
      return i
    }
    i = i + 1
  }
  -1
}

fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

pub fn main(world : World) -> Int {
  // 1. Plain generic RC struct Entry[Int] in Array / FixedArray / ImmArray
  let e0 = Entry::{ a: Handle::{ id: 1 }, b: [10, 20], c: Box::{ tag: 7 }, d: "one" }
  let e1 = Entry::{ a: Handle::{ id: 2 }, b: [30], c: Box::{ tag: 8 }, d: "two" }
  let e0_dup = Entry::{ a: e0.a, b: e0.b, c: e0.c, d: e0.d }
  must(!physical_equal(e0, e0_dup), "distinct Entry instances false")

  let es : Array[Entry[Int]] = [e0, e1]
  let ex = es[0]
  must(physical_equal(es[0], es[0]), "Array[Entry] es[0]==es[0]")
  must(physical_equal(es[0], ex), "Array[Entry] es[0]==x")
  must(!physical_equal(es[0], e0_dup), "Array[Entry] distinct false")
  must(search_by(es, fn(it : Entry[Int]) -> Bool { physical_equal(it, ex) }) == 0, "Array[Entry] search_by")

  let fes : FixedArray[Entry[Int]] = FixedArray::from_array(es)
  let fex = fes[0]
  must(physical_equal(fes[0], fes[0]), "FixedArray[Entry] fes[0]==fes[0]")
  must(physical_equal(fes[0], fex), "FixedArray[Entry] fes[0]==x")
  must(search_by_fixed(fes, fn(it : Entry[Int]) -> Bool { physical_equal(it, fex) }) == 0, "FixedArray[Entry] search_by")

  let ies : ImmArray[Entry[Int]] = es.to_imm()
  let iex = ies[0]
  must(physical_equal(ies[0], ies[0]), "ImmArray[Entry] ies[0]==ies[0]")
  must(physical_equal(ies[0], iex), "ImmArray[Entry] ies[0]==x")
  must(search_by_imm(ies, fn(it : Entry[Int]) -> Bool { physical_equal(it, iex) }) == 0, "ImmArray[Entry] search_by")

  // 2. Plain 2-field pure-scalar struct Pair in Array / FixedArray / ImmArray
  let p0 = Pair::{ a: 1, b: 2 }
  let p1 = Pair::{ a: 3, b: 4 }
  let p0_dup = Pair::{ a: 1, b: 2 }
  must(!physical_equal(p0, p0_dup), "distinct Pair instances false")

  let ps : Array[Pair] = [p0, p1]
  let px = ps[0]
  must(physical_equal(ps[0], ps[0]), "Array[Pair] ps[0]==ps[0]")
  must(physical_equal(ps[0], px), "Array[Pair] ps[0]==x")
  must(search_by(ps, fn(it : Pair) -> Bool { physical_equal(it, px) }) == 0, "Array[Pair] search_by")

  let fps : FixedArray[Pair] = FixedArray::from_array(ps)
  let fpx = fps[0]
  must(physical_equal(fps[0], fps[0]), "FixedArray[Pair] fps[0]==fps[0]")
  must(physical_equal(fps[0], fpx), "FixedArray[Pair] fps[0]==x")
  must(search_by_fixed(fps, fn(it : Pair) -> Bool { physical_equal(it, fpx) }) == 0, "FixedArray[Pair] search_by")

  let ips : ImmArray[Pair] = ps.to_imm()
  let ipx = ips[0]
  must(physical_equal(ips[0], ips[0]), "ImmArray[Pair] ips[0]==ips[0]")
  must(physical_equal(ips[0], ipx), "ImmArray[Pair] ips[0]==x")
  must(search_by_imm(ips, fn(it : Pair) -> Bool { physical_equal(it, ipx) }) == 0, "ImmArray[Pair] search_by")

  // 3. Explicit <=8B pure-scalar val struct uses bitwise value identity; >8B flat val struct keeps materialization semantics
  let pods : Array[FlatPod] = [FlatPod::{ a: 1, b: 2 }, FlatPod::{ a: 3, b: 4 }]
  let pod0 = pods[0]
  must(physical_equal(pod0, pod0), "Array[FlatPod] x==x true")
  must(physical_equal(pods[0], pods[0]), "Array[FlatPod] <=8B packed value identity")
  let fpods : FixedArray[FlatPod] = FixedArray::from_array(pods)
  let fpod0 = fpods[0]
  must(physical_equal(fpod0, fpod0) && physical_equal(fpods[0], fpods[0]), "FixedArray[FlatPod] packed")
  let ipods : ImmArray[FlatPod] = pods.to_imm()
  let ipod0 = ipods[0]
  must(physical_equal(ipod0, ipod0) && physical_equal(ipods[0], ipods[0]), "ImmArray[FlatPod] packed")

  let rcs : Array[FlatRc] = [FlatRc::{ label: "al" + "pha", nums: [1, 2] }]
  let rc0 = rcs[0]
  must(physical_equal(rc0, rc0), "Array[FlatRc] x==x true")
  must(!physical_equal(rcs[0], rcs[0]), "Array[FlatRc] a[0]==a[0] false")
  let frcs : FixedArray[FlatRc] = FixedArray::from_array(rcs)
  let frc0 = frcs[0]
  must(physical_equal(frc0, frc0) && !physical_equal(frcs[0], frcs[0]), "FixedArray[FlatRc] mat")
  let ircs : ImmArray[FlatRc] = rcs.to_imm()
  let irc0 = ircs[0]
  must(physical_equal(irc0, irc0) && !physical_equal(ircs[0], ircs[0]), "ImmArray[FlatRc] mat")
  must(irc0.label == "alpha" && irc0.nums[1] == 2, "FlatRc payload intact")

  io_println(world, "val_struct_array_identity ok")
  0
}
EOF
VS_DEV_WASM="$WOPT_DIR/val_struct_id_dev.wasm"
VS_REL_WASM="$WOPT_DIR/val_struct_id_rel.wasm"
"$PIONC" build --target wasm32 -o "$VS_DEV_WASM" "$WOPT_DIR/val_struct_array_identity.pion"
"$PIONC" build --release --target wasm32 -o "$VS_REL_WASM" "$WOPT_DIR/val_struct_array_identity.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const mode = process.argv[3];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) {
  console.error("FAIL (" + mode + "/" + rtLabel + "): val_struct_array_identity.wasm failed WebAssembly.validate()");
  process.exit(1);
}
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);
const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "val_struct_array_identity ok") {
  console.error("FAIL (" + mode + "/" + rtLabel + "): val_struct_array_identity mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
console.log("  val_struct_array_identity (" + mode + "/" + rtLabel + "): " + out);
' "$VS_DEV_WASM" @RT@ "dev" -- "$VS_REL_WASM" @RT@ "release"

cat > "$WOPT_DIR/fflush_stub.pion" << 'EOF'
extern "C" fn c_fflush(all : UInt64) -> Int = "fflush"

pub fn main(world : World) -> Int {
  let rc = unsafe { c_fflush(0UL) }
  io_println(world, "fflush_rc=" + rc.to_string())
  rc
}
EOF
FFLUSH_WASM="$WOPT_DIR/fflush_stub.wasm"
"$PIONC" build --target wasm32 -o "$FFLUSH_WASM" "$WOPT_DIR/fflush_stub.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const bytes = fs.readFileSync(wasmPath);
const lines = [];
const rt = createPionRuntime({
  print: (s) => lines.push(s),
  println: (s) => lines.push(s + "\n"),
});
const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
rt.bindExports(instance.exports);
const rc = instance.exports.main(0, 0n);
const out = lines.join("").trim();
if ((rc | 0) !== 0 || out !== "fflush_rc=0") {
  console.error("FAIL (" + rtLabel + "): fflush stub mismatch: rc=" + rc + " out=" + JSON.stringify(out));
  process.exit(1);
}
console.log("  fflush_stub (" + rtLabel + "): " + out);
' "$FFLUSH_WASM" @RT@

cat > "$WOPT_DIR/chan_timeout_rt.pion" << 'EOF'
pub fn main(world : World) -> Int {
  let ch : Channel[Int] = Channel::new(2)
  match ch.try_recv() {
    Err(_) => ()
    _ => return 1
  }
  let _ = ch.send(42)
  match ch.recv_timeout(80L) {
    Ok(Some(v)) => if v != 42 { return 2 }
    _ => return 3
  }
  let c2 : Channel[Int] = Channel::new(2)
  c2.close()
  match c2.recv_timeout(80L) {
    Ok(None) => ()
    _ => return 4
  }
  if tcp_shutdown_write(world, 0) != -1 { return 5 }
  let empty_sb = StringBuilder()
  if tcp_write_sb_nb(world, 0, empty_sb, 0) != -1 { return 11 }
  if poll_wakeup_open(world) != -1L { return 6 }
  if poll_wakeup_signal(world, 0) { return 7 }
  if poll_wakeup_drain(world, 0) != -1 { return 8 }
  poll_wakeup_close(world, 0, 0)
  if net_last_errno(world) != 0 { return 12 }
  let t0 = clock_monotonic_us()
  match ch.recv_timeout(80L) {
    Err(_) => ()
    _ => return 9
  }
  let dt = clock_monotonic_us() - t0
  if dt < 50000L {
    io_println(world, "SHORT_WAIT:" + dt.to_string())
    return 10
  }
  io_println(world, "chan_timeout_ok")
  0
}
EOF
CHAN_TO_WASM="$WOPT_DIR/chan_timeout_rt.wasm"
"$PIONC" build --target wasm32 -o "$CHAN_TO_WASM" "$WOPT_DIR/chan_timeout_rt.pion"
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const wasmPath = process.argv[1];
const rtPath = process.argv[2];
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const bytes = fs.readFileSync(wasmPath);

// 1. Host with Atomics.wait: full 3-state + real wait + native-only stubs.
{
  const lines = [];
  const rt = createPionRuntime({ print: (s) => lines.push(s), println: (s) => lines.push(s + "\n") });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  const out = lines.join("").trim();
  if ((rc | 0) !== 0 || out !== "chan_timeout_ok") {
    console.error("FAIL (" + rtLabel + "): chan_timeout normal mismatch: rc=" + rc + " out=" + JSON.stringify(out));
    process.exit(1);
  }
}

// 2. Non-isolated browser main thread (no SAB + Atomics.wait throws):
//    try_recv/buffered/closed succeed; positive timeout on open empty channel
//    traps immediately without polling performance.now() or Date.now().
const origSAB = globalThis.SharedArrayBuffer;
const origWait = Atomics.wait;
const origPerfNow = performance.now;
const origPerfDesc = Object.getOwnPropertyDescriptor(performance, "now");
const origDateNow = Date.now;
for (const mode of ["no-sab", "main-thread-throw"]) {
  const errs = [];
  let caught = null;
  let perfInstalled = false;
  let perfCalls = 0;
  let dateCalls = 0;
  try {
    if (mode === "no-sab") {
      globalThis.SharedArrayBuffer = undefined;
    } else {
      globalThis.SharedArrayBuffer = origSAB;
      Atomics.wait = () => { throw new TypeError("Atomics.wait cannot be called in this context"); };
    }
    const rt = createPionRuntime({ print: () => {}, println: () => {}, eprintln: (s) => errs.push(s) });
    const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
    rt.bindExports(instance.exports);
    // Node can inherit a read-only now(). Shadow it only on this instance.
    Object.defineProperty(performance, "now", {
      configurable: true,
      value() { perfCalls++; return origPerfNow.call(this); },
    });
    perfInstalled = true;
    Date.now = function () { dateCalls++; return origDateNow.call(this); };
    try {
      instance.exports.main(0, 0n);
    } catch (e) {
      caught = e;
    }
  } finally {
    if (perfInstalled) {
      if (origPerfDesc) Object.defineProperty(performance, "now", origPerfDesc);
      else delete performance.now;
    }
    if (Date.now !== origDateNow) Date.now = origDateNow;
    globalThis.SharedArrayBuffer = origSAB;
    Atomics.wait = origWait;
  }
  if (performance.now !== origPerfNow || Date.now !== origDateNow ||
      Object.hasOwn(performance, "now") !== !!origPerfDesc) {
    throw new Error("FAIL (" + rtLabel + "/" + mode + "): clock methods not restored");
  }
  if (!caught || !String(caught.message || caught).includes("Atomics.wait")) {
    console.error("FAIL (" + rtLabel + "/" + mode + "): expected Atomics.wait panic, got:", caught);
    process.exit(1);
  }
  // Only the single clock_monotonic_us() call before recv_timeout(80L) may touch
  // performance.now(); a busy-wait loop would poll thousands of times.
  if (perfCalls < 1 || perfCalls > 4 || dateCalls !== 0) {
    console.error("FAIL (" + rtLabel + "/" + mode + "): unexpected clock polling (perfCalls=" + perfCalls + ", dateCalls=" + dateCalls + ")");
    process.exit(1);
  }
}
console.log("  chan_timeout_rt (" + rtLabel + "): normal + non-blocking main-thread zero-poll reject OK");
' "$CHAN_TO_WASM" @RT@

flush_each_rt
) > "$TMP_DIR/seg5.log" 2>&1 &
SEG_PIDS="$SEG_PIDS $!"

(
EACH_RT_BATCH="$TMP_DIR/erb6"; _ERB_N=0; mkdir -p "$EACH_RT_BATCH"
echo "=== Wasm32 Size & Memory Opts: Static Consts, Demand Pure-Const DCE, Chunked Init, Packed Strings & Freeze Elision ==="
WSZ_DIR="$TMP_DIR/wasm_size_opts"
WSZ_CAS="$WSZ_DIR/cas"
mkdir -p "$WSZ_CAS" "$WSZ_DIR/ws/packages/lib_data/src" "$WSZ_DIR/ws/packages/app/src"
cat > "$WSZ_DIR/ws/pion.toml" <<'EOF'
[workspace]
members = ["packages/lib_data", "packages/app"]
EOF
cat > "$WSZ_DIR/ws/packages/lib_data/pion.toml" <<'EOF'
[package]
name = "lib_data"
version = "0.1.0"
EOF
cat > "$WSZ_DIR/ws/packages/lib_data/src/lib.pion" <<'EOF'
pub struct Row {
  tag : String
  n : Int
}

// Completely unread static string + unread pure struct/array/closure constants:
// must be 100% eliminated from the compiled Wasm32 module.
pub let UNREAD_BIG_STR : String = "SENTINEL_UNREAD_STATIC_STRING_ALPHA_999"
pub let UNREAD_PURE_ROW : Row = Row::{ tag: "SENTINEL_UNREAD_PURE_STRUCT_BETA_888", n: 99 }
pub let UNREAD_PURE_ARR : Array[String] = ["SENTINEL_UNREAD_PURE_ARR_GAMMA_777"]
pub let UNREAD_PURE_CLO : (Int) -> String = fn(_x : Int) -> String { "SENTINEL_UNREAD_PURE_CLO_DELTA_666" }
let UNREAD_PRIV_PURE : Row = Row::{ tag: "SENTINEL_UNREAD_PRIV_PURE_EPSILON_555", n: 55 }

// Live static literals across scalar & string types
pub let LIVE_STR : String = "hello-utf8-你好"
pub let LIVE_EMPTY : String = ""
pub let LIVE_LONG : String = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef_TAIL"
pub let LIVE_I32 : Int = -12345
pub let LIVE_I64 : Int64 = -9876543210L
pub let LIVE_U32 : UInt = 4000000000U
pub let LIVE_F64 : Double = -2.25
pub let LIVE_F32 : Float = 1.5
pub let LIVE_BOOL : Bool = true
pub let LIVE_ZERO : Int = 0
pub let LIVE_BYTE : Byte = b'Z'
pub let LIVE_CHAR : Char = 'λ'

// Live transitive pure const chain
pub let CHAIN_A : Row = Row::{ tag: LIVE_STR, n: 10 }
pub let CHAIN_B : Row = Row::{ tag: CHAIN_A.tag + "!", n: CHAIN_A.n + 5 }

// Impure const (must NOT be pruned even if its global is unread!)
pub let SIDE_FX_LOG : Array[String] = []
fn record_fx(tag : String) -> Int {
  SIDE_FX_LOG.push(tag)
  SIDE_FX_LOG.length()
}
pub let IMPURE_1 : Int = record_fx("fx1:" + CHAIN_A.n.to_string())
pub let IMPURE_2 : Int = record_fx("fx2:" + CHAIN_B.n.to_string())

// Enum static method with side effect must NOT be misclassified as a pure variant constructor!
pub enum FxEnum {
  Ready
}
pub fn FxEnum::record_enum_fx() -> FxEnum {
  SIDE_FX_LOG.push("enum_fx")
  FxEnum::Ready
}
pub let UNREAD_ENUM_FX : FxEnum = FxEnum::record_enum_fx()

// User private function whose name contains `__pion_icp_` must never be pruned as an icp helper.
let TOKEN : Int = 7
fn real__pion_icp_const_TOKEN(n : Int) -> Int {
  if n <= 0 { 0 } else { 1 + real__pion_icp_const_TOKEN(n - 1) }
}
pub fn call_tricky_priv() -> Int {
  real__pion_icp_const_TOKEN(5) + (TOKEN - TOKEN)
}

// User extern "C" function named `__pion_wasm_start` must not collide with packed-string start fn.
pub extern "C" fn __pion_wasm_start(x : Int) -> Int {
  x + 2
}

// >16 runtime consts to exercise chunked init_consts + packed string table (>= 8 strings)
pub let S01 : String = "pack_str_01"
pub let S02 : String = "pack_str_02"
pub let S03 : String = "pack_str_03"
pub let S04 : String = "pack_str_04"
pub let S05 : String = "pack_str_05"
pub let S06 : String = "pack_str_06"
pub let S07 : String = "pack_str_07"
pub let S08 : String = "pack_str_08"
pub let S09 : String = "pack_str_09"
pub let S10 : String = "pack_str_10"
pub let R01 : Int = record_fx("c01")
pub let R02 : Int = record_fx("c02")
pub let R03 : Int = record_fx("c03")
pub let R04 : Int = record_fx("c04")
pub let R05 : Int = record_fx("c05")
pub let R06 : Int = record_fx("c06")
pub let R07 : Int = record_fx("c07")
pub let R08 : Int = record_fx("c08")
pub let R09 : Int = record_fx("c09")
pub let R10 : Int = record_fx("c10")
pub let R11 : Int = record_fx("c11")
pub let R12 : Int = record_fx("c12")
pub let R13 : Int = record_fx("c13")
pub let R14 : Int = record_fx("c14")
pub let R15 : Int = record_fx("c15")
pub let R16 : Int = record_fx("c16")
pub let R17 : Int = record_fx("c17")
pub let R18 : Int = record_fx("c18")
EOF
cat > "$WSZ_DIR/ws/packages/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib_data = { path = "../lib_data" }
EOF
cat > "$WSZ_DIR/ws/packages/app/src/main.pion" <<'EOF'
import "lib_data"

struct Boxed {
  s : String
}

fn push_and_set[T](xs : Array[T], a : T, b : T) -> Int {
  xs.push(a)
  xs[0] = b
  xs.length()
}

pub fn main(world : World) -> Int {
  let packed = [
    lib_data::LIVE_EMPTY,
    lib_data::LIVE_STR,
    lib_data::LIVE_LONG,
    lib_data::S01, lib_data::S02, lib_data::S03, lib_data::S04, lib_data::S05,
    lib_data::S06, lib_data::S07, lib_data::S08, lib_data::S09, lib_data::S10,
  ]
  let mut tot_len = 0
  let mut i = 0
  while i < packed.length() {
    tot_len = tot_len + packed[i].length()
    i = i + 1
  }
  let bs : Array[Boxed] = []
  let rs : Array[lib_data::Row] = []
  let c1 = push_and_set(bs, Boxed::{ s: "a" }, Boxed::{ s: "b" })
  let c2 = push_and_set(rs, lib_data::CHAIN_A, lib_data::CHAIN_B)
  let fx_n = lib_data::SIDE_FX_LOG.length()
  let fx_first = if fx_n > 0 { lib_data::SIDE_FX_LOG[0] } else { "" }
  let fx_last = if fx_n > 0 { lib_data::SIDE_FX_LOG[fx_n - 1] } else { "" }
  io_println(
    world,
    "ok:" +
    tot_len.to_string() + ":" +
    lib_data::LIVE_LONG.slice(128, lib_data::LIVE_LONG.length()) + ":" +
    lib_data::LIVE_I32.to_string() + ":" +
    lib_data::LIVE_I64.to_string() + ":" +
    lib_data::LIVE_U32.to_string() + ":" +
    lib_data::LIVE_F64.to_string() + ":" +
    lib_data::LIVE_F32.to_string() + ":" +
    lib_data::LIVE_BOOL.to_string() + ":" +
    lib_data::LIVE_ZERO.to_string() + ":" +
    lib_data::LIVE_BYTE.to_int().to_string() + ":" +
    lib_data::LIVE_CHAR.to_int().to_string() + ":" +
    lib_data::CHAIN_B.tag + ":" +
    lib_data::CHAIN_B.n.to_string() + ":" +
    fx_n.to_string() + ":" +
    fx_first + ":" +
    fx_last + ":" +
    c1.to_string() + ":" +
    c2.to_string() + ":" +
    bs[0].s + ":" +
    rs[0].tag + ":" +
    lib_data::call_tricky_priv().to_string() + ":" +
    unsafe { lib_data::__pion_wasm_start(8) }.to_string(),
  )
  0
}
EOF

WSZ_NAT="$WSZ_DIR/app_nat"
WSZ_WASM="$WSZ_DIR/app.wasm"
WSZ_WASM_NAMES="$WSZ_DIR/app_names.wasm"
PION_CACHE_DIR="$WSZ_CAS" "$PIONC" build --release "$WSZ_DIR/ws/packages/app" -o "$WSZ_NAT"
NAT_OUT=$("$WSZ_NAT")
PION_CACHE_DIR="$WSZ_CAS" PION_NO_WASM_OPT=1 PION_VERIFY_MONO_CANON=1 \
  "$PIONC" build --release --target wasm32 "$WSZ_DIR/ws/packages/app" -o "$WSZ_WASM"
PION_CACHE_DIR="$WSZ_CAS" PION_NO_WASM_OPT=1 \
  "$PIONC" build --release --target wasm32 --wasm-names "$WSZ_DIR/ws/packages/app" -o "$WSZ_WASM_NAMES"

node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
  const [wasmPath, namesPath, rtPath, expected] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  if (!WebAssembly.validate(bytes)) { console.error("FAIL: invalid wasm"); process.exit(1); }
  const txt = bytes.toString("latin1");
  for (const dead of [
    "SENTINEL_UNREAD_STATIC_STRING_ALPHA_999",
    "SENTINEL_UNREAD_PURE_STRUCT_BETA_888",
    "SENTINEL_UNREAD_PURE_ARR_GAMMA_777",
    "SENTINEL_UNREAD_PURE_CLO_DELTA_666",
    "SENTINEL_UNREAD_PRIV_PURE_EPSILON_555",
  ]) {
    if (txt.includes(dead)) {
      console.error("FAIL: unread const sentinel leaked into wasm:", dead);
      process.exit(1);
    }
  }
  const namesTxt = fs.readFileSync(namesPath).toString("latin1");
  if (!namesTxt.includes("__pion_wasm_start")) {
    console.error("FAIL: expected packed-string __pion_wasm_start function");
    process.exit(1);
  }
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({
    print: (s) => { out += s; },
    println: (s) => { out += s + "\n"; },
  });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0) { console.error("FAIL: rc=", rc); process.exit(1); }
  const got = out.trim();
  if (got !== expected.trim()) {
    console.error("FAIL: output mismatch\n  expected:", expected.trim(), "\n  got:     ", got);
    process.exit(1);
  }
  const st = rt.getStats ? rt.getStats() : null;
  if (st && st.leaked !== 0) {
    console.error("FAIL: leaked=", st.leaked);
    process.exit(1);
  }
  console.log("  wasm_size_opts (" + rtPath.split("/").pop() + "): " + got + " leaked=0 OK");
' "$WSZ_WASM" "$WSZ_WASM_NAMES" @RT@ "$NAT_OUT"

# Legacy Binaryen (< v98) stderr-only fallback: stub rejects both
# --one-caller-inline-max-function-size and --skip-pass on stderr (stdout empty)
# and omits them from --help; pionc must retry cleanly without either flag.
LEGACY_WOPT="$WSZ_DIR/legacy-wasm-opt"
cat > "$LEGACY_WOPT" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--version" ]; then
  echo "wasm-opt version 80"
  exit 0
fi
if [ "${1:-}" = "--help" ]; then
  echo "wasm-opt options: -Oz --enable-bulk-memory"
  exit 0
fi
out=""
in=""
prev=""
for a in "$@"; do
  case "$a" in
    --one-caller-inline-max-function-size=*|--skip-pass=*)
      echo "Unknown option: $a" >&2
      exit 1
      ;;
  esac
  if [ "$prev" = "-o" ]; then
    out="$a"
    prev=""
  elif [ "$a" = "-o" ]; then
    prev="-o"
  else
    in="$a"
  fi
done
cp "$in" "$out"
EOF
chmod +x "$LEGACY_WOPT"
PION_CACHE_DIR="$WSZ_CAS/legacy" PION_WASM_OPT="$LEGACY_WOPT" \
  "$PIONC" build --release --target wasm32 "$WSZ_DIR/ws/packages/app" -o "$WSZ_DIR/app_legacy.wasm"
node -e '
const fs = require("fs");
if (!WebAssembly.validate(fs.readFileSync(process.argv[1]))) { process.exit(1); }
console.log("  wasm_size_opts (legacy stderr-only wasm-opt fallback): OK");
' "$WSZ_DIR/app_legacy.wasm"

# Mid-era Binaryen (v98..v111): supports --one-caller-inline-max-function-size
# but lacks --skip-pass (added in v112); pionc must preserve ocimfs=100 while dropping only --skip-pass.
MID_WOPT="$WSZ_DIR/mid-wasm-opt"
MID_WOPT_ARGS="$WSZ_DIR/mid-wasm-opt.args"
cat > "$MID_WOPT" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  echo "wasm-opt version 111"
  exit 0
fi
if [ "\${1:-}" = "--help" ]; then
  echo "wasm-opt options: -Oz --one-caller-inline-max-function-size --enable-bulk-memory"
  exit 0
fi
out=""
in=""
prev=""
for a in "\$@"; do
  case "\$a" in
    --skip-pass=*)
      echo "Unknown option: \$a" >&2
      exit 1
      ;;
  esac
  if [ "\$prev" = "-o" ]; then
    out="\$a"
    prev=""
  elif [ "\$a" = "-o" ]; then
    prev="-o"
  else
    in="\$a"
  fi
done
printf '%s\n' "\$*" > "$MID_WOPT_ARGS"
cp "\$in" "\$out"
EOF
chmod +x "$MID_WOPT"
PION_CACHE_DIR="$WSZ_CAS/mid" PION_WASM_OPT="$MID_WOPT" \
  "$PIONC" build --release --target wasm32 "$WSZ_DIR/ws/packages/app" -o "$WSZ_DIR/app_mid.wasm"
grep -q -- "--one-caller-inline-max-function-size=100" "$MID_WOPT_ARGS" || {
  echo "FAIL: mid-era Binaryen fallback dropped --one-caller-inline-max-function-size=100: $(cat "$MID_WOPT_ARGS")" >&2
  exit 1
}
if grep -q -- "--skip-pass=" "$MID_WOPT_ARGS"; then
  echo "FAIL: mid-era Binaryen fallback kept --skip-pass: $(cat "$MID_WOPT_ARGS")" >&2
  exit 1
fi
# Modern Binaryen: verify --skip-pass=memory-packing is passed AND hot runtime helpers
# (pion_rc_dec, pion_rc_inc, pion_alloc_uninit) precede user functions in the Wasm function table.
MOD_WOPT="$WSZ_DIR/modern-wasm-opt"
MOD_WOPT_ARGS="$WSZ_DIR/modern-wasm-opt.args"
cat > "$MOD_WOPT" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  echo "wasm-opt version 123"
  exit 0
fi
if [ "\${1:-}" = "--help" ]; then
  echo "wasm-opt options: -Oz --one-caller-inline-max-function-size --skip-pass --enable-bulk-memory"
  exit 0
fi
out=""
in=""
prev=""
for a in "\$@"; do
  if [ "\$prev" = "-o" ]; then
    out="\$a"
    prev=""
  elif [ "\$a" = "-o" ]; then
    prev="-o"
  else
    in="\$a"
  fi
done
printf '%s\n' "\$*" > "$MOD_WOPT_ARGS"
cp "\$in" "\$out"
EOF
chmod +x "$MOD_WOPT"
PION_CACHE_DIR="$WSZ_CAS/modern" PION_WASM_OPT="$MOD_WOPT" \
  "$PIONC" build --release --target wasm32 --wasm-names "$WSZ_DIR/ws/packages/app" -o "$WSZ_DIR/app_modern.wasm"
grep -q -- "--skip-pass=memory-packing" "$MOD_WOPT_ARGS" || {
  echo "FAIL: modern wasm-opt invocation missing --skip-pass=memory-packing: $(cat "$MOD_WOPT_ARGS")" >&2
  exit 1
}
node -e '
const fs = require("fs");
const b = fs.readFileSync(process.argv[1]);
if (!WebAssembly.validate(b)) { console.error("invalid wasm"); process.exit(1); }
const leb = (p) => { let v = 0, s = 0; while (true) { const x = b[p++]; v |= (x & 127) << s; if (!(x & 128)) return [v, p]; s += 7; } };
let p = 8, numImp = 0, names = new Map();
while (p < b.length) {
  const id = b[p++]; let sz; [sz, p] = leb(p); const end = p + sz;
  if (id === 2) { [numImp] = leb(p); }
  else if (id === 0) {
    let nlen; [nlen, p] = leb(p);
    const sname = b.subarray(p, p + nlen).toString("utf8"); p += nlen;
    if (sname === "name") {
      while (p < end) {
        const sid = b[p++]; let ssz; [ssz, p] = leb(p); const send = p + ssz;
        if (sid === 1) {
          let cnt; [cnt, p] = leb(p);
          for (let i = 0; i < cnt; i++) {
            let fi, fl; [fi, p] = leb(p); [fl, p] = leb(p);
            names.set(b.subarray(p, p + fl).toString("utf8"), fi); p += fl;
          }
        }
        p = send;
      }
    }
  }
  p = end;
}
const rcDec = names.get("pion_rc_dec");
const rcInc = names.get("pion_rc_inc");
const allocU = names.get("pion_alloc_uninit");
const mainFn = names.get("main");
if (rcDec === undefined || rcInc === undefined || allocU === undefined || mainFn === undefined) {
  console.error("FAIL: missing expected function names", { rcDec, rcInc, allocU, mainFn }); process.exit(1);
}
if (!(rcDec >= numImp && rcDec < mainFn && rcInc < mainFn && allocU < mainFn && rcDec < rcInc && rcInc < allocU)) {
  console.error("FAIL: hot runtime helpers not placed at front of defined function table", { numImp, rcDec, rcInc, allocU, mainFn }); process.exit(1);
}
console.log("  wasm_size_opts (skip memory-packing + mid fallback + hot-first helpers @" + rcDec + "," + rcInc + "," + allocU + " < main@" + mainFn + "): OK");
' "$WSZ_DIR/app_modern.wasm"

# Regression: user `extern "C"` export sharing a runtime helper name (e.g. `pion_arr_new`)
# must NOT clobber internal helper call resolution, while keeping its own exported function!
cat > "$WSZ_DIR/helper_name_clash.pion" <<'EOF'
pub extern "C" fn custom(x : Int) -> Int = "pion_arr_new" {
  x + 7
}

pub extern "C" fn other(x : Int) -> Int {
  let _parts = "a,b".split(",")
  let a : Array[Int] = [x, x + 1]
  (a[0].to_string() + a[1].to_string()).length()
}

struct Pair {
  x : Int
  y : Int
}
fn mk(x : Int) -> Pair {
  Pair::{ x: x, y: x + 1 }
}
pub extern "C" fn get_pair(x : Int) -> Int {
  mk(x).y
}
EOF
PION_CACHE_DIR="$WSZ_CAS/clash" PION_NO_WASM_OPT=1 \
  "$PIONC" build --release --target wasm32 "$WSZ_DIR/helper_name_clash.pion" -o "$WSZ_DIR/clash_raw.wasm"
PION_CACHE_DIR="$WSZ_CAS/clash" \
  "$PIONC" build --release --target wasm32 "$WSZ_DIR/helper_name_clash.pion" -o "$WSZ_DIR/clash_opt.wasm"
for clash_w in "$WSZ_DIR/clash_raw.wasm" "$WSZ_DIR/clash_opt.wasm"; do
  node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const bytes = fs.readFileSync(process.argv[1]);
  if (!WebAssembly.validate(bytes)) { console.error("invalid clash wasm:", process.argv[1]); process.exit(1); }
  const mod = await import(pathToFileURL(process.argv[2]).href);
  const rt = mod.createPionRuntime({});
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const c = instance.exports.pion_arr_new(5);
  const o = instance.exports.other(5);
  const g = instance.exports.get_pair(5);
  if (c !== 12 || o !== 2 || g !== 6) {
    console.error("FAIL: clash exports mismatch:", { file: process.argv[1], c, o, g });
    process.exit(1);
  }
})().catch((e) => { console.error(e); process.exit(1); });
' "$clash_w" "$PION_WASM_RT"
done
echo "  wasm_size_opts (extern C runtime helper name clash raw+opt: 12/2/6): OK"

# Long strings (> 256 B) stay unpacked so crossing 7 -> 8 strings never inflates initial memory pages.
python3 -S - "$WSZ_DIR" <<'PY'
import os, sys
root = sys.argv[1]
for n in (7, 8):
    chunk_len = 65536 // n
    rem = 65536 - chunk_len * n
    lines = ["pub fn main(world : World) -> Int {", "  let mut s = 0"]
    for i in range(n):
        L = chunk_len + (rem if i == n - 1 else 0)
        ch = chr(ord("a") + i)
        lines.append(f'  s = s + "{ch * L}".length()')
    lines.append('  io_println(world, s.to_string())')
    lines.append("  0")
    lines.append("}")
    with open(os.path.join(root, f"long_str_{n}.pion"), "w") as f:
        f.write("\n".join(lines) + "\n")
PY
PION_CACHE_DIR="$WSZ_CAS/long7" PION_NO_WASM_OPT=1 \
  "$PIONC" build --release --target wasm32 "$WSZ_DIR/long_str_7.pion" -o "$WSZ_DIR/long7.wasm"
PION_CACHE_DIR="$WSZ_CAS/long8" PION_NO_WASM_OPT=1 \
  "$PIONC" build --release --target wasm32 "$WSZ_DIR/long_str_8.pion" -o "$WSZ_DIR/long8.wasm"
node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const [w7, w8, rtPath] = process.argv.slice(1);
  const mod = await import(pathToFileURL(rtPath).href);
  const run = async (p) => {
    let out = "";
    const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
    const { instance } = await WebAssembly.instantiate(fs.readFileSync(p), rt.imports);
    rt.bindExports(instance.exports);
    const initPages = instance.exports.memory.buffer.byteLength / 65536;
    const rc = instance.exports.main(0, 0n);
    if (rc !== 0 || out.trim() !== "65536") {
      console.error("FAIL long_str:", p, rc, out);
      process.exit(1);
    }
    return initPages;
  };
  const p7 = await run(w7);
  const p8 = await run(w8);
  if (p8 > p7) {
    console.error("FAIL: >256B strings inflated initial memory pages:", p7, "->", p8);
    process.exit(1);
  }
  console.log("  wasm_size_opts (long >256B string memory pages 7=" + p7 + " vs 8=" + p8 + "): OK");
})().catch((e) => { console.error(e); process.exit(1); });
' "$WSZ_DIR/long7.wasm" "$WSZ_DIR/long8.wasm" "$PION_WASM_RT"

# Regression 6 (R2 P1): enum variant shadowed by `extern "C" fn` and top-level closure must NEVER be treated as pure.
cat > "$WSZ_DIR/shadow_ctor_extern.pion" <<'EOF'
let LOG : Array[Int] = []

enum Ev {
  Hit(Int)
}

pub extern "C" fn Hit(x : Int) -> Int {
  LOG.push(x)
  x
}

let UNUSED : Int = unsafe { Hit(1) }

pub fn main(world : World) -> Int {
  io_println(world, LOG.length().to_string())
  0
}
EOF
cat > "$WSZ_DIR/shadow_ctor_closure.pion" <<'EOF'
let LOG : Array[Int] = []

enum Ev {
  Hit(Int)
}

let Hit : (Int) -> Int = fn(x : Int) -> Int {
  LOG.push(x)
  x
}

let UNUSED : Int = Hit(1)

pub fn main(world : World) -> Int {
  io_println(world, LOG.length().to_string())
  0
}
EOF
for sc in shadow_ctor_extern shadow_ctor_closure; do
  PION_CACHE_DIR="$WSZ_CAS/$sc" "$PIONC" build --release "$WSZ_DIR/$sc.pion" -o "$WSZ_DIR/${sc}_nat"
  SC_NAT=$("$WSZ_DIR/${sc}_nat")
  PION_CACHE_DIR="$WSZ_CAS/$sc" PION_NO_WASM_OPT=1 \
    "$PIONC" build --release --target wasm32 "$WSZ_DIR/$sc.pion" -o "$WSZ_DIR/$sc.wasm"
  node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const [wasmPath, rtPath, expected, label] = process.argv.slice(1);
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== "1" || expected.trim() !== "1") {
    console.error("FAIL " + label + ": nat=" + expected.trim() + " wasm=" + out.trim() + " rc=" + rc);
    process.exit(1);
  }
  console.log("  wasm_size_opts (" + label + " nat=1 wasm=1): OK");
})().catch((e) => { console.error(e); process.exit(1); });
' "$WSZ_DIR/$sc.wasm" "$PION_WASM_RT" "$SC_NAT" "$sc"
done

# Regression 7 (R2 P2): packages whose names contain `_fn_` or `_m_` must still prune unread pure consts.
MFN_DIR="$WSZ_DIR/ws_fn_pkg"
mkdir -p "$MFN_DIR/packages/math_fn_ops" "$MFN_DIR/packages/math_m_ops" "$MFN_DIR/packages/app"
cat > "$MFN_DIR/pion.toml" <<'EOF'
[workspace]
members = ["packages/math_fn_ops", "packages/math_m_ops", "packages/app"]
EOF
cat > "$MFN_DIR/packages/math_fn_ops/pion.toml" <<'EOF'
[package]
name = "math_fn_ops"
version = "0.1.0"
EOF
cat > "$MFN_DIR/packages/math_fn_ops/lib.pion" <<'EOF'
pub let UNREAD_FN_PKG_ARR : Array[String] = ["SENTINEL_MATH_FN_OPS_UNREAD_111"]
let PRIV_FN_PKG_ARR : Array[String] = ["SENTINEL_MATH_FN_OPS_PRIV_222"]
pub fn live_fn_val() -> Int { 41 }
EOF
cat > "$MFN_DIR/packages/math_m_ops/pion.toml" <<'EOF'
[package]
name = "math_m_ops"
version = "0.1.0"
EOF
cat > "$MFN_DIR/packages/math_m_ops/lib.pion" <<'EOF'
pub let UNREAD_M_PKG_ARR : Array[String] = ["SENTINEL_MATH_M_OPS_UNREAD_333"]
pub fn live_m_val() -> Int { 1 }
EOF
cat > "$MFN_DIR/packages/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
math_fn_ops = { path = "../math_fn_ops" }
math_m_ops = { path = "../math_m_ops" }
EOF
cat > "$MFN_DIR/packages/app/main.pion" <<'EOF'
import "math_fn_ops"
import "math_m_ops"

pub fn main(world : World) -> Int {
  io_println(world, (math_fn_ops::live_fn_val() + math_m_ops::live_m_val()).to_string())
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/fn_pkg" PION_NO_WASM_OPT=1 \
  "$PIONC" build --release --target wasm32 "$MFN_DIR/packages/app" -o "$WSZ_DIR/fn_pkg.wasm"
node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const [wasmPath, rtPath] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  const txt = bytes.toString("latin1");
  for (const dead of [
    "SENTINEL_MATH_FN_OPS_UNREAD_111",
    "SENTINEL_MATH_FN_OPS_PRIV_222",
    "SENTINEL_MATH_M_OPS_UNREAD_333",
  ]) {
    if (txt.includes(dead)) {
      console.error("FAIL: unread const sentinel survived in _fn_/_m_ package:", dead);
      process.exit(1);
    }
  }
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== "42") {
    console.error("FAIL fn_pkg:", rc, out);
    process.exit(1);
  }
  console.log("  wasm_size_opts (_fn_/_m_ package name pure const DCE): OK");
})().catch((e) => { console.error(e); process.exit(1); });
' "$WSZ_DIR/fn_pkg.wasm" "$PION_WASM_RT"

# Regression 8 (Wave 3A): 4-byte `w $sym` const tuple/struct tables + cross-pkg str1 const batching
# Verify exact runtime values, mutable-field drop (delta_leaked=0), fresh copies per call, and init order.
W3A_DIR="$WSZ_DIR/w3a_pkg"
mkdir -p "$W3A_DIR/packages/ui" "$W3A_DIR/packages/app"
cat > "$W3A_DIR/pion.toml" <<'EOF'
[workspace]
members = ["packages/ui", "packages/app"]
EOF
cat > "$W3A_DIR/packages/ui/pion.toml" <<'EOF'
[package]
name = "ui"
version = "0.1.0"
EOF
cat > "$W3A_DIR/packages/ui/lib.pion" <<'EOF'
pub struct Style {
  pub raw : String
  pub seq : Int
}

pub struct Counter {
  pub mut n : Int
}

pub let SEQ : Counter = Counter::{ n: 0 }

pub fn css(s : String) -> Style {
  SEQ.n = SEQ.n + 1
  Style::{ raw: s, seq: SEQ.n }
}

pub fn alt(s : String) -> Style {
  SEQ.n = SEQ.n + 10
  Style::{ raw: s, seq: SEQ.n }
}
EOF
cat > "$W3A_DIR/packages/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ui = { path = "../ui" }
EOF
cat > "$W3A_DIR/packages/app/main.pion" <<'EOF'
import "ui"

struct Row {
  k : String
  v : String
  n : Int
  f : Float
  ok : Bool
  opt : Option[String]
}

struct MutItem {
  mut name : String
  mut tag : Option[String]
  id : Int
}

let c0 : ui::Style = ui::css("a0")
let c1 : ui::Style = ui::css("a1")
let c2 : ui::Style = ui::css("a2")
let c3 : ui::Style = ui::css("a3")
let c4 : ui::Style = ui::css("a4")
let c5 : ui::Style = ui::css("a5")
let c6 : ui::Style = ui::css("a6")
let c7 : ui::Style = ui::css("a7")
let mid : ui::Style = ui::alt("m0")
let d0 : ui::Style = ui::css("b0")
let d1 : ui::Style = ui::css("b1")
let d2 : ui::Style = ui::css("b2")
let d3 : ui::Style = ui::css("b3")
let d4 : ui::Style = ui::css("b4")
let d5 : ui::Style = ui::css("b5")
let d6 : ui::Style = ui::css("b6")
let d7 : ui::Style = ui::css("b7")

pub let PAIRS : Array[(String, String)] = [
  ("en.ok", "OK"),
  ("en.cancel", "Cancel"),
  ("en.save", "Save"),
  ("en.quit", "Quit"),
  ("en.help", "Help"),
  ("en.open", "Open"),
  ("en.edit", "Edit"),
  ("en.view", "View"),
]

fn make_rows() -> Array[Row] {
  [
    Row::{ v: "v0", k: "k0", n: -7, f: -1.5f, ok: true, opt: None },
    Row::{ k: "k1", v: "v1", n: 0, f: 0.25f, ok: false, opt: Option::None },
    Row::{ k: "k2", v: "v2", n: 42, f: 2.5f, ok: true, opt: None },
    Row::{ k: "k3", v: "v3", n: 99, f: 3.75f, ok: false, opt: None },
    Row::{ k: "k4", v: "v4", n: 10, f: 1.0f, ok: true, opt: None },
    Row::{ k: "k5", v: "v5", n: 20, f: 2.0f, ok: false, opt: None },
    Row::{ k: "k6", v: "v6", n: 30, f: 3.0f, ok: true, opt: None },
    Row::{ k: "k7", v: "v7", n: 40, f: 4.0f, ok: false, opt: None },
  ]
}

fn make_muts() -> Array[MutItem] {
  [
    MutItem::{ name: "m0", tag: None, id: 10 },
    MutItem::{ name: "m1", tag: None, id: 20 },
    MutItem::{ name: "m2", tag: None, id: 30 },
    MutItem::{ name: "m3", tag: None, id: 40 },
    MutItem::{ name: "m4", tag: None, id: 50 },
    MutItem::{ name: "m5", tag: None, id: 60 },
    MutItem::{ name: "m6", tag: None, id: 70 },
    MutItem::{ name: "m7", tag: None, id: 80 },
  ]
}

fn exercise_temp(iter : Int) -> Int {
  let a = make_muts()
  let b = make_muts()
  a[0].name = "heap_" + iter.to_string()
  a[1].tag = Some("tag_" + iter.to_string())
  if b[0].name != "m0" {
    panic("fresh struct array aliased")
  }
  if !(b[1].tag is None) {
    panic("fresh opt field aliased")
  }
  a[0].name.length() + b[7].id
}

pub extern "C" fn w3a_temp_probe(n : Int) -> Int = "w3a_temp_probe" {
  let mut acc = 0
  let mut i = 0
  while i < n {
    let rs = make_rows()
    acc = acc + rs[i % 8].n + exercise_temp(i)
    i = i + 1
  }
  acc
}

pub fn main(world : World) -> Int {
  if c0.seq != 1 || c7.seq != 8 || mid.seq != 18 || d0.seq != 19 || d7.seq != 26 {
    panic("bad str1 batch init order")
  }
  if c0.raw != "a0" || mid.raw != "m0" || d7.raw != "b7" {
    panic("bad str1 batch payload")
  }
  if PAIRS.length() != 8 || PAIRS[0].0 != "en.ok" || PAIRS[7].1 != "View" {
    panic("bad tuple table")
  }
  let rows = make_rows()
  if rows[0].k != "k0" || rows[0].v != "v0" || rows[0].n != -7 || rows[0].f != -1.5f || !rows[0].ok || !(rows[0].opt is None) {
    panic("bad row[0]")
  }
  if rows[3].n != 99 || rows[3].f != 3.75f || rows[3].ok {
    panic("bad row[3]")
  }
  let mut acc = 0
  let mut i = 0
  while i < 8 {
    acc = acc + exercise_temp(i)
    i = i + 1
  }
  io_println(world, "w3a_ok:" + d7.seq.to_string() + ":" + acc.to_string())
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3a_nat" "$PIONC" build "$W3A_DIR/packages/app" -o "$WSZ_DIR/w3a_nat"
W3A_NAT_OUT="$("$WSZ_DIR/w3a_nat")"
PION_CACHE_DIR="$WSZ_CAS/w3a_wasm" "$PIONC" build --release --target wasm32 "$W3A_DIR/packages/app" -o "$WSZ_DIR/w3a_rel.wasm"
node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const [wasmPath, rtPath, natOut] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  if (!WebAssembly.validate(bytes)) {
    console.error("FAIL w3a: invalid wasm");
    process.exit(1);
  }
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== natOut.trim() || !out.trim().startsWith("w3a_ok:26:")) {
    console.error("FAIL w3a parity:", rc, JSON.stringify(out), JSON.stringify(natOut));
    process.exit(1);
  }
  const countNonImmortal = () => {
    const dv = new DataView(instance.exports.memory.buffer);
    const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
    const hp = dv.getUint32(ctl + 36, true);
    const hb = dv.getUint32(ctl + 44, true);
    let cur = hb, live = 0;
    while (cur + 8 <= hp) {
      const sz = dv.getUint32(cur, true);
      const magic = dv.getUint32(cur + 4, true);
      if (sz < 16 || cur + sz > hp) {
        console.error("FAIL w3a heap corrupt at", cur, sz);
        process.exit(1);
      }
      if (magic === 0x50494f4e) {
        const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
        if ((flags & 2) === 0) live++;
      }
      cur += sz;
    }
    return live;
  };
  // Mutable `!Send` globals are plain objects on Wasm32 (never immortalized): the `pub` PAIRS
  // (header and raw backing buffer; its 8 `(String, String)` tuples are stored flat in the buffer)
  // and the ui `SEQ` counter = 3 live non-immortal objects;
  // the immutable Send Style constants are immortal. The probe must not add any.
  const baseLive = countNonImmortal();
  const probe1 = instance.exports.w3a_temp_probe(20);
  const afterLive = countNonImmortal();
  if (baseLive !== 3 || afterLive !== baseLive || probe1 <= 0) {
    console.error("FAIL w3a leak check: baseLive=" + baseLive + " afterLive=" + afterLive + " probe1=" + probe1);
    process.exit(1);
  }
  console.log("  wasm_size_opts (Wave 3A tuple/struct tables + str1 batch + delta_leaked=0): OK (" + out.trim() + ")");
})().catch((e) => { console.error(e); process.exit(1); });
' "$WSZ_DIR/w3a_rel.wasm" "$PION_WASM_RT" "$W3A_NAT_OUT"

# Regression 8b (Wave 3A P1): extern "C" exports colliding with __pion_const_obj_arr / __pion_const_ptr32_obj_arr.
cat > "$WSZ_DIR/w3a_clash.pion" <<'EOF'
pub extern "C" fn user_h1(x : Int) -> Int = "__pion_const_obj_arr" { x + 1 }
pub extern "C" fn user_h2(x : Int) -> Int = "__pion_const_ptr32_obj_arr" { x + 2 }

pub fn pairs() -> Array[(String, String)] {
  [
    ("k0", "v0"), ("k1", "v1"), ("k2", "v2"), ("k3", "v3"),
    ("k4", "v4"), ("k5", "v5"), ("k6", "v6"), ("k7", "v7"),
  ]
}

pub fn main(world : World) -> Int {
  let ps = pairs()
  io_println(world, (unsafe { user_h1(40) } + unsafe { user_h2(0) }).to_string() + ":" + ps.length().to_string())
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3a_clash_nat" "$PIONC" build "$WSZ_DIR/w3a_clash.pion" -o "$WSZ_DIR/w3a_clash_nat"
W3A_CLASH_NAT="$("$WSZ_DIR/w3a_clash_nat")"
PION_CACHE_DIR="$WSZ_CAS/w3a_clash_wasm" "$PIONC" build --release --target wasm32 "$WSZ_DIR/w3a_clash.pion" -o "$WSZ_DIR/w3a_clash.wasm"
node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const [wasmPath, rtPath, natOut] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  if (!WebAssembly.validate(bytes)) {
    console.error("FAIL w3a_clash: invalid wasm");
    process.exit(1);
  }
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== "43:8" || natOut.trim() !== "43:8") {
    console.error("FAIL w3a_clash:", rc, JSON.stringify(out), JSON.stringify(natOut));
    process.exit(1);
  }
  console.log("  wasm_size_opts (Wave 3A extern C helper clash nat=43:8 wasm=43:8): OK");
})().catch((e) => { console.error(e); process.exit(1); });
' "$WSZ_DIR/w3a_clash.wasm" "$PION_WASM_RT" "$W3A_CLASH_NAT"

# Regression 8c (Wave 3A R2 P1): package alias `Mutex` must NOT be rerouted by
# str1 const batching at 7 or 8 consecutive `Mutex::new("...")` consts (native & wasm32).
mkdir -p "$WSZ_DIR/w3a_mutex_ws/shadow" "$WSZ_DIR/w3a_mutex_ws/app7" "$WSZ_DIR/w3a_mutex_ws/app8"
cat > "$WSZ_DIR/w3a_mutex_ws/pion.toml" <<'EOF'
[workspace]
members = ["shadow", "app7", "app8"]
EOF
cat > "$WSZ_DIR/w3a_mutex_ws/shadow/pion.toml" <<'EOF'
[package]
name = "shadow"
version = "0.1.0"
EOF
cat > "$WSZ_DIR/w3a_mutex_ws/shadow/shadow.pion" <<'EOF'
let hits : Array[Int] = [0]
pub fn new(s : String) -> Mutex[String] {
  hits[0] = hits[0] + 1
  Mutex::new(s)
}
pub fn count() -> Int { hits[0] }
EOF
for N in 7 8; do
  cat > "$WSZ_DIR/w3a_mutex_ws/app${N}/pion.toml" <<EOF
[package]
name = "app${N}"
version = "0.1.0"

[dependencies]
shadow = { path = "../shadow" }
EOF
  {
    echo 'import "shadow" as Mutex'
    i=0
    while [ "$i" -lt "$N" ]; do
      echo "let m${i} : Mutex[String] = Mutex::new(\"s${i}\")"
      i=$((i + 1))
    done
    echo 'pub fn main(world : World) -> Int {'
    echo '  let _ = m0.lock()'
    echo '  io_println(world, Mutex::count().to_string())'
    echo '  0'
    echo '}'
  } > "$WSZ_DIR/w3a_mutex_ws/app${N}/main.pion"
  PION_CACHE_DIR="$WSZ_CAS/w3a_mx_nat_${N}" "$PIONC" build "$WSZ_DIR/w3a_mutex_ws/app${N}" -o "$WSZ_DIR/w3a_mx_nat_${N}"
  MX_NAT="$("$WSZ_DIR/w3a_mx_nat_${N}")"
  PION_CACHE_DIR="$WSZ_CAS/w3a_mx_wasm_${N}" "$PIONC" build --release --target wasm32 "$WSZ_DIR/w3a_mutex_ws/app${N}" -o "$WSZ_DIR/w3a_mx_${N}.wasm"
  node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const [wasmPath, rtPath, natOut, n] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== "0" || natOut.trim() !== "0") {
    console.error("FAIL w3a_mutex_shadow N=" + n + ":", rc, JSON.stringify(out), JSON.stringify(natOut));
    process.exit(1);
  }
})().catch((e) => { console.error(e); process.exit(1); });
' "$WSZ_DIR/w3a_mx_${N}.wasm" "$PION_WASM_RT" "$MX_NAT" "$N"
done
echo "  wasm_size_opts (Wave 3A Mutex alias shadow N=7,8 nat=0 wasm=0): OK"

# Regression 9 (Wave 3B): compact `$__pion_rtw2_box1..5` constructors (drop / retain masks) + Wasm32 RC cleanup
# parity across native & Wasm32 (Node + Web), 0 slab leaks, and extern "C" clash safety.
cat > "$WSZ_DIR/w3b_helpers.pion" <<'EOF'
enum Tagged {
  Empty
  One(String)
  Two(Int, Float)
  Three(String, Double, Bool)
}

enum Niche2 {
  Nil
  Pair(String, Int)
}

struct Box2 { a : String, b : Int }
struct Box3 { a : Int, b : Float, c : Double }
struct Box4 { a : String, b : Int, c : UInt, d : String }
struct Box1 { a : String }
struct Box5 { a : String, b : Int, c : String, d : String, e : Int }
struct GenBox[T] { a : T, b : T }
trait Len { fn len2(self : Self) -> Int }
impl Len for Box2 { fn len2(self : Box2) -> Int { self.a.length() + self.b } }

fn gen_pair[T](x : T, y : T) -> GenBox[T] { GenBox::{ a: x, b: y } }

fn run_once(k : Int) -> String {
  let s = "item_" + k.to_string()
  let s2 = "tag_" + (k + 1).to_string()
  let o_int : Option[Int] = Some(-k)
  let r_ok : Result[String, Int] = Ok(s)
  let r_err : Result[String, Int] = Err(k + 10)
  let t1 = Tagged::One(s)
  let t2 = Tagged::Two(-7, -1.5f)
  let t3 = Tagged::Three(s2, 2.25, k % 2 == 0)
  let n2 = Niche2::Pair(s, k * 3)
  let b2 = Box2::{ a: s, b: -k }
  let b3 = Box3::{ a: k, b: 0.25f, c: -3.5 }
  let b4 = Box4::{ a: s, b: k, c: 4000000000U, d: s2 }
  let b4_sp = Box4::{ ..b4, b: k + 5 }
  let tp2 = (s, -11)
  let tp3 = (k, -0.5f, s2)
  let tp4 = (s, k, true, 1.5)
  let c0 = fn(x : Int) -> Int { x + k }
  let c1 = fn(x : Int) -> Int { x + s.length() }
  let mut cell = k
  let c2 = fn(x : Int) -> Int { cell = cell + x + s.length(); cell }
  let c3 = fn(x : Int) -> Int { x + k + s.length() + b2.b }
  let c4 = fn(x : Int) -> Int { x + k + s.length() + b2.b + b4_sp.d.length() }
  let b1 = Box1::{ a: s }
  let b5 = Box5::{ a: s, b: k, c: s2, d: s, e: -k }
  let g2 = gen_pair(s, s2)
  let os : Option[String] = Some(s2)
  let dl : dyn Len = b2
  let c5 = fn(x : Int) -> Int { x + s.length() + s2.length() + b1.a.length() + b5.c.length() }
  let mut sum = c0(1) + c1(2) + c2(3) + c2(4) + c3(5) + c4(6) + c5(7)
  sum = sum + b3.a + tp2.1 + tp3.0 + tp4.1 + b4_sp.b
  sum = sum + b1.a.length() + b5.e + b5.d.length() + g2.b.length() + dl.len2() + s.length() + s2.length()
  match os { Some(v) => sum = sum + v.length(); None => () }
  let mut fsum = 0.0
  match o_int { Some(v) => sum = sum + v; None => () }
  match r_ok { Ok(v) => sum = sum + v.length(); Err(e) => sum = sum + e }
  match r_err { Ok(v) => sum = sum + v.length(); Err(e) => sum = sum + e }
  match t1 { Tagged::One(v) => sum = sum + v.length(); _ => () }
  match t2 { Tagged::Two(a, f) => { sum = sum + a; fsum = fsum + f.to_double() }; _ => () }
  match t3 { Tagged::Three(v, d, b) => { sum = sum + v.length() + (if b { 1 } else { 0 }); fsum = fsum + d }; _ => () }
  match n2 { Niche2::Pair(v, a) => sum = sum + v.length() + a; Niche2::Nil => () }
  fsum = fsum + b3.b.to_double() + b3.c + tp3.1.to_double() + tp4.3
  sum.to_string() + ":" + b4_sp.c.to_string() + ":" + fsum.to_string() + ":" + cell.to_string()
}

pub extern "C" fn w3b_probe(n : Int) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < n {
    acc = acc + run_once(i).length()
    i = i + 1
  }
  acc
}

pub fn main(world : World) -> Int {
  io_println(world, run_once(3) + "|" + run_once(4))
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3b_nat" "$PIONC" build "$WSZ_DIR/w3b_helpers.pion" -o "$WSZ_DIR/w3b_helpers_nat"
W3B_NAT_OUT="$("$WSZ_DIR/w3b_helpers_nat")"
PION_CACHE_DIR="$WSZ_CAS/w3b_wasm" "$PIONC" build --release --target wasm32 "$WSZ_DIR/w3b_helpers.pion" -o "$WSZ_DIR/w3b_helpers.wasm"
node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
  const [wasmPath, rtPath, natOut] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  if (!WebAssembly.validate(bytes)) { console.error("FAIL w3b_helpers: invalid wasm"); process.exit(1); }
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== natOut.trim()) {
    console.error("FAIL w3b_helpers parity:", rc, JSON.stringify(out), JSON.stringify(natOut));
    process.exit(1);
  }
  const countNonImmortal = () => {
    const dv = new DataView(instance.exports.memory.buffer);
    const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
    const hp = dv.getUint32(ctl + 36, true);
    const hb = dv.getUint32(ctl + 44, true);
    let cur = hb, live = 0;
    while (cur + 8 <= hp) {
      const sz = dv.getUint32(cur, true);
      const magic = dv.getUint32(cur + 4, true);
      if (sz < 16 || cur + sz > hp) {
        console.error("FAIL w3b heap corrupt at", cur, sz);
        process.exit(1);
      }
      if (magic === 0x50494f4e) {
        const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
        if ((flags & 2) === 0) live++;
      }
      cur += sz;
    }
    return live;
  };
  const baseLive = countNonImmortal();
  const p = instance.exports.w3b_probe(20);
  const afterLive = countNonImmortal();
  if (p <= 0 || baseLive !== 0 || afterLive !== 0) {
    console.error("FAIL w3b_helpers leak: baseLive=" + baseLive + " afterLive=" + afterLive + " p=" + p);
    process.exit(1);
  }
  console.log("  wasm_size_opts (Wave 3B __pion_rtw2_box1..5 + RC cleanup " + rtPath.split("/").pop() + " leaked=0): OK (" + out.trim() + ")");
' "$WSZ_DIR/w3b_helpers.wasm" @RT@ "$W3B_NAT_OUT"

cat > "$WSZ_DIR/w3b_clash.pion" <<'EOF'
pub extern "C" fn user_b2(x : Int) -> Int = "__pion_w_box2" { x + 1 }
pub extern "C" fn user_c1(x : Int) -> Int = "__pion_w_clo1" { x + 2 }

fn run_clo(s : String) -> Int {
  let o : Option[Int] = Some(5)
  let f = fn(y : Int) -> Int { y + s.length() }
  let v = match o { Some(k) => k; None => 0 }
  f(v)
}

pub fn main(world : World) -> Int {
  io_println(world, (unsafe { user_b2(10) } + unsafe { user_c1(20) } + run_clo("he" + "llo")).to_string())
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3b_clash_nat" "$PIONC" build "$WSZ_DIR/w3b_clash.pion" -o "$WSZ_DIR/w3b_clash_nat"
W3B_CLASH_NAT="$("$WSZ_DIR/w3b_clash_nat")"
PION_CACHE_DIR="$WSZ_CAS/w3b_clash_wasm" "$PIONC" build --release --target wasm32 "$WSZ_DIR/w3b_clash.pion" -o "$WSZ_DIR/w3b_clash.wasm"
node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const [wasmPath, rtPath, natOut] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  if (!WebAssembly.validate(bytes)) { console.error("FAIL w3b_clash: invalid wasm"); process.exit(1); }
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== "43" || natOut.trim() !== "43") {
    console.error("FAIL w3b_clash:", rc, JSON.stringify(out), JSON.stringify(natOut));
    process.exit(1);
  }
  console.log("  wasm_size_opts (Wave 3B extern C helper clash nat=43 wasm=43): OK");
})().catch((e) => { console.error(e); process.exit(1); });
' "$WSZ_DIR/w3b_clash.wasm" "$PION_WASM_RT" "$W3B_CLASH_NAT"

# A Wasm32 user export may take the native constructor's name `pion_box2`: the module
# builds its own constructors under the reserved `__pion_rtw2_box<n>` names.
cat > "$WSZ_DIR/w3b_pbox.pion" <<'EOF'
pub extern "C" fn user_pb2(x : Int) -> Int = "pion_box2" { x + 3 }

struct Pr { a : String, b : Int }

fn mk_pr(s : String) -> Pr { Pr::{ a: s, b: 4 } }

pub fn main(world : World) -> Int {
  let ps = [mk_pr("wo" + "rld")]
  io_println(world, (unsafe { user_pb2(30) } + ps[0].a.length() + ps[0].b).to_string())
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3b_pbox" "$PIONC" build --release --target wasm32 --emit-ssa "$WSZ_DIR/w3b_pbox.ssa" "$WSZ_DIR/w3b_pbox.pion" -o "$WSZ_DIR/w3b_pbox.wasm"
grep -q 'call \$__pion_rtw2_box2(' "$WSZ_DIR/w3b_pbox.ssa" || { echo "FAIL w3b_pbox: no __pion_rtw2_box2 constructor" >&2; exit 1; }
node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const [wasmPath, rtPath] = process.argv.slice(1);
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== "42" || Number(instance.exports.pion_box2(4)) !== 7) {
    console.error("FAIL w3b_pbox:", rc, JSON.stringify(out));
    process.exit(1);
  }
  console.log("  wasm_size_opts (user extern C pion_box2 beside __pion_rtw2_box2 = 42): OK");
})().catch((e) => { console.error(e); process.exit(1); });
' "$WSZ_DIR/w3b_pbox.wasm" "$PION_WASM_RT"

# Regression 9a2: Compact Wasm32 stack-immortal helpers (__pion_rtw2_stk_hdr/clo1..4/box2..4)
# across dev/release, --profile=alloc,rc, --wasm-plugin (0 imports), and extern "C" clash.
cat > "$WSZ_DIR/w3b_stk.pion" <<'EOF'
struct Pair { a : Int; b : Double }
struct Quad { a : Int; b : Float; c : Int; d : String }
struct Five { a : Int; b : Int; c : Int; d : Int; e : Int }
fn apply_cb(cb : (Int) -> Int) -> Int {
  let mut s = 0; let mut i = 0
  while i < 2 { s = s + cb(3 + i); i = i + 1 }
  s
}
fn sum_pair(p : Pair) -> Int {
  let mut s = 0; let mut i = 0
  while i < 2 { s = s + p.a + (p.b * 2.0).to_int(); i = i + 1 }
  s
}
fn sum_quad(q : Quad) -> Int {
  let mut s = 0; let mut i = 0
  while i < 2 { s = s + q.a + (q.b * 2.0f).to_int() + q.c + q.d.length(); i = i + 1 }
  s
}
fn sum_five(f : Five) -> Int {
  let mut s = 0; let mut i = 0
  while i < 2 { s = s + f.a + f.b + f.c + f.d + f.e; i = i + 1 }
  s
}
fn unwrap_opt(o : Option[Int]) -> Int {
  let mut s = 0; let mut i = 0
  while i < 2 { s = s + match o { Some(v) => v; None => -1 }; i = i + 1 }
  s
}
fn view_len(v : StrView) -> Int {
  let mut s = 0; let mut i = 0
  while i < 2 { s = s + v.length(); i = i + 1 }
  s
}

pub extern "C" fn stk_probe(k : Int) -> Int {
  let s = "ab" + k.to_string()
  let mut acc = 0
  let mut i = 0
  while i < 4 {
    let a = k + i
    let b = k + 1
    let c = k + 2
    let d = k + 3
    let e = k + 4
    acc = acc + apply_cb(fn(x : Int) -> Int { x + a })
    acc = acc + apply_cb(fn(x : Int) -> Int { x + a + b })
    acc = acc + apply_cb(fn(x : Int) -> Int { x + a + b + c })
    acc = acc + apply_cb(fn(x : Int) -> Int { x + a + b + c + d })
    acc = acc + apply_cb(fn(x : Int) -> Int { x + a + b + c + d + e })
    acc = acc + sum_pair(Pair::{ a: a, b: 3.5 })
    acc = acc + sum_quad(Quad::{ a: a, b: 2.5f, c: c, d: s })
    acc = acc + sum_five(Five::{ a: a, b: b, c: c, d: d, e: e })
    acc = acc + unwrap_opt(Some(a + 9))
    acc = acc + view_len(s.view(1, s.length()))
    i = i + 1
  }
  acc
}

pub fn main(world : World) -> Int {
  io_println(world, unsafe { stk_probe(10) }.to_string())
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3b_stk_nat" "$PIONC" build "$WSZ_DIR/w3b_stk.pion" -o "$WSZ_DIR/w3b_stk_nat"
W3B_STK_NAT="$("$WSZ_DIR/w3b_stk_nat")"
PION_CACHE_DIR="$WSZ_CAS/w3b_stk_rel" "$PIONC" build --release --target wasm32 "$WSZ_DIR/w3b_stk.pion" -o "$WSZ_DIR/w3b_stk_rel.wasm"
PION_CACHE_DIR="$WSZ_CAS/w3b_stk_prof" "$PIONC" build --target wasm32 --profile=alloc,rc "$WSZ_DIR/w3b_stk.pion" -o "$WSZ_DIR/w3b_stk_prof.wasm"
sed '/^pub fn main(/,$d' "$WSZ_DIR/w3b_stk.pion" > "$WSZ_DIR/w3b_stk_plug.pion"
PION_CACHE_DIR="$WSZ_CAS/w3b_stk_plug" "$PIONC" build --release --target wasm32 --wasm-plugin --no-main "$WSZ_DIR/w3b_stk_plug.pion" -o "$WSZ_DIR/w3b_stk_plug.wasm"
node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
  const [relWasm, profWasm, plugWasm, rtPath, natOut] = process.argv.slice(1);
  const mod = await import(pathToFileURL(rtPath).href);
  for (const [label, wp] of [["rel", relWasm], ["prof", profWasm]]) {
    const bytes = fs.readFileSync(wp);
    if (!WebAssembly.validate(bytes)) { console.error("FAIL w3b_stk invalid:", label); process.exit(1); }
    let out = "";
    const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
    const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
    rt.bindExports(instance.exports);
    const rc = instance.exports.main(0, 0n);
    if (rc !== 0 || out.trim() !== natOut.trim()) {
      console.error("FAIL w3b_stk parity:", label, rc, JSON.stringify(out), JSON.stringify(natOut));
      process.exit(1);
    }
  }
  const plugBytes = fs.readFileSync(plugWasm);
  const plugMod = await WebAssembly.compile(plugBytes);
  const imps = WebAssembly.Module.imports(plugMod);
  if (imps.length !== 0) { console.error("FAIL w3b_stk plugin imports:", imps); process.exit(1); }
  const plugInst = await WebAssembly.instantiate(plugMod, {});
  const pv = plugInst.exports.stk_probe(10);
  if (String(pv) !== natOut.trim()) { console.error("FAIL w3b_stk plugin:", pv, natOut); process.exit(1); }
  console.log("  wasm_size_opts (compact __pion_rtw2_stk_* rel+prof+0-import-plugin " + rtPath.split("/").pop() + " val=" + pv + "): OK");
' "$WSZ_DIR/w3b_stk_rel.wasm" "$WSZ_DIR/w3b_stk_prof.wasm" "$WSZ_DIR/w3b_stk_plug.wasm" @RT@ "$W3B_STK_NAT"

# Regression 9b: Wasm32 --profile=alloc,rc classifies the compiler's closure constructor
# (`__pion_rtw2_box3`, built in the module from its SSA template) as `runtime_mem` (never `external`)
# while preserving a user `extern "C"` export named like the older `__pion_w_clo2` helper,
# across both single-file and multi-package (including pre-warmed non-profiled CAS).
cat > "$WSZ_DIR/w3b_prof.pion" <<'EOF'
pub extern "C" fn user_c2(x : Int) -> Int = "__pion_w_clo2" {
  let s = "u" + x.to_string()
  s.length() + 7
}

fn make_clo(a : String, b : String) -> (Int) -> Int {
  fn(x : Int) -> Int { x + a.length() + b.length() }
}

pub fn main(world : World) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < 16 {
    acc = acc + unsafe { user_c2(i) }
    let f = make_clo("aa" + i.to_string(), "bb" + i.to_string())
    acc = acc + f(i)
    i = i + 1
  }
  io_println(world, acc.to_string())
  0
}
EOF
W3B_PROF_JSON="$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_prof" "$PIONC" run --release --target wasm32 --profile=alloc,rc --sample-rate 1 --json "$WSZ_DIR/w3b_prof.pion")"
mkdir -p "$WSZ_DIR/w3b_mp_prof/lib" "$WSZ_DIR/w3b_mp_prof/app"
cat > "$WSZ_DIR/w3b_mp_prof/pion.toml" <<'EOF'
[workspace]
members = ["lib", "app"]
EOF
cat > "$WSZ_DIR/w3b_mp_prof/lib/pion.toml" <<'EOF'
[package]
name = "w3b_lib"
version = "0.1.0"
EOF
cat > "$WSZ_DIR/w3b_mp_prof/lib/lib.pion" <<'EOF'
pub fn make_clo2(a : String, b : String) -> (Int) -> Int {
  fn(x : Int) -> Int { x + a.length() + b.length() }
}

pub fn wrap_all[T](xs : Array[T]) -> Array[Option[T]] {
  let out : Array[Option[T]] = []
  for x in xs { out.push(Some(x)) }
  out
}
EOF
cat > "$WSZ_DIR/w3b_mp_prof/app/pion.toml" <<'EOF'
[package]
name = "w3b_app"
version = "0.1.0"

[dependencies]
w3b_lib = { path = "../lib" }
EOF
cat > "$WSZ_DIR/w3b_mp_prof/app/main.pion" <<'EOF'
import "w3b_lib"

pub fn main(world : World) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < 16 {
    let f = w3b_lib::make_clo2("x" + i.to_string(), "y" + i.to_string())
    acc = acc + f(i)
    i = i + 1
  }
  io_println(world, acc.to_string())
  0
}
EOF
# Pre-warm CAS with a normal (non-profiled) build first to verify CAS-hit .syms backfill.
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_mp_prof" "$PIONC" build --release --target wasm32 -o "$WSZ_DIR/w3b_mp_prof.wasm" "$WSZ_DIR/w3b_mp_prof/app"
W3B_MP_PROF_JSON="$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_mp_prof" "$PIONC" run --release --target wasm32 --profile=alloc,rc --sample-rate 1 --json "$WSZ_DIR/w3b_mp_prof/app")"
python3 -S - "$W3B_PROF_JSON" "$W3B_MP_PROF_JSON" <<'PY'
import json, sys
rep = json.loads(sys.argv[1])
funcs = rep.get("top_functions", [])
wclo_helper = [f for f in funcs if f.get("raw_sym") == "__pion_rtw2_box3"]
user_c2 = [f for f in funcs if f.get("raw_sym") == "__pion_w_clo2"]
mk = [f for f in funcs if f.get("raw_sym") == "pion_fn_make_clo"]
assert len(wclo_helper) == 1, f"expected __pion_rtw2_box3 frame in wasm32 profile report: {funcs}"
assert wclo_helper[0]["category"] == "runtime_mem", f"__pion_rtw2_box3 must be runtime_mem, got: {wclo_helper[0]}"
assert len(mk) == 1 and mk[0]["self_alloc_bytes"] > 0, f"closure allocations stay charged to make_clo: {funcs}"
assert len(user_c2) == 1, f"expected user extern C __pion_w_clo2 frame in wasm32 profile report: {funcs}"
assert user_c2[0]["category"] == "user" and user_c2[0]["name"] == "user_c2", f"user extern C must keep user/extern identity, got: {user_c2[0]}"

mrep = json.loads(sys.argv[2])
mfuncs = mrep.get("top_functions", [])
mwclo = [f for f in mfuncs if f.get("raw_sym", "") == "__pion_rtw2_box3"]
assert len(mwclo) > 0, f"expected multi-pkg __pion_rtw2_box3 frame in wasm32 profile report: {mfuncs}"
for f in mwclo:
    assert f["category"] == "runtime_mem", f"multi-pkg __pion_rtw2_box3 must be runtime_mem, got: {f}"
print(f"  wasm_size_opts (Wave 3B wasm32 --profile=alloc,rc single={wclo_helper[0]['raw_sym']}:{wclo_helper[0]['category']} user={user_c2[0]['name']}:{user_c2[0]['category']} mp={mwclo[0]['raw_sym']}:{mwclo[0]['category']}): OK")
PY

# Regression 9c: Wasm32 panic-branch RC barrier + instance re-entry after OOB exception.
cat > "$WSZ_DIR/w3b_oob_reentry.pion" <<'EOF'
fn touch_oob(xs : Array[Int], idx : Int, s : String) -> Int {
  let v = xs[idx]
  v + s.length()
}

pub extern "C" fn trigger_oob(idx : Int) -> Int = "trigger_oob" {
  let xs = [10, 20, 30]
  let s = "re" + "entry"
  touch_oob(xs, idx, s)
}

pub extern "C" fn ping() -> Int = "ping" {
  let a = "ok" + "!"
  34 + a.length()
}

pub fn main(world : World) -> Int {
  io_println(world, unsafe { ping() }.to_string())
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3b_oob" "$PIONC" build --release --target wasm32 -o "$WSZ_DIR/w3b_oob.wasm" "$WSZ_DIR/w3b_oob_reentry.pion"
node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
  const [wasmPath, rtPath] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  const mod = await import(pathToFileURL(rtPath).href);
  const rt = mod.createPionRuntime({ print: () => {}, println: () => {} });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const ok1 = instance.exports.trigger_oob(1);
  let trapped = false;
  try { instance.exports.trigger_oob(99); } catch (_) { trapped = true; }
  const p1 = instance.exports.ping();
  const p2 = instance.exports.ping();
  if (ok1 !== 27 || !trapped || p1 !== 37 || p2 !== 37) {
    console.error("FAIL w3b_oob_reentry:", { ok1, trapped, p1, p2 });
    process.exit(1);
  }
  console.log("  wasm_size_opts (Wave 3B OOB panic re-entry " + rtPath.split("/").pop() + "): OK");
' "$WSZ_DIR/w3b_oob.wasm" @RT@

# Regression 9d: Integer divide-by-zero Wasm32 trap barrier + instance re-entry,
# cross-package `__u0_1` sidecar remap, same-filename different-line single-file
# profile isolation, and CAS eviction removing all Wasm `.syms`/`.wasm.syms`.
cat > "$WSZ_DIR/w3b_div_reentry.pion" <<'EOF'
fn div_with_rc(n : Int, s : String) -> Int {
  let q = 20 / n
  q + s.length()
}

pub extern "C" fn trigger_div(n : Int) -> Int = "trigger_div" {
  let s = "re" + "entry"
  div_with_rc(n, s)
}

pub extern "C" fn ping() -> Int = "ping" {
  let a = "ok" + "!"
  34 + a.length()
}

pub fn main(world : World) -> Int {
  io_println(world, unsafe { ping() }.to_string())
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3b_div" "$PIONC" build --release --target wasm32 -o "$WSZ_DIR/w3b_div.wasm" "$WSZ_DIR/w3b_div_reentry.pion"
node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
  const [wasmPath, rtPath] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  const mod = await import(pathToFileURL(rtPath).href);
  const rt = mod.createPionRuntime({ print: () => {}, println: () => {} });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const ok1 = instance.exports.trigger_div(2);
  let trapped = false;
  try { instance.exports.trigger_div(0); } catch (_) { trapped = true; }
  const p1 = instance.exports.ping();
  const p2 = instance.exports.ping();
  if (ok1 !== 17 || !trapped || p1 !== 37 || p2 !== 37) {
    console.error("FAIL w3b_div_reentry:", { ok1, trapped, p1, p2 });
    process.exit(1);
  }
  console.log("  wasm_size_opts (Wave 3B div-by-zero re-entry " + rtPath.split("/").pop() + "): OK");
' "$WSZ_DIR/w3b_div.wasm" @RT@

# Cross-package `__u0_1` collision: discover the dependency's namespaced `w_box2` helper (the
# erased generic `Some` of the uncalled `wrap_all`), export a user C function with that exact name in app,
# and verify the profile keeps `user` (app C export) and the `.wasm.syms` sidecar keeps
# `runtime_mem` for the disambiguated `__u0_1` helper (the monomorphized callers never run it).
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_mp_prof" "$PIONC" build --release --target wasm32 --emit-ssa "$WSZ_DIR/w3b_mp_dep.ssa" -o "$WSZ_DIR/w3b_mp_dep.wasm" "$WSZ_DIR/w3b_mp_prof/app"
W3B_DEP_SYM="$(python3 -S - "$WSZ_DIR/w3b_mp_dep.ssa" <<'PY'
import re, sys
m = re.search(r"^function l \$([A-Za-z0-9_]*w3b_lib[A-Za-z0-9_]*w_box2)\(", open(sys.argv[1]).read(), re.M)
print(m.group(1) if m else "")
PY
)"
cat > "$WSZ_DIR/w3b_mp_prof/app/main.pion" <<EOF
import "w3b_lib"

pub extern "C" fn app_clash(x : Int) -> Int = "${W3B_DEP_SYM}" {
  let s = "c" + x.to_string()
  s.length() + 5
}

pub fn main(world : World) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < 16 {
    acc = acc + unsafe { app_clash(i) }
    let f = w3b_lib::make_clo2("x" + i.to_string(), "y" + i.to_string())
    acc = acc + f(i)
    i = i + 1
  }
  io_println(world, acc.to_string())
  0
}
EOF
W3B_MP_CLASH_JSON="$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_mp_prof" "$PIONC" run --release --target wasm32 --profile=alloc,rc --sample-rate 1 --json "$WSZ_DIR/w3b_mp_prof/app")"
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_mp_prof" "$PIONC" build --release --target wasm32 --profile=alloc,rc --emit-ssa "$WSZ_DIR/w3b_mp_clash.ssa" -o "$WSZ_DIR/w3b_mp_clash.wasm" "$WSZ_DIR/w3b_mp_prof/app"
python3 -S - "$W3B_MP_CLASH_JSON" "$W3B_DEP_SYM" "$WSZ_DIR/w3b_mp_clash.wasm.syms" <<'PY'
import json, sys
rep = json.loads(sys.argv[1])
dep_sym = sys.argv[2]
assert dep_sym, "dependency w_box2 helper not found"
funcs = rep.get("top_functions", [])
user_f = [f for f in funcs if f.get("raw_sym") == dep_sym]
assert len(user_f) == 1 and user_f[0]["category"] == "user" and user_f[0]["name"] == "app_clash", f"expected user app_clash at {dep_sym}, got: {funcs}"
rows = [l.split("\t") for l in open(sys.argv[3]).read().splitlines() if l]
dis = [r for r in rows if r[0].startswith(dep_sym + "__u")]
own = [r for r in rows if r[0] == dep_sym]
assert len(dis) == 1 and dis[0][2] == "runtime_mem", f"expected disambiguated __u*_1 helper as runtime_mem in .wasm.syms, got: {dis}"
assert len(own) == 1 and own[0][1] == "app_clash", f"expected app_clash at {dep_sym} in .wasm.syms, got: {own}"
print(f"  wasm_size_opts (Wave 3B cross-pkg __u0_1 profile remap helper={dis[0][0]}:runtime_mem user={user_f[0]['name']}:user): OK")
PY

# Same-filename different-line single-file profile isolation (distinct CAS .wasm/.syms keys)
mkdir -p "$WSZ_DIR/w3b_line1" "$WSZ_DIR/w3b_line16"
cat > "$WSZ_DIR/w3b_line1/a.pion" <<'EOF'
fn factory(a : String, b : String) -> (Int) -> Int {
  fn(x : Int) -> Int { x + a.length() + b.length() }
}
pub fn main(world : World) -> Int {
  let f = factory("p" + "q", "r" + "s")
  io_println(world, f(1).to_string())
  0
}
EOF
printf '\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n' > "$WSZ_DIR/w3b_line16/a.pion"
cat "$WSZ_DIR/w3b_line1/a.pion" >> "$WSZ_DIR/w3b_line16/a.pion"
W3B_L1_JSON="$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_iso" "$PIONC" run --target wasm32 --profile=alloc,rc --sample-rate 1 --json "$WSZ_DIR/w3b_line1/a.pion")"
W3B_L16_JSON="$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_iso" "$PIONC" run --target wasm32 --profile=alloc,rc --sample-rate 1 --json "$WSZ_DIR/w3b_line16/a.pion")"
python3 -S - "$W3B_L1_JSON" "$W3B_L16_JSON" "$WSZ_CAS/w3b_iso/bin" <<'PY'
import glob, json, os, sys
r1 = json.loads(sys.argv[1])
r16 = json.loads(sys.argv[2])
f1 = [f for f in r1.get("top_functions", []) if f.get("name") == "factory"]
f16 = [f for f in r16.get("top_functions", []) if f.get("name") == "factory"]
assert len(f1) == 1 and f1[0]["line"] == 1 and "w3b_line1" in f1[0]["file"], f"line1 mismatch: {f1}"
assert len(f16) == 1 and f16[0]["line"] == 16 and "w3b_line16" in f16[0]["file"], f"line16 mismatch: {f16}"
syms = glob.glob(os.path.join(sys.argv[3], "*.wasm.syms"))
assert len(syms) >= 2, f"expected distinct .wasm.syms per file/line, got {syms}"
print(f"  wasm_size_opts (Wave 3B single-file profile .syms isolation line1={f1[0]['line']} line16={f16[0]['line']} files={len(syms)}): OK")
PY

# Cross-worktree shared-CAS multi-pkg Wasm32 profile isolation: copying the same
# 2-pkg workspace to `wsa` and `wsb` sharing one CAS must report `wsb` paths on `wsb`
# (both normal CAS hit and `--emit-ssa` forced relink), never stale `wsa` paths.
cp -R "$WSZ_DIR/w3b_mp_prof" "$WSZ_DIR/w3b_wsa"
cp -R "$WSZ_DIR/w3b_mp_prof" "$WSZ_DIR/w3b_wsb"
W3B_WSA_JSON="$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_xwt" "$PIONC" run --release --target wasm32 --profile=alloc,rc --sample-rate 1 --json "$WSZ_DIR/w3b_wsa/app")"
W3B_WSB_JSON="$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_xwt" "$PIONC" run --release --target wasm32 --profile=alloc,rc --sample-rate 1 --json "$WSZ_DIR/w3b_wsb/app")"
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$WSZ_CAS/w3b_xwt" "$PIONC" build --release --target wasm32 --profile=alloc,rc --emit-ssa "$WSZ_DIR/w3b_wsb_relink.ssa" -o "$WSZ_DIR/w3b_wsb_relink.wasm" "$WSZ_DIR/w3b_wsb/app"
python3 -S - "$W3B_WSA_JSON" "$W3B_WSB_JSON" "$WSZ_DIR/w3b_wsb_relink.wasm.syms" <<'PY'
import json, sys
ra = json.loads(sys.argv[1])
rb = json.loads(sys.argv[2])
fa = [f for f in ra.get("top_functions", []) if f.get("file")]
fb = [f for f in rb.get("top_functions", []) if f.get("file")]
assert len(fa) > 0 and all("w3b_wsa" in f["file"] and "w3b_wsb" not in f["file"] for f in fa), f"wsa paths wrong: {fa}"
assert len(fb) > 0 and all("w3b_wsb" in f["file"] and "w3b_wsa" not in f["file"] for f in fb), f"wsb paths leaked wsa: {fb}"
relink_syms = open(sys.argv[3]).read()
assert "w3b_wsb" in relink_syms and "w3b_wsa" not in relink_syms, f"relink .syms leaked wsa:\n{relink_syms}"
print(f"  wasm_size_opts (Wave 3B cross-worktree shared-CAS profile paths wsa={len(fa)} wsb={len(fb)} relink=clean): OK")
PY

# CAS eviction must also delete Wasm package `.syms` and module `.wasm.syms`
mkdir -p "$WSZ_DIR/w3b_evict_other/app"
cat > "$WSZ_DIR/w3b_evict_other/pion.toml" <<'EOF'
[workspace]
members = ["app"]
EOF
cat > "$WSZ_DIR/w3b_evict_other/app/pion.toml" <<'EOF'
[package]
name = "w3b_ev_other"
version = "0.1.0"
EOF
cat > "$WSZ_DIR/w3b_evict_other/app/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, "evict")
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3b_mp_prof" PION_CACHE_MAX_KB=1 "$PIONC" build --target wasm32 -o "$WSZ_DIR/w3b_ev_other.wasm" "$WSZ_DIR/w3b_evict_other/app"
LEFT_SYMS="$(find "$WSZ_CAS/w3b_mp_prof" -name '*.syms' -type f | wc -l | tr -d ' ')"
if [ "$LEFT_SYMS" != "0" ]; then
  echo "FAIL w3b CAS eviction left $LEFT_SYMS .syms files:" >&2
  find "$WSZ_CAS/w3b_mp_prof" -name '*.syms' -type f >&2
  exit 1
fi
echo "  wasm_size_opts (Wave 3B CAS eviction cleans Wasm .syms/.wasm.syms: remaining=0): OK"

# Regression 10: Wave 3C compact Wasm32 array index/OOB helpers (`w_arr_ep{1,4,8,n}`,
# `w_arr_get{4,8}`) + 1-byte exhaustive match trap: all element widths & generic
# `Array[T]` parity, zero RC leaks, exact OOB traps + instance re-entry, and
# `extern "C"` name-collision isolation.
cat > "$WSZ_DIR/w3c_arr.pion" <<'EOF'
val struct VPt {
  x : Int
  y : Double
}

enum Kind {
  KInt(Int)
  KStr(String)
  KEmpty
}

fn get_at[T](xs : Array[T], i : Int) -> T {
  xs[i]
}

fn run_once(k : Int) -> String {
  let ai : Array[Int] = [-7, 42, 99]
  let au : Array[UInt] = [1U, 4000000000U]
  let al : Array[Int64] = [-9876543210L, 1234567890123L]
  let ab : Array[Byte] = [5.to_byte(), 250.to_byte()]
  let ai8 : Array[Int8] = [(-42).to_int8(), 17.to_int8()]
  let abo : Array[Bool] = [false, true]
  let af : Array[Float] = [-1.5f, 2.25f]
  let ad : Array[Double] = [-3.25, 6.5]
  let ac : Array[Char] = ['A', '中']
  let as_ : Array[String] = ["a" + "1", "b" + "2"]
  let av : Array[VPt] = [VPt::{ x: 10, y: 1.5 }, VPt::{ x: 20, y: 2.5 }]
  let fx : FixedArray[Int] = FixedArray::make(2, 11)
  fx[k] = fx[k] + 5
  ai[k] += 10
  ab[k] = 200.to_byte()
  as_[k] = "ok" + k.to_string()
  av[k] = VPt::{ x: 33, y: 4.5 }
  let g_i = get_at(ai, k)
  let g_u = get_at(au, 1)
  let g_l = get_at(al, k)
  let g_b = get_at(ab, k)
  let g_i8 = get_at(ai8, 0)
  let g_bo = get_at(abo, 1)
  let g_f = get_at(af, 0)
  let g_d = get_at(ad, 1)
  let g_c = get_at(ac, 1)
  let g_s = get_at(as_, k)
  let vp = av[k]
  let vpx = av[k].x
  let kd = if k == 0 { KInt(g_i) } else { KStr(g_s) }
  let mv = match kd {
    KInt(v) => v + 1
    KStr(s) => s.length()
    KEmpty => 0
  }
  g_i.to_string() + ":" + g_u.to_string() + ":" + g_l.to_string() + ":" +
    g_b.to_int().to_string() + ":" + g_i8.to_int().to_string() + ":" +
    (if g_bo { "1" } else { "0" }) + ":" + g_f.to_string() + ":" +
    g_d.to_string() + ":" + g_c.to_int().to_string() + ":" + g_s + ":" +
    vp.x.to_string() + ":" + vpx.to_string() + ":" + fx[k].to_string() + ":" + mv.to_string()
}

pub extern "C" fn w3c_probe(n : Int) -> Int = "w3c_probe" {
  let mut acc = 0
  let mut i = 0
  while i < n {
    let s = run_once(i % 2)
    acc = acc + s.length()
    i = i + 1
  }
  acc
}

pub extern "C" fn oob_get4(i : Int) -> Int = "oob_get4" {
  let xs = [10, 20, 30]
  xs[i]
}

pub extern "C" fn oob_get8(i : Int) -> Int = "oob_get8" {
  let xs = ["a" + "b", "c" + "d"]
  xs[i].length()
}

pub extern "C" fn oob_ep1(i : Int) -> Int = "oob_ep1" {
  let xs : Array[Byte] = [1.to_byte(), 2.to_byte()]
  xs[i] = 9.to_byte()
  xs[0].to_int()
}

pub extern "C" fn oob_ep4(i : Int) -> Int = "oob_ep4" {
  let xs : Array[Float] = [1.0f, 2.0f]
  xs[i] = 3.0f
  xs[0].to_int()
}

pub extern "C" fn oob_ep8(i : Int) -> Int = "oob_ep8" {
  let xs : Array[Double] = [1.0, 2.0]
  xs[i] = 3.0
  xs[0].to_int()
}

pub extern "C" fn oob_epn(i : Int) -> Int = "oob_epn" {
  let xs = [VPt::{ x: 1, y: 1.0 }, VPt::{ x: 2, y: 2.0 }]
  xs[i] = VPt::{ x: 7, y: 7.0 }
  xs[0].x
}

struct W3CHold { mut s : String }
let W3C_HOLD : W3CHold = W3CHold::{ s: "" }

pub extern "C" fn w3c_hold_one() -> Int = "w3c_hold_one" {
  let p = "sens" + unsafe { w3c_ping() }.to_string()
  W3C_HOLD.s = p + "ivity"
  W3C_HOLD.s.length()
}

pub extern "C" fn w3c_clear_hold() -> Int = "w3c_clear_hold" {
  W3C_HOLD.s = ""
  W3C_HOLD.s.length()
}

pub extern "C" fn w3c_ping() -> Int = "w3c_ping" {
  let s = "p" + "ing"
  33 + s.length()
}

pub fn main(world : World) -> Int {
  io_println(world, run_once(0) + "|" + run_once(1))
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3c_nat" "$PIONC" build "$WSZ_DIR/w3c_arr.pion" -o "$WSZ_DIR/w3c_arr_nat"
W3C_NAT_OUT="$("$WSZ_DIR/w3c_arr_nat")"
PION_CACHE_DIR="$WSZ_CAS/w3c_wasm" "$PIONC" build --release --target wasm32 "$WSZ_DIR/w3c_arr.pion" -o "$WSZ_DIR/w3c_arr.wasm"
node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
  const [wasmPath, rtPath, natOut] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  if (!WebAssembly.validate(bytes)) { console.error("FAIL w3c_arr: invalid wasm"); process.exit(1); }
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== natOut.trim()) {
    console.error("FAIL w3c_arr parity:", rc, JSON.stringify(out), "vs", JSON.stringify(natOut));
    process.exit(1);
  }
  const countNonImmortal = () => {
    const dv = new DataView(instance.exports.memory.buffer);
    const ctl = instance.exports.__pion_slab_ctl.value >>> 0;
    const hp = dv.getUint32(ctl + 36, true);
    const hb = dv.getUint32(ctl + 44, true);
    let cur = hb, live = 0;
    while (cur + 8 <= hp) {
      const sz = dv.getUint32(cur, true);
      const magic = dv.getUint32(cur + 4, true);
      if (sz < 16 || cur + sz > hp) {
        console.error("FAIL w3c_arr heap corrupt at", cur, sz);
        process.exit(1);
      }
      if (magic === 0x50494f4e) {
        const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
        if ((flags & 2) === 0) live++;
      }
      cur += sz;
    }
    return live;
  };
  const baseLive = countNonImmortal();
  // Positive control (both Node & Web runtimes): holding a dynamic String bumps live count by +1, clearing returns to baseLive.
  if (instance.exports.w3c_hold_one() !== 11) {
    console.error("FAIL w3c_arr hold_one");
    process.exit(1);
  }
  const heldLive = countNonImmortal();
  if (instance.exports.w3c_clear_hold() !== 0) {
    console.error("FAIL w3c_arr clear_hold");
    process.exit(1);
  }
  const releasedLive = countNonImmortal();
  if (heldLive !== baseLive + 1 || releasedLive !== baseLive) {
    console.error("FAIL w3c_arr leak counter sensitivity:", { baseLive, heldLive, releasedLive });
    process.exit(1);
  }
  if (typeof rt.mkStr === "function" && typeof rt.rcDec === "function") {
    const sens = rt.mkStr("sensitivity check");
    const webHeld = countNonImmortal();
    rt.rcDec(sens);
    const webReleased = countNonImmortal();
    if (webHeld !== baseLive + 1 || webReleased !== baseLive) {
      console.error("FAIL w3c_arr web mkStr sensitivity:", { baseLive, webHeld, webReleased });
      process.exit(1);
    }
  }
  const p = instance.exports.w3c_probe(20);
  const afterLive = countNonImmortal();
  // The only live non-immortal object is the mutable global W3C_HOLD itself (never immortalized on Wasm32).
  if (p <= 0 || baseLive !== 1 || afterLive !== 1) {
    console.error("FAIL w3c_arr leak:", { baseLive, afterLive, p });
    process.exit(1);
  }
  // Exact OOB traps across all 6 w_arr_* helpers + negative/boundary indices + instance re-entry.
  const isWeb = rtPath.endsWith("pion_wasm_rt_web.mjs");
  const oobCases = [
    ["oob_get4", -1, 3],
    ["oob_get4", 3, 3],
    ["oob_get8", -1, 2],
    ["oob_get8", 2, 2],
    ["oob_ep1", 2, 2],
    ["oob_ep4", -1, 2],
    ["oob_ep8", 5, 2],
    ["oob_epn", 2, 2],
  ];
  for (const [fn, idx, len] of oobCases) {
    let msg = "";
    try { instance.exports[fn](idx); } catch (e) { msg = String(e && e.message ? e.message : e); }
    const expect = isWeb ? ("oob idx=" + idx + " len=" + len) : ("out of bounds: idx=" + idx + ", len=" + len);
    if (!msg.includes(expect)) {
      console.error("FAIL w3c_arr OOB:", fn, idx, "expected:", expect, "got:", msg);
      process.exit(1);
    }
    const ping = instance.exports.w3c_ping();
    if (ping !== 37) {
      console.error("FAIL w3c_arr re-entry after", fn, ping);
      process.exit(1);
    }
  }
  console.log("  wasm_size_opts (Wave 3C w_arr_* widths+generic+OOB+reentry " + rtPath.split("/").pop() + " leaked=0): OK");
' "$WSZ_DIR/w3c_arr.wasm" @RT@ "$W3C_NAT_OUT"

cat > "$WSZ_DIR/w3c_clash.pion" <<'EOF'
pub extern "C" fn user_g4(x : Int) -> Int = "__pion_w_arr_get4" { x + 1 }
pub extern "C" fn user_e8(x : Int) -> Int = "__pion_w_arr_ep8" { x + 2 }

fn work(xs : Array[Int], ds : Array[Double], i : Int) -> Int {
  ds[i] = 4.0
  xs[i] + ds[i].to_int()
}

pub fn main(world : World) -> Int {
  io_println(world, (unsafe { user_g4(10) } + unsafe { user_e8(20) } + work([6, 7], [1.0, 2.0], 0)).to_string())
  0
}
EOF
PION_CACHE_DIR="$WSZ_CAS/w3c_clash_nat" "$PIONC" build "$WSZ_DIR/w3c_clash.pion" -o "$WSZ_DIR/w3c_clash_nat"
W3C_CLASH_NAT="$("$WSZ_DIR/w3c_clash_nat")"
PION_CACHE_DIR="$WSZ_CAS/w3c_clash_wasm" "$PIONC" build --release --target wasm32 "$WSZ_DIR/w3c_clash.pion" -o "$WSZ_DIR/w3c_clash.wasm"
node -e '
const fs = require("fs");
const { pathToFileURL } = require("url");
(async () => {
  const [wasmPath, rtPath, natOut] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  if (!WebAssembly.validate(bytes)) { console.error("FAIL w3c_clash: invalid wasm"); process.exit(1); }
  const mod = await import(pathToFileURL(rtPath).href);
  let out = "";
  const rt = mod.createPionRuntime({ print: (s) => { out += s; }, println: (s) => { out += s + "\n"; } });
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const rc = instance.exports.main(0, 0n);
  if (rc !== 0 || out.trim() !== "43" || natOut.trim() !== "43") {
    console.error("FAIL w3c_clash:", rc, JSON.stringify(out), JSON.stringify(natOut));
    process.exit(1);
  }
  console.log("  wasm_size_opts (Wave 3C extern C helper clash nat=43 wasm=43): OK");
})().catch((e) => { console.error(e); process.exit(1); });
' "$WSZ_DIR/w3c_clash.wasm" "$PION_WASM_RT" "$W3C_CLASH_NAT"

flush_each_rt
) > "$TMP_DIR/seg6.log" 2>&1 &
SEG_PIDS="$SEG_PIDS $!"

(
EACH_RT_BATCH="$TMP_DIR/erb7"; _ERB_N=0; mkdir -p "$EACH_RT_BATCH"
echo "=== Track P Wave P1: Zero-Import Pure-Wasm Instantiation, Native Math, Deep Drop, Large Recycle & OOM Trap ==="
P1_DIR="$TMP_DIR/wave_p1"
mkdir -p "$P1_DIR"
cat > "$P1_DIR/pure_plugin.pion" <<'EOF'
enum Chain {
  Nil
  Cons(Int, Chain)
}

struct BigBox {
  a : Int64
  b : Int64
  c : Int64
  d : Int64
}

let IMM_NUMS : Array[Int] = [10, 20, 30, 40]

extern "C" fn c_fflush(p : Ptr) -> Int = "fflush"

fn bit_eq_f64(a : Double, b : Double) -> Bool {
  a.to_bits() == b.to_bits()
}

fn bit_eq_f32(a : Float, b : Float) -> Bool {
  a.to_bits() == b.to_bits()
}

pub extern "C" fn p1_math_check() -> Int = "p1_math_check" {
  let nz : Double = -0.0
  let pz : Double = 0.0
  let mut ok = true
  if !bit_eq_f64(math_abs(-3.25), 3.25) { ok = false }
  if !bit_eq_f64(math_abs(nz), pz) { ok = false }
  if !bit_eq_f64(math_floor(-1.2), -2.0) { ok = false }
  if !bit_eq_f64(math_ceil(1.2), 2.0) { ok = false }
  if !bit_eq_f64(math_trunc(-1.9), -1.0) { ok = false }
  if !bit_eq_f64(math_sqrt(9.0), 3.0) { ok = false }
  // C99 round tie-away-from-zero + -0.0 sign preservation + sub-half precision edge
  if !bit_eq_f64(math_round(0.5), 1.0) { ok = false }
  if !bit_eq_f64(math_round(-0.5), -1.0) { ok = false }
  if !bit_eq_f64(math_round(2.5), 3.0) { ok = false }
  if !bit_eq_f64(math_round(-2.5), -3.0) { ok = false }
  if !bit_eq_f64(math_round(0.49999999999999994), 0.0) { ok = false }
  if !bit_eq_f64(math_round(-0.49999999999999994), -0.0) { ok = false }
  if !bit_eq_f64(math_round(nz), nz) { ok = false }
  if !bit_eq_f64(math_round(4503599627370496.0), 4503599627370496.0) { ok = false }
  if !(math_round(0.0 / 0.0)).is_nan() { ok = false }
  if !(math_round(1.0 / 0.0)).is_inf() { ok = false }
  // f32 native ops + roundf
  let f_half : Float = 0.5f
  let f_nhalf : Float = -0.5f
  let f_sub : Float = 0.49999997f
  let f_nsub : Float = -0.49999997f
  let f_nz : Float = -0.0f
  if !bit_eq_f32((-3.5f).abs(), 3.5f) { ok = false }
  if !bit_eq_f32((-1.2f).floor(), -2.0f) { ok = false }
  if !bit_eq_f32((1.2f).ceil(), 2.0f) { ok = false }
  if !bit_eq_f32((-1.9f).trunc(), -1.0f) { ok = false }
  if !bit_eq_f32((16.0f).sqrt(), 4.0f) { ok = false }
  if !bit_eq_f32(f_half.round(), 1.0f) { ok = false }
  if !bit_eq_f32(f_nhalf.round(), -1.0f) { ok = false }
  if !bit_eq_f32(f_sub.round(), 0.0f) { ok = false }
  if !bit_eq_f32(f_nsub.round(), f_nz) { ok = false }
  if !bit_eq_f32(f_nz.round(), f_nz) { ok = false }
  if (unsafe { c_fflush(ptr_null()) }) != 0 { ok = false }
  if ok { 1 } else { 0 }
}

pub extern "C" fn p1_deep_drop(depth : Int) -> Int = "p1_deep_drop" {
  let mut cur : Chain = Chain::Nil
  let mut i = 0
  while i < depth {
    cur = Chain::Cons(i, cur)
    i = i + 1
  }
  let head_val = match cur {
    Chain::Cons(v, _) => v
    Chain::Nil => -1
  }
  // cur drops on return via pure-Wasm zero-alloc intrusive defer stack (> 64 depth)
  head_val + IMM_NUMS.length()
}

pub extern "C" fn p1_large_cycle(iters : Int) -> Int = "p1_large_cycle" {
  let mut acc = 0
  let mut i = 0
  while i < iters {
    let a : Array[Int64] = Array::with_capacity(512)
    let p = unsafe { ptr_alloc(4096L) }
    unsafe { ptr_write_i64(p, 0L, (i + 7).to_int64()) }
    let v = unsafe { ptr_read_i64(p, 0L) }.to_int()
    unsafe { ptr_free(p) }
    let b = BigBox::{ a: v.to_int64(), b: 1L, c: 2L, d: a.length().to_int64() }
    let f = fn(k : Int) -> Int { k + b.a.to_int() }
    acc = acc + f(1) - i
    i = i + 1
  }
  acc
}

pub extern "C" fn p1_oom_alloc(bytes : Int64) -> Int = "p1_oom_alloc" {
  let p = unsafe { ptr_alloc(bytes) }
  unsafe { ptr_free(p) }
  1
}

extern "C" fn ext_fabs(x : Double) -> Double = "fabs"
extern "C" fn ext_round(x : Double) -> Double = "round"

pub extern "C" fn p1_direct_fabs(x : Double) -> Double = "p1_direct_fabs" {
  unsafe { ext_fabs(x) }
}

pub extern "C" fn p1_fabs_ptr() -> Ptr = "p1_fabs_ptr" {
  unsafe { c_fn_ptr(ext_fabs) }
}

pub extern "C" fn p1_round_ptr() -> Ptr = "p1_round_ptr" {
  unsafe { c_fn_ptr(ext_round) }
}

pub extern "C" fn p1_steady_mixed_alloc_round() -> Int = "p1_steady_mixed_alloc_round" {
  // 80 x 1000B + 80 x 4000B + 1 x 32B allocated then freed in allocation order:
  // O(1) size-class buckets must reuse all blocks with zero linear heap growth across rounds.
  let ptrs = unsafe { ptr_alloc(161L * 8L) }
  let mut i = 0
  while i < 80 {
    unsafe { ptr_write_ptr(ptrs, (i * 8).to_int64(), ptr_alloc(1000L)) }
    unsafe { ptr_write_ptr(ptrs, ((80 + i) * 8).to_int64(), ptr_alloc(4000L)) }
    i = i + 1
  }
  unsafe { ptr_write_ptr(ptrs, 160L * 8L, ptr_alloc(32L)) }
  i = 0
  while i < 161 {
    unsafe { ptr_free(ptr_read_ptr(ptrs, (i * 8).to_int64())) }
    i = i + 1
  }
  unsafe { ptr_free(ptrs) }
  161
}

pub extern "C" fn p1_clear_channels(items : Array[Channel[String]]) -> Int = "p1_clear_channels" {
  items.clear()
  items.length()
}

pub extern "C" fn p1_block_size(sz : Int64) -> Int = "p1_block_size" {
  let p = unsafe { ptr_alloc(sz) }
  let bsz = unsafe { ptr_read_i32(p, -8L) }
  unsafe { ptr_free(p) }
  bsz
}

pub extern "C" fn p1_alloc(sz : Int64) -> Ptr = "p1_alloc" {
  unsafe { ptr_alloc(sz) }
}

pub extern "C" fn p1_free(p : Ptr) -> Unit = "p1_free" {
  unsafe { ptr_free(p) }
}

pub extern "C" fn p1_live_64k_peak(count : Int) -> Int = "p1_live_64k_peak" {
  let ptrs = unsafe { ptr_alloc((count * 8).to_int64()) }
  let mut i = 0
  while i < count {
    let b = unsafe { ptr_alloc(65536L) }
    unsafe { ptr_write_i32(b, 0L, i + 1) }
    unsafe { ptr_write_ptr(ptrs, (i * 8).to_int64(), b) }
    i = i + 1
  }
  let mut sum = 0
  i = 0
  while i < count {
    let b = unsafe { ptr_read_ptr(ptrs, (i * 8).to_int64()) }
    sum = sum + unsafe { ptr_read_i32(b, 0L) }
    unsafe { ptr_free(b) }
    i = i + 1
  }
  unsafe { ptr_free(ptrs) }
  sum
}
EOF

cat > "$P1_DIR/shadow_math.pion" <<'EOF'
pub extern "C" fn my_fabs(x : Double) -> Double = "fabs" { x + 100.0 }
pub extern "C" fn my_round(x : Double) -> Double = "round" { x + 200.0 }
pub extern "C" fn run_shadow(x : Double) -> Double = "run_shadow" {
  unsafe { my_fabs(x) } + unsafe { my_round(x) }
}
EOF

cat > "$P1_DIR/cross_alloc_js.pion" <<'EOF'
pub extern "C" fn grow_and_drop(iters : Int) -> Int = "grow_and_drop" {
  let mut acc = 0
  let mut i = 0
  while i < iters {
    // Array grows past 512B via JS pion_arr_push (rawAlloc), then drops in pure-Wasm (__pion_raw_free -> slabCtl+96..275)
    let a : Array[Int64] = []
    let mut j = 0
    while j < 256 {
      a.push((i + j).to_int64())
      j = j + 1
    }
    acc = acc + a[255].to_int() - i
    i = i + 1
  }
  acc
}
EOF

PION_CACHE_DIR="$P1_DIR/cas_dev" "$PIONC" build --target wasm32 --no-main "$P1_DIR/pure_plugin.pion" -o "$P1_DIR/pure_plugin_dev.wasm"
PION_CACHE_DIR="$P1_DIR/cas_rel" "$PIONC" build --release --target wasm32 --no-main "$P1_DIR/pure_plugin.pion" -o "$P1_DIR/pure_plugin_rel.wasm"
PION_CACHE_DIR="$P1_DIR/cas_sh" "$PIONC" build --release --target wasm32 --no-main "$P1_DIR/shadow_math.pion" -o "$P1_DIR/shadow_math.wasm"
PION_CACHE_DIR="$P1_DIR/cas_xalloc" "$PIONC" build --release --target wasm32 --no-main "$P1_DIR/cross_alloc_js.pion" -o "$P1_DIR/cross_alloc_js.wasm"

for wp in "$P1_DIR/pure_plugin_dev.wasm" "$P1_DIR/pure_plugin_rel.wasm"; do
node -e '
const fs = require("fs");
const [wasmPath] = process.argv.slice(1);
const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) { console.error("FAIL Wave P1: invalid wasm", wasmPath); process.exit(1); }
const mod = new WebAssembly.Module(bytes);
const imps = WebAssembly.Module.imports(mod);
if (imps.length !== 0) {
  console.error("FAIL Wave P1: expected 0 imports for pure plugin, got:", imps);
  process.exit(1);
}
// Instantiate with ZERO JS glue and empty imports object!
const inst = new WebAssembly.Instance(mod, {});
const exp = inst.exports;
const countLive = () => {
  const dv = new DataView(exp.memory.buffer);
  const ctl = exp.__pion_slab_ctl.value >>> 0;
  const hp = dv.getUint32(ctl + 36, true);
  const hb = dv.getUint32(ctl + 44, true);
  let cur = hb, live = 0;
  while (cur + 8 <= hp) {
    const sz = dv.getUint32(cur, true);
    const magic = dv.getUint32(cur + 4, true);
    if (sz < 16 || cur + sz > hp) { console.error("FAIL Wave P1 heap corrupt", cur, sz, hp); process.exit(1); }
    if (magic === 0x50494f4e) {
      const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
      if ((flags & 2) === 0) live++;
    }
    cur += sz;
  }
  return live;
};
if (exp.p1_math_check() !== 1) { console.error("FAIL Wave P1 math check"); process.exit(1); }
// 1. Address-taken native float math (`c_fn_ptr(fabs)` & `c_fn_ptr(round)`) + direct call in same zero-import module
if (exp.p1_direct_fabs(-3.5) !== 3.5) { console.error("FAIL Wave P1 direct_fabs"); process.exit(1); }
const fabsSlot = Number(exp.p1_fabs_ptr());
const roundSlot = Number(exp.p1_round_ptr());
if (fabsSlot <= 0 || roundSlot <= 0) { console.error("FAIL Wave P1 fn ptr slots:", fabsSlot, roundSlot); process.exit(1); }
const fabsFn = exp.__indirect_function_table.get(fabsSlot);
const roundFn = exp.__indirect_function_table.get(roundSlot);
if (!fabsFn || fabsFn(-3.5) !== 3.5 || !roundFn || roundFn(2.5) !== 3.0) {
  console.error("FAIL Wave P1 indirect math call:", fabsFn && fabsFn(-3.5), roundFn && roundFn(2.5));
  process.exit(1);
}
// 2. Deep drop (>64) & large recycle
const baseLive = countLive();
const dRes = exp.p1_deep_drop(2000);
if (dRes !== 2003) { console.error("FAIL Wave P1 deep_drop:", dRes); process.exit(1); }
if (countLive() !== baseLive) { console.error("FAIL Wave P1 deep_drop leak:", countLive(), baseLive); process.exit(1); }
const cRes = exp.p1_large_cycle(200);
if (cRes !== 1600) { console.error("FAIL Wave P1 large_cycle:", cRes); process.exit(1); }
if (countLive() !== baseLive) { console.error("FAIL Wave P1 large_cycle leak:", countLive(), baseLive); process.exit(1); }
// 3. Steady-state 12-round mixed large alloc/free (80x1000B + 80x4000B + 1x32B): heap_ptr must stay flat after round 1
const getHeapUsed = () => {
  const dv = new DataView(exp.memory.buffer);
  const ctl = exp.__pion_slab_ctl.value >>> 0;
  return dv.getUint32(ctl + 36, true) - dv.getUint32(ctl + 44, true);
};
exp.p1_steady_mixed_alloc_round();
const heapAfterR1 = getHeapUsed();
for (let r = 2; r <= 12; r++) {
  if (exp.p1_steady_mixed_alloc_round() !== 161) { console.error("FAIL Wave P1 steady round", r); process.exit(1); }
}
const heapAfterR12 = getHeapUsed();
if (heapAfterR12 !== heapAfterR1 || countLive() !== baseLive) {
  console.error("FAIL Wave P1 steady-state heap grew:", heapAfterR1, "->", heapAfterR12, "live:", countLive());
  process.exit(1);
}
// 4. Entry overflow guard (>0x7FFFFFE8)
for (const badBytes of [2147483640n, 4294900000n]) {
  let trapped = false;
  try { exp.p1_oom_alloc(badBytes); } catch (e) { trapped = e instanceof WebAssembly.RuntimeError; }
  if (!trapped) { console.error("FAIL Wave P1 expected RuntimeError trap for", badBytes); process.exit(1); }
}
if (exp.p1_math_check() !== 1) { console.error("FAIL Wave P1 post-overflow re-entry"); process.exit(1); }

// 5. Real memory.grow == -1 OOM test: patch Section 5 memory limits to (min=init, max=init+1),
//    verify exact min_grow=1 succeeds, next legal request traps on memory.grow == -1, and subsequent small alloc works.
function patchMemoryMax(buf, deltaMax) {
  const out = [];
  const pushU32 = (v) => { do { let b = v & 0x7f; v >>>= 7; if (v) b |= 0x80; out.push(b); } while (v); };
  let p = 8;
  for (let i = 0; i < 8; i++) out.push(buf[i]);
  let patchedInit = -1;
  while (p < buf.length) {
    const id = buf[p++];
    let sz = 0, sh = 0;
    while (true) { const b = buf[p++]; sz |= (b & 0x7f) << sh; if ((b & 0x80) === 0) break; sh += 7; }
    const end = p + sz;
    if (id === 5) {
      let q = p;
      let cnt = 0, csh = 0;
      while (true) { const b = buf[q++]; cnt |= (b & 0x7f) << csh; if ((b & 0x80) === 0) break; csh += 7; }
      const flags = buf[q++];
      let init = 0, ish = 0;
      while (true) { const b = buf[q++]; init |= (b & 0x7f) << ish; if ((b & 0x80) === 0) break; ish += 7; }
      patchedInit = init;
      const sec = [];
      const pushS = (v) => { do { let b = v & 0x7f; v >>>= 7; if (v) b |= 0x80; sec.push(b); } while (v); };
      pushS(cnt);
      sec.push(0x01); // limits: has max
      pushS(init);
      pushS(init + deltaMax);
      out.push(5);
      pushU32(sec.length);
      for (const x of sec) out.push(x);
    } else {
      out.push(id);
      pushU32(sz);
      for (let i = p; i < end; i++) out.push(buf[i]);
    }
    p = end;
  }
  return { bytes: new Uint8Array(out), initPages: patchedInit };
}
const probeInst = new WebAssembly.Instance(mod, {});
const pe = probeInst.exports;
const dvOrig = new DataView(pe.memory.buffer);
const ctlOrig = pe.__pion_slab_ctl.value >>> 0;
const availOrig = dvOrig.getUint32(ctlOrig + 40, true) - dvOrig.getUint32(ctlOrig + 36, true);
const reqFirst = availOrig + 1024;
const roundLarge = (bytes) => {
  const need = ((bytes + 7) & ~7) + 8;
  if (need > 196624) return ((need + 4095) & ~4095) >>> 0;
  const target = need - 16;
  let sz = 512;
  while (sz < target) sz *= 2;
  const tq = (sz >>> 1) + (sz >>> 2);
  return (target <= tq ? tq : sz) + 16;
};
// 4b. Power-of-two large-block sizing + 4 KiB-granular huge tier (>= 200,704 B) + 14 simultaneous 64 KiB live buffers inside 19-page cap
if (exp.p1_block_size(4096n) !== 4112 || exp.p1_block_size(65536n) !== 65552 || exp.p1_block_size(524288n) !== 528384 ||
    exp.p1_block_size(27648000n) !== 27652096 || exp.p1_block_size(47185920n) !== 47190016) {
  console.error("FAIL Wave P1/T2A block sizes:", exp.p1_block_size(4096n), exp.p1_block_size(65536n),
    exp.p1_block_size(524288n), exp.p1_block_size(27648000n), exp.p1_block_size(47185920n));
  process.exit(1);
}
// 4c. Track 2A + ABI v5 anti-tail-pinning: huge coalescing, back-carving split, Frontier/Sub-Arena cushion,
//     low-address huge-hole front-carving for small/medium, cascade heap_top shrink & exact min_grow
{
  const hInst = new WebAssembly.Instance(mod, {});
  const he = hInst.exports;
  const hCtl = he.__pion_slab_ctl.value >>> 0;
  const getDv = () => new DataView(he.memory.buffer);
  const getBp = () => getDv().getUint32(hCtl + 36, true);
  const getBe = () => getDv().getUint32(hCtl + 40, true);
  const getHb = () => getDv().getUint32(hCtl + 44, true);
  const getHt = () => getDv().getUint32(hCtl + 280, true);
  const getEffTop = () => Math.max(getBp(), getHt());
  const getHugeHead = () => getDv().getUint32(hCtl + 276, true);
  const pages = () => he.memory.buffer.byteLength >>> 16;
  const verifyHeapWalk = (label) => {
    const dv = getDv();
    const hb = getHb(), bp = getBp(), be = getBe(), ht = getHt();
    const effTop = Math.max(bp, ht);
    const inSub = ht > bp;
    let cur = hb;
    while (cur < effTop) {
      if (inSub && cur === bp) {
        if (be < bp || be > effTop) { console.error("FAIL walk sub-arena bounds", label, { bp, be, effTop }); process.exit(1); }
        cur = be;
        continue;
      }
      const sz = dv.getUint32(cur, true);
      const mg = dv.getUint32(cur + 4, true);
      if (sz < 16 || (sz & 15) !== 0 || cur + sz > effTop || (mg !== 0x50494f4e && mg !== 0x46524545)) {
        console.error("FAIL walk corrupt block", label, { cur, sz, mg: mg.toString(16), bp, be, ht });
        process.exit(1);
      }
      cur += sz;
    }
    if (cur !== effTop) { console.error("FAIL walk overshoot", label, { cur, effTop }); process.exit(1); }
  };
  // Trigger any lazy extern_init once before snapshotting baseline heap frontier
  he.p1_free(he.p1_alloc(16n));
  const hp0 = getEffTop();
  const p0 = pages();
  // Exact min_grow (with 64 KiB low-address anti-pinning cushion): 4 MiB -> alloc_sz = 4,198,400
  const a = he.p1_alloc(4194304n);
  const expectedGrow = Math.ceil(Math.max(0, (hp0 + 65536 + 4198400) - p0 * 65536) / 65536);
  if (pages() !== p0 + expectedGrow) {
    console.error("FAIL T2A exact min_grow:", pages(), p0 + expectedGrow);
    process.exit(1);
  }
  // Anti-pinning check: small & medium allocations while `a` (4 MiB) is alive land in the low-address
  // 64 KiB cushion BELOW `a`, so freeing `a` immediately shrinks heap_top back to Frontier Mode (0 huge holes)!
  const lowSm = he.p1_alloc(64n);
  const lowMed = he.p1_alloc(16384n);
  if (Number(lowSm) >= Number(a) || Number(lowMed) >= Number(a)) {
    console.error("FAIL ABI v5 anti-pinning: small/med placed above huge:", { lowSm, lowMed, a });
    process.exit(1);
  }
  he.p1_free(a);
  if (getHugeHead() !== 0 || getHt() > getBp()) {
    console.error("FAIL ABI v5 anti-pinning: freeing huge did not re-merge Frontier:", { huge: getHugeHead(), bp: getBp(), be: getBe(), ht: getHt() });
    process.exit(1);
  }
  verifyHeapWalk("after_anti_pin_remerge");
  he.p1_free(lowMed);
  he.p1_free(lowSm);
  if (getEffTop() !== hp0 || getHugeHead() !== 0) {
    console.error("FAIL ABI v5 anti-pinning full unwind:", { eff: getEffTop(), hp0, huge: getHugeHead() });
    process.exit(1);
  }
  // 3-way coalesce: allocate A (4 MiB), B (2 MiB), C (2 MiB), then pin top with a 128 KiB medium block (> 64 KiB cushion)
  const a2 = he.p1_alloc(4194304n); // 4,198,400
  const b = he.p1_alloc(2097152n);  // 2,101,248
  const c = he.p1_alloc(2097152n);  // 2,101,248
  const pin = he.p1_alloc(120000n); // > 64 KiB cushion -> intentionally pins heap_top above c!
  const pagesPinned = pages();
  he.p1_free(a2);
  he.p1_free(c);
  he.p1_free(b);
  const head1 = getHugeHead();
  if (head1 === 0 || getDv().getUint32(head1, true) !== 4198400 + 2101248 + 2101248 || getDv().getUint32(head1 + 8, true) !== 0) {
    console.error("FAIL T2A 3-way coalesce:", head1, head1 ? getDv().getUint32(head1, true) : 0);
    process.exit(1);
  }
  // Back-carving split: allocate 4 x 2,000,000 B inside the 8,400,896 B free block -> 0 new pages!
  const s1 = he.p1_alloc(2000000n);
  const s2 = he.p1_alloc(2000000n);
  const s3 = he.p1_alloc(2000000n);
  const s4 = he.p1_alloc(2000000n);
  if (pages() !== pagesPinned) {
    console.error("FAIL T2A split reuse grew pages:", pages(), pagesPinned);
    process.exit(1);
  }
  // Free all 4 split blocks + unpin tail -> cascade heap_top shrink all the way back to hp0 & huge_free_head == 0!
  he.p1_free(s2);
  he.p1_free(s4);
  he.p1_free(s1);
  he.p1_free(s3);
  he.p1_free(pin);
  if (getEffTop() !== hp0 || getHugeHead() !== 0) {
    console.error("FAIL T2A cascade heap_top shrink:", getEffTop(), hp0, getHugeHead());
    process.exit(1);
  }
  // Best-fit smallest-hole low-address carving (<= 1 MiB) on a fresh instance (no prior 8 MB mapped tail)
  {
    const cInst = new WebAssembly.Instance(mod, {});
    const ce = cInst.exports;
    const cCtl = ce.__pion_slab_ctl.value >>> 0;
    const cDv = () => new DataView(ce.memory.buffer);
    const cPages = () => ce.memory.buffer.byteLength >>> 16;
    ce.p1_free(ce.p1_alloc(16n));
    const hMed = ce.p1_alloc(900000n); // 901,120 B <= 1 MiB
    const hMedBase = Number(hMed) - 8;
    const hMedEnd = hMedBase + cDv().getUint32(hMedBase, true);
    const spill = [];
    for (let i = 0; i < 180; i++) spill.push(ce.p1_alloc(440n)); // > 64 KiB -> spills above hMed
    const topPin = ce.p1_alloc(64n);
    if (Number(topPin) < hMedEnd) {
      console.error("FAIL low-address carve setup: topPin did not spill above hMed:", { topPin, hMedEnd });
      process.exit(1);
    }
    const pBeforeHole = cPages();
    ce.p1_free(hMed);
    if (cDv().getUint32(cCtl + 276, true) !== hMedBase) {
      console.error("FAIL low-address carve: freed hMed not at huge_head:", cDv().getUint32(cCtl + 276, true), hMedBase);
      process.exit(1);
    }
    const carved = [];
    for (let i = 0; i < 300; i++) carved.push(ce.p1_alloc(440n));   // ~150 KiB small (spills past <64K mapped tail into hMed)
    for (let i = 0; i < 10; i++) carved.push(ce.p1_alloc(32000n));  // 320 KiB medium carved from hMed
    for (let i = 0; i < 2; i++) carved.push(ce.p1_alloc(130000n));  // 262 KiB medium carved from hMed
    if (cPages() !== pBeforeHole) {
      console.error("FAIL low-address hole carving grew pages:", cPages(), "!==", pBeforeHole);
      process.exit(1);
    }
    let inHole = 0;
    for (const p of carved) {
      if (Number(p) >= hMedBase && Number(p) < hMedEnd) inHole++;
    }
    if (inHole < 180) {
      console.error("FAIL low-address hole carving did not reuse hMed:", { inHole, total: carved.length, hMedBase, hMedEnd });
      process.exit(1);
    }
    for (const p of carved) ce.p1_free(p);
    ce.p1_free(topPin);
    for (const p of spill) ce.p1_free(p);
  }
  // P1-1 deterministic regression: Frontier re-merge must swallow any huge hole ending right at bump_ptr
  {
    const rInst = new WebAssembly.Instance(mod, {});
    const re = rInst.exports;
    const rCtl = re.__pion_slab_ctl.value >>> 0;
    const rDv = () => new DataView(re.memory.buffer);
    re.p1_free(re.p1_alloc(16n));
    const SZ = 800000n; // <= 1 MiB so smalls carve directly from freed Y
    const X = re.p1_alloc(SZ), Y = re.p1_alloc(SZ), Z = re.p1_alloc(SZ), M = re.p1_alloc(100000n);
    const ys = Number(Y) - 8, ye = ys + rDv().getUint32(ys, true);
    re.p1_free(Y);
    const smalls = []; let carved = 0n;
    for (let i = 0; i < 2000; i++) {
      const p = re.p1_alloc(200n);
      if (Number(p) >= ys && Number(p) < ye) { carved = p; break; }
      smalls.push(p);
    }
    if (carved === 0n) {
      console.error("FAIL P1-1 setup: smalls did not carve from Y");
      process.exit(1);
    }
    re.p1_free(X);
    re.p1_free(carved);
    re.p1_free(Z);
    re.p1_free(M);
    if (rDv().getUint32(rCtl + 276, true) !== 0) {
      console.error("FAIL P1-1 Frontier re-merge left adjacent huge hole:", rDv().getUint32(rCtl + 276, true));
      process.exit(1);
    }
    for (const p of smalls) re.p1_free(p);
  }
  // P1-2 deterministic regression: alternating 5 MB / 3 MB framebuffers + 300x200B persistent pins must NOT nibble lone > 1 MiB slot
  {
    const sInst = new WebAssembly.Instance(mod, {});
    const se = sInst.exports;
    se.p1_free(se.p1_alloc(16n));
    const sp0 = se.memory.buffer.byteLength >>> 16;
    const pins = [];
    const sizes = [5000000n, 3000000n];
    for (let c = 0; c < 40; c++) {
      const a = se.p1_alloc(sizes[c % 2]);
      for (let j = 0; j < 300; j++) pins.push(se.p1_alloc(200n));
      while (pins.length > 3000) se.p1_free(pins.shift());
      se.p1_free(a);
    }
    const grown = (se.memory.buffer.byteLength >>> 16) - sp0;
    if (grown > 100) {
      console.error("FAIL P1-2 alternating 5M/3M framebuffer regressed:", grown, "pages (> 100)");
      process.exit(1);
    }
    for (const p of pins) se.p1_free(p);
  }
  // Folio 4096 px framebuffer (27,648,000 B) + exact 1-page (64 KiB) non-huge growth (ZERO 32-page overgrow!)
  {
    const fbInst = new WebAssembly.Instance(mod, {});
    const fe = fbInst.exports;
    const fCtl = fe.__pion_slab_ctl.value >>> 0;
    const fPages = () => fe.memory.buffer.byteLength >>> 16;
    const fDv = () => new DataView(fe.memory.buffer);
    fe.p1_free(fe.p1_alloc(16n));
    const fHp0 = Math.max(fDv().getUint32(fCtl + 36, true), fDv().getUint32(fCtl + 280, true));
    const fP0 = fPages();
    const fb = fe.p1_alloc(27648000n);
    const pAfterFb = fPages();
    if (pAfterFb > fP0 + 424) {
      console.error("FAIL T2A Folio 4096px page budget:", pAfterFb, "vs", fP0 + 424);
      process.exit(1);
    }
    // Allocate a 100 KiB medium block (> 64 KiB cushion) after 424-page heap: must grow exact min_grow (<= 2 pages), NEVER +32 pages!
    const medAfter = fe.p1_alloc(100000n);
    const growMed = fPages() - pAfterFb;
    if (growMed > 2) {
      console.error("FAIL ABI v5 exact min_grow medium overgrow:", growMed, "> 2");
      process.exit(1);
    }
    fe.p1_free(medAfter);
    fe.p1_free(fb);
    if (Math.max(fDv().getUint32(fCtl + 36, true), fDv().getUint32(fCtl + 280, true)) !== fHp0 || fDv().getUint32(fCtl + 276, true) !== 0) {
      console.error("FAIL T2A Folio 4096px free shrink");
      process.exit(1);
    }
  }
  // Multi-candidate best-fit, mid-list unlink (best_prev != 0), prev != 0 tail-shrink, and huge double-free guard
  {
    const mInst = new WebAssembly.Instance(mod, {});
    const me = mInst.exports;
    const mCtl = me.__pion_slab_ctl.value >>> 0;
    const mDv = () => new DataView(me.memory.buffer);
    const mEff = () => Math.max(mDv().getUint32(mCtl + 36, true), mDv().getUint32(mCtl + 280, true));
    const mHuge = () => mDv().getUint32(mCtl + 276, true);
    me.p1_free(me.p1_alloc(16n));
    const mHp0 = mEff();
    const m1 = me.p1_alloc(600000n);  // 602,112
    const p1 = me.p1_alloc(100000n);  // > 64 KiB cushion -> pins between m1 and m2
    const m2 = me.p1_alloc(300000n);  // 303,104 (smallest candidate -> best-fit for 250,000)
    const p2 = me.p1_alloc(100000n);
    const m3 = me.p1_alloc(900000n);  // 901,120 (tail candidate with prev != 0)
    const p3 = me.p1_alloc(100000n);
    me.p1_free(m1);
    me.p1_free(m2);
    me.p1_free(m3);
    me.p1_free(m2); // double-free of huge node must be a safe no-op
    const bf = me.p1_alloc(250000n); // must pick m2 (mid-list unlink, best_prev != 0)
    if (bf !== m2) {
      console.error("FAIL T2A multi-candidate best-fit mid-list unlink:", bf, "!==", m2);
      process.exit(1);
    }
    me.p1_free(p3); // unpins tail m3 while m1 remains ahead (prev != 0 tail-shrink)
    if (mHuge() !== Number(m1) - 8 || mDv().getUint32(mHuge() + 8, true) !== 0) {
      console.error("FAIL T2A prev!=0 tail-shrink:", mHuge(), Number(m1) - 8);
      process.exit(1);
    }
    me.p1_free(p2); me.p1_free(bf); me.p1_free(p1);
    if (mEff() !== mHp0 || mHuge() !== 0) {
      console.error("FAIL T2A multi-candidate full reclaim:", mEff(), mHp0, mHuge());
      process.exit(1);
    }
  }
  // Tight memory.max cushion fallback: huge alloc that fits WITHOUT 64 KiB cushion must succeed (not trap OOM!)
  {
    const probeH = new WebAssembly.Instance(mod, {});
    const pDv = new DataView(probeH.exports.memory.buffer);
    const pCtl = probeH.exports.__pion_slab_ctl.value >>> 0;
    const pBp = pDv.getUint32(pCtl + 36, true);
    const pInit = probeH.exports.memory.buffer.byteLength >>> 16;
    const hugeReq = 2097152; // 2 MiB -> alloc_sz = 2,101,248
    const exactPagesNeeded = Math.ceil(Math.max(0, (pBp + 2101248) - pInit * 65536) / 65536);
    const { bytes: tightBytes } = patchMemoryMax(bytes, exactPagesNeeded);
    const tightInst = new WebAssembly.Instance(new WebAssembly.Module(tightBytes), {});
    const ptrTight = tightInst.exports.p1_alloc(BigInt(hugeReq));
    if (ptrTight === 0n) {
      console.error("FAIL ABI v5 tight memory.max cushion fallback returned 0");
      process.exit(1);
    }
    tightInst.exports.p1_free(ptrTight);
  }
  // ABI v5 sub-arena cushion preservation (step 1c): only adopt (tail_b, tail_e) when bp == be.
  {
    const runSubArenaChecks = (label) => {
      const aInst = new WebAssembly.Instance(mod, {});
      const ae = aInst.exports;
      const aCtl = ae.__pion_slab_ctl.value >>> 0;
      const aDv = () => new DataView(ae.memory.buffer);
      const aSnap = () => {
        const d = aDv();
        return { mem: ae.memory.buffer.byteLength, bp: d.getUint32(aCtl + 36, true), be: d.getUint32(aCtl + 40, true), ht: d.getUint32(aCtl + 280, true), huge: d.getUint32(aCtl + 276, true) };
      };
      // (a) Single medium size loop (exact 64 KiB cushion leak reproducer)
      ae.p1_free(ae.p1_alloc(16n));
      const h1 = ae.p1_alloc(262168n), k1 = ae.p1_alloc(262168n);
      const pre1c = aSnap();
      ae.p1_free(h1);
      const m1 = ae.p1_alloc(115024n);
      const post1c = aSnap();
      if (post1c.bp !== pre1c.bp || post1c.be !== pre1c.be) {
        console.error("FAIL sub-arena 1c replaced non-empty cushion (" + label + "):", { pre1c, post1c });
        process.exit(1);
      }
      ae.p1_free(k1); ae.p1_free(m1);
      const s1 = aSnap();
      for (let i = 2; i <= 200; i++) {
        const h = ae.p1_alloc(262168n), k = ae.p1_alloc(262168n);
        ae.p1_free(h);
        const m = ae.p1_alloc(115024n);
        ae.p1_free(k); ae.p1_free(m);
      }
      const s200 = aSnap();
      if (s200.mem !== s1.mem || s200.bp !== s1.bp || s200.be !== s1.be || s200.ht !== s1.ht || s200.huge !== 0) {
        console.error("FAIL sub-arena 1c cushion leak (" + label + "):", { s1, s200 });
        process.exit(1);
      }
      // (b) Multi-medium rotation + huge release steady-state 0 growth
      const bInst = new WebAssembly.Instance(mod, {});
      const be2 = bInst.exports;
      const bCtl = be2.__pion_slab_ctl.value >>> 0;
      const bSnap = () => {
        const d = new DataView(be2.memory.buffer);
        return { mem: be2.memory.buffer.byteLength, bp: d.getUint32(bCtl + 36, true), be: d.getUint32(bCtl + 40, true), ht: d.getUint32(bCtl + 280, true), huge: d.getUint32(bCtl + 276, true) };
      };
      be2.p1_free(be2.p1_alloc(16n));
      const sizes = [115024n, 90000n, 70000n, 140000n, 100000n, 160000n, 50000n, 120000n, 180000n, 1024n];
      let bm50 = null;
      for (let i = 1; i <= 250; i++) {
        const h = be2.p1_alloc(262168n), k = be2.p1_alloc(262168n);
        be2.p1_free(h);
        const m = be2.p1_alloc(sizes[i % sizes.length]);
        be2.p1_free(k); be2.p1_free(m);
        if (i === 50) bm50 = bSnap();
      }
      const bm250 = bSnap();
      if (bm250.mem !== bm50.mem || bm250.bp !== bm50.bp || bm250.be !== bm50.be || bm250.ht !== bm50.ht || bm250.huge !== 0) {
        console.error("FAIL sub-arena 1c multi-medium growth (" + label + "):", { bm50, bm250 });
        process.exit(1);
      }
      // (c) Exhausted 64 KiB cushion (bp == be) adopts (tail_b, tail_e) and stays 0-growth
      const cInst = new WebAssembly.Instance(mod, {});
      const ce = cInst.exports;
      const cCtl = ce.__pion_slab_ctl.value >>> 0;
      const cSnap = () => {
        const d = new DataView(ce.memory.buffer);
        return { mem: ce.memory.buffer.byteLength, bp: d.getUint32(cCtl + 36, true), be: d.getUint32(cCtl + 40, true), ht: d.getUint32(cCtl + 280, true), huge: d.getUint32(cCtl + 276, true) };
      };
      ce.p1_free(ce.p1_alloc(16n));
      const ch0 = ce.p1_alloc(262168n), ck0 = ce.p1_alloc(262168n);
      const pins = [];
      for (let k = 0; k < 128; k++) pins.push(ce.p1_alloc(504n)); // 128 * 512 == 65536 exact
      const cPre = cSnap();
      if (cPre.bp !== cPre.be) {
        console.error("FAIL sub-arena 1c exact0 setup bp!=be (" + label + "):", cPre);
        process.exit(1);
      }
      ce.p1_free(ch0);
      const cm0 = ce.p1_alloc(115024n); // allocSz = 131088, tail = 135152
      const cPost = cSnap();
      const tailB = Number(cm0) - 8 + 131088;
      if (cPost.bp !== tailB || cPost.be !== tailB + 135152) {
        console.error("FAIL sub-arena 1c exact0 did not adopt tail (" + label + "):", { cPre, cPost, tailB });
        process.exit(1);
      }
      const pBeforeReuse = cPost.mem;
      const sAdopt = ce.p1_alloc(64n), mAdopt = ce.p1_alloc(16384n);
      if (Number(sAdopt) < tailB || Number(sAdopt) >= tailB + 135152 || Number(mAdopt) < tailB || Number(mAdopt) >= tailB + 135152 || cSnap().mem !== pBeforeReuse) {
        console.error("FAIL sub-arena 1c exact0 reuse outside adopted tail (" + label + "):", { sAdopt, mAdopt, tailB, mem: cSnap().mem, pBeforeReuse });
        process.exit(1);
      }
      ce.p1_free(ck0); ce.p1_free(cm0); ce.p1_free(sAdopt); ce.p1_free(mAdopt);
      let c1 = null;
      for (let i = 1; i <= 200; i++) {
        const h = ce.p1_alloc(262168n), k = ce.p1_alloc(262168n);
        ce.p1_free(h);
        const m = ce.p1_alloc(115024n);
        ce.p1_free(k); ce.p1_free(m);
        if (i === 1) c1 = cSnap();
      }
      const c200 = cSnap();
      if (c200.mem !== c1.mem || c200.bp !== c1.bp || c200.be !== c1.be || c200.ht !== c1.ht || c200.huge !== 0) {
        console.error("FAIL sub-arena 1c exact0 loop growth (" + label + "):", { c1, c200 });
        process.exit(1);
      }
      for (const p of pins) ce.p1_free(p);
    };
    runSubArenaChecks(wasmPath.split("/").pop());
  }
}
{
  const initPagesPeak = pe.memory.buffer.byteLength >>> 16;
  const targetMaxPages = Math.max(initPagesPeak, 19);
  const { bytes: peakBytes } = patchMemoryMax(bytes, targetMaxPages - initPagesPeak);
  const peakInst = new WebAssembly.Instance(new WebAssembly.Module(peakBytes), {});
  const peakSum = peakInst.exports.p1_live_64k_peak(14);
  if (peakSum !== 105) {
    console.error("FAIL Wave P1 14x64KiB live peak under 19-page cap:", peakSum);
    process.exit(1);
  }
}
const needPages = Math.ceil((roundLarge(reqFirst) - availOrig) / 65536);
if (needPages < 1 || needPages >= 16) {
  console.error("FAIL Wave P1 unexpected needPages for min_grow fallback test:", needPages);
  process.exit(1);
}
const { bytes: cappedBytes, initPages } = patchMemoryMax(bytes, needPages);
const cappedInst = new WebAssembly.Instance(new WebAssembly.Module(cappedBytes), {});
const ce = cappedInst.exports;
const cdv0 = new DataView(ce.memory.buffer);
const cctl = ce.__pion_slab_ctl.value >>> 0;
const avail0 = cdv0.getUint32(cctl + 40, true) - cdv0.getUint32(cctl + 36, true);
const req0 = avail0 + 1024;
// Request just over remaining space in initial pages so exponential grow (16 pages) fails,
// falling back to exact min_grow = needPages (reaching max = initPages + needPages)!
if (ce.p1_oom_alloc(BigInt(req0)) !== 1) { console.error("FAIL Wave P1 min_grow fallback"); process.exit(1); }
if (ce.memory.buffer.byteLength !== (initPages + needPages) * 65536) {
  console.error("FAIL Wave P1 expected exact max pages:", ce.memory.buffer.byteLength, (initPages + needPages) * 65536);
  process.exit(1);
}
// Next legal request (> remaining page capacity, well below 0x7FFFFFE8) must trap on memory.grow == -1!
const cdv1 = new DataView(ce.memory.buffer);
const avail1 = cdv1.getUint32(cctl + 40, true) - cdv1.getUint32(cctl + 36, true);
let growTrapped = false;
try { ce.p1_oom_alloc(BigInt(avail1 + 1024)); } catch (e) { growTrapped = e instanceof WebAssembly.RuntimeError; }
if (!growTrapped) { console.error("FAIL Wave P1 legal memory.grow OOM did not trap"); process.exit(1); }
// Subsequent small alloc/free and math call must succeed cleanly after OOM trap!
if (ce.p1_oom_alloc(128n) !== 1 || ce.p1_math_check() !== 1) {
  console.error("FAIL Wave P1 post-OOM-trap recovery failed");
  process.exit(1);
}
console.log("  wave_p1_pure_zero_glue (" + wasmPath.split("/").pop() + " imports=0 fn_ptr=ok steady=" + heapAfterR1 + "B oom_grow_trap=ok leaked=0): OK");
' "$wp"
done

# 6. Host-created Array[Channel[String]] passed into zero-import plugin `p1_clear_channels` (both Node & Web runtimes):
#    queued String RC must drop 2 -> 1 and channel ring buffer must be freed with leaked=0!
node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
  const [wasmPath, rtPath] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  const mod = await import(pathToFileURL(rtPath).href);
  const rt = mod.createPionRuntime({});
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const prt = rt.imports.pion_rt;
  const s = rt.mkStr ? rt.mkStr("host-channel-payload") : prt.pion_str_concat(prt.pion_int_to_str(42n), prt.pion_int_to_str(99n));
  const ch = prt.pion_chan_new(4n, 1);
  if (prt.pion_chan_send(ch, s) !== 1) { console.error("FAIL p1_clear_channels send"); process.exit(1); }
  const arr = prt.pion_arr_new(1n, 1);
  prt.pion_arr_push_owned(arr, ch);
  const dvBefore = new DataView(instance.exports.memory.buffer);
  const sAddr = Number(s);
  const rcBefore = dvBefore.getUint32(sAddr - 20, true) + dvBefore.getUint32(sAddr - 16, true);
  if (rcBefore !== 2) { console.error("FAIL p1_clear_channels expected RC=2 before clear, got:", rcBefore); process.exit(1); }
  const remLen = instance.exports.p1_clear_channels(arr);
  if (remLen !== 0) { console.error("FAIL p1_clear_channels len:", remLen); process.exit(1); }
  const dvAfter = new DataView(instance.exports.memory.buffer);
  const rcAfter = dvAfter.getUint32(sAddr - 20, true) + dvAfter.getUint32(sAddr - 16, true);
  if (rcAfter !== 1) { console.error("FAIL p1_clear_channels expected RC=1 after clear, got:", rcAfter); process.exit(1); }
  prt.pion_rc_dec(arr);
  prt.pion_rc_dec(s);
  // 6b. Channel grow OOM must NOT leak RC on the unsent value
  {
    const patchMaxZero = (buf) => {
      const out = [];
      const pushU32 = (v) => { do { let b = v & 0x7f; v >>>= 7; if (v) b |= 0x80; out.push(b); } while (v); };
      let p = 8;
      for (let i = 0; i < 8; i++) out.push(buf[i]);
      while (p < buf.length) {
        const id = buf[p++];
        let sz = 0, sh = 0;
        while (true) { const b = buf[p++]; sz |= (b & 0x7f) << sh; if ((b & 0x80) === 0) break; sh += 7; }
        const end = p + sz;
        if (id === 5) {
          let q = p, cnt = 0, csh = 0;
          while (true) { const b = buf[q++]; cnt |= (b & 0x7f) << csh; if ((b & 0x80) === 0) break; csh += 7; }
          q++; // flags
          let init = 0, ish = 0;
          while (true) { const b = buf[q++]; init |= (b & 0x7f) << ish; if ((b & 0x80) === 0) break; ish += 7; }
          const sec = [];
          const pushS = (v) => { do { let b = v & 0x7f; v >>>= 7; if (v) b |= 0x80; sec.push(b); } while (v); };
          pushS(cnt); sec.push(0x01); pushS(init); pushS(init);
          out.push(5); pushU32(sec.length); for (const x of sec) out.push(x);
        } else {
          out.push(id); pushU32(sz); for (let i = p; i < end; i++) out.push(buf[i]);
        }
        p = end;
      }
      return new Uint8Array(out);
    };
    const rtOom = mod.createPionRuntime({});
    const { instance: instOom } = await WebAssembly.instantiate(patchMaxZero(bytes), rtOom.imports);
    rtOom.bindExports(instOom.exports);
    const prtO = rtOom.imports.pion_rt;
    const chO = prtO.pion_chan_new(4n, 1);
    const probe = rtOom.mkStr ? rtOom.mkStr("oom-rc-probe") : prtO.pion_str_concat(prtO.pion_int_to_str(1n), prtO.pion_int_to_str(2n));
    for (let k = 0; k < 8; k++) prtO.pion_chan_send(chO, probe);
    // Exhaust remaining free space inside fixed initial pages so next 128B ring-buffer grow triggers OOM!
    const ctlO = instOom.exports.__pion_slab_ctl.value >>> 0;
    const dvO = new DataView(instOom.exports.memory.buffer);
    while (dvO.getUint32(ctlO + 40, true) - dvO.getUint32(ctlO + 36, true) >= 128) {
      prtO.pion_ptr_alloc(112n);
    }
    const probeAddr = Number(probe);
    const rcPre = dvO.getUint32(probeAddr - 20, true) + dvO.getUint32(probeAddr - 16, true);
    let oomThrew = false;
    try { prtO.pion_chan_send(chO, probe); } catch (e) { oomThrew = true; }
    const rcPost = dvO.getUint32(probeAddr - 20, true) + dvO.getUint32(probeAddr - 16, true);
    if (!oomThrew || rcPost !== rcPre) {
      console.error("FAIL p1_chan_grow_oom_rc:", { oomThrew, rcPre, rcPost });
      process.exit(1);
    }
  }
  // 6c. Mixed JS <-> Wasm huge-block coalescing, split, low-address carving & cascade shrink parity
  {
    const rtH = mod.createPionRuntime({});
    const { instance: instH } = await WebAssembly.instantiate(bytes, rtH.imports);
    rtH.bindExports(instH.exports);
    const prtH = rtH.imports.pion_rt;
    const he = instH.exports;
    const hCtl = he.__pion_slab_ctl.value >>> 0;
    const getDv = () => new DataView(he.memory.buffer);
    const getEff = () => Math.max(getDv().getUint32(hCtl + 36, true), getDv().getUint32(hCtl + 280, true));
    const getHuge = () => getDv().getUint32(hCtl + 276, true);
    const getPages = () => he.memory.buffer.byteLength >>> 16;
    he.p1_free(he.p1_alloc(16n));
    const hp0 = getEff();
    // JS allocates A (300 KiB), Wasm allocates B (300 KiB), JS allocates C (300 KiB), Wasm pins top with 100 KiB medium
    const a = prtH.pion_ptr_alloc(300000n);
    const b = he.p1_alloc(300000n);
    const c = prtH.pion_ptr_alloc(300000n);
    // Small JS alloc while A/B/C live must land in low-address 64 KiB cushion below A (NOT pin C)!
    const jsLow = prtH.pion_ptr_alloc(48n);
    if (Number(jsLow) >= Number(a)) {
      console.error("FAIL ABI v5 mixed JS anti-pinning:", jsLow, ">=", a);
      process.exit(1);
    }
    const pin = he.p1_alloc(100000n);
    const pagesPinned = getPages();
    // Cross-free in reverse-owner order: Wasm frees A, JS frees C, JS frees B -> single 3-way coalesced node (909,312 B <= 1 MiB)!
    he.p1_free(a);
    prtH.pion_ptr_free(c);
    prtH.pion_ptr_free(b);
    const head = getHuge();
    if (head === 0 || getDv().getUint32(head, true) !== 3 * 303104 || getDv().getUint32(head + 8, true) !== 0) {
      console.error("FAIL T2A mixed JS<->Wasm 3-way coalesce:", head, head ? getDv().getUint32(head, true) : 0);
      process.exit(1);
    }
    // JS medium hits the low-address 64 KiB cushion (< head), then Wasm medium front-carves from head (head + 8): 0 new pages!
    const jsMedCarve = prtH.pion_ptr_alloc(32000n);
    const wasmMedCarve = he.p1_alloc(32000n);
    if (getPages() !== pagesPinned || Number(jsMedCarve) >= head || Number(wasmMedCarve) !== head + 8) {
      console.error("FAIL ABI v5 mixed medium low-address carve:", { pages: getPages(), pagesPinned, jsMedCarve, wasmMedCarve, head });
      process.exit(1);
    }
    const jsSplit = prtH.pion_ptr_alloc(250000n);
    const wasmWhole = he.p1_alloc(500000n);
    if (getPages() !== pagesPinned) {
      console.error("FAIL T2A mixed split/whole reuse grew pages:", getPages(), pagesPinned);
      process.exit(1);
    }
    // Cross-free all + JS unpins Wasm tail -> cascade heap_top shrink & Frontier re-merge!
    he.p1_free(jsSplit);
    prtH.pion_ptr_free(wasmWhole);
    prtH.pion_ptr_free(pin);
    he.p1_free(jsMedCarve);
    prtH.pion_ptr_free(wasmMedCarve);
    he.p1_free(jsLow);
    if (getHuge() !== 0) {
      console.error("FAIL T2A mixed cascade shrink huge residual:", getHuge(), getEff(), hp0);
      process.exit(1);
    }
    // ABI v5 JS host sub-arena cushion preservation (step 1c) for both Node & Web runtimes
    {
      const mkHost = async () => {
        const rtL = mod.createPionRuntime({});
        const { instance: instL } = await WebAssembly.instantiate(bytes, rtL.imports);
        rtL.bindExports(instL.exports);
        const p = rtL.imports.pion_rt;
        const ctl = instL.exports.__pion_slab_ctl.value >>> 0;
        const snap = () => {
          const d = new DataView(instL.exports.memory.buffer);
          return { mem: instL.exports.memory.buffer.byteLength, bp: d.getUint32(ctl + 36, true), be: d.getUint32(ctl + 40, true), ht: d.getUint32(ctl + 280, true), huge: d.getUint32(ctl + 276, true) };
        };
        return { p, snap };
      };
      const tag = rtPath.split("/").pop();
      // (a) Single medium size loop
      const { p: pA, snap: snapA } = await mkHost();
      const hA0 = pA.pion_ptr_alloc(262168n), kA0 = pA.pion_ptr_alloc(262168n);
      const preA = snapA();
      pA.pion_ptr_free(hA0);
      const mA0 = pA.pion_ptr_alloc(115024n);
      const postA = snapA();
      if (postA.bp !== preA.bp || postA.be !== preA.be) {
        console.error("FAIL JS host 1c replaced non-empty cushion (" + tag + "):", { preA, postA });
        process.exit(1);
      }
      pA.pion_ptr_free(kA0); pA.pion_ptr_free(mA0);
      const a1 = snapA();
      for (let i = 2; i <= 200; i++) {
        const h = pA.pion_ptr_alloc(262168n), k = pA.pion_ptr_alloc(262168n);
        pA.pion_ptr_free(h);
        const m = pA.pion_ptr_alloc(115024n);
        pA.pion_ptr_free(k); pA.pion_ptr_free(m);
      }
      const a200 = snapA();
      if (a200.mem !== a1.mem || a200.bp !== a1.bp || a200.be !== a1.be || a200.ht !== a1.ht || a200.huge !== 0) {
        console.error("FAIL JS host 1c cushion leak (" + tag + "):", { a1, a200 });
        process.exit(1);
      }
      // (b) Multi-medium rotation + huge release
      const { p: pB, snap: snapB } = await mkHost();
      const sizes = [115024n, 90000n, 70000n, 140000n, 100000n, 160000n, 50000n, 120000n, 180000n, 1024n];
      let b50 = null;
      for (let i = 1; i <= 250; i++) {
        const h = pB.pion_ptr_alloc(262168n), k = pB.pion_ptr_alloc(262168n);
        pB.pion_ptr_free(h);
        const m = pB.pion_ptr_alloc(sizes[i % sizes.length]);
        pB.pion_ptr_free(k); pB.pion_ptr_free(m);
        if (i === 50) b50 = snapB();
      }
      const b250 = snapB();
      if (b250.mem !== b50.mem || b250.bp !== b50.bp || b250.be !== b50.be || b250.ht !== b50.ht || b250.huge !== 0) {
        console.error("FAIL JS host 1c multi-medium growth (" + tag + "):", { b50, b250 });
        process.exit(1);
      }
      // (c) Exhausted cushion (bp == be) adopts (tail_b, tail_e)
      const { p: pC, snap: snapC } = await mkHost();
      const ch0 = pC.pion_ptr_alloc(262168n), ck0 = pC.pion_ptr_alloc(262168n);
      const pins = [];
      for (let k = 0; k < 128; k++) pins.push(pC.pion_ptr_alloc(504n));
      const cPre = snapC();
      if (cPre.bp !== cPre.be) {
        console.error("FAIL JS host 1c exact0 setup bp!=be (" + tag + "):", cPre);
        process.exit(1);
      }
      pC.pion_ptr_free(ch0);
      const cm0 = pC.pion_ptr_alloc(115024n);
      const cPost = snapC();
      const tailB = Number(cm0) - 8 + 131088;
      if (cPost.bp !== tailB || cPost.be !== tailB + 135152) {
        console.error("FAIL JS host 1c exact0 did not adopt tail (" + tag + "):", { cPre, cPost, tailB });
        process.exit(1);
      }
      const sAd = pC.pion_ptr_alloc(64n), mAd = pC.pion_ptr_alloc(16384n);
      if (Number(sAd) < tailB || Number(sAd) >= tailB + 135152 || Number(mAd) < tailB || Number(mAd) >= tailB + 135152 || snapC().mem !== cPost.mem) {
        console.error("FAIL JS host 1c exact0 reuse outside tail (" + tag + "):", { sAd, mAd, tailB });
        process.exit(1);
      }
      pC.pion_ptr_free(ck0); pC.pion_ptr_free(cm0); pC.pion_ptr_free(sAd); pC.pion_ptr_free(mAd);
      let c1 = null;
      for (let i = 1; i <= 200; i++) {
        const h = pC.pion_ptr_alloc(262168n), k = pC.pion_ptr_alloc(262168n);
        pC.pion_ptr_free(h);
        const m = pC.pion_ptr_alloc(115024n);
        pC.pion_ptr_free(k); pC.pion_ptr_free(m);
        if (i === 1) c1 = snapC();
      }
      const c200 = snapC();
      if (c200.mem !== c1.mem || c200.bp !== c1.bp || c200.be !== c1.be || c200.ht !== c1.ht || c200.huge !== 0) {
        console.error("FAIL JS host 1c exact0 loop growth (" + tag + "):", { c1, c200 });
        process.exit(1);
      }
      for (const x of pins) pC.pion_ptr_free(x);
    }
  }
  // 6d. Cross-runtime randomized allocator invariant fuzzer (20 seeds x 1000 ops: Wasm <-> Node/Web JS parity)
  {
    const ALLOC_MG = 0x50494f4e, FREE_MG = 0x46524545;
    const SMALL = [32, 48, 64, 96, 128, 192, 256, 384, 512];
    const mkRng = (seed) => {
      let s = BigInt(seed) * 0x9E3779B97F4A7C15n + 1n;
      return () => { s ^= s << 13n; s &= (1n << 64n) - 1n; s ^= s >> 7n; s ^= s << 17n; s &= (1n << 64n) - 1n; return Number(s >> 11n) / 2 ** 53; };
    };
    for (let si = 0; si < 20; si++) {
      const seed = 55400 + si;
      const R = mkRng(seed);
      const isMixed = si >= 6;
      let instF, prtF = null;
      if (isMixed) {
        const rtF = mod.createPionRuntime({});
        ({ instance: instF } = await WebAssembly.instantiate(bytes, rtF.imports));
        rtF.bindExports(instF.exports);
        prtF = rtF.imports.pion_rt;
      } else {
        instF = new WebAssembly.Instance(new WebAssembly.Module(bytes), {});
      }
      const fe = instF.exports;
      const fCtl = fe.__pion_slab_ctl.value >>> 0;
      const u32 = (a) => new DataView(fe.memory.buffer).getUint32(a, true);
      fe.p1_free(fe.p1_alloc(16n));
      const baseLive = (() => {
        const hb = u32(fCtl + 44), eff = Math.max(u32(fCtl + 36), u32(fCtl + 280));
        let c = hb, n = 0;
        while (c < eff) { const sz = u32(c); if (u32(c + 4) === ALLOC_MG) n++; c += sz; }
        return n;
      })();
      const live = new Map();
      const fillPat = (p, n, tag) => { const u = new Uint8Array(fe.memory.buffer, p, n); for (let i = 0; i < n - 1; i += 97) u[i] = (tag + i) & 255; if (n) u[n - 1] = tag & 255; };
      const chkPat = (p, n, tag) => { const u = new Uint8Array(fe.memory.buffer, p, n); for (let i = 0; i < n - 1; i += 97) if (u[i] !== ((tag + i) & 255)) return i; if (n && u[n - 1] !== (tag & 255)) return n - 1; return -1; };
      const checkInv = (lbl) => {
        const bp = u32(fCtl + 36), be = u32(fCtl + 40), hb = u32(fCtl + 44), ht = u32(fCtl + 280);
        const eff = Math.max(bp, ht), inSub = ht > bp, memEnd = Math.min(fe.memory.buffer.byteLength, 0xFFFF0000);
        if (inSub && (be < bp || be > ht)) throw new Error(`${lbl}: sub bounds`);
        if (!inSub && be < bp) throw new Error(`${lbl}: frontier be<bp`);
        if (be > memEnd) throw new Error(`${lbl}: be>memEnd`);
        const blocks = new Map(); let cur = hb;
        while (cur < eff) {
          if (inSub && cur === bp && be > bp) { cur = be; continue; }
          const sz = u32(cur), mg = u32(cur + 4);
          if (sz < 16 || (sz & 15) || cur + sz > eff || (mg !== ALLOC_MG && mg !== FREE_MG)) throw new Error(`${lbl}: corrupt @${cur}`);
          if (inSub && cur < bp && cur + sz > bp) throw new Error(`${lbl}: straddle @${cur}`);
          blocks.set(cur, { sz, mg }); cur += sz;
        }
        if (cur !== eff) throw new Error(`${lbl}: walk overshoot`);
        for (const [p, v] of live) {
          const b = blocks.get(p - 8);
          if (!b || b.mg !== ALLOC_MG || b.sz < v.sz + 8 || chkPat(p, v.sz, v.tag) >= 0) throw new Error(`${lbl}: live corrupt ${p}`);
        }
        let allocCnt = 0; for (const [, b] of blocks) if (b.mg === ALLOC_MG) allocCnt++;
        if (allocCnt !== baseLive + live.size) throw new Error(`${lbl}: allocCnt ${allocCnt} != ${baseLive + live.size}`);
        const listed = new Set();
        const walkList = (head, nm, expSz) => { let c = head, n = 0; while (c) { if (++n > 1e6) throw new Error(`${lbl}: ${nm} cycle`); const b = blocks.get(c); if (!b || b.mg !== FREE_MG || (expSz && b.sz !== expSz) || listed.has(c)) throw new Error(`${lbl}: ${nm} bad ${c}`); listed.add(c); c = u32(c + 8); } };
        for (let i = 0; i < 9; i++) walkList(u32(fCtl + i * 4), `s${i}`, SMALL[i]);
        for (let i = 0; i < 18; i++) { const msb = 9 + (i >> 1); walkList(u32(fCtl + 96 + i * 4), `m${i}`, ((i & 1) ? (3 << (msb - 1)) : (1 << msb)) + 16); }
        let hc = u32(fCtl + 276), hp = 0; walkList(hc, "huge", 0);
        while (hc) { const sz = u32(hc); if (sz < 200704 || (sz & 4095) || (hp && !(hp < hc)) || (hp && hp + u32(hp) === hc) || hc + sz === eff) throw new Error(`${lbl}: huge inv @${hc}`); hp = hc; hc = u32(hc + 8); }
        for (const [a, b] of blocks) if (b.mg === FREE_MG && !listed.has(a) && b.sz >= 32) throw new Error(`${lbl}: lost free @${a}`);
      };
      let tagc = 1;
      for (let op = 0; op < 1000; op++) {
        const r = R();
        if (r < 0.55 || live.size === 0) {
          const k = R();
          const sz = k < 0.6 ? (1 + Math.floor(R() * 504)) : (k < 0.9 ? (505 + Math.floor(R() * 196100)) : (196617 + Math.floor(R() * 2500000)));
          const p = Number((prtF && R() < 0.5) ? prtF.pion_ptr_alloc(BigInt(sz)) : fe.p1_alloc(BigInt(sz)));
          if (!p || live.has(p)) throw new Error(`seed${seed} op${op}: bad alloc ${p}`);
          const tag = (tagc++ * 37) & 255; fillPat(p, sz, tag); live.set(p, { sz, tag });
        } else if (r < 0.97) {
          const keys = [...live.keys()];
          const p = R() < 0.3 ? keys[keys.length - 1] : keys[Math.floor(R() * keys.length)];
          const v = live.get(p); if (chkPat(p, v.sz, v.tag) >= 0) throw new Error(`seed${seed} op${op}: data corrupt`);
          live.delete(p);
          if (prtF && R() < 0.5) prtF.pion_ptr_free(BigInt(p)); else fe.p1_free(BigInt(p));
        } else if (r < 0.99) {
          fe.memory.grow(1 + Math.floor(R() * 2));
        } else {
          for (const p of [...live.keys()]) { live.delete(p); fe.p1_free(BigInt(p)); }
        }
        if (op % 100 === 0) checkInv(`seed${seed}_op${op}`);
      }
      checkInv(`seed${seed}_end`);
      for (const p of [...live.keys()]) { live.delete(p); fe.p1_free(BigInt(p)); }
      checkInv(`seed${seed}_freeall`);
    }
  }
  console.log("  wave_p1_host_channel_clear (" + rtPath.split("/").pop() + " rc=2->1 + grow_oom_rc=ok + mixed_huge_coalesce=ok): OK");
' "$P1_DIR/pure_plugin_rel.wasm" @RT@

node -e '
const fs = require("fs");
const bytes = fs.readFileSync(process.argv[1]);
const mod = new WebAssembly.Module(bytes);
if (WebAssembly.Module.imports(mod).length !== 0) { console.error("FAIL shadow_math imports"); process.exit(1); }
const inst = new WebAssembly.Instance(mod, {});
const r = inst.exports.run_shadow(-3.5);
if (r !== 293.0) { console.error("FAIL shadow_math expected 293.0 got", r); process.exit(1); }
console.log("  wave_p1_shadow_math (imports=0 run_shadow(-3.5)=293.0): OK");
' "$P1_DIR/shadow_math.wasm"

node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
  const [wasmPath, rtPath] = process.argv.slice(1);
  const bytes = fs.readFileSync(wasmPath);
  const mod = await import(pathToFileURL(rtPath).href);
  const rt = mod.createPionRuntime({});
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  const r = instance.exports.grow_and_drop(300);
  if (r !== 300 * 255) { console.error("FAIL cross_alloc_js result:", r); process.exit(1); }
  const memBytes = instance.exports.memory.buffer.byteLength;
  if (memBytes > 2 * 1024 * 1024) {
    console.error("FAIL cross_alloc_js memory grew too large (JS alloc / Wasm free split!):", memBytes);
    process.exit(1);
  }
  console.log("  wave_p1_cross_alloc_recycle (" + rtPath.split("/").pop() + " mem=" + memBytes + "B): OK");
' "$P1_DIR/cross_alloc_js.wasm" @RT@


echo "=== Parallel Wasm32 emit (--jobs 1 vs --jobs 4 byte-for-byte parity) ==="
PAR_DIR="$TMP_DIR/par_wasm_emit"
mkdir -p "$PAR_DIR/cas1" "$PAR_DIR/cas4"
python3 -S - "$PAR_DIR/par_app.pion" <<'PY'
import sys
out = []
# 40 identical helpers (dedup) + 40 distinct helpers + 12 nested-loop functions (outlining)
for i in range(40):
    out.append(f"fn dup_{i}(x : Int) -> Int {{ x * 3 + 7 }}\n")
for i in range(40):
    out.append(f"fn distinct_{i}(x : Int) -> Int {{ dup_{i % 40}(x + {i}) + {i * 2} }}\n")
for i in range(12):
    out.append(
        f"fn nested_{i}(n : Int) -> Int {{\n"
        f"  let mut acc = {i}\n"
        f"  let mut a = 0\n"
        f"  while a < n {{\n"
        f"    let mut b = 0\n"
        f"    while b < n {{\n"
        f"      acc = acc + a * 2 + b\n"
        f"      b = b + 1\n"
        f"    }}\n"
        f"    a = a + 1\n"
        f"  }}\n"
        f"  acc\n"
        f"}}\n"
    )
out.append("pub fn main(world : World) -> Int {\n  let mut s = 0\n")
for i in range(40):
    out.append(f"  s = s + distinct_{i}(2)\n")
for i in range(12):
    out.append(f"  s = s + nested_{i}(3)\n")
out.append('  io_println(world, "par_wasm_sum=" + s.to_string())\n  0\n}\n')
open(sys.argv[1], "w").write("".join(out))
PY
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$PAR_DIR/cas1" "$PIONC" build --release --target wasm32 --jobs 1 -o "$PAR_DIR/j1.wasm" "$PAR_DIR/par_app.pion"
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$PAR_DIR/cas4" "$PIONC" build --release --target wasm32 --jobs 4 -o "$PAR_DIR/j4.wasm" "$PAR_DIR/par_app.pion"
cmp "$PAR_DIR/j1.wasm" "$PAR_DIR/j4.wasm"
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$PAR_DIR/cas1" "$PIONC" build --release --target wasm32 --wasm-names --jobs 1 -o "$PAR_DIR/j1n.wasm" "$PAR_DIR/par_app.pion"
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$PAR_DIR/cas4" "$PIONC" build --release --target wasm32 --wasm-names --jobs 4 -o "$PAR_DIR/j4n.wasm" "$PAR_DIR/par_app.pion"
cmp "$PAR_DIR/j1n.wasm" "$PAR_DIR/j4n.wasm"
PAR_OUT1=$(node "$PION_WASM_RT" "$PAR_DIR/j1.wasm")
PAR_OUT4=$(node "$PION_WASM_RT" "$PAR_DIR/j4.wasm")
if [ "$PAR_OUT1" != "$PAR_OUT4" ] || [ -z "$PAR_OUT1" ]; then
  echo "FAIL: parallel wasm32 output mismatch: j1='$PAR_OUT1' j4='$PAR_OUT4'" >&2
  exit 1
fi
echo "  parallel_wasm32_emit (--jobs 1 == --jobs 4, default & --wasm-names, $PAR_OUT4): OK"

echo "=== Wasm32 DCE: --wasm-trap-panic dead strings + unit-mode const DCE ==="
DCE_DIR="$TMP_DIR/wasm_dce_p0"
mkdir -p "$DCE_DIR/lib" "$DCE_DIR/app"
cat > "$DCE_DIR/trap_panic.pion" <<'EOF'
pub extern "C" fn trigger_panic(x : Int) -> Int {
  if x < 0 {
    panic("UNIQUE_PANIC_SENTINEL_XYZ")
  }
  x + 1
}

pub fn main() -> Int {
  unsafe { trigger_panic(1) }
}
EOF
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --wasm-trap-panic --no-main -o "$DCE_DIR/trap_on.wasm" "$DCE_DIR/trap_panic.pion"
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --no-main -o "$DCE_DIR/trap_off.wasm" "$DCE_DIR/trap_panic.pion"

cat > "$DCE_DIR/lib/pion.toml" <<'EOF'
[package]
name = "dcelib"
version = "0.1.0"
EOF
cat > "$DCE_DIR/lib/lib.pion" <<'EOF'
pub let UNUSED_LIB_STR : String = "UNUSED_LIB_SENTINEL_9999"
pub let USED_LIB_STR : String = "USED_LIB_KEEP_1111"
EOF
cat > "$DCE_DIR/app/pion.toml" <<'EOF'
[package]
name = "dceapp"
version = "0.1.0"

[dependencies]
dcelib = { path = "../lib" }
EOF
cat > "$DCE_DIR/app/extra.pion" <<'EOF'
#wasm_import("env", "on_init")
extern "C" fn host_on_init() -> Int

let UNUSED_BIG_STR : String = "UNUSED_UNIT_BIG_SENTINEL_ABCD1234"
let UNUSED_BIG_ARR : Array[Int] = [11, 22, 33, 44]
let USED_UNIT_STR : String = "USED_UNIT_KEEP_5678"
let SIDE_EFFECT_VAL : Int = unsafe { host_on_init() }

fn get_unit_sum() -> Int {
  USED_UNIT_STR.length() + USED_UNIT_STR.code_unit_at(0) + SIDE_EFFECT_VAL
}
EOF
cat > "$DCE_DIR/app/main.pion" <<'EOF'
import "dcelib"

pub extern "C" fn check_runtime() -> Int {
  get_unit_sum() + dcelib::USED_LIB_STR.length()
}

pub fn main() -> Int {
  unsafe { check_runtime() }
}
EOF
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --wasm-trap-panic --no-main -o "$DCE_DIR/unit_dce.wasm" "$DCE_DIR/app"

node --input-type=module -e '
import fs from "node:fs";
import { pathToFileURL } from "node:url";

const [trapOnP, trapOffP, unitDceP, rtPath] = process.argv.slice(1);
const assert = (c, m) => { if (!c) { console.error("FAIL (wasm_dce_p0):", m); process.exit(1); } };

// 1. --wasm-trap-panic: strips panic message & traps on panic path
const onBytes = fs.readFileSync(trapOnP);
assert(WebAssembly.validate(onBytes), "trap_on.wasm failed WebAssembly.validate()");
assert(!onBytes.includes(Buffer.from("UNIQUE_PANIC_SENTINEL_XYZ")), "trap_on.wasm still contains panic sentinel");
assert(!onBytes.includes(Buffer.from("trap_panic.pion")), "trap_on.wasm still contains panic filename");
const onMod = new WebAssembly.Module(onBytes);
assert(WebAssembly.Module.imports(onMod).length === 0, "trap_on.wasm must have 0 imports");
const onInst = new WebAssembly.Instance(onMod, {});
assert((onInst.exports.trigger_panic(41) | 0) === 42, "trap_on normal path failed");
let trapped = false;
try { onInst.exports.trigger_panic(-1); } catch (e) { trapped = e instanceof WebAssembly.RuntimeError; }
assert(trapped, "trap_on panic path must trap with WebAssembly.RuntimeError");

// 2. Default mode: retains panic message & calls pion_panic
const offBytes = fs.readFileSync(trapOffP);
assert(WebAssembly.validate(offBytes), "trap_off.wasm failed WebAssembly.validate()");
assert(offBytes.includes(Buffer.from("UNIQUE_PANIC_SENTINEL_XYZ")), "trap_off.wasm lost panic sentinel");
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const rtOff = createPionRuntime({});
const offInst = new WebAssembly.Instance(new WebAssembly.Module(offBytes), rtOff.imports);
rtOff.bindExports(offInst.exports);
let gotPanicMsg = "";
try { offInst.exports.trigger_panic(-1); } catch (e) { gotPanicMsg = String(e); }
assert(gotPanicMsg.includes("UNIQUE_PANIC_SENTINEL_XYZ"), "trap_off panic message mismatch: " + gotPanicMsg);

// 3. Multi-package + unit-mode DCE: drops unused consts, keeps live consts & side-effect init
const uBytes = fs.readFileSync(unitDceP);
assert(WebAssembly.validate(uBytes), "unit_dce.wasm failed WebAssembly.validate()");
assert(!uBytes.includes(Buffer.from("UNUSED_UNIT_BIG_SENTINEL_ABCD1234")), "unit_dce.wasm still contains unused unit const string");
assert(!uBytes.includes(Buffer.from("UNUSED_LIB_SENTINEL_9999")), "unit_dce.wasm still contains unused lib const string");
assert(uBytes.includes(Buffer.from("USED_UNIT_KEEP_5678")), "unit_dce.wasm lost used unit const string");
assert(uBytes.includes(Buffer.from("USED_LIB_KEEP_1111")), "unit_dce.wasm lost used lib const string");
const uMod = new WebAssembly.Module(uBytes);
const uExps = WebAssembly.Module.exports(uMod).map((e) => e.name);
for (const en of uExps) {
  assert(!en.startsWith("pion_init_const_") && !en.startsWith("pion_unit_init_all_"), "leaked internal export: " + en);
}
let initCalls = 0;
const uInst = new WebAssembly.Instance(uMod, { env: { on_init: () => { initCalls++; return 100; } } });
const r1 = uInst.exports.check_runtime() | 0;
const r2 = uInst.exports.check_runtime() | 0;
// "USED_UNIT_KEEP_5678".length (19) + 'U' (85) + 100 + "USED_LIB_KEEP_1111".length (18) = 222
assert(r1 === 222 && r2 === 222, `unit_dce runtime result mismatch: r1=${r1} r2=${r2}`);
assert(initCalls === 1, `unit_dce side-effect init must run exactly once, got ${initCalls}`);
console.log("  wasm_dce_p0 (trap_panic + multi_pkg_unit_dce + runtime): OK");
' "$DCE_DIR/trap_on.wasm" "$DCE_DIR/trap_off.wasm" "$DCE_DIR/unit_dce.wasm" "$PION_WASM_RT"

# 4. Dual-unit once-guard regression (single surviving runtime const across two unit entrypoints):
#    (a) side-effecting const runs exactly once across first() -> second() -> first()
#    (b) zero-import mutable Array const is not reset on second unit entrypoint
mkdir -p "$DCE_DIR/once_side" "$DCE_DIR/once_arr" "$DCE_DIR/user_ext" "$DCE_DIR/no_roots"
cat > "$DCE_DIR/once_side/pion.toml" <<'EOF'
[package]
name = "onceside"
version = "0.1.0"
EOF
cat > "$DCE_DIR/once_side/a.pion" <<'EOF'
#wasm_import("env", "tick")
extern "C" fn tick() -> Int
let DEAD_PURE : String = "DEAD_ONCE_SIDE_SENTINEL"
let T : Int = unsafe { tick() }
pub extern "C" fn first() -> Int { T }
EOF
cat > "$DCE_DIR/once_side/b.pion" <<'EOF'
pub extern "C" fn second() -> Int { T }
EOF
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --wasm-trap-panic --no-main -o "$DCE_DIR/once_side.wasm" "$DCE_DIR/once_side"

cat > "$DCE_DIR/once_arr/pion.toml" <<'EOF'
[package]
name = "oncearr"
version = "0.1.0"
EOF
cat > "$DCE_DIR/once_arr/a.pion" <<'EOF'
let DEAD_PURE : String = "DEAD_ONCE_ARR_SENTINEL"
let SHARED_ARR : Array[Int] = [10]
pub extern "C" fn push_u0() -> Int {
  SHARED_ARR.push(20)
  SHARED_ARR.length()
}
EOF
cat > "$DCE_DIR/once_arr/b.pion" <<'EOF'
pub extern "C" fn len_u1() -> Int {
  SHARED_ARR.length()
}
EOF
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --wasm-trap-panic --no-main -o "$DCE_DIR/once_arr.wasm" "$DCE_DIR/once_arr"

cat > "$DCE_DIR/user_ext/exports.pion" <<'EOF'
pub extern "C" fn normal() -> Int { 41 }
pub extern "C" fn pion_dyn_wrap_demo() -> Int { 42 }
pub extern "C" fn pion_icp_demo() -> Int { 43 }
pub extern "C" fn pion_init_const_demo() -> Int { 44 }
pub extern "C" fn pion_unit_init_all_demo() -> Int { 45 }
pub fn main() -> Int { unsafe { normal() } }
EOF
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --wasm-trap-panic -o "$DCE_DIR/user_ext.wasm" "$DCE_DIR/user_ext/exports.pion"

cat > "$DCE_DIR/no_roots/pion.toml" <<'EOF'
[package]
name = "noroots"
version = "0.1.0"
EOF
cat > "$DCE_DIR/no_roots/a.pion" <<'EOF'
let UNUSED_FB : String = "UNUSED_NO_ROOT_SENTINEL"
pub fn helper_a() -> Int { 11 }
EOF
cat > "$DCE_DIR/no_roots/b.pion" <<'EOF'
pub fn helper_b() -> Int { 22 }
EOF
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --wasm-trap-panic --no-main -o "$DCE_DIR/no_roots.wasm" "$DCE_DIR/no_roots"

node --input-type=module -e '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
const [onceSideP, onceArrP, userExtP, noRootsP, rtPath] = process.argv.slice(1);
const assert = (c, m) => { if (!c) { console.error("FAIL (wasm_dce_p0_r2):", m); process.exit(1); } };

// (a) Dual-unit side-effecting const: first() -> second() -> first() runs tick() once
const osBytes = fs.readFileSync(onceSideP);
assert(WebAssembly.validate(osBytes), "once_side.wasm invalid");
assert(!osBytes.includes(Buffer.from("DEAD_ONCE_SIDE_SENTINEL")), "once_side.wasm kept dead pure const");
let ticks = 0;
const osInst = new WebAssembly.Instance(new WebAssembly.Module(osBytes), { env: { tick: () => { ticks++; return 700 + ticks; } } });
const v1 = osInst.exports.first() | 0;
const v2 = osInst.exports.second() | 0;
const v3 = osInst.exports.first() | 0;
assert(ticks === 1 && v1 === 701 && v2 === 701 && v3 === 701, `once_side failed: ticks=${ticks} v=[${v1},${v2},${v3}]`);

// (b) Dual-unit zero-import mutable Array const: push_u0() then len_u1() == 2
const oaBytes = fs.readFileSync(onceArrP);
assert(WebAssembly.validate(oaBytes), "once_arr.wasm invalid");
assert(!oaBytes.includes(Buffer.from("DEAD_ONCE_ARR_SENTINEL")), "once_arr.wasm kept dead pure const");
const oaMod = new WebAssembly.Module(oaBytes);
assert(WebAssembly.Module.imports(oaMod).length === 0, "once_arr.wasm must have 0 imports");
const oaInst = new WebAssembly.Instance(oaMod, {});
const l1 = oaInst.exports.push_u0() | 0;
const l2 = oaInst.exports.len_u1() | 0;
assert(l1 === 2 && l2 === 2, `once_arr failed: push_u0=${l1} len_u1=${l2}`);

// (c) User pub extern "C" names with pion_* prefixes survive and return expected values
const ueBytes = fs.readFileSync(userExtP);
assert(WebAssembly.validate(ueBytes), "user_ext.wasm invalid");
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const rtUe = createPionRuntime({});
const ueInst = new WebAssembly.Instance(new WebAssembly.Module(ueBytes), rtUe.imports);
rtUe.bindExports(ueInst.exports);
assert((ueInst.exports.normal() | 0) === 41, "normal() mismatch");
assert((ueInst.exports.pion_dyn_wrap_demo() | 0) === 42, "pion_dyn_wrap_demo() mismatch");
assert((ueInst.exports.pion_icp_demo() | 0) === 43, "pion_icp_demo() mismatch");
assert((ueInst.exports.pion_init_const_demo() | 0) === 44, "pion_init_const_demo() mismatch");
assert((ueInst.exports.pion_unit_init_all_demo() | 0) === 45, "pion_unit_init_all_demo() mismatch");

// (d) Fallback unit-mode without main/extern does not leak internal unit init exports
const nrBytes = fs.readFileSync(noRootsP);
assert(WebAssembly.validate(nrBytes), "no_roots.wasm invalid");
const nrExps = WebAssembly.Module.exports(new WebAssembly.Module(nrBytes)).map((e) => e.name);
for (const en of nrExps) {
  assert(!en.startsWith("pion_init_const_") && !en.startsWith("pion_unit_init_all_"), "no_roots leaked internal export: " + en);
}
console.log("  wasm_dce_p0_r2 (dual_unit_once_guard + mutable_arr + user_externs + no_roots): OK");
' "$DCE_DIR/once_side.wasm" "$DCE_DIR/once_arr.wasm" "$DCE_DIR/user_ext.wasm" "$DCE_DIR/no_roots.wasm" "$PION_WASM_RT"

# (e) Same-unit extern "C" fn pion_icp_const_X collision preserves user export (42) and const X (len 1)
mkdir -p "$DCE_DIR/icp_clash"
cat > "$DCE_DIR/icp_clash/pion.toml" <<'EOF'
[package]
name = "icpclash"
version = "0.1.0"
EOF
cat > "$DCE_DIR/icp_clash/a.pion" <<'EOF'
let X : Array[Int] = [10]
pub extern "C" fn normal() -> Int { X.length() }
pub extern "C" fn pion_icp_const_X() -> Int { 42 }
EOF
cat > "$DCE_DIR/icp_clash/b.pion" <<'EOF'
pub extern "C" fn other() -> Int { X.length() }
EOF
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --wasm-trap-panic --no-main -o "$DCE_DIR/icp_clash.wasm" "$DCE_DIR/icp_clash"

node --input-type=module -e '
import fs from "node:fs";
const [icpClashP] = process.argv.slice(1);
const assert = (c, m) => { if (!c) { console.error("FAIL (wasm_dce_p0_r3):", m); process.exit(1); } };
const icBytes = fs.readFileSync(icpClashP);
assert(WebAssembly.validate(icBytes), "icp_clash.wasm invalid");
const icInst = new WebAssembly.Instance(new WebAssembly.Module(icBytes), {});
assert((icInst.exports.pion_icp_const_X() | 0) === 42, "pion_icp_const_X() mismatch");
assert((icInst.exports.normal() | 0) === 1, "normal() mismatch");
assert((icInst.exports.other() | 0) === 1, "other() mismatch");
console.log("  wasm_dce_p0_r3 (same_unit_icp_const_collision): OK");
' "$DCE_DIR/icp_clash.wasm"

echo "=== Wasm32 runtime ABI v6: tagged slot drop masks stored as -1 - mask ==="
MASK_DIR="$TMP_DIR/abi6_masks"
mkdir -p "$MASK_DIR"
cat > "$MASK_DIR/masks.pion" <<'EOF'
struct One {
  n : Int
  a : String
}

struct Two {
  a : String
  b : String
}

struct Mix {
  a : String
  n : Int
  b : String
  c : String
  m : Int
  d : String
}

fn sum_round(ones : Array[One], twos : Array[Two], mixes : Array[Mix], opts : Array[Option[String]]) -> Int {
  let mut acc = 0
  for o in ones {
    acc = acc + o.a.length() + o.n % 5
  }
  for t in twos {
    acc = acc + t.a.length() + t.b.length()
  }
  for m in mixes {
    acc = acc + m.c.length() + m.d.length() + m.m % 7
  }
  for x in opts {
    let l = match x {
      Some(v) => v.length()
      None => 1
    }
    acc = acc + l
  }
  acc
}

pub fn main(world : World) -> Int {
  let mut acc = 0
  let mut r = 0
  while r < 30 {
    let ones : Array[One] = []
    let twos : Array[Two] = []
    let mixes : Array[Mix] = []
    let opts : Array[Option[String]] = []
    let mut i = 0
    while i < 100 {
      let s = "x" + (r * 100 + i).to_string()
      let o = One::{ n: i, a: s + "o" }
      let t = Two::{ a: s + "a", b: s + "b" }
      mixes.push(Mix::{ a: t.a, n: i, b: t.b, c: s + "c", m: i * 2, d: o.a })
      ones.push(o)
      twos.push(t)
      opts.push(if i % 3 == 0 { Some(s + "s") } else { None })
      i = i + 1
    }
    acc = acc + sum_round(ones, twos, mixes, opts)
    r = r + 1
  }
  io_println(world, "abi6_masks " + acc.to_string())
  0
}
EOF
"$PIONC" build --target wasm32 -o "$MASK_DIR/masks_dev.wasm" "$MASK_DIR/masks.pion"
"$PIONC" build --release --target wasm32 -o "$MASK_DIR/masks_rel.wasm" "$MASK_DIR/masks.pion"
MASK_WANT=""
for mw in "$MASK_DIR/masks_dev.wasm" "$MASK_DIR/masks_rel.wasm"; do
  got=$(node "$PION_WASM_RT" "$mw")
  [ -n "$MASK_WANT" ] || MASK_WANT="$got"
  [ "$got" = "$MASK_WANT" ] || { echo "FAIL: abi6 masks output differs for $mw: $got vs $MASK_WANT" >&2; exit 1; }
done
case "$MASK_WANT" in "abi6_masks "*) ;; *) echo "FAIL: abi6 masks bad output: $MASK_WANT" >&2; exit 1 ;; esac
# JS slow paths of both runtimes free a tagged-mask object through `~drop_fn`, up to slot 30 (mask 0x7fffffff).
node_each_rt '
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const [wasmPath, rtPath] = process.argv.slice(1);
const label = path.basename(rtPath) + "/" + path.basename(wasmPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const lines = [];
const rt = createPionRuntime({ print: (s) => lines.push(s), println: (s) => lines.push(s + "\n") });
const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), rt.imports);
rt.bindExports(instance.exports);
if ((instance.exports.main(0, 0n) | 0) !== 0 || !lines.join("").startsWith("abi6_masks ")) {
  console.error("FAIL (" + label + "): program run failed: " + JSON.stringify(lines.join("")));
  process.exit(1);
}
const P = rt.imports.pion_rt;
const dv = () => new DataView(instance.exports.memory.buffer);
const rcOf = (o) => { const h = Number(o) - 24; const d = dv(); return d.getUint32(h + (d.getUint32(h, true) === 0 ? 8 : 4), true); };
for (const [mask, slots] of [[1, 1], [2, 2], [3, 2], [0b10111, 5], [0x40000001, 31], [0x7fffffff, 31]]) {
  const parent = P.pion_alloc(slots * 8, 4, BigInt(-1 - mask));
  const kids = [];
  for (let b = 0; b < slots; b++) {
    if (((mask >>> b) & 1) === 0) continue;
    const k = P.pion_alloc(8, 4, 0n);
    P.pion_rc_inc(k);
    kids.push(k);
    dv().setBigInt64(Number(parent) + b * 8, BigInt(k), true);
  }
  P.pion_rc_dec(parent);
  for (const k of kids) {
    if (rcOf(k) !== 1) {
      console.error("FAIL (" + label + "): mask 0x" + mask.toString(16) + " did not release a child, rc=" + rcOf(k));
      process.exit(1);
    }
    P.pion_rc_dec(k);
  }
}
console.log("  abi6 JS slow-path masks (" + label + "): OK");
' "$MASK_DIR/masks_dev.wasm" @RT@ -- "$MASK_DIR/masks_rel.wasm" @RT@
# --profile=alloc,rc names tagged-mask drops by their decoded mask (resolveDropSym, raw TYPE lines).
"$PIONC" build --release --target wasm32 --profile=alloc,rc -o "$MASK_DIR/masks_prof.wasm" "$MASK_DIR/masks.pion"
PION_PROF_OUT="$MASK_DIR/prof.raw" node "$PION_WASM_RT" "$MASK_DIR/masks_prof.wasm" > "$MASK_DIR/prof_run.out"
grep -q '^abi6_masks ' "$MASK_DIR/prof_run.out" || { echo "FAIL: profiled abi6 masks run: $(cat "$MASK_DIR/prof_run.out")" >&2; exit 1; }
node --input-type=module -e '
import fs from "node:fs";
const txt = fs.readFileSync(process.argv[1], "utf8");
const syms = [...new Set([...txt.matchAll(/^TYPE [0-9]+ sym:pion_drop_slots_(\S+) /gm)].map((m) => m[1]))];
if (syms.length === 0) { console.error("FAIL: profile names no sym:pion_drop_slots_<mask> type:", txt.split("\n").filter((l) => l.startsWith("TYPE")).join(" | ")); process.exit(1); }
for (const m of syms) {
  const v = Number(m);
  if (!/^[0-9]+$/.test(m) || !(v >= 1 && v <= 0x7fffffff)) { console.error("FAIL: bad decoded drop mask in profile:", m); process.exit(1); }
}
console.log("  abi6 profile drop masks: " + syms.sort((a, b) => a - b).join(","));
' "$MASK_DIR/prof.raw"
echo "  abi6 tagged slot masks: OK"
flush_each_rt
) > "$TMP_DIR/seg7.log" 2>&1 &
SEG_PIDS="$SEG_PIDS $!"

(
EACH_RT_BATCH="$TMP_DIR/erb8"; _ERB_N=0; mkdir -p "$EACH_RT_BATCH"
echo "=== Track P Wave P2: Zero-Import Full Container/String/Map/StrBuf/Sync/SHA256/SIMD Plugin ==="
P2_DIR="$TMP_DIR/wave_p2"
mkdir -p "$P2_DIR"
cat > "$P2_DIR/full_plugin.pion" <<'EOF'
struct FlatPair {
  id : Int64
  name : String
}

extern "C" fn ext_arr_len(a : Ptr) -> Int64 = "pion_arr_len"

pub extern "C" fn p2_test_arrays() -> Int = "p2_test_arrays" {
  // 1. Array[Int] (stride 4) grow past 0->8->16->64, copy, sort (incl. INT32_MIN/MAX), reverse, truncate
  let ai : Array[Int] = []
  ai.push(42)
  ai.push(-2147483648)
  ai.push(2147483647)
  ai.push(0)
  ai.push(-1)
  let mut k = 0
  while k < 30 {
    ai.push(100 - k)
    k = k + 1
  }
  let ai_cp = ai.copy()
  ai_cp.sort()
  ai_cp.reverse()
  ai_cp.truncate(5)
  // Expected top 5 descending: [2147483647, 100, 99, 98, 97]; pop() yields reverse order
  let mut ok = if ai.length() == 35 && ai_cp.length() == 5 { 1 } else { 0 }
  let sb_ai = StringBuilder()
  while ai_cp.length() > 0 {
    match ai_cp.pop() {
      Some(x) => {
        sb_ai.write_string(x.to_string())
        sb_ai.write_string(",")
      }
      None => ()
    }
  }
  if sb_ai.to_string() != "97,98,99,100,2147483647," { ok = 0 }

  // 2. Array[Byte] (stride 1) push + reverse with unsigned >127 values -> [255, 128, 1, 0]
  let ab : Array[Byte] = []
  ab.push(b'\x00')
  ab.push(b'\x01')
  ab.push(b'\x80')
  ab.push(b'\xff')
  ab.reverse()
  if ab.length() != 4 { ok = 0 }
  let sb_ab = StringBuilder()
  while ab.length() > 0 {
    match ab.pop() {
      Some(x) => {
        sb_ab.write_string(x.to_int().to_string())
        sb_ab.write_string(",")
      }
      None => ()
    }
  }
  if sb_ab.to_string() != "0,1,128,255," { ok = 0 }

  // 3. Array[Int64] (stride 8) sort with INT64_MIN/MAX -> [INT64_MIN, -5, 0, INT64_MAX]
  let al : Array[Int64] = []
  al.push(0L)
  al.push(-9223372036854775807L - 1L)
  al.push(9223372036854775807L)
  al.push(-5L)
  al.sort()
  if al.length() != 4 { ok = 0 }
  let sb_al = StringBuilder()
  while al.length() > 0 {
    match al.pop() {
      Some(x) => {
        sb_al.write_string(x.to_string())
        sb_al.write_string(",")
      }
      None => ()
    }
  }
  if sb_al.to_string() != "9223372036854775807,0,-5,-9223372036854775808," { ok = 0 }

  // 4. Flat struct Array with RC String field: push past grow, copy, reverse (stride > 8), truncate
  let fp : Array[FlatPair] = []
  k = 0
  while k < 12 {
    fp.push(FlatPair::{ id: k.to_int64(), name: "item_" + k.to_string() })
    k = k + 1
  }
  let fp_cp = fp.copy()
  fp_cp.reverse()
  fp_cp.truncate(3)
  if fp.length() != 12 || fp_cp.length() != 3 { ok = 0 }
  // Reversed top 3: [11, 10, 9] -> pop() yields 9, 10, 11
  let sb_fp = StringBuilder()
  while fp_cp.length() > 0 {
    match fp_cp.pop() {
      Some(rec) => {
        sb_fp.write_string(rec.id.to_string())
        sb_fp.write_string(":")
        sb_fp.write_string(rec.name)
        sb_fp.write_string(",")
      }
      None => ()
    }
  }
  if sb_fp.to_string() != "9:item_9,10:item_10,11:item_11," { ok = 0 }

  // 5. Array[String] sort & join
  let astr : Array[String] = []
  astr.push("pear")
  astr.push("apple")
  astr.push("banana")
  astr.sort()
  let joined = astr.join("|")
  if joined != "apple|banana|pear" { ok = 0 }
  ok
}

pub extern "C" fn p2_test_maps() -> Int = "p2_test_maps" {
  let m : Map[String, String] = Map([])
  let mut i = 0
  while i < 80 {
    m.set("key_" + i.to_string(), "val_" + i.to_string())
    i = i + 1
  }
  // map_hint hit + overwrite + backward-shift remove + copy + keys + clear
  let mut ok = if m.length() == 80 { 1 } else { 0 }
  match m.get("key_17") {
    Some(v) => if v != "val_17" { ok = 0 }
    None => ok = 0
  }
  m.set("key_17", "updated_17")
  match m.get("key_17") {
    Some(v) => if v != "updated_17" { ok = 0 }
    None => ok = 0
  }
  i = 0
  while i < 40 {
    m.remove("key_" + (i * 2).to_string())
    i = i + 1
  }
  m.remove("nonexistent")
  if m.length() != 40 { ok = 0 }
  if m.contains("key_0") || !m.contains("key_17") { ok = 0 }
  let cp = m.copy()
  if cp.length() != 40 { ok = 0 }
  let ks = cp.keys()
  if ks.length() != 40 { ok = 0 }
  cp.clear()
  if cp.length() != 0 { ok = 0 }
  // Int-keyed map
  let im : Map[Int, Int] = Map([])
  i = 0
  while i < 50 {
    im.set(i, i * 3)
    i = i + 1
  }
  im.remove(10)
  if im.length() != 49 || im.contains(10) { ok = 0 }
  match im.get(11) {
    Some(v) => if v != 33 { ok = 0 }
    None => ok = 0
  }
  ok
}

pub extern "C" fn p2_test_strings_strbuf_bytes() -> Int = "p2_test_strings_strbuf_bytes" {
  let mut ok = 1
  // StringBuilder grow across byte, UTF-8 char (1B/2B/3B/4B + invalid ignored), str, slice, int, self-append
  let sb = StringBuilder()
  sb.write_byte(b'A')
  sb.write_char('\u{00E9}')
  sb.write_char('中')
  sb.write_char('🚀')
  sb.write_string((-9223372036854775807L - 1L).to_string())
  sb.write_string("::")
  sb.write_substring("0123456789abcdef", 2, 10)
  let mut i = 0
  while i < 8 {
    sb.write_string("0123456789")
    i = i + 1
  }
  let s1 = sb.to_string()
  if !s1.starts_with("A\u{00E9}中🚀-9223372036854775808::23456789") { ok = 0 }
  // Self-append sb.write_builder(sb)
  let sb2 = StringBuilder()
  sb2.write_string("abc12345678901234567890")
  sb2.write_builder(sb2)
  if sb2.to_string() != "abc12345678901234567890abc12345678901234567890" { ok = 0 }
  // take_bytes + to_bytes + slice + concat + bytes_from_ptr (incl. null/neg empty parity) + cstr_to_str
  let tb = sb2.take_bytes()
  if tb.length() != 46 || sb2.to_string() != "" { ok = 0 }
  let sl = tb.slice(0, 6)
  let bc = sl.concat("XYZ".to_bytes())
  if bc.to_string() != "abc123XYZ" { ok = 0 }
  let rawp = unsafe { ptr_alloc(16L) }
  unsafe { ptr_write_u8(rawp, 0L, 65) }
  unsafe { ptr_write_u8(rawp, 1L, 66) }
  unsafe { ptr_write_u8(rawp, 2L, 67) }
  unsafe { ptr_write_u8(rawp, 3L, 0) }
  if (unsafe { cstr_to_str(rawp) }) != "ABC" { ok = 0 }
  if (unsafe { bytes_from_ptr(rawp, 3) }).to_string() != "ABC" { ok = 0 }
  if (unsafe { bytes_from_ptr(ptr_null(), 8) }).length() != 0 || (unsafe { bytes_from_ptr(rawp, -3) }).length() != 0 { ok = 0 }
  unsafe { ptr_free(rawp) }

  // String index_of, contains, trim, split (0, 1, >1), replace, to_int64, UInt64::to_string
  let t = " \t\nhello::world::hello\r\n ".trim()
  if t != "hello::world::hello" { ok = 0 }
  if t.index_of("world") != 7 || t.index_of("zzz") != -1 || !t.contains("::") { ok = 0 }
  if t.replace("hello", "hi") != "hi::world::hi" { ok = 0 }
  if "aaa".replace("aa", "b") != "ba" { ok = 0 }
  if "abc".replace("", "X") != "abc" { ok = 0 }
  if "a::b::c".split("::").length() != 3 { ok = 0 }
  if "abc".split("").length() != 3 { ok = 0 }

  match "-9223372036854775808".to_int64() {
    Some(v1) => if v1 != (-9223372036854775807L - 1L) { ok = 0 }
    None => ok = 0
  }
  match "+9223372036854775807".to_int64() {
    Some(v2) => if v2 != 9223372036854775807L { ok = 0 }
    None => ok = 0
  }
  // Strict native-parity whitespace rejection (ASCII space & Unicode NBSP U+00A0)
  if " 42 ".to_int64() is Some(_) { ok = 0 }
  if "\u{00A0}42\u{00A0}".to_int64() is Some(_) { ok = 0 }
  if "  -9223372036854775808\t".to_int64() is Some(_) { ok = 0 }
  if "9223372036854775808".to_int64() is Some(_) { ok = 0 }
  if "-9223372036854775809".to_int64() is Some(_) { ok = 0 }
  if "12a".to_int64() is Some(_) { ok = 0 }
  if "".to_int64() is Some(_) { ok = 0 }
  if "   \t\n".to_int64() is Some(_) { ok = 0 }
  if (0UL).to_string() != "0" || (18446744073709551615UL).to_string() != "18446744073709551615" { ok = 0 }
  ok
}

pub extern "C" fn p2_test_sync_and_sha256() -> Int = "p2_test_sync_and_sha256" {
  let mut ok = 1
  // Mutex + AtomicInt + Channel (ring grow 0->8->16->32 + wraparound + unread RC drop)
  let mu = Mutex::new("alpha")
  let cur = mu.lock()
  if cur != "alpha" { ok = 0 }
  mu.set("beta")
  mu.unlock()
  if mu.lock() != "beta" { ok = 0 }
  mu.unlock()

  let at = AtomicInt::new(100)
  let prev = at.fetch_add(23)
  if prev != 100 || at.load() != 123 { ok = 0 }
  at.store(7)
  if at.load() != 7 { ok = 0 }

  let ch : Channel[String] = Channel::new(4)
  let mut i = 0
  while i < 6 {
    let _ = ch.send("m_" + i.to_string())
    i = i + 1
  }
  // Pop 4 to advance head, then send 18 more so ring wraps AND grows 8->16->32!
  i = 0
  while i < 4 {
    match ch.recv() {
      Some(s) => if s != "m_" + i.to_string() { ok = 0 }
      None => ok = 0
    }
    i = i + 1
  }
  i = 6
  while i < 24 {
    let _ = ch.send("m_" + i.to_string())
    i = i + 1
  }
  match ch.recv() {
    Some(s) => if s != "m_4" { ok = 0 }
    None => ok = 0
  }
  ch.close()
  if ch.send("after_close") { ok = 0 }

  // Pure-Wasm FIPS 180-4 SHA-256 (empty, "abc", 55B, 56B 2-block boundary, 64B)
  if sha256_hex("") != "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" { ok = 0 }
  if sha256_hex("abc") != "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" { ok = 0 }
  if sha256_hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") != "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1" { ok = 0 }
  ok
}

pub extern "C" fn p2_arr_len_ptr() -> Ptr = "p2_arr_len_ptr" {
  unsafe { c_fn_ptr(ext_arr_len) }
}

pub extern "C" fn p2_test_arr_len_indirect() -> Int = "p2_test_arr_len_indirect" {
  if (unsafe { ext_arr_len(ptr_null()) }) == 0L { 1 } else { 0 }
}
EOF

cat > "$P2_DIR/scope_plugin.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let at = AtomicInt::new(0)
  scope(world, fn(s) {
    spawn(s, fn() {
      let _ = at.fetch_add(10)
    })
    let task : () -> Unit = fn() {
      let _ = at.fetch_add(32)
    }
    spawn(s, task)
  })
  at.load()
}
EOF

cat > "$P2_DIR/simd_and_bytes_plugin.pion" <<'EOF'
pub extern "C" fn p2_simd_check() -> Int = "p2_simd_check" {
  let a : Array[Int8] = [(2).to_int8(), (-3).to_int8(), (4).to_int8(), (5).to_int8()]
  let b : Array[Int8] = [(3).to_int8(), (4).to_int8(), (-2).to_int8(), (1).to_int8()]
  // 2*3 + (-3)*4 + 4*(-2) + 5*1 = 6 - 12 - 8 + 5 = -9
  let d = simd_dot_i8(a, 0, b, 0, 4)
  // 2x2 i8 matvec: [[1, 2], [-3, 4]] * [5, -1] * [1.0, 2.0] * 1.0 = [3.0, -38.0]
  let mat : Array[Int8] = [(1).to_int8(), (2).to_int8(), (-3).to_int8(), (4).to_int8()]
  let vec : Array[Int8] = [(5).to_int8(), (-1).to_int8()]
  let sc : Array[Float] = [1.0f, 2.0f]
  let mv_out : Array[Float] = [0.0f, 0.0f]
  simd_matvec_i8_f32(mv_out, 0, mat, 0, vec, 0, sc, 0, 1.0f, 2, 2)
  let fa : Array[Float] = [1.0f, 2.0f, 3.0f, 4.0f]
  let fb : Array[Float] = [2.0f, 3.0f, 4.0f, 5.0f]
  let fdot = simd_dot_f32(fa, 0, fb, 0, 4) // 2+6+12+20 = 40.0
  let fsum : Array[Float] = [0.0f, 0.0f, 0.0f, 0.0f]
  simd_add_f32(fsum, 0, fa, 0, fb, 0, 4) // [3, 5, 7, 9]
  simd_scale_f32(fsum, 0, fsum, 0, 2.0f, 4) // [6, 10, 14, 18]
  // Fused ops 5 & 6 with dst == b aliasing (SPEC §4.2: write dst[i] before reading b[i])
  let md_dst : Array[Float] = [2.0f]
  let md_a : Array[Float] = [3.0f]
  let md_r = simd_mul_dot_f32(md_dst, 0, md_a, 0, md_dst, 0, 1) // dst[0]=6, dot=6*6=36
  let ad_dst : Array[Float] = [2.0f]
  let ad_a : Array[Float] = [3.0f]
  let ad_r = simd_axpy_dot_f32(ad_dst, 0, ad_a, 0, 1.0f, ad_dst, 0, 1) // dst[0]=5, dot=5*5=25
  // Mutable Bytes set + overlap-safe blit + bounds-checked bytes_copy_to_ptr
  let bs = "abcdef".to_bytes()
  bs[0] = b'Z'
  bs.blit_to(bs, 0, 2, 4) // "ZbZbcd"
  let rawp = unsafe { ptr_alloc(16L) }
  unsafe { bytes_copy_to_ptr(bs, 0, rawp, 6) }
  unsafe { ptr_write_u8(rawp, 6L, 0) }
  let copied_ok = unsafe { cstr_to_str(rawp) } == "ZbZbcd"
  unsafe { ptr_free(rawp) }
  if d == -9 && mv_out[0].to_int() == 3 && mv_out[1].to_int() == -38 && fdot.to_int() == 40 && fsum[3].to_int() == 18 && md_r.to_int() == 36 && ad_r.to_int() == 25 && bs.to_string() == "ZbZbcd" && copied_ok { 1 } else { 0 }
}

pub extern "C" fn p2_bytes_copy_oob() -> Int = "p2_bytes_copy_oob" {
  let bs = "abcd".to_bytes()
  let rawp = unsafe { ptr_alloc(16L) }
  unsafe { bytes_copy_to_ptr(bs, 2, rawp, 5) }
  unsafe { ptr_free(rawp) }
  0
}
EOF

cat > "$P2_DIR/safety_plugin.pion" <<'EOF'
pub extern "C" fn sp_alloc(n : Int64) -> Ptr = "sp_alloc" { unsafe { ptr_alloc(n) } }

pub extern "C" fn sp_view_len(v : StrView) -> Int = "sp_view_len" { v.to_string().length() }

pub extern "C" fn sp_copy_to(dst : Ptr, n : Int) -> Int = "sp_copy_to" {
  unsafe { bytes_copy_to_ptr("abcd".to_bytes(), 0, dst, n) }
  1
}

pub extern "C" fn sp_lock_twice(again : Int) -> Int = "sp_lock_twice" {
  let m : Mutex[Int] = Mutex::new(7)
  let a = m.lock()
  if again == 0 { m.unlock() }
  let b = m.lock()
  m.unlock()
  a + b
}

pub extern "C" fn sp_lock_inside(again : Int) -> Int = "sp_lock_inside" {
  let m : Mutex[Int] = Mutex::new(7)
  m.with_lock(fn(v : Int) -> Int {
    if again == 1 { let _ = m.lock() }
    v
  })
}
EOF

cat > "$P2_DIR/shadow_p2.pion" <<'EOF'
pub extern "C" fn my_aload(a : Ptr) -> Int64 = "pion_atomic_load" {
  let _ = a
  999L
}
pub extern "C" fn run_shadow_p2() -> Int = "run_shadow_p2" {
  if AtomicInt::new(1).load() == 999 { 1 } else { 0 }
}
EOF

PION_CACHE_DIR="$P2_DIR/cas_dev" "$PIONC" build --target wasm32 --no-main "$P2_DIR/full_plugin.pion" -o "$P2_DIR/full_plugin_dev.wasm"
PION_CACHE_DIR="$P2_DIR/cas_rel" "$PIONC" build --release --target wasm32 --no-main "$P2_DIR/full_plugin.pion" -o "$P2_DIR/full_plugin_rel.wasm"
PION_CACHE_DIR="$P2_DIR/cas_sc" "$PIONC" build --release --target wasm32 "$P2_DIR/scope_plugin.pion" -o "$P2_DIR/scope_plugin.wasm"
PION_CACHE_DIR="$P2_DIR/cas_simd" "$PIONC" build --release --target wasm32 --no-main "$P2_DIR/simd_and_bytes_plugin.pion" -o "$P2_DIR/simd_and_bytes_plugin.wasm"
PION_CACHE_DIR="$P2_DIR/cas_sf" "$PIONC" build --target wasm32 --no-main "$P2_DIR/safety_plugin.pion" -o "$P2_DIR/safety_dev.wasm"
PION_CACHE_DIR="$P2_DIR/cas_sf" "$PIONC" build --release --target wasm32 --no-main "$P2_DIR/safety_plugin.pion" -o "$P2_DIR/safety_rel.wasm"
PION_CACHE_DIR="$P2_DIR/cas_sh" "$PIONC" build --release --target wasm32 --no-main "$P2_DIR/shadow_p2.pion" -o "$P2_DIR/shadow_p2.wasm"

for wp in "$P2_DIR/full_plugin_dev.wasm" "$P2_DIR/full_plugin_rel.wasm"; do
node -e '
const fs = require("fs");
const [wasmPath] = process.argv.slice(1);
const bytes = fs.readFileSync(wasmPath);
if (!WebAssembly.validate(bytes)) { console.error("FAIL Wave P2: invalid wasm", wasmPath); process.exit(1); }
const mod = new WebAssembly.Module(bytes);
const imps = WebAssembly.Module.imports(mod);
if (imps.length !== 0) {
  console.error("FAIL Wave P2: expected 0 imports for full container/map/strbuf/sync/sha256 plugin, got:", imps);
  process.exit(1);
}
const inst = new WebAssembly.Instance(mod, {});
const exp = inst.exports;
const countLive = () => {
  const dv = new DataView(exp.memory.buffer);
  const ctl = exp.__pion_slab_ctl.value >>> 0;
  const hp = dv.getUint32(ctl + 36, true);
  const hb = dv.getUint32(ctl + 44, true);
  let cur = hb, live = 0;
  while (cur + 8 <= hp) {
    const sz = dv.getUint32(cur, true);
    const magic = dv.getUint32(cur + 4, true);
    if (sz < 16 || cur + sz > hp) { console.error("FAIL Wave P2 heap corrupt", cur, sz, hp); process.exit(1); }
    if (magic === 0x50494f4e) {
      const flags = cur + 24 <= hp ? dv.getUint16(cur + 22, true) : 0;
      if ((flags & 2) === 0) live++;
    }
    cur += sz;
  }
  return live;
};
const baseLive = countLive();
if (exp.p2_test_arrays() !== 1) { console.error("FAIL Wave P2 arrays"); process.exit(1); }
if (countLive() !== baseLive) { console.error("FAIL Wave P2 arrays leak:", countLive(), baseLive); process.exit(1); }
if (exp.p2_test_maps() !== 1) { console.error("FAIL Wave P2 maps"); process.exit(1); }
if (countLive() !== baseLive) { console.error("FAIL Wave P2 maps leak:", countLive(), baseLive); process.exit(1); }
if (exp.p2_test_strings_strbuf_bytes() !== 1) { console.error("FAIL Wave P2 strings/strbuf/bytes"); process.exit(1); }
if (countLive() !== baseLive) { console.error("FAIL Wave P2 strings/strbuf/bytes leak:", countLive(), baseLive); process.exit(1); }
if (exp.p2_test_sync_and_sha256() !== 1) { console.error("FAIL Wave P2 sync/sha256"); process.exit(1); }
if (countLive() !== baseLive) { console.error("FAIL Wave P2 sync/sha256 leak:", countLive(), baseLive); process.exit(1); }
if (exp.p2_test_arr_len_indirect() !== 1 || Number(exp.p2_arr_len_ptr()) <= 0) {
  console.error("FAIL Wave P2 arr_len fn ptr");
  process.exit(1);
}
if (countLive() !== baseLive) { console.error("FAIL Wave P2 arr_len leak:", countLive(), baseLive); process.exit(1); }
console.log("  wave_p2_full_zero_glue (" + wasmPath.split("/").pop() + " imports=0 size=" + bytes.length + "B leaked=0): OK");
' "$wp"
done

node -e '
const fs = require("fs");
const bytes = fs.readFileSync(process.argv[1]);
const mod = new WebAssembly.Module(bytes);
const impNames = WebAssembly.Module.imports(mod).map((x) => x.module + "." + x.name).sort();
const allowed = new Set(["pion_rt.__pion_rt_abi_v6", "pion_rt.pion_world_init"]);
for (const n of impNames) {
  if (!allowed.has(n)) {
    console.error("FAIL Wave P2 scope unexpected import:", impNames);
    process.exit(1);
  }
}
const inst = new WebAssembly.Instance(mod, impNames.length ? {
  pion_rt: {
    __pion_rt_abi_v6: () => {},
    pion_world_init: () => 0n,
  },
} : {});
if (inst.exports.main(0, 0n) !== 42) { console.error("FAIL Wave P2 scope result"); process.exit(1); }
console.log("  wave_p2_scope_spawn (inline+closure-var imports=[" + impNames.join(",") + "]): OK");
' "$P2_DIR/scope_plugin.wasm"

node -e '
const fs = require("fs");
const bytes = fs.readFileSync(process.argv[1]);
const mod = new WebAssembly.Module(bytes);
const impNames = WebAssembly.Module.imports(mod).map((x) => x.module + "." + x.name).sort();
const allowed = new Set(["pion_rt.__pion_rt_abi_v6", "pion_rt.pion_panic", "pion_rt.pion_panic_oob"]);
for (const n of impNames) {
  if (!allowed.has(n)) {
    console.error("FAIL Wave P2 simd/bytes unexpected import:", impNames);
    process.exit(1);
  }
}
const inst = new WebAssembly.Instance(mod, {
  pion_rt: {
    __pion_rt_abi_v6: () => {},
    pion_panic: () => { throw new Error("panic"); },
    pion_panic_oob: () => { throw new Error("oob"); },
  },
});
if (inst.exports.p2_simd_check() !== 1) { console.error("FAIL Wave P2 simd/bytes check"); process.exit(1); }
let oobCaught = false;
try { inst.exports.p2_bytes_copy_oob(); } catch (e) { oobCaught = String(e).includes("oob"); }
if (!oobCaught) { console.error("FAIL Wave P2 bytes_copy_to_ptr OOB did not call pion_panic_oob"); process.exit(1); }
console.log("  wave_p2_simd_bytes (imports=[" + impNames.join(",") + "] no-js-rt oob=ok): OK");
' "$P2_DIR/simd_and_bytes_plugin.wasm"

# The runtime functions compiled into the module itself (no host runtime is linked).
node -e '
const fs = require("fs");
for (const path of process.argv.slice(1)) {
  const mod = new WebAssembly.Module(fs.readFileSync(path));
  const fail = (what) => { console.error("FAIL Wave P2 safety (" + path.split("/").pop() + "): " + what); process.exit(1); };
  const own = WebAssembly.Module.imports(mod).filter((x) => !/^(__pion_rt_abi_v6|pion_panic|pion_panic_oob)$/.test(x.name));
  if (own.length) fail("unexpected imports " + JSON.stringify(own));
  const exp = new WebAssembly.Instance(mod, { pion_rt: {
    __pion_rt_abi_v6() {}, pion_panic() { throw new Error("panic"); }, pion_panic_oob() { throw new Error("oob"); },
  } }).exports;
  const dv = () => new DataView(exp.memory.buffer);
  const traps = (f, what) => { try { f(); } catch { return; } fail(what + " did not trap"); };
  // A view of a null pointer: the String made from it is empty, not 5 bytes of old heap.
  const v = Number(exp.sp_alloc(64n)) + 24;
  const view = (ptr, len) => {
    dv().setUint32(v - 16, 1, true);
    dv().setUint16(v - 10, 3, true); // frozen and immortal: RC leaves it alone
    dv().setBigInt64(v + 8, ptr, true);
    dv().setBigInt64(v + 16, len, true);
    return BigInt(v);
  };
  if (exp.sp_view_len(view(BigInt(v), 5n)) !== 5) fail("view of 5 bytes");
  for (const len of [5n, 1n, 0n, -1n]) if (exp.sp_view_len(view(0n, len)) !== 0) fail("null view of len " + len + " is not empty");
  // dst is a 32-bit address other than 0.
  const d = Number(exp.sp_alloc(16n));
  if (exp.sp_copy_to(BigInt(d), 4) !== 1 || dv().getUint32(d, true) !== 0x64636261) fail("copy to dst");
  const low = dv().getUint32(0, true), at = dv().getUint32(d, true);
  for (const bad of [0n, 1n << 32n, (1n << 32n) + BigInt(d), -(1n << 32n), -4n]) traps(() => exp.sp_copy_to(bad, 4), "copy to dst=" + bad);
  if (dv().getUint32(0, true) !== low || dv().getUint32(d, true) !== at) fail("a rejected copy wrote to memory");
  exp.sp_copy_to(0n, 0);
  // A held mutex cannot be locked again.
  if (exp.sp_lock_twice(0) !== 14 || exp.sp_lock_inside(0) !== 7) fail("lock in turn");
  traps(() => exp.sp_lock_twice(1), "lock() of a held mutex");
  traps(() => exp.sp_lock_inside(1), "lock() inside with_lock");
}
console.log("  wave_p2_safety (null view, dst address, mutex reentry; dev + release, no-js-rt): OK");
' "$P2_DIR/safety_dev.wasm" "$P2_DIR/safety_rel.wasm"

node -e '
const fs = require("fs");
const bytes = fs.readFileSync(process.argv[1]);
const mod = new WebAssembly.Module(bytes);
if (WebAssembly.Module.imports(mod).length !== 0) { console.error("FAIL Wave P2 shadow imports"); process.exit(1); }
const inst = new WebAssembly.Instance(mod, {});
if (inst.exports.run_shadow_p2() !== 1) { console.error("FAIL Wave P2 shadow result"); process.exit(1); }
console.log("  wave_p2_user_shadow (imports=0 custom pion_atomic_load): OK");
' "$P2_DIR/shadow_p2.wasm"

# Wave P2 R2 regressions:
# 1. Address-taken-only Group-A helpers (pion_str_split / pion_strbuf_push_byte / pion_strbuf_push_str)
#    under normal, --profile=rc, and --profile=alloc must produce valid Wasm and non-zero callable slots.
cat > "$P2_DIR/fnptr_prof.pion" <<'EOF'
extern "C" fn ext_split(s : Ptr, sep : Ptr) -> Ptr = "pion_str_split"
extern "C" fn ext_sb_byte(sb : Ptr, b : Int) -> Unit = "pion_strbuf_push_byte"
extern "C" fn ext_sb_str(sb : Ptr, s : Ptr) -> Unit = "pion_strbuf_push_str"

pub extern "C" fn get_split_fp() -> Ptr = "get_split_fp" { unsafe { c_fn_ptr(ext_split) } }
pub extern "C" fn get_sbb_fp() -> Ptr = "get_sbb_fp" { unsafe { c_fn_ptr(ext_sb_byte) } }
pub extern "C" fn get_sbs_fp() -> Ptr = "get_sbs_fp" { unsafe { c_fn_ptr(ext_sb_str) } }
EOF

PION_CACHE_DIR="$P2_DIR/cas_fp0" "$PIONC" build --release --target wasm32 --no-main "$P2_DIR/fnptr_prof.pion" -o "$P2_DIR/fnptr_norm.wasm"
PION_CACHE_DIR="$P2_DIR/cas_fp1" "$PIONC" build --target wasm32 --no-main --profile=rc "$P2_DIR/fnptr_prof.pion" -o "$P2_DIR/fnptr_rc.wasm"
PION_CACHE_DIR="$P2_DIR/cas_fp2" "$PIONC" build --target wasm32 --no-main --profile=alloc "$P2_DIR/fnptr_prof.pion" -o "$P2_DIR/fnptr_alloc.wasm"

node --input-type=module -e '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
const [normP, rcP, allocP, rtPath] = process.argv.slice(1);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
// Helper: place an immortal PionString in high scratch memory (far above heap_ptr) and return payload ptr
function writeImmortalStr(mem, base, text) {
  const enc = new TextEncoder().encode(text);
  const dv = new DataView(mem.buffer);
  const u8 = new Uint8Array(mem.buffer);
  // 24B PionHeader: owner_tid=0, local_rc=1, shared_rc=0, tag=1(STRING), flags=2(IMMORTAL), drop=0
  dv.setUint32(base + 0, 0, true);
  dv.setUint32(base + 4, 1, true);
  dv.setUint32(base + 8, 0, true);
  dv.setUint16(base + 12, 1, true);
  dv.setUint16(base + 14, 2, true);
  dv.setBigUint64(base + 16, 0n, true);
  const payload = base + 24;
  dv.setBigInt64(payload, BigInt(enc.length), true);
  u8.set(enc, payload + 8);
  u8[payload + 8 + enc.length] = 0;
  return BigInt(payload);
}
// Normal mode: 0 imports, all 3 fn ptrs non-zero AND invoking split slow path returns 2 parts!
{
  const b = fs.readFileSync(normP);
  if (!WebAssembly.validate(b)) { console.error("FAIL fnptr_norm invalid"); process.exit(1); }
  const mod = new WebAssembly.Module(b);
  if (WebAssembly.Module.imports(mod).length !== 0) { console.error("FAIL fnptr_norm imports:", WebAssembly.Module.imports(mod)); process.exit(1); }
  const inst = new WebAssembly.Instance(mod, {});
  const spIdx = Number(inst.exports.get_split_fp()), sbIdx = Number(inst.exports.get_sbb_fp()), ssIdx = Number(inst.exports.get_sbs_fp());
  if (spIdx <= 0 || sbIdx <= 0 || ssIdx <= 0) { console.error("FAIL fnptr_norm zero slot:", spIdx, sbIdx, ssIdx); process.exit(1); }
  const tbl = inst.exports.__indirect_function_table;
  const hi = inst.exports.memory.buffer.byteLength - 256;
  const s1 = writeImmortalStr(inst.exports.memory, hi, "a::b");
  const sep = writeImmortalStr(inst.exports.memory, hi + 64, "::");
  const arr = tbl.get(spIdx)(s1, sep);
  const dv = new DataView(inst.exports.memory.buffer);
  const arrLen = dv.getBigInt64(Number(arr), true);
  if (arrLen !== 2n) { console.error("FAIL fnptr_norm indirect split len:", arrLen); process.exit(1); }
}
// --profile=rc & --profile=alloc: valid Wasm, instantiates with JS rt, non-zero callable fn ptrs
for (const [lbl, wp] of [["rc", rcP], ["alloc", allocP]]) {
  const b = fs.readFileSync(wp);
  if (!WebAssembly.validate(b)) { console.error("FAIL fnptr_" + lbl + " invalid"); process.exit(1); }
  const rt = createPionRuntime({});
  const { instance } = await WebAssembly.instantiate(b, rt.imports);
  rt.bindExports(instance.exports);
  const spIdx = Number(instance.exports.get_split_fp());
  const sbIdx = Number(instance.exports.get_sbb_fp());
  const ssIdx = Number(instance.exports.get_sbs_fp());
  if (spIdx <= 0 || sbIdx <= 0 || ssIdx <= 0) { console.error("FAIL fnptr_" + lbl + " zero slot:", spIdx, sbIdx, ssIdx); process.exit(1); }
  const tbl = instance.exports.__indirect_function_table;
  const hi = instance.exports.memory.buffer.byteLength - 256;
  const s1 = writeImmortalStr(instance.exports.memory, hi, "a::b");
  const sep = writeImmortalStr(instance.exports.memory, hi + 64, "::");
  const arr = tbl.get(spIdx)(s1, sep);
  const dv = new DataView(instance.exports.memory.buffer);
  if (dv.getBigInt64(Number(arr), true) !== 2n) { console.error("FAIL fnptr_" + lbl + " indirect split len"); process.exit(1); }
  const sb = rt.imports.pion_rt.pion_strbuf_new(0n);
  tbl.get(sbIdx)(sb, 65);
  tbl.get(ssIdx)(sb, sep);
  const sbStr = rt.imports.pion_rt.pion_strbuf_to_str(sb);
  const dv2 = new DataView(instance.exports.memory.buffer);
  if (dv2.getBigInt64(Number(sbStr), true) !== 3n) { console.error("FAIL fnptr_" + lbl + " indirect strbuf len"); process.exit(1); }
}
console.log("  wave_p2_fnptr_group_a (normal imports=0 + --profile=rc + --profile=alloc + indirect invoke): OK");
' "$P2_DIR/fnptr_norm.wasm" "$P2_DIR/fnptr_rc.wasm" "$P2_DIR/fnptr_alloc.wasm" "$PION_WASM_RT"

# 2. Native vs normal Wasm vs --profile=alloc Wasm (Node & Web) parity on fused SIMD dst==b & to_int64 whitespace/BOM/VT/FF
cat > "$P2_DIR/p2_parity.pion" <<'EOF'
fn parse_or(s : String, fallback : Int) -> Int {
  match s.to_int64() { Some(v) => v.to_int(), None => fallback }
}
pub fn main(world : World) -> Int {
  let d1 : Array[Float] = [2.0f]
  let a1 : Array[Float] = [3.0f]
  let r1 = simd_mul_dot_f32(d1, 0, a1, 0, d1, 0, 1).to_int()
  let d2 : Array[Float] = [2.0f]
  let a2 : Array[Float] = [3.0f]
  let r2 = simd_axpy_dot_f32(d2, 0, a2, 0, 1.0f, d2, 0, 1).to_int()
  let p_ok = parse_or("-42", 99)
  let p_z = parse_or("0000000000000000000000000000000000042", 99)
  let p_sp = parse_or(" 42 ", -1)
  let p_nb = parse_or("\u{00A0}42\u{00A0}", -2)
  let p_vt = parse_or("\u{000B}42", -3)
  let p_ff = parse_or("\u{000C}42", -4)
  let p_bom = parse_or("\u{FEFF}42", -5)
  let p_nl = parse_or("42\n", -6)
  io_println(world, r1.to_string() + ":" + r2.to_string() + ":" + p_ok.to_string() + ":" + p_z.to_string() + ":" + p_sp.to_string() + ":" + p_nb.to_string() + ":" + p_vt.to_string() + ":" + p_ff.to_string() + ":" + p_bom.to_string() + ":" + p_nl.to_string())
  0
}
EOF
PION_CACHE_DIR="$P2_DIR/cas_par_n" "$PIONC" build "$P2_DIR/p2_parity.pion" -o "$P2_DIR/p2_parity_nat"
PION_CACHE_DIR="$P2_DIR/cas_par_w" "$PIONC" build --release --target wasm32 "$P2_DIR/p2_parity.pion" -o "$P2_DIR/p2_parity_wasm.wasm"
PION_CACHE_DIR="$P2_DIR/cas_par_p" "$PIONC" build --target wasm32 --profile=alloc "$P2_DIR/p2_parity.pion" -o "$P2_DIR/p2_parity_prof.wasm"
NAT_PAR=$("$P2_DIR/p2_parity_nat")
if [ "$NAT_PAR" != "36:25:-42:42:-1:-2:-3:-4:-5:-6" ]; then
  echo "FAIL Wave P2 native parity: got '$NAT_PAR'" >&2
  exit 1
fi
node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
const [wp, rtp, want] = process.argv.slice(1);
const { createPionRuntime } = await import(pathToFileURL(rtp).href);
const out = [];
const rt = createPionRuntime({ print: (s) => out.push(s), println: (s) => out.push(s) });
const { instance } = await WebAssembly.instantiate(fs.readFileSync(wp), rt.imports);
rt.bindExports(instance.exports);
instance.exports.main(0, 0n);
const got = out.join("").trim();
if (got !== want) {
  console.error("FAIL Wave P2 parity (" + wp + " / " + rtp + "): got " + JSON.stringify(got) + " want " + JSON.stringify(want));
  process.exit(1);
}
' "$P2_DIR/p2_parity_wasm.wasm" @RT@ "$NAT_PAR" -- "$P2_DIR/p2_parity_prof.wasm" @RT@ "$NAT_PAR"
echo "  wave_p2_simd_and_parse_int_parity (native == wasm == prof-alloc Node+Web = $NAT_PAR): OK"

# 3. Full public Wave P2 template c_fn_ptr matrix under normal, --profile=cpu, --profile=rc, --profile=alloc
node -e '
const fs = require("fs");
const tmpl = fs.readFileSync(process.argv[1], "utf8");
const re = /#\|function (?:([wlsd]) )?\$(pion_[a-z_0-9]+)\(([^)]*)\)/g;
const tyMap = { w: "Int", l: "Int64", s: "Float", d: "Double", "": "Unit" };
const defs = [];
const expectedFps = [];
let m;
while ((m = re.exec(tmpl)) !== null) {
  const ret = tyMap[m[1] || ""];
  const name = m[2];
  if (
    name === "pion_alloc" ||
    name === "pion_alloc_uninit" ||
    name === "pion_str_from_cstr" ||
    name === "pion_destroy_obj" ||
    name === "pion_enter_mt" ||
    name === "pion_once_call" ||
    name === "pion_sleep_ms" ||
    name === "pion_fs_mmap_ro" ||
    name === "pion_fs_write_atomic_bytes" ||
    name === "pion_clock_monotonic_us" ||
    /^(?:pion_world_|pion_tcp_|pion_poll_|pion_rc_|pion_tl_|pion_scope_|pion_spawn|pion_mutex_|pion_chan_)/.test(name)
  ) {
    continue;
  }
  const args = m[3].split(",").map((s) => s.trim()).filter(Boolean).map((a, i) => "p" + i + " : " + tyMap[a[0]]).join(", ");
  defs.push(`extern "C" fn ext_${name}(${args}) -> ${ret} = "${name}"`);
  defs.push(`pub extern "C" fn fp_${name}() -> Ptr = "fp_${name}" { unsafe { c_fn_ptr(ext_${name}) } }`);
  expectedFps.push(`fp_${name}`);
}
if (expectedFps.length === 0) { console.error("FAIL expected non-empty Wave P2 template list"); process.exit(1); }
fs.writeFileSync(process.argv[2], defs.join("\n") + "\n");
fs.writeFileSync(process.argv[3], JSON.stringify(expectedFps) + "\n");
' "$ROOT_DIR/compiler/src/core/wasm_rt_ssa.pion" "$P2_DIR/p2_all_fp.pion" "$P2_DIR/p2_expected_fps.json"

PION_CACHE_DIR="$P2_DIR/cas_af0" "$PIONC" build --release --target wasm32 --no-main "$P2_DIR/p2_all_fp.pion" -o "$P2_DIR/p2_all_fp_norm.wasm"
PION_CACHE_DIR="$P2_DIR/cas_af1" "$PIONC" build --target wasm32 --no-main --profile=cpu "$P2_DIR/p2_all_fp.pion" -o "$P2_DIR/p2_all_fp_cpu.wasm"
PION_CACHE_DIR="$P2_DIR/cas_af2" "$PIONC" build --target wasm32 --no-main --profile=rc "$P2_DIR/p2_all_fp.pion" -o "$P2_DIR/p2_all_fp_rc.wasm"
PION_CACHE_DIR="$P2_DIR/cas_af3" "$PIONC" build --target wasm32 --no-main --profile=alloc "$P2_DIR/p2_all_fp.pion" -o "$P2_DIR/p2_all_fp_alloc.wasm"
PION_CACHE_DIR="$P2_DIR/cas_af4" "$PIONC" build --target wasm32 --no-main --profile=alloc,rc "$P2_DIR/p2_all_fp.pion" -o "$P2_DIR/p2_all_fp_ar.wasm"

node_each_rt '
import fs from "node:fs";
import { pathToFileURL } from "node:url";
const [normP, cpuP, rcP, allocP, arP, rtPath, expectedPath] = process.argv.slice(1);
const rtName = rtPath.split("/").pop();
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const wantAbc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
const expectedFps = JSON.parse(fs.readFileSync(expectedPath, "utf8")).slice().sort();
const expectedSet = new Set(expectedFps);
for (const [lbl, wp] of [["norm", normP], ["cpu", cpuP], ["rc", rcP], ["alloc", allocP], ["alloc+rc", arP]]) {
  const b = fs.readFileSync(wp);
  if (!WebAssembly.validate(b)) { console.error("FAIL p2_all_fp_" + lbl + " (" + rtName + ") invalid wasm"); process.exit(1); }
  const rt = createPionRuntime({});
  const { instance } = await WebAssembly.instantiate(b, rt.imports);
  rt.bindExports(instance.exports);
  const actualFps = Object.keys(instance.exports).filter((k) => k.startsWith("fp_")).sort();
  const actualSet = new Set(actualFps);
  const missing = expectedFps.filter((k) => !actualSet.has(k));
  const extra = actualFps.filter((k) => !expectedSet.has(k));
  if (missing.length > 0 || extra.length > 0) {
    console.error("FAIL p2_all_fp_" + lbl + " (" + rtName + ") export set mismatch:", { missing, extra });
    process.exit(1);
  }
  for (const k of expectedFps) {
    if (!(Number(instance.exports[k]()) > 0)) {
      console.error("FAIL p2_all_fp_" + lbl + " (" + rtName + "): export " + k + " returned non-positive table index");
      process.exit(1);
    }
  }
  const tbl = instance.exports.__indirect_function_table;
  const arrLenFn = tbl.get(Number(instance.exports.fp_pion_arr_len()));
  const atomNewFn = tbl.get(Number(instance.exports.fp_pion_atomic_new()));
  const atomLoadFn = tbl.get(Number(instance.exports.fp_pion_atomic_load()));
  const shaFn = tbl.get(Number(instance.exports.fp_pion_sha256_hex()));
  if (arrLenFn(0n) !== 0n) { console.error("FAIL p2_all_fp_" + lbl + " (" + rtName + ") arr_len(0)"); process.exit(1); }
  const at = atomNewFn(81n);
  if (atomLoadFn(at) !== 81n) { console.error("FAIL p2_all_fp_" + lbl + " (" + rtName + ") atomic_load"); process.exit(1); }
  const hi = instance.exports.memory.buffer.byteLength - 128;
  const dv = new DataView(instance.exports.memory.buffer);
  const u8 = new Uint8Array(instance.exports.memory.buffer);
  dv.setUint32(hi + 0, 0, true); dv.setUint32(hi + 4, 1, true); dv.setUint32(hi + 8, 0, true);
  dv.setUint16(hi + 12, 1, true); dv.setUint16(hi + 14, 2, true); dv.setBigUint64(hi + 16, 0n, true);
  dv.setBigInt64(hi + 24, 3n, true);
  u8[hi + 32] = 97; u8[hi + 33] = 98; u8[hi + 34] = 99; u8[hi + 35] = 0;
  const dig = Number(shaFn(BigInt(hi + 24)));
  const dv2 = new DataView(instance.exports.memory.buffer);
  const u8_2 = new Uint8Array(instance.exports.memory.buffer);
  const digLen = Number(dv2.getBigInt64(dig, true));
  const digHex = Buffer.from(u8_2.subarray(dig + 8, dig + 8 + digLen)).toString("utf8");
  if (digHex !== wantAbc) { console.error("FAIL p2_all_fp_" + lbl + " (" + rtName + ") sha256(abc)=", digHex); process.exit(1); }
}
console.log("  wave_p2_all_template_fnptrs (" + rtName + " norm/cpu/rc/alloc/alloc+rc " + expectedFps.length + "/" + expectedFps.length + " exact + sha256(abc)): OK");
' "$P2_DIR/p2_all_fp_norm.wasm" "$P2_DIR/p2_all_fp_cpu.wasm" "$P2_DIR/p2_all_fp_rc.wasm" "$P2_DIR/p2_all_fp_alloc.wasm" "$P2_DIR/p2_all_fp_ar.wasm" @RT@ "$P2_DIR/p2_expected_fps.json"

# =============================================================================
# Wave P3: Wasm32 Plugin ABI (--wasm-plugin, --wasm-trap-panic, #wasm_import,
#          --no-main / --entry-symbol pass-through, multi-pkg .pionstub, CAS)
# =============================================================================
echo "  [Wave P3] Wasm32 Plugin ABI, --wasm-trap-panic, #wasm_import & CAS matrix..."
P3_DIR="$TMP_DIR/wave_p3"
mkdir -p "$P3_DIR/ws/hostlib/src" "$P3_DIR/ws/plugin/src"

# Static closure slots may share a function body, never an object address.
cat > "$P3_DIR/compact.pion" <<'PION'
fn named(x : Int) -> Int { x + 12 }

pub extern "C" fn compact_probe(x : Int) -> Int {
  let fs : Array[(Int) -> Int] = [
    fn(v : Int) -> Int { v },
    fn(v : Int) -> Int { v },
    fn(v : Int) -> Int { v + 2 },
    fn(v : Int) -> Int { v + 3 },
    fn(v : Int) -> Int { v + 4 },
    fn(v : Int) -> Int { v + 5 },
    fn(v : Int) -> Int { v + 6 },
    fn(v : Int) -> Int { v + 7 },
    fn(v : Int) -> Int { v + 8 },
    fn(v : Int) -> Int { v + 9 },
    fn(v : Int) -> Int { v + 10 },
    fn(v : Int) -> Int { v + 11 },
    named, named,
    fn(v : Int) -> Int { v + 12 },
    fn(v : Int) -> Int { v + 13 },
    fn(v : Int) -> Int { v + 14 },
    fn(v : Int) -> Int { v + 15 },
    fn(v : Int) -> Int { v + 16 },
    fn(v : Int) -> Int { v + 17 },
    fn(v : Int) -> Int { v + 18 },
    fn(v : Int) -> Int { v + 19 },
  ]
  if physical_equal(fs[0], fs[1]) || !physical_equal(fs[0], fs[0]) ||
    !physical_equal(fs[12], fs[13]) {
    return -1
  }
  let mut sum = 0
  for f in fs {
    sum = sum + f(x)
  }
  sum
}
PION
"$PIONC" build --target wasm32 --wasm-plugin --no-main --wasm-names \
  "$P3_DIR/compact.pion" -o "$P3_DIR/compact.wasm"
node - "$P3_DIR/compact.wasm" <<'JS'
const assert = require("node:assert/strict");
const mod = new WebAssembly.Module(require("fs").readFileSync(process.argv[2]));
assert.equal(WebAssembly.Module.imports(mod).length, 0);
assert.equal(WebAssembly.Module.customSections(mod, "name").length, 1);
const { compact_probe, memory } = new WebAssembly.Instance(mod, {}).exports;
// All 20 static headers are already fully restored before the first call.
const words = new BigUint64Array(memory.buffer);
let headers = 0;
for (let i = 0; i + 3 < words.length; i++) {
  if (words[i + 1] !== 0x0003000600000001n) continue;
  assert.equal(words[i], 0n);
  assert.equal(words[i + 2], 0n);
  assert.ok(words[i + 3] > 0n && words[i + 3] <= 65535n);
  headers++;
}
assert.equal(headers, 20);
assert.equal(compact_probe(0), 213);
assert.equal(compact_probe(7), 367);
JS

# 1. CLI fail-closed checks
if "$PIONC" build --wasm-plugin "$P2_DIR/p2_all_fp.pion" -o "$P3_DIR/bad_nat.out" >/dev/null 2>&1; then
  echo "FAIL: --wasm-plugin without --target wasm32 must fail" >&2
  exit 1
fi
if "$PIONC" build --wasm-trap-panic "$P2_DIR/p2_all_fp.pion" -o "$P3_DIR/bad_nat2.out" >/dev/null 2>&1; then
  echo "FAIL: --wasm-trap-panic without --target wasm32 must fail" >&2
  exit 1
fi
if "$PIONC" build --target wasm32 --wasm-plugin --entry-symbol custom_main "$P2_DIR/p2_all_fp.pion" -o "$P3_DIR/bad_entry.wasm" >/dev/null 2>&1; then
  echo "FAIL: --wasm-plugin + --entry-symbol must fail" >&2
  exit 1
fi

# 2. Multi-package workspace with cross-package #wasm_import (.pionstub), runtime consts,
#    --wasm-plugin (zero pion_rt imports), pion_plugin_alloc/free host<->plugin interop,
#    debug_assert true/false, panic/OOB/Bytes::new(-1) traps, post-trap re-entry, c_fn_ptr
cat > "$P3_DIR/ws/pion.toml" <<'EOF'
[workspace]
members = ["hostlib", "plugin"]
EOF

cat > "$P3_DIR/ws/hostlib/pion.toml" <<'EOF'
[package]
name = "hostlib"
version = "0.1.0"
EOF

cat > "$P3_DIR/ws/hostlib/src/lib.pion" <<'EOF'
#wasm_import("host", "log_u32")
pub extern "C" fn host_log(v : Int) -> Unit = "c_host_log"

#wasm_import("env")
pub extern "C" fn env_mul(a : Int, b : Int) -> Int

#wasm_import("host", "cb_bonus")
pub extern "C" fn host_cb_bonus(x : Int) -> Int

#wasm_import("host", "sin")
pub extern "C" fn host_custom_sin(x : Double) -> Double = "sin"

pub let DEP_TAG : String = "dep-" + (20 + 22).to_string()

pub fn dep_cb_ptr() -> Ptr {
  unsafe { c_fn_ptr(host_cb_bonus) }
}

pub fn dep_format_and_log(s : String) -> String {
  unsafe { host_log(s.length()) }
  DEP_TAG + ":" + s
}
EOF

cat > "$P3_DIR/ws/plugin/pion.toml" <<'EOF'
[package]
name = "plugin"
version = "0.1.0"

[dependencies]
hostlib = { path = "../hostlib" }
EOF

cat > "$P3_DIR/ws/plugin/src/main.pion" <<'EOF'
import "hostlib"

let PLUGIN_PREFIX : String = hostlib::DEP_TAG + "/p3:"

pub fn main() -> Int {
  0
}

// Host allocates input via pion_plugin_alloc(len), writes UTF-8 bytes, calls transform(ptr, len).
// Plugin reads via bytes_from_ptr, transforms with containers/SHA-256/custom host imports,
// writes [u32 len][utf8 bytes] into a ptr_alloc buffer, frees input via ptr_free, and returns ptr.
pub extern "C" fn transform(in_ptr : Ptr, in_len : Int) -> Ptr = "transform" {
  debug_assert(in_len >= 0, "in_len must be non-negative")
  let raw = unsafe { bytes_from_ptr(in_ptr, in_len) }
  unsafe { ptr_free(in_ptr) }
  let s = raw.to_string()
  let formatted = hostlib::dep_format_and_log(s)
  let digest = sha256_hex(PLUGIN_PREFIX + formatted)
  let out_str = PLUGIN_PREFIX + formatted + "#" + digest.slice(0, 8)
  let out_bytes = out_str.to_bytes()
  let n = out_bytes.length()
  let out_ptr = unsafe { ptr_alloc((4 + n).to_int64()) }
  unsafe { ptr_write_i32(out_ptr, 0L, n) }
  unsafe { bytes_copy_to_ptr(out_bytes, 0, ptr_offset(out_ptr, 4L), n) }
  out_ptr
}

pub extern "C" fn test_env_and_sin(a : Int, b : Int, x : Double) -> Int = "test_env_and_sin" {
  let m = unsafe { hostlib::env_mul(a, b) }
  let s = unsafe { hostlib::host_custom_sin(x) }
  m + s.to_int()
}

pub extern "C" fn get_host_cb_fp() -> Ptr = "get_host_cb_fp" {
  hostlib::dep_cb_ptr()
}

pub extern "C" fn trigger_oob(idx : Int) -> Int = "trigger_oob" {
  let arr : Array[Int] = [11, 22, 33]
  arr[idx]
}

pub extern "C" fn trigger_oob_write(idx : Int) -> Int = "trigger_oob_write" {
  let arr : Array[String] = ["a", "b"]
  arr[idx] = "z"
  arr.length()
}

pub extern "C" fn trigger_panic() -> Int = "trigger_panic" {
  panic("explicit trap")
  0
}

pub extern "C" fn trigger_debug_assert(ok : Int) -> Int = "trigger_debug_assert" {
  debug_assert(ok != 0, "debug_assert trap")
  77
}

pub extern "C" fn trigger_bad_bytes(n : Int) -> Int = "trigger_bad_bytes" {
  let b = Bytes::new(n)
  b.length()
}
EOF

# Verify pionc fmt --check preserves #wasm_import cleanly
"$PIONC" fmt --check "$P3_DIR/ws/hostlib/src/lib.pion" "$P3_DIR/ws/plugin/src/main.pion"

# Build workspace in shared CAS across: (a) --wasm-plugin dev, (b) --wasm-plugin release,
# (c) default (with main + pion_rt imports), (d) --no-main (no main, still pion_rt panics),
# (e) --entry-symbol custom_main, (f) --wasm-plugin --profile=alloc
P3_CAS="$P3_DIR/shared_cas"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 --wasm-plugin -p plugin "$P3_DIR/ws" -o "$P3_DIR/ws_plugin_dev.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin -p plugin "$P3_DIR/ws" -o "$P3_DIR/ws_plugin_rel.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 -p plugin "$P3_DIR/ws" -o "$P3_DIR/ws_default.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --no-main -p plugin "$P3_DIR/ws" -o "$P3_DIR/ws_nomain.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --entry-symbol custom_main -p plugin "$P3_DIR/ws" -o "$P3_DIR/ws_entry.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin --profile=alloc -p plugin "$P3_DIR/ws" -o "$P3_DIR/ws_plugin_prof.wasm"

# Single-file CAS isolation test (same source, toggling default / --no-main / --wasm-trap-panic / --wasm-plugin)
cat > "$P3_DIR/sf_plugin.pion" <<'EOF'
pub fn main() -> Int { 0 }
pub extern "C" fn idx_at(i : Int) -> Int = "idx_at" {
  let xs : Array[Int] = [5, 6, 7]
  if i == -99 { panic("sf_panic") }
  xs[i]
}
EOF
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 "$P3_DIR/sf_plugin.pion" -o "$P3_DIR/sf_default.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --no-main "$P3_DIR/sf_plugin.pion" -o "$P3_DIR/sf_nomain.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-trap-panic "$P3_DIR/sf_plugin.pion" -o "$P3_DIR/sf_trap.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --no-main --wasm-trap-panic "$P3_DIR/sf_plugin.pion" -o "$P3_DIR/sf_nomain_trap.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin "$P3_DIR/sf_plugin.pion" -o "$P3_DIR/sf_plugin.wasm"

# User override of pion_plugin_alloc/pion_plugin_free must compile cleanly with no duplicate exports
cat > "$P3_DIR/user_override.pion" <<'EOF'
pub extern "C" fn pion_plugin_alloc(n : Int) -> Int = "pion_plugin_alloc" { n + 1000 }
pub extern "C" fn pion_plugin_free(p : Int) -> Unit = "pion_plugin_free" { let _ = p; () }
EOF
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin "$P3_DIR/user_override.pion" -o "$P3_DIR/user_override.wasm"

# R2 regression 1 (P1-1): explicit #wasm_import binding on pion_ptr_alloc/pion_ptr_free must be honored by BOTH pion_plugin_alloc/free and direct user calls in dev & release
cat > "$P3_DIR/custom_alloc_bind.pion" <<'EOF'
#wasm_import("host", "my_alloc")
extern "C" fn host_alloc(n : Int64) -> Int64 = "pion_ptr_alloc"

#wasm_import("host", "my_free")
extern "C" fn host_free(p : Int64) -> Unit = "pion_ptr_free"

pub extern "C" fn call_direct(n : Int64) -> Int64 = "call_direct" {
  let p = unsafe { host_alloc(n) }
  unsafe { host_free(p) }
  p
}
EOF
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 --wasm-plugin "$P3_DIR/custom_alloc_bind.pion" -o "$P3_DIR/custom_alloc_dev.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin "$P3_DIR/custom_alloc_bind.pion" -o "$P3_DIR/custom_alloc_rel.wasm"

# R2 regression 2 (P2-2): custom #wasm_import with C symbol "__pion_rt_abi_v6" must NOT drop pion_rt.__pion_rt_abi_v6 handshake
cat > "$P3_DIR/abi_sym_collision.pion" <<'EOF'
#wasm_import("host", "abi_hook")
extern "C" fn abi_hook() -> Int = "__pion_rt_abi_v6"

pub extern "C" fn ping() -> Int = "ping" {
  unsafe { abi_hook() }
}
EOF
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin --profile=alloc "$P3_DIR/abi_sym_collision.pion" -o "$P3_DIR/abi_sym_collision.wasm"

# R2 regression 3 (P1-3, P2-1, P2-3): invalid ABI conflicts, wrong-sig overrides, and non-UTF-8 import names MUST fail build
cat > "$P3_DIR/bad_sig_conflict.pion" <<'EOF'
#wasm_import("host", "dup")
extern "C" fn d1(x : Int) -> Int = "dup_c"
#wasm_import("host", "dup")
extern "C" fn d2(x : Double) -> Double = "dup_c"
pub extern "C" fn run(x : Int) -> Int = "run" { d1(x) + d2(1.0).to_int() }
EOF
if PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 --wasm-plugin "$P3_DIR/bad_sig_conflict.pion" -o "$P3_DIR/bad1.wasm" >/dev/null 2>&1; then
  echo "FAIL [Wave P3]: conflicting #wasm_import ABI signatures should have failed build" >&2
  exit 1
fi

cat > "$P3_DIR/bad_plugin_override.pion" <<'EOF'
pub extern "C" fn pion_plugin_alloc() -> Double = "pion_plugin_alloc" { 1.5 }
EOF
set +e
BAD2_OUT=$(PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin "$P3_DIR/bad_plugin_override.pion" -o "$P3_DIR/bad2.wasm" 2>&1)
BAD2_RC=$?
set -e
if [ "$BAD2_RC" -ne 1 ] || ! printf '%s' "$BAD2_OUT" | grep -q "pion_plugin_alloc"; then
  echo "FAIL [Wave P3]: wrong-signature pion_plugin_alloc override should fail cleanly with exit 1 (got rc=$BAD2_RC out=$BAD2_OUT)" >&2
  exit 1
fi

cat > "$P3_DIR/bad_utf8_import.pion" <<'EOF'
#wasm_import("\xff", "f")
extern "C" fn bad_f() -> Unit
pub extern "C" fn run() -> Unit = "run" { bad_f() }
EOF
if PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 --wasm-plugin "$P3_DIR/bad_utf8_import.pion" -o "$P3_DIR/bad3.wasm" >/dev/null 2>&1; then
  echo "FAIL [Wave P3]: non-UTF-8 #wasm_import module name should have failed build" >&2
  exit 1
fi

# R3 regression 1 (P1-1): explicit #wasm_import("custom", "equal") on "pion_str_eq" MUST NOT be shadowed by Map's transitive internal str_eq across dev/release/rc/alloc
cat > "$P3_DIR/str_eq_map_coexist.pion" <<'EOF'
#wasm_import("custom", "equal")
extern "C" fn custom_eq(a : Int64, b : Int64) -> Int = "pion_str_eq"

extern "C" fn raw_map_has(m : Int64, k : Int64) -> Int = "pion_map_has"

pub extern "C" fn call_custom_eq() -> Int = "call_custom_eq" {
  unsafe { custom_eq(1L, 1L) }
}

pub extern "C" fn get_custom_eq_fp() -> Ptr = "get_custom_eq_fp" {
  unsafe { c_fn_ptr(custom_eq) }
}

pub extern "C" fn get_map_has_fp() -> Ptr = "get_map_has_fp" {
  unsafe { c_fn_ptr(raw_map_has) }
}

pub extern "C" fn check_map(k : Int) -> Int = "check_map" {
  let m : Map[String, String] = Map::new()
  m.set("alpha", "1")
  let want = if k == 1 { "alpha" } else { "beta" }
  if m.contains(want) { 1 } else { 0 }
}
EOF
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 --wasm-plugin "$P3_DIR/str_eq_map_coexist.pion" -o "$P3_DIR/coexist_dev.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin "$P3_DIR/str_eq_map_coexist.pion" -o "$P3_DIR/coexist_rel.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin --profile=rc "$P3_DIR/str_eq_map_coexist.pion" -o "$P3_DIR/coexist_rc.wasm"
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin --profile=alloc "$P3_DIR/str_eq_map_coexist.pion" -o "$P3_DIR/coexist_alloc.wasm"

# R3 regression 2 (P2-2): mixed #wasm_import + plain extern ABI mismatch fails cleanly with exit 1 (NO SIGABRT) across build, test, and bench!
cat > "$P3_DIR/bad_mixed_abi.pion" <<'EOF'
#wasm_import("host", "f")
extern "C" fn f_i(x : Int) -> Int = "mixed_abi_c"
extern "C" fn f_d(x : Double) -> Double = "mixed_abi_c"
pub fn main() -> Int { unsafe { f_i(1) } + unsafe { f_d(1.0) }.to_int() }
test "mixed abi" { assert_eq(unsafe { f_i(1) } + unsafe { f_d(1.0) }.to_int(), 0) }
bench "mixed abi" { let _ = unsafe { f_i(1) } + unsafe { f_d(1.0) }.to_int() }
EOF
for subcmd in build test bench; do
  set +e
  if [ "$subcmd" = "build" ]; then
    MIX_OUT=$(PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 "$P3_DIR/bad_mixed_abi.pion" -o "$P3_DIR/bad_mix.wasm" 2>&1)
  elif [ "$subcmd" = "test" ]; then
    MIX_OUT=$(PION_CACHE_DIR="$P3_CAS" "$PIONC" test --target wasm32 "$P3_DIR/bad_mixed_abi.pion" 2>&1)
  else
    MIX_OUT=$(PION_CACHE_DIR="$P3_CAS" "$PIONC" bench --target wasm32 --iters 1 --samples 1 "$P3_DIR/bad_mixed_abi.pion" 2>&1)
  fi
  MIX_RC=$?
  set -e
  if [ "$MIX_RC" -ne 1 ]; then
    echo "FAIL [Wave P3]: pionc $subcmd --target wasm32 should fail cleanly with exit 1 (not SIGABRT), got rc=$MIX_RC out=$MIX_OUT" >&2
    exit 1
  fi
done

# R3 regression 3 (P2-3): wrong-signature call to compiler-generated pion_plugin_alloc / pion_plugin_free must fail with exit 1
cat > "$P3_DIR/bad_plugin_call_sig.pion" <<'EOF'
extern "C" fn my_alloc(n : Int) -> Ptr = "pion_plugin_alloc"
extern "C" fn my_free(p : Ptr) -> Unit = "pion_plugin_free"
pub extern "C" fn run() -> Int = "run" {
  let p = unsafe { my_alloc(16) }
  unsafe { my_free(p) }
  0
}
EOF
set +e
BAD_CSIG_OUT=$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 --wasm-plugin "$P3_DIR/bad_plugin_call_sig.pion" -o "$P3_DIR/bad_csig.wasm" 2>&1)
BAD_CSIG_RC=$?
set -e
if [ "$BAD_CSIG_RC" -ne 1 ] || ! printf '%s' "$BAD_CSIG_OUT" | grep -q "pion_plugin_alloc"; then
  echo "FAIL [Wave P3]: wrong-signature call to pion_plugin_alloc should fail cleanly with exit 1, got rc=$BAD_CSIG_RC out=$BAD_CSIG_OUT" >&2
  exit 1
fi

# R4 regression 1 (P2-1): wrong-signature extern alias calling a valid user-overridden pion_plugin_free must fail with exit 1 across all modes
cat > "$P3_DIR/bad_override_call_sig.pion" <<'EOF'
pub extern "C" fn pion_plugin_free(p : Int) -> Unit = "pion_plugin_free" { let _ = p; () }
extern "C" fn release(p : Ptr) -> Unit = "pion_plugin_free"
pub extern "C" fn run(p : Ptr) -> Unit = "run" { unsafe { release(p) } }
EOF
for ov_flags in "--dev" "--release" "--release --profile=rc" "--release --profile=alloc"; do
  set +e
  OV_OUT=$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$P3_CAS" "$PIONC" build $ov_flags --target wasm32 --wasm-plugin "$P3_DIR/bad_override_call_sig.pion" -o "$P3_DIR/bad_ov_call.wasm" 2>&1)
  OV_RC=$?
  set -e
  if [ "$OV_RC" -ne 1 ]; then
    echo "FAIL [Wave P3]: wrong-signature call to user-overridden pion_plugin_free ($ov_flags) should fail with exit 1, got rc=$OV_RC out=$OV_OUT" >&2
    exit 1
  fi
done

# R4 regression 2 (P2-2): implicit helper import (pion_arr_pop -> pion_panic_oob) must reject incompatible #wasm_import signature, and accept matching signature
cat > "$P3_DIR/bad_helper_imp_sig.pion" <<'EOF'
#wasm_import("host", "callback")
extern "C" fn cb(x : Int) -> Int = "pion_panic_oob"

extern "C" fn raw_arr_pop(a : Ptr) -> Int64 = "pion_arr_pop"

pub extern "C" fn use_cb(x : Int) -> Int = "use_cb" { unsafe { cb(x) } }
pub extern "C" fn use_pop(a : Ptr) -> Int64 = "use_pop" { unsafe { raw_arr_pop(a) } }
EOF
for hp_flags in "--dev" "--release" "--release --profile=rc" "--release --profile=alloc"; do
  set +e
  HP_OUT=$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$P3_CAS" "$PIONC" build $hp_flags --target wasm32 --no-main "$P3_DIR/bad_helper_imp_sig.pion" -o "$P3_DIR/bad_hp.wasm" 2>&1)
  HP_RC=$?
  set -e
  if [ "$HP_RC" -ne 1 ]; then
    echo "FAIL [Wave P3]: incompatible #wasm_import on pion_panic_oob with pion_arr_pop ($hp_flags) should fail with exit 1, got rc=$HP_RC out=$HP_OUT" >&2
    exit 1
  fi
done
cat > "$P3_DIR/good_helper_imp_sig.pion" <<'EOF'
#wasm_import("host", "callback")
extern "C" fn cb(idx : Int64, len : Int64) -> Unit = "pion_panic_oob"

extern "C" fn raw_arr_pop(a : Ptr) -> Int64 = "pion_arr_pop"

pub extern "C" fn use_cb(idx : Int64, len : Int64) -> Unit = "use_cb" { unsafe { cb(idx, len) } }
pub extern "C" fn use_pop(a : Ptr) -> Int64 = "use_pop" { unsafe { raw_arr_pop(a) } }
EOF
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 --no-main "$P3_DIR/good_helper_imp_sig.pion" -o "$P3_DIR/good_hp_dev.wasm"
node --input-type=module -e '
import fs from "node:fs";
const b = fs.readFileSync(process.argv[1]);
if (!WebAssembly.validate(b)) { console.error("FAIL: good_helper_imp_sig invalid wasm"); process.exit(1); }
const imps = WebAssembly.Module.imports(new WebAssembly.Module(b)).map((x) => `${x.module}.${x.name}`);
if (JSON.stringify(imps) !== JSON.stringify(["host.callback"])) {
  console.error("FAIL: good_helper_imp_sig imports mismatch:", imps);
  process.exit(1);
}
' "$P3_DIR/good_hp_dev.wasm"

# R5 regression (P2): internal bodied extern "C" override of pion_panic_oob with wrong sig + pion_arr_pop/set must fail with exit 1; matching (Int64, Int64)->Unit passes
cat > "$P3_DIR/bad_oob_override.pion" <<'EOF'
pub extern "C" fn my_oob(x : Int) -> Int = "pion_panic_oob" { x + 1 }
extern "C" fn raw_arr_pop(a : Ptr) -> Int64 = "pion_arr_pop"
pub extern "C" fn use_pop(a : Ptr) -> Int64 = "use_pop" { unsafe { raw_arr_pop(a) } }
EOF
for oob_mode in "--wasm-plugin" "--no-main"; do
  for oob_flags in "--dev" "--release" "--release --profile=rc" "--release --profile=alloc"; do
    set +e
    OOB_OUT=$(PION_NO_WASM_OPT=1 PION_CACHE_DIR="$P3_CAS" "$PIONC" build $oob_flags --target wasm32 $oob_mode "$P3_DIR/bad_oob_override.pion" -o "$P3_DIR/bad_oob_ov.wasm" 2>&1)
    OOB_RC=$?
    set -e
    if [ "$OOB_RC" -ne 1 ]; then
      echo "FAIL [Wave P3]: wrong-sig internal pion_panic_oob override ($oob_mode $oob_flags) should fail with exit 1, got rc=$OOB_RC out=$OOB_OUT" >&2
      exit 1
    fi
  done
done
cat > "$P3_DIR/good_oob_override.pion" <<'EOF'
pub extern "C" fn my_oob(idx : Int64, len : Int64) -> Unit = "pion_panic_oob" { let _ = idx; let _ = len; () }
extern "C" fn raw_arr_pop(a : Ptr) -> Int64 = "pion_arr_pop"
pub extern "C" fn use_pop(a : Ptr) -> Int64 = "use_pop" { unsafe { raw_arr_pop(a) } }
EOF
PION_NO_WASM_OPT=1 PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 --wasm-plugin "$P3_DIR/good_oob_override.pion" -o "$P3_DIR/good_oob_ov.wasm"
node --input-type=module -e '
import fs from "node:fs";
if (!WebAssembly.validate(fs.readFileSync(process.argv[1]))) {
  console.error("FAIL: good_oob_override invalid wasm");
  process.exit(1);
}
' "$P3_DIR/good_oob_ov.wasm"

# R3 regression 4 (P2-4): hyphen in C symbol rejected cleanly; hyphen in #wasm_import field name works cleanly
cat > "$P3_DIR/bad_hyphen_csym.pion" <<'EOF'
#wasm_import("acme", "size")
extern "C" fn host_size() -> Int = "host-size"
pub extern "C" fn run() -> Int = "run" { host_size() }
EOF
if PION_CACHE_DIR="$P3_CAS" "$PIONC" build --dev --target wasm32 --wasm-plugin "$P3_DIR/bad_hyphen_csym.pion" -o "$P3_DIR/bad_h.wasm" >/dev/null 2>&1; then
  echo "FAIL [Wave P3]: hyphenated C symbol with #wasm_import should fail cleanly at parse time" >&2
  exit 1
fi
cat > "$P3_DIR/good_hyphen_field.pion" <<'EOF'
#wasm_import("acme", "host-size")
extern "C" fn host_size() -> Int
pub extern "C" fn run() -> Int = "run" { unsafe { host_size() } }
EOF
PION_CACHE_DIR="$P3_CAS" "$PIONC" build --release --target wasm32 --wasm-plugin "$P3_DIR/good_hyphen_field.pion" -o "$P3_DIR/good_hyphen_field.wasm"

node --input-type=module -e '
import fs from "node:fs";
import crypto from "node:crypto";
import { pathToFileURL } from "node:url";

const [
  wsDevP, wsRelP, wsDefP, wsNoMainP, wsEntryP, wsProfP,
  sfDefP, sfNoMainP, sfTrapP, sfNoMainTrapP, sfPlugP, userOvP,
  customAllocDevP, customAllocRelP, abiColP,
  coexistDevP, coexistRelP, coexistRcP, coexistAllocP, goodHyphenP, rtPath
] = process.argv.slice(1);

function assert(cond, msg) {
  if (!cond) { console.error("FAIL [Wave P3]:", msg); process.exit(1); }
}

// A. Validate multi-package --wasm-plugin dev & release with ZERO pion_wasm_rt*.mjs!
for (const [label, wp, isDev] of [["ws_dev", wsDevP, true], ["ws_rel", wsRelP, false]]) {
  const bytes = fs.readFileSync(wp);
  assert(WebAssembly.validate(bytes), label + " failed WebAssembly.validate()");
  const mod = new WebAssembly.Module(bytes);
  const imps = WebAssembly.Module.imports(mod).map((x) => `${x.module}.${x.name}`).sort();
  const wantImps = ["env.env_mul", "host.cb_bonus", "host.log_u32", "host.sin"];
  assert(JSON.stringify(imps) === JSON.stringify(wantImps), `${label} imports mismatch: got ${JSON.stringify(imps)} want ${JSON.stringify(wantImps)}`);
  const exps = new Set(WebAssembly.Module.exports(mod).map((x) => x.name));
  assert(!exps.has("main"), `${label} must NOT export main (--wasm-plugin implies --no-main)`);
  assert(exps.has("memory"), `${label} must export memory`);
  assert(exps.has("pion_plugin_alloc"), `${label} must export pion_plugin_alloc`);
  assert(exps.has("pion_plugin_free"), `${label} must export pion_plugin_free`);
  assert(exps.has("transform"), `${label} must export transform`);

  const logs = [];
  const inst = new WebAssembly.Instance(mod, {
    host: {
      log_u32: (v) => logs.push(v | 0),
      cb_bonus: (x) => (x | 0) + 1000,
      sin: (x) => x * 10.0, // proves custom #wasm_import("host", "sin") beats native f64.sin!
    },
    env: {
      env_mul: (a, b) => Math.imul(a | 0, b | 0),
    },
  });
  const e = inst.exports;

  // pion_plugin_alloc edge cases: size <= 0 -> 0; pion_plugin_free(0) -> no-op
  assert(e.pion_plugin_alloc(0) === 0, `${label} alloc(0) != 0`);
  assert(e.pion_plugin_alloc(-16) === 0, `${label} alloc(-16) != 0`);
  e.pion_plugin_free(0);

  // OOM / overflow size traps cleanly
  let overflowTrapped = false;
  try { e.pion_plugin_alloc(0x7FFFFFF0); } catch (_) { overflowTrapped = true; }
  assert(overflowTrapped, `${label} alloc(0x7FFFFFF0) must trap`);

  // Round-trip host<->plugin buffer ownership & exact 0-byte steady-state growth over 1000 rounds
  let memWarm = 0;
  for (let r = 0; r < 1010; r++) {
    if (r === 10) memWarm = e.memory.buffer.byteLength;
    const payload = `msg-${r}`;
    const pbytes = Buffer.from(payload, "utf8");
    const inPtr = e.pion_plugin_alloc(pbytes.length);
    assert(inPtr > 0 && (inPtr & 7) === 0, `${label} inPtr unaligned/zero: ${inPtr}`);
    new Uint8Array(e.memory.buffer, inPtr, pbytes.length).set(pbytes);
    const outPtr = Number(e.transform(BigInt(inPtr), pbytes.length));
    assert(outPtr > 0, `${label} outPtr zero`);
    const dv = new DataView(e.memory.buffer);
    const outLen = dv.getInt32(outPtr, true);
    const outStr = Buffer.from(new Uint8Array(e.memory.buffer, outPtr + 4, outLen)).toString("utf8");
    e.pion_plugin_free(outPtr);
    if (r === 0 || r === 1009) {
      const inner = `dep-42/p3:dep-42:${payload}`;
      const wantHex = crypto.createHash("sha256").update(inner).digest("hex").slice(0, 8);
      const wantOut = `${inner}#${wantHex}`;
      assert(outStr === wantOut, `${label} round ${r} mismatch: got ${outStr} want ${wantOut}`);
    }
  }
  const memAfter = e.memory.buffer.byteLength;
  assert(logs.length === 1010 && logs[0] === 5 && logs[1009] === 8, `${label} host.log_u32 calls mismatch`);
  assert(memAfter === memWarm, `${label} steady-state memory grew across 1000 plugin rounds: ${memWarm} -> ${memAfter}`);

  // Custom #wasm_import("env") + #wasm_import("host", "sin") + c_fn_ptr on address-taken-only import
  assert(e.test_env_and_sin(6, 7, 3.0) === 72, `${label} env_mul + custom sin mismatch`);
  const cbSlot = Number(e.get_host_cb_fp());
  assert(cbSlot > 0, `${label} get_host_cb_fp returned 0`);
  const cbFn = e.__indirect_function_table.get(cbSlot);
  assert(cbFn(23) === 1023, `${label} indirect call to #wasm_import("host", "cb_bonus") mismatch`);

  // Trap checks + post-trap re-entry
  assert(e.trigger_oob(1) === 22, `${label} trigger_oob(1) != 22`);
  let oobTrapped = false;
  try { e.trigger_oob(9); } catch (_) { oobTrapped = true; }
  assert(oobTrapped, `${label} trigger_oob(9) must trap`);
  assert(e.trigger_oob(2) === 33, `${label} post-OOB-trap re-entry failed`);

  let oobWriteTrapped = (() => {
    try { e.trigger_oob_write(5); return false; } catch (_) { return true; }
  })();
  assert(oobWriteTrapped, `${label} trigger_oob_write(5) must trap`);

  let panicTrapped = false;
  try { e.trigger_panic(); } catch (_) { panicTrapped = true; }
  assert(panicTrapped, `${label} trigger_panic must trap`);

  let bnTrapped = false;
  try { e.trigger_bad_bytes(-1); } catch (_) { bnTrapped = true; }
  assert(bnTrapped, `${label} trigger_bad_bytes(-1) must trap`);
  assert(e.trigger_bad_bytes(5) === 5, `${label} trigger_bad_bytes(5) != 5`);

  // debug_assert(true) MUST NOT trap; debug_assert(false) traps in dev, stripped in release
  assert(e.trigger_debug_assert(1) === 77, `${label} debug_assert(true) must pass`);
  let daTrapped = false;
  try { e.trigger_debug_assert(0); } catch (_) { daTrapped = true; }
  if (isDev) {
    assert(daTrapped, `${label} debug_assert(false) must trap in dev`);
  } else {
    assert(!daTrapped, `${label} debug_assert(false) must be stripped in release`);
  }
}

// B. Verify --no-main & --entry-symbol pass-through on workspace wasm32
const defExps = new Set(WebAssembly.Module.exports(new WebAssembly.Module(fs.readFileSync(wsDefP))).map((x) => x.name));
const nmExps = new Set(WebAssembly.Module.exports(new WebAssembly.Module(fs.readFileSync(wsNoMainP))).map((x) => x.name));
const entExps = new Set(WebAssembly.Module.exports(new WebAssembly.Module(fs.readFileSync(wsEntryP))).map((x) => x.name));
assert(defExps.has("main"), "ws_default must export main");
assert(!nmExps.has("main"), "ws_nomain must NOT export main");
assert(!entExps.has("main") && entExps.has("custom_main"), "ws_entry must export custom_main instead of main");

// C. Verify single-file CAS isolation across default / --no-main / --wasm-trap-panic / --no-main --wasm-trap-panic / --wasm-plugin
const sfDefM = new WebAssembly.Module(fs.readFileSync(sfDefP));
const sfNmM = new WebAssembly.Module(fs.readFileSync(sfNoMainP));
const sfTrapM = new WebAssembly.Module(fs.readFileSync(sfTrapP));
const sfNmTrapM = new WebAssembly.Module(fs.readFileSync(sfNoMainTrapP));
const sfPlugM = new WebAssembly.Module(fs.readFileSync(sfPlugP));
assert(WebAssembly.Module.exports(sfDefM).some((x) => x.name === "main"), "sf_default must export main");
assert(!WebAssembly.Module.exports(sfNmM).some((x) => x.name === "main"), "sf_nomain must NOT export main");
assert(WebAssembly.Module.imports(sfDefM).some((x) => x.name === "pion_panic" || x.name === "pion_panic_oob"), "sf_default must import pion_panic*");
assert(!WebAssembly.Module.imports(sfTrapM).some((x) => x.name === "pion_panic" || x.name === "pion_panic_oob"), "sf_trap must not import pion_panic*");
assert(WebAssembly.Module.exports(sfTrapM).some((x) => x.name === "main"), "sf_trap must still export main");
assert(!WebAssembly.Module.exports(sfTrapM).some((x) => x.name === "pion_plugin_alloc"), "sf_trap must not export pion_plugin_alloc");
assert(WebAssembly.Module.imports(sfNmTrapM).length === 0, "sf_nomain_trap must have 0 imports");
assert(!WebAssembly.Module.exports(sfNmTrapM).some((x) => x.name === "main"), "sf_nomain_trap must NOT export main");
assert(!WebAssembly.Module.exports(sfNmTrapM).some((x) => x.name === "pion_plugin_alloc"), "sf_nomain_trap must NOT export pion_plugin_alloc");
assert(WebAssembly.Module.imports(sfPlugM).length === 0, "sf_plugin must have 0 imports");
assert(!WebAssembly.Module.exports(sfPlugM).some((x) => x.name === "main"), "sf_plugin must NOT export main");
assert(WebAssembly.Module.exports(sfPlugM).some((x) => x.name === "pion_plugin_alloc"), "sf_plugin must export pion_plugin_alloc");
const sfPlugInst = new WebAssembly.Instance(sfPlugM, {});
assert(sfPlugInst.exports.idx_at(2) === 7, "sf_plugin idx_at(2) != 7");
let sfTrapped = false;
try { sfPlugInst.exports.idx_at(9); } catch (_) { sfTrapped = true; }
assert(sfTrapped, "sf_plugin idx_at(9) must trap");

// D. User override of pion_plugin_alloc / pion_plugin_free
const uoM = new WebAssembly.Module(fs.readFileSync(userOvP));
assert(WebAssembly.Module.imports(uoM).length === 0, "user_override must have 0 imports");
const uoInst = new WebAssembly.Instance(uoM, {});
assert(uoInst.exports.pion_plugin_alloc(23) === 1023, "user_override pion_plugin_alloc mismatch");

// E. --wasm-plugin --profile=alloc works cleanly with pion_wasm_rt.mjs + custom imports
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const profBytes = fs.readFileSync(wsProfP);
assert(WebAssembly.validate(profBytes), "ws_plugin_prof invalid wasm");
const profMod = new WebAssembly.Module(profBytes);
const profImps = WebAssembly.Module.imports(profMod).map((x) => `${x.module}.${x.name}`);
assert(profImps.includes("pion_rt.__pion_rt_abi_v6"), "profiled plugin must include pion_rt.__pion_rt_abi_v6");
assert(profImps.includes("pion_rt.pion_ptr_alloc"), "profiled plugin must route pion_plugin_alloc through pion_rt.pion_ptr_alloc");
const rt = createPionRuntime({});
const profInst = new WebAssembly.Instance(profMod, {
  ...rt.imports,
  host: { log_u32: () => {}, cb_bonus: (x) => (x | 0) + 1, sin: (x) => x },
  env: { env_mul: (a, b) => Math.imul(a | 0, b | 0) },
});
rt.bindExports(profInst.exports);
const p = profInst.exports.pion_plugin_alloc(16);
assert(p > 0, "profiled pion_plugin_alloc returned 0");
new Uint8Array(profInst.exports.memory.buffer, p, 4).set(Buffer.from("prof"));
const outP = Number(profInst.exports.transform(BigInt(p), 4));
assert(outP > 0, "profiled transform returned 0");
profInst.exports.pion_plugin_free(outP);

// F. R2 regression (P1-1): explicit #wasm_import on pion_ptr_alloc / pion_ptr_free honored by BOTH pion_plugin_alloc/free and user calls
for (const [label, wp] of [["custom_alloc_dev", customAllocDevP], ["custom_alloc_rel", customAllocRelP]]) {
  const bytes = fs.readFileSync(wp);
  assert(WebAssembly.validate(bytes), `${label} invalid wasm`);
  const mod = new WebAssembly.Module(bytes);
  const imps = WebAssembly.Module.imports(mod).map((x) => `${x.module}.${x.name}`).sort();
  assert(JSON.stringify(imps) === JSON.stringify(["host.my_alloc", "host.my_free"]), `${label} imports mismatch: ${JSON.stringify(imps)}`);
  let allocCalls = 0;
  let freeCalls = 0;
  const inst = new WebAssembly.Instance(mod, {
    host: {
      my_alloc: (_n) => { allocCalls++; return 1024n; },
      my_free: (p) => { if (p === 1024n) freeCalls++; },
    },
  });
  assert(inst.exports.pion_plugin_alloc(16) === 1024, `${label} pion_plugin_alloc did not call host.my_alloc`);
  inst.exports.pion_plugin_free(1024);
  assert(inst.exports.call_direct(16n) === 1024n, `${label} call_direct did not call host.my_alloc`);
  assert(allocCalls === 2 && freeCalls === 2, `${label} host counts mismatch: alloc=${allocCalls} free=${freeCalls}`);
}

// G. R2 regression (P2-2): custom #wasm_import with C symbol "__pion_rt_abi_v6" keeps pion_rt.__pion_rt_abi_v6 handshake intact
const abiColBytes = fs.readFileSync(abiColP);
assert(WebAssembly.validate(abiColBytes), "abi_sym_collision invalid wasm");
const abiColMod = new WebAssembly.Module(abiColBytes);
const abiColImps = WebAssembly.Module.imports(abiColMod).map((x) => `${x.module}.${x.name}`);
assert(abiColImps.includes("host.abi_hook"), "abi_sym_collision missing host.abi_hook");
assert(abiColImps.includes("pion_rt.__pion_rt_abi_v6"), "abi_sym_collision dropped pion_rt.__pion_rt_abi_v6");
const rt2 = createPionRuntime({});
const abiColInst = new WebAssembly.Instance(abiColMod, {
  ...rt2.imports,
  host: { abi_hook: () => 42 },
});
rt2.bindExports(abiColInst.exports);
assert(abiColInst.exports.ping() === 42, "abi_sym_collision ping mismatch");

// H. R3 regression (P1-1): explicit #wasm_import("custom","equal") for "pion_str_eq" survives Map transitive str_eq across all 4 modes
for (const [label, wp, needsRt] of [
  ["coexist_dev", coexistDevP, false],
  ["coexist_rel", coexistRelP, false],
  ["coexist_rc", coexistRcP, true],
  ["coexist_alloc", coexistAllocP, true],
]) {
  const bytes = fs.readFileSync(wp);
  assert(WebAssembly.validate(bytes), `${label} invalid wasm`);
  const mod = new WebAssembly.Module(bytes);
  const imps = WebAssembly.Module.imports(mod).map((x) => `${x.module}.${x.name}`);
  assert(imps.includes("custom.equal"), `${label} missing custom.equal import`);
  let eqHits = 0;
  let importsObj = { custom: { equal: (_a, _b) => { eqHits++; return 99; } } };
  let rtInst = null;
  if (needsRt) {
    rtInst = createPionRuntime({});
    importsObj = { ...rtInst.imports, ...importsObj };
  }
  const inst = new WebAssembly.Instance(mod, importsObj);
  if (rtInst) rtInst.bindExports(inst.exports);
  assert(inst.exports.call_custom_eq() === 99, `${label} direct call_custom_eq shadowed by internal str_eq`);
  const eqFp = Number(inst.exports.get_custom_eq_fp());
  assert(eqFp > 0, `${label} get_custom_eq_fp returned 0`);
  assert(inst.exports.__indirect_function_table.get(eqFp)(2n, 3n) === 99, `${label} indirect c_fn_ptr(custom_eq) shadowed`);
  assert(eqHits === 2, `${label} expected 2 custom.equal host calls, got ${eqHits}`);
  assert(inst.exports.check_map(1) === 1 && inst.exports.check_map(0) === 0, `${label} Map.contains broken`);
  assert(eqHits === 2, `${label} Map.contains must use internal str_eq, not user custom.equal`);
  assert(Number(inst.exports.get_map_has_fp()) > 0, `${label} get_map_has_fp returned 0`);
}

// I. R3 regression (P2-4): hyphenated Wasm field name in #wasm_import("acme", "host-size")
const ghBytes = fs.readFileSync(goodHyphenP);
assert(WebAssembly.validate(ghBytes), "good_hyphen_field invalid wasm");
const ghMod = new WebAssembly.Module(ghBytes);
const ghImps = WebAssembly.Module.imports(ghMod).map((x) => `${x.module}.${x.name}`);
assert(JSON.stringify(ghImps) === JSON.stringify(["acme.host-size"]), `good_hyphen_field imports mismatch: ${JSON.stringify(ghImps)}`);
const ghInst = new WebAssembly.Instance(ghMod, { acme: { "host-size": () => 314 } });
assert(ghInst.exports.run() === 314, "good_hyphen_field run mismatch");

console.log("  wave_p3_plugin_abi (dev+rel+prof+ws+sf+CAS+override+traps+custom_imports+r2+r3): OK");
' "$P3_DIR/ws_plugin_dev.wasm" "$P3_DIR/ws_plugin_rel.wasm" "$P3_DIR/ws_default.wasm" "$P3_DIR/ws_nomain.wasm" "$P3_DIR/ws_entry.wasm" "$P3_DIR/ws_plugin_prof.wasm" "$P3_DIR/sf_default.wasm" "$P3_DIR/sf_nomain.wasm" "$P3_DIR/sf_trap.wasm" "$P3_DIR/sf_nomain_trap.wasm" "$P3_DIR/sf_plugin.wasm" "$P3_DIR/user_override.wasm" "$P3_DIR/custom_alloc_dev.wasm" "$P3_DIR/custom_alloc_rel.wasm" "$P3_DIR/abi_sym_collision.wasm" "$P3_DIR/coexist_dev.wasm" "$P3_DIR/coexist_rel.wasm" "$P3_DIR/coexist_rc.wasm" "$P3_DIR/coexist_alloc.wasm" "$P3_DIR/good_hyphen_field.wasm" "$PION_WASM_RT"

echo "=== P29-C: Wasm32 Shadow-Stack Lower-Bound Guard (0x10000 unreachable, zero guard corruption) ==="
cat > "$TMP_DIR/sp_guard.pion" <<'EOF'
fn make_opt(x : Int64) -> Option[Int64] {
  if x % 2L == 0L { Some(x) } else { Some(x + 1L) }
}

fn small_inner(x : Int64) -> Int64 {
  let a = make_opt(x)
  match a { Some(v) => v None => 0L }
}

fn rec_inner(n : Int, seed : Int64) -> Int64 {
  if n <= 0 {
    return seed
  }
  let a = make_opt(seed)
  let b = make_opt(seed + 1L)
  let c = make_opt(seed + 2L)
  let d = make_opt(seed + 3L)
  let r = rec_inner(n - 1, seed + 1L)
  let mut s = r
  match a { Some(v) => { s = s + v } None => () }
  match b { Some(v) => { s = s + v } None => () }
  match c { Some(v) => { s = s + v } None => () }
  match d { Some(v) => { s = s + v } None => () }
  s
}

fn rec_fmt_inner(n : Int, mode : Int, v : Int64) -> Int {
  if n <= 0 {
    if mode == 1 {
      return v.to_string().length()
    } else if mode == 2 {
      let sb = StringBuilder::new()
      sb.write_string(v.to_string())
      return sb.to_string().length()
    }
    return 1
  }
  let a = make_opt(v)
  let r = rec_fmt_inner(n - 1, mode, v)
  match a { Some(_x) => r None => r }
}

fn rec_fmt_pad_outer(n : Int, mode : Int, v : Int64) -> Int {
  let a = make_opt(v)
  let r = rec_fmt_inner(n, mode, v)
  match a { Some(_x) => r None => r }
}

pub extern "C" fn rec_stack(n : Int, seed : Int64) -> Int64 { rec_inner(n, seed) }
pub extern "C" fn small_stack(x : Int64) -> Int64 { small_inner(x) }
pub extern "C" fn rec_fmt(n : Int, mode : Int, v : Int64) -> Int { rec_fmt_inner(n, mode, v) }
pub extern "C" fn rec_fmt_pad(n : Int, mode : Int, v : Int64) -> Int { rec_fmt_pad_outer(n, mode, v) }
EOF
SPG_WASM="$TMP_DIR/sp_guard.wasm"
"$PIONC" build --release --target wasm32 -o "$SPG_WASM" "$TMP_DIR/sp_guard.pion"
node --input-type=module -e '
import fs from "node:fs";
import assert from "node:assert/strict";
import { createPionRuntime } from "'"$ROOT_DIR"'/runtime/pion_wasm_rt.mjs";

const wasmBytes = fs.readFileSync(process.argv[1]);
assert(WebAssembly.validate(wasmBytes), "sp_guard.wasm failed WebAssembly.validate()");

// Inspect emitted bytecode: every global.set 0 after i32.sub must be guarded by 0x10000 i32.lt_s.
const guardSeq = [0x41, 0x80, 0x80, 0x04, 0x48, 0x04, 0x40, 0x00, 0x0B];
let guardedAllocs = 0;
for (let i = 0; i + 10 < wasmBytes.length; i++) {
  if (wasmBytes[i] === 0x23 && wasmBytes[i + 1] === 0x00 && wasmBytes[i + 2] === 0x41) {
    let j = i + 3;
    while (wasmBytes[j] & 0x80) j++;
    j++;
    if (wasmBytes[j] === 0x6B && wasmBytes[j + 1] === 0x22) {
      j += 2;
      while (wasmBytes[j] & 0x80) j++;
      j++;
      const ok = guardSeq.every((b, k) => wasmBytes[j + k] === b);
      assert(ok, "unguarded $__sp allocation at byte " + i);
      guardedAllocs++;
    }
  }
}
assert(guardedAllocs >= 3, "expected guarded prologue + int_to_str/strbuf_push_int, got " + guardedAllocs);

const mkInst = async () => {
  const rt = createPionRuntime({});
  const { instance } = await WebAssembly.instantiate(wasmBytes, rt.imports);
  rt.bindExports(instance.exports);
  return instance;
};
const guardDirtyOff = (inst) => {
  const u8 = new Uint8Array(inst.exports.memory.buffer);
  for (let i = 0; i < 0x10000; i++) {
    if (u8[i] !== 0) return i;
  }
  return -1;
};
const expectedRec = (n, seed) => {
  let acc = seed + BigInt(n);
  for (let k = n - 1; k >= 0; k--) {
    const s = seed + BigInt(k);
    for (let o = 0n; o < 4n; o++) {
      const x = s + o;
      acc += (x % 2n === 0n) ? x : x + 1n;
    }
  }
  return acc;
};

// 1. Exact normal recursion up to shadow-stack limit returns exact value with zero guard writes.
const insNorm = await mkInst();
const normVal = insNorm.exports.rec_stack(10, 1n);
assert.equal(normVal, expectedRec(10, 1n), "normal recursion mismatch");
assert.equal(guardDirtyOff(insNorm), -1, "normal recursion touched guard region");

let lo = 10, hi = 2000;
while (lo < hi) {
  const mid = (lo + hi + 1) >> 1;
  const ins = await mkInst();
  try { ins.exports.rec_stack(mid, 1n); lo = mid; } catch { hi = mid - 1; }
}
assert(lo >= 50 && lo < 1000, "unexpected rec_stack maxOk=" + lo);
const insMax = await mkInst();
assert.equal(insMax.exports.rec_stack(lo, 1n), expectedRec(lo, 1n), "maxOk recursion mismatch");
assert.equal(guardDirtyOff(insMax), -1, "maxOk recursion touched guard region");

// 2. One frame past the limit traps with unreachable (NOT out of bounds), leaves [0..0x10000) all zeros,
//    and does not corrupt $__sp below 0x10000 (subsequent small_stack succeeds when room remains).
const insTrap = await mkInst();
let trapErr = null;
try { insTrap.exports.rec_stack(lo + 1, 1n); } catch (e) { trapErr = e; }
assert(trapErr instanceof WebAssembly.RuntimeError, "expected RuntimeError, got " + trapErr);
assert(/unreachable/.test(trapErr.message), "expected unreachable trap, got " + trapErr.message);
assert(!/out of bounds/i.test(trapErr.message), "must not wrap to memory OOB: " + trapErr.message);
assert.equal(guardDirtyOff(insTrap), -1, "trapped recursion corrupted guard region [0..0x10000)");
const after = insTrap.exports.small_stack(42n);
assert.equal(after, 42n, "post-trap small_stack failed (possible $__sp corruption)");
assert.equal(guardDirtyOff(insTrap), -1, "post-trap small_stack corrupted guard region");

// 3. Pure-Wasm int_to_str / strbuf_push_int general paths return exact value and respect 0x10000 guard.
const negBig = -1234567890123n;
let flo = 10, fhi = 10000;
while (flo < fhi) {
  const mid = (flo + fhi + 1) >> 1;
  const ins = await mkInst();
  try { ins.exports.rec_fmt(mid, 0, negBig); flo = mid; } catch { fhi = mid - 1; }
}
for (const mode of [1, 2]) {
  const insOk = await mkInst();
  assert.equal(insOk.exports.rec_fmt(flo - 1, mode, negBig), 14, "rec_fmt mode=" + mode + " ok mismatch");
  assert.equal(guardDirtyOff(insOk), -1, "rec_fmt mode=" + mode + " ok touched guard region");
  // One extra frame past flo leaves < 32 B; trap must be unreachable with clean [0..0x10000).
  const insT = await mkInst();
  let e = null;
  try { insT.exports.rec_fmt_pad(flo, mode, negBig); } catch (x) { e = x; }
  assert(e instanceof WebAssembly.RuntimeError && /unreachable/.test(e.message) && !/out of bounds/i.test(e.message),
    "rec_fmt_pad mode=" + mode + " unexpected error: " + e);
  assert.equal(guardDirtyOff(insT), -1, "rec_fmt_pad mode=" + mode + " corrupted guard region");
}

console.log("  shadow_stack_guard: guardedAllocs=" + guardedAllocs + " recMaxOk=" + lo + " fmtMaxOk=" + flo + " (unreachable, guard=0): OK");
' "$SPG_WASM"

echo "=== Lean/Native/Wasm32 parity (unsafe_to_char, String::slice OOB, Map::with_capacity) ==="
cat > "$TMP_DIR/parity_check.pion" << 'EOF'
pub extern "C" fn p_char(n : Int) -> Int { n.unsafe_to_char().to_int() }
pub extern "C" fn p_slice(lo : Int, hi : Int) -> Int { "abc".slice(lo, hi).length() }
pub extern "C" fn p_map_cap(n : Int) -> Int {
  let ms : Map[String, Int] = Map::with_capacity(n)
  ms.set("k", 7)
  let mi : Map[Int, Int] = Map::with_capacity(n)
  mi.set(9, 42)
  ms["k"] + mi[9]
}
pub fn main() -> Int { 0 }
EOF
PAR_WASM="$TMP_DIR/parity_check.wasm"
PAR_PROF_WASM="$TMP_DIR/parity_check_prof.wasm"
"$PIONC" build --target wasm32 -o "$PAR_WASM" "$TMP_DIR/parity_check.pion"
"$PIONC" build --target wasm32 --profile=alloc -o "$PAR_PROF_WASM" "$TMP_DIR/parity_check.pion"
node_each_rt '
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const [wasmPath, profWasmPath, rtPath] = process.argv.slice(1);
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

async function load(p) {
  const rt = createPionRuntime({ print: () => {}, println: () => {}, eprintln: () => {} });
  const { instance } = await WebAssembly.instantiate(fs.readFileSync(p), rt.imports);
  rt.bindExports(instance.exports);
  return instance.exports;
}

for (const [label, p] of [["pure", wasmPath], ["js-rt", profWasmPath]]) {
  const ex = await load(p);
  assert.equal(ex.p_char(0), 0);
  assert.equal(ex.p_char(0xD7FF), 0xD7FF);
  assert.equal(ex.p_char(0xE000), 0xE000);
  assert.equal(ex.p_char(0x10FFFF), 0x10FFFF);
  for (const bad of [-1, 0xD800, 0xDFFF, 0x110000]) {
    const e2 = await load(p);
    assert.throws(() => e2.p_char(bad), "expected p_char(" + bad + ") to trap (" + label + "/" + rtLabel + ")");
  }
  assert.equal(ex.p_slice(0, 3), 3);
  assert.equal(ex.p_slice(1, 1), 0);
  assert.equal(ex.p_slice(3, 3), 0);
  for (const [lo, hi] of [[-5, 2], [1, 10], [2, 1]]) {
    const e2 = await load(p);
    assert.throws(() => e2.p_slice(lo, hi), "expected p_slice(" + lo + "," + hi + ") to trap (" + label + "/" + rtLabel + ")");
  }
  assert.equal(ex.p_map_cap(-1), 49);
  assert.equal(ex.p_map_cap(16), 49);
  assert.equal(ex.p_map_cap(2147483647), 49);
}
console.log("  parity_check (" + rtLabel + "): OK");
' "$PAR_WASM" "$PAR_PROF_WASM" "@RT@"

echo "=== Wasm32 bytecode local optimizer execution parity (loop_swap, call_indirect, memory.copy, SIMD) ==="
cat > "$TMP_DIR/opt_exec_reg.pion" << 'EOF'
pub extern "C" fn opt_loop_swap(n : Int, a : Int, b : Int) -> Int {
  let mut i = 0
  let mut x = a
  let mut y = b
  while i < n {
    let nx = y
    let ny = x + i
    x = nx
    y = ny
    i = i + 1
  }
  x * 1000 + y
}

pub extern "C" fn opt_pure_swap(n : Int, a : Int, b : Int) -> Int {
  let mut i = 0
  let mut x = a
  let mut y = b
  while i < n {
    let t = x
    x = y
    y = t
    i = i + 1
  }
  x * 1000 + y
}

pub extern "C" fn opt_copy_prop_tee(a : Int, b : Int) -> Int {
  let x = a + b
  let c = a * 3
  let y = x
  let r1 = c + x
  r1 + y
}

pub extern "C" fn opt_sink_and_barrier(v : Int) -> Int {
  let bs = "ABCD".to_bytes()
  let old = bs[0].to_int()
  bs[0] = v.to_byte()
  let cur = bs[0].to_int()
  old * 1000 + cur
}

fn ind_add1(x : Int) -> Int { x + 1 }
fn ind_mul3(x : Int) -> Int { x * 3 }
fn ind_sub7(x : Int) -> Int { x - 7 }

pub extern "C" fn opt_indirect_dispatch(k : Int, x : Int) -> Int {
  let f : (Int) -> Int = match k {
    0 => ind_add1
    1 => ind_mul3
    _ => ind_sub7
  }
  f(x) + f(x + 2)
}

pub extern "C" fn opt_mem_copy(dst_off : Int) -> Int {
  let bs = "abcdef".to_bytes()
  bs[0] = b'Z'
  bs.blit_to(bs, 0, dst_off, 4)
  bs[0].to_int() * 10000 + bs[dst_off].to_int() * 100 + bs[dst_off + 3].to_int()
}

pub extern "C" fn opt_simd_check() -> Int {
  let a : Array[Int8] = [(2).to_int8(), (-3).to_int8(), (4).to_int8(), (5).to_int8()]
  let b : Array[Int8] = [(3).to_int8(), (4).to_int8(), (-2).to_int8(), (1).to_int8()]
  let d = simd_dot_i8(a, 0, b, 0, 4) // 6 - 12 - 8 + 5 = -9
  let fa : Array[Float] = [1.0f, 2.0f, 3.0f, 4.0f]
  let fb : Array[Float] = [2.0f, 3.0f, 4.0f, 5.0f]
  let fdot = simd_dot_f32(fa, 0, fb, 0, 4) // 40.0
  let fsum : Array[Float] = [0.0f, 0.0f, 0.0f, 0.0f]
  simd_add_f32(fsum, 0, fa, 0, fb, 0, 4) // [3, 5, 7, 9]
  simd_scale_f32(fsum, 0, fsum, 0, 2.0f, 4) // [6, 10, 14, 18]
  d * 1000 + fdot.to_int() * 10 + fsum[3].to_int()
}

pub fn main() -> Int { 0 }
EOF
OPT_REG_DEV="$TMP_DIR/opt_exec_reg_dev.wasm"
OPT_REG_REL="$TMP_DIR/opt_exec_reg_rel.wasm"
"$PIONC" build --target wasm32 --no-wasm-opt -o "$OPT_REG_DEV" "$TMP_DIR/opt_exec_reg.pion"
"$PIONC" build --release --target wasm32 --no-wasm-opt -o "$OPT_REG_REL" "$TMP_DIR/opt_exec_reg.pion"
node_each_rt '
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const [devPath, relPath, rtPath] = process.argv.slice(1);
const rtLabel = path.basename(rtPath);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);

function scanCodeOpcodes(buf) {
  let i = 8;
  const readUleb = () => {
    let v = 0, s = 0;
    while (true) {
      const b = buf[i++];
      v |= (b & 0x7f) << s;
      if ((b & 0x80) === 0) return v >>> 0;
      s += 7;
    }
  };
  const skipSleb = () => { while ((buf[i++] & 0x80) !== 0) {} };
  const found = { call_indirect: 0, memory_copy: 0, simd_v128: 0 };
  while (i < buf.length) {
    const sid = buf[i++];
    const sz = readUleb();
    const end = i + sz;
    if (sid !== 10) { i = end; continue; }
    const nf = readUleb();
    for (let fi = 0; fi < nf; fi++) {
      const bsz = readUleb();
      const fend = i + bsz;
      const nloc = readUleb();
      for (let li = 0; li < nloc; li++) { readUleb(); i++; }
      while (i < fend) {
        const op = buf[i++];
        if (op === 0x02 || op === 0x03 || op === 0x04) {
          if ((buf[i] & 0x80) !== 0 && buf[i] !== 0x40) skipSleb();
          else i++;
        } else if (op === 0x0e) {
          const n = readUleb();
          for (let k = 0; k <= n; k++) readUleb();
        } else if (op === 0x11) {
          found.call_indirect++;
          readUleb(); readUleb();
        } else if (op === 0x0c || op === 0x0d || op === 0x10 || op === 0x20 || op === 0x21 ||
          op === 0x22 || op === 0x23 || op === 0x24 || op === 0x3f || op === 0x40) {
          readUleb();
        } else if (op >= 0x28 && op <= 0x3e) {
          readUleb(); readUleb();
        } else if (op === 0x41 || op === 0x42) {
          skipSleb();
        } else if (op === 0x43) {
          i += 4;
        } else if (op === 0x44) {
          i += 8;
        } else if (op === 0xfc) {
          const sub = readUleb();
          if (sub === 10) { found.memory_copy++; readUleb(); readUleb(); }
          else if (sub === 11) { readUleb(); }
        } else if (op === 0xfd) {
          found.simd_v128++;
          const sub = readUleb();
          if (sub <= 11) { readUleb(); readUleb(); }
          else if (sub === 12 || sub === 13) { i += 16; }
          else if ((sub >= 21 && sub <= 34) || (sub >= 84 && sub <= 93)) { i++; }
        }
      }
      i = fend;
    }
    i = end;
  }
  return found;
}

for (const [label, p] of [["dev", devPath], ["release", relPath]]) {
  const buf = fs.readFileSync(p);
  const ops = scanCodeOpcodes(buf);
  assert(ops.call_indirect > 0, label + " must emit call_indirect (0x11), got " + JSON.stringify(ops));
  assert(ops.memory_copy > 0, label + " must emit memory.copy (0xFC 0x0A), got " + JSON.stringify(ops));
  assert(ops.simd_v128 > 0, label + " must emit SIMD v128 (0xFD), got " + JSON.stringify(ops));

  const rt = createPionRuntime({ print: () => {}, println: () => {}, eprintln: () => {} });
  const { instance } = await WebAssembly.instantiate(buf, rt.imports);
  rt.bindExports(instance.exports);
  const ex = instance.exports;

  for (const n of [0, 1, 2, 3, 7, 100]) {
    let x = 13, y = 29;
    for (let i = 0; i < n; i++) { const nx = y, ny = x + i; x = nx; y = ny; }
    assert.equal(ex.opt_loop_swap(n, 13, 29), x * 1000 + y, label + " opt_loop_swap n=" + n);
    const px = (n % 2 === 0) ? 13 : 29;
    const py = (n % 2 === 0) ? 29 : 13;
    assert.equal(ex.opt_pure_swap(n, 13, 29), px * 1000 + py, label + " opt_pure_swap n=" + n);
  }
  assert.equal(ex.opt_copy_prop_tee(5, 7), 5 * 3 + 2 * (5 + 7));
  assert.equal(ex.opt_sink_and_barrier(88), 65 * 1000 + 88);
  assert.equal(ex.opt_indirect_dispatch(0, 10), 11 + 13);
  assert.equal(ex.opt_indirect_dispatch(1, 10), 30 + 36);
  assert.equal(ex.opt_indirect_dispatch(2, 10), 3 + 5);
  assert.equal(ex.opt_mem_copy(2), 90 * 10000 + 90 * 100 + 100);
  assert.equal(ex.opt_simd_check(), -8582);
}
console.log("  opt_exec_reg (" + rtLabel + "): OK");
' "$OPT_REG_DEV" "$OPT_REG_REL" "@RT@"

flush_each_rt
) > "$TMP_DIR/seg8.log" 2>&1 &
SEG_PIDS="$SEG_PIDS $!"

SEG_N=4
SEG_RC=0
for P in $SEG_PIDS; do
  SEG_N=$((SEG_N + 1))
  wait "$P" || { SEG_RC=1; echo "FAIL: P29-C section group $SEG_N" >&2; }
  cat "$TMP_DIR/seg$SEG_N.log"
done
SEG_PIDS=""
[ "$SEG_RC" = 0 ]

echo "p29c_wasm32 E2E: OK"
