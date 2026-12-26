"""Handwritten cross-package cases for codes the templates of probe.py do not reach."""
H = 'import "d1"\nimport "d2"\n\n'
CASES = {
    "ambiguous-static": "fn zz[T : d1::Zero + d2::One]() -> T {\n  T::make()\n}\n",
    "ambiguous-into": "pub fn zz() -> Int {\n  d1::take(1)\n}\n",
    "private-into": "pub fn zz() -> Int {\n  d1::take(true)\n}\n",
    "no-into": "pub fn zz() -> Int {\n  d1::take(1.5)\n}\n",
    "ambiguous-provider": "#derive(Show)\npub struct Zz {\n  a : Int\n}\n",
    "c-export": 'pub extern "C" fn zz(n : Int) -> Int = "parity_exported" {\n  n\n}\n',
    "c-export-private": 'pub extern "C" fn zz(n : Int) -> Int = "parity_hidden" {\n  n\n}\n',
    "wasm": '#wasm_import("host", "two")\nunsafe extern "C" fn zz(n : Int) -> Int = "parity_wasm"\n',
    "wasm-private": '#wasm_import("host", "two")\nunsafe extern "C" fn zz(n : Int) -> Int = "parity_wasm_priv"\n',
    "temp-str": "pub fn zz() -> Ptr {\n  str_data_ptr(d1::label())\n}\n",
    "temp-elem": "pub fn zz() -> Ptr {\n  str_data_ptr(d1::names()[0])\n}\n",
    "temp-field": "pub fn zz() -> Ptr {\n  str_data_ptr(d1::Box::from_a(1).name)\n}\n",
    "temp-bytes": "pub fn zz() -> Ptr {\n  bytes_data_ptr(d1::blob())\n}\n",
    "temp-array": "pub fn zz() -> Ptr {\n  array_data_ptr(d1::ints())\n}\n",
    "const-cycle": "let ZA : Int = zz_b()\nlet ZB : Int = ZA + d1::label().length()\nfn zz_b() -> Int {\n  ZB + d2::two()\n}\n",
    "no-io-world": "#no_io\npub fn zz(w : World) -> Unit {\n  d1::say(w)\n}\n",
    "no-io-print": "#no_io\npub fn zz(w : World) -> Int {\n  io_println(w, d1::label())\n  d1::calm(1) + d1::noisy(1)\n}\n",
    "scope-escape": "pub fn zz(w : World) -> Unit {\n  scope(w, fn(s) {\n    let go = fn(n : Int) { spawn(s, fn() { let _ = d1::calm(n) }) }\n    go(1)\n    go(2)\n  })\n}\n",
    "scope-escape-each": "pub fn zz(w : World) -> Unit {\n  scope(w, fn(s) {\n    d1::each([1, 2], fn(n : Int) { spawn(s, fn() { let _ = n }) })\n  })\n}\n",
    "scope-escape-with": "pub fn zz(w : World) -> Unit {\n  d1::with_scope(w, fn(s) {\n    let go = fn() { spawn(s, fn() { () }) }\n    go()\n  })\n}\n",
    "verify-capture": "#verify\npub fn zz() -> Int {\n  let mut x = d1::calm(1)\n  let f = fn() -> Int { x + d1::calm(2) }\n  f()\n}\n",
    "verify-each": "#verify\npub fn zz(xs : Array[Int]) -> Int {\n  let mut x = 1\n  d1::each(xs, fn(n : Int) { x = x + n })\n  x\n}\n",
    "verify-move": "#verify\npub fn zz() -> Int {\n  let a = d1::ints()\n  let b = a\n  let _ = b\n  a.length()\n}\n",
    "verify-mut-escape": "#verify\npub fn zz(mut a : Array[Int]) -> Array[Int] {\n  let _ = d1::calm(1)\n  a\n}\n",
    "guard": "pub fn zz(x : Int) -> Int {\n  guard x > 0 else {\n    let _ = d1::calm(1)\n  }\n  x\n}\n",
    "derive-json": '#derive(Json)\npub struct Zz {\n  a : d1::Box\n  f : Float\n}\n',
    "derive-unknown": "#derive(Hash, Shwo)\npub struct Zz {\n  a : d1::Box\n}\n",
    "embed": 'pub fn zz() -> Int {\n  d1::take(#embed("nope.txt"))\n}\n',
    "embed-call": 'let ZE : Bytes = embed_bytes("nope.bin")\npub fn zz() -> Int {\n  ZE.length() + d1::calm(1)\n}\n',
    "reserved": 'extern "C" fn zz(w : Ptr, s : Ptr) -> Unit = "pion_world_println"\npub fn zy() -> Int {\n  d1::calm(1)\n}\n',
    "bench-loop": "pub fn zz() -> Unit {\n  bench_loop(fn() { let _ = d1::calm(1) })\n}\n",
    "never": "pub fn zz() -> Int {\n  d1::never()\n  1\n}\n",
}


def cases():
    for k, b in CASES.items():
        yield k, H + b, False
    yield "dev-import", 'import "plain"\n\npub fn zz() -> Int {\n  plain::halve(1)\n}\n', False
    # What `plain`'s private `let`s hold is not in its stub; naming one is only private.
    P = 'import "plain"\n\n'
    spawn = "pub fn zz(w : World) -> Unit {\n  scope(w, fn(s) {\n    spawn(s, fn() {\n      let _ = %s\n    })\n  })\n}\n"
    for n, e in (("let", "plain::TABLE"), ("tls", "plain::LOCAL"), ("fn", "plain::grow(1)"), ("tls-fn", "plain::local_len()"), ("pub-fn", "plain::grow_all(1, by=2)"), ("default", "plain::grow_all(1)"), ("closure", "plain::shaped(1)")):
        yield "spawn-private-" + n, P + spawn % e, False, "app2"
    yield "spawn-indirect-let", P + "fn zy() -> Int {\n  plain::TABLE.length()\n}\n\n" + spawn % "zy()", False, "app2"
    yield "spawn-indirect-fn", P + "fn zy() -> Int {\n  plain::grow(1)\n}\n\n" + spawn % "zy()", False, "app2"
    yield "send-let", P + "pub fn zz(c : Channel[Array[Int]]) -> Unit {\n  let _ = c.send(plain::TABLE)\n}\n", False, "app2"
    for n in ("proven", "silent", "grow"):
        yield "verify-private-" + n, P + "#verify\npub fn zz(a : Int) -> Int {\n  plain::%s(a)\n}\n" % n, False, "app2"
        yield "no-io-private-" + n, P + "#no_io\npub fn zz(a : Int) -> Int {\n  plain::%s(a)\n}\n" % n, False, "app2"
    yield "verify-default", P + "#verify\npub fn zz(a : Int) -> Int {\n  plain::shaped(a) + plain::grow_all(a)\n}\n", False, "app2"
    # Nodes that share a position in the stub but not in the sources.
    for n in ("piped", "piped_twice", "parens", "chained", "spelled", "stated", "typed"):
        yield "default-spawn-" + n, P + spawn % ("plain::%s(1)" % n), False, "app2"
        yield "default-verify-" + n, P + "#verify\npub fn zz(a : Int) -> Int {\n  plain::%s(a)\n}\n" % n, False, "app2"
        yield "default-no-io-" + n, P + "#no_io\npub fn zz(a : Int) -> Int {\n  plain::%s(a)\n}\n" % n, False, "app2"
    J = 'import "json"\nimport "plain"\n\n'
    yield "derive-unsupported-json", J + "#derive(Json)\npub struct Zz {\n  a : Int\n  b : Float\n  c : plain::Rec\n  d : Map[Int, Int]\n}\n", False, "app4"
    yield "derive-unsupported-tag", J + '#derive(Json)\n#json(tag = "t")\npub enum Zz {\n  A(Int)\n  B(plain::Rec)\n}\n', False, "app4"
    yield "unknown-package", 'import "d3"\n\npub fn zz() -> Int {\n  d3::halve(1)\n}\n', False
    yield "derive-attr", 'import "d1"\n\n#derive(Show)\npub struct Zz {\n  #json(rename = "p")\n  a : Int\n}\n', False
    yield "derive-unsupported", 'import "d1"\n\n#derive(Show)\npub struct Zz {\n  a : (Int) -> Int\n  b : d1::Box\n}\n', False
    yield "habit", 'import "d1"\n\npub fn zz(a : &Int) -> Array<Int> {\n  const b = d1::calm(1) === 2\n}\n', False
    yield "test-params", 'import "plain"\n\ntest "zz" (p : String) {\n  plain::alone(1)\n}\n', True
    yield "test-private", 'import "plain"\n\ntest "zz" {\n  assert_eq(plain::alone(1), plain::LIMIT)\n}\n', True
