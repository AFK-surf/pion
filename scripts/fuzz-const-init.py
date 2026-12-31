#!/usr/bin/env python3
"""Exercise the order of top-level bindings with real Native and Wasm32 programs.

With no random cases the five families, three outcomes, two targets and two
settings of PION_SIG_VERIFY_DEMAND give 60 independent cold builds. With
--count, compare random higher-order calls to a first-order version as well.
"""

import argparse
import concurrent.futures
import itertools
import os
from pathlib import Path
import random
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SHARED = """fn read_b() -> Int { B.length() }
fn one() -> Int { 1 }
fn call(g : () -> Int) -> Int { g() }
fn skip(g : () -> Int) -> Int { ignore(g); 1 }
fn same[X](x : X) -> X { x }
fn make_reader() -> () -> Int { read_b }
"""
FOREIGN = """pub fn run(g : () -> Int) -> Int { g() }
pub fn run_return(g : () -> () -> Int) -> Int { let h = g(); h() }
pub fn same[X](x : X) -> X { x }
pub fn pair[X, Y](x : X, y : Y) -> (X, Y) { (x, y) }
"""
# Each control names read_b, but the value it reaches is never called.
FAMILIES = {
    "default": (
        "fn f(x : () -> Int, k : (() -> Int) -> Int, w~ : Int = { let c = fn() -> Int { k(x) }; c() }) -> Int { w }",
        "f(read_b, call)",
        "f(read_b, call, w=1)",
    ),
    "receiver": (
        "fn apply(x : () -> Int, k : (() -> Int) -> Int) -> Int { k(x) }",
        "apply(Some(read_b).unwrap_or(one), call)",
        "apply(Some(read_b).unwrap_or(one), fn(_f) { 1 })",
    ),
    "indirect": (
        "fn call_ret(g : () -> () -> Int) -> Int { let h = g(); h() }\n"
        "fn apply(x : () -> () -> Int, k : (() -> () -> Int) -> Int) -> Int { k(x) }",
        "apply(make_reader, same(call_ret))",
        "apply(make_reader, same(fn(g : () -> () -> Int) -> Int { ignore(g()); 1 }))",
    ),
    "import": (
        "",
        "xlib::run_return(fn() -> () -> Int { read_b })",
        "xlib::run_return(fn() -> () -> Int { ignore(read_b); one })",
    ),
    "relay": (
        "fn hand(p : () -> () -> Int) -> Int { call(p()) }\n"
        "fn hand_skip(p : () -> () -> Int) -> Int { skip(p()) }",
        "hand(make_reader)",
        "hand_skip(make_reader)",
    ),
}
# Additional P0 regressions (custom #try enum unwrap, shadowed type-param static dispatch, holder-to-holder relay).
EXTRA_FAMILIES = {
    "try_enum": (
        "#try enum Exit[X] { Done(X); Stop }\n"
        "fn mk_exit() -> Exit[() -> Int] { Exit::Done(fn() -> Int { read_b() }) }\n"
        "fn run_exit() -> Exit[Int] { let f = mk_exit()?; Exit::Done(f()) }\n"
        "fn skip_exit() -> Exit[Int] { let f = mk_exit()?; ignore(f); Exit::Done(1) }",
        "match run_exit() { Exit::Done(n) => n; Exit::Stop => 0 }",
        "match skip_exit() { Exit::Done(n) => n; Exit::Stop => 0 }",
    ),
    "tparam_shadow": (
        "trait Make { fn make() -> Int }\n"
        "struct Tool { n : Int }\n"
        "impl Make for Tool { fn make() -> Int { read_b() } }\n"
        "struct X { n : Int }\n"
        "fn X::make() -> Int { 0 }\n"
        "fn via[X : Make](_x : X) -> Int { X::make() }\n"
        "fn via_skip[X : Make](_x : X) -> Int { ignore(fn() -> Int { X::make() }); 1 }",
        "via(Tool::{ n: 1 })",
        "via_skip(Tool::{ n: 1 })",
    ),
    "holder_relay": (
        "__PRE__let HOOKS : Array[() -> Int] = []\n"
        "let F : () -> Int = read_b\n"
        "let PUT : Int = { HOOKS.push(F); 1 }\n__POST__",
        "(HOOKS[0])()",
        "HOOKS.length() + 1",
    ),
}


def source(extra, expr, shape):
    pre = ""
    if extra.startswith("__PRE__"):
        pre, extra = extra[len("__PRE__"):].split("__POST__", 1)
    imp = 'import "xlib"\n' if "xlib::" in pre + extra + expr else ""
    values = "[1, 2, 3]" if shape == "order" else "[A, 2, 3]"
    if pre:
        values = "{ ignore(F); " + values + " }"
    output = r"\{A} \{B.length()}" if shape == "control" else r"\{A}"
    return (
        imp + pre + "let A : Int = go()\nlet B : Array[Int] = " + values + "\n" +
        SHARED + extra + "\nfn go() -> Int { " + expr + " }\n" +
        'fn main(w : World) -> Unit { io_println(w, "' + output + '") }\n'
    )


def run_case(pionc, directory, src, target, verify):
    directory.mkdir()
    env = os.environ.copy()
    for key in ("PION_SIG_VERIFY_DEMAND", "PION_SIG_FORCE_FULL", "PION_TARGET"):
        env.pop(key, None)
    if verify:
        env["PION_SIG_VERIFY_DEMAND"] = "1"
    env["PION_CACHE_DIR"] = str(directory / "cache")
    env["PION_RT_LIB"] = str(pionc.parent / "libpionrt.a")
    env["PION_QBE"] = str(pionc.parent / "qbe")
    if 'import "xlib"' in src:
        for name, code in [("xlib", FOREIGN), ("app", src)]:
            package = directory / name
            (package / "src").mkdir(parents=True)
            manifest = f'[package]\nname = "{name}"\nversion = "0.1.0"\n'
            if name == "app":
                manifest += '\n[dependencies]\nxlib = { path = "../xlib" }\n'
            (package / "pion.toml").write_text(manifest)
            (package / "src" / "main.pion").write_text(code)
        path = directory / "app"
    else:
        path = directory / "main.pion"
        path.write_text(src)
    wasm = target == "wasm32"
    out = directory / ("run.wasm" if wasm else "run")
    flags = ["--target", "wasm32"] if wasm else []
    r = subprocess.run([pionc, "build", *flags, "-o", out, path], env=env,
                       capture_output=True, text=True, timeout=30)
    if r.returncode:
        message = r.stdout + r.stderr
        if r.returncode > 0 and "E_CONST_CYCLE" in message and "mismatch" not in message:
            return "E_CONST_CYCLE"
        return f"build rc={r.returncode} {message[:500]}"
    cmd = ["node", ROOT / "runtime/pion_wasm_rt.mjs", out] if wasm else [out]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=10)
    if r.returncode:
        return f"run rc={128 - r.returncode if r.returncode < 0 else r.returncode} {r.stderr[:240]}"
    return r.stdout.strip()


def cases(families=FAMILIES):
    for family, shape, target, verify in itertools.product(
            families, ("order", "cycle", "control"), ("native", "wasm32"), (False, True)):
        extra, run, skip = families[family]
        src = source(extra, skip if shape == "control" else run, shape)
        yield family, shape, target, verify, src


def gen_random_case(rng, idx):
    """Build a random higher-order initializer and whether it actually calls read_b."""
    use_import = rng.random() < 0.4
    calls_leaf = rng.random() < 0.65
    leaf = "read_b" if calls_leaf else "one"
    decls = [
        "struct Wrap { f : () -> Int; g : () -> Int }",
        "fn w_run(g : () -> Int) -> Int { g() }",
        "fn w_skip(g : () -> Int) -> Int { ignore(g); 1 }",
    ]
    # Wrap the leaf function through 1..3 random combinators returning () -> Int.
    expr = leaf
    depth = rng.randint(1, 3)
    for d in range(depth):
        kind = rng.choice([
            "unwrap_or", "same", "tuple", "struct", "array_idx", "closure",
            "xlib_same", "xlib_pair", "let_mut", "relay_fn",
        ])
        if kind == "unwrap_or":
            expr = f"Some({expr}).unwrap_or(one)"
        elif kind == "same":
            expr = f"same({expr})"
        elif kind == "tuple":
            if rng.random() < 0.5:
                expr = f"({expr}, one).0"
            else:
                expr = f"(one, {expr}).1"
        elif kind == "struct":
            expr = f"(Wrap::{{ f: {expr}, g: one }}.f)"
        elif kind == "array_idx":
            expr = f"([one, {expr}][1])"
        elif kind == "closure":
            expr = f"fn() -> Int {{ ({expr})() }}"
        elif kind == "xlib_same" and use_import:
            expr = f"xlib::same({expr})"
        elif kind == "xlib_pair" and use_import:
            expr = f"(xlib::pair({expr}, one).0)"
        elif kind == "let_mut":
            expr = f"{{ let mut h_{d} = one; h_{d} = {expr}; h_{d} }}"
        else:
            fname = f"mk_{idx}_{d}"
            decls.append(f"fn {fname}() -> () -> Int {{ {expr} }}")
            expr = f"{fname}()"

    # Choose how the final () -> Int value is invoked (or ignored).
    inv = rng.choice([
        "direct", "default_clo", "indirect", "relay_call", "xlib_run", "xlib_ret", "drop_it",
    ])
    actually_calls = calls_leaf
    if inv == "drop_it":
        actually_calls = False
        decls.append(f"fn drop_{idx}(g : () -> Int) -> Int {{ ignore(g); 1 }}")
        body = f"drop_{idx}({expr})"
    elif inv == "default_clo":
        decls.append(
            f"fn def_{idx}(x : () -> Int, k : (() -> Int) -> Int, "
            f"w~ : Int = {{ let c = fn() -> Int {{ k(x) }}; c() }}) -> Int {{ w }}"
        )
        if rng.random() < 0.25:
            actually_calls = False
            body = f"def_{idx}({expr}, w_skip)"
        else:
            body = f"def_{idx}({expr}, w_run)"
    elif inv == "indirect":
        decls.append(f"fn mk_ind_{idx}() -> () -> Int {{ {expr} }}")
        decls.append(f"fn cr_{idx}(g : () -> () -> Int) -> Int {{ let h = g(); h() }}")
        decls.append(f"fn ap_{idx}(x : () -> () -> Int, k : (() -> () -> Int) -> Int) -> Int {{ k(x) }}")
        body = f"ap_{idx}(mk_ind_{idx}, same(cr_{idx}))"
    elif inv == "relay_call":
        decls.append(f"fn mk_rel_{idx}() -> () -> Int {{ {expr} }}")
        decls.append(f"fn hd_{idx}(p : () -> () -> Int) -> Int {{ w_run(p()) }}")
        body = f"hd_{idx}(mk_rel_{idx})"
    elif inv == "xlib_run" and use_import:
        body = f"xlib::run({expr})"
    elif inv == "xlib_ret" and use_import:
        body = f"xlib::run_return(fn() -> () -> Int {{ {expr} }})"
    else:
        body = f"({expr})()"

    extra = "\n".join(decls)
    return extra, body, actually_calls


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("-j", type=int, default=4)
    parser.add_argument("--count", type=int, default=0,
                        help="also run COUNT random higher-order differential cases")
    parser.add_argument("--seed", type=int, default=1839)
    parser.add_argument("--matrix", action="store_true", default=True)
    parser.add_argument("--no-matrix", dest="matrix", action="store_false")
    args = parser.parse_args()
    pionc = args.compiler.resolve()
    expected = {"order": "3", "cycle": "E_CONST_CYCLE", "control": "1 3"}

    all_ok = True
    if args.matrix:
        def check(case):
            name, shape, target, verify, src = case
            with tempfile.TemporaryDirectory(prefix="pion-init-") as tmp:
                got = run_case(pionc, Path(tmp) / "test", src, target, verify)
            ok = got == expected[shape]
            print(name, shape, target, "verify" if verify else "default",
                  "PASS" if ok else "FAIL", repr(got), flush=True)
            return ok

        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, args.j)) as pool:
            passed = list(pool.map(check, cases(FAMILIES)))
        print(f"{sum(passed)}/{len(passed)} PASS")
        all_ok = all_ok and all(passed)

        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, args.j)) as pool:
            epassed = list(pool.map(check, cases(EXTRA_FAMILIES)))
        print(f"EXTRA {sum(epassed)}/{len(epassed)} PASS")
        all_ok = all_ok and all(epassed)

    if args.count > 0:
        rng = random.Random(args.seed)
        rand_cases = [gen_random_case(rng, i) for i in range(args.count)]

        def check_rand(item):
            i, (extra, body, calls_b) = item
            # 1) Non-cyclic order: compare higher-order vs first-order oracle ("3" if calls_b else "1")
            want_order = "3" if calls_b else "1"
            src_order = source(extra, body, "order")
            src_cycle = source(extra, body, "cycle")
            verify = (i % 2) == 1
            with tempfile.TemporaryDirectory(prefix=f"pion-rfuzz-{i}-") as tmp:
                tdir = Path(tmp)
                got_o = run_case(pionc, tdir / "order", src_order, "native", verify)
                got_c = run_case(pionc, tdir / "cycle", src_cycle, "native", verify)
            ok_o = (got_o == want_order)
            # If calls_b, cycle MUST report E_CONST_CYCLE (0 missed).
            # If !calls_b, cycle must NOT report E_CONST_CYCLE and must output "1" (0 false cycle).
            ok_c = (got_c == "E_CONST_CYCLE") if calls_b else (got_c == "1")
            ok = ok_o and ok_c
            if not ok:
                print(f"rand#{i} FAIL calls_b={calls_b} verify={verify} order={got_o!r} (want {want_order!r}) cycle={got_c!r}", flush=True)
            return ok

        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, args.j)) as pool:
            rpassed = list(pool.map(check_rand, enumerate(rand_cases)))
        print(f"RANDOM {sum(rpassed)}/{len(rpassed)} PASS (seed={args.seed})")
        all_ok = all_ok and all(rpassed)

    return int(not all_ok)


if __name__ == "__main__":
    raise SystemExit(main())
