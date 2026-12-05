#!/bin/sh
# P145 E2E: Differential parity gate for P2-1 Strangler-Fig PIR -> QBE (`pir_qbe.pion`).
# Compiles a comprehensive pilot corpus across ALL 4 native modes
# (`PION_PIR=0/1` x `dev`/`--release`) plus Wasm32 (`PION_PIR=0/1` `--release`)
# and asserts:
#   1. `PION_PIR_STATS=1` confirms PIR actually compiled the pilot functions (hits >= 15);
#   2. Every native and Wasm32 output matches byte-for-byte across PIR=0 and PIR=1
#      (covering nested partial early-return inlining, full early-return guards,
#       packed <=8B val struct & Tuple, unboxed unit enum & Option[UnitEnum] niche ABI,
#       dense jtbl & sparse BST Int/LIte switches, u32/u64 rotate fusion, Float::abs
#       sign-bit/sNaN bit parity, Double math/NaN comparisons, bottom-tested while
#       loops with &&/||/break/continue, and integer div/rem/shift edge cases).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/pir_diff.pion" <<'PION'
#derive(Eq)
val struct Pair32 {
  x : Int
  y : Int
}

#derive(Eq)
val struct SmallBytes {
  a : Byte
  b : Byte
  c : Int8
  d : Bool
}

#derive(Eq)
enum Dir {
  North
  East
  South
  West
  Up
  Down
}

// 1. Nested partial early-return (must NOT drop `rest` continuation under --release inlining).
fn partial_ret1(a : Int, b : Int) -> Int {
  if a > 0 {
    if b > 0 {
      return 1
    }
  }
  2
}

fn partial_ret2(a : Int, b : Int) -> Int {
  if a > 0 {
    if b > 0 {
      return 10
    }
    let c = a + b
    if c > 100 {
      return 20
    }
  }
  30
}

// Full early-return guard (safe for PIR-to-PIR early-return elimination + inlining).
fn full_guard_ret(a : Int, b : Int) -> Int {
  if a < 0 {
    return -100
  }
  if b == 0 {
    return a * 7
  } else if b == 1 {
    return a * 11
  }
  a + b * 3
}

// Adversarial partial-return shapes: match partial return, else partial return,
// nested both-return, and packed-tuple early return.
fn adv_h_match(d : Dir, a : Int) -> Int {
  match d {
    North => { if a > 0 { return 1 } }
    _ => ()
  }
  if a > 5 { return 7 }
  9
}

fn adv_h_else_partial(a : Int, b : Int) -> Int {
  if a > 0 {
    return 3
  } else {
    if b > 0 { return 4 }
  }
  5
}

fn adv_h_both(a : Int, b : Int) -> Int {
  if a > 0 {
    if b > 0 { return 1 } else { return 2 }
  }
  if b > 10 { return 6 }
  8
}

fn adv_h_tuple(a : Int) -> (Int, Int) {
  if a < 0 { return (0, -a) }
  (a, a * 2)
}

fn adv_big_caller(d : Dir, a : Int, b : Int) -> Int {
  let mut acc = 0
  acc = acc * 31 + (a ^ 1) - (b & 1)
  acc = acc * 31 + (a ^ 2) - (b & 2)
  acc = acc * 31 + (a ^ 3) - (b & 3)
  acc = acc * 31 + (a ^ 4) - (b & 4)
  acc = acc * 31 + (a ^ 5) - (b & 5)
  acc = acc * 31 + (a ^ 6) - (b & 6)
  acc = acc * 31 + (a ^ 7) - (b & 7)
  acc = acc * 31 + (a ^ 8) - (b & 8)
  acc = acc * 31 + (a ^ 9) - (b & 9)
  acc = acc * 31 + (a ^ 10) - (b & 10)
  acc = acc * 31 + (a ^ 11) - (b & 11)
  acc = acc * 31 + (a ^ 12) - (b & 12)
  acc = acc * 31 + (a ^ 13) - (b & 13)
  acc = acc * 31 + (a ^ 14) - (b & 14)
  acc = acc * 31 + (a ^ 15) - (b & 15)
  acc = acc * 31 + (a ^ 16) - (b & 16)
  acc = acc * 31 + (a ^ 17) - (b & 17)
  acc = acc * 31 + (a ^ 18) - (b & 18)
  acc = acc * 31 + (a ^ 19) - (b & 19)
  acc = acc * 31 + (a ^ 20) - (b & 20)
  let r1 = adv_h_match(d, a)
  let r2 = adv_h_else_partial(a, b)
  let r3 = adv_h_both(a, b)
  let (t0, t1) = adv_h_tuple(a - b)
  let r = r1 * 10000 + r2 * 1000 + r3 * 100 + t0 * 10 + t1
  if acc == 123456789 { r + 1 } else { r }
}

// Large caller (> legacy inline threshold) so PIR inlining of helpers is exercised directly.
fn big_caller_ret(a : Int, b : Int) -> Int {
  let mut acc = 0
  acc = acc * 31 + (a ^ 0) - (b & 0)
  acc = acc * 31 + (a ^ 1) - (b & 1)
  acc = acc * 31 + (a ^ 2) - (b & 2)
  acc = acc * 31 + (a ^ 3) - (b & 3)
  acc = acc * 31 + (a ^ 4) - (b & 4)
  acc = acc * 31 + (a ^ 5) - (b & 5)
  acc = acc * 31 + (a ^ 6) - (b & 6)
  acc = acc * 31 + (a ^ 7) - (b & 7)
  acc = acc * 31 + (a ^ 8) - (b & 8)
  acc = acc * 31 + (a ^ 9) - (b & 9)
  acc = acc * 31 + (a ^ 10) - (b & 10)
  acc = acc * 31 + (a ^ 11) - (b & 11)
  acc = acc * 31 + (a ^ 12) - (b & 12)
  acc = acc * 31 + (a ^ 13) - (b & 13)
  acc = acc * 31 + (a ^ 14) - (b & 14)
  acc = acc * 31 + (a ^ 15) - (b & 15)
  acc = acc * 31 + (a ^ 16) - (b & 16)
  acc = acc * 31 + (a ^ 17) - (b & 17)
  acc = acc * 31 + (a ^ 18) - (b & 18)
  acc = acc * 31 + (a ^ 19) - (b & 19)
  let r1 = partial_ret1(a, b)
  let r2 = partial_ret2(a, b)
  let r3 = full_guard_ret(a, b)
  if acc == 123456789 { r1 + r2 + r3 + 1 } else { r1 * 10000 + r2 * 100 + r3 }
}

// 2. Packed <= 8 B val struct & Tuple + small callee inlining.
fn step_pair(p : Pair32, k : Int) -> Pair32 {
  Pair32::{ x: p.x + k, y: p.y ^ (p.x << 1) }
}

fn swap_tup(a : Int, b : Int) -> (Int, Int) {
  (b + 3, a - 5)
}

fn run_packed(n : Int) -> Int64 {
  let mut p = Pair32::{ x: 7, y: -3 }
  let sb = SmallBytes::{ a: 200.to_byte(), b: 17.to_byte(), c: (-19).to_int8(), d: true }
  let mut acc = (sb.a.to_int() + sb.b.to_int() + sb.c.to_int() + (if sb.d { 1 } else { 0 })).to_int64()
  let mut i = 0
  while i < n {
    p = step_pair(p, (i & 7) + 1)
    let (u, v) = swap_tup(p.x, p.y)
    acc = acc + u.to_int64() * 3L - v.to_int64()
    i = i + 1
  }
  acc
}

// 3. Unboxed unit enum dense jtbl + Option[Dir] cross-boundary 1-based niche ABI.
fn make_dir(k : Int) -> Dir {
  match k {
    0 => North
    1 => East
    2 => South
    3 => West
    4 => Up
    _ => Down
  }
}

fn dir_score(d : Dir) -> Int {
  match d {
    North => 11
    East => 23
    South => 37
    West => 53
    Up => 71
    Down => 97
  }
}

// Non-PIR caller (uses Option[Dir] + String) to test cross-boundary 1-based tag ABI.
fn check_dir_niche(k : Int) -> String {
  let opt : Option[Dir] = if k < 0 { None } else { Some(make_dir(k)) }
  let v = match opt {
    None => -1
    Some(d) => dir_score(d)
  }
  v.to_string()
}

// 4. Dense jtbl, sparse BST match, and LIte if/else-if switch chains.
fn dense_sw(x : Int) -> Int {
  match x {
    -2 => 101
    -1 => 102
    0 => 103
    1 => 104
    2 => 105
    3 => 106
    4 => 107
    _ => 999
  }
}

fn sparse_bst(x : Int) -> Int {
  match x {
    -1000 => 1
    -50 => 2
    0 => 3
    42 => 4
    1024 => 5
    99999 => 6
    _ => 0
  }
}

fn lite_chain(x : Int) -> Int {
  if x == 10 { 1 }
  else if x == 20 { 2 }
  else if x == 30 { 3 }
  else if x == 40 { 4 }
  else if x == 50 { 5 }
  else { -1 }
}

// 5. Bitwise rotate fusion (u32 & u64, constant and variable counts).
fn rot_mix(a : UInt, b : UInt64, k : Int) -> UInt64 {
  let r32a = (a << 7U) | (a >> 25U)
  let r32b = (a >> 11U) | (a << 21U)
  let r64a = (b << 13UL) | (b >> 51UL)
  let r64b = (b >> 19UL) | (b << 45UL)
  let r32m = r32a.rotate_left(k) ^ r32b.rotate_right(k)
  let r64m = r64a.rotate_left(k) ^ r64b.rotate_right(k)
  r64m ^ r32m.to_uint64()
}

// 6. Float & Double semantics (Float::abs sign-bit / sNaN payload, NaN cmp, sat casts).
fn float_bits_probe(bits : Int) -> Int {
  let f = Float::from_bits(bits)
  let af = f.abs()
  let mut flags = 0
  if f.is_nan() { flags = flags | 1 }
  if f.is_inf() { flags = flags | 2 }
  if f.is_finite() { flags = flags | 4 }
  if af == af { flags = flags | 8 }
  if af < 1.0 { flags = flags | 16 }
  if !(af >= 1.0) { flags = flags | 32 }
  af.to_bits() ^ (flags << 1)
}

fn double_probe(x : Double, y : Double) -> Int64 {
  let s = (x * x + y * y).sqrt()
  let a = x.abs() + y.floor() + x.ceil() + y.trunc() + x.round()
  let c = x.compare(y)
  let si = (s * 100.0).to_int64()
  let ai = a.to_int()
  si + ai.to_int64() * 17L + c.to_int64() * 1000L
}

// 7. Bottom-tested while loop with &&/||, break, continue, nested loops.
fn loop_probe(limit : Int) -> Int {
  let mut sum = 0
  let mut i = 0
  while i < limit && sum < 50000 {
    i = i + 1
    if (i & 3) == 0 || i == 7 {
      continue
    }
    let mut j = 0
    let mut inner = 0
    while j < 10 {
      j = j + 1
      if j == 8 {
        break
      }
      inner = inner + i * j
    }
    sum = sum + inner
  }
  sum
}

// 8. Integer div/rem/shl/shr across signed/unsigned widths.
fn int_arith_probe(a : Int, b : Int, c : Int64, d : Int64) -> Int64 {
  let q1 = a / b
  let r1 = a % b
  let q2 = c / d
  let r2 = c % d
  let s1 = (a << 3) ^ (a >> 2)
  let s2 = (c << 5L) ^ (c >> 3L)
  let u1 = (a.to_uint() / 7U) + (a.to_uint() % 7U)
  let u2 = (c.to_uint64() / 13UL) + (c.to_uint64() % 13UL)
  (q1 + r1 + s1).to_int64() + q2 + r2 + s2 + u1.to_int64() + u2.to_int64()
}

pub fn main(world : World) -> Int {
  let mut line = ""
  line = big_caller_ret(1, 0).to_string() + "," +
    big_caller_ret(1, 1).to_string() + "," +
    big_caller_ret(0, 1).to_string() + "," +
    big_caller_ret(200, -5).to_string() + "," +
    big_caller_ret(-3, 4).to_string()
  io_println(world, "ret:" + line)
  let ds = [North, East, South, West]
  let mut adv_s = 0
  let mut di = 0
  while di < 4 {
    let mut aa = -3
    while aa < 8 {
      let mut bb = -3
      while bb < 13 {
        adv_s = adv_s * 7 + adv_big_caller(ds[di], aa, bb)
        bb = bb + 1
      }
      aa = aa + 1
    }
    di = di + 1
  }
  io_println(world, "adv_ret:" + adv_s.to_string())
  io_println(world, "packed:" + run_packed(500).to_string())
  io_println(world, "dir:" + check_dir_niche(-1) + "," + check_dir_niche(0) + "," + check_dir_niche(3) + "," + check_dir_niche(5))
  let mut sw_acc = 0
  let mut k = -3
  while k <= 6 {
    sw_acc = sw_acc * 13 + dense_sw(k) + lite_chain(k * 10)
    k = k + 1
  }
  sw_acc = sw_acc + sparse_bst(-1000) + sparse_bst(-50) + sparse_bst(0) + sparse_bst(42) + sparse_bst(1024) + sparse_bst(99999) + sparse_bst(7)
  io_println(world, "sw:" + sw_acc.to_string())
  io_println(world, "rot:" + rot_mix(305419896U, 81985529216486895UL, 9).to_string())
  io_println(world, "f32:" +
    float_bits_probe(-2147483648).to_string() + "," +
    float_bits_probe(2139095041).to_string() + "," +
    float_bits_probe(-8388607).to_string() + "," +
    float_bits_probe(-1082130432).to_string() + "," +
    float_bits_probe(2139095040).to_string())
  io_println(world, "f64:" + double_probe(-3.75, 2.25).to_string() + "," + double_probe(0.0, -0.0).to_string())
  io_println(world, "loop:" + loop_probe(120).to_string())
  io_println(world, "arith:" + int_arith_probe(-12345, 7, -987654321L, 19L).to_string())
  0
}
PION

# Build & run all 4 Native modes (PIR=0/1 x dev/release).
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  for PIR in 0 1; do
    BIN="$TMP_DIR/pir_diff_${MODE}_${PIR}"
    STATS="$TMP_DIR/stats_${MODE}_${PIR}.err"
    if ! PION_CACHE_DIR="$TMP_DIR/cas_${MODE}_${PIR}" PION_PIR="$PIR" PION_PIR_STATS=1 \
      "$PIONC" build $FLAG -o "$BIN" "$TMP_DIR/pir_diff.pion" 2> "$STATS"; then
      cat "$STATS" >&2
      echo "FAIL: p145_pir_diff build failed ($MODE PIR=$PIR)" >&2
      exit 1
    fi
    if [ "$PIR" = "1" ]; then
      HITS=$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$STATS" | head -n 1)
      if [ -z "$HITS" ] || [ "$HITS" -lt 15 ]; then
        cat "$STATS" >&2
        echo "FAIL: p145_pir_diff $MODE PIR=1 expected hits>=15, got '$HITS'" >&2
        exit 1
      fi
    fi
    "$BIN" | tr -d '\r' > "$TMP_DIR/out_${MODE}_${PIR}.txt"
  done
  if ! cmp -s "$TMP_DIR/out_${MODE}_0.txt" "$TMP_DIR/out_${MODE}_1.txt"; then
    diff -u "$TMP_DIR/out_${MODE}_0.txt" "$TMP_DIR/out_${MODE}_1.txt" >&2 || true
    echo "FAIL: p145_pir_diff native $MODE PIR=0 vs PIR=1 mismatch" >&2
    exit 1
  fi
done

if ! cmp -s "$TMP_DIR/out_dev_0.txt" "$TMP_DIR/out_release_1.txt"; then
  diff -u "$TMP_DIR/out_dev_0.txt" "$TMP_DIR/out_release_1.txt" >&2 || true
  echo "FAIL: p145_pir_diff dev PIR=0 vs release PIR=1 mismatch" >&2
  exit 1
fi

# Wasm32 --release differential parity (when node is available).
if command -v node >/dev/null 2>&1; then
  for PIR in 0 1; do
    WASM="$TMP_DIR/pir_diff_${PIR}.wasm"
    PION_CACHE_DIR="$TMP_DIR/cas_wasm_${PIR}" PION_PIR="$PIR" \
      "$PIONC" build --release --target wasm32 -o "$WASM" "$TMP_DIR/pir_diff.pion"
    node "$WASM_RT" "$WASM" | tr -d '\r' > "$TMP_DIR/out_wasm_${PIR}.txt"
  done
  if ! cmp -s "$TMP_DIR/out_dev_0.txt" "$TMP_DIR/out_wasm_1.txt" || \
     ! cmp -s "$TMP_DIR/out_wasm_0.txt" "$TMP_DIR/out_wasm_1.txt"; then
    diff -u "$TMP_DIR/out_dev_0.txt" "$TMP_DIR/out_wasm_1.txt" >&2 || true
    echo "FAIL: p145_pir_diff Wasm32 PIR=0/1 vs native mismatch" >&2
    exit 1
  fi
fi

echo "PASS: p145_pir_diff (4x native + Wasm32 PIR=0/1 parity)"
