#!/usr/bin/env python3
"""Deterministic RC lifetime adversarial shape generator for scripts/fuzz-pir-oracle.sh.

Covers 7 shape families plus a fixed regression case (`owned_anchor`), where
every generated function must return 1066 (0x42 == 66):
  - wa:    wide Result/Option alias (A) x re-test (T) x hold (B) x place (W)
  - own:   match yielding a new owned enum/tuple (D) x hold (B) x use-up (T) x alloc (box/buf) x place (W)
  - k:     diverse scrutinee kinds (K) x hold/alias (B) x re-test (T) x place (W) x alloc (buf/same)
  - sink:  payload escapes through a side-effect sink (Q) x kind (K) x match form (M) x place (W)
  - chain: scrutinee produced by another match/if (C) x hold/alias (B) x re-test (T) x source re-test (T0)
  - bce:   wa / own / k sweeps nested inside a counted bounds-check-versioned loop
  - cont:  container payload (array/struct/mut-struct/map/enum/tuple) partial borrow (K x P x B x T x W)
  - owned_anchor (fixed regression): match over a wide scrutinee yielding a new owned tuple/enum
"""

from __future__ import annotations

import argparse
import itertools
import os
import random
import sys
from typing import Callable, List, Optional, Sequence, Tuple

PRE_BASE = """enum Payload {
  Empty
  Buf(Bytes)
  Code(Int)
}

struct Hold {
  p : Payload
  k : Int
}

fn make_buf(n : Int, v : Byte) -> Bytes {
  let b = Bytes::new(n)
  b[0] = v
  b[n - 1] = v
  b
}

fn mkr(n : Int, v : Byte) -> Result[Payload, Int] {
  if n < 0 { return Err(-1) }
  let b = make_buf(n, v)
  let mut s = 0
  let mut i = 0
  while i < 2 { s = s + b[i].to_int(); i = i + 1 }
  if s < 0 { return Err(-2) }
  Ok(Payload::Buf(b))
}

fn mko(n : Int, v : Byte) -> Option[Payload] {
  if n < 0 { return None }
  let b = make_buf(n, v)
  let mut s = 0
  let mut i = 0
  while i < 2 { s = s + b[i].to_int(); i = i + 1 }
  if s < 0 { return None }
  Some(Payload::Buf(b))
}

fn rd(p : Payload) -> Int {
  match p { Payload::Buf(b) => b[0].to_int(); Payload::Code(c) => c; Payload::Empty => 0 }
}
"""

PRE_OWN = PRE_BASE + """
enum State {
  Idle
  Loaded(Bytes)
  Failed(Int)
}

struct Keep {
  mut s : State
}

struct KeepT {
  mut t : (Bytes, Int)
}

struct HoldS {
  s : State
  k : Int
}

fn mks(n : Int, v : Byte) -> State {
  if n < 0 { return State::Idle }
  State::Loaded(make_buf(n, v))
}

fn mkt(n : Int, v : Byte) -> (Bytes, Int) {
  let b = make_buf(n, v)
  let mut s = 0
  let mut i = 0
  while i < 2 { s = s + b[i].to_int(); i = i + 1 }
  (b, s)
}

fn sb(s : State) -> Int {
  match s { State::Loaded(b) => b[0].to_int(); State::Idle => 0; State::Failed(_) => 0 }
}
"""

PRE_K = PRE_OWN + r"""
enum Multi {
  Nil
  Buf(Bytes)
  Pair(Int64, Int64)
  Rec(Bytes, Int)
}

val struct VS {
  a : Int64
  b : Int64
  c : Int64
}

fn chk(b : Bytes) -> Bool {
  let mut s = 0
  let mut i = 0
  while i < 2 { s = s + b[i].to_int(); i = i + 1 }
  s < 0
}

fn mk_rb(n : Int, v : Byte) -> Result[Bytes, Int] {
  if n < 0 { return Err(-1) }
  let b = make_buf(n, v)
  if chk(b) { return Err(-2) }
  Ok(b)
}
fn mk_rs(n : Int, v : Byte) -> Result[String, Int] {
  if n < 0 { return Err(-1) }
  Ok("abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" + v.to_int().to_string())
}
fn mk_ob(n : Int, v : Byte) -> Option[Bytes] {
  if n < 0 { return None }
  let b = make_buf(n, v)
  if chk(b) { return None }
  Some(b)
}
fn mk_os(n : Int, v : Byte) -> Option[String] {
  if n < 0 { return None }
  Some("abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" + v.to_int().to_string())
}
fn mk_rps(n : Int, v : Byte) -> Result[Payload, String] {
  if n < 0 { return Err("neg") }
  let b = make_buf(n, v)
  if chk(b) { return Err("bad" + n.to_string()) }
  Ok(Payload::Buf(b))
}
fn mk_rip(n : Int, v : Byte) -> Result[Int, Payload] {
  if n < 0 { return Ok(-1) }
  let b = make_buf(n, v)
  if chk(b) { return Ok(-2) }
  Err(Payload::Buf(b))
}
fn mk_rbp(n : Int, v : Byte) -> Result[Bytes, Payload] {
  if n < 0 { return Ok(make_buf(8, v)) }
  let b = make_buf(n, v)
  if chk(b) { return Ok(b) }
  Err(Payload::Buf(b))
}
fn mk_rpp(n : Int, v : Byte) -> Result[Payload, Payload] {
  if n < 0 { return Err(Payload::Empty) }
  let b = make_buf(n, v)
  if chk(b) { return Err(Payload::Buf(b)) }
  Ok(Payload::Buf(b))
}
fn mk_pbox(n : Int, v : Byte) -> Payload {
  if n < 0 { return Payload::Empty }
  Payload::Buf(make_buf(n, v))
}
fn mk_rpx(n : Int, v : Byte) -> Result[Payload, Int] {
  if n < 0 { return Err(-1) }
  let p = mk_pbox(n, v)
  let mut s = 0
  let mut i = 0
  while i < 2 { s = s + rd(p); i = i + 1 }
  if s < 0 { return Err(-2) }
  Ok(p)
}
fn mk_opx(n : Int, v : Byte) -> Option[Payload] {
  if n < 0 { return None }
  let p = mk_pbox(n, v)
  let mut s = 0
  let mut i = 0
  while i < 2 { s = s + rd(p); i = i + 1 }
  if s < 0 { return None }
  Some(p)
}
fn mk_rm(n : Int, v : Byte) -> Result[Multi, Int] {
  if n < 0 { return Err(-1) }
  let b = make_buf(n, v)
  if chk(b) { return Ok(Multi::Pair(1L, 2L)) }
  Ok(Multi::Buf(b))
}
fn mk_rm2(n : Int, v : Byte) -> Result[Multi, Int] {
  if n < 0 { return Err(-1) }
  let b = make_buf(n, v)
  if chk(b) { return Ok(Multi::Pair(1L, 2L)) }
  Ok(Multi::Rec(b, 5))
}
fn mk_om(n : Int, v : Byte) -> Option[Multi] {
  if n < 0 { return None }
  let b = make_buf(n, v)
  if chk(b) { return Some(Multi::Nil) }
  Some(Multi::Buf(b))
}
fn mk_rvs(n : Int, v : Byte) -> Result[VS, String] {
  if n < 0 { return Err("neg" + n.to_string()) }
  Ok(VS::{ a: v.to_int().to_int64(), b: n.to_int64(), c: 3L })
}
fn mk_otu(n : Int, v : Byte) -> Option[(Int64, Int64, Int64)] {
  if n < 0 { return None }
  Some((v.to_int().to_int64(), n.to_int64(), 3L))
}
fn rm(p : Multi) -> Int {
  match p { Multi::Buf(b) => b[0].to_int(); Multi::Rec(b, _) => b[0].to_int(); Multi::Pair(_, _) => 1; Multi::Nil => 0 }
}
fn rs(s : String) -> Int { s.length() * 1000 + (if s.ends_with("66") { 66 } else { 1 }) - s.length() * 1000 }
"""

PRE_SINK = PRE_K + r"""
struct CellP { mut v : Payload }
struct CellM { mut v : Multi }
struct CellB { mut v : Bytes }
struct CellS { mut v : String }
struct CellV { mut v : VS }
struct CellT { mut v : (Int64, Int64, Int64) }
struct CellF { mut f : () -> Int }

fn idp(p : Payload) -> Payload { p }
fn idm(p : Multi) -> Multi { p }
fn idb(p : Bytes) -> Bytes { p }
fn ids(p : String) -> String { p }
fn idv(p : VS) -> VS { p }
fn idt(p : (Int64, Int64, Int64)) -> (Int64, Int64, Int64) { p }
"""

PRE_BCE = PRE_SINK + """
fn ones(n : Int) -> Array[Int] {
  let a : Array[Int] = []
  let mut i = 0
  while i < n { a.push(1); i = i + 1 }
  a
}
"""

PRE_CONT = PRE_BASE + r"""
struct Rec {
  b : Bytes
  k : Int
}

struct MRec {
  mut b : Bytes
  xs : Array[Bytes]
}

enum Node {
  Nil
  Many(Array[Bytes])
  One(Rec)
  Mut(MRec)
}

fn mk_arr(n : Int, v : Byte) -> Array[Bytes] {
  let a : Array[Bytes] = []
  a.push(make_buf(n, b'\x01'))
  a.push(make_buf(n, v))
  a
}
fn mk_rec(n : Int, v : Byte) -> Rec { Rec::{ b: make_buf(n, v), k: n } }
fn mk_mrec(n : Int, v : Byte) -> MRec { MRec::{ b: make_buf(n, v), xs: mk_arr(n, v) } }
fn mk_map(n : Int, v : Byte) -> Map[Int, Bytes] {
  let m : Map[Int, Bytes] = Map([])
  m.set(1, make_buf(n, v))
  m
}
fn mk_ra(n : Int, v : Byte) -> Result[Array[Bytes], Int] { if n < 0 { return Err(-1) }
  Ok(mk_arr(n, v)) }
fn mk_oa(n : Int, v : Byte) -> Option[Array[Bytes]] { if n < 0 { return None }
  Some(mk_arr(n, v)) }
fn mk_rr(n : Int, v : Byte) -> Result[Rec, Int] { if n < 0 { return Err(-1) }
  Ok(mk_rec(n, v)) }
fn mk_or(n : Int, v : Byte) -> Option[Rec] { if n < 0 { return None }
  Some(mk_rec(n, v)) }
fn mk_rm(n : Int, v : Byte) -> Result[MRec, Int] { if n < 0 { return Err(-1) }
  Ok(mk_mrec(n, v)) }
fn mk_rmap(n : Int, v : Byte) -> Result[Map[Int, Bytes], Int] { if n < 0 { return Err(-1) }
  Ok(mk_map(n, v)) }
fn mk_rna(n : Int, v : Byte) -> Result[Node, Int] { if n < 0 { return Err(-1) }
  Ok(Node::Many(mk_arr(n, v))) }
fn mk_ona(n : Int, v : Byte) -> Option[Node] { if n < 0 { return None }
  Some(Node::Many(mk_arr(n, v))) }
fn mk_rnr(n : Int, v : Byte) -> Result[Node, Int] { if n < 0 { return Err(-1) }
  Ok(Node::One(mk_rec(n, v))) }
fn mk_rnm(n : Int, v : Byte) -> Result[Node, Int] { if n < 0 { return Err(-1) }
  Ok(Node::Mut(mk_mrec(n, v))) }
fn mk_na(n : Int, v : Byte) -> Node { if n < 0 { return Node::Nil }
  Node::Many(mk_arr(n, v)) }
fn mk_nr(n : Int, v : Byte) -> Node { if n < 0 { return Node::Nil }
  Node::One(mk_rec(n, v)) }
fn mk_nm(n : Int, v : Byte) -> Node { if n < 0 { return Node::Nil }
  Node::Mut(mk_mrec(n, v)) }
fn mk_ta(n : Int, v : Byte) -> (Array[Bytes], Int) { (mk_arr(n, v), n) }
fn mk_tr(n : Int, v : Byte) -> (Rec, Int) { (mk_rec(n, v), n) }
fn mk_tm(n : Int, v : Byte) -> (MRec, Int) { (mk_mrec(n, v), n) }
fn mk_ata(n : Int, v : Byte) -> Result[(Array[Bytes], Int), Int] { if n < 0 { return Err(-1) }
  Ok((mk_arr(n, v), n)) }
"""

# --- Family wa: wide scrutinee alias x re-test x hold x place ---
WA_A = {
    "match": "let item = match r { {OK}(p) => p; {BAD} => return {RET} }",
    "try": "let item = r?",
    "rev": "let item = match r { {BAD} => return {RET}; {OK}(p) => p }",
    "ifmatch": "let item = if n > 0 { match r { {OK}(p) => p; {BAD} => return {RET} } } else { return {RET} }",
    "iftry": "let item = if n > 0 { r? } else { return {RET} }",
    "iftry2": "let item = if n > 0 { r? } else { Payload::Empty }",
    "block": "let item = { let t = r?; t }",
    "nested": "let item = match n { 0 => return {RET}; _ => match r { {OK}(p) => p; {BAD} => return {RET} } }",
    "guardarm": "let item = match r { {OK}(p) if n > 0 => p; {OK}(_) => return {RET}; {BAD} => return {RET} }",
    "armstmt": 'let item = match r { {OK}(p) => { log.write_string("x"); p }; {BAD} => return {RET} }',
    "armlet": "let item = match r { {OK}(p) => { let q = p; q }; {BAD} => return {RET} }",
    "name2": "let r2 = r\n  let item = r2?",
    "split": "let item = match r { {OK}(Payload::Empty) => return {RET}; {OK}(p) => p; {BAD} => return {RET} }",
    "mixed": "let item = match r { {OK}(p) => p; {BAD} => Payload::Empty }",
    "ifis": "let item = if r is {OK}(p) { p } else { return {RET} }",
    "ifis2": "let item = if r is {OK}(p) { p } else { Payload::Empty }",
    "iflet": "let item = if let {OK}(p) = r { p } else { return {RET} }",
    "guard": "guard r is {OK}(item) else { return {RET} }",
    "tuple": "let item = match (r, n) { ({OK}(p), _) => p; (_, _) => return {RET} }",
    "tuple2": "let item = match (r, n) { ({OK}(p), 0) => p; ({OK}(p), _) => p; (_, _) => return {RET} }",
    "tupelt": "let pr = (r?, n)\n  let item = pr.0",
    "tupdes": "let (item, _m) = match r { {OK}(p) => (p, 1); {BAD} => return {RET} }",
    "unwrapor": "let item = r.unwrap_or(Payload::Empty)",
    "mutdst": "let mut item = r?\n  if n < 0 { item = Payload::Empty }",
    "orelse": "let item = match r { {OK}(Payload::Buf(b)) => Payload::Buf(b); {OK}(p) => p; {BAD} => return {RET} }",
    "two": "let item0 = r?\n  let item = match r { {OK}(p) => p; {BAD} => return {RET} }\n  log.write_string(rd(item0).to_string())",
}

WA_T = {
    "match": "let ok = match r { {OK}(_) => 1; {BAD} => 0 }",
    "is": "let ok = if r is {OK}(_) { 1 } else { 0 }",
    "stmt": 'match r { {OK}(_) => log.write_string("k"); {BAD} => log.write_string("e") }\n  let ok = 1',
    "inner": "let ok = match r { {OK}(Payload::Buf(b)) => if b.length() == n { 1 } else { 0 }; {OK}(_) => 0; {BAD} => 0 }",
    "copy": "let ok = match (match r { {OK}(q) => q; {BAD} => return {RET} }) { Payload::Buf(_) => 1; _ => 0 }",
    "again": "let dup = match r { {OK}(q) => q; {BAD} => return {RET} }\n  let ok = match dup { Payload::Buf(_) => 1; _ => 0 }",
    "tup": "let ok = match (r, 1) { ({OK}(_), k) => k; (_, _) => 0 }",
    "tupdst": "let (ob, ok) = match r { {OK}(Payload::Buf(b)) => (b, 1); {OK}(_) => (make_buf(8, b'\\x01'), 0); {BAD} => return {RET} }\n  log.write_string(ob[0].to_int().to_string())",
    "bytes": "let ob = match r { {OK}(Payload::Buf(b)) => b; {OK}(_) => make_buf(8, b'\\x01'); {BAD} => return {RET} }\n  let ok = if ob.length() == n { 1 } else { 0 }",
    "none": "let ok = 1",
    "isok": "let ok = if r.{ISOK}() { 1 } else { 0 }",
    "try": "let ok = match r? { Payload::Buf(_) => 1; _ => 0 }",
}

WA_B = {
    "plain": ("", "match item { Payload::Buf(b) => b[0].to_int(); Payload::Code(c) => c; Payload::Empty => 0 }"),
    "name": ("let j = item", "match j { Payload::Buf(b) => b[0].to_int(); Payload::Code(c) => c; Payload::Empty => 0 }"),
    "pair": ("let h = (item, n)", "match h { (Payload::Buf(b), _) => b[0].to_int(); (_, _) => 0 }"),
    "clo": ("let f = fn(i : Int) -> Int { match item { Payload::Buf(b) => b[i].to_int(); Payload::Code(c) => c; Payload::Empty => 0 } }", "f(0)"),
    "hold": ("let h = Hold::{ p: item, k: n }", "rd(h.p)"),
    "some": ("let h = Some(item)", "match h { Some(Payload::Buf(b)) => b[0].to_int(); _ => 0 }"),
    "bytes": ("let by = match item { Payload::Buf(b) => b; _ => return {RET} }", "by[0].to_int()"),
    "call": ("", "rd(item)"),
}

WA_W = {
    "fn": ("", ""),
    "if": ("if n > 0 {", "}"),
    "loop": ("let mut z = 0\n  while z < 2 {\n  z = z + 1", "}"),
    "arm": ("match n { 0 => (); _ => {", "} }"),
}

BCE_PRE = "let bnd = 3 + n / 64\n  let xs = ones(bnd)\n  let mut z = 0\n  while z < xs.length() {\n  let x = xs[z]"
BCE_POST = "acc = acc + x - 1\n  z = z + 1\n  }"


def emit_wa(kind: str, a: str, t: str, b: str, w: str, w_map=WA_W) -> Tuple[str, str]:
    d = (
        {"OK": "Ok", "BAD": "Err(_)", "RET": "Err(-7)", "ISOK": "is_ok"}
        if kind == "R"
        else {"OK": "Some", "BAD": "None", "RET": "None", "ISOK": "is_some"}
    )

    def sub(x: str) -> str:
        for k, v in d.items():
            x = x.replace("{" + k + "}", v)
        return x

    name = f"w_{kind}_{a}_{t}_{b}_{w}"
    pre, post = w_map[w]
    mk = "mkr" if kind == "R" else "mko"
    ret = "Result[Int, Int]" if kind == "R" else "Option[Int]"
    body = [f"fn {name}(n : Int, log : StringBuilder) -> {ret} {{"]
    if w != "fn":
        body.append("  let mut acc = 0")
    if pre:
        body.append("  " + pre)
    body.append(f"  let r = {mk}(n, b'\\x42')")
    body.append("  " + sub(WA_A[a]))
    if WA_B[b][0]:
        body.append("  " + sub(WA_B[b][0]))
    body.append("  " + sub(WA_T[t]))
    body.append("  let other = make_buf(n, b'\\x77')")
    body.append("  let got = " + sub(WA_B[b][1]))
    val = "ok * 1000 + got + (other[0].to_int() - 0x77)"
    if w == "fn":
        body.append(f"  {d['OK']}({val})")
    else:
        body.append(f"  acc = {val}")
        body.append("  " + post)
        body.append(f"  {d['OK']}(acc)")
    body.append("}")
    return name, "\n".join(body)


# --- Family own: match yielding a new owned value x hold x use-up ---
OWN_D = {
    "st3": ("S", "let v = match r { {OK}(Payload::Buf(b)) => State::Loaded(b); {OK}(_) => State::Idle; {BAD} => State::Failed(1) }"),
    "st1": ("S", "let v = match r { {OK}(Payload::Buf(b)) => State::Loaded(b); {OK}(_) => return {RET}; {BAD} => return {RET} }"),
    "stnew": ("S", "let v = match r { {OK}(Payload::Buf(b)) => mks(b.length(), b'\\x42'); {OK}(_) => State::Idle; {BAD} => State::Idle }"),
    "stis": ("S", "let v = if r is {OK}(Payload::Buf(b)) { State::Loaded(b) } else { State::Idle }"),
    "pmix": ("P", "let v = match r { {OK}(p) => p; {BAD} => Payload::Empty }"),
    "pnew": ("P", "let v = match r { {OK}(Payload::Buf(b)) => Payload::Buf(b); {OK}(_) => Payload::Empty; {BAD} => Payload::Empty }"),
    "tnew": ("T", "let v = match r { {OK}(Payload::Buf(b)) => (make_buf(b.length(), b'\\x42'), b.length()); {OK}(_) => (make_buf(8, b'\\x01'), 0); {BAD} => return {RET} }"),
    "tbuf": ("T", "let v = match r { {OK}(Payload::Buf(b)) => (b, b.length()); {OK}(_) => (make_buf(8, b'\\x01'), 0); {BAD} => return {RET} }"),
    "tcall": ("T", "let v = match r { {OK}(Payload::Buf(b)) => mkt(b.length(), b'\\x42'); {OK}(_) => mkt(8, b'\\x01'); {BAD} => return {RET} }"),
}

OWN_B = {
    "S": {
        "clo": ("let f = fn(i : Int) -> Int { match v { State::Loaded(b) => b[i].to_int(); _ => 0 } }", "f(0)"),
        "pair": ("let h = (v, n)", "match h { (State::Loaded(b), _) => b[0].to_int(); (_, _) => 0 }"),
        "hold": ("let h = HoldS::{ s: v, k: n }", "sb(h.s)"),
        "some": ("let h = Some(v)", "match h { Some(State::Loaded(b)) => b[0].to_int(); _ => 0 }"),
        "name": ("let j = v", "sb(j)"),
        "arr": ("let h = [v]", "sb(h[0])"),
    },
    "P": {
        "clo": ("let f = fn(i : Int) -> Int { match v { Payload::Buf(b) => b[i].to_int(); _ => 0 } }", "f(0)"),
        "pair": ("let h = (v, n)", "match h { (Payload::Buf(b), _) => b[0].to_int(); (_, _) => 0 }"),
        "hold": ("let h = Hold::{ p: v, k: n }", "rd(h.p)"),
        "some": ("let h = Some(v)", "match h { Some(Payload::Buf(b)) => b[0].to_int(); _ => 0 }"),
        "name": ("let j = v", "rd(j)"),
    },
    "T": {
        "elt": ("let e = v.0", "e[0].to_int()"),
        "clo": ("let f = fn(i : Int) -> Int { v.0[i].to_int() }", "f(0)"),
        "pair": ("let h = (v, n)", "match h { ((b, _), _) => b[0].to_int() }"),
        "view": ("let e = v.0.view(0, 4)", "e[0].to_int()"),
        "elt2": ("let e = v.0\n  let g = e", "g[0].to_int()"),
        "cloe": ("let e = v.0\n  let f = fn(i : Int) -> Int { e[i].to_int() }", "f(0)"),
    },
}

OWN_T = {
    "S": {
        "match": "let ok = match v { State::Loaded(_) => 1; State::Idle => 0; State::Failed(_) => 0 }",
        "is": "let ok = if v is State::Loaded(_) { 1 } else { 0 }",
        "stmt": 'match v { State::Loaded(_) => log.write_string("k"); _ => log.write_string("e") }\n  let ok = 1',
        "move": "let q = Keep::{ s: v }\n  q.s = State::Idle\n  let ok = if q.s is State::Idle { 1 } else { 0 }",
        "none": "let ok = 1",
    },
    "P": {
        "match": "let ok = match v { Payload::Buf(_) => 1; _ => 0 }",
        "is": "let ok = if v is Payload::Buf(_) { 1 } else { 0 }",
        "stmt": 'match v { Payload::Buf(_) => log.write_string("k"); _ => log.write_string("e") }\n  let ok = 1',
        "none": "let ok = 1",
    },
    "T": {
        "match": "let ok = match v { (_, k) => if k > 0 { 1 } else { 0 } }",
        "des": "let (_u, k) = v\n  let ok = if k > 0 { 1 } else { 0 }",
        "stmt": 'match v { (_, 0) => log.write_string("z"); (_, _) => log.write_string("k") }\n  let ok = 1',
        "move": "let q = KeepT::{ t: v }\n  q.t = (make_buf(8, b'\\x02'), 3)\n  let ok = if q.t.1 == 3 { 1 } else { 0 }",
        "none": "let ok = 1",
    },
}

OWN_NEW = {
    "S": ("mks(n, b'\\x77')", "sb(other)"),
    "P": ("mks(n, b'\\x77')", "sb(other)"),
    "T": ("mkt(n, b'\\x77')", "other.0[0].to_int()"),
    "B": ("make_buf(n, b'\\x77')", "other[0].to_int()"),
}

PLACE_W = {
    "fn": ("", ""),
    "loop": ("let mut z = 0\n  while z < 2 {\n  z = z + 1", "}"),
    "if": ("if n > 0 {", "}"),
}


def emit_own(kind: str, d: str, b: str, t: str, nw: str, w: str, w_map=PLACE_W) -> Tuple[str, str]:
    ty, code = OWN_D[d]
    m = {"OK": "Ok", "BAD": "Err(_)", "RET": "Err(-7)"} if kind == "R" else {"OK": "Some", "BAD": "None", "RET": "None"}

    def sub(x: str) -> str:
        for k, v in m.items():
            x = x.replace("{" + k + "}", v)
        return x

    name = f"o_{kind}_{d}_{b}_{t}_{nw}_{w}"
    ret = "Result[Int, Int]" if kind == "R" else "Option[Int]"
    pre, post = w_map[w]
    lines = [f"fn {name}(n : Int, log : StringBuilder) -> {ret} {{"]
    if w != "fn":
        lines.append("  let mut acc = 0")
    if pre:
        lines.append("  " + pre)
    lines.append(f"  let r = {'mkr' if kind == 'R' else 'mko'}(n, b'\\x42')")
    lines.append("  " + sub(code))
    lines.append("  " + sub(OWN_B[ty][b][0]))
    lines.append("  " + sub(OWN_T[ty][t]))
    mk, rd = OWN_NEW[ty if nw == "box" else "B"]
    lines.append(f"  let other = {mk}")
    lines.append("  let got = " + sub(OWN_B[ty][b][1]))
    val = f"ok * 1000 + got + ({rd} - 0x77)"
    if w == "fn":
        lines.append(f"  {m['OK']}({val})")
    else:
        lines.append(f"  acc = {val}")
        lines.append("  " + post)
        lines.append(f"  {m['OK']}(acc)")
    lines.append("}")
    return name, "\n".join(lines)


# --- Family k: diverse scrutinee kinds x hold/alias x re-test x place ---
K_KINDS = {
    "rb": ("mk_rb", "Ok", "Err(_)", "Result[Int, Int]", "Ok", "Err(-7)", "{x}[0].to_int()", "Bytes", True),
    "rs": ("mk_rs", "Ok", "Err(_)", "Result[Int, Int]", "Ok", "Err(-7)", "rs({x})", "String", True),
    "ob": ("mk_ob", "Some", "None", "Option[Int]", "Some", "None", "{x}[0].to_int()", "Bytes", True),
    "os": ("mk_os", "Some", "None", "Option[Int]", "Some", "None", "rs({x})", "String", True),
    "rps": ("mk_rps", "Ok", "Err(_)", "Result[Int, String]", "Ok", 'Err("e")', "rd({x})", "Payload", True),
    "rip": ("mk_rip", "Err", "Ok(_)", "Result[Int, Int]", "Ok", "Err(-7)", "rd({x})", "Payload", False),
    "rbp": ("mk_rbp", "Err", "Ok(_)", "Result[Int, Int]", "Ok", "Err(-7)", "rd({x})", "Payload", False),
    "rpp": ("mk_rpp", "Ok", "Err(_)", "Result[Int, Payload]", "Ok", "Err(Payload::Empty)", "rd({x})", "Payload", True),
    "rpx": ("mk_rpx", "Ok", "Err(_)", "Result[Int, Int]", "Ok", "Err(-7)", "rd({x})", "Payload", True),
    "opx": ("mk_opx", "Some", "None", "Option[Int]", "Some", "None", "rd({x})", "Payload", True),
    "rm": ("mk_rm", "Ok", "Err(_)", "Result[Int, Int]", "Ok", "Err(-7)", "rm({x})", "Multi", True),
    "rm2": ("mk_rm2", "Ok", "Err(_)", "Result[Int, Int]", "Ok", "Err(-7)", "rm({x})", "Multi", True),
    "om": ("mk_om", "Some", "None", "Option[Int]", "Some", "None", "rm({x})", "Multi", True),
    "rvs": ("mk_rvs", "Ok", "Err(_)", "Result[Int, String]", "Ok", 'Err("e")', "{x}.a.to_int()", "VS", True),
    "otu": ("mk_otu", "Some", "None", "Option[Int]", "Some", "None", "{x}.0.to_int()", "(Int64, Int64, Int64)", True),
}

K_MATCHRD = {
    "Payload": "match {x} { Payload::Buf(b) => b[0].to_int(); Payload::Code(c) => c; Payload::Empty => 0 }",
    "Multi": "match {x} { Multi::Buf(b) => b[0].to_int(); Multi::Rec(b, _) => b[0].to_int(); Multi::Pair(_, _) => 1; Multi::Nil => 0 }",
}

K_B = {
    "pay": ("let e = match r { {OK}(p) => p; {BAD} => return {RET} }", "e"),
    "try": ("let e = r?", "e"),
    "ifis": ("let e = if r is {OK}(p) { p } else { return {RET} }", "e"),
    "both": ("let e = match r { {OK}(p) if n > 9 => p; {OK}(q) => q; {BAD} => return {RET} }", "e"),
    "payn": ("let e0 = match r { {OK}(p) => p; {BAD} => return {RET} }\n  let e = e0", "e"),
    "payp": ("let e0 = match r { {OK}(p) => p; {BAD} => return {RET} }\n  let h = (e0, n)", "h.0"),
    "payc": ("let e0 = match r { {OK}(p) => p; {BAD} => return {RET} }\n  let f = fn() -> Int { {RDe0} }", "!f()"),
    "payo": ("let e0 = match r { {OK}(p) => p; {BAD} => return {RET} }\n  let h = Some(e0)", "!match h { Some(z) => {RDz}; None => 0 }"),
    "clo": ("let f = fn() -> Int { match r { {OK}(p) => {RDp}; {BAD} => 0 } }", "!f()"),
    "pair": ("let h = (r, n)", "!match h { ({OK}(p), _) => {RDp}; (_, _) => 0 }"),
    "name": ("let h = r", "!match h { {OK}(p) => {RDp}; {BAD} => 0 }"),
    "arr": ("let h = [r]", "!match h[0] { {OK}(p) => {RDp}; {BAD} => 0 }"),
}

K_T = {
    "match": "let ok = match r { {OK}(_) => 1; {BAD} => 0 }",
    "is": "let ok = if r is {OK}(_) { 1 } else { 0 }",
    "stmt": 'match r { {OK}(_) => log.write_string("k"); {BAD} => log.write_string("e") }\n  let ok = 1',
    "inner": "let ok = match r { {OK}(p) => if {RDp} == 66 { 1 } else { 0 }; {BAD} => 0 }",
    "dup": "let d2 = match r { {OK}(p) => p; {BAD} => return {RET} }\n  let ok = if {RDd2} == 66 { 1 } else { 0 }",
    "dupclo": "let d2 = match r { {OK}(p) => p; {BAD} => return {RET} }\n  let g2 = fn() -> Int { {RDd2} }\n  let ok = if g2() == 66 { 1 } else { 0 }",
    "none": "let ok = 1",
}


def emit_k(k: str, b: str, t: str, w: str, nw: str, w_map=PLACE_W) -> Optional[Tuple[str, str]]:
    mk, ok, bad, ret, rok, early, rdr, pty, tr = K_KINDS[k]
    if b == "try" and not tr:
        return None

    def sub(x: str) -> str:
        x = x.replace("{OK}", ok).replace("{BAD}", bad).replace("{RET}", early)
        for v in ("e0", "d2", "z", "p"):
            x = x.replace("{RD" + v + "}", rdr.replace("{x}", v))
        return x

    code, val = K_B[b]
    if val.startswith("!"):
        got = sub(val[1:])
    elif pty in K_MATCHRD and val == "e":
        got = K_MATCHRD[pty].replace("{x}", val)
    else:
        got = rdr.replace("{x}", val)
    name = f"k_{k}_{b}_{t}_{w}_{nw}"
    pre, post = w_map[w]
    lines = [f"fn {name}(n : Int, log : StringBuilder) -> {ret} {{"]
    if w != "fn":
        lines.append("  let mut acc = 0")
    if pre:
        lines.append("  " + pre)
    lines.append(f"  let r = {mk}(n, b'\\x42')")
    lines.append("  " + sub(code))
    lines.append("  " + sub(K_T[t]))
    if nw == "same":
        lines.append(f"  let o2 = {mk}(n, b'\\x77')")
        lines.append("  let other = make_buf(n, b'\\x77')")
        lines.append(f'  if o2 is {bad} {{ log.write_string("x") }}')
    else:
        lines.append("  let other = make_buf(n, b'\\x77')")
    lines.append("  let got = " + got)
    v = "ok * 1000 + got + (other[0].to_int() - 0x77)"
    if w == "fn":
        lines.append(f"  {rok}({v})")
    else:
        lines.append(f"  acc = {v}")
        lines.append("  " + post)
        lines.append(f"  {rok}(acc)")
    lines.append("}")
    return name, "\n".join(lines)


# --- Family sink: payload leaves match arm through a side-effect sink ---
SINK_Z = {
    "Payload": ("Payload::Empty", "CellP", "idp"),
    "Multi": ("Multi::Nil", "CellM", "idm"),
    "Bytes": ("make_buf(8, b'\\x01')", "CellB", "idb"),
    "String": ('"zz"', "CellS", "ids"),
    "VS": ("VS::{ a: 0L, b: 0L, c: 0L }", "CellV", "idv"),
    "(Int64, Int64, Int64)": ("(0L, 0L, 0L)", "CellT", "idt"),
}

SINK_Q = {
    "mut": ("let mut s : {TY} = {DEF}", "s = p", "s"),
    "mutid": ("let mut s : {TY} = {DEF}", "s = {ID}(p)", "s"),
    "field": ("let s = {CELL}::{ v: {DEF} }", "s.v = p", "s.v"),
    "push": ("let s : Array[{TY}] = []", "s.push(p)", "s[0]"),
    "set": ("let s : Array[{TY}] = [{DEF}]", "s[0] = p", "s[0]"),
    "opt": ("let mut s : Option[{TY}] = None", "s = Some(p)", "!match s { Some(z) => {RDz}; None => 0 }"),
    "tup": ("let mut s : ({TY}, Int) = ({DEF}, 0)", "s = (p, 1)", "s.0"),
    "clo": ("let s = CellF::{ f: fn() -> Int { 0 } }", "s.f = fn() -> Int { {RDp} }", "!(s.f)()"),
    "let": ("let mut s : {TY} = {DEF}", "{ let q = p; s = q }", "s"),
    "map": ("let s : Map[Int, {TY}] = Map([])", "s.set(1, p)", "!match s.get(1) { Some(z) => {RDz}; None => 0 }"),
}

SINK_M = {
    "stmt": "match r { {OK}(p) => {{Q}}; {BAD} => () }",
    "val": "let _k = match r { {OK}(p) => { {Q}; 1 }; {BAD} => 0 }",
    "ifis": "if r is {OK}(p) { {Q} }",
    "two": "let e = match r { {OK}(p) => p; {BAD} => return {RET} }\n  match r { {OK}(p) => {{Q}}; {BAD} => () }\n  if {RDe} != 66 { return {RET} }",
    "ret": "match r { {OK}(p) => {{Q}}; {BAD} => return {RET} }",
    "guard": "guard r is {OK}(p) else { return {RET} }\n  {Q}",
}

SINK_W = dict(PLACE_W)
SINK_W["bce"] = ("let xs = [3, 4, 5]\n  let mut z = 0\n  while z < xs.length() {\n  if xs[z] < 0 { break }\n  z = z + 1", "}")


def emit_sink(k: str, q: str, m: str, w: str) -> Tuple[str, str]:
    mk, ok, bad, ret, rok, early, rdr, pty, _tr = K_KINDS[k]
    de, cell, idf = SINK_Z[pty]
    decl, st, rb = SINK_Q[q]

    def sub(x: str) -> str:
        x = x.replace("{{Q}}", "{ " + st + " }").replace("{Q}", st)
        x = (
            x.replace("{OK}", ok)
            .replace("{BAD}", bad)
            .replace("{RET}", early)
            .replace("{TY}", pty)
            .replace("{DEF}", de)
            .replace("{CELL}", cell)
            .replace("{ID}", idf)
        )
        for v in ("e", "z", "p"):
            x = x.replace("{RD" + v + "}", rdr.replace("{x}", v))
        return x

    got = sub(rb[1:]) if rb.startswith("!") else rdr.replace("{x}", rb)
    name = f"q_{k}_{q}_{m}_{w}"
    pre, post = SINK_W[w]
    lines = [f"fn {name}(n : Int, log : StringBuilder) -> {ret} {{"]
    if w != "fn":
        lines.append("  let mut acc = 0")
    if pre:
        lines.append("  " + pre)
    lines.append(f"  let r = {mk}(n, b'\\x42')")
    lines.append("  " + sub(decl))
    lines.append("  " + sub(SINK_M[m]))
    lines.append(f"  let o2 = {mk}(n, b'\\x77')")
    lines.append("  let other = make_buf(n, b'\\x77')")
    lines.append(f'  if o2 is {bad} {{ log.write_string("x") }}')
    lines.append("  let got = " + got)
    v = "1000 + got + (other[0].to_int() - 0x77)"
    if w == "fn":
        lines.append(f"  {rok}({v})")
    else:
        lines.append(f"  acc = {v}")
        lines.append("  " + post)
        lines.append(f"  {rok}(acc)")
    lines.append("}")
    return name, "\n".join(lines)


# --- Family chain: scrutinee comes out of another match/if over a wide value ---
_RP = "Result[Payload, Int]"
_OP = "Option[Payload]"
CHAIN_C = {
    "rewrap": ("let r0 = mkr(n, b'\\x42')\n  let r : " + _RP + " = match r0 { Ok(p) => Ok(p); Err(e) => Err(e) }", "rpx", "R"),
    "rebuild": ("let r0 = mkr(n, b'\\x42')\n  let r : " + _RP + " = match r0 { Ok(Payload::Buf(b)) => Ok(Payload::Buf(b)); Ok(_) => Err(3); Err(e) => Err(e) }", "rpx", "R"),
    "fromopt": ("let r0 = mko(n, b'\\x42')\n  let r : " + _RP + " = match r0 { Some(p) => Ok(p); None => Err(1) }", "rpx", "O"),
    "toopt": ("let r0 = mkr(n, b'\\x42')\n  let r : " + _OP + " = match r0 { Ok(p) => Some(p); Err(_) => None }", "opx", "R"),
    "ifname": ("let r0 = mkr(n, b'\\x42')\n  let r = if n > 0 { r0 } else { Err(1) }", "rpx", "R"),
    "ifcall": ("let r = if n > 0 { mkr(n, b'\\x42') } else { Err(1) }", "rpx", None),
    "mcall": ("let r = match n { 0 => Err(1); _ => mkr(n, b'\\x42') }", "rpx", None),
    "mapcall": ("let r : " + _OP + " = match mkr(n, b'\\x42') { Ok(p) => Some(p); Err(_) => None }", "opx", None),
    "tobytes": ("let r0 = mkr(n, b'\\x42')\n  let r : Result[Bytes, Int] = match r0 { Ok(Payload::Buf(b)) => Ok(b); Ok(_) => Err(2); Err(e) => Err(e) }", "rb", "R"),
    "toob": ("let r0 = mko(n, b'\\x42')\n  let r : Option[Bytes] = match r0 { Some(Payload::Buf(b)) => Some(b); _ => None }", "ob", "O"),
    "viatry": ("let r0 = mk_rb(n, b'\\x42')\n  let r : " + _RP + " = match r0 { Ok(b) => Ok(Payload::Buf(b)); Err(e) => Err(e) }", "rpx", "B"),
}


def emit_chain(cn: str, b: str, t: str, t0: str) -> Optional[Tuple[str, str]]:
    code, k, src = CHAIN_C[cn]
    res = emit_k(k, b, t, "fn", "buf")
    if not res:
        return None
    name, body = res
    nn = f"c_{cn}_{b}_{t}_{t0}"
    body = body.replace(name, nn, 1)
    mk = K_KINDS[k][0]
    line = f"  let r = {mk}(n, b'\\x42')"
    assert line in body
    body = body.replace(line, "  " + code, 1)
    if t0 == "yes":
        assert src is not None
        pat = {
            "R": 'match r0 { Ok(_) => log.write_string("k"); Err(_) => log.write_string("e") }',
            "O": 'match r0 { Some(_) => log.write_string("k"); None => log.write_string("e") }',
            "B": 'match r0 { Ok(_) => log.write_string("k"); Err(_) => log.write_string("e") }',
        }[src]
        mark = "  let other = make_buf(n, b'\\x77')"
        assert mark in body
        body = body.replace(mark, "  " + pat + "\n" + mark, 1)
    return nn, body


# --- Family cont: container payload partial borrow ---
CONT_R = ("Result[Int, Int]", "Ok", "Err(-7)")
CONT_K = {
    "ra": ("mk_ra", "Ok(x)", "Ok(_)", "Err(_)", "a"),
    "oa": ("mk_oa", "Some(x)", "Some(_)", "None", "a"),
    "rr": ("mk_rr", "Ok(x)", "Ok(_)", "Err(_)", "r"),
    "or": ("mk_or", "Some(x)", "Some(_)", "None", "r"),
    "rm": ("mk_rm", "Ok(x)", "Ok(_)", "Err(_)", "m"),
    "rmap": ("mk_rmap", "Ok(x)", "Ok(_)", "Err(_)", "p"),
    "rna": ("mk_rna", "Ok(Node::Many(x))", "Ok(Node::Many(_))", "_", "a"),
    "ona": ("mk_ona", "Some(Node::Many(x))", "Some(Node::Many(_))", "_", "a"),
    "rnr": ("mk_rnr", "Ok(Node::One(x))", "Ok(Node::One(_))", "_", "r"),
    "rnm": ("mk_rnm", "Ok(Node::Mut(x))", "Ok(Node::Mut(_))", "_", "m"),
    "na": ("mk_na", "Node::Many(x)", "Node::Many(_)", "_", "a"),
    "nr": ("mk_nr", "Node::One(x)", "Node::One(_)", "_", "r"),
    "nm": ("mk_nm", "Node::Mut(x)", "Node::Mut(_)", "_", "m"),
    "ta": ("mk_ta", "(x, 64)", "(_, 64)", "(_, _)", "a"),
    "tr": ("mk_tr", "(x, 64)", "(_, 64)", "(_, _)", "r"),
    "tm": ("mk_tm", "(x, 64)", "(_, 64)", "(_, _)", "m"),
    "ata": ("mk_ata", "Ok((x, _))", "Ok((_, _))", "Err(_)", "a"),
}

CONT_P = {
    "a": {"el": "{x}[1]"},
    "r": {"fd": "{x}.b"},
    "m": {"mf": "{x}.b", "xe": "{x}.xs[1]"},
    "p": {"mg": "(match {x}.get(1) { Some(z) => z; None => return {RET} })"},
}

CONT_B = {
    "arm": ("let e = match r { {PAT} => {E}; {BAD} => return {RET} }", "e[0].to_int()"),
    "armq": ("let e = match r { {PAT} => { let q = {E}; q }; {BAD} => return {RET} }", "e[0].to_int()"),
    "whole": ("let x0 = match r { {PAT} => x; {BAD} => return {RET} }\n  let e = {E0}", "e[0].to_int()"),
    "two": ("let x0 = match r { {PAT} => x; {BAD} => return {RET} }\n  let e0 = {E0}\n  let e = e0", "e[0].to_int()"),
    "view": ("let x0 = match r { {PAT} => x; {BAD} => return {RET} }\n  let e = {E0}.view(0, 4)", "e[0].to_int()"),
    "viewa": ("let e = match r { {PAT} => {E}.view(0, 4); {BAD} => return {RET} }", "e[0].to_int()"),
    "clo": ("let x0 = match r { {PAT} => x; {BAD} => return {RET} }\n  let f = fn() -> Int { {E0}[0].to_int() }", "f()"),
    "cloe": ("let x0 = match r { {PAT} => x; {BAD} => return {RET} }\n  let e = {E0}\n  let f = fn() -> Int { e[0].to_int() }", "f()"),
    "clor": ("let f = fn() -> Int { match r { {PAT} => { let q = {E}; q[0].to_int() }; {BAD} => 0 } }", "f()"),
    "late": ("let x0 = match r { {PAT} => x; {BAD} => return {RET} }", "{ let q = {E0}; q[0].to_int() }"),
    "pair": ("let x0 = match r { {PAT} => x; {BAD} => return {RET} }\n  let h = (x0, n)", "{ let y = h.0; let q = {EY}; q[0].to_int() }"),
}

CONT_BT = {
    "dir": ("let e = {ER0}", "e[0].to_int()"),
    "dir2": ("let x0 = r.0\n  let e = {E0}", "e[0].to_int()"),
    "dirc": ("let x0 = r.0\n  let f = fn() -> Int { {E0}[0].to_int() }", "f()"),
    "dirv": ("let e = {ER0}.view(0, 4)", "e[0].to_int()"),
}

CONT_T = {
    "match": "let ok = match r { {TST} => 1; {BAD} => 0 }",
    "is": "let ok = if r is {TST} { 1 } else { 0 }",
    "stmt": 'match r { {TST} => log.write_string("k"); {BAD} => log.write_string("e") }\n  let ok = 1',
    "inner": "let ok = match r { {PAT} => { let q = {E}; if q.length() == n { 1 } else { 0 } }; {BAD} => 0 }",
    "none": "let ok = 1",
}


def emit_cont(k: str, pn: str, b: str, bdef: Tuple[str, str], t: str, w: str) -> Tuple[str, str]:
    mk, pat, tst, bad, cls = CONT_K[k]
    path = CONT_P[cls][pn]
    ret, rok, early = CONT_R
    code, got = bdef

    def sub(x: str) -> str:
        x = (
            x.replace("{ER0}", path.replace("{x}", "r.0"))
            .replace("{E0}", path.replace("{x}", "x0"))
            .replace("{EY}", path.replace("{x}", "y"))
            .replace("{E}", path.replace("{x}", "x"))
        )
        return x.replace("{PAT}", pat).replace("{TST}", tst).replace("{BAD}", bad).replace("{RET}", early)

    name = f"n_{k}_{pn}_{b}_{t}_{w}"
    pre, post = PLACE_W[w]
    lines = [f"fn {name}(n : Int, log : StringBuilder) -> {ret} {{"]
    if w != "fn":
        lines.append("  let mut acc = 0")
    if pre:
        lines.append("  " + pre)
    lines += [
        f"  let r = {mk}(n, b'\\x42')",
        "  " + sub(code),
        "  " + sub(CONT_T[t]),
        f"  let o2 = {mk}(n, b'\\x77')",
        "  let other = make_buf(n, b'\\x77')",
        f'  if !(o2 is {tst}) {{ log.write_string("x") }}',
        "  let got = " + sub(got),
    ]
    v = "ok * 1000 + got + (other[0].to_int() - 0x77)"
    if w == "fn":
        lines.append(f"  {rok}({v})")
    else:
        lines += [f"  acc = {v}", "  " + post, f"  {rok}(acc)"]
    lines.append("}")
    return name, "\n".join(lines)


# --- Fixed regression: match over wide scrutinee producing a new owned tuple/enum ---
OWNED_ANCHOR_SRC = """// Regression: match over a wide scrutinee whose result is a new owned tuple or enum.
// Later borrows of the result must pin the result itself rather than the scrutinee,
// otherwise the result is released or moved away while still borrowed.
// Every function must return 1066 (0x42 == 66).
enum Payload {
  Empty
  Buf(Bytes)
  Code(Int)
}

enum State {
  Idle
  Loaded(Bytes)
  Failed(Int)
}

struct Keep {
  mut t : (Bytes, Int)
}

fn make_buf(n : Int, v : Byte) -> Bytes {
  let b = Bytes::new(n)
  b[0] = v
  b[n - 1] = v
  b
}

fn make_payload(n : Int, v : Byte) -> Result[Payload, Int] {
  if n < 0 { return Err(-1) }
  let b = make_buf(n, v)
  let mut s = 0
  let mut i = 0
  while i < 2 { s = s + b[i].to_int(); i = i + 1 }
  if s < 0 { return Err(-2) }
  Ok(Payload::Buf(b))
}

fn make_state(n : Int, v : Byte) -> State {
  if n < 0 { return State::Idle }
  State::Loaded(make_buf(n, v))
}

fn state_byte(s : State) -> Int {
  match s { State::Loaded(b) => b[0].to_int(); State::Idle => 0; State::Failed(_) => 0 }
}

// g. a part of the new tuple is still in use after the last `match hdr`
fn g_tuple_part(n : Int) -> Int {
  let r = make_payload(n, b'\\x55')
  let hdr = match r { Ok(Payload::Buf(b)) => (make_buf(b.length(), b'\\x42'), b.length()); Ok(_) => (make_buf(8, b'\\x01'), 0); Err(e) => (make_buf(8, b'\\x02'), e) }
  let body = hdr.0
  let ok = match hdr { (_, k) => if k == n { 1 } else { 0 } }
  let other = make_buf(n, b'\\x77')
  ok * 1000 + body[0].to_int() + (other[0].to_int() - 0x77)
}

// h. a closure captured the new enum
fn h_closure(n : Int) -> Int {
  let r = make_payload(n, b'\\x42')
  let st = match r { Ok(Payload::Buf(b)) => State::Loaded(b); Ok(_) => State::Idle; Err(e) => State::Failed(e) }
  let read = fn(i : Int) -> Int { match st { State::Loaded(b) => b[i].to_int(); State::Idle => 0; State::Failed(_) => 0 } }
  let ok = match st { State::Loaded(_) => 1; State::Idle => 0; State::Failed(_) => 0 }
  let other = make_state(n, b'\\x77')
  ok * 1000 + read(0) + (state_byte(other) - 0x77)
}

// i. a local tuple holds the new enum
fn i_pair(n : Int) -> Int {
  let r = make_payload(n, b'\\x42')
  let st = match r { Ok(Payload::Buf(b)) => State::Loaded(b); Ok(_) => State::Idle; Err(e) => State::Failed(e) }
  let saved = (st, n)
  let ok = match st { State::Loaded(_) => 1; State::Idle => 0; State::Failed(_) => 0 }
  let other = make_state(n, b'\\x77')
  let got = match saved { (State::Loaded(b), _) => b[0].to_int(); (_, _) => 0 }
  ok * 1000 + got + (state_byte(other) - 0x77)
}

// j. the move plan moves the tuple although `body` still borrows from it
fn j_move(n : Int) -> Int {
  let r = make_payload(n, b'\\x55')
  let hdr = match r { Ok(Payload::Buf(b)) => (make_buf(b.length(), b'\\x42'), b.length()); Ok(_) => (make_buf(8, b'\\x01'), 0); Err(e) => (make_buf(8, b'\\x02'), e) }
  let body = hdr.0
  let keep = Keep::{ t: hdr }
  keep.t = (make_buf(8, b'\\x02'), 3)
  let ok = if keep.t.1 == 3 { 1 } else { 0 }
  let other = make_buf(n, b'\\x77')
  ok * 1000 + body[0].to_int() + (other[0].to_int() - 0x77)
}

// k. mid-block `return match (a, b)` over a packed (Int, Int) pair in a normal
//    2-word `sret` Result holding an RC `Bytes` payload
fn k_helper(a : Int, b : Int, n : Int) -> Result[(Bytes, Int, Int), String] {
  if a > 0 {
    return match (a, b) {
      (1, 2) => Ok((make_buf(n, b'\\x42'), a, b))
      _ => Err("bad")
    }
  }
  Err("zero")
}

fn k_sret_mid_return_match_pair(n : Int) -> Int {
  let r = k_helper(1, 2, n)
  let other = make_buf(n, b'\\x77')
  match r { Ok((buf, a, b)) => 1000 + buf[0].to_int() + (a + b - 3) + (other[0].to_int() - 0x77); Err(_) => 0 }
}

// l. mid-block `return match (a, b)` over an unpacked (Int64, Int64) pair in a
//    4-word wide-sret Result[(Int64, Int64, Int64), String] (6003cd5c / #1613)
fn l_helper(a : Int64, b : Int64, n : Int) -> Result[(Int64, Int64, Int64), String] {
  if a > 0L {
    return match (a, b) {
      (1L, 2L) => Ok((a, b, n.to_int64() + 2L))
      _ => Err("bad")
    }
  }
  Err("zero")
}

fn l_wide_sret_mid_return_match_pair(n : Int) -> Int {
  let r = l_helper(1L, 2L, n)
  let other = make_buf(n, b'\\x77')
  match r { Ok((a, b, c)) => 1000 + c.to_int() + (a + b - 3L).to_int() + (other[0].to_int() - 0x77); Err(_) => 0 }
}

pub fn main(w : World) -> Int {
  io_println(w, "g=" + g_tuple_part(64).to_string())
  io_println(w, "h=" + h_closure(64).to_string())
  io_println(w, "i=" + i_pair(64).to_string())
  io_println(w, "j=" + j_move(64).to_string())
  io_println(w, "k=" + k_sret_mid_return_match_pair(64).to_string())
  io_println(w, "l=" + l_wide_sret_mid_return_match_pair(64).to_string())
  0
}
"""


def _specs_wa() -> List[Tuple]:
    return [
        (kind, a, t, b, w)
        for kind, a, t, b, w in itertools.product("RO", WA_A, WA_T, WA_B, WA_W)
        if not (w != "fn" and b != "plain")
    ]


def _specs_own() -> List[Tuple]:
    specs: List[Tuple] = []
    for kind in "RO":
        for d, (ty, _) in OWN_D.items():
            for b, t, nw, w in itertools.product(OWN_B[ty], OWN_T[ty], ("box", "buf"), PLACE_W):
                specs.append((kind, d, b, t, nw, w))
    return specs


def _specs_k() -> List[Tuple]:
    return [
        (k, b, t, w, nw)
        for k, b, t, w, nw in itertools.product(K_KINDS, K_B, K_T, PLACE_W, ("buf", "same"))
        if not (b == "try" and not K_KINDS[k][8])
    ]


def _specs_sink() -> List[Tuple]:
    return list(itertools.product(K_KINDS, SINK_Q, SINK_M, SINK_W))


def _specs_chain() -> List[Tuple]:
    specs: List[Tuple] = []
    for cn, (_code, k, src) in CHAIN_C.items():
        tr = K_KINDS[k][8]
        for b, t, t0 in itertools.product(K_B, K_T, ("no", "yes")):
            if t0 == "yes" and not src:
                continue
            if b == "try" and not tr:
                continue
            specs.append((cn, b, t, t0))
    return specs


def _specs_bce() -> List[Tuple]:
    specs: List[Tuple] = []
    for kind, a, t in itertools.product("RO", WA_A, WA_T):
        specs.append(("wa", kind, a, t))
    for kind in "RO":
        for d, (ty, _) in OWN_D.items():
            for b, t in itertools.product(OWN_B[ty], OWN_T[ty]):
                specs.append(("own", kind, d, b, t))
    for k, b, t in itertools.product(K_KINDS, K_B, K_T):
        if b == "try" and not K_KINDS[k][8]:
            continue
        specs.append(("k", k, b, t))
    return specs


def _emit_bce_spec(spec: Tuple) -> Tuple[str, str]:
    sub = spec[0]
    if sub == "wa":
        return emit_wa(spec[1], spec[2], spec[3], "plain", "bce", w_map={"bce": (BCE_PRE, BCE_POST)})
    if sub == "own":
        return emit_own(spec[1], spec[2], spec[3], spec[4], "box", "bce", w_map={"bce": (BCE_PRE, BCE_POST)})
    res = emit_k(spec[1], spec[2], spec[3], "bce", "buf", w_map={"bce": (BCE_PRE, BCE_POST)})
    assert res is not None
    return res


def _specs_cont() -> List[Tuple]:
    specs: List[Tuple] = []
    for k in CONT_K:
        forms = dict(CONT_B)
        if k in ("ta", "tr", "tm"):
            forms.update(CONT_BT)
        for pn, (b, bd), t, w in itertools.product(CONT_P[CONT_K[k][4]], forms.items(), CONT_T, PLACE_W):
            if pn == "mg" and b in ("clo", "clor"):
                continue
            specs.append((k, pn, b, bd, t, w))
    return specs


FAMILIES: List[str] = ["wa", "own", "k", "sink", "chain", "bce", "cont"]
FAMILY_DEFS: dict[str, Tuple[str, Callable[[], List[Tuple]], Callable[[Tuple], Optional[Tuple[str, str]]]]] = {
    "wa": (PRE_BASE, _specs_wa, lambda s: emit_wa(*s)),
    "own": (PRE_OWN, _specs_own, lambda s: emit_own(*s)),
    "k": (PRE_K, _specs_k, lambda s: emit_k(*s)),
    "sink": (PRE_SINK, _specs_sink, lambda s: emit_sink(*s)),
    "chain": (PRE_SINK, _specs_chain, lambda s: emit_chain(*s)),
    "bce": (PRE_BCE, _specs_bce, _emit_bce_spec),
    "cont": (PRE_CONT, _specs_cont, lambda s: emit_cont(*s)),
}


def write_family_files(out_dir: str, per_file: int, funcs: Sequence[Tuple[str, str]], pre: str) -> int:
    os.makedirs(out_dir, exist_ok=True)
    i = 0
    file_idx = 0
    while i < len(funcs):
        part = funcs[i : i + per_file]
        with open(os.path.join(out_dir, f"f{file_idx:03d}.pion"), "w", encoding="utf-8") as fh:
            fh.write(pre + "\n")
            for _, src in part:
                fh.write(src + "\n\n")
            calls = []
            for g, j in enumerate(range(0, len(part), 30)):
                fh.write(f"fn grp{g}(w : World, log : StringBuilder) -> Unit {{\n")
                for name, _ in part[j : j + 30]:
                    fh.write(f'  io_println(w, "{name}=" + {name}(64, log).unwrap_or(-1).to_string())\n')
                fh.write("}\n\n")
                calls.append(g)
            fh.write("pub fn main(w : World) -> Int {\n  let log = StringBuilder()\n")
            for c in calls:
                fh.write(f"  grp{c}(w, log)\n")
            fh.write("  0\n}\n")
        i += per_file
        file_idx += 1
    return file_idx


def select_specs(specs: List[Tuple], seed: int, family: str, cases: int) -> List[Tuple]:
    if cases <= 0 or cases >= len(specs):
        return specs
    rng = random.Random(f"{seed}:{family}")
    return rng.sample(specs, cases)


def main(argv: List[str]) -> int:
    ap = argparse.ArgumentParser(description="Generate deterministic RC lifetime adversarial shape tests.")
    ap.add_argument("--seed", type=int, default=42, help="Deterministic RNG seed (default: 42)")
    ap.add_argument("--cases", type=int, default=16, help="Functions per family; 0 emits the full matrix (default: 16)")
    ap.add_argument("--out", help="Output directory")
    ap.add_argument("--family", default="all", help="Comma-separated families, 'all' (7 families), or 'owned_anchor'")
    ap.add_argument("--regression", action="store_true", help="Also emit the fixed owned_anchor regression file")
    ap.add_argument("--per-file", type=int, default=150, help="Max generated functions per .pion file (default: 150)")
    ap.add_argument("--list-families", action="store_true", help="List available families and exit")
    args = ap.parse_args(argv)

    if args.list_families:
        for fam in FAMILIES:
            print(fam)
        print("owned_anchor")
        return 0

    if not args.out:
        ap.error("--out is required")
    if args.cases < 0:
        ap.error("--cases must be >= 0")
    if args.per_file <= 0:
        ap.error("--per-file must be > 0")

    if args.family == "all":
        selected = list(FAMILIES)
    else:
        selected = [f.strip() for f in args.family.split(",") if f.strip()]
        valid = set(FAMILIES) | {"owned_anchor"}
        for fam in selected:
            if fam not in valid:
                ap.error(f"unknown family: {fam}")

    if args.regression and "owned_anchor" not in selected:
        selected.append("owned_anchor")

    os.makedirs(args.out, exist_ok=True)
    for fam in selected:
        fam_dir = os.path.join(args.out, fam)
        if fam == "owned_anchor":
            os.makedirs(fam_dir, exist_ok=True)
            with open(os.path.join(fam_dir, "f000.pion"), "w", encoding="utf-8") as fh:
                fh.write(OWNED_ANCHOR_SRC)
            print("owned_anchor 6 1")
            continue
        pre, spec_fn, emit_fn = FAMILY_DEFS[fam]
        all_specs = spec_fn()
        chosen = select_specs(all_specs, args.seed, fam, args.cases)
        funcs: List[Tuple[str, str]] = []
        for spec in chosen:
            emitted = emit_fn(spec)
            assert emitted is not None
            funcs.append(emitted)
        n_files = write_family_files(fam_dir, args.per_file, funcs, pre)
        print(f"{fam} {len(funcs)} {n_files}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
