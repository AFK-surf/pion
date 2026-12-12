#!/bin/sh
# P145 E2E: End-to-end PIR -> QBE (`pir_qbe.pion`) parity gate across
# native `dev`, native `--release`, and Wasm32 `--release`.
# Asserts:
#   1. `PION_PIR_STATS=1` confirms PIR compiled all pilot functions (hits >= 15);
#   2. Native dev, native --release, and Wasm32 --release outputs match byte-for-byte
#      (covering nested partial early-return inlining, full early-return guards,
#       packed <=8B val struct & Tuple, unboxed unit enum & Option[UnitEnum] niche ABI,
#       dense jtbl & sparse BST Int/LIte switches, u32/u64 rotate fusion, Float::abs
#       sign-bit/sNaN bit parity, Double math/NaN comparisons, bottom-tested while
#       loops with &&/||/break/continue, and integer div/rem/shift edge cases).
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# Both Linux hosts and the daily macOS backstop compare against Node.
# Keep every native build and PIR comparison on the macOS merge path.
RUN_WASM=0
if [ "$(uname -s)" != Darwin ] || [ "${PION_P145_ALL:-0}" = 1 ]; then
  if command -v node >/dev/null 2>&1; then RUN_WASM=1; fi
fi

pilot_and_trap_cases() {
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

// 9. P2-2A: `mut` params, `AMut`, packed `Option`/`Result`/`?`, `#verify`, `debug_assert`, `panic`.
fn mut_swap(mut a : Int, mut b : Int) -> Unit {
  let t = a
  a = b
  b = t
}

fn mut_shift_pair(mut p : Pair32, dx : Int, dy : Int) -> Unit {
  p = Pair32::{ x: p.x + dx, y: p.y + dy }
}

fn mut_clamp_early(mut v : Int, mut opt : Option[Int], lo : Int, hi : Int) -> Int {
  if v < lo {
    v = lo
    opt = Some(lo)
    return -1
  }
  if v > hi {
    v = hi
    opt = Some(hi)
    return 1
  }
  opt = Some(v)
  0
}

fn mut_probe(a : Int, b : Int) -> Int {
  let mut x = a
  let mut y = b
  mut_swap(mut x, mut y)
  let mut p = Pair32::{ x: x, y: y }
  mut_shift_pair(mut p, 7, 3)
  let mut v1 = -5
  let mut v2 = 99
  let mut o1 : Option[Int] = None
  let mut o2 : Option[Int] = None
  let f1 = mut_clamp_early(mut v1, mut o1, 0, 10)
  let f2 = mut_clamp_early(mut v2, mut o2, 0, 10)
  p.x * 1000 + p.y * 100 + v1 * 3 + v2 * 5 + o1.unwrap_or(-9) + o2.unwrap_or(-9) + f1 + f2
}

fn opt_div(a : Int, b : Int) -> Option[Int] {
  if b == 0 { None } else { Some(a / b) }
}

fn opt_chain(a : Int, b : Int, c : Int) -> Option[Int] {
  let q1 = opt_div(a, b)?
  let q2 = opt_div(q1 + 5, c)?
  Some(q2 * 2)
}

fn res_step(a : Int, b : Int) -> Result[Int, Dir] {
  if b == 0 {
    Err(North)
  } else if a < 0 {
    Err(South)
  } else {
    Ok(a / b)
  }
}

fn res_chain(a : Int, b : Int, c : Int) -> Result[Int, Dir] {
  let x = res_step(a, b)?
  let y = res_step(x + 4, c)?
  Ok(y * 3)
}

fn opt_res_probe() -> Int {
  let o1 = opt_chain(21, 3, 2)
  let o2 = opt_chain(21, 0, 2)
  let o3 : Option[Dir] = Some(West)
  let o4 : Option[Dir] = None
  let f_nan = Float::from_bits(2143289344)
  let of_nan1 : Option[Float] = Some(f_nan)
  let of_nan2 : Option[Float] = Some(f_nan)
  let of_z1 : Option[Float] = Some(0.0f)
  let of_z2 : Option[Float] = Some(-0.0f)
  let eq_bits =
    (if o1 == Some(12) { 1 } else { 0 }) +
    (if o2 == None { 2 } else { 0 }) +
    (if o3 == Some(West) && o4 == None { 4 } else { 0 }) +
    (if of_nan1 == of_nan2 { 8 } else { 0 }) +
    (if of_z1 == of_z2 { 16 } else { 0 }) +
    (if o1.is_some() && o2.is_none() { 32 } else { 0 })
  let r1 = res_chain(18, 3, 2)
  let r2 = res_chain(18, 0, 2)
  let r3 = res_chain(-2, 3, 2)
  let r_bits =
    (if r1 == Ok(15) && r1.is_ok() { 1 } else { 0 }) +
    (if r2 == Err(North) && r2.is_err() { 2 } else { 0 }) +
    (if r3 == Err(South) { 4 } else { 0 })
  let m = match r1 {
    Ok(v) => v
    Err(_) => -1
  }
  o1.unwrap_or(-1) + o2.unwrap_or(7) + r1.unwrap_or(-2) + r2.unwrap_or(9) + m + eq_bits * 10 + r_bits * 1000
}

#verify
fn verify_kernel(a : Int, b : Int, sh : Int) -> Int {
  debug_assert(b != 0, "b nonzero")
  let q = a / b
  let r = a % b
  (q << sh) + r
}

fn release_debug_assert_noop(x : Int) -> Int {
  debug_assert(x > 0, "positive")
  x + 1
}

// 11. P2-2B RC types: String, Bytes, Array/FixedArray/ImmArray (incl. flat >8B val struct),
// heap struct + LSSetField + mut-field aliasing, sret Tuple + LSLetTuple fusion, sret Result,
// niche & boxed Option, niche & tagged payload enum, mut RC params, and partial-match loops.
#derive(Eq)
val struct BigVal2B {
  a : Int64
  b : Int64
  tag : Int
}

struct MutBox2B {
  mut label : String
  mut count : Int
}

#derive(Eq)
enum NicheList2B {
  NLNil
  NLCons(String, NicheList2B)
}

#derive(Eq)
enum TaggedAst2B {
  TAZero
  TAInt(Int)
  TAStr(String)
  TAAdd(TaggedAst2B, TaggedAst2B)
}

fn rc_str_bytes(a : String, b : String, n : Int) -> String {
  let mut acc = a + ":" + n.to_string() + ":" + (n > 0).to_string()
  if b.length() >= 3 {
    let sub = b.slice(1, 3)
    acc = acc + ":" + sub + ":" + sub.code_unit_at(0).to_string()
  }
  let buf = Bytes::new(n)
  let mut i = 0
  while i < n {
    buf[i] = ((i * 5 + 11) & 255).to_byte()
    i = i + 1
  }
  let cp = buf.slice(0, buf.length())
  let mut bsum = 0
  i = 0
  while i < cp.length() {
    bsum = bsum + cp[i].to_int()
    i = i + 1
  }
  acc + ":" + bsum.to_string()
}

fn rc_sret_tuple(x : Int64, s : String) -> (Int64, String, Int64) {
  (x * 3L, s + "_sret", x + s.length().to_int64())
}

fn rc_sret_res(s : String, fail : Bool) -> Result[(Int64, String), String] {
  if fail {
    Err("e:" + s)
  } else {
    Ok((s.length().to_int64(), s + "!"))
  }
}

fn rc_sret_driver(s : String) -> String {
  let (a, b, c) = rc_sret_tuple(11L, s)
  let _ = rc_sret_tuple(2L, "discard_" + s)
  let r1 = match rc_sret_res(b, false) {
    Ok((n, t)) => t + ":" + (a + c + n).to_string()
    Err(e) => e
  }
  let r2 = match rc_sret_res(s, true) {
    Ok(_) => "bad"
    Err(e) => e
  }
  r1 + "|" + r2
}

fn rc_flat_arr_ops(n : Int) -> Int64 {
  let xs : Array[BigVal2B] = Array::with_capacity(n)
  let mut i = 0
  while i < n {
    xs.push(BigVal2B::{ a: i.to_int64() * 5L, b: i.to_int64() * 9L, tag: i })
    i = i + 1
  }
  if xs.length() >= 2 {
    xs.swap(0, xs.length() - 1)
  }
  let mut sum = 0L
  i = 0
  while i < xs.length() {
    sum = sum + xs[i].a + xs[i].b + xs[i].tag.to_int64()
    i = i + 1
  }
  let popped = xs.pop()
  match popped {
    Some(v) => sum = sum + v.a
    None => ()
  }
  sum
}

fn rc_mut_box_alias(b : MutBox2B, s_arg : String) -> String {
  b.label = "clob_" + b.count.to_string()
  b.count = b.count + 1
  s_arg + "|" + b.label
}

fn rc_mut_param_fn(mut s : String, mut xs : Array[String], suf : String) -> Int {
  s = s + "+" + suf
  xs.push(s)
  xs.reverse()
  xs.length()
}

fn rc_opt_enum_ops(seed : String, n : Int) -> String {
  let o_str : Option[String] = if n > 0 { Some(seed + "_s") } else { None }
  let o_i64 : Option[Int64] = if n > 0 { Some(n.to_int64() * 17L) } else { None }
  let s_part = if o_str.is_some() { o_str.unwrap_or("x") } else { "none" }
  let i_part = if o_i64.is_none() { o_i64.unwrap_or(-9L) } else { o_i64.unwrap_or(0L) }
  let lst = NLCons(seed + "_1", NLCons(seed + "_2", NLNil))
  let l_part = match lst {
    NLCons(h, NLCons(h2, NLNil)) => h + "/" + h2
    _ => "bad"
  }
  let ast = TAAdd(TAStr(seed + "A"), TAAdd(TAInt(n), TAZero))
  let a_part = match ast {
    TAAdd(TAStr(k), TAAdd(TAInt(v), TAZero)) => k + "=" + v.to_string()
    _ => "bad"
  }
  s_part + "|" + i_part.to_string() + "|" + l_part + "|" + a_part
}

fn rc_partial_match_loop(limit : Int) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < limit {
    let e = if (i & 1) == 0 {
      TAAdd(TAStr("k" + i.to_string()), TAInt(i))
    } else {
      TAAdd(TAStr("m" + i.to_string()), TAZero)
    }
    let delta = match e {
      TAAdd(TAStr(k), TAInt(v)) => k.length() + v
      TAAdd(TAStr(k), _) => k.length() * 2
      _ => 0
    }
    if delta == 0 {
      i = i + 1
      continue
    }
    acc = acc + delta
    if acc > 40 {
      break
    }
    i = i + 1
  }
  acc
}

fn rc_arr_containers(base : String) -> String {
  let a : Array[String] = [base + "0", base + "1"]
  let b : Array[String] = [base + "2"]
  a.extend(b)
  let fa = FixedArray::from_array(a)
  let ia : ImmArray[String] = ImmArray::from_array(a)
  let mut ms = base
  let mut mxs : Array[String] = [base + "x"]
  let nlen = rc_mut_param_fn(mut ms, mut mxs, "z")
  let mb = MutBox2B::{ label: base + "_orig", count: 4 }
  let al = rc_mut_box_alias(mb, mb.label)
  fa[2] + "|" + ia[0] + "|" + nlen.to_string() + "|" + ms + "|" + mxs[0] + "|" + al + "|" + mb.count.to_string()
}

fn rc_for_in_reassign(seed : String) -> String {
  let mut xs = [seed + "1", seed + "2"]
  let mut acc1 = ""
  for x in xs {
    xs = [x + "r"]
    acc1 = acc1 + x
  }
  let mut ys = [seed + "a", seed + "b"]
  let mut acc2 = ""
  for y in ys {
    ys = [seed + "x", seed + "y", seed + "z"]
    acc2 = acc2 + y
  }
  acc1 + "," + xs[0] + "," + acc2 + "," + ys.length().to_string()
}

fn p23a_sb_and_concat(tag : String, n : Int) -> String {
  let sb = StringBuilder::with_capacity(16)
  sb.write_string("a")
  sb.write_string(tag)
  sb.write_string(n.to_string())
  sb.write_char('!')
  sb.write_byte((43).to_byte())
  sb.write_substring("xyz123", 1, 4)
  let sb2 = StringBuilder()
  sb2.write_string("_end")
  sb.write_builder(sb2)
  let bs = Bytes::new(2)
  bs[0] = (91).to_byte()
  bs[1] = (93).to_byte()
  sb.write_bytes(bs)
  let s = sb.to_string()
  let l0 = sb.length()
  let b1 = sb.to_bytes()
  let b2 = sb.take_bytes()
  sb.reset()
  "pre_" + "fix:" + s + ":" + "" + l0.to_string() + ":" + b1.length().to_string() + ":" + b2.length().to_string() + ":" + sb.length().to_string()
}

fn p23a_map_all(prefix : String) -> String {
  let ms : Map[String, Int] = Map([("x", 1), ("y", 2)])
  ms.set("z", 3)
  ms["x"] = 10
  ms["x"] += 4
  let got_y = ms.get("y").unwrap_or(-1)
  let got_none = ms.get("nope").unwrap_or(-9)
  let has_z = ms.contains("z")
  ms.remove("y")
  let cp = ms.copy()
  let klen = cp.keys().length()
  cp.clear()

  let mi : Map[Int, String] = Map::with_capacity(8)
  mi[1] = prefix + "1"
  mi.set(2, prefix + "2")
  let m1 = mi.get(1).unwrap_or("?")
  let m2 = mi[2]

  let mt : Map[(Int, Int), Int] = Map([])
  mt.set((2, 3), 40)
  mt[(2, 3)] += 2
  let mv = mt.get((2, 3)).unwrap_or(0)

  ms["x"].to_string() + ":" + got_y.to_string() + ":" + got_none.to_string() + ":" + has_z.to_string() + ":" + ms.length().to_string() + ":" + klen.to_string() + ":" + cp.length().to_string() + ":" + m1 + ":" + m2 + ":" + mv.to_string()
}

fn p23a_move_pair(s : String) -> (String, String) {
  let t = s + "_" + "dup"
  (t, t)
}

fn p23a_move_mut(flag : Bool, s : String) -> String {
  let mut out = s + "_a"
  if flag {
    out = out + "_b"
  }
  out
}

fn p23a_move_driver(s : String) -> String {
  let (a, b) = p23a_move_pair(s)
  let c = p23a_move_mut(true, s)
  let d = match Some(s + "_opt") {
    Some(v) => v
    None => "none"
  }
  a + "|" + b + "|" + c + "|" + d
}

fn p23a_flat_shadow(flag : Bool) -> Int64 {
  let xs : Array[BigVal2B] = [
    BigVal2B::{ a: 10L, b: 20L, tag: 1 },
    BigVal2B::{ a: 30L, b: 40L, tag: 2 },
  ]
  // Sibling if/else binding same local `r` (must clear flat_field_vals on block exit).
  let s1 = if flag {
    let r = xs[0]
    xs.push(BigVal2B::{ a: 50L, b: 60L, tag: 3 })
    r.a + r.b + r.tag.to_int64()
  } else {
    let r = BigVal2B::{ a: 7L, b: 8L, tag: 9 }
    r.a + r.b + r.tag.to_int64()
  }
  // Inner-block shadowing of `r` (must not hijack shadowed `r.a`).
  let r = xs[1]
  let base = r.a
  let inner = if flag {
    let r = BigVal2B::{ a: 100L, b: 200L, tag: 5 }
    r.a + r.b
  } else {
    r.b
  }
  let grid : Array[Array[Int]] = [[1, 2], [3, 4]]
  grid[1][0] = grid[0][1] + 10
  s1 + base + inner + grid[1][0].to_int64()
}

fn p23c_nested_bce(data : FixedArray[Int], xs : Array[Int], n : Int) -> Int {
  let acc : Array[Int] = []
  let mut s = 0
  let mut i = 0
  while i < n {
    s = s + data[i]
    let mut j = 0
    while j < xs.length() {
      s = s + data[j]
      acc.push(j)
      j += 1
    }
    i += 1
  }
  s + acc.length()
}

fn p23d_mk_str(x : Int) -> String {
  "v_" + x.to_string() + "_payload"
}

fn p23d_bce_slow_rc_match(xs : FixedArray[Int], n : Int) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < n {
    if i >= xs.length() {
      break
    }
    let v = xs[i]
    let d = if v % 2 == 0 { Dir::North } else { Dir::South }
    let s = match d {
      North => p23d_mk_str(v)
      _ => p23d_mk_str(v + 1)
    }
    acc = acc + s.length()
    i += 1
  }
  acc
}

fn p23d_bce_slow_rc_call(xs : FixedArray[Int], n : Int) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < n {
    if i >= xs.length() {
      break
    }
    let v = xs[i]
    let mut t = p23d_mk_str(v)
    if v > 2 {
      t = p23d_mk_str(v + 3)
    }
    acc = acc + t.length()
    i += 1
  }
  acc
}

struct P24MutBox {
  mut v : Int
  mut s : String
  u : String
}

enum P24Kind {
  KA
  KB
}

fn P24Kind::name(b : P24MutBox) -> String {
  b.v = b.v + 100
  "nm"
}

fn P24Kind::bump(b : P24MutBox) -> Int {
  b.v = b.v + 10
  1
}

fn P24Kind::swap_s(b : P24MutBox) -> String {
  b.s = "new_" + b.v.to_string()
  "mid"
}

fn P24MutBox::set_v(self : P24MutBox, nv : Int) -> Unit {
  self.v = nv
}

fn p24_mutate_box(b : P24MutBox) -> String {
  b.s = "mutated_" + b.v.to_string()
  "t_ok"
}

fn p24_eval_order_suite(seed : Int) -> String {
  // 1. Struct literal operand read before mutating function call (p136)
  let h = P24MutBox::{ v: seed, s: "orig_" + seed.to_string(), u: "tail" }
  let c1 = P24MutBox::{ v: h.v, s: h.s, u: p24_mutate_box(h) }
  // 2. Spread update with mut field modified by block & aliased setter (p138)
  let m1 = P24MutBox::{ v: seed, s: "s1", u: "u1" }
  let m2 = P24MutBox::{ ..m1, s: { m1.v = 99; "ov1" } }
  let m3 = P24MutBox::{ v: seed, s: "s3", u: "u3" }
  let alias = m3
  let m4 = P24MutBox::{ ..m3, s: { alias.set_v(88); "ov3" } }
  // 3. Enum static methods mutating heap state (Opus #412 P0)
  let e1 = P24MutBox::{ v: seed, s: "base", u: "u" }
  let e2 = P24MutBox::{ ..e1, s: P24Kind::name(e1) }
  let bx1 = P24MutBox::{ v: seed, s: "x", u: "u" }
  let xs1 = [bx1.v, P24Kind::bump(bx1), bx1.v]
  let bx2 = P24MutBox::{ v: seed, s: "old_" + seed.to_string(), u: "u" }
  let xs2 = [bx2.s, P24Kind::swap_s(bx2)]
  c1.s + "|" + c1.u + "|" + h.s + "|" +
    m2.v.to_string() + "," + m4.v.to_string() + "," + alias.v.to_string() + "|" +
    e2.v.to_string() + "|" +
    (xs1[0] * 10000 + xs1[1] * 100 + xs1[2]).to_string() + "|" +
    xs2[0] + "/" + xs2[1]
}

fn p24b_eval_a(i : Int, j : Int) -> Double {
  let ij = i + j
  1.0 / ((ij * (ij + 1) / 2 + i + 1) as Double)
}

fn p24b_cast_suite(n : Int) -> String {
  // All 10 scalar cast types + saturating float->int + eval-order inside `as`
  let mut acc_d = 0.0
  let mut i = 0
  while i < n {
    let mut j = 0
    while j < n {
      acc_d = acc_d + p24b_eval_a(i, j)
      j = j + 1
    }
    i = i + 1
  }
  let a_i : Int = -42
  let a_u : UInt = a_i as UInt
  let a_l : Int64 = a_i as Int64
  let a_ul : UInt64 = a_u as UInt64
  let a_f : Float = a_i as Float
  let a_d : Double = a_f as Double
  let a_b : Byte = 300 as Byte
  let a_i8 : Int8 = 200 as Int8
  let a_c : Char = 65 as Char
  let a_bo : Bool = (0 as Bool)
  let a_bt : Bool = (a_d as Bool)
  let big_d : Double = 1.0e20
  let sat_i : Int = big_d as Int
  let sat_u : UInt = (-5.5) as UInt
  let nan_d : Double = 0.0 / 0.0
  let nan_i : Int = nan_d as Int
  let f_b : Byte = 259.7 as Byte
  let f_i8 : Int8 = (-129.2) as Int8
  let c_neg : Char = (-1) as Char
  let c_surr : Char = 55296 as Char
  let c_nan : Char = nan_d as Char
  let mut side = 7
  let eo = (side as Double) + ({ side = 13; side } as Double)
  let bx = P24MutBox::{ v: 4, s: "s", u: "u" }
  let eo_h = bx.v + (P24Kind::bump(bx) as Int) + bx.v
  ((acc_d * 1000000.0) as Int64).to_string() + "|" +
    a_l.to_string() + "," + a_ul.to_string() + "," +
    a_b.to_int().to_string() + "," + a_i8.to_int().to_string() + "," +
    a_c.to_int().to_string() + "," + a_bo.to_string() + "," + a_bt.to_string() + "|" +
    sat_i.to_string() + "," + sat_u.to_string() + "," + nan_i.to_string() + "," +
    f_b.to_int().to_string() + "," + f_i8.to_int().to_string() + "|" +
    c_neg.to_int().to_string() + "," + c_surr.to_int().to_string() + "," + c_nan.to_int().to_string() + "|" +
    (eo as Int).to_string() + "," + eo_h.to_string()
}

enum P24bOrEnum {
  OE1(String)
  OE2(Int, String)
  OE3(String, Int)
  OENone
}

fn p24b_make_or(k : Int, tag : String) -> P24bOrEnum {
  if k == 0 {
    P24bOrEnum::OE1("a_" + tag)
  } else if k == 1 {
    P24bOrEnum::OE2(7, "b_" + tag)
  } else if k == 2 {
    P24bOrEnum::OE3("c_" + tag, 9)
  } else {
    P24bOrEnum::OENone
  }
}

fn p24b_or_and_epi(k : Int, tag : String) -> String {
  // 6 scope-0 RC locals + multiple early returns exercises shared scope-0 epilogue,
  // LPOr with RC payload bindings, and borrowed LSMatch (local + temp scrutinee).
  let s0 = "s0_" + tag
  let s1 = "s1_" + tag
  let s2 = "s2_" + tag
  let s3 = "s3_" + tag
  let s4 = "s4_" + tag
  let xs : Array[String] = [s0, s1, s2, s3, s4]
  let local_e = p24b_make_or(k, tag)
  let r1 = match local_e {
    P24bOrEnum::OE1(s) | P24bOrEnum::OE2(_, s) | P24bOrEnum::OE3(s, _) => {
      if k == 1 {
        return "early1:" + s + ":" + xs.length().to_string()
      }
      s + "!"
    }
    P24bOrEnum::OENone => return "early_none:" + s4
  }
  let r2 = match p24b_make_or((k + 1) % 4, tag) {
    P24bOrEnum::OE1(s) | P24bOrEnum::OE2(_, s) | P24bOrEnum::OE3(s, _) => s
    P24bOrEnum::OENone => "none"
  }
  if k == 2 {
    return "early2:" + r1 + "/" + r2
  }
  r1 + "+" + r2 + "+" + xs[0]
}

fn p24b_even_div_and_unroll4(seed : Int) -> String {
  let vals : Array[Int] = [-5, -1, 0, 1, 2, 7, 46341, -2147483648]
  let mut h = 0
  let mut i = 0
  while i < vals.length() {
    let a = vals[i] + seed
    let q = (a * (a + 1)) / 2
    h = h * 31 + q
    i = i + 1
  }
  // Test 4x unroll remainder boundaries n = 0..9
  let mut u4_sum = 0.0
  let mut n = 0
  while n <= 9 {
    let u = FixedArray::make(n, 1.5)
    let mut v = 0.0
    let mut j = 0
    while j < n {
      v = v + p24b_eval_a(n, j) * u[j]
      j = j + 1
    }
    u4_sum = u4_sum + v
    n = n + 1
  }
  h.to_string() + "|" + ((u4_sum * 1000000.0) as Int64).to_string()
}

// 13. P3-1: First-class closures, 24B immortal stack closures, HOF beta-reduction,
// escaping RC closures, 0-cap .rodata + fn-ref closures, Unit/Float/Double/Tuple/TFn returns.
struct P3Box {
  mut v : Int
  tag : String
}

fn p3_large_owning(b : P3Box, k : Int, f : () -> Int) -> Int {
  let prev = b.v
  let mut acc = 0
  if k > 0 { acc = acc + k * 3 } else { acc = acc - k }
  b.v = prev + 1
  let r1 = f()
  let mut bonus = 0
  if r1 > 0 { bonus = r1 & 7 } else { bonus = 1 }
  let r2 = if (k & 1) == 0 { f() } else { r1 }
  let extra = (prev ^ k) + (bonus * 2)
  b.v = prev
  let mut tail = 0
  if extra > 100 { tail = 1 } else if extra > 50 { tail = 2 } else if extra > 10 { tail = 3 } else { tail = 4 }
  r1 + r2 + acc + bonus + tail
}

fn p3_make_box(b : P3Box, k : Int, make : (P3Box) -> Int) -> Int {
  p3_large_owning(b, k, fn() -> Int {
    make(b) + k
  })
}

fn p3_with_batch(b : P3Box, f : () -> Int) -> Int {
  let old = b.v
  b.v = old + 1
  let out = f()
  b.v = old
  out
}

fn p3_add7(x : Int) -> Int {
  x + 7
}

fn p3_add8(x : Int) -> Int {
  x + 8
}

fn p3_get_add7_a() -> (Int) -> Int {
  p3_add7
}

fn p3_get_add7_b() -> (Int) -> Int {
  p3_add7
}

fn p3_get_add8() -> (Int) -> Int {
  p3_add8
}

fn p3_fnref_peq_suite() -> String {
  let a = p3_get_add7_a()
  let b = p3_get_add7_b()
  let c : (Int) -> Int = p3_add7
  let d = p3_get_add8()
  physical_equal(a, b).to_string() + "," +
    physical_equal(a, c).to_string() + "," +
    physical_equal(b, c).to_string() + "," +
    physical_equal(a, d).to_string() + "," +
    a(10).to_string()
}

fn p3_make_escaping(prefix : String, k : Int) -> () -> String {
  let b = P3Box::{ v: k, tag: prefix + "#" + k.to_string() }
  fn() -> String {
    b.v = b.v + 1
    b.tag + "/" + b.v.to_string() + "/" + prefix
  }
}

fn p3_make_ho(base : Int) -> (Int) -> (Int) -> Int {
  fn(a : Int) -> (Int) -> Int {
    let s = base + a
    fn(c : Int) -> Int { s * 10 + c }
  }
}

fn p3_ret_tuple_clo(s : String, k : Int) -> () -> (Int, String) {
  fn() -> (Int, String) { (k + s.length(), s + "_t") }
}

fn p3_apply_pair(f : (Int) -> Int, g : (Int) -> Int, x : Int) -> Int {
  f(g(x))
}

fn p3_closures_suite(n : Int) -> String {
  let b = P3Box::{ v: 10, tag: "v" }
  let mut sum = 0
  let mut i = 0
  while i < n {
    let cur = i
    let r1 = p3_make_box(b, cur, fn(x : P3Box) -> Int { x.v + cur * 2 + 1 })
    let r2 = p3_with_batch(b, fn() -> Int { b.v + cur })
    let lf = fn(z : Int) -> Int { z * 3 + cur }
    let iife = (fn(z : Int) -> Int { z + cur * 5 })(4)
    sum = sum + r1 + r2 + lf(2) + iife
    i = i + 1
  }
  // Shadowing guard in beta-reduction + local non-escaping closure
  let k = 100
  let sh = fn(a : Int) -> Int {
    let k = a * 2
    k + 1
  }
  let sh_res = sh(7) + k
  // 0-capture .rodata + top-level fn ref as closure
  let fn_ref_res = p3_apply_pair(p3_add7, fn(z : Int) -> Int { z * 2 }, 9)
  // Escaping RC-capturing closures stored in Array + invoked multiple times
  let fns : Array[() -> String] = []
  let mut j = 0
  while j < 4 {
    fns.push(p3_make_escaping("p" + j.to_string(), j * 10))
    j = j + 1
  }
  let esc_out = (fns[0])() + ";" + (fns[0])() + ";" + (fns[3])()
  // Higher-order closure returning closure + Tuple-returning closure
  let ho = p3_make_ho(5)
  let ho1 = ho(3)
  let ho_res = ho1(2)
  let tclo = p3_ret_tuple_clo("abc", 40)
  let (ti, ts) = tclo()
  // Unit + Float + Double closure ABI
  let ub = P3Box::{ v: 2, tag: "u" }
  let bump = fn() -> Unit { ub.v = ub.v + 9 }
  bump()
  let fpc = fn(a : Float, d : Double) -> Double { a.to_double() * 2.0 + d + ub.v.to_double() }
  let fp_res = (fpc(1.5.to_float(), 0.25) * 100.0) as Int
  sum.to_string() + "|" + sh_res.to_string() + "|" + fn_ref_res.to_string() + "|" +
    esc_out + "|" + ho_res.to_string() + "|" + ti.to_string() + ":" + ts + "|" + fp_res.to_string()
}

// --- P3-2: Local closure beta-reduction, tail LSIf/LIte/LSMatch return-forwarding,
//     scalar-elem tuple tail borrow, transitive .shr leaf inlining, and 24B immortal
//     stack non-escaping immutable struct / >8B Tuple / boxed Option::Some ---
struct P32Color { r : Float; g : Float; b : Float; a : Float }
struct P32Rec { tag : String; x : Double; y : Double }
struct P32Node { live : Bool; gen : Int; name : String }

fn p32_w16(v : Int) -> Int { v & 0xFFFF }
fn p32_div255(v : Int) -> Int { p32_w16(p32_w16(v + 255) >> 8) }
fn p32_mul16(a : Int, b : Int) -> Int { p32_w16(a * b) }

fn p32_spring_at(r : Double, t : Double) -> (Double, Double) {
  if r > 1.0 {
    (r * t + 0.5, r - t)
  } else if r == 1.0 {
    (t * 2.0, t + 1.0)
  } else {
    (r + t, r * t)
  }
}

fn p32_live_node(nodes : Array[P32Node], at : Int, gen : Int) -> Option[P32Node] {
  if at < 0 || at >= nodes.length() {
    return Option::None
  }
  let n = nodes[at]
  if n.live && n.gen == gen {
    Some(n)
  } else {
    Option::None
  }
}

fn p32_match_tail_rc(opt : Option[String], pfx : String) -> String {
  match opt {
    Some(s) => s + "!"
    None => pfx + "_none"
  }
}

fn p32_read_rec(r : P32Rec) -> Int {
  r.tag.length() + (r.x * 10.0) as Int + (r.y * 10.0) as Int
}

fn p32_read_opt_d(o : Option[Double]) -> Int {
  match o {
    Some(v) => (v * 10.0) as Int
    None => -7
  }
}

fn p32_read_tup2(t : (Double, Double)) -> Int {
  ((t.0 + t.1) * 10.0) as Int
}

fn p32_escape_top_match(o : Option[Double]) -> Option[Double] {
  match o {
    x => x
  }
}

fn p32_apply_match_shadow(opt : Option[Int], f : (Int) -> Int) -> Int {
  match opt {
    Some(f) => f + 100
    None => f(7)
  }
}

fn p32_sroa_suite(n : Int) -> String {
  // 1. Local non-escaping closure beta-reduction + sret tuple fusion
  let x_at = fn(t : Double) -> (Double, Double) { p32_spring_at(1.5, t) }
  let mut sp_acc = 0.0
  let mut i = 0
  while i < n {
    let (x, v) = x_at(i.to_double() * 0.25)
    sp_acc = sp_acc + x + v
    i = i + 1
  }
  let (x1, v1) = p32_spring_at(1.0, 2.0)
  let (x2, v2) = p32_spring_at(0.5, 2.0)
  sp_acc = sp_acc + x1 + v1 + x2 + v2
  // 2. Transitive .shr leaf inlining
  let mut b_acc = 0
  i = 0
  while i < n {
    b_acc = b_acc + p32_w16(p32_div255(p32_mul16(i * 17, 193)))
    i = i + 1
  }
  // 3. Borrowed Array.get into scalar-elem LTuple tail
  let gfa : Array[P32Color] = [
    P32Color::{ r: 0.25.to_float(), g: 0.5.to_float(), b: 0.75.to_float(), a: 1.0.to_float() },
    P32Color::{ r: 1.0.to_float(), g: 0.5.to_float(), b: 0.25.to_float(), a: 0.5.to_float() },
  ]
  let gba : Array[P32Color] = [
    P32Color::{ r: 0.1.to_float(), g: 0.2.to_float(), b: 0.3.to_float(), a: 0.4.to_float() },
    P32Color::{ r: 0.5.to_float(), g: 0.4.to_float(), b: 0.3.to_float(), a: 0.2.to_float() },
  ]
  let mut g_acc = 0.0.to_float()
  i = 0
  while i < 4 {
    let tf = (i.to_double() * 0.25).to_float()
    let (rf, gf, bf, af) = if i == 0 {
      (tf, tf, tf, tf)
    } else {
      let g1 = gfa[i & 1]
      let g2 = gba[i & 1]
      (tf * g1.r + g2.r, tf * g1.g + g2.g, tf * g1.b + g2.b, tf * g1.a + g2.a)
    }
    g_acc = g_acc + rf + gf + bf + af
    i = i + 1
  }
  // 4. Tail LIte & LSMatch RC move-return
  let nodes : Array[P32Node] = [
    P32Node::{ live: true, gen: 3, name: "a" + "b" },
    P32Node::{ live: false, gen: 3, name: "dead" },
  ]
  let n_hit = match p32_live_node(nodes, 0, 3) { Some(nd) => nd.name; None => "x" }
  let n_miss = match p32_live_node(nodes, 1, 3) { Some(nd) => nd.name; None => "none" }
  let m_hit = p32_match_tail_rc(Some("ok" + "1"), "p")
  let m_miss = p32_match_tail_rc(None, "p")
  // 5. 24B immortal stack non-escaping struct (with computed + borrowed RC fields in loop),
  //    >8B Tuple, boxed Option::Some, plus escaping top-LPVar match check
  let mut st_acc = 0
  let base_s = "rec" + "_"
  i = 0
  while i < n {
    let r = P32Rec::{ tag: base_s + i.to_string(), x: i.to_double(), y: 0.5 }
    let o : Option[Double] = Some(i.to_double() + 0.2)
    let t = (i.to_double(), 0.3)
    st_acc = st_acc + p32_read_rec(r) + p32_read_opt_d(o) + p32_read_tup2(t)
    st_acc = st_acc + p32_read_rec(P32Rec::{ tag: base_s, x: 1.0, y: 2.0 })
    st_acc = st_acc + p32_read_opt_d(Some(3.5))
    i = i + 1
  }
  let esc_o = p32_escape_top_match(Some(9.5))
  let esc_v = p32_read_opt_d(esc_o)
  // 6. PR #414 Nit 1: LSMatch arm pattern shadowing beta-reduced closure param
  let sh_a = p32_apply_match_shadow(Some(5), fn(x : Int) -> Int { x * 3 })
  let sh_b = p32_apply_match_shadow(None, fn(x : Int) -> Int { x * 3 })
  // 7. PR #415 R2 regressions: tail LSIf/LSMatch tuple liveness, generated-name clash, 6-way LIte
  let t_if = p32_tail_if_tuple_live(10, 20, true) * 100 + p32_tail_if_tuple_live(10, 20, false)
  let t_m = p32_tail_match_tuple_live(10, 20, Some(7)) * 100 + p32_tail_match_tuple_live(10, 20, None)
  let nc = p32_local_clo_name_clash(3)
  let mid6 = p32_mid6_hot(3)
  let d6 = p32_decode_6way(0) + p32_decode_6way(4) + p32_decode_6way(5) + p32_decode_6way(9)
  ((sp_acc * 100.0) as Int).to_string() + "|" + b_acc.to_string() + "|" +
    ((g_acc.to_double() * 100.0) as Int).to_string() + "|" +
    n_hit + "," + n_miss + "," + m_hit + "," + m_miss + "|" +
    st_acc.to_string() + "," + esc_v.to_string() + "|" + sh_a.to_string() + "," + sh_b.to_string() + "|" +
    t_if.to_string() + "," + t_m.to_string() + "," + nc.to_string() + "," + mid6.to_string() + "," + d6.to_string()
}

fn p32_mid6_leaf(a : Int) -> Int { a * 2 }

fn p32_mid6_middle(k : Int) -> Int {
  let __inl0_a = k + 100
  let r = p32_mid6_leaf(k + 1)
  r + __inl0_a + k * 1 + k * 2 + k * 3 + k * 4 + k * 5 + k * 6
}

fn p32_mid6_hot(k : Int) -> Int {
  let mut s = 0
  let mut i = 0
  while i < 1 {
    s = s + p32_mid6_middle(k + i)
    i = i + 1
  }
  s
}

fn p32_tail_if_tuple_live(a : Int, b : Int, flag : Bool) -> Int {
  let t = (a + 1, b + 2, a + b)
  let (x, _, _) = t
  if flag {
    x + t.1
  } else {
    x + t.2
  }
}

fn p32_tail_match_tuple_live(a : Int, b : Int, opt : Option[Int]) -> Int {
  let t = (a + 1, b + 2, a + b)
  let (x, _, _) = t
  match opt {
    Some(k) => x + t.1 + k
    None => x + t.2
  }
}

fn p32_inl_helper(a : Int) -> Int {
  let f = fn(b : Int) -> Int { b + a }
  f(a + 2)
}

fn p32_local_clo_name_clash(k : Int) -> Int {
  let __clo0_a = k + 100
  let __clo1_a = k + 200
  let __inl0_a = k + 300
  let f = fn(a : Int) -> Int { a + 1 }
  let r = f(k)
  let r2 = p32_inl_helper(k)
  r + r2 + __clo0_a + __clo1_a + __inl0_a
}

fn p32_decode_6way(k : Int) -> Int {
  if k == 0 { 23 } else if k == 1 { 15 } else if k == 2 { 17 } else if k == 3 { 19 } else if k == 4 { 41 } else if k == 5 { 37 } else { 0 }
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
  io_println(world, "mut:" + mut_probe(3, 8).to_string())
  io_println(world, "optres:" + opt_res_probe().to_string())
  io_println(world, "verify:" + verify_kernel(29, 6, 3).to_string() + "," + release_debug_assert_noop(5).to_string())
  io_println(world, "rc_sb:" + rc_str_bytes("hi", "abcd", 5))
  io_println(world, "rc_sret:" + rc_sret_driver("pion"))
  io_println(world, "rc_flat:" + rc_flat_arr_ops(6).to_string())
  io_println(world, "rc_oe:" + rc_opt_enum_ops("v", 3) + ";" + rc_opt_enum_ops("v", 0))
  io_println(world, "rc_loop:" + rc_partial_match_loop(12).to_string())
  io_println(world, "rc_arr:" + rc_arr_containers("p"))
  io_println(world, "rc_forin:" + rc_for_in_reassign("p"))
  io_println(world, "p23a_sb:" + p23a_sb_and_concat("p", 7))
  io_println(world, "p23a_map:" + p23a_map_all("k"))
  io_println(world, "p23a_move:" + p23a_move_driver("m"))
  io_println(world, "p23a_fsh:" + p23a_flat_shadow(true).to_string() + "," + p23a_flat_shadow(false).to_string())
  let nd : FixedArray[Int] = FixedArray::make(4, 0)
  nd[0] = 1
  nd[1] = 2
  nd[2] = 3
  nd[3] = 4
  let nxs : Array[Int] = [10, 20, 30]
  io_println(world, "p23c_nbce:" + p23c_nested_bce(nd, nxs, 2).to_string() + "," + p23c_nested_bce(nd, [9, 8], 3).to_string())
  io_println(world, "p23d_rc:" + p23d_bce_slow_rc_match(nd, 5).to_string() + "," + p23d_bce_slow_rc_call(nd, 5).to_string())
  io_println(world, "p24_eval:" + p24_eval_order_suite(5))
  io_println(world, "p24b_cast:" + p24b_cast_suite(8))
  io_println(world, "p24b_or:" + p24b_or_and_epi(0, "x") + ";" + p24b_or_and_epi(1, "y") + ";" + p24b_or_and_epi(2, "z") + ";" + p24b_or_and_epi(3, "w"))
  io_println(world, "p24b_u4:" + p24b_even_div_and_unroll4(0))
  io_println(world, "p31_clo:" + p3_closures_suite(25))
  io_println(world, "p31_fnref:" + p3_fnref_peq_suite())
  io_println(world, "p32_sroa:" + p32_sroa_suite(30))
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
      if [ -z "$HITS" ] || [ "$HITS" -lt 60 ]; then
        cat "$STATS" >&2
        echo "FAIL: p145_pir_diff $MODE PIR=1 expected hits>=60, got '$HITS'" >&2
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
  EXPECTED_P24_EVAL="p24_eval:orig_5|t_ok|mutated_5|5,5,88|5|50115|old_5/mid"
  ACTUAL_P24_EVAL=$(grep '^p24_eval:' "$TMP_DIR/out_${MODE}_1.txt" || true)
  if [ "$ACTUAL_P24_EVAL" != "$EXPECTED_P24_EVAL" ]; then
    echo "FAIL: p145_pir_diff $MODE p24_eval expected '$EXPECTED_P24_EVAL', got '$ACTUAL_P24_EVAL'" >&2
    exit 1
  fi
done

if ! cmp -s "$TMP_DIR/out_dev_0.txt" "$TMP_DIR/out_release_1.txt"; then
  diff -u "$TMP_DIR/out_dev_0.txt" "$TMP_DIR/out_release_1.txt" >&2 || true
  echo "FAIL: p145_pir_diff dev PIR=0 vs release PIR=1 mismatch" >&2
  exit 1
fi

# Wasm32 --release differential parity (when node is available).
if [ "$RUN_WASM" = 1 ]; then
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

# Trap / panic / debug_assert / #verify checked-arith line-number parity (PIR=0 vs PIR=1).
cat > "$TMP_DIR/pir_traps.pion" <<'PION'
#verify
fn v_div(a : Int, b : Int) -> Int {
  a / b
}

#verify
fn v_shl(a : Int, s : Int) -> Int {
  a << s
}

fn do_panic(x : Int) -> Int {
  if x < 0 {
    panic("neg_val")
  }
  x
}

fn do_assert(x : Int) -> Int {
  debug_assert(x > 0, "must_pos")
  x + 1
}

fn do_bce_misalign(data : FixedArray[Byte], end_o : Int) -> Int {
  let mut o = 0
  while o < end_o {
    data[o] = 1.to_byte()
    data[o + 1] = 2.to_byte()
    data[o + 2] = 3.to_byte()
    data[o + 3] = 4.to_byte()
    o += 4
  }
  data[0].to_int()
}

fn do_bce_neg_iv0(xs : Array[Int], start : Int, n : Int) -> Int {
  let mut i = start
  let mut s = 0
  while i < n {
    s = s + xs[i]
    i += 1
  }
  s
}

fn do_bce_nested_oob(data : FixedArray[Int], xs : Array[Int], n : Int) -> Int {
  let acc : Array[Int] = []
  let mut s = 0
  let mut i = 0
  while i < n {
    s = s + data[i]
    let mut j = 0
    while j < xs.length() {
      s = s + data[j]
      acc.push(j)
      j += 1
    }
    i += 1
  }
  s + acc.length()
}

fn do_pair_oob(ops : Array[Int], args : Array[Int], start : Int) -> Int {
  let mut pc = start
  let mut acc = 0
  while true {
    let op = ops[pc]
    let arg = args[pc]
    pc = pc + 1
    if op == 1 {
      acc = acc + arg
    } else {
      break
    }
  }
  acc
}

pub fn main(world : World) -> Int {
  let args = world_args(world)
  let mode = if args.length() > 1 { args[1] } else { "" }
  if mode == "div0" {
    io_println(world, v_div(10, 0).to_string())
  } else if mode == "divovf" {
    io_println(world, v_div(-2147483648, -1).to_string())
  } else if mode == "shl" {
    io_println(world, v_shl(1, 32).to_string())
  } else if mode == "panic" {
    io_println(world, do_panic(-1).to_string())
  } else if mode == "assert" {
    io_println(world, do_assert(0).to_string())
  } else if mode == "bce_misalign" {
    let buf = FixedArray::make(14, 0.to_byte())
    io_println(world, do_bce_misalign(buf, 14).to_string())
  } else if mode == "bce_neg_iv0" {
    let xs : Array[Int] = [1, 2, 3, 4]
    io_println(world, do_bce_neg_iv0(xs, -1, 4).to_string())
  } else if mode == "bce_nested_oob" {
    let d = FixedArray::make(2, 1)
    let xs : Array[Int] = [0, 1, 2]
    io_println(world, do_bce_nested_oob(d, xs, 2).to_string())
  } else if mode == "pair_neg" {
    io_println(world, do_pair_oob([1, 0], [5, 0], -1).to_string())
  } else if mode == "pair_a0_oob" {
    io_println(world, do_pair_oob([1, 1], [5, 6, 7], 0).to_string())
  } else if mode == "pair_a1_shorter" {
    io_println(world, do_pair_oob([1, 1, 1], [5, 6], 0).to_string())
  }
  0
}
PION

for PIR in 0 1; do
  TSTATS="$TMP_DIR/trap_stats_${PIR}.err"
  if ! PION_CACHE_DIR="$TMP_DIR/cas_trap_dev_${PIR}" PION_PIR="$PIR" PION_PIR_STATS=1 \
    "$PIONC" build -o "$TMP_DIR/trap_dev_${PIR}" "$TMP_DIR/pir_traps.pion" 2> "$TSTATS"; then
    cat "$TSTATS" >&2
    echo "FAIL: p145_pir_diff traps dev build failed (PIR=$PIR)" >&2
    exit 1
  fi
  if [ "$PIR" = "1" ]; then
    THITS=$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$TSTATS" | head -n 1)
    if [ -z "$THITS" ] || [ "$THITS" -lt 4 ]; then
      cat "$TSTATS" >&2
      echo "FAIL: p145_pir_diff traps PIR=1 expected hits>=4, got '$THITS'" >&2
      exit 1
    fi
  fi
  PION_CACHE_DIR="$TMP_DIR/cas_trap_rel_${PIR}" PION_PIR="$PIR" \
    "$PIONC" build --release -o "$TMP_DIR/trap_rel_${PIR}" "$TMP_DIR/pir_traps.pion"
done

for CASE in div0 divovf shl panic assert bce_misalign bce_neg_iv0 bce_nested_oob pair_neg pair_a0_oob pair_a1_shorter; do
  set +e
  "$TMP_DIR/trap_dev_0" "$CASE" > "$TMP_DIR/t_${CASE}_0.out" 2> "$TMP_DIR/t_${CASE}_0.err"
  RC0=$?
  "$TMP_DIR/trap_dev_1" "$CASE" > "$TMP_DIR/t_${CASE}_1.out" 2> "$TMP_DIR/t_${CASE}_1.err"
  RC1=$?
  set -e
  if [ "$RC0" -eq 0 ] || [ "$RC1" -eq 0 ]; then
    echo "FAIL: p145_pir_diff trap case $CASE unexpectedly exited 0 (rc0=$RC0 rc1=$RC1)" >&2
    exit 1
  fi
  if ! cmp -s "$TMP_DIR/t_${CASE}_0.err" "$TMP_DIR/t_${CASE}_1.err"; then
    diff -u "$TMP_DIR/t_${CASE}_0.err" "$TMP_DIR/t_${CASE}_1.err" >&2 || true
    echo "FAIL: p145_pir_diff trap stderr mismatch on $CASE" >&2
    exit 1
  fi
done

for CASE in bce_misalign bce_neg_iv0 bce_nested_oob pair_neg pair_a0_oob pair_a1_shorter; do
  set +e
  "$TMP_DIR/trap_rel_0" "$CASE" > "$TMP_DIR/tr_${CASE}_0.out" 2> "$TMP_DIR/tr_${CASE}_0.err"
  RC0=$?
  "$TMP_DIR/trap_rel_1" "$CASE" > "$TMP_DIR/tr_${CASE}_1.out" 2> "$TMP_DIR/tr_${CASE}_1.err"
  RC1=$?
  set -e
  if [ "$RC0" -eq 0 ] || [ "$RC1" -eq 0 ]; then
    echo "FAIL: p145_pir_diff --release trap case $CASE unexpectedly exited 0 (rc0=$RC0 rc1=$RC1)" >&2
    exit 1
  fi
  if ! cmp -s "$TMP_DIR/tr_${CASE}_0.err" "$TMP_DIR/tr_${CASE}_1.err"; then
    diff -u "$TMP_DIR/tr_${CASE}_0.err" "$TMP_DIR/tr_${CASE}_1.err" >&2 || true
    echo "FAIL: p145_pir_diff --release trap stderr mismatch on $CASE" >&2
    exit 1
  fi
done

# Under --release, debug_assert(0 > 0, "must_pos") must be a no-op (prints "1", exit 0).
"$TMP_DIR/trap_rel_0" assert | tr -d '\r' > "$TMP_DIR/t_rel_assert_0.out"
"$TMP_DIR/trap_rel_1" assert | tr -d '\r' > "$TMP_DIR/t_rel_assert_1.out"
if ! cmp -s "$TMP_DIR/t_rel_assert_0.out" "$TMP_DIR/t_rel_assert_1.out" || \
   [ "$(cat "$TMP_DIR/t_rel_assert_1.out")" != "1" ]; then
  echo "FAIL: p145_pir_diff --release debug_assert mismatch" >&2
  exit 1
fi

# P3-3: Concrete generic structs, generic enums (phantom/niche/tagged), erased-polymorphic
# calls (incl. mut T, Double/Float/String/Unit, discarded RC returns), monomorphized calls
# (eq/Option/val-struct/trait-bound), and cross-package generic calls with same-named struct
# collision (4x native dev/release + Wasm32 parity).
mkdir -p "$TMP_DIR/p33_ws/pkg_a/src" "$TMP_DIR/p33_ws/pkg_b/src"
cat > "$TMP_DIR/p33_ws/pion.toml" <<'TOML'
[workspace]
members = ["pkg_a", "pkg_b"]
TOML
cat > "$TMP_DIR/p33_ws/pkg_a/pion.toml" <<'TOML'
[package]
name = "pkg_a"
version = "0.1.0"
TOML
cat > "$TMP_DIR/p33_ws/pkg_a/src/lib.pion" <<'PION'
pub struct Collide { a : Int; tag : String }
pub struct ABox[T] { item : T; label : String }
pub struct ACell[T] { mut cur : T; id : Int }
pub val struct ASmall { x : Int; y : Int }
pub enum APhantom[T] { AP0; AP1 }
pub enum AMaybe[T] { AMNone; AMSome(T) }
pub enum AEither[L, R] { ALeft(L); ARight(R); ABoth(L, R) }
pub trait AWeight { fn aweight(self : Self) -> Int }
impl AWeight for Collide { fn aweight(self : Collide) -> Int { self.a * 10 + self.tag.length() } }

pub fn a_id[T](x : T) -> T { x }
pub fn a_swap[T](mut a : T, mut b : T) -> Unit {
  let tmp = a
  a = b
  b = tmp
}
pub fn a_wrap[T](x : T, lbl : String) -> ABox[T] {
  ABox::{ item: x, label: lbl }
}
pub fn a_eq_count[T](xs : Array[T], target : T) -> Int {
  let mut c = 0
  let mut i = 0
  while i < xs.length() {
    if xs[i] == target { c = c + 1 }
    i = i + 1
  }
  c
}
pub fn a_weight_pair[T : AWeight](x : T, y : T) -> Int {
  x.aweight() + y.aweight()
}
pub fn a_opt_or[T](o : Option[T], fallback : T) -> T {
  match o {
    Some(v) => v
    None => fallback
  }
}
pub fn a_small_sum(p : ASmall) -> Int { p.x + p.y }
PION
cat > "$TMP_DIR/p33_ws/pkg_b/pion.toml" <<'TOML'
[package]
name = "pkg_b"
version = "0.1.0"

[dependencies]
pkg_a = { path = "../pkg_a" }
TOML
cat > "$TMP_DIR/p33_ws/pkg_b/src/main.pion" <<'PION'
import "pkg_a"

// Local `Collide` deliberately shares the name of `pkg_a::Collide` (with a DIFFERENT layout:
// packed val struct vs heap RC struct) to test cross-package mono_subst qualification!
val struct Collide { k : Int; m : Int }
impl pkg_a::AWeight for Collide { fn aweight(self : Collide) -> Int { self.k * 7 + self.m } }

struct LocalBox[T] { item : T; extra : String }

fn read_noesc_box(b : LocalBox[String]) -> Int {
  b.item.length() * 13 + b.extra.length()
}

fn run_p33_structs(s : String, k : Int) -> String {
  let ab = pkg_a::a_wrap(k + 3, s + ":lbl")
  let cell : pkg_a::ACell[String] = pkg_a::ACell::{ cur: s, id: k }
  cell.cur = s + "_mut"
  let vp : pkg_a::ASmall = pkg_a::ASmall::{ x: k, y: k * 2 + 1 }
  let nest : LocalBox[pkg_a::ASmall] = LocalBox::{ item: vp, extra: "ok" }
  let stk = read_noesc_box(LocalBox::{ item: s + "!", extra: "stk" })
  ab.item.to_string() + ":" + ab.label + ":" + cell.cur + ":" +
    pkg_a::a_small_sum(nest.item).to_string() + ":" + stk.to_string()
}

fn run_p33_enums(s : String, k : Int) -> String {
  let p0 : pkg_a::APhantom[Int] = if k % 2 == 0 { pkg_a::AP0 } else { pkg_a::AP1 }
  let pv = match p0 { pkg_a::AP0 => 11; pkg_a::AP1 => 22 }
  let m0 : pkg_a::AMaybe[String] = if k > 0 { pkg_a::AMSome(s + "_m") } else { pkg_a::AMNone }
  let mv = match m0 { pkg_a::AMNone => "none"; pkg_a::AMSome(v) => v }
  let e0 : pkg_a::AEither[Int, String] =
    if k == 0 { pkg_a::ALeft(99) }
    else if k == 1 { pkg_a::ARight(s + "_r") }
    else { pkg_a::ABoth(k * 3, s + "_b") }
  let ev = match e0 {
    pkg_a::ALeft(n) => "L:" + n.to_string()
    pkg_a::ARight(t) => "R:" + t
    pkg_a::ABoth(n, t) => "B:" + n.to_string() + ":" + t
  }
  pv.to_string() + "|" + mv + "|" + ev
}

fn run_p33_poly_and_mono(s : String, k : Int) -> String {
  let ri = pkg_a::a_id(k * 5)
  let rd = pkg_a::a_id(k.to_double() + 0.25)
  let rf = pkg_a::a_id(k.to_float() + 0.5)
  let rs = pkg_a::a_id(s + "_id")
  let ru : Unit = pkg_a::a_id(())
  let _ = ru
  // Discarded RC return from erased polymorphic call must release cleanly.
  let _ = pkg_a::a_id(s + "_discard_me")
  // Erased polymorphic `mut T` swap across Int, Double, Float, and RC String.
  let mut ia = k
  let mut ib = k + 10
  pkg_a::a_swap(mut ia, mut ib)
  let mut da = 1.25
  let mut db = 9.75
  pkg_a::a_swap(mut da, mut db)
  let mut fa : Float = 2.5
  let mut fb : Float = 7.5
  pkg_a::a_swap(mut fa, mut fb)
  let mut sa = s + "_1"
  let mut sb = s + "_2"
  pkg_a::a_swap(mut sa, mut sb)
  // Monomorphized calls: eq, Option, trait-bound on BOTH local `Collide` (val) and `pkg_a::Collide` (heap RC)!
  let eq_i = pkg_a::a_eq_count([1, k, 2, k, k], k)
  let eq_s = pkg_a::a_eq_count([s, "z", s], s)
  let opt_i = pkg_a::a_opt_or(if k > 0 { Some(k + 7) } else { None }, -1)
  let opt_s = pkg_a::a_opt_or(if k > 0 { Some(s + "_o") } else { None }, "fb")
  let w_local = pkg_a::a_weight_pair(Collide::{ k: k, m: 3 }, Collide::{ k: k + 1, m: 4 })
  let w_ext = pkg_a::a_weight_pair(pkg_a::Collide::{ a: k, tag: s }, pkg_a::Collide::{ a: 2, tag: "xy" })
  let c_id = pkg_a::a_id(Collide::{ k: k, m: 9 })
  ri.to_string() + "|" + (rd * 100.0).to_int().to_string() + "|" + (rf * 10.0).to_int().to_string() +
    "|" + rs + "|" + ia.to_string() + "," + ib.to_string() +
    "|" + (da * 100.0).to_int().to_string() + "," + (db * 100.0).to_int().to_string() +
    "|" + (fa * 10.0).to_int().to_string() + "," + (fb * 10.0).to_int().to_string() +
    "|" + sa + "," + sb +
    "|" + eq_i.to_string() + "," + eq_s.to_string() +
    "|" + opt_i.to_string() + "," + opt_s +
    "|" + w_local.to_string() + "," + w_ext.to_string() +
    "|" + c_id.k.to_string() + "," + c_id.m.to_string()
}

pub fn main(world : World) -> Int {
  io_println(world, run_p33_structs("hi", 4))
  io_println(world, run_p33_enums("ab", 0))
  io_println(world, run_p33_enums("ab", 1))
  io_println(world, run_p33_enums("ab", 2))
  io_println(world, run_p33_poly_and_mono("go", 0))
  io_println(world, run_p33_poly_and_mono("go", 3))
  0
}
PION

cat > "$TMP_DIR/p33_expected.txt" <<'EOF'
7:hi:lbl:hi_mut:13:42
11|none|L:99
22|ab_m|R:ab_r
11|ab_m|B:6:ab_b
0|25|5|go_id|10,0|975,125|75,25|go_2,go_1|3,2|-1,fb|14,24|0,9
15|325|35|go_id|13,3|975,125|75,25|go_2,go_1|3,2|10,go_o|56,54|3,9
EOF

for MODE in dev release; do
  FLAG=""
  if [ "$MODE" = "release" ]; then
    FLAG="--release"
  fi
  for PIR in 0 1; do
    BIN="$TMP_DIR/p33_${MODE}_${PIR}"
    STATS="$TMP_DIR/p33_stats_${MODE}_${PIR}.err"
    if ! PION_CACHE_DIR="$TMP_DIR/cas_p33_${MODE}_${PIR}" PION_PIR="$PIR" PION_PIR_STATS=1 \
      "$PIONC" build $FLAG -o "$BIN" "$TMP_DIR/p33_ws/pkg_b" 2> "$STATS"; then
      cat "$STATS" >&2
      echo "FAIL: p145_pir_diff P3-3 ($MODE PIR=$PIR) build failed" >&2
      exit 1
    fi
    if [ "$PIR" = "1" ]; then
      # pkg_b has 5 non-generic functions (read_noesc_box, 3x run_p33_*, main) -> all must hit PIR!
      P33_HITS=$(awk '/^\[pir\] hits=/ { split($2,a,"="); h+=a[2] } END { print h+0 }' "$STATS")
      if [ "$P33_HITS" -lt 5 ]; then
        cat "$STATS" >&2
        echo "FAIL: p145_pir_diff P3-3 ($MODE) expected hits>=5, got $P33_HITS" >&2
        exit 1
      fi
    fi
    "$BIN" > "$TMP_DIR/p33_raw_${MODE}_${PIR}.txt"
    tr -d '\r' < "$TMP_DIR/p33_raw_${MODE}_${PIR}.txt" > "$TMP_DIR/p33_out_${MODE}_${PIR}.txt"
    if ! cmp -s "$TMP_DIR/p33_expected.txt" "$TMP_DIR/p33_out_${MODE}_${PIR}.txt"; then
      diff -u "$TMP_DIR/p33_expected.txt" "$TMP_DIR/p33_out_${MODE}_${PIR}.txt" >&2 || true
      echo "FAIL: p145_pir_diff P3-3 ($MODE PIR=$PIR) output mismatch vs expected" >&2
      exit 1
    fi
  done
  if ! cmp -s "$TMP_DIR/p33_out_${MODE}_0.txt" "$TMP_DIR/p33_out_${MODE}_1.txt"; then
    diff -u "$TMP_DIR/p33_out_${MODE}_0.txt" "$TMP_DIR/p33_out_${MODE}_1.txt" >&2 || true
    echo "FAIL: p145_pir_diff P3-3 ($MODE) PIR=0 vs PIR=1 mismatch" >&2
    exit 1
  fi
done
if ! cmp -s "$TMP_DIR/p33_out_dev_0.txt" "$TMP_DIR/p33_out_release_1.txt"; then
  diff -u "$TMP_DIR/p33_out_dev_0.txt" "$TMP_DIR/p33_out_release_1.txt" >&2 || true
  echo "FAIL: p145_pir_diff P3-3 dev vs release mismatch" >&2
  exit 1
fi
if [ "$RUN_WASM" = 1 ]; then
  for PIR in 0 1; do
    WASM="$TMP_DIR/p33_wasm_${PIR}.wasm"
    PION_CACHE_DIR="$TMP_DIR/cas_p33_wasm_${PIR}" PION_PIR="$PIR" \
      "$PIONC" build --release --target wasm32 -o "$WASM" "$TMP_DIR/p33_ws/pkg_b"
    node "$WASM_RT" "$WASM" > "$TMP_DIR/p33_raw_wasm_${PIR}.txt"
    tr -d '\r' < "$TMP_DIR/p33_raw_wasm_${PIR}.txt" > "$TMP_DIR/p33_out_wasm_${PIR}.txt"
    if ! cmp -s "$TMP_DIR/p33_expected.txt" "$TMP_DIR/p33_out_wasm_${PIR}.txt"; then
      diff -u "$TMP_DIR/p33_expected.txt" "$TMP_DIR/p33_out_wasm_${PIR}.txt" >&2 || true
      echo "FAIL: p145_pir_diff P3-3 Wasm32 (PIR=$PIR) output mismatch vs expected" >&2
      exit 1
    fi
  done
  if ! cmp -s "$TMP_DIR/p33_out_dev_0.txt" "$TMP_DIR/p33_out_wasm_1.txt" || \
     ! cmp -s "$TMP_DIR/p33_out_wasm_0.txt" "$TMP_DIR/p33_out_wasm_1.txt"; then
    diff -u "$TMP_DIR/p33_out_dev_0.txt" "$TMP_DIR/p33_out_wasm_1.txt" >&2 || true
    echo "FAIL: p145_pir_diff P3-3 Wasm32 PIR=0/1 vs native mismatch" >&2
    exit 1
  fi
fi

# --- P3-4: Hot-loop storeb peeling, Float/Float32 ctors, borrowed while-cond & LSSetField,
#           static single-copy BCE (including adversarial stale-len trap), and direct short-circuit
#           LSIf/LIte branching (including adversarial short-circuit OOB trap parity) ---
cat > "$TMP_DIR/p34_hot.pion" <<'PION'
struct P34Edge { first_y : Int; mut next : Int; mut tag : String }

fn p34_byte_blend(seed : Int) -> Int {
  let dst = FixedArray::make(8, 0.to_byte())
  let bs = Bytes::new(8)
  let mut i = 0
  while i < 8 {
    let w = (seed * 31 + i * 73) & 0xFFFF
    dst[i] = (w & 0xFF).to_byte()
    bs[i] = ((w ^ 0x5A5A) & 0xFFFF & 0xFF).to_byte()
    i = i + 1
  }
  dst[7] = Float::from_double(-12.5) as Byte
  dst[6] = Float::from_double(999.0) as Byte
  let mut acc = 0
  i = 0
  while i < 8 {
    acc = acc * 131 + dst[i].to_int() * 3 + bs[i].to_int()
    i = i + 1
  }
  acc
}

fn p34_float_ctors(k : Int) -> Int {
  let a = Float::from_int(k)
  let b = Float::from_double(k.to_double() * 0.25 + 1.5)
  let c = Float32::from_int(k - 3)
  let d = Float32::from_double(2.25)
  let e = Float32::from_bits(0x3F800000) // 1.0f
  ((a + b + c + d + e) * 100.0).to_int()
}

fn p34_walk_edges(limit_y : Int) -> Int {
  let edges = [
    P34Edge::{ first_y: 1, next: 1, tag: "e0" },
    P34Edge::{ first_y: 3, next: 2, tag: "e1" },
    P34Edge::{ first_y: 5, next: 3, tag: "e2" },
    P34Edge::{ first_y: 99, next: 3, tag: "e3" },
  ]
  let mut cur = 0
  let mut prev = 0
  let mut steps = 0
  while edges[cur].first_y <= limit_y {
    let nxt = edges[cur].next
    edges[prev].next = nxt
    edges[prev].tag = "v" + steps.to_string()
    prev = cur
    cur = nxt
    steps = steps + 1
  }
  steps * 100 + cur * 10 + edges[0].tag.length() + edges[1].next
}

fn p34_parse_int(s : String) -> Int {
  let mut i = 0
  let mut v = 0
  while i < s.length() {
    let c = s.code_unit_at(i)
    if c < 48 || c > 57 { break }
    v = v * 10 + (c - 48)
    i = i + 1
  }
  v
}

fn p34_short_circuit_range(b0 : Int, flag : Bool, xs : Array[Int], idx : Int) -> Int {
  let want = if b0 >= 194 && b0 <= 223 {
    2
  } else if b0 >= 224 && b0 <= 239 {
    3
  } else if b0 >= 240 && b0 <= 244 {
    4
  } else {
    0
  }
  if !(want == 0) && (flag || xs[idx] > 0) {
    want * 10 + xs[idx]
  } else {
    want
  }
}

pub fn main(world : World) -> Int {
  io_println(world, p34_byte_blend(17).to_string())
  io_println(world, p34_float_ctors(9).to_string())
  io_println(world, p34_walk_edges(5).to_string())
  io_println(world, p34_parse_int("42019xyz").to_string() + ":" + p34_parse_int("").to_string())
  let xs = [5, -2, 11]
  let r1 = p34_short_circuit_range(200, false, xs, 0)
  let r2 = p34_short_circuit_range(230, true, xs, 1)
  let r3 = p34_short_circuit_range(242, false, xs, 1)
  let r4 = p34_short_circuit_range(65, false, xs, 99) // short-circuits before xs[99]!
  io_println(world, r1.to_string() + "," + r2.to_string() + "," + r3.to_string() + "," + r4.to_string())
  0
}
PION

cat > "$TMP_DIR/p34_expected.txt" <<'EOF'
-543663004
2200
335
42019:0
25,28,4,0
EOF

for MODE in dev release; do
  FLAG=""
  if [ "$MODE" = "release" ]; then
    FLAG="--release"
  fi
  for PIR in 0 1; do
    BIN="$TMP_DIR/p34_${MODE}_${PIR}"
    STATS="$TMP_DIR/p34_stats_${MODE}_${PIR}.err"
    if ! PION_CACHE_DIR="$TMP_DIR/cas_p34_${MODE}_${PIR}" PION_PIR="$PIR" PION_PIR_STATS=1 \
      "$PIONC" build $FLAG -o "$BIN" "$TMP_DIR/p34_hot.pion" 2> "$STATS"; then
      cat "$STATS" >&2
      echo "FAIL: p145_pir_diff P3-4 ($MODE PIR=$PIR) build failed" >&2
      exit 1
    fi
    if [ "$PIR" = "1" ]; then
      P34_HITS=$(awk '/^\[pir\] hits=/ { split($2,a,"="); h+=a[2] } END { print h+0 }' "$STATS")
      if [ "$P34_HITS" -lt 5 ]; then
        cat "$STATS" >&2
        echo "FAIL: p145_pir_diff P3-4 ($MODE) expected hits>=5, got $P34_HITS" >&2
        exit 1
      fi
    fi
    "$BIN" > "$TMP_DIR/p34_raw_${MODE}_${PIR}.txt"
    tr -d '\r' < "$TMP_DIR/p34_raw_${MODE}_${PIR}.txt" > "$TMP_DIR/p34_out_${MODE}_${PIR}.txt"
    if ! cmp -s "$TMP_DIR/p34_expected.txt" "$TMP_DIR/p34_out_${MODE}_${PIR}.txt"; then
      diff -u "$TMP_DIR/p34_expected.txt" "$TMP_DIR/p34_out_${MODE}_${PIR}.txt" >&2 || true
      echo "FAIL: p145_pir_diff P3-4 ($MODE PIR=$PIR) output mismatch vs expected" >&2
      exit 1
    fi
  done
done
if [ "$RUN_WASM" = 1 ]; then
  for PIR in 0 1; do
    WASM="$TMP_DIR/p34_wasm_${PIR}.wasm"
    PION_CACHE_DIR="$TMP_DIR/cas_p34_wasm_${PIR}" PION_PIR="$PIR" \
      "$PIONC" build --release --target wasm32 -o "$WASM" "$TMP_DIR/p34_hot.pion"
    node "$WASM_RT" "$WASM" > "$TMP_DIR/p34_raw_wasm_${PIR}.txt"
    tr -d '\r' < "$TMP_DIR/p34_raw_wasm_${PIR}.txt" > "$TMP_DIR/p34_out_wasm_${PIR}.txt"
    if ! cmp -s "$TMP_DIR/p34_expected.txt" "$TMP_DIR/p34_out_wasm_${PIR}.txt"; then
      diff -u "$TMP_DIR/p34_expected.txt" "$TMP_DIR/p34_out_wasm_${PIR}.txt" >&2 || true
      echo "FAIL: p145_pir_diff P3-4 Wasm32 (PIR=$PIR) output mismatch vs expected" >&2
      exit 1
    fi
  done
fi

# Adversarial P3-4 trap parity:
# 1) Stale cached length after `xs.clear()` must STILL trap OOB (must NOT use static_proven BCE).
# 2) Short-circuited `flag || xs[99] > 0` must STILL trap on `xs[99]` inside the `then` branch (no OOB cache leak).
cat > "$TMP_DIR/p34_trap_stale.pion" <<'PION'
fn stale_oob(xs : Array[Int]) -> Int {
  let n = xs.length()
  xs.clear()
  let mut i = 0
  let mut s = 0
  while i < n {
    s = s + xs[i]
    i = i + 1
  }
  s
}
pub fn main(world : World) -> Int {
  io_println(world, stale_oob([1, 2, 3]).to_string())
  0
}
PION

cat > "$TMP_DIR/p34_trap_sc_oob.pion" <<'PION'
fn sc_oob(flag : Bool, xs : Array[Int], idx : Int) -> Int {
  if flag || xs[idx] > 0 {
    xs[idx]
  } else {
    0
  }
}
pub fn main(world : World) -> Int {
  io_println(world, sc_oob(true, [1, 2], 99).to_string())
  0
}
PION

cat > "$TMP_DIR/p34_trap_alias_inl.pion" <<'PION'
fn clear_small(b : Array[Int]) -> Unit { b.clear() }
fn alias_oob_inl(a : Array[Int], b : Array[Int]) -> Int {
  let n = a.length()
  clear_small(b)
  let mut i = 0
  let mut s = 0
  while i < n {
    s = s + a[i]
    i = i + 1
  }
  s
}
pub fn main(world : World) -> Int {
  let xs = [1, 2, 3]
  io_println(world, alias_oob_inl(xs, xs).to_string())
  0
}
PION

cat > "$TMP_DIR/p34_trap_alias_call.pion" <<'PION'
fn clear_big(b : Array[Int], k : Int) -> Int {
  let mut acc = k
  let mut j = 0
  while j < 4 {
    acc = acc * 31 + j
    j = j + 1
  }
  b.clear()
  acc
}
fn alias_oob_call(a : Array[Int], b : Array[Int]) -> Int {
  let n = a.length()
  let _ = clear_big(b, 5)
  let mut i = 0
  let mut s = 0
  while i < n {
    s = s + a[i]
    i = i + 1
  }
  s
}
pub fn main(world : World) -> Int {
  let xs = [1, 2, 3]
  io_println(world, alias_oob_call(xs, xs).to_string())
  0
}
PION

for TSPEC in \
  "p34_trap_stale|pion panic: index 0 out of bounds (len 0)" \
  "p34_trap_sc_oob|pion panic: index 99 out of bounds (len 2)" \
  "p34_trap_alias_inl|pion panic: index 0 out of bounds (len 0)" \
  "p34_trap_alias_call|pion panic: index 0 out of bounds (len 0)"; do
  TNAME="${TSPEC%%|*}"
  TEXPECT="${TSPEC#*|}"
  for PIR in 0 1; do
    TBIN="$TMP_DIR/${TNAME}_${PIR}"
    PION_CACHE_DIR="$TMP_DIR/cas_${TNAME}_${PIR}" PION_PIR="$PIR" \
      "$PIONC" build --release -o "$TBIN" "$TMP_DIR/${TNAME}.pion"
    set +e
    "$TBIN" >/dev/null 2>"$TMP_DIR/${TNAME}_${PIR}.err"
    RC=$?
    set -e
    if [ "$RC" -eq 0 ]; then
      echo "FAIL: p145_pir_diff $TNAME (PIR=$PIR) exited 0 instead of trapping OOB" >&2
      exit 1
    fi
    if ! grep -Fq "$TEXPECT" "$TMP_DIR/${TNAME}_${PIR}.err"; then
      echo "FAIL: p145_pir_diff $TNAME (PIR=$PIR) stderr mismatch: expected '$TEXPECT', got:" >&2
      cat "$TMP_DIR/${TNAME}_${PIR}.err" >&2
      exit 1
    fi
  done
done

}

lowering_cases() {
# P4 Astra R1 P0 regression: flat-array copy `rows[1] = rows[0]` followed by
# `rows.push(...)` and a constant tail must execute `rows.push` on both Native
# and Wasm32 across dev/release and PIR=0/1.
cat > "$TMP_DIR/p4_flat_copy_push.pion" <<'PION'
val struct Row {
  x : Int
  y : Int
  z : Int
}

pub fn change(rows : Array[Row]) -> Int {
  rows[1] = rows[0]
  rows.push(Row::{ x: 8, y: 9, z: 10 })
  7
}

pub fn main(world : World) -> Int {
  let rows : Array[Row] = [Row::{ x: 1, y: 2, z: 3 }, Row::{ x: 4, y: 5, z: 6 }]
  let fs : Array[(Array[Row]) -> Int] = [change]
  let r = fs[0](rows)
  io_println(world, r.to_string() + ":" + rows.length().to_string() + ":" + rows[1].x.to_string() + ":" + rows[2].z.to_string())
  0
}
PION

for PIR in 0 1; do
  for MODE in dev rel; do
    FLAG=""
    [ "$MODE" = "rel" ] && FLAG="--release"
    PBIN="$TMP_DIR/p4_fcp_${PIR}_${MODE}"
    PION_CACHE_DIR="$TMP_DIR/cas_fcp_${PIR}_${MODE}" PION_PIR="$PIR" \
      "$PIONC" build $FLAG -o "$PBIN" "$TMP_DIR/p4_flat_copy_push.pion"
    POUT="$("$PBIN")"
    if [ "$POUT" != "7:3:1:10" ]; then
      echo "FAIL: p4_flat_copy_push native PIR=$PIR $MODE got '$POUT', want '7:3:1:10'" >&2
      exit 1
    fi
    if [ "$RUN_WASM" = 1 ]; then
      PWASM="$TMP_DIR/p4_fcp_${PIR}_${MODE}.wasm"
      PION_CACHE_DIR="$TMP_DIR/cas_fcpw_${PIR}_${MODE}" PION_PIR="$PIR" \
        "$PIONC" build $FLAG --target wasm32 -o "$PWASM" "$TMP_DIR/p4_flat_copy_push.pion"
      WOUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$PWASM")"
      if [ "$WOUT" != "7:3:1:10" ]; then
        echo "FAIL: p4_flat_copy_push wasm32 PIR=$PIR $MODE got '$WOUT', want '7:3:1:10'" >&2
        exit 1
      fi
    fi
  done
done

# P5-1 Astra R1/R2 regressions: mutable-field TRMA, structural/Array Eq TRMA,
# __tco_a_0 name collision, inner-loop return / TCO, base-case closure TCO,
# and fresh heap tuple borrowed-root guard across Native+Wasm32 x dev/rel x PIR=0/1.
cat > "$TMP_DIR/p51_tco_trma_parity.pion" <<'PION'
struct Counter {
  mut v : Int
}

#derive(Eq)
struct Cell {
  mut v : Int
}

fn point(ok : Bool) -> Int {
  if ok { 1 } else { 0 }
}

pub fn read_after(c : Counter, n : Int) -> Int {
  if n <= 0 {
    c.v = 7
    0
  } else {
    read_after(c, n - 1) + c.v
  }
}

pub fn collide(__tco_a_0 : Int, n : Int, x : Int) -> Int {
  if n <= 0 {
    __tco_a_0 + x
  } else {
    collide(__tco_a_0, n - 1, x + __tco_a_0)
  }
}

pub fn inner(n : Int) -> Int {
  for i in 0..<4 {
    if n > 0 {
      return inner(n - 1) + i + 6
    }
  }
  0
}

pub fn loop_tail(n : Int) -> Int {
  for i in 0..<2 {
    if n > 0 {
      return loop_tail(n - 1)
    }
    if i == 1 {
      return 2
    }
  }
  4
}

pub fn choose(n : Int) -> (Int) -> Int {
  if n <= 0 {
    fn(x : Int) { x + n }
  } else {
    choose(n - 1)
  }
}

pub fn fresh_tuple_param(p : (String, Int, String), n : Int) -> Int {
  if n <= 0 {
    p.1
  } else {
    fresh_tuple_param((p.0, p.1 + 1, p.2), n - 1)
  }
}

pub fn score(a : Cell, b : Cell, n : Int) -> Int {
  if n <= 0 {
    a.v = 7
    0
  } else {
    score(a, b, n - 1) + point(a == b)
  }
}

pub fn array_score(a : Array[Int], b : Array[Int], n : Int) -> Int {
  if n <= 0 {
    a[0] = 7
    0
  } else {
    array_score(a, b, n - 1) + point(!(a != b))
  }
}

pub fn main(world : World) -> Int {
  let c = Counter::{ v: 1 }
  let r1 = read_after(c, 3)
  let r2 = collide(11, 3, 0)
  let r3 = inner(3)
  let r4 = loop_tail(200)
  let r5 = choose(200)(7)
  let r6 = fresh_tuple_param(("ab" + "cd", 96, "ef" + "gh"), 3)
  let r7 = score(Cell::{ v: 1 }, Cell::{ v: 7 }, 3)
  let r8 = array_score([1], [7], 3)
  io_println(
    world,
    r1.to_string() + ":" + r2.to_string() + ":" + r3.to_string() + ":" + r4.to_string() + ":" + r5.to_string() + ":" + r6.to_string() + ":" + r7.to_string() + ":" + r8.to_string(),
  )
  0
}
PION

for PIR in 0 1; do
  for MODE in dev rel; do
    FLAG=""
    [ "$MODE" = "rel" ] && FLAG="--release"
    PBIN="$TMP_DIR/p51_tco_${PIR}_${MODE}"
    PION_CACHE_DIR="$TMP_DIR/cas_p51_${PIR}_${MODE}" PION_PIR="$PIR" \
      "$PIONC" build $FLAG -o "$PBIN" "$TMP_DIR/p51_tco_trma_parity.pion"
    POUT="$("$PBIN")"
    if [ "$POUT" != "21:44:18:2:7:99:3:3" ]; then
      echo "FAIL: p51_tco_trma_parity native PIR=$PIR $MODE got '$POUT', want '21:44:18:2:7:99:3:3'" >&2
      exit 1
    fi
    if [ "$RUN_WASM" = 1 ]; then
      PWASM="$TMP_DIR/p51_tco_${PIR}_${MODE}.wasm"
      PION_CACHE_DIR="$TMP_DIR/cas_p51w_${PIR}_${MODE}" PION_PIR="$PIR" \
        "$PIONC" build $FLAG --target wasm32 -o "$PWASM" "$TMP_DIR/p51_tco_trma_parity.pion"
      WOUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$PWASM")"
      if [ "$WOUT" != "21:44:18:2:7:99:3:3" ]; then
        echo "FAIL: p51_tco_trma_parity wasm32 PIR=$PIR $MODE got '$WOUT', want '21:44:18:2:7:99:3:3'" >&2
        exit 1
      fi
    fi
  done
done

# P5-2A parity: World, RtPrim, Ptr, Math, sha256_hex, physical_equal, black_box,
# user-shadowed builtin, and dynamic panic across Native+Wasm32 x dev/rel x PIR=0/1.
cat > "$TMP_DIR/p52a_runtime_ops_parity.pion" <<'PION'
struct Box {
  v : Int
}

fn id_fn(x : Int) -> Int {
  x + 1
}

fn math_abs(x : Double) -> Double {
  x + 100.0
}

fn shadow_local_closure(x : Double) -> Double {
  let math_sqrt = fn(v : Double) -> Double { v + 200.0 }
  math_sqrt(x)
}

pub fn check_ops(w : World) -> String {
  let np = ptr_null()
  let n_ok = if ptr_is_null(np) && ptr_addr(np) == 0L { 1 } else { 0 }
  let buf = ptr_alloc(24L)
  ptr_write_i32(buf, 0L, 42)
  ptr_write_f64(buf, 8L, 2.5)
  ptr_write_f32(buf, 16L, 1.25)
  let vi = ptr_read_i32(buf, 0L)
  let vf64 = ptr_read_f64(buf, 8L)
  let vf32 = ptr_read_f32(buf, 16L)
  ptr_free(buf)
  let m1 = math_sqrt(16.0)
  let m2 = math_pow(2.0, 4.0)
  let m3 = math_round(3.6)
  let sh = math_abs(5.0)
  let sh_clo = shadow_local_closure(3.0)
  let mut da_tag = "ok"
  debug_assert(true, "dyn_" + da_tag)
  let s = "abc"
  let h = sha256_hex(s)
  let h_ok = if h == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" { 1 } else { 0 }
  let bs = Bytes::new(4)
  let xs : Array[Int] = [1, 2]
  let p_ok = if !ptr_is_null(str_data_ptr(s)) && !ptr_is_null(bytes_data_ptr(bs)) && !ptr_is_null(array_data_ptr(xs)) { 1 } else { 0 }
  let b1 = Box::{ v: 1 }
  let b2 = Box::{ v: 1 }
  let f1 : (Int) -> Int = id_fn
  let f2 : (Int) -> Int = id_fn
  let peq = (if physical_equal(b1, b1) { 1 } else { 0 }) +
    (if !physical_equal(b1, b2) { 1 } else { 0 }) +
    (if physical_equal(f1, f2) { 1 } else { 0 })
  let bb = black_box(vi + (vf64 + vf32).to_int() + m1.to_int() + m2.to_int() + m3.to_int() + sh.to_int() + sh_clo.to_int())
  let _ = clock_monotonic_us()
  let _ = env_get(w, "PION_NO_SUCH_VAR_P52A")
  n_ok.to_string() + ":" + h_ok.to_string() + ":" + p_ok.to_string() + ":" + peq.to_string() + ":" + bb.to_string()
}

pub fn main(w : World) -> Int {
  io_println(w, check_ops(w))
  0
}
PION

for PIR in 0 1; do
  for MODE in dev rel; do
    FLAG=""
    [ "$MODE" = "rel" ] && FLAG="--release"
    PBIN="$TMP_DIR/p52a_ops_${PIR}_${MODE}"
    PION_CACHE_DIR="$TMP_DIR/cas_p52a_${PIR}_${MODE}" PION_PIR="$PIR" \
      "$PIONC" build $FLAG -o "$PBIN" "$TMP_DIR/p52a_runtime_ops_parity.pion"
    POUT="$("$PBIN")"
    if [ "$POUT" != "1:1:1:3:377" ]; then
      echo "FAIL: p52a_runtime_ops_parity native PIR=$PIR $MODE got '$POUT', want '1:1:1:3:377'" >&2
      exit 1
    fi
    if [ "$RUN_WASM" = 1 ]; then
      PWASM="$TMP_DIR/p52a_ops_${PIR}_${MODE}.wasm"
      PION_CACHE_DIR="$TMP_DIR/cas_p52aw_${PIR}_${MODE}" PION_PIR="$PIR" \
        "$PIONC" build $FLAG --target wasm32 -o "$PWASM" "$TMP_DIR/p52a_runtime_ops_parity.pion"
      WOUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$PWASM")"
      if [ "$WOUT" != "1:1:1:3:377" ]; then
        echo "FAIL: p52a_runtime_ops_parity wasm32 PIR=$PIR $MODE got '$WOUT', want '1:1:1:3:377'" >&2
        exit 1
      fi
    fi
  done
done

# Dynamic panic message parity (PIR=0 vs PIR=1)
cat > "$TMP_DIR/p52a_dyn_panic.pion" <<'PION'
pub fn boom(tag : String) -> Int {
  panic("dyn_" + tag)
}

pub fn main(w : World) -> Int {
  let _ = w
  boom("p52a")
}
PION

for PIR in 0 1; do
  PBIN="$TMP_DIR/p52a_dp_${PIR}"
  PION_CACHE_DIR="$TMP_DIR/cas_p52a_dp_${PIR}" PION_PIR="$PIR" \
    "$PIONC" build --release -o "$PBIN" "$TMP_DIR/p52a_dyn_panic.pion"
  set +e
  "$PBIN" >/dev/null 2>"$TMP_DIR/p52a_dp_${PIR}.err"
  RC=$?
  set -e
  if [ "$RC" -eq 0 ]; then
    echo "FAIL: p52a_dyn_panic PIR=$PIR exited 0 instead of panicking" >&2
    exit 1
  fi
  if ! grep -Fq "dyn_p52a" "$TMP_DIR/p52a_dp_${PIR}.err"; then
    echo "FAIL: p52a_dyn_panic PIR=$PIR missing 'dyn_p52a' in stderr:" >&2
    cat "$TMP_DIR/p52a_dp_${PIR}.err" >&2
    exit 1
  fi
done

# P5-2A R2 regression parity (PIR=0 vs PIR=1):
#   1. Dynamic debug_assert left-to-right eval order (cond snapshot before msg mutates heap)
#   2. Implicit World inside closure that captured World
#   3. Nonlocal call resolution when a local binding (TParam or Int) shadows a package fn
cat > "$TMP_DIR/p52a_r2_parity.pion" <<'PION'
struct Flag { mut ok : Bool }
fn mut_msg(f : Flag) -> String {
  f.ok = false
  "changed"
}
fn Flag::length(self : Flag) -> String {
  self.ok = false
  "changed_method"
}
fn check_da(f : Flag) -> Int {
  debug_assert(f.ok, mut_msg(f))
  if f.ok { 1 } else { 0 }
}
fn check_da_method(f : Flag) -> Int {
  debug_assert(f.ok, f.length())
  if f.ok { 1 } else { 0 }
}
struct CounterR2 { mut n : Int }
fn CounterR2::length(self : CounterR2) -> Int {
  self.n = 2
  1
}
fn check_peq_method(c : CounterR2) -> Int {
  if physical_equal(c.n, c.length()) { 1 } else { 0 }
}
fn count_world(w : World) -> () -> Int {
  fn() -> Int {
    let a = world_argc(w)
    let b = world_argc()
    a * 10 + b
  }
}
fn READ() -> Int { 42 }
fn bad() -> Int { 99 }
trait Tag { fn tag(self) -> Int }
impl Tag for Int { fn tag(self) -> Int { self } }
fn r14_let[U : Tag, T](u : U, x : T) -> Int {
  let _ = u.tag()
  let READ : T = x
  let _ = READ
  READ()
}
fn r16[F](x : F) -> Int {
  let READ = x
  let _ = READ
  READ()
}
fn r17[F](x : F, y : Int = { let READ = x; let _ = READ; READ() }) -> Int {
  let _ = x
  y
}
fn r18() -> Int {
  let READ = 0
  let _ = READ
  READ()
}
fn r19() -> Int {
  let c = fn(READ : Int) -> Int { let _ = READ; READ() }
  c(0)
}
pub fn main(w : World) -> Int {
  let da = check_da(Flag::{ ok: true })
  let dam = check_da_method(Flag::{ ok: true })
  let peq = check_peq_method(CounterR2::{ n: 1 })
  let f = count_world(w)
  let wc = f()
  let ns = r14_let(1, bad).to_string() + ":" +
    r16(bad).to_string() + ":" +
    r17(bad).to_string() + ":" +
    r18().to_string() + ":" +
    r19().to_string()
  io_println(w, da.to_string() + ":" + dam.to_string() + ":" + peq.to_string() + "|" + wc.to_string() + "|" + ns)
  0
}
PION

for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  for PIR in 0 1; do
    RBIN="$TMP_DIR/p52a_r2_${PIR}_${MODE}"
    PION_CACHE_DIR="$TMP_DIR/cas_p52a_r2_${PIR}_${MODE}" PION_PIR="$PIR" \
      "$PIONC" build $FLAG -o "$RBIN" "$TMP_DIR/p52a_r2_parity.pion"
    "$RBIN" a b > "$TMP_DIR/p52a_r2_${PIR}_${MODE}.out"
  done
  if ! cmp -s "$TMP_DIR/p52a_r2_0_${MODE}.out" "$TMP_DIR/p52a_r2_1_${MODE}.out"; then
    echo "FAIL: p52a_r2_parity $MODE PIR=0 vs PIR=1 mismatch:" >&2
    diff -u "$TMP_DIR/p52a_r2_0_${MODE}.out" "$TMP_DIR/p52a_r2_1_${MODE}.out" >&2 || true
    exit 1
  fi
  WANT_R2="$(if [ "$MODE" = "dev" ]; then echo "0:0:1|33|42:42:42:42:42"; else echo "1:1:1|33|42:42:42:42:42"; fi)"
  GOT_R2="$(cat "$TMP_DIR/p52a_r2_1_${MODE}.out")"
  if [ "$GOT_R2" != "$WANT_R2" ]; then
    echo "FAIL: p52a_r2_parity $MODE got '$GOT_R2', want '$WANT_R2'" >&2
    exit 1
  fi
done

# Boxed Option[T] Array.pop() None ABI parity (PIR=0 vs PIR=1, Native dev/rel + Wasm32):
# Regression for Invar ui_effect SIGSEGV where Array[() -> Unit].pop() on an empty array
# returned literal 0 instead of $pion_none_hdr + 24.
cat > "$TMP_DIR/p_array_pop_boxed_none.pion" <<'PION'
enum NicheOptPop {
  NPNone
  NPSome(String)
}

fn run_pop(xs : Array[() -> Unit], done : () -> Unit) -> Unit {
  match xs.pop() {
    None => done()
    Some(f) => { f(); run_pop(xs, done) }
  }
}

fn closure_case() -> Int {
  let mut c = 0
  let fs_empty : Array[() -> Unit] = []
  run_pop(fs_empty, fn() -> Unit { c = c + 1 })
  let fs_two : Array[() -> Unit] = [fn() -> Unit { c = c + 10 }, fn() -> Unit { c = c + 100 }]
  run_pop(fs_two, fn() -> Unit { c = c + 1000 })
  c
}

pub fn main(w : World) -> Int {
  let c = closure_case()

  let a64 : Array[Int64] = [42L]
  let p64_1 = a64.pop().unwrap_or(-1L)
  let p64_2 = a64.pop().unwrap_or(-2L)

  let au64 : Array[UInt64] = [7UL]
  let pu_1 = match au64.pop() { Some(v) => v.to_int(); None => -1 }
  let pu_2 = match au64.pop() { Some(v) => v.to_int(); None => -2 }

  let ad : Array[Double] = [3.5]
  let pd_1 = ad.pop().unwrap_or(-1.0)
  let pd_2 = ad.pop().unwrap_or(-2.0)

  let ao : Array[Option[Int]] = [Some(9), None]
  let po_1 = match ao.pop() { Some(None) => 1; _ => 0 }
  let po_2 = match ao.pop() { Some(Some(v)) => v; _ => 0 }
  let po_3 = match ao.pop() { None => 1; _ => 0 }

  let ar : Array[Result[Int, String]] = [Ok(5)]
  let pr_1 = match ar.pop() { Some(Ok(v)) => v; _ => 0 }
  let pr_2 = match ar.pop() { None => 1; _ => 0 }

  let an : Array[NicheOptPop] = [NPSome("hi"), NPNone]
  let pn_1 = match an.pop() { Some(NPNone) => 1; _ => 0 }
  let pn_2 = match an.pop() { Some(NPSome(s)) => s.length(); _ => 0 }
  let pn_3 = match an.pop() { None => 1; _ => 0 }

  let astr : Array[String] = ["ab"]
  let ps_1 = astr.pop().unwrap_or("x")
  let ps_2 = astr.pop().unwrap_or("z")

  let ai : Array[Int] = [8]
  let pi_1 = ai.pop().unwrap_or(-1)
  let pi_2 = ai.pop().unwrap_or(-2)

  io_println(
    w,
    c.to_string() + "|" +
    p64_1.to_string() + ":" + p64_2.to_string() + "|" +
    pu_1.to_string() + ":" + pu_2.to_string() + "|" +
    pd_1.to_int().to_string() + ":" + pd_2.to_int().to_string() + "|" +
    po_1.to_string() + ":" + po_2.to_string() + ":" + po_3.to_string() + "|" +
    pr_1.to_string() + ":" + pr_2.to_string() + "|" +
    pn_1.to_string() + ":" + pn_2.to_string() + ":" + pn_3.to_string() + "|" +
    ps_1 + ":" + ps_2 + "|" +
    pi_1.to_string() + ":" + pi_2.to_string(),
  )
  0
}
PION

WANT_POP="1111|42:-2|7:-2|3:-2|1:9:1|5:1|1:2:1|ab:z|8:-2"
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  for PIR in 0 1; do
    PBIN="$TMP_DIR/p_pop_${PIR}_${MODE}"
    PSSA="$TMP_DIR/p_pop_${PIR}_${MODE}.ssa"
    PION_CACHE_DIR="$TMP_DIR/cas_pop_${PIR}_${MODE}" PION_PIR="$PIR" \
      "$PIONC" build $FLAG --emit-ssa "$PSSA" -o "$PBIN" "$TMP_DIR/p_array_pop_boxed_none.pion"
    if [ "$PIR" = "1" ]; then
      PIR_POPS="$(grep -c '^@pir_pop_n_' "$PSSA" || true)"
      if [ "$PIR_POPS" -lt 19 ]; then
        echo "FAIL: p_array_pop_boxed_none $MODE expected >=19 PIR @pir_pop_n_ sites (run_pop + 18 in main), got $PIR_POPS" >&2
        exit 1
      fi
    fi
    GOT_POP="$("$PBIN")"
    if [ "$GOT_POP" != "$WANT_POP" ]; then
      echo "FAIL: p_array_pop_boxed_none native $MODE PIR=$PIR got '$GOT_POP', want '$WANT_POP'" >&2
      exit 1
    fi
  done
  if [ "$RUN_WASM" = 1 ]; then
    PWASM="$TMP_DIR/p_pop_1_${MODE}.wasm"
    PION_CACHE_DIR="$TMP_DIR/cas_popw_${MODE}" PION_PIR=1 \
      "$PIONC" build $FLAG --target wasm32 -o "$PWASM" "$TMP_DIR/p_array_pop_boxed_none.pion"
    GOT_WPOP="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$PWASM")"
    if [ "$GOT_WPOP" != "$WANT_POP" ]; then
      echo "FAIL: p_array_pop_boxed_none wasm32 $MODE got '$GOT_WPOP', want '$WANT_POP'" >&2
      exit 1
    fi
  fi
done

# P5-2B: Views (StrView/BytesView), String/Bytes extra methods (incl. slice.to_string fusion),
# and Concurrency (AtomicInt/Mutex/Channel/scope/spawn, inline scope early return, nested scope,
# spawn early return, indirect scope, deep-freeze RC captures across threads).
cat > "$TMP_DIR/p52b_vc.pion" <<'PION'
struct Msg {
  label : String
  nums : ImmArray[Int]
}

fn check_views_str_bytes() -> String {
  let sv = "  alpha,beta  ".as_view().trim()
  let eq_ok = if sv == "alpha,beta".as_view() && sv != "gamma".as_view() && sv.eq_str("alpha,beta") { 1 } else { 0 }
  let sw_ew = if sv.starts_with("alpha") && sv.ends_with("beta") { 1 } else { 0 }
  let comma = sv.index_of_byte(b',')
  let sub = sv.subview(0, comma).to_string()
  let b = Bytes::new(8)
  b.copy_from_string(0, "01234567", 0, 8)
  let s_fused = b.slice(2, 6).to_string() + ":" + b.slice(-3, 2).to_string() + ":" + b.slice(6, 3).to_string()
  let bv = b.view(1, 5)
  let bv_eq = if bv == "1234".to_bytes().as_view() && !bv.is_empty() { 1 } else { 0 }
  let r16 = bv.read_u16_le(0) + b.read_u16_be(0)
  let d = Bytes::new(4)
  bv.blit_to(d, 0, 0, 4)
  let d2 = Bytes::new(4)
  b.blit_to(d2, 4, 0, 4)
  let cat = d.concat(d2).to_string()
  let parsed = "42".to_int().unwrap_or(0) + "-10".to_int64().unwrap_or(0L).to_int() + "3.0".to_double().unwrap_or(0.0).to_int()
  let rep = "a,b,a".replace("a", "x")
  let sp_n = "p:q:r".split(":").length()
  let idx_s = "abcdef".index_of("cd")
  eq_ok.to_string() + "," + sw_ew.to_string() + "," + comma.to_string() + "," + sub + "|" +
    s_fused + "|" + bv_eq.to_string() + "," + r16.to_string() + "," + cat + "|" +
    parsed.to_string() + "," + rep + "," + sp_n.to_string() + "," + idx_s.to_string()
}

fn run_scope_early(w : World, early : Bool) -> Int {
  let acc = AtomicInt::new(0)
  scope(w, fn(s : Scope) -> Unit {
    let tag = "local_" + early.to_string()
    spawn(s, fn() -> Unit {
      if early {
        let _ = acc.fetch_add(tag.length())
        return
      }
      let _ = acc.fetch_add(tag.length() + 10)
    })
    if early {
      return
    }
    let _ = acc.fetch_add(100)
  })
  acc.load()
}

fn check_concurrency(w : World) -> String {
  let e1 = run_scope_early(w, true)
  let e2 = run_scope_early(w, false)
  let acc = AtomicInt::new(0)
  let m : Mutex[String] = Mutex::new("seed")
  let ch : Channel[Msg] = Channel::new(4)
  let payload = Msg::{ label: "hello_mt", nums: ImmArray::from_array([1, 2, 3, 4]) }
  scope(w, fn(s1 : Scope) -> Unit {
    scope(w, fn(s2 : Scope) -> Unit {
      spawn(s2, fn() -> Unit {
        let _ = ch.send(payload)
        let _ = acc.fetch_add(payload.nums.length())
      })
      return
    })
    let cur = m.with_lock(fn(v : String) -> Int { v.length() })
    let _ = acc.fetch_add(cur)
    let _ = m.lock()
    m.set("updated")
    m.unlock()
  })
  let ind : (Scope) -> Unit = fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit { let _ = acc.fetch_add(50) })
  }
  scope(w, ind)
  let got_msg = match ch.recv_timeout(100L) {
    Ok(Some(v)) => v.label + ":" + v.nums.length().to_string()
    _ => "bad"
  }
  let empty_rc = match ch.try_recv() {
    Err(_) => 1
    _ => 0
  }
  ch.close()
  let closed_rc = match ch.recv() {
    None => 1
    Some(_) => 0
  }
  let m_final = m.with_lock(fn(v : String) -> String { v })
  e1.to_string() + "," + e2.to_string() + "," + acc.load().to_string() + "|" +
    got_msg + "," + empty_rc.to_string() + "," + closed_rc.to_string() + "," + m_final
}

pub fn main(w : World) -> Int {
  io_println(w, check_views_str_bytes() + "||" + check_concurrency(w))
  0
}
PION

WANT_P52B="1,1,5,alpha|2345:01:|1,25186,12344567|35,x,b,x,3,2||10,121,58|hello_mt:4,1,1,updated"
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  for PIR in 0 1; do
    VBIN="$TMP_DIR/p52b_${PIR}_${MODE}"
    VSTATS="$TMP_DIR/p52b_${PIR}_${MODE}.err"
    if ! PION_CACHE_DIR="$TMP_DIR/cas_p52b_${PIR}_${MODE}" PION_PIR="$PIR" PION_PIR_STATS=1 \
      "$PIONC" build $FLAG -o "$VBIN" "$TMP_DIR/p52b_vc.pion" 2> "$VSTATS"; then
      cat "$VSTATS" >&2
      echo "FAIL: p52b_vc build failed ($MODE PIR=$PIR)" >&2
      exit 1
    fi
    if [ "$PIR" = "1" ]; then
      VFALLS="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$VSTATS" | head -n 1)"
      if [ "$VFALLS" != "0" ]; then
        cat "$VSTATS" >&2
        echo "FAIL: p52b_vc $MODE PIR=1 expected fallbacks=0, got '$VFALLS'" >&2
        exit 1
      fi
    fi
    GOT_V="$("$VBIN")"
    if [ "$GOT_V" != "$WANT_P52B" ]; then
      echo "FAIL: p52b_vc native $MODE PIR=$PIR got '$GOT_V', want '$WANT_P52B'" >&2
      exit 1
    fi
  done
  if [ "$RUN_WASM" = 1 ]; then
    VWASM="$TMP_DIR/p52b_1_${MODE}.wasm"
    PION_CACHE_DIR="$TMP_DIR/cas_p52bw_${MODE}" PION_PIR=1 \
      "$PIONC" build $FLAG --target wasm32 -o "$VWASM" "$TMP_DIR/p52b_vc.pion"
    GOT_WV="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$VWASM")"
    if [ "$GOT_WV" != "$WANT_P52B" ]; then
      echo "FAIL: p52b_vc wasm32 $MODE got '$GOT_WV', want '$WANT_P52B'" >&2
      exit 1
    fi
  fi
done

# P5-3A: 100% self-host PIR coverage features (mutable-cell closures incl. RC + mut params +
# loop-scoped cells + nested closures + adopt-if-frozen across scope/spawn, TString relops,
# Array.sort/join/contains w/ custom Eq mutating array, String[idx], Double/Float/Char/radix
# to_string, >8-elem tuples with RC slots, untyped Result/Option/Tuple branch refinement).
cat > "$TMP_DIR/p53a_all.pion" <<'PION'
struct BoxKey {
  id : Int
  tag : String
}

struct MutBox {
  mut n : Int
}

struct ValCell {
  n : Int
}

struct CellHolder {
  mut item : ValCell
}

fn ValCell::replace(mut self : ValCell, run : () -> Unit) -> Unit {
  run()
  self = ValCell::{ n: 7 }
}

fn add_mut_int(mut x : Int, delta : Int) -> Unit {
  x = x + delta
}

fn run_then_set_mut(mut n : Int, f : () -> Unit) -> Unit {
  f()
  n = 7
}

impl Eq for BoxKey {
  fn equal(self : BoxKey, other : BoxKey) -> Bool {
    self.id == other.id
  }
}

fn check_str_arr_fmt() -> String {
  let rel =
    (if "abc" < "abd" { 1 } else { 0 }) +
    (if "abc" <= "abc" { 2 } else { 0 }) +
    (if "abd" > "abc" { 4 } else { 0 }) +
    (if "abc" >= "abc" { 8 } else { 0 }) +
    (if "abd" < "abc" { 16 } else { 0 })
  let cu = "hello"[1]
  let nums : Array[Int] = [9, 2, 7, 1, 5, 2]
  nums.sort()
  let strs : Array[String] = ["pear", "apple", "banana"]
  strs.sort()
  let has_s = if strs.contains("banana") && !strs.contains("fig") { 1 } else { 0 }
  let fa = FixedArray::from_array(strs)
  let has_fi = if fa.contains("apple") && !fa.contains("fig") { 1 } else { 0 }
  let joined = strs.join("/") + "|" + has_fi.to_string()
  let ks : Array[BoxKey] = [BoxKey::{ id: 1, tag: "a" }, BoxKey::{ id: 2, tag: "b" }]
  let has_k = if ks.contains(BoxKey::{ id: 2, tag: "x" }) && !ks.contains(BoxKey::{ id: 3, tag: "y" }) { 1 } else { 0 }
  let fmts = (255).to_string(radix=16) + "," + (-31L).to_string(radix=16) + "," + (42U).to_string(radix=2) + "," + (1.5).to_string() + "," + (2.5f).to_string() + "," + 'Q'.to_string()
  rel.to_string() + ":" + cu.to_string() + ":" + nums[0].to_string() + "-" + nums[5].to_string() + ":" + has_s.to_string() + ":" + joined + ":" + has_k.to_string() + ":" + fmts
}

fn mk_t9(n : Int, s : String) -> (Int, String, Int, String, Int, String, Int, String, Int) {
  (n, s + "0", n + 1, s + "1", n + 2, s + "2", n + 3, s + "3", n + 4)
}

fn pass_str_and_run(s : String, f : () -> Unit) -> String {
  f()
  s
}

fn bump_mut_args(mut x : Int, mut s : String, d : Int) -> Int {
  x = x + d
  s = s + "_m" + d.to_string()
  x
}

fn check_mut_closures(w : World) -> String {
  // 1. Nested closures + RC string cell read across mutating call (UAF regression check).
  let mut s = "seed"
  let mut n = 10
  let outer = fn(k : Int) -> Int {
    let inner = fn() -> Unit {
      n = n + k
      s = s + "_" + k.to_string()
    }
    inner()
    n
  }
  let r1 = outer(5)
  let snap = pass_str_and_run(s, fn() -> Unit { s = "clobbered_by_cb" })
  // 2. Loop-scoped mutable-cell closures: distinct cell per iteration.
  let fns : Array[() -> Int] = []
  let mut i = 0
  while i < 3 {
    let mut cell = i * 100
    let mut lbl = "i" + i.to_string()
    fns.push(fn() -> Int {
      cell = cell + 1
      lbl = lbl + "!"
      cell + lbl.length()
    })
    i = i + 1
  }
  let l0 = (fns[0])()
  let l1 = (fns[1])()
  let l2 = (fns[2])()
  let l0b = (fns[0])()
  // 3. Boxed mut cell passed by `mut` (AMut) both outside and inside a closure + LSCall assign.
  let mut mx = 1
  let mut ms = "p1"
  let bump_in = fn(d : Int) -> Int {
    mx = bump_mut_args(mut mx, mut ms, d)
    mx
  }
  let mr1 = bump_in(3)
  let mr2 = bump_mut_args(mut mx, mut ms, 4)
  // 4. Cross-thread sharing via Mutex + AtomicInt inside scope/spawn.
  let shared : Mutex[String] = Mutex::new("init")
  let scnt = AtomicInt::new(0)
  let worker = fn() -> Unit {
    let cur = scnt.fetch_add(7)
    let _ = shared.lock()
    shared.set("from_thread_" + cur.to_string())
    shared.unlock()
  }
  scope(w, fn(sc : Scope) -> Unit {
    spawn(sc, worker)
  })
  let shared_final = shared.with_lock(fn(v : String) -> String { v })
  // 5. Untyped Option/Result/Tuple branch refinement + >8-elem tuple.
  let (t0, t1, _, _, _, _, _, t7, t8) = mk_t9(10, "k")
  let opt_res : Result[(Int, Option[String]), String] = if r1 > 0 {
    Ok((t0 + t8, None))
  } else {
    Err("nope")
  }
  let refined = match opt_res {
    Ok((v, None)) => v.to_string() + ":" + t1 + ":" + t7
    _ => "bad"
  }
  r1.to_string() + "," + snap + "," + s + "|" +
    l0.to_string() + "," + l1.to_string() + "," + l2.to_string() + "," + l0b.to_string() + "|" +
    mr1.to_string() + ":" + mr2.to_string() + ":" + mx.to_string() + ":" + ms + "|" +
    shared_final + ":" + scnt.load().to_string() + "|" + refined
}

fn add2_eval(a : Int, b : Int) -> Int {
  a + b
}

fn check_p53a_eval_and_bce() -> String {
  // 1. Left-to-right eval order when an earlier arg reads a `let mut` local mutated
  //    by a closure invoked in a later arg (must snapshot `x` before calling closure).
  let mut x = 10
  let set_x = fn() -> Int {
    x = 20
    3
  }
  let lr = add2_eval(x, set_x())
  // 2. BCE loop upper bound captured by a closure (`boxed_mut_vars` must not be read as raw slot).
  let mut lim = 4
  let touch_lim = fn() -> Int {
    lim = lim + 0
    lim
  }
  let fa = FixedArray::from_array([10, 20, 30, 40])
  let mut i = 0
  let mut sum = 0
  while i < lim {
    sum = sum + fa[i]
    i = i + 1
  }
  let _ = touch_lim()
  // 3. LHS receiver evaluated before RHS/index when a closure rebinds the root variable.
  let aa : Array[Int] = [1]
  let ab : Array[Int] = [2]
  let mut atarget = aa
  let achange = fn() -> Int { atarget = ab; 7 }
  atarget[0] = achange()
  let ba = MutBox::{ n: 1 }
  let bb = MutBox::{ n: 2 }
  let mut btarget = ba
  let bchange = fn() -> Int { btarget = bb; 7 }
  btarget.n = bchange()
  let ca : Array[Int] = [10]
  let cb : Array[Int] = [20]
  let mut ctarget = ca
  let cchange = fn() -> Int { ctarget = cb; 5 }
  ctarget[0] += cchange()
  let da = MutBox::{ n: 10 }
  let db = MutBox::{ n: 20 }
  let mut dtarget = da
  let dchange = fn() -> Int { dtarget = db; 5 }
  dtarget.n += dchange()
  let ea : Array[Int] = [3]
  let eb : Array[Int] = [4]
  let mut etarget = ea
  let eidx = fn() -> Int { etarget = eb; 0 }
  etarget[eidx()] = 9
  // 4. `mut` call-arg / `mut self` write-back pins target container/object at argument eval time.
  let ma : Array[Int] = [1]
  let mb : Array[Int] = [2]
  let mut mtarget = ma
  let mchange = fn() -> Int { mtarget = mb; 6 }
  add_mut_int(mut mtarget[0], mchange())
  let fa2 = MutBox::{ n: 1 }
  let fb2 = MutBox::{ n: 2 }
  let mut ftarget = fa2
  let fchange = fn() -> Unit { ftarget = fb2 }
  run_then_set_mut(mut ftarget.n, fchange)
  let ha = CellHolder::{ item: ValCell::{ n: 1 } }
  let hb = CellHolder::{ item: ValCell::{ n: 2 } }
  let mut htarget = ha
  let hchange = fn() -> Unit { htarget = hb }
  htarget.item.replace(hchange)
  lr.to_string() + ":" + x.to_string() + ":" + sum.to_string() + ":" +
    (aa[0] * 10 + ab[0]).to_string() + ":" +
    (ba.n * 10 + bb.n).to_string() + ":" +
    (ca[0] * 100 + cb[0]).to_string() + ":" +
    (da.n * 100 + db.n).to_string() + ":" +
    (ea[0] * 10 + eb[0]).to_string() + ":" +
    (ma[0] * 10 + mb[0]).to_string() + ":" +
    (fa2.n * 10 + fb2.n).to_string() + ":" +
    (ha.item.n * 10 + hb.item.n).to_string()
}

fn p53a_remember(x : Int, cb : () -> Int = fn() -> Int { x }) -> () -> Int {
  cb
}

fn p53a_remember_chain(x : Int, y : Int = x, cb : () -> Int = fn() -> Int { y }) -> () -> Int {
  cb
}

struct P53aRec {
  v : Int
}

fn P53aRec::remember_self(self : P53aRec, cb : () -> Int = fn() -> Int { self.v }) -> () -> Int {
  cb
}

fn check_for_range_closures() -> String {
  // 1. Exact Invar nested-closure `for i in 0..<n` repro
  let out1 : Array[() -> Int] = []
  let build1 = fn() -> Unit {
    for i in 0..<3 {
      let run_a = fn(cb : () -> Unit) -> Unit { cb() }
      run_a(fn() -> Unit {
        out1.push(fn() -> Int { i })
      })
    }
  }
  build1()
  let r1 = out1[0]().to_string() + "," + out1[1]().to_string() + "," + out1[2]().to_string()

  // 2. Inclusive `0..=3` inside nested closure
  let out2 : Array[() -> Int] = []
  let build2 = fn() -> Unit {
    for i in 0..=3 {
      let run_b = fn(cb : () -> Unit) -> Unit { cb() }
      run_b(fn() -> Unit {
        out2.push(fn() -> Int { i })
      })
    }
  }
  build2()
  let r2 = out2[0]().to_string() + "," + out2[1]().to_string() + "," + out2[2]().to_string() + "," + out2[3]().to_string()

  // 3. `for i in 0..<4` with `continue` + per-iteration `let mut`
  let out3 : Array[() -> Int] = []
  let build3 = fn() -> Unit {
    for i in 0..<4 {
      if i == 1 {
        continue
      }
      let mut x = i
      out3.push(fn() -> Int {
        x = x + 10
        x
      })
    }
  }
  build3()
  let r3 = out3[0]().to_string() + "," + out3[1]().to_string() + "," + out3[2]().to_string()

  // 4. `for k, v in xs` inside closure + direct top-level `for i in 0..<3`
  let out4 : Array[() -> String] = []
  let xs = ["a", "b", "c"]
  let build4 = fn() -> Unit {
    for k, v in xs {
      out4.push(fn() -> String { k.to_string() + ":" + v })
    }
  }
  build4()
  let out5 : Array[() -> Int] = []
  for i in 0..<3 {
    out5.push(fn() -> Int { i })
  }

  // 5. Default-argument closures expanded inside `for i in 0..<n` (no syntactic closure in loop body),
  //    chained default arg, by-value receiver default closure, and mutable local `while`.
  let out6 : Array[() -> Int] = []
  let out7 : Array[() -> Int] = []
  let out8 : Array[() -> Int] = []
  let out9 : Array[() -> Int] = []
  let build5 = fn() -> Unit {
    for i in 0..<3 {
      out6.push(p53a_remember(i))
      out7.push(p53a_remember_chain(i))
    }
    let mut rec = P53aRec::{ v: 10 }
    let mut m = 0
    while m < 3 {
      out8.push(rec.remember_self())
      out9.push(p53a_remember(m))
      rec = P53aRec::{ v: rec.v + 1 }
      m = m + 1
    }
  }
  build5()
  let r4 = out4[0]() + "," + out4[1]() + "," + out4[2]()
  let r5 = out5[0]().to_string() + "," + out5[1]().to_string() + "," + out5[2]().to_string()
  let r6 = out6[0]().to_string() + "," + out6[1]().to_string() + "," + out6[2]().to_string()
  let r7 = out7[0]().to_string() + "," + out7[1]().to_string() + "," + out7[2]().to_string()
  let r8 = out8[0]().to_string() + "," + out8[1]().to_string() + "," + out8[2]().to_string()
  let r9 = out9[0]().to_string() + "," + out9[1]().to_string() + "," + out9[2]().to_string()
  r1 + ";" + r2 + ";" + r3 + ";" + r4 + ";" + r5 + ";" + r6 + ";" + r7 + ";" + r8 + ";" + r9
}

pub fn main(w : World) -> Int {
  io_println(w, check_str_arr_fmt() + "||" + check_mut_closures(w) + "||" + check_p53a_eval_and_bce() + "||" + check_for_range_closures())
  0
}
PION

WANT_P53A="15:101:1-9:1:apple/banana/pear|1:1:ff,-1f,101010,1.5,2.5,Q||15,seed_5,clobbered_by_cb|4,104,204,6|4:8:8:p1_m3_m4|from_thread_0:7|24:k0:k3||13:20:100:72:72:1520:1520:94:72:72:72||0,1,2;0,1,2,3;10,12,13;0:a,1:b,2:c;0,1,2;0,1,2;0,1,2;10,11,12;0,1,2"
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  for PIR in 0 1; do
    P3BIN="$TMP_DIR/p53a_${PIR}_${MODE}"
    P3STATS="$TMP_DIR/p53a_${PIR}_${MODE}.err"
    if ! PION_CACHE_DIR="$TMP_DIR/cas_p53a_${PIR}_${MODE}" PION_PIR="$PIR" PION_PIR_STATS=1 \
      "$PIONC" build $FLAG -o "$P3BIN" "$TMP_DIR/p53a_all.pion" 2> "$P3STATS"; then
      cat "$P3STATS" >&2
      echo "FAIL: p53a_all build failed ($MODE PIR=$PIR)" >&2
      exit 1
    fi
    if [ "$PIR" = "1" ]; then
      P3HITS="$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$P3STATS" | head -n 1)"
      P3FALLS="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$P3STATS" | head -n 1)"
      if [ -z "$P3HITS" ] || [ "$P3HITS" -lt 8 ] || [ "$P3FALLS" != "0" ]; then
        cat "$P3STATS" >&2
        echo "FAIL: p53a_all native $MODE PIR=1 expected hits>=8 fallbacks=0, got hits='$P3HITS' fallbacks='$P3FALLS'" >&2
        exit 1
      fi
    fi
    GOT_P3="$("$P3BIN")"
    if [ "$GOT_P3" != "$WANT_P53A" ]; then
      echo "FAIL: p53a_all native $MODE PIR=$PIR got '$GOT_P3', want '$WANT_P53A'" >&2
      exit 1
    fi
  done
  if [ "$RUN_WASM" = 1 ]; then
    P3WASM="$TMP_DIR/p53a_1_${MODE}.wasm"
    P3WSTATS="$TMP_DIR/p53a_1_${MODE}.wasm.err"
    if ! PION_CACHE_DIR="$TMP_DIR/cas_p53aw_${MODE}" PION_PIR=1 PION_PIR_STATS=1 \
      "$PIONC" build $FLAG --target wasm32 -o "$P3WASM" "$TMP_DIR/p53a_all.pion" 2> "$P3WSTATS"; then
      cat "$P3WSTATS" >&2
      echo "FAIL: p53a_all wasm32 build failed ($MODE)" >&2
      exit 1
    fi
    P3WHITS="$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$P3WSTATS" | head -n 1)"
    P3WFALLS="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$P3WSTATS" | head -n 1)"
    if [ -z "$P3WHITS" ] || [ "$P3WHITS" -lt 8 ] || [ "$P3WFALLS" != "0" ]; then
      cat "$P3WSTATS" >&2
      echo "FAIL: p53a_all wasm32 $MODE PIR=1 expected hits>=8 fallbacks=0, got hits='$P3WHITS' fallbacks='$P3WFALLS'" >&2
      exit 1
    fi
    GOT_WP3="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$P3WASM")"
    if [ "$GOT_WP3" != "$WANT_P53A" ]; then
      echo "FAIL: p53a_all wasm32 $MODE got '$GOT_WP3', want '$WANT_P53A'" >&2
      exit 1
    fi
  fi
done

# Regression: closure-free `for i in 0..<n` must not pay an extra LSLet statement cost
# that pushes borderline loops over the PIR 4x-unroll (`tap6v0`) or BCE (`tap36v4`) budget.
cat > "$TMP_DIR/range_bce.pion" <<'PION'
pub fn tap6v0(a : Array[Int], count : Int) -> Int {
  let mut sum = 0
  for i in 0..<count {
    sum = sum + a[i]
    sum = sum + a[i + 1] * 2
    sum = sum + a[i + 2] * 3
    sum = sum + a[i + 3] * 4
    sum = sum + a[i + 4] * 5
    sum = sum + a[i + 5] * 6
  }
  sum
}

pub fn tap36v4(a : Array[Int], count : Int) -> Int {
  let mut sum = 0
  for i in 0..<count {
    sum = sum + a[i]
    sum = sum + a[i + 1] * 2
    sum = sum + a[i + 2] * 3
    sum = sum + a[i + 3] * 4
    sum = sum + a[i + 4] * 5
    sum = sum + a[i + 5] * 6
    sum = sum + a[i + 6] * 7
    sum = sum + a[i + 7] * 8
    sum = sum + a[i + 8] * 9
    sum = sum + a[i + 9] * 10
    sum = sum + a[i + 10] * 11
    sum = sum + a[i + 11] * 12
    sum = sum + a[i + 12] * 13
    sum = sum + a[i + 13] * 14
    sum = sum + a[i + 14] * 15
    sum = sum + a[i + 15] * 16
    sum = sum + a[i + 16] * 17
    sum = sum + a[i + 17] * 18
    sum = sum + a[i + 18] * 19
    sum = sum + a[i + 19] * 20
    sum = sum + a[i + 20] * 21
    sum = sum + a[i + 21] * 22
    sum = sum + a[i + 22] * 23
    sum = sum + a[i + 23] * 24
    sum = sum + a[i + 24] * 25
    sum = sum + a[i + 25] * 26
    sum = sum + a[i + 26] * 27
    sum = sum + a[i + 27] * 28
    sum = sum + a[i + 28] * 29
    sum = sum + a[i + 29] * 30
    sum = sum + a[i + 30] * 31
    sum = sum + a[i + 31] * 32
    sum = sum + a[i + 32] * 33
    sum = sum + a[i + 33] * 34
    sum = sum + a[i + 34] * 35
    sum = sum + a[i + 35] * 36 + 1 + 1 + 1 + 1
  }
  sum
}

pub fn main(w : World) -> Int {
  let a : Array[Int] = []
  for i in 0..<64 { a.push(i + 1) }
  io_println(w, tap6v0(a, 20).to_string() + "," + tap36v4(a, 20).to_string())
  0
}
PION

RBCE_BIN="$TMP_DIR/range_bce_rel"
RBCE_SSA="$TMP_DIR/range_bce_rel.ssa"
RBCE_ERR="$TMP_DIR/range_bce_rel.err"
PION_CACHE_DIR="$TMP_DIR/cas_rbce" PION_PIR=1 PION_PIR_STATS=1 \
  "$PIONC" build --release --emit-ssa "$RBCE_SSA" -o "$RBCE_BIN" "$TMP_DIR/range_bce.pion" 2> "$RBCE_ERR"
RBCE_OUT="$("$RBCE_BIN")"
if [ "$RBCE_OUT" != "5810,450740" ]; then
  echo "FAIL: range_bce output got '$RBCE_OUT', want '5810,450740'" >&2
  exit 1
fi
RBCE_HITS="$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$RBCE_ERR" | head -n 1)"
RBCE_FALLS="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$RBCE_ERR" | head -n 1)"
if [ "$RBCE_HITS" != "3" ] || [ "$RBCE_FALLS" != "0" ]; then
  cat "$RBCE_ERR" >&2
  echo "FAIL: range_bce expected hits=3 fallbacks=0, got hits='$RBCE_HITS' fallbacks='$RBCE_FALLS'" >&2
  exit 1
fi
awk '
  /^export function .* \$pion_fn_tap6v0\(/ { in6=1; next }
  /^export function .* \$pion_fn_tap36v4\(/ { in36=1; next }
  /^}/ { in6=0; in36=0; next }
  in6 && /@wh_fast/ { f6=1 }
  in6 && /@wh_u4/ { u6=1 }
  in36 && /@wh_fast/ { f36=1 }
  END {
    if (!f6 || !u6 || !f36) {
      printf("FAIL: range_bce missing fast/unroll labels: tap6_fast=%d tap6_u4=%d tap36_fast=%d\n", f6, u6, f36) > "/dev/stderr"
      exit 1
    }
  }
' "$RBCE_SSA"

# P5-3B regression: all 6 remaining emitters (DImpl, QbeMonoReq, DExternFn, DConst, DTest, DBench)
# + full TDynTrait boxing/dispatch in PIR with 0 fallbacks across Native (dev/rel) & Wasm32.
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  DYN_BIN="$TMP_DIR/dyn_p53b_${MODE}"
  DYN_ERR="$TMP_DIR/dyn_p53b_${MODE}.err"
  PION_CACHE_DIR="$TMP_DIR/cas_dyn_p53b_${MODE}" PION_PIR=1 PION_PIR_STATS=1 \
    "$PIONC" build $FLAG -o "$DYN_BIN" "$ROOT_DIR/tests/e2e/dyn_trait.pion" 2> "$DYN_ERR"
  DYN_HITS="$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$DYN_ERR" | head -n 1)"
  DYN_FALLS="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$DYN_ERR" | head -n 1)"
  if [ "$DYN_HITS" != "9" ] || [ "$DYN_FALLS" != "0" ]; then
    cat "$DYN_ERR" >&2
    echo "FAIL: dyn_trait native $MODE expected hits=9 fallbacks=0, got hits='$DYN_HITS' fallbacks='$DYN_FALLS'" >&2
    exit 1
  fi
  DYN_OUT="$("$DYN_BIN")"
  if [ "$DYN_OUT" != "dyn_trait ok" ]; then
    echo "FAIL: dyn_trait native $MODE got '$DYN_OUT'" >&2
    exit 1
  fi
  if [ "$RUN_WASM" = 1 ]; then
    DYN_WASM="$TMP_DIR/dyn_p53b_${MODE}.wasm"
    DYN_WERR="$TMP_DIR/dyn_p53b_${MODE}.wasm.err"
    PION_CACHE_DIR="$TMP_DIR/cas_dyn_p53bw_${MODE}" PION_PIR=1 PION_PIR_STATS=1 \
      "$PIONC" build $FLAG --target wasm32 -o "$DYN_WASM" "$ROOT_DIR/tests/e2e/dyn_trait.pion" 2> "$DYN_WERR"
    DYN_WHITS="$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$DYN_WERR" | head -n 1)"
    DYN_WFALLS="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$DYN_WERR" | head -n 1)"
    if [ "$DYN_WHITS" != "9" ] || [ "$DYN_WFALLS" != "0" ]; then
      cat "$DYN_WERR" >&2
      echo "FAIL: dyn_trait wasm32 $MODE expected hits=9 fallbacks=0, got hits='$DYN_WHITS' fallbacks='$DYN_WFALLS'" >&2
      exit 1
    fi
    DYN_WOUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$DYN_WASM")"
    if [ "$DYN_WOUT" != "dyn_trait ok" ]; then
      echo "FAIL: dyn_trait wasm32 $MODE got '$DYN_WOUT'" >&2
      exit 1
    fi
  fi
done

cat > "$TMP_DIR/p53b_emitters.pion" <<'PION'
pub trait Metric {
  fn measure(self : Self) -> Int
  fn combine(self : Self, other : dyn Metric) -> Int
}

struct BoxM {
  tag : String
  n : Int
}

impl Metric for BoxM {
  fn measure(self : BoxM) -> Int {
    self.n + self.tag.length()
  }
  fn combine(self : BoxM, other : dyn Metric) -> Int {
    self.measure() + other.measure()
  }
}

impl Metric for Int {
  fn measure(self : Int) -> Int {
    self * 2
  }
  fn combine(self : Int, other : dyn Metric) -> Int {
    self.measure() + other.measure()
  }
}

fn BoxM::measure(self : BoxM) -> Int {
  self.n + 100
}

enum HolderM {
  Wrap(dyn Metric)
  Empty
}

let P53B_CONST : Array[Int] = [3, 4, 5]

fn sum_two[T : Metric](a : T, b : T) -> Int {
  a.measure() + b.measure()
}

extern "C" fn ext_add(a : Int, b : Byte, c : Int8, flag : Bool) -> Int = "pion_p53b_ext_add" {
  let base = P53B_CONST[0] + P53B_CONST[1] + P53B_CONST[2]
  if flag { a + b.to_int() + c.to_int() + base } else { a }
}

extern "C" fn ext_noop(flag : Bool) -> Unit = "pion_p53b_ext_noop" {
  let _ = if flag { 1 } else { 0 }
}

fn call_metric(x : dyn Metric, y : dyn Metric) -> Int {
  x.combine(y)
}

pub fn run_p53b() -> String {
  let b1 = BoxM::{ tag: "ab", n: 10 }
  let inh = b1.measure()
  let m1 = sum_two(b1, BoxM::{ tag: "cde", n: 20 })
  let clo = fn(d : dyn Metric) -> Int { d.measure() }
  let mk_dyn = fn(x : Int) -> dyn Metric { x }
  let opt_none : Option[dyn Metric] = None
  let uo = opt_none.unwrap_or(8).measure()
  let t : (dyn Metric, Int) = (BoxM::{ tag: "t", n: 5 }, 9)
  let h = HolderM::Wrap(BoxM::{ tag: "hh", n: 7 })
  let hv = match h {
    Wrap(x) => x.measure()
    Empty => 0
  }
  let res : Result[dyn Metric, String] = Ok(6)
  let rv = match res {
    Ok(x) => x.measure()
    Err(_) => -1
  }
  let mp : Map[String, dyn Metric] = Map([("a", BoxM::{ tag: "m1", n: 5 })])
  mp.set("k", BoxM::{ tag: "mp", n: 8 })
  let mv1 = match mp.get("a") {
    Some(x) => x.measure()
    None => -1
  }
  let mv2 = match mp.get("k") {
    Some(x) => x.measure()
    None => -1
  }
  let pairs_dyn : Array[(String, dyn Metric)] = [("p", BoxM::{ tag: "pr", n: 6 })]
  let mp2 : Map[String, dyn Metric] = Map(pairs_dyn)
  let mv3 = match mp2.get("p") {
    Some(x) => x.measure()
    None => -1
  }
  let pvar : (String, dyn Metric) = ("v", BoxM::{ tag: "pv", n: 3 })
  let mp3 : Map[String, dyn Metric] = Map([pvar])
  let mv4 = match mp3.get("v") {
    Some(x) => x.measure()
    None => -1
  }
  let a_mk : Array[dyn Metric] = Array::make(2, BoxM::{ tag: "am", n: 3 })
  let fa_mk : FixedArray[dyn Metric] = FixedArray::make(2, 4)
  fa_mk[0] = BoxM::{ tag: "fl", n: 9 }
  let ia_mk : ImmArray[dyn Metric] = ImmArray::make(2, BoxM::{ tag: "im", n: 2 })
  let fa_fr : FixedArray[dyn Metric] = FixedArray::from_array([BoxM::{ tag: "ff", n: 1 }, 5])
  let ia_fr : ImmArray[dyn Metric] = ImmArray::from_array([6, BoxM::{ tag: "if", n: 2 }])
  let csum = a_mk[1].measure() + fa_mk[0].measure() + fa_mk[1].measure() + ia_mk[1].measure() +
    fa_fr[0].measure() + fa_fr[1].measure() + ia_fr[0].measure() + ia_fr[1].measure()
  let comb = call_metric(BoxM::{ tag: "x", n: 4 }, 3)
  let ec = ext_add(10, (2).to_byte(), (-1).to_int8(), true)
  ext_noop(true)
  inh.to_string() + "," + m1.to_string() + "," + clo(BoxM::{ tag: "cl", n: 1 }).to_string() + "," +
    mk_dyn(7).measure().to_string() + "," + uo.to_string() + "," +
    t.0.measure().to_string() + "," + hv.to_string() + "," + rv.to_string() + "," +
    (mv1 + mv2 + mv3 + mv4).to_string() + "," + csum.to_string() + "," +
    comb.to_string() + "," + ec.to_string()
}

pub fn main(w : World) -> Int {
  io_println(w, run_p53b())
  0
}

test "p53b_e2e_test" {
  if run_p53b() != "110,35,3,14,16,6,9,12,30,57,110,23" {
    panic("bad p53b_e2e_test: " + run_p53b())
  }
}

bench "p53b_e2e_bench" {
  let __pion_iters : Int64 = 0L
  let __pion_prof_win = 0
  let mut total = 0
  let it = BoxM::{ tag: "bm", n: 7 }
  bench_loop {
    total = total + 1
    it.measure()
  }
  if total == 0 {
    panic("bench loop skipped")
  }
  black_box(__pion_iters)
  black_box(__pion_prof_win)
}
PION

WANT_P53B="110,35,3,14,16,6,9,12,30,57,110,23"
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  for PIR in 0 1; do
    B_BIN="$TMP_DIR/p53b_${PIR}_${MODE}"
    B_ERR="$TMP_DIR/p53b_${PIR}_${MODE}.err"
    PION_CACHE_DIR="$TMP_DIR/cas_p53b_${PIR}_${MODE}" PION_PIR="$PIR" PION_PIR_STATS=1 \
      "$PIONC" build $FLAG -o "$B_BIN" "$TMP_DIR/p53b_emitters.pion" 2> "$B_ERR"
    if [ "$PIR" = "1" ]; then
      BH="$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$B_ERR" | head -n 1)"
      BF="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$B_ERR" | head -n 1)"
      if [ -z "$BH" ] || [ "$BH" -lt 10 ] || [ "$BF" != "0" ]; then
        cat "$B_ERR" >&2
        echo "FAIL: p53b_emitters native $MODE expected hits>=10 fallbacks=0, got hits='$BH' fallbacks='$BF'" >&2
        exit 1
      fi
    fi
    GOT_B="$("$B_BIN")"
    if [ "$GOT_B" != "$WANT_P53B" ]; then
      echo "FAIL: p53b_emitters native $MODE PIR=$PIR got '$GOT_B', want '$WANT_P53B'" >&2
      exit 1
    fi
  done
  if [ "$RUN_WASM" = 1 ]; then
    B_WASM="$TMP_DIR/p53b_${MODE}.wasm"
    B_WERR="$TMP_DIR/p53b_${MODE}.wasm.err"
    PION_CACHE_DIR="$TMP_DIR/cas_p53bw_${MODE}" PION_PIR=1 PION_PIR_STATS=1 \
      "$PIONC" build $FLAG --target wasm32 -o "$B_WASM" "$TMP_DIR/p53b_emitters.pion" 2> "$B_WERR"
    BWH="$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$B_WERR" | head -n 1)"
    BWF="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$B_WERR" | head -n 1)"
    if [ -z "$BWH" ] || [ "$BWH" -lt 10 ] || [ "$BWF" != "0" ]; then
      cat "$B_WERR" >&2
      echo "FAIL: p53b_emitters wasm32 $MODE expected hits>=10 fallbacks=0, got hits='$BWH' fallbacks='$BWF'" >&2
      exit 1
    fi
    GOT_BW="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$B_WASM")"
    if [ "$GOT_BW" != "$WANT_P53B" ]; then
      echo "FAIL: p53b_emitters wasm32 $MODE got '$GOT_BW', want '$WANT_P53B'" >&2
      exit 1
    fi
  fi
done
PION_CACHE_DIR="$TMP_DIR/cas_p53b_t" PION_PIR=1 PION_PIR_STATS=1 \
  "$PIONC" test "$TMP_DIR/p53b_emitters.pion" 2> "$TMP_DIR/p53b_t.err"
PION_CACHE_DIR="$TMP_DIR/cas_p53b_b" PION_PIR=1 PION_PIR_STATS=1 \
  "$PIONC" bench --iters 1 --samples 1 "$TMP_DIR/p53b_emitters.pion" > /dev/null 2> "$TMP_DIR/p53b_b.err"
for SE in "$TMP_DIR/p53b_t.err" "$TMP_DIR/p53b_b.err"; do
  SF="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$SE" | head -n 1)"
  if [ "$SF" != "0" ]; then
    cat "$SE" >&2
    echo "FAIL: p53b_emitters test/bench expected fallbacks=0 in $SE, got '$SF'" >&2
    exit 1
  fi
done

# P5-4A: FixedArray.fill (scalar/RC/dyn), EInterp + raw-byte strings, non-place
# heap-struct EField assign/compound-assign, erased-poly DFn with dynamic %tp_*
# drops (struct/enum/tuple/closure/mut_cell), and cross-pkg primitive impl +
# non-exporting cross-pkg private helper in loop (fallbacks=0).
cat > "$TMP_DIR/p54a_gaps.pion" <<'PION'
trait Score {
  fn score(self : Self) -> Int
}

struct Item {
  mut x : Int
  mut label : String
}

impl Score for Item {
  fn score(self : Item) -> Int {
    self.x + self.label.length()
  }
}

impl Score for Int {
  fn score(self : Int) -> Int {
    self * 3
  }
}

struct Counter {
  mut calls : Int
}

fn get_item(c : Counter, it : Item) -> Item {
  c.calls += 1
  it
}

struct PolyBox[T] {
  mut v : T
  tag : String
}

enum PolyOpt[T] {
  Full(T, String)
  Nil
}

fn poly_struct_enum_tuple[T](a : T, b : T) -> (T, String) {
  let bx = PolyBox::{ v: a, tag: "bx" }
  let en = PolyOpt::Full(b, "en")
  let pair = (bx.v, "tp", b)
  let s = match en {
    Full(_, tag) => bx.tag + ":" + tag + ":" + pair.1
    Nil => "nil"
  }
  (pair.0, s)
}

fn poly_clo_mut[T](a : T, b : T, flip : Bool) -> (T, Int) {
  let mut cur = a
  let mut hits = 0
  let step = fn(next : T) -> Int {
    cur = next
    hits += 1
    hits
  }
  let n1 = step(b)
  let n2 = if flip { step(a) } else { n1 }
  (cur, n2)
}

fn poly_id[T](v : T) -> T { v }

fn poly_pass_fnref[T](x : T) -> T {
  let f : (T) -> T = poly_id
  f(x)
}

fn poly_pick3[A, B, C](a : A, b : B, c : C) -> () -> (C, B, A) {
  fn() -> (C, B, A) { (c, b, a) }
}

fn poly_use3(i : Int) -> Int {
  let f = poly_pick3(i.to_string(), i.to_int64(), i)
  let t = f()
  t.2.length()
}

pub fn run_p54a() -> String {
  // 1. FixedArray.fill: Int, Byte, String (RC), dyn Score (RC struct + Int)
  let fi = FixedArray::make(4, 1)
  fi.fill(7)
  let fb = FixedArray::make(3, 0.to_byte())
  fb.fill(9.to_byte())
  let fs = FixedArray::make(3, "old" + "_val")
  fs.fill("new" + "_s")
  let fd : FixedArray[dyn Score] = FixedArray::make(3, Item::{ x: 1, label: "aa" })
  fd.fill(Item::{ x: 5, label: "xyz" })
  let d1 = fd[0].score() + fd[2].score()
  fd.fill(4)
  let d2 = fd[1].score()

  // 2. EInterp + raw-byte string (\x80..\xFF)
  let raw = "\x80\xff\x41"
  let msg = "fi=\{fi[0]+fi[3]},fb=\{fb[1].to_int()},fs=\{fs[2]},d=\{d1}:\{d2},raw=\{raw.length()}:\{raw.code_unit_at(0)}:\{raw.code_unit_at(1)}"

  // 3. Non-place heap-struct EField assign & compound-assign (single eval!)
  let ctr = Counter::{ calls: 0 }
  let it = Item::{ x: 10, label: "init" + "_0" }
  get_item(ctr, it).x += 15
  get_item(ctr, it).label = "done" + "_1"

  // 4. Erased-poly DFn with dynamic %tp_* drops (both String RC and Int scalar)
  let ps = poly_struct_enum_tuple("hello" + "_a", "world" + "_b")
  let pi = poly_struct_enum_tuple(11, 22)
  let cs = poly_clo_mut("s1" + "_x", "s2" + "_y", false)
  let ci = poly_clo_mut(33, 44, true)
  let fnr = poly_pass_fnref("ok")
  let mut s3 = 0
  for i in 0..<20 { s3 += poly_use3(i) }

  "\{msg}|np=\{ctr.calls}:\{it.x}:\{it.label}|poly=\{ps.0}:\{ps.1}:\{pi.0}:\{cs.0}:\{cs.1}:\{ci.0}:\{ci.1}:\{fnr}:\{s3}"
}

pub fn main(w : World) -> Int {
  io_println(w, run_p54a())
  0
}
PION

WANT_P54A="fi=14,fb=9,fs=new_s,d=16:12,raw=3:128:255|np=2:25:done_1|poly=hello_a:bx:en:tp:11:s2_y:1:33:2:ok:30"
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  for PIR in 0 1; do
    G_BIN="$TMP_DIR/p54a_${PIR}_${MODE}"
    G_ERR="$TMP_DIR/p54a_${PIR}_${MODE}.err"
    PION_CACHE_DIR="$TMP_DIR/cas_p54a_${PIR}_${MODE}" PION_PIR="$PIR" PION_PIR_STATS=1 \
      "$PIONC" build $FLAG -o "$G_BIN" "$TMP_DIR/p54a_gaps.pion" 2> "$G_ERR"
    if [ "$PIR" = "1" ]; then
      GH="$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$G_ERR" | head -n 1)"
      GF="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$G_ERR" | head -n 1)"
      if [ -z "$GH" ] || [ "$GH" -lt 6 ] || [ "$GF" != "0" ]; then
        cat "$G_ERR" >&2
        echo "FAIL: p54a_gaps native $MODE expected hits>=6 fallbacks=0, got hits='$GH' fallbacks='$GF'" >&2
        exit 1
      fi
    fi
    GOT_G="$("$G_BIN" | tr -d '\r')"
    if [ "$GOT_G" != "$WANT_P54A" ]; then
      echo "FAIL: p54a_gaps native $MODE PIR=$PIR got '$GOT_G', want '$WANT_P54A'" >&2
      exit 1
    fi
  done
  if [ "$RUN_WASM" = 1 ]; then
    G_WASM="$TMP_DIR/p54a_${MODE}.wasm"
    G_WERR="$TMP_DIR/p54a_${MODE}.wasm.err"
    PION_CACHE_DIR="$TMP_DIR/cas_p54aw_${MODE}" PION_PIR=1 PION_PIR_STATS=1 \
      "$PIONC" build $FLAG --target wasm32 -o "$G_WASM" "$TMP_DIR/p54a_gaps.pion" 2> "$G_WERR"
    GWH="$(sed -n 's/^\[pir\] hits=\([0-9]*\) fallbacks=.*/\1/p' "$G_WERR" | head -n 1)"
    GWF="$(sed -n 's/^\[pir\] hits=[0-9]* fallbacks=\([0-9]*\).*/\1/p' "$G_WERR" | head -n 1)"
    if [ -z "$GWH" ] || [ "$GWH" -lt 6 ] || [ "$GWF" != "0" ]; then
      cat "$G_WERR" >&2
      echo "FAIL: p54a_gaps wasm32 $MODE expected hits>=6 fallbacks=0, got hits='$GWH' fallbacks='$GWF'" >&2
      exit 1
    fi
    GOT_GW="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$G_WASM" | tr -d '\r')"
    if [ "$GOT_GW" != "$WANT_P54A" ]; then
      echo "FAIL: p54a_gaps wasm32 $MODE got '$GOT_GW', want '$WANT_P54A'" >&2
      exit 1
    fi
  fi
done

# Cross-package primitive impl + non-exporting private helper inlined in loop (fallbacks=0).
mkdir -p "$TMP_DIR/p54a_xpkg/dep" "$TMP_DIR/p54a_xpkg/app"
cat > "$TMP_DIR/p54a_xpkg/dep/pion.toml" <<'TOML'
[package]
name = "p54a_dep"
version = "0.1.0"
TOML
cat > "$TMP_DIR/p54a_xpkg/dep/lib.pion" <<'PION'
pub trait Tag {
  fn tag(self : Self) -> Int
}

impl Tag for Int {
  fn tag(self : Int) -> Int {
    self * 10 + 1
  }
}

fn dep_priv(x : Int) -> Int {
  if x > 0 { x + 5 } else { 0 }
}

pub fn dep_pub(x : Int) -> Int {
  dep_priv(x) * 2
}

fn priv_inc(x : Int) -> Int { x + 1 }
fn priv_dec(x : Int) -> Int { x - 1 }

pub fn select_fn(flag : Bool) -> (Int) -> Int {
  if flag { priv_inc } else { priv_dec }
}
PION
cat > "$TMP_DIR/p54a_xpkg/app/pion.toml" <<'TOML'
[package]
name = "p54a_app"
version = "0.1.0"

[dependencies]
p54a_dep = { path = "../dep" }
TOML
cat > "$TMP_DIR/p54a_xpkg/app/main.pion" <<'PION'
import "p54a_dep"

pub fn main(w : World) -> Int {
  let t = (7).tag()
  let mut acc = 0
  let mut i = 1
  while i <= 3 {
    acc = acc + p54a_dep::dep_pub(i)
    let f = p54a_dep::select_fn(i != 2)
    acc = acc + f(0)
    i = i + 1
  }
  let same = physical_equal(p54a_dep::select_fn(true), p54a_dep::select_fn(true))
  io_println(w, "\{t}:\{acc}:\{same}")
  0
}
PION
WANT_XPKG="71:43:true"
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  X_BIN="$TMP_DIR/p54a_xpkg_${MODE}"
  X_ERR="$TMP_DIR/p54a_xpkg_${MODE}.err"
  PION_CACHE_DIR="$TMP_DIR/cas_p54a_xpkg_${MODE}" PION_PIR=1 PION_PIR_STATS=1 \
    "$PIONC" build $FLAG -o "$X_BIN" "$TMP_DIR/p54a_xpkg/app" 2> "$X_ERR"
  if grep -Eq 'fallbacks=[1-9]' "$X_ERR"; then
    cat "$X_ERR" >&2
    echo "FAIL: p54a_xpkg native $MODE had non-zero PIR fallbacks" >&2
    exit 1
  fi
  GOT_X="$("$X_BIN" | tr -d '\r')"
  if [ "$GOT_X" != "$WANT_XPKG" ]; then
    echo "FAIL: p54a_xpkg native $MODE got '$GOT_X', want '$WANT_XPKG'" >&2
    exit 1
  fi
  if [ "$RUN_WASM" = 1 ]; then
    X_WASM="$TMP_DIR/p54a_xpkg_${MODE}.wasm"
    X_WERR="$TMP_DIR/p54a_xpkg_${MODE}.wasm.err"
    PION_CACHE_DIR="$TMP_DIR/cas_p54a_xpkgw_${MODE}" PION_PIR=1 PION_PIR_STATS=1 \
      "$PIONC" build $FLAG --target wasm32 -o "$X_WASM" "$TMP_DIR/p54a_xpkg/app" 2> "$X_WERR"
    if grep -Eq 'fallbacks=[1-9]' "$X_WERR"; then
      cat "$X_WERR" >&2
      echo "FAIL: p54a_xpkg wasm32 $MODE had non-zero PIR fallbacks" >&2
      exit 1
    fi
    GOT_XW="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$X_WASM" | tr -d '\r')"
    if [ "$GOT_XW" != "$WANT_XPKG" ]; then
      echo "FAIL: p54a_xpkg wasm32 $MODE got '$GOT_XW', want '$WANT_XPKG'" >&2
      exit 1
    fi
  fi
done

if [ "$RUN_WASM" = 1 ]; then
  PION_CACHE_DIR="$TMP_DIR/cas_p54a_prof" PION_PIR=1 \
    "$PIONC" run --target wasm32 --profile=alloc --retained --sample-rate 1 \
    --profile-out "$TMP_DIR/p54a_wasm_prof.json" "$TMP_DIR/p54a_gaps.pion" > /dev/null
  python3 - "$TMP_DIR/p54a_wasm_prof.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
btt = d.get("by_type_tag") or d.get("alloc", {}).get("by_type_tag") or []
checked = 0
for row in btt:
    name = row.get("tag_name") or row.get("tag") or row.get("name")
    if name in ("String", "Struct", "Closure"):
        checked += 1
        if "inuse_count" not in row or "inuse_bytes" not in row:
            raise SystemExit(f"FAIL: p54a_gaps wasm32 profile missing inuse_count/inuse_bytes for {name}: {row}")
        if row["inuse_count"] != 0 or row["inuse_bytes"] != 0:
            raise SystemExit(f"FAIL: p54a_gaps wasm32 leaked {name}: {row}")
if checked < 3:
    raise SystemExit(f"FAIL: p54a_gaps wasm32 profile missing String/Struct/Closure tags: {btt}")
PY
fi

# --- Regression: tuple-match fusion must not elide `LSLet(tmp, TTuple, LTuple)` when any arm body mentions `tmp` (e.g. guarded peeled tuple matches or arm bodies reading `tmp` directly) ---
cat > "$TMP_DIR/pir_tuple_match_guarded.pion" <<'PION'
struct TmItem {
  kind : String
  body : String
}

enum TmDecl {
  Dns(TmItem)
  Group(TmItem)
  Outbound(TmItem)
  Inbound(TmItem)
  Other(String)
}

fn tm_tag(d : TmDecl) -> String {
  match d {
    TmDecl::Dns(x) => "dns:" + x.kind + ":" + x.body
    TmDecl::Group(x) => "grp:" + x.kind + ":" + x.body
    TmDecl::Outbound(x) => "out:" + x.kind + ":" + x.body
    TmDecl::Inbound(x) => "in:" + x.kind + ":" + x.body
    TmDecl::Other(s) => "oth:" + s
  }
}

fn tm_guarded_3tuple(edit : TmDecl, raw : TmDecl, hidden : TmDecl) -> String {
  match (edit, raw, hidden) {
    (TmDecl::Dns(e), TmDecl::Dns(r), TmDecl::Dns(m)) =>
      "arm0:" + e.body + "/" + r.body + "/" + m.body
    (TmDecl::Group(e), TmDecl::Group(r), TmDecl::Group(m)) =>
      "arm1:" + e.body + "/" + r.body + "/" + m.body
    (TmDecl::Outbound(e), TmDecl::Outbound(r), _) if e.kind != r.kind =>
      "arm2_diff:" + e.kind + "!=" + r.kind
    (TmDecl::Inbound(e), TmDecl::Inbound(r), _) if e.kind != r.kind =>
      "arm3_diff:" + e.kind + "!=" + r.kind
    _ => "wild:" + tm_tag(edit) + "|" + tm_tag(raw) + "|" + tm_tag(hidden)
  }
}

fn tm_explicit_var_in_arm(a : TmDecl, b : TmDecl) -> String {
  let pair = (a, b)
  match pair {
    (TmDecl::Dns(e), _) => "first_dns:" + e.body + "+" + tm_tag(pair.1)
    _ => "fallback:" + tm_tag(pair.0) + "+" + tm_tag(pair.1)
  }
}

pub fn main(w : World) -> Int {
  let d1 = TmDecl::Dns(TmItem::{ kind: "k1", body: "v1" })
  let g1 = TmDecl::Group(TmItem::{ kind: "gk", body: "gv" })
  let o1 = TmDecl::Outbound(TmItem::{ kind: "http", body: "o1" })
  let o2 = TmDecl::Outbound(TmItem::{ kind: "socks", body: "o2" })
  let i1 = TmDecl::Inbound(TmItem::{ kind: "mixed", body: "i1" })
  let i2 = TmDecl::Inbound(TmItem::{ kind: "tun", body: "i2" })
  let oth = TmDecl::Other("route")
  io_println(w, tm_guarded_3tuple(d1, d1, d1))
  io_println(w, tm_guarded_3tuple(g1, g1, g1))
  io_println(w, tm_guarded_3tuple(o1, o2, oth))
  io_println(w, tm_guarded_3tuple(o1, o1, oth))
  io_println(w, tm_guarded_3tuple(i1, i2, oth))
  io_println(w, tm_guarded_3tuple(i1, i1, oth))
  io_println(w, tm_guarded_3tuple(oth, oth, oth))
  io_println(w, tm_explicit_var_in_arm(d1, oth))
  io_println(w, tm_explicit_var_in_arm(i1, g1))
  0
}
PION
WANT_TM="$(cat <<'EOF'
arm0:v1/v1/v1
arm1:gv/gv/gv
arm2_diff:http!=socks
wild:out:http:o1|out:http:o1|oth:route
arm3_diff:mixed!=tun
wild:in:mixed:i1|in:mixed:i1|oth:route
wild:oth:route|oth:route|oth:route
first_dns:v1+oth:route
fallback:in:mixed:i1+grp:gk:gv
EOF
)"
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  for PIR in 0 1; do
    TM_BIN="$TMP_DIR/pir_tm_${MODE}_p${PIR}"
    PION_CACHE_DIR="$TMP_DIR/cas_pir_tm_${MODE}_p${PIR}" PION_PIR=$PIR \
      "$PIONC" build $FLAG -o "$TM_BIN" "$TMP_DIR/pir_tuple_match_guarded.pion"
    GOT_TM="$("$TM_BIN" | tr -d '\r')"
    if [ "$GOT_TM" != "$WANT_TM" ]; then
      echo "FAIL: pir_tuple_match_guarded native $MODE PIR=$PIR mismatch" >&2
      printf 'got:\n%s\nwant:\n%s\n' "$GOT_TM" "$WANT_TM" >&2
      exit 1
    fi
  done
  if [ "$RUN_WASM" = 1 ]; then
    TM_WASM="$TMP_DIR/pir_tm_${MODE}.wasm"
    PION_CACHE_DIR="$TMP_DIR/cas_pir_tmw_${MODE}" PION_PIR=1 \
      "$PIONC" build $FLAG --target wasm32 -o "$TM_WASM" "$TMP_DIR/pir_tuple_match_guarded.pion"
    GOT_TMW="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TM_WASM" | tr -d '\r')"
    if [ "$GOT_TMW" != "$WANT_TM" ]; then
      echo "FAIL: pir_tuple_match_guarded wasm32 $MODE mismatch" >&2
      printf 'got:\n%s\nwant:\n%s\n' "$GOT_TMW" "$WANT_TM" >&2
      exit 1
    fi
  fi
done

# ---------------------------------------------------------------------------
# P5-4B regression: all 7 PIR lowering gaps closed before deleting legacy qbe:
#   1. FixedArray::makei + FixedArray::blit_to (named args + overlap direction)
#   2. Result::Ok(()) unit-tuple pattern match (`LPTuple([])` on `TUnit`)
#   3. Unbound diverging return-only generic `T` (`halt_saying[T](...) -> T`)
#   4. Top-level const array indexed write (`COUNTERS[0] = ...`)
#   5. Local & cross-package static method + generic fn values (`Type::m`, `pkg::Type::m`, `id`)
#   6. Cross-package trait-bounded generic monomorphization (`collections` + `view` impl)
#   7. `PION_PIR=0` is retired (ignored; compiles via PIR with `fallbacks=0`)
# ---------------------------------------------------------------------------
mkdir -p "$TMP_DIR/p54b_gaps/pkg_lib" "$TMP_DIR/p54b_gaps/pkg_app"
cat > "$TMP_DIR/p54b_gaps/pkg_lib/pion.toml" <<'TOML'
[package]
name = "p54b_lib"
version = "0.1.0"
TOML
cat > "$TMP_DIR/p54b_gaps/pkg_lib/lib.pion" <<'PION'
pub trait Keyed {
  fn key_id(self) -> Int
}

pub fn sum_keys[T : Keyed](xs : Array[T]) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < xs.length() {
    acc = acc + xs[i].key_id()
    i = i + 1
  }
  acc
}

pub struct Tag {
  pub v : Int
}

pub fn Tag::make(x : Int) -> Tag {
  Tag::{ v: x * 10 }
}

pub fn map_tags(xs : Array[Int], f : (Int) -> Tag) -> Int {
  let mut s = 0
  let mut i = 0
  while i < xs.length() {
    s = s + f(xs[i]).v
    i = i + 1
  }
  s
}

pub fn halt_saying[T](msg : String) -> T {
  panic(msg)
}
PION
cat > "$TMP_DIR/p54b_gaps/pkg_app/pion.toml" <<'TOML'
[package]
name = "p54b_app"
version = "0.1.0"

[dependencies]
p54b_lib = { path = "../pkg_lib" }
TOML
cat > "$TMP_DIR/p54b_gaps/pkg_app/main.pion" <<'PION'
import "p54b_lib" as lib

let counters : Array[Int] = [0, 0]
let double_fn : (Int) -> Int = fn(x : Int) -> Int { x * 2 }

struct NodeId {
  id : Int
}

impl lib::Keyed for NodeId {
  fn key_id(self) -> Int {
    self.id * 3
  }
}

struct LocalBox {
  n : Int
}

fn LocalBox::mk(x : Int) -> LocalBox {
  LocalBox::{ n: x + 1 }
}

fn id_fn[T](x : T) -> T {
  x
}

fn take_sv(into s : StrView) -> Int {
  s.length()
}

fn check_ok_unit(flag : Bool) -> Result[Unit, String] {
  if flag { Ok(()) } else { Err("bad") }
}

fn maybe_diverge(flag : Bool) -> Int {
  if flag {
    42
  } else {
    lib::halt_saying("unreachable")
  }
}

pub fn main(w : World) -> Int {
  let fa = FixedArray::makei(5, fn(i : Int) -> Int { i + 1 })
  let fb = FixedArray::make(5, 0)
  fa.blit_to(fb, len=3, src_offset=1, dst_offset=2)
  // Self-overlap forward/reverse blit check.
  fb.blit_to(fb, len=3, src_offset=2, dst_offset=1)
  let ok_s = match check_ok_unit(true) {
    Ok(()) => "ok_unit"
    Err(e) => e
  }
  counters[0] = counters[0] + 7
  counters[1] = counters[0] + maybe_diverge(true)
  let lb1 : (Int) -> LocalBox = LocalBox::mk
  let lb2 : (Int) -> LocalBox = LocalBox::mk
  let gid1 : (String) -> String = id_fn
  let gid2 : (String) -> String = id_fn
  let xpkg_fn = lib::map_tags([1, 2, 3], lib::Tag::make)
  let xpkg_mono = lib::sum_keys([NodeId::{ id: 2 }, NodeId::{ id: 5 }])
  let f2 : Float = 2.0
  let f3 : Float = 3.0
  let f0 : Float = 0.0
  let dm : Int = (2.0.pow(3.0) + 27.0.cbrt()).round().to_int()
  let fm : Int = (f2.pow(f3) + f0.cos()).round().to_int()
  let extra = double_fn(6) + take_sv("hello") + dm + fm
  io_println(w, "blit=" + fb[1].to_string() + "," + fb[2].to_string() + "," + fb[3].to_string() + "," + fb[4].to_string())
  io_println(w, "ok=" + ok_s + " cnt=" + counters[0].to_string() + "," + counters[1].to_string())
  io_println(w, "fnval=" + lb1(9).n.to_string() + "," + physical_equal(lb1, lb2).to_string() + "," + gid1("z") + "," + physical_equal(gid1, gid2).to_string())
  io_println(w, "xpkg=" + xpkg_fn.to_string() + "," + xpkg_mono.to_string() + "," + extra.to_string())
  0
}
PION
WANT_P54B="$(cat <<'EOF'
blit=2,3,4,4
ok=ok_unit cnt=7,49
fnval=10,true,z,true
xpkg=60,21,37
EOF
)"
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  P54B_BIN="$TMP_DIR/p54b_gaps_${MODE}"
  P54B_STATS="$TMP_DIR/p54b_gaps_${MODE}.err"
  # Also pass PION_PIR=0 on dev to confirm the retired flag still runs 100% PIR with fallbacks=0.
  PIR_ENV=""
  [ "$MODE" = "dev" ] && PIR_ENV="0"
  if ! PION_CACHE_DIR="$TMP_DIR/cas_p54b_${MODE}" PION_PIR="$PIR_ENV" PION_PIR_STATS=1 \
    "$PIONC" build $FLAG -o "$P54B_BIN" "$TMP_DIR/p54b_gaps/pkg_app" 2> "$P54B_STATS"; then
    echo "FAIL: p54b_gaps native $MODE build failed:" >&2
    cat "$P54B_STATS" >&2
    exit 1
  fi
  if ! grep -qE '^\[pir\] hits=[1-9][0-9]* fallbacks=0$' "$P54B_STATS"; then
    echo "FAIL: p54b_gaps $MODE missing expected [pir] hits>0 fallbacks=0 stats:" >&2
    cat "$P54B_STATS" >&2
    exit 1
  fi
  GOT_P54B="$("$P54B_BIN" | tr -d '\r')"
  if [ "$GOT_P54B" != "$WANT_P54B" ]; then
    echo "FAIL: p54b_gaps native $MODE mismatch" >&2
    printf 'got:\n%s\nwant:\n%s\n' "$GOT_P54B" "$WANT_P54B" >&2
    exit 1
  fi
  if [ "$RUN_WASM" = 1 ]; then
    P54B_WASM="$TMP_DIR/p54b_gaps_${MODE}.wasm"
    PION_CACHE_DIR="$TMP_DIR/cas_p54bw_${MODE}" PION_PIR_STATS=1 \
      "$PIONC" build $FLAG --target wasm32 -o "$P54B_WASM" "$TMP_DIR/p54b_gaps/pkg_app"
    GOT_P54BW="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$P54B_WASM" | tr -d '\r')"
    if [ "$GOT_P54BW" != "$WANT_P54B" ]; then
      echo "FAIL: p54b_gaps wasm32 $MODE mismatch" >&2
      printf 'got:\n%s\nwant:\n%s\n' "$GOT_P54BW" "$WANT_P54B" >&2
      exit 1
    fi
  fi
done

# Inline raw pointer semantics & Native/Wasm32 4-mode parity (u8 trunc/zext, i32 sext,
# unaligned i32/i64/ptr, negative offsets, const/runtime NULL preservation, far ±2^32
# roundtrip, and pure-read vs write cache coherence around array_data_ptr).
cat > "$TMP_DIR/ptrsem.pion" <<'PION'
fn must(c : Bool, msg : String) -> Unit {
  if !c { panic("FAIL " + msg) }
}
fn sum_bytes(p : Ptr, n : Int64) -> Int64 {
  let mut s = 0L
  let mut i = 0L
  while i < n {
    s = s + ptr_read_u8(p, i).to_int64() * (i + 1L)
    i = i + 1L
  }
  s
}
fn rd32(p : Ptr, off : Int64) -> Int { ptr_read_i32(p, off) }
fn rd64(p : Ptr, off : Int64) -> Int64 { ptr_read_i64(p, off) }
fn off_of(p : Ptr, off : Int64) -> Ptr { ptr_offset(p, off) }
pub fn main(world : World) -> Int {
  let buf = ptr_alloc(128L)
  ptr_write_u8(buf, 0L, 0x1FF)
  must(ptr_read_u8(buf, 0L) == 255, "u8 trunc 0x1FF")
  ptr_write_u8(buf, 1L, -1)
  must(ptr_read_u8(buf, 1L) == 255, "u8 -1")
  ptr_write_u8(buf, 2L, 0x80)
  must(ptr_read_u8(buf, 2L).to_int64() == 128L, "u8 zext 0x80")
  ptr_write_i32(buf, 4L, -1)
  must(ptr_read_i32(buf, 4L) == -1, "i32 -1")
  must(ptr_read_i32(buf, 4L).to_int64() == -1L, "i32 sext to i64")
  must(ptr_read_u8(buf, 7L) == 255, "i32 high byte")
  ptr_write_i32(buf, 8L, 0x7FFFFFFF)
  must(ptr_read_i32(buf, 8L) == 0x7FFFFFFF, "i32 max")
  ptr_write_i32(buf, 8L, -2147483648)
  must(ptr_read_i32(buf, 8L).to_int64() == -2147483648L, "i32 min sext")
  ptr_write_i64(buf, 17L, 0x0102030405060708L)
  must(ptr_read_i64(buf, 17L) == 0x0102030405060708L, "i64 unaligned 17")
  must(ptr_read_u8(buf, 17L) == 8 && ptr_read_u8(buf, 24L) == 1, "i64 little endian")
  ptr_write_i32(buf, 33L, -123456789)
  must(ptr_read_i32(buf, 33L) == -123456789, "i32 unaligned 33")
  ptr_write_i64(buf, 41L, -2L)
  must(ptr_read_i64(buf, 41L) == -2L, "i64 neg unaligned")
  ptr_write_ptr(buf, 51L, buf)
  must(ptr_addr(ptr_read_ptr(buf, 51L)) == ptr_addr(buf), "ptr unaligned roundtrip")
  let q = ptr_offset(buf, 64L)
  must(ptr_read_i64(q, -47L) == 0x0102030405060708L, "neg off read")
  ptr_write_i32(q, -4L, 77)
  must(ptr_read_i32(buf, 60L) == 77, "neg off write")
  must(ptr_addr(ptr_offset(q, -64L)) == ptr_addr(buf), "offset back to base")
  must(ptr_is_null(ptr_offset(ptr_null(), 32L)), "null + 32")
  must(ptr_is_null(ptr_offset(ptr_null(), 0L)), "null + 0")
  must(ptr_is_null(off_of(ptr_null(), rd64(buf, 41L))), "null + runtime -2")
  must(ptr_addr(off_of(buf, 0L)) == ptr_addr(buf), "p + runtime 0")
  must(ptr_addr(ptr_offset(buf, 0L)) == ptr_addr(buf), "p + 0")
  let addr64 = buf as Int64
  must(addr64 == ptr_addr(buf), "Ptr as Int64")
  must(ptr_addr(addr64 as Ptr) == ptr_addr(buf), "Int64 as Ptr")
  must(ptr_read_i64((addr64 + 17L) as Ptr, 0L) == 0x0102030405060708L, "Int64 as Ptr deref")
  must(ptr_is_null(0L as Ptr), "0L as Ptr")
  must((ptr_null() as UInt64) == 0UL, "null as UInt64")
  must(((buf as UInt64) as Ptr) as Int64 == addr64, "UInt64 round trip")
  must(ptr_addr(buf as Ptr) == addr64, "Ptr as Ptr")
  let small = rd32(buf, 60L)
  must(((small as Ptr) as Int) == 77, "Int as Ptr as Int")
  must(((small as Ptr) as Int64) == 77L, "Int as Ptr as Int64")
  let neg = -small
  must(((neg as Ptr) as Int64) == -77L, "Int as Ptr sign-extends")
  let big = 0xFFFFFFFFU
  must(((big as Ptr) as Int64) == 4294967295L, "UInt as Ptr zero-extends")
  must(((big as Ptr) as UInt) == big, "UInt as Ptr as UInt")
  let mut k = 0L
  while k < 16L {
    ptr_write_u8(buf, 64L + k, (k * 13L).to_int())
    k = k + 1L
  }
  let s = sum_bytes(ptr_offset(buf, 64L), 16L)
  must(rd32(buf, 60L) == 77, "rd32 runtime")
  let far = ptr_offset(buf, 4294967296L)
  must(ptr_addr(ptr_offset(far, -4294967296L)) == ptr_addr(buf), "far roundtrip")
  let xs : Array[Int] = [10, 20, 30, 40]
  let dp = array_data_ptr(xs)
  let a0 = xs[1]
  let r0 = ptr_read_i32(dp, 8L)
  let a1 = xs[1]
  must(a0 == a1, "arr idx stable around pure read")
  ptr_write_i32(dp, 8L, 99)
  let a2 = xs[2]
  must(a2 == 99, "write visible")
  io_println(world, "s=" + s.to_string() + " r0=" + r0.to_string() + " a2=" + a2.to_string())
  ptr_free(buf)
  0
}
PION
WANT_PTRSEM="s=17680 r0=30 a2=99"
for MODE in dev rel; do
  FLAG=""
  [ "$MODE" = "rel" ] && FLAG="--release"
  PTR_BIN="$TMP_DIR/ptrsem_${MODE}"
  PION_CACHE_DIR="$TMP_DIR/cas_ptrsem_${MODE}" "$PIONC" build $FLAG -o "$PTR_BIN" "$TMP_DIR/ptrsem.pion"
  GOT_PTR="$("$PTR_BIN" | tr -d '\r')"
  if [ "$GOT_PTR" != "$WANT_PTRSEM" ]; then
    echo "FAIL: ptrsem native $MODE mismatch: got=$GOT_PTR want=$WANT_PTRSEM" >&2
    exit 1
  fi
  if [ "$RUN_WASM" = 1 ]; then
    PTR_WASM="$TMP_DIR/ptrsem_${MODE}.wasm"
    PION_CACHE_DIR="$TMP_DIR/cas_ptrsemw_${MODE}" "$PIONC" build $FLAG --target wasm32 -o "$PTR_WASM" "$TMP_DIR/ptrsem.pion"
    GOT_PTRW="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$PTR_WASM" | tr -d '\r')"
    if [ "$GOT_PTRW" != "$WANT_PTRSEM" ]; then
      echo "FAIL: ptrsem wasm32 $MODE mismatch: got=$GOT_PTRW want=$WANT_PTRSEM" >&2
      exit 1
    fi
  fi
done

}

e2e_pair pilot_and_trap_cases lowering_cases
echo "PASS: p145_pir_diff (4x native, Wasm32=$RUN_WASM + 15x trap/BCE/pair-OOB/short-circuit/alias + P3-3 generics + P3-4 hotloops + P4 flat-copy-push + P5-1 TCO/TRMA + P5-2A runtime ops + boxed Array.pop None + P5-2B views/concurrency + P5-3A selfhost-100% + SForRange closure/BCE + P5-3B emitters/dyn + P5-4A poly/fill/interp/xpkg parity + guarded tuple-match + P5-4B 7-gap & retired-flag + Track 2B-1 inline ptrsem parity + Ptr/integer as casts)"
