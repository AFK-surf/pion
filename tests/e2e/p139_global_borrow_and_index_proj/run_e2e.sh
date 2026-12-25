#!/bin/sh
# End-to-end verification for PR D (`pionc-v0.35`):
#   1. Direct heap TStruct/TTuple field projection on `container[idx].field`
#      (scalar + RC fields, Array/FixedArray/ImmArray, tuple elements).
#   2. Non-shadowed immutable top-level `let` global borrowing (0 RC for
#      `has_live_active_sub`, global struct fields, global arrays, global tuples,
#      and local shadowing safety).
#   3. Adversarial mutation guards: `g_mut.arr[mutate()].field` and
#      `Struct::{ ..g_mut.cur, field: mutate() }` must NOT UAF under ASan/LSan.
#   4. Compact self-recursive function release inline RC (`@_rci_fast_`/`@_rcd_fast_`).
#   5. Multithreaded `ImmArray` projection under TSan, `--profile=alloc,rc --retained`
#      zero-leak checks, and Wasm32 parity.
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc}"
if [ ! -x "$PIONC" ]; then
  echo "missing pionc binary: $PIONC" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"

echo "=== E2E: p139_global_borrow_and_index_proj ==="

cat > "$TMP_DIR/p139.pion" <<'PION'
struct SigNode {
  mut alive : Bool
  mut flags : Int
  name : String
}

struct SigState {
  mut active_sub : Int
  nodes : Array[SigNode]
}

struct TreeNode {
  slot : Int
  parent : Int
  label : String
}

struct Tree {
  nodes : Array[TreeNode]
}

struct MutBox {
  mut tag : Int
  label : String
  extra : String
}

struct MutDeep {
  mut text : String
}

struct MutHolder {
  mut arr : Array[MutBox]
  mut cur : MutBox
  mut key_str : String
  deep : MutDeep
}

val struct ValPt {
  x : Int
  y : Int
}

struct RecNode {
  num : Int
  label : String
  next : Option[RecNode]
}

let g : SigState = SigState::{
  active_sub: 1,
  nodes: [
    SigNode::{ alive: false, flags: 4, name: "dead" },
    SigNode::{ alive: true, flags: 1, name: "live_1" },
    SigNode::{ alive: true, flags: 4, name: "disposing" },
  ],
}

let g_items : Array[SigNode] = [
  SigNode::{ alive: true, flags: 11, name: "item_0" },
  SigNode::{ alive: true, flags: 22, name: "item_1" },
]

let g_pair : (String, Int) = ("pair_tag", 33)

let g_mut : MutHolder = MutHolder::{
  arr: [MutBox::{ tag: 100, label: "old_arr_0", extra: "old_ext_0" }],
  cur: MutBox::{ tag: 200, label: "old_cur_lbl", extra: "old_cur_ext" },
  key_str: "init_key",
  deep: MutDeep::{ text: "init_deep" },
}

let g_pts : Array[ValPt] = [ValPt::{ x: 1, y: 2 }]

let g_strs : Array[String] = ["init_str_0"]

fn has_live_active_sub() -> Bool {
  g.active_sub >= 0 &&
    g.nodes[g.active_sub].alive &&
    (g.nodes[g.active_sub].flags & 4) == 0
}

fn Tree::read_slots(self : Tree, p : Int) -> Int {
  self.nodes[p].slot + self.nodes[p].parent
}

fn Tree::read_label_len(self : Tree, p : Int) -> Int {
  let s = self.nodes[p].label
  s.length()
}

fn test_global_signals() -> Int {
  let mut score = 0
  g.active_sub = 1
  if has_live_active_sub() {
    score = score + 10
  }
  g.active_sub = 0
  if !has_live_active_sub() {
    score = score + 5
  }
  g.active_sub = 2
  if !has_live_active_sub() {
    score = score + 5
  }
  g.active_sub = -1
  if !has_live_active_sub() {
    score = score + 5
  }
  g.active_sub = 1
  if g_items[0].flags == 11 && g_items[1].name == "item_1" && g_pair.0 == "pair_tag" && g_pair.1 == 33 {
    score = score + 15
  }
  score
}

fn test_local_shadowing() -> Int {
  let g = SigState::{
    active_sub: 0,
    nodes: [SigNode::{ alive: true, flags: 99, name: "shadow_0" }],
  }
  if g.active_sub == 0 && g.nodes[0].flags == 99 && g.nodes[0].name == "shadow_0" {
    12
  } else {
    0
  }
}

fn test_heap_and_tuple_proj(seed : Int) -> Int {
  let nodes : Array[TreeNode] = []
  let tuples : Array[(String, Int)] = []
  let mut i = 0
  while i < 8 {
    nodes.push(TreeNode::{ slot: i * 3, parent: i - 1, label: "n_" + (seed + i).to_string() })
    tuples.push(("t_" + (seed + i).to_string(), i * 10))
    i = i + 1
  }
  let t = Tree::{ nodes: nodes }
  let mut sum = 0
  let mut j = 0
  while j < 8 {
    sum = sum + t.read_slots(j) + t.read_label_len(j)
    let ts = tuples[j].0
    sum = sum + ts.length() + tuples[j].1
    j = j + 1
  }
  // slots: sum(3j + j - 1, j=0..7) = 4*28 - 8 = 104
  // labels: "n_1".."n_8" -> 8 * 3 = 24
  // tuples.0: "t_1".."t_8" -> 8 * 3 = 24; tuples.1: 10*28 = 280
  if sum == 432 { 20 } else { 0 }
}

fn replace_g_mut_arr(seed : Int) -> Int {
  g_mut.arr = [
    MutBox::{
      tag: 999,
      label: "new_arr_" + seed.to_string(),
      extra: "new_ext_" + seed.to_string(),
    },
  ]
  0
}

fn replace_g_mut_cur(seed : Int) -> Int {
  g_mut.cur = MutBox::{
    tag: 888,
    label: "new_cur_" + seed.to_string(),
    extra: "new_cext_" + seed.to_string(),
  }
  77
}

// Adversarial 1 & 2: mutating g_mut.arr / g_mut.cur inside index/spread override
// must NOT UAF old heap values under ASan/LSan!
fn test_mut_global_adversarial(seed : Int) -> Int {
  g_mut.arr = [
    MutBox::{
      tag: 100 + seed,
      label: "orig_arr_" + seed.to_string(),
      extra: "orig_ext_" + seed.to_string(),
    },
  ]
  let old_lbl = g_mut.arr[replace_g_mut_arr(seed)].label
  g_mut.cur = MutBox::{
    tag: 200 + seed,
    label: "orig_cur_" + seed.to_string(),
    extra: "orig_cext_" + seed.to_string(),
  }
  let updated = MutBox::{ ..g_mut.cur, tag: replace_g_mut_cur(seed) }
  let ok1 = old_lbl == "orig_arr_" + seed.to_string() && g_mut.arr[0].tag == 999
  let ok2 = updated.tag == 77 &&
    updated.label == "orig_cur_" + seed.to_string() &&
    updated.extra == "orig_cext_" + seed.to_string() &&
    g_mut.cur.tag == 888
  if ok1 && ok2 { 25 } else { 0 }
}

fn build_rec(n : Int) -> Option[RecNode] {
  let mut cur : Option[RecNode] = Option::None
  let mut i = 0
  while i < n {
    cur = Some(RecNode::{ num: i + 1, label: "r_" + i.to_string(), next: cur })
    i = i + 1
  }
  cur
}

fn rec_walk(n : Option[RecNode]) -> Int {
  match n {
    Some(node) => {
      let s = node.label
      let rest = rec_walk(node.next)
      node.num + s.length() + rest
    }
    None => 0
  }
}

fn rec_walk_owned(n : Option[RecNode]) -> Int {
  match n {
    Some(node) => {
      let s = node.label + "!"
      let rest = rec_walk_owned(node.next)
      node.num + s.length() + rest
    }
    None => 0
  }
}

fn test_rec_walk() -> Int {
  let head = build_rec(10)
  // vals: 1..10 = 55; labels "r_0".."r_9" each len 3 -> 30 (total 85); with "!" -> 40 (total 95)
  let r = rec_walk(head)
  let r2 = rec_walk_owned(head)
  if r == 85 && r2 == 95 { 18 } else { 0 }
}

fn test_mt_imm_proj(world : World) -> Int {
  let tmp : Array[TreeNode] = []
  let mut i = 0
  while i < 16 {
    tmp.push(TreeNode::{ slot: i * 2, parent: i, label: "mt_" + i.to_string() })
    i = i + 1
  }
  let frozen : ImmArray[TreeNode] = ImmArray::from_array(tmp)
  let ch : Channel[Int] = Channel::new(8)
  scope(world, fn(s : Scope) -> Unit {
    let mut w = 0
    while w < 4 {
      let wid = w
      let shared = frozen
      spawn(s, fn() -> Unit {
        let mut acc = 0
        let mut r = 0
        while r < 25 {
          let mut j = 0
          while j < shared.length() {
            let lbl = shared[j].label
            acc = acc + shared[j].slot + shared[j].parent + lbl.length()
            j = j + 1
          }
          r = r + 1
        }
        ch.send(if acc == 10750 { 7 + (if wid >= 0 { 0 } else { 1 }) } else { 0 })
      })
      w = w + 1
    }
  })
  // per round: sum(3j, j=0..15) = 3*120 = 360; len("mt_0".."mt_9")=40, len("mt_10".."mt_15")=30 -> 70; round = 430; 25 rounds = 10750
  let mut sum = 0
  let mut k = 0
  while k < 4 {
    match ch.recv() {
      Some(v) => sum = sum + v
      None => panic("missing mt result")
    }
    k = k + 1
  }
  if sum == 28 { 30 } else { 0 }
}

fn replace_g_mut_key(seed : Int) -> Int {
  g_mut.key_str = "replaced_key_" + seed.to_string()
  0
}

fn replace_g_mut_deep(seed : Int) -> String {
  g_mut.deep.text = "replaced_deep_" + seed.to_string()
  "orig_deep_" + seed.to_string()
}

fn replace_g_strs(seed : Int) -> String {
  g_strs[0] = "replaced_s_" + seed.to_string()
  "orig_s_" + seed.to_string()
}

fn realloc_g_pts(seed : Int) -> Int {
  let mut i = 0
  while i < 64 {
    g_pts.push(ValPt::{ x: seed + i, y: i })
    i = i + 1
  }
  5
}

fn apply_val1(f : (ValPt) -> Int) -> Int {
  f(g_pts[0])
}

fn apply_val2(seed : Int, f : (ValPt, Int) -> Int) -> Int {
  f(g_pts[0], realloc_g_pts(seed))
}

fn apply_val_lit(out : Array[ValPt], seed : Int, f : (ValPt, Int) -> ValPt) -> Unit {
  out.push(f(g_pts[0], realloc_g_pts(seed)))
}

// Adversarial 3: inline closures receiving flat-POD `val struct` from mutable global `Array[ValPt]`
// must NEVER pass interior array pointers across realloc or body overwrite.
fn test_inline_closure_global_flat_adversarial(seed : Int) -> Int {
  g_pts.clear()
  g_pts.push(ValPt::{ x: 11, y: 22 })
  let r1 = apply_val2(seed, fn(p : ValPt, k : Int) -> Int { p.x + p.y + k })
  g_pts.clear()
  g_pts.push(ValPt::{ x: 13, y: 24 })
  let out : Array[ValPt] = []
  apply_val_lit(out, seed, fn(p : ValPt, k : Int) -> ValPt { ValPt::{ x: p.x + k, y: p.y } })
  g_pts.clear()
  g_pts.push(ValPt::{ x: 42, y: 7 })
  let r3 = apply_val1(fn(p : ValPt) -> Int {
    g_pts[0] = ValPt::{ x: 99, y: 99 }
    p.x
  })
  if r1 == 38 && out.length() == 1 && out[0].x == 18 && out[0].y == 24 && r3 == 42 && g_pts[0].x == 99 {
    20
  } else {
    0
  }
}

// Adversarial 4: `m.set(g_mut.key_str, f())` and `sb.write_substring(g_mut.key_str, f(), n)`
// must retain `g_mut.key_str` across sibling argument calls that overwrite `g_mut.key_str`.
fn test_mut_global_sibling_arg_adversarial(seed : Int) -> Int {
  g_mut.key_str = "orig_key_" + seed.to_string()
  let m : Map[String, Int] = Map([])
  m.set(g_mut.key_str, replace_g_mut_key(seed))
  let ok1 = match m.get("orig_key_" + seed.to_string()) {
    Some(v) => v == 0
    None => false
  }
  g_mut.key_str = "sub_key_" + seed.to_string()
  let sb = StringBuilder::new()
  sb.write_substring(g_mut.key_str, replace_g_mut_key(seed + 1), 7)
  let ok2 = sb.to_string() == "sub_key"
  if ok1 && ok2 { 20 } else { 0 }
}

// Adversarial 5: depth-2 global mut field chain and mutable global `Array[String]`
// in binary `==`, `Map::set`, and aliased-local sibling-call cases must NOT UAF.
let g_local_kb_store : Array[MutDeep] = []
let g_local_arr_store : Array[Array[String]] = []

fn clobber_aliased_kb(seed : Int) -> Int {
  g_local_kb_store[0].text = "clobbered_kb_" + seed.to_string()
  0
}

fn clobber_aliased_arr(seed : Int) -> Int {
  g_local_arr_store[0][0] = "clobbered_arr_" + seed.to_string()
  0
}

fn clobber_global_strs_int(seed : Int) -> Int {
  g_strs[0] = "clobbered_gs_" + seed.to_string()
  9
}

fn clobber_global_deep_int(seed : Int) -> Int {
  g_mut.deep.text = "clobbered_gd_" + seed.to_string()
  8
}

fn test_mut_global_chain_and_arr_eq_adversarial(seed : Int) -> Int {
  g_mut.deep.text = "orig_deep_" + seed.to_string()
  let ok1 = g_mut.deep.text == replace_g_mut_deep(seed)
  g_strs[0] = "orig_s_" + seed.to_string()
  let ok2 = g_strs[0] == replace_g_strs(seed)
  // Global mutable array element & global mut field chain as Map::set key across sibling call.
  g_strs[0] = "gkey_" + seed.to_string()
  let m1 : Map[String, Int] = Map([])
  m1.set(g_strs[0], clobber_global_strs_int(seed))
  let ok3 = match m1.get("gkey_" + seed.to_string()) {
    Some(v) => v == 9
    None => false
  }
  g_mut.deep.text = "dkey_" + seed.to_string()
  let m2 : Map[String, Int] = Map([])
  m2.set(g_mut.deep.text, clobber_global_deep_int(seed))
  let ok4 = match m2.get("dkey_" + seed.to_string()) {
    Some(v) => v == 8
    None => false
  }
  // Aliased local mut field & local mutable array across sibling calls in Map::set + write_substring.
  let kb = MutDeep::{ text: "lkey_" + seed.to_string() }
  g_local_kb_store.clear()
  g_local_kb_store.push(kb)
  let m3 : Map[String, Int] = Map([])
  m3.set(kb.text, clobber_aliased_kb(seed))
  let ok5 = match m3.get("lkey_" + seed.to_string()) {
    Some(v) => v == 0
    None => false
  }
  kb.text = "lsub_" + seed.to_string()
  let sb = StringBuilder::new()
  sb.write_substring(kb.text, clobber_aliased_kb(seed + 1), 4)
  let ok6 = sb.to_string() == "lsub"
  let xs : Array[String] = ["larr_" + seed.to_string()]
  g_local_arr_store.clear()
  g_local_arr_store.push(xs)
  let m4 : Map[String, Int] = Map([])
  m4.set(xs[0], clobber_aliased_arr(seed))
  let ok7 = match m4.get("larr_" + seed.to_string()) {
    Some(v) => v == 0
    None => false
  }
  if ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7 { 20 } else { 0 }
}

struct PinNode {
  label : String
  child : Option[PinNode]
}

struct PinPair {
  opt : Option[PinNode]
  tag : Int
}

enum PinFour {
  PFA(PinNode)
  PFB(Int)
  PFC(Int)
  PFD(Int)
}

struct PinCbBox {
  cb : (Int) -> Int
  tag : Int
}

fn pin_dyn(seed : Int, prefix : String) -> String {
  prefix + "_" + seed.to_string() + "_" + (seed * 7 + 3).to_string()
}

fn pin_mk_node(seed : Int) -> PinNode {
  PinNode::{
    label: pin_dyn(seed, "lbl"),
    child: Some(PinNode::{ label: pin_dyn(seed + 1, "gc"), child: None }),
  }
}

fn pin_mk_opt(seed : Int) -> Option[PinNode] {
  Some(pin_mk_node(seed))
}

fn pin_c1(seed : Int) -> Int {
  let opt = pin_mk_opt(seed)
  match opt {
    Some(n) => return [opt].length() + (n.label + "!").length()
    None => 0
  }
}

fn pin_c2(seed : Int) -> Int {
  let opt = pin_mk_opt(seed)
  if opt is Some(n) {
    return [opt].length() + (n.label + "!").length()
  }
  0
}

fn pin_c3(seed : Int) -> Int {
  let opt = pin_mk_opt(seed)
  match (opt, 1) {
    (Some(n), _) => return [opt].length() + (n.label + "!").length()
    _ => 0
  }
}

fn pin_c4(seed : Int) -> Int {
  let p = PinPair::{ opt: pin_mk_opt(seed), tag: seed }
  match p.opt {
    Some(n) => return [PinPair::{ ..p, opt: None }].length() + (n.label + "!").length()
    None => 0
  }
}

fn pin_c5(seed : Int) -> Int {
  let s = pin_dyn(seed, "clo")
  let opt : Option[(Int) -> Int] = Some(fn(x : Int) -> Int { (s + "!").length() + x })
  match opt {
    Some(f) => return f([opt].length())
    None => 0
  }
}

fn pin_c6(seed : Int) -> Int {
  let fw = PinFour::PFA(pin_mk_node(seed))
  match fw {
    PFA(n) => return [fw].length() + (n.label + "!").length()
    PFB(x) => x
    PFC(x) => x
    PFD(x) => x
  }
}

fn pin_c7(seed : Int) -> Int {
  let opt = pin_mk_opt(seed)
  if opt is Some(c) && c.child is Some(gc) {
    return [opt].length() + (gc.label + "!").length()
  }
  0
}

fn pin_c8(seed : Int) -> (Int, Int) {
  let opt = pin_mk_opt(seed)
  match opt {
    Some(n) => return ([opt].length(), (n.label + "!").length())
    None => (0, 0)
  }
}

fn pin_c9(seed : Int) -> Int {
  if pin_mk_opt(seed) is Some(c) && c.child is Some(gc) {
    return [c].length() + (gc.label + "!").length()
  }
  0
}

fn pin_c10(seed : Int, flag : Bool) -> Int {
  let opt = pin_mk_opt(seed)
  match opt {
    Some(n) if flag => return [opt].length() + (n.label + "!").length()
    _ => 0
  }
}

fn pin_c11(seed : Int) -> Int {
  let arr : Array[Option[PinNode]] = [pin_mk_opt(seed)]
  match arr[0] {
    Some(n) => return [arr].length() + (n.label + "!").length()
    None => 0
  }
}

fn pin_c12(seed : Int) -> Int {
  let s = pin_dyn(seed, "fld")
  let box = PinCbBox::{ cb: fn(x : Int) -> Int { (s + "!").length() + x }, tag: seed }
  return box.cb([PinCbBox::{ ..box, tag: seed + 1 }].length())
}

fn test_borrow_owner_pinning() -> Int {
  let mut i = 1
  while i <= 15 {
    let el = pin_dyn(i, "lbl").length() + 1
    let eg = pin_dyn(i + 1, "gc").length() + 1
    let ec = pin_dyn(i, "clo").length() + 1
    let ef = pin_dyn(i, "fld").length() + 1
    let (a8, b8) = pin_c8(i)
    if pin_c1(i) != 1 + el ||
      pin_c2(i) != 1 + el ||
      pin_c3(i) != 1 + el ||
      pin_c4(i) != 1 + el ||
      pin_c5(i) != 1 + ec ||
      pin_c6(i) != 1 + el ||
      pin_c7(i) != 1 + eg ||
      a8 != 1 || b8 != el ||
      pin_c9(i) != 1 + eg ||
      pin_c10(i, true) != 1 + el ||
      pin_c11(i) != 1 + el ||
      pin_c12(i) != 1 + ef {
      return 0
    }
    i = i + 1
  }
  10
}

fn main(world : World) -> Int {
  let mut total = 0
  total = total + test_global_signals()
  total = total + test_local_shadowing()
  total = total + test_heap_and_tuple_proj(1)
  total = total + test_mut_global_adversarial(7)
  total = total + test_inline_closure_global_flat_adversarial(9)
  total = total + test_mut_global_sibling_arg_adversarial(5)
  total = total + test_mut_global_chain_and_arr_eq_adversarial(3)
  total = total + test_rec_walk()
  total = total + test_mt_imm_proj(world)
  total = total + test_borrow_owner_pinning()
  io_println(world, "p139_ok:" + total.to_string())
  0
}
PION

# 1. Build dev + release native binaries and verify release SSA invariants.
"$PIONC" build -o "$TMP_DIR/p139_dev" "$TMP_DIR/p139.pion"
"$PIONC" build --release --emit-ssa "$TMP_DIR/p139_rel.ssa" -o "$TMP_DIR/p139_rel" "$TMP_DIR/p139.pion"

python3 -S - "$TMP_DIR/p139_rel.ssa" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
funcs = re.split(r'\n(?=export function |function )', ssa)
def get_fn(substr):
    for f in funcs:
        hdr = f.splitlines()[0] if f.splitlines() else ""
        if substr in hdr:
            return f
    raise AssertionError(f"missing function {substr}")

f_sig = get_fn("has_live_active_sub(")
assert "$pion_rc_inc" not in f_sig and "$pion_rc_dec" not in f_sig, f"has_live_active_sub must have 0 RC:\n{f_sig}"

f_slots = get_fn("Tree__read_slots(")
assert "$pion_rc_inc" not in f_slots and "$pion_rc_dec" not in f_slots, f"Tree::read_slots must have 0 RC:\n{f_slots}"

f_rec = get_fn("rec_walk(")
assert "$pion_rc_inc" not in f_rec and "$pion_rc_dec" not in f_rec, f"rec_walk must have 0 RC:\n{f_rec}"

f_rec_owned = get_fn("rec_walk_owned(")
assert ("@_rci_fast_" in f_rec_owned or "@_rcd_fast_" in f_rec_owned), f"rec_walk_owned must inline RC fast paths:\n{f_rec_owned}"
PY

DEV_OUT="$("$TMP_DIR/p139_dev")"
REL_OUT="$("$TMP_DIR/p139_rel")"
echo "p139_global_borrow_and_index_proj -> dev=$DEV_OUT release=$REL_OUT"
[ "$DEV_OUT" = "p139_ok:215" ] || { echo "FAIL: unexpected dev output ($DEV_OUT)" >&2; exit 1; }
[ "$DEV_OUT" = "$REL_OUT" ] || { echo "FAIL: dev/release mismatch ($DEV_OUT vs $REL_OUT)" >&2; exit 1; }

# 2. ASan/LSan and TSan checks (fail closed when PION_REQUIRE_SANITIZERS=1).
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
TSAN_RT="${PION_TSAN_RT_LIB:-}"
if { [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; } || { [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; }; then
  "$PIONC" build --release --emit-obj "$TMP_DIR/p139.o" "$TMP_DIR/p139.pion"
fi
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$CC_BIN" -fsanitize=address "$TMP_DIR/p139.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p139_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p139_asan")"
  [ "$ASAN_OUT" = "$REL_OUT" ] || { echo "FAIL: asan mismatch ($ASAN_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p139_global_borrow_and_index_proj ASan/LSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "p139_global_borrow_and_index_proj ASan/LSan: skipped (no ASan runtime)"
fi

if [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; then
  "$CC_BIN" -fsanitize=thread "$TMP_DIR/p139.o" "$TSAN_RT" -lm -lpthread -o "$TMP_DIR/p139_tsan"
  TSAN_OUT="$(TSAN_OPTIONS="halt_on_error=1" "$TMP_DIR/p139_tsan")"
  [ "$TSAN_OUT" = "$REL_OUT" ] || { echo "FAIL: tsan mismatch ($TSAN_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p139_global_borrow_and_index_proj TSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but TSan runtime archive is missing" >&2
  exit 1
else
  echo "p139_global_borrow_and_index_proj TSan: skipped (no TSan runtime)"
fi

# 3. `--profile=alloc,rc --retained` exact zero-leak check on local projection + self-rec.
cat > "$TMP_DIR/p139_prof.pion" <<'PION'
struct TreeNode {
  slot : Int
  parent : Int
  label : String
}

struct RecNode {
  num : Int
  label : String
  next : Option[RecNode]
}

fn rec_walk(n : Option[RecNode]) -> Int {
  match n {
    Some(node) => {
      let s = node.label
      let rest = rec_walk(node.next)
      node.num + s.length() + rest
    }
    None => 0
  }
}

fn main(world : World) -> Int {
  let nodes : Array[TreeNode] = []
  let tuples : Array[(String, Int)] = []
  let mut i = 0
  while i < 8 {
    nodes.push(TreeNode::{ slot: i * 3, parent: i - 1, label: "n_" + i.to_string() })
    tuples.push(("t_" + i.to_string(), i * 10))
    i = i + 1
  }
  let mut acc = 0
  let mut j = 0
  while j < 8 {
    let lbl = nodes[j].label
    let ts = tuples[j].0
    acc = acc + nodes[j].slot + nodes[j].parent + lbl.length() + ts.length() + tuples[j].1
    j = j + 1
  }
  let mut cur : Option[RecNode] = Option::None
  let mut k = 0
  while k < 10 {
    cur = Some(RecNode::{ num: k + 1, label: "r_" + k.to_string(), next: cur })
    k = k + 1
  }
  acc = acc + rec_walk(cur)
  io_println(world, acc.to_string())
  0
}
PION

if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  PROF_JSON="$("$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$TMP_DIR/p139_prof.pion")"
  printf '%s' "$PROF_JSON" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
m = d["managed"]
rc = d["rc"]
assert m["inuse_bytes"] == 0, f"expected inuse_bytes==0, got {m}"
assert m["inuse_count"] == 0, f"expected inuse_count==0, got {m}"
assert rc["inc"] > 0 and rc["dec"] > 0 and rc["destroy"] > 0, f"expected rc counts > 0, got {rc}"
print("p139_global_borrow_and_index_proj profile=alloc,rc: OK (inuse=0 inc=%d dec=%d destroy=%d)" % (rc["inc"], rc["dec"], rc["destroy"]))
'
else
  echo "p139_global_borrow_and_index_proj profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 4. Wasm32 parity.
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/p139.wasm" "$TMP_DIR/p139.pion"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p139.wasm")"
  [ "$WASM_OUT" = "$REL_OUT" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p139_global_borrow_and_index_proj Wasm32: OK"
else
  echo "p139_global_borrow_and_index_proj Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E p139_global_borrow_and_index_proj"
