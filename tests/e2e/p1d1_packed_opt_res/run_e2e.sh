#!/bin/sh
# P1D-1: Unboxed 64-bit packed Option[S32] & Result[S32, E32] end-to-end verification
# Covers: all 8 S32 Option payloads, negative sign extension, IEEE-754 Float == vs physical_equal,
# custom non-reflexive impl Eq on UnitEnum, cross-rep `?` (boxed<->packed & #into), generics,
# Array/Map/val struct containers, Native dev/release + Wasm32 parity, and deterministic 0-alloc proof.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/p1d1_e2e.pion" <<'EOF'
pub enum CryptoErr {
  BadKey
  BadNonce
  BadTag
  ShortBuf
}

pub enum WeirdEq {
  A
  B
}

impl Eq for WeirdEq {
  fn equal(x : WeirdEq, y : WeirdEq) -> Bool {
    match (x, y) {
      (A, B) | (B, A) => true
      _ => false
    }
  }
}

pub enum OuterErr {
  FromCrypto(Int)
  Other
}

#into
pub fn OuterErr::from_crypto(e : CryptoErr) -> OuterErr {
  match e {
    BadKey => FromCrypto(1)
    BadNonce => FromCrypto(2)
    BadTag => FromCrypto(3)
    ShortBuf => FromCrypto(4)
  }
}

pub val struct PackedRec {
  oi : Option[Int]
  r : Result[Int, CryptoErr]
}

fn id_gen[T](x : T) -> T { x }

fn unwrap_gen[T](o : Option[T], d : T) -> T {
  match o {
    Some(v) => v
    None => d
  }
}

fn opt_eq_gen[T : Eq](a : Option[T], b : Option[T]) -> Bool { a == b }
fn res_eq_gen[T : Eq, E : Eq](a : Result[T, E], b : Result[T, E]) -> Bool { a == b }

fn make_opt_int(x : Int) -> Option[Int] { if x == -999 { None } else { Some(x) } }
fn make_opt_i8(x : Int8) -> Option[Int8] { if x == (0 as Int8) { None } else { Some(x) } }
fn make_opt_byte(x : Byte) -> Option[Byte] { if x == (0 as Byte) { None } else { Some(x) } }
fn make_opt_bool(c : Int) -> Option[Bool] { if c < 0 { None } else { Some(c > 0) } }
fn make_opt_char(c : Int) -> Option[Char] { if c < 0 { None } else { Some('λ') } }
fn make_opt_uint(x : UInt) -> Option[UInt] { if x == (0 as UInt) { None } else { Some(x) } }
fn make_opt_unit(ok : Bool) -> Option[Unit] { if ok { Some(()) } else { None } }
fn make_opt_float(x : Float, ok : Bool) -> Option[Float] { if ok { Some(x) } else { None } }

pub fn crypto_step(i : Int, acc : Int) -> Result[Int, CryptoErr] {
  let a = black_box(i)
  let b = a ^ 0x5a5a5a5a
  let c = (b + acc) & 0x7fffffff
  let d = (c * 3) ^ (a >> 1)
  let e = d + (acc ^ 17)
  if a < 0 { return Err(CryptoErr::BadKey) }
  if a == 999999 { return Err(CryptoErr::BadNonce) }
  if a == 888888 { return Err(CryptoErr::BadTag) }
  if a == 777777 { return Err(CryptoErr::ShortBuf) }
  Ok(e & 0x7fff)
}

pub fn crypto_unit_step(i : Int) -> Result[Unit, CryptoErr] {
  let v = crypto_step(i, 7)?
  if v < 0 { Err(CryptoErr::BadTag) } else { Ok(()) }
}

pub fn try_boxed_to_packed(r : Result[Int64, CryptoErr]) -> Result[Int, CryptoErr] {
  let v = r?
  Ok(v as Int)
}

pub fn try_packed_to_boxed(r : Result[Int, CryptoErr]) -> Result[Int64, CryptoErr] {
  let v = r?
  Ok((v as Int64) * 10L)
}

pub fn try_packed_into_boxed(r : Result[Int, CryptoErr]) -> Result[Int, OuterErr] {
  let v = r?
  Ok(v + 1)
}

fn must(ok : Bool, msg : String) -> Unit {
  if !ok { panic("FAIL: " + msg) }
}

pub fn main(w : World) -> Int {
  must(make_opt_int(-1) == Some(-1), "opt int -1")
  must(make_opt_int(-2147483648) == Some(-2147483648), "opt int min")
  must(make_opt_int(0) == Some(0), "opt int 0")
  must(make_opt_int(-999) == None, "opt int none")
  must(make_opt_int(0) != None, "opt int Some(0) != None")
  must(make_opt_int(-42).unwrap_or(5) == -42, "opt int unwrap_or")
  must(make_opt_int(-999).unwrap_or(-7) == -7, "opt int none unwrap_or")

  must(make_opt_i8(-128 as Int8) == Some(-128 as Int8), "opt i8 -128")
  must(make_opt_i8(-1 as Int8).unwrap_or(5 as Int8) == (-1 as Int8), "opt i8 -1 sign ext")
  must(make_opt_i8(0 as Int8) == None, "opt i8 none")

  must(make_opt_byte(255 as Byte) == Some(255 as Byte), "opt byte 0xff")
  must(make_opt_byte(0 as Byte) == None, "opt byte none")

  must(make_opt_bool(0) == Some(false), "opt bool Some(false)")
  must(make_opt_bool(0) != None, "opt bool Some(false) != None")
  must(make_opt_bool(1) == Some(true), "opt bool Some(true)")
  must(make_opt_bool(-1) == None, "opt bool None")

  must(make_opt_char(1) == Some('λ'), "opt char")
  must(make_opt_char(-1) == None, "opt char none")

  let umax = -1 as UInt
  must(make_opt_uint(umax) == Some(umax), "opt uint max")
  must(make_opt_uint(0 as UInt) == None, "opt uint none")

  must(make_opt_unit(true) == Some(()), "opt unit Some(())")
  must(make_opt_unit(true) != None, "opt unit Some(()) != None")
  must(make_opt_unit(false) == None, "opt unit None")

  let f0 = 0.0 as Float
  let fn0 = -0.0 as Float
  let fnan = (0.0 as Float) / (0.0 as Float)
  let f_pos0 = make_opt_float(f0, true)
  let f_neg0 = make_opt_float(fn0, true)
  let f_nan = make_opt_float(fnan, true)
  let f_none = make_opt_float(1.0 as Float, false)
  must(f_pos0 == f_neg0, "opt float +0 == -0")
  must(!physical_equal(f_pos0, f_neg0), "opt float phys +0 != -0")
  must(f_nan != f_nan, "opt float NaN != NaN")
  must(!(f_nan == f_nan), "opt float !(NaN == NaN)")
  must(f_none == None, "opt float None")

  let rf1 : Result[Float, Int8] = Ok(f0)
  let rf2 : Result[Float, Int8] = Ok(fn0)
  let rf_nan : Result[Float, Int8] = Ok(fnan)
  let rfe : Result[Float, Int8] = Err(-5 as Int8)
  must(rf1 == rf2, "res float +0 == -0")
  must(rf_nan != rf_nan, "res float NaN != NaN")
  must(rfe == Err(-5 as Int8), "res err i8 -5")

  let rw1 : Result[Int, WeirdEq] = Err(WeirdEq::A)
  let rw2 : Result[Int, WeirdEq] = Err(WeirdEq::B)
  let rw3 : Result[Int, WeirdEq] = Err(WeirdEq::A)
  must(rw1 == rw2, "custom Eq A == B")
  must(rw1 != rw3, "custom Eq A != A")
  must(res_eq_gen(rw1, rw2), "generic custom Eq")

  must(try_boxed_to_packed(Ok(42L)) == Ok(42), "b2p ok")
  must(try_boxed_to_packed(Err(CryptoErr::BadTag)) == Err(CryptoErr::BadTag), "b2p err")
  must(try_packed_to_boxed(Ok(-3)) == Ok(-30L), "p2b ok")
  must(try_packed_to_boxed(Err(CryptoErr::ShortBuf)) == Err(CryptoErr::ShortBuf), "p2b err")
  match try_packed_into_boxed(Err(CryptoErr::BadNonce)) {
    Err(FromCrypto(2)) => ()
    _ => panic("FAIL: #into err")
  }

  must(id_gen(make_opt_int(-12)) == Some(-12), "id_gen opt")
  must(unwrap_gen(make_opt_int(-12), 0) == -12, "unwrap_gen opt")
  must(opt_eq_gen(make_opt_int(5), Some(5)), "opt_eq_gen")
  let arr : Array[Result[Int, CryptoErr]] = [Ok(-1), Err(CryptoErr::BadTag), Ok(42)]
  must(arr[0] == Ok(-1) && arr[1] == Err(CryptoErr::BadTag) && arr[2] == Ok(42), "array of packed result")
  let m : Map[String, Option[Int]] = Map([("k1", Some(-9)), ("k2", None)])
  must(m.get("k1") == Some(Some(-9)) && m.get("k2") == Some(None), "map of packed option")
  let recs : Array[PackedRec] = [PackedRec::{ oi: Some(-3), r: Err(CryptoErr::BadKey) }, PackedRec::{ oi: None, r: Ok(99) }]
  must(recs[0].oi == Some(-3) && recs[0].r == Err(CryptoErr::BadKey), "val struct flat array 0")
  must(recs[1].oi == None && recs[1].r == Ok(99), "val struct flat array 1")

  // Unannotated if/match merging untyped Result arms (loop-tested for flag reset)
  let mut ui = 0
  while ui < 12 {
    let r_if = if (ui & 1) == 0 { Ok(ui * 3 - 5) } else { Err(CryptoErr::BadTag) }
    if (ui & 1) == 0 {
      must(r_if == Ok(ui * 3 - 5), "unannotated if Ok")
    } else {
      must(r_if == Err(CryptoErr::BadTag), "unannotated if Err")
    }
    let r_m = match ui % 3 {
      0 => Ok(ui + 10)
      1 => Err(CryptoErr::BadKey)
      _ => Err(CryptoErr::BadNonce)
    }
    if ui % 3 == 0 {
      must(r_m == Ok(ui + 10), "unannotated match Ok")
    } else if ui % 3 == 1 {
      must(r_m == Err(CryptoErr::BadKey), "unannotated match Err1")
    } else {
      must(r_m == Err(CryptoErr::BadNonce), "unannotated match Err2")
    }
    let t_if = if (ui & 1) == 0 {
      (Ok(ui), "ok_" + ui.to_string())
    } else {
      (Err(CryptoErr::ShortBuf), "err_" + ui.to_string())
    }
    if (ui & 1) == 0 {
      must(t_if.0 == Ok(ui) && t_if.1 == "ok_" + ui.to_string(), "tuple if Ok")
      must(t_if == (Ok(ui), "ok_" + ui.to_string()), "tuple eq untyped Ok")
    } else {
      must(t_if.0 == Err(CryptoErr::ShortBuf) && t_if.1 == "err_" + ui.to_string(), "tuple if Err")
      must(t_if == (Err(CryptoErr::ShortBuf), "err_" + ui.to_string()), "tuple eq untyped Err")
    }
    ui = ui + 1
  }

  let mut acc = 0
  let mut i = 0
  while i < 10000 {
    match crypto_step(i, acc) {
      Ok(v) => acc = (acc + v) & 0x7fffffff
      Err(_) => acc = acc - 1
    }
    match crypto_unit_step(i) {
      Ok(()) => acc = acc + 1
      Err(_) => acc = acc - 1
    }
    i = i + 1
  }

  // Unannotated `let r = Ok(x)` / `Err(e)` (built boxed because unconstructed arm is
  // unresolved per SPEC §3.3) flowing into all container/concurrency/closure/ctor sinks,
  // nested Result[Result[Int, E], E], mixed tuples, dual packed+boxed flow, and unannotated arrays.
  let sink_check = fn(r : Result[Int, CryptoErr], want : Int, tag : String) -> Unit {
    let got = match r {
      Ok(v) => v
      Err(CryptoErr::BadKey) => -100
      Err(CryptoErr::BadNonce) => -200
      Err(CryptoErr::BadTag) => -300
      Err(CryptoErr::ShortBuf) => -400
    }
    must(got == want, "untyped sink " + tag)
  }
  let sa : Array[Result[Int, CryptoErr]] = []
  let ur1 = Ok(1)
  sa.push(ur1)
  sink_check(sa[0], 1, "Array::push")
  let ur2 = Err(CryptoErr::BadNonce)
  sa[0] = ur2
  sink_check(sa[0], -200, "arr[i]=r")
  let sfa : FixedArray[Result[Int, CryptoErr]] = FixedArray::make(2, Ok(0))
  let ur3 = Ok(3)
  sfa[0] = ur3
  sink_check(sfa[0], 3, "fixed[i]=r")
  sfa.fill(ur3)
  sink_check(sfa[1], 3, "fixed.fill(r)")
  let sfa2 : FixedArray[Result[Int, CryptoErr]] = FixedArray::make(2, ur2)
  sink_check(sfa2[1], -200, "FixedArray::make(n, r)")
  let sm : Map[String, Result[Int, CryptoErr]] = Map([])
  let ur4 = Ok(4)
  sm.set("a", ur4)
  sink_check(sm.get("a").unwrap_or(Ok(-1)), 4, "Map::set")
  let ur5 = Err(CryptoErr::BadKey)
  sm["b"] = ur5
  sink_check(sm.get("b").unwrap_or(Ok(-1)), -100, "map[k]=r")
  let ur6 = Ok(6)
  let sm2 : Map[String, Result[Int, CryptoErr]] = Map([("c", ur6)])
  sink_check(sm2.get("c").unwrap_or(Ok(-1)), 6, "Map literal")
  let sch : Channel[Result[Int, CryptoErr]] = Channel::new(2)
  let ur7 = Ok(7)
  let _ = sch.send(ur7)
  sink_check(sch.recv().unwrap_or(Ok(-1)), 7, "Channel::send")
  let ur8 = Ok(8)
  let smx : Mutex[Result[Int, CryptoErr]] = Mutex::new(ur8)
  let sv8 = smx.lock()
  smx.unlock()
  sink_check(sv8, 8, "Mutex::new")
  smx.set(ur5)
  let sv8b = smx.lock()
  smx.unlock()
  sink_check(sv8b, -100, "Mutex::set")
  let sclo = fn(x : Result[Int, CryptoErr]) -> Result[Int, CryptoErr] { x }
  let ur9 = Ok(9)
  sink_check(sclo(ur9), 9, "closure arg")
  let ur10 = Ok(10)
  let so : Option[Result[Int, CryptoErr]] = Some(ur10)
  sink_check(so.unwrap_or(Ok(-1)), 10, "Some(r)")
  let none_res : Option[Result[Int, CryptoErr]] = None
  sink_check(none_res.unwrap_or(ur10), 10, "unwrap_or(r)")
  let ur11 = Ok(11)
  let sn : Result[Result[Int, CryptoErr], CryptoErr] = Ok(ur11)
  sink_check(sn.unwrap_or(Ok(-1)), 11, "Ok(r)")
  let ur12 = Ok(12)
  sa.push(ur12)
  must(sa[1].is_ok(), "is_ok after push")
  must(sa.contains(ur12), "Array::contains(r)")
  // Nested untyped `Ok(Ok(13))` flowing into boxed outer Result containing packed inner Result
  let ur13 = Ok(13)
  let unested = Ok(ur13)
  let sn_arr : Array[Result[Result[Int, CryptoErr], CryptoErr]] = []
  sn_arr.push(unested)
  sink_check(sn_arr[0].unwrap_or(Ok(-1)), 13, "nested Ok(Ok(13))")
  // Mixed tuple (untyped Result + already-packed Result) normalized slot-by-slot without segfault
  let packed_ok : Result[Int, CryptoErr] = Ok(14)
  let mixed_t = (ur1, packed_ok)
  let mt_arr : Array[(Result[Int, CryptoErr], Result[Int, CryptoErr])] = []
  mt_arr.push(mixed_t)
  sink_check(mt_arr[0].0, 1, "mixed tuple slot 0")
  sink_check(mt_arr[0].1, 14, "mixed tuple slot 1")
  // Dual flow: same unannotated `ur1` flows into BOTH packed Result[Int, CryptoErr] AND boxed Result[Int, String]
  let dual_packed : Array[Result[Int, CryptoErr]] = [ur1]
  let dual_boxed : Array[Result[Int, String]] = [ur1]
  sink_check(dual_packed[0], 1, "dual packed")
  must(dual_boxed[0] == Ok(1), "dual boxed")
  // Unannotated array literal refined by second element (must not double-free element 0)
  let unann_arr = [ur1, Err(CryptoErr::BadTag)]
  sink_check(unann_arr[0], 1, "unann arr[0]")
  sink_check(unann_arr[1], -300, "unann arr[1]")

  io_println(w, "P1D1_OK acc=" + acc.to_string())
  0
}
EOF

OUT_DEV=$("$PIONC" run "$TMP/p1d1_e2e.pion")
OUT_REL=$("$PIONC" run --release "$TMP/p1d1_e2e.pion")
[ "$OUT_DEV" = "P1D1_OK acc=164554544" ] || { echo "FAIL dev: $OUT_DEV"; exit 1; }
[ "$OUT_REL" = "P1D1_OK acc=164554544" ] || { echo "FAIL rel: $OUT_REL"; exit 1; }

if command -v node >/dev/null 2>&1; then
  OUT_WASM=$("$PIONC" run --target wasm32 "$TMP/p1d1_e2e.pion")
  [ "$OUT_WASM" = "P1D1_OK acc=164554544" ] || { echo "FAIL wasm: $OUT_WASM"; exit 1; }
fi

# ASan (+ LSan on Linux) leak/UAF check on the full E2E including untyped sinks
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1"
fi
if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP/libpionrt_asan.a" >/dev/null 2>&1; then
  "$PIONC" build --emit-obj "$TMP/p1d1_asan.o" "$TMP/p1d1_e2e.pion"
  "$CC_BIN" -fsanitize=address "$TMP/p1d1_asan.o" "$TMP/libpionrt_asan.a" -lm -lpthread -o "$TMP/p1d1_asan"
  OUT_ASAN=$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP/p1d1_asan")
  [ "$OUT_ASAN" = "P1D1_OK acc=164554544" ] || { echo "FAIL asan: $OUT_ASAN"; exit 1; }
fi

cat > "$TMP/p1d1_zero_alloc.pion" <<'EOF'
pub enum CryptoErr {
  BadKey
  BadNonce
  BadTag
}

pub fn crypto_step(i : Int, acc : Int) -> Result[Int, CryptoErr] {
  let a = black_box(i)
  let b = a ^ 0x5a5a5a5a
  let c = (b + acc) & 0x7fffffff
  let d = (c * 3) ^ (a >> 1)
  let e = d + (acc ^ 17)
  if a < 0 { return Err(CryptoErr::BadKey) }
  if a == 999999 { return Err(CryptoErr::BadNonce) }
  if a == 888888 { return Err(CryptoErr::BadTag) }
  Ok(e & 0x7fff)
}

pub fn opt_step(i : Int) -> Option[Int] {
  let a = black_box(i)
  let b = (a * 7) ^ 0x1234
  let c = b + (a >> 2)
  if (c & 7) == 0 { None } else { Some(c) }
}

bench "packed_20k_zero_alloc" {
  let mut acc = 0
  let mut i = 0
  while i < 10000 {
    match crypto_step(i, acc) {
      Ok(v) => acc = (acc + v) & 0x7fffffff
      Err(_) => acc = acc - 1
    }
    match opt_step(i) {
      Some(v) => acc = (acc + v) & 0x7fffffff
      None => acc = acc + 1
    }
    i = i + 1
  }
  let _ = black_box(acc)
}
EOF

(cd "$ROOT_DIR" && env -u PION_RT_LIB "$PIONC" bench --profile=alloc --iters 1 --samples 1 --profile-out "$TMP/zero_alloc.prof.json" "$TMP/p1d1_zero_alloc.pion" >/dev/null)
python3 - "$TMP/zero_alloc.prof.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["managed"]["alloc_count"] == 0, f"expected 0 managed allocs, got {d['managed']}"
assert d["backing"]["alloc_count"] == 0, f"expected 0 backing allocs, got {d['backing']}"
assert d["rc"]["inc"] == 0 and d["rc"]["dec"] == 0 and d["rc"]["destroy"] == 0, f"expected 0 rc, got {d['rc']}"
PY

echo "PASS: p1d1_packed_opt_res (dev/release/wasm32 + 0 allocs / 0 RC)"
