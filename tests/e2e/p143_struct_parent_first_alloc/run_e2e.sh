#!/bin/sh
# End-to-end verification for parent-first native struct literal allocation:
#   1. Struct literals whose initializers call functions allocate the object
#      before running them (recursive trees, borrowed + called fields, static
#      null `Option` fields, >63-slot structs, nested literals, divergent arms).
#   2. Initializers that may leave early (`?`, `return`, `break`, `continue`)
#      keep allocating after every initializer ran, on both taken and untaken
#      exits.
#   3. ASan/LSan (0 leaks), `--profile=alloc,rc` (`inuse=0`),
#      `PION_J2_DISABLE=parent_first` and Wasm32 parity.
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

echo "=== E2E: p143_struct_parent_first_alloc ==="

cat > "$TMP_DIR/p143.pion" <<'PION'
struct Tree {
  left : Option[Tree]
  right : Option[Tree]
  tag : String
}

struct Pair {
  a : String
  b : String
}

struct Tagged {
  n : Int
  label : String
  link : Option[Pair]
}

struct MutPair {
  mut x : Int
  name : String
}

struct Wide70 {
  f0 : String; f1 : Int; f2 : Int; f3 : Int; f4 : Int; f5 : Int; f6 : Int; f7 : Int; f8 : Int; f9 : Int
  f10 : Int; f11 : Int; f12 : Int; f13 : Int; f14 : Int; f15 : Int; f16 : Int; f17 : Int; f18 : Int; f19 : Int
  f20 : Int; f21 : Int; f22 : Int; f23 : Int; f24 : Int; f25 : Int; f26 : Int; f27 : Int; f28 : Int; f29 : Int
  f30 : Int; f31 : Int; f32 : Int; f33 : Int; f34 : Int; f35 : Int; f36 : Int; f37 : Int; f38 : Int; f39 : Int
  f40 : Int; f41 : Int; f42 : Int; f43 : Int; f44 : Int; f45 : Int; f46 : Int; f47 : Int; f48 : Int; f49 : Int
  f50 : Int; f51 : Int; f52 : Int; f53 : Int; f54 : Int; f55 : Int; f56 : Int; f57 : Int; f58 : Int; f59 : Int
  f60 : Int; f61 : Int; f62 : String; f63 : String; f64 : String; f65 : Int; f66 : Int; f67 : Int; f68 : Int; f69 : String
}

fn label(s : String, i : Int) -> String {
  s + "_" + i.to_string()
}

fn parse_word(s : String) -> Result[String, String] {
  if s == "" { Err("empty") } else { Ok(s + "!") }
}

fn build_tree(d : Int) -> Tree {
  if d == 0 {
    Tree::{ left: None, right: None, tag: label("leaf", d) }
  } else {
    Tree::{ left: Some(build_tree(d - 1)), right: Some(build_tree(d - 1)), tag: label("node", d) }
  }
}

fn check_tree(t : Tree) -> Int {
  let l = match t.left {
    Some(x) => check_tree(x)
    None => 0
  }
  let r = match t.right {
    Some(x) => check_tree(x)
    None => 0
  }
  1 + l + r + t.tag.length()
}

// Borrowed field + called field (batched `rc_inc_mask` after the stores).
fn borrow_and_call(p : Pair, i : Int) -> Pair {
  Pair::{ a: p.a, b: label(p.b, i) }
}

// Called scalar field + statically null `Option` field.
fn static_null(i : Int) -> Tagged {
  Tagged::{ n: label("n", i).length(), label: label("t", i), link: None }
}

// Initializer calls that mutate a local read by a later initializer: order kept.
fn eval_order(i : Int) -> MutPair {
  let mut k = i
  MutPair::{ x: { k = k + 10; label("x", k).length() }, name: label("m", k) }
}

// >= 63 slots: wide drop ops + tail words.
fn make_wide70(seed : Int) -> Wide70 {
  Wide70::{
    f0: label("w0", seed), f1: 1, f2: 2, f3: 3, f4: 4, f5: 5, f6: 6, f7: 7, f8: 8, f9: 9,
    f10: 10, f11: 11, f12: 12, f13: 13, f14: 14, f15: 15, f16: 16, f17: 17, f18: 18, f19: 19,
    f20: 20, f21: 21, f22: 22, f23: 23, f24: 24, f25: 25, f26: 26, f27: 27, f28: 28, f29: 29,
    f30: 30, f31: 31, f32: 32, f33: 33, f34: 34, f35: 35, f36: 36, f37: 37, f38: 38, f39: 39,
    f40: 40, f41: 41, f42: 42, f43: 43, f44: 44, f45: 45, f46: 46, f47: 47, f48: 48, f49: 49,
    f50: 50, f51: 51, f52: 52, f53: 53, f54: 54, f55: 55, f56: 56, f57: 57, f58: 58, f59: 59,
    f60: 60, f61: 61, f62: label("w62", seed), f63: label("w63", seed), f64: label("w64", seed),
    f65: 65, f66: 66, f67: 67, f68: 68, f69: label("w69", seed),
  }
}

// Nested literal inside a called initializer, and an initializer that panics
// only on an untaken arm (native panics abort, so no exit path sees the object).
fn nested(i : Int, ok : Bool) -> Tagged {
  Tagged::{
    n: if ok { i } else { panic("unreachable") },
    label: label("nest", i),
    link: Some(Pair::{ a: label("na", i), b: label("nb", i) }),
  }
}

// `?` in an initializer: Err exits before the object exists.
fn try_pair(a : String, b : String) -> Result[Pair, String] {
  Ok(Pair::{ a: label(a, 1), b: parse_word(b)? })
}

// `return` in an initializer.
fn ret_pair(x : String, bail : Bool) -> Pair {
  Pair::{ a: label(x, 2), b: if bail { return Pair::{ a: "r", b: "r" } } else { label(x, 3) } }
}

// `break` / `continue` in an initializer.
fn brk_sum(xs : Array[String]) -> Int {
  let mut n = 0
  for x in xs {
    let p = Pair::{ a: label(x, 4), b: if x == "" { break } else { label(x, 5) } }
    n = n + p.a.length() + p.b.length()
  }
  n
}

fn cont_sum(xs : Array[String]) -> Int {
  let mut n = 0
  for x in xs {
    let p = Pair::{ a: label(x, 6), b: if x == "" { continue } else { label(x, 7) } }
    n = n + p.a.length() + p.b.length()
  }
  n
}

pub fn main(world : World) -> Int {
  let mut total = 0
  let mut d = 0
  while d < 6 {
    total = total + check_tree(build_tree(d))
    d = d + 1
  }
  let base = Pair::{ a: label("ba", 0), b: label("bb", 0) }
  let mut i = 0
  while i < 20 {
    let p = borrow_and_call(base, i)
    total = total + p.a.length() + p.b.length()
    let s = static_null(i)
    total = total + s.n + s.label.length() + (match s.link { Some(_) => 1000 None => 0 })
    let m = eval_order(i)
    total = total + m.x + m.name.length()
    let w = make_wide70(i)
    total = total + w.f0.length() + w.f62.length() + w.f64.length() + w.f69.length() + w.f61
    let nst = nested(i, true)
    total = total + nst.n + nst.label.length() + (match nst.link { Some(q) => q.a.length() + q.b.length() None => 0 })
    i = i + 1
  }
  total = total + (match try_pair("ta", "tb") { Ok(p) => p.a.length() + p.b.length() Err(e) => 100 + e.length() })
  total = total + (match try_pair("ta", "") { Ok(p) => p.a.length() + p.b.length() Err(e) => 100 + e.length() })
  total = total + ret_pair("ra", false).b.length() + ret_pair("ra", true).b.length()
  total = total + brk_sum(["x", "yy", "", "zzz"]) + brk_sum(["x"])
  total = total + cont_sum(["x", "", "yy"]) + cont_sum([""])
  io_println(world, "p143_ok:" + total.to_string())
  0
}
PION

# 1. Dev + release builds, release SSA shape.
"$PIONC" build -o "$TMP_DIR/p143_dev" "$TMP_DIR/p143.pion"
"$PIONC" build --release -o "$TMP_DIR/p143_rel" "$TMP_DIR/p143.pion"
PION_PIR=0 "$PIONC" build --release --emit-ssa "$TMP_DIR/p143_rel.ssa" "$TMP_DIR/p143.pion"

python3 - "$TMP_DIR/p143_rel.ssa" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
funcs = re.split(r'\n(?=export function |function )', ssa)
def get_fn(name):
    for f in funcs:
        hdr = f.splitlines()[0] if f.splitlines() else ""
        if re.search(r'\$\S*' + re.escape(name) + r'\(', hdr):
            return f
    raise AssertionError(f"missing function {name}")
def first(body, pat):
    m = re.search(pat, body)
    return m.start() if m else -1
ALLOC = r"call \$pion_alloc_uninit\("
# Parent-first sites: the object is allocated before the first initializer call
# that can allocate (calls into user code or string builders).
for name, after in [("build_tree", r"call \$\S*build_tree\("),
                    ("borrow_and_call", r"call \$pion_(str_concat|int_to_string)"),
                    ("make_wide70", r"call \$pion_(str_concat|int_to_string)")]:
    body = get_fn(name)
    a, c = first(body, ALLOC), first(body, after)
    assert a >= 0 and c > a, f"{name}: expected allocation before initializer calls:\n{body}"
# Early-exit sites: allocation of the literal only after the initializers ran.
for name, pat in [("try_pair", r"call \$pion_alloc_uninit\(w 16, w 4100, l 3\)"),
                  ("ret_pair", r"call \$pion_alloc_uninit\(w 16, w 4100, l 3\)"),
                  ("brk_sum", r"call \$pion_alloc_uninit\(w 16, w 4100, l 3\)"),
                  ("cont_sum", r"call \$pion_alloc_uninit\(w 16, w 4100, l 3\)")]:
    body = get_fn(name)
    a = first(body, pat)
    c = first(body, r"call \$pion_(str_concat|int_to_string)")
    assert a >= 0 and c >= 0 and a > c, f"{name}: early-exit literal must allocate after its initializers:\n{body}"
PY

DEV_OUT="$("$TMP_DIR/p143_dev")"
REL_OUT="$("$TMP_DIR/p143_rel")"
echo "p143_struct_parent_first_alloc -> dev=$DEV_OUT release=$REL_OUT"
[ "$DEV_OUT" = "p143_ok:3641" ] || { echo "FAIL: unexpected dev output ($DEV_OUT)" >&2; exit 1; }
[ "$DEV_OUT" = "$REL_OUT" ] || { echo "FAIL: dev/release mismatch ($DEV_OUT vs $REL_OUT)" >&2; exit 1; }

# 1b. Verify PION_J2_DISABLE=parent_first CLI toggle on default PIR matches output,
#     and restores allocate-after-fields on PION_PIR=0 SSA.
PION_J2_DISABLE=parent_first "$PIONC" build --release -o "$TMP_DIR/p143_off" "$TMP_DIR/p143.pion"
PION_PIR=0 PION_J2_DISABLE=parent_first "$PIONC" build --release --emit-ssa "$TMP_DIR/p143_off.ssa" "$TMP_DIR/p143.pion"
if cmp -s "$TMP_DIR/p143_rel.ssa" "$TMP_DIR/p143_off.ssa"; then
  echo "FAIL: PION_J2_DISABLE=parent_first did not change the release SSA" >&2
  exit 1
fi
OFF_OUT="$("$TMP_DIR/p143_off")"
[ "$OFF_OUT" = "$REL_OUT" ] || { echo "FAIL: PION_J2_DISABLE=parent_first output mismatch ($OFF_OUT vs $REL_OUT)" >&2; exit 1; }

# 2. ASan/LSan (fail closed when PION_REQUIRE_SANITIZERS=1).
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$PIONC" build --release --emit-obj "$TMP_DIR/p143.o" "$TMP_DIR/p143.pion"
  "$CC_BIN" -fsanitize=address "$TMP_DIR/p143.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p143_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p143_asan")"
  [ "$ASAN_OUT" = "$REL_OUT" ] || { echo "FAIL: asan mismatch ($ASAN_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p143_struct_parent_first_alloc ASan/LSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "p143_struct_parent_first_alloc ASan/LSan: skipped (no ASan runtime)"
fi

# 3. `--profile=alloc,rc --retained`: every allocation released (inuse=0).
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  PROF_JSON="$("$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$TMP_DIR/p143.pion")"
  printf '%s' "$PROF_JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
m = d["managed"]
assert m["inuse_bytes"] == 0, f"expected inuse_bytes==0, got {m}"
assert m["inuse_count"] == 0, f"expected inuse_count==0, got {m}"
print("p143_struct_parent_first_alloc profile=alloc,rc: OK (inuse=0)")
'
else
  echo "p143_struct_parent_first_alloc profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 4. Wasm32: SSA unaffected by the toggle, identical output.
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/p143_wasm.ssa" -o "$TMP_DIR/p143.wasm" "$TMP_DIR/p143.pion"
  PION_J2_DISABLE=parent_first "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/p143_wasm_off.ssa" -o "$TMP_DIR/p143_off.wasm" "$TMP_DIR/p143.pion"
  cmp -s "$TMP_DIR/p143_wasm.ssa" "$TMP_DIR/p143_wasm_off.ssa" || { echo "FAIL: wasm32 SSA depends on parent_first" >&2; exit 1; }
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p143.wasm")"
  [ "$WASM_OUT" = "$REL_OUT" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p143_struct_parent_first_alloc Wasm32: OK"
else
  echo "p143_struct_parent_first_alloc Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E p143_struct_parent_first_alloc"
