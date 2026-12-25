#!/bin/sh
# P107: Regression suite for qbe.pion & types.pion codegen fixes:
#   1. Default parameter scope isolation (prior param, early-return mut writeback & RC,
#      TCO fallback, stack-view UAF guard, generic `T` annotation, cross-pkg fn shadowing).
#   2a. Default parameter referencing prior optional parameter (`a?`).
#   2b. Transitive generic `Map(xs.copy())` monomorphization (`wrap[J] -> mk[K]`).
#   3a/3b. Early `return` / `?` RC cleanup (0 leaks / 0 UAF / 0 double-free under ASan/LSan).
#   4. Trait & dyn Trait methods with labelled params (`w~`/`h~`) called positionally.
#   5. Plain generic struct arrays (`Array[Pair[Int, Int]]` uses pointer storage `w 1`) and
#      explicit `val struct` flat arrays (`Array[ValIntPair]` `w 16`, `Array[ValNamedPair]`
#      flat 16B + RC mask) exercised live through generic `get`/`push`/`set` functions.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p107_qbe_codegen_fixes"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

check() {
  if ! diff -u "$DIR/expected.txt" "$2"; then
    echo "FAIL: p107 $1" >&2
    exit 1
  fi
  echo "p107 $1 ok"
}

SRC="$DIR/p107.pion"

# 1. SSA stride checks: plain struct Array[Pair[Int, Int]] uses pointer storage (w 1),
#    while explicit val struct Array[ValIntPair] keeps flat 16B stride (w 16).
"$PIONC" build --release --emit-ssa "$TMP_DIR/p107.ssa" "$SRC"
python3 -S - "$TMP_DIR/p107.ssa" <<'PYEOF'
import sys, re
ssa = open(sys.argv[1]).read()
m = re.search(r"function [^\n]*\$[^\s(]*make_flat_int_pairs\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert m, "make_flat_int_pairs not found in SSA"
body = m.group(1)
assert "$pion_arr_new(l 0, w 1)" in body, f"plain struct Array[Pair[Int, Int]] must use pointer storage (w 1):\n{body}"
mv = re.search(r"function [^\n]*\$[^\s(]*make_flat_val_pairs\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert mv, "make_flat_val_pairs not found in SSA"
vbody = mv.group(1)
assert "$pion_arr_new(l 0, w 16)" in vbody, f"val struct Array[ValIntPair] lost 16B flat stride:\n{vbody}"
mvpk = re.search(r"function [^\n]*\$[^\s(]*make_packed_val_pairs\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert mvpk, "make_packed_val_pairs not found in SSA"
vpkbody = mvpk.group(1)
assert "$pion_arr_new(l 0, w 0)" in vpkbody, f"val struct Array[ValPackedPair] lost 8B packed stride (w 0):\n{vpkbody}"
mvn = re.search(r"function [^\n]*\$[^\s(]*make_flat_val_named_pairs\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert mvn, "make_flat_val_named_pairs not found in SSA"
vnbody = mvn.group(1)
assert "$pion_arr_new(l 0, w 272)" in vnbody, f"val struct Array[ValNamedPair] lost 16B+RC flat stride (w 272):\n{vnbody}"
print("p107 SSA stride ok (plain Pair=w 1, val ValIntPair=w 16, val ValNamedPair=w 272)")

# Verify swapped generic default-arg closure in flip_swapped[A, B] -> keep_swapped(b, a)
# retains and computes its DROP_MASK for the captured `x` under the SAME caller flag (`%tp_B`, not `%tp_A`).
mf = re.search(r"function [^\n]*\$[^\s(]*flip_swapped\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert mf, "flip_swapped not found in SSA"
fbody = mf.group(1)
dm = re.search(r"call \$pion_alloc_uninit\(w \d+, w 4102, l ([^\s)]+)\)", fbody)
assert dm, f"flip_swapped closure alloc/DROP_MASK not found:\n{fbody}"
mask_reg = dm.group(1)
alloc_pos = dm.start()
before_alloc = fbody[:alloc_pos]
after_alloc = fbody[alloc_pos:]
# Trace the actual mask operand passed to pion_alloc_uninit back to `%tp_B` and capture slot 1 (mask bit 2).
defs = {}
for line in before_alloc.splitlines():
    md = re.match(r"\s*(%t\d+)\s*=\s*[wl]\s+(.+)$", line)
    if md:
        defs[md.group(1)] = md.group(2).strip()
assert mask_reg in defs, f"expected dynamic DROP_MASK temp in flip_swapped, got {mask_reg!r}:\n{before_alloc}"
m_and = re.match(r"and\s+(%t\d+),\s*2$", defs[mask_reg])
assert m_and, f"expected DROP_MASK {mask_reg} = and %neg, 2 (slot 1), got {defs[mask_reg]!r}:\n{before_alloc}"
neg_reg = m_and.group(1)
m_sub = re.match(r"sub\s+0,\s*(%t\d+)$", defs.get(neg_reg, ""))
assert m_sub, f"expected {neg_reg} = sub 0, %ext, got {defs.get(neg_reg)!r}:\n{before_alloc}"
ext_reg = m_sub.group(1)
m_ext = re.match(r"extuw\s+(%t\d+)$", defs.get(ext_reg, ""))
assert m_ext, f"expected {ext_reg} = extuw %nz, got {defs.get(ext_reg)!r}:\n{before_alloc}"
nz_reg = m_ext.group(1)
m_cne = re.match(r"cnel\s+(%tp_[AB]),\s*0$", defs.get(nz_reg, ""))
assert m_cne and m_cne.group(1) == "%tp_B", f"expected {nz_reg} = cnel %tp_B, 0, got {defs.get(nz_reg)!r}:\n{before_alloc}"
# Capture retain before store into env must also test %tp_B (never %tp_A)
m_rci = re.search(r"(?:jnz (%tp_[AB]), @rci_do_|(%t\d+) =w cnel (%tp_[AB]), 0\n\s*jnz \2, @rci_do_)", after_alloc)
rci_tp = (m_rci.group(1) or m_rci.group(3)) if m_rci else None
assert rci_tp == "%tp_B", f"expected retain jnz %tp_B in flip_swapped, got {rci_tp}:\n{after_alloc}"
print(f"p107 SSA flip_swapped retain+DROP_MASK %tp_B parity ok (mask={mask_reg} -> slot1 <- %tp_B)")
PYEOF

# 2. Native dev & release
"$PIONC" run "$SRC" > "$TMP_DIR/dev.out"
check "native dev" "$TMP_DIR/dev.out"
"$PIONC" run --release "$SRC" > "$TMP_DIR/rel.out"
check "native release" "$TMP_DIR/rel.out"

# 3. Wasm32 dev & release
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$TMP_DIR/dev.wasm" "$SRC"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/dev.wasm" > "$TMP_DIR/wdev.out"
  check "wasm32 dev" "$TMP_DIR/wdev.out"
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/rel.wasm" "$SRC"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/rel.wasm" > "$TMP_DIR/wrel.out"
  check "wasm32 release" "$TMP_DIR/wrel.out"
else
  echo "NOTE: node unavailable; skipping p107 Wasm32 checks"
fi

# 4. ASan/LSan (dev & --release)
CC_BIN="${CC:-cc}"
if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_DIR/libpionrt_asan.a"; then
  for MODE in "" --release; do
    "$PIONC" build $MODE --emit-obj "$TMP_DIR/p107.o" "$SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/p107.o" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p107_asan"
    "$TMP_DIR/p107_asan" > "$TMP_DIR/asan.out"
    check "ASan/LSan ${MODE:-dev}" "$TMP_DIR/asan.out"
  done
else
  echo "NOTE: cc -fsanitize=address unavailable; skipping p107 ASan check"
fi

# 5. Cross-package default param:
#    - prior param `x` not hijacked by dep's `fn x()`;
#    - type annotations (`let v : Reading = x`, `Array[Reading]`, closure param `(r : Reading)`) resolve in dep's package;
#    - private trait `dyn Meter`, private struct `Small::{ n: 8 }; s.n`, and `if/guard` `is Some(v)` bindings
#      work in dep's default params across Native & Wasm32 dev/release while caller visibility stays enforced.
mkdir -p "$TMP_DIR/xpkg/dep/src" "$TMP_DIR/xpkg/app/src"
cat > "$TMP_DIR/xpkg/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xpkg/dep/src/lib.pion" <<'EOF'
fn x() -> Int { 99 }
pub fn pick(x : Int, y~ : Int = x) -> Int { x + y }

pub struct Reading {
  value : Int
}

pub fn pick_typed(
  x : Reading,
  y~ : Int = {
    let v : Reading = x
    let arr : Array[Reading] = [v]
    let f = fn(r : Reading) -> Int { r.value }
    f(arr[0])
  },
) -> Int {
  y
}

pub fn control_typed(x : Reading) -> Int {
  pick_typed(x)
}

trait Meter {
  fn size(self : Self) -> Int
}

pub struct PubSmall {
  n : Int
}

impl Meter for PubSmall {
  fn size(self : PubSmall) -> Int { self.n }
}

pub fn pick_priv_dyn(
  y~ : Int = {
    let m : dyn Meter = PubSmall::{ n: 8 }
    m.size()
  },
) -> Int {
  y
}

struct Small {
  n : Int
}

pub fn pick_priv_struct(
  y~ : Int = {
    let s : Small = Small::{ n: 8 }
    s.n
  },
) -> Int {
  y
}

fn v() -> Int { 99 }

pub fn pick_is_if(
  x : Option[Int],
  y~ : Int = if x is Some(v) { v } else { 0 },
) -> Int {
  y
}

pub fn pick_is_guard(
  x : Option[Int],
  y~ : Int = if x is Some(v) { v } else { 0 },
) -> Int {
  y
}

pub struct Choice {
  n : Int
}

pub fn Choice::step(
  self : Choice,
  go : Bool,
  y~ : Int = if go { 7 } else { 2 },
) -> Int {
  self.n + y
}

pub fn mid_choice(r : Choice, go : Bool, y~ : Int = r.step(go)) -> Int {
  y
}
EOF
cat > "$TMP_DIR/xpkg/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
cat > "$TMP_DIR/xpkg/app/src/main.pion" <<'EOF'
import "dep" as d
fn call_is_guard(x : Option[Int]) -> Int {
  d::pick_is_guard(x)
}
fn outer_choice(go : Bool) -> Int {
  d::mid_choice(d::Choice::{ n: 0 }, go, y=if go { return 7 } else { 2 }) + 10
}
fn call_choice(mut n : Int, go : Bool) -> Int {
  let answer = outer_choice(go)
  n = n + 1
  100 + answer
}
fn main(w : World) -> Unit {
  let x = 777
  let _ = x
  let r = d::Reading::{ value: 5 }
  let mut cn = 0
  let c1 = call_choice(mut cn, true)
  let c2 = call_choice(mut cn, false)
  io_println(
    w,
    d::pick(5).to_string() +
    "," +
    d::pick_typed(r).to_string() +
    "," +
    d::control_typed(r).to_string() +
    "," +
    d::pick_priv_dyn().to_string() +
    "," +
    d::pick_priv_struct().to_string() +
    "," +
    d::pick_is_if(Some(5)).to_string() +
    "," +
    call_is_guard(Some(5)).to_string() +
    "," +
    call_is_guard(None).to_string() +
    "," +
    c1.to_string() +
    "," +
    c2.to_string() +
    "," +
    cn.to_string(),
  )
}
EOF
XPKG_EXP="10,5,5,8,8,5,5,0,107,112,2"
XPKG_DEV="$("$PIONC" run "$TMP_DIR/xpkg/app")"
XPKG_REL="$("$PIONC" run --release "$TMP_DIR/xpkg/app")"
if [ "$XPKG_DEV" != "$XPKG_EXP" ] || [ "$XPKG_REL" != "$XPKG_EXP" ]; then
  echo "FAIL: p107 cross-pkg default param expected $XPKG_EXP, got dev='$XPKG_DEV' rel='$XPKG_REL'" >&2
  exit 1
fi
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$TMP_DIR/xpkg_dev.wasm" "$TMP_DIR/xpkg/app"
  XPKG_WDEV="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xpkg_dev.wasm")"
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/xpkg_rel.wasm" "$TMP_DIR/xpkg/app"
  XPKG_WREL="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xpkg_rel.wasm")"
  if [ "$XPKG_WDEV" != "$XPKG_EXP" ] || [ "$XPKG_WREL" != "$XPKG_EXP" ]; then
    echo "FAIL: p107 cross-pkg wasm32 expected $XPKG_EXP, got dev='$XPKG_WDEV' rel='$XPKG_WREL'" >&2
    exit 1
  fi
fi
if [ -f "$TMP_DIR/libpionrt_asan.a" ]; then
  cat > "$TMP_DIR/cc_asan.sh" <<EOF
#!/bin/sh
exec "$CC_BIN" -fsanitize=address "\$@"
EOF
  chmod +x "$TMP_DIR/cc_asan.sh"
  for MODE in "" --release; do
    CC="$TMP_DIR/cc_asan.sh" PION_RT_LIB="$TMP_DIR/libpionrt_asan.a" "$PIONC" build $MODE -o "$TMP_DIR/xpkg_app_asan" "$TMP_DIR/xpkg/app"
    XPKG_ASAN="$("$TMP_DIR/xpkg_app_asan")"
    if [ "$XPKG_ASAN" != "$XPKG_EXP" ]; then
      echo "FAIL: p107 cross-pkg ASan/LSan ${MODE:-dev} expected $XPKG_EXP, got '$XPKG_ASAN'" >&2
      exit 1
    fi
  done
  echo "p107 cross-pkg ASan/LSan (dev & release) ok"

  # 5b. Erased polymorphic callers (L1..L4 + IIFE) must not leak heap-fallback closures under ASan/LSan.
  cat > "$TMP_DIR/noesc_erased.pion" <<'EOF'
fn mk(s : String, n : Int) -> String { s + "_heap_string_" + n.to_string() }
fn hof[T](b : Bool, x : T, f : (T) -> T) -> T {
  if b { let r1 = f(x); let r2 = f(r1); let r3 = f(r2); let r4 = f(r3); let r5 = f(r4); let r6 = f(r5); let r7 = f(r6); f(r7) } else { let q1 = f(x); let q2 = f(q1); let q3 = f(q2); let q4 = f(q3); f(q4) }
}
fn hof0(b : Bool, x : String, f : (String) -> String) -> String {
  if b { let r1 = f(x); let r2 = f(r1); let r3 = f(r2); let r4 = f(r3); let r5 = f(r4); let r6 = f(r5); let r7 = f(r6); f(r7) } else { let q1 = f(x); let q2 = f(q1); let q3 = f(q2); let q4 = f(q3); f(q4) }
}
fn l1_gen_to_gen[T](b : Bool, x : T, y : T) -> T { hof(b, x, fn(v) { if b { y } else { v } }) }
fn l2_gen_to_nongen[T](b : Bool, x : T, y : String) -> T {
  let s = hof0(b, y, fn(v) { if b { y } else { v } })
  if b { let _ = s; x } else { x }
}
fn l3_erased_clo_local_hof[T](b : Bool, x : T, y : T) -> () -> T {
  fn() -> T {
    let loc = fn(cb : () -> T) -> T { if b { let a1 = cb(); let a2 = cb(); let a3 = cb(); let a4 = cb(); if b { a4 } else { a1 } } else { let c1 = cb(); let c2 = cb(); let c3 = cb(); let c4 = cb(); if b { c1 } else { c4 } } }
    let r1 = loc(fn() { if b { x } else { y } })
    let r2 = loc(fn() { if b { y } else { r1 } })
    if b { r1 } else { r2 }
  }
}
fn l4_erased_clo_let[T](b : Bool, x : T, y : T) -> () -> T {
  fn() -> T {
    let p = fn() -> T { if b { x } else { y } }
    let a1 = p(); let a2 = p(); let a3 = p(); let a4 = p(); let a5 = p()
    if b { a1 } else { a5 }
  }
}
fn l5_erased_iife[T](b : Bool, x : T, y : T) -> T {
  (fn(v : T) -> T { if b { y } else { v } })(x)
}
fn main(w : World) -> Unit {
  let mut i = 0
  let mut n = 0
  while i < 64 {
    let b = i % 2 == 0
    let a = mk("a", i)
    let c = mk("b", i)
    n = n + l1_gen_to_gen(b, a, c).length()
    n = n + l2_gen_to_nongen(b, a, c).length()
    let f3 = l3_erased_clo_local_hof(b, a, c)
    n = n + f3().length()
    let f4 = l4_erased_clo_let(b, a, c)
    n = n + f4().length()
    n = n + l5_erased_iife(b, a, c).length()
    i = i + 1
  }
  io_println(w, "noesc_erased=" + n.to_string())
}
EOF
  for MODE in "" --release; do
    "$PIONC" build $MODE --emit-obj "$TMP_DIR/noesc_erased.o" "$TMP_DIR/noesc_erased.pion"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/noesc_erased.o" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/noesc_erased_asan"
    NE_OUT="$("$TMP_DIR/noesc_erased_asan")"
    if [ "$NE_OUT" != "noesc_erased=5070" ]; then
      echo "FAIL: p107 noesc_erased ASan/LSan ${MODE:-dev} unexpected output '$NE_OUT'" >&2
      exit 1
    fi
  done
  echo "p107 erased-generic noescape ASan/LSan (L1..L5, dev & release) ok"
fi

# 6. Negative visibility check: caller must still be rejected for private struct literal & private dyn trait
mkdir -p "$TMP_DIR/xpkg/bad_struct/src" "$TMP_DIR/xpkg/bad_trait/src"
cat > "$TMP_DIR/xpkg/bad_struct/pion.toml" <<'EOF'
[package]
name = "bad_struct"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
cat > "$TMP_DIR/xpkg/bad_struct/src/main.pion" <<'EOF'
import "dep" as d
fn main(w : World) -> Unit {
  let _ = d::Small::{ n: 8 }
  let _ = w
}
EOF
if "$PIONC" check "$TMP_DIR/xpkg/bad_struct" >/dev/null 2>&1; then
  echo "FAIL: p107 expected private struct literal d::Small::{ n: 8 } to be rejected" >&2
  exit 1
fi

cat > "$TMP_DIR/xpkg/bad_trait/pion.toml" <<'EOF'
[package]
name = "bad_trait"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
cat > "$TMP_DIR/xpkg/bad_trait/src/main.pion" <<'EOF'
import "dep" as d
fn main(w : World) -> Unit {
  let _ : dyn d::Meter = d::PubSmall::{ n: 8 }
  let _ = w
}
EOF
if "$PIONC" check "$TMP_DIR/xpkg/bad_trait" >/dev/null 2>&1; then
  echo "FAIL: p107 expected private dyn trait d::Meter to be rejected" >&2
  exit 1
fi
echo "p107 cross-pkg default param (shadow + type annotations + priv dyn/struct + is-bindings + visibility reject, native + wasm32) ok"

echo "PASS: p107_qbe_codegen_fixes"
