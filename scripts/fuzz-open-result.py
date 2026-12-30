#!/usr/bin/env python3
"""Deterministic differential fuzzer for open Result rejection and concrete Result lowering.

Generates --count (default 5000) seeded programs covering Result Ok/Err, packed and
boxed layouts, nested Option/tuple/struct/enum wrappers, closures, generics, match,
if/else, early return, `?`, unwrap_or, equality, arrays, maps, and Mutex callbacks:
  - Well-typed cases (concrete or contextually inferred Result) are batched and
    executed in dev, --release, and wasm32 (when node is available) against a Python
    reference oracle, asserting 0 ICE and 0 miscompile.
  - Open Result cases (TResult(TError, _) / TResult(_, TError) with no determining
    context) are checked with `pionc check --json`, asserting each is rejected with
    E_MISSING_TYPE and 0 ICE.
"""
import argparse
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile


PRELUDE = """struct RBox[T] { item : T }
struct RPair[A, B] { first : A, second : B }
enum MyErr { Low, High(Int) }
enum RTag { Empty, Val(Int) }
fn id_res[T](x : T) -> T { x }
fn pick_res[T](c : Bool, a : T, b : T) -> T {
  if c { a } else { b }
}
fn score_ii(r : Result[Int, Int]) -> Int {
  match r {
    Ok(v) => v * 3 + 1
    Err(e) => e * 5 + 2
  }
}
fn score_is(r : Result[Int, String]) -> Int {
  match r {
    Ok(v) => v * 2 + 3
    Err(s) => s.length() * 7 + 4
  }
}
fn score_si(r : Result[String, Int]) -> Int {
  match r {
    Ok(s) => s.length() * 11 + 5
    Err(e) => e * 3 + 6
  }
}
fn score_me(r : Result[Int, MyErr]) -> Int {
  match r {
    Ok(v) => v + 10
    Err(MyErr::Low) => 20
    Err(MyErr::High(h)) => h + 30
  }
}
fn score_opt_ii(o : Option[Result[Int, Int]]) -> Int {
  match o {
    Some(r) => score_ii(r) + 100
    None => 99
  }
}
fn score_nested_res(r : Result[Result[Int, Int], String]) -> Int {
  match r {
    Ok(inner) => score_ii(inner) + 200
    Err(s) => s.length() + 201
  }
}
fn score_tup_res(r : Result[(Int, Result[Int, String]), Int]) -> Int {
  match r {
    Ok((a, inner)) => a * 10 + score_is(inner)
    Err(e) => e + 300
  }
}
fn score_res_opt(r : Result[Option[Int], String]) -> Int {
  match r {
    Ok(Some(v)) => v + 40
    Ok(None) => 41
    Err(s) => s.length() + 42
  }
}
"""


def py_ii(tag, v):
    return v * 3 + 1 if tag == "Ok" else v * 5 + 2


def py_is(tag, v):
    return v * 2 + 3 if tag == "Ok" else len(v) * 7 + 4


def py_si(tag, v):
    return len(v) * 11 + 5 if tag == "Ok" else v * 3 + 6


def py_me(tag, v):
    if tag == "Ok":
        return v + 10
    return 20 if v is None else v + 30


def py_opt_ii(v):
    return 99 if v is None else py_ii(v[0], v[1]) + 100


def py_nested_res(tag, v):
    return py_ii(v[0], v[1]) + 200 if tag == "Ok" else len(v) + 201


def py_tup_res(tag, v):
    if tag == "Err":
        return v + 300
    a, inner = v
    return a * 10 + py_is(inner[0], inner[1])


def py_res_opt(tag, v):
    if tag == "Err":
        return len(v) + 42
    return 41 if v is None else v + 40


def gen_valid_case(rng, idx):
    kind = rng.randrange(18)
    n = rng.randint(-20, 50)
    m = rng.randint(-10, 30)
    s = "r" * rng.randint(0, 7)
    cond = rng.choice([True, False])
    cs = "true" if cond else "false"
    fn = f"pos_{idx}"

    if kind == 0:
        # Packed Result[Int, Int] via let mut refinement
        expr = f"let mut r = Ok({n})\n  if {cs} {{ r = Err({m}) }}\n  score_ii(r)"
        val = py_ii("Err", m) if cond else py_ii("Ok", n)
    elif kind == 1:
        # Boxed Result[Int, String] via closure with explicit return type
        expr = (
            f"let g = fn(b : Bool) -> Result[Int, String] {{ if b {{ Ok({n}) }} else {{ Err(\"{s}\") }} }}\n"
            f"  score_is(g({cs}))"
        )
        val = py_is("Ok", n) if cond else py_is("Err", s)
    elif kind == 2:
        # Result[String, Int] via if/else branch cross-refinement
        expr = f"let r = if {cs} {{ Ok(\"{s}\") }} else {{ Err({n}) }}\n  score_si(r)"
        val = py_si("Ok", s) if cond else py_si("Err", n)
    elif kind == 3:
        # Result[Int, MyErr] via generic pick_res with typed sibling
        expr = (
            f"let a : Result[Int, MyErr] = Err(MyErr::High({m}))\n"
            f"  let b : Result[Int, MyErr] = Ok({n})\n"
            f"  score_me(pick_res({cs}, a, b))"
        )
        val = py_me("Err", m) if cond else py_me("Ok", n)
    elif kind == 4:
        # Option[Result[Int, Int]] via annotated closure
        alt = f"Some(Ok({n}))" if cond else f"Some(Err({m}))"
        expr = (
            f"let g = fn(b : Bool) -> Option[Result[Int, Int]] {{ if b {{ {alt} }} else {{ None }} }}\n"
            f"  score_opt_ii(g({'true' if (n % 2 == 0) else 'false'}))"
        )
        val = py_opt_ii(("Ok", n) if cond else ("Err", m)) if n % 2 == 0 else py_opt_ii(None)
    elif kind == 5:
        # Nested Result[Result[Int, Int], String] in array literal refined by sibling
        first = f"Ok(Ok({n}))" if cond else f"Ok(Err({m}))"
        expr = (
            f"let xs = [{first}, Err(\"{s}\")]\n"
            f"  score_nested_res(xs[{'0' if (n % 2 == 0) else '1'}])"
        )
        val = py_nested_res("Ok", ("Ok", n) if cond else ("Err", m)) if n % 2 == 0 else py_nested_res("Err", s)
    elif kind == 6:
        # Tuple inside Result with half-open sibling refinement
        inner = f"Ok({m})" if cond else f"Err(\"{s}\")"
        expr = (
            f"let r : Result[(Int, Result[Int, String]), Int] = if true {{ Ok(({n}, {inner})) }} else {{ Err({m}) }}\n"
            f"  score_tup_res(r)"
        )
        val = py_tup_res("Ok", (n, ("Ok", m) if cond else ("Err", s)))
    elif kind == 7:
        # Early return of open Ok/Err inside annotated closure
        expr = (
            f"let g = fn(b : Bool) -> Result[Option[Int], String] {{\n"
            f"    if b {{ return Ok(None) }}\n"
            f"    if {cs} {{ Err(\"{s}\") }} else {{ Ok(Some({n})) }}\n"
            f"  }}\n"
            f"  score_res_opt(g({'true' if (m % 2 == 0) else 'false'}))"
        )
        val = py_res_opt("Ok", None) if m % 2 == 0 else (py_res_opt("Err", s) if cond else py_res_opt("Ok", n))
    elif kind == 8:
        # Generic struct RPair/RBox with Ok/Err refined by annotation
        expr = (
            f"let p : RPair[Int, Result[Int, Int]] = RPair::{{ first: {n}, second: Ok({m}) }}\n"
            f"  let b : RBox[Result[Int, Int]] = RBox::{{ item: Err({n}) }}\n"
            f"  p.first + score_ii(if {cs} {{ p.second }} else {{ b.item }})"
        )
        val = n + (py_ii("Ok", m) if cond else py_ii("Err", n))
    elif kind == 9:
        # Equality Ok(n) == Err(m) cross-refinement
        expr = (
            f"let eq1 = (Ok({n}) == Err({m}))\n"
            f"  let eq2 = (Ok({n}) != Err(\"{s}\"))\n"
            f"  (if eq1 {{ 1 }} else {{ 0 }}) + (if eq2 {{ 2 }} else {{ 0 }})"
        )
        val = 2
    elif kind == 10:
        # unwrap_or on Err("s") refines Ok half
        expr = f"let r : Result[Int, String] = Err(\"{s}\")\n  let u = r.unwrap_or({n})\n  let w = Err(\"{s}\").unwrap_or({m})\n  u + w"
        val = n + m
    elif kind == 11:
        # `?` inside Result-returning function refines Err/Ok half
        expr = (
            f"let g = fn(b : Bool) -> Result[Int, String] {{\n"
            f"    if b {{ return Ok(Ok({n})?) }}\n"
            f"    Err(\"{s}\")?\n"
            f"    Ok({m})\n"
            f"  }}\n"
            f"  score_is(g({cs}))"
        )
        val = py_is("Ok", n) if cond else py_is("Err", s)
    elif kind == 12:
        # Match on enum producing Ok / Err cross-refined branches
        tv = f"RTag::Val({n})" if cond else "RTag::Empty"
        expr = (
            f"let t = {tv}\n"
            f"  let r = match t {{ RTag::Val(v) => Ok(v); RTag::Empty => Err(\"{s}\") }}\n"
            f"  score_is(r)"
        )
        val = py_is("Ok", n) if cond else py_is("Err", s)
    elif kind == 13:
        # Array literal [Ok(n), Err(m)] with let r = xs[idx]
        expr = (
            f"let xs = [Ok({n}), Err({m})]\n"
            f"  score_ii(xs[{'0' if cond else '1'}])"
        )
        val = py_ii("Ok", n) if cond else py_ii("Err", m)
    elif kind == 14:
        # Map literal with Result value refined by sibling
        k = 1 if cond else 2
        expr = (
            f"let mp : Map[Int, Result[Int, String]] = Map([(1, Ok({n})), (2, Err(\"{s}\"))])\n"
            f"  score_is(mp.get({k}).unwrap_or(Err(\"z\")))"
        )
        val = py_is("Ok", n) if cond else py_is("Err", s)
    elif kind == 15:
        # Mutex::with_lock reverse refinement via if/else or tuple projection
        if cond:
            expr = (
                f"let mtx : Mutex[Int] = Mutex::new({n})\n"
                f"  let r = if true {{ mtx.with_lock(fn(v) {{ Ok(v) }}) }} else {{ Err(\"{s}\") }}\n"
                f"  score_is(r)"
            )
        else:
            expr = (
                f"let mtx : Mutex[Int] = Mutex::new({n})\n"
                f"  let r : Result[Int, String] = (mtx.with_lock(fn(v) {{ Ok(v) }}), {m}).0\n"
                f"  score_is(r)"
            )
        val = py_is("Ok", n)
    elif kind == 16:
        # Generic id_res with expected context
        expr = (
            f"let r : Result[Int, Int] = id_res(if {cs} {{ Ok({n}) }} else {{ Err({m}) }})\n"
            f"  score_ii(r)"
        )
        val = py_ii("Ok", n) if cond else py_ii("Err", m)
    else:
        # Mixed tuple (Result, Option) via explicit closure return type
        expr = (
            f"let g = fn(x : Int) -> (Result[Int, MyErr], Option[Int]) {{ (Ok(x), None) }}\n"
            f"  let (r, o) = g({n})\n"
            f"  score_me(r) + (match o {{ Some(v) => v; None => {m} }})"
        )
        val = py_me("Ok", n) + m

    return f"fn {fn}() -> Int {{\n  {expr}\n}}", fn, val


def gen_open_case(rng, idx):
    kind = rng.randrange(18)
    n = rng.randint(1, 99)
    fn = f"neg_{idx}"
    if kind == 0:
        body = f"let _ = Ok({n})"
    elif kind == 1:
        body = f"let _ = Err(\"e{n}\")"
    elif kind == 2:
        body = f"let _ = (Ok({n}), {n})"
    elif kind == 3:
        body = f"let _ = Ok({n}) == Ok({n})"
    elif kind == 4:
        body = f"let _ = Err({n}) != Err({n})"
    elif kind == 5:
        body = f"let _ = Some(Ok({n}))"
    elif kind == 6:
        body = f"let _ = [Ok({n})]"
    elif kind == 7:
        body = f"let _ = Map([({n}, Err(\"e\"))]).get({n})"
    elif kind == 8:
        body = f"let f = fn(x : Int) {{ Ok(x) }}; let _ : Result[Int, String] = f({n})"
    elif kind == 9:
        body = f"let f = fn() {{ Err({n}) }}; let _ : Result[String, Int] = f()"
    elif kind == 10:
        body = f"let f = fn(x : Int) {{ Some(Ok(x)) }}; let _ : Option[Result[Int, Int]] = f({n})"
    elif kind == 11:
        body = f"let f = fn(x : Int) {{ (Ok(x), None as Option[Int]) }}; let _ : (Result[Int, String], Option[Int]) = f({n})"
    elif kind == 12:
        body = f"let _ = (Ok({n}), {n}).0"
    elif kind == 13:
        body = f"let f = fn() -> Unit {{ let _ = Ok({n}) }}; f()"
    elif kind == 14:
        body = f"let f : () -> Unit = fn() {{ let _ = Err(\"x\") }}; f()"
    elif kind == 15:
        body = f"let m : Mutex[Int] = Mutex::new(0); let _ : Unit = m.with_lock(fn(x) {{ let _ = Ok(x) }})"
    elif kind == 16:
        body = f"let f = fn() {{ Ok(Ok({n})) }}; let _ : Result[Result[Int, Int], String] = f()"
    else:
        body = f"let g = fn(c : Bool) -> Result[Int, String] {{ let _ = (if c {{ Ok(Ok({n})) }} else {{ Err(\"e\") }})?; Ok(1) }}; let _ = g(true)"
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
            f.write(f'[package]\nname = "fuzz_res_pos_{bi}"\nversion = "0.1.0"\n')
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
            f.write(f'[package]\nname = "fuzz_res_neg_{idx}"\nversion = "0.1.0"\n')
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
    ap = argparse.ArgumentParser(description="Fuzz open Result rejection and concrete Result lowering.")
    ap.add_argument("--pionc", required=True, help="Path to pionc binary")
    ap.add_argument("--seed", type=int, default=20261230, help="Deterministic PRNG seed")
    ap.add_argument("--count", type=int, default=5000, help="Total random programs/functions to test")
    ap.add_argument("--neg-count", type=int, default=400, help="Number of open-Result rejection cases")
    ap.add_argument("--batch-size", type=int, default=100, help="Valid functions per compiled batch")
    ap.add_argument("--no-wasm", action="store_true", help="Skip wasm32 execution")
    args = ap.parse_args()

    rng = random.Random(args.seed)
    pos_count = max(0, args.count - args.neg_count)
    pos_cases = [gen_valid_case(rng, i) for i in range(pos_count)]
    neg_cases = [gen_open_case(rng, i) for i in range(args.neg_count)]
    run_wasm = (not args.no_wasm) and (shutil.which("node") is not None)

    with tempfile.TemporaryDirectory(prefix="fuzz-open-res-") as work:
        run_valid_batches(os.path.abspath(args.pionc), work, pos_cases, args.batch_size, run_wasm)
        run_open_cases(os.path.abspath(args.pionc), work, neg_cases)

    modes = "dev, release, wasm32" if run_wasm else "dev, release"
    print(
        f"[PASS] fuzz-open-result seed={args.seed} total={args.count} "
        f"(valid={pos_count} across [{modes}], open_rejected={args.neg_count}, 0 ICE, 0 miscompile)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
