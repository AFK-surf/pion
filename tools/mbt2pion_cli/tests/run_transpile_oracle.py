#!/usr/bin/env python3
"""End-to-end 3-target Transpile Differential Oracle for `mbt2pion` + `mbt_compat`.

Takes ONE public-safe MoonBit source package (`oracle_lib.mbt`) covering:
  - value-returning `guard` + `guard x is Some(v)` + diverging `guard`
  - top-level forward indirect `let` + `fn init`
  - `relay(x?) -> tally(x?)` side-effect default & multi-arg evaluation order
  - UTF-16 `"A中😀B"` length, code unit access, slice, scalar iteration, `String::compare`
  - `OrderedMap` insertion order (literal + remove/reinsert)
  - `Double::to_string` (`1.5e-7`, `-0.0`, `1e20`, `NaN`, `Infinity`)
  - signed (`Int`, `Int64`) & unsigned (`UInt`, `UInt64`) `/` and `%`:
    non-zero, constant zero, and runtime zero
  - `..m()` chained cascade returning receiver
  - `ArrayView` clamped slice (`xs[a:b]`)
  - `pub fn[T]` leading generic function
  - `Ctor(_, ..)` constructor rest pattern
  - `#derive(Eq)` struct containing `Option[Int]` and `Array[Int]`
  - `SourceLoc` across two distinct call sites
  - `SourceLoc` spans `line:col-end_line:end_col` (columns in scalars), `Array[String]::sort`
    order, and map / Json object `is` patterns

Runs the SAME MoonBit source on 3 engines:
  1. `moon`        : `moon run --target wasm-gc` directly on `oracle_lib.mbt`
  2. `pion-native` : `mbt2pion --mode publish` -> real `tools/mbt_compat` -> `pionc run`
  3. `pion-wasm32` : `mbt2pion --mode publish` -> real `tools/mbt_compat` -> `pionc run --target wasm32`

Compares:
  (a) execution outcome class (`ok` vs expected language-level `panic`/trap);
  (b) normalized trace lines (`T key=value`) verbatim and in order;
  (c) executed assertion IDs (`A id`) in order + frozen per-case expectation.
Also runs negative self-tests proving mutations turn the oracle RED.
"""

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, "..", "..", ".."))
COMPAT_DIR = os.path.join(REPO_ROOT, "tools", "mbt_compat")
CLI_DIR = os.path.join(REPO_ROOT, "tools", "mbt2pion_cli")
TIMEOUT_S = 180

ENGINES = ["moon", "pion-native", "pion-wasm32"]

# Frozen per-case expectations: case -> (outcome_class, expected_assertion_count)
CASES = {
    "guard": ("ok", 6),
    "init_order": ("ok", 3),
    "optional_relay": ("ok", 5),
    "utf16": ("ok", 10),
    "ordered_map": ("ok", 3),
    "double_fmt": ("ok", 6),
    "div_nonzero": ("ok", 4),
    "div_i32_const_zero": ("panic:div_zero", 0),
    "mod_i32_const_zero": ("panic:rem_zero", 0),
    "div_u32_const_zero": ("panic:div_zero", 0),
    "mod_u32_const_zero": ("panic:rem_zero", 0),
    "div_i32_rt_zero": ("panic:div_zero", 0),
    "mod_i32_rt_zero": ("panic:rem_zero", 0),
    "div_i64_rt_zero": ("panic:div_zero", 0),
    "mod_i64_rt_zero": ("panic:rem_zero", 0),
    "div_u32_rt_zero": ("panic:div_zero", 0),
    "mod_u32_rt_zero": ("panic:rem_zero", 0),
    "div_u64_rt_zero": ("panic:div_zero", 0),
    "mod_u64_rt_zero": ("panic:rem_zero", 0),
    "cascade_generics": ("ok", 6),
    "source_loc": ("ok", 3),
    "mul_div_prec": ("ok", 8),
    "div_neg_zero": ("panic:div_zero", 0),
    "interp_probe": ("ok", 2),
    "arrayview_backing": ("ok", 5),
    "init_invoke_closure": ("ok", 1),
    "div_const_then_rt_zero": ("panic:div_zero", 0),
    "div_len_rt_zero": ("panic:div_zero", 0),
    "div_byte_zero": ("panic:div_zero", 0),
    "div_min_neg1": ("panic:div_overflow", 0),
    "init_wrap_invoke_closure": ("ok", 1),
    "array_slice_to_owned": ("ok", 2),
    "div_min_neg0x1": ("panic:div_overflow", 0),
    "div_deep_7": ("panic:div_zero", 0),
    "div_idx_paren": ("panic:div_zero", 0),
    "init_iife_helper": ("ok", 1),
    "utf16_arith_and_idx": ("ok", 7),
    "div_min_allones_i32": ("panic:div_overflow", 0),
    "div_min_allones_i64": ("panic:div_overflow", 0),
    "utf16_lit_struct_interp": ("ok", 5),
    "mbt_compat_chain_len": ("ok", 3),
    "const_upper_idx_and_generic": ("ok", 3),
    "cross_pkg_cap_noshadow": ("ok", 2),
    "cross_pkg_cap_shadow": ("ok", 3),
    "cross_pkg_no_apimap_box": ("ok", 3),
    "m12_val_probes": ("ok", 6),
    "m12_recursive_local_fn": ("ok", 5),
    "m12_per_site_enum": ("ok", 4),
    "m12_pipe_loops_compat": ("ok", 10),
    "q2_semantics_p0": ("ok", 13),
    "q2_mechanical_compat": ("ok", 10),
    "transpile_core": ("ok", 7),
    "transpile_round2": ("ok", 8),
    "transpile_mid_tier": ("ok", 14),
    "transpile_upper_tier": ("ok", 34),
    "wave_m2_d1": ("ok", 13),
    "interp_index_compat": ("ok", 16),
    "method_args_ctor_compat": ("ok", 17),
    "str_repeat_neg_abort": ("panic:abort", 0),
    "cfor_let_mut_shadowing": ("ok", 4),
    "local_fn_escape_block_end": ("ok", 4),
    "semantic_align": ("ok", 3),
}

MOON_TRAPS = {
    "divide by zero": "div_zero",
    "remainder by zero": "rem_zero",
    "divide result unrepresentable": "div_overflow",
    "integer overflow": "div_overflow",
    "unreachable": "abort",
    "array element access out of bounds": "oob",
}

PION_PANICS = [
    ("divide by zero", "div_zero"),
    ("remainder by zero", "rem_zero"),
    ("divide result unrepresentable", "div_overflow"),
    ("index out of bounds", "oob"),
    ("abort:", "abort"),
    ("assertion failed", "abort"),
]

# Single shared MoonBit library transpiled by `mbt2pion` AND executed directly by `moon`.
ORACLE_LIB_MBT = r'''
pub(all) enum Tri {
  Tri(Int, b~ : Int, c~ : Int)
  Empty
}

#derive(Eq)
pub(all) struct Rec {
  opt : Int?
  arr : Array[Int]
}

pub(all) struct Holder {
  text : String
  items : Array[Int]
}

pub fn[T] id_val(x : T) -> T {
  x
}

pub fn match_tri(t : Tri) -> Int {
  match t {
    Tri(a, ..) => a
    Empty => 0
  }
}

pub fn val_guard_demo(flag : Bool) -> Int {
  guard flag else { 17 }
  42
}

pub fn guard_is_demo(opt : Int?) -> Int {
  guard opt is Some(v) else { 17 }
  v + 1
}

pub fn div_guard_demo(flag : Bool) -> Int {
  guard flag else { return 0 }
  42
}

// Top-level forward indirect `let` + `fn init`
let init_log : Array[Int] = []
let first_val : Int = read_second() + 1

fn read_second() -> Int {
  second_val
}

let second_val : Int = 41

fn init {
  init_log.push(first_val)
}

pub fn get_first_val() -> Int {
  first_val
}

pub fn get_init_log_len() -> Int {
  init_log.length()
}

pub fn get_init_log_0() -> Int {
  init_log[0]
}

// Optional parameter forwarding with side-effect default & multi-arg order
let side_log : Array[Int] = []

fn record_step(tag : Int) -> Int {
  side_log.push(tag)
  tag
}

fn next_default() -> Int {
  let _ = record_step(100)
  17
}

pub fn tally(base : Int, x? : Int = next_default()) -> Int {
  base + x
}

pub fn relay(a : Int, x? : Int) -> Int {
  tally(a, x?)
}

pub fn multi_arg_sum(a : Int, b : Int, c : Int) -> Int {
  a * 100 + b * 10 + c
}

pub fn run_optional_order() -> Array[Int] {
  let r1 = relay(record_step(10))
  let r2 = relay(record_step(20), x=record_step(3))
  let r3 = multi_arg_sum(record_step(1), record_step(2), record_step(3))
  let out : Array[Int] = [r1, r2, r3, side_log.length()]
  for v in side_log {
    out.push(v)
  }
  out
}

// UTF-16 string operations + scalar iteration + String::compare
pub fn utf16_length(s : String) -> Int {
  s.length()
}

pub fn utf16_unit_int(s : String, i : Int) -> Int {
  s[i].to_int()
}

pub fn utf16_slice_str(s : String, a : Int, b : Int) -> String {
  s[a:b].to_owned()
}

pub fn utf16_scalar_codes(s : String) -> Array[Int] {
  let out : Array[Int] = []
  for i, ch in s {
    out.push(i * 1000000 + ch.to_int())
  }
  out
}

pub fn str_cmp(a : String, b : String) -> Int {
  a.compare(b)
}

// OrderedMap insertion order + remove/reinsert
pub fn ordered_map_keys_demo() -> Array[String] {
  let m : Map[String, Int] = { "zeta": 1, "alpha": 2, "mid": 3, "beta": 4, "k9": 5 }
  let before = m.keys()
  let _ = before
  let out : Array[String] = []
  for k, v in m {
    out.push(k + "=" + v.to_string())
  }
  m.remove("alpha")
  m.set("alpha", 6)
  for k, v in m {
    out.push("after:" + k + "=" + v.to_string())
  }
  out
}

// Double::to_string formatting
pub fn fmt_double(d : Double) -> String {
  d.to_string()
}

// Signed & unsigned division and modulo (non-zero, constant zero, runtime zero)
pub fn div_i32(a : Int, b : Int) -> Int { a / b }
pub fn mod_i32(a : Int, b : Int) -> Int { a % b }
pub fn div_i64(a : Int64, b : Int64) -> Int64 { a / b }
pub fn mod_i64(a : Int64, b : Int64) -> Int64 { a % b }
pub fn div_u32(a : UInt, b : UInt) -> UInt { a / b }
pub fn mod_u32(a : UInt, b : UInt) -> UInt { a % b }
pub fn div_u64(a : UInt64, b : UInt64) -> UInt64 { a / b }
pub fn mod_u64(a : UInt64, b : UInt64) -> UInt64 { a % b }

pub fn div_i32_const0(a : Int) -> Int { a / 0 }
pub fn mod_i32_const0(a : Int) -> Int { a % 0 }
pub fn div_u32_const0(a : UInt) -> UInt { a / 0U }
pub fn mod_u32_const0(a : UInt) -> UInt { a % 0U }

// Cascade `..m()` returning receiver + ArrayView slice
pub fn cascade_demo(h : Holder, delta : Int) -> Array[Int] {
  let inc = (n : Int) => n + delta
  h.items..push(inc(1))..push(inc(2))
}

pub fn array_slice_demo(xs : Array[Int], a : Int, b : Int) -> Array[Int] {
  xs[a:b].to_array()
}

// SourceLoc with two distinct call sites
#callsite(autofill(loc))
pub fn tag_loc(msg : String, loc~ : SourceLoc) -> String {
  msg + "@" + loc.to_string()
}

pub fn two_source_locs() -> (String, String) {
  let a = tag_loc("first")
  let b = tag_loc("second")
  (a, b)
}

// P0-1: mul/div/mod left-associativity, unary neg divisor, chained div/mod
pub fn mul_div_chain(a : Int, b : Int, c : Int) -> Int { a * b / c }
pub fn mul_mod_chain(a : Int, b : Int, c : Int) -> Int { a * b % c }
pub fn idx_mul_div(xs : Array[Int], i : Int, n : Int) -> Int { xs[i] * 2 / n }
pub fn mul_div_i64(a : Int64, b : Int64) -> Int64 { a * 3L / b }
pub fn mod_then_div(a : Int, b : Int, c : Int) -> Int { a % b / c }
pub fn div_then_div(a : Int, b : Int, c : Int) -> Int { a / b / c }
pub fn div_paren_sub(a : Int, b : Int, c : Int) -> Int { a / (b - c) }
pub fn div_unary_neg(a : Int, b : Int) -> Int { a / -b }

// P0-2: interpolation probing for arbitrary inner expressions
pub fn interp_probe_demo(a : Int, b : Int, s : String, d : Double) -> String {
  "r=\{a / b} len=\{s.length()} d=\{d}"
}

// P0-5: borrowed ArrayView shared backing before realloc + isolation after 256 pushes + nested view
pub fn arrayview_backing_demo() -> Array[Int] {
  let a = [1, 2, 3]
  let v = a[0:2]
  let w = v[1:2]
  a[0] = 2
  let pre_v0 = v[0]
  let pre_w0 = w[0]
  for i = 0; i < 256; i = i + 1 {
    a.push(i)
  }
  a[0] = 3
  let post_v0 = v[0]
  let post_a0 = a[0]
  let post_w0 = w[0]
  [pre_v0, pre_w0, post_v0, post_a0, post_w0]
}

// P1-1: top-level init calling a function that immediately invokes its closure argument
fn invoke_init(f : () -> Int) -> Int {
  f()
}

fn read_arr_0(xs : Array[Int]) -> Int {
  xs[0]
}

let inv_a : Int = invoke_init(fn() { inv_z })
let inv_z : Int = read_arr_0([42])

pub fn get_inv_a() -> Int {
  inv_a
}

// Round 2 Astra P0-3 / P1-1 / P1-4 cases
pub fn div_const_then_rt(a : Int, b : Int) -> Int { a / 2 / b }
pub fn div_len_rt(xs : Array[Int], b : Int) -> Int { xs.length() / b }
pub fn div_byte_const0(a : Byte) -> Byte { a / b'\x00' }
pub fn div_i32_neg1(a : Int) -> Int { a / -1 }

fn wrap_invoke() -> Int {
  invoke_init(fn() { wrap_z })
}
let wrap_a : Int = wrap_invoke()
let wrap_z : Int = read_arr_0([42])

pub fn get_wrap_a() -> Int {
  wrap_a
}

pub fn slice_owned_first(xs : Array[Int]) -> Int {
  let cp = xs[1:3].to_owned()
  cp[0] + cp[1]
}

// Round 3 Astra P0-3 & P1-1 cases
pub fn div_i32_neg0x1(a : Int) -> Int { a / -0x1 }
pub fn div_deep_7_fn(a : Int, b : Int, z : Int) -> Int { a / b / b / b / b / b / b / z }
pub fn div_idx_paren_fn(xs : Array[Int], b : Int) -> Int { (xs[0]) / b }

fn read_iife_z() -> Int { iife_z }
let iife_a : Int = (fn() { read_iife_z() })()
let iife_z : Int = read_arr_0([42])

pub fn get_iife_a() -> Int {
  iife_a
}

// Round 4 Opus P0 & Astra P0-3 cases
pub fn str_len_mod3(s : String) -> Int { s.length() % 3 }
pub fn str_len_div2(s : String) -> Int { s.length() / 2 }
pub fn str_len_mul3(s : String) -> Int { 1 + s.length() * 3 }
pub fn str_len_mul2_mod3(s : String) -> Int { s.length() * 2 % 3 }
pub fn str_len_div_plus_mod(s : String, n : Int) -> Int { s.length() / n + s.length() % 3 }
pub fn str_idx_mul2(s : String, i : Int) -> Int { s[i].to_int() * 2 }
pub fn arr_str_idx_len(xs : Array[String], i : Int) -> Int { xs[i].length() }

pub fn div_allones_i32(a : Int) -> Int { a / 0xffffffff }
pub fn div_allones_i64(a : Int64) -> Int64 { a / 0xffffffffffffffffL }

// Round 5 Astra P0-1 cases: string literals, struct field init after `:`, parenthesized lit, interp string length
pub struct LenBox {
  n : Int
}

pub fn str_lit_len_mul2() -> Int { "中A".length() * 2 }
pub fn str_lit_idx_1() -> Int { "中A"[1].to_int() }
pub fn str_paren_lit_len_mul2() -> Int { ("中A").length() * 2 }
pub fn str_struct_field_len(s : String) -> Int { LenBox::{ n: s.length() * 2 }.n }
pub fn str_interp_len(x : Int) -> Int { "中\{x}".length() }

// Round 6 Opus P1 & Astra P0-1 cases
pub fn filter_chain_len(xs : Array[Int]) -> Int {
  xs.filter(fn(x) { x > 1 }).length()
}

pub fn map_str_chain_len(xs : Array[String]) -> Int {
  xs.map(fn(t) { t.length() % 3 }).length()
}

pub fn slice_owned_str_len(s : String) -> Int {
  s[0:2].to_owned().length()
}

const CAP : String = "中A"

pub fn cap_idx_1() -> Int { CAP[1].to_int() }
pub fn cap_in_box() -> Int { LenBox::{ n: CAP[1].to_int() }.n }
pub fn[T] id_arr(xs : Array[T]) -> Option[Array[T]] { Some(xs) }

// Round 7 Astra P0: cross-package qualified `@acme.CAP[1]` & `@acme.Wrap[Int]` (no local `struct CAP`)
pub fn noshadow_acme_cap_idx() -> Int { @acme.CAP[1].to_int() }
pub fn noshadow_wrap_roundtrip(v : Int) -> Int {
  let opt : Option[@acme.Wrap[Int]] = Some(@acme.wrap_new(v))
  match opt {
    Some(w) => @acme.wrap_get(w)
    None => 0
  }
}

// Semantic alignment: SourceLoc spans, String sort order, map / Json object `is` patterns
pub struct LocProbe {
  n : Int
}

#callsite(autofill(loc))
pub fn LocProbe::see(self : LocProbe, s : String, loc~ : SourceLoc) -> String {
  s + "#" + self.n.to_string() + "@" + loc.to_string()
}

pub fn loc_span_samples() -> Array[String] {
  let p = LocProbe::{ n: 1 }
  let out : Array[String] = []
  out.push(p.see("m"))
  let s = "中文字"; out.push(p.see(s))
  out.push(tag_loc("x"))
  out.push(  tag_loc(
    "y",
  ))
  out.push("😀" + tag_loc("z"))
  out.push(LocProbe::see(p, "q"))
  out
}

pub fn sorted_strs() -> Array[String] {
  let xs = ["k9", "alpha", "b", "😀", "！！", "aa", "", "Z", "\u{E000}"]
  xs.sort()
  let fs : FixedArray[String] = FixedArray::make(3, "")
  fs[0] = "ccc"
  fs[1] = "dd"
  fs[2] = "e"
  fs.sort()
  xs.push(fs[0])
  xs.push(fs[1])
  xs.push(fs[2])
  xs
}

pub fn json_obj_is_samples() -> Array[String] {
  let j : Json = { "a": false, "b": 1, "c": "s", "d": { "e": [1, 2] } }
  let out : Array[String] = []
  out.push((j is { "a": False, .. }).to_string())
  out.push((j is { "a": True, .. }).to_string())
  out.push((j is { "b": Number(1, ..), "c": String("s"), .. }).to_string())
  out.push((j is { "d": { "e": [_, Number(2, ..)] }, .. }).to_string())
  out.push((j is { "d": { "e": [_] }, .. }).to_string())
  out.push((j is { "zz": _, .. }).to_string())
  out.push((j is { "zz"?: None, .. }).to_string())
  if j is { "c": String(cs), "a": False, .. } && cs.length() == 1 {
    out.push("bind " + cs)
  } else {
    out.push("nobind")
  }
  let m : Map[String, Int] = { "x": 1, "y": 5 }
  if m is { "x": 1, "y": v, .. } {
    out.push("map " + v.to_string())
  } else {
    out.push("nomap")
  }
  out.push((m is { "x": 2, .. }).to_string())
  let k : Json = { "f": 1.5, "g": -1.5, "i": 2, "n": -3 }
  out.push((k is { "f": 1.5, "g": -1.5, "i": 2, "n": -3, .. }).to_string())
  out.push((k is { "f": Number(1.5, ..), "g": Number(-1.5, ..), "i": 2.0, .. }).to_string())
  out.push((k is { "f": 2.5, .. }).to_string())
  out
}
'''

ACME_MOON_MBT = r'''
pub const CAP : String = "中A"

pub struct Wrap[T] {
  v : T
}

pub fn[T] wrap_new(v : T) -> Wrap[T] {
  Wrap::{ v: v }
}

pub fn[T] wrap_get(w : Wrap[T]) -> T {
  w.v
}
'''

ACME_PION_SRC = r'''
pub let CAP : String = "中A"

pub struct Wrap[T] {
  v : T
}

pub fn wrap_new[T](v : T) -> Wrap[T] {
  Wrap::{ v: v }
}

pub fn wrap_get[T](w : Wrap[T]) -> T {
  w.v
}
'''

SHADOW_LIB_MBT = r'''
pub struct CAP {
  n : Int
}

pub fn shadow_acme_cap_idx() -> Int {
  @acme.CAP[1].to_int()
}

pub fn shadow_cap_box() -> Int {
  CAP::{ n: @acme.CAP[1].to_int() }.n
}

pub fn shadow_wrap_roundtrip(v : Int) -> Int {
  let opt : Option[@acme.Wrap[Int]] = Some(@acme.wrap_new(v))
  match opt {
    Some(w) => @acme.wrap_get(w)
    None => 0
  }
}
'''

ACME_API_MAP_JSON = '''{
  "symbols": [
    {"src_pkg": "acme", "src_name": "CAP", "kind": "const", "target_pkg": "acme", "target_name": "CAP"},
    {"src_pkg": "acme", "src_name": "Wrap", "kind": "struct", "target_pkg": "acme", "target_name": "Wrap"},
    {"src_pkg": "acme", "src_name": "wrap_new", "kind": "fn", "target_pkg": "acme", "target_name": "wrap_new"},
    {"src_pkg": "acme", "src_name": "wrap_get", "kind": "fn", "target_pkg": "acme", "target_name": "wrap_get"}
  ]
}
'''

# Round 8 Astra P0-1: NO api_map cross-package `@ext.CAP[INDEX]` inside struct literal `Box::{ n: ... }`
# alongside genuine type annotations `struct Holder { w : @ext.Wrap[Int] }` and `fn(w : @ext.Wrap[Int]) -> @ext.Wrap[Int]`.
NO_APIMAP_LIB_MBT = r'''
const INDEX : Int = 1

pub struct Box {
  n : Int
}

pub struct Holder {
  w : @ext.Wrap[Int]
}

pub fn box_const_idx() -> Int {
  Box::{ n: @ext.CAP[INDEX].to_int() }.n
}

pub fn box_lit_idx() -> Int {
  Box::{ n: @ext.CAP[1].to_int() }.n
}

pub fn holder_wrap(w : @ext.Wrap[Int]) -> @ext.Wrap[Int] {
  Holder::{ w: w }.w
}

pub fn holder_roundtrip(v : Int) -> Int {
  @ext.wrap_get(holder_wrap(@ext.wrap_new(v)))
}
'''

# Wave M1.2 Track A (A.1 - A.6) 3-engine Differential Oracle library
M12_RECIPES_TOML = '''[ref]
type_name = "mbt_compat::MbtCell"
field_name = "v"
ctor_call = "mbt_compat::mbt_cell"

[derives]
allow = ["Eq", "Hash"]
ignore = ["Show"]
'''

M12_LIB_MBT = r'''
// A.1: chained `.val.val`, side-effecting `get_ref().val += 1`, nested RHS `r.val = s.val + 1`,
//      collision-free `struct SVal { val; val_ }` (3, 8), and enum RHS `box.val = Blue`
pub enum Color {
  Red
  Blue
}

pub struct SVal {
  val : Int
  val_ : Int
}

pub fn m12_sval_pair() -> (Int, Int) {
  let s : SVal = { val: 3, val_: 8 }
  (s.val, s.val_)
}

pub fn m12_chained_val() -> Int {
  let inner : Ref[Int] = { val: 10 }
  let outer : Ref[Ref[Int]] = { val: inner }
  outer.val.val = outer.val.val + 5
  outer.val.val
}

pub fn m12_compound_single_eval() -> (Int, Int) {
  let calls : Ref[Int] = { val: 0 }
  let target : Ref[Int] = { val: 10 }
  fn get_ref() -> Ref[Int] {
    calls.val = calls.val + 1
    target
  }
  get_ref().val += 7
  (calls.val, target.val)
}

pub fn m12_nested_rhs_and_color() -> (Int, Bool) {
  let r : Ref[Int] = { val: 0 }
  let s : Ref[Int] = { val: 41 }
  r.val = s.val + 1
  let cbox : Ref[Color] = { val: Red }
  cbox.val = Blue
  let is_blue = match cbox.val {
    Blue => true
    Red => false
  }
  (r.val, is_blue)
}

// A.2: escaping recursive local `fn` with shared mutable capture (`14, 16`),
//      sibling block shadowing, mutual recursion, closure optional types, `if x is Some(v)`
pub fn m12_escaping_rec() -> (Int, Int) {
  let mut acc : Int = 10
  fn step(n : Int) -> Int {
    if n <= 0 {
      acc
    } else {
      acc = acc + n
      step(n - 1)
    }
  }
  let cb = fn(k : Int) -> Int { step(k) }
  let r1 = cb(2) + 1
  let r2 = cb(2)
  (r1, r2)
}

pub fn m12_sibling_shadow_and_mutual() -> (Int, Bool, Bool) {
  let a = {
    fn f(n : Int) -> Int { if n <= 0 { 0 } else { 1 + f(n - 1) } }
    f(3)
  }
  let b = {
    fn f(n : Int) -> Int { if n <= 0 { 0 } else { 2 + f(n - 1) } }
    f(3)
  }
  fn is_even(n : Int) -> Bool {
    if n == 0 { true } else if n == 1 { false } else { is_even(n - 2) }
  }
  fn is_odd(n : Int) -> Bool {
    if n == 0 { false } else { is_even(n - 1) }
  }
  (a * 10 + b, is_even(6), is_odd(5))
}

pub fn m12_closure_opt_and_is(cb : (() -> Unit)?, f : () -> Int64?) -> Int {
  let mut res = 0
  if cb is Some(g) {
    g()
    res = res + 10
  }
  if f() is Some(v) {
    res = res + v.to_int()
  }
  res
}

// A.5: same-file `enum Local { Some(Int); None }` + `let x = Some(17)` + `take_opt(Some(17))` -> (false, true)
//      plus dual-enum leading-dot positive control -> (11, 21)
enum Local {
  Some(Int)
  None
}

enum E1 {
  Tag(Int)
}

enum E2 {
  Tag(Int)
}

fn take_opt(o : Int?) -> Bool {
  match o {
    Some(_) => true
    None => false
  }
}

fn take_e1(e : E1) -> Int {
  match e {
    E1::Tag(v) => v + 10
  }
}

fn take_e2(e : E2) -> Int {
  match e {
    E2::Tag(v) => v + 20
  }
}

pub fn m12_per_site_enum_demo() -> (Bool, Bool, Int, Int) {
  let x = Some(17)
  let a = match x {
    Local::Some(v) => v == 0
    Local::None => false
  }
  let b = take_opt(Some(17))
  let c1 = take_e1(Tag(1))
  let c2 = take_e2(Tag(1))
  (a, b, c1, c2)
}

// A.6: single-param arrow closure, placeholder pipe (`5 |> take(2, _) == 25`, eval order `213` / `123`),
//      custom `7 |> ignore == 7`, live OrderedMap cursor mutation (`13`) + break/continue/return,
//      String cursor break/continue/return, and new `mbt_compat` helpers
fn ignore(x : Int) -> Int {
  x
}

fn take2(a : Int, b : Int) -> Int {
  a * 10 + b
}

fn combine3(a : Int, b : Int, c : Int) -> Int {
  a * 100 + b * 10 + c
}

pub fn m12_pipe_and_arrow_demo() -> (Int, Int, Int, Int) {
  let inc : (Int) -> Int = x => x + 1
  let p1 = inc(4) |> take2(2, _)
  let p2 = 7 |> ignore
  let trace : Ref[Int] = { val: 0 }
  fn step(n : Int) -> Int {
    trace.val = trace.val * 10 + n
    n
  }
  let p3 = step(1) |> combine3(step(2), _, step(3))
  (p1, p2, p3, trace.val)
}

pub fn m12_live_map_update() -> Int {
  let m : Map[String, Int] = { "a": 1, "b": 2 }
  let mut acc = 0
  for k, v in m {
    if k == "a" {
      m.set("b", 3)
    }
    acc = acc * 10 + v
  }
  acc
}

pub fn m12_map_and_str_control_flow() -> (Int, Int) {
  let m : Map[String, Int] = { "a": 1, "b": 2, "c": 3, "d": 4 }
  let mut msum = 0
  for k, v in m {
    if k == "b" {
      continue
    }
    if k == "d" {
      break
    }
    msum = msum + v
  }
  let mut scount = 0
  for ch in "A中😀B" {
    if ch == '中' {
      continue
    }
    if ch == 'B' {
      return (msum, scount)
    }
    scount = scount + 1
  }
  (msum, scount)
}

pub fn m12_compat_helpers_demo() -> (Int, String, Int, Bool, Bool, String, Bool) {
  let rf = match "a/b/c".rev_find("/") {
    Some(i) => i
    None => -1
  }
  let lo = "Hello WORLD".to_lower()
  let idx = match [10, 20, 30].search(20) {
    Some(i) => i
    None => -1
  }
  let has = [10, 20, 30].contains(30)
  let dig = '7'.is_ascii_digit() && 'Z'.to_ascii_lowercase() == 'z'
  let built = String::from_array(['A', (0x1F600).unsafe_to_char(), 'B'])
  let lex = "alpha".lexical_compare("k9") < 0 && "abc".lexical_compare("abcd") < 0 && "abc".lexical_compare("abc") == 0
  (rf, lo, idx, has, dig, built, lex)
}

// Quadrant 2 P0 semantics:
// 1. Anon struct literal `arr.push({ start: 0, count: 1 })` & `let s = { start: 0, count: 1 }`
//    + single-field `struct BoxVal { val: Int }; let b = { val: 3 }` (not misclassified as Ref!)
pub struct SpanRec {
  start : Int
  count : Int
}

pub struct BoxVal {
  val : Int
}

pub fn q2_anon_struct_and_boxval() -> (Int, Int, Int) {
  let arr : Array[SpanRec] = []
  arr.push({ start: 4, count: 9 })
  let s = { start: 2, count: 5 }
  let b : BoxVal = { val: 3 }
  (arr[0].start + arr[0].count, s.start * 10 + s.count, b.val)
}

// 2. Type ascriptions `(e : T)` never silently stripped
pub fn q2_type_ascriptions() -> (Int64, Double, Int64, Double, Bool) {
  let a = (3 : Int64) * 1000000000L
  let b = (7 : Double) / 2.0
  let c = (-3 : Int64)
  let d = (1.5 : Float).to_double()
  let e = match (None : Option[Int]) {
    Some(_) => false
    None => true
  }
  (a, b, c, d, e)
}

// 3. Constructor struct patterns `Ctor({ ... })`: non-binding guards, swapped order, dual binders, guard fallthrough
pub(all) struct NodeRec {
  ok : Bool
  tag : Int
  x : Option[Int]
  y : Option[Int]
}

pub(all) enum TreeRec {
  Leaf(NodeRec)
  EmptyTree
}

pub fn q2_ctor_struct_pat(t : TreeRec) -> Int {
  match t {
    Leaf({ ok: true, x: Some(a), y: Some(b), .. }) if a > 0 => a * 10 + b
    Leaf({ x: Some(v), ok: true, .. }) => v + 100
    Leaf({ ok: false, tag: 7, .. }) => 700
    Leaf({ tag: 1, .. }) => 111
    _ => -1
  }
}

// 4. Local fn declaration-order visibility + param shadowing outer `let` and `let mut`
fn outer_helper(x : Int) -> Int {
  x + 1000
}

pub fn q2_local_fn_order_and_shadow() -> (Int, Int) {
  let mut acc : Int = 5
  fn first_fn(n : Int) -> Int {
    outer_helper(n)
  }
  fn outer_helper(n : Int) -> Int {
    n + 1
  }
  fn shadow_rec(acc : Int) -> Int {
    if acc <= 0 { 0 } else { acc + shadow_rec(acc - 1) }
  }
  let r1 = first_fn(7) + outer_helper(7)
  let r2 = shadow_rec(3) + acc
  acc = acc + 1
  (r1, r2 + acc)
}

// 5. Placeholder pipe temp-name collision + named args `lbl=rhs`
fn sub_named(x : Int, scale~ : Int) -> Int {
  x * scale - 1
}

pub fn q2_pipe_collision_and_named() -> (Int, Int) {
  let __mbt_p_1 = 2
  let r1 = 5 |> take2(__mbt_p_1, _)
  let r2 = 6 |> sub_named(scale=3, _)
  (r1, r2)
}

// 6. Same-line two-type division + cascading probe + `for ch in s` with `'}'` char literal
pub fn q2_sameline_div_cascade_and_brace(a : Int, b : Int, x : Double, y : Double, n : Int) -> (Int, String, Int) {
  let s1 = (a / b) + (x / y).to_int()
  let part = n % 10
  let p_str = part.to_string()
  let mut braces = 0
  for ch in "a}b}c" {
    if ch == '}' {
      braces = braces + 1
    }
  }
  (s1, p_str, braces)
}

// 6b. Package-defined `fail` must NEVER be rewritten to `mbt_compat::fail` (P0)
//     and cross-line parenthesized receiver `let d = (7 : Double)\n(d / 2.0).to_string()` (P2)
pub fn fail(msg : String) -> String {
  "ok:" + msg
}

pub fn q2_crossline_paren_tail() -> String {
  let d = (7 : Double)
  (d / 2.0).to_string()
}

pub fn q2_shadowed_fail_and_crossline_paren() -> (String, String, Int) {
  let r1 = fail("x")
  let r2 = q2_crossline_paren_tail()
  let _ = ".mbt_len_probe("
  let s = "中😀"
  let arr = [1, 2]
  let r3 = s.length() * 10 + arr.length()
  (r1, r2, r3)
}

// 7. Quadrant 2 mechanical & compat:
//    Double +0.0/-0.0 hash, is_nan/compare/reinterpret_as_int64, Int::lnot,
//    Array unsafe_get/unsafe_set/is_empty/truncate, Map::new, self.arr[a:b],
//    trailing tuple newline, `(Double, (Double) -> Double)?`, fixed-length array patterns, `type Alias = T`
type NumPair = (Int, Int)

pub struct HolderArr {
  arr : Array[Int]
}

fn HolderArr::mid(self : HolderArr) -> Array[Int] {
  self.arr[1:3].to_owned()
}

pub fn q2_trailing_tuple_newline(x : Int) -> NumPair {
  let pieces = x + 1
  let _ = pieces
  (pieces, pieces * 2)
}

pub fn q2_tuple_opt_fn(opt : (Double, (Double) -> Double)?) -> Double {
  match opt {
    Some((v, f)) => f(v)
    None => 0.0
  }
}

pub fn q2_fixed_arr_match(xs : Array[Int]) -> Int {
  match xs {
    [] => 0
    [one] => one * 10
    [first, _] => first + 100
    _ => -1
  }
}

pub fn q2_double_and_collections() -> (Int, Bool, Int, Int, Int, Int) {
  let m : Map[Double, Int] = Map::new()
  m.set(0.0, 11)
  m.set(-0.0, 22)
  let mv = match m.get(0.0) {
    Some(v) => v
    None => -1
  }
  let nan_ok = (0.0 / 0.0).is_nan() && (1.0).compare(2.0) < 0 && (0.0).reinterpret_as_int64() == 0L
  let ln = (0).lnot()
  let xs = [10, 20, 30, 40]
  xs.unsafe_set(1, 25)
  let g = xs.unsafe_get(1)
  let h = HolderArr::{ arr: xs }
  let mid = h.mid()
  xs.truncate(2)
  let empty_ok = if xs.is_empty() { 0 } else { xs.length() }
  (mv, nan_ok, ln, g, mid[0] + mid[1], empty_ok)
}

///| Wave M2-A: Tuple Structs, default visibility, SourceLoc positional, OrderedMap m[k]=v, hex floats, debug_inspect
struct M2Pair[T](Int, T)

pub fn m2_tuple_struct_roundtrip(a : Int, b : String) -> (Int, String, Int) {
  let p = M2Pair(a, b)
  let M2Pair(k, v) = p
  let idx_sum = p.0 + k
  (idx_sum, v, p.1.length())
}

pub fn m2_pos_loc(msg : String, loc : SourceLoc) -> String {
  msg + ":" + loc.to_string()
}

pub fn m2_map_index_set() -> (Int, Int) {
  let m : Map[String, Int] = {}
  m["a"] = 10
  m["b"] = 20
  m["a"] = 35
  let a = match m.get("a") { Some(v) => v; None => 0 }
  let b = match m.get("b") { Some(v) => v; None => 0 }
  (a, b)
}

pub fn m2_hex_floats() -> (Int64, Int64, Int64, Bool) {
  let h1 : Double = 0x1.0p1023
  let h2 : Double = 0x1.fp-1022
  let h3 : Double = 0x1.0p-54
  let inf_ok = (1.0 / 0.0).is_inf() && !(h1.is_inf())
  (h1.reinterpret_as_int64(), h2.reinterpret_as_int64(), h3.reinterpret_as_int64(), inf_ok)
}

pub fn m2_ref_default_check() -> Int {
  let r : Ref[Int] = { val: 40 }
  r.val = r.val + 2
  r.val
}

struct R2Pair(Int, Int)
struct R2Trip(Int, Int, Int)

pub fn m2_r2_tuple_match() -> (Int, Int, Int) {
  let a = match R2Pair(1, 7) {
    R2Pair(1, n) => n
    R2Pair(x, n) => x + n
  }
  let b = match R2Pair(2, 6) {
    R2Pair(1, n) => n
    R2Pair(x, n) => x + n
  }
  let c = match R2Trip(9, 10, 11) {
    R2Trip(x, _, _) => x
  }
  (a, b, c)
}

pub fn m2_r2_large_int_coerce(flag : Bool) -> (Double, Int64, Double) {
  let n : Double = 4294967296
  let n64 : Int64 = 4294967296
  let e : Double = if flag { 3 } else { 4 }
  (n, n64, e)
}

pub fn m2_r2_eq_hygiene() -> Bool {
  let __eq_l_3 = [99]
  let v = [1]
  v == __eq_l_3
}

pub fn m2_r2_side_effects() -> Int {
  let mut c = 0
  let xs : Array[Int] = Array(capacity={ c = c + 1; 4 })
  xs.push(1)
  xs.release_unused(placeholder={ c = c + 10; 0 })
  let ys : Array[Int] = Array::new(capacity={ c = c + 100; 4 })
  let _ = ys
  c
}

struct R2ArrPair(Array[Int], Int)

pub fn m2_r2_tuple_arr_guard() -> (Int, Int, Int) {
  let a1 = [1]
  let r1 = match R2ArrPair(a1, 7) {
    R2ArrPair([x], _n) if { a1[0] = 2; true } => x
    _ => 9
  }
  let a2 = [1]
  let r2 = match R2ArrPair(a2, 7) {
    R2ArrPair([1], n) if { a2[0] = 2; true } => n
    _ => 9
  }
  let a3 = [1]
  let r3 = match R2ArrPair(a3, 7) {
    R2ArrPair([1], _n) if { a3[0] = 2; false } => 0
    _ => 9
  }
  (r1, r2, r3)
}

pub fn m2_r2_iter_fold_and_snap() -> (Int, Int) {
  let f = [1, 2].iter().fold(init=0, fn(x, y) { x * 10 + y })
  let xs = [1, 2]
  let it = xs.iter()
  xs.push(3)
  (f, it.count())
}

pub fn m2_r2_lazy_iter() -> (Bool, Int, Bool, Int, Bool, Int, Int) {
  let mut calls1 = 0
  let r1 = [1, 2, 3, 4, 5, 6]
    .iter()
    .map(fn(x) { calls1 = calls1 + 1; x * 10 })
    .any(fn(x) { x == 20 })
  let mut calls2 = 0
  let r2 = [1, 2, 3, 4, 5, 6]
    .iter()
    .map(fn(x) { calls2 = calls2 + 1; x * 10 })
    .all(fn(x) { x < 30 })
  let mut zf = 0
  let mut zg = 0
  let _unused = [1, 2, 3].iter().map(fn(x) { zf = zf + 1; x }).zip([10, 20, 30].iter().map(fn(y) { zg = zg + 1; y }))
  let r3 = [1, 2, 3, 4, 5, 6]
    .iter()
    .map(fn(x) { zf = zf + 1; x })
    .zip([10, 20, 30, 40, 50, 60].iter().map(fn(y) { zg = zg + 1; y }))
    .any(fn(p) { p.0 + p.1 == 22 })
  (r1, calls1, r2, calls2, r3, zf, zg)
}

pub(all) enum R2ShowTok {
  Early
  Normal
}

pub impl Show for R2ShowTok with output(self, logger) {
  match self {
    Early => {
      logger.write_string("early")
      return
    }
    Normal => logger.write_string("normal")
  }
}

pub fn m2_r2_show_early_return() -> String {
  "\{Early}:\{Normal}"
}

pub fn m2_r2_arr_add_eq_and_tuple() -> (Bool, Int, String) {
  let eq_ok = [1, 2] + [3] == [1, 2, 3]
  let nested = ((10, 20), 30)
  (eq_ok, nested.0.1, ".0")
}

// Wave M2-B: complex postfix slice single-eval, trailing `..` array patterns, StringView,
//            `for b in bytes`, MbtJson + controlled catch, expected-type Auto, Stage B multi-diag/multiline,
//            nested `.val = None` / `match from.val` / `-way_dir.val * h`, `#derive(Debug, Hash)`, `noraise`.
pub(all) enum M2bDim { Auto; Px(Int) }
pub(all) enum M2bAlign { Auto; Center }

#derive(Debug, Eq, Hash)
pub struct M2bKey {
  a : Int
  b : Double
  c : String
}

pub struct M2bPair(Int, Int)
pub struct M2bWrap(M2bPair, Int)

pub fn m2b_postfix_slice_single_eval() -> (Int, String, Int) {
  let calls : Ref[Int] = Ref(0)
  let get_s = fn() -> String {
    calls.val = calls.val + 1
    "abcdef"
  }
  let s1 : StringView = get_s()[1:]
  let xs = [10, 20, 30, 40][1:3].to_array()
  (calls.val, s1.to_string(), xs[0] + xs[1])
}

pub fn m2b_array_rest_pat(flag : Bool) -> (Int, Int, Int) {
  let o1 : Array[Int]? = Some([7, 8, 9, 10])
  let r1 = match o1 {
    Some([a, b, ..]) if flag => a * 10 + b
    _ => -1
  }
  let r2 = match o1 {
    Some([a, b, ..]) if !flag => a + b
    _ => 99
  }
  // Guard mutation single-binding + exhaustive None / fallback check (review item #2)
  let eval_guarded = fn(opt : Array[Int]?) -> Int {
    match opt {
      Option::Some([a, ..]) if {
        match opt {
          Option::Some(arr) => arr[0] = 9
          Option::None => ()
        }
        a > 0
      } => a
      Option::None => 0
      _ => -1
    }
  }
  let g1 = eval_guarded(Option::Some([1]))
  let g2 = eval_guarded(Option::Some([0]))
  let g3 = eval_guarded(Option::None)
  let r3 = match [5, 6, 7] {
    [h, ..] => h
    _ => 0
  }
  (r1, r2, r3 * 100 + g1 * 10 + (g2 + 1) + g3)
}

pub fn m2b_bytes_for_loop() -> (Int, Int) {
  let b = @utf8.encode("ABCD")
  let mut sum = 0
  for x in b {
    if x == b'B' { continue }
    sum = sum + x.to_int()
  }
  let mut idx_sum = 0
  for i, x in b {
    if i == 2 { break }
    idx_sum = idx_sum + i * 100 + x.to_int()
  }
  (sum, idx_sum)
}

pub fn m2b_json_and_catch() -> (String, Int, Int, Bool) {
  let j = @json.parse("{\"n\":42,\"s\":\"ok\"}") catch { _ => Json::null() }
  let n_val = match j {
    Json::Object(m) => match m.get("n") {
      Some(Json::Number(v, ..)) => v.to_int()
      _ => -1
    }
    _ => -2
  }
  let bad_j = @json.parse("{bad") catch { _ => Json::string("fallback") }
  let parsed_i = @string.parse_int("123") catch { _ => -1 }
  let bad_i = @string.parse_int("xyz") catch { _ => -7 }
  let good_u : String? = Some(@utf8.decode(@utf8.encode("hi"))) catch { _ => Option::None }
  let bad_u : String? = Some(@utf8.decode(Bytes::from_array([b'\xC0', b'\xAF']))) catch { _ => Option::None }
  (bad_j.stringify(), n_val, parsed_i + bad_i, good_u == Option::Some("hi") && bad_u == Option::None)
}

pub fn m2b_expected_auto_and_stage_b() -> (Bool, Int, Int) {
  let d : M2bDim = if true { Auto } else { Px(1) }
  let a : M2bAlign = Auto
  let o1 : Int? = Option::Some(3)
  let o2 : Int? = Option::None
  let eq_same_line = o1 == Option::Some(3) && o2 == Option::None
  let m : Map[String, M2bKey] = Map([])
  m["k"] = M2bKey::{
    a: 1,
    b: 2.5,
    c: "z",
  }
  let w = M2bWrap(M2bPair(11, 22), 33)
  let d_ok = match (d, a) {
    (M2bDim::Auto, M2bAlign::Auto) => true
    _ => false
  }
  (eq_same_line && d_ok, w.0.1, m.get("k").map(fn(k) { k.a }).unwrap_or(0))
}

pub fn m2b_val_contexts_and_noraise(h : Double) -> (Bool, Int, Double) noraise {
  let unkeep : Ref[(() -> Unit)?] = Ref(Option::None)
  unkeep.val = Option::Some(fn() {
    unkeep.val = Option::None
  })
  match unkeep.val {
    Option::Some(f) => f()
    Option::None => ()
  }
  let cleared = unkeep.val is Option::None
  let from : Ref[Int?] = Ref(Option::Some(42))
  let fv = match from.val {
    Option::Some(x) => x
    Option::None => 0
  }
  let way_dir : Ref[Double] = Ref(2.0)
  let neg_v = -way_dir.val * h
  (cleared, fv, neg_v)
}

pub fn m2b_hash_consistency() -> Bool {
  let k1 = M2bKey::{ a: 7, b: 1.5, c: "abc" }
  let k2 = M2bKey::{ a: 7, b: 1.5, c: "abc" }
  k1 == k2
}

pub fn m2b_p1_json_repr_and_double() -> (String, String, String, Int64, Int64, Bool) {
  let j_big = @json.parse("9007199254740993") catch { _ => Json::null() }
  let r_big = match j_big {
    Json::Number(_, repr=Some(r)) => r
    _ => "none"
  }
  let j_ovf = @json.parse("1e500") catch { _ => Json::null() }
  let j_nan = Json::number(0.0 / 0.0).stringify()
  let j_inf = Json::number(1.0 / 0.0).stringify()
  let d_max = @string.parse_double("1.7976931348623157e308") catch { _ => 0.0 }
  let d_sub = @string.parse_double("2.4703282292062328e-324") catch { _ => -1.0 }
  let d_und = @string.parse_double("1_000.5") catch { _ => 0.0 }
  (r_big, j_ovf.stringify(), j_nan + "|" + j_inf, d_max.reinterpret_as_int64(), d_sub.reinterpret_as_int64(), d_und == 1000.5)
}

pub fn m2b_p0_2_guard_array_mutation() -> (Int, Int, Int, Int, Int, Int, Int, Int, Int) {
  // t1: false guard mutates a[0]=9 -> subsequent [y, ..] reads pre-guard 1, a[0] is 9
  let a1 = [1, 2]
  let r1 = match a1 {
    [x, ..] if { a1[0] = 9; false } => x
    [y, ..] => y
    _ => -1
  }
  // t2: false guard mutates a[0]=9 -> wildcard `rest` binds live array, rest[0] is 9
  let a2 = [1, 2]
  let r2 = match a2 {
    [x, ..] if { a2[0] = 9; false } => x
    rest => rest[0]
  }
  // t3: false guard mutates a[1]=9 (uninspected by arm 1) -> [_, y, ..] reads live 9
  let a3 = [1, 2]
  let r3 = match a3 {
    [x, ..] if { a3[1] = 9; false } => x
    [_, y, ..] => y
    _ => -1
  }
  // t4: Option::Some([x, ..]) false guard mutates a[0]=9 -> Option::Some([y, ..]) reads pre-guard 1
  let a4 = [1, 2]
  let o4 : Array[Int]? = Option::Some(a4)
  let r4 = match o4 {
    Option::Some([x, ..]) if { a4[0] = 9; false } => x
    Option::Some([y, ..]) => y
    _ => -1
  }
  // t5 (Astra P0-2): nested `match b` inside fallback arm body MUST NOT read outer `a` cache!
  let a5 = [1]
  let b5 = [7]
  let r5 = match a5 {
    [x, ..] if { a5[0] = 9; false } => x
    _ => match b5 {
      [y, ..] => y
      _ => -1
    }
  }
  (r1, a1[0], r2, a2[0], r3, a3[1], r4, a4[0], r5)
}

pub fn[Json] m2b_generic_json_id(x : Json) -> Json {
  x
}

pub struct M2bBoxed[Json] {
  val0 : Json
}

pub(all) enum M2bBoxE[Json] {
  Val(Json)
}

#derive(Hash)
pub struct M2bSingleKey {
  a : Int
}

#derive(Hash)
pub struct M2bTupleKey {
  a : (Int, Int)
}

#derive(Hash)
pub struct M2bUnitKey {
  a : Unit
}

#derive(Hash)
pub struct M2bNestedTupleKey {
  a : (Int, (Int, Unit))
}

#derive(Hash)
pub struct M2bFloatKey {
  f : Float
}

#derive(Hash)
pub(all) enum M2bHashEnum {
  Empty
  Pair(Int, String)
}

pub fn m2b_p1_views_map_and_hash() -> (String, Int, Int, Int, Int, Int, Bool) {
  // P1-4: String::view vs String::clamped_view + `.view(` inside string literal must not be corrupted!
  let lit = "box.view()"
  let vs = lit + ":" + "abc".view(start_offset=1).to_string() + "|" +
    "abc".view(start_offset=1, end_offset=2).to_string() + "|" +
    "abc".clamped_view(start=1).to_string() + "|" +
    "abc".clamped_view(start=-5, end=99).to_string() + "|" +
    "abc".clamped_view(start=2, end=1).to_string()
  // P1-5: Multiline Map assignment with trailing binary operator (both plain and followed by `//` comment!)
  let m : Map[Int, Int] = Map([])
  m[0] = ({
    let x = 5
    x
  }) + 2
  m[1] = ({
    let x = 5
    x
  }) + // next term
    2
  // P1-6: #derive(Hash) exact xxHash32 parity (single-field struct == scalar, tuple, Unit, nested tuple, -0.0 == 0.0, enum)
  let sk = M2bSingleKey::{ a: 7 }
  let hs = Hash::hash(sk)
  let h7 = Hash::hash(7)
  let ht = Hash::hash(M2bTupleKey::{ a: (7, 8) })
  let hu = Hash::hash(M2bUnitKey::{ a: () })
  let hnt = Hash::hash(M2bNestedTupleKey::{ a: (7, (8, ())) })
  let k1 = M2bKey::{ a: 7, b: -0.0, c: "abc" }
  let k2 = M2bKey::{ a: 7, b: 0.0, c: "abc" }
  let hf1 = Hash::hash(M2bFloatKey::{ f: 1.5F })
  let hf_pos0 = Hash::hash(M2bFloatKey::{ f: 0.0F })
  let hf_neg0 = Hash::hash(M2bFloatKey::{ f: -0.0F })
  let hf_exp = Hash::hash(M2bFloatKey::{ f: 1.0e3F })
  let fneg_bits = (-0.0F).reinterpret_as_uint()
  let fhex_pos = (0x1.8p0F).reinterpret_as_uint()
  let fhex_sub = (0x1.0p-149F).reinterpret_as_uint()
  let fhex_neg = (-0x1.8p0F).reinterpret_as_uint()
  let fhex_m1 = (0x1.0000010000000001p0F).reinterpret_as_uint()
  let fhex_m2 = (0x1.000002ffffffffffp0F).reinterpret_as_uint()
  let fhex_m3 = (0x1.0000000000000001p-150F).reinterpret_as_uint()
  let fhex_m4 = (0x1.000001p0F).reinterpret_as_uint()
  let fhex_m5 = (0x1.000003p0F).reinterpret_as_uint()
  let hex_int = 0xFF
  let he = Hash::hash(M2bHashEnum::Pair(1, "x")) ^ hnt ^ hf1 ^ hf_exp
  let bx : M2bBoxed[Int] = M2bBoxed::{ val0: m2b_generic_json_id(17) }
  let be : M2bBoxE[Int] = M2bBoxE::Val(bx.val0)
  let gj = match be { M2bBoxE::Val(v) => v }
  let h_ok = hs == -427046664 && hs == h7 && ht == -537206642 && hu == 148298089 && Hash::hash(k1) == Hash::hash(k2) && hf1 == -1445830834 && hf_pos0 == 148298089 && hf_neg0 == 148298089 && fneg_bits == 0x80000000U && fhex_pos == 0x3fc00000U && fhex_sub == 1U && fhex_neg == 0xbfc00000U && fhex_m1 == 0x3f800000U && fhex_m2 == 0x3f800002U && fhex_m3 == 0x00000000U && fhex_m4 == 0x3f800000U && fhex_m5 == 0x3f800002U && hex_int == 255
  (vs, m.get(0).unwrap_or(-1), m.get(1).unwrap_or(-1), gj, hs, he, h_ok)
}

// Upper-tier transpile differential suite (§1-§7 + codec helpers)
pub(all) struct UtValBox {
  mut val : Int
}

pub fn UtValBox::val(self : UtValBox, d : Int) -> Int {
  self.val + d
}

pub fn ut_val_and_compound() -> (Int, Int, Int, Int) {
  let r : Ref[Int] = Ref::new(10)
  r.val += 5
  let mut calls = 0
  let b = UtValBox::{ val: 20 }
  let get_box = fn() -> UtValBox {
    calls = calls + 1
    b
  }
  get_box().val += 7
  let m = b.val(3)
  (r.val, b.val, calls, m)
}

pub fn ut_slices_and_sb() -> (Int, String, String) {
  let bs : Array[Byte] = [b'a', b'b', b'c', b'd']
  let sub_b = Bytes::from_array(bs[1:3])
  let cs : Array[Char] = ['x', 'y', 'z', 'w']
  let sub_s = String::from_array(cs[1:3])
  let sb = StringBuilder::new(size_hint=16)
  sb.write_string("ok:")
  sb.write_string(sub_s)
  (sub_b.length(), sub_s, sb.to_string())
}

pub fn ut_array_add_chain() -> Array[Int] {
  let a = [1, 2]
  let b = [3]
  let c = [4, 5]
  a +
    b +
    c
}

pub fn ut_json_literals() -> (String, Bool, Bool, Bool) {
  let j : Json = {
    "neg0": -0,
    "big": 9007199254740993,
    "hex_a": 0xA,
    "hex_aa": 0xAA,
    "hex_10": 0x10,
    "neg_hex": -0x10,
    "u64_max": 0xFFFFFFFFFFFFFFFF,
    "nested": { "arr": [0xA, 0x10, -0x10, 0xFFFFFFFFFFFFFFFF] },
    "flt": 0.12345678901234567,
    "arr": [true, false, null, "hi"],
    "empty": {},
  }
  let j_neg0 : Json = -0
  let j_pos0 : Json = 0
  let j2 : Json = {
    "neg0": -0,
    "big": 9007199254740993,
    "hex_a": 0xA,
    "hex_aa": 0xAA,
    "hex_10": 0x10,
    "neg_hex": -0x10,
    "u64_max": 0xFFFFFFFFFFFFFFFF,
    "nested": { "arr": [0xA, 0x10, -0x10, 0xFFFFFFFFFFFFFFFF] },
    "flt": 0.12345678901234567,
    "arr": [true, false, null, "hi"],
    "empty": {},
  }
  let eq_same = j == j2
  let neg0_sign = match j_neg0 {
    Number(d, ..) => d.reinterpret_as_uint64() == 0x8000000000000000UL
    _ => false
  }
  let j_hex_aa : Json = 0xAA
  let j_hex_10 : Json = 0x10
  let j_neg_hex : Json = -0x10
  let j_u64_max : Json = 0xFFFFFFFFFFFFFFFF
  let j_flt : Json = 0.12345678901234567
  let j_match : Json = match 1 {
    1 => "a"
    _ => "b"
  }
  let hex_ok = match (j_hex_aa, j_hex_10, j_neg_hex, j_u64_max, j_flt, j_match) {
    (Number(a, ..), Number(b, ..), Number(nh, ..), Number(um, ..), Number(c, ..), String(ms)) =>
      a == 170.0 && b == 16.0 && nh == -16.0 &&
      um.reinterpret_as_uint64() == 0x43F0000000000000UL &&
      c.reinterpret_as_uint64() == (0.12345678901234567).reinterpret_as_uint64() &&
      ms == "a"
    _ => false
  }
  let _ = j_pos0
  (j.stringify(), eq_same, neg0_sign, hex_ok)
}

#derive(Eq, Hash)
pub(all) struct UtTag {
  id : Int
  name : String
}

pub fn[K : Hash + Eq] ut_set_has(s : Set[K], k1 : K, k2 : K, k3 : K) -> (Bool, Int) {
  let ok = s.contains(k1) && k1 == k2 && k1 != k3
  (ok, Hash::hash(k1))
}

pub fn ut_fixed_arr_guard_mut() -> (Int, Int) {
  let a = [1]
  let r = match a {
    [x] if { a[0] = 9; false } => 0
    [x] => x
    _ => -1
  }
  (r, a[0])
}

pub fn ut_set_and_arr_helpers() -> (Int, Int, Bool, Int, Int) {
  let s : Set[Int] = Set::from_array([1, 2, 3])
  let mut iter_sum = 0
  for x in s {
    if x == 1 {
      s.remove(3)
      s.add(4)
    }
    iter_sum = iter_sum * 10 + x
  }
  let ts : Set[UtTag] = Set::new()
  let t1 = UtTag::{ id: 1, name: "a" }
  let t2 = UtTag::{ id: 1, name: "a" }
  let t3 = UtTag::{ id: 1, name: "b" }
  ts.add(t1)
  ts.add(t2)
  let (has_tag, th) = ut_set_has(ts, t1, t2, t3)
  let _ = th
  let xs = [1, 2, 3, 4, 5]
  xs.retain(fn(v) { v % 2 == 1 })
  let ys = xs.filter_map(fn(v) { if v > 1 { Option::Some(v * 10) } else { Option::None } })
  (iter_sum, ts.length(), has_tag, xs.length(), ys[0] + ys[1])
}

pub(all) enum UtLabeled {
  Rect(top~ : Int, bottom~ : Int, left~ : Int)
}

pub fn ut_labeled_enum(a : Int, b : Int) -> (Int, Int) {
  let left = a + 1
  let r = UtLabeled::Rect(left~, bottom=b * 2, top=a)
  let v1 = match r {
    UtLabeled::Rect(bottom=bt, top=tp, ..) => tp * 100 + bt
  }
  let v2 = match r {
    UtLabeled::Rect(left~, top=_, bottom=_) => left
  }
  (v1, v2)
}

pub(all) struct UtInner(Int, String)
pub(all) struct UtOuter(UtInner, Int)

#derive(Eq)
pub(all) struct UtNestedTup {
  pair : ((Int, String), (Int, String))
}

pub fn ut_misc_syntax() -> (Int, String, Bool, Int, Bool) {
  let mut sum = 0
  for i in 0..<=4 {
    sum = sum + i
  }
  let emoji = "\uD83D\uDE00"
  let esc = "\\uD800"
  let interp = "e:\uD83D\uDE00:\{sum}"
  let w = UtOuter(UtInner(7, "ok"), 9)
  let UtOuter(UtInner(p, _), n) = w
  let t1 = UtNestedTup::{ pair: ((1, "a"), (2, "b")) }
  let t2 = UtNestedTup::{ pair: ((1, "a"), (2, "b")) }
  let t3 = UtNestedTup::{ pair: ((1, "a"), (2, "c")) }
  let arr = [10, 20, 30]
  let as_sum = match arr {
    [head, .. as tail] => {
      arr[1] = 29
      head + tail.length() + (tail[0] - 29)
    }
    _ => -1
  }
  (sum + p + n + as_sum, emoji + "|" + esc + "|" + interp, t1 == t2 && !(t1 == t3), emoji.length(), true)
}

// Final review 10-item oracle regressions (P0-2, P0-3, P0-4, P1-2, P1-3, P1-4)
pub fn ut_json_hex_and_extremes() -> (Bool, Bool, Bool, Bool) {
  let j1 : Json = 0x1.8p0
  let j2 : Json = -0x1.8p0
  let j3 : Json = 0x1.0p1024
  let j4 : Json = 1.0e309
  let j5 : Json = -1.0e309
  let j6 : Json = 1.0e-400
  let j7 : Json = -1.0e-400
  let j8 : Json = 0.1
  let j9 : Json = 1.0e25
  let ok1 = match (j1, j2) {
    (Number(a, ..), Number(b, ..)) => a == 1.5 && b == -1.5
    _ => false
  }
  let ok2 = match (j3, j4, j5) {
    (Number(a, ..), Number(b, ..), Number(c, ..)) =>
      a.reinterpret_as_uint64() == 0x7FF0000000000000UL &&
      b.reinterpret_as_uint64() == 0x7FF0000000000000UL &&
      c.reinterpret_as_uint64() == 0xFFF0000000000000UL
    _ => false
  }
  let ok3 = match (j6, j7) {
    (Number(a, ..), Number(b, ..)) =>
      a.reinterpret_as_uint64() == 0UL &&
      b.reinterpret_as_uint64() == 0x8000000000000000UL
    _ => false
  }
  let ok4 = match (j8, j9) {
    (Number(a, ..), Number(b, ..)) =>
      a.reinterpret_as_uint64() == (0.1).reinterpret_as_uint64() &&
      b.reinterpret_as_uint64() == (1.0e25).reinterpret_as_uint64()
    _ => false
  }
  (ok1, ok2, ok3, ok4)
}

pub(all) struct UtKwCollision {
  val : Int
  val_ : Int
}

pub fn ut_kw_collision_score(val~ : Int, val_~ : Int) -> Int {
  val * 10 + val_
}

pub fn ut_kw_collision_demo() -> (Int, Int) {
  let k = UtKwCollision::{ val: 1, val_: 9 }
  let r1 = match k {
    { val, val_, .. } => val * 10 + val_
  }
  let r2 = ut_kw_collision_score(val=1, val_=9)
  (r1, r2)
}

pub fn ut_tup_arr_and_set_ctor() -> (Int, Int, Int) {
  let r1 = match ([10, 2], true) {
    ([_, _] as fs, _) => fs[1]
    _ => -1
  }
  let r2 = match ([10, 2], false) {
    ([_, _] as fs, flag) if flag => fs[0]
    ([a, b], _) => a + b
    _ => -1
  }
  let s = Set([1, 2, 2])
  (r1, r2, s.length())
}

// Round 3 final boundary regressions (P0-A, P0-B, P2, Red-team P1-1, P1-2)
pub let ut_g_ref : Ref[Int] = Ref(99)

pub(all) struct UtShadowVal {
  val : Int
  v : Int
}

fn make_shadow_s() -> UtShadowVal {
  UtShadowVal::{ val: 42, v: 0 }
}

pub fn ut_r3_val_mut_and_shadow() -> (Int, Int, Int, Int, Int) {
  let a : Ref[Int] = Ref(1)
  let b : Ref[Int] = Ref(7)
  let mut r = a
  r.val += {
    r = b
    10
  }
  let a2 : Ref[Int] = Ref(1)
  let b2 : Ref[Int] = Ref(7)
  let mut r2 = a2
  r2.val = {
    r2 = b2
    10
  }
  let ut_g_ref = make_shadow_s()
  (a.val, b.val, a2.val, b2.val, ut_g_ref.val)
}

pub(all) struct UtOptBox {
  opt : Int?
  tag : Int
}

pub(all) struct UtPairBox {
  p : (Int, Int)
}

pub fn ut_r3_refutable_struct_pat() -> (Int, Int, Int, Int) {
  let b1 = UtOptBox::{ opt: Option::Some(5), tag: 1 }
  let b2 = UtOptBox::{ opt: Option::None, tag: 2 }
  let r1 = match b1 {
    { opt: Option::Some(x), .. } => x
    { opt: Option::None, .. } => -1
  }
  let r2 = match b2 {
    { opt: Option::Some(x), .. } => x
    { opt: Option::None, .. } => -1
  }
  let p1 = UtPairBox::{ p: (1, 7) }
  let p2 = UtPairBox::{ p: (2, 9) }
  let r3 = match p1 {
    { p: (1, x) } => x
    _ => -1
  }
  let r4 = match p2 {
    { p: (1, x) } => x
    _ => -1
  }
  (r1, r2, r3, r4)
}

pub fn ut_r3_f_let_shadow(val~ : Int, val_~ : Int) -> Int {
  let val = 99
  val + val_
}

pub fn ut_r3_f_match_shadow(val~ : Int, val_~ : Int) -> Int {
  match 77 {
    val => val + val_
  }
}

pub fn ut_r3_g_shadow(val_ : Int) -> Int {
  let val = 99
  val + val_
}

pub fn ut_r3_kw_patterns() -> (Int, Int, Int) {
  let r_tup = match (1, 9) {
    (val, val_) => val * 10 + val_
  }
  let r_arr = match [1, 9] {
    [val, val_] => val * 10 + val_
    _ => -1
  }
  let k = UtKwCollision::{ val: 1, val_: 9 }
  let r_st = match k {
    { val: val, val_: val_ } => val * 10 + val_
  }
  (r_tup, r_arr, r_st)
}

// Astra P0-2 & P0-3 final regressions
pub(all) struct UtInnerItems {
  items : Array[UtShadowVal]
}

pub(all) struct UtOuterHolder {
  inner : UtInnerItems
}

pub(all) struct UtOtherItems {
  items : Array[Ref[Int]]
}

fn get_ut_outer() -> UtOuterHolder {
  UtOuterHolder::{ inner: UtInnerItems::{ items: [UtShadowVal::{ val: 1, v: 9 }] } }
}

pub fn ut_r4_nested_index_val() -> (Int, Int) {
  let inner : UtOtherItems = UtOtherItems::{ items: [Ref(7)] }
  let _ = inner
  let h = get_ut_outer()
  (h.inner.items[0].val, get_ut_outer().inner.items[0].val)
}

pub fn ut_r4_nested_kw_params(val~ : Int, val_~ : Int) -> (Int, Int, Int, Int) {
  let f = fn(val : Int) -> Int { val * 10 + val_ }
  let g = (val : Int) => val * 10 + val_
  fn inner(val : Int) -> Int {
    val * 10 + val_
  }
  (f(1), g(1), inner(1), val * 10 + val_)
}

// Astra Round 5 P0-2, P1-1 positive (6 cases), P1-2 custom Holder::retain
pub(all) struct UtCallA {
  val : Int
}

pub(all) struct UtCallB {
  val_ : Int
  val : Int
}

fn ut_mk_b(_v : UtCallA) -> UtCallB {
  UtCallB::{ val_: 9, val: 1 }
}

pub fn ut_r5_call_tuple_val() -> Int {
  let r : (UtCallA, Int) = (UtCallA::{ val: 0 }, 0)
  ut_mk_b(r.0).val
}

pub fn ut_r5_p1_1_retain_positive() -> (Int, Int, Int) {
  let a1 = [1, 2, 3]
  let b1 = a1.copy()
  a1.retain(fn(x) { b1.push(x); x > 0 })
  let a2 = [1, 2, 3]
  a2.retain(fn(x) {
    let a2 = [10, 20]
    a2.push(30)
    x > 0 && a2.length() == 3
  })
  let a3 = [1, 2, 3]
  fn size3() -> Int { a3.length() }
  a3.retain(fn(x) { size3() == 3 && x > 0 })
  (a1[0] * 100 + a1[1] * 10 + a1[2], a2[0] * 100 + a2[1] * 10 + a2[2], a3[0] * 100 + a3[1] * 10 + a3[2])
}

pub fn ut_r5_p1_1_fm_positive() -> (Int, Int, Int) {
  let a1 = [1, 2, 3]
  let b1 = a1.copy()
  let r1 = a1.filter_map(fn(x) { b1.push(x); Option::Some(x) })
  let a2 = [1, 2, 3]
  let r2 = a2.filter_map(fn(x) {
    let a2 = [10, 20]
    a2.push(30)
    if a2.length() == 3 { Option::Some(x) } else { Option::None }
  })
  let a3 = [1, 2, 3]
  fn size3() -> Int { a3.length() }
  let r3 = a3.filter_map(fn(x) { if size3() == 3 { Option::Some(x) } else { Option::None } })
  (r1[0] * 100 + r1[1] * 10 + r1[2], r2[0] * 100 + r2[1] * 10 + r2[2], r3[0] * 100 + r3[1] * 10 + r3[2])
}

pub(all) struct UtCustomHolder {
  mut count : Int
}

fn UtCustomHolder::retain(self : UtCustomHolder, f : () -> Unit) -> Unit {
  f()
}

pub fn ut_r5_p1_2_custom_holder_retain() -> Int {
  let h = UtCustomHolder::{ count: 1 }
  h.retain(fn() { h.count = 9 })
  h.count
}

// Wave M2-D1: Collision-free operator trait lowering + Neg + Float/Bytes compat
pub(all) struct D1P {
  n : Int
}

pub(all) struct D1Pair {
  x : D1P
  y : D1P
}

pub fn D1P::add(self : D1P, other : D1P) -> D1P {
  D1P::{ n: self.n - other.n }
}

pub impl Add for D1P with add(self, other) {
  D1P::{ n: self.n + other.n }
}

pub impl Sub for D1P with sub(self, other) {
  D1P::{ n: self.n - other.n }
}

pub impl Mul for D1P with mul(self, other) {
  D1P::{ n: self.n * other.n }
}

pub impl Div for D1P with div(self, other) {
  D1P::{ n: self.n / other.n }
}

pub impl Neg for D1P with neg(self) {
  D1P::{ n: -self.n }
}

fn d1_get_pair() -> D1Pair {
  D1Pair::{ x: D1P::{ n: 5 }, y: D1P::{ n: 9 } }
}

pub fn d1_op_coexist_and_neg() -> (Int, Int, Int, Int, Int, Int) {
  let a = D1P::{ n: 7 }
  let b = D1P::{ n: 3 }
  let r_plus = (a + b).n
  let r_method = a.add(b).n
  let p = D1Pair::{ x: D1P::{ n: 4 }, y: D1P::{ n: 6 } }
  let n1 = (-a).n
  let n2 = (-p.x).n
  let n3 = (-d1_get_pair().y).n
  let n4 = (-(a + b)).n
  (r_plus, r_method, n1, n2, n3, n4)
}

pub(all) struct D1Step {
  v : Int
}

pub impl Neg for D1Step with neg(self) {
  D1Step::{ v: self.v + 10 }
}

fn d1_as_int(s : D1Step) -> Int {
  s.v
}

pub fn d1_op_astra_and_redteam_regressions() -> (Int, Int, Int, Int, Int, Int) {
  let a = D1P::{ n: 7 }
  let b = D1P::{ n: 3 }
  let mbt_op_add_D1P = fn(_x : D1P, _y : D1P) -> D1P { D1P::{ n: 99 } }
  let mbt_op_neg_D1P = fn(_x : D1P) -> D1P { D1P::{ n: 99 } }
  let _ = mbt_op_add_D1P(a, b)
  let _ = mbt_op_neg_D1P(a)
  let sh_add = (a + b).n
  let sh_neg = (-a).n
  let st = D1Step::{ v: 7 }
  let deep6 = (------st).v
  let mixed = -d1_as_int(-st)
  let dbl_neg_add = (-(-(a + b))).n
  let rhs_lit = (a + D1P::{ n: 2 }).n
  (sh_add, sh_neg, deep6, mixed, dbl_neg_add, rhs_lit)
}

pub fn d1_op_neg_block_if_match() -> (Int, Int, Int, Int, Int) {
  let st = D1Step::{ v: 7 }
  let mut cnt = 0
  let r_blk = (-{
    cnt = cnt + 1
    let q = st
    q
  }).v
  let r_nested_blk = (-{
    let q = -st
    q
  }).v
  let r_if = (-(if true { st } else { D1Step::{ v: 1 } })).v
  let r_match = (-(match Option::Some(st) {
    Option::Some(v) => v
    Option::None => D1Step::{ v: 1 }
  })).v
  (r_blk, cnt, r_nested_blk, r_if, r_match)
}

pub fn d1_op_prec_and_order() -> (Int, Int, Int, Int, Int, Int) {
  let a = D1P::{ n: 10 }
  let b = D1P::{ n: 3 }
  let c = D1P::{ n: 2 }
  let r1 = (a + b - c).n
  let r2 = (a + b * c).n
  let r3 = ((a - b) * c).n
  let r4 = (a - b - c).n
  let log : Ref[Int] = { val: 0 }
  fn mk(k : Int) -> D1P {
    log.val = log.val * 10 + k
    D1P::{ n: k }
  }
  let r5 = (mk(1) + mk(2) * mk(3)).n
  (r1, r2, r3, r4, r5, log.val)
}

pub fn d1_float_and_bytes_compat() -> (Bool, Bool, String, String, Int, Int, Int, Int, Int) {
  let qnan = Float::reinterpret_from_uint(0x7FC00000U)
  let snan = Float::reinterpret_from_uint(0x7F800001U)
  let pz = Float::reinterpret_from_uint(0x00000000U)
  let nz = Float::reinterpret_from_uint(0x80000000U)
  let pinf = Float::reinterpret_from_uint(0x7F800000U)
  let one = Float::reinterpret_from_uint(0x3F800000U)
  let nan_ok = Float::is_nan(qnan) && qnan.is_nan() && Float::is_nan(snan) && !Float::is_nan(pz) && !Float::is_nan(nz) && !Float::is_nan(pinf) && !Float::is_nan(one)
  let u_vals : Array[UInt] = [0U, 1U, 0xFFFFFFU, 0x1000001U, 0x7FFFFFFFU, 0xFFFFFFFFU]
  let fu_sb = StringBuilder::new()
  for i = 0; i < u_vals.length(); i = i + 1 {
    if i > 0 { fu_sb.write_string(",") }
    fu_sb.write_string(Float::from_uint(u_vals[i]).reinterpret_as_int().to_string())
  }
  let r_vals : Array[UInt] = [0x00000000U, 0x80000000U, 0x3F800000U, 0x00000001U, 0x7F800000U, 0x7FC00000U]
  let ru_sb = StringBuilder::new()
  for i = 0; i < r_vals.length(); i = i + 1 {
    if i > 0 { ru_sb.write_string(",") }
    ru_sb.write_string(Float::reinterpret_from_uint(r_vals[i]).reinterpret_as_int().to_string())
  }
  let b_neg = Bytes::make(-1, b'\xAB')
  let b_zero = Bytes::make(0, b'\xAB')
  let b_four = Bytes::make(4, b'\xAB')
  let b_ok = b_four[0] == b'\xAB' && b_four[3] == b'\xAB'
  (nan_ok, b_ok, fu_sb.to_string(), ru_sb.to_string(), b_neg.length(), b_zero.length(), b_four.length(), b_four[0].to_int(), b_four[3].to_int())
}

pub struct P2Grid {
  cells : Array[Int]
}

#alias("_[_]=_")
pub fn P2Grid::put(self : P2Grid, i : Int, v : Int) -> Unit {
  self.cells[i] = v
}

#alias("_[_]")
pub fn P2Grid::at(self : P2Grid, i : Int) -> Int {
  self.cells[i]
}

pub fn p2_interp_methods(said : String, m : Map[String, String]) -> String {
  let a = "t=\{said.trim(chars=" \n\r\t").escape()}"
  let b = "v=\{match m.get("k").unwrap() { "ok" => "yes"; _ => "no" }}"
  "\{a}|\{b}"
}

pub fn p2_alias_and_multiline_idx() -> (Int, Int) {
  let g = P2Grid::{ cells: [1, 2, 3, 4] }
  let k1 = 1
  let k2 = 1
  g[k1 +
    k2] = 99
  let m : Map[String, Int] = {}
  m["ab" +
    "cd"] = 77
  (g[2], m.get("abcd").unwrap())
}

pub fn p2_json_index_key() -> Json {
  let o : Map[String, Json] = {}
  o["flag"] = Json::boolean(true)
  Json::object(o)
}

pub fn p2_println_trailing_comma(tag : String) -> Unit {
  println(
    "T p2_println=" + tag,
  )
}

pub(all) struct P2Holder {
  tup : (Int, Int, Int, Int, Int)
}

pub fn p2_irrefutable_tuple(opt : Option[(Int, Int, Int, Int, Int)], h : P2Holder) -> (Int, Int) {
  let a = match opt {
    Some((_, at, _, ey, _)) => at + ey
    None => 0
  }
  let b = match h {
    { tup: (_, x, _, y, _) } => x * 10 + y
  }
  (a, b)
}

pub fn p2_bytes_from_array_ints() -> (Int, Int, Int, Int) {
  let bs = Bytes::from_array([0x1b, b'[', 0, 255])
  (bs.length(), bs[0].to_int(), bs[1].to_int(), bs[3].to_int())
}

fn p2_sum_view(v : ArrayView[Int]) -> Int {
  let mut s = 0
  for i = 0; i < v.length(); i = i + 1 {
    s = s + v[i]
  }
  s
}

fn[K : Hash + Eq, V] p2_count_map_keys(m : Map[K, V]) -> Int {
  m.keys().iter().count()
}

pub fn p2_compat_and_generics() -> (Int, Int, Int, Int, Int, Int, Int) {
  let m : Map[(Int, String), Int] = {}
  m[(1, "a")] = 10
  m[(2, "b")] = 20
  let mlen = m.length()
  let mcnt = p2_count_map_keys(m)

  let last_some = [3, 5, 8].iter().iter().last().unwrap()
  let empty : Array[Int] = []
  let last_none = match empty.iter().iter().last() {
    Some(v) => v
    None => -1
  }

  let sp = Set::from_array([(1, true), (2, false), (1, true)])
  let st = Set::from_array([(1, "x", true), (2, "y", false), (1, "x", true)])
  let xs = [4, 5, 6]
  let vsum = p2_sum_view(xs)
  (mlen, mcnt, last_some, last_none, sp.length(), st.length(), vsum)
}

pub fn p2_multiline_str_idx() -> (String, String) {
  let m : Map[String, String] = {}
  m["raw"] =
    #|line1
    #|line2  
  let n = 2
  m["interp"] =
    $|line1
    $|line\{n}
  (m.get("raw").unwrap(), m.get("interp").unwrap())
}

fn p2_id_view(v : ArrayView[Int]) -> ArrayView[Int] {
  v
}

pub fn p2_live_array_view_and_repr() -> (Int, Int, String) {
  let xs = [7]
  let v = p2_id_view(xs)
  xs[0] = 23
  let seen1 = v[0]
  let levels = Array::makei(4, fn(i) { i * 10 })
  let mut loop_sum = 0
  for l in levels {
    loop_sum = loop_sum + l
  }
  let seen2 = p2_sum_view(levels) + loop_sum
  let opt : Int? = Option::Some(7)
  let r = "\{repr("a\"b")}|\{repr('a')}|\{repr(42)}|\{repr(opt)}|\{repr([1, 2])}"
  (seen1, seen2, r)
}

pub(all) struct P3Builder {
  base : Int
}

pub fn P3Builder::step(
  self : P3Builder,
  place~ : Int,
  near_foot? : Bool = false,
  reused? : Int = 10,
) -> P3Builder {
  let bonus = if near_foot { 100 } else { 0 }
  P3Builder::{ base: self.base + place + bonus + reused }
}

pub fn p3_method_opt_args(place : Int, near_foot? : Bool, reused : Int?) -> Int {
  let b = P3Builder::{ base: 1 }
  let res = b
    .step(
      place~,
      near_foot?,
      reused?=reused,
    )
    .step(
      place~,
      near_foot?,
    )
  res.base
}

pub fn p3_as_pat(f : () -> Int?, g : Int?) -> (Int, Int) {
  let hit_a : Int? = match f() {
    Option::Some(_) as hit => hit
    Option::None => Option::None
  }
  let a = match hit_a {
    Option::Some(v) => v
    Option::None => -1
  }
  let hit_b : Int? = match g {
    Option::Some(x) as hit if x > 5 => hit
    _ => Option::None
  }
  let b = match hit_b {
    Option::Some(v) => v
    Option::None => -2
  }
  (a, b)
}

enum Scope {
  Text
  Box(Int)
}

fn Scope::score(self : Scope) -> Int {
  match self {
    Scope::Text => 11
    Box(n) => n * 2
  }
}

pub fn p3_priv_scope() -> Int {
  let s : Scope = Scope::Text
  let b : Scope = Scope::Box(7)
  s.score() + b.score()
}

struct P3Tie {
  key : Int
  tag : Int
}

impl Eq for P3Tie with equal(self, other) {
  self.key == other.key
}

impl Compare for P3Tie with compare(self, other) {
  self.key.compare(other.key)
}

pub fn p3_cmp_tie() -> (Int, Int) {
  let a : P3Tie = { key: 5, tag: 101 }
  let b : P3Tie = { key: 5, tag: 202 }
  (@cmp.maximum(a, b).tag, @cmp.minimum(a, b).tag)
}

pub fn p3_tuple_hash() -> Bool {
  let h2a = Hash::hash((1, "a"))
  let h2b = Hash::hash((1, "a"))
  let h2c = Hash::hash((2, "a"))
  let h3a = Hash::hash((1, "a", true))
  let h3b = Hash::hash((1, "a", true))
  let h3c = Hash::hash((1, "a", false))
  h2a == h2b && h2a != h2c && h3a == h3b && h3a != h3c
}

pub fn p3_as_pat_typed(opt : Option[Int], res : Result[Int, String], flag : Bool) -> (Int, Int) {
  let o_out : Option[Int] = match opt {
    Option::None as hit => hit
    Option::Some(v) => Option::Some(v + 1)
  }
  let r_out : Result[Int, String] = match res {
    Result::Ok(v) as hit if flag && v > 0 => hit
    Result::Err(e) as hit => hit
    Result::Ok(_) => Result::Err("neg")
  }
  let a = match o_out {
    Option::Some(v) => v
    Option::None => -10
  }
  let b = match r_out {
    Result::Ok(v) => v
    Result::Err(e) => if e == "neg" { -20 } else { -30 }
  }
  (a, b)
}

pub fn p3_str_repeat_neg() -> String {
  "".repeat(-1)
}

enum P3Choice {
  Hit(Array[Int], Int)
  Miss
}

pub fn p3_as_pat_identity() -> (Bool, Bool) {
  let v = P3Choice::Hit([1, 2], 7)
  let id_unguarded = match v {
    P3Choice::Hit(_, _) as whole => physical_equal(v, whole)
    P3Choice::Miss => false
  }
  let id_guarded = match v {
    P3Choice::Hit(_, n) as whole if n == 7 && physical_equal(v, whole) => physical_equal(v, whole)
    _ => false
  }
  (id_unguarded, id_guarded)
}

pub fn p3_iter2_and_rev_iter_ro(xs : Array[Int]) -> (Int, Int, Int, Int, Bool) {
  let mut s_each = 0
  xs.iter2().each(fn(i, x) { s_each = s_each + i * 100 + x })
  let mut s_for2 = 0
  for i, x in xs.iter2() {
    s_for2 = s_for2 + i * 100 + x
  }
  let mut s_rev = 0
  for x in xs.rev_iter() {
    s_rev = s_rev * 100 + x
  }
  let m : Map[String, Int] = { "a": 1, "bb": 2 }
  let mut s_map_each = 0
  m.iter2().each(fn(k, v) { s_map_each = s_map_each + k.length() * 10 + v })
  let has_big = xs.rev_iter().any(fn(v) { v > 25 })
  (s_each, s_for2, s_rev, s_map_each, has_big)
}

fn p3_make_iter(limit : Int) -> Iter[Int] {
  let mut i = 0
  Iter::new(fn() {
    if i < limit {
      let v = i
      i = i + 1
      Option::Some(v * 3)
    } else {
      Option::None
    }
  })
}

pub fn p3_stdlib_compat() -> (Int, Int, String, String, Bool, Bool, Int, Int, Bool) {
  let it_sum = p3_make_iter(4).fold(init=0, fn(acc, x) { acc + x })
  let xs = [10, 20, 30]
  let mut idx_sum = 0
  for p in xs.iter2().to_array() {
    idx_sum = idx_sum + p.0 * 100 + p.1
  }
  let rev_xs = xs.rev_iter().collect()
  let rev_sum = rev_xs[0] * 100 + rev_xs[1] * 10 + rev_xs[2]
  let emoji = "a😀b"
  let s_rev = emoji.rev()
  let s_rep = "xy".repeat(3) + "|" + "xy".repeat(0)
  let ccu_ok = emoji.contains_code_unit(0xD83D) &&
    emoji.contains_code_unit(0xDE00) &&
    emoji.contains_code_unit(97) &&
    !emoji.contains_code_unit(99) &&
    "".is_empty() &&
    !emoji.is_empty()
  let rev_chars = emoji.rev_iter().collect()
  let rev_it_ok = rev_chars.length() == 3 && rev_chars[0] == 'b' && rev_chars[1] == '😀' && rev_chars[2] == 'a'
  let flat = [[1, 2], [], [3, 4]].flatten()
  let flat_sum = flat[0] + flat[1] + flat[2] + flat[3]
  let cmp_code = 'a'.compare('b') * 100 + @cmp.maximum(3, 9) * 10 + @cmp.minimum(4, 2)
  let m1 : Map[String, Int] = { "a": 1, "b": 2 }
  let m2 : Map[String, Int] = { "b": 2, "a": 1 }
  let m_iter2 = m1.iter2().to_array()
  let map_ok = m1 == m2 && m_iter2.length() == 2 && m_iter2[0].0 == "a"
  (it_sum + idx_sum, rev_sum, s_rev, s_rep, ccu_ok, rev_it_ok, flat_sum, cmp_code, map_ok)
}

// C-style `for v = init; ...` always declares a fresh loop-scoped `v` shadowing any outer `v`.
pub fn cfor_nested_same_name(n : Int) -> (Int, Int) {
  let mut total = 0
  let mut outer_iters = 0
  for ai = 0; ai < n; ai = ai + 1 {
    outer_iters = outer_iters + 1
    for ai = 0; ai < 3; ai = ai + 1 {
      if ai == 1 {
        continue
      }
      total = total + ai * 10
    }
    for ai = 0; ai < 10; ai = ai + 1 {
      if ai == 2 {
        break
      }
      total = total + ai
    }
    total = total + ai * 100
  }
  (total, outer_iters)
}

pub fn cfor_shadow_outer_mut() -> (Int, Int) {
  let mut x = 10
  let mut seen = 0
  for x = x + 1; x < 14; x = x + 1 {
    seen = seen * 100 + x
  }
  x = x + 1
  (x, seen)
}

pub fn cfor_shadow_outer_immut() -> (Int, Int) {
  let i = 99
  let mut s = 0
  for i = 0; i < 3; i = i + 1 {
    s = s + i
  }
  (i, s)
}

pub fn cfor_shadow_boxed_capture() -> (Int, Int) {
  let mut x = 1
  fn bump(k : Int) -> Unit {
    if k > 0 {
      x = x + 10
      bump(k - 1)
    }
  }
  let mut acc = 0
  for x = x + 1; x < 5; x = x + 1 {
    acc = acc * 10 + x
    // The recursive local fn still mutates the OUTER boxed `x`, never the loop counter.
    bump(1)
  }
  (x, acc)
}

pub fn lfe_repro(seed : Int) -> (Int, Int) {
  fn go(k : Int) -> Int {
    if k <= 0 {
      seed
    } else {
      go(k - 1)
    }
  }
  let cb : (Int) -> Int = go
  (cb(1), 0)
}

pub fn lfe_survives_is(seed : Int, opt : Int?, seen : Array[Bool]) -> (Int) -> Int {
  fn go(k : Int) -> Int {
    if k <= 0 {
      seed
    } else {
      go(k - 1)
    }
  }
  seen[0] = opt is Some(_)
  go
}

pub fn lfe_defer_is_chain_val_guard(opt : Int?, log : Array[Int]) -> Unit {
  defer log.push(1)
  guard opt is Some(n as bound) && bound > 0 else {
    ()
  }
  defer log.push(2)
  fn go(k : Int) -> Unit {
    if k <= 0 {
      log.push(n)
    } else {
      go(k - 1)
    }
  }
  let cb : (Int) -> Unit = go
  cb(1)
}
'''

MOON_DRIVER_MBT = r'''
// `<path>/oracle_lib.mbt:<span>@<module>` -> `<span>` (the path and module differ between engines).
fn loc_tail(s : String) -> String {
  let parts = s.split("oracle_lib.mbt:").to_array()
  let tail = parts[parts.length() - 1].to_string()
  tail.split("@").to_array()[0].to_string()
}

fn trace(k : String, v : String) -> Unit {
  println("T \{k}=\{v}")
}

fn check(id : String, cond : Bool) -> Unit {
  if cond {
    println("A \{id}")
  } else {
    println("FAILED \{id}")
    abort("assertion failed: \{id}")
  }
}

fn join_ints(xs : Array[Int]) -> String {
  let sb = StringBuilder::new()
  for i = 0; i < xs.length(); i = i + 1 {
    if i > 0 { sb.write_string(",") }
    sb.write_string(xs[i].to_string())
  }
  sb.to_string()
}

fn join_strs(xs : Array[String]) -> String {
  let sb = StringBuilder::new()
  for i = 0; i < xs.length(); i = i + 1 {
    if i > 0 { sb.write_string("|") }
    sb.write_string(xs[i])
  }
  sb.to_string()
}

fn main {
  let args = @env.args()
  let mut kase = ""
  for i = 1; i < args.length(); i = i + 1 {
    if args[i] != "--" {
      kase = args[i]
      break
    }
  }
  if kase == "guard" {
    let g1 = val_guard_demo(false)
    let g2 = val_guard_demo(true)
    let g3 = guard_is_demo(None)
    let g4 = guard_is_demo(Some(5))
    let g5 = div_guard_demo(false)
    let g6 = div_guard_demo(true)
    trace("val_false", g1.to_string())
    trace("val_true", g2.to_string())
    trace("is_none", g3.to_string())
    trace("is_some", g4.to_string())
    trace("div_false", g5.to_string())
    trace("div_true", g6.to_string())
    check("guard.val_false", g1 == 17)
    check("guard.val_true", g2 == 42)
    check("guard.is_none", g3 == 17)
    check("guard.is_some", g4 == 6)
    check("guard.div_false", g5 == 0)
    check("guard.div_true", g6 == 42)
  } else if kase == "init_order" {
    let fv = get_first_val()
    let ilen = get_init_log_len()
    let i0 = get_init_log_0()
    trace("first_val", fv.to_string())
    trace("init_len", ilen.to_string())
    trace("init_0", i0.to_string())
    check("init.first_val", fv == 42)
    check("init.log_len", ilen == 1)
    check("init.log_0", i0 == 42)
  } else if kase == "optional_relay" {
    let res = run_optional_order()
    trace("seq", join_ints(res))
    check("opt.r1", res[0] == 27)
    check("opt.r2", res[1] == 23)
    check("opt.r3", res[2] == 123)
    check("opt.side_count", res[3] == 7)
    check("opt.default_once", res[4] == 10 && res[5] == 100 && res[6] == 20 && res[7] == 3)
  } else if kase == "utf16" {
    let s = "A中😀B"
    let n = utf16_length(s)
    trace("len", n.to_string())
    check("utf16.len", n == 5)
    for i = 0; i < 5; i = i + 1 {
      trace("cu\{i}", utf16_unit_int(s, i).to_string())
    }
    check("utf16.cu0", utf16_unit_int(s, 0) == 65)
    check("utf16.cu1", utf16_unit_int(s, 1) == 20013)
    check("utf16.cu2", utf16_unit_int(s, 2) == 55357)
    check("utf16.cu3", utf16_unit_int(s, 3) == 56832)
    check("utf16.cu4", utf16_unit_int(s, 4) == 66)
    let sl = utf16_slice_str(s, 2, 4)
    trace("slice", sl)
    check("utf16.slice", sl == "😀")
    let sc = utf16_scalar_codes(s)
    trace("scalars", join_ints(sc))
    check("utf16.scalars", sc.length() == 4)
    let c1 = str_cmp("k9", "alpha")
    let c2 = str_cmp("😀", "\u{FF01}\u{FF01}")
    trace("cmp1", c1.to_string())
    trace("cmp2", c2.to_string())
    check("utf16.cmp1", c1 < 0)
    check("utf16.cmp2", c2 < 0)
  } else if kase == "ordered_map" {
    let out = ordered_map_keys_demo()
    trace("entries", join_strs(out))
    check("map.len", out.length() == 10)
    check("map.before_first", out[0] == "zeta=1" && out[1] == "alpha=2" && out[4] == "k9=5")
    check("map.reinsert_end", out[5] == "after:zeta=1" && out[9] == "after:alpha=6")
  } else if kase == "double_fmt" {
    let s1 = fmt_double(1.5e-7)
    let s2 = fmt_double(-0.0)
    let s3 = fmt_double(1.0e20)
    let s4 = fmt_double(0.0 / 0.0)
    let s5 = fmt_double(1.0 / 0.0)
    let s6 = fmt_double(42.0)
    trace("d1", s1)
    trace("d2", s2)
    trace("d3", s3)
    trace("d4", s4)
    trace("d5", s5)
    trace("d6", s6)
    check("dbl.small", s1 == "1.5e-7")
    check("dbl.neg0", s2 == "0")
    check("dbl.big", s3 == "100000000000000000000")
    check("dbl.nan", s4 == "NaN")
    check("dbl.inf", s5 == "Infinity")
    check("dbl.int", s6 == "42")
  } else if kase == "div_nonzero" {
    let a = div_i32(-7, 2)
    let b = mod_i32(-7, 2)
    let c = div_i64(-7L, 2L)
    let d = mod_i64(-7L, 2L)
    let e = div_u32(7U, 2U)
    let f = mod_u32(7U, 2U)
    let g = div_u64(7UL, 2UL)
    let h = mod_u64(7UL, 2UL)
    trace("i32", "\{a},\{b}")
    trace("i64", "\{c},\{d}")
    trace("u32", "\{e},\{f}")
    trace("u64", "\{g},\{h}")
    check("div.i32", a == -3 && b == -1)
    check("div.i64", c == -3L && d == -1L)
    check("div.u32", e == 3U && f == 1U)
    check("div.u64", g == 3UL && h == 1UL)
  } else if kase == "div_i32_const_zero" {
    trace("before", "ok")
    trace("after", div_i32_const0(7).to_string())
  } else if kase == "mod_i32_const_zero" {
    trace("before", "ok")
    trace("after", mod_i32_const0(7).to_string())
  } else if kase == "div_u32_const_zero" {
    trace("before", "ok")
    trace("after", div_u32_const0(7U).to_string())
  } else if kase == "mod_u32_const_zero" {
    trace("before", "ok")
    trace("after", mod_u32_const0(7U).to_string())
  } else if kase == "div_i32_rt_zero" {
    let z = [0][0]
    trace("before", "ok")
    trace("after", div_i32(7, z).to_string())
  } else if kase == "mod_i32_rt_zero" {
    let z = [0][0]
    trace("before", "ok")
    trace("after", mod_i32(7, z).to_string())
  } else if kase == "div_i64_rt_zero" {
    let z = [0L][0]
    trace("before", "ok")
    trace("after", div_i64(7L, z).to_string())
  } else if kase == "mod_i64_rt_zero" {
    let z = [0L][0]
    trace("before", "ok")
    trace("after", mod_i64(7L, z).to_string())
  } else if kase == "div_u32_rt_zero" {
    let z = [0U][0]
    trace("before", "ok")
    trace("after", div_u32(7U, z).to_string())
  } else if kase == "mod_u32_rt_zero" {
    let z = [0U][0]
    trace("before", "ok")
    trace("after", mod_u32(7U, z).to_string())
  } else if kase == "div_u64_rt_zero" {
    let z = [0UL][0]
    trace("before", "ok")
    trace("after", div_u64(7UL, z).to_string())
  } else if kase == "mod_u64_rt_zero" {
    let z = [0UL][0]
    trace("before", "ok")
    trace("after", mod_u64(7UL, z).to_string())
  } else if kase == "cascade_generics" {
    let h = Holder::{ text: "hi", items: [10] }
    let out = cascade_demo(h, 5)
    trace("cascade", join_ints(out))
    check("cas.len", out.length() == 3)
    check("cas.vals", out[0] == 10 && out[1] == 6 && out[2] == 7)
    let sl = array_slice_demo([10, 20, 30, 40], 1, 3)
    trace("arr_slice", join_ints(sl))
    check("slice.vals", sl.length() == 2 && sl[0] == 20 && sl[1] == 30)
    let g = id_val(99)
    let t = match_tri(Tri(7, b=8, c=9))
    let t0 = match_tri(Empty)
    trace("gen_tri", "\{g},\{t},\{t0}")
    check("gen.id", g == 99)
    check("ctor.rest", t == 7)
    let r1 = Rec::{ opt: Some(5), arr: [1, 2] }
    let r2 = Rec::{ opt: Some(5), arr: [1, 2] }
    let r3 = Rec::{ opt: Some(5), arr: [1, 3] }
    let eq12 = r1 == r2
    let eq13 = r1 == r3
    trace("eq", "\{eq12},\{eq13}")
    check("derive.eq", eq12 && !eq13)
  } else if kase == "source_loc" {
    let (a, b) = two_source_locs()
    let has_file_a = a.contains("oracle_lib.mbt:")
    let has_file_b = b.contains("oracle_lib.mbt:")
    let distinct = a != b
    trace("has_file_a", has_file_a.to_string())
    trace("has_file_b", has_file_b.to_string())
    trace("distinct", distinct.to_string())
    check("loc.file_a", has_file_a)
    check("loc.file_b", has_file_b)
    check("loc.distinct", distinct)
  } else if kase == "mul_div_prec" {
    let r1 = mul_div_chain(5, 3, 2)
    let r2 = mul_mod_chain(5, 3, 4)
    let r3 = idx_mul_div([7, 9], 1, 4)
    let r4 = mul_div_i64(5L, 2L)
    let r5 = mod_then_div(23, 10, 2)
    let r6 = div_then_div(24, 3, 2)
    let r7 = div_paren_sub(20, 9, 5)
    let r8 = div_unary_neg(20, 4)
    trace("r", "\{r1},\{r2},\{r3},\{r4},\{r5},\{r6},\{r7},\{r8}")
    check("prec.mul_div", r1 == 7)
    check("prec.mul_mod", r2 == 3)
    check("prec.idx_mul_div", r3 == 4)
    check("prec.i64", r4 == 7L)
    check("prec.mod_div", r5 == 1)
    check("prec.div_div", r6 == 4)
    check("prec.paren_sub", r7 == 5)
    check("prec.unary_neg", r8 == -5)
  } else if kase == "div_neg_zero" {
    let z = [0][0]
    trace("before", "ok")
    trace("after", div_unary_neg(7, z).to_string())
  } else if kase == "interp_probe" {
    let s = interp_probe_demo(15, 2, "A中😀B", 1.5e-7)
    trace("interp", s)
    check("interp.val", s == "r=7 len=5 d=1.5e-7")
    let s2 = interp_probe_demo(9, 4, "😀", -0.0)
    trace("interp2", s2)
    check("interp.val2", s2 == "r=2 len=2 d=0")
  } else if kase == "arrayview_backing" {
    let out = arrayview_backing_demo()
    trace("av", join_ints(out))
    check("av.pre_v0", out[0] == 2)
    check("av.pre_w0", out[1] == 2)
    check("av.post_v0", out[2] == 2)
    check("av.post_a0", out[3] == 3)
    check("av.post_w0", out[4] == 2)
  } else if kase == "init_invoke_closure" {
    let v = get_inv_a()
    trace("inv_a", v.to_string())
    check("init.inv_a", v == 42)
  } else if kase == "div_const_then_rt_zero" {
    let z = [0][0]
    trace("before", "ok")
    trace("after", div_const_then_rt(10, z).to_string())
  } else if kase == "div_len_rt_zero" {
    let z = [0][0]
    trace("before", "ok")
    trace("after", div_len_rt([1, 2, 3], z).to_string())
  } else if kase == "div_byte_zero" {
    trace("before", "ok")
    trace("after", div_byte_const0(b'\x07').to_int().to_string())
  } else if kase == "div_min_neg1" {
    let m = [-2147483648][0]
    trace("before", "ok")
    trace("after", div_i32_neg1(m).to_string())
  } else if kase == "init_wrap_invoke_closure" {
    let v = get_wrap_a()
    trace("wrap_a", v.to_string())
    check("init.wrap_a", v == 42)
  } else if kase == "array_slice_to_owned" {
    let xs = [10, 20, 30, 40]
    let sum = slice_owned_first(xs)
    trace("sum", sum.to_string())
    check("slice_owned.sum", sum == 50)
    check("slice_owned.orig", xs[1] == 20)
  } else if kase == "div_min_neg0x1" {
    let m = [-2147483648][0]
    trace("before", "ok")
    trace("after", div_i32_neg0x1(m).to_string())
  } else if kase == "div_deep_7" {
    let z = [0][0]
    trace("before", "ok")
    trace("after", div_deep_7_fn(12, 1, z).to_string())
  } else if kase == "div_idx_paren" {
    let z = [0][0]
    trace("before", "ok")
    trace("after", div_idx_paren_fn([5], z).to_string())
  } else if kase == "init_iife_helper" {
    let v = get_iife_a()
    trace("iife_a", v.to_string())
    check("init.iife_a", v == 42)
  } else if kase == "utf16_arith_and_idx" {
    let s = "A中😀Bxyz"
    let r1 = str_len_mod3(s)
    let r2 = str_len_div2(s)
    let r3 = str_len_mul3(s)
    let r4 = str_len_mul2_mod3(s)
    let r5 = str_len_div_plus_mod(s, 2)
    let r6 = str_idx_mul2(s, 4)
    let r7 = arr_str_idx_len([s, "中😀"], 1)
    trace("r", "\{r1},\{r2},\{r3},\{r4},\{r5},\{r6},\{r7}")
    check("u16.mod3", r1 == 2)
    check("u16.div2", r2 == 4)
    check("u16.mul3", r3 == 25)
    check("u16.mul2_mod3", r4 == 1)
    check("u16.div_plus_mod", r5 == 6)
    check("u16.idx_mul2", r6 == 132)
    check("u16.arr_idx_len", r7 == 3)
  } else if kase == "div_min_allones_i32" {
    let m = [-2147483648][0]
    trace("before", "ok")
    trace("after", div_allones_i32(m).to_string())
  } else if kase == "div_min_allones_i64" {
    let m = [-9223372036854775807L - 1L][0]
    trace("before", "ok")
    trace("after", div_allones_i64(m).to_string())
  } else if kase == "utf16_lit_struct_interp" {
    let r1 = str_lit_len_mul2()
    let r2 = str_lit_idx_1()
    let r3 = str_paren_lit_len_mul2()
    let r4 = str_struct_field_len("中A")
    let r5 = str_interp_len(7)
    trace("r", "\{r1},\{r2},\{r3},\{r4},\{r5}")
    check("r5.lit_len", r1 == 4)
    check("r5.lit_idx", r2 == 65)
    check("r5.paren_lit", r3 == 4)
    check("r5.struct_field", r4 == 4)
    check("r5.interp_len", r5 == 2)
  } else if kase == "mbt_compat_chain_len" {
    let a = filter_chain_len([1, 2, 3, 4])
    let b = map_str_chain_len(["A中😀", "xy"])
    let c = slice_owned_str_len("中A😀")
    trace("r", "\{a},\{b},\{c}")
    check("r6.filter_len", a == 3)
    check("r6.map_len", b == 2)
    check("r6.slice_str_len", c == 2)
  } else if kase == "const_upper_idx_and_generic" {
    let a = cap_idx_1()
    let b = cap_in_box()
    let c = match id_arr([10, 20, 30]) {
      Some(v) => v.length()
      None => 0
    }
    trace("r", "\{a},\{b},\{c}")
    check("r6.cap_idx", a == 65)
    check("r6.cap_box", b == 65)
    check("r6.id_arr", c == 3)
  } else if kase == "cross_pkg_cap_noshadow" {
    let a = noshadow_acme_cap_idx()
    let b = noshadow_wrap_roundtrip(42)
    trace("r", "\{a},\{b}")
    check("r7.noshadow_cap", a == 65)
    check("r7.noshadow_wrap", b == 42)
  } else if kase == "cross_pkg_cap_shadow" {
    let a = @shadow.shadow_acme_cap_idx()
    let b = @shadow.shadow_cap_box()
    let c = @shadow.shadow_wrap_roundtrip(42)
    trace("r", "\{a},\{b},\{c}")
    check("r7.shadow_cap", a == 65)
    check("r7.shadow_box", b == 65)
    check("r7.shadow_wrap", c == 42)
  } else if kase == "cross_pkg_no_apimap_box" {
    let a = @nomap.box_const_idx()
    let b = @nomap.box_lit_idx()
    let c = @nomap.holder_roundtrip(99)
    trace("r", "\{a},\{b},\{c}")
    check("r8.box_const_idx", a == 65)
    check("r8.box_lit_idx", b == 65)
    check("r8.holder_wrap", c == 99)
  } else if kase == "m12_val_probes" {
    let (s1, s2) = @m12.m12_sval_pair()
    let ch = @m12.m12_chained_val()
    let (calls, tv) = @m12.m12_compound_single_eval()
    let (nr, is_blue) = @m12.m12_nested_rhs_and_color()
    trace("r", "\{s1},\{s2},\{ch},\{calls},\{tv},\{nr},\{is_blue}")
    check("m12.sval_3", s1 == 3)
    check("m12.sval_8", s2 == 8)
    check("m12.chained_val", ch == 15)
    check("m12.compound_calls_1", calls == 1)
    check("m12.compound_val_17", tv == 17)
    check("m12.nested_and_blue", nr == 42 && is_blue)
  } else if kase == "m12_recursive_local_fn" {
    let (r1, r2) = @m12.m12_escaping_rec()
    let (sh, ev, od) = @m12.m12_sibling_shadow_and_mutual()
    let mut ping = 0
    let co = @m12.m12_closure_opt_and_is(Some(fn() { ping = ping + 1 }), fn() { Some(7L) })
    trace("r", "\{r1},\{r2},\{sh},\{ev},\{od},\{co},\{ping}")
    check("m12.esc_14", r1 == 14)
    check("m12.esc_16", r2 == 16)
    check("m12.sibling_shadow", sh == 36)
    check("m12.mutual_rec", ev && od)
    check("m12.closure_opt_is", co == 17 && ping == 1)
  } else if kase == "m12_per_site_enum" {
    let (a, b, c1, c2) = @m12.m12_per_site_enum_demo()
    trace("r", "\{a},\{b},\{c1},\{c2}")
    check("m12.local_some_false", !a)
    check("m12.opt_some_true", b)
    check("m12.dual_e1_11", c1 == 11)
    check("m12.dual_e2_21", c2 == 21)
  } else if kase == "m12_pipe_loops_compat" {
    let (p1, p2, p3, tr) = @m12.m12_pipe_and_arrow_demo()
    let lm = @m12.m12_live_map_update()
    let (ms, sc) = @m12.m12_map_and_str_control_flow()
    let (rf, lo, idx, has, dig, built, lex) = @m12.m12_compat_helpers_demo()
    trace("r", "\{p1},\{p2},\{p3},\{tr},\{lm},\{ms},\{sc},\{rf},\{lo},\{idx},\{has},\{dig},\{built},\{lex}")
    check("m12.pipe_25", p1 == 25)
    check("m12.pipe_ignore_7", p2 == 7)
    check("m12.pipe_order_213", p3 == 213)
    check("m12.pipe_trace_123", tr == 123)
    check("m12.live_map_13", lm == 13)
    check("m12.map_ctrl_4", ms == 4)
    check("m12.str_ctrl_2", sc == 2)
    check("m12.rev_find_3", rf == 3)
    check("m12.arr_search_contains", idx == 1 && has)
    check("m12.char_and_from_arr", dig && lo == "hello world" && built == "A😀B" && lex)
  } else if kase == "q2_semantics_p0" {
    let (a1, a2, a3) = @m12.q2_anon_struct_and_boxval()
    let (t1, t2, t3, t4, t5) = @m12.q2_type_ascriptions()
    let p1 = @m12.q2_ctor_struct_pat(@m12.TreeRec::Leaf(@m12.NodeRec::{ ok: true, tag: 1, x: Some(3), y: Some(4) }))
    let p2 = @m12.q2_ctor_struct_pat(@m12.TreeRec::Leaf(@m12.NodeRec::{ ok: true, tag: 1, x: Some(-2), y: Some(4) }))
    let p3 = @m12.q2_ctor_struct_pat(@m12.TreeRec::Leaf(@m12.NodeRec::{ ok: false, tag: 7, x: Some(3), y: Some(4) }))
    let p4 = @m12.q2_ctor_struct_pat(@m12.TreeRec::Leaf(@m12.NodeRec::{ ok: false, tag: 1, x: None, y: None }))
    let (l1, l2) = @m12.q2_local_fn_order_and_shadow()
    let (pp1, pp2) = @m12.q2_pipe_collision_and_named()
    let (sd1, sd2, sd3) = @m12.q2_sameline_div_cascade_and_brace(-7, 2, 7.0, 2.0, -23)
    let (sf1, cl1, sp1) = @m12.q2_shadowed_fail_and_crossline_paren()
    trace("r", "\{a1},\{a2},\{a3},\{t1},\{t2},\{t3},\{t4},\{t5},\{p1},\{p2},\{p3},\{p4},\{l1},\{l2},\{pp1},\{pp2},\{sd1},\{sd2},\{sd3},\{sf1},\{cl1},\{sp1}")
    check("q2.anon_struct", a1 == 13 && a2 == 25)
    check("q2.boxval_3", a3 == 3)
    check("q2.ascribe_i64_dbl", t1 == 3000000000L && t2 == 3.5 && t3 == -3L && t4 == 1.5 && t5)
    check("q2.ctor_pat_dual", p1 == 34)
    check("q2.ctor_pat_fallthrough", p2 == 98)
    check("q2.ctor_pat_guard_and_tag", p3 == 700 && p4 == 111)
    check("q2.local_fn_order", l1 == 1015)
    check("q2.local_fn_shadow", l2 == 17)
    check("q2.pipe_collision_named", pp1 == 25 && pp2 == 17)
    check("q2.sameline_div_cascade_brace", sd1 == 0 && sd2 == "-3" && sd3 == 2)
    check("q2.shadowed_fail", sf1 == "ok:x")
    check("q2.crossline_paren_recv", cl1 == "3.5")
    check("q2.str_lit_probe_32", sp1 == 32)
  } else if kase == "q2_mechanical_compat" {
    let (nt1, nt2) = @m12.q2_trailing_tuple_newline(9)
    let tf1 = @m12.q2_tuple_opt_fn(Some((3.0, fn(v) { v * 2.0 })))
    let tf2 = @m12.q2_tuple_opt_fn(None)
    let fm0 = @m12.q2_fixed_arr_match([])
    let fm1 = @m12.q2_fixed_arr_match([7])
    let fm2 = @m12.q2_fixed_arr_match([5, 9])
    let fm3 = @m12.q2_fixed_arr_match([1, 2, 3])
    let (mv, nan_ok, ln, g, mid_s, emp) = @m12.q2_double_and_collections()
    trace("r", "\{nt1},\{nt2},\{tf1},\{tf2},\{fm0},\{fm1},\{fm2},\{fm3},\{mv},\{nan_ok},\{ln},\{g},\{mid_s},\{emp}")
    check("q2.trailing_tuple", nt1 == 10 && nt2 == 20)
    check("q2.tuple_opt_fn", tf1 == 6.0 && tf2 == 0.0)
    check("q2.arr_pat_0", fm0 == 0)
    check("q2.arr_pat_1", fm1 == 70)
    check("q2.arr_pat_2_3", fm2 == 105 && fm3 == -1)
    check("q2.dbl_zero_hash", mv == 22)
    check("q2.dbl_nan_cmp", nan_ok)
    check("q2.int_lnot", ln == -1)
    check("q2.unsafe_get_set", g == 25)
    check("q2.self_arr_slice_trunc", mid_s == 55 && emp == 2)
  } else if kase == "transpile_core" {
    let (ts1, ts2, ts3) = @m12.m2_tuple_struct_roundtrip(7, "hi")
    let (ma, mb) = @m12.m2_map_index_set()
    let (b1, b2, b3, inf_ok) = @m12.m2_hex_floats()
    let rv = @m12.m2_ref_default_check()
    trace("m2", "\{ts1},\{ts2},\{ts3},\{ma},\{mb},\{b1},\{b2},\{b3},\{inf_ok},\{rv}")
    check("m2.tuple_struct_idx", ts1 == 14 && ts2 == "hi" && ts3 == 2)
    check("m2.map_idx_set", ma == 35 && mb == 20)
    check("m2.hex_1p1023", b1 == 9214364837600034816L)
    check("m2.hex_1fp_1022", b2 == 8725724278030336L)
    check("m2.hex_1p_54", b3 == 4363988038922010624L)
    check("m2.double_is_inf", inf_ok)
    check("m2.ref_default", rv == 42)
  } else if kase == "transpile_round2" {
    let (tm1, tm2, tm3) = @m12.m2_r2_tuple_match()
    let (d_big, i64_big, d_if) = @m12.m2_r2_large_int_coerce(false)
    let eq_h = @m12.m2_r2_eq_hygiene()
    let se = @m12.m2_r2_side_effects()
    let (ag1, ag2, ag3) = @m12.m2_r2_tuple_arr_guard()
    let (ifld, isnp) = @m12.m2_r2_iter_fold_and_snap()
    let (la1, lc1, la2, lc2, lz, lzf, lzg) = @m12.m2_r2_lazy_iter()
    let sh = @m12.m2_r2_show_early_return()
    let (aeq, tup, lit) = @m12.m2_r2_arr_add_eq_and_tuple()
    trace("r2", "\{tm1},\{tm2},\{tm3},\{d_big},\{i64_big},\{d_if},\{eq_h},\{se},\{ag1}:\{ag2}:\{ag3},\{ifld}:\{isnp},\{la1}:\{lc1},\{la2}:\{lc2},\{lz}:\{lzf}:\{lzg},\{sh},\{aeq},\{tup},\{lit}")
    check("r2.tuple_match", tm1 == 7 && tm2 == 8 && tm3 == 9 && ag1 == 1 && ag2 == 7 && ag3 == 9)
    check("r2.large_int_double", d_big == 4294967296.0 && d_if == 4.0)
    check("r2.large_int_i64", i64_big == 4294967296L)
    check("r2.eq_hygiene", !eq_h)
    check("r2.side_effects", se == 111)
    check("r2.lazy_iter", la1 && lc1 == 2 && !la2 && lc2 == 3 && lz && lzf == 2 && lzg == 2 && ifld == 12 && isnp == 2)
    check("r2.show_return", sh == "early:normal")
    check("r2.arr_add_eq_tuple", aeq && tup == 20 && lit == ".0")
  } else if kase == "transpile_mid_tier" {
    let (sc, ss, ssum) = @m12.m2b_postfix_slice_single_eval()
    let (ar1, ar2, ar3) = @m12.m2b_array_rest_pat(true)
    let (bs1, bs2) = @m12.m2b_bytes_for_loop()
    let (js, jn, ji, ju) = @m12.m2b_json_and_catch()
    let (sb_ok, w01, mk) = @m12.m2b_expected_auto_and_stage_b()
    let (vc, vf, vn) = @m12.m2b_val_contexts_and_noraise(3.5)
    let hk = @m12.m2b_hash_consistency()
    let (p1r, p1o, p1nf, p1max, p1sub, p1u) = @m12.m2b_p1_json_repr_and_double()
    let (g1, g1a, g2, g2a, g3, g3a, g4, g4a, g5) = @m12.m2b_p0_2_guard_array_mutation()
    let (p1vs, p1mv0, p1mv1, p1gj, p1hs, p1he, p1hk) = @m12.m2b_p1_views_map_and_hash()
    trace("m2b", "\{sc},\{ss},\{ssum},\{ar1}:\{ar2}:\{ar3},\{bs1}:\{bs2},\{js},\{jn},\{ji},\{ju},\{sb_ok}:\{w01}:\{mk},\{vc}:\{vf}:\{vn},\{hk},\{p1r}:\{p1o}:\{p1nf}:\{p1max}:\{p1sub}:\{p1u},\{g1}:\{g1a}:\{g2}:\{g2a}:\{g3}:\{g3a}:\{g4}:\{g4a}:\{g5},\{p1vs},\{p1mv0}:\{p1mv1}:\{p1gj}:\{p1hs}:\{p1he}:\{p1hk}")
    check("m2b.slice_single_eval", sc == 1 && ss == "bcdef" && ssum == 50)
    check("m2b.array_rest_pat", ar1 == 78 && ar2 == 99 && ar3 == 510)
    check("m2b.bytes_for_loop", bs1 == 65 + 67 + 68 && bs2 == 65 + 166)
    check("m2b.json_parse_stringify", js == "\"fallback\"" && jn == 42)
    check("m2b.catch_int_utf8", ji == 116 && ju)
    check("m2b.expected_auto_stage_b", sb_ok && w01 == 22 && mk == 1)
    check("m2b.val_nested_none", vc)
    check("m2b.val_match_neg", vf == 42 && vn == -7.0)
    check("m2b.derive_debug_hash", hk)
    check("m2b.p1_json_repr_double", p1r == "9007199254740993" && p1o == "1e500" && p1nf == "\"NaN\"|\"Infinity\"" && p1max == 9218868437227405311L && p1sub == 1L && p1u)
    check("m2b.p0_2_guard_arr_mut", g1 == 1 && g1a == 9 && g2 == 9 && g2a == 9 && g3 == 9 && g3a == 9 && g4 == 1 && g4a == 9 && g5 == 7)
    check("m2b.p1_4_str_views", p1vs == "box.view():bc|b|bc|abc|")
    check("m2b.p1_5_multiline_map_rhs", p1mv0 == 7 && p1mv1 == 7 && p1gj == 17)
    check("m2b.p1_6_hash_call", p1hk)
  } else if kase == "transpile_upper_tier" {
    let (rv, bv, vc, vm) = @m12.ut_val_and_compound()
    let (bl, ss, sb) = @m12.ut_slices_and_sb()
    let ac = @m12.ut_array_add_chain()
    let (js, jeq, jneg0, jhex) = @m12.ut_json_literals()
    let (fg_r, fg_a0) = @m12.ut_fixed_arr_guard_mut()
    let (sis, tsl, thas, xsl, ysum) = @m12.ut_set_and_arr_helpers()
    let (lv1, lv2) = @m12.ut_labeled_enum(3, 4)
    let (ms, mstr, meq, elen, mok) = @m12.ut_misc_syntax()
    trace("ut", "\{rv}:\{bv}:\{vc}:\{vm},\{bl}:\{ss}:\{sb},\{ac.length()}:\{ac[0]}:\{ac[4]},\{js}:\{jeq}:\{jneg0}:\{jhex},\{fg_r}:\{fg_a0},\{sis}:\{tsl}:\{thas}:\{xsl}:\{ysum},\{lv1}:\{lv2},\{ms}:\{mstr}:\{meq}:\{elen}:\{mok}")
    check("ut.val_compound", rv == 15 && bv == 27 && vc == 1 && vm == 30)
    check("ut.slices_sb", bl == 2 && ss == "yz" && sb == "ok:yz")
    check("ut.arr_add_chain", ac.length() == 5 && ac[0] == 1 && ac[4] == 5)
    check("ut.json_eq", jeq)
    check("ut.json_neg0_sign", jneg0)
    check("ut.json_hex_float", jhex)
    check("ut.fixed_arr_guard_mut", fg_r == 1 && fg_a0 == 9)
    check("ut.set_iter_mut", sis == 124 && tsl == 1 && thas)
    check("ut.arr_retain_filter_map", xsl == 3 && ysum == 80)
    check("ut.labeled_enum", lv1 == 308 && lv2 == 4)
    check("ut.surrogate_len", elen == 2)
    check("ut.misc_syntax", ms == 10 + 7 + 9 + 12 && meq && mok)
    let (jh1, jh2, jh3, jh4) = @m12.ut_json_hex_and_extremes()
    let (kc1, kc2) = @m12.ut_kw_collision_demo()
    let (ta1, ta2, sc1) = @m12.ut_tup_arr_and_set_ctor()
    trace("ut10", "\{jh1}:\{jh2}:\{jh3}:\{jh4},\{kc1}:\{kc2},\{ta1}:\{ta2}:\{sc1}")
    check("ut.p0_2_json_hex_extremes", jh1 && jh2 && jh3 && jh4)
    check("ut.p1_2_kw_collision", kc1 == 19 && kc2 == 19)
    check("ut.p1_3_tup_arr_pat", ta1 == 2 && ta2 == 12)
    check("ut.p1_4_set_ctor", sc1 == 2)
    let (va, vb, va2, vb2, vs) = @m12.ut_r3_val_mut_and_shadow()
    let (so1, so2, sp1, sp2) = @m12.ut_r3_refutable_struct_pat()
    let fls = @m12.ut_r3_f_let_shadow(val=1, val_=2)
    let fms = @m12.ut_r3_f_match_shadow(val=1, val_=2)
    let gs = @m12.ut_r3_g_shadow(2)
    let (kpt, kpa, kps) = @m12.ut_r3_kw_patterns()
    let (ni1, ni2) = @m12.ut_r4_nested_index_val()
    let (nk1, nk2, nk3, nk4) = @m12.ut_r4_nested_kw_params(val=8, val_=9)
    trace("utr3", "\{va}:\{vb}:\{va2}:\{vb2}:\{vs},\{so1}:\{so2}:\{sp1}:\{sp2},\{fls}:\{fms}:\{gs},\{kpt}:\{kpa}:\{kps},\{ni1}:\{ni2},\{nk1}:\{nk2}:\{nk3}:\{nk4}")
    check("ut.r3_val_mut_compound", va == 11 && vb == 7)
    check("ut.r3_val_mut_assign", va2 == 10 && vb2 == 7)
    check("ut.r3_global_ref_shadow", vs == 42)
    check("ut.r3_struct_pat_opt", so1 == 5 && so2 == -1)
    check("ut.r3_struct_pat_pair", sp1 == 7 && sp2 == -1)
    check("ut.r3_kw_shadow", fls == 101 && fms == 79 && gs == 101)
    check("ut.r3_kw_pat_tup", kpt == 19)
    check("ut.r3_kw_pat_arr_struct", kpa == 19 && kps == 19)
    check("ut.r4_nested_index_val_shadow", ni1 == 1)
    check("ut.r4_call_chain_index_val", ni2 == 1)
    check("ut.r4_closure_kw_param", nk1 == 19)
    check("ut.r4_arrow_kw_param", nk2 == 19)
    check("ut.r4_local_fn_kw_param", nk3 == 19)
    check("ut.r4_outer_kw_preserved", nk4 == 89)
    let r5v = @m12.ut_r5_call_tuple_val()
    let (rp1, rp2, rp3) = @m12.ut_r5_p1_1_retain_positive()
    let (fp1, fp2, fp3) = @m12.ut_r5_p1_1_fm_positive()
    let r5h = @m12.ut_r5_p1_2_custom_holder_retain()
    trace("utr5", "\{r5v},\{rp1}:\{rp2}:\{rp3},\{fp1}:\{fp2}:\{fp3},\{r5h}")
    check("ut.r5_call_tuple_val", r5v == 1)
    check("ut.r5_p1_1_retain_positive", rp1 == 123 && rp2 == 123 && rp3 == 123)
    check("ut.r5_p1_1_fm_positive", fp1 == 123 && fp2 == 123 && fp3 == 123)
    check("ut.r5_p1_2_custom_holder_retain", r5h == 9)
  } else if kase == "wave_m2_d1" {
    let (rp, rm, n1, n2, n3, n4) = @m12.d1_op_coexist_and_neg()
    let (p1, p2, p3, p4, p5, ord) = @m12.d1_op_prec_and_order()
    let (nan_ok, b_ok, fu_s, ru_s, bn, bz, bf, bf0, bf3) = @m12.d1_float_and_bytes_compat()
    let (sa, sn, d6, mx, dna, rl) = @m12.d1_op_astra_and_redteam_regressions()
    let (rb, rcnt, rnb, rif, rmat) = @m12.d1_op_neg_block_if_match()
    trace("d1_ops", "\{rp}:\{rm}:\{n1}:\{n2}:\{n3}:\{n4},\{p1}:\{p2}:\{p3}:\{p4}:\{p5}:\{ord},\{sa}:\{sn}:\{d6}:\{mx}:\{dna}:\{rl},\{rb}:\{rcnt}:\{rnb}:\{rif}:\{rmat}")
    trace("d1_compat", "\{nan_ok}:\{b_ok},\{fu_s},\{ru_s},\{bn}:\{bz}:\{bf}:\{bf0}:\{bf3}")
    check("d1.op_coexist", rp == 10 && rm == 4)
    check("d1.op_neg", n1 == -7 && n2 == -4 && n3 == -9 && n4 == -10)
    check("d1.op_prec", p1 == 11 && p2 == 16 && p3 == 14 && p4 == 5 && p5 == 7)
    check("d1.op_eval_order", ord == 123)
    check("d1.float_is_nan", nan_ok)
    check("d1.float_uint_bits", fu_s.length() > 0 && ru_s.length() > 0)
    check("d1.bytes_make", bn == 0 && bz == 0 && bf == 4 && b_ok && bf0 == 171 && bf3 == 171)
    check("d1.op_local_shadow", sa == 10 && sn == -7)
    check("d1.op_neg_deep_and_mixed", d6 == 67 && mx == -17)
    check("d1.op_neg_nested_binop", dna == 10)
    check("d1.op_rhs_struct_lit", rl == 9)
    check("d1.op_neg_block_once", rb == 17 && rcnt == 1 && rnb == 27)
    check("d1.op_neg_if_match", rif == 17 && rmat == 17)
  } else if kase == "interp_index_compat" {
    let im : Map[String, String] = { "k": "ok" }
    let s_interp = @m12.p2_interp_methods("  hi\n\t ", im)
    let (g2, m77) = @m12.p2_alias_and_multiline_idx()
    let j = @m12.p2_json_index_key()
    let j_ok = match j {
      Object(obj) =>
        match obj.get("flag") {
          Some(True) => true
          _ => false
        }
      _ => false
    }
    @m12.p2_println_trailing_comma("ok")
    let (t1, t2) = @m12.p2_irrefutable_tuple(Some((1, 10, 2, 20, 3)), @m12.P2Holder::{ tup: (0, 4, 0, 7, 0) })
    let (blen, b0, b1, b3) = @m12.p2_bytes_from_array_ints()
    let (mlen, mcnt, lsome, lnone, splen, stlen, vsum) = @m12.p2_compat_and_generics()
    let (live1, live2, repr_s) = @m12.p2_live_array_view_and_repr()
    let (ml_raw, ml_interp) = @m12.p2_multiline_str_idx()
    trace("p2", "\{s_interp};\{g2},\{m77};\{j_ok};\{t1},\{t2};\{blen}:\{b0}:\{b1}:\{b3};\{mlen}:\{mcnt}:\{lsome}:\{lnone}:\{splen}:\{stlen}:\{vsum};\{live1}:\{live2}:\{repr_s};\{ml_raw.length()}:\{ml_interp.length()}")
    check("p2.interp_methods", s_interp == "t=\"hi\"|v=yes")
    check("p2.alias_op_set_get", g2 == 99)
    check("p2.multiline_idx_assign", m77 == 77)
    check("p2.json_index_key", j_ok)
    check("p2.irrefutable_tuple_opt", t1 == 30)
    check("p2.irrefutable_tuple_struct", t2 == 47)
    check("p2.bytes_from_array", blen == 4 && b0 == 27 && b1 == 91 && b3 == 255)
    check("p2.ordered_map_length", mlen == 2)
    check("p2.generic_map_tuple_keys", mcnt == 2)
    check("p2.iter_iter_last", lsome == 8 && lnone == -1)
    check("p2.tuple_set_from_array", splen == 2 && stlen == 2)
    check("p2.array_to_view_arg", vsum == 15)
    check("p2.live_array_view_shared", live1 == 23 && live2 == 120)
    check("p2.repr_interp", repr_s.length() > 0)
    check("p2.multiline_raw_idx", ml_raw == "line1\nline2  ")
    check("p2.multiline_interp_idx", ml_interp == "line1\nline2")
  } else if kase == "method_args_ctor_compat" {
    let m1 = @m12.p3_method_opt_args(5, near_foot=true, Option::Some(20))
    let m2 = @m12.p3_method_opt_args(5, Option::None)
    let (as1, as2) = @m12.p3_as_pat(fn() { Option::Some(42) }, Option::Some(9))
    let (as3, as4) = @m12.p3_as_pat(fn() { Option::None }, Option::Some(3))
    let sc = @m12.p3_priv_scope()
    let (s1, s2, srev, srep, ccu, revit, fsum, ccode, mok) = @m12.p3_stdlib_compat()
    let (tie_max, tie_min) = @m12.p3_cmp_tie()
    let th_ok = @m12.p3_tuple_hash()
    let (ta1, tb1) = @m12.p3_as_pat_typed(Option::None, Result::Ok(7), true)
    let (ta2, tb2) = @m12.p3_as_pat_typed(Option::Some(4), Result::Err("bad"), false)
    let (id1, id2) = @m12.p3_as_pat_identity()
    let (ie, if2, irev, im, iany) = @m12.p3_iter2_and_rev_iter_ro([10, 20, 30])
    trace("p3", "\{m1}:\{m2};\{as1},\{as2},\{as3},\{as4};\{sc};\{s1}:\{s2}:\{srev}:\{srep}:\{ccu}:\{revit}:\{fsum}:\{ccode}:\{mok};\{tie_max}:\{tie_min}:\{th_ok}:\{ta1},\{tb1},\{ta2},\{tb2};\{id1}:\{id2};\{ie}:\{if2}:\{irev}:\{im}:\{iany}")
    check("p3.method_opt_args_some", m1 == 241)
    check("p3.method_opt_args_none", m2 == 31)
    check("p3.as_pat_hit", as1 == 42 && as2 == 9)
    check("p3.as_pat_miss", as3 == -1 && as4 == -2)
    check("p3.priv_scope", sc == 25)
    check("p3.iter_and_iter2", s1 == 378 && s2 == 3210)
    check("p3.str_rev_and_repeat", srev == "b😀a" && srep == "xyxyxy|")
    check("p3.str_ccu_and_empty", ccu)
    check("p3.str_rev_iter", revit)
    check("p3.flatten_and_cmp", fsum == 10 && ccode == -8)
    check("p3.map_eq_and_iter2", mok)
    check("p3.cmp_tie_break", tie_max == 202 && tie_min == 101)
    check("p3.tuple_hash", th_ok)
    check("p3.as_pat_typed_none_ok_err", ta1 == -10 && tb1 == 7 && ta2 == 5 && tb2 == -30)
    check("p3.as_pat_identity", id1 && id2)
    check("p3.iter2_each_and_for", ie == 360 && if2 == 360 && im == 33)
    check("p3.rev_iter_for_and_any", irev == 302010 && iany)
  } else if kase == "str_repeat_neg_abort" {
    trace("str_repeat_neg", "before")
    let _ = @m12.p3_str_repeat_neg()
  } else if kase == "cfor_let_mut_shadowing" {
    let (nt, no) = @m12.cfor_nested_same_name(5)
    let (mx, ms) = @m12.cfor_shadow_outer_mut()
    let (ii, isum) = @m12.cfor_shadow_outer_immut()
    let (bx, ba) = @m12.cfor_shadow_boxed_capture()
    trace("cfor", "\{nt}:\{no},\{mx}:\{ms},\{ii}:\{isum},\{bx}:\{ba}")
    check("cfor.nested_same_name", nt == 1105 && no == 5)
    check("cfor.shadow_outer_mut", mx == 11 && ms == 111213)
    check("cfor.shadow_outer_immut", ii == 99 && isum == 3)
    check("cfor.shadow_boxed_capture", bx == 31 && ba == 234)
  } else if kase == "local_fn_escape_block_end" {
    let (r1, r2) = @m12.lfe_repro(99)
    let seen = [false]
    let cb = @m12.lfe_survives_is(7, Some(1), seen)
    let sv = cb(2)
    let log_some : Array[Int] = []
    @m12.lfe_defer_is_chain_val_guard(Some(3), log_some)
    let log_none : Array[Int] = []
    @m12.lfe_defer_is_chain_val_guard(None, log_none)
    trace("lfe", "\{r1}:\{r2},\{seen[0]}:\{sv},\{log_some.length()}:\{log_some[0]}:\{log_some[1]}:\{log_some[2]},\{log_none.length()}:\{log_none[0]}")
    check("lfe.newline_tuple", r1 == 99 && r2 == 0)
    check("lfe.survives_is", seen[0] && sv == 7)
    check("lfe.defer_val_guard_some", log_some.length() == 3 && log_some[0] == 3 && log_some[1] == 2 && log_some[2] == 1)
    check("lfe.defer_val_guard_none", log_none.length() == 1 && log_none[0] == 1)
  } else if kase == "semantic_align" {
    let spans : Array[String] = []
    for l in loc_span_samples() {
      spans.push(loc_tail(l))
    }
    trace("loc", join_strs(spans))
    let sorted = sorted_strs()
    trace("sorted", join_strs(sorted))
    let js = json_obj_is_samples()
    trace("json", join_strs(js))
    check("align.loc", spans.length() == 6 && spans[0] != spans[1] && spans[2] != spans[3])
    check("align.sort", sorted[0] == "" && sorted[1] == "Z" && sorted[8] == "alpha" && sorted[9] == "e" && sorted[11] == "ccc")
    check("align.json", join_strs(js) == "true|false|true|true|false|false|true|bind s|map 5|false|true|true|false")
  } else {
    abort("unknown case: \{kase}")
  }
}
'''

PION_DRIVER_PION = r'''
import "mbt_compat" as mbt_compat
import "shadow" as shadow
import "nomap" as nomap
import "m12" as m12

fn trace(w : World, k : String, v : String) -> Unit {
  io_println(w, "T " + k + "=" + v)
}

// `<path>/oracle_lib.mbt:<span>@<module>` -> `<span>` (the path and module differ between engines).
fn loc_tail(s : String) -> String {
  let i = s.index_of("oracle_lib.mbt:")
  let tail = s.slice(i + 15, s.length())
  let j = tail.index_of("@")
  if j >= 0 { tail.slice(0, j) } else { tail }
}

fn check(w : World, id : String, cond : Bool) -> Unit {
  if cond {
    io_println(w, "A " + id)
  } else {
    io_println(w, "FAILED " + id)
    panic("assertion failed: " + id)
  }
}

fn join_ints(xs : Array[Int]) -> String {
  let sb = StringBuilder()
  let mut i = 0
  while i < xs.length() {
    if i > 0 { sb.write_string(",") }
    sb.write_string(xs[i].to_string())
    i = i + 1
  }
  sb.to_string()
}

fn join_strs(xs : Array[String]) -> String {
  let sb = StringBuilder()
  let mut i = 0
  while i < xs.length() {
    if i > 0 { sb.write_string("|") }
    sb.write_string(xs[i])
    i = i + 1
  }
  sb.to_string()
}

pub fn main(w : World) -> Int {
  let args = world_args(w)
  let mut kase = ""
  let mut i = 1
  while i < args.length() {
    if args[i] != "--" {
      kase = args[i]
      break
    }
    i = i + 1
  }
  if kase == "guard" {
    let g1 = val_guard_demo(false)
    let g2 = val_guard_demo(true)
    let g3 = guard_is_demo(None)
    let g4 = guard_is_demo(Some(5))
    let g5 = div_guard_demo(false)
    let g6 = div_guard_demo(true)
    trace(w, "val_false", g1.to_string())
    trace(w, "val_true", g2.to_string())
    trace(w, "is_none", g3.to_string())
    trace(w, "is_some", g4.to_string())
    trace(w, "div_false", g5.to_string())
    trace(w, "div_true", g6.to_string())
    check(w, "guard.val_false", g1 == 17)
    check(w, "guard.val_true", g2 == 42)
    check(w, "guard.is_none", g3 == 17)
    check(w, "guard.is_some", g4 == 6)
    check(w, "guard.div_false", g5 == 0)
    check(w, "guard.div_true", g6 == 42)
  } else if kase == "init_order" {
    let fv = get_first_val()
    let ilen = get_init_log_len()
    let i0 = get_init_log_0()
    trace(w, "first_val", fv.to_string())
    trace(w, "init_len", ilen.to_string())
    trace(w, "init_0", i0.to_string())
    check(w, "init.first_val", fv == 42)
    check(w, "init.log_len", ilen == 1)
    check(w, "init.log_0", i0 == 42)
  } else if kase == "optional_relay" {
    let res = run_optional_order()
    trace(w, "seq", join_ints(res))
    check(w, "opt.r1", res[0] == 27)
    check(w, "opt.r2", res[1] == 23)
    check(w, "opt.r3", res[2] == 123)
    check(w, "opt.side_count", res[3] == 7)
    check(w, "opt.default_once", res[4] == 10 && res[5] == 100 && res[6] == 20 && res[7] == 3)
  } else if kase == "utf16" {
    let s = "A中😀B"
    let n = utf16_length(s)
    trace(w, "len", n.to_string())
    check(w, "utf16.len", n == 5)
    let mut k = 0
    while k < 5 {
      trace(w, "cu" + k.to_string(), utf16_unit_int(s, k).to_string())
      k = k + 1
    }
    check(w, "utf16.cu0", utf16_unit_int(s, 0) == 65)
    check(w, "utf16.cu1", utf16_unit_int(s, 1) == 20013)
    check(w, "utf16.cu2", utf16_unit_int(s, 2) == 55357)
    check(w, "utf16.cu3", utf16_unit_int(s, 3) == 56832)
    check(w, "utf16.cu4", utf16_unit_int(s, 4) == 66)
    let sl = utf16_slice_str(s, 2, 4)
    trace(w, "slice", sl)
    check(w, "utf16.slice", sl == "😀")
    let sc = utf16_scalar_codes(s)
    trace(w, "scalars", join_ints(sc))
    check(w, "utf16.scalars", sc.length() == 4)
    let c1 = str_cmp("k9", "alpha")
    let c2 = str_cmp("😀", "\u{FF01}\u{FF01}")
    trace(w, "cmp1", c1.to_string())
    trace(w, "cmp2", c2.to_string())
    check(w, "utf16.cmp1", c1 < 0)
    check(w, "utf16.cmp2", c2 < 0)
  } else if kase == "ordered_map" {
    let out = ordered_map_keys_demo()
    trace(w, "entries", join_strs(out))
    check(w, "map.len", out.length() == 10)
    check(w, "map.before_first", out[0] == "zeta=1" && out[1] == "alpha=2" && out[4] == "k9=5")
    check(w, "map.reinsert_end", out[5] == "after:zeta=1" && out[9] == "after:alpha=6")
  } else if kase == "double_fmt" {
    let s1 = fmt_double(1.5e-7)
    let s2 = fmt_double(-0.0)
    let s3 = fmt_double(1.0e20)
    let s4 = fmt_double(0.0 / 0.0)
    let s5 = fmt_double(1.0 / 0.0)
    let s6 = fmt_double(42.0)
    trace(w, "d1", s1)
    trace(w, "d2", s2)
    trace(w, "d3", s3)
    trace(w, "d4", s4)
    trace(w, "d5", s5)
    trace(w, "d6", s6)
    check(w, "dbl.small", s1 == "1.5e-7")
    check(w, "dbl.neg0", s2 == "0")
    check(w, "dbl.big", s3 == "100000000000000000000")
    check(w, "dbl.nan", s4 == "NaN")
    check(w, "dbl.inf", s5 == "Infinity")
    check(w, "dbl.int", s6 == "42")
  } else if kase == "div_nonzero" {
    let a = div_i32(-7, 2)
    let b = mod_i32(-7, 2)
    let c = div_i64(-7L, 2L)
    let d = mod_i64(-7L, 2L)
    let e = div_u32(7U, 2U)
    let f = mod_u32(7U, 2U)
    let g = div_u64(7UL, 2UL)
    let h = mod_u64(7UL, 2UL)
    trace(w, "i32", a.to_string() + "," + b.to_string())
    trace(w, "i64", c.to_string() + "," + d.to_string())
    trace(w, "u32", e.to_string() + "," + f.to_string())
    trace(w, "u64", g.to_string() + "," + h.to_string())
    check(w, "div.i32", a == -3 && b == -1)
    check(w, "div.i64", c == -3L && d == -1L)
    check(w, "div.u32", e == 3U && f == 1U)
    check(w, "div.u64", g == 3UL && h == 1UL)
  } else if kase == "div_i32_const_zero" {
    trace(w, "before", "ok")
    trace(w, "after", div_i32_const0(7).to_string())
  } else if kase == "mod_i32_const_zero" {
    trace(w, "before", "ok")
    trace(w, "after", mod_i32_const0(7).to_string())
  } else if kase == "div_u32_const_zero" {
    trace(w, "before", "ok")
    trace(w, "after", div_u32_const0(7U).to_string())
  } else if kase == "mod_u32_const_zero" {
    trace(w, "before", "ok")
    trace(w, "after", mod_u32_const0(7U).to_string())
  } else if kase == "div_i32_rt_zero" {
    let z = [0][0]
    trace(w, "before", "ok")
    trace(w, "after", div_i32(7, z).to_string())
  } else if kase == "mod_i32_rt_zero" {
    let z = [0][0]
    trace(w, "before", "ok")
    trace(w, "after", mod_i32(7, z).to_string())
  } else if kase == "div_i64_rt_zero" {
    let z = [0L][0]
    trace(w, "before", "ok")
    trace(w, "after", div_i64(7L, z).to_string())
  } else if kase == "mod_i64_rt_zero" {
    let z = [0L][0]
    trace(w, "before", "ok")
    trace(w, "after", mod_i64(7L, z).to_string())
  } else if kase == "div_u32_rt_zero" {
    let z = [0U][0]
    trace(w, "before", "ok")
    trace(w, "after", div_u32(7U, z).to_string())
  } else if kase == "mod_u32_rt_zero" {
    let z = [0U][0]
    trace(w, "before", "ok")
    trace(w, "after", mod_u32(7U, z).to_string())
  } else if kase == "div_u64_rt_zero" {
    let z = [0UL][0]
    trace(w, "before", "ok")
    trace(w, "after", div_u64(7UL, z).to_string())
  } else if kase == "mod_u64_rt_zero" {
    let z = [0UL][0]
    trace(w, "before", "ok")
    trace(w, "after", mod_u64(7UL, z).to_string())
  } else if kase == "cascade_generics" {
    let h = Holder::{ text: "hi", items: [10] }
    let out = cascade_demo(h, 5)
    trace(w, "cascade", join_ints(out))
    check(w, "cas.len", out.length() == 3)
    check(w, "cas.vals", out[0] == 10 && out[1] == 6 && out[2] == 7)
    let sl = array_slice_demo([10, 20, 30, 40], 1, 3)
    trace(w, "arr_slice", join_ints(sl))
    check(w, "slice.vals", sl.length() == 2 && sl[0] == 20 && sl[1] == 30)
    let g = id_val(99)
    let t = match_tri(Tri(7, 8, 9))
    let t0 = match_tri(Empty)
    trace(w, "gen_tri", g.to_string() + "," + t.to_string() + "," + t0.to_string())
    check(w, "gen.id", g == 99)
    check(w, "ctor.rest", t == 7)
    let r1 = Rec::{ opt: Some(5), arr: [1, 2] }
    let r2 = Rec::{ opt: Some(5), arr: [1, 2] }
    let r3 = Rec::{ opt: Some(5), arr: [1, 3] }
    let eq12 = r1 == r2
    let eq13 = r1 == r3
    trace(w, "eq", eq12.to_string() + "," + eq13.to_string())
    check(w, "derive.eq", eq12 && !eq13)
  } else if kase == "source_loc" {
    let (a, b) = two_source_locs()
    let has_file_a = a.index_of("oracle_lib.mbt:") >= 0
    let has_file_b = b.index_of("oracle_lib.mbt:") >= 0
    let distinct = a != b
    trace(w, "has_file_a", has_file_a.to_string())
    trace(w, "has_file_b", has_file_b.to_string())
    trace(w, "distinct", distinct.to_string())
    check(w, "loc.file_a", has_file_a)
    check(w, "loc.file_b", has_file_b)
    check(w, "loc.distinct", distinct)
  } else if kase == "mul_div_prec" {
    let r1 = mul_div_chain(5, 3, 2)
    let r2 = mul_mod_chain(5, 3, 4)
    let r3 = idx_mul_div([7, 9], 1, 4)
    let r4 = mul_div_i64(5L, 2L)
    let r5 = mod_then_div(23, 10, 2)
    let r6 = div_then_div(24, 3, 2)
    let r7 = div_paren_sub(20, 9, 5)
    let r8 = div_unary_neg(20, 4)
    trace(w, "r", r1.to_string() + "," + r2.to_string() + "," + r3.to_string() + "," + r4.to_string() + "," + r5.to_string() + "," + r6.to_string() + "," + r7.to_string() + "," + r8.to_string())
    check(w, "prec.mul_div", r1 == 7)
    check(w, "prec.mul_mod", r2 == 3)
    check(w, "prec.idx_mul_div", r3 == 4)
    check(w, "prec.i64", r4 == 7L)
    check(w, "prec.mod_div", r5 == 1)
    check(w, "prec.div_div", r6 == 4)
    check(w, "prec.paren_sub", r7 == 5)
    check(w, "prec.unary_neg", r8 == -5)
  } else if kase == "div_neg_zero" {
    let z = [0][0]
    trace(w, "before", "ok")
    trace(w, "after", div_unary_neg(7, z).to_string())
  } else if kase == "interp_probe" {
    let s = interp_probe_demo(15, 2, "A中😀B", 1.5e-7)
    trace(w, "interp", s)
    check(w, "interp.val", s == "r=7 len=5 d=1.5e-7")
    let s2 = interp_probe_demo(9, 4, "😀", -0.0)
    trace(w, "interp2", s2)
    check(w, "interp.val2", s2 == "r=2 len=2 d=0")
  } else if kase == "arrayview_backing" {
    let out = arrayview_backing_demo()
    trace(w, "av", join_ints(out))
    check(w, "av.pre_v0", out[0] == 2)
    check(w, "av.pre_w0", out[1] == 2)
    check(w, "av.post_v0", out[2] == 2)
    check(w, "av.post_a0", out[3] == 3)
    check(w, "av.post_w0", out[4] == 2)
  } else if kase == "init_invoke_closure" {
    let v = get_inv_a()
    trace(w, "inv_a", v.to_string())
    check(w, "init.inv_a", v == 42)
  } else if kase == "div_const_then_rt_zero" {
    let z = [0][0]
    trace(w, "before", "ok")
    trace(w, "after", div_const_then_rt(10, z).to_string())
  } else if kase == "div_len_rt_zero" {
    let z = [0][0]
    trace(w, "before", "ok")
    trace(w, "after", div_len_rt([1, 2, 3], z).to_string())
  } else if kase == "div_byte_zero" {
    trace(w, "before", "ok")
    trace(w, "after", div_byte_const0(7.to_byte()).to_int().to_string())
  } else if kase == "div_min_neg1" {
    let m = [-2147483647 - 1][0]
    trace(w, "before", "ok")
    trace(w, "after", div_i32_neg1(m).to_string())
  } else if kase == "init_wrap_invoke_closure" {
    let v = get_wrap_a()
    trace(w, "wrap_a", v.to_string())
    check(w, "init.wrap_a", v == 42)
  } else if kase == "array_slice_to_owned" {
    let xs = [10, 20, 30, 40]
    let sum = slice_owned_first(xs)
    trace(w, "sum", sum.to_string())
    check(w, "slice_owned.sum", sum == 50)
    check(w, "slice_owned.orig", xs[1] == 20)
  } else if kase == "div_min_neg0x1" {
    let m = [-2147483647 - 1][0]
    trace(w, "before", "ok")
    trace(w, "after", div_i32_neg0x1(m).to_string())
  } else if kase == "div_deep_7" {
    let z = [0][0]
    trace(w, "before", "ok")
    trace(w, "after", div_deep_7_fn(12, 1, z).to_string())
  } else if kase == "div_idx_paren" {
    let z = [0][0]
    trace(w, "before", "ok")
    trace(w, "after", div_idx_paren_fn([5], z).to_string())
  } else if kase == "init_iife_helper" {
    let v = get_iife_a()
    trace(w, "iife_a", v.to_string())
    check(w, "init.iife_a", v == 42)
  } else if kase == "utf16_arith_and_idx" {
    let s = "A中😀Bxyz"
    let r1 = str_len_mod3(s)
    let r2 = str_len_div2(s)
    let r3 = str_len_mul3(s)
    let r4 = str_len_mul2_mod3(s)
    let r5 = str_len_div_plus_mod(s, 2)
    let r6 = str_idx_mul2(s, 4)
    let r7 = arr_str_idx_len([s, "中😀"], 1)
    trace(w, "r", r1.to_string() + "," + r2.to_string() + "," + r3.to_string() + "," + r4.to_string() + "," + r5.to_string() + "," + r6.to_string() + "," + r7.to_string())
    check(w, "u16.mod3", r1 == 2)
    check(w, "u16.div2", r2 == 4)
    check(w, "u16.mul3", r3 == 25)
    check(w, "u16.mul2_mod3", r4 == 1)
    check(w, "u16.div_plus_mod", r5 == 6)
    check(w, "u16.idx_mul2", r6 == 132)
    check(w, "u16.arr_idx_len", r7 == 3)
  } else if kase == "div_min_allones_i32" {
    let m = [-2147483647 - 1][0]
    trace(w, "before", "ok")
    trace(w, "after", div_allones_i32(m).to_string())
  } else if kase == "div_min_allones_i64" {
    let m = [-9223372036854775807L - 1L][0]
    trace(w, "before", "ok")
    trace(w, "after", div_allones_i64(m).to_string())
  } else if kase == "utf16_lit_struct_interp" {
    let r1 = str_lit_len_mul2()
    let r2 = str_lit_idx_1()
    let r3 = str_paren_lit_len_mul2()
    let r4 = str_struct_field_len("中A")
    let r5 = str_interp_len(7)
    trace(w, "r", r1.to_string() + "," + r2.to_string() + "," + r3.to_string() + "," + r4.to_string() + "," + r5.to_string())
    check(w, "r5.lit_len", r1 == 4)
    check(w, "r5.lit_idx", r2 == 65)
    check(w, "r5.paren_lit", r3 == 4)
    check(w, "r5.struct_field", r4 == 4)
    check(w, "r5.interp_len", r5 == 2)
  } else if kase == "mbt_compat_chain_len" {
    let a = filter_chain_len([1, 2, 3, 4])
    let b = map_str_chain_len(["A中😀", "xy"])
    let c = slice_owned_str_len("中A😀")
    trace(w, "r", a.to_string() + "," + b.to_string() + "," + c.to_string())
    check(w, "r6.filter_len", a == 3)
    check(w, "r6.map_len", b == 2)
    check(w, "r6.slice_str_len", c == 2)
  } else if kase == "const_upper_idx_and_generic" {
    let a = cap_idx_1()
    let b = cap_in_box()
    let c = match id_arr([10, 20, 30]) {
      Some(v) => v.length()
      None => 0
    }
    trace(w, "r", a.to_string() + "," + b.to_string() + "," + c.to_string())
    check(w, "r6.cap_idx", a == 65)
    check(w, "r6.cap_box", b == 65)
    check(w, "r6.id_arr", c == 3)
  } else if kase == "cross_pkg_cap_noshadow" {
    let a = noshadow_acme_cap_idx()
    let b = noshadow_wrap_roundtrip(42)
    trace(w, "r", a.to_string() + "," + b.to_string())
    check(w, "r7.noshadow_cap", a == 65)
    check(w, "r7.noshadow_wrap", b == 42)
  } else if kase == "cross_pkg_cap_shadow" {
    let a = shadow::shadow_acme_cap_idx()
    let b = shadow::shadow_cap_box()
    let c = shadow::shadow_wrap_roundtrip(42)
    trace(w, "r", a.to_string() + "," + b.to_string() + "," + c.to_string())
    check(w, "r7.shadow_cap", a == 65)
    check(w, "r7.shadow_box", b == 65)
    check(w, "r7.shadow_wrap", c == 42)
  } else if kase == "cross_pkg_no_apimap_box" {
    let a = nomap::box_const_idx()
    let b = nomap::box_lit_idx()
    let c = nomap::holder_roundtrip(99)
    trace(w, "r", a.to_string() + "," + b.to_string() + "," + c.to_string())
    check(w, "r8.box_const_idx", a == 65)
    check(w, "r8.box_lit_idx", b == 65)
    check(w, "r8.holder_wrap", c == 99)
  } else if kase == "m12_val_probes" {
    let (s1, s2) = m12::m12_sval_pair()
    let ch = m12::m12_chained_val()
    let (calls, tv) = m12::m12_compound_single_eval()
    let (nr, is_blue) = m12::m12_nested_rhs_and_color()
    trace(w, "r", s1.to_string() + "," + s2.to_string() + "," + ch.to_string() + "," + calls.to_string() + "," + tv.to_string() + "," + nr.to_string() + "," + is_blue.to_string())
    check(w, "m12.sval_3", s1 == 3)
    check(w, "m12.sval_8", s2 == 8)
    check(w, "m12.chained_val", ch == 15)
    check(w, "m12.compound_calls_1", calls == 1)
    check(w, "m12.compound_val_17", tv == 17)
    check(w, "m12.nested_and_blue", nr == 42 && is_blue)
  } else if kase == "m12_recursive_local_fn" {
    let (r1, r2) = m12::m12_escaping_rec()
    let (sh, ev, od) = m12::m12_sibling_shadow_and_mutual()
    let mut ping = 0
    let co = m12::m12_closure_opt_and_is(Some(fn() { ping = ping + 1 }), fn() { Some(7L) })
    trace(w, "r", r1.to_string() + "," + r2.to_string() + "," + sh.to_string() + "," + ev.to_string() + "," + od.to_string() + "," + co.to_string() + "," + ping.to_string())
    check(w, "m12.esc_14", r1 == 14)
    check(w, "m12.esc_16", r2 == 16)
    check(w, "m12.sibling_shadow", sh == 36)
    check(w, "m12.mutual_rec", ev && od)
    check(w, "m12.closure_opt_is", co == 17 && ping == 1)
  } else if kase == "m12_per_site_enum" {
    let (a, b, c1, c2) = m12::m12_per_site_enum_demo()
    trace(w, "r", a.to_string() + "," + b.to_string() + "," + c1.to_string() + "," + c2.to_string())
    check(w, "m12.local_some_false", !a)
    check(w, "m12.opt_some_true", b)
    check(w, "m12.dual_e1_11", c1 == 11)
    check(w, "m12.dual_e2_21", c2 == 21)
  } else if kase == "m12_pipe_loops_compat" {
    let (p1, p2, p3, tr) = m12::m12_pipe_and_arrow_demo()
    let lm = m12::m12_live_map_update()
    let (ms, sc) = m12::m12_map_and_str_control_flow()
    let (rf, lo, idx, has, dig, built, lex) = m12::m12_compat_helpers_demo()
    trace(w, "r", p1.to_string() + "," + p2.to_string() + "," + p3.to_string() + "," + tr.to_string() + "," + lm.to_string() + "," + ms.to_string() + "," + sc.to_string() + "," + rf.to_string() + "," + lo + "," + idx.to_string() + "," + has.to_string() + "," + dig.to_string() + "," + built + "," + lex.to_string())
    check(w, "m12.pipe_25", p1 == 25)
    check(w, "m12.pipe_ignore_7", p2 == 7)
    check(w, "m12.pipe_order_213", p3 == 213)
    check(w, "m12.pipe_trace_123", tr == 123)
    check(w, "m12.live_map_13", lm == 13)
    check(w, "m12.map_ctrl_4", ms == 4)
    check(w, "m12.str_ctrl_2", sc == 2)
    check(w, "m12.rev_find_3", rf == 3)
    check(w, "m12.arr_search_contains", idx == 1 && has)
    check(w, "m12.char_and_from_arr", dig && lo == "hello world" && built == "A😀B" && lex)
  } else if kase == "q2_semantics_p0" {
    let (a1, a2, a3) = m12::q2_anon_struct_and_boxval()
    let (t1, t2, t3, t4, t5) = m12::q2_type_ascriptions()
    let p1 = m12::q2_ctor_struct_pat(m12::TreeRec::Leaf(m12::NodeRec::{ ok: true, tag: 1, x: Some(3), y: Some(4) }))
    let p2 = m12::q2_ctor_struct_pat(m12::TreeRec::Leaf(m12::NodeRec::{ ok: true, tag: 1, x: Some(-2), y: Some(4) }))
    let p3 = m12::q2_ctor_struct_pat(m12::TreeRec::Leaf(m12::NodeRec::{ ok: false, tag: 7, x: Some(3), y: Some(4) }))
    let p4 = m12::q2_ctor_struct_pat(m12::TreeRec::Leaf(m12::NodeRec::{ ok: false, tag: 1, x: None, y: None }))
    let (l1, l2) = m12::q2_local_fn_order_and_shadow()
    let (pp1, pp2) = m12::q2_pipe_collision_and_named()
    let (sd1, sd2, sd3) = m12::q2_sameline_div_cascade_and_brace(-7, 2, 7.0, 2.0, -23)
    let (sf1, cl1, sp1) = m12::q2_shadowed_fail_and_crossline_paren()
    trace(w, "r", a1.to_string() + "," + a2.to_string() + "," + a3.to_string() + "," + t1.to_string() + "," + mbt_compat::double_to_string(t2) + "," + t3.to_string() + "," + mbt_compat::double_to_string(t4) + "," + t5.to_string() + "," + p1.to_string() + "," + p2.to_string() + "," + p3.to_string() + "," + p4.to_string() + "," + l1.to_string() + "," + l2.to_string() + "," + pp1.to_string() + "," + pp2.to_string() + "," + sd1.to_string() + "," + sd2 + "," + sd3.to_string() + "," + sf1 + "," + cl1 + "," + sp1.to_string())
    check(w, "q2.anon_struct", a1 == 13 && a2 == 25)
    check(w, "q2.boxval_3", a3 == 3)
    check(w, "q2.ascribe_i64_dbl", t1 == 3000000000L && t2 == 3.5 && t3 == -3L && t4 == 1.5 && t5)
    check(w, "q2.ctor_pat_dual", p1 == 34)
    check(w, "q2.ctor_pat_fallthrough", p2 == 98)
    check(w, "q2.ctor_pat_guard_and_tag", p3 == 700 && p4 == 111)
    check(w, "q2.local_fn_order", l1 == 1015)
    check(w, "q2.local_fn_shadow", l2 == 17)
    check(w, "q2.pipe_collision_named", pp1 == 25 && pp2 == 17)
    check(w, "q2.sameline_div_cascade_brace", sd1 == 0 && sd2 == "-3" && sd3 == 2)
    check(w, "q2.shadowed_fail", sf1 == "ok:x")
    check(w, "q2.crossline_paren_recv", cl1 == "3.5")
    check(w, "q2.str_lit_probe_32", sp1 == 32)
  } else if kase == "q2_mechanical_compat" {
    let (nt1, nt2) = m12::q2_trailing_tuple_newline(9)
    let tf1 = m12::q2_tuple_opt_fn(Some((3.0, fn(v) { v * 2.0 })))
    let tf2 = m12::q2_tuple_opt_fn(None)
    let fm0 = m12::q2_fixed_arr_match([])
    let fm1 = m12::q2_fixed_arr_match([7])
    let fm2 = m12::q2_fixed_arr_match([5, 9])
    let fm3 = m12::q2_fixed_arr_match([1, 2, 3])
    let (mv, nan_ok, ln, g, mid_s, emp) = m12::q2_double_and_collections()
    trace(w, "r", nt1.to_string() + "," + nt2.to_string() + "," + mbt_compat::double_to_string(tf1) + "," + mbt_compat::double_to_string(tf2) + "," + fm0.to_string() + "," + fm1.to_string() + "," + fm2.to_string() + "," + fm3.to_string() + "," + mv.to_string() + "," + nan_ok.to_string() + "," + ln.to_string() + "," + g.to_string() + "," + mid_s.to_string() + "," + emp.to_string())
    check(w, "q2.trailing_tuple", nt1 == 10 && nt2 == 20)
    check(w, "q2.tuple_opt_fn", tf1 == 6.0 && tf2 == 0.0)
    check(w, "q2.arr_pat_0", fm0 == 0)
    check(w, "q2.arr_pat_1", fm1 == 70)
    check(w, "q2.arr_pat_2_3", fm2 == 105 && fm3 == -1)
    check(w, "q2.dbl_zero_hash", mv == 22)
    check(w, "q2.dbl_nan_cmp", nan_ok)
    check(w, "q2.int_lnot", ln == -1)
    check(w, "q2.unsafe_get_set", g == 25)
    check(w, "q2.self_arr_slice_trunc", mid_s == 55 && emp == 2)
  } else if kase == "transpile_core" {
    let (ts1, ts2, ts3) = m12::m2_tuple_struct_roundtrip(7, "hi")
    let (ma, mb) = m12::m2_map_index_set()
    let (b1, b2, b3, inf_ok) = m12::m2_hex_floats()
    let rv = m12::m2_ref_default_check()
    trace(w, "m2", ts1.to_string() + "," + ts2 + "," + ts3.to_string() + "," + ma.to_string() + "," + mb.to_string() + "," + b1.to_string() + "," + b2.to_string() + "," + b3.to_string() + "," + inf_ok.to_string() + "," + rv.to_string())
    check(w, "m2.tuple_struct_idx", ts1 == 14 && ts2 == "hi" && ts3 == 2)
    check(w, "m2.map_idx_set", ma == 35 && mb == 20)
    check(w, "m2.hex_1p1023", b1 == 9214364837600034816L)
    check(w, "m2.hex_1fp_1022", b2 == 8725724278030336L)
    check(w, "m2.hex_1p_54", b3 == 4363988038922010624L)
    check(w, "m2.double_is_inf", inf_ok)
    check(w, "m2.ref_default", rv == 42)
  } else if kase == "transpile_round2" {
    let (tm1, tm2, tm3) = m12::m2_r2_tuple_match()
    let (d_big, i64_big, d_if) = m12::m2_r2_large_int_coerce(false)
    let eq_h = m12::m2_r2_eq_hygiene()
    let se = m12::m2_r2_side_effects()
    let (ag1, ag2, ag3) = m12::m2_r2_tuple_arr_guard()
    let (ifld, isnp) = m12::m2_r2_iter_fold_and_snap()
    let (la1, lc1, la2, lc2, lz, lzf, lzg) = m12::m2_r2_lazy_iter()
    let sh = m12::m2_r2_show_early_return()
    let (aeq, tup, lit) = m12::m2_r2_arr_add_eq_and_tuple()
    trace(w, "r2", tm1.to_string() + "," + tm2.to_string() + "," + tm3.to_string() + "," + mbt_compat::double_to_string(d_big) + "," + i64_big.to_string() + "," + mbt_compat::double_to_string(d_if) + "," + eq_h.to_string() + "," + se.to_string() + "," + ag1.to_string() + ":" + ag2.to_string() + ":" + ag3.to_string() + "," + ifld.to_string() + ":" + isnp.to_string() + "," + la1.to_string() + ":" + lc1.to_string() + "," + la2.to_string() + ":" + lc2.to_string() + "," + lz.to_string() + ":" + lzf.to_string() + ":" + lzg.to_string() + "," + sh + "," + aeq.to_string() + "," + tup.to_string() + "," + lit)
    check(w, "r2.tuple_match", tm1 == 7 && tm2 == 8 && tm3 == 9 && ag1 == 1 && ag2 == 7 && ag3 == 9)
    check(w, "r2.large_int_double", d_big == 4294967296.0 && d_if == 4.0)
    check(w, "r2.large_int_i64", i64_big == 4294967296L)
    check(w, "r2.eq_hygiene", !eq_h)
    check(w, "r2.side_effects", se == 111)
    check(w, "r2.lazy_iter", la1 && lc1 == 2 && !la2 && lc2 == 3 && lz && lzf == 2 && lzg == 2 && ifld == 12 && isnp == 2)
    check(w, "r2.show_return", sh == "early:normal")
    check(w, "r2.arr_add_eq_tuple", aeq && tup == 20 && lit == ".0")
  } else if kase == "transpile_mid_tier" {
    let (sc, ss, ssum) = m12::m2b_postfix_slice_single_eval()
    let (ar1, ar2, ar3) = m12::m2b_array_rest_pat(true)
    let (bs1, bs2) = m12::m2b_bytes_for_loop()
    let (js, jn, ji, ju) = m12::m2b_json_and_catch()
    let (sb_ok, w01, mk) = m12::m2b_expected_auto_and_stage_b()
    let (vc, vf, vn) = m12::m2b_val_contexts_and_noraise(3.5)
    let hk = m12::m2b_hash_consistency()
    let (p1r, p1o, p1nf, p1max, p1sub, p1u) = m12::m2b_p1_json_repr_and_double()
    let (g1, g1a, g2, g2a, g3, g3a, g4, g4a, g5) = m12::m2b_p0_2_guard_array_mutation()
    let (p1vs, p1mv0, p1mv1, p1gj, p1hs, p1he, p1hk) = m12::m2b_p1_views_map_and_hash()
    trace(w, "m2b", sc.to_string() + "," + ss + "," + ssum.to_string() + "," + ar1.to_string() + ":" + ar2.to_string() + ":" + ar3.to_string() + "," + bs1.to_string() + ":" + bs2.to_string() + "," + js + "," + jn.to_string() + "," + ji.to_string() + "," + ju.to_string() + "," + sb_ok.to_string() + ":" + w01.to_string() + ":" + mk.to_string() + "," + vc.to_string() + ":" + vf.to_string() + ":" + mbt_compat::double_to_string(vn) + "," + hk.to_string() + "," + p1r + ":" + p1o + ":" + p1nf + ":" + p1max.to_string() + ":" + p1sub.to_string() + ":" + p1u.to_string() + "," + g1.to_string() + ":" + g1a.to_string() + ":" + g2.to_string() + ":" + g2a.to_string() + ":" + g3.to_string() + ":" + g3a.to_string() + ":" + g4.to_string() + ":" + g4a.to_string() + ":" + g5.to_string() + "," + p1vs + "," + p1mv0.to_string() + ":" + p1mv1.to_string() + ":" + p1gj.to_string() + ":" + p1hs.to_string() + ":" + p1he.to_string() + ":" + p1hk.to_string())
    check(w, "m2b.slice_single_eval", sc == 1 && ss == "bcdef" && ssum == 50)
    check(w, "m2b.array_rest_pat", ar1 == 78 && ar2 == 99 && ar3 == 510)
    check(w, "m2b.bytes_for_loop", bs1 == 65 + 67 + 68 && bs2 == 65 + 166)
    check(w, "m2b.json_parse_stringify", js == "\"fallback\"" && jn == 42)
    check(w, "m2b.catch_int_utf8", ji == 116 && ju)
    check(w, "m2b.expected_auto_stage_b", sb_ok && w01 == 22 && mk == 1)
    check(w, "m2b.val_nested_none", vc)
    check(w, "m2b.val_match_neg", vf == 42 && vn == -7.0)
    check(w, "m2b.derive_debug_hash", hk)
    check(w, "m2b.p1_json_repr_double", p1r == "9007199254740993" && p1o == "1e500" && p1nf == "\"NaN\"|\"Infinity\"" && p1max == 9218868437227405311L && p1sub == 1L && p1u)
    check(w, "m2b.p0_2_guard_arr_mut", g1 == 1 && g1a == 9 && g2 == 9 && g2a == 9 && g3 == 9 && g3a == 9 && g4 == 1 && g4a == 9 && g5 == 7)
    check(w, "m2b.p1_4_str_views", p1vs == "box.view():bc|b|bc|abc|")
    check(w, "m2b.p1_5_multiline_map_rhs", p1mv0 == 7 && p1mv1 == 7 && p1gj == 17)
    check(w, "m2b.p1_6_hash_call", p1hk)
  } else if kase == "transpile_upper_tier" {
    let (rv, bv, vc, vm) = m12::ut_val_and_compound()
    let (bl, ss, sb) = m12::ut_slices_and_sb()
    let ac = m12::ut_array_add_chain()
    let (js, jeq, jneg0, jhex) = m12::ut_json_literals()
    let (fg_r, fg_a0) = m12::ut_fixed_arr_guard_mut()
    let (sis, tsl, thas, xsl, ysum) = m12::ut_set_and_arr_helpers()
    let (lv1, lv2) = m12::ut_labeled_enum(3, 4)
    let (ms, mstr, meq, elen, mok) = m12::ut_misc_syntax()
    trace(w, "ut", rv.to_string() + ":" + bv.to_string() + ":" + vc.to_string() + ":" + vm.to_string() + "," + bl.to_string() + ":" + ss + ":" + sb + "," + ac.length().to_string() + ":" + ac[0].to_string() + ":" + ac[4].to_string() + "," + js + ":" + jeq.to_string() + ":" + jneg0.to_string() + ":" + jhex.to_string() + "," + fg_r.to_string() + ":" + fg_a0.to_string() + "," + sis.to_string() + ":" + tsl.to_string() + ":" + thas.to_string() + ":" + xsl.to_string() + ":" + ysum.to_string() + "," + lv1.to_string() + ":" + lv2.to_string() + "," + ms.to_string() + ":" + mstr + ":" + meq.to_string() + ":" + elen.to_string() + ":" + mok.to_string())
    check(w, "ut.val_compound", rv == 15 && bv == 27 && vc == 1 && vm == 30)
    check(w, "ut.slices_sb", bl == 2 && ss == "yz" && sb == "ok:yz")
    check(w, "ut.arr_add_chain", ac.length() == 5 && ac[0] == 1 && ac[4] == 5)
    check(w, "ut.json_eq", jeq)
    check(w, "ut.json_neg0_sign", jneg0)
    check(w, "ut.json_hex_float", jhex)
    check(w, "ut.fixed_arr_guard_mut", fg_r == 1 && fg_a0 == 9)
    check(w, "ut.set_iter_mut", sis == 124 && tsl == 1 && thas)
    check(w, "ut.arr_retain_filter_map", xsl == 3 && ysum == 80)
    check(w, "ut.labeled_enum", lv1 == 308 && lv2 == 4)
    check(w, "ut.surrogate_len", elen == 2)
    check(w, "ut.misc_syntax", ms == 10 + 7 + 9 + 12 && meq && mok)
    let (jh1, jh2, jh3, jh4) = m12::ut_json_hex_and_extremes()
    let (kc1, kc2) = m12::ut_kw_collision_demo()
    let (ta1, ta2, sc1) = m12::ut_tup_arr_and_set_ctor()
    trace(w, "ut10", jh1.to_string() + ":" + jh2.to_string() + ":" + jh3.to_string() + ":" + jh4.to_string() + "," + kc1.to_string() + ":" + kc2.to_string() + "," + ta1.to_string() + ":" + ta2.to_string() + ":" + sc1.to_string())
    check(w, "ut.p0_2_json_hex_extremes", jh1 && jh2 && jh3 && jh4)
    check(w, "ut.p1_2_kw_collision", kc1 == 19 && kc2 == 19)
    check(w, "ut.p1_3_tup_arr_pat", ta1 == 2 && ta2 == 12)
    check(w, "ut.p1_4_set_ctor", sc1 == 2)
    let (va, vb, va2, vb2, vs) = m12::ut_r3_val_mut_and_shadow()
    let (so1, so2, sp1, sp2) = m12::ut_r3_refutable_struct_pat()
    let fls = m12::ut_r3_f_let_shadow(val_1=1, val_=2)
    let fms = m12::ut_r3_f_match_shadow(val_1=1, val_=2)
    let gs = m12::ut_r3_g_shadow(2)
    let (kpt, kpa, kps) = m12::ut_r3_kw_patterns()
    let (ni1, ni2) = m12::ut_r4_nested_index_val()
    let (nk1, nk2, nk3, nk4) = m12::ut_r4_nested_kw_params(val_1=8, val_=9)
    trace(w, "utr3", va.to_string() + ":" + vb.to_string() + ":" + va2.to_string() + ":" + vb2.to_string() + ":" + vs.to_string() + "," + so1.to_string() + ":" + so2.to_string() + ":" + sp1.to_string() + ":" + sp2.to_string() + "," + fls.to_string() + ":" + fms.to_string() + ":" + gs.to_string() + "," + kpt.to_string() + ":" + kpa.to_string() + ":" + kps.to_string() + "," + ni1.to_string() + ":" + ni2.to_string() + "," + nk1.to_string() + ":" + nk2.to_string() + ":" + nk3.to_string() + ":" + nk4.to_string())
    check(w, "ut.r3_val_mut_compound", va == 11 && vb == 7)
    check(w, "ut.r3_val_mut_assign", va2 == 10 && vb2 == 7)
    check(w, "ut.r3_global_ref_shadow", vs == 42)
    check(w, "ut.r3_struct_pat_opt", so1 == 5 && so2 == -1)
    check(w, "ut.r3_struct_pat_pair", sp1 == 7 && sp2 == -1)
    check(w, "ut.r3_kw_shadow", fls == 101 && fms == 79 && gs == 101)
    check(w, "ut.r3_kw_pat_tup", kpt == 19)
    check(w, "ut.r3_kw_pat_arr_struct", kpa == 19 && kps == 19)
    check(w, "ut.r4_nested_index_val_shadow", ni1 == 1)
    check(w, "ut.r4_call_chain_index_val", ni2 == 1)
    check(w, "ut.r4_closure_kw_param", nk1 == 19)
    check(w, "ut.r4_arrow_kw_param", nk2 == 19)
    check(w, "ut.r4_local_fn_kw_param", nk3 == 19)
    check(w, "ut.r4_outer_kw_preserved", nk4 == 89)
    let r5v = m12::ut_r5_call_tuple_val()
    let (rp1, rp2, rp3) = m12::ut_r5_p1_1_retain_positive()
    let (fp1, fp2, fp3) = m12::ut_r5_p1_1_fm_positive()
    let r5h = m12::ut_r5_p1_2_custom_holder_retain()
    trace(w, "utr5", r5v.to_string() + "," + rp1.to_string() + ":" + rp2.to_string() + ":" + rp3.to_string() + "," + fp1.to_string() + ":" + fp2.to_string() + ":" + fp3.to_string() + "," + r5h.to_string())
    check(w, "ut.r5_call_tuple_val", r5v == 1)
    check(w, "ut.r5_p1_1_retain_positive", rp1 == 123 && rp2 == 123 && rp3 == 123)
    check(w, "ut.r5_p1_1_fm_positive", fp1 == 123 && fp2 == 123 && fp3 == 123)
    check(w, "ut.r5_p1_2_custom_holder_retain", r5h == 9)
  } else if kase == "wave_m2_d1" {
    let (rp, rm, n1, n2, n3, n4) = m12::d1_op_coexist_and_neg()
    let (p1, p2, p3, p4, p5, ord) = m12::d1_op_prec_and_order()
    let (nan_ok, b_ok, fu_s, ru_s, bn, bz, bf, bf0, bf3) = m12::d1_float_and_bytes_compat()
    let (sa, sn, d6, mx, dna, rl) = m12::d1_op_astra_and_redteam_regressions()
    let (rb, rcnt, rnb, rif, rmat) = m12::d1_op_neg_block_if_match()
    trace(w, "d1_ops", rp.to_string() + ":" + rm.to_string() + ":" + n1.to_string() + ":" + n2.to_string() + ":" + n3.to_string() + ":" + n4.to_string() + "," + p1.to_string() + ":" + p2.to_string() + ":" + p3.to_string() + ":" + p4.to_string() + ":" + p5.to_string() + ":" + ord.to_string() + "," + sa.to_string() + ":" + sn.to_string() + ":" + d6.to_string() + ":" + mx.to_string() + ":" + dna.to_string() + ":" + rl.to_string() + "," + rb.to_string() + ":" + rcnt.to_string() + ":" + rnb.to_string() + ":" + rif.to_string() + ":" + rmat.to_string())
    trace(w, "d1_compat", nan_ok.to_string() + ":" + b_ok.to_string() + "," + fu_s + "," + ru_s + "," + bn.to_string() + ":" + bz.to_string() + ":" + bf.to_string() + ":" + bf0.to_string() + ":" + bf3.to_string())
    check(w, "d1.op_coexist", rp == 10 && rm == 4)
    check(w, "d1.op_neg", n1 == -7 && n2 == -4 && n3 == -9 && n4 == -10)
    check(w, "d1.op_prec", p1 == 11 && p2 == 16 && p3 == 14 && p4 == 5 && p5 == 7)
    check(w, "d1.op_eval_order", ord == 123)
    check(w, "d1.float_is_nan", nan_ok)
    check(w, "d1.float_uint_bits", fu_s.length() > 0 && ru_s.length() > 0)
    check(w, "d1.bytes_make", bn == 0 && bz == 0 && bf == 4 && b_ok && bf0 == 171 && bf3 == 171)
    check(w, "d1.op_local_shadow", sa == 10 && sn == -7)
    check(w, "d1.op_neg_deep_and_mixed", d6 == 67 && mx == -17)
    check(w, "d1.op_neg_nested_binop", dna == 10)
    check(w, "d1.op_rhs_struct_lit", rl == 9)
    check(w, "d1.op_neg_block_once", rb == 17 && rcnt == 1 && rnb == 27)
    check(w, "d1.op_neg_if_match", rif == 17 && rmat == 17)
  } else if kase == "interp_index_compat" {
    let im : mbt_compat::OrderedMap[String, String] = mbt_compat::ordered_map_from_array([("k", "ok")])
    let s_interp = m12::p2_interp_methods("  hi\n\t ", im)
    let (g2, m77) = m12::p2_alias_and_multiline_idx()
    let j = m12::p2_json_index_key()
    let j_ok = match j {
      mbt_compat::MbtJson::Object(obj) => obj.get("flag") == Some(mbt_compat::MbtJson::True)
      _ => false
    }
    m12::p2_println_trailing_comma("ok")
    let (t1, t2) = m12::p2_irrefutable_tuple(Some((1, 10, 2, 20, 3)), m12::P2Holder::{ tup: (0, 4, 0, 7, 0) })
    let (blen, b0, b1, b3) = m12::p2_bytes_from_array_ints()
    let (mlen, mcnt, lsome, lnone, splen, stlen, vsum) = m12::p2_compat_and_generics()
    let (live1, live2, repr_s) = m12::p2_live_array_view_and_repr()
    let (ml_raw, ml_interp) = m12::p2_multiline_str_idx()
    trace(w, "p2", s_interp + ";" + g2.to_string() + "," + m77.to_string() + ";" + j_ok.to_string() + ";" + t1.to_string() + "," + t2.to_string() + ";" + blen.to_string() + ":" + b0.to_string() + ":" + b1.to_string() + ":" + b3.to_string() + ";" + mlen.to_string() + ":" + mcnt.to_string() + ":" + lsome.to_string() + ":" + lnone.to_string() + ":" + splen.to_string() + ":" + stlen.to_string() + ":" + vsum.to_string() + ";" + live1.to_string() + ":" + live2.to_string() + ":" + repr_s + ";" + ml_raw.length().to_string() + ":" + ml_interp.length().to_string())
    check(w, "p2.interp_methods", s_interp == "t=\"hi\"|v=yes")
    check(w, "p2.alias_op_set_get", g2 == 99)
    check(w, "p2.multiline_idx_assign", m77 == 77)
    check(w, "p2.json_index_key", j_ok)
    check(w, "p2.irrefutable_tuple_opt", t1 == 30)
    check(w, "p2.irrefutable_tuple_struct", t2 == 47)
    check(w, "p2.bytes_from_array", blen == 4 && b0 == 27 && b1 == 91 && b3 == 255)
    check(w, "p2.ordered_map_length", mlen == 2)
    check(w, "p2.generic_map_tuple_keys", mcnt == 2)
    check(w, "p2.iter_iter_last", lsome == 8 && lnone == -1)
    check(w, "p2.tuple_set_from_array", splen == 2 && stlen == 2)
    check(w, "p2.array_to_view_arg", vsum == 15)
    check(w, "p2.live_array_view_shared", live1 == 23 && live2 == 120)
    check(w, "p2.repr_interp", repr_s.length() > 0)
    check(w, "p2.multiline_raw_idx", ml_raw == "line1\nline2  ")
    check(w, "p2.multiline_interp_idx", ml_interp == "line1\nline2")
  } else if kase == "method_args_ctor_compat" {
    let m1 = m12::p3_method_opt_args(5, near_foot=true, Some(20))
    let m2 = m12::p3_method_opt_args(5, None)
    let (as1, as2) = m12::p3_as_pat(fn() { Some(42) }, Some(9))
    let (as3, as4) = m12::p3_as_pat(fn() { None }, Some(3))
    let sc = m12::p3_priv_scope()
    let (s1, s2, srev, srep, ccu, revit, fsum, ccode, mok) = m12::p3_stdlib_compat()
    let (tie_max, tie_min) = m12::p3_cmp_tie()
    let th_ok = m12::p3_tuple_hash()
    let (ta1, tb1) = m12::p3_as_pat_typed(None, Ok(7), true)
    let (ta2, tb2) = m12::p3_as_pat_typed(Some(4), Err("bad"), false)
    let (id1, id2) = m12::p3_as_pat_identity()
    let (ie, if2, irev, im, iany) = m12::p3_iter2_and_rev_iter_ro([10, 20, 30])
    trace(w, "p3", m1.to_string() + ":" + m2.to_string() + ";" + as1.to_string() + "," + as2.to_string() + "," + as3.to_string() + "," + as4.to_string() + ";" + sc.to_string() + ";" + s1.to_string() + ":" + s2.to_string() + ":" + srev + ":" + srep + ":" + ccu.to_string() + ":" + revit.to_string() + ":" + fsum.to_string() + ":" + ccode.to_string() + ":" + mok.to_string() + ";" + tie_max.to_string() + ":" + tie_min.to_string() + ":" + th_ok.to_string() + ":" + ta1.to_string() + "," + tb1.to_string() + "," + ta2.to_string() + "," + tb2.to_string() + ";" + id1.to_string() + ":" + id2.to_string() + ";" + ie.to_string() + ":" + if2.to_string() + ":" + irev.to_string() + ":" + im.to_string() + ":" + iany.to_string())
    check(w, "p3.method_opt_args_some", m1 == 241)
    check(w, "p3.method_opt_args_none", m2 == 31)
    check(w, "p3.as_pat_hit", as1 == 42 && as2 == 9)
    check(w, "p3.as_pat_miss", as3 == -1 && as4 == -2)
    check(w, "p3.priv_scope", sc == 25)
    check(w, "p3.iter_and_iter2", s1 == 378 && s2 == 3210)
    check(w, "p3.str_rev_and_repeat", srev == "b😀a" && srep == "xyxyxy|")
    check(w, "p3.str_ccu_and_empty", ccu)
    check(w, "p3.str_rev_iter", revit)
    check(w, "p3.flatten_and_cmp", fsum == 10 && ccode == -8)
    check(w, "p3.map_eq_and_iter2", mok)
    check(w, "p3.cmp_tie_break", tie_max == 202 && tie_min == 101)
    check(w, "p3.tuple_hash", th_ok)
    check(w, "p3.as_pat_typed_none_ok_err", ta1 == -10 && tb1 == 7 && ta2 == 5 && tb2 == -30)
    check(w, "p3.as_pat_identity", id1 && id2)
    check(w, "p3.iter2_each_and_for", ie == 360 && if2 == 360 && im == 33)
    check(w, "p3.rev_iter_for_and_any", irev == 302010 && iany)
  } else if kase == "str_repeat_neg_abort" {
    trace(w, "str_repeat_neg", "before")
    let _ = m12::p3_str_repeat_neg()
  } else if kase == "cfor_let_mut_shadowing" {
    let (nt, no) = m12::cfor_nested_same_name(5)
    let (mx, ms) = m12::cfor_shadow_outer_mut()
    let (ii, isum) = m12::cfor_shadow_outer_immut()
    let (bx, ba) = m12::cfor_shadow_boxed_capture()
    trace(w, "cfor", nt.to_string() + ":" + no.to_string() + "," + mx.to_string() + ":" + ms.to_string() + "," + ii.to_string() + ":" + isum.to_string() + "," + bx.to_string() + ":" + ba.to_string())
    check(w, "cfor.nested_same_name", nt == 1105 && no == 5)
    check(w, "cfor.shadow_outer_mut", mx == 11 && ms == 111213)
    check(w, "cfor.shadow_outer_immut", ii == 99 && isum == 3)
    check(w, "cfor.shadow_boxed_capture", bx == 31 && ba == 234)
  } else if kase == "local_fn_escape_block_end" {
    let (r1, r2) = m12::lfe_repro(99)
    let seen = [false]
    let cb = m12::lfe_survives_is(7, Some(1), seen)
    let sv = cb(2)
    let log_some : Array[Int] = []
    m12::lfe_defer_is_chain_val_guard(Some(3), log_some)
    let log_none : Array[Int] = []
    m12::lfe_defer_is_chain_val_guard(None, log_none)
    trace(w, "lfe", r1.to_string() + ":" + r2.to_string() + "," + seen[0].to_string() + ":" + sv.to_string() + "," + log_some.length().to_string() + ":" + log_some[0].to_string() + ":" + log_some[1].to_string() + ":" + log_some[2].to_string() + "," + log_none.length().to_string() + ":" + log_none[0].to_string())
    check(w, "lfe.newline_tuple", r1 == 99 && r2 == 0)
    check(w, "lfe.survives_is", seen[0] && sv == 7)
    check(w, "lfe.defer_val_guard_some", log_some.length() == 3 && log_some[0] == 3 && log_some[1] == 2 && log_some[2] == 1)
    check(w, "lfe.defer_val_guard_none", log_none.length() == 1 && log_none[0] == 1)
  } else if kase == "semantic_align" {
    let spans : Array[String] = []
    for l in loc_span_samples() {
      spans.push(loc_tail(l))
    }
    trace(w, "loc", join_strs(spans))
    let sorted = sorted_strs()
    trace(w, "sorted", join_strs(sorted))
    let js = json_obj_is_samples()
    trace(w, "json", join_strs(js))
    check(w, "align.loc", spans.length() == 6 && spans[0] != spans[1] && spans[2] != spans[3])
    check(w, "align.sort", sorted[0] == "" && sorted[1] == "Z" && sorted[8] == "alpha" && sorted[9] == "e" && sorted[11] == "ccc")
    check(w, "align.json", join_strs(js) == "true|false|true|true|false|false|true|bind s|map 5|false|true|true|false")
  } else {
    panic("abort: unknown case " + kase)
  }
  0
}
'''


def find_tool(name, extra_dirs):
    p = shutil.which(name)
    if p:
        return p
    for d in extra_dirs:
        cand = os.path.join(os.path.expanduser(d), name)
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def run_cmd(cmd, cwd=None, env=None):
    t0 = time.time()
    try:
        p = subprocess.run(
            cmd,
            cwd=cwd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=TIMEOUT_S,
        )
        return (
            p.returncode,
            p.stdout.decode("utf-8", "replace"),
            p.stderr.decode("utf-8", "replace"),
            False,
            time.time() - t0,
        )
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or b"").decode("utf-8", "replace")
        err = (e.stderr or b"").decode("utf-8", "replace")
        return (None, out, err, True, time.time() - t0)


def classify(engine, rc, out, err, timed_out):
    if timed_out:
        return "HARD:timeout"
    if rc == 0:
        return "ok"
    if engine == "moon":
        m = re.search(r"RuntimeError: ([^\n]+)", err + "\n" + out)
        if rc == 1 and m:
            msg = m.group(1).strip()
            kind = MOON_TRAPS.get(msg)
            if kind is None:
                return "HARD:unknown-moon-trap(%s)" % msg
            return "panic:" + kind
        return "HARD:moon-exit-%s" % rc
    m = re.search(r"pion panic at [^\n]*?:\d+: ([^\n]*)", err)
    native_panic_rc = rc in (134, -6)
    wasm_panic_rc = rc == 1
    if m and ((engine == "pion-native" and native_panic_rc) or
              (engine == "pion-wasm32" and wasm_panic_rc)):
        msg = m.group(1)
        for prefix, kind in PION_PANICS:
            if msg.startswith(prefix):
                return "panic:" + kind
        return "HARD:unclassified-pion-panic(%s)" % msg
    if engine == "pion-wasm32" and "RuntimeError:" in err:
        t = re.search(r"RuntimeError: ([^\n]+)", err).group(1).strip()
        return "HARD:raw-wasm-trap(%s)" % t
    if rc in (139, -11):
        return "HARD:SIGSEGV"
    if rc in (136, -8):
        return "HARD:SIGFPE"
    if rc is not None and rc < 0:
        return "HARD:signal-%d" % (-rc)
    return "HARD:exit-%s" % rc


def parse_lines(out):
    traces, asserts, junk = [], [], []
    for line in out.splitlines():
        if line.startswith("T "):
            traces.append(line[2:])
        elif line.startswith("A "):
            asserts.append(line[2:])
        elif line.strip():
            junk.append(line)
    return traces, asserts, junk


def evaluate(case, results):
    errors = []
    expect, n_asserts = CASES[case]
    parsed = {}
    for eng in ENGINES:
        rc, out, err, to = results[eng]
        cls = classify(eng, rc, out, err, to)
        traces, asserts, junk = parse_lines(out)
        parsed[eng] = (cls, traces, asserts)
        if cls.startswith("HARD:"):
            errors.append("%s: hard fail %s (rc=%s) stderr=%s" %
                          (eng, cls[5:], rc, err.strip()[-300:]))
        if not traces and not asserts:
            errors.append("%s: executed nothing (0 traces, 0 assertions)" % eng)
        if junk:
            errors.append("%s: unexpected output %r" % (eng, junk[:3]))
    for eng in ENGINES:
        if parsed[eng][0] != expect:
            errors.append("%s: outcome %s, expected %s" % (eng, parsed[eng][0], expect))
    ref_t, ref_a = parsed["moon"][1], parsed["moon"][2]
    for eng in ENGINES[1:]:
        t, a = parsed[eng][1], parsed[eng][2]
        if t != ref_t:
            diff = next((i for i in range(min(len(t), len(ref_t))) if t[i] != ref_t[i]),
                        min(len(t), len(ref_t)))
            errors.append("%s: trace differs from moon at line %d: moon=%r %s=%r" % (
                eng, diff,
                ref_t[diff] if diff < len(ref_t) else "<end>", eng,
                t[diff] if diff < len(t) else "<end>"))
        if a != ref_a:
            errors.append("%s: assertion ids differ: moon=%s %s=%s" % (eng, ref_a, eng, a))
    for eng in ENGINES:
        if len(parsed[eng][2]) != n_asserts:
            errors.append("%s: %d assertions executed, expected %d" %
                          (eng, len(parsed[eng][2]), n_asserts))
    return errors, parsed


def write_file(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


class Env:
    def __init__(self, moon, pionc, workdir):
        self.moon = moon
        self.pionc = pionc
        self.workdir = workdir
        self.mbt2pion_bin = os.path.join(workdir, "mbt2pion")
        self.mbt_src_dir = os.path.join(workdir, "shared_mbt_src")
        self.moon_dir = os.path.join(workdir, "moon_pkg")
        self.pion_dir = os.path.join(workdir, "pion_pkg")


def prepare(env):
    # 1. Write shared MoonBit sources (main oracle_lib + cross-package acme + shadow pkg with local `struct CAP`)
    write_file(os.path.join(env.mbt_src_dir, "oracle_lib.mbt"), ORACLE_LIB_MBT)
    shadow_mbt_dir = os.path.join(env.workdir, "shadow_mbt_src")
    write_file(os.path.join(shadow_mbt_dir, "shadow_lib.mbt"), SHADOW_LIB_MBT)
    api_map_path = os.path.join(env.workdir, "acme_api_map.json")
    write_file(api_map_path, ACME_API_MAP_JSON)

    # 1b. Write real Pion `acme` and `ext` dependency packages
    pion_acme_dir = os.path.join(env.workdir, "pion_acme")
    write_file(
        os.path.join(pion_acme_dir, "pion.toml"),
        '[package]\nname = "acme"\nversion = "0.1.0"\n',
    )
    write_file(os.path.join(pion_acme_dir, "src", "lib.pion"), ACME_PION_SRC)

    pion_ext_dir = os.path.join(env.workdir, "pion_ext")
    write_file(
        os.path.join(pion_ext_dir, "pion.toml"),
        '[package]\nname = "ext"\nversion = "0.1.0"\n',
    )
    write_file(os.path.join(pion_ext_dir, "src", "lib.pion"), ACME_PION_SRC)

    nomap_mbt_dir = os.path.join(env.workdir, "nomap_mbt_src")
    write_file(os.path.join(nomap_mbt_dir, "nomap_lib.mbt"), NO_APIMAP_LIB_MBT)

    m12_mbt_dir = os.path.join(env.workdir, "m12_mbt_src")
    write_file(os.path.join(m12_mbt_dir, "m12_lib.mbt"), M12_LIB_MBT)
    m12_recipes_path = os.path.join(env.workdir, "m12_recipes.toml")
    write_file(m12_recipes_path, M12_RECIPES_TOML)

    # 2. Build MoonBit packages (`acme`, `ext`, `shadow`, `nomap`, `main`) around the exact same `.mbt` files
    write_file(
        os.path.join(env.moon_dir, "moon.mod"),
        'name = "oracle/transpile"\n',
    )
    write_file(os.path.join(env.moon_dir, "acme", "moon.pkg"), "\n")
    write_file(os.path.join(env.moon_dir, "acme", "lib.mbt"), ACME_MOON_MBT)
    write_file(os.path.join(env.moon_dir, "ext", "moon.pkg"), "\n")
    write_file(os.path.join(env.moon_dir, "ext", "lib.mbt"), ACME_MOON_MBT)
    write_file(
        os.path.join(env.moon_dir, "shadow", "moon.pkg"),
        'import {\n  "oracle/transpile/acme",\n}\n',
    )
    shutil.copyfile(
        os.path.join(shadow_mbt_dir, "shadow_lib.mbt"),
        os.path.join(env.moon_dir, "shadow", "shadow_lib.mbt"),
    )
    write_file(
        os.path.join(env.moon_dir, "nomap", "moon.pkg"),
        'import {\n  "oracle/transpile/ext",\n}\n',
    )
    shutil.copyfile(
        os.path.join(nomap_mbt_dir, "nomap_lib.mbt"),
        os.path.join(env.moon_dir, "nomap", "nomap_lib.mbt"),
    )
    write_file(
        os.path.join(env.moon_dir, "m12", "moon.pkg"),
        'import {\n  "moonbitlang/core/cmp",\n  "moonbitlang/core/encoding/utf8",\n  "moonbitlang/core/json",\n  "moonbitlang/core/string",\n}\n',
    )
    # MoonBit 0.1.20261126 removed `x |> f(a, _, b)` partial-application syntax;
    # keep the legacy placeholder-pipe forms in `m12_mbt_src` so `mbt2pion` still
    # tests them, while normalizing only Moon's copy to the semantically identical
    # let-bound call (preserving left-to-right evaluation order on all Moon versions).
    m12_moon_src = M12_LIB_MBT
    for old, new in [
        ("let p1 = inc(4) |> take2(2, _)", "let p1 = { let __mbt_moon_p = inc(4); take2(2, __mbt_moon_p) }"),
        ("let p3 = step(1) |> combine3(step(2), _, step(3))", "let p3 = { let __mbt_moon_p = step(1); combine3(step(2), __mbt_moon_p, step(3)) }"),
        ("let r1 = 5 |> take2(__mbt_p_1, _)", "let r1 = { let __mbt_moon_p = 5; take2(__mbt_p_1, __mbt_moon_p) }"),
        ("let r2 = 6 |> sub_named(scale=3, _)", "let r2 = { let __mbt_moon_p = 6; sub_named(scale=3, __mbt_moon_p) }"),
    ]:
        assert old in m12_moon_src, f"expected legacy placeholder-pipe test line missing: {old}"
        m12_moon_src = m12_moon_src.replace(old, new, 1)
    write_file(os.path.join(env.moon_dir, "m12", "m12_lib.mbt"), m12_moon_src)
    write_file(
        os.path.join(env.moon_dir, "main", "moon.pkg"),
        'import {\n  "moonbitlang/core/env",\n  "oracle/transpile/acme",\n  "oracle/transpile/shadow",\n  "oracle/transpile/nomap",\n  "oracle/transpile/m12",\n}\n\npkgtype(kind: "executable")\n',
    )
    shutil.copyfile(
        os.path.join(env.mbt_src_dir, "oracle_lib.mbt"),
        os.path.join(env.moon_dir, "main", "oracle_lib.mbt"),
    )
    write_file(os.path.join(env.moon_dir, "main", "driver.mbt"), MOON_DRIVER_MBT)

    # 3. Build `mbt2pion` CLI
    rc, out, err, to, secs = run_cmd([env.pionc, "build", CLI_DIR, "-o", env.mbt2pion_bin])
    if rc != 0:
        print("SETUP FAILED: build mbt2pion (rc=%s)\n%s\n%s" % (rc, out[-2000:], err[-2000:]))
        return False
    print("setup ok   %-44s %.1fs" % ("pionc build tools/mbt2pion_cli", secs))

    # 4. Run `mbt2pion --mode publish` on `oracle_lib.mbt` and `shadow_lib.mbt` with real `tools/mbt_compat` + `acme`
    pion_shadow_dir = os.path.join(env.workdir, "pion_shadow")
    pion_shadow_src = os.path.join(pion_shadow_dir, "src")
    os.makedirs(pion_shadow_src, exist_ok=True)
    rc, out, err, to, secs = run_cmd([
        env.mbt2pion_bin,
        "--src", shadow_mbt_dir,
        "--out", pion_shadow_src,
        "--target", "native",
        "--mode", "publish",
        "--api-map", api_map_path,
        "--dep", "acme=" + pion_acme_dir,
        "--mbt-compat", COMPAT_DIR,
        "--pionc", env.pionc,
        "--mbt2pion-commit", "oracle-test",
        "--toolchain-lock", "oracle-lock",
        "--source-commit", "oracle-src",
    ])
    if rc != 0:
        print("SETUP FAILED: mbt2pion --mode publish shadow_lib.mbt (rc=%s)\n%s\n%s" % (rc, out[-2000:], err[-2000:]))
        return False
    write_file(
        os.path.join(pion_shadow_dir, "pion.toml"),
        '[package]\nname = "shadow"\nversion = "0.1.0"\n\n[dependencies]\nmbt_compat = { path = "%s" }\nacme = { path = "%s" }\n' % (COMPAT_DIR, pion_acme_dir),
    )

    # Transpile `nomap_lib.mbt` WITHOUT `--api-map` (Round 8 Astra P0-1 regression)
    pion_nomap_dir = os.path.join(env.workdir, "pion_nomap")
    pion_nomap_src = os.path.join(pion_nomap_dir, "src")
    os.makedirs(pion_nomap_src, exist_ok=True)
    rc, out, err, to, secs = run_cmd([
        env.mbt2pion_bin,
        "--src", nomap_mbt_dir,
        "--out", pion_nomap_src,
        "--target", "native",
        "--mode", "publish",
        "--dep", "ext=" + pion_ext_dir,
        "--mbt-compat", COMPAT_DIR,
        "--pionc", env.pionc,
        "--mbt2pion-commit", "oracle-test",
        "--toolchain-lock", "oracle-lock",
        "--source-commit", "oracle-src",
    ])
    if rc != 0:
        print("SETUP FAILED: mbt2pion --mode publish nomap_lib.mbt (rc=%s)\n%s\n%s" % (rc, out[-2000:], err[-2000:]))
        return False
    write_file(
        os.path.join(pion_nomap_dir, "pion.toml"),
        '[package]\nname = "nomap"\nversion = "0.1.0"\n\n[dependencies]\nmbt_compat = { path = "%s" }\next = { path = "%s" }\n' % (COMPAT_DIR, pion_ext_dir),
    )

    # Transpile `m12_lib.mbt` (Wave M1.2 Track A A.1-A.6 differential oracle)
    pion_m12_dir = os.path.join(env.workdir, "pion_m12")
    pion_m12_src = os.path.join(pion_m12_dir, "src")
    os.makedirs(pion_m12_src, exist_ok=True)
    rc, out, err, to, secs = run_cmd([
        env.mbt2pion_bin,
        "--src", m12_mbt_dir,
        "--out", pion_m12_src,
        "--target", "native",
        "--mode", "publish",
        "--recipes", m12_recipes_path,
        "--mbt-compat", COMPAT_DIR,
        "--pionc", env.pionc,
        "--mbt2pion-commit", "oracle-test",
        "--toolchain-lock", "oracle-lock",
        "--source-commit", "oracle-src",
    ])
    if rc != 0:
        print("SETUP FAILED: mbt2pion --mode publish m12_lib.mbt (rc=%s)\n%s\n%s" % (rc, out[-2000:], err[-2000:]))
        return False
    write_file(
        os.path.join(pion_m12_dir, "pion.toml"),
        '[package]\nname = "m12"\nversion = "0.1.0"\n\n[dependencies]\nmbt_compat = { path = "%s" }\n' % (COMPAT_DIR,),
    )

    pion_src = os.path.join(env.pion_dir, "src")
    os.makedirs(pion_src, exist_ok=True)
    rc, out, err, to, secs = run_cmd([
        env.mbt2pion_bin,
        "--src", env.mbt_src_dir,
        "--out", pion_src,
        "--target", "native",
        "--mode", "publish",
        "--api-map", api_map_path,
        "--dep", "acme=" + pion_acme_dir,
        "--mbt-compat", COMPAT_DIR,
        "--pionc", env.pionc,
        "--mbt2pion-commit", "oracle-test",
        "--toolchain-lock", "oracle-lock",
        "--source-commit", "oracle-src",
        "--report", os.path.join(env.workdir, "migration_report.json"),
        "--drift-ledger", os.path.join(env.workdir, "drift_ledger.json"),
    ])
    if rc != 0:
        print("SETUP FAILED: mbt2pion --mode publish (rc=%s)\n%s\n%s" % (rc, out[-2000:], err[-2000:]))
        return False
    print("setup ok   %-44s %.1fs" % ("mbt2pion --mode publish oracle_lib.mbt", secs))

    # 5. Wire generated `.pion` files with real `tools/mbt_compat` + `acme` + `shadow` + `nomap` + thin driver
    write_file(
        os.path.join(env.pion_dir, "pion.toml"),
        '[package]\nname = "mbt2pion_transpile_oracle"\nversion = "0.1.0"\n\n[dependencies]\nmbt_compat = { path = "%s" }\nacme = { path = "%s" }\nshadow = { path = "%s" }\nnomap = { path = "%s" }\nm12 = { path = "%s" }\n' % (COMPAT_DIR, pion_acme_dir, pion_shadow_dir, pion_nomap_dir, pion_m12_dir),
    )
    write_file(os.path.join(pion_src, "main.pion"), PION_DRIVER_PION)

    # 6. Pre-build MoonBit wasm-gc, Pion native, and Pion wasm32
    steps = [
        ([env.moon, "build", "--target", "wasm-gc"], env.moon_dir, "moon build --target wasm-gc"),
        ([env.pionc, "check", "--json", env.pion_dir], None, "pionc check transpiled pkg"),
        ([env.pionc, "build", env.pion_dir, "-o", os.path.join(env.workdir, "oracle_native")], None,
         "pionc build transpiled native"),
        ([env.pionc, "build", "--target", "wasm32", env.pion_dir, "-o",
          os.path.join(env.workdir, "oracle.wasm")], None, "pionc build transpiled wasm32"),
    ]
    for cmd, cwd, label in steps:
        rc, out, err, to, secs = run_cmd(cmd, cwd=cwd)
        if rc != 0:
            print("SETUP FAILED: %s (rc=%s)\n%s\n%s" % (label, rc, out[-2000:], err[-2000:]))
            return False
        print("setup ok   %-44s %.1fs" % (label, secs))
    return True


def run_moon(env, case):
    rc, out, err, to, _ = run_cmd([env.moon, "run", "--target", "wasm-gc", "main", "--", case],
                                  cwd=env.moon_dir)
    return (rc, out, err, to)


def run_pion(env, pkg_dir, target, case):
    cmd = [env.pionc, "run"]
    if target == "wasm32":
        cmd += ["--target", "wasm32"]
    cmd += [pkg_dir, "--", case]
    rc, out, err, to, _ = run_cmd(cmd)
    return (rc, out, err, to)


def run_suite(env, cases, jobs):
    results = {c: {} for c in cases}
    for target in ("native", "wasm32"):
        run_pion(env, env.pion_dir, target, cases[0])
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as ex:
        futs = {}
        for c in cases:
            futs[ex.submit(run_pion, env, env.pion_dir, "native", c)] = (c, "pion-native")
            futs[ex.submit(run_pion, env, env.pion_dir, "wasm32", c)] = (c, "pion-wasm32")
        for c in cases:
            results[c]["moon"] = run_moon(env, c)
        for f in concurrent.futures.as_completed(futs):
            c, eng = futs[f]
            results[c][eng] = f.result()
    return results


# Negative self-tests: dual-set validation (Opus P2-R1 + Astra P2):
# Every observed error class must be in `allowed_classes` (rejecting unrelated infra errors like
# MODULE_NOT_FOUND or empty runs!), AND all `required_classes` must be observed!
MUTANTS = [
    ("drop-assertion", "guard", "main.pion",
     'check(w, "guard.val_false", g1 == 17)\n', "",
     {"assertion_id_mismatch", "assertion_count_mismatch"},
     {"assertion_id_mismatch", "assertion_count_mismatch"}),
    ("bypass-utf16-len", "utf16", "oracle_lib.pion",
     "mbt_compat::utf16_len(s)", "s.length()",
     {"unexpected_output", "trace_mismatch"},
     {"unexpected_output", "outcome_mismatch", "trace_mismatch", "assertion_id_mismatch", "assertion_count_mismatch"}),
    ("bypass-div-checked", "div_i32_rt_zero", "oracle_lib.pion",
     "mbt_compat::div_checked_i32(a, b)", "(a / b)",
     {"hard_fail:raw-wasm-trap", "outcome_mismatch"},
     {"hard_fail:raw-wasm-trap", "hard_fail:SIGFPE", "outcome_mismatch", "trace_mismatch"}),
    ("bypass-double-fmt", "double_fmt", "oracle_lib.pion",
     "mbt_compat::double_to_string(d)", "d.to_string()",
     {"unexpected_output", "trace_mismatch"},
     {"unexpected_output", "outcome_mismatch", "trace_mismatch", "assertion_id_mismatch", "assertion_count_mismatch"}),
]


def error_classes(errs):
    classes = set()
    for e in errs:
        if "MODULE_NOT_FOUND" in e:
            classes.add("infra:module_not_found")
        elif "hard fail raw-wasm-trap" in e:
            classes.add("hard_fail:raw-wasm-trap")
        elif "hard fail SIGFPE" in e:
            classes.add("hard_fail:SIGFPE")
        elif "hard fail " in e:
            classes.add("hard_fail:other")
        elif "executed nothing" in e:
            classes.add("empty_run")
        elif "unexpected output" in e:
            classes.add("unexpected_output")
        elif "outcome " in e:
            classes.add("outcome_mismatch")
        elif "trace differs" in e:
            classes.add("trace_mismatch")
        elif "assertion ids differ" in e:
            classes.add("assertion_id_mismatch")
        elif "assertions executed, expected" in e:
            classes.add("assertion_count_mismatch")
        else:
            classes.add("unknown")
    return classes


def mutant_detected(errs, required_classes, allowed_classes):
    got = error_classes(errs)
    if not got:
        return False, got
    if not got.issubset(allowed_classes):
        return False, got
    if not required_classes.issubset(got):
        return False, got
    return True, got


def make_mutant(env, name, rel_file, old, new):
    d = os.path.join(env.workdir, "mutant_" + name)
    shutil.copytree(env.pion_dir, d)
    p = os.path.join(d, "src", rel_file)
    with open(p, encoding="utf-8") as f:
        s = f.read()
    if s.count(old) < 1:
        raise RuntimeError("mutant %s: anchor %r not found in %s" % (name, old, rel_file))
    with open(p, "w", encoding="utf-8") as f:
        f.write(s.replace(old, new, 1))
    return d


def classifier_selftest():
    problems = []
    probes = [
        ("pion-native", 139, "", "", False, "HARD:SIGSEGV"),
        ("pion-native", 136, "", "", False, "HARD:SIGFPE"),
        ("pion-native", -8, "", "", False, "HARD:SIGFPE"),
        ("pion-native", None, "", "", True, "HARD:timeout"),
        ("pion-wasm32", 1, "", "RuntimeError: divide by zero\n", False,
         "HARD:raw-wasm-trap(divide by zero)"),
        ("pion-native", 134, "", "pion panic at ./x.pion:3: divide by zero\n", False,
         "panic:div_zero"),
        ("moon", 1, "", "RuntimeError: remainder by zero\n", False, "panic:rem_zero"),
    ]
    for eng, rc, out, err, to, want in probes:
        got = classify(eng, rc, out, err, to)
        if got != want:
            problems.append("classify(%s, rc=%s) = %s, want %s" % (eng, rc, got, want))
    empty = {e: (0, "", "", False) for e in ENGINES}
    errs, _ = evaluate("guard", empty)
    if not any("executed nothing" in e for e in errs):
        problems.append("empty run was not rejected")
    # Opus P2-R1 + Astra P2: MODULE_NOT_FOUND + empty output must NEVER count as a mutant detection!
    infra_res = {
        "moon": (0, "T val_false=17\nA guard.val_false\n", "", False),
        "pion-native": (1, "", "Error: MODULE_NOT_FOUND\n", False),
        "pion-wasm32": (1, "", "Error: MODULE_NOT_FOUND\n", False),
    }
    infra_errs, _ = evaluate("guard", infra_res)
    det, _ = mutant_detected(infra_errs, {"assertion_id_mismatch"}, {"assertion_id_mismatch", "assertion_count_mismatch"})
    if det:
        problems.append("MODULE_NOT_FOUND infra error was falsely counted as mutant detection")
    # Astra Round 3 P1-3: `hard_fail:other` (e.g. SIGSEGV) must still be rejected by `bypass-div-checked`!
    segv_res = {
        "moon": (1, "T start=1\n", "RuntimeError: divide by zero\n", False),
        "pion-native": (139, "T start=1\n", "", False),
        "pion-wasm32": (1, "T start=1\n", "RuntimeError: divide by zero\n", False),
    }
    segv_errs, _ = evaluate("div_i32_rt_zero", segv_res)
    det_segv, _ = mutant_detected(
        segv_errs,
        {"hard_fail:raw-wasm-trap", "outcome_mismatch"},
        {"hard_fail:raw-wasm-trap", "hard_fail:SIGFPE", "outcome_mismatch", "trace_mismatch"},
    )
    if det_segv:
        problems.append("SIGSEGV (hard_fail:other) was falsely accepted by bypass-div-checked")
    return problems


def self_test(env, moon_results):
    print("\n== negative self-test (every mutant must turn oracle RED with exact failure class)")
    ok = True
    for p in classifier_selftest():
        print("SELFTEST FAIL  classifier: " + p)
        ok = False
    if ok:
        print("selftest ok    classifier hard-fails SIGSEGV/timeout/raw-wasm-trap/empty-run and rejects MODULE_NOT_FOUND as detection")
    for name, case, rel_file, old, new, req_cls, allow_cls in MUTANTS:
        d = make_mutant(env, name, rel_file, old, new)
        res = {
            "moon": moon_results[case],
            "pion-native": run_pion(env, d, "native", case),
            "pion-wasm32": run_pion(env, d, "wasm32", case),
        }
        errs, _ = evaluate(case, res)
        detected, got_cls = mutant_detected(errs, req_cls, allow_cls)
        if detected:
            print("selftest ok    mutant %-20s on %-18s -> red %s" % (name, case, sorted(got_cls)))
        else:
            print("SELFTEST FAIL  mutant %-20s on %-18s got=%s req=%s allow=%s err=%s" % (
                name, case, sorted(got_cls), sorted(req_cls), sorted(allow_cls), errs[:2]))
            ok = False
    return ok


def emit_ci_golden(pionc, out_dir):
    """Single source of truth for CI cross-host golden generation (Astra Round 8 P0-2)."""
    import hashlib
    workdir = tempfile.mkdtemp(prefix="mbt2pion_ci_golden_")
    try:
        mbt_src_dir = os.path.join(workdir, "src")
        write_file(os.path.join(mbt_src_dir, "oracle_lib.mbt"), ORACLE_LIB_MBT)
        pion_acme_dir = os.path.join(workdir, "pion_acme")
        write_file(
            os.path.join(pion_acme_dir, "pion.toml"),
            '[package]\nname = "acme"\nversion = "0.1.0"\n',
        )
        write_file(os.path.join(pion_acme_dir, "src", "lib.pion"), ACME_PION_SRC)
        api_map_path = os.path.join(workdir, "acme_api_map.json")
        write_file(api_map_path, ACME_API_MAP_JSON)
        cli_bin = os.path.join(workdir, "mbt2pion")
        rc, out, err, to, secs = run_cmd([pionc, "build", CLI_DIR, "-o", cli_bin])
        if rc != 0:
            print("CI GOLDEN FAILED: build mbt2pion (rc=%s)\n%s\n%s" % (rc, out[-2000:], err[-2000:]))
            return 1
        os.makedirs(out_dir, exist_ok=True)
        rc, out, err, to, secs = run_cmd([
            cli_bin,
            "--src", mbt_src_dir,
            "--out", out_dir,
            "--target", "native",
            "--mode", "publish",
            "--api-map", api_map_path,
            "--dep", "acme=" + pion_acme_dir,
            "--mbt-compat", COMPAT_DIR,
            "--pionc", pionc,
            "--mbt2pion-commit", "ci-parity",
            "--toolchain-lock", "ci-lock",
            "--source-commit", "ci-src",
        ])
        if rc != 0:
            print("CI GOLDEN FAILED: mbt2pion publish (rc=%s)\n%s\n%s" % (rc, out[-2000:], err[-2000:]))
            return 1
        got_files = sorted(os.listdir(out_dir))
        expected_files = ["00_init_order.pion", "mbt2pion_abi.json", "oracle_lib.pion"]
        if got_files != expected_files:
            print("CI GOLDEN FAILED: expected files %s, got %s" % (expected_files, got_files))
            return 1
        for fname in expected_files:
            fpath = os.path.join(out_dir, fname)
            data = open(fpath, "rb").read()
            if len(data) == 0:
                print("CI GOLDEN FAILED: empty output file %s" % fname)
                return 1
            print("ci-golden ok  %-22s sha256=%s (%d bytes)" % (
                fname, hashlib.sha256(data).hexdigest(), len(data)))
        return 0
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--no-self-test", action="store_true")
    ap.add_argument("--jobs", type=int, default=6)
    ap.add_argument("--pionc", default="")
    ap.add_argument("--report", default="")
    ap.add_argument("--case", action="append", default=[])
    ap.add_argument("--emit-ci-golden", default="")
    args = ap.parse_args()

    pionc = args.pionc or os.environ.get("PIONC", "") or find_tool("pionc", ["~/.pion/bin"])
    if args.emit_ci_golden:
        if not pionc:
            print("missing tool: pionc=%s" % (pionc,))
            return 2
        return emit_ci_golden(pionc, args.emit_ci_golden)

    moon = find_tool("moon", ["~/.moon/bin"])
    node = shutil.which("node")
    if not moon or not pionc or not node:
        print("missing tool: moon=%s pionc=%s node=%s" % (moon, pionc, node))
        return 2
    for c in args.case:
        if c not in CASES:
            print("unknown case " + c)
            return 2
    cases = args.case or sorted(CASES)
    workdir = tempfile.mkdtemp(prefix="mbt2pion_transpile_oracle_")
    env = Env(moon, pionc, workdir)
    try:
        if not prepare(env):
            return 1
        t0 = time.time()
        results = run_suite(env, cases, args.jobs)
        print("\n== transpile differential oracle: %d cases x %d engines (%.1fs)" %
              (len(cases), len(ENGINES), time.time() - t0))
        failed = 0
        total_asserts = 0
        total_traces = 0
        report = []
        for c in cases:
            errs, parsed = evaluate(c, results[c])
            cls = parsed["moon"][0]
            n_t = len(parsed["moon"][1])
            n_a = len(parsed["moon"][2])
            total_traces += n_t
            total_asserts += n_a
            status = "PASS" if not errs else "FAIL"
            print("%s %-22s outcome=%-16s traces=%-3d asserts=%-2d (moon=pion-native=pion-wasm32)"
                  % (status, c, cls, n_t, n_a) if not errs else "%s %s" % (status, c))
            for e in errs:
                print("     " + e)
            if errs:
                failed += 1
            report.append({
                "case": c,
                "ok": not errs,
                "outcome": {e: parsed[e][0] for e in ENGINES},
                "traces": n_t,
                "asserts": parsed["moon"][2],
                "errors": errs,
            })
        if total_asserts == 0:
            print("HARD FAIL: 0 assertions executed")
            failed += 1
        print("\nsummary: %d/%d cases identical on moon wasm-gc, pion native, pion wasm32; "
              "%d trace lines and %d assertions per engine" %
              (len(cases) - failed, len(cases), total_traces, total_asserts))
        ok = failed == 0
        if not args.no_self_test:
            moon_results = {c: results[c]["moon"] for c in cases}
            for m in MUTANTS:
                if m[1] not in moon_results:
                    moon_results[m[1]] = run_moon(env, m[1])
            ok = self_test(env, moon_results) and ok
        if args.report:
            with open(args.report, "w", encoding="utf-8") as f:
                json.dump({"ok": ok, "cases": report}, f, indent=1)
        print("\nTRANSPILE ORACLE " + ("GREEN" if ok else "RED"))
        return 0 if ok else 1
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
