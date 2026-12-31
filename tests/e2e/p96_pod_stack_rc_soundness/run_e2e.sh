#!/bin/sh
# P96 E2E regression:
# 1. Stack-promoted POD structs and StrView/BytesView buffers carry a valid 24B immortal
#    PionHeader (owner_tid=0, local_rc=0, shared_rc=1, type_tag=PION_TAG_STRUCT(4),
#    flags=FROZEN|IMMORTAL|DEEP_FROZEN(11), drop_fn=NULL) across multi-hop borrowed RC calls.
# 2. Single-field structs (`struct One`) and 2-field plain structs (`struct PlainTwo`) are
#    pointer-stored in arrays (flat-POD requires a 2..=16-field `val struct`) and MUST
#    heap-allocate on `push` / index-assign, while 2-field `val struct Two` remains
#    stack-promoted with 0 heap allocs.
# 3. Subsequent local bindings (`let save = fn(...)`, `if opt is Some(save)`) shadowing a read-only
#    top-level function `fn save` MUST prevent stack promotion so heap holders never store a
#    dangling stack address.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
CC_BIN="${CC:-cc}"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

cat <<'EOF' > "$TMP_DIR/p96_repro.pion"
pub struct Cfg {
  pub a : Int
  pub b : UInt64
  pub c : Bool
}

struct Budget {
  mut total : UInt64
}

fn Budget::consume(self : Budget, n : Int, cfg : Cfg) -> Result[Unit, Int] {
  let next = self.total + n.to_int64().to_uint64()
  if next > cfg.b {
    return Err(1)
  }
  self.total = next
  Ok(())
}

pub fn leaf(data : Bytes, b : Budget, cfg : Cfg) -> Result[Bytes, Int] {
  let mut x = data
  if x.length() > 1000000 {
    return Err(2)
  }
  match b.consume(x.length(), cfg) {
    Err(e) => return Err(e)
    Ok(_) => ()
  }
  Ok(x)
}

pub fn mid(data : Bytes, cfg : Cfg, b : Budget) -> Result[Bytes, Int] {
  let mut i = 0
  while i < 1 {
    i += 1
    let r = match leaf(data, Budget::{ total: 0UL }, cfg) {
      Ok(v) => v
      Err(e) => return Err(e)
    }
    match b.consume(r.length(), cfg) {
      Err(e) => return Err(e)
      Ok(_) => ()
    }
  }
  Ok(data)
}

fn outer(data : Bytes, rounds : Int) -> Int {
  let mut guard0 : Int64 = 0L
  let mut guard1 : Int64 = 0L
  let mut guard2 : Int64 = 0L
  let mut sum = 0
  let mut i = 0
  while i < rounds {
    i += 1
    let dec_cfg = Cfg::{ a: 4 + (i % 3), b: 4294967296UL, c: false }
    match mid(data, dec_cfg, Budget::{ total: 0UL }) {
      Ok(v) => sum += v.length() + dec_cfg.a
      Err(e) => sum += e
    }
    guard0 = guard0 + 0L
    guard1 = guard1 + 0L
    guard2 = guard2 + 0L
  }
  if guard0 != 0L || guard1 != 0L || guard2 != 0L {
    panic("stack guard corrupted")
  }
  sum
}

struct ViewAcc {
  mut total : Int
}

fn ViewAcc::add_sv(self : ViewAcc, n : Int, v : StrView) -> Result[Unit, Int] {
  self.total = self.total + n + v.length()
  Ok(())
}

fn ViewAcc::add_bv(self : ViewAcc, n : Int, v : BytesView) -> Result[Unit, Int] {
  self.total = self.total + n + v.length()
  Ok(())
}

pub fn sv_leaf(data : Bytes, acc : ViewAcc, v : StrView) -> Result[Bytes, Int] {
  let mut x = data
  match acc.add_sv(x.length(), v) {
    Err(e) => return Err(e)
    Ok(_) => ()
  }
  Ok(x)
}

pub fn sv_mid(data : Bytes, v : StrView, acc : ViewAcc) -> Result[Bytes, Int] {
  let mut i = 0
  while i < 1 {
    i += 1
    let r = match sv_leaf(data, ViewAcc::{ total: 0 }, v) {
      Ok(x) => x
      Err(e) => return Err(e)
    }
    match acc.add_sv(r.length(), v) {
      Err(e) => return Err(e)
      Ok(_) => ()
    }
  }
  Ok(data)
}

pub fn bv_leaf(data : Bytes, acc : ViewAcc, v : BytesView) -> Result[Bytes, Int] {
  let mut x = data
  match acc.add_bv(x.length(), v) {
    Err(e) => return Err(e)
    Ok(_) => ()
  }
  Ok(x)
}

pub fn bv_mid(data : Bytes, v : BytesView, acc : ViewAcc) -> Result[Bytes, Int] {
  let mut i = 0
  while i < 1 {
    i += 1
    let r = match bv_leaf(data, ViewAcc::{ total: 0 }, v) {
      Ok(x) => x
      Err(e) => return Err(e)
    }
    match acc.add_bv(r.length(), v) {
      Err(e) => return Err(e)
      Ok(_) => ()
    }
  }
  Ok(data)
}

fn view_outer(s : String, data : Bytes, rounds : Int) -> Int {
  let mut guard0 : Int64 = 0L
  let mut guard1 : Int64 = 0L
  let mut sum = 0
  let mut i = 0
  while i < rounds {
    i += 1
    let sv = s.as_view()
    let acc1 = ViewAcc::{ total: 0 }
    match sv_mid(data, sv, acc1) {
      Ok(_) => sum += acc1.total
      Err(e) => sum += e
    }
    let bv = data.as_view()
    let acc2 = ViewAcc::{ total: 0 }
    match bv_mid(data, bv, acc2) {
      Ok(_) => sum += acc2.total
      Err(e) => sum += e
    }
    guard0 = guard0 + 0L
    guard1 = guard1 + 0L
  }
  if guard0 != 0L || guard1 != 0L {
    panic("view stack guard corrupted")
  }
  sum
}

// Case 3: Single-field (`One`) and 2-field plain (`PlainTwo`) structs are pointer-stored in
// arrays -> MUST heap-allocate on push & assign.
// Positive 2-field `val struct Two` is flat-stored inline in arrays -> stays stack-promoted with 24B header.
pub struct One {
  pub n : Int
}

pub struct PlainTwo {
  pub a : Int
  pub b : Int
}

pub val struct Two {
  pub a : Int64
  pub b : Int64
}

pub fn collect_one_push() -> Array[One] {
  let xs : Array[One] = []
  let mut i = 0
  while i < 4 {
    let p = One::{ n: i }
    xs.push(p)
    i += 1
  }
  xs
}

pub fn collect_one_assign() -> Array[One] {
  let ys : Array[One] = [One::{ n: -1 }, One::{ n: -1 }, One::{ n: -1 }, One::{ n: -1 }]
  let mut i = 0
  while i < 4 {
    let q = One::{ n: 100 + i }
    ys[i] = q
    i += 1
  }
  ys
}

pub fn collect_plain_two_push() -> Array[PlainTwo] {
  let xs : Array[PlainTwo] = []
  let mut i = 0
  while i < 4 {
    let p = PlainTwo::{ a: i, b: i * 10 }
    xs.push(p)
    i += 1
  }
  xs
}

pub fn collect_plain_two_assign() -> Array[PlainTwo] {
  let ys : Array[PlainTwo] = [
    PlainTwo::{ a: -1, b: -1 },
    PlainTwo::{ a: -1, b: -1 },
    PlainTwo::{ a: -1, b: -1 },
    PlainTwo::{ a: -1, b: -1 },
  ]
  let mut i = 0
  while i < 4 {
    let q = PlainTwo::{ a: 100 + i, b: 200 + i }
    ys[i] = q
    i += 1
  }
  ys
}

pub fn collect_plain_two_fixed_assign() -> FixedArray[PlainTwo] {
  let f : FixedArray[PlainTwo] = FixedArray::make(2, PlainTwo::{ a: -1, b: -1 })
  let mut i = 0
  while i < 2 {
    let q = PlainTwo::{ a: 300 + i, b: 400 + i }
    f[i] = q
    i += 1
  }
  f
}

pub fn collect_two_flat() -> Int {
  let xs : Array[Two] = []
  let mut i = 0
  while i < 4 {
    let p = Two::{ a: i.to_int64(), b: (i * 10).to_int64() }
    xs.push(p)
    i += 1
  }
  (xs[0].a + xs[1].a + xs[2].b + xs[3].b).to_int()
}

// Case 4: Top-level read-only `save(p)` shadowed by a local closure declared AFTER `let p = ...`.
struct PairHolder {
  mut item : Option[Two]
}

fn save(p : Two) -> Int {
  (p.a + p.b).to_int()
}

pub fn shadow_save_into(h : PairHolder, k : Int) -> Unit {
  let p = Two::{ a: k.to_int64(), b: (k * 10).to_int64() }
  let save = fn(x : Two) -> Unit { h.item = Some(x) }
  save(p)
}

pub fn shadow_save_is_into(h : PairHolder, k : Int) -> Unit {
  let p = Two::{ a: (k + 1).to_int64(), b: (k * 100).to_int64() }
  let cb : Option[(Two) -> Unit] = Some(fn(x : Two) -> Unit { h.item = Some(x) })
  if cb is Some(save) {
    save(p)
  }
}

fn clobber_stack(x : Int) -> Int {
  let a = x * 3 + 1
  let b = a * 5 + 2
  let c = b * 7 + 3
  a + b + c
}

pub fn main(world : World) -> Int {
  let data = "hello".to_bytes()
  let r1 = outer(data, 300)
  let r2 = view_outer("abcdef", data, 300)

  let ones_p = collect_one_push()
  let ones_a = collect_one_assign()
  let ptwo_p = collect_plain_two_push()
  let ptwo_a = collect_plain_two_assign()
  let ptwo_f = collect_plain_two_fixed_assign()
  let _ = clobber_stack(99)
  if ones_p[0].n != 0 || ones_p[1].n != 1 || ones_p[2].n != 2 || ones_p[3].n != 3 {
    panic("One push corrupted/aliased stack slot")
  }
  if ones_a[0].n != 100 || ones_a[1].n != 101 || ones_a[2].n != 102 || ones_a[3].n != 103 {
    panic("One assign corrupted/aliased stack slot")
  }
  if ptwo_p[0].a != 0 || ptwo_p[1].b != 10 || ptwo_p[3].b != 30 || !physical_equal(ptwo_p[0], ptwo_p[0]) {
    panic("PlainTwo push corrupted/aliased stack slot")
  }
  if ptwo_a[0].a != 100 || ptwo_a[3].b != 203 || !physical_equal(ptwo_a[0], ptwo_a[0]) {
    panic("PlainTwo assign corrupted/aliased stack slot")
  }
  if ptwo_f[0].a != 300 || ptwo_f[1].b != 401 || !physical_equal(ptwo_f[0], ptwo_f[0]) {
    panic("PlainTwo fixed assign corrupted/aliased stack slot")
  }
  let r3 = collect_two_flat()

  let h1 = PairHolder::{ item: None }
  shadow_save_into(h1, 7)
  let h2 = PairHolder::{ item: None }
  shadow_save_is_into(h2, 8)
  let _ = clobber_stack(12345)
  let s1 = match h1.item {
    Some(v) => (v.a * 1000L + v.b).to_int()
    None => -1
  }
  let s2 = match h2.item {
    Some(v) => (v.a * 1000L + v.b).to_int()
    None => -1
  }
  let _ = save(Two::{ a: 1L, b: 2L })
  io_println(
    world,
    "p96=" +
    r1.to_string() +
    "," +
    r2.to_string() +
    "," +
    r3.to_string() +
    "," +
    s1.to_string() +
    "," +
    s2.to_string(),
  )
  0
}
EOF

# Expected:
# r1 = 3000, r2 = 6300, r3 = 0+1+20+30 = 51, s1 = 7070, s2 = 9800
WANT="p96=3000,6300,51,7070,9800"

# 1. Precise SSA audit:
#    - `outer`: dec_cfg arg passed to `mid` traces to headerless `alloc8 24` (0 24B header stores, 0 heap alloc).
#    - `view_outer`: BOTH `sv_mid`'s `v` arg AND `bv_mid`'s `v` arg trace independently to DISTINCT headerless `alloc8 24` buffers.
#    - `collect_one_push` / `collect_one_assign`: heap-allocated `$pion_alloc_uninit(w 8, ...)`, NEVER `alloc8 32`.
#    - `collect_two_flat`: fields stored straight into the flat slot (or a headerless `alloc8 16`), 0 `$pion_alloc_uninit(w 16, ...)`, 0 24B header stores.
#    - `shadow_save_into` / `shadow_save_is_into`: heap-allocated `$pion_alloc_uninit(w 16, ...)`, NEVER `alloc8 16` / `alloc8 40`.
"$PIONC" build --release --emit-ssa "$TMP_DIR/p96.ssa" "$TMP_DIR/p96_repro.pion"
python3 -S - "$TMP_DIR/p96.ssa" <<'PYEOF'
import sys, re

ssa = open(sys.argv[1]).read()

def fn_body(name):
    m = re.search(rf"function [^\n]*\$[^\s(]*{re.escape(name)}\([^\n]*\)\s*\{{(.*?)\n\}}", ssa, re.S)
    assert m, f"function *{name} not found in SSA"
    return m.group(1)

def trace_headerless_stack_arg(body, callee_substr, arg_idx, expected_alloc_bytes):
    # Parse def maps for headerless `alloc8`, `storel/loadl` slots, and `copy`.
    allocs = {}  # %obj -> size
    stores = {}  # %slot -> set of stored vals
    loads = {}   # %reg -> %slot
    copies = {}  # %dst -> %src
    for line in body.splitlines():
        s = line.strip()
        m = re.match(r"^(%\S+)\s*=l\s+alloc8\s+(\d+)$", s)
        if m:
            allocs[m.group(1)] = int(m.group(2))
            continue
        m = re.match(r"^(%\S+)\s*=l\s+copy\s+(%\S+)$", s)
        if m:
            copies[m.group(1)] = m.group(2)
            continue
        m = re.match(r"^storel\s+(%\S+),\s*(%\S+)$", s)
        if m:
            stores.setdefault(m.group(2), set()).add(m.group(1))
            continue
        m = re.match(r"^(%\S+)\s*=l\s+loadl\s+(%\S+)$", s)
        if m:
            loads[m.group(1)] = m.group(2)
            continue

    m_call = re.search(rf"call \$[^\s(]*{re.escape(callee_substr)}\(([^)]*)\)", body)
    assert m_call, f"call to *{callee_substr} not found"
    raw_args = [a.strip().split()[-1] for a in m_call.group(1).split(",")]
    arg_reg = raw_args[arg_idx]

    # Walk back through copies/loads/stores to find `%obj =l alloc8 <expected_alloc_bytes>`.
    seen = set()
    work = [arg_reg]
    found_raw = None
    while work:
        cur = work.pop()
        if cur in seen:
            continue
        seen.add(cur)
        if cur in allocs:
            found_raw = cur
            break
        if cur in copies:
            work.append(copies[cur])
        if cur in loads:
            slot = loads[cur]
            for v in stores.get(slot, ()):
                work.append(v)
    assert found_raw is not None, f"arg {arg_idx} ({arg_reg}) of {callee_substr} did not trace to `alloc8`"
    assert allocs.get(found_raw) == expected_alloc_bytes, (
        f"{callee_substr} raw {found_raw} alloc size={allocs.get(found_raw)}, expected {expected_alloc_bytes}"
    )
    meta_4_11 = (11 << 48) | (4 << 32) | 1
    assert f"storel {meta_4_11}," not in body, f"unexpected 24B header store on {found_raw}"
    return found_raw

outer_body = fn_body("outer")
assert "alloc8 48" not in outer_body, "outer must emit headerless alloc8 24, not 48"
# P1D-2: mid/sv_mid/bv_mid return concrete Result[Bytes, Int] via leading sret arg 0.
outer_raw = trace_headerless_stack_arg(outer_body, "mid", 2, 24)

vo_body = fn_body("view_outer")
assert "alloc8 48" not in vo_body, "view_outer must emit headerless alloc8 24, not 48"
sv_raw = trace_headerless_stack_arg(vo_body, "sv_mid", 2, 24)
bv_raw = trace_headerless_stack_arg(vo_body, "bv_mid", 2, 24)
assert sv_raw != bv_raw, f"sv_mid and bv_mid must trace to distinct stack buffers (both {sv_raw})"

for name in ("collect_one_push", "collect_one_assign"):
    b = fn_body(name)
    assert "call $pion_alloc_uninit(w 8," in b or "call $pion_box1(" in b, f"{name} must heap-allocate 1-field One"
    assert "alloc8 32" not in b, f"{name} must NOT stack-promote 1-field One"

for name in ("collect_plain_two_push", "collect_plain_two_assign", "collect_plain_two_fixed_assign"):
    b = fn_body(name)
    assert "call $pion_alloc_uninit(w 16," in b or "call $pion_box2" in b, f"{name} must heap-allocate 2-field plain PlainTwo"
    assert "alloc8 16" not in b and "alloc8 40" not in b, f"{name} must NOT stack-promote 2-field plain PlainTwo"

two_b = fn_body("collect_two_flat")
# `let p = Two::{ .. }; xs.push(p)` stores the fields straight into the flat slot (no aggregate
# at all); a stack-promoted headerless `alloc8 16` is also fine, a 24B header store is not.
assert f"storel {(11 << 48) | (4 << 32) | 1}, " not in two_b, "collect_two_flat must not build a headered Two"
assert "call $pion_alloc_uninit(w 16," not in two_b and "call $pion_box2" not in two_b, "collect_two_flat must not heap-allocate Two"

for name in ("shadow_save_into", "shadow_save_is_into"):
    b = fn_body(name)
    assert "call $pion_alloc_uninit(w 16," in b or "call $pion_box2" in b, f"{name} must heap-allocate Two when local `save` shadows top-level fn"
    # `shadow_save_into` has no other 16 B stack aggregates, so `alloc8 16` must not appear;
    # `shadow_save_is_into` may legitimately stack-promote the non-escaping `Option::Some(closure)`
    # wrapper, so the heap-allocation check above guards `Two` there.
    if name == "shadow_save_into":
        assert "alloc8 16" not in b and "alloc8 40" not in b, f"{name} must NOT stack-promote Two when shadowed by local `save`"

print(f"p96 SSA check OK (outer={outer_raw}, sv={sv_raw}, bv={bv_raw}; One=heap, PlainTwo=heap, Two=no heap, shadow_save=heap)")
PYEOF

# 2. Native dev + Native --release
"$PIONC" build -o "$TMP_DIR/p96_dev" "$TMP_DIR/p96_repro.pion"
DEV_OUT=$("$TMP_DIR/p96_dev")
echo "p96 native dev -> $DEV_OUT"
test "$DEV_OUT" = "$WANT"

"$PIONC" build --release -o "$TMP_DIR/p96_rel" "$TMP_DIR/p96_repro.pion"
REL_OUT=$("$TMP_DIR/p96_rel")
echo "p96 native release -> $REL_OUT"
test "$REL_OUT" = "$WANT"

# 3. Wasm32 (dev + --release)
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$TMP_DIR/p96_dev.wasm" "$TMP_DIR/p96_repro.pion"
  WASM_DEV=$(node "$WASM_RT" "$TMP_DIR/p96_dev.wasm")
  echo "p96 wasm32 dev -> $WASM_DEV"
  test "$WASM_DEV" = "$WANT"

  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/p96_rel.wasm" "$TMP_DIR/p96_repro.pion"
  WASM_REL=$(node "$WASM_RT" "$TMP_DIR/p96_rel.wasm")
  echo "p96 wasm32 release -> $WASM_REL"
  test "$WASM_REL" = "$WANT"
fi

# 4. Native ASan/LSan (dev + --release)
if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_DIR/libpionrt_asan.a"; then

  "$PIONC" build --emit-staticlib "$TMP_DIR/libp96_dev.a" "$TMP_DIR/p96_repro.pion"
  "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libp96_dev.a" -Wl,--no-whole-archive "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p96_asan_dev" 2>/dev/null \
    || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libp96_dev.a" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p96_asan_dev"
  ASAN_DEV=$("$TMP_DIR/p96_asan_dev")
  echo "p96 ASan/LSan dev -> $ASAN_DEV"
  test "$ASAN_DEV" = "$WANT"

  "$PIONC" build --release --emit-staticlib "$TMP_DIR/libp96_rel.a" "$TMP_DIR/p96_repro.pion"
  "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libp96_rel.a" -Wl,--no-whole-archive "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p96_asan_rel" 2>/dev/null \
    || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libp96_rel.a" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/p96_asan_rel"
  ASAN_REL=$("$TMP_DIR/p96_asan_rel")
  echo "p96 ASan/LSan release -> $ASAN_REL"
  test "$ASAN_REL" = "$WANT"
else
  echo "NOTE: cc -fsanitize=address unavailable; skipping p96 ASan check"
fi

echo "PASS: p96_pod_stack_rc_soundness (POD+View 24B immortal header, 1-field One=heap, 2-field Two=no heap, shadow_save=heap, Native+ASan+Wasm32+SSA)"

# --- Case 5: Cross-package same-name static methods (`Reader::pick` vs `Keeper::pick`) in BOTH call orders ---
# Note: non-inlinable loops ensure calls stay distinct in `--release` SSA so exact arg origins are verified.
mkdir -p "$TMP_DIR/c5/dep/src" "$TMP_DIR/c5/app1/src" "$TMP_DIR/c5/app2/src"
cat <<'P5' > "$TMP_DIR/c5/dep/pion.toml"
[package]
name = "dep_views"
version = "0.1.0"
P5
cat <<'P5' > "$TMP_DIR/c5/dep/src/lib.pion"
pub struct Reader { pub tag : Int }
pub struct Keeper { pub tag : Int }

pub fn Reader::pick(v : StrView) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  acc + v.length()
}

pub fn Keeper::pick(v : StrView) -> StrView {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  if acc < 0 {
    return "".as_view()
  }
  v
}
P5
for ORD in 1 2; do
  cat <<'P5' > "$TMP_DIR/c5/app${ORD}/pion.toml"
[package]
name = "app_c5"
version = "0.1.0"

[dependencies]
dep_views = { path = "../dep" }
P5
done
cat <<'P5' > "$TMP_DIR/c5/app1/src/main.pion"
import "dep_views"

struct LocalReader { tag : Int }
struct LocalKeeper { tag : Int }

fn LocalReader::pick(v : StrView) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  acc + v.length()
}

fn LocalKeeper::pick(v : StrView) -> StrView {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  if acc < 0 {
    return "".as_view()
  }
  v
}

fn keep_view(s : String) -> StrView {
  let _ = LocalReader::pick(s.as_view())
  let _ = LocalKeeper::pick(s.as_view())
  let _ = dep_views::Reader::pick(s.as_view())
  dep_views::Keeper::pick(s.as_view())
}

fn clobber(x : Int) -> Int {
  let a = x * 7 + 3
  let b = a * 11 + 5
  a + b
}

pub fn main(w : World) -> Int {
  let s = "hello-keeper-" + "123"
  let v = keep_view(s)
  let _ = clobber(42)
  io_println(w, "c5_1=" + v.to_string())
  0
}
P5
cat <<'P5' > "$TMP_DIR/c5/app2/src/main.pion"
import "dep_views"

struct LocalReader { tag : Int }
struct LocalKeeper { tag : Int }

fn LocalReader::pick(v : StrView) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  acc + v.length()
}

fn LocalKeeper::pick(v : StrView) -> StrView {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  if acc < 0 {
    return "".as_view()
  }
  v
}

fn keep_view(s : String) -> StrView {
  let _ = LocalKeeper::pick(s.as_view())
  let _ = LocalReader::pick(s.as_view())
  let v = dep_views::Keeper::pick(s.as_view())
  let _ = dep_views::Reader::pick(s.as_view())
  v
}

fn clobber(x : Int) -> Int {
  let a = x * 7 + 3
  let b = a * 11 + 5
  a + b
}

pub fn main(w : World) -> Int {
  let s = "hello-keeper-" + "123"
  let v = keep_view(s)
  let _ = clobber(42)
  io_println(w, "c5_2=" + v.to_string())
  0
}
P5
for ORD in 1 2; do
  CAS_C5="$TMP_DIR/cas_c5_${ORD}"
  mkdir -p "$CAS_C5"
  PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$CAS_C5" "$PIONC" build --release -o "$TMP_DIR/c5_${ORD}_rel" "$TMP_DIR/c5/app${ORD}"
  OUT_C5=$("$TMP_DIR/c5_${ORD}_rel")
  echo "p96 Case 5 order ${ORD} native rel -> $OUT_C5"
  test "$OUT_C5" = "c5_${ORD}=hello-keeper-123"
  C5_SSA=$(grep -l "fn_keep_view(" "$CAS_C5"/ssa/*.ssa | head -n 1)
  test -n "$C5_SSA"
  python3 -S - "$C5_SSA" <<'PY5'
import sys, re
def box3_struct(st):
    m = re.match(r"^(%\S+)\s*=l\s+call\s+\$pion_box3(?:\(w (\d+)|_m([0-9a-f]{4})\(|_r\([^)]*, w (\d+)\)$)", st)
    return m if m and (int(m.group(2) or m.group(4)) if (m.group(2) or m.group(4)) else int(m.group(3), 16)) % 16 == 4 else None
ssa = open(sys.argv[1]).read()
m = re.search(r"function [^\n]*fn_keep_view\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert m, "keep_view not found in SSA"
body = m.group(1)

def trace_origin(fn_body, callee_substr, arg_idx):
    alloc_heap, alloc_stack, add24, stores, loads, copies = set(), set(), {}, {}, {}, {}
    for line in fn_body.splitlines():
        st = line.strip()
        mh = re.match(r"^(%\S+)\s*=l\s+call\s+\$pion_alloc_uninit\(w 24, w (?:4|4100),", st) or \
            box3_struct(st)
        if mh: alloc_heap.add(mh.group(1)); continue
        ms8 = re.match(r"^(%\S+)\s*=l\s+alloc8\s+(?:24|48)$", st)
        if ms8: alloc_stack.add(ms8.group(1)); continue
        ma = re.match(r"^(%\S+)\s*=l\s+add\s+(%\S+),\s*24$", st)
        if ma: add24[ma.group(1)] = ma.group(2); continue
        mc = re.match(r"^(%\S+)\s*=l\s+copy\s+(%\S+)$", st)
        if mc: copies[mc.group(1)] = mc.group(2); continue
        ms = re.match(r"^storel\s+(%\S+),\s*(%\S+)$", st)
        if ms: stores.setdefault(ms.group(2), set()).add(ms.group(1)); continue
        ml = re.match(r"^(%\S+)\s*=l\s+loadl\s+(%\S+)$", st)
        if ml: loads[ml.group(1)] = ml.group(2); continue
    mc = re.search(rf"call \$[^\s(]*{re.escape(callee_substr)}\(([^)]*)\)", fn_body)
    assert mc, f"call *{callee_substr} not found in:\n" + fn_body
    arg_reg = [a.strip().split()[-1] for a in mc.group(1).split(",")][arg_idx]
    seen, work = set(), [arg_reg]
    while work:
        cur = work.pop()
        if cur in seen: continue
        seen.add(cur)
        if cur in alloc_heap: return "heap"
        if cur in add24 or cur in alloc_stack: return "stack"
        if cur in copies: work.append(copies[cur])
        if cur in loads:
            for v in stores.get(loads[cur], ()): work.append(v)
    return "unknown"

# Same-package disambiguation: LocalReader::pick=stack, LocalKeeper::pick=heap in both orders.
# Keeper::pick returns StrView through %__sret (arg 0), so its StrView parameter is arg 1.
assert trace_origin(body, "LocalKeeper__pick", 1) == "heap", "LocalKeeper::pick v arg MUST trace to heap:\n" + body
assert trace_origin(body, "LocalReader__pick", 0) == "stack", "LocalReader::pick arg0 should trace to stack:\n" + body
# Cross-package `.pionstub` `#feff`: escaping Keeper::pick stays heap, non-escaping Reader::pick promotes to stack.
assert trace_origin(body, "_m_Keeper__pick", 1) == "heap", "dep Keeper::pick v arg MUST trace to heap:\n" + body
assert trace_origin(body, "_m_Reader__pick", 0) == "stack", "dep Reader::pick arg0 should trace to stack via .pionstub #feff:\n" + body
PY5
  if command -v node >/dev/null 2>&1; then
    PION_CACHE_DIR="$CAS_C5" "$PIONC" build --release --target wasm32 -o "$TMP_DIR/c5_${ORD}.wasm" "$TMP_DIR/c5/app${ORD}"
    WASM_C5=$(node "$WASM_RT" "$TMP_DIR/c5_${ORD}.wasm")
    test "$WASM_C5" = "c5_${ORD}=hello-keeper-123"
  fi
done
echo "p96 Case 5 OK (same-pkg & cross-pkg Reader=stack / Keeper=heap verified in both orders)"

# --- Case 6: Cross-package dependency alias collision (`app` `x -> safe_helper`, `bridge` `x -> keep_helper`) ---
# Verified on BOTH cold build (real source bodies in memory) AND hot CAS rebuild (bridge loaded from `.pionstub` `{ panic() }`).
mkdir -p "$TMP_DIR/c6/safe_helper/src" "$TMP_DIR/c6/keep_helper/src" "$TMP_DIR/c6/bridge/src" "$TMP_DIR/c6/app/src"
cat <<'P6' > "$TMP_DIR/c6/safe_helper/pion.toml"
[package]
name = "safe_helper"
version = "0.1.0"
P6
cat <<'P6' > "$TMP_DIR/c6/safe_helper/src/lib.pion"
pub fn inspect(v : StrView) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  acc + v.length()
}
P6
cat <<'P6' > "$TMP_DIR/c6/keep_helper/pion.toml"
[package]
name = "keep_helper"
version = "0.1.0"
P6
cat <<'P6' > "$TMP_DIR/c6/keep_helper/src/lib.pion"
pub fn inspect(v : StrView) -> StrView {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  if acc < 0 {
    return "".as_view()
  }
  v
}
P6
cat <<'P6' > "$TMP_DIR/c6/bridge/pion.toml"
[package]
name = "bridge"
version = "0.1.0"

[dependencies]
x = { package = "keep_helper", path = "../keep_helper" }
P6
cat <<'P6' > "$TMP_DIR/c6/bridge/src/lib.pion"
import "x"

pub fn forward(v : StrView) -> StrView {
  x::inspect(v)
}
P6
cat <<'P6' > "$TMP_DIR/c6/app/pion.toml"
[package]
name = "app_c6"
version = "0.1.0"

[dependencies]
x = { package = "safe_helper", path = "../safe_helper" }
bridge = { path = "../bridge" }
P6
cat <<'P6' > "$TMP_DIR/c6/app/src/main.pion"
import "x"
import "bridge"

fn run_fwd(s : String) -> StrView {
  let _ = x::inspect(s.as_view())
  bridge::forward(s.as_view())
}

fn clobber(n : Int) -> Int {
  let a = n * 13 + 7
  let b = a * 17 + 9
  a + b
}

pub fn main(w : World) -> Int {
  let s = "alias-bridge-" + "999"
  let v = run_fwd(s)
  let _ = clobber(77)
  io_println(w, "c6=" + v.to_string())
  0
}
P6
check_c6_ssa() {
  _ssa_file="$1"
  _label="$2"
  _want_safe="$3"
  python3 -S - "$_ssa_file" "$_label" "$_want_safe" <<'PY6'
import sys, re
def box3_struct(st):
    m = re.match(r"^(%\S+)\s*=l\s+call\s+\$pion_box3(?:\(w (\d+)|_m([0-9a-f]{4})\(|_r\([^)]*, w (\d+)\)$)", st)
    return m if m and (int(m.group(2) or m.group(4)) if (m.group(2) or m.group(4)) else int(m.group(3), 16)) % 16 == 4 else None
ssa = open(sys.argv[1]).read()
lbl = sys.argv[2]
want_safe = sys.argv[3]
m = re.search(r"function [^\n]*fn_run_fwd\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert m, f"[{lbl}] run_fwd not found in SSA"
body = m.group(1)
alloc_heap, alloc_stack, add24, stores, loads, copies = set(), set(), {}, {}, {}, {}
for line in body.splitlines():
    st = line.strip()
    mh = re.match(r"^(%\S+)\s*=l\s+call\s+\$pion_alloc_uninit\(w 24, w (?:4|4100),", st) or \
        box3_struct(st)
    if mh: alloc_heap.add(mh.group(1)); continue
    ms8 = re.match(r"^(%\S+)\s*=l\s+alloc8\s+(?:24|48)$", st)
    if ms8: alloc_stack.add(ms8.group(1)); continue
    ma = re.match(r"^(%\S+)\s*=l\s+add\s+(%\S+),\s*24$", st)
    if ma: add24[ma.group(1)] = ma.group(2); continue
    mc = re.match(r"^(%\S+)\s*=l\s+copy\s+(%\S+)$", st)
    if mc: copies[mc.group(1)] = mc.group(2); continue
    ms = re.match(r"^storel\s+(%\S+),\s*(%\S+)$", st)
    if ms: stores.setdefault(ms.group(2), set()).add(ms.group(1)); continue
    ml = re.match(r"^(%\S+)\s*=l\s+loadl\s+(%\S+)$", st)
    if ml: loads[ml.group(1)] = ml.group(2); continue
def trace(callee_sub, arg_idx=0):
    mc = re.search(rf"call \$[^\s(]*{re.escape(callee_sub)}\(([^)]*)\)", body)
    assert mc, f"[{lbl}] call *{callee_sub} not found in:\n" + body
    arg_reg = [a.strip().split()[-1] for a in mc.group(1).split(",")][arg_idx]
    seen, work = set(), [arg_reg]
    while work:
        cur = work.pop()
        if cur in seen: continue
        seen.add(cur)
        if cur in alloc_heap: return "heap"
        if cur in add24 or cur in alloc_stack: return "stack"
        if cur in copies: work.append(copies[cur])
        if cur in loads:
            for v in stores.get(loads[cur], ()): work.append(v)
    return "unknown"
# bridge::forward returns StrView through %__sret (arg 0), so its StrView parameter is arg 1.
fwd_orig = trace("fn_forward", 1)
safe_orig = trace("fn_inspect")
assert fwd_orig == "heap", f"[{lbl}] bridge::forward v arg MUST trace to heap, got {fwd_orig}:\n" + body
assert safe_orig == want_safe, f"[{lbl}] safe x::inspect arg0 expected {want_safe}, got {safe_orig}:\n" + body
PY6
}
CAS_C6="$TMP_DIR/cas_c6"
mkdir -p "$CAS_C6"
# Cold CAS build (cross-pkg `.pionstub` `#feff` promotes safe_helper::inspect to stack while bridge::forward stays heap)
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$CAS_C6" "$PIONC" build --release -o "$TMP_DIR/c6_cold" "$TMP_DIR/c6/app"
OUT_C6_COLD=$("$TMP_DIR/c6_cold")
echo "p96 Case 6 cold CAS -> $OUT_C6_COLD"
test "$OUT_C6_COLD" = "c6=alias-bridge-999"
C6_COLD_SSA=$(ls -t $(grep -l "fn_run_fwd(" "$CAS_C6"/ssa/*.ssa) | head -n 1)
check_c6_ssa "$C6_COLD_SSA" "cold-source" "stack"
# Verify both bridge's and safe_helper's `.pionstub` files exist with `{ panic() }` placeholders
BRIDGE_STUB=$(grep -l "pub fn forward(v : StrView)" "$CAS_C6"/sig/*.pionstub | head -n 1)
test -n "$BRIDGE_STUB"
grep -q "panic()" "$BRIDGE_STUB"
SAFE_STUB=$(grep -l "pub fn inspect(v : StrView) -> Int" "$CAS_C6"/sig/*.pionstub | head -n 1)
test -n "$SAFE_STUB"
grep -q "panic()" "$SAFE_STUB"
grep -q "^// @pion-feff inspect|" "$SAFE_STUB"
# Hot CAS rebuild (app re-emits against cached `.pionstub`s: matches cold CAS byte-for-byte!)
printf '// hot rebuild\n' >> "$TMP_DIR/c6/app/src/main.pion"
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$CAS_C6" "$PIONC" build --release -o "$TMP_DIR/c6_hot" "$TMP_DIR/c6/app"
OUT_C6_HOT=$("$TMP_DIR/c6_hot")
echo "p96 Case 6 hot CAS -> $OUT_C6_HOT"
test "$OUT_C6_HOT" = "c6=alias-bridge-999"
C6_HOT_SSA=$(ls -t $(grep -l "fn_run_fwd(" "$CAS_C6"/ssa/*.ssa) | head -n 1)
test "$C6_HOT_SSA" != "$C6_COLD_SSA"
check_c6_ssa "$C6_HOT_SSA" "hot-stub" "stack"
cmp -s "$C6_COLD_SSA" "$C6_HOT_SSA" || { echo "FAIL: Case 6 cold SSA != hot SSA"; exit 1; }
if command -v node >/dev/null 2>&1; then
  PION_CACHE_DIR="$CAS_C6" "$PIONC" build --release --target wasm32 -o "$TMP_DIR/c6.wasm" "$TMP_DIR/c6/app"
  WASM_C6=$(node "$WASM_RT" "$TMP_DIR/c6.wasm")
  test "$WASM_C6" = "c6=alias-bridge-999"
fi
echo "p96 Case 6 OK (cold & hot CAS .pionstub #feff safe=stack/bridge=heap + identical SSA verified)"

# --- Case 7: Enum variant constructor vs same-name static method, local enum == import alias, AND Option/Result == import alias ---
mkdir -p "$TMP_DIR/c7/dep/src" "$TMP_DIR/c7/shadow_dep/src" "$TMP_DIR/c7/opt_shadow/src" "$TMP_DIR/c7/res_shadow/src" "$TMP_DIR/c7/app/src"
cat <<'P7' > "$TMP_DIR/c7/dep/pion.toml"
[package]
name = "dep_ev"
version = "0.1.0"
P7
cat <<'P7' > "$TMP_DIR/c7/dep/src/lib.pion"
pub struct Pod2 {
  pub a : Int
  pub b : Int
}

pub enum Ev {
  WrapV(StrView)
  WrapP(Pod2)
}

pub fn Ev::WrapV(v : StrView) -> Int {
  v.length()
}

pub fn Ev::WrapP(p : Pod2) -> Int {
  p.a + p.b
}

pub fn Ev::peek_v(v : StrView) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  acc + v.length()
}

pub fn Ev::peek_p(p : Pod2) -> Int {
  let mut acc = p.a + p.b
  let mut i = 0
  while i < 2 {
    acc = acc + i
    i += 1
  }
  acc
}
P7
cat <<'P7' > "$TMP_DIR/c7/shadow_dep/pion.toml"
[package]
name = "shadow_dep"
version = "0.1.0"

[dependencies]
dep_ev = { path = "../dep" }
P7
cat <<'P7' > "$TMP_DIR/c7/shadow_dep/src/lib.pion"
import "dep_ev"

// Same-name read-only functions exported under alias `LocalEv` in app,
// taking the EXACT SAME `StrView` and 2-field POD `dep_ev::Pod2` types!
pub fn WrapV(v : StrView) -> Int {
  v.length()
}
pub fn WrapP(p : dep_ev::Pod2) -> Int {
  p.a + p.b
}
P7
cat <<'P7' > "$TMP_DIR/c7/opt_shadow/pion.toml"
[package]
name = "opt_shadow"
version = "0.1.0"
P7
cat <<'P7' > "$TMP_DIR/c7/opt_shadow/src/lib.pion"
// Read-only `Some(v : StrView)` exported under alias `Option` in app!
pub fn Some(v : StrView) -> Int {
  v.length()
}
P7
cat <<'P7' > "$TMP_DIR/c7/res_shadow/pion.toml"
[package]
name = "res_shadow"
version = "0.1.0"

[dependencies]
dep_ev = { path = "../dep" }
P7
cat <<'P7' > "$TMP_DIR/c7/res_shadow/src/lib.pion"
import "dep_ev"

// Read-only `Ok(p : dep_ev::Pod2)` exported under alias `Result` in app!
pub fn Ok(p : dep_ev::Pod2) -> Int {
  p.a + p.b
}
P7
cat <<'P7' > "$TMP_DIR/c7/app/pion.toml"
[package]
name = "app_c7"
version = "0.1.0"

[dependencies]
dep_ev = { path = "../dep" }
LocalEv = { package = "shadow_dep", path = "../shadow_dep" }
Option = { package = "opt_shadow", path = "../opt_shadow" }
Result = { package = "res_shadow", path = "../res_shadow" }
P7
cat <<'P7' > "$TMP_DIR/c7/app/src/main.pion"
import "dep_ev"
import "LocalEv"
import "Option"
import "Result"

// Local enum name `LocalEv` intentionally collides with import alias `LocalEv` (`shadow_dep`),
// AND defines read-only static methods `LocalEv::WrapV` / `LocalEv::WrapP` on the exact same
// `StrView` / `dep_ev::Pod2` payload types.
// Builtin `Option` / `Result` also collide with import aliases `Option` / `Result`.
// Enum variant constructor MUST win over both import alias and static method!
enum LocalEv {
  WrapV(StrView)
  WrapP(dep_ev::Pod2)
}

fn LocalEv::WrapV(v : StrView) -> Int {
  v.length()
}

fn LocalEv::WrapP(p : dep_ev::Pod2) -> Int {
  p.a + p.b
}

fn LocalEv::peek_v(v : StrView) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < v.length() {
    acc = acc + v.code_unit_at(i).to_int()
    i += 1
  }
  acc + v.length()
}

fn LocalEv::peek_p(p : dep_ev::Pod2) -> Int {
  let mut acc = p.a + p.b
  let mut i = 0
  while i < 2 {
    acc = acc + i
    i += 1
  }
  acc
}

// Same-package read-only free functions shadowing unqualified builtin `Some` / `Ok` / `Err`.
// Builtin variant constructors MUST win over free functions (`types.pion:11296` / `qbe.pion:37206`).
fn Some(v : StrView) -> Int {
  v.length()
}

fn Ok(p : dep_ev::Pod2) -> Int {
  p.a + p.b
}

fn Err(p : dep_ev::Pod2) -> Int {
  p.a + p.b
}

pub fn check_ext_peek_p(k : Int) -> Int {
  let p = dep_ev::Pod2::{ a: k, b: k * 10 }
  dep_ev::Ev::peek_p(p)
}

pub fn check_local_peek_v(s : String) -> Int {
  LocalEv::peek_v(s.as_view())
}

pub fn check_local_peek_p(k : Int) -> Int {
  let p = dep_ev::Pod2::{ a: k, b: k * 10 }
  LocalEv::peek_p(p)
}

pub fn make_local_v(s : String) -> LocalEv {
  let v = s.as_view()
  LocalEv::WrapV(v)
}

pub fn make_local_p(k : Int) -> LocalEv {
  let p = dep_ev::Pod2::{ a: k, b: k * 10 }
  LocalEv::WrapP(p)
}

pub fn make_ext_v(s : String) -> dep_ev::Ev {
  let _ = dep_ev::Ev::peek_v(s.as_view())
  let v = s.as_view()
  dep_ev::Ev::WrapV(v)
}

pub fn make_ext_p(k : Int) -> dep_ev::Ev {
  let p = dep_ev::Pod2::{ a: k, b: k * 10 }
  dep_ev::Ev::WrapP(p)
}

pub fn make_opt_v(s : String) -> Option[StrView] {
  let v = s.as_view()
  Option::Some(v)
}

pub fn make_res_p(k : Int) -> Result[dep_ev::Pod2, Int] {
  let p = dep_ev::Pod2::{ a: k, b: k * 10 }
  Result::Ok(p)
}

pub fn make_unqual_some_v(s : String) -> Option[StrView] {
  let v = s.as_view()
  Some(v)
}

pub fn make_unqual_ok_p(k : Int) -> Result[dep_ev::Pod2, dep_ev::Pod2] {
  let p = dep_ev::Pod2::{ a: k, b: k * 10 }
  Ok(p)
}

pub fn make_unqual_err_p(k : Int) -> Result[Int, dep_ev::Pod2] {
  let p = dep_ev::Pod2::{ a: k, b: k * 10 }
  Err(p)
}

fn clobber(x : Int) -> Int {
  let a = x * 5 + 1
  let b = a * 9 + 2
  a + b
}

pub fn main(w : World) -> Int {
  let s = "enum-var-" + "ok"
  let pk = check_ext_peek_p(2)
  let _ = check_local_peek_v(s)
  let _ = check_local_peek_p(2)
  let lv = make_local_v(s)
  let lp = make_local_p(3)
  let ev = make_ext_v(s)
  let ep = make_ext_p(4)
  let ov = make_opt_v(s)
  let rp = make_res_p(5)
  let us = make_unqual_some_v(s)
  let uo = make_unqual_ok_p(6)
  let ue = make_unqual_err_p(7)
  let _ = clobber(1234)
  let r1 = match lv { LocalEv::WrapV(v) => v.to_string(); _ => "bad" }
  let r2 = match lp { LocalEv::WrapP(p) => p.a * 100 + p.b; _ => -1 }
  let r3 = match ev { dep_ev::Ev::WrapV(v) => v.to_string(); _ => "bad" }
  let r4 = match ep { dep_ev::Ev::WrapP(p) => p.a * 100 + p.b; _ => -1 }
  let r5 = match ov { Some(v) => v.to_string(); None => "bad" }
  let r6 = match rp { Ok(p) => p.a * 100 + p.b; Err(_) => -1 }
  let r7 = match us { Some(v) => v.to_string(); None => "bad" }
  let r8 = match uo { Ok(p) => p.a * 100 + p.b; Err(_) => -1 }
  let r9 = match ue { Err(p) => p.a * 100 + p.b; Ok(_) => -1 }
  io_println(
    w,
    "c7=" +
    r1 +
    ":" +
    r2.to_string() +
    ":" +
    r3 +
    ":" +
    r4.to_string() +
    ":" +
    r5 +
    ":" +
    r6.to_string() +
    ":" +
    r7 +
    ":" +
    r8.to_string() +
    ":" +
    r9.to_string() +
    ":" +
    pk.to_string(),
  )
  0
}
P7
CAS_C7="$TMP_DIR/cas_c7"
mkdir -p "$CAS_C7"
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$CAS_C7" "$PIONC" build --release -o "$TMP_DIR/c7_rel" "$TMP_DIR/c7/app"
OUT_C7=$("$TMP_DIR/c7_rel")
echo "p96 Case 7 native rel -> $OUT_C7"
test "$OUT_C7" = "c7=enum-var-ok:330:enum-var-ok:440:enum-var-ok:550:enum-var-ok:660:770:23"
C7_SSA=$(grep -l "fn_make_local_v(" "$CAS_C7"/ssa/*.ssa | head -n 1)
python3 -S - "$C7_SSA" <<'PY7'
import sys, re
ssa = open(sys.argv[1]).read()
def fn_b(name):
    m = re.search(rf"function [^\n]*fn_{name}\([^\n]*\)\s*\{{(.*?)\n\}}", ssa, re.S)
    assert m, f"{name} not found"
    return m.group(1)

def trace_enum_payload_and_peek(body, peek_sub):
    alloc_heap24, alloc_heap16, alloc_enum, alloc_stack = set(), set(), set(), set()
    box_enum_payload = []
    add24, add8, stores, loads, copies = {}, {}, {}, {}, {}
    ret_regs = []
    for line in body.splitlines():
        st = line.strip()
        m24 = re.match(r"^(%\S+)\s*=l\s+call\s+\$pion_alloc_uninit\(w 24, w (?:4|4100),", st)
        if m24: alloc_heap24.add(m24.group(1)); continue
        m16 = re.match(r"^(%\S+)\s*=l\s+call\s+\$pion_alloc_uninit\(w 16, w (?:4|4100),", st)
        if m16: alloc_heap16.add(m16.group(1)); continue
        me = re.match(r"^(%\S+)\s*=l\s+call\s+\$pion_alloc(?:_uninit)?\(w \d+, w (?:5|4101),", st)
        if me: alloc_enum.add(me.group(1)); continue
        # Compact constructor `$pion_box<n>(w tag | drop << 4 | retains << 9, l slot0, ...)`,
        # its constant-meta entry `$pion_box<n>_m<hex>(l slot0, ...)` or its meta-last
        # entry `$pion_box<n>_r(l slot0, ..., w meta)`.
        mb = re.match(r"^(%\S+)\s*=l\s+call\s+\$pion_box(\d)(?:\(w (\d+)((?:, l \S+?)*)|_m([0-9a-f]{4})\((l \S+?(?:, l \S+?)*)|_r\((l \S+?(?:, l \S+?)*), w (\d+))\)$", st)
        if mb:
            n = int(mb.group(2))
            if mb.group(3):
                tag, arg_s = int(mb.group(3)) % 16, mb.group(4)
            elif mb.group(5):
                tag, arg_s = int(mb.group(5), 16) % 16, mb.group(6)
            else:
                tag, arg_s = int(mb.group(8)) % 16, mb.group(7)
            args = [a.split()[-1] for a in arg_s.split(",") if a.strip()]
            if tag == 4 and n == 3: alloc_heap24.add(mb.group(1))
            if tag == 4 and n == 2: alloc_heap16.add(mb.group(1))
            if tag == 5 and len(args) > 1: box_enum_payload.append(args[1])
            continue
        ms8 = re.match(r"^(%\S+)\s*=l\s+alloc8\s+(?:16|24|40|48)$", st)
        if ms8: alloc_stack.add(ms8.group(1)); continue
        ma = re.match(r"^(%\S+)\s*=l\s+add\s+(%\S+),\s*24$", st)
        if ma: add24[ma.group(1)] = ma.group(2); continue
        m8 = re.match(r"^(%\S+)\s*=l\s+add\s+(%\S+),\s*8$", st)
        if m8: add8[m8.group(1)] = m8.group(2); continue
        mc = re.match(r"^(%\S+)\s*=l\s+copy\s+(%\S+)$", st)
        if mc: copies[mc.group(1)] = mc.group(2); continue
        ms = re.match(r"^storel\s+(%\S+),\s*(%\S+)$", st)
        if ms: stores.setdefault(ms.group(2), set()).add(ms.group(1)); continue
        ml = re.match(r"^(%\S+)\s*=l\s+loadl\s+(%\S+)$", st)
        if ml: loads[ml.group(1)] = ml.group(2); continue
        mr = re.match(r"^ret\s+(%\S+)$", st)
        if mr: ret_regs.append(mr.group(1)); continue

    def origin(reg):
        seen, work = set(), [reg]
        while work:
            cur = work.pop()
            if cur in seen: continue
            seen.add(cur)
            if cur in alloc_heap24: return "heap24"
            if cur in alloc_heap16: return "heap16"
            if cur in add24 or cur in alloc_stack: return "stack"
            if cur in copies: work.append(copies[cur])
            if cur in loads:
                for v in stores.get(loads[cur], ()): work.append(v)
        return "unknown"

    # Trace payload stored at `enum_obj + 8` (or `%__sret + 8` for P1D-2 sret Result)
    enum_payload_orig = "unknown"
    for dst_ptr, base_reg in add8.items():
        if base_reg in alloc_enum or base_reg == "%__sret":
            for stored_val in stores.get(dst_ptr, ()):
                o = origin(stored_val)
                if o != "unknown":
                    enum_payload_orig = o
    for stored_val in box_enum_payload:
        o = origin(stored_val)
        if o != "unknown":
            enum_payload_orig = o
    # Trace direct return value (for null-niche Option[StrView])
    ret_orig = "unknown"
    for rr in ret_regs:
        o = origin(rr)
        if o != "unknown":
            ret_orig = o
    # Trace arg0 passed to peek_v / peek_p (if present)
    peek_orig = None
    if peek_sub:
        mc = re.search(rf"call \$[^\s(]*{re.escape(peek_sub)}\(([^)]*)\)", body)
        assert mc, f"call *{peek_sub} not found in:\n" + body
        peek_orig = origin([a.strip().split()[-1] for a in mc.group(1).split(",")][0])
    return enum_payload_orig, ret_orig, peek_orig

b_lv = fn_b("make_local_v")
po_lv, _, _ = trace_enum_payload_and_peek(b_lv, None)
assert po_lv == "heap24", f"make_local_v enum payload MUST trace to heap24, got {po_lv}:\n" + b_lv

b_ev = fn_b("make_ext_v")
po_ev, _, pko_ev = trace_enum_payload_and_peek(b_ev, "peek_v")
assert po_ev == "heap24", f"make_ext_v enum payload MUST trace to heap24, got {po_ev}:\n" + b_ev
assert pko_ev == "stack", f"make_ext_v dep_ev::Ev::peek_v arg0 should trace to stack via .pionstub #feff, got {pko_ev}:\n" + b_ev

for fn in ("make_local_p", "make_ext_p", "make_res_p", "make_unqual_ok_p", "make_unqual_err_p"):
    b = fn_b(fn)
    po, _, _ = trace_enum_payload_and_peek(b, None)
    assert po == "heap16", f"{fn} enum payload MUST trace to heap16, got {po}:\n" + b
    assert "alloc8 40" not in b, f"{fn} must NOT stack-promote POD passed to enum variant:\n" + b

# Null-niche Option[StrView] returns the StrView pointer directly -> trace `ret %r` to heap24
for fn in ("make_opt_v", "make_unqual_some_v"):
    b = fn_b(fn)
    _, ro, _ = trace_enum_payload_and_peek(b, None)
    assert ro == "heap24", f"{fn} null-niche Option::Some ret MUST trace to heap24, got {ro}:\n" + b

# Positive same-package View & POD borrow checks (LocalEv::peek_v / LocalEv::peek_p)
b_lpv = fn_b("check_local_peek_v")
_, _, lpv_orig = trace_enum_payload_and_peek(b_lpv, "peek_v")
assert lpv_orig == "stack", f"check_local_peek_v LocalEv::peek_v arg0 should trace to stack, got {lpv_orig}:\n" + b_lpv

b_lpp = fn_b("check_local_peek_p")
_, _, lpp_orig = trace_enum_payload_and_peek(b_lpp, "peek_p")
assert lpp_orig == "stack", f"check_local_peek_p LocalEv::peek_p arg0 should trace to stack, got {lpp_orig}:\n" + b_lpp

# Cross-package non-escaping dep_ev::Ev::peek_p promotes to stack via `.pionstub` `#feff`
b_pk = fn_b("check_ext_peek_p")
_, _, pk_orig = trace_enum_payload_and_peek(b_pk, "peek_p")
assert pk_orig == "stack", f"check_ext_peek_p dep_ev::Ev::peek_p arg0 should trace to stack via .pionstub #feff, got {pk_orig}:\n" + b_pk
PY7
if command -v node >/dev/null 2>&1; then
  PION_CACHE_DIR="$CAS_C7" "$PIONC" build --release --target wasm32 -o "$TMP_DIR/c7.wasm" "$TMP_DIR/c7/app"
  WASM_C7=$(node "$WASM_RT" "$TMP_DIR/c7.wasm")
  test "$WASM_C7" = "c7=enum-var-ok:330:enum-var-ok:440:enum-var-ok:550:enum-var-ok:660:770:23"
fi
echo "p96 Case 7 OK (enum variant & qualified/unqualified Option/Result beat aliases/free-fns; exact payload/ret verified)"

# --- Case 8: P1C stack-allocated TEnum (mut-switch nested in LSIf P0 ASan/LSan, RC extract, Wasm32 Wide4) ---
mkdir -p "$TMP_DIR/c8/src"
cat <<'P8' > "$TMP_DIR/c8/pion.toml"
[package]
name = "p96_c8"
version = "0.1.0"
P8
cat <<'P8' > "$TMP_DIR/c8/src/main.pion"
enum Op8 {
  Empty
  Add(Int)
  Mix(Int, Int)
  Scale(Int)
  Flag(Bool)
  Wide4(Int, Int, Int, Int)
}

enum Msg8 {
  NoMsg
  Text(String)
  Pair(String, Int)
}

fn eval_op8(op : Op8, seed : Int) -> Int {
  match op {
    Empty => seed + 1
    Add(v) => v + seed + 3
    Mix(u, v) => (u ^ v) + seed + 5
    Scale(s) => s * 3 + seed + 7
    Flag(b) => if b { seed + 11 } else { seed - 11 }
    Wide4(a, b, c, d) => a + b + c + d + seed
  }
}

fn extract_msg8(m : Msg8) -> String {
  match m {
    NoMsg => ""
    Text(s) => s
    Pair(s, _) => s
  }
}

fn run_p0_mut_switch(c1 : Bool, code_in : Int) -> Int {
  let mut code = code_in
  let op = if c1 {
    let x = code + 1
    Add(x)
  } else {
    match code {
      0 => Add(10)
      1 => Mix(20, 30)
      2 => Scale(40)
      3 => Add(50)
      _ => Empty
    }
  }
  code = code + 1
  eval_op8(op, code)
}

pub fn main(w : World) -> Unit {
  let mut acc = 0
  let mut i = 0
  while i < 2000 {
    let c1 = (i & 7) == 0
    acc = (acc + run_p0_mut_switch(c1, i % 5)) & 0x3fffffff
    let wop = Wide4(i & 7, (i + 1) & 7, (i + 2) & 7, (i + 3) & 7)
    acc = (acc + eval_op8(wop, 1)) & 0x3fffffff
    let fop = if (i & 1) == 0 { Flag((i & 2) == 0) } else { Empty }
    acc = (acc + eval_op8(fop, 2)) & 0x3fffffff
    i = i + 1
  }
  let mut rc_len = 0
  let mut j = 0
  while j < 200 {
    let m = Text("p96-c8-" + j.to_string())
    rc_len = rc_len + extract_msg8(m).length()
    j = j + 1
  }
  io_println(w, "c8=" + acc.to_string() + ":" + rc_len.to_string())
}
P8
CAS_C8="$TMP_DIR/cas_c8"
PION_CACHE_DIR="$CAS_C8" "$PIONC" build --release -o "$TMP_DIR/c8_rel" "$TMP_DIR/c8"
OUT_C8=$("$TMP_DIR/c8_rel")
echo "p96 Case 8 native rel -> $OUT_C8"
test "$OUT_C8" = "c8=115650:1890"
if [ -f "$TMP_DIR/libpionrt_asan.a" ]; then
  PION_CACHE_DIR="$CAS_C8" "$PIONC" build --release --emit-staticlib "$TMP_DIR/libc8_rel.a" "$TMP_DIR/c8"
  "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libc8_rel.a" -Wl,--no-whole-archive "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c8_asan" 2>/dev/null \
    || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libc8_rel.a" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c8_asan"
  ASAN_C8=$("$TMP_DIR/c8_asan")
  echo "p96 Case 8 ASan/LSan rel -> $ASAN_C8"
  test "$ASAN_C8" = "$OUT_C8"
fi
if command -v node >/dev/null 2>&1; then
  PION_CACHE_DIR="$CAS_C8" "$PIONC" build --release --target wasm32 -o "$TMP_DIR/c8.wasm" "$TMP_DIR/c8"
  WASM_C8=$(node "$WASM_RT" "$TMP_DIR/c8.wasm")
  echo "p96 Case 8 wasm32 rel -> $WASM_C8"
  test "$WASM_C8" = "$OUT_C8"
fi
echo "p96 Case 8 OK (P1C stack TEnum mut-switch LSIf + ASan/LSan 0-leak + RC extract + Wasm32 Wide4/Flag)"

# Case 9: ret_copy noescape vs PIR inlining (mode 2 sret val struct + mode 1 wide Option/Result/tuple),
# including early returns, inherent methods, trait impls, and cross-package calls with conflicting local struct names.
mkdir -p "$TMP_DIR/c9/dep/src" "$TMP_DIR/c9/app/src"
cat <<'P9T' > "$TMP_DIR/c9/dep/pion.toml"
[package]
name = "dep"
version = "0.1.0"
P9T
cat <<'P9D' > "$TMP_DIR/c9/dep/src/lib.pion"
pub val struct Wide {
  pub p : Int64
  pub q : Int64
  pub r : Int64
  pub s : Int64
  pub t : Int
}
pub val struct Four {
  pub a : Int64
  pub b : Int64
  pub c : Int64
  pub d : Int64
}
pub fn copy_more(v : Wide) -> Wide { v }
pub fn Wide::id(self : Wide) -> Wide { self }
pub fn wrap_four(v : Four) -> Option[Four] { Some(v) }
pub fn wrap_four_ok(v : Four) -> Result[Four, Int] { Ok(v) }
pub fn wrap_tup(t : (Int64, Int64)) -> Option[(Int64, Int64)] { Some(t) }
P9D
cat <<'P9AT' > "$TMP_DIR/c9/app/pion.toml"
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
P9AT
cat <<'P9A' > "$TMP_DIR/c9/app/src/main.pion"
import "dep"

pub val struct Wide {
  pub p : Int64
  pub q : Int64
  pub r : Int64
  pub s : Int64
  pub t : Int
}
pub val struct Four {
  pub a : Int64
  pub b : Int64
  pub c : Int64
  pub d : Int64
}
trait WideId {
  fn trait_id(self : Self) -> Self
}
fn wide(n : Int) -> Wide { Wide::{ p: 1L, q: 2L, r: 3L, s: 4L, t: n } }
fn dep_wide(n : Int) -> dep::Wide { dep::Wide::{ p: 1L, q: 2L, r: 3L, s: 4L, t: n } }
fn four(n : Int) -> Four {
  let k = n.to_int64()
  Four::{ a: k, b: k + 10L, c: k + 20L, d: k + 30L }
}
fn dep_four(n : Int) -> dep::Four {
  let k = n.to_int64()
  dep::Four::{ a: k, b: k + 10L, c: k + 20L, d: k + 30L }
}
fn copy_tail(v : Wide) -> Wide { v }
fn copy_if_ret(v : Wide, c : Bool) -> Wide {
  if c { return v }
  Wide::{ p: 9L, q: 9L, r: 9L, s: 9L, t: 9 }
}
fn copy_match_ret(v : Wide, m : Int) -> Wide {
  match m {
    0 => { return v }
    _ => ()
  }
  Wide::{ p: 9L, q: 9L, r: 9L, s: 9L, t: 9 }
}
fn Wide::id(self : Wide) -> Wide { self }
impl WideId for Wide {
  fn trait_id(self : Wide) -> Wide { self }
}
fn some_tail(v : Wide, n : Int) -> Option[Wide] { let mut i = n; while i > 9 { i = i / 3 }; Some(copy_tail(v)) }
fn some_if(v : Wide, n : Int, c : Bool) -> Option[Wide] { let mut i = n; while i > 9 { i = i / 3 }; Some(copy_if_ret(v, c)) }
fn some_match(v : Wide, n : Int, m : Int) -> Option[Wide] { let mut i = n; while i > 9 { i = i / 3 }; Some(copy_match_ret(v, m)) }
fn some_id(v : Wide, n : Int) -> Option[Wide] { let mut i = n; while i > 9 { i = i / 3 }; Some(v.id()) }
fn some_trait_id(v : Wide, n : Int) -> Option[Wide] { let mut i = n; while i > 9 { i = i / 3 }; Some(v.trait_id()) }
fn some_xpkg(v : dep::Wide, n : Int) -> Option[dep::Wide] { let mut i = n; while i > 9 { i = i / 3 }; Some(dep::copy_more(v)) }
fn some_xpkg_id(v : dep::Wide, n : Int) -> Option[dep::Wide] { let mut i = n; while i > 9 { i = i / 3 }; Some(v.id()) }
fn wrap_four(v : Four) -> Option[Four] { Some(v) }
fn wrap_four_ok(v : Four) -> Result[Four, Int] { Ok(v) }
fn wrap_four_if_ret(v : Four, c : Bool) -> Option[Four] {
  if c { return Some(v) }
  None
}
fn wrap_four_ok_if_ret(v : Four, c : Bool) -> Result[Four, Int] {
  if c { return Ok(v) }
  Err(1)
}
fn wrap_tup(t : (Int64, Int64)) -> Option[(Int64, Int64)] { Some(t) }
fn leak_opts(v : Four, xs : Array[Option[Four]], n : Int) -> Unit {
  let mut i = n; while i > 9 { i = i / 3 }; xs.push(wrap_four(v))
}
fn leak_oks(v : Four, xs : Array[Result[Four, Int]], n : Int) -> Unit {
  let mut i = n; while i > 9 { i = i / 3 }; xs.push(wrap_four_ok(v))
}
fn leak_if_opts(v : Four, xs : Array[Option[Four]], n : Int, c : Bool) -> Unit {
  let mut i = n; while i > 9 { i = i / 3 }; xs.push(wrap_four_if_ret(v, c))
}
fn leak_if_oks(v : Four, xs : Array[Result[Four, Int]], n : Int, c : Bool) -> Unit {
  let mut i = n; while i > 9 { i = i / 3 }; xs.push(wrap_four_ok_if_ret(v, c))
}
fn leak_x_opts(v : dep::Four, xs : Array[Option[dep::Four]], n : Int) -> Unit {
  let mut i = n; while i > 9 { i = i / 3 }; xs.push(dep::wrap_four(v))
}
fn leak_x_oks(v : dep::Four, xs : Array[Result[dep::Four, Int]], n : Int) -> Unit {
  let mut i = n; while i > 9 { i = i / 3 }; xs.push(dep::wrap_four_ok(v))
}
fn leak_tups(t : (Int64, Int64), xs : Array[Option[(Int64, Int64)]], n : Int) -> Unit {
  let mut i = n; while i > 9 { i = i / 3 }; xs.push(wrap_tup(t))
}
fn leak_x_tups(t : (Int64, Int64), xs : Array[Option[(Int64, Int64)]], n : Int) -> Unit {
  let mut i = n; while i > 9 { i = i / 3 }; xs.push(dep::wrap_tup(t))
}
fn clobber(depth : Int) -> Int64 {
  let buf : FixedArray[Int64] = [123456L, 234567L, 345678L, 456789L, 567890L, 678901L, 789012L, 890123L]
  if depth <= 0 { buf[0] } else { clobber(depth - 1) + buf[depth & 7] }
}
fn fill_all(
  opts : Array[Option[Four]], oks : Array[Result[Four, Int]],
  if_opts : Array[Option[Four]], if_oks : Array[Result[Four, Int]],
  x_opts : Array[Option[dep::Four]], x_oks : Array[Result[dep::Four, Int]],
  tups : Array[Option[(Int64, Int64)]], x_tups : Array[Option[(Int64, Int64)]],
) -> Unit {
  for k in 0..<5 {
    leak_opts(four(k), opts, k)
    leak_oks(four(k), oks, k)
    leak_if_opts(four(k), if_opts, k, (k & 1) == 0)
    leak_if_oks(four(k), if_oks, k, (k & 1) == 1)
    leak_x_opts(dep_four(k), x_opts, k)
    leak_x_oks(dep_four(k), x_oks, k)
    let ki = k.to_int64()
    leak_tups((ki, ki + 100L), tups, k)
    leak_x_tups((ki, ki + 200L), x_tups, k)
  }
}
fn main(w : World) -> Unit {
  let mut m2 = 0
  for k in 0..<5 {
    m2 = m2 + (match some_tail(wide(k), k) { Some(v) => v.t; None => 0 })
    m2 = m2 + (match some_if(wide(k), k, (k & 1) == 0) { Some(v) => v.t; None => 0 })
    m2 = m2 + (match some_match(wide(k), k, k & 1) { Some(v) => v.t; None => 0 })
    m2 = m2 + (match some_id(wide(k), k) { Some(v) => v.t; None => 0 })
    m2 = m2 + (match some_trait_id(wide(k), k) { Some(v) => v.t; None => 0 })
    m2 = m2 + (match some_xpkg(dep_wide(k), k) { Some(v) => v.t; None => 0 })
    m2 = m2 + (match some_xpkg_id(dep_wide(k), k) { Some(v) => v.t; None => 0 })
  }
  let opts : Array[Option[Four]] = []
  let oks : Array[Result[Four, Int]] = []
  let if_opts : Array[Option[Four]] = []
  let if_oks : Array[Result[Four, Int]] = []
  let x_opts : Array[Option[dep::Four]] = []
  let x_oks : Array[Result[dep::Four, Int]] = []
  let tups : Array[Option[(Int64, Int64)]] = []
  let x_tups : Array[Option[(Int64, Int64)]] = []
  fill_all(opts, oks, if_opts, if_oks, x_opts, x_oks, tups, x_tups)
  let _ = clobber(32)
  let mut m1 = 0L
  for x in opts { match x { Some(v) => { m1 = m1 + v.a + v.b + v.c + v.d }; None => () } }
  for x in oks { match x { Ok(v) => { m1 = m1 + v.a + v.b + v.c + v.d }; Err(_) => () } }
  for x in if_opts { match x { Some(v) => { m1 = m1 + v.a + v.b + v.c + v.d }; None => () } }
  for x in if_oks { match x { Ok(v) => { m1 = m1 + v.a + v.b + v.c + v.d }; Err(_) => () } }
  for x in x_opts { match x { Some(v) => { m1 = m1 + v.a + v.b + v.c + v.d }; None => () } }
  for x in x_oks { match x { Ok(v) => { m1 = m1 + v.a + v.b + v.c + v.d }; Err(_) => () } }
  for x in tups { match x { Some(t) => { m1 = m1 + t.0 + t.1 }; None => () } }
  for x in x_tups { match x { Some(t) => { m1 = m1 + t.0 + t.1 }; None => () } }
  io_println(w, "c9 m2=" + m2.to_string() + " m1=" + m1.to_string())
}
P9A
CAS_C9="$TMP_DIR/cas_c9"
for MODE in "" "--release"; do
  TAG="${MODE#--}"
  TAG="${TAG:-dev}"
  PION_CACHE_DIR="$CAS_C9" "$PIONC" build $MODE -o "$TMP_DIR/c9_$TAG" "$TMP_DIR/c9/app"
  OUT_C9=$("$TMP_DIR/c9_$TAG")
  echo "p96 Case 9 native $TAG -> $OUT_C9"
  test "$OUT_C9" = "c9 m2=98 m1=3240"
  if [ -f "$TMP_DIR/libpionrt_asan.a" ]; then
    PION_CACHE_DIR="$CAS_C9" "$PIONC" build $MODE --emit-staticlib "$TMP_DIR/libc9_$TAG.a" "$TMP_DIR/c9/app"
    "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libc9_$TAG.a" -Wl,--no-whole-archive "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c9_asan_$TAG" 2>/dev/null \
      || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libc9_$TAG.a" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c9_asan_$TAG"
    # LeakSanitizer is unavailable on Darwin (Apple Clang ASan aborts on detect_leaks=1).
    ASAN_C9_OPTS="detect_leaks=1"
    if [ "$(uname -s)" = "Darwin" ]; then
      ASAN_C9_OPTS="detect_leaks=0"
    fi
    ASAN_C9=$(ASAN_OPTIONS="$ASAN_C9_OPTS" "$TMP_DIR/c9_asan_$TAG")
    echo "p96 Case 9 ASan/LSan $TAG -> $ASAN_C9"
    test "$ASAN_C9" = "c9 m2=98 m1=3240"
  fi
  if command -v node >/dev/null 2>&1; then
    PION_CACHE_DIR="$CAS_C9" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/c9_$TAG.wasm" "$TMP_DIR/c9/app"
    WASM_C9=$(node "$WASM_RT" "$TMP_DIR/c9_$TAG.wasm")
    echo "p96 Case 9 wasm32 $TAG -> $WASM_C9"
    test "$WASM_C9" = "c9 m2=98 m1=3240"
  fi
done
echo "p96 Case 9 OK (ret_copy noescape vs inline: mode 1/2, early-return, method, trait impl, xpkg)"

# Case 10: local mutable POD struct SROA & flags=2 stack slot soundness:
# - P2-2: RC-free insertion sort with loop-bearing mutable-struct comparator
# - P2-3: f(s, s) aliasing, 9-field Level 2, Byte/Int8 wraparound, loop continue/break/early-return.
mkdir -p "$TMP_DIR/c10"
cat <<'P10T' > "$TMP_DIR/c10/pion.toml"
[package]
name = "c10"
version = "0.1.0"
entry = "main.pion"
P10T
cat <<'P10A' > "$TMP_DIR/c10/main.pion"
struct Item {
  mut v : Int
  mut hits : Int
}

fn less_item(a : Item, b : Item) -> Bool {
  let mut k = 0
  while k < 3 {
    a.hits = a.hits + 1
    k = k + 1
  }
  a.v < b.v
}

fn insertion_sort_items(xs : Array[Item]) -> Int {
  let mut i = 1
  while i < xs.length() {
    let key = xs[i]
    let mut j = i - 1
    while j >= 0 && less_item(key, xs[j]) {
      xs[j + 1] = xs[j]
      j = j - 1
    }
    xs[j + 1] = key
    i = i + 1
  }
  let mut total_hits = 0
  for it in xs { total_hits = total_hits + it.hits }
  total_hits
}

struct AliasPair {
  mut a : Int
  mut b : Int
  mut c : Int
}

fn alias_step(x : AliasPair, y : AliasPair, n : Int) -> Int {
  let mut i = 0
  while i < n {
    x.a = x.a + 1
    if (i & 1) == 0 { y.b = y.b + x.a } else { y.c = y.c + x.a }
    i = i + 1
  }
  x.a + y.b + y.c
}

struct Big9 {
  mut f0 : Int
  mut f1 : Int
  mut f2 : Int
  mut f3 : Int
  mut f4 : Int
  mut f5 : Int
  mut f6 : Int
  mut f7 : Int
  mut f8 : Int
}

fn big_step9(s : Big9, n : Int) -> Unit {
  let mut i = 0
  while i < n {
    s.f0 = s.f0 + 1
    s.f1 = s.f1 + s.f0
    s.f2 = s.f2 + 2
    s.f3 = s.f3 + 3
    s.f4 = s.f4 + 4
    s.f5 = s.f5 + 5
    s.f6 = s.f6 + 6
    s.f7 = s.f7 + 7
    s.f8 = s.f8 + i
    i = i + 1
  }
}

struct Narrow {
  mut b : Byte
  mut i8 : Int8
}

fn narrow_wrap(n : Int) -> Int {
  let s = Narrow::{ b: 250.to_byte(), i8: 120.to_int8() }
  let mut i = 0
  while i < n {
    s.b = s.b + 3.to_byte()
    s.i8 = s.i8 + 5.to_int8()
    i = i + 1
  }
  s.b.to_int() * 1000 + s.i8.to_int()
}

struct Acc {
  id : Int
  mut count : Int
  mut sum : Int64
}

fn loop_ctrl(n : Int, stop_at : Int) -> Int64 {
  let a = Acc::{ id: 7, count: 0, sum: 0L }
  let mut i = 0
  while i < n {
    if i == 2 { i = i + 1; continue }
    if i == 9 { break }
    a.sum = a.sum + (a.id + i).to_int64()
    a.count = a.count + 1
    if a.count == stop_at { return a.sum }
    i = i + 1
  }
  a.sum + a.count.to_int64()
}

fn main(w : World) -> Unit {
  let xs : Array[Item] = [
    Item::{ v: 5, hits: 0 },
    Item::{ v: 2, hits: 0 },
    Item::{ v: 9, hits: 0 },
    Item::{ v: 1, hits: 0 },
    Item::{ v: 4, hits: 0 },
    Item::{ v: 3, hits: 0 },
  ]
  let hits = insertion_sort_items(xs)
  let mut order = ""
  for it in xs { order = order + it.v.to_string() + "," }

  let ap = AliasPair::{ a: 1, b: 2, c: 3 }
  let ar = alias_step(ap, ap, 10)

  let b9 = Big9::{ f0: 0, f1: 1, f2: 2, f3: 3, f4: 4, f5: 5, f6: 6, f7: 7, f8: 8 }
  big_step9(b9, 10)
  let b9_sum = b9.f0 + b9.f1 + b9.f2 + b9.f3 + b9.f4 + b9.f5 + b9.f6 + b9.f7 + b9.f8

  let nw = narrow_wrap(6)
  let lc1 = loop_ctrl(15, 5)
  let lc2 = loop_ctrl(15, 99)

  io_println(w, "c10 ord=" + order + " hits=" + hits.to_string()
    + " ar=" + ar.to_string() + " b9=" + b9_sum.to_string()
    + " nw=" + nw.to_string() + " lc=" + lc1.to_string() + "/" + lc2.to_string())
}
P10A
CAS_C10="$TMP_DIR/cas_c10"
EXP_C10="c10 ord=1,2,3,4,5,9, hits=36 ar=81 b9=416 nw=11894 lc=48/98"
for MODE in "" "--release"; do
  TAG="${MODE#--}"
  TAG="${TAG:-dev}"
  PION_CACHE_DIR="$CAS_C10" "$PIONC" build $MODE -o "$TMP_DIR/c10_$TAG" "$TMP_DIR/c10"
  OUT_C10=$("$TMP_DIR/c10_$TAG")
  echo "p96 Case 10 native $TAG -> $OUT_C10"
  test "$OUT_C10" = "$EXP_C10"
  if [ -f "$TMP_DIR/libpionrt_asan.a" ]; then
    PION_CACHE_DIR="$CAS_C10" "$PIONC" build $MODE --emit-staticlib "$TMP_DIR/libc10_$TAG.a" "$TMP_DIR/c10"
    "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libc10_$TAG.a" -Wl,--no-whole-archive "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c10_asan_$TAG" 2>/dev/null \
      || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libc10_$TAG.a" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c10_asan_$TAG"
    ASAN_C10_OPTS="detect_leaks=1:free_fill_byte=221:max_free_fill_size=65536"
    if [ "$(uname -s)" = "Darwin" ]; then
      ASAN_C10_OPTS="detect_leaks=0:free_fill_byte=221:max_free_fill_size=65536"
    fi
    ASAN_C10=$(ASAN_OPTIONS="$ASAN_C10_OPTS" "$TMP_DIR/c10_asan_$TAG")
    echo "p96 Case 10 ASan/LSan $TAG -> $ASAN_C10"
    test "$ASAN_C10" = "$EXP_C10"
  fi
  if command -v node >/dev/null 2>&1; then
    PION_CACHE_DIR="$CAS_C10" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/c10_$TAG.wasm" "$TMP_DIR/c10"
    WASM_C10=$(node "$WASM_RT" "$TMP_DIR/c10_$TAG.wasm")
    echo "p96 Case 10 wasm32 $TAG -> $WASM_C10"
    test "$WASM_C10" = "$EXP_C10"
  fi
done
echo "p96 Case 10 OK (local mut POD SROA, RC-free insertion sort, alias/Big9/Byte/Int8/ctrl)"

# Case 11: Writeback-safe mut POD struct parameter SROA (global alias, xpkg impure call,
# f(s,s) aliasing, cold Result::Err, continue/break/early-return, simd_csv_masks_bytes loop).
rm -rf "$TMP_DIR/c11"
mkdir -p "$TMP_DIR/c11/src" "$TMP_DIR/c11/xlib/src"
cat > "$TMP_DIR/c11/pion.toml" <<'TOML'
[package]
name = "c11"
version = "0.1.0"
[dependencies]
xlib = { path = "xlib" }
TOML
cat > "$TMP_DIR/c11/xlib/pion.toml" <<'TOML'
[package]
name = "xlib"
version = "0.1.0"
TOML
cat > "$TMP_DIR/c11/xlib/src/lib.pion" <<'P11L'
pub struct XSink {
  pub mut h : Int64
  pub mut bad : Bool
}
#thread_local
pub let GX : XSink = XSink::{ h: 10L, bad: false }
pub fn xbump(k : Int64) -> Int64 {
  GX.h = GX.h * 2L + k
  GX.bad = true
  GX.h
}
pub fn xcold_err(r : Int) -> String {
  let mut k = 0
  let mut s = "xerr:"
  while k < 1 { s = s + r.to_string(); k = k + 1 }
  s
}
pub fn xcold_sink(pos : Int, sink : XSink) -> Int {
  let mut k = 0
  while k < 1 { sink.h = sink.h + pos.to_int64(); k = k + 1 }
  pos + 64
}
pub fn xgen_eq[T : Eq](p : XSink, x : T, y : T, n : Int) -> Int64 {
  let mut i = 0
  let mut hit = 0L
  while i < n { p.h = p.h + 1L; if x == y { hit = hit + 1L }; i = i + 1 }
  hit * 1000L + p.h
}
P11L
cat > "$TMP_DIR/c11/src/main.pion" <<'P11A'
import "xlib"

struct LSink {
  id : Int64
  mut h : Int64
  mut bad : Bool
}

struct NarrowP {
  mut b : Byte
  mut i8 : Int8
}

#derive(Eq)
struct EqPos { mut line : Int; mut col : Int }
#derive(Eq)
struct EqTok { kind : Int; at : EqPos }
struct EqKey { k : Int }
impl Eq for EqKey {
  fn equal(a : EqKey, b : EqKey) -> Bool { GL.h = GL.h + 100L; a.k == b.k }
}
struct EqKeyX { k : Int }
impl Eq for EqKeyX {
  fn equal(a : EqKeyX, b : EqKeyX) -> Bool { xlib::GX.h = xlib::GX.h + 100L; a.k == b.k }
}
struct EqName { s : String }
#thread_local
let EQ_OPT : NarrowP = NarrowP::{ b: 0.to_byte(), i8: 0.to_int8() }
impl Eq for EqName {
  fn equal(a : EqName, b : EqName) -> Bool {
    if EQ_OPT.b.to_int() != 0 { a.s.length() == b.s.length() } else { a.s == b.s }
  }
}
enum EqCol { Red; Blue }
impl Eq for EqCol {
  fn equal(a : EqCol, b : EqCol) -> Bool {
    GL.h = GL.h + 10L
    match (a, b) { (Red, Red) => true; (Blue, Blue) => true; _ => false }
  }
}
let EQ_RED : EqCol = Red

#thread_local
let GL : LSink = LSink::{ id: 3L, h: 5L, bad: false }

fn lbump(k : Int64) -> Unit {
  let mut j = 0
  while j < 1 {
    GL.h = GL.h * 3L + k
    GL.bad = true
    j = j + 1
  }
}

fn lcold_err(r : Int) -> String {
  "lerr:" + r.to_string()
}

fn test_eq_wrap(p : EqPos, cur : EqTok, goal : EqTok, n : Int) -> Int {
  let mut i = 0
  let mut hit = -1
  while i < n { p.col = p.col + 1; if cur == goal { hit = i }; i = i + 1 }
  hit
}
fn test_eq_write(p : LSink, a : EqKey, b : EqKey, n : Int) -> Int64 {
  let mut i = 0
  let mut hits = 0
  while i < n { p.h = p.h + 1L; if a == b { hits = hits + 1 }; i = i + 1 }
  p.h + hits.to_int64() * 1000L
}
fn test_eq_read(o : NarrowP, xs : Array[EqName], k : EqName, from : Int) -> Int {
  let mut i = 0
  let mut hits = 0
  while i < xs.length() {
    o.b = o.b + (if i == from { 1.to_byte() } else { 0.to_byte() })
    if xs[i] == k { hits = hits + 1 }
    i = i + 1
  }
  hits
}
fn test_eq_match(p : LSink, xs : Array[EqCol]) -> Int64 {
  let mut reds = 0
  for x in xs { p.h = p.h + 1L; match x { EQ_RED => reds = reds + 1; _ => () } }
  reds.to_int64() * 1000L + p.h
}
fn test_eq_gen[T : Eq](p : LSink, xs : Array[T], x : T) -> Int64 {
  let mut at = -1
  let mut i = 0
  while i < xs.length() { p.h = p.h + 1L; if at < 0 && xs[i] == x { at = i }; i = i + 1 }
  at.to_int64() * 1000L + p.h
}
fn test_eq_tail(p : LSink, a : EqKey, b : EqKey, n : Int) -> Int64 {
  let mut i = 0
  while i < n { p.h = p.h + 1L; i = i + 1 }
  if a != b { p.h } else { -1L }
}
fn test_eq_agg(p : LSink, xs : Array[EqKey], ys : Array[EqKey], ox : Option[EqKey], oy : Option[EqKey], tx : (EqKey, Int), ty : (EqKey, Int), n : Int) -> Int64 {
  let mut i = 0
  let mut acc = 0
  while i < n {
    p.h = p.h + 1L; if xs == ys { acc = acc + 1 }
    p.h = p.h + 1L; if ox == oy { acc = acc + 10 }
    p.h = p.h + 1L; if tx == ty { acc = acc + 100 }
    i = i + 1
  }
  acc.to_int64() * 10000L + p.h
}

fn test_local_alias(s : LSink, n : Int) -> Int64 {
  let mut i = 0
  while i < n { s.h = s.h + s.id; i = i + 1 }
  lbump(7L)
  s.h + 1L
}

fn test_local_ret_reads(s : LSink, n : Int) -> Int64 {
  let mut i = 0
  while i < n { s.h = s.h + 4L; i = i + 1 }
  lbump(11L)
  s.h
}

fn test_xpkg_alias(s : xlib::XSink, n : Int) -> Int64 {
  let mut i = 0
  while i < n { s.h = s.h + 5L; i = i + 1 }
  let _ = xlib::xbump(9L)
  s.h + 2L
}

fn test_same_param(a : LSink, b : LSink, n : Int) -> Int64 {
  let mut i = 0
  while i < n {
    a.h = a.h + 2L
    b.h = b.h + a.h
    i = i + 1
  }
  b.h
}

fn test_narrow_param(s : NarrowP, n : Int) -> Int {
  let mut i = 0
  while i < n {
    s.b = s.b + 5.to_byte()
    s.i8 = s.i8 + 9.to_int8()
    i = i + 1
  }
  s.b.to_int() * 1000 + s.i8.to_int()
}

fn fold_spans_bytes_simd(data : Bytes, sink : xlib::XSink, max_f : Int) -> Result[Int, String] {
  let n = data.length()
  let mq : FixedArray[UInt64] = FixedArray::make(1, 0UL)
  let md : FixedArray[UInt64] = FixedArray::make(1, 0UL)
  let ml : FixedArray[UInt64] = FixedArray::make(1, 0UL)
  let mc : FixedArray[UInt64] = FixedArray::make(1, 0UL)
  let mut pos = 0
  let mut rows = 0
  let mut fields = 0
  while pos + 64 <= n {
    let adv = simd_csv_masks_bytes(data, pos, n, 44, 34, md, mq, ml, mc)
    if adv <= 0 { break }
    let dm = md[0]
    let lm = ml[0]
    if mq[0] != 0UL {
      pos = xlib::xcold_sink(pos, sink)
      continue
    }
    let mut sep = dm | lm
    while sep != 0UL {
      let t = sep.trailing_zeros()
      let bit = 1UL << t
      sink.h = (sink.h ^ (pos + t).to_int64()) * 1099511628211L
      if (dm & bit) != 0UL {
        fields = fields + 1
        if fields > max_f {
          sink.bad = true
          return Err(xlib::xcold_err(fields))
        }
      } else {
        rows = rows + 1
        fields = 0
      }
      sep = sep & (sep - 1UL)
    }
    pos = pos + adv * 64
  }
  if sink.bad { return Err(lcold_err(rows)) }
  Ok(rows)
}

fn main(w : World) -> Unit {
  let r1 = test_local_alias(GL, 5)
  let b1 = if GL.bad { 1 } else { 0 }
  GL.h = 1L
  GL.bad = false
  let r2 = test_local_ret_reads(GL, 5)
  let r3 = test_xpkg_alias(xlib::GX, 4)
  let bx = if xlib::GX.bad { 1 } else { 0 }
  let sp = LSink::{ id: 0L, h: 1L, bad: false }
  let r4 = test_same_param(sp, sp, 4)
  let np = NarrowP::{ b: 250.to_byte(), i8: 120.to_int8() }
  let r5 = test_narrow_param(np, 4)
  let ep = EqPos::{ line: 1, col: 0 }
  let ew = test_eq_wrap(ep, EqTok::{ kind: 7, at: ep }, EqTok::{ kind: 7, at: EqPos::{ line: 1, col: 3 } }, 6)
  GL.h = 0L
  let eq1 = test_eq_write(GL, EqKey::{ k: 1 }, EqKey::{ k: 1 }, 5)
  let eq2 = test_eq_read(EQ_OPT, [EqName::{ s: "ab" }, EqName::{ s: "cd" }, EqName::{ s: "ef" }, EqName::{ s: "xyz" }], EqName::{ s: "zz" }, 1)
  GL.h = 0L
  let eq3 = test_eq_match(GL, [Red, Blue, Red])
  GL.h = 0L
  let eq4 = test_eq_gen(GL, [EqKey::{ k: 1 }, EqKey::{ k: 2 }, EqKey::{ k: 3 }], EqKey::{ k: 3 })
  GL.h = 1L
  let eq5 = test_eq_tail(GL, EqKey::{ k: 1 }, EqKey::{ k: 2 }, 4)
  GL.h = 0L
  let ek = EqKey::{ k: 1 }
  let eq6 = test_eq_agg(GL, [ek, ek], [ek, ek], Some(ek), Some(ek), (ek, 1), (ek, 1), 3)
  xlib::GX.h = 0L
  let eq7 = xlib::xgen_eq(xlib::GX, EqKeyX::{ k: 1 }, EqKeyX::{ k: 1 }, 4)
  let csv = "alpha,beta,gamma,delta\none,two,three,four,five,six\n0123456789abc\n".to_bytes()
  let s_ok = xlib::XSink::{ h: 0L, bad: false }
  let ok_s = match fold_spans_bytes_simd(csv, s_ok, 10) { Ok(v) => v; Err(_) => -1 }
  let s_err = xlib::XSink::{ h: 0L, bad: false }
  let err_s = match fold_spans_bytes_simd(csv, s_err, 2) { Ok(_) => "ok"; Err(m) => m }
  let eb = if s_err.bad { 1 } else { 0 }
  let ob = if s_ok.bad { 1 } else { 0 }
  io_println(w, "c11 r=" + r1.to_string() + "/" + b1.to_string() + "/" + r2.to_string()
    + " x=" + r3.to_string() + "/" + bx.to_string()
    + " sp=" + r4.to_string() + " np=" + r5.to_string()
    + " eq=" + ew.to_string() + "/" + eq1.to_string() + "/" + eq2.to_string() + "/" + eq3.to_string()
    + "/" + eq4.to_string() + "/" + eq5.to_string() + "/" + eq6.to_string() + "/" + eq7.to_string()
    + " ok=" + ok_s.to_string() + ":" + s_ok.h.to_string() + ":" + ob.to_string()
    + " err=" + err_s + ":" + s_err.h.to_string() + ":" + eb.to_string())
}
P11A
CAS_C11="$TMP_DIR/cas_c11"
EXP_C11="c11 r=68/1/74 x=71/1 sp=76 np=13900 eq=2/5505/2/2033/2303/105/3331209/4404 ok=2:8279456261251803230:0 err=xerr:3:3111278157922776301:1"
for MODE in "" "--release"; do
  TAG="${MODE#--}"
  TAG="${TAG:-dev}"
  PION_CACHE_DIR="$CAS_C11" "$PIONC" build $MODE -o "$TMP_DIR/c11_$TAG" "$TMP_DIR/c11"
  OUT_C11=$("$TMP_DIR/c11_$TAG")
  echo "p96 Case 11 native $TAG -> $OUT_C11"
  test "$OUT_C11" = "$EXP_C11"
  if [ -f "$TMP_DIR/libpionrt_asan.a" ]; then
    PION_CACHE_DIR="$CAS_C11" "$PIONC" build $MODE --emit-staticlib "$TMP_DIR/libc11_$TAG.a" "$TMP_DIR/c11"
    "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libc11_$TAG.a" -Wl,--no-whole-archive "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c11_asan_$TAG" 2>/dev/null \
      || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libc11_$TAG.a" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c11_asan_$TAG"
    ASAN_C11_OPTS="detect_leaks=1:free_fill_byte=221:max_free_fill_size=65536"
    if [ "$(uname -s)" = "Darwin" ]; then
      ASAN_C11_OPTS="detect_leaks=0:free_fill_byte=221:max_free_fill_size=65536"
    fi
    ASAN_C11=$(ASAN_OPTIONS="$ASAN_C11_OPTS" "$TMP_DIR/c11_asan_$TAG")
    echo "p96 Case 11 ASan/LSan $TAG -> $ASAN_C11"
    test "$ASAN_C11" = "$EXP_C11"
  fi
  if command -v node >/dev/null 2>&1; then
    PION_CACHE_DIR="$CAS_C11" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/c11_$TAG.wasm" "$TMP_DIR/c11"
    WASM_C11=$(node "$WASM_RT" "$TMP_DIR/c11_$TAG.wasm")
    echo "p96 Case 11 wasm32 $TAG -> $WASM_C11"
    test "$WASM_C11" = "$EXP_C11"
  fi
done
# P1-1: shared canonical mono consistency under PION_VERIFY_MONO_CANON=1 (forward & reverse order).
cat > "$TMP_DIR/c11_canon.pion" <<'P11C'
struct S { mut h : Int64; mut bad : Bool }
fn gfill[T](p : S, xs : Array[T], n : Int) -> Int64 {
  let mut i = 0
  while i < n { p.h = p.h * 3L + xs.length().to_int64(); i = i + 1 }
  p.h
}
pub fn main(w : World) -> Unit {
  let s = S::{ h: 1L, bad: false }
  let a = gfill(s, ["a", "b"], 5)
  let b = gfill(s, [s], 5)
  io_println(w, "canon " + a.to_string() + " " + b.to_string())
}
P11C
PION_VERIFY_MONO_CANON=1 PION_CACHE_DIR="$CAS_C11" "$PIONC" build -o "$TMP_DIR/c11_canon" "$TMP_DIR/c11_canon.pion"
if command -v node >/dev/null 2>&1; then
  PION_VERIFY_MONO_CANON=1 PION_CACHE_DIR="$CAS_C11" "$PIONC" build --target wasm32 -o "$TMP_DIR/c11_canon.wasm" "$TMP_DIR/c11_canon.pion"
  # P1-3 + R3 P1-1: Wasm32 trap writeback before host re-entry (OOB, div-by-zero, dev debug_assert, OOM allocs) in dev & release.
  cat > "$TMP_DIR/c11_trap.pion" <<'P11T'
struct Sink { mut h : Int64; mut bad : Bool }
struct Nd { next : Option[Nd]; a : Int64; b : Int64 }
struct Nf { next : Option[Nf]; f : (Int) -> Int }
struct Q { mut o : Option[Int64]; mut k : Int }
val struct V2 { a : Int64; b : Int64 }
struct Hold { mut v : V2 }
enum E { A(V2); B(Int64, Int64) }
enum Lst { Nil; Cons(Int64, Int64, Lst) }
struct F1 { next : Option[F1]; a : Int64 }
struct F2 { next : Option[F2]; a : Int64; b : Int64 }
struct F3 { next : Option[F3]; a : Int64; b : Int64; c : Int64; d : Int64 }
struct F4 { next : Option[F4]; a0 : Int64; a1 : Int64; a2 : Int64; a3 : Int64; a4 : Int64; a5 : Int64; a6 : Int64; a7 : Int64; a8 : Int64; a9 : Int64 }
struct Pool { mut l1 : Option[F1]; mut l2 : Option[F2]; mut l3 : Option[F3]; mut l4 : Option[F4] }
#thread_local
let G : Sink = Sink::{ h: 0L, bad: false }
#thread_local
let GQ : Q = Q::{ o: Some(7L), k: 1 }
#thread_local
let GH : Hold = Hold::{ v: V2::{ a: 0L, b: 0L } }
#thread_local
let GE : E = A(V2::{ a: 3L, b: 4L })
#thread_local
let GX : Array[Int] = [1, 2, 3]
#thread_local
let POOL : Pool = Pool::{ l1: None, l2: None, l3: None, l4: None }
fn trap_after(p : Sink, xs : Array[Int], n : Int) -> Int {
  let mut i = 0
  while i < n { p.h = p.h + 1L; i = i + 1 }
  xs[n]
}
fn trap_multi(p : Sink, xs : Array[Int], n : Int) -> Int {
  let mut i = 0
  while i < n { p.h = p.h + 1L; p.h = p.h + 2L; i = i + 1 }
  p.h.to_int() + xs[n]
}
fn div_after(p : Sink, d : Int) -> Int {
  let mut i = 0
  while i < 3 { p.h = p.h + 1L; i = i + 1 }
  100 / d
}
fn asrt_after(p : Sink, n : Int) -> Int {
  let mut i = 0
  while i < n { p.h = p.h + 1L; i = i + 1 }
  debug_assert(n < 3, "small")
  n
}
fn big() -> String { let mut s = "0123456789abcdef"; let mut i = 0; while i < 17 { s = s + s; i = i + 1 }; s }
fn let_cat(p : Sink, s : String, n : Int) -> Int {
  let mut i = 0
  while i < n { p.h = p.h + 1L; i = i + 1 }
  let t = s + s
  t.length() + p.h.to_int()
}
fn cat_loop(p : Sink, n : Int) -> Int {
  let mut i = 0
  let mut s = "0123456789abcdef"
  while i < n { p.h = p.h + 1L; s = s + s; i = i + 1 }
  s.length()
}
fn node_loop(p : Sink, n : Int) -> Int64 {
  let mut i = 0
  let mut l = Nd::{ next: None, a: 0L, b: 0L }
  while i < n { p.h = p.h + 1L; l = Nd::{ next: Some(l), a: i.to_int64(), b: 1L }; i = i + 1 }
  l.a
}
fn ctor_loop(p : Sink, n : Int) -> Int64 {
  let mut i = 0
  let mut l = Nil
  while i < n { p.h = p.h + 1L; l = Cons(i.to_int64(), 2L, l); i = i + 1 }
  match l { Cons(a, _, _) => a; Nil => 0L }
}
fn tuple_loop(p : Sink, n : Int) -> Int64 {
  let mut i = 0
  let mut k = Nd::{ next: None, a: 0L, b: 0L }
  while i < n {
    p.h = p.h + 1L
    let t = (i.to_int64(), 3L, k)
    k = Nd::{ next: Some(t.2), a: t.0, b: t.1 }
    i = i + 1
  }
  k.a
}
fn arrlit_loop(p : Sink, n : Int) -> Int {
  let mut i = 0
  let mut xs : Array[Nd] = []
  let mut l = Nd::{ next: None, a: 0L, b: 0L }
  while i < n { p.h = p.h + 1L; xs = [l, l, l, l, l, l, l, l]; l = Nd::{ next: Some(xs[0]), a: 1L, b: 1L }; i = i + 1 }
  xs.length()
}
fn clos_loop(p : Sink, n : Int) -> Int {
  let mut i = 0
  let mut l = Nf::{ next: None, f: fn(x : Int) -> Int { x } }
  while i < n { p.h = p.h + 1L; let k = i; let q = l; l = Nf::{ next: Some(q), f: fn(x : Int) -> Int { x + k } }; i = i + 1 }
  (l.f)(1)
}
fn box_after(p : Sink, n : Int) -> Int {
  let mut i = 0
  while i < n { p.h = p.h + 1L; i = i + 1 }
  let mut acc = 0
  let f = fn() -> Int { acc = acc + 1; acc }
  f() + p.h.to_int()
}
fn b_len(p : Sink, xs : Array[Int], n : Int) -> Int {
  let mut i = 0
  while i < n { p.h = p.h + 1L; i = i + 1 }
  let mut acc = xs.length()
  let f = fn(d : Int) -> Unit { acc = acc + d }
  f(1)
  acc
}
fn f_opt(p : Sink, q : Q, n : Int) -> Int64 {
  let mut i = 0
  let mut last : Option[Int64] = None
  while i < n { p.h = p.h + 1L; last = q.o; i = i + 1 }
  match last { Some(v) => v; None => 0L }
}
fn m_field(p : Sink, e : E, h : Hold, n : Int) -> Int {
  let mut i = 0
  while i < n { p.h = p.h + 1L; match e { A(v) => { h.v = v }; B(_, _) => () }; i = i + 1 }
  i
}
pub extern "C" fn fill(c : Int) -> Int = "fill" {
  if c == 4 { while POOL.l4 is None || !G.bad { POOL.l4 = Some(F4::{ next: POOL.l4, a0: 0L, a1: 0L, a2: 0L, a3: 0L, a4: 0L, a5: 0L, a6: 0L, a7: 0L, a8: 0L, a9: 0L }) }; 0 }
  else if c == 3 { while POOL.l3 is None || !G.bad { POOL.l3 = Some(F3::{ next: POOL.l3, a: 0L, b: 0L, c: 0L, d: 0L }) }; 0 }
  else if c == 2 { while POOL.l2 is None || !G.bad { POOL.l2 = Some(F2::{ next: POOL.l2, a: 0L, b: 0L }) }; 0 }
  else { while POOL.l1 is None || !G.bad { POOL.l1 = Some(F1::{ next: POOL.l1, a: 0L }) }; 0 }
}
pub extern "C" fn warm() -> Int = "warm" { GX.length() + GQ.k + GH.v.a.to_int() + (match GE { A(v) => v.a.to_int(); B(_, _) => 0 }) + (if POOL.l1 is None { 1 } else { 0 }) }
pub extern "C" fn feed(n : Int) -> Int = "feed" { trap_after(G, [10, 20, 30], n) }
pub extern "C" fn feed_multi(n : Int) -> Int = "feed_multi" { trap_multi(G, [10, 20, 30], n) }
pub extern "C" fn divs(d : Int) -> Int = "divs" { div_after(G, d) }
pub extern "C" fn asrt(n : Int) -> Int = "asrt" { asrt_after(G, n) }
pub extern "C" fn x_let(n : Int) -> Int = "x_let" { let_cat(G, big(), n) }
pub extern "C" fn x_cat(n : Int) -> Int = "x_cat" { cat_loop(G, n) }
pub extern "C" fn x_node(n : Int) -> Int = "x_node" { node_loop(G, n).to_int() }
pub extern "C" fn x_ctor(n : Int) -> Int = "x_ctor" { ctor_loop(G, n).to_int() }
pub extern "C" fn x_tuple(n : Int) -> Int = "x_tuple" { tuple_loop(G, n).to_int() }
pub extern "C" fn x_arrlit(n : Int) -> Int = "x_arrlit" { arrlit_loop(G, n) }
pub extern "C" fn x_clos(n : Int) -> Int = "x_clos" { clos_loop(G, n) }
pub extern "C" fn x_box(n : Int) -> Int = "x_box" { box_after(G, n) }
pub extern "C" fn x_blen(n : Int) -> Int = "x_blen" { b_len(G, GX, n) }
pub extern "C" fn x_fopt(n : Int) -> Int = "x_fopt" { f_opt(G, GQ, n).to_int() }
pub extern "C" fn x_mfield(n : Int) -> Int = "x_mfield" { m_field(G, GE, GH, n) }
pub extern "C" fn peek() -> Int = "peek" { G.h.to_int() }
pub extern "C" fn reset() -> Unit = "reset" { G.h = 0L; G.bad = false }
pub fn main(_w : World) -> Int { 0 }
P11T
  for MODE in "" "--release"; do
    TAG="${MODE#--}"; TAG="${TAG:-dev}"
    PION_CACHE_DIR="$CAS_C11" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/c11_trap_$TAG.wasm" "$TMP_DIR/c11_trap.pion"
    TRAP_OUT=$(node --input-type=module -e '
      import fs from "node:fs"; import { pathToFileURL } from "node:url";
      const { createPionRuntime } = await import(pathToFileURL(process.argv[2]).href);
      const src = new Uint8Array(fs.readFileSync(process.argv[1]));
      const rd = (p) => { let r = 0, s = 0, b; do { b = src[p++]; r |= (b & 127) << s; s += 7; } while (b & 128); return [r >>> 0, p]; };
      const leb = (n) => { const o = []; do { let b = n & 127; n >>>= 7; if (n) b |= 128; o.push(b); } while (n); return o; };
      const outB = [...src.slice(0, 8)]; let p = 8;
      while (p < src.length) {
        const id = src[p]; const [len, q] = rd(p + 1); const body = src.slice(q, q + len);
        if (id === 5) {
          const [cnt, a] = rd(q); const fl = src[a]; const [mn] = rd(a + 1);
          const nb = [cnt, fl | 1, ...leb(mn), ...leb(Math.max(mn, 96))];
          outB.push(5, ...leb(nb.length), ...nb);
        } else { outB.push(id, ...leb(len)); for (const b of body) outB.push(b); }
        p = q + len;
      }
      const mod = await WebAssembly.compile(new Uint8Array(outB));
      const tests = [
        ["feed", 5, (h, r) => h === 5 && r === 10],
        ["feed_multi", 5, (h, r) => h === 15 && r === 20],
        ["divs", 0, (h, r) => h === 3 && r === 8],
        ["asrt", 4, (h, r) => h === 4 && r === 9],
        ["x_let", 9, (h, r) => h === 9 && r === 14],
        ["x_cat", 40, (h, r) => h > 0 && r === h + 5],
        ["x_node", 2000000, (h) => h > 0],
        ["x_ctor", 2000000, (h) => h > 0],
        ["x_tuple", 2000000, (h) => h > 0],
        ["x_arrlit", 2000000, (h) => h > 0],
        ["x_clos", 2000000, (h) => h > 0],
        ["x_box", 5, (h, r) => h === 5 && r === 10, true],
        ["x_blen", 5, (h, r) => h === 5 && r === 10, true],
        ["x_fopt", 5, (h, r) => h === 1 && r === 2, true],
        ["x_mfield", 5, (h, r) => h === 1 && r === 2, true],
      ];
      const mustTrap = new Set(["feed", "feed_multi", "x_let", "x_cat", "x_node", "x_ctor", "x_tuple", "x_arrlit", "x_clos", "x_box", "x_blen", "x_fopt", "x_mfield"]);
      const res = [];
      for (const [f, a, ok, exhaust] of tests) {
        const rt = createPionRuntime({ eprintln: () => {}, print: () => {}, println: () => {} });
        const instance = await WebAssembly.instantiate(mod, rt.imports);
        const e = instance.exports; rt.bindExports(e);
        e.reset();
        if (exhaust) {
          e.warm();
          for (const c of [4, 3, 2, 1, 4, 3, 2, 1]) { try { e.fill(c); } catch {} }
        }
        let trap = false;
        try { e[f](a); } catch { trap = true; }
        const h = e.peek();
        let r = -1;
        if (exhaust) { try { e[f](a); } catch {} } else { try { e.feed(5); } catch {} }
        try { r = e.peek(); } catch {}
        if (mustTrap.has(f) && !trap) throw new Error(f + " expected trap");
        if (!ok(h, r)) throw new Error(`FAIL ${f}: h=${h} r=${r} trap=${trap}`);
        res.push(`${f}=${h}${exhaust ? "/" + r : ""}`);
      }
      console.log(res.join(" "));
    ' "$TMP_DIR/c11_trap_$TAG.wasm" "$WASM_RT")
    echo "p96 Case 11 wasm32 trap [$TAG] -> $TRAP_OUT"
  done
fi
# P2-4: bare-param passthrough, tuple-adjacent reload, alias-hit, and lifetime-drop-hit runtime checks.
cat > "$TMP_DIR/c11_n4.pion" <<'P11N4'
struct S { mut h : Int64; mut n : Int; mut b : Bool; id : Int }
struct Hold { mut s : S }
struct CB { f : (S) -> Unit }
trait Visit { fn visit(self : Self, s : S) -> Int64 }
struct V1 { k : Int64 }
impl Visit for V1 { fn visit(self : V1, s : S) -> Int64 { s.h = s.h * 2L + self.k; s.n = s.n + 1; s.h } }
fn S::poke(self : S, k : Int64) -> Unit { self.h = self.h + k; if self.h > 1000000L { self.h = self.h % 1000L; self.b = true } }
let KEEP : Array[S] = []
fn mk(id : Int) -> S { S::{ h: 1L, n: 0, b: false, id: id } }
fn keep(s : S) -> Unit { KEEP.push(s); if KEEP.length() > 3 { KEEP.clear(); KEEP.push(s) } }
fn kept_sum() -> Int64 { let mut t = 0L; for s in KEEP { t = t * 7L + s.h + s.n.to_int64() }; t }
fn kept_poke(k : Int64) -> Unit { for s in KEEP { s.h = s.h + k; s.n = s.n + 1 } }
fn pair(a : S, b : S) -> Int64 { let x = a.h; a.h = a.h + 1L; b.h = b.h * 2L; x + a.h + b.h }
fn ro(s : S, d : Int) -> Int64 { let mut i = 0; let mut t = 0L; while i < d { t = t * 3L + s.h; i = i + 1 }; t }
fn continue_marker(p : S) -> Unit { p.b = !p.b }
fn f_store(p : S, n : Int) -> Int64 {
  let mut i = 0
  while i < n { p.h = p.h + 3L; i = i + 1 }
  keep(p)
  let mut j = 0
  while j < n { p.h = p.h * 2L + 1L; p.n = p.n + 1; j = j + 1 }
  let a = kept_sum()
  p.h = p.h + 5L
  kept_poke(11L)
  a * 31L + p.h + p.n.to_int64()
}
fn f_loopcall(p : S, n : Int) -> Int64 {
  let mut i = 0
  let mut acc = 0L
  while i < n {
    let mut j = 0
    while j < 3 { p.h = p.h * 3L + 1L; j = j + 1 }
    if i == 1 { keep(p) } else if i == 2 { acc = acc + ro(p, 2); continue_marker(p) } else { p.poke(9L) }
    p.n = p.n + 1
    i = i + 1
  }
  acc + p.h
}
fn f_pair(p : S, n : Int) -> Int64 {
  let mut i = 0
  let mut acc = 0L
  while i < n { p.h = p.h + 1L; i = i + 1 }
  acc = acc + pair(p, p)
  while i > 0 { p.h = p.h + 2L; i = i - 1 }
  acc = acc * 100L + pair(p, p) + p.h
  acc
}
fn f_trait[T : Visit](p : S, t : T, n : Int) -> Int64 {
  let mut i = 0
  let mut acc = 0L
  while i < n {
    let mut j = 0
    while j < 4 { p.h = p.h + 1L; j = j + 1 }
    acc = acc + t.visit(p)
    i = i + 1
  }
  acc + p.h
}
fn f_cb(p : S, c : CB, n : Int) -> Int64 {
  let mut i = 0
  while i < n { p.h = p.h + 1L; i = i + 1 }
  (c.f)(p)
  while i > 0 { p.h = p.h * 2L; i = i - 1 }
  (c.f)(p)
  p.h
}
fn rec(p : S, d : Int) -> Int64 {
  let mut i = 0
  while i < d { p.h = p.h + 1L; i = i + 1 }
  if d > 0 {
    let r = rec(p, d - 1)
    let mut j = 0
    while j < d { p.h = p.h + r % 5L; j = j + 1 }
    rec(p, d - 2) + p.h
  } else { p.h }
}
fn tco(p : S, d : Int, acc : Int64) -> Int64 {
  let mut i = 0
  while i < 3 { p.h = p.h + 1L; i = i + 1 }
  if d <= 0 { return acc + p.h }
  tco(p, d - 1, acc * 3L + p.h)
}
fn ret_then(p : S, n : Int) -> Int {
  let mut i = 0
  while i < n { p.h = p.h + 1L; if p.h == 7L { keep(p); return i * 10 }; i = i + 1 }
  p.poke(100L)
  return i
}
fn ret_mentions(p : S, n : Int) -> Int64 {
  let mut i = 0
  while i < n { p.h = p.h + 1L; if p.h == 7L { p.poke(50L); return p.h * 10L }; i = i + 1 }
  p.poke(100L)
  return p.h + p.n.to_int64()
}
fn some_arg(p : S, n : Int) -> Int64 {
  let mut i = 0
  while i < n { p.h = p.h + 1L; i = i + 1 }
  opt_bump(Some(p))
  p.h
}
fn opt_bump(o : Option[S]) -> Unit { match o { Some(s) => s.h = s.h + 1000L; None => () } }
fn args_mix(p : S, n : Int) -> Int64 {
  let mut i = 0
  let mut acc = 0L
  while i < n {
    p.h = p.h + 1L
    if i == 2 { acc = acc + three(p, p.h, p.h * 2L) }
    i = i + 1
  }
  while i > 0 { p.h = p.h + 1L; i = i - 1 }
  acc * 1000L + p.h
}
fn three(s : S, a : Int64, b : Int64) -> Int64 { s.h = s.h + 100L; s.h * 10000L + a * 100L + b }
pub fn main(w : World) -> Unit {
  let out = fn(k : String, v : Int64, s : S) -> Unit { io_println(w, k + "=" + v.to_string() + " h=" + s.h.to_string() + " n=" + s.n.to_string() + " b=" + (if s.b { "t" } else { "f" }) + " keep=" + kept_sum().to_string()) }
  let a = mk(1); out("store", f_store(a, 5), a); out("store2", f_store(a, 3), a)
  let b = mk(2); out("loopcall", f_loopcall(b, 6), b)
  let c = mk(3); out("pair", f_pair(c, 4), c)
  let d = mk(4); out("trait", f_trait(d, V1::{ k: 5L }, 4), d)
  let e = mk(5); out("cb", f_cb(e, CB::{ f: fn(s : S) -> Unit { s.h = s.h + 7L; s.n = s.n + 1; e.b = !e.b } }, 3), e)
  let f = mk(6); out("rec", rec(f, 5), f)
  let g = mk(7); out("tco", tco(g, 6, 1L), g)
  let h = mk(8); out("ret_then", ret_then(h, 20).to_int64(), h); let h2 = mk(8); out("ret_then2", ret_then(h2, 3).to_int64(), h2)
  let i = mk(9); out("ret_mentions", ret_mentions(i, 20), i); let i2 = mk(9); out("ret_mentions2", ret_mentions(i2, 3), i2)
  let j = mk(10); out("some_arg", some_arg(j, 4), j)
  let k = mk(11); out("args_mix", args_mix(k, 5), k)
}
P11N4
cat > "$TMP_DIR/c11_n6.pion" <<'P11N6'
struct S { mut h : Int64; mut n : Int; mut b : Bool }
struct Row { name : String; k : Int }
let LOG : Array[Int64] = []
fn t2(s : S, k : Int) -> (Int, Int64) { s.h = s.h + k.to_int64(); (k + 1, s.h) }
fn t3(s : S, k : Int) -> (Int, Int, Int64) { s.h = s.h * 2L + 1L; (k + 1, k + 2, s.h) }
fn t5(s : S, k : Int) -> (Int, Int, Int64, Bool, UInt64) { s.h = s.h * 2L + 1L; s.n = s.n + k; (k + 1, k + 2, s.h, s.b, s.h.to_uint64() + 7UL) }
fn trc(s : S, k : Int) -> (String, Array[Int], Row, Int64) { s.h = s.h + 5L; s.b = !s.b; ("x" + k.to_string(), [k, k + 1], Row::{ name: "r" + s.h.to_string(), k }, s.h) }
fn tnest(s : S, k : Int) -> ((Int, Int64), String) { s.h = s.h + 1L; ((k, s.h), "n" + s.h.to_string()) }
fn res(s : S, k : Int) -> Result[(Int, Int, Int64), String] { s.h = s.h + 1L; if k > 6 { Err("k" + k.to_string()) } else { Ok((k + 1, k + 3, s.h)) } }
fn u2(p : S, n : Int) -> Int64 {
  let mut i = 0; let mut acc = 0L
  while i < n { let mut j = 0; while j < 3 { p.h = p.h + 1L; j = j + 1 }; let (a, b) = t2(p, i); acc = acc * 3L + a.to_int64() + b + p.h; i = i + 1 }
  acc
}
fn u3(p : S, n : Int) -> Int64 {
  let mut i = 0; let mut acc = 0L
  while i < n {
    while p.h < 50L { p.h = p.h * 2L + 1L }
    let (a, b, c) = t3(p, i)
    p.h = p.h % 40L + a.to_int64() + b.to_int64()
    if c == 101L { return acc + p.h }
    i = a; acc = acc * 3L + c + p.h
  }
  acc
}
fn u5(p : S, n : Int) -> Int64 {
  let mut i = 0; let mut acc = 0L
  while i < n {
    let mut j = 0; while j < 4 { p.h = p.h + 1L; p.n = p.n + 1; j = j + 1 }
    let (a, _, c, d, e) = t5(p, i)
    LOG.push(p.h)
    acc = acc * 5L + a.to_int64() + c + (if d { 1L } else { 0L }) + e.to_int64() + p.n.to_int64()
    p.b = p.h % 2L == 0L; i = i + 1
  }
  acc
}
fn urc(p : S, n : Int) -> String {
  let mut i = 0; let sb = StringBuilder::new()
  while i < n {
    let mut j = 0; while j < 4 { p.h = p.h + 1L; j = j + 1 }
    let (s, xs, r, h) = trc(p, i); p.h = p.h + h
    sb.write_string(s + r.name + xs[1].to_string() + p.h.to_string() + (if p.b { "T" } else { "F" })); i = i + 1
  }
  sb.to_string()
}
fn unest(p : S, n : Int) -> String {
  let mut i = 0; let sb = StringBuilder::new()
  while i < n {
    let mut j = 0; while j < 4 { p.h = p.h + 1L; j = j + 1 }
    let (kh, s) = tnest(p, i); let (k, h) = kh
    sb.write_string(s + (h + k.to_int64() + p.h).to_string())
    let t = tnest(p, i); let (kh2, s2) = t; let (k2, h2) = kh2
    sb.write_string(s2 + (h2 + k2.to_int64() + p.h + (t.0).1).to_string()); i = i + 1
  }
  sb.to_string()
}
fn ures(p : S, n : Int) -> Result[Int64, String] {
  let mut i = 0; let mut acc = 0L
  while i < n {
    let mut j = 0; while j < 4 { p.h = p.h + 1L; j = j + 1 }
    let (a, b, h) = res(p, i)?; p.h = p.h + a.to_int64()
    acc = acc * 3L + h + b.to_int64() + p.h; i = i + 1
  }
  Ok(acc)
}
fn ulast(p : S, n : Int) -> Int64 {
  let mut i = 0; while i < n { p.h = p.h + 1L; i = i + 1 }
  let (a, b, c) = t3(p, i); return a.to_int64() * 100L + b.to_int64() * 10L + c
}
fn uloopend(p : S, n : Int) -> Int64 {
  let mut i = 0; let mut x = 0; let mut y = 0L
  while i < n { p.h = p.h + 1L; i = i + 1; if i % 2 == 0 { let (a, b, c) = t3(p, i); x = x + a + b; y = c } }
  while i > 0 { p.h = p.h + 1L; i = i - 1 }
  p.h + x.to_int64() + y
}
fn mk() -> S { S::{ h: 1L, n: 0, b: false } }
pub fn main(w : World) -> Unit {
  let out = fn(k : String, v : String, s : S) -> Unit { io_println(w, k + "=" + v + " h=" + s.h.to_string() + " n=" + s.n.to_string() + " b=" + (if s.b { "t" } else { "f" })) }
  let a = mk(); out("u2", u2(a, 5).to_string(), a)
  let b = mk(); out("u3", u3(b, 9).to_string(), b)
  let c = mk(); out("u5", u5(c, 6).to_string(), c)
  let d = mk(); out("urc", urc(d, 5), d)
  let e = mk(); out("unest", unest(e, 4), e)
  let f = mk(); out("ures", (match ures(f, 5) { Ok(v) => "ok" + v.to_string(); Err(m) => "err" + m }), f)
  let g = mk(); out("ures2", (match ures(g, 12) { Ok(v) => "ok" + v.to_string(); Err(m) => "err" + m }), g)
  let h = mk(); out("ulast", ulast(h, 5).to_string(), h)
  let i = mk(); out("uloopend", uloopend(i, 7).to_string(), i)
  let mut t = 0L; for v in LOG { t = t * 3L + v }; io_println(w, "log=" + t.to_string())
}
P11N6
cat > "$TMP_DIR/c11_g1b.pion" <<'P11G1B'
struct S { mut h : Int64; mut n : Int; tag : Int }
struct Box { s : S; mut k : Int }
#thread_local
let G : S = S::{ h: 0L, n: 0, tag: 5 }
#thread_local
let REG : Array[S] = []
fn wr(k : Int) -> Int { let mut j = 0; while j < 2 { G.h = G.h * 3L + k.to_int64(); G.n = G.n + 1; j = j + 1 }; G.n }
fn wrreg(k : Int) -> Int { let mut j = 0; while j < 1 { if REG.length() > 0 { REG[0].h = REG[0].h + k.to_int64(); REG[0].n = REG[0].n * 2 }; j = j + 1 }; k }
fn wrbox(b : Box) -> Unit { let mut j = 0; while j < 1 { b.s.h = b.s.h - 7L; b.s.n = b.s.n + 100; b.k = b.k + 1; j = j + 1 } }
fn keep(s : S) -> Unit { let mut j = 0; while j < 1 { REG.clear(); REG.push(s); j = j + 1 } }
trait T1 { fn go(self : Self, k : Int) -> Int }
impl T1 for Box { fn go(self : Box, k : Int) -> Int { let mut j = 0; while j < 1 { self.s.h = self.s.h + 1000L; self.s.n = self.s.n + k; j = j + 1 }; self.s.n } }
fn glob(p : S, n : Int) -> Int64 {
  let mut i = 0; while i < n { p.h = p.h + 1L; p.n = p.n + 1; i = i + 1 }
  let a = wr(4)
  while i < 2 * n { p.h = p.h + 1L; p.n = p.n + p.tag; i = i + 1 }
  p.h * 100L + p.n.to_int64() + a.to_int64()
}
fn outer(p : S, n : Int) -> Int64 {
  let mut i = 0; let mut acc = 0
  while i < n {
    let mut j = 0; while j < 3 { p.h = p.h * 2L + j.to_int64(); p.n = p.n + 1; j = j + 1 }
    if i % 2 == 0 { acc = acc + wr(i) }
    if p.n > 40 { break }
    if i == 3 { i = i + 2; continue }
    i = i + 1
  }
  p.h + p.n.to_int64() * 1000L + acc.to_int64()
}
fn reg(p : S, n : Int) -> Int64 {
  let mut i = 0; while i < n { p.h = p.h + 2L; p.n = p.n + 1; i = i + 1 }
  keep(p)
  while i < 2 * n { p.h = p.h + 2L; p.n = p.n + 1; i = i + 1 }
  let z = wrreg(9); p.h * 7L + p.n.to_int64() + z.to_int64()
}
fn boxed(p : S, b : Box, n : Int) -> Int64 {
  let mut i = 0; while i < n { p.h = p.h + 2L; p.n = p.n + 1; i = i + 1 }
  wrbox(b); let r = p.h; b.k = b.k + 1
  while i < 2 * n { p.h = p.h + 2L; p.n = p.n + 1; i = i + 1 }
  let g = b.go(3); r * 13L + p.h * 7L + p.n.to_int64() + g.to_int64()
}
fn cb(p : S, f : (Int) -> Int, n : Int) -> Int64 {
  let mut i = 0; while i < n { p.h = p.h + 2L; p.n = p.n + 1; i = i + 1 }
  let g = f(2); let u = p.h
  while i < 3 * n { p.h = p.h + 1L; p.n = p.n + g; i = i + 1 }
  u + p.h * 3L + p.n.to_int64()
}
fn early(p : S, n : Int) -> Option[Int64] {
  let mut i = 0; while i < n { p.h = p.h + 1L; p.n = p.n + 1; if p.n == 7 { return Some(p.h) }; i = i + 1 }
  if wr(1) > 1000 { return None }; Some(p.h + p.n.to_int64())
}
fn q(k : Int) -> Result[Int, String] { let mut j = 0; while j < 1 { G.h = G.h + 50L; j = j + 1 }; if k > 3 { Err("k" + k.to_string()) } else { Ok(k) } }
fn quest(p : S, n : Int) -> Result[Int64, String] {
  let mut i = 0; while i < n { p.h = p.h + 1L; p.n = p.n + 1; i = i + 1 }
  let a = q(n)?
  while i < 2 * n { p.h = p.h + 1L; p.n = p.n + 1; i = i + 1 }
  Ok(p.h + a.to_int64())
}
fn st() -> String { G.h.to_string() + "/" + G.n.to_string() }
pub fn main(w : World) -> Unit {
  io_println(w, "glob " + glob(G, 5).to_string() + " " + st())
  io_println(w, "outer " + outer(G, 9).to_string() + " " + st())
  io_println(w, "reg " + reg(G, 4).to_string() + " " + st())
  let b = Box::{ s: G, k: 1 }
  io_println(w, "boxed " + boxed(G, b, 4).to_string() + " " + st() + " " + b.k.to_string())
  io_println(w, "cb " + cb(G, fn(x : Int) -> Int { wr(x) }, 3).to_string() + " " + st())
  G.n = 3
  io_println(w, "early " + early(G, 9).unwrap_or(-1L).to_string() + " " + st())
  io_println(w, "early2 " + early(G, 9).unwrap_or(-1L).to_string() + " " + st())
  for k in [2, 5] { match quest(G, k) { Ok(v) => io_println(w, "quest ok " + v.to_string() + " " + st()); Err(e) => io_println(w, "quest err " + e + " " + st()) } }
  let o = S::{ h: 1L, n: 1, tag: 2 }
  io_println(w, "other " + glob(o, 5).to_string() + " " + o.h.to_string() + " " + st())
}
P11G1B
cat > "$TMP_DIR/c11_n5b.pion" <<'P11N5B'
struct S { mut h : Int64; mut n : Int64 }
struct Slot { mut s : S; mut o : Option[S] }
struct Own { s : S; k : Int }
let ARR : Array[S] = []
let SLOT : Slot = Slot::{ s: S::{ h: 0L, n: 0L }, o: None }
let TAB : Map[Int, S] = Map([])
let FRESH : Array[S] = []
fn drop_arr() -> Unit { let mut k = 0; while k < 1 { ARR.clear(); refill(); k = k + 1 } }
fn drop_arr_with(s : S) -> Unit { let mut k = 0; while k < 1 { s.n = s.n + 1L; ARR.clear(); refill(); k = k + 1 } }
fn drop_slot() -> Unit { let mut k = 0; while k < 1 { SLOT.s = S::{ h: 777L, n: 1L }; SLOT.o = None; refill(); k = k + 1 } }
fn drop_tab() -> Unit { let mut k = 0; while k < 1 { TAB.clear(); refill(); k = k + 1 } }
fn refill() -> Unit { let mut i = 0; while i < 8 { FRESH.push(S::{ h: 5000L + i.to_int64(), n: 9L }); i = i + 1 } }
fn noop() -> Unit { let mut k = 0; while k < 1 { if FRESH.length() > 100000 { FRESH.clear() }; k = k + 1 } }
fn sum() -> Int64 { let mut t = 0L; for s in FRESH { t = t * 3L + s.h + s.n }; FRESH.clear(); t }
fn by_arr(p : S, n : Int, never : Bool) -> Int64 { let mut i = 0; while i < n { p.h = p.h + 1L; p.n = p.n + 2L; i = i + 1 }; let r = p.h; drop_arr(); noop(); r }
fn by_arr_with(p : S, n : Int, never : Bool) -> Int64 { let mut i = 0; while i < n { p.h = p.h + 1L; p.n = p.n + 2L; i = i + 1 }; let r = p.h; drop_arr_with(p); noop(); r }
fn by_slot(p : S, n : Int, never : Bool) -> Int64 { let mut i = 0; while i < n { p.h = p.h + 1L; p.n = p.n + 2L; i = i + 1 }; let r = p.h; drop_slot(); noop(); if never { p.h = 0L }; r }
fn by_tab(p : S, n : Int, never : Bool) -> Int64 { let mut i = 0; while i < n { p.h = p.h + 1L; p.n = p.n + 2L; i = i + 1 }; let r = p.h; drop_tab(); let mut j = 0; while j < n { if never { p.h = p.h + 1L; p.n = p.n * 2L }; noop(); j = j + 1 }; r }
fn by_pop(p : S, xs : Array[Own], n : Int) -> Int { let mut i = 0; while i < n { p.h = p.h + 1L; i = i + 1 }; xs.clear(); let mut j = 0; let ys : Array[Int64] = []; while j < 16 { ys.push(j.to_int64()); j = j + 1 }; ys.length() + i }
fn by_set(p : S, xs : FixedArray[Own], o : Own, n : Int) -> Int { let mut i = 0; while i < n { p.h = p.h + 1L; i = i + 1 }; xs[0] = o; let b = Bytes::new(32); b[3] = 7.to_byte(); b.length() + i }
fn by_trunc(p : S, xs : Array[Own], n : Int) -> Int { let mut i = 0; while i < n { p.h = p.h + 1L; xs.truncate(0); i = i + 1 }; let b = Bytes::new(16); b.length() + i }
pub fn main(w : World) -> Unit {
  let never = FRESH.length() > 5
  ARR.push(S::{ h: 1L, n: 2L }); io_println(w, "arr[0] " + by_arr(ARR[0], 4, never).to_string() + " " + sum().to_string())
  ARR.push(S::{ h: 1L, n: 2L }); { let s = ARR[0]; let r = by_arr(s, 4, never); io_println(w, "let " + r.to_string() + " " + sum().to_string()) }
  ARR.push(S::{ h: 3L, n: 2L }); let mut t = 0L; for s in ARR { t = t + by_arr(s, 4, never); break }; io_println(w, "for " + t.to_string() + " " + sum().to_string())
  io_println(w, "slot.s " + by_slot(SLOT.s, 4, never).to_string() + " " + sum().to_string())
  SLOT.o = Some(S::{ h: 4L, n: 2L }); match SLOT.o { Some(s) => io_println(w, "slot.o " + by_slot(s, 4, never).to_string() + " " + sum().to_string()); None => () }
  TAB.set(1, S::{ h: 6L, n: 2L }); match TAB.get(1) { Some(s) => io_println(w, "tab " + by_tab(s, 4, never).to_string() + " " + sum().to_string()); None => () }
  ARR.push(S::{ h: 1L, n: 2L }); io_println(w, "with p " + by_arr_with(ARR[0], 4, never).to_string() + " " + sum().to_string())
  io_println(w, "temp " + by_arr(S::{ h: 8L, n: 1L }, 4, never).to_string() + " " + sum().to_string())
  let xs = [Own::{ s: S::{ h: 1L, n: 1L }, k: 1 }]; io_println(w, "pop " + by_pop(xs[0].s, xs, 5).to_string() + " " + xs.length().to_string())
  let fa = FixedArray::make(1, Own::{ s: S::{ h: 1L, n: 1L }, k: 1 }); io_println(w, "set " + by_set(fa[0].s, fa, Own::{ s: S::{ h: 9L, n: 1L }, k: 2 }, 5).to_string() + " " + fa[0].s.h.to_string())
  let zs = [Own::{ s: S::{ h: 1L, n: 1L }, k: 1 }]; io_println(w, "trunc " + by_trunc(zs[0].s, zs, 5).to_string() + " " + zs.length().to_string())
}
P11N5B
cat > "$TMP_DIR/c11_n4.exp" <<'E4'
store=17553 h=559 n=6 b=f keep=565
store2=1135469 h=4578 n=11 b=f keep=36712
loopcall=160049 h=15709 n=6 b=t keep=272699
pair=3046 h=42 n=0 b=f keep=272699
trait=579 h=211 n=4 b=f keep=272699
cb=95 h=95 n=2 b=f keep=272699
rec=228 h=57 n=0 b=f keep=272699
tco=2744 h=22 n=0 b=f keep=272699
ret_then=50 h=7 n=0 b=f keep=7
ret_then2=3 h=104 n=0 b=f keep=7
ret_mentions=570 h=57 n=0 b=f keep=7
ret_mentions2=104 h=104 n=0 b=f keep=7
some_arg=1005 h=1005 n=0 b=f keep=7
args_mix=1040408111 h=111 n=0 b=f keep=7
E4
cat > "$TMP_DIR/c11_n6.exp" <<'E6'
u2=1659 h=26 n=0 b=f
u3=1525977 h=54 n=0 b=f
u5=190134 h=631 n=39 b=f
urc=x0r10120Tx1r29258Fx2r673134Tx3r1434286Fx4r2955590T h=590 n=0 b=t
unest=n612n721n1225n1340n1838n1959n2451n2578 h=25 n=0 b=f
ures=ok2796 h=41 n=0 b=f
ures2=errk7 h=69 n=0 b=f
ulast=683 h=13 n=0 b=f
uloopend=127 h=51 n=0 b=f
log=10024
E6
cat > "$TMP_DIR/c11_g1b.exp" <<'EG'
glob 6639 66/32
outer 2803302 2758220/45
reg 19307830 2758245/106
boxed 55172410 2759254/217 3
cb 99334964 24833354/1554
early 24833358 24833358/7
early2 223500325 223500307/18
quest ok 223500363 223500361/22
quest err k5 223500416/27
other 1145 11 2011503760/29
EG
cat > "$TMP_DIR/c11_n5b.exp" <<'EN'
arr[0] 5 16431156
let 5 16431156
for 7 16431156
slot.s 4 16431156
slot.o 8 16431156
tab 10 16431156
with p 5 16431156
temp 12 16431156
pop 21 0
set 37 9
trunc 21 0
EN
for EX in n4 n6 g1b n5b; do
  for MODE in "" "--release"; do
    TAG="${MODE#--}"; TAG="${TAG:-dev}"
    PION_CACHE_DIR="$CAS_C11" "$PIONC" build $MODE -o "$TMP_DIR/c11_${EX}_$TAG" "$TMP_DIR/c11_${EX}.pion"
    "$TMP_DIR/c11_${EX}_$TAG" > "$TMP_DIR/c11_${EX}.got"
    diff -u "$TMP_DIR/c11_${EX}.exp" "$TMP_DIR/c11_${EX}.got"
    if [ -f "$TMP_DIR/libpionrt_asan.a" ]; then
      PION_CACHE_DIR="$CAS_C11" "$PIONC" build $MODE --emit-staticlib "$TMP_DIR/libc11_${EX}_$TAG.a" "$TMP_DIR/c11_${EX}.pion"
      "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libc11_${EX}_$TAG.a" -Wl,--no-whole-archive "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c11_${EX}_asan_$TAG" 2>/dev/null \
        || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libc11_${EX}_$TAG.a" "$TMP_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/c11_${EX}_asan_$TAG"
      ASAN_EX_OPTS="detect_leaks=1:free_fill_byte=221:max_free_fill_size=65536"
      if [ "$(uname -s)" = "Darwin" ]; then ASAN_EX_OPTS="detect_leaks=0:free_fill_byte=221:max_free_fill_size=65536"; fi
      ASAN_OPTIONS="$ASAN_EX_OPTS" "$TMP_DIR/c11_${EX}_asan_$TAG" > "$TMP_DIR/c11_${EX}.got"
      diff -u "$TMP_DIR/c11_${EX}.exp" "$TMP_DIR/c11_${EX}.got"
    fi
    if command -v node >/dev/null 2>&1; then
      PION_CACHE_DIR="$CAS_C11" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/c11_${EX}_$TAG.wasm" "$TMP_DIR/c11_${EX}.pion"
      node "$WASM_RT" "$TMP_DIR/c11_${EX}_$TAG.wasm" > "$TMP_DIR/c11_${EX}.got"
      diff -u "$TMP_DIR/c11_${EX}.exp" "$TMP_DIR/c11_${EX}.got"
    fi
  done
  echo "p96 Case 11 $EX OK (native/ASan/wasm32 dev+release)"
done
echo "p96 Case 11 OK (writeback-safe mut POD param SROA, Eq, canon, Wasm32 trap+OOM, n4/n6/g1b/n5b, global/xpkg alias, cold Err, ctrl)"
