#!/bin/sh
# P1D-2: Caller-stack sret for concrete small tuples (arity 2..=8) & concrete non-packed Result[T, E]
# Covers: mutually recursive (Json, Int) parser with tail-forwarding, 5-tuple poly1305,
# mixed 8-tuple (all QBE ABI types w/l/d/s/RC) + 9-tuple fallback, boxed Result[T, E]
# (match/if-let/is/?/#into/unwrap_or/is_ok/is_err/escaping), struct & enum methods (incl. mut self
# & default/named args), TCO self-tail-recursive sret, first-class fn values (incl. method refs),
# discarded RC tuple elements (LSan), inlined helper & scope() inside sret fn, physical_equal
# identity on escaping calls, cross-package cold/warm CAS, Native dev/release + Wasm32 + ASan/LSan,
# and deterministic --profile=alloc 0-alloc / 0-RC proof.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/p1d2_e2e.pion" <<'EOF'
#derive(Eq)
pub enum CryptoErr {
  BadKey
  BadNonce
  ShortBuf(String)
}

#derive(Eq)
pub enum OuterErr {
  Wrapped(String)
  Code(Int)
}

#into
pub fn OuterErr::from_crypto(e : CryptoErr) -> OuterErr {
  match e {
    BadKey => Code(10)
    BadNonce => Code(20)
    ShortBuf(s) => Wrapped("short:" + s)
  }
}

pub enum JVal {
  JNull
  JInt(Int64)
  JStr(String)
  JArr(Array[JVal])
}

pub struct Counter {
  mut n : Int
  tag : String
}

pub fn Counter::bump_pair(mut self : Counter, delta : Int = 1, label : String = "d") -> (Int, String) {
  let cur = black_box(self.n)
  let next = cur + delta
  let k = (next * 3) ^ delta
  if k == -999999 {
    return (0, "unreachable")
  }
  self.n = next
  (self.n, self.tag + ":" + label + ":" + self.n.to_string())
}

pub fn Counter::checked_read(self : Counter, min : Int) -> Result[String, CryptoErr] {
  let cur = black_box(self.n)
  let m = black_box(min)
  if cur < m {
    return Err(CryptoErr::ShortBuf(self.tag))
  }
  Ok(self.tag + "=" + cur.to_string())
}

pub fn Counter::make_pair_static(a : Int, b : Int) -> (Int, Int) {
  let x = black_box(a)
  let y = black_box(b)
  if x == -777777 { return (0, 0) }
  (x + y, x - y)
}

pub enum Mode {
  Fast
  Safe
}

pub fn Mode::step_res(self : Mode, x : Int64) -> Result[Int64, Float] {
  let v = black_box(x)
  match self {
    Fast => if v < 0L { Err(-1.5f) } else { Ok(v * 2L + 1L) }
    Safe => if v < 10L { Err(2.25f) } else { Ok(v + 100L) }
  }
}

// Mutually recursive (JVal, Int) parser exercising sret tail-forwarding across match/if/block
pub fn parse_value(src : String, pos : Int) -> (JVal, Int) {
  let mut p = pos
  while p < src.length() && src.code_unit_at(p) == 32 {
    p = p + 1
  }
  if p >= src.length() {
    return (JVal::JNull, p)
  }
  let c = src.code_unit_at(p)
  if c == 91 {
    parse_array(src, p + 1)
  } else if c == 34 {
    parse_str(src, p + 1)
  } else if c >= 48 && c <= 57 {
    parse_num(src, p)
  } else {
    (JVal::JNull, p + 1)
  }
}

pub fn parse_array(src : String, pos : Int) -> (JVal, Int) {
  let out : Array[JVal] = []
  let mut p = pos
  while p < src.length() {
    while p < src.length() && src.code_unit_at(p) == 32 {
      p = p + 1
    }
    if p < src.length() && src.code_unit_at(p) == 93 {
      return (JVal::JArr(out), p + 1)
    }
    let (elem, next_p) = parse_value(src, p)
    out.push(elem)
    p = next_p
    while p < src.length() && src.code_unit_at(p) == 32 {
      p = p + 1
    }
    if p < src.length() && src.code_unit_at(p) == 44 {
      p = p + 1
    }
  }
  (JVal::JArr(out), p)
}

pub fn parse_str(src : String, pos : Int) -> (JVal, Int) {
  let mut p = pos
  while p < src.length() && src.code_unit_at(p) != 34 {
    p = p + 1
  }
  let s = src.slice(pos, p)
  let next_p = if p < src.length() { p + 1 } else { p }
  (JVal::JStr(s), next_p)
}

pub fn parse_num(src : String, pos : Int) -> (JVal, Int) {
  let mut p = pos
  let mut acc = 0L
  while p < src.length() {
    let c = src.code_unit_at(p)
    if c < 48 || c > 57 {
      break
    }
    acc = acc * 10L + ((c - 48) as Int64)
    p = p + 1
  }
  (JVal::JInt(acc), p)
}

fn jval_checksum(v : JVal) -> Int64 {
  match v {
    JNull => 1L
    JInt(n) => n * 3L + 7L
    JStr(s) => (s.length() as Int64) * 11L + 5L
    JArr(xs) => {
      let mut s = 13L
      let mut i = 0
      while i < xs.length() {
        s = s * 31L + jval_checksum(xs[i])
        i = i + 1
      }
      s
    }
  }
}

// Non-inlined 5-tuple (Tern poly1305_final_reduce shape)
pub fn poly1305_step(
  h0 : UInt64,
  h1 : UInt64,
  h2 : UInt64,
  h3 : UInt64,
  h4 : UInt64,
) -> (UInt64, UInt64, UInt64, UInt64, UInt64) {
  let a0 = black_box(h0)
  let c0 = a0 >> 26UL
  let r0 = a0 & 0x3ffffffUL
  let a1 = h1 + c0
  let c1 = a1 >> 26UL
  let r1 = a1 & 0x3ffffffUL
  let a2 = h2 + c1
  let c2 = a2 >> 26UL
  let r2 = a2 & 0x3ffffffUL
  let a3 = h3 + c2
  let c3 = a3 >> 26UL
  let r3 = a3 & 0x3ffffffUL
  let a4 = h4 + c3
  let c4 = a4 >> 26UL
  let r4 = a4 & 0x3ffffffUL
  let r0b = r0 + c4 * 5UL
  if r0b == 0xffffffffffffffffUL {
    return (0UL, 0UL, 0UL, 0UL, 0UL)
  }
  (r0b, r1, r2, r3, r4)
}

// Mixed 8-tuple covering all QBE ABI types (w, l, d, s, RC) + max sret arity 8
pub fn mixed_8(k : Int) -> (Int, Int64, UInt, UInt64, Double, Float, Bool, String) {
  let a = black_box(k)
  let b = (a as Int64) * 1000000000L - 7L
  let c = (a as UInt) + 42U
  let d = (a as UInt64) + 10000000000UL
  let e = (a as Double) * 0.5 + 1.25
  let f = (a as Float) * 0.25f - 0.5f
  let g = (a & 1) == 0
  let s = "m8:" + a.to_string()
  if a == -888888 {
    return (0, 0L, 0U, 0UL, 0.0, 0.0f, false, "")
  }
  (a, b, c, d, e, f, g, s)
}

// Arity 9 stays boxed (exceeds sret arity cap 8)
pub fn tuple_9(k : Int) -> (Int, Int, Int, Int, Int, Int, Int, Int, Int) {
  let a = black_box(k)
  (a, a + 1, a + 2, a + 3, a + 4, a + 5, a + 6, a + 7, a + 8)
}

// Boxed Result[Bytes, CryptoErr] + ? + #into + cross-rep packed<->boxed
pub fn make_bytes_res(n : Int) -> Result[Bytes, CryptoErr] {
  let k = black_box(n)
  if k < 0 { return Err(CryptoErr::BadKey) }
  if k == 0 { return Err(CryptoErr::BadNonce) }
  if k > 100 { return Err(CryptoErr::ShortBuf("big:" + k.to_string())) }
  let b = Bytes::new(k)
  let mut i = 0
  while i < k {
    b[i] = ((i * 7 + k) & 255) as Byte
    i = i + 1
  }
  Ok(b)
}

pub fn chain_try_into(n : Int) -> Result[String, OuterErr] {
  let b = make_bytes_res(n)?
  let len = b.length()
  let mut sum = 0
  let mut i = 0
  while i < len {
    sum = sum + (b[i] as Int)
    i = i + 1
  }
  Ok("len=" + len.to_string() + ",sum=" + sum.to_string())
}

// Packed Result -> sret Result via `?`
pub fn packed_sub(n : Int) -> Result[Int, Mode] {
  let k = black_box(n)
  if k < 0 { Err(Mode::Fast) } else { Ok(k * 3) }
}

pub fn packed_to_sret(n : Int) -> Result[String, Mode] {
  let v = packed_sub(n)?
  Ok("v=" + v.to_string())
}

// sret Result -> packed Result via `?`
pub fn sret_to_packed(n : Int) -> Result[Int, Mode] {
  let s = packed_to_sret(n)?
  Ok(s.length())
}

// TCO self-tail-recursive sret functions (both tuple and boxed Result)
pub fn tco_pair(n : Int, a : Int64, b : String) -> (Int64, String) {
  if n <= 0 {
    (a, b)
  } else {
    tco_pair(n - 1, a + (n as Int64), b)
  }
}

pub fn tco_res(n : Int, acc : Int64) -> Result[Int64, String] {
  if n < 0 {
    return Err("neg:" + n.to_string())
  }
  if n == 0 {
    Ok(acc)
  } else {
    tco_res(n - 1, acc + (n as Int64))
  }
}

// Small helper likely to be inlined into an sret caller (tests cur_sret_ptr isolation!)
fn tiny_helper_match(x : Int) -> Int {
  let m = if x > 0 { Some(x * 2) } else { None }
  match m {
    Some(v) => v + 1
    None => -1
  }
}

pub fn sret_calling_inline_and_scope(w : World, x : Int) -> (Int, String) {
  let base = tiny_helper_match(x)
  let s = "h=" + base.to_string()
  let extra = AtomicInt::new(0)
  scope(w, fn(_sc : Scope) -> Unit {
    if x == 42 {
      let _ = extra.fetch_add(100)
      return
    }
    let _ = extra.fetch_add(1)
  })
  (base + extra.load(), s)
}

// Discarded RC tuple element (tests LSan 0 leaks) + early return inside tuple element
pub fn make_str_pair(n : Int) -> (String, String) {
  let k = black_box(n)
  let s1 = "left-" + k.to_string()
  let s2 = "right-" + (k * 2).to_string()
  if k == -1 { return ("early-l", "early-r") }
  (s1, s2)
}

pub fn early_ret_in_tuple_elem(cond : Bool) -> (String, String) {
  let first = "alloc-" + black_box(123).to_string()
  (first, {
    if cond {
      return ("short", "circuit")
    }
    "normal-" + black_box(456).to_string()
  })
}

fn apply_pair_fn(f : (Int, Int) -> (Int, Int), a : Int, b : Int) -> Int {
  let (x, y) = f(a, b)
  x * 10 + y
}

fn apply_res_fn(f : (Int) -> Result[String, OuterErr], n : Int) -> String {
  match f(n) {
    Ok(s) => "OK:" + s
    Err(OuterErr::Code(c)) => "CODE:" + c.to_string()
    Err(OuterErr::Wrapped(w)) => "WRAP:" + w
  }
}

fn must(ok : Bool, msg : String) -> Unit {
  if !ok { panic("FAIL: " + msg) }
}

pub fn main(w : World) -> Int {
  // 1. Recursive (JVal, Int) parser
  let (jv, end_p) = parse_value("[1, \"hi\", [2, 3, \"pion\"], 42]", 0)
  must(end_p == 29, "parse end_p=" + end_p.to_string())
  let chk = jval_checksum(jv)
  must(chk == 24739714L, "jval checksum=" + chk.to_string())

  // 2. 5-tuple poly1305
  let (p0, p1, p2, p3, p4) = poly1305_step(
    0x4000001UL,
    0x3ffffffUL,
    0x4000000UL,
    0x3ffffffUL,
    0x4000000UL,
  )
  must(p0 == 6UL && p1 == 0UL && p2 == 1UL && p3 == 0UL && p4 == 1UL, "poly1305")

  // 3. Mixed 8-tuple + 9-tuple fallback
  let (m0, m1, m2, m3, m4, m5, m6, m7) = mixed_8(-4)
  must(m0 == -4 && m1 == -4000000007L && m2 == 38U && m3 == 9999999996UL, "mixed8 ints")
  must(m4 == -0.75 && m5 == -1.5f && m6 == true && m7 == "m8:-4", "mixed8 fp/str")
  let (t0, t1, t2, t3, t4, t5, t6, t7, t8) = tuple_9(10)
  must(t0 + t1 + t2 + t3 + t4 + t5 + t6 + t7 + t8 == 126, "tuple9")

  // 4. Boxed Result + ? + #into + all Result consumers + escaping identity
  must(chain_try_into(4).is_ok(), "chain ok")
  must(chain_try_into(-1).is_err(), "chain err")
  must(chain_try_into(4).unwrap_or("bad") == "len=4,sum=58", "chain unwrap_or")
  must(chain_try_into(0).unwrap_or("fallback") == "fallback", "chain err unwrap_or")
  must(chain_try_into(4) is Ok(_), "is Ok")
  must(!(chain_try_into(200) is Ok(_)), "not is Ok")
  if let Ok(s) = chain_try_into(3) {
    must(s == "len=3,sum=30", "if let Ok")
  } else {
    must(false, "if let Ok failed")
  }
  match chain_try_into(200) {
    Err(OuterErr::Wrapped(ws)) => must(ws == "short:big:200", "into wrapped")
    _ => must(false, "into wrapped mismatch")
  }
  must(packed_to_sret(7) == Ok("v=21"), "packed->sret ok")
  must(packed_to_sret(-2) == Err(Mode::Fast), "packed->sret err")
  must(sret_to_packed(7) == Ok(4), "sret->packed ok")
  must(sret_to_packed(-2) == Err(Mode::Fast), "sret->packed err")

  // Escaping identity: <=8B pure-scalar tuple packs by value; >8B sret tuple & boxed Result yield distinct heap boxes
  let esc_p1 = Counter::make_pair_static(3, 4)
  let esc_p2 = Counter::make_pair_static(3, 4)
  must(esc_p1 == esc_p2 && physical_equal(esc_p1, esc_p2), "packed <=8B tuple value identity")
  let esc_t1 = poly1305_step(1UL, 2UL, 3UL, 4UL, 5UL)
  let esc_t2 = poly1305_step(1UL, 2UL, 3UL, 4UL, 5UL)
  must(esc_t1 == esc_t2 && !physical_equal(esc_t1, esc_t2), "escaping sret tuple identity")
  let esc_r1 = chain_try_into(2)
  let esc_r2 = chain_try_into(2)
  must(esc_r1 == esc_r2 && !physical_equal(esc_r1, esc_r2), "escaping res identity")

  // 5. Struct & enum methods (mut self, default/named args)
  let mut ctr = Counter::{ n: 10, tag: "c" }
  let (cn1, cs1) = ctr.bump_pair()
  must(cn1 == 11 && cs1 == "c:d:11" && ctr.n == 11, "mut self default")
  let (cn2, cs2) = ctr.bump_pair(label = "hi", delta = 5)
  must(cn2 == 16 && cs2 == "c:hi:16" && ctr.n == 16, "mut self named")
  must(ctr.checked_read(10) == Ok("c=16"), "method ok")
  must(ctr.checked_read(20) == Err(CryptoErr::ShortBuf("c")), "method err")
  must(Mode::Fast.step_res(5L) == Ok(11L), "enum method fast ok")
  must(Mode::Fast.step_res(-1L) == Err(-1.5f), "enum method fast err")
  must(Mode::Safe.step_res(10L) == Ok(110L), "enum method safe ok")
  must(Mode::Safe.step_res(3L) == Err(2.25f), "enum method safe err")

  // 6. TCO self-tail-recursive sret
  let (ta, tb) = tco_pair(100, 0L, "tco")
  must(ta == 5050L && tb == "tco", "tco_pair")
  must(tco_res(100, 0L) == Ok(5050L), "tco_res ok")
  must(tco_res(-5, 0L) == Err("neg:-5"), "tco_res err")

  // 7. Inlined helper & scope() inside sret function
  let (sh1, ss1) = sret_calling_inline_and_scope(w, 42)
  must(sh1 == 185 && ss1 == "h=85", "sret inline+scope early ret")
  let (sh2, ss2) = sret_calling_inline_and_scope(w, 5)
  must(sh2 == 12 && ss2 == "h=11", "sret inline+scope normal")

  // 8. Discarded RC tuple elements + early return in tuple element
  let (_, keep_r) = make_str_pair(9)
  let (keep_l, _) = make_str_pair(11)
  must(keep_r == "right-18" && keep_l == "left-11", "discarded rc tuple slot")
  let (er1, er2) = early_ret_in_tuple_elem(true)
  must(er1 == "short" && er2 == "circuit", "early ret in tuple elem true")
  let (er3, er4) = early_ret_in_tuple_elem(false)
  must(er3 == "alloc-123" && er4 == "normal-456", "early ret in tuple elem false")

  // 9. First-class fn values wrapping sret functions & methods
  let fp = Counter::make_pair_static
  must(apply_pair_fn(fp, 9, 4) == 135, "fn value tuple")
  let fr = chain_try_into
  must(apply_res_fn(fr, 2) == "OK:len=2,sum=11", "fn value res ok")
  must(apply_res_fn(fr, -1) == "CODE:10", "fn value res err")
  must(apply_res_fn(fr, 200) == "WRAP:short:big:200", "fn value res wrap")

  // 10. Nested sret call inside sret call & block arg
  let (ns1, ns2) = Counter::make_pair_static({
    let (a, b) = Counter::make_pair_static(5, 2)
    a + b
  }, 4)
  must(ns1 == 14 && ns2 == 6, "nested sret")

  io_println(w, "P1D2_OK chk=" + chk.to_string())
  0
}
EOF

OUT_DEV=$("$PIONC" run "$TMP/p1d2_e2e.pion")
OUT_REL=$("$PIONC" run --release "$TMP/p1d2_e2e.pion")
[ "$OUT_DEV" = "P1D2_OK chk=24739714" ] || { echo "FAIL dev: $OUT_DEV"; exit 1; }
[ "$OUT_REL" = "P1D2_OK chk=24739714" ] || { echo "FAIL rel: $OUT_REL"; exit 1; }

if command -v node >/dev/null 2>&1; then
  OUT_WASM=$("$PIONC" run --target wasm32 "$TMP/p1d2_e2e.pion")
  [ "$OUT_WASM" = "P1D2_OK chk=24739714" ] || { echo "FAIL wasm: $OUT_WASM"; exit 1; }
fi

# ASan (+ LSan on Linux) leak/UAF check on the full E2E
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1"
fi
if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP/libpionrt_asan.a" >/dev/null 2>&1; then
  "$PIONC" build --emit-obj "$TMP/p1d2_asan.o" "$TMP/p1d2_e2e.pion"
  "$CC_BIN" -fsanitize=address "$TMP/p1d2_asan.o" "$TMP/libpionrt_asan.a" -lm -lpthread -o "$TMP/p1d2_asan"
  OUT_ASAN=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP/p1d2_asan")
  [ "$OUT_ASAN" = "P1D2_OK chk=24739714" ] || { echo "FAIL asan: $OUT_ASAN"; exit 1; }
fi

# Cross-package cold vs warm CAS sret ABI test (.pionstub signature-only consistency)
mkdir -p "$TMP/xpkg/lib/src" "$TMP/xpkg/app/src"
cat > "$TMP/xpkg/pion.toml" <<'EOF'
[workspace]
members = ["lib", "app"]
EOF

cat > "$TMP/xpkg/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF

cat > "$TMP/xpkg/lib/src/lib.pion" <<'EOF'
pub struct PairBox {
  pub x : Int64
  pub s : String
}

pub fn PairBox::split(self : PairBox) -> (Int64, String) {
  let v = black_box(self.x)
  if v == -999999L { return (0L, "") }
  (v * 2L, self.s + "!")
}

pub fn x_pair(a : Int, b : Double) -> (Int, Double, String) {
  let k = black_box(a)
  if k == -999999 { return (0, 0.0, "") }
  (k + 1, b * 2.0, "xp:" + k.to_string())
}

pub fn x_res(a : Int64) -> Result[String, Int64] {
  let k = black_box(a)
  if k < 0L { Err(k - 1L) } else { Ok("ok:" + k.to_string()) }
}
EOF

cat > "$TMP/xpkg/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib = { path = "../lib" }
EOF

cat > "$TMP/xpkg/app/src/main.pion" <<'EOF'
import "lib"

fn wrap_x(n : Int64) -> Result[String, Int64] {
  let s = lib::x_res(n)?
  Ok(s + "#")
}

pub fn main(w : World) -> Int {
  let (a, d, s) = lib::x_pair(7, 1.5)
  let pb = lib::PairBox::{ x: 21L, s: "hi" }
  let (px, ps) = pb.split()
  let r1 = wrap_x(5L).unwrap_or("bad")
  let r2 = match wrap_x(-3L) {
    Ok(_) => -1L
    Err(e) => e
  }
  let fp = lib::x_pair
  let (fa, _, fs) = fp(9, 2.0)
  let fr = lib::x_res
  let rs = match fr(8L) {
    Ok(v) => v
    Err(_) => "e"
  }
  if a != 8 || d != 3.0 || s != "xp:7" || px != 42L || ps != "hi!" || r1 != "ok:5#" || r2 != -4L || fa != 10 || fs != "xp:9" || rs != "ok:8" {
    panic("xpkg mismatch")
  }
  io_println(w, "XPKG_OK")
  0
}
EOF

mkdir -p "$TMP/xpkg_cas"
PION_CACHE_DIR="$TMP/xpkg_cas" "$PIONC" build -o "$TMP/xpkg_cold" "$TMP/xpkg/app"
OUT_X1=$("$TMP/xpkg_cold")
[ "$OUT_X1" = "XPKG_OK" ] || { echo "FAIL xpkg cold: $OUT_X1"; exit 1; }
# Touch app only so lib is loaded from warm .pionstub CAS!
printf '\n// warm\n' >> "$TMP/xpkg/app/src/main.pion"
PION_CACHE_DIR="$TMP/xpkg_cas" "$PIONC" build -o "$TMP/xpkg_warm" "$TMP/xpkg/app"
OUT_X2=$("$TMP/xpkg_warm")
[ "$OUT_X2" = "XPKG_OK" ] || { echo "FAIL xpkg warm: $OUT_X2"; exit 1; }
if command -v node >/dev/null 2>&1; then
  OUT_XW=$(PION_CACHE_DIR="$TMP/xpkg_cas" "$PIONC" run --target wasm32 "$TMP/xpkg/app")
  [ "$OUT_XW" = "XPKG_OK" ] || { echo "FAIL xpkg wasm: $OUT_XW"; exit 1; }
fi

# Deterministic --profile=alloc 0-alloc / 0-RC proof across 5-tuple, boxed Result, and recursive tail-forwarding
cat > "$TMP/p1d2_zero_alloc.pion" <<'EOF'
pub fn poly1305_step(
  h0 : UInt64,
  h1 : UInt64,
  h2 : UInt64,
  h3 : UInt64,
  h4 : UInt64,
) -> (UInt64, UInt64, UInt64, UInt64, UInt64) {
  let a0 = black_box(h0)
  let c0 = a0 >> 26UL
  let r0 = a0 & 0x3ffffffUL
  let a1 = h1 + c0
  let c1 = a1 >> 26UL
  let r1 = a1 & 0x3ffffffUL
  let a2 = h2 + c1
  let c2 = a2 >> 26UL
  let r2 = a2 & 0x3ffffffUL
  let a3 = h3 + c2
  let c3 = a3 >> 26UL
  let r3 = a3 & 0x3ffffffUL
  let a4 = h4 + c3
  let c4 = a4 >> 26UL
  let r4 = a4 & 0x3ffffffUL
  if r0 == 0xffffffffffffffffUL {
    return (0UL, 0UL, 0UL, 0UL, 0UL)
  }
  (r0 + c4 * 5UL, r1, r2, r3, r4)
}

pub fn res64_step(i : Int64, acc : Int64) -> Result[Int64, Double] {
  let a = black_box(i)
  let b = (a ^ 0x5a5a5a5aL) + acc
  let c = (b * 3L) ^ (a >> 1L)
  if (a & 7L) == 0L {
    return Err((a as Double) * 0.5)
  }
  Ok(c & 0x7fffffffL)
}

pub fn res64_chain(i : Int64, acc : Int64) -> Result[Int64, Double] {
  let v = res64_step(i, acc)?
  Ok(v + 1L)
}

pub fn rec_parse_expr(depth : Int, pos : Int, seed : Int64) -> (Int64, Int) {
  let d = black_box(depth)
  if d <= 0 {
    rec_parse_atom(pos, seed)
  } else {
    let (v1, p1) = rec_parse_expr(d - 1, pos + 1, seed + 3L)
    rec_parse_atom(p1, v1 ^ (d as Int64))
  }
}

pub fn rec_parse_atom(pos : Int, seed : Int64) -> (Int64, Int) {
  let p = black_box(pos)
  let s = seed * 31L + (p as Int64)
  if p == -999999 {
    return (0L, 0)
  }
  (s, p + 1)
}

bench "sret_30k_zero_alloc" {
  let mut h0 = 1UL
  let mut h1 = 2UL
  let mut h2 = 3UL
  let mut h3 = 4UL
  let mut h4 = 5UL
  let mut acc = 0L
  let mut i = 0
  while i < 10000 {
    let (r0, r1, r2, r3, r4) = poly1305_step(h0 + (i as UInt64), h1, h2, h3, h4)
    h0 = r0
    h1 = r1
    h2 = r2
    h3 = r3
    h4 = r4
    match res64_chain(i as Int64, acc) {
      Ok(v) => acc = (acc + v) & 0x7fffffffL
      Err(e) => acc = acc + (e as Int64)
    }
    let (pv, pp) = rec_parse_expr(2, i, acc)
    acc = (acc ^ pv) + (pp as Int64)
    i = i + 1
  }
  let _ = black_box(h0 + h1 + h2 + h3 + h4 + (acc as UInt64))
}
EOF

(cd "$ROOT_DIR" && env -u PION_RT_LIB "$PIONC" bench --profile=alloc --iters 1 --samples 1 --profile-out "$TMP/zero_alloc.prof.json" "$TMP/p1d2_zero_alloc.pion" >/dev/null)
python3 -S - "$TMP/zero_alloc.prof.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["managed"]["alloc_count"] == 0, f"expected 0 managed allocs, got {d['managed']}"
assert d["backing"]["alloc_count"] == 0, f"expected 0 backing allocs, got {d['backing']}"
assert d["rc"]["inc"] == 0 and d["rc"]["dec"] == 0 and d["rc"]["destroy"] == 0, f"expected 0 rc, got {d['rc']}"
PY

echo "PASS: p1d2_sret_tuple_res (dev/release/wasm32/asan+lsan/xpkg + 0 allocs / 0 RC)"
