#!/bin/sh
# P1-1: Value-identity separation + <= 8 B pure-scalar `val struct` & `Tuple`
# single-`l`-register packing, compact 1B/4B/8B arrays, Option/Result packing,
# vmap keys (incl. IEEE-754 float packed keys), custom Eq, cross-package stub
# parity, Native + Wasm32 dev/release parity, and --profile=all 0-alloc gate.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

cat > "$TMP_DIR/p1_packed.pion" << 'EOF'
#derive(Eq)
enum Kind {
  Alpha
  Beta
  Gamma
}

#derive(Eq)
val struct Flag {
  b : Bool
}

#derive(Eq)
val struct B1 {
  v : Byte
}

#derive(Eq)
val struct I8Wrap {
  v : Int8
}

#derive(Eq)
val struct PairB {
  a : Byte
  b : Byte
}

#derive(Eq)
val struct Rgb {
  r : Byte
  g : Byte
  b : Byte
}

#derive(Eq)
val struct NodeId {
  id : Int
}

#derive(Eq)
val struct Color {
  r : Byte
  g : Byte
  b : Byte
  a : Byte
}

#derive(Eq)
val struct HalfF {
  x : Float
}

#derive(Eq)
val struct CharWrap {
  c : Char
}

#derive(Eq)
val struct EnumWrap {
  k : Kind
}

#derive(Eq)
val struct Vec2f {
  x : Float
  y : Float
}

#derive(Eq)
val struct Id64 {
  v : Int64
}

#derive(Eq)
val struct DblWrap {
  d : Double
}

#derive(Eq)
val struct Mix5 {
  i : Int
  b : Byte
}

#derive(Eq)
val struct Rect4 {
  lo : PairB
  hi : PairB
}

#derive(Eq)
val struct Segment {
  a : NodeId
  b : NodeId
}

#derive(Eq)
val struct NestedMix {
  f : Flag
  id : NodeId
}

#derive(Eq)
val struct StrVal {
  s : String
}

val struct Custom1 {
  tag : Byte
}

impl Eq for Custom1 {
  fn equal(a : Custom1, b : Custom1) -> Bool {
    ((a.tag.to_int()) & 1) == ((b.tag.to_int()) & 1)
  }
}

val struct Custom4 {
  raw : Int
}

impl Eq for Custom4 {
  fn equal(a : Custom4, b : Custom4) -> Bool {
    (a.raw % 10) == (b.raw % 10)
  }
}

#derive(Eq)
val struct NestedCustom {
  c : Custom4
  b : Byte
}

struct PlainId {
  id : Int
}

let CONST_NODE : NodeId = NodeId::{ id: 42 }
let CONST_VEC : Vec2f = Vec2f::{ x: 1.5f, y: -2.5f }
let CONST_PAIR : (Int, Int) = (-7, 99)

fn must(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic("FAIL: " + msg)
  }
}

fn id_gen[T](x : T) -> T {
  x
}

fn wrap_opt_gen[T](x : T) -> Option[T] {
  Some(x)
}

struct Box2[T] {
  v : (T, Int)
}

enum WrapE2[T] {
  EA((T, Int))
  EB
}

struct RecBox2[T] {
  v : (T, Int)
  next : Option[RecBox2[T]]
}

struct PackedHolder {
  mut item : Option[Segment]
}

fn save_seg(s : Segment) -> Int {
  s.a.id + s.b.id
}

fn shadow_save_packed(h : PackedHolder, k : Int) -> Unit {
  let p = Segment::{ a: NodeId::{ id: k }, b: NodeId::{ id: k * 10 } }
  let save_seg = fn(x : Segment) -> Unit { h.item = Some(x) }
  save_seg(p)
}

fn box_mk[T](x : T) -> Box2[T] {
  Box2::{ v: (x, 7) }
}

fn box_first[T](b : Box2[T]) -> T {
  b.v.0
}

fn arr_mk[T](x : T) -> Array[(T, Int)] {
  [(x, 1), (x, 2)]
}

fn we2_mk[T](x : T) -> WrapE2[T] {
  WrapE2::EA((x, 9))
}

fn we2_first[T](e : WrapE2[T], def : T) -> T {
  match e {
    WrapE2::EA(p) => p.0
    WrapE2::EB => def
  }
}

fn rec_box_mk[T](x : T) -> RecBox2[T] {
  RecBox2::{ v: (x, 11), next: None }
}

fn first_arr[T](xs : Array[T]) -> T {
  xs[0]
}

fn make_pair_gen[T](a : T, b : T) -> (T, T) {
  (a, b)
}

fn first_pair_gen[T](p : (T, T)) -> T {
  p.0
}

fn make_node(i : Int) -> NodeId {
  NodeId::{ id: i }
}

fn make_pair(a : Int, b : Int) -> (Int, Int) {
  (a, b)
}

fn add_vec(a : Vec2f, b : Vec2f) -> Vec2f {
  Vec2f::{ x: a.x + b.x, y: a.y + b.y }
}

fn tco_sum(p : Segment, acc : Int) -> Int {
  match p.a.id {
    0 => acc + p.b.id
    n => tco_sum(Segment::{ a: NodeId::{ id: n - 1 }, b: NodeId::{ id: p.b.id + n } }, acc + 1)
  }
}

fn check_spread_order() -> Int {
  let mut log = 0
  let base = Color::{ r: (10).to_byte(), g: (20).to_byte(), b: (30).to_byte(), a: (40).to_byte() }
  let c2 = Color::{
    ..base,
    r: {
      log = log * 10 + 1
      (99).to_byte()
    },
    a: {
      log = log * 10 + 2
      (88).to_byte()
    },
  }
  must(log == 12, "spread eval order")
  must(c2.r.to_int() == 99 && c2.g.to_int() == 20 && c2.b.to_int() == 30 && c2.a.to_int() == 88, "spread fields")
  must(base.r.to_int() == 10 && base.a.to_int() == 40, "spread base unchanged")
  log
}

fn check_sizes_and_sign() -> Unit {
  // 1B packed structs & negative Int8 sign extension
  let f0 = Flag::{ b: false }
  let f1 = Flag::{ b: true }
  must(!f0.b && f1.b && f0 != f1 && f1 == Flag::{ b: true }, "Flag")
  let b1 = B1::{ v: (250).to_byte() }
  must(b1.v.to_int() == 250, "B1")
  let i8n = I8Wrap::{ v: -128 }
  let i8p = I8Wrap::{ v: 127 }
  must(i8n.v.to_int() == -128 && i8p.v.to_int() == 127 && i8n != i8p, "I8Wrap")
  let bu : (Byte, Unit) = ((200).to_byte(), ())
  must(bu.0.to_int() == 200, "(Byte, Unit)")

  // 2B & 3B packed structs + tuple with negative Int8 (no high-bit bleed!)
  let pb = PairB::{ a: (0xab).to_byte(), b: (0xcd).to_byte() }
  must(pb.a.to_int() == 0xab && pb.b.to_int() == 0xcd, "PairB")
  let bi8 : (Bool, Int8) = (true, -5)
  let (b_v, i8_v) = bi8
  must(b_v && i8_v.to_int() == -5 && bi8.0 && bi8.1.to_int() == -5, "(Bool, Int8)")
  let rgb = Rgb::{ r: (12).to_byte(), g: (34).to_byte(), b: (56).to_byte() }
  must(rgb.r.to_int() == 12 && rgb.g.to_int() == 34 && rgb.b.to_int() == 56, "Rgb")

  // 4B packed structs (incl. Int::MIN, -1, 0)
  let n0 = NodeId::{ id: 0 }
  let nm1 = NodeId::{ id: -1 }
  let nmin = NodeId::{ id: -2147483648 }
  must(n0.id == 0 && nm1.id == -1 && nmin.id == -2147483648, "NodeId edge ints")
  let cw = CharWrap::{ c: '中' }
  must(cw.c == '中', "CharWrap")
  let ew = EnumWrap::{ k: Kind::Gamma }
  must(ew.k == Kind::Gamma && ew == EnumWrap::{ k: Kind::Gamma } && ew != EnumWrap::{ k: Kind::Alpha }, "EnumWrap")

  // 5..8B packed structs & tuples (negative Int in slot 0 must NOT corrupt slot 1!)
  let p_neg = make_pair(-1, 42)
  must(p_neg.0 == -1 && p_neg.1 == 42, "(-1, 42) zero-ext slot 0")
  let (pn0, pn1) = p_neg
  must(pn0 == -1 && pn1 == 42, "(-1, 42) destructure")
  let m5a = Mix5::{ i: -1, b: (0x5a).to_byte() }
  let m5b = Mix5::{ i: -1, b: (0x5a).to_byte() }
  must(m5a.i == -1 && m5a.b.to_int() == 0x5a && m5a == m5b && physical_equal(m5a, m5b), "Mix5 padding zero")
  let id64 = Id64::{ v: -9000000000000L }
  must(id64.v == -9000000000000L, "Id64")

  // Nested packed structs (with interior alignment padding)
  let r4 = Rect4::{ lo: PairB::{ a: (1).to_byte(), b: (2).to_byte() }, hi: PairB::{ a: (3).to_byte(), b: (4).to_byte() } }
  must(r4.lo.a.to_int() == 1 && r4.lo.b.to_int() == 2 && r4.hi.a.to_int() == 3 && r4.hi.b.to_int() == 4, "Rect4")
  let seg = Segment::{ a: NodeId::{ id: -3 }, b: NodeId::{ id: 7 } }
  must(seg.a.id == -3 && seg.b.id == 7 && seg == Segment::{ a: NodeId::{ id: -3 }, b: NodeId::{ id: 7 } }, "Segment")
  let nm1v = NestedMix::{ f: Flag::{ b: true }, id: NodeId::{ id: -99 } }
  let nm2v = NestedMix::{ f: Flag::{ b: true }, id: NodeId::{ id: -99 } }
  must(nm1v.f.b && nm1v.id.id == -99 && nm1v == nm2v && physical_equal(nm1v, nm2v), "NestedMix")

  // Packed vs heap val struct (String field stays heap-allocated, Int/Float/Int64 pack)
  let sv1 = StrVal::{ s: "hi" + "!" }
  let sv2 = StrVal::{ s: "hi" + "!" }
  must(sv1.s == "hi!" && sv1 == sv2 && !physical_equal(sv1, sv2), "StrVal heap identity")
  let gp_i = make_pair_gen(123, -456)
  let gp_b = make_pair_gen((7).to_byte(), (9).to_byte())
  let gp_s = make_pair_gen("a" + "b", "c" + "d")
  must(gp_i.0 == 123 && gp_i.1 == -456 && physical_equal(gp_i, (123, -456)), "generic (Int, Int) packed identity")
  must(gp_b.0.to_int() == 7 && gp_b.1.to_int() == 9 && physical_equal(gp_b, ((7).to_byte(), (9).to_byte())), "generic (Byte, Byte) packed identity")
  must(gp_s.0 == "ab" && gp_s.1 == "cd" && !physical_equal(gp_s, ("a" + "b", "c" + "d")), "generic (String, String) heap identity")

  // Top-level consts
  must(CONST_NODE.id == 42 && CONST_VEC.x == 1.5f && CONST_VEC.y == -2.5f && CONST_PAIR.0 == -7 && CONST_PAIR.1 == 99, "consts")

  // Plain struct keeps pointer identity!
  let pl1 = PlainId::{ id: 1 }
  let pl2 = PlainId::{ id: 1 }
  must(physical_equal(pl1, pl1) && !physical_equal(pl1, pl2), "PlainId pointer identity")
}

fn check_option_result_and_floats() -> Unit {
  // CRITICAL: Option[NodeId] must NOT use null niche (`NodeId{id:0}` != None!)
  let o_zero : Option[NodeId] = Some(NodeId::{ id: 0 })
  let o_none : Option[NodeId] = None
  let o_neg : Option[NodeId] = Some(NodeId::{ id: -1 })
  must(o_zero.is_some() && !o_zero.is_none(), "Option[NodeId(0)] is_some")
  must(o_none.is_none() && !o_none.is_some(), "Option[NodeId] None")
  must(o_zero != o_none && o_zero == Some(NodeId::{ id: 0 }), "Option[NodeId(0)] != None")
  must(o_zero.unwrap_or(NodeId::{ id: 99 }).id == 0, "Option[NodeId(0)] unwrap_or")
  must(o_none.unwrap_or(NodeId::{ id: 99 }).id == 99, "Option[NodeId] None unwrap_or")
  match o_zero {
    Some(n) => must(n.id == 0, "match Some(NodeId(0))")
    None => must(false, "match Some(NodeId(0)) hit None")
  }
  match o_neg {
    Some(n) => must(n.id == -1, "match Some(NodeId(-1))")
    None => must(false, "match Some(NodeId(-1)) hit None")
  }

  // Option[Flag(false)] (1B packed all-zero) != None!
  let of0 : Option[Flag] = Some(Flag::{ b: false })
  let ofn : Option[Flag] = None
  must(of0.is_some() && of0 != ofn && of0 == Some(Flag::{ b: false }), "Option[Flag(false)] != None")

  // Option[Vec2f] (8B -> boxed, non-niche)
  let pos_z : Float = 0.0f
  let neg_z : Float = -0.0f
  let nan_f : Float = pos_z / pos_z
  let v_pz = Vec2f::{ x: pos_z, y: pos_z }
  let v_nz = Vec2f::{ x: neg_z, y: pos_z }
  let v_nan = Vec2f::{ x: nan_f, y: 1.0f }
  must(v_pz == v_nz, "Vec2f +0.0 == -0.0")
  must(!physical_equal(v_pz, v_nz), "Vec2f physical_equal +0.0 != -0.0")
  must(v_nan != v_nan && !(v_nan == v_nan), "Vec2f NaN != NaN")
  must(physical_equal(v_nan, v_nan), "Vec2f physical_equal NaN == NaN")

  let ov_pz : Option[Vec2f] = Some(v_pz)
  let ov_nz : Option[Vec2f] = Some(v_nz)
  let ov_nan : Option[Vec2f] = Some(v_nan)
  let ov_none : Option[Vec2f] = None
  must(ov_pz.is_some() && ov_pz != ov_none && ov_pz == ov_nz, "Option[Vec2f] +0 == -0")
  must(ov_nan != ov_nan, "Option[Vec2f] NaN != NaN")

  // Option[HalfF] (4B packed float!)
  let oh_pz : Option[HalfF] = Some(HalfF::{ x: pos_z })
  let oh_nz : Option[HalfF] = Some(HalfF::{ x: neg_z })
  let oh_nan : Option[HalfF] = Some(HalfF::{ x: nan_f })
  must(oh_pz == oh_nz && !physical_equal(oh_pz, oh_nz), "Option[HalfF] +0 == -0 vs physical_equal")
  must(oh_nan != oh_nan && oh_pz != None, "Option[HalfF] NaN & != None")

  // Packed Result[NodeId, Color] & Result[HalfF, NodeId]
  let r_ok : Result[NodeId, Color] = Ok(NodeId::{ id: 0 })
  let r_err : Result[NodeId, Color] = Err(Color::{ r: (1).to_byte(), g: (2).to_byte(), b: (3).to_byte(), a: (4).to_byte() })
  must(r_ok.is_ok() && !r_ok.is_err() && r_err.is_err() && !r_err.is_ok(), "Result[NodeId, Color] tags")
  must(r_ok == Ok(NodeId::{ id: 0 }) && r_ok != r_err, "Result[NodeId, Color] eq")
  let rf1 : Result[HalfF, NodeId] = Ok(HalfF::{ x: pos_z })
  let rf2 : Result[HalfF, NodeId] = Ok(HalfF::{ x: neg_z })
  let rf3 : Result[HalfF, NodeId] = Ok(HalfF::{ x: nan_f })
  must(rf1 == rf2 && rf3 != rf3, "Result[HalfF, NodeId] IEEE-754")

  // DblWrap & (Float, Float) IEEE-754
  let d0 = DblWrap::{ d: 0.0 }
  let dn0 = DblWrap::{ d: -0.0 }
  let dnan = DblWrap::{ d: 0.0 / 0.0 }
  must(d0 == dn0 && !physical_equal(d0, dn0) && dnan != dnan, "DblWrap IEEE-754")
  let fp1 : (Float, Float) = (pos_z, 1.0f)
  let fp2 : (Float, Float) = (neg_z, 1.0f)
  let fp_nan : (Float, Float) = (nan_f, 1.0f)
  must(fp1 == fp2 && !physical_equal(fp1, fp2) && fp_nan != fp_nan, "(Float, Float) IEEE-754")
}

fn check_custom_eq() -> Unit {
  let c1a = Custom1::{ tag: (1).to_byte() }
  let c1b = Custom1::{ tag: (3).to_byte() }
  let c1c = Custom1::{ tag: (2).to_byte() }
  must(c1a == c1b && c1a != c1c, "Custom1 direct eq")
  must([c1a] == [c1b] && [c1a] != [c1c], "Array[Custom1] eq")
  let oc1a : Option[Custom1] = Some(c1a)
  let oc1b : Option[Custom1] = Some(c1b)
  must(oc1a == oc1b && oc1a != None, "Option[Custom1] eq")

  let c4a = Custom4::{ raw: 17 }
  let c4b = Custom4::{ raw: 27 }
  let c4c = Custom4::{ raw: 28 }
  must(c4a == c4b && c4a != c4c, "Custom4 direct eq")
  must([c4a, c4b] == [c4b, c4a] && [c4a] != [c4c], "Array[Custom4] eq")
  let oc4a : Option[Custom4] = Some(c4a)
  let oc4b : Option[Custom4] = Some(c4b)
  must(oc4a == oc4b, "Option[Custom4] eq")
  let rc4a : Result[Custom4, Custom1] = Ok(c4a)
  let rc4b : Result[Custom4, Custom1] = Ok(c4b)
  let rc4e1 : Result[Custom4, Custom1] = Err(c1a)
  let rc4e2 : Result[Custom4, Custom1] = Err(c1b)
  must(rc4a == rc4b && rc4e1 == rc4e2 && rc4a != rc4e1, "Result[Custom4, Custom1] eq")

  let nc1 = NestedCustom::{ c: c4a, b: (5).to_byte() }
  let nc2 = NestedCustom::{ c: c4b, b: (5).to_byte() }
  let nc3 = NestedCustom::{ c: c4b, b: (6).to_byte() }
  must(nc1 == nc2 && nc1 != nc3, "NestedCustom eq")
  let tc1 : (Custom4, Byte) = (c4a, (5).to_byte())
  let tc2 : (Custom4, Byte) = (c4b, (5).to_byte())
  must(tc1 == tc2, "(Custom4, Byte) eq")
}

fn check_arrays_and_strides() -> Unit {
  // 1B stride Array[B1]
  let b1s : Array[B1] = []
  let mut i = 0
  while i < 16 {
    b1s.push(B1::{ v: (i * 7).to_byte() })
    i = i + 1
  }
  let pb1 = unsafe { array_data_ptr(b1s) }
  must(unsafe { ptr_read_u8(pb1, 0L) } == 0 && unsafe { ptr_read_u8(pb1, 1L) } == 7 && unsafe { ptr_read_u8(pb1, 2L) } == 14, "Array[B1] stride=1")
  b1s.swap(1, 2)
  must(b1s[1].v.to_int() == 14 && b1s[2].v.to_int() == 7, "Array[B1] swap")
  must(b1s.contains(B1::{ v: (21).to_byte() }), "Array[B1] contains")

  // 4B stride Array[NodeId] and Array[PairB] (2B rounded up to 4B)
  let nids : Array[NodeId] = []
  i = 0
  while i < 16 {
    nids.push(NodeId::{ id: i - 5 })
    i = i + 1
  }
  let pnid = unsafe { array_data_ptr(nids) }
  must(unsafe { ptr_read_i32(pnid, 0L) } == -5 && unsafe { ptr_read_i32(pnid, 4L) } == -4 && unsafe { ptr_read_i32(pnid, 8L) } == -3, "Array[NodeId] stride=4")
  nids[0] = NodeId::{ id: 777 }
  must(nids[0].id == 777 && nids.pop() == Some(NodeId::{ id: 10 }), "Array[NodeId] set/pop")
  // Constant-fill loop (exercises 4x-unrolled storew path for 4B l-ABI packed vals!)
  let fill_nids : Array[NodeId] = Array::make(32, NodeId::{ id: 0 })
  let mut fi = 0
  while fi < 32 {
    fill_nids[fi] = NodeId::{ id: 12345 }
    fi = fi + 1
  }
  must(fill_nids[0].id == 12345 && fill_nids[31].id == 12345, "Array[NodeId] unrolled fill loop")

  let pbs : FixedArray[PairB] = FixedArray::make(4, PairB::{ a: (1).to_byte(), b: (2).to_byte() })
  pbs[1] = PairB::{ a: (3).to_byte(), b: (4).to_byte() }
  let ppbs = unsafe { fixed_array_data_ptr(pbs) }
  must(unsafe { ptr_read_u8(ppbs, 0L) } == 1 && unsafe { ptr_read_u8(ppbs, 1L) } == 2 && unsafe { ptr_read_u8(ppbs, 4L) } == 3 && unsafe { ptr_read_u8(ppbs, 5L) } == 4, "FixedArray[PairB] stride=4")
  let pbs2 : FixedArray[PairB] = FixedArray::make(4, PairB::{ a: (0).to_byte(), b: (0).to_byte() })
  pbs.blit_to(pbs2, 4)
  must(pbs2[1] == PairB::{ a: (3).to_byte(), b: (4).to_byte() }, "FixedArray[PairB] blit_to")
  pbs2.fill(PairB::{ a: (9).to_byte(), b: (8).to_byte() })
  must(pbs2[3] == PairB::{ a: (9).to_byte(), b: (8).to_byte() }, "FixedArray[PairB] fill")

  // 8B stride Array[Vec2f] & Array[(Int, Int)] & ImmArray
  let vecs : Array[Vec2f] = [Vec2f::{ x: 1.0f, y: 2.0f }, Vec2f::{ x: -0.0f, y: 3.0f }]
  let ivecs : ImmArray[Vec2f] = vecs.to_imm()
  must(ivecs == [Vec2f::{ x: 1.0f, y: 2.0f }, Vec2f::{ x: 0.0f, y: 3.0f }].to_imm(), "ImmArray[Vec2f] == +0/-0")
  let pairs : Array[(Int, Int)] = []
  i = 0
  while i < 10 {
    pairs.push((i, -i))
    i = i + 1
  }
  let mut psum = 0
  for pr in pairs {
    psum = psum + pr.0 - pr.1
  }
  must(psum == 90 && pairs[5].0 == 5 && pairs[5].1 == -5, "Array[(Int, Int)] for-in & index.0")
}

fn check_maps_generics_and_match() -> Unit {
  // 1-word scalar vmap keys: NodeId (4B), Flag (1B), (Int, Int) (8B)
  let mn : Map[NodeId, Int] = Map([])
  mn.set(NodeId::{ id: 0 }, 100)
  mn.set(NodeId::{ id: -1 }, 200)
  mn.set(NodeId::{ id: 7 }, 300)
  must(mn.get(NodeId::{ id: 0 }) == Some(100) && mn.get(NodeId::{ id: -1 }) == Some(200), "Map[NodeId, Int]")
  let mn_keys = mn.keys()
  must(mn_keys.length() == 3 && mn_keys.contains(NodeId::{ id: -1 }), "Map[NodeId, Int] keys")

  let mf : Map[Flag, Int] = Map([])
  mf.set(Flag::{ b: false }, 1)
  mf.set(Flag::{ b: true }, 2)
  must(mf.get(Flag::{ b: false }) == Some(1) && mf.get(Flag::{ b: true }) == Some(2) && mf.keys().length() == 2, "Map[Flag, Int]")

  let mp : Map[(Int, Int), Int] = Map([((1, -2), 11), ((-3, 4), 22)])
  must(mp.get((1, -2)) == Some(11) && mp.get((-3, 4)) == Some(22) && mp.keys().contains((-3, 4)), "Map[(Int, Int), Int]")

  // Float-bearing packed val vmap key: Vec2f (-0.0 MUST match +0.0!)
  let mv : Map[Vec2f, Int] = Map([])
  mv.set(Vec2f::{ x: -0.0f, y: 1.0f }, 55)
  must(mv.get(Vec2f::{ x: 0.0f, y: 1.0f }) == Some(55), "Map[Vec2f, Int] -0.0 == +0.0")
  let mv_keys = mv.keys()
  must(mv_keys.length() == 1 && mv_keys[0] == Vec2f::{ x: 0.0f, y: 1.0f }, "Map[Vec2f, Int] keys")

  // Map with packed val VALUE (<=4B Option packing on get!)
  let mv2 : Map[Int, NodeId] = Map([])
  mv2.set(1, NodeId::{ id: 0 })
  must(mv2.get(1) == Some(NodeId::{ id: 0 }) && mv2.get(2) == None, "Map[Int, NodeId] value Option packing")

  // Generics (poly + mono) & closures
  let gn = id_gen(NodeId::{ id: -42 })
  let gv = id_gen(Vec2f::{ x: 3.0f, y: 4.0f })
  let gp = id_gen((-5, 6))
  must(gn.id == -42 && gv.x == 3.0f && gp.0 == -5 && gp.1 == 6, "id_gen")
  must(wrap_opt_gen(NodeId::{ id: 0 }) == Some(NodeId::{ id: 0 }), "wrap_opt_gen NodeId(0)")
  must(first_arr([NodeId::{ id: 88 }]).id == 88, "first_arr[NodeId]")
  let mp_i = make_pair_gen(11, -22)
  must(first_pair_gen(mp_i) == 11 && mp_i.1 == -22, "make_pair_gen & first_pair_gen")
  // P0-1 regression: generic structs/enums/recursive structs whose substituted fields become packed <=8B tuples
  let bm_i = box_mk(3)
  let bm_s = box_mk("hi" + "!")
  must(bm_i.v.0 == 3 && bm_i.v.1 == 7 && box_first(Box2::{ v: (5, 6) }) == 5, "Box2[Int] mono packed tuple")
  must(bm_s.v.0 == "hi!" && bm_s.v.1 == 7 && box_first(bm_s) == "hi!", "Box2[String] heap tuple")
  let am_i = arr_mk(5)
  must(am_i.length() == 2 && am_i[0].0 == 5 && am_i[1].1 == 2, "arr_mk[Int]")
  let e2_i = we2_mk(13)
  must(we2_first(e2_i, -1) == 13, "WrapE2[Int] mono packed tuple")
  let rb_i = rec_box_mk(17)
  must(rb_i.v.0 == 17 && rb_i.v.1 == 11 && rb_i.next.is_none(), "RecBox2[Int] recursive cycle")
  // Shadowed closure storing 8B packed Segment into boxed Option[Segment]
  let ph = PackedHolder::{ item: None }
  shadow_save_packed(ph, 7)
  let _ = save_seg(Segment::{ a: NodeId::{ id: 1 }, b: NodeId::{ id: 2 } })
  match ph.item {
    Some(sv) => must(sv.a.id == 7 && sv.b.id == 70, "shadow_save_packed Option[Segment]")
    None => must(false, "shadow_save_packed None")
  }
  let cap_v = add_vec(Vec2f::{ x: 1.0f, y: 2.0f }, Vec2f::{ x: 5.0f, y: 6.0f })
  let clo = fn(k : Float) -> Float { cap_v.x + cap_v.y + k }
  must(clo(2.0f) == 16.0f, "closure capture packed Vec2f")

  // Pattern match & TCO match on packed struct field / packed tuple
  let tp = make_pair(3, -4)
  let mres = match tp {
    (3, y) => y * 10
    _ => 0
  }
  must(mres == -40 && (tp is (3, -4)), "match & is packed tuple")
  let seg = Segment::{ a: NodeId::{ id: 5 }, b: NodeId::{ id: 0 } }
  must(tco_sum(seg, 0) == 20, "tco_sum on packed Segment")
  let m_field = match CONST_NODE.id {
    42 => 1
    _ => 0
  }
  must(m_field == 1, "match CONST_NODE.id")

  // While loop field hoisting on packed val struct
  let wv = NodeId::{ id: 7 }
  let mut k = 0
  let mut wsum = 0
  while k < 10 {
    wsum = wsum + wv.id
    k = k + 1
  }
  must(wsum == 70, "while hoist packed struct field")
}

pub fn main(w : World) -> Int {
  let _ = check_spread_order()
  check_sizes_and_sign()
  check_option_result_and_floats()
  check_custom_eq()
  check_arrays_and_strides()
  check_maps_generics_and_match()
  io_println(w, "P1_PACKED_VAL_OK")
  0
}
EOF

echo "=== 1. 4-Mode Parity (Native dev/release + Wasm32 dev/release) ==="
"$PIONC" build -o "$TMP_DIR/p1_dev" "$TMP_DIR/p1_packed.pion"
OUT_DEV=$("$TMP_DIR/p1_dev")
[ "$OUT_DEV" = "P1_PACKED_VAL_OK" ] || { echo "FAIL native dev: $OUT_DEV" >&2; exit 1; }

"$PIONC" build --release -o "$TMP_DIR/p1_rel" "$TMP_DIR/p1_packed.pion"
OUT_REL=$("$TMP_DIR/p1_rel")
[ "$OUT_REL" = "P1_PACKED_VAL_OK" ] || { echo "FAIL native rel: $OUT_REL" >&2; exit 1; }

if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$TMP_DIR/p1_dev.wasm" "$TMP_DIR/p1_packed.pion"
  OUT_WDEV=$(node "$WASM_RT" "$TMP_DIR/p1_dev.wasm")
  [ "$OUT_WDEV" = "P1_PACKED_VAL_OK" ] || { echo "FAIL wasm dev: $OUT_WDEV" >&2; exit 1; }

  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/p1_rel.wasm" "$TMP_DIR/p1_packed.pion"
  OUT_WREL=$(node "$WASM_RT" "$TMP_DIR/p1_rel.wasm")
  [ "$OUT_WREL" = "P1_PACKED_VAL_OK" ] || { echo "FAIL wasm rel: $OUT_WREL" >&2; exit 1; }
fi

echo "=== 2. Cross-Package Cold & Warm .pionstub Parity ==="
mkdir -p "$TMP_DIR/xpkg/lib/src" "$TMP_DIR/xpkg/app/src"
cat > "$TMP_DIR/xpkg/lib/pion.toml" << 'EOF'
[package]
name = "vlib"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xpkg/lib/src/lib.pion" << 'EOF'
#derive(Eq)
pub val struct NodeId {
  pub id : Int
}

#derive(Eq)
pub val struct Vec2f {
  pub x : Float
  pub y : Float
}

pub fn make_node(i : Int) -> NodeId {
  NodeId::{ id: i }
}

pub fn add_vec(a : Vec2f, b : Vec2f) -> Vec2f {
  Vec2f::{ x: a.x + b.x, y: a.y + b.y }
}

pub fn make_pair(a : Int, b : Int) -> (Int, Int) {
  (a, b)
}

pub fn maybe_node(i : Int) -> Option[NodeId] {
  if i < 0 { None } else { Some(NodeId::{ id: i }) }
}

pub fn first_val[T](xs : Array[T]) -> T {
  xs[0]
}

pub struct Box2[T] {
  pub v : (T, Int)
}

pub fn box_mk[T](x : T) -> Box2[T] {
  Box2::{ v: (x, 7) }
}

pub fn box_first[T](b : Box2[T]) -> T {
  b.v.0
}
EOF
cat > "$TMP_DIR/xpkg/app/pion.toml" << 'EOF'
[package]
name = "vapp"
version = "0.1.0"

[dependencies]
vlib = { path = "../lib" }
EOF
cat > "$TMP_DIR/xpkg/app/src/main.pion" << 'EOF'
import "vlib"

pub fn main(w : World) -> Int {
  let n0 = vlib::make_node(0)
  let o0 = vlib::maybe_node(0)
  let on = vlib::maybe_node(-1)
  let v = vlib::add_vec(vlib::Vec2f::{ x: 1.5f, y: 2.5f }, vlib::Vec2f::{ x: 0.5f, y: -0.5f })
  let (a, b) = vlib::make_pair(-3, 9)
  let arr : Array[vlib::NodeId] = [n0, vlib::make_node(7)]
  let f0 = vlib::first_val(arr)
  let bx : vlib::Box2[Int] = vlib::Box2::{ v: (5, 6) }
  let bm = vlib::box_mk(3)
  if n0.id != 0 || o0 != Some(n0) || on != None || v.x != 2.0f || v.y != 2.0f || a != -3 || b != 9 || f0.id != 0 || vlib::box_first(bx) != 5 || bm.v.0 != 3 || bm.v.1 != 7 {
    panic("xpkg mismatch")
  }
  io_println(w, "XPKG_PACKED_OK")
  0
}
EOF
"$PIONC" build --release -o "$TMP_DIR/xpkg_cold" "$TMP_DIR/xpkg/app"
[ "$("$TMP_DIR/xpkg_cold")" = "XPKG_PACKED_OK" ] || { echo "FAIL xpkg cold" >&2; exit 1; }
printf '\n// warm\n' >> "$TMP_DIR/xpkg/app/src/main.pion"
"$PIONC" build --release -o "$TMP_DIR/xpkg_warm" "$TMP_DIR/xpkg/app"
[ "$("$TMP_DIR/xpkg_warm")" = "XPKG_PACKED_OK" ] || { echo "FAIL xpkg warm" >&2; exit 1; }
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/xpkg.wasm" "$TMP_DIR/xpkg/app"
  [ "$(node "$WASM_RT" "$TMP_DIR/xpkg.wasm")" = "XPKG_PACKED_OK" ] || { echo "FAIL xpkg wasm" >&2; exit 1; }
fi

echo "=== 3. Zero-Alloc / Zero-RC Profiler Gate (val_baseline N=10,000) ==="
if [ -n "${PION_RT_PROF_LIB:-}" ] && [ -f "$PION_RT_PROF_LIB" ]; then
  cat > "$TMP_DIR/val_baseline.pion" << 'EOF'
val struct NodeId {
  id : Int
}
val struct Vec2f {
  x : Float
  y : Float
}
val struct Color {
  r : Byte
  g : Byte
  b : Byte
  a : Byte
}

fn make_node(i : Int) -> NodeId { NodeId::{ id: i } }
fn add_vec(a : Vec2f, b : Vec2f) -> Vec2f { Vec2f::{ x: a.x + b.x, y: a.y + b.y } }
fn make_pair(i : Int) -> (Int, Int) { (i, i + 1) }

fn run_natural(n : Int) -> Int {
  let ids : Array[NodeId] = []
  let pts : Array[Vec2f] = []
  let cols : Array[Color] = []
  let mut i = 0
  let mut acc = 0
  while i < n {
    ids.push(make_node(i))
    pts.push(add_vec(Vec2f::{ x: 1.0f, y: 2.0f }, Vec2f::{ x: 3.0f, y: 4.0f }))
    cols.push(Color::{ r: (i & 255).to_byte(), g: (128).to_byte(), b: (64).to_byte(), a: (255).to_byte() })
    let p = make_pair(i)
    acc = acc + p.0 + p.1 + ids[i].id + pts[i].x.to_int() + cols[i].r.to_int()
    i = i + 1
  }
  acc
}

pub fn main(w : World) -> Int {
  io_println(w, run_natural(10000).to_string())
  0
}
EOF
  OUT_PROF="$(env -u PION_RT_LIB "$PIONC" run --release --profile=all --profile-out "$TMP_DIR/val_prof.json" "$TMP_DIR/val_baseline.pion" | head -n 1)"
  [ "$OUT_PROF" = "151308080" ] || { echo "FAIL val_baseline output: $OUT_PROF" >&2; exit 1; }
  python3 -S - "$TMP_DIR/val_prof.json" << 'PY'
import json, sys
d = json.load(open(sys.argv[1]))
m = d["managed"]
rc = d["rc"]
rc_tot = rc["inc"] + rc["dec"] + rc["atomic_inc"] + rc["atomic_dec"]
assert m["alloc_count"] <= 10, f"expected <=10 managed allocs, got {m}"
assert m["inuse_bytes"] == 0, f"expected 0 inuse_bytes, got {m}"
assert rc_tot <= 10, f"expected <=10 rc ops, got {rc}"
print(f"profile gate ok: managed={m['alloc_count']} ({m['alloc_bytes']}B), rc={rc_tot}, backing={d['backing']['alloc_bytes']}B")
PY
fi

echo "PASS: p1_packed_val_unbox"
