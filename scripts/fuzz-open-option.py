#!/usr/bin/env python3
"""Deterministic differential fuzzer for open Option rejection and concrete Option lowering.

Generates --count (default 5000) seeded programs covering Option/None, nested tuples,
structs, enums, closures, generics, match, if/else, early return, arrays, and maps:
  - Well-typed cases (concrete or inferred Option) are batched and executed in dev,
    --release, and wasm32 (when node is available) against a Python reference oracle,
    asserting 0 ICE and 0 miscompile.
  - Open Option cases (TOption(TError) with no determining context) are checked with
    `pionc check --json`, asserting each is rejected with E_MISSING_TYPE and 0 ICE.
"""
import argparse
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile


PRELUDE = """struct Box1[T] { item : T }
struct Pair1[A, B] { first : A, second : B }
enum Tag1 { Empty, Num(Int) }
fn id_gen[T](x : T) -> T { x }
fn pick_opt[T](c : Bool, a : Option[T], b : Option[T]) -> Option[T] {
  if c { a } else { b }
}
fn opt_score_int(o : Option[Int]) -> Int {
  match o {
    Some(x) => x * 3 + 1
    None => 7
  }
}
fn opt_score_str(o : Option[String]) -> Int {
  match o {
    Some(s) => s.length() * 5 + 2
    None => 11
  }
}
fn opt_score_i64(o : Option[Int64]) -> Int {
  match o {
    Some(x) => x.to_int() * 2 + 3
    None => 13
  }
}
fn opt_score_nested(o : Option[Option[Int]]) -> Int {
  match o {
    Some(Some(x)) => x + 100
    Some(None) => 200
    None => 300
  }
}
fn opt_score_tup(o : Option[(Int, Option[Int])]) -> Int {
  match o {
    Some((a, Some(b))) => a * 10 + b
    Some((a, None)) => a * 10 + 9
    None => 404
  }
}
fn opt_score_tup_str(o : Option[(Int, Option[String])]) -> Int {
  match o {
    Some((a, Some(s))) => a * 10 + s.length()
    Some((a, None)) => a * 10 + 8
    None => 505
  }
}
fn opt_score_res_opt(r : Result[Option[Int], String]) -> Int {
  match r {
    Ok(Some(x)) => x + 40
    Ok(None) => 41
    Err(s) => s.length() + 42
  }
}
fn opt_score_res_opt_str(r : Result[Option[String], Int]) -> Int {
  match r {
    Ok(Some(s)) => s.length() + 50
    Ok(None) => 51
    Err(e) => e + 52
  }
}
fn opt_score_opt_res(o : Option[Result[Int, Int]]) -> Int {
  match o {
    Some(Ok(x)) => x + 60
    Some(Err(e)) => e + 70
    None => 80
  }
}
"""


def score_int(v):
    return 7 if v is None else v * 3 + 1


def score_str(v):
    return 11 if v is None else len(v) * 5 + 2


def score_i64(v):
    return 13 if v is None else v * 2 + 3


def score_nested(v):
    if v is None:
        return 300
    if v[0] is None:
        return 200
    return v[0] + 100


def score_tup(v):
    if v is None:
        return 404
    a, b = v
    return a * 10 + (9 if b is None else b)


def score_tup_str(v):
    if v is None:
        return 505
    a, s = v
    return a * 10 + (8 if s is None else len(s))


def score_res_opt(tag, v):
    if tag == "Err":
        return len(v) + 42
    return 41 if v is None else v + 40


def score_res_opt_str(tag, v):
    if tag == "Err":
        return v + 52
    return 51 if v is None else len(v) + 50


def score_opt_res(v):
    if v is None:
        return 80
    tag, x = v
    return (x + 60) if tag == "Ok" else (x + 70)


def gen_valid_case(rng, idx):
    kind = rng.randrange(16)
    n = rng.randint(-20, 50)
    m = rng.randint(-10, 30)
    s = "x" * rng.randint(0, 7)
    cond = rng.choice([True, False])
    cs = "true" if cond else "false"
    fn = f"pos_{idx}"

    if kind == 0:
        # Option[Int] via let mut refinement
        expr = f"let mut x = None\n  if {cs} {{ x = Some({n}) }}\n  opt_score_int(x)"
        val = score_int(n if cond else None)
    elif kind == 1:
        # Option[String] niche via closure with explicit return type
        expr = (
            f"let g = fn(b : Bool) -> Option[String] {{ if b {{ Some(\"{s}\") }} else {{ None }} }}\n"
            f"  opt_score_str(g({cs}))"
        )
        val = score_str(s if cond else None)
    elif kind == 2:
        # Boxed Option[Int64] via generic pick_opt
        expr = (
            f"let a : Option[Int64] = None\n"
            f"  let b = Some({n}L)\n"
            f"  opt_score_i64(pick_opt({cs}, a, b))"
        )
        val = score_i64(None if cond else n)
    elif kind == 3:
        # Nested Option[Option[Int]] with if/else + id_gen
        inner_code = "Some(None)" if cond else f"Some(Some({n}))"
        val = score_nested((None,) if cond else (n,))
        if rng.random() < 0.3:
            expr = f"let x : Option[Option[Int]] = if {cs} {{ id_gen({inner_code}) }} else {{ None }}\n  opt_score_nested(x)"
            val = score_nested((None,) if cond else None)
        else:
            expr = f"let x : Option[Option[Int]] = {inner_code}\n  opt_score_nested(x)"
    elif kind == 4:
        # Nested Option[(Int, Option[Int])] in annotated closure
        expr = (
            f"let g = fn(k : Int) -> Option[(Int, Option[Int])] {{\n"
            f"    if {cs} {{ Some((k, None)) }} else {{ Some((k, Some({m}))) }}\n"
            f"  }}\n"
            f"  opt_score_tup(g({n}))"
        )
        val = score_tup((n, None if cond else m))
    elif kind == 5:
        # Option[(Int, Option[String])] in struct/tuple/array literal refined by sibling
        expr = (
            f"let xs = [Some(({n}, None)), Some(({m}, Some(\"{s}\")))]\n"
            f"  opt_score_tup_str(xs[{'0' if cond else '1'}])"
        )
        val = score_tup_str((n, None) if cond else (m, s))
    elif kind == 6:
        # Result[Option[Int], String] with early return in closure
        expr = (
            f"let g = fn(b : Bool) -> Result[Option[Int], String] {{\n"
            f"    if b {{ return Ok(None) }}\n"
            f"    if {cs} {{ Err(\"{s}\") }} else {{ Ok(Some({n})) }}\n"
            f"  }}\n"
            f"  opt_score_res_opt(g({'true' if (n % 2 == 0) else 'false'}))"
        )
        if n % 2 == 0:
            val = score_res_opt("Ok", None)
        elif cond:
            val = score_res_opt("Err", s)
        else:
            val = score_res_opt("Ok", n)
    elif kind == 7:
        # Result[Option[String], Int] with match + unwrap_or
        expr = (
            f"let r : Result[Option[String], Int] = if {cs} {{ Ok(None) }} else {{ Err({n}) }}\n"
            f"  opt_score_res_opt_str(r)"
        )
        val = score_res_opt_str("Ok" if cond else "Err", None if cond else n)
    elif kind == 8:
        # Option[Result[Int, Int]] packed Result inside Option
        alt = f"Some(Ok({n}))" if cond else f"Some(Err({m}))"
        expr = (
            f"let g = fn(x : Bool) -> Option[Result[Int, Int]] {{ if x {{ {alt} }} else {{ None }} }}\n"
            f"  opt_score_opt_res(g({'true' if (m % 2 == 0) else 'false'}))"
        )
        if m % 2 != 0:
            val = score_opt_res(None)
        else:
            val = score_opt_res(("Ok", n) if cond else ("Err", m))
    elif kind == 9:
        # Generic struct Box1 / Pair1 with None refined by later field/call
        expr = (
            f"let p : Pair1[Int, Option[Int]] = Pair1::{{ first: {n}, second: None }}\n"
            f"  let b = Box1::{{ item: Some({m}) }}\n"
            f"  p.first + opt_score_int(if {cs} {{ p.second }} else {{ b.item }})"
        )
        val = n + score_int(None if cond else m)
    elif kind == 10:
        # Map([(k, None)]) binding refined by return annotation Option[Option[Int]]
        k = 1 if n % 2 == 0 else 2
        expr = (
            f"let mut res : Option[Option[Int]] = Some(Some({n}))\n"
            f"  if {cs} {{\n"
            f"    for mp in [Map([(1, None)])] {{ res = mp.get({k}) }}\n"
            f"  }}\n"
            f"  opt_score_nested(res)"
        )
        if cond:
            val = score_nested((None,) if n % 2 == 0 else None)
        else:
            val = score_nested((n,))
    elif kind == 11:
        # unwrap_or chain + enum Tag1 + equality against None
        tval = f"Tag1::Num({n})" if cond else "Tag1::Empty"
        expr = (
            f"let t = {tval}\n"
            f"  let o = match t {{ Tag1::Num(v) => Some(v); Tag1::Empty => None }}\n"
            f"  let u = None.unwrap_or({m})\n"
            f"  let eq = (o == None)\n"
            f"  opt_score_int(o) + u + (if eq {{ 1 }} else {{ 0 }})"
        )
        o_v = n if cond else None
        val = score_int(o_v) + m + (1 if o_v is None else 0)
    elif kind == 12:
        # Mixed Option + Result closure refinement via unwrap_or (both Err positions)
        if cond:
            expr = (
                f"let f = Some(fn(x : Int) {{ (None, Ok(x), Ok(x)) }}).unwrap_or(fn(x : Int) {{ (Some(\"{s}\"), Err(x), Ok(x)) }})\n"
                f"  let r : (Option[String], Result[Int, Int], Result[Int, String]) = f({n})\n"
                f"  match r {{ (None, Ok(v), Ok(w)) => v + w; _ => -999 }}"
            )
        else:
            expr = (
                f"let f = Some(fn(x : Int) {{ (None, Ok(x), Ok(x)) }}).unwrap_or(fn(x : Int) {{ (Some(\"{s}\"), Ok(x), Err(x)) }})\n"
                f"  let r : (Option[String], Result[Int, String], Result[Int, Int]) = f({n})\n"
                f"  match r {{ (None, Ok(v), Ok(w)) => v + w; _ => -999 }}"
            )
        val = n + n
    elif kind == 13:
        # Bare None? in Option-returning function still refines inner TError to TUnit
        expr = (
            f"let g = fn(b : Bool) -> Option[Int] {{ if b {{ None?; Some({n}) }} else {{ Some({m}) }} }}\n"
            f"  opt_score_int(g({cs}))"
        )
        val = score_int(None if cond else m)
    elif kind == 14:
        # Mutex::with_lock reverse refinement via if/else or tuple projection
        if cond:
            expr = (
                f"let mtx : Mutex[Int] = Mutex::new({n})\n"
                f"  let o = if true {{ mtx.with_lock(fn(_v) {{ None }}) }} else {{ Some(\"{s}\") }}\n"
                f"  opt_score_str(o)"
            )
        else:
            expr = (
                f"let mtx : Mutex[Int] = Mutex::new({n})\n"
                f"  let o : Option[String] = (mtx.with_lock(fn(_v) {{ None }}), {m}).0\n"
                f"  opt_score_str(o)"
            )
        val = score_str(None)
    else:
        # Mutex::replace_with reverse refinement via if/else or tuple projection
        if cond:
            expr = (
                f"let mtx : Mutex[Int] = Mutex::new({n})\n"
                f"  let o = if true {{ mtx.replace_with(fn(v) {{ (v + 1, None) }}) }} else {{ Some(\"{s}\") }}\n"
                f"  opt_score_str(o)"
            )
        else:
            expr = (
                f"let mtx : Mutex[Int] = Mutex::new({n})\n"
                f"  let o : Option[String] = (mtx.replace_with(fn(v) {{ (v + 1, None) }}), {m}).0\n"
                f"  opt_score_str(o)"
            )
        val = score_str(None)

    return f"fn {fn}() -> Int {{\n  {expr}\n}}", fn, val


def gen_open_case(rng, idx):
    kind = rng.randrange(20)
    n = rng.randint(1, 99)
    fn = f"neg_{idx}"
    if kind == 0:
        body = "let _ = None"
    elif kind == 1:
        body = f"let _ = (None, {n})"
    elif kind == 2:
        body = "let _ = None == None"
    elif kind == 3:
        body = "let _ = Ok(None)"
    elif kind == 4:
        body = "let _ = [None]"
    elif kind == 5:
        body = f"let _ = Map([({n}, None)]).get({n})"
    elif kind == 6:
        body = f"let f = fn(x : Int) {{ Some((x, None)) }}; let _ : Option[(Int, Option[Int])] = f({n})"
    elif kind == 7:
        body = "let f = fn() { Some(None) }; let _ : Option[Option[Int]] = f()"
    elif kind == 8:
        body = "let f = fn() { Ok(None) }; let _ : Result[Option[Int], String] = f()"
    elif kind == 9:
        body = f"let f = fn(x : Int) {{ (Ok(x), None) }}; let _ : (Result[Int, String], Option[Int]) = f({n})"
    elif kind == 10:
        body = f"let _ = (None, {n}).0"
    elif kind == 11:
        body = "let f = fn(b : Bool) { match b { true => Some(None); false => None } }; let _ : Option[Option[String]] = f(true)"
    elif kind == 12:
        body = "let f = fn() -> Unit { None }; f()"
    elif kind == 13:
        body = "let f : () -> Unit = fn() { None }; f()"
    elif kind == 14:
        body = "let f = fn() -> Unit { if true { return () }; None }; f()"
    elif kind == 15:
        body = "let m : Mutex[Int] = Mutex::new(0); m.with_lock(fn(_x) -> Unit { None })"
    elif kind == 16:
        body = "let m : Mutex[Int] = Mutex::new(0); let _ : Unit = m.with_lock(fn(_x) { None })"
    elif kind == 17:
        body = "let g = fn() -> Option[Int] { Some(None)?; Some(1) }; let _ = g()"
    elif kind == 18:
        body = "let g = fn(c : Bool) -> Option[Int] { (if c { Some(None) } else { None })?; Some(1) }; let _ = g(true)"
    else:
        body = "let g = fn(c : Bool) -> Result[Int, String] { (if c { Ok(None) } else { Err(\"e\") })?; Ok(1) }; let _ = g(true)"
    return f"pub fn {fn}() -> Unit {{\n  {body}\n}}"


def run_valid_batches(pionc, work, cases, batch_size, run_wasm):
    env = dict(os.environ, PION_CACHE_DIR=os.path.join(work, "cache"))
    env.pop("PION_NO_PROVENANCE", None)
    for bi in range(0, len(cases), batch_size):
        chunk = cases[bi : bi + batch_size]
        src_parts = [PRELUDE]
        main_lines = ["pub fn main(w : World) -> Int {"]
        expected_lines = []
        for code, fn, want in chunk:
            src_parts.append(code)
            main_lines.append(f'  io_println(w, "{fn}=" + {fn}().to_string())')
            expected_lines.append(f"{fn}={want}")
        main_lines.append("  0\n}")
        src_parts.append("\n".join(main_lines))
        expected = "\n".join(expected_lines) + "\n"

        pkg_dir = os.path.join(work, f"pos_{bi}")
        os.makedirs(pkg_dir, exist_ok=True)
        with open(os.path.join(pkg_dir, "pion.toml"), "w") as f:
            f.write(f'[package]\nname = "fuzz_pos_{bi}"\nversion = "0.1.0"\n')
        src_path = os.path.join(pkg_dir, "main.pion")
        with open(src_path, "w") as f:
            f.write("\n".join(src_parts) + "\n")

        # Dev
        dev_bin = os.path.join(work, f"pos_{bi}_dev")
        b = subprocess.run([pionc, "build", "-o", dev_bin, pkg_dir], env=env, capture_output=True, text=True, timeout=120)
        if b.returncode != 0:
            raise RuntimeError(f"dev build failed for batch {bi}:\n{b.stdout}\n{b.stderr}")
        r = subprocess.run([dev_bin], capture_output=True, text=True, timeout=30)
        if r.returncode != 0 or r.stdout != expected:
            raise RuntimeError(f"dev mismatch/crash batch {bi}: rc={r.returncode}\nGOT:\n{r.stdout[:500]}\nWANT:\n{expected[:500]}\nERR:\n{r.stderr[:300]}")

        # Release
        rel_bin = os.path.join(work, f"pos_{bi}_rel")
        b = subprocess.run([pionc, "build", "--release", "-o", rel_bin, pkg_dir], env=env, capture_output=True, text=True, timeout=120)
        if b.returncode != 0:
            raise RuntimeError(f"release build failed for batch {bi}:\n{b.stdout}\n{b.stderr}")
        r = subprocess.run([rel_bin], capture_output=True, text=True, timeout=30)
        if r.returncode != 0 or r.stdout != expected:
            raise RuntimeError(f"release mismatch/crash batch {bi}: rc={r.returncode}\nGOT:\n{r.stdout[:500]}\nWANT:\n{expected[:500]}\nERR:\n{r.stderr[:300]}")

        # Wasm32
        if run_wasm:
            r = subprocess.run([pionc, "run", "--target", "wasm32", src_path], env=env, capture_output=True, text=True, timeout=120)
            if r.returncode != 0 or r.stdout != expected:
                raise RuntimeError(f"wasm32 mismatch/crash batch {bi}: rc={r.returncode}\nGOT:\n{r.stdout[:500]}\nWANT:\n{expected[:500]}\nERR:\n{r.stderr[:300]}")


def run_open_cases(pionc, work, open_cases):
    env = dict(os.environ, PION_CACHE_DIR=os.path.join(work, "cache_neg"))
    for idx, code in enumerate(open_cases):
        pkg_dir = os.path.join(work, f"neg_{idx}")
        os.makedirs(pkg_dir, exist_ok=True)
        with open(os.path.join(pkg_dir, "pion.toml"), "w") as f:
            f.write(f'[package]\nname = "fuzz_neg_{idx}"\nversion = "0.1.0"\n')
        with open(os.path.join(pkg_dir, "lib.pion"), "w") as f:
            f.write(code + "\n")
        p = subprocess.run([pionc, "check", "--json", "--offline", pkg_dir], env=env, capture_output=True, text=True, timeout=30)
        if p.returncode < 0 or p.returncode >= 128:
            raise RuntimeError(f"ICE/crash on open case {idx}: rc={p.returncode}\n{code}\n{p.stderr}")
        try:
            data = json.loads(p.stdout)
        except ValueError as e:
            raise RuntimeError(f"invalid JSON on open case {idx}: {e}\n{p.stdout}\n{p.stderr}")
        ds = data.get("diagnostics", [])
        if data.get("ok") is not False or not any(d.get("code") == "E_MISSING_TYPE" for d in ds):
            raise RuntimeError(f"open case {idx} NOT rejected with E_MISSING_TYPE:\n{code}\n{p.stdout}")


def main():
    ap = argparse.ArgumentParser(description="Fuzz open Option rejection and concrete Option lowering.")
    ap.add_argument("--pionc", required=True, help="Path to pionc binary")
    ap.add_argument("--seed", type=int, default=20261229, help="Deterministic PRNG seed")
    ap.add_argument("--count", type=int, default=5000, help="Total random programs/functions to test")
    ap.add_argument("--neg-count", type=int, default=400, help="Number of open-Option rejection cases")
    ap.add_argument("--batch-size", type=int, default=100, help="Valid functions per compiled batch")
    ap.add_argument("--no-wasm", action="store_true", help="Skip wasm32 execution")
    args = ap.parse_args()

    rng = random.Random(args.seed)
    pos_count = max(0, args.count - args.neg_count)
    pos_cases = [gen_valid_case(rng, i) for i in range(pos_count)]
    neg_cases = [gen_open_case(rng, i) for i in range(args.neg_count)]
    run_wasm = (not args.no_wasm) and (shutil.which("node") is not None)

    with tempfile.TemporaryDirectory(prefix="fuzz-open-opt-") as work:
        run_valid_batches(os.path.abspath(args.pionc), work, pos_cases, args.batch_size, run_wasm)
        run_open_cases(os.path.abspath(args.pionc), work, neg_cases)

    modes = "dev, release, wasm32" if run_wasm else "dev, release"
    print(
        f"[PASS] fuzz-open-option seed={args.seed} total={args.count} "
        f"(valid={pos_count} across [{modes}], open_rejected={args.neg_count}, 0 ICE, 0 miscompile)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
