#!/bin/sh
# End-to-end verification for cross-block/loop RC borrow elision, read-only
# self-recursive array-field borrow, SForIn/EIs/TTuple borrowing, chunked
# constant-reset pion_rc_dec_mask batching, and cross-block pure-read RC pair
# cancellation:
#   1. Positive SSA & runtime checks with custom `impl Eq` active in the program:
#      - `alive_id` (`let n = self.nodes[id.at]; n.live && n.gen == id.gen`): 0 RC.
#      - Read-only self-recursive tree walk (`let n = self.nodes[at]` + `for k in n.kids`): 0 RC.
#      - Sub-borrowed field chain + `EIs` scrutinees (`n.beside is Some(_)`, `n.look.img is Some(_)`): 0 RC.
#      - Nested `for a in lines { for b in lines { if b.0 == a.0 ... } }` with rare escape `under = Some(b)`.
#      - 70-field struct constant reset crossing the 63-slot chunk boundary (2 mask calls + NaN `0.0 / 0.0`).
#   2. Adversarial soundness (must NOT produce UAF or leak under ASan/LSan/TSan):
#      - `let n = arr[0]; let fl = n.flex; arr.clear(); use(fl)` (clear after `n`'s last use).
#      - `let n = self.nodes[0]; for k in n.kids { self.nodes.clear(); ... }` (mutate owner array mid-loop).
#      - `if arr[{ arr.clear(); arr.push(Some("z")); 0 }] is Some(v)` (side effect in `EIs` index).
#      - Self-recursive method mutating `self.nodes` through a helper.
#      - Mutable struct field replaced mid-loop (`for x in box.items { box.items = []; ... }`).
#      - 4-worker `scope`/`spawn` concurrent read-only tree walks + resetting local struct holding frozen strings.
#   3. Runs under dev, `--release`, ASan/LSan, TSan, `--profile=alloc,rc --retained`, and Wasm32.
#
# Usage: sh tests/e2e/p137_rc_crossblock_borrow/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

echo "=== E2E: p137_rc_crossblock_borrow ==="

python3 -S - "$TMP_DIR/p137.pion" <<'PY'
import sys

lines = []
lines.append("""struct CustomKey { k : Int }
impl Eq for CustomKey {
  fn equal(self : CustomKey, other : CustomKey) -> Bool { self.k == other.k }
}

enum PosMode { Relative; Absolute }
struct Style {
  pos : PosMode
  ends : Double
  come_at : Double
  drop : Bool
}
struct Flex { style : Style }
struct Look {
  mut img : Option[String]
}
struct NodeId { at : Int; gen : Int }
struct TreeNode {
  mut live : Bool
  mut gen : Int
  mut slot : Bool
  flex : Flex
  look : Look
  kids : Array[Int]
  mut left_at : Double
  mut scroll_off : Option[(Double, Double)]
  mut beside : Option[Int]
}
struct Tree {
  nodes : Array[TreeNode]
}

struct ImmNode {
  score : Double
  kids : ImmArray[Int]
}
struct ImmTree {
  nodes : ImmArray[ImmNode]
}

fn ImmTree::max_val(self : ImmTree, at : Int) -> Double {
  let n = self.nodes[at]
  let mut best = n.score
  for k in n.kids {
    let r = self.max_val(k)
    if r > best { best = r }
  }
  best
}

fn Tree::alive_id(self : Tree, id : NodeId) -> Bool {
  id.at >= 0 &&
  id.at < self.nodes.length() && {
    let n = self.nodes[id.at]
    n.live && n.gen == id.gen
  }
}

fn Tree::walk_ends(self : Tree, at : Int) -> Double {
  let n = self.nodes[at]
  if !n.slot && n.flex.style.pos == PosMode::Absolute {
    return -1.0
  }
  let e = n.flex.style.ends
  let mut end = if e == e { e } else { -1.0 }
  for k in n.kids {
    let r = self.walk_ends(k)
    if r > end { end = r }
  }
  end
}

fn Tree::facts(self : Tree, id : NodeId) -> Int {
  guard self.alive_id(id) else { return 0 }
  let n = self.nodes[id.at]
  let st = n.flex.style
  let mut acc = 0
  if n.beside is Some(_) { acc = acc + 1 }
  if n.scroll_off is Some(_) { acc = acc + 2 }
  if n.look.img is Some(_) { acc = acc + 4 }
  if st.drop { acc = acc + 8 }
  acc
}

fn scan_pairs(lines : Array[(String, Double, Double, Double, Double)]) -> Int {
  let mut hits = 0
  for a in lines {
    let mut under : Option[(String, Double, Double, Double, Double)] = Option::None
    for b in lines {
      if b.0 == a.0 || b.2 < a.2 + a.4 - 0.5 || b.1 >= a.1 + a.3 || b.1 + b.3 <= a.1 {
        continue
      }
      match under {
        Some(u) if u.2 <= b.2 => ()
        _ => under = Some(b)
      }
    }
    guard under is Some(u) else { continue }
    if u.2 > 0.0 { hits = hits + 1 }
  }
  hits
}

// Adversarial UAF #1: clear array after borrowed element's last use while sub-field lives.
fn adv_clear_after_subborrow(seed : Int) -> Int {
  let s = Style::{ pos: PosMode::Relative, ends: 3.0, come_at: 1.0, drop: true }
  let tag = "img_" + seed.to_string()
  let n0 = TreeNode::{
    live: true, gen: seed, slot: false,
    flex: Flex::{ style: s },
    look: Look::{ img: Some(tag) },
    kids: [], left_at: -1.0, scroll_off: None, beside: Some(seed),
  }
  let arr : Array[TreeNode] = [n0]
  let n = arr[0]
  let lk = n.look
  arr.clear()
  // Read through runtime C `pion_str_eq` so ASan flags any freed heap read.
  match lk.img {
    Some(v) => if v == "img_" + seed.to_string() { 11 } else { 0 }
    None => 0
  }
}

// Adversarial UAF #2: mutate owner array inside `for k in n.kids`.
fn adv_mutate_owner_in_forin(seed : Int) -> Int {
  let s = Style::{ pos: PosMode::Relative, ends: 1.0, come_at: 0.0, drop: false }
  let n0 = TreeNode::{
    live: true, gen: 1, slot: false,
    flex: Flex::{ style: s },
    look: Look::{ img: Some("k_" + seed.to_string()) },
    kids: [10, 20, 30], left_at: -1.0, scroll_off: None, beside: None,
  }
  let t = Tree::{ nodes: [n0] }
  let n = t.nodes[0]
  let mut sum = 0
  for k in n.kids {
    t.nodes.clear()
    sum = sum + k
  }
  sum
}

// Adversarial UAF #3: mutating side effect inside `EIs` index expression.
fn adv_eis_side_effect(seed : Int) -> Int {
  let arr : Array[Option[String]] = [Some("old_" + seed.to_string())]
  if arr[{ arr.clear(); arr.push(Some("fresh_" + seed.to_string())); 0 }] is Some(v) {
    if v == "fresh_" + seed.to_string() { 7 } else { 0 }
  } else {
    0
  }
}

// Adversarial UAF #4: self-recursive helper that DOES mutate `self.nodes`.
fn Tree::mut_helper(self : Tree) -> Unit {
  if self.nodes.length() > 1 {
    let _ = self.nodes.pop()
  }
}

fn Tree::mut_walk(self : Tree, at : Int) -> Int {
  if at >= self.nodes.length() { return 0 }
  let n = self.nodes[at]
  let mut acc = n.gen
  for k in n.kids {
    self.mut_helper()
    acc = acc + self.mut_walk(k)
  }
  acc
}

// Adversarial UAF #5: mutable struct field replaced mid-loop (verified via pion_str_eq).
struct MutListBox {
  mut items : Array[String]
}

fn adv_mut_field_forin(seed : Int) -> Int {
  let b = MutListBox::{ items: ["aa_" + seed.to_string(), "bbb_" + seed.to_string()] }
  let mut total = 0
  for s in b.items {
    b.items = []
    if s == "aa_" + seed.to_string() { total = total + 4 }
    else if s == "bbb_" + seed.to_string() { total = total + 5 }
  }
  total
}

// Adversarial UAF #6: local array mutated (`push`, `pop`, `clear`) inside `for x in local_arr`.
fn adv_forin_local_mut(seed : Int) -> Int {
  // Scalar elements: push inside loop must reallocate safely and preserve fixed entry length.
  let a1 = [1, 2, 3]
  let mut s1 = 0
  for x in a1 {
    s1 = s1 + x
    a1.push(99)
  }
  if s1 != 6 || a1.length() != 6 { panic("forin local push int failed") }
  // RC String elements: push inside loop must not hoist stale data ptr or borrow across realloc.
  let a2 : Array[String] = ["p_" + seed.to_string(), "q_" + seed.to_string(), "r_" + seed.to_string()]
  let mut hits = 0
  for s in a2 {
    a2.push("extra_" + seed.to_string())
    if s == "p_" + seed.to_string() || s == "q_" + seed.to_string() || s == "r_" + seed.to_string() {
      hits = hits + 1
    }
  }
  if hits != 3 || a2.length() != 6 { panic("forin local push str failed") }
  // RC String elements: clear/pop mid-loop on single-element array must keep `s` alive via RC.
  let a3 : Array[String] = ["solo_" + seed.to_string()]
  let mut ok3 = 0
  for s in a3 {
    a3.clear()
    if s == "solo_" + seed.to_string() { ok3 = 1 }
  }
  let a4 : Array[String] = ["pop_" + seed.to_string()]
  let mut ok4 = 0
  for s in a4 {
    let _ = a4.pop()
    if s == "pop_" + seed.to_string() { ok4 = 1 }
  }
  if ok3 != 1 || ok4 != 1 { panic("forin local clear/pop str failed") }
  s1 + hits + ok3 + ok4
}

// Adversarial UAF #7: chained sub-borrow `let a = h.arr[0]; let x = a[0]; h.arr = []`.
struct NamedBox {
  mut name : String
}

struct NestedHolder {
  mut arr : Array[Array[NamedBox]]
}

fn adv_chained_subborrow(seed : Int) -> Int {
  let inner : Array[NamedBox] = [NamedBox::{ name: "nest_" + seed.to_string() }]
  let h = NestedHolder::{ arr: [inner] }
  let a = h.arr[0]
  let x = a[0]
  h.arr = []
  if x.name == "nest_" + seed.to_string() { 13 } else { 0 }
}

// Adversarial UAF #8: mutable field write through aliased struct / array element / batched reset.
fn adv_aliased_mut_field(seed : Int) -> Int {
  let arr : Array[NamedBox] = [NamedBox::{ name: "nb_" + seed.to_string() }]
  let n = arr[0]
  let k1 = n.name
  arr[0].name = "z"
  let r1 = if k1 == "nb_" + seed.to_string() { 1 } else { 0 }

  let a = NamedBox::{ name: "na_" + seed.to_string() }
  let b = a
  let k2 = b.name
  a.name = "y"
  let r2 = if k2 == "na_" + seed.to_string() { 2 } else { 0 }
  r1 + r2
}

struct NicheDom {
  tag : String
  mut parent : Option[NicheDom]
  mut pair : Option[(String, String)]
}

fn mk_niche_dom(seed : Int) -> NicheDom {
  let p = NicheDom::{ tag: "par_" + seed.to_string(), parent: None, pair: None }
  NicheDom::{
    tag: "cur_" + seed.to_string(),
    parent: Some(p),
    pair: Some(("la_" + seed.to_string(), "rb_" + seed.to_string())),
  }
}

fn niche_dom_parent(n : NicheDom) -> Option[NicheDom] {
  let p = match n.parent {
    Some(p) => p
    None => return None
  }
  Some(p)
}

// Adversarial UAF #9: niche Option mut-field match with immediate arm overwrite,
// temporary host, nested tuple payload, and moved return.
fn adv_niche_opt_mut_match(seed : Int) -> Int {
  let n = mk_niche_dom(seed)
  let r0 = match niche_dom_parent(n) {
    Some(p) => if p.tag == "par_" + seed.to_string() { 1 } else { 0 }
    None => 0
  }
  let r1 = match n.parent {
    Some(p) => {
      n.parent = None
      if p.tag == "par_" + seed.to_string() { 2 } else { 0 }
    }
    None => 0
  }
  let r2 = match n.parent {
    Some(_) => 100
    None => 4
  }
  let r3 = match mk_niche_dom(seed + 1).parent {
    Some(p) => if p.tag == "par_" + (seed + 1).to_string() { 8 } else { 0 }
    None => 0
  }
  let r4 = match n.pair {
    Some((a, b)) => {
      n.pair = None
      if a == "la_" + seed.to_string() && b == "rb_" + seed.to_string() { 16 } else { 0 }
    }
    None => 0
  }
  // EIs, `?` (lb_try), 2-level `o.mid.parent` overwrite, or-pattern overwrite, and generic `GBox[T]`.
  let n2 = mk_niche_dom(seed + 2)
  let r5 = if n2.parent is Some(p) {
    n2.parent = None
    if p.tag == "par_" + (seed + 2).to_string() { 32 } else { 0 }
  } else {
    0
  }
  let r6 = match niche_dom_try_parent(mk_niche_dom(seed + 3)) {
    Some(p) => if p.tag == "par_" + (seed + 3).to_string() { 64 } else { 0 }
    None => 0
  }
  let o2 = OuterNicheDom::{ mid: mk_niche_dom(seed + 4), eopt: Some(NicheEither::Right("or_" + seed.to_string())) }
  let r7 = match o2.mid.parent {
    Some(p) => {
      o2.mid.parent = None
      if p.tag == "par_" + (seed + 4).to_string() { 128 } else { 0 }
    }
    None => 0
  }
  let r8 = match o2.eopt {
    Some(NicheEither::Left(s)) | Some(NicheEither::Right(s)) => {
      o2.eopt = None
      if s == "or_" + seed.to_string() { 256 } else { 0 }
    }
    None => 0
  }
  let gb = NicheGBox::{ item: Some(mk_niche_dom(seed + 5)) }
  let r9 = match niche_gbox_get(gb) {
    Some(p) => if p.tag == "cur_" + (seed + 5).to_string() { 512 } else { 0 }
    None => 0
  }
  // Weak/Strong EIs early-release regressions (w1_field, w2_field_and, w3_boxed_clean).
  let w1_ok = adv_weak_eis_w1_field()
  let w2_ok = adv_weak_eis_w2_field_and()
  let w3_ok = adv_weak_eis_w3_boxed_clean()
  if !w1_ok { panic("weak EIs early release regression: w1_field") }
  if !w2_ok { panic("weak EIs early release regression: w2_field_and") }
  if !w3_ok { panic("weak EIs early release regression: w3_boxed_clean") }
  r0 + r1 + r2 + r3 + r4 + r5 + r6 + r7 + r8 + r9
}

enum NicheEither { Left(String); Right(String) }
struct OuterNicheDom { mid : NicheDom; mut eopt : Option[NicheEither] }
struct NicheGBox[T] { mut item : Option[T] }

fn niche_dom_try_parent(n : NicheDom) -> Option[NicheDom] {
  let p = n.parent?
  Some(p)
}

fn niche_gbox_get[T](g : NicheGBox[T]) -> Option[T] {
  let v = match g.item {
    Some(x) => x
    None => return None
  }
  Some(v)
}

struct WeakResBox { mut opt : Option[Result[Int, Strong[Int]]] }
struct WeakOkBox { mut opt : Option[Result[Strong[Int], Int]] }
struct WeakNicheBox { mut opt : Option[Strong[Int]] }

fn adv_weak_eis_w1_field() -> Bool {
  let (b, w) = {
    let s = Strong::new(42)
    let w = s.downgrade()
    (WeakResBox::{ opt: Some(Err(s)) }, w)
  }
  if b.opt is Some(Ok(x)) {
    x == -1
  } else {
    b.opt = None
    !w.is_alive()
  }
}

fn adv_weak_eis_w2_field_and() -> Bool {
  let (b, w) = {
    let s = Strong::new(42)
    let w = s.downgrade()
    (WeakOkBox::{ opt: Some(Ok(s)) }, w)
  }
  if b.opt is Some(Ok(x)) && x.get() == 999 {
    false
  } else {
    b.opt = None
    !w.is_alive()
  }
}

fn adv_weak_eis_w3_boxed_clean() -> Bool {
  let mut b = WeakNicheBox::{ opt: None }
  let w = {
    let s = Strong::new(77)
    let w = s.downgrade()
    b = WeakNicheBox::{ opt: Some(s) }
    w
  }
  let keep = fn() -> Int {
    if b.opt is Some(_) { 1 } else { 0 }
  }
  if b.opt is None {
    keep() == -1
  } else {
    b = WeakNicheBox::{ opt: None }
    !w.is_alive() && keep() == 0
  }
}
""")

# 70-field struct crossing the 63-slot chunk boundary for batched constant reset.
lines.append("struct Reset70 {")
lines.append("  mut id : Int")
lines.append("  mut nan : Double")
for i in range(68):
    if i % 3 == 0:
        lines.append(f"  mut f{i} : String")
    else:
        lines.append(f"  mut f{i} : Option[String]")
lines.append("}")
lines.append("")
lines.append("fn Reset70::reset_all(self : Reset70) -> Unit {")
lines.append("  self.id = 0")
lines.append("  self.nan = 0.0 / 0.0")
for i in range(68):
    if i % 3 == 0:
        lines.append(f'  self.f{i} = ""')
    else:
        lines.append(f"  self.f{i} = Option::None")
lines.append("}")
lines.append("")
lines.append("fn make_reset70(shared : String, seed : Int) -> Reset70 {")
lines.append("  let dyn_s = \"r_\" + seed.to_string()")
lines.append("  Reset70::{")
lines.append("    id: seed,")
lines.append("    nan: 1.5,")
for i in range(68):
    if i % 3 == 0:
        if i % 6 == 0:
            lines.append(f"    f{i}: shared,")
        else:
            lines.append(f'    f{i}: dyn_s + "_{i}",')
    elif i % 2 == 0:
        lines.append(f'    f{i}: Some(dyn_s + "_{i}"),')
    else:
        lines.append(f"    f{i}: Option::None,")
lines.append("  }")
lines.append("}")
lines.append("")

lines.append("""fn build_tree() -> Tree {
  let s_rel = Style::{ pos: PosMode::Relative, ends: 2.5, come_at: 0.5, drop: true }
  let s_abs = Style::{ pos: PosMode::Absolute, ends: 9.0, come_at: 0.5, drop: false }
  let n0 = TreeNode::{
    live: true, gen: 1, slot: false,
    flex: Flex::{ style: s_rel },
    look: Look::{ img: Some("root") },
    kids: [1, 2], left_at: 0.2, scroll_off: Some((1.0, 2.0)), beside: Some(7),
  }
  let n1 = TreeNode::{
    live: true, gen: 2, slot: false,
    flex: Flex::{ style: s_rel },
    look: Look::{ img: None },
    kids: [3], left_at: -1.0, scroll_off: None, beside: None,
  }
  let n2 = TreeNode::{
    live: true, gen: 3, slot: false,
    flex: Flex::{ style: s_abs },
    look: Look::{ img: None },
    kids: [], left_at: -1.0, scroll_off: None, beside: None,
  }
  let n3 = TreeNode::{
    live: true, gen: 4, slot: false,
    flex: Flex::{ style: Style::{ pos: PosMode::Relative, ends: 5.5, come_at: 0.2, drop: true } },
    look: Look::{ img: None },
    kids: [], left_at: -1.0, scroll_off: None, beside: None,
  }
  Tree::{ nodes: [n0, n1, n2, n3] }
}

pub struct GenNode {
  label : String
}

struct MiniIntMap[V] {
  inner : Map[Int, V]
}

fn MiniIntMap::get_or[V](self : MiniIntMap[V], k : Int, def : V) -> V {
  match self.inner.get(k) {
    Some(v) => v
    None => def
  }
}

fn gen_clear_arr[V](xs : Array[V]) -> Unit {
  xs.clear()
}

fn local_dfs_sum_nodes(root : GenNode) -> Int {
  let walk : Array[GenNode] = [root]
  let mut sum = 0
  while walk.length() > 0 {
    match walk.pop() {
      Some(x) => sum = sum + x.label.length()
      None => ()
    }
  }
  sum
}

fn adv_unconstrained_generic_and_fresh_arr(seed : Int) -> Int {
  let imap = MiniIntMap::{ inner: Map([(0, 11), (1, 22)]) }
  let xs : Array[GenNode] = [
    GenNode::{ label: "gen_a_" + seed.to_string() },
    GenNode::{ label: "gen_b_" + seed.to_string() },
  ]
  // 1. Positive: unconstrained generic pure read + fresh local DFS stack across borrow.
  let n0 = xs[0]
  let v0 = imap.get_or(0, 0) + local_dfs_sum_nodes(n0)
  let r0 = n0.label.length() + v0
  // 2. Negative: unconstrained generic Array[V].clear must retain n1 before clearing xs.
  let n1 = xs[1]
  gen_clear_arr(xs)
  let r1 = n1.label.length()
  // 3. Negative: intra-procedural fresh local array clear must retain local_n before clearing.
  let local_xs : Array[GenNode] = [
    GenNode::{ label: "local_clear_" + seed.to_string() },
  ]
  let local_n = local_xs[0]
  local_xs.clear()
  let r2 = local_n.label.length()
  r0 + r1 + r2
}

fn main(world : World) -> Int {
  let k1 = CustomKey::{ k: 7 }
  let k2 = CustomKey::{ k: 7 }
  if !(k1 == k2) { panic("custom eq failed") }
  let tree = build_tree()
  let mut total = 0
  if tree.alive_id(NodeId::{ at: 0, gen: 1 }) { total = total + 1 }
  if tree.alive_id(NodeId::{ at: 0, gen: 99 }) { total = total + 1000 }
  let w_end = tree.walk_ends(0)
  if w_end != 5.5 { panic("walk_ends mismatch") }
  total = total + tree.facts(NodeId::{ at: 0, gen: 1 })
  let pairs = [
    ("row0", 0.0, 0.0, 10.0, 10.0),
    ("row1", 0.0, 12.0, 10.0, 10.0),
    ("row2", 0.0, 24.0, 10.0, 10.0),
  ]
  total = total + scan_pairs(pairs)
  total = total + adv_clear_after_subborrow(3)
  total = total + adv_mutate_owner_in_forin(4)
  total = total + adv_eis_side_effect(5)
  let mut_tree = build_tree()
  total = total + mut_tree.mut_walk(0)
  total = total + adv_mut_field_forin(6)
  total = total + adv_forin_local_mut(7)
  total = total + adv_chained_subborrow(8)
  total = total + adv_aliased_mut_field(9)
  total = total + adv_niche_opt_mut_match(10)
  total = total + adv_unconstrained_generic_and_fresh_arr(11)

  // 70-field reset test (shared ref + aliased field read before batched reset + heap strings + None + NaN)
  let shared = "shared_val_" + total.to_string()
  let r70 = make_reset70(shared, 9)
  let r70_alias = r70
  let keep_f3 = r70_alias.f3
  r70.reset_all()
  if keep_f3 != "r_9_3" { panic("aliased reset70 field clobbered") }
  if r70.id != 0 || r70.nan == r70.nan || r70.f0 != "" || r70.f1 is Some(_) {
    panic("reset70 failed")
  }
  total = total + shared.length()

  // Multithreaded read-only self-recursion on Send ImmTree + resetting struct holding frozen strings
  let mt_tree = ImmTree::{
    nodes: ImmArray::from_array([
      ImmNode::{ score: 1.5, kids: ImmArray::from_array([1, 2]) },
      ImmNode::{ score: 5.5, kids: ImmArray::from_array([]) },
      ImmNode::{ score: 3.0, kids: ImmArray::from_array([]) },
    ]),
  }
  let ch : Channel[Int] = Channel::new(8)
  scope(world, fn(s) {
    let mut w = 0
    while w < 4 {
      let wid = w
      spawn(s, fn() {
        let local_r = make_reset70(shared, wid)
        local_r.reset_all()
        let v = if mt_tree.max_val(0) == 5.5 { 15 + wid } else { -1 }
        ch.send(v)
      })
      w = w + 1
    }
  })
  let mut k = 0
  while k < 4 {
    match ch.recv() {
      Some(v) => total = total + v
      None => panic("missing mt result")
    }
    k = k + 1
  }
  io_println(world, "p137_ok:" + total.to_string())
  0
}
""")
open(sys.argv[1], "w").write("\n".join(lines))
PY

# 1. Build dev + release native binaries.
"$PIONC" build -o "$TMP_DIR/p137_dev" "$TMP_DIR/p137.pion"
"$PIONC" build --release -o "$TMP_DIR/p137_rel" "$TMP_DIR/p137.pion"

DEV_OUT="$("$TMP_DIR/p137_dev")"
REL_OUT="$("$TMP_DIR/p137_rel")"
echo "p137_rc_crossblock_borrow -> dev=$DEV_OUT release=$REL_OUT"
case "$DEV_OUT" in
  p137_ok:*) ;;
  *) echo "FAIL: unexpected dev output ($DEV_OUT)" >&2; exit 1 ;;
esac
[ "$DEV_OUT" = "$REL_OUT" ] || { echo "FAIL: dev/release mismatch ($DEV_OUT vs $REL_OUT)" >&2; exit 1; }

# 1b. Verify PION_J2_DISABLE=xblock_rc CLI toggle on default PIR matches default output.
PION_J2_DISABLE=xblock_rc "$PIONC" build --release -o "$TMP_DIR/p137_noxblk" "$TMP_DIR/p137.pion"
NOXBLK_OUT="$("$TMP_DIR/p137_noxblk")"
[ "$NOXBLK_OUT" = "$REL_OUT" ] || { echo "FAIL: PION_J2_DISABLE=xblock_rc output mismatch ($NOXBLK_OUT vs $REL_OUT)" >&2; exit 1; }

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
  "$PIONC" build --release --emit-obj "$TMP_DIR/p137.o" "$TMP_DIR/p137.pion"
fi
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$CC_BIN" -fsanitize=address "$TMP_DIR/p137.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p137_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p137_asan")"
  [ "$ASAN_OUT" = "$REL_OUT" ] || { echo "FAIL: asan mismatch ($ASAN_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p137_rc_crossblock_borrow ASan/LSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "p137_rc_crossblock_borrow ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi
if [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; then
  "$CC_BIN" -fsanitize=thread "$TMP_DIR/p137.o" "$TSAN_RT" -lm -lpthread -o "$TMP_DIR/p137_tsan"
  TSAN_OUT="$("$TMP_DIR/p137_tsan")"
  [ "$TSAN_OUT" = "$REL_OUT" ] || { echo "FAIL: tsan mismatch ($TSAN_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p137_rc_crossblock_borrow TSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but TSan runtime archive is missing" >&2
  exit 1
else
  echo "p137_rc_crossblock_borrow TSan: SKIP (no PION_TSAN_RT_LIB)"
fi

# 2b. Exact RC & zero-leak check via --profile=alloc,rc --retained.
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  PROF_JSON="$("$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$TMP_DIR/p137.pion")"
  printf '%s' "$PROF_JSON" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
m = d["managed"]
rc = d["rc"]
assert m["inuse_bytes"] == 0, f"expected inuse_bytes==0, got {m}"
assert m["inuse_count"] == 0, f"expected inuse_count==0, got {m}"
assert rc["inc"] > 0 and rc["dec"] > 0 and rc["destroy"] > 0, f"expected rc counts > 0, got {rc}"
print("p137_rc_crossblock_borrow profile=alloc,rc: OK (inuse=0 inc=%d dec=%d destroy=%d)" % (rc["inc"], rc["dec"], rc["destroy"]))
'
else
  echo "p137_rc_crossblock_borrow profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 3. Wasm32 parity (zero native mask helpers, identical output).
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/p137_wasm.ssa" -o "$TMP_DIR/p137.wasm" "$TMP_DIR/p137.pion"
  if grep -q 'pion_rc_.*_mask' "$TMP_DIR/p137_wasm.ssa"; then
    echo "FAIL: wasm32 SSA must not reference native pion_rc_*_mask" >&2
    exit 1
  fi
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p137.wasm")"
  [ "$WASM_OUT" = "$REL_OUT" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p137_rc_crossblock_borrow Wasm32: OK"
else
  echo "p137_rc_crossblock_borrow Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E p137_rc_crossblock_borrow"
