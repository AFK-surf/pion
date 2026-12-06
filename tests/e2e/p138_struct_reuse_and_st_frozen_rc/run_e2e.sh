#!/bin/sh
# End-to-end verification for PR C (`pionc-v0.34`):
#   1. Perceus in-place reuse for dead / self-reassigned / temporary native
#      non-generic struct updates (`Struct::{ ..d0, ... }`), including
#      self-swap, self-referential escape, shared rc>1 fallback, frozen
#      fallback, drop_fn==0 -> non-null upgrade fallback, mutable-field
#      evaluation-order preservation, and early-exit inside overrides.
#   2. Single-threaded frozen-object fast paths in `pion_rc_mask` and
#      `pion_rc_freeze` (plus multithreaded TSan verification).
#   3. ASan/LSan, TSan, `--profile=alloc,rc` (`inuse=0`), `PION_J2_DISABLE=struct_reuse`,
#      and Wasm32 parity.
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

echo "=== E2E: p138_struct_reuse_and_st_frozen_rc ==="

cat > "$TMP_DIR/p138.pion" <<'PION'
struct Style {
  w : Double
  h : Double
  pad : Double
  gap : Double
  a : String
  b : String
  c : Option[String]
  d : Option[String]
  e : Option[String]
  f : Option[String]
}

struct MutOrder {
  mut x : Int
  mut y : Int
  label : String
}

struct ChainNode {
  tag : String
  next : Option[ChainNode]
}

struct Holder {
  items : Array[Style]
}

struct StrPair {
  a : String
  b : String
}

fn StrPair::replace_self(mut self : StrPair) -> String {
  self = StrPair::{ a: "rep_a", b: "rep_b" }
  "override_a"
}

fn MutOrder::set_x(self : MutOrder, v : Int) -> Unit {
  self.x = v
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

fn make_wide70(seed : Int) -> Wide70 {
  let p = "w_" + seed.to_string()
  Wide70::{
    f0: p + "_0", f1: 1, f2: 2, f3: 3, f4: 4, f5: 5, f6: 6, f7: 7, f8: 8, f9: 9,
    f10: 10, f11: 11, f12: 12, f13: 13, f14: 14, f15: 15, f16: 16, f17: 17, f18: 18, f19: 19,
    f20: 20, f21: 21, f22: 22, f23: 23, f24: 24, f25: 25, f26: 26, f27: 27, f28: 28, f29: 29,
    f30: 30, f31: 31, f32: 32, f33: 33, f34: 34, f35: 35, f36: 36, f37: 37, f38: 38, f39: 39,
    f40: 40, f41: 41, f42: 42, f43: 43, f44: 44, f45: 45, f46: 46, f47: 47, f48: 48, f49: 49,
    f50: 50, f51: 51, f52: 52, f53: 53, f54: 54, f55: 55, f56: 56, f57: 57, f58: 58, f59: 59,
    f60: 60, f61: 61, f62: p + "_62", f63: p + "_63", f64: p + "_64", f65: 65, f66: 66, f67: 67, f68: 68, f69: p + "_69",
  }
}

fn make_style(seed : Int) -> Style {
  let p = "s_" + seed.to_string()
  Style::{
    w: seed.to_double(),
    h: 10.0,
    pad: 2.0,
    gap: 4.0,
    a: p + "_a",
    b: p + "_b",
    c: Some(p + "_c"),
    d: Some(p + "_d"),
    e: Option::None,
    f: Option::None,
  }
}

// 1. Dead local update reading own fields + conditional override.
fn test_dead_local(seed : Int, flag : Bool) -> Int {
  let d0 = make_style(seed)
  let d1 = Style::{
    ..d0,
    w: d0.w + 5.0,
    h: if flag { d0.h + 2.0 } else { d0.h + 1.0 },
  }
  if d1.w == seed.to_double() + 5.0 &&
    d1.h == 12.0 &&
    d1.a == "s_" + seed.to_string() + "_a" &&
    d1.b == "s_" + seed.to_string() + "_b" {
    10
  } else {
    0
  }
}

// 2. Self-reassignment loop: 64 scalar + RC updates reuse 1 unique heap struct.
fn test_self_assign_loop(seed : Int) -> Int {
  let mut s = make_style(seed)
  let mut i = 0
  while i < 64 {
    s = Style::{
      ..s,
      w: s.w + 1.0,
      a: "iter_" + i.to_string(),
      b: "b_" + i.to_string(),
    }
    i = i + 1
  }
  if s.w == seed.to_double() + 64.0 && s.a == "iter_63" && s.b == "b_63" {
    match s.c {
      Some(cv) => if cv == "s_" + seed.to_string() + "_c" { 20 } else { 0 }
      None => 0
    }
  } else {
    0
  }
}

// 3. Chained owned temporary updates.
fn test_chained_temp(seed : Int) -> Int {
  let s = Style::{
    ..Style::{ ..make_style(seed), w: 99.0, a: "mid_" + seed.to_string() },
    h: 88.0,
    b: "end_" + seed.to_string(),
  }
  if s.w == 99.0 && s.h == 88.0 && s.a == "mid_" + seed.to_string() && s.b == "end_" + seed.to_string() {
    15
  } else {
    0
  }
}

// 4. Adversarial self-swap of RC fields (`a: d0.b, b: d0.a`) must NOT UAF old strings.
fn test_self_swap(seed : Int) -> Int {
  let d0 = make_style(seed)
  let d1 = Style::{ ..d0, a: d0.b, b: d0.a }
  if d1.a == "s_" + seed.to_string() + "_b" && d1.b == "s_" + seed.to_string() + "_a" {
    12
  } else {
    0
  }
}

// 5. Adversarial self-referential escape (`next: Some(d0)` -> rc becomes 2 -> must allocate).
fn test_self_ref_escape(seed : Int) -> Int {
  let d0 = ChainNode::{ tag: "root_" + seed.to_string(), next: Option::None }
  let d1 = ChainNode::{ ..d0, tag: "child_" + seed.to_string(), next: Some(d0) }
  match d1.next {
    Some(parent) =>
      if d1.tag == "child_" + seed.to_string() && parent.tag == "root_" + seed.to_string() {
        14
      } else {
        0
      }
    None => 0
  }
}

// 6. Shared `rc == 2` must take `@su_alloc` fallback and NOT mutate `alias`.
fn test_shared_no_clobber(seed : Int) -> Int {
  let d0 = make_style(seed)
  let alias = d0
  let d1 = Style::{ ..d0, w: 777.0, a: "updated_" + seed.to_string() }
  if alias.w == seed.to_double() &&
    alias.a == "s_" + seed.to_string() + "_a" &&
    d1.w == 777.0 &&
    d1.a == "updated_" + seed.to_string() {
    16
  } else {
    0
  }
}

// 7. Static-null (`drop_fn == 0`) upgraded to non-null RC field must take `@su_alloc`
//    so destructor runs cleanly and `--profile=alloc` stays balanced (`inuse=0`).
struct AllOpt {
  x : Int
  p0 : Option[String]
  p1 : Option[String]
}

fn test_null_drop_upgrade(seed : Int) -> Int {
  let d0 = AllOpt::{ x: 1, p0: Option::None, p1: Option::None }
  let d1 = AllOpt::{ ..d0, p0: Some("up_" + seed.to_string()) }
  let d2 = AllOpt::{ ..d1, p1: Some("up2_" + seed.to_string()) }
  match (d2.p0, d2.p1) {
    (Some(v0), Some(v1)) =>
      if v0 == "up_" + seed.to_string() && v1 == "up2_" + seed.to_string() { 18 } else { 0 }
    _ => 0
  }
}

// 8. Evaluation-order preservation: override mutates non-overridden `mut` field.
fn test_mut_eval_order(seed : Int) -> Int {
  let m = MutOrder::{ x: 1, y: 2, label: "mo_" + seed.to_string() }
  let m2 = MutOrder::{ ..m, y: { m.x = 99; 20 } }
  if m2.x == 1 && m2.y == 20 && m2.label == "mo_" + seed.to_string() {
    19
  } else {
    0
  }
}

// 9. Early exit (`return` / `break`) inside override must not leak or double-free base.
fn test_early_return_in_override(seed : Int, bail : Bool) -> Int {
  let mut s = make_style(seed)
  let mut i = 0
  while i < 3 {
    s = Style::{
      ..s,
      a: if bail && i == 1 { break } else { "ok_" + i.to_string() },
    }
    i = i + 1
  }
  let d0 = make_style(seed + 10)
  let d1 = Style::{
    ..d0,
    a: if bail { return if s.a == "ok_0" { 21 } else { 0 } } else { "kept" },
  }
  if d1.a == "kept" { 22 } else { 0 }
}

// 10. Single-threaded frozen-object `pion_rc_freeze` + `pion_rc_mask` hot paths
//     (adopting structs into a frozen container while `g_pion_mt == 0`,
//      cloning/updating/dropping frozen structs, then releasing the container).
fn test_st_frozen_rc(seed : Int) -> Int {
  let mx : Mutex[Holder] = Mutex::new(Holder::{ items: [] })
  let h = mx.lock()
  let mut i = 0
  while i < 16 {
    let st = make_style(seed + i)
    h.items.push(st)
    i = i + 1
  }
  // Spread-updating a frozen struct must take `@su_alloc` without corrupting frozen copy.
  let fr = h.items[0]
  let updated = Style::{ ..fr, w: 555.0, a: "fr_new" }
  let ok_fr = fr.w == seed.to_double() &&
    fr.a == "s_" + seed.to_string() + "_a" &&
    updated.w == 555.0 &&
    updated.a == "fr_new"
  // Drop all frozen structs via `clear()` (exercises `pion_rc_dec_mask` on frozen children).
  h.items.clear()
  mx.unlock()
  if ok_fr { 25 } else { 0 }
}

// 12a. Adversarial: `mut self` method replacing base inside SAssign override must NOT reuse/UAF/leak.
fn test_mut_self_replace_assign(seed : Int) -> Int {
  let mut s = StrPair::{ a: "old_a_" + seed.to_string(), b: "old_b_" + seed.to_string() }
  s = StrPair::{ ..s, a: s.replace_self() }
  if s.a == "override_a" && s.b == "old_b_" + seed.to_string() { 7 } else { 0 }
}

// 12b. Adversarial: `mut self` method replacing base inside SReturn override must NOT reuse/UAF/leak.
fn mut_self_replace_ret_helper(seed : Int) -> StrPair {
  let mut s = StrPair::{ a: "ret_a_" + seed.to_string(), b: "ret_b_" + seed.to_string() }
  return StrPair::{ ..s, a: s.replace_self() }
}

fn test_mut_self_replace_return(seed : Int) -> Int {
  let r = mut_self_replace_ret_helper(seed)
  if r.a == "override_a" && r.b == "ret_b_" + seed.to_string() { 8 } else { 0 }
}

// 13. Adversarial: aliased setter mutating non-overridden `mut` field preserves SPEC §234 order.
fn test_mut_setter_alias(seed : Int) -> Int {
  let m = MutOrder::{ x: 1, y: 2, label: "ma_" + seed.to_string() }
  let alias = m
  let m2 = MutOrder::{ ..m, y: { alias.set_x(99); 20 } }
  if m2.x == 1 && m2.y == 20 && alias.x == 99 && m2.label == "ma_" + seed.to_string() { 9 } else { 0 }
}

// 14. Adversarial: >63-slot struct crossing 63-slot chunk boundary with cross-chunk RC self-swap.
fn test_wide70_cross_chunk_swap(seed : Int) -> Int {
  let d = make_wide70(seed)
  let d2 = Wide70::{
    ..d,
    f0: "new_0_" + seed.to_string(),
    f62: "new_62_" + seed.to_string(),
    f63: d.f64,
    f64: d.f63,
    f69: "new_69_" + seed.to_string(),
  }
  let p = "w_" + seed.to_string()
  if d2.f0 == "new_0_" + seed.to_string() &&
    d2.f62 == "new_62_" + seed.to_string() &&
    d2.f63 == p + "_64" &&
    d2.f64 == p + "_63" &&
    d2.f69 == "new_69_" + seed.to_string() &&
    d2.f61 == 61 {
    11
  } else {
    0
  }
}

pub fn main(world : World) -> Int {
  let mut total = 0
  total = total + test_dead_local(1, true)
  total = total + test_self_assign_loop(2)
  total = total + test_chained_temp(3)
  total = total + test_self_swap(4)
  total = total + test_self_ref_escape(5)
  total = total + test_shared_no_clobber(6)
  total = total + test_null_drop_upgrade(7)
  total = total + test_mut_eval_order(8)
  total = total + test_early_return_in_override(9, true)
  total = total + test_early_return_in_override(10, false)
  total = total + test_st_frozen_rc(11)
  total = total + test_mut_self_replace_assign(12)
  total = total + test_mut_self_replace_return(13)
  total = total + test_mut_setter_alias(14)
  total = total + test_wide70_cross_chunk_swap(15)

  // 11. Multithreaded TSan check: concurrent frozen struct drops + struct updates.
  let shared_arr = ImmArray::from_array([
    make_style(100),
    make_style(101),
    make_style(102),
    make_style(103),
  ])
  let ch : Channel[Int] = Channel::new(8)
  scope(world, fn(s : Scope) -> Unit {
    let mut w = 0
    while w < 4 {
      let wid = w
      spawn(s, fn() -> Unit {
        let base = shared_arr[wid]
        let u1 = Style::{ ..base, w: base.w + 1.0, a: "mt_" + wid.to_string() }
        let u2 = Style::{ ..u1, h: 42.0 }
        let ok = u2.w == (100 + wid).to_double() + 1.0 &&
          u2.h == 42.0 &&
          u2.a == "mt_" + wid.to_string() &&
          base.a == "s_" + (100 + wid).to_string() + "_a"
        ch.send(if ok { 5 } else { 0 })
      })
      w = w + 1
    }
  })
  let mut k = 0
  while k < 4 {
    match ch.recv() {
      Some(v) => total = total + v
      None => panic("missing mt result")
    }
    k = k + 1
  }
  io_println(world, "p138_ok:" + total.to_string())
  0
}
PION

# 1. Build dev + release native binaries and verify release SSA invariants.
"$PIONC" build -o "$TMP_DIR/p138_dev" "$TMP_DIR/p138.pion"
"$PIONC" build --release -o "$TMP_DIR/p138_rel" "$TMP_DIR/p138.pion"
PION_PIR=0 "$PIONC" build --release --emit-ssa "$TMP_DIR/p138_rel.ssa" "$TMP_DIR/p138.pion"

python3 - "$TMP_DIR/p138_rel.ssa" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
funcs = re.split(r'\n(?=export function |function )', ssa)
def get_fn(substr):
    for f in funcs:
        hdr = f.splitlines()[0] if f.splitlines() else ""
        if substr in hdr:
            return f
    raise AssertionError(f"missing function {substr}")

for name in ["test_dead_local", "test_self_assign_loop", "test_chained_temp", "test_self_swap", "test_wide70_cross_chunk_swap"]:
    body = get_fn(name)
    assert "@su_reuse_" in body, f"{name} must emit @su_reuse_:\n{body}"
    assert "@su_alloc_" in body, f"{name} must emit @su_alloc_:\n{body}"

w70 = get_fn("test_wide70_cross_chunk_swap")
assert "call $pion_rc_dec_mask(" in w70, f"test_wide70_cross_chunk_swap must batch chunk RC decs:\n{w70}"

for name in ["test_mut_eval_order", "test_mut_self_replace_assign", "mut_self_replace_ret_helper", "test_mut_setter_alias"]:
    fn_body = get_fn(name)
    assert "@su_reuse_" not in fn_body, f"{name} must NOT reuse:\n{fn_body}"
PY

DEV_OUT="$("$TMP_DIR/p138_dev")"
REL_OUT="$("$TMP_DIR/p138_rel")"
echo "p138_struct_reuse_and_st_frozen_rc -> dev=$DEV_OUT release=$REL_OUT"
[ "$DEV_OUT" = "p138_ok:247" ] || { echo "FAIL: unexpected dev output ($DEV_OUT)" >&2; exit 1; }
[ "$DEV_OUT" = "$REL_OUT" ] || { echo "FAIL: dev/release mismatch ($DEV_OUT vs $REL_OUT)" >&2; exit 1; }

# 1b. Verify PION_J2_DISABLE=struct_reuse CLI toggle on default PIR matches output,
#     and disables legacy @su_reuse_ on PION_PIR=0 SSA.
PION_J2_DISABLE=struct_reuse "$PIONC" build --release -o "$TMP_DIR/p138_noreuse" "$TMP_DIR/p138.pion"
PION_PIR=0 PION_J2_DISABLE=struct_reuse "$PIONC" build --release --emit-ssa "$TMP_DIR/p138_noreuse.ssa" "$TMP_DIR/p138.pion"
if grep -q "@su_reuse_" "$TMP_DIR/p138_noreuse.ssa"; then
  echo "FAIL: PION_J2_DISABLE=struct_reuse still emitted @su_reuse_" >&2
  exit 1
fi
NOREUSE_OUT="$("$TMP_DIR/p138_noreuse")"
[ "$NOREUSE_OUT" = "$REL_OUT" ] || { echo "FAIL: PION_J2_DISABLE=struct_reuse output mismatch ($NOREUSE_OUT vs $REL_OUT)" >&2; exit 1; }

# 2. ASan/LSan and TSan checks (fail closed when PION_REQUIRE_SANITIZERS=1).
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
TSAN_RT="${PION_TSAN_RT_LIB:-}"
if { [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; } || { [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; }; then
  "$PIONC" build --release --emit-obj "$TMP_DIR/p138.o" "$TMP_DIR/p138.pion"
fi
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$CC_BIN" -fsanitize=address "$TMP_DIR/p138.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p138_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p138_asan")"
  [ "$ASAN_OUT" = "$REL_OUT" ] || { echo "FAIL: asan mismatch ($ASAN_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p138_struct_reuse_and_st_frozen_rc ASan/LSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "p138_struct_reuse_and_st_frozen_rc ASan/LSan: skipped (no ASan runtime)"
fi

if [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; then
  "$CC_BIN" -fsanitize=thread "$TMP_DIR/p138.o" "$TSAN_RT" -lm -lpthread -o "$TMP_DIR/p138_tsan"
  TSAN_OUT="$(TSAN_OPTIONS="halt_on_error=1" "$TMP_DIR/p138_tsan")"
  [ "$TSAN_OUT" = "$REL_OUT" ] || { echo "FAIL: tsan mismatch ($TSAN_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p138_struct_reuse_and_st_frozen_rc TSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but TSan runtime archive is missing" >&2
  exit 1
else
  echo "p138_struct_reuse_and_st_frozen_rc TSan: skipped (no TSan runtime)"
fi

# 3. `--profile=alloc,rc --retained` exact RC & zero-leak check.
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  PROF_JSON="$("$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$TMP_DIR/p138.pion")"
  printf '%s' "$PROF_JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
m = d["managed"]
rc = d["rc"]
assert m["inuse_bytes"] == 0, f"expected inuse_bytes==0, got {m}"
assert m["inuse_count"] == 0, f"expected inuse_count==0, got {m}"
assert rc["inc"] > 0 and rc["dec"] > 0 and rc["destroy"] > 0, f"expected rc counts > 0, got {rc}"
print("p138_struct_reuse_and_st_frozen_rc profile=alloc,rc: OK (inuse=0 inc=%d dec=%d destroy=%d)" % (rc["inc"], rc["dec"], rc["destroy"]))
'
else
  echo "p138_struct_reuse_and_st_frozen_rc profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 4. Wasm32 parity (zero native @su_reuse_, identical output).
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/p138_wasm.ssa" -o "$TMP_DIR/p138.wasm" "$TMP_DIR/p138.pion"
  if grep -q "@su_reuse_" "$TMP_DIR/p138_wasm.ssa"; then
    echo "FAIL: wasm32 SSA must not emit native @su_reuse_" >&2
    exit 1
  fi
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p138.wasm")"
  [ "$WASM_OUT" = "$REL_OUT" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p138_struct_reuse_and_st_frozen_rc Wasm32: OK"
else
  echo "p138_struct_reuse_and_st_frozen_rc Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E p138_struct_reuse_and_st_frozen_rc"
