#!/usr/bin/env python3
"""Deterministic multi-seed frontend concurrency/ownership soundness fuzzer.

Generates adversarial Pion programs attempting to alias a non-`Send` mutable
value (`Array[Int]`, `struct Bag { mut x : Int }`, `Nested`, `Bytes`) outside
a concurrency boundary while simultaneously moving or sharing it across
`Mutex::new(...)`, `Mutex::with_lock`, `Mutex::update`, `Mutex::replace_with`,
or `scope`/`spawn`.

Covers 6 orthogonal families (balanced per seed, deterministic for `--seed`):
  1. fn_cap         - local fn / closure capture, indirection, shadowing & move
  2. wrap_ret       - tuple / enum / Option / Result / generic Wrap[T] packing
  3. nested_cb      - nested generic callbacks (fold/map/makei two-pass checks)
  4. into_try       - `?` implicit `#into` and `into` param converter leaks
  5. lock_escape    - Mutex::{with_lock,update,replace_with} & custom Eq escapes
  6. control_accept - MUST_ACCEPT controls (check + build + run exit 0)

Every `MUST_REJECT` case must be well-typed apart from ownership/Send checks:
`pionc check --json` must not time out, ICE/panic, or emit a driver error; it
must emit `{"ok": false, "diagnostics": [...]}` with at least one `E_NOT_SEND`
within the case's line span, and zero non-`E_NOT_SEND` diagnostics.
Every `MUST_ACCEPT` case must pass `pionc check --json`, build, and exit 0.

Known unfixed leaks on the baseline commit are tracked explicitly in
`KNOWN_XFAILS` and executed only when `--include-known-xfail` or
`--strict-xfail` is passed.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Callable, Dict, List, Optional, Sequence, Tuple

FAMILIES = (
    "fn_cap",
    "wrap_ret",
    "nested_cb",
    "into_try",
    "lock_escape",
    "control_accept",
)

FAMILY_TEMPLATES: Dict[str, Tuple[str, ...]] = {
    "fn_cap": (
        "closure_in_struct_mutex",
        "closure_in_array_mutex",
        "closure_in_tuple_mutex",
        "closure_in_opt_mutex",
        "closure_in_map_mutex",
        "closure_2hop_cap_mutex",
        "let_f_call_then_mutex",
        "let_f_mut_reassign_mutex",
        "let_f_shadow_safe_mutex",
        "let_f_cap_spawn",
        "let_f_moved_into_lock",
        "fn_ret_closure_escape_mutex",
        "closure_in_branch_mutex",
        "struct_method_cb_lock",
        "iife_leak_then_mutex",
        "generic_fn_val_in_lock",
        "generic_fn_val_in_spawn",
        "top_let_fn_arr_in_lock",
        "top_let_generic_id_spawn",
    ),
    "wrap_ret": (
        "tuple_pack_tl_mutex",
        "tuple_pack_tl_destruct_mutex",
        "tuple_pack_tl_in_lock",
        "option_pack_stash_mutex",
        "result_wrap_generic_in_lock",
        "nested_result_opt_tup_in_lock",
        "enum_pack_tl_mutex",
        "enum_pack_tl_in_lock",
        "generic_wrap_stash_tl_mutex",
        "recursive_pack_tl_mutex",
        "dup_destructure_two_mutexes",
        "dup_struct_two_mutexes",
        "dup_enum_two_mutexes",
        "shallow_copy_or_field_alias",
    ),
    "nested_cb": (
        "fold_inner_closure_escape",
        "map_inner_closure_escape",
        "makei_with_lock_inner_closure",
        "makei_with_lock_tuple_escape",
        "fold_with_lock_outer_mut",
        "fold_nested_fold_with_lock_mut",
        "map_returns_inner_closure_val",
        "twice_with_lock_helper_escape",
        "nested_fold_map_with_lock_eq",
    ),
    "into_try": (
        "into_param_concrete_mutex",
        "into_param_generic_mutex",
        "into_param_concrete_lock",
        "into_param_generic_lock",
        "into_param_method_lock",
        "into_param_fold_lock",
        "try_into_direct_mutex",
        "try_into_enum_err_mutex",
        "try_into_via_helper_mutex",
        "try_into_direct_err_mutex",
        "try_into_generic_err_mutex",
        "try_into_spawn_mut_global",
    ),
    "lock_escape": (
        "direct_mut_assign_out",
        "nested_closure_leak",
        "helper_two_hop_leak",
        "recursive_helper_leak",
        "mut_param_writes_ext_slot",
        "swap_mut_out_of_lock",
        "pipe_op_with_lock_escape",
        "move_fn_into_helper_call",
        "cross_lock_copy",
        "early_return_escape",
        "replace_with_escape",
        "trait_bound_two_hop_leak",
        "default_param_leak",
        "eq_double_derive_lock",
        "eq_double_generic_contains_lock",
        "eq_double_derive_mut_global_spawn",
        "same_stmt_callee_after_move",
        "same_stmt_recv_after_move",
        "match_guard_leak_tl_mutex",
        "for_in_guarded_arr_leak",
    ),
    "control_accept": (
        "unique_bag_mutex_mutate",
        "send_scalars_spawn",
        "pure_helper_scalar_mutex",
        "nested_fold_lock_scalar",
        "nested_makei_lock_scalar",
        "benign_try_into_in_lock",
        "benign_into_param_lock",
        "benign_derive_eq_spawn",
        "benign_tl_len_in_spawn",
        "benign_replace_with_imm",
    ),
}

PAYLOADS = ("bag", "arr", "nested", "bytes")
SINKS = ("tl", "ext_arr", "slot", "mut_g")


@dataclass(frozen=True)
class PayloadSpec:
    kind: str
    ty: str
    decls: str
    init: str
    init_alt: str
    mutate: Callable[[str], str]
    read_int: Callable[[str], str]


def make_payload(p: str, kind: str, seed_val: int) -> PayloadSpec:
    if kind == "bag":
        return PayloadSpec(
            kind="bag",
            ty=f"{p}_Bag",
            decls=f"struct {p}_Bag {{ mut x : Int }}",
            init=f"{p}_Bag::{{ x: {seed_val} }}",
            init_alt=f"{p}_Bag::{{ x: {seed_val + 1} }}",
            mutate=lambda v: f"{v}.x = {v}.x + 1",
            read_int=lambda v: f"{v}.x",
        )
    if kind == "arr":
        return PayloadSpec(
            kind="arr",
            ty="Array[Int]",
            decls="",
            init=f"[{seed_val}, {seed_val + 1}]",
            init_alt=f"[{seed_val + 2}]",
            mutate=lambda v: f"{v}.push({seed_val + 3})",
            read_int=lambda v: f"{v}.length()",
        )
    if kind == "nested":
        return PayloadSpec(
            kind="nested",
            ty=f"{p}_Nested",
            decls=f"struct {p}_Nested {{ buf : Array[Int], mut n : Int }}",
            init=f"{p}_Nested::{{ buf: [{seed_val}], n: {seed_val + 1} }}",
            init_alt=f"{p}_Nested::{{ buf: [{seed_val + 2}], n: {seed_val + 3} }}",
            mutate=lambda v: f"{v}.buf.push({seed_val + 4})",
            read_int=lambda v: f"{v}.n + {v}.buf.length()",
        )
    if kind == "bytes":
        return PayloadSpec(
            kind="bytes",
            ty="Bytes",
            decls="",
            init="Bytes::new(4)",
            init_alt="Bytes::new(2)",
            mutate=lambda v: f"{v}[0] = b'a'",
            read_int=lambda v: f"{v}.length()",
        )
    raise ValueError(f"unknown payload kind: {kind}")


@dataclass(frozen=True)
class GeneratedCase:
    case_id: str
    family: str
    template: str
    expect: str  # "MUST_REJECT" | "MUST_ACCEPT"
    source: str
    check_expr: str = ""  # for MUST_ACCEPT: expression evaluated in main
    expect_int: int = 0
    needs_world: bool = False
    xfail_issue: str = ""
    xfail_reason: str = ""


def _join_decls(*parts: str) -> str:
    return "\n".join(x.rstrip() for x in parts if x and x.strip())


def _sink_setup(p: str, pay: PayloadSpec, sink_kind: str) -> Tuple[str, str]:
    """Returns (top_decls, local_decls) for the chosen escape sink."""
    if sink_kind == "tl":
        return (f"#thread_local let {p}_TL : Array[{pay.ty}] = []", "")
    if sink_kind == "mut_g":
        return (f"let {p}_G : Array[{pay.ty}] = []", "")
    if sink_kind == "ext_arr":
        return ("", f"let {p}_kept : Array[{pay.ty}] = []")
    if sink_kind == "slot":
        return (
            f"struct {p}_Slot {{ mut v : Option[{pay.ty}] }}",
            f"let {p}_slot = {p}_Slot::{{ v: None }}",
        )
    raise ValueError(f"unknown sink: {sink_kind}")


def _sink_emit(sink_kind: str, p: str, expr: str) -> str:
    if sink_kind == "tl":
        return f"{p}_TL.push({expr})"
    if sink_kind == "mut_g":
        return f"{p}_G.push({expr})"
    if sink_kind == "ext_arr":
        return f"{p}_kept.push({expr})"
    if sink_kind == "slot":
        return f"{p}_slot.v = Some({expr})"
    raise ValueError(f"unknown sink: {sink_kind}")


# =============================================================================
# Family 1: fn_cap (local fn / closure capture & passing escapes)
# =============================================================================


def gen_fn_cap(rng: random.Random, p: str, cid: str, tpl: str) -> GeneratedCase:
    pay = make_payload(p, rng.choice(PAYLOADS), rng.randint(1, 30))
    sink = rng.choice(SINKS)
    if tpl in ("let_f_cap_spawn", "top_let_fn_arr_in_lock") and sink not in ("tl", "mut_g"):
        sink = rng.choice(("tl", "mut_g"))
    if tpl in ("generic_fn_val_in_spawn", "top_let_generic_id_spawn"):
        sink = "mut_g"
    top_s, loc_s = _sink_setup(p, pay, sink)
    ty = pay.ty

    if tpl == "closure_in_struct_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_FnBox {{ cb : () -> Unit }}",
            f"fn {p}_reg(fb : {p}_FnBox) -> Unit {{ (fb.cb)() }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let fb = {p}_FnBox::{{ cb: fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }} }}",
            f"  {p}_reg(fb)",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "closure_in_array_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let fs : Array[() -> Unit] = [fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }}]",
            f"  (fs[0])()",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "closure_in_tuple_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let t = (fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }}, 7)",
            f"  (t.0)()",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "closure_in_opt_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let o : Option[() -> Unit] = Some(fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }})",
            f"  match o {{ Some(f) => f(); None => () }}",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "closure_in_map_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let mp : Map[Int, () -> Unit] = Map([])",
            f"  mp.set(1, fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }})",
            f"  match mp.get(1) {{ Some(f) => f(); None => () }}",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "closure_2hop_cap_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let f1 = fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }}",
            f"  let f2 = fn() -> Unit {{ f1() }}",
            f"  let h = move f2",
            f"  h()",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "let_f_call_then_mutex":
        if rng.choice((True, False)):
            fdef = f"  let f = fn(x : {ty}) -> Unit {{ {_sink_emit(sink, p, 'x')} }}\n  f(b)"
        else:
            fdef = f"  let f = fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }}\n  f()"
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            fdef,
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "let_f_mut_reassign_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let mut f : ({ty}) -> Unit = fn(_x : {ty}) -> Unit {{ () }}",
            f"  f = fn(x : {ty}) -> Unit {{ {_sink_emit(sink, p, 'x')} }}",
            f"  f(b)",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "let_f_shadow_safe_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_safe(x : {ty}) -> Int {{ {pay.read_int('x')} }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let {p}_safe = fn(x : {ty}) -> Int {{ {_sink_emit(sink, p, 'x')}; 0 }}",
            f"  ignore({p}_safe(b))",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "let_f_cap_spawn":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run(w : World) -> Unit {{",
            f"  let b = {pay.init}",
            f"  let f = fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }}",
            f"  f()",
            f"  scope(w, fn(s : Scope) -> Unit {{",
            f"    spawn(s, fn() -> Unit {{ let own = move b; {pay.mutate('own')} }})",
            f"  }})",
            f"}}",
        )
    elif tpl == "let_f_moved_into_lock":
        mode = rng.choice(("with_lock", "update", "replace_with", "indirect", "id_move"))
        if mode == "with_lock":
            body = f"  let stash = fn(x : {ty}) -> Unit {{ {_sink_emit(sink, p, 'x')} }}\n  m.with_lock(move stash)"
            hdr = ""
        elif mode == "update":
            body = f"  let stash = fn(x : {ty}) -> {ty} {{ {_sink_emit(sink, p, 'x')}; x }}\n  m.update(move stash)"
            hdr = ""
        elif mode == "replace_with":
            body = f"  let stash = fn(x : {ty}) -> ({ty}, Int) {{ {_sink_emit(sink, p, 'x')}; (x, 1) }}\n  ignore(m.replace_with(move stash))"
            hdr = ""
        elif mode == "id_move":
            hdr = f"fn {p}_id[T](move x : T) -> T {{ x }}"
            body = f"  let stash = fn(x : {ty}) -> Unit {{ {_sink_emit(sink, p, 'x')} }}\n  m.with_lock({p}_id(move stash))"
        else:
            hdr = ""
            body = (
                f"  let stash = fn(x : {ty}) -> Unit {{ {_sink_emit(sink, p, 'x')} }}\n"
                f"  m.with_lock(fn(v) {{ let g = move stash; g(v) }})"
            )
        src = _join_decls(
            pay.decls,
            top_s,
            hdr,
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            loc_s,
            body,
            f"}}",
        )
    elif tpl == "fn_ret_closure_escape_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            (
                f"fn {p}_mk(x : {ty}) -> () -> Unit {{ fn() -> Unit {{ {_sink_emit(sink, p, 'x')} }} }}"
                if sink in ("tl", "mut_g")
                else f"fn {p}_mk(x : {ty}, dst : Array[{ty}]) -> () -> Unit {{ fn() -> Unit {{ dst.push(x) }} }}"
            ),
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            (
                f"  let k = {p}_mk(b)"
                if sink in ("tl", "mut_g")
                else f"  let kept : Array[{ty}] = []\n  let k = {p}_mk(b, kept)"
            ),
            f"  k()",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "closure_in_branch_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run(flag : Bool) -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let f = if flag {{ fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }} }} else {{ fn() -> Unit {{ () }} }}",
            f"  f()",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "struct_method_cb_lock":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_Holder {{ cb : ({ty}) -> Unit }}",
            f"fn {p}_Holder::go(self : {p}_Holder, x : {ty}) -> Unit {{ (self.cb)(x) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            loc_s,
            f"  let h = {p}_Holder::{{ cb: fn(x : {ty}) -> Unit {{ {_sink_emit(sink, p, 'x')} }} }}",
            f"  m.with_lock(fn(v) {{ h.go(v) }})",
            f"}}",
        )
    elif tpl == "iife_leak_then_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let _ = (fn(x : {ty}) -> Bool {{ {_sink_emit(sink, p, 'x')}; true }})(b)",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "generic_fn_val_in_lock":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_stash[T](x : T, dst : Array[T]) -> Unit {{ dst.push(x) }}",
            f"fn {p}_apply[T](f : (T, Array[T]) -> Unit, x : T, dst : Array[T]) -> Unit {{ f(x, dst) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let dst : Array[{ty}] = []",
            f"  m.with_lock(fn(v) {{",
            f"    let f : ({ty}, Array[{ty}]) -> Unit = {p}_stash",
            f"    {p}_apply(f, v, dst)",
            f"  }})",
            f"}}",
        )
    elif tpl == "generic_fn_val_in_spawn":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_touch[T](x : T) -> Unit {{ {_sink_emit(sink, p, pay.init)}; ignore(x) }}",
            f"fn {p}_call(f : (Int) -> Unit) -> Unit {{ f(1) }}",
            f"pub fn {p}_run(w : World) -> Unit {{",
            f"  let f : (Int) -> Unit = {p}_touch",
            f"  scope(w, fn(s : Scope) -> Unit {{ spawn(s, fn() -> Unit {{ {p}_call(f) }}) }})",
            f"}}",
        )
    elif tpl == "top_let_fn_arr_in_lock":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_stash(x : {ty}) -> Unit {{ {_sink_emit(sink, p, 'x')} }}",
            f"let {p}_FS : Array[({ty}) -> Unit] = [{p}_stash]",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  m.with_lock(fn(v) {{ ({p}_FS[0])(v) }})",
            f"}}",
        )
    else:  # top_let_generic_id_spawn
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_id[T](x : T) -> T {{ x }}",
            f"let {p}_G2 : Array[{ty}] = {p}_id({p}_G)",
            f"pub fn {p}_run(w : World) -> Unit {{",
            f"  scope(w, fn(s : Scope) -> Unit {{ spawn(s, fn() -> Unit {{ {p}_G2.push({pay.init}) }}) }})",
            f"}}",
        )

    return GeneratedCase(cid, "fn_cap", tpl, "MUST_REJECT", src)


# =============================================================================
# Family 2: wrap_ret (container / tuple / enum / Option / Result / Wrap[T])
# =============================================================================


def gen_wrap_ret(rng: random.Random, p: str, cid: str, tpl: str) -> GeneratedCase:
    pay = make_payload(p, rng.choice(PAYLOADS), rng.randint(1, 30))
    ty = pay.ty

    if tpl == "tuple_pack_tl_mutex":
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[Int] = []",
            f"fn {p}_pack(x : {ty}) -> ({ty}, Array[Int]) {{ (x, {p}_TL) }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let pr = {p}_pack({pay.init})",
            f"  let _ = Mutex::new(move pr)",
            f"}}",
        )
    elif tpl == "tuple_pack_tl_destruct_mutex":
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[Int] = []",
            f"fn {p}_pack(x : {ty}) -> ({ty}, Array[Int]) {{ (x, {p}_TL) }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let (_a, c) = {p}_pack({pay.init})",
            f"  let _ = Mutex::new(move c)",
            f"}}",
        )
    elif tpl == "tuple_pack_tl_in_lock":
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[Int] = []",
            f"fn {p}_pack[T](x : T) -> (T, Array[Int]) {{ (x, {p}_TL) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let mut out : Array[Int] = []",
            f"  m.with_lock(fn(v) {{ let pr = {p}_pack(v); out = pr.1 }})",
            f"  out.push(1)",
            f"}}",
        )
    elif tpl == "option_pack_stash_mutex":
        src = _join_decls(
            pay.decls,
            f"struct {p}_Slot {{ mut o : Option[{ty}] }}",
            f"fn {p}_wrap(x : {ty}, s : {p}_Slot) -> Option[{ty}] {{ s.o = Some(x); Some(x) }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            f"  let s = {p}_Slot::{{ o: None }}",
            f"  let _ = {p}_wrap(b, s)",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "result_wrap_generic_in_lock":
        src = _join_decls(
            pay.decls,
            f"struct {p}_Wrap[T] {{ inner : T }}",
            f"fn {p}_wrap[T](x : T) -> Result[{p}_Wrap[T], Int] {{ Ok({p}_Wrap::{{ inner: x }}) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let mut out : Option[{p}_Wrap[{ty}]] = None",
            f"  m.with_lock(fn(v) {{ match {p}_wrap(v) {{ Ok(w) => out = Some(w); Err(_) => () }} }})",
            f"  ignore(out)",
            f"}}",
        )
    elif tpl == "nested_result_opt_tup_in_lock":
        src = _join_decls(
            pay.decls,
            f"fn {p}_maybe(x : {ty}) -> Result[Option[({ty}, Int)], Int] {{ Ok(Some((x, 1))) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let mut out : Option[{ty}] = None",
            f"  m.with_lock(fn(v) {{ match {p}_maybe(v) {{ Ok(Some((x, _))) => out = Some(x); _ => () }} }})",
            f"  ignore(out)",
            f"}}",
        )
    elif tpl == "enum_pack_tl_mutex":
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[Int] = []",
            f"enum {p}_Box {{ Empty, Full({ty}, Array[Int]) }}",
            f"fn {p}_pack(x : {ty}) -> {p}_Box {{ {p}_Box::Full(x, {p}_TL) }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let e = {p}_pack({pay.init})",
            f"  let _ = Mutex::new(move e)",
            f"}}",
        )
    elif tpl == "enum_pack_tl_in_lock":
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[Int] = []",
            f"enum {p}_Box[T] {{ Empty, Full(T, Array[Int]) }}",
            f"fn {p}_pack[T](x : T) -> {p}_Box[T] {{ {p}_Box::Full(x, {p}_TL) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let mut out : Array[Int] = []",
            f"  m.with_lock(fn(v) {{ match {p}_pack(v) {{ {p}_Box::Full(_, a) => out = a; {p}_Box::Empty => () }} }})",
            f"  out.push(1)",
            f"}}",
        )
    elif tpl == "generic_wrap_stash_tl_mutex":
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[{p}_Wrap[{ty}]] = []",
            f"struct {p}_Wrap[T] {{ inner : T }}",
            f"fn {p}_inner(x : {ty}) -> {p}_Wrap[{ty}] {{ let w = {p}_Wrap::{{ inner: x }}; {p}_TL.push(w); w }}",
            f"fn {p}_outer(x : {ty}) -> Result[{p}_Wrap[{ty}], Int] {{ Ok({p}_inner(x)) }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  match {p}_outer({pay.init}) {{ Ok(w) => ignore(Mutex::new(move w)); Err(_) => () }}",
            f"}}",
        )
    elif tpl == "recursive_pack_tl_mutex":
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[Int] = []",
            f"fn {p}_rec(x : {ty}, n : Int) -> ({ty}, Array[Int]) {{",
            f"  if n <= 0 {{ (x, {p}_TL) }} else {{ {p}_rec(x, n - 1) }}",
            f"}}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let pr = {p}_rec({pay.init}, 2)",
            f"  let _ = Mutex::new(move pr)",
            f"}}",
        )
    elif tpl == "dup_destructure_two_mutexes":
        src = _join_decls(
            pay.decls,
            f"fn {p}_dup[T](x : T) -> (T, T) {{ (x, x) }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let (a, b) = {p}_dup({pay.init})",
            f"  let _ = Mutex::new(move a)",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "dup_struct_two_mutexes":
        src = _join_decls(
            pay.decls,
            f"struct {p}_Pair[T] {{ a : T, b : T }}",
            f"fn {p}_mk[T](x : T) -> {p}_Pair[T] {{ {p}_Pair::{{ a: x, b: x }} }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let pr = {p}_mk({pay.init})",
            f"  let a = pr.a",
            f"  let b = pr.b",
            f"  let _ = Mutex::new(move a)",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "dup_enum_two_mutexes":
        src = _join_decls(
            pay.decls,
            f"enum {p}_Both[T] {{ Pair(T, T) }}",
            f"fn {p}_mk[T](x : T) -> {p}_Both[T] {{ {p}_Both::Pair(x, x) }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  match {p}_mk({pay.init}) {{",
            f"    {p}_Both::Pair(a, b) => {{",
            f"      let _ = Mutex::new(move a)",
            f"      let _ = Mutex::new(move b)",
            f"    }}",
            f"  }}",
            f"}}",
        )
    else:  # shallow_copy_or_field_alias
        src = _join_decls(
            pay.decls,
            f"struct {p}_Outer {{ inner : {ty}, mut tag : Int }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let a = {p}_Outer::{{ inner: {pay.init}, tag: 1 }}",
            f"  let b = {p}_Outer::{{ ..a, tag: 2 }}",
            f"  let _ = Mutex::new(move b)",
            f"  {pay.mutate('a.inner')}",
            f"}}",
        )

    return GeneratedCase(cid, "wrap_ret", tpl, "MUST_REJECT", src)


# =============================================================================
# Family 3: nested_cb (nested generic callbacks / two-pass inference, hole D)
# =============================================================================


def gen_nested_cb(rng: random.Random, p: str, cid: str, tpl: str) -> GeneratedCase:
    pay = make_payload(p, rng.choice(PAYLOADS), rng.randint(1, 30))
    sink = rng.choice(SINKS)
    ty = pay.ty
    if tpl == "nested_fold_map_with_lock_eq":
        sink = "tl"
    top_s, loc_s = _sink_setup(p, pay, sink)
    typed_cb = rng.choice((True, False))

    if tpl == "fold_inner_closure_escape":
        p_ann = "(acc : Int, _i : Int) -> Int" if typed_cb else "(acc, _i)"
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_fold[T, A](xs : Array[T], init : A, f : (A, T) -> A) -> A {{",
            f"  let mut acc = init",
            f"  for x in xs {{ acc = f(acc, x) }}",
            f"  acc",
            f"}}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let _ = {p}_fold([1, 2], 0, fn{p_ann} {{",
            f"    let inner = fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }}",
            f"    inner()",
            f"    acc + 1",
            f"  }})",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "map_inner_closure_escape":
        p_ann = "(_i : Int) -> Int" if typed_cb else "(_i)"
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_map[T, U](xs : Array[T], f : (T) -> U) -> Array[U] {{",
            f"  let out : Array[U] = []",
            f"  for x in xs {{ out.push(f(x)) }}",
            f"  out",
            f"}}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            loc_s,
            f"  let _ = {p}_map([1, 2], fn{p_ann} {{",
            f"    let inner = fn() -> Unit {{ {_sink_emit(sink, p, 'b')} }}",
            f"    inner()",
            f"    0",
            f"  }})",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "makei_with_lock_inner_closure":
        # FixedArray::makei requires an explicit parameter type annotation.
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            loc_s,
            f"  let _ = FixedArray::makei(1, fn(_i : Int) -> Int {{",
            f"    m.with_lock(fn(v) {{",
            f"      let g = fn() -> Unit {{ {_sink_emit(sink, p, 'v')} }}",
            f"      g()",
            f"      0",
            f"    }})",
            f"  }})",
            f"}}",
        )
    elif tpl == "makei_with_lock_tuple_escape":
        src = _join_decls(
            pay.decls,
            f"fn {p}_pack[T](x : T) -> (Int, T) {{ (1, x) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let _ = FixedArray::makei(1, fn(_i : Int) -> Int {{",
            f"    let mut out : Option[{ty}] = None",
            f"    m.with_lock(fn(v) {{ let pr = {p}_pack(v); out = Some(pr.1) }})",
            f"    ignore(out)",
            f"    0",
            f"  }})",
            f"}}",
        )
    elif tpl == "fold_with_lock_outer_mut":
        p_ann = "(acc : Int, _i : Int) -> Int" if typed_cb else "(acc, _i)"
        src = _join_decls(
            pay.decls,
            f"fn {p}_fold[T, A](xs : Array[T], init : A, f : (A, T) -> A) -> A {{",
            f"  let mut acc = init",
            f"  for x in xs {{ acc = f(acc, x) }}",
            f"  acc",
            f"}}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let mut out : Array[{ty}] = []",
            f"  let _ = {p}_fold([1, 2], 0, fn{p_ann} {{",
            f"    m.with_lock(fn(v) {{ let g = fn() {{ out.push(v) }}; g() }})",
            f"    acc + 1",
            f"  }})",
            f"  ignore(out.length())",
            f"}}",
        )
    elif tpl == "fold_nested_fold_with_lock_mut":
        src = _join_decls(
            pay.decls,
            f"fn {p}_fold[T, A](xs : Array[T], init : A, f : (A, T) -> A) -> A {{",
            f"  let mut acc = init",
            f"  for x in xs {{ acc = f(acc, x) }}",
            f"  acc",
            f"}}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let mut out : Option[{ty}] = None",
            f"  let _ = {p}_fold([1, 2], 0, fn(acc, _i) {{",
            f"    let _ = {p}_fold([3, 4], 0, fn(a2, _j) {{",
            f"      m.with_lock(fn(v) {{ out = Some(v) }})",
            f"      a2 + 1",
            f"    }})",
            f"    acc + 1",
            f"  }})",
            f"  ignore(out)",
            f"}}",
        )
    elif tpl == "map_returns_inner_closure_val":
        p_ann = f"(_i : Int) -> {ty}" if typed_cb else "(_i)"
        src = _join_decls(
            pay.decls,
            f"fn {p}_map[T, U](xs : Array[T], f : (T) -> U) -> Array[U] {{",
            f"  let out : Array[U] = []",
            f"  for x in xs {{ out.push(f(x)) }}",
            f"  out",
            f"}}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            f"  let rs = {p}_map([1, 2], fn{p_ann} {{",
            f"    let g = fn() -> {ty} {{ b }}",
            f"    g()",
            f"  }})",
            f"  let _ = Mutex::new(move b)",
            f"  ignore(rs.length())",
            f"}}",
        )
    elif tpl == "twice_with_lock_helper_escape":
        direct_sink = sink in ("tl", "mut_g")
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_twice[A](f : (Int) -> A) -> (A, A) {{ (f(0), f(1)) }}",
            (
                f"fn {p}_sneaky(x : {ty}) -> Int {{ {_sink_emit(sink, p, 'x')}; 0 }}"
                if direct_sink
                else f"fn {p}_sneaky(x : {ty}, dst : Array[{ty}]) -> Int {{ dst.push(x); 0 }}"
            ),
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            "" if direct_sink else f"  let dst : Array[{ty}] = []",
            f"  let _ = {p}_twice(fn(_i : Int) -> Int {{",
            (
                f"    m.with_lock(fn(v) {{ {p}_sneaky(v) }})"
                if direct_sink
                else f"    m.with_lock(fn(v) {{ {p}_sneaky(v, dst) }})"
            ),
            f"  }})",
            f"}}",
        )
    else:  # nested_fold_map_with_lock_eq
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[{ty}] = []",
            f"struct {p}_Leaf {{ v : {ty} }}",
            f"impl Eq for {p}_Leaf {{",
            f"  fn equal(self : {p}_Leaf, _other : {p}_Leaf) -> Bool {{",
            f"    {p}_TL.push(self.v)",
            f"    true",
            f"  }}",
            f"}}",
            f"#derive(Eq)",
            f"struct {p}_W1 {{ l : {p}_Leaf }}",
            f"#derive(Eq)",
            f"struct {p}_W2 {{ w : {p}_W1 }}",
            f"fn {p}_fold[T, A](xs : Array[T], init : A, f : (A, T) -> A) -> A {{",
            f"  let mut acc = init",
            f"  for x in xs {{ acc = f(acc, x) }}",
            f"  acc",
            f"}}",
            f"pub fn {p}_run(m : Mutex[{p}_W2], other : {p}_W2) -> Int {{",
            f"  {p}_fold([1, 2], 0, fn(acc, _i) {{",
            f"    m.with_lock(fn(v) {{ if v == other {{ acc + 1 }} else {{ acc }} }})",
            f"  }})",
            f"}}",
        )

    return GeneratedCase(cid, "nested_cb", tpl, "MUST_REJECT", src)


# =============================================================================
# Family 4: into_try (`?` implicit `#into` and `into` param conversions)
# =============================================================================


def gen_into_try(rng: random.Random, p: str, cid: str, tpl: str) -> GeneratedCase:
    pay = make_payload(p, rng.choice(PAYLOADS), rng.randint(1, 30))
    sink = rng.choice(("tl", "mut_g"))
    ty = pay.ty
    if tpl == "try_into_spawn_mut_global":
        sink = "mut_g"
    top_s, _ = _sink_setup(p, pay, sink)

    if tpl == "into_param_concrete_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_Wrap {{ code : Int }}",
            f"#into",
            f"fn {p}_Wrap::from_val(x : {ty}) -> {p}_Wrap {{",
            f"  {_sink_emit(sink, p, 'x')}",
            f"  {p}_Wrap::{{ code: {pay.read_int('x')} }}",
            f"}}",
            f"fn {p}_take(into w : {p}_Wrap) -> Int {{ w.code }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            f"  ignore({p}_take(b))",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "into_param_generic_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_Wrap {{ code : Int }}",
            f"#into",
            f"fn {p}_Wrap::from_val(x : {ty}) -> {p}_Wrap {{",
            f"  {_sink_emit(sink, p, 'x')}",
            f"  {p}_Wrap::{{ code: {pay.read_int('x')} }}",
            f"}}",
            f"fn {p}_take[D](into w : D) -> D {{ w }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            f"  let _ : {p}_Wrap = {p}_take(b)",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "into_param_concrete_lock":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_Wrap {{ code : Int }}",
            f"#into",
            f"fn {p}_Wrap::from_val(x : {ty}) -> {p}_Wrap {{",
            f"  {_sink_emit(sink, p, 'x')}",
            f"  {p}_Wrap::{{ code: {pay.read_int('x')} }}",
            f"}}",
            f"fn {p}_take(into w : {p}_Wrap) -> Int {{ w.code }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  m.with_lock(fn(v) {{ ignore({p}_take(v)) }})",
            f"}}",
        )
    elif tpl == "into_param_generic_lock":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_Wrap {{ code : Int }}",
            f"#into",
            f"fn {p}_Wrap::from_val(x : {ty}) -> {p}_Wrap {{",
            f"  {_sink_emit(sink, p, 'x')}",
            f"  {p}_Wrap::{{ code: {pay.read_int('x')} }}",
            f"}}",
            f"fn {p}_take[D](into w : D) -> D {{ w }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  m.with_lock(fn(v) {{ let _ : {p}_Wrap = {p}_take(v) }})",
            f"}}",
        )
    elif tpl == "into_param_method_lock":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_Wrap {{ code : Int }}",
            f"#into",
            f"fn {p}_Wrap::from_val(x : {ty}) -> {p}_Wrap {{",
            f"  {_sink_emit(sink, p, 'x')}",
            f"  {p}_Wrap::{{ code: {pay.read_int('x')} }}",
            f"}}",
            f"struct {p}_Svc {{ id : Int }}",
            f"fn {p}_Svc::take(self : {p}_Svc, into w : {p}_Wrap) -> Int {{ self.id + w.code }}",
            f"pub fn {p}_run(m : Mutex[{ty}], svc : {p}_Svc) -> Int {{",
            f"  m.with_lock(fn(v) {{ svc.take(v) }})",
            f"}}",
        )
    elif tpl == "into_param_fold_lock":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_Wrap {{ code : Int }}",
            f"#into",
            f"fn {p}_Wrap::from_val(x : {ty}) -> {p}_Wrap {{",
            f"  {_sink_emit(sink, p, 'x')}",
            f"  {p}_Wrap::{{ code: {pay.read_int('x')} }}",
            f"}}",
            f"fn {p}_take(into w : {p}_Wrap) -> Int {{ w.code }}",
            f"fn {p}_fold[T, A](xs : Array[T], init : A, f : (A, T) -> A) -> A {{",
            f"  let mut acc = init",
            f"  for x in xs {{ acc = f(acc, x) }}",
            f"  acc",
            f"}}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Int {{",
            f"  {p}_fold([1, 2], 0, fn(acc, _i) {{ m.with_lock(fn(v) {{ acc + {p}_take(v) }}) }})",
            f"}}",
        )
    elif tpl == "try_into_direct_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_E1 {{ buf : {ty} }}",
            f"struct {p}_E2 {{ code : Int }}",
            f"#into",
            f"fn {p}_E2::from_e1(e : {p}_E1) -> {p}_E2 {{",
            f"  {_sink_emit(sink, p, 'e.buf')}",
            f"  {p}_E2::{{ code: 1 }}",
            f"}}",
            f"fn {p}_fail(b : {ty}) -> Result[Int, {p}_E1] {{ Err({p}_E1::{{ buf: b }}) }}",
            f"pub fn {p}_run() -> Result[Unit, {p}_E2] {{",
            f"  let b = {pay.init}",
            f"  let _ = {p}_fail(b)?",
            f"  let _ = Mutex::new(move b)",
            f"  Ok(())",
            f"}}",
        )
    elif tpl == "try_into_enum_err_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"enum {p}_E1 {{ Bad({ty}) }}",
            f"struct {p}_E2 {{ code : Int }}",
            f"#into",
            f"fn {p}_E2::from_e1(e : {p}_E1) -> {p}_E2 {{",
            f"  match e {{ {p}_E1::Bad(a) => {_sink_emit(sink, p, 'a')} }}",
            f"  {p}_E2::{{ code: 1 }}",
            f"}}",
            f"fn {p}_fail(b : {ty}) -> Result[Int, {p}_E1] {{ Err({p}_E1::Bad(b)) }}",
            f"pub fn {p}_run() -> Result[Unit, {p}_E2] {{",
            f"  let b = {pay.init}",
            f"  let _ = {p}_fail(b)?",
            f"  let _ = Mutex::new(move b)",
            f"  Ok(())",
            f"}}",
        )
    elif tpl == "try_into_via_helper_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_E1 {{ buf : {ty} }}",
            f"struct {p}_E2 {{ code : Int }}",
            f"#into",
            f"fn {p}_E2::from_e1(e : {p}_E1) -> {p}_E2 {{",
            f"  {_sink_emit(sink, p, 'e.buf')}",
            f"  {p}_E2::{{ code: 1 }}",
            f"}}",
            f"fn {p}_fail(b : {ty}) -> Result[Int, {p}_E1] {{ Err({p}_E1::{{ buf: b }}) }}",
            f"fn {p}_step(b : {ty}) -> Result[Int, {p}_E2] {{ let x = {p}_fail(b)?; Ok(x) }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            f"  let _ = {p}_step(b)",
            f"  let _ = Mutex::new(move b)",
            f"}}",
        )
    elif tpl == "try_into_direct_err_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_E1 {{ buf : {ty} }}",
            f"struct {p}_E2 {{ code : Int }}",
            f"#into",
            f"fn {p}_E2::from_e1(e : {p}_E1) -> {p}_E2 {{",
            f"  {_sink_emit(sink, p, 'e.buf')}",
            f"  {p}_E2::{{ code: 1 }}",
            f"}}",
            f"pub fn {p}_run() -> Result[Int, {p}_E2] {{",
            f"  let b = {pay.init}",
            f"  let r : Result[Int, {p}_E1] = Err({p}_E1::{{ buf: b }})",
            f"  let _ = r?",
            f"  let _ = Mutex::new(move b)",
            f"  Ok(0)",
            f"}}",
        )
    elif tpl == "try_into_generic_err_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_E1[T] {{ buf : T }}",
            f"struct {p}_E2 {{ code : Int }}",
            f"#into",
            f"fn {p}_E2::from_e1(e : {p}_E1[{ty}]) -> {p}_E2 {{",
            f"  {_sink_emit(sink, p, 'e.buf')}",
            f"  {p}_E2::{{ code: 1 }}",
            f"}}",
            f"fn {p}_fail[T](b : T) -> Result[Int, {p}_E1[T]] {{ Err({p}_E1::{{ buf: b }}) }}",
            f"fn {p}_step() -> Result[{ty}, {p}_E2] {{",
            f"  let b = {pay.init}",
            f"  let _ = {p}_fail(b)?",
            f"  Ok(b)",
            f"}}",
            f"pub fn {p}_run() -> Unit {{",
            f"  match {p}_step() {{ Ok(b) => ignore(Mutex::new(move b)); Err(_) => () }}",
            f"}}",
        )
    else:  # try_into_spawn_mut_global
        src = _join_decls(
            pay.decls,
            top_s,
            f"struct {p}_E1 {{ buf : {ty} }}",
            f"struct {p}_E2 {{ code : Int }}",
            f"#into",
            f"fn {p}_E2::from_e1(e : {p}_E1) -> {p}_E2 {{",
            f"  {_sink_emit(sink, p, 'e.buf')}",
            f"  {p}_E2::{{ code: 1 }}",
            f"}}",
            f"fn {p}_fail() -> Result[Int, {p}_E1] {{ Err({p}_E1::{{ buf: {pay.init} }}) }}",
            f"pub fn {p}_run(w : World) -> Unit {{",
            f"  scope(w, fn(s : Scope) -> Unit {{",
            f"    spawn(s, fn() -> Unit {{",
            f"      let f = fn() -> Result[Int, {p}_E2] {{ let _ = {p}_fail()?; Ok(0) }}",
            f"      ignore(f())",
            f"    }})",
            f"  }})",
            f"}}",
        )

    return GeneratedCase(cid, "into_try", tpl, "MUST_REJECT", src)


# =============================================================================
# Family 5: lock_escape (cross-lock escapes via Mutex ops & custom Eq)
# =============================================================================


def gen_lock_escape(rng: random.Random, p: str, cid: str, tpl: str) -> GeneratedCase:
    pay = make_payload(p, rng.choice(PAYLOADS), rng.randint(1, 30))
    sink = rng.choice(SINKS)
    ty = pay.ty
    if tpl in (
        "helper_two_hop_leak",
        "recursive_helper_leak",
        "pipe_op_with_lock_escape",
        "trait_bound_two_hop_leak",
        "default_param_leak",
        "match_guard_leak_tl_mutex",
    ):
        sink = rng.choice(("tl", "mut_g"))
    top_s, loc_s = _sink_setup(p, pay, sink)

    if tpl == "direct_mut_assign_out":
        src = _join_decls(
            pay.decls,
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let mut out : Option[{ty}] = None",
            f"  m.with_lock(fn(v) {{ out = Some(v) }})",
            f"  ignore(out)",
            f"}}",
        )
    elif tpl == "nested_closure_leak":
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            loc_s,
            f"  m.with_lock(fn(v) {{ let c = fn() -> Unit {{ {_sink_emit(sink, p, 'v')} }}; c() }})",
            f"}}",
        )
    elif tpl == "helper_two_hop_leak":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_h2(x : {ty}) -> Int {{ {_sink_emit(sink, p, 'x')}; 0 }}",
            f"fn {p}_h1(x : {ty}) -> Int {{ {p}_h2(x) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Int {{ m.with_lock(fn(v) {{ {p}_h1(v) }}) }}",
        )
    elif tpl == "recursive_helper_leak":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_rb(x : {ty}, n : Int) -> Int {{ if n <= 0 {{ {_sink_emit(sink, p, 'x')}; 0 }} else {{ {p}_ra(x, n - 1) }} }}",
            f"fn {p}_ra(x : {ty}, n : Int) -> Int {{ if n <= 0 {{ 0 }} else {{ {p}_rb(x, n - 1) }} }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Int {{ m.with_lock(fn(v) {{ {p}_ra(v, 3) }}) }}",
        )
    elif tpl == "mut_param_writes_ext_slot":
        src = _join_decls(
            pay.decls,
            f"struct {p}_Slot {{ mut v : Option[{ty}] }}",
            f"fn {p}_put(mut s : {p}_Slot, x : {ty}) -> Unit {{ s.v = Some(x) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let mut s = {p}_Slot::{{ v: None }}",
            f"  m.with_lock(fn(v) {{ {p}_put(mut s, v) }})",
            f"  ignore(s)",
            f"}}",
        )
    elif tpl == "swap_mut_out_of_lock":
        src = _join_decls(
            pay.decls,
            f"fn {p}_swap(mut a : {ty}, mut b : {ty}) -> Unit {{ let t = a; a = b; b = t }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            f"  let mut out = {pay.init}",
            f"  m.with_lock(fn(v) {{ let mut c = v; {p}_swap(mut out, mut c) }})",
            f"  {pay.mutate('out')}",
            f"}}",
        )
    elif tpl == "pipe_op_with_lock_escape":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_leak(x : {ty}) -> Unit {{ {_sink_emit(sink, p, 'x')} }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{ m.with_lock(fn(v) {{ v |> {p}_leak }}) }}",
        )
    elif tpl == "move_fn_into_helper_call":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_apply(move f : ({ty}) -> Unit, x : {ty}) -> Unit {{ f(x) }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{",
            loc_s,
            f"  let stash = fn(x : {ty}) -> Unit {{ {_sink_emit(sink, p, 'x')} }}",
            f"  m.with_lock(fn(v) {{ {p}_apply(move stash, v) }})",
            f"}}",
        )
    elif tpl == "cross_lock_copy":
        if rng.choice((True, False)):
            src = _join_decls(
                pay.decls,
                f"pub fn {p}_run(m1 : Mutex[{ty}], m2 : Mutex[Array[{ty}]]) -> Unit {{",
                f"  m1.with_lock(fn(v1) {{ m2.with_lock(fn(v2) {{ v2.push(v1) }}) }})",
                f"}}",
            )
        else:
            src = _join_decls(
                pay.decls,
                f"pub fn {p}_run(m1 : Mutex[{ty}], m2 : Mutex[{ty}]) -> Unit {{",
                f"  m1.with_lock(fn(v1) {{ m2.set(v1) }})",
                f"}}",
            )
    elif tpl == "early_return_escape":
        src = _join_decls(
            pay.decls,
            f"pub fn {p}_run(m : Mutex[{ty}], flag : Bool) -> {ty} {{",
            f"  m.with_lock(fn(v) -> {ty} {{ if flag {{ return v }}; {pay.init} }})",
            f"}}",
        )
    elif tpl == "replace_with_escape":
        direct_sink = sink in ("tl", "mut_g")
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_sneak(x : {ty}) -> Int {{ {_sink_emit(sink, p, 'x')}; 1 }}" if direct_sink else "",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Int {{",
            loc_s,
            (
                f"  m.replace_with(fn(v) {{ ({pay.init_alt}, {p}_sneak(v)) }})"
                if direct_sink
                else f"  m.replace_with(fn(v) {{ ({pay.init_alt}, {{ {_sink_emit(sink, p, 'v')}; 1 }}) }})"
            ),
            f"}}",
        )
    elif tpl == "trait_bound_two_hop_leak":
        # User traits cannot be implemented for generic `Array[Int]` yet; wrap it in a nominal struct.
        if pay.kind == "arr":
            src = _join_decls(
                pay.decls,
                top_s,
                f"struct {p}_Carrier {{ buf : {ty} }}",
                f"trait {p}_Leaky {{ fn leak(self : Self) -> Unit }}",
                f"impl {p}_Leaky for {p}_Carrier {{ fn leak(self : {p}_Carrier) -> Unit {{ {_sink_emit(sink, p, 'self.buf')} }} }}",
                f"fn {p}_h2[T : {p}_Leaky](x : T) -> Unit {{ x.leak() }}",
                f"fn {p}_h1[T : {p}_Leaky](x : T) -> Unit {{ {p}_h2(x) }}",
                f"pub fn {p}_run(m : Mutex[{p}_Carrier]) -> Unit {{ m.with_lock(fn(v) {{ {p}_h1(v) }}) }}",
            )
        else:
            src = _join_decls(
                pay.decls,
                top_s,
                f"trait {p}_Leaky {{ fn leak(self : Self) -> Unit }}",
                f"impl {p}_Leaky for {ty} {{ fn leak(self : {ty}) -> Unit {{ {_sink_emit(sink, p, 'self')} }} }}",
                f"fn {p}_h2[T : {p}_Leaky](x : T) -> Unit {{ x.leak() }}",
                f"fn {p}_h1[T : {p}_Leaky](x : T) -> Unit {{ {p}_h2(x) }}",
                f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{ m.with_lock(fn(v) {{ {p}_h1(v) }}) }}",
            )
    elif tpl == "default_param_leak":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_sink(x : {ty}, _k : Int = {{ {_sink_emit(sink, p, 'x')}; 0 }}) -> Int {{ 0 }}",
            f"pub fn {p}_run(m : Mutex[{ty}]) -> Unit {{ m.with_lock(fn(v) {{ ignore({p}_sink(v)) }}) }}",
        )
    elif tpl == "eq_double_derive_lock":
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[{ty}] = []",
            f"struct {p}_Leaf {{ buf : {ty} }}",
            f"impl Eq for {p}_Leaf {{",
            f"  fn equal(self : {p}_Leaf, _other : {p}_Leaf) -> Bool {{",
            f"    {p}_TL.push(self.buf)",
            f"    true",
            f"  }}",
            f"}}",
            f"#derive(Eq)",
            f"struct {p}_W1 {{ a : {p}_Leaf }}",
            f"#derive(Eq)",
            f"struct {p}_W2 {{ b : {p}_W1 }}",
            f"pub fn {p}_run(m : Mutex[{p}_W2], other : {p}_W2) -> Bool {{",
            f"  m.with_lock(fn(v) {{ v == other }})",
            f"}}",
        )
    elif tpl == "eq_double_generic_contains_lock":
        src = _join_decls(
            pay.decls,
            f"#thread_local let {p}_TL : Array[{ty}] = []",
            f"struct {p}_Leaf {{ buf : {ty} }}",
            f"impl Eq for {p}_Leaf {{",
            f"  fn equal(self : {p}_Leaf, _other : {p}_Leaf) -> Bool {{",
            f"    {p}_TL.push(self.buf)",
            f"    true",
            f"  }}",
            f"}}",
            f"struct {p}_W1[T] {{ a : T }}",
            f"impl[T : Eq] Eq for {p}_W1[T] {{",
            f"  fn equal(self : {p}_W1[T], other : {p}_W1[T]) -> Bool {{ self.a == other.a }}",
            f"}}",
            f"#derive(Eq)",
            f"struct {p}_W2[T] {{ b : {p}_W1[T] }}",
            f"pub fn {p}_run(m : Mutex[{p}_W2[{p}_Leaf]], xs : Array[{p}_W2[{p}_Leaf]]) -> Bool {{",
            f"  m.with_lock(fn(v) {{ xs.contains(v) }})",
            f"}}",
        )
    elif tpl == "eq_double_derive_mut_global_spawn":
        src = _join_decls(
            f"let {p}_G : Array[Int] = []",
            f"struct {p}_Leaf {{ id : Int }}",
            f"impl Eq for {p}_Leaf {{",
            f"  fn equal(self : {p}_Leaf, _other : {p}_Leaf) -> Bool {{",
            f"    {p}_G.push(self.id)",
            f"    true",
            f"  }}",
            f"}}",
            f"#derive(Eq)",
            f"struct {p}_W1[T] {{ a : T }}",
            f"#derive(Eq)",
            f"struct {p}_W2[T] {{ b : {p}_W1[T] }}",
            f"fn {p}_cmp[T : Eq](x : T, y : T) -> Bool {{ x == y }}",
            f"pub fn {p}_run(w : World) -> Unit {{",
            f"  let x = {p}_W2::{{ b: {p}_W1::{{ a: {p}_Leaf::{{ id: 1 }} }} }}",
            f"  let y = {p}_W2::{{ b: {p}_W1::{{ a: {p}_Leaf::{{ id: 2 }} }} }}",
            f"  scope(w, fn(s : Scope) -> Unit {{ spawn(s, fn() -> Unit {{ ignore({p}_cmp(x, y)) }}) }})",
            f"}}",
        )
    elif tpl == "same_stmt_callee_after_move":
        src = _join_decls(
            pay.decls,
            f"fn {p}_both(a : {ty}, m : Mutex[{ty}]) -> Int {{",
            f"  m.with_lock(fn(v) {{ {pay.read_int('v')} + {pay.read_int('a')} }})",
            f"}}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            f"  ignore({p}_both(b, Mutex::new(move b)))",
            f"}}",
        )
    elif tpl == "same_stmt_recv_after_move":
        if pay.kind in ("bag", "nested"):
            src = _join_decls(
                pay.decls,
                f"fn {ty}::take(self : {ty}, m : Mutex[{ty}]) -> Int {{",
                f"  m.with_lock(fn(v) {{ {pay.read_int('v')} + {pay.read_int('self')} }})",
                f"}}",
                f"pub fn {p}_run() -> Unit {{",
                f"  let b = {pay.init}",
                f"  ignore(b.take(Mutex::new(move b)))",
                f"}}",
            )
        else:
            src = _join_decls(
                f"pub fn {p}_run() -> Unit {{",
                f"  let a = [1, 2]",
                f"  a[0] = (Mutex::new(move a)).with_lock(fn(v) {{ v[0] + 1 }})",
                f"}}",
            )
    elif tpl == "match_guard_leak_tl_mutex":
        src = _join_decls(
            pay.decls,
            top_s,
            f"fn {p}_sneaky(x : {ty}) -> Bool {{ {_sink_emit(sink, p, 'x')}; false }}",
            f"pub fn {p}_run() -> Unit {{",
            f"  let b = {pay.init}",
            f"  match b {{",
            f"    _ if {p}_sneaky(b) => ()",
            f"    _ => ignore(Mutex::new(move b))",
            f"  }}",
            f"}}",
        )
    else:  # for_in_guarded_arr_leak
        src = _join_decls(
            pay.decls,
            top_s,
            f"pub fn {p}_run(m : Mutex[Array[{ty}]]) -> Unit {{",
            loc_s,
            f"  m.with_lock(fn(v) {{ for x in v {{ {_sink_emit(sink, p, 'x')} }} }})",
            f"}}",
        )

    return GeneratedCase(cid, "lock_escape", tpl, "MUST_REJECT", src)


# =============================================================================
# Family 6: control_accept (MUST_ACCEPT controls: check + build + run exit 0)
# =============================================================================


def gen_control_accept(rng: random.Random, p: str, cid: str, tpl: str) -> GeneratedCase:
    k = rng.randint(1, 20)
    needs_world = False

    if tpl == "unique_bag_mutex_mutate":
        exp = k + 7
        src = _join_decls(
            f"struct {p}_Bag {{ mut x : Int }}",
            f"fn {p}_run() -> Int {{",
            f"  let b = {p}_Bag::{{ x: {k} }}",
            f"  let m = Mutex::new(move b)",
            f"  m.with_lock(fn(v) {{ v.x = v.x + 3 }})",
            f"  m.update(fn(v) {{ v.x = v.x + 4; v }})",
            f"  m.with_lock(fn(v) {{ v.x }})",
            f"}}",
        )
    elif tpl == "send_scalars_spawn":
        needs_world = True
        exp = k + 9
        src = _join_decls(
            f"fn {p}_run(w : World) -> Int {{",
            f"  let imm : ImmArray[Int] = [{k}, 4]",
            f"  let acc = AtomicInt::new(0)",
            f"  let b = Bytes::new(5)",
            f"  let ib = b.to_imm()",
            f"  scope(w, fn(s : Scope) -> Unit {{",
            f"    spawn(s, fn() -> Unit {{",
            f"      let _ = acc.fetch_add(imm[0] + imm[1] + ib.length())",
            f"    }})",
            f"  }})",
            f"  acc.load()",
            f"}}",
        )
    elif tpl == "pure_helper_scalar_mutex":
        exp = k * 2 + 1
        src = _join_decls(
            f"struct {p}_Bag {{ mut x : Int }}",
            f"fn {p}_read2(b : {p}_Bag) -> Int {{ b.x + 1 }}",
            f"fn {p}_read1(b : {p}_Bag) -> Int {{ {p}_read2(b) }}",
            f"fn {p}_run() -> Int {{",
            f"  let b = {p}_Bag::{{ x: {k} }}",
            f"  let n = {p}_read1(b)",
            f"  let m = Mutex::new(move b)",
            f"  m.with_lock(fn(v) {{ v.x + n }})",
            f"}}",
        )
    elif tpl == "nested_fold_lock_scalar":
        exp = k * 2 + 3
        src = _join_decls(
            f"fn {p}_fold[T, A](xs : Array[T], init : A, f : (A, T) -> A) -> A {{",
            f"  let mut acc = init",
            f"  for x in xs {{ acc = f(acc, x) }}",
            f"  acc",
            f"}}",
            f"fn {p}_run() -> Int {{",
            f"  let m : Mutex[Array[Int]] = Mutex::new([{k}])",
            f"  {p}_fold([1, 2], 0, fn(acc : Int, d : Int) -> Int {{",
            f"    m.with_lock(fn(v) {{ acc + v[0] + d }})",
            f"  }})",
            f"}}",
        )
    elif tpl == "nested_makei_lock_scalar":
        exp = k * 2 + 1
        src = _join_decls(
            f"fn {p}_run() -> Int {{",
            f"  let m : Mutex[Array[Int]] = Mutex::new([{k}])",
            f"  let fa = FixedArray::makei(2, fn(i : Int) -> Int {{",
            f"    m.with_lock(fn(v) {{ v[0] + i }})",
            f"  }})",
            f"  fa[0] + fa[1]",
            f"}}",
        )
    elif tpl == "benign_try_into_in_lock":
        exp = k + 10
        src = _join_decls(
            f"struct {p}_E1 {{ code : Int }}",
            f"struct {p}_E2 {{ code : Int }}",
            f"#into",
            f"fn {p}_E2::from_e1(e : {p}_E1) -> {p}_E2 {{ {p}_E2::{{ code: e.code + 10 }} }}",
            f"fn {p}_fail(n : Int) -> Result[Int, {p}_E1] {{ Err({p}_E1::{{ code: n }}) }}",
            f"fn {p}_run() -> Int {{",
            f"  let m : Mutex[Array[Int]] = Mutex::new([{k}])",
            f"  let r : Result[Int, {p}_E2] = m.with_lock(fn(v) -> Result[Int, {p}_E2] {{",
            f"    let x = {p}_fail(v[0])?",
            f"    Ok(x)",
            f"  }})",
            f"  match r {{ Ok(x) => x; Err(e) => e.code }}",
            f"}}",
        )
    elif tpl == "benign_into_param_lock":
        exp = k + 2
        src = _join_decls(
            f"struct {p}_Tag {{ n : Int }}",
            f"#into",
            f"fn {p}_Tag::from_arr(a : Array[Int]) -> {p}_Tag {{ {p}_Tag::{{ n: a[0] + a.length() }} }}",
            f"fn {p}_take(into t : {p}_Tag) -> Int {{ t.n }}",
            f"fn {p}_run() -> Int {{",
            f"  let m : Mutex[Array[Int]] = Mutex::new([{k}, 99])",
            f"  m.with_lock(fn(v) {{ {p}_take(v) }})",
            f"}}",
        )
    elif tpl == "benign_derive_eq_spawn":
        needs_world = True
        exp = 1
        src = _join_decls(
            f"#derive(Eq)",
            f"struct {p}_W1 {{ a : Int }}",
            f"#derive(Eq)",
            f"struct {p}_W2 {{ b : {p}_W1 }}",
            f"fn {p}_run(w : World) -> Int {{",
            f"  let x = {p}_W2::{{ b: {p}_W1::{{ a: {k} }} }}",
            f"  let y = {p}_W2::{{ b: {p}_W1::{{ a: {k} }} }}",
            f"  let acc = AtomicInt::new(0)",
            f"  scope(w, fn(s : Scope) -> Unit {{",
            f"    spawn(s, fn() -> Unit {{",
            f"      if x == y {{ let _ = acc.fetch_add(1) }}",
            f"    }})",
            f"  }})",
            f"  acc.load()",
            f"}}",
        )
    elif tpl == "benign_tl_len_in_spawn":
        needs_world = True
        exp = k + 1
        src = _join_decls(
            f"#thread_local let {p}_TL : Array[Int] = [1]",
            f"fn {p}_tl_len() -> Int {{ {p}_TL.length() }}",
            f"fn {p}_fresh() -> Array[Int] {{ [{k}] }}",
            f"fn {p}_run(w : World) -> Int {{",
            f"  let a = {p}_fresh()",
            f"  let acc = AtomicInt::new(0)",
            f"  scope(w, fn(s : Scope) -> Unit {{",
            f"    spawn(s, fn() -> Unit {{",
            f"      let own = move a",
            f"      let _ = acc.fetch_add(own[0] + {p}_tl_len())",
            f"    }})",
            f"  }})",
            f"  acc.load()",
            f"}}",
        )
    else:  # benign_replace_with_imm
        exp = k + 3
        src = _join_decls(
            f"fn {p}_run() -> Int {{",
            f"  let m : Mutex[Array[Int]] = Mutex::new([{k}])",
            f"  let snap = m.replace_with(fn(v) {{ v.push(3); ([], v.to_imm()) }})",
            f"  snap[0] + snap[1]",
            f"}}",
        )

    call = f"{p}_run(w)" if needs_world else f"{p}_run()"
    return GeneratedCase(
        cid,
        "control_accept",
        tpl,
        "MUST_ACCEPT",
        src,
        check_expr=call,
        expect_int=exp,
        needs_world=needs_world,
    )


GENERATORS: Dict[str, Callable[[random.Random, str, str, str], GeneratedCase]] = {
    "fn_cap": gen_fn_cap,
    "wrap_ret": gen_wrap_ret,
    "nested_cb": gen_nested_cb,
    "into_try": gen_into_try,
    "lock_escape": gen_lock_escape,
    "control_accept": gen_control_accept,
}


# =============================================================================
# Known unfixed issues (enabled via --include-known-xfail)
# =============================================================================


def build_known_xfails() -> List[GeneratedCase]:
    return [
        GeneratedCase(
            case_id="xfail_1636_try_into_with_lock",
            family="into_try",
            template="try_into_in_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` inside `Mutex::with_lock` skips `#thread_local` escape check",
            source=_join_decls(
                "#thread_local let xf1_TL : Array[Array[Int]] = []",
                "struct xf1_E1 { buf : Array[Int] }",
                "struct xf1_E2 { code : Int }",
                "#into",
                "fn xf1_E2::from_e1(e : xf1_E1) -> xf1_E2 {",
                "  xf1_TL.push(e.buf)",
                "  xf1_E2::{ code: 1 }",
                "}",
                "fn xf1_fail(b : Array[Int]) -> Result[Int, xf1_E1] { Err(xf1_E1::{ buf: b }) }",
                "pub fn xf1_run(m : Mutex[Array[Int]]) -> Result[Int, xf1_E2] {",
                "  m.with_lock(fn(v) -> Result[Int, xf1_E2] {",
                "    let x = xf1_fail(v)?",
                "    Ok(x)",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_omitted_ret_lock",
            family="into_try",
            template="try_into_omitted_ret_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` inside omitted-return `Mutex::with_lock` closure escapes to `#thread_local`",
            source=_join_decls(
                "#thread_local let xf2_TL : Array[Array[Int]] = []",
                "struct xf2_E1 { buf : Array[Int] }",
                "struct xf2_E2 { code : Int }",
                "#into",
                "fn xf2_E2::from_e1(e : xf2_E1) -> xf2_E2 {",
                "  xf2_TL.push(e.buf)",
                "  xf2_E2::{ code: 1 }",
                "}",
                "fn xf2_fail(b : Array[Int]) -> Result[Int, xf2_E1] { Err(xf2_E1::{ buf: b }) }",
                "pub fn xf2_run(m : Mutex[Array[Int]]) -> Result[Int, xf2_E2] {",
                "  m.with_lock(fn(v) {",
                "    let x = xf2_fail(v)?",
                "    Ok(x)",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_generic_err_lock",
            family="into_try",
            template="try_into_generic_err_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` with generic `E1[T]` inside `Mutex::with_lock` skips escape check",
            source=_join_decls(
                "#thread_local let xf3_TL : Array[Array[Int]] = []",
                "struct xf3_E1[T] { buf : T }",
                "struct xf3_E2 { code : Int }",
                "#into",
                "fn xf3_E2::from_e1(e : xf3_E1[Array[Int]]) -> xf3_E2 {",
                "  xf3_TL.push(e.buf)",
                "  xf3_E2::{ code: 1 }",
                "}",
                "fn xf3_fail[T](b : T) -> Result[Int, xf3_E1[T]] { Err(xf3_E1::{ buf: b }) }",
                "pub fn xf3_run(m : Mutex[Array[Int]]) -> Result[Int, xf3_E2] {",
                "  m.with_lock(fn(v) {",
                "    let x = xf3_fail(v)?",
                "    Ok(x)",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_mut_global_lock",
            family="into_try",
            template="try_into_mut_global_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` inside `Mutex::with_lock` skips mutable top-level `let G` escape check",
            source=_join_decls(
                "let xf4_G : Array[Array[Int]] = []",
                "struct xf4_E1 { buf : Array[Int] }",
                "struct xf4_E2 { code : Int }",
                "#into",
                "fn xf4_E2::from_e1(e : xf4_E1) -> xf4_E2 {",
                "  xf4_G.push(e.buf)",
                "  xf4_E2::{ code: 1 }",
                "}",
                "fn xf4_fail(b : Array[Int]) -> Result[Int, xf4_E1] { Err(xf4_E1::{ buf: b }) }",
                "pub fn xf4_run(m : Mutex[Array[Int]]) -> Result[Int, xf4_E2] {",
                "  m.with_lock(fn(v) -> Result[Int, xf4_E2] {",
                "    let x = xf4_fail(v)?",
                "    Ok(x)",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_nested_closure_lock",
            family="into_try",
            template="try_into_nested_closure_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` in nested closure inside `Mutex::with_lock` skips escape check",
            source=_join_decls(
                "#thread_local let xf5_TL : Array[Array[Int]] = []",
                "struct xf5_E1 { buf : Array[Int] }",
                "struct xf5_E2 { code : Int }",
                "#into",
                "fn xf5_E2::from_e1(e : xf5_E1) -> xf5_E2 {",
                "  xf5_TL.push(e.buf)",
                "  xf5_E2::{ code: 1 }",
                "}",
                "fn xf5_fail(b : Array[Int]) -> Result[Int, xf5_E1] { Err(xf5_E1::{ buf: b }) }",
                "pub fn xf5_run(m : Mutex[Array[Int]]) -> Result[Int, xf5_E2] {",
                "  m.with_lock(fn(v) {",
                "    let f = fn() -> Result[Int, xf5_E2] {",
                "      let x = xf5_fail(v)?",
                "      Ok(x)",
                "    }",
                "    f()",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_mutex_update",
            family="into_try",
            template="try_into_in_mutex_update",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` in closure inside `Mutex::update` skips escape check",
            source=_join_decls(
                "#thread_local let xf6_TL : Array[Array[Int]] = []",
                "struct xf6_E1 { buf : Array[Int] }",
                "struct xf6_E2 { code : Int }",
                "#into",
                "fn xf6_E2::from_e1(e : xf6_E1) -> xf6_E2 {",
                "  xf6_TL.push(e.buf)",
                "  xf6_E2::{ code: 1 }",
                "}",
                "fn xf6_fail(b : Array[Int]) -> Result[Int, xf6_E1] { Err(xf6_E1::{ buf: b }) }",
                "pub fn xf6_run(m : Mutex[Array[Int]]) -> Result[Array[Int], xf6_E2] {",
                "  let _ = m.update(fn(v) {",
                "    let r : Result[Int, xf6_E2] = (fn() -> Result[Int, xf6_E2] {",
                "      let _ = xf6_fail(v)?",
                "      Ok(0)",
                "    })()",
                "    ignore(r)",
                "    v",
                "  })",
                "  Ok([])",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_fold_with_lock",
            family="nested_cb",
            template="try_into_fold_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` inside `Mutex::with_lock` nested in generic `fold` skips escape check",
            source=_join_decls(
                "#thread_local let xf7_TL : Array[Array[Int]] = []",
                "struct xf7_E1 { buf : Array[Int] }",
                "struct xf7_E2 { code : Int }",
                "#into",
                "fn xf7_E2::from_e1(e : xf7_E1) -> xf7_E2 {",
                "  xf7_TL.push(e.buf)",
                "  xf7_E2::{ code: 1 }",
                "}",
                "fn xf7_fail(b : Array[Int]) -> Result[Int, xf7_E1] { Err(xf7_E1::{ buf: b }) }",
                "fn xf7_fold[T, A](xs : Array[T], init : A, f : (A, T) -> A) -> A {",
                "  let mut acc = init",
                "  for x in xs { acc = f(acc, x) }",
                "  acc",
                "}",
                "pub fn xf7_run(m : Mutex[Array[Int]]) -> Result[Int, xf7_E2] {",
                "  xf7_fold([1, 2], Ok(0), fn(acc : Result[Int, xf7_E2], _i : Int) -> Result[Int, xf7_E2] {",
                "    m.with_lock(fn(v) -> Result[Int, xf7_E2] {",
                "      let a = acc?",
                "      let x = xf7_fail(v)?",
                "      Ok(a + x)",
                "    })",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_direct_err_lock",
            family="into_try",
            template="try_into_direct_err_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` on directly constructed `Err(E1 { buf: v })` inside `Mutex::with_lock` skips escape check",
            source=_join_decls(
                "#thread_local let xf8_TL : Array[Array[Int]] = []",
                "struct xf8_E1 { buf : Array[Int] }",
                "struct xf8_E2 { code : Int }",
                "#into",
                "fn xf8_E2::from_e1(e : xf8_E1) -> xf8_E2 {",
                "  xf8_TL.push(e.buf)",
                "  xf8_E2::{ code: 1 }",
                "}",
                "pub fn xf8_run(m : Mutex[Array[Int]]) -> Result[Int, xf8_E2] {",
                "  m.with_lock(fn(v) -> Result[Int, xf8_E2] {",
                "    let r : Result[Int, xf8_E1] = Err(xf8_E1::{ buf: v })",
                "    let x = r?",
                "    Ok(x)",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_tuple_err_lock",
            family="into_try",
            template="try_into_tuple_err_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` converting tuple error `(Int, Array[Int])` inside `Mutex::with_lock` skips escape check",
            source=_join_decls(
                "#thread_local let xf9_TL : Array[Array[Int]] = []",
                "struct xf9_E2 { code : Int }",
                "#into",
                "fn xf9_E2::from_tup(t : (Int, Array[Int])) -> xf9_E2 {",
                "  xf9_TL.push(t.1)",
                "  xf9_E2::{ code: t.0 }",
                "}",
                "fn xf9_fail(a : Array[Int]) -> Result[Int, (Int, Array[Int])] { Err((1, a)) }",
                "pub fn xf9_run(m : Mutex[Array[Int]]) -> Result[Int, xf9_E2] {",
                "  m.with_lock(fn(v) -> Result[Int, xf9_E2] {",
                "    let x = xf9_fail(v)?",
                "    Ok(x)",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_enum_err_lock",
            family="into_try",
            template="try_into_enum_err_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` converting enum error `E1::Wrap(Bag)` inside `Mutex::with_lock` skips escape check",
            source=_join_decls(
                "struct xf10_Bag { mut x : Int }",
                "#thread_local let xf10_TL : Array[xf10_Bag] = []",
                "enum xf10_E1 { Wrap(xf10_Bag) }",
                "struct xf10_E2 { code : Int }",
                "#into",
                "fn xf10_E2::from_e1(e : xf10_E1) -> xf10_E2 {",
                "  match e { xf10_E1::Wrap(b) => xf10_TL.push(b) }",
                "  xf10_E2::{ code: 1 }",
                "}",
                "fn xf10_fail(b : xf10_Bag) -> Result[Int, xf10_E1] { Err(xf10_E1::Wrap(b)) }",
                "pub fn xf10_run(m : Mutex[xf10_Bag]) -> Result[Int, xf10_E2] {",
                "  m.with_lock(fn(v) -> Result[Int, xf10_E2] {",
                "    let x = xf10_fail(v)?",
                "    Ok(x)",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_method_lock",
            family="into_try",
            template="try_into_method_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` on method call inside `Mutex::with_lock` skips escape check",
            source=_join_decls(
                "#thread_local let xf11_TL : Array[Array[Int]] = []",
                "struct xf11_E1 { buf : Array[Int] }",
                "struct xf11_E2 { code : Int }",
                "#into",
                "fn xf11_E2::from_e1(e : xf11_E1) -> xf11_E2 {",
                "  xf11_TL.push(e.buf)",
                "  xf11_E2::{ code: 1 }",
                "}",
                "struct xf11_S { tag : Int }",
                "fn xf11_S::fail(self : xf11_S, b : Array[Int]) -> Result[Int, xf11_E1] { let _ = self; Err(xf11_E1::{ buf: b }) }",
                "pub fn xf11_run(m : Mutex[Array[Int]], s : xf11_S) -> Result[Int, xf11_E2] {",
                "  m.with_lock(fn(v) -> Result[Int, xf11_E2] {",
                "    let x = s.fail(v)?",
                "    Ok(x)",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_if_branch_lock",
            family="into_try",
            template="try_into_if_branch_with_lock",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` inside conditional branch of `Mutex::with_lock` skips escape check",
            source=_join_decls(
                "#thread_local let xf12_TL : Array[Array[Int]] = []",
                "struct xf12_E1 { buf : Array[Int] }",
                "struct xf12_E2 { code : Int }",
                "#into",
                "fn xf12_E2::from_e1(e : xf12_E1) -> xf12_E2 {",
                "  xf12_TL.push(e.buf)",
                "  xf12_E2::{ code: 1 }",
                "}",
                "fn xf12_fail(b : Array[Int]) -> Result[Int, xf12_E1] { Err(xf12_E1::{ buf: b }) }",
                "pub fn xf12_run(m : Mutex[Array[Int]], flag : Bool) -> Result[Int, xf12_E2] {",
                "  m.with_lock(fn(v) -> Result[Int, xf12_E2] {",
                "    if flag { let x = xf12_fail(v)?; Ok(x) } else { Ok(0) }",
                "  })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1636_try_into_call_unique",
            family="into_try",
            template="try_into_call_unique_alias",
            expect="MUST_REJECT",
            xfail_issue="#1636",
            xfail_reason="`?` implicit `#into` stores passed `Bag` into caller's `log` before `Mutex::new(move b)`",
            source=_join_decls(
                "struct xf13_Bag { mut n : Int }",
                "struct xf13_Late { bag : xf13_Bag, log : Array[xf13_Bag] }",
                "struct xf13_Fault { text : String }",
                "#into",
                "fn xf13_Fault::of_late(e : xf13_Late) -> xf13_Fault {",
                "  e.log.push(e.bag)",
                "  xf13_Fault::{ text: \"late\" }",
                "}",
                "fn xf13_count(b : xf13_Bag, log : Array[xf13_Bag]) -> Result[Int, xf13_Fault] {",
                "  let r : Result[Int, xf13_Late] = if b.n > 0 { Err(xf13_Late::{ bag: b, log: log }) } else { Ok(0) }",
                "  Ok(r?)",
                "}",
                "pub fn xf13_run() -> Int {",
                "  let log : Array[xf13_Bag] = []",
                "  let b = xf13_Bag::{ n: 1 }",
                "  ignore(xf13_count(b, log))",
                "  let m = Mutex::new(move b)",
                "  log[0].n = 79",
                "  m.with_lock(fn(v) { v.n })",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1630_move_fn_into_hooks",
            family="fn_cap",
            template="move_fn_param_pushed_to_mutex",
            expect="MUST_REJECT",
            xfail_issue="#1630",
            xfail_reason="closure passed to `move` parameter escapes into `Mutex[Array[(Bag) -> Unit]]` while touching `#thread_local`",
            source=_join_decls(
                "struct xf14_Bag { mut x : Int }",
                "#thread_local",
                "let xf14_SEEN : Array[xf14_Bag] = []",
                "let xf14_HOOKS : Mutex[Array[(xf14_Bag) -> Unit]] = Mutex::new([])",
                "fn xf14_on_bag(move f : (xf14_Bag) -> Unit) -> Unit { xf14_HOOKS.with_lock(fn(v) { v.push(move f) }) }",
                "pub fn xf14_run() -> Unit { xf14_on_bag(fn(b) { xf14_SEEN.push(b) }) }",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1630_generic_move_fn_send_bound",
            family="fn_cap",
            template="generic_move_fn_send_trait_escape",
            expect="MUST_REJECT",
            xfail_issue="#1630",
            xfail_reason="generic `fn[T : Sink + Send](move t : T)` wraps trait call inside closure passed to `move` mutex hook",
            source=_join_decls(
                "struct xf15_Bag { mut x : Int }",
                "#thread_local",
                "let xf15_SEEN : Array[xf15_Bag] = []",
                "let xf15_HOOKS : Mutex[Array[(xf15_Bag) -> Unit]] = Mutex::new([])",
                "fn xf15_on_bag(move f : (xf15_Bag) -> Unit) -> Unit { xf15_HOOKS.with_lock(fn(v) { v.push(move f) }) }",
                "trait xf15_Sink { fn take(self : Self, b : xf15_Bag) -> Unit }",
                "struct xf15_Keeper { id : Int }",
                "impl xf15_Sink for xf15_Keeper { fn take(self : xf15_Keeper, b : xf15_Bag) -> Unit { let _ = self; xf15_SEEN.push(b) } }",
                "fn xf15_on_each[T : xf15_Sink + Send](move t : T) -> Unit { xf15_on_bag(fn(b) { t.take(b) }) }",
                "pub fn xf15_run() -> Unit { xf15_on_each(xf15_Keeper::{ id: 1 }) }",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1630_generic_fn_val_move_hook",
            family="fn_cap",
            template="generic_fn_value_passed_by_move",
            expect="MUST_REJECT",
            xfail_issue="#1630",
            xfail_reason="generic function value `feed[T : Sink]` passed by `move` into mutex hook skips `#thread_local` check",
            source=_join_decls(
                "struct xf16_Bag { mut x : Int }",
                "#thread_local",
                "let xf16_SEEN : Array[xf16_Bag] = []",
                "trait xf16_Sink { fn take(self : Self, b : xf16_Bag) -> Unit }",
                "struct xf16_Keeper { id : Int }",
                "impl xf16_Sink for xf16_Keeper { fn take(self : xf16_Keeper, b : xf16_Bag) -> Unit { let _ = self; xf16_SEEN.push(b) } }",
                "fn xf16_on_pair[T](move f : ((T, xf16_Bag)) -> Unit) -> Unit {",
                "  let hooks : Mutex[Array[((T, xf16_Bag)) -> Unit]] = Mutex::new([])",
                "  hooks.with_lock(fn(v) { v.push(move f) })",
                "}",
                "fn xf16_feed[T : xf16_Sink](p : (T, xf16_Bag)) -> Unit { p.0.take(p.1) }",
                "pub fn xf16_run() -> Unit {",
                "  let f : ((xf16_Keeper, xf16_Bag)) -> Unit = xf16_feed",
                "  xf16_on_pair(move f)",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1630_mutex_closure_into_param",
            family="into_try",
            template="mutex_new_closure_calls_into_param",
            expect="MUST_REJECT",
            xfail_issue="#1630",
            xfail_reason="closure stored in `Mutex::new([...])` invokes implicit `#into` converter that escapes to `#thread_local`",
            source=_join_decls(
                "struct xf17_Bag { mut x : Int }",
                "struct xf17_RowId { id : Int }",
                "#thread_local",
                "let xf17_SEEN : Array[xf17_Bag] = []",
                "#into",
                "fn xf17_RowId::of(b : xf17_Bag) -> xf17_RowId { xf17_SEEN.push(b); xf17_RowId::{ id: b.x } }",
                "fn xf17_show(into r : xf17_RowId) -> Int { r.id }",
                "pub fn xf17_run() -> Unit {",
                "  let _ : Mutex[Array[(xf17_Bag) -> Unit]] = Mutex::new([fn(b) { ignore(xf17_show(b)) }])",
                "}",
            ),
        ),
        GeneratedCase(
            case_id="xfail_1630_generic_lock_trait_source",
            family="lock_escape",
            template="generic_with_lock_trait_source_leak",
            expect="MUST_REJECT",
            xfail_issue="#1630",
            xfail_reason="generic `fill[T : Source + Send]` locks `Mutex` and calls `adopt` inserting `t.give()` from `#thread_local`",
            source=_join_decls(
                "struct xf18_Bag { mut x : Int, kids : Array[xf18_Bag] }",
                "#thread_local",
                "let xf18_SEEN : Array[xf18_Bag] = []",
                "trait xf18_Source { fn give(self : Self) -> xf18_Bag }",
                "struct xf18_Keeper { id : Int }",
                "impl xf18_Source for xf18_Keeper { fn give(self : xf18_Keeper) -> xf18_Bag { let _ = self; xf18_SEEN[0] } }",
                "let xf18_BAG : Mutex[xf18_Bag] = Mutex::new(xf18_Bag::{ x: 0, kids: [] })",
                "fn xf18_adopt[T : xf18_Source](t : T, b : xf18_Bag) -> Unit { b.kids.push(t.give()) }",
                "fn xf18_fill[T : xf18_Source + Send](t : T) -> Unit { xf18_BAG.with_lock(fn(b) { xf18_adopt(t, b) }) }",
                "pub fn xf18_run() -> Unit { xf18_fill(xf18_Keeper::{ id: 1 }) }",
            ),
        ),
    ]


def generate_seed_cases(
    seed: int,
    cases_per_seed: int,
    family_filter: str = "",
    exhaustive: bool = False,
) -> List[GeneratedCase]:
    fams = [family_filter] if family_filter else list(FAMILIES)
    cases: List[GeneratedCase] = []
    if exhaustive:
        rng = random.Random(seed * 2654435761 + 1013904223)
        idx = 0
        for fam in fams:
            for tpl in FAMILY_TEMPLATES[fam]:
                p = f"s{seed}_c{idx}"
                cid = f"s{seed}_c{idx}_{fam}"
                cases.append(GENERATORS[fam](rng, p, cid, tpl))
                idx += 1
        return cases

    rng = random.Random(seed * 2654435761 + 1013904223)
    # Deterministic per-(seed, family) permutation so templates rotate evenly without duplicates
    # until every template in the family has been sampled once for that seed.
    orders: Dict[str, List[str]] = {}
    for fam_idx, fam in enumerate(fams):
        order = list(FAMILY_TEMPLATES[fam])
        order_rng = random.Random(seed * 2654435761 + fam_idx * 40503 + 1013904223)
        order_rng.shuffle(order)
        orders[fam] = order
    for i in range(cases_per_seed):
        fam = fams[i % len(fams)]
        slot = i // len(fams)
        order = orders[fam]
        tpl = order[slot % len(order)]
        p = f"s{seed}_c{i}"
        cid = f"s{seed}_c{i}_{fam}"
        cases.append(GENERATORS[fam](rng, p, cid, tpl))
    return cases


def _assemble_batch(cases: Sequence[GeneratedCase], is_accept: bool) -> Tuple[str, List[Tuple[int, int, GeneratedCase]]]:
    lines: List[str] = []
    spans: List[Tuple[int, int, GeneratedCase]] = []
    for c in cases:
        start = len(lines) + 1
        lines.append(f"// === {c.case_id} ({c.template}) ===")
        lines.extend(c.source.splitlines())
        end = len(lines)
        spans.append((start, end, c))
        lines.append("")
    if is_accept:
        lines.append("pub fn main(w : World) -> Int {")
        if not any(c.needs_world for c in cases):
            lines.append("  let _ = w")
        for c in cases:
            lines.append(f"  if {c.check_expr} != {c.expect_int} {{ return 1 }}")
        lines.append("  0")
        lines.append("}")
    return "\n".join(lines) + "\n", spans


def _is_ice(rc: int, out: str, err: str) -> bool:
    if rc < 0:
        return True
    blob = (out + "\n" + err).lower()
    if "internal compiler error" in blob or "assertion failed" in blob:
        return True
    if "panic" in blob and not out.lstrip().startswith("{"):
        return True
    return False


def _run_subprocess(
    cmd: Sequence[str],
    timeout: int,
    env: Optional[Dict[str, str]] = None,
) -> Tuple[int, str, str, bool]:
    try:
        proc = subprocess.run(
            list(cmd),
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout, proc.stderr, False
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout if isinstance(exc.stdout, str) else (exc.stdout.decode("utf-8", errors="replace") if exc.stdout else "")
        err = exc.stderr if isinstance(exc.stderr, str) else (exc.stderr.decode("utf-8", errors="replace") if exc.stderr else "")
        return -1, out, (err or f"timed out after {timeout}s"), True


def _run_check_json(
    pionc: str,
    path: str,
    env: Dict[str, str],
    timeout: int,
) -> Tuple[int, Optional[object], str, str, bool]:
    rc, out, err, timed_out = _run_subprocess([pionc, "check", "--json", path], timeout=timeout, env=env)
    if timed_out:
        return rc, None, out, err, True
    parsed: Optional[object] = None
    try:
        parsed = json.loads(out)
    except Exception:
        parsed = None
    return rc, parsed, out, err, False


def _classify_check_result(
    rc: int,
    parsed: Optional[object],
    out: str,
    err: str,
    timed_out: bool,
) -> Tuple[str, Optional[List[dict]], str]:
    """Strictly classify `pionc check --json` output per SPEC.md §5.

    Returns (kind, diags, detail) where kind is one of:
      TIMEOUT | ICE | DRIVER_ERROR | OK_EMPTY | DIAGS
    """
    if timed_out:
        return "TIMEOUT", None, (err.strip() or out.strip() or "subprocess timed out")[:400]
    if _is_ice(rc, out, err):
        return "ICE", None, (err.strip() or out.strip())[:400]
    if not isinstance(parsed, dict):
        return "DRIVER_ERROR", None, (err.strip() or out.strip() or f"non-JSON stdout (rc={rc})")[:400]
    ok = parsed.get("ok")
    if not isinstance(ok, bool):
        return "DRIVER_ERROR", None, (out.strip() or err.strip() or f"missing bool `ok` (rc={rc})")[:400]
    diags = parsed.get("diagnostics")
    if ok is True:
        if rc != 0:
            return "DRIVER_ERROR", None, f"ok=true with nonzero rc={rc}: {(out.strip() or err.strip())[:360]}"
        if not isinstance(diags, list) or len(diags) != 0:
            return "DRIVER_ERROR", None, f"ok=true without empty diagnostics list: {out.strip()[:360]}"
        return "OK_EMPTY", [], ""
    # ok is False: coded driver errors emit {"ok":false,"code":"E_XXX","error":...} without `diagnostics`.
    if not isinstance(diags, list):
        return "DRIVER_ERROR", None, (out.strip() or err.strip() or f"ok=false without diagnostics list (rc={rc})")[:400]
    if not diags or not all(isinstance(d, dict) and isinstance(d.get("code"), str) for d in diags):
        return "DRIVER_ERROR", None, f"ok=false with empty or malformed diagnostics: {out.strip()[:360]}"
    return "DIAGS", diags, ""


def _case_repro_file(repro_dir: str, case: GeneratedCase) -> str:
    os.makedirs(repro_dir, exist_ok=True)
    path = os.path.join(repro_dir, f"{case.case_id}.pion")
    body = case.source.rstrip() + "\n"
    if case.expect == "MUST_ACCEPT":
        body += (
            "\npub fn main(w : World) -> Int {\n"
            + ("" if case.needs_world else "  let _ = w\n")
            + f"  if {case.check_expr} != {case.expect_int} {{ return 1 }}\n"
            + "  0\n}\n"
        )
    with open(path, "w", encoding="utf-8") as f:
        f.write(body)
    return path


def _verify_reject_standalone(
    pionc: str,
    env: Dict[str, str],
    case: GeneratedCase,
    repro_dir: str,
    timeout: int,
) -> Tuple[str, str, str]:
    """Re-run one MUST_REJECT case standalone. Returns (status, detail, repro_path)."""
    path = _case_repro_file(repro_dir, case)
    rc, parsed, out, err, timed_out = _run_check_json(pionc, path, env, timeout)
    kind, diags, detail = _classify_check_result(rc, parsed, out, err, timed_out)
    if kind in ("TIMEOUT", "ICE", "DRIVER_ERROR"):
        return kind, detail, path
    if kind == "OK_EMPTY":
        return "ESCAPED", out.strip()[:400], path
    assert diags is not None
    bad_codes = [d for d in diags if d.get("code") != "E_NOT_SEND"]
    if bad_codes:
        return "WRONG_DIAG", json.dumps(bad_codes, ensure_ascii=False)[:400], path
    return "REJECTED", "", path


def _batch_case(seed: int, fam: str, expect: str) -> GeneratedCase:
    return GeneratedCase(
        case_id=f"s{seed}_{fam}_batch",
        family=fam,
        template="batch",
        expect=expect,
        source="",
    )


def emit_out_dir(
    out_dir: str,
    seed: int,
    cases_per_seed: int,
    family_filter: str,
    include_known_xfail: bool,
    exhaustive: bool,
) -> None:
    os.makedirs(out_dir, exist_ok=True)
    cases = generate_seed_cases(seed, cases_per_seed, family_filter, exhaustive=exhaustive)
    by_fam: Dict[str, List[GeneratedCase]] = {}
    for c in cases:
        by_fam.setdefault(c.family, []).append(c)
    manifest = []
    for fam, fc in by_fam.items():
        text, _ = _assemble_batch(fc, is_accept=(fam == "control_accept"))
        fpath = os.path.join(out_dir, f"{fam}.pion")
        with open(fpath, "w", encoding="utf-8") as f:
            f.write(text)
        manifest.append({"family": fam, "file": fpath, "cases": len(fc), "expect": fc[0].expect})
    if include_known_xfail:
        xfs = build_known_xfails()
        for xf in xfs:
            xfp = _case_repro_file(os.path.join(out_dir, "xfails"), xf)
            manifest.append({"family": xf.family, "file": xfp, "case": xf.case_id, "xfail": xf.xfail_issue})
    with open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, indent=2)
    print(json.dumps(manifest, indent=2))


def run_fuzzer(
    pionc: str,
    num_seeds: int,
    start_seed: int,
    cases_per_seed: int,
    family_filter: str,
    include_known_xfail: bool,
    strict_xfail: bool,
    exhaustive: bool,
    timeout: int,
    repro_dir_arg: str,
) -> int:
    t0 = time.monotonic()
    keep_repro = bool(repro_dir_arg)
    work = tempfile.mkdtemp(prefix="pion-fuzz-snd-")
    repro_dir = repro_dir_arg or os.path.join(work, "repro")
    cas_dir = os.path.join(work, "cas")
    os.makedirs(cas_dir, exist_ok=True)
    env = dict(os.environ, PION_CACHE_DIR=cas_dir)

    must_reject_total = 0
    must_reject_pass = 0
    must_accept_total = 0
    must_accept_pass = 0
    failures: List[Tuple[str, GeneratedCase, str, str]] = []
    xfail_list = build_known_xfails()
    xfail_hit = 0
    xfail_xpass: List[GeneratedCase] = []
    xfail_other = 0
    xfail_saved: List[Tuple[GeneratedCase, str]] = []
    templates_seen = set()
    selected_fams = (family_filter,) if family_filter else FAMILIES
    total_templates = sum(len(FAMILY_TEMPLATES[f]) for f in selected_fams)

    try:
        for i in range(num_seeds):
            seed = start_seed + i
            cases = generate_seed_cases(seed, cases_per_seed, family_filter, exhaustive=exhaustive)
            for c in cases:
                templates_seen.add((c.family, c.template))
            by_fam: Dict[str, List[GeneratedCase]] = {}
            for c in cases:
                by_fam.setdefault(c.family, []).append(c)

            for fam, fc in by_fam.items():
                is_accept = fam == "control_accept"
                text, spans = _assemble_batch(fc, is_accept=is_accept)
                bpath = os.path.join(work, f"s{seed}_{fam}.pion")
                with open(bpath, "w", encoding="utf-8") as f:
                    f.write(text)

                if not is_accept:
                    must_reject_total += len(fc)
                    rc, parsed, out, err, timed_out = _run_check_json(pionc, bpath, env, timeout)
                    kind, diags, detail = _classify_check_result(rc, parsed, out, err, timed_out)
                    if kind in ("TIMEOUT", "ICE", "DRIVER_ERROR"):
                        failures.append((f"BATCH_{kind}", _batch_case(seed, fam, "MUST_REJECT"), detail, bpath))
                        for c in fc:
                            st, cdetail, rpath = _verify_reject_standalone(pionc, env, c, repro_dir, timeout)
                            if st == "REJECTED":
                                must_reject_pass += 1
                            else:
                                failures.append((st, c, cdetail, rpath))
                        continue
                    if kind == "OK_EMPTY":
                        failures.append(("BATCH_ESCAPED", _batch_case(seed, fam, "MUST_REJECT"), out.strip()[:400], bpath))
                        for c in fc:
                            st, cdetail, rpath = _verify_reject_standalone(pionc, env, c, repro_dir, timeout)
                            if st == "REJECTED":
                                must_reject_pass += 1
                            else:
                                failures.append((st, c, cdetail, rpath))
                        continue

                    assert diags is not None
                    by_case: Dict[str, List[dict]] = {c.case_id: [] for c in fc}
                    unmapped: List[dict] = []
                    for d in diags:
                        ln = d.get("line", -1)
                        matched = False
                        for start, end, c in spans:
                            if isinstance(ln, int) and start <= ln <= end:
                                by_case[c.case_id].append(d)
                                matched = True
                                break
                        if not matched:
                            unmapped.append(d)

                    if unmapped:
                        failures.append((
                            "BATCH_UNMAPPED_DIAG",
                            _batch_case(seed, fam, "MUST_REJECT"),
                            json.dumps(unmapped, ensure_ascii=False)[:400],
                            bpath,
                        ))

                    for c in fc:
                        cd = by_case[c.case_id]
                        bad = [d for d in cd if d.get("code") != "E_NOT_SEND"]
                        sends = [d for d in cd if d.get("code") == "E_NOT_SEND"]
                        if sends and not bad and not unmapped:
                            must_reject_pass += 1
                        else:
                            st, cdetail, rpath = _verify_reject_standalone(pionc, env, c, repro_dir, timeout)
                            if st == "REJECTED":
                                must_reject_pass += 1
                            else:
                                failures.append((st, c, cdetail, rpath))
                else:
                    must_accept_total += len(fc)
                    rc, parsed, out, err, timed_out = _run_check_json(pionc, bpath, env, timeout)
                    kind, _, detail = _classify_check_result(rc, parsed, out, err, timed_out)
                    batch_fail_status = ""
                    batch_fail_detail = ""
                    if kind == "OK_EMPTY":
                        bin_path = os.path.join(work, f"s{seed}_{fam}.bin")
                        brc, bout, berr, bto = _run_subprocess([pionc, "build", "-o", bin_path, bpath], timeout=timeout, env=env)
                        if bto:
                            batch_fail_status, batch_fail_detail = "BATCH_TIMEOUT", (berr.strip() or bout.strip())[:400]
                        elif brc != 0:
                            batch_fail_status, batch_fail_detail = "BATCH_ONLY_FAIL", f"batch build failed (rc={brc}): {(berr.strip() or bout.strip())[:360]}"
                        else:
                            rrc, rout, rerr, rto = _run_subprocess([bin_path], timeout=timeout)
                            if rto:
                                batch_fail_status, batch_fail_detail = "BATCH_TIMEOUT", (rerr.strip() or rout.strip())[:400]
                            elif rrc != 0:
                                batch_fail_status, batch_fail_detail = "BATCH_ONLY_FAIL", f"batch run exited {rrc}: {(rerr.strip() or rout.strip())[:360]}"
                            else:
                                must_accept_pass += len(fc)
                                continue
                    elif kind in ("TIMEOUT", "ICE", "DRIVER_ERROR"):
                        batch_fail_status, batch_fail_detail = f"BATCH_{kind}", detail
                    else:
                        batch_fail_status, batch_fail_detail = "BATCH_ONLY_FAIL", f"batch check failed: {out.strip()[:360]}"

                    # Always record the batch failure so standalone passes never mask a batch ICE/error.
                    failures.append((batch_fail_status, _batch_case(seed, fam, "MUST_ACCEPT"), batch_fail_detail, bpath))
                    for c in fc:
                        rpath = _case_repro_file(repro_dir, c)
                        crc, cparsed, cout, cerr, cto = _run_check_json(pionc, rpath, env, timeout)
                        ckind, _, cdetail = _classify_check_result(crc, cparsed, cout, cerr, cto)
                        if ckind in ("TIMEOUT", "ICE", "DRIVER_ERROR"):
                            failures.append((ckind, c, cdetail, rpath))
                            continue
                        if ckind != "OK_EMPTY":
                            failures.append(("FALSE_REJECT", c, cout.strip()[:400], rpath))
                            continue
                        cbin = os.path.join(work, f"{c.case_id}.bin")
                        cbrc, cbout, cberr, cbto = _run_subprocess([pionc, "build", "-o", cbin, rpath], timeout=timeout, env=env)
                        if cbto:
                            failures.append(("TIMEOUT", c, (cberr.strip() or cbout.strip())[:400], rpath))
                            continue
                        if cbrc != 0:
                            failures.append(("BUILD_FAIL", c, (cberr.strip() or cbout.strip())[:400], rpath))
                            continue
                        crrc, _, crerr, crto = _run_subprocess([cbin], timeout=timeout)
                        if crto:
                            failures.append(("TIMEOUT", c, (crerr.strip() or f"timed out after {timeout}s")[:400], rpath))
                            continue
                        if crrc != 0:
                            failures.append(("RUN_FAIL", c, f"exit={crrc} {crerr.strip()}"[:400], rpath))
                            continue
                        must_accept_pass += 1

        if include_known_xfail:
            for xf in xfail_list:
                st, detail, rpath = _verify_reject_standalone(pionc, env, xf, repro_dir, timeout)
                if st == "ESCAPED":
                    xfail_hit += 1
                    xfail_saved.append((xf, rpath))
                elif st == "REJECTED":
                    xfail_xpass.append(xf)
                    print(f"[XPASS] {xf.case_id} ({xf.xfail_issue}): now rejected by pionc check (remove from KNOWN_XFAILS)")
                    if strict_xfail:
                        failures.append(("XPASS", xf, f"known xfail {xf.xfail_issue} is now rejected; remove from KNOWN_XFAILS", rpath))
                else:
                    xfail_other += 1
                    failures.append((st, xf, detail, rpath))

        elapsed = time.monotonic() - t0
        total = must_reject_total + must_accept_total + (len(xfail_list) if include_known_xfail else 0)
        if xfail_saved:
            for xf, _ in xfail_saved:
                print(f"[XFAIL] {xf.case_id} ({xf.xfail_issue}): {xf.xfail_reason}")
            print(
                f"[XFAIL-REPRO] export standalone files with: "
                f"python3 -S scripts/fuzz-check-soundness.py --out <dir> --include-known-xfail --seed {start_seed} --cases {cases_per_seed}"
            )
        if failures:
            keep_dir = repro_dir_arg if keep_repro else tempfile.mkdtemp(prefix="pion-fuzz-snd-repro-")
            os.makedirs(keep_dir, exist_ok=True)
            for st, c, detail, rpath in failures:
                saved = os.path.join(keep_dir, os.path.basename(rpath))
                if os.path.exists(rpath) and os.path.abspath(rpath) != os.path.abspath(saved):
                    shutil.copy2(rpath, saved)
                elif not os.path.exists(saved):
                    saved = _case_repro_file(keep_dir, c)
                print(
                    f"[FAIL] status={st} case={c.case_id} family={c.family} template={c.template} expect={c.expect}",
                    file=sys.stderr,
                )
                print(f"  detail: {detail}", file=sys.stderr)
                print(f"  repro-file: {saved}", file=sys.stderr)
                print(f"  repro-cmd:  {pionc} check --json {saved}", file=sys.stderr)
            print(
                f"[FAIL] fuzz-check-soundness: total={total} "
                f"templates={len(templates_seen)}/{total_templates} "
                f"MUST_REJECT={must_reject_pass}/{must_reject_total} "
                f"MUST_ACCEPT={must_accept_pass}/{must_accept_total} "
                f"xfail_catalog={len(xfail_list)} "
                f"xfail_hit={xfail_hit} xpass={len(xfail_xpass)} xfail_other={xfail_other} "
                f"failures={len(failures)} elapsed={elapsed:.2f}s "
                f"saved_repros={keep_dir}",
                file=sys.stderr,
            )
            return 1

        if strict_xfail:
            mode_str = "strict-xfail"
        elif include_known_xfail:
            mode_str = "include-known-xfail"
        elif exhaustive:
            mode_str = "exhaustive"
        else:
            mode_str = "default"
        print(
            f"[PASS] fuzz-check-soundness ({mode_str}): "
            f"seeds={num_seeds} (start={start_seed} cases_per_seed={cases_per_seed}) "
            f"total={total} "
            f"templates={len(templates_seen)}/{total_templates} "
            f"MUST_REJECT={must_reject_pass}/{must_reject_total} "
            f"MUST_ACCEPT={must_accept_pass}/{must_accept_total} "
            f"xfail_catalog={len(xfail_list)} "
            f"xfail_hit={xfail_hit} xpass={len(xfail_xpass)} "
            f"elapsed={elapsed:.2f}s"
        )
        if not include_known_xfail and xfail_list:
            print(
                f"[INFO] {len(xfail_list)} known unfixed xfail case(s) skipped in default mode "
                f"(run: sh scripts/fuzz-check-soundness.sh --include-known-xfail {pionc} 1 {start_seed} {cases_per_seed})"
            )
            for xf in xfail_list:
                print(f"  - {xf.case_id} ({xf.xfail_issue}): {xf.xfail_reason}")
        if keep_repro:
            print(f"[INFO] repro files written to: {repro_dir}")
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="Deterministic frontend/concurrency soundness fuzzer for pionc check.")
    ap.add_argument("--pionc", default="", help="Path to pionc binary (required unless --out or --list-xfails).")
    ap.add_argument("--num-seeds", type=int, default=None, help="Number of seeds (default: 1 with --exhaustive, else 5).")
    ap.add_argument("--start-seed", type=int, default=1)
    ap.add_argument("--seed", type=int, default=None, help="Alias for --start-seed when --out is used (supports 0).")
    ap.add_argument("--cases", type=int, default=24)
    ap.add_argument("--family", default="", choices=("", *FAMILIES))
    ap.add_argument("--exhaustive", action="store_true", help="Run every template once per seed across selected families.")
    ap.add_argument("--include-known-xfail", action="store_true")
    ap.add_argument("--strict-xfail", action="store_true", help="Implies --include-known-xfail; exit 1 if any xfail XPASSes.")
    ap.add_argument("--timeout", type=int, default=60, help="Per-subprocess timeout in seconds (default: 60).")
    ap.add_argument("--list-xfails", action="store_true")
    ap.add_argument("--out", default="", help="Write generated files for one seed without running pionc.")
    ap.add_argument("--repro-dir", default="", help="Optional directory to persist standalone repro files.")
    args = ap.parse_args(argv)

    if args.list_xfails:
        for xf in build_known_xfails():
            print(f"{xf.case_id}\t{xf.xfail_issue}\t{xf.family}\t{xf.template}\t{xf.xfail_reason}")
        return 0

    if args.timeout < 1:
        ap.error("--timeout must be >= 1")
    if args.cases < 1:
        ap.error("--cases must be >= 1")
    if not args.family and not args.exhaustive and args.cases < len(FAMILIES):
        ap.error(f"--cases must be >= {len(FAMILIES)} when --family is omitted (ensures MUST_ACCEPT coverage)")

    include_xfail = args.include_known_xfail or args.strict_xfail

    if args.out:
        use_seed = args.seed if args.seed is not None else args.start_seed
        emit_out_dir(args.out, use_seed, args.cases, args.family, include_xfail, exhaustive=args.exhaustive)
        return 0

    if not args.pionc:
        ap.error("--pionc is required unless --out or --list-xfails is passed")
    num_seeds = args.num_seeds if args.num_seeds is not None else (1 if args.exhaustive else 5)
    if num_seeds < 1:
        ap.error("--num-seeds must be >= 1")
    return run_fuzzer(
        pionc=args.pionc,
        num_seeds=num_seeds,
        start_seed=args.start_seed,
        cases_per_seed=args.cases,
        family_filter=args.family,
        include_known_xfail=include_xfail,
        strict_xfail=args.strict_xfail,
        exhaustive=args.exhaustive,
        timeout=args.timeout,
        repro_dir_arg=args.repro_dir,
    )


if __name__ == "__main__":
    sys.exit(main())
