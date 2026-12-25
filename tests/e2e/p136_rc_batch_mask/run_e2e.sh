#!/bin/sh
# End-to-end verification for native bitmask batch RC (`pion_rc_inc_mask` /
# `pion_rc_dec_mask`) across `$pion_drop_slots_*` and `EStructLit` (plain + `..base`):
#   1. 25-field struct construction from borrowed params, `..base` spread updates,
#      and destruction (verifying emitted SSA uses `$pion_rc_inc_mask`/`$pion_rc_dec_mask`).
#   2. 66-field struct crossing the 63-slot chunk boundary (2 chunked mask calls).
#   3. Adversarial soundness: early `return` inside field initializer, `move` of a
#      local in a later field initializer, `mut` field mutated by a later field call,
#      mixed `Option::None` + immortal string literals + heap strings.
#   4. Multithreaded `scope`/`spawn` sharing structs across threads (`g_pion_mt == 1`).
#   5. Runs under dev, `--release`, Wasm32 (when `node` exists), and ASan/LSan (when
#      `PION_RT_ASAN_LIB` / `PION_ASAN_RT_LIB` is available).
#
# Usage: sh tests/e2e/p136_rc_batch_mask/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

echo "=== E2E: p136_rc_batch_mask (pion_rc_inc_mask / pion_rc_dec_mask) ==="

python3 -S - "$TMP_DIR/p136.pion" <<'PY'
import sys

lines = []
# 1. 25-RC-field struct (plus scalar fields)
lines.append("struct Big25 {")
lines.append("  id : Int")
for i in range(25):
    lines.append(f"  s{i} : String")
lines.append("  opt : Option[String]")
lines.append("  tag : Int")
lines.append("}")
lines.append("")
lines.append("fn make_big25(seed : Int) -> Big25 {")
lines.append("  let p = \"v\" + seed.to_string()")
lines.append("  Big25::{")
lines.append("    id: seed,")
for i in range(25):
    if i % 5 == 0:
        lines.append(f'    s{i}: "imm_{i}",')
    else:
        lines.append(f'    s{i}: p + "_{i}",')
lines.append("    opt: if seed % 2 == 0 { None } else { Some(p + \"_opt\") },")
lines.append("    tag: seed * 3,")
lines.append("  }")
lines.append("}")
lines.append("")
lines.append("fn clone_big25(c : Big25, nid : Int) -> Big25 {")
lines.append("  Big25::{")
lines.append("    id: nid,")
for i in range(25):
    lines.append(f"    s{i}: c.s{i},")
lines.append("    opt: c.opt,")
lines.append("    tag: c.tag + 1,")
lines.append("  }")
lines.append("}")
lines.append("")
lines.append("fn spread_big25(base : Big25, nid : Int) -> Big25 {")
lines.append("  Big25::{ ..base, id: nid, s0: base.s0 + \"_u\" }")
lines.append("}")
lines.append("")
lines.append("fn sum_big25(b : Big25) -> Int {")
lines.append("  let mut acc = b.id + b.tag")
for i in range(25):
    lines.append(f"  acc = acc + b.s{i}.length()")
lines.append("  acc = acc + match b.opt { Some(s) => s.length(), None => 0 }")
lines.append("  acc")
lines.append("}")
lines.append("")
# 2. 66-RC-field struct crossing the 63-slot chunk boundary
lines.append("struct Wide66 {")
for i in range(66):
    lines.append(f"  f{i} : String")
lines.append("}")
lines.append("")
lines.append("fn make_wide66(k : Int) -> Wide66 {")
lines.append("  let base = \"w\" + k.to_string()")
lines.append("  Wide66::{")
for i in range(66):
    lines.append(f'    f{i}: base + "_{i}",')
lines.append("  }")
lines.append("}")
lines.append("")
lines.append("fn clone_wide66(w : Wide66) -> Wide66 {")
lines.append("  Wide66::{")
for i in range(66):
    lines.append(f"    f{i}: w.f{i},")
lines.append("  }")
lines.append("}")
lines.append("")
lines.append("fn sum_wide66(w : Wide66) -> Int {")
lines.append("  let mut acc = 0")
for i in range(66):
    lines.append(f"  acc = acc + w.f{i}.length()")
lines.append("  acc")
lines.append("}")
lines.append("")
# 3. Adversarial soundness: early return, later move, later mut-field mutation
lines.append("""struct Small {
  a : String
  b : String
  c : String
  d : String
}

struct MutBox {
  mut s : String
  t : String
  u : String
}

fn consume(s : String) -> String {
  s + "_moved"
}

fn test_move_in_later_field(seed : Int) -> Int {
  let x = "heap_" + seed.to_string()
  let y = "keep_" + seed.to_string()
  let s = Small::{
    a: x,
    b: consume(move x),
    c: y,
    d: y,
  }
  if s.a != "heap_" + seed.to_string() { panic("move_later a corrupted") }
  if s.b != "heap_" + seed.to_string() + "_moved" { panic("move_later b corrupted") }
  if s.c != s.d { panic("move_later c/d mismatch") }
  s.a.length() + s.b.length() + s.c.length() + s.d.length()
}

fn mutate_box(h : MutBox) -> String {
  h.s = "mutated_after"
  h.t + "_call"
}

fn test_mut_field_later_call(seed : Int) -> Int {
  let h = MutBox::{
    s: "before_" + seed.to_string(),
    t: "mid_" + seed.to_string(),
    u: "end_" + seed.to_string(),
  }
  let res = MutBox::{
    s: h.s,
    t: mutate_box(h),
    u: h.u,
  }
  if res.s != "before_" + seed.to_string() { panic("mut_field_later_call saw mutated value") }
  if h.s != "mutated_after" { panic("h.s not mutated") }
  res.s.length() + res.t.length() + res.u.length()
}

struct ViewPair {
  a : StrView
  b : StrView
  tag : String
}

fn make_view_pair(src : String, k : Int) -> ViewPair {
  let v = src.view(1, src.length() - 1)
  let t = "vp_" + k.to_string()
  ViewPair::{ a: v, b: v, tag: t }
}

fn test_stack_view_field(seed : Int) -> Int {
  let s = "xhello_" + seed.to_string() + "y"
  let vp = make_view_pair(s, seed)
  if vp.a.length() != s.length() - 2 { panic("view pair a length mismatch") }
  if vp.b.to_string() != "hello_" + seed.to_string() { panic("view pair b content mismatch") }
  vp.a.length() + vp.b.length() + vp.tag.length()
}

fn early_return_in_lit(c : Big25, bail : Bool) -> Option[Big25] {
  let out = Big25::{
    ..c,
    s1: c.s1 + "_ok",
    s2: if bail { return None } else { c.s2 + "_ok" },
    s3: c.s3,
  }
  Some(out)
}

fn maybe_fail(bail : Bool, s : String) -> Result[String, String] {
  if bail { Err("stop") } else { Ok(s + "_try") }
}

fn try_exit_in_lit(c : Big25, bail : Bool) -> Result[Big25, String] {
  Ok(Big25::{
    ..c,
    s1: c.s1,
    s2: maybe_fail(bail, c.s2)?,
    s3: c.s3,
  })
}

struct ChainMid { leaf : String, extra : String }
struct ChainOuter { mid : ChainMid, tag : String }
fn touch_str(s : String) -> String { s + "_t" }

fn test_owned_chain_and_spread_last_use(seed : Int) -> Int {
  let p = "ch_" + seed.to_string()
  let o = ChainOuter::{ mid: ChainMid::{ leaf: p + "_l", extra: p + "_e" }, tag: p + "_t" }
  let m = MutBox::{ s: o.mid.leaf, t: touch_str(o.tag), u: o.mid.extra }
  let c0 = make_big25(seed)
  let c1 = Big25::{ ..c0, id: seed + 50 }
  m.s.length() + m.t.length() + m.u.length() + sum_big25(c1)
}

fn make_clo6(seed : Int, a : String, b : String, c : String) -> () -> Int {
  let mut mc = seed
  let lit = "clo6_lit"
  let sc = seed * 2
  fn() -> Int {
    mc = mc + 1
    a.length() + b.length() + c.length() + lit.length() + sc + mc
  }
}

fn test_clo6_batch(seed : Int) -> Int {
  let p = "cl_" + seed.to_string()
  let f = make_clo6(seed, p + "_a", p + "_bb", p + "_ccc")
  let r1 = f()
  let r2 = f()
  if r2 != r1 + 1 { panic("clo6 mut cell mismatch") }
  r1 + r2
}

fn make_sret_tup(a : String, b : String, k : Int) -> (String, String, Int) {
  let t = (a, b, k)
  if k >= 0 { t } else { t }
}

fn test_branch_and_sret_tup(seed : Int) -> Int {
  let p = "tp_" + seed.to_string()
  let t1 = make_sret_tup(p + "_1", p + "_22", seed)
  let t2 = make_sret_tup(p + "_333", p + "_4444", seed + 1)
  let (x, y, z) = if seed % 2 == 0 { t1 } else { t2 }
  x.length() + y.length() + z
}

pub fn main(world : World) -> Int {
  let mut total = 0
  let mut i = 0
  while i < 8 {
    let b0 = make_big25(i)
    let b1 = clone_big25(b0, i + 100)
    let b2 = spread_big25(b1, i + 200)
    total = total + sum_big25(b0) + sum_big25(b1) + sum_big25(b2)
    match early_return_in_lit(b2, i % 2 == 0) {
      Some(b3) => total = total + sum_big25(b3)
      None => total = total + 1
    }
    match try_exit_in_lit(b2, i % 2 == 1) {
      Ok(b4) => total = total + sum_big25(b4)
      Err(_) => total = total + 2
    }
    total = total + test_move_in_later_field(i)
    total = total + test_mut_field_later_call(i)
    total = total + test_stack_view_field(i)
    total = total + test_owned_chain_and_spread_last_use(i)
    total = total + test_clo6_batch(i)
    total = total + test_branch_and_sret_tup(i)
    i = i + 1
  }
  let w0 = make_wide66(7)
  let w1 = clone_wide66(w0)
  let w2 = Wide66::{ ..w1, f0: "x", f65: "y" }
  total = total + sum_wide66(w0) + sum_wide66(w1) + sum_wide66(w2)

  // Multithreaded phase (g_pion_mt == 1): share Big25 & Wide66 across threads.
  let shared_b = make_big25(42)
  let shared_w = make_wide66(42)
  let ch : Channel[Int] = Channel::new(4)
  scope(world, fn(s : Scope) -> Unit {
    let mut t = 0
    while t < 4 {
      let tid = t
      spawn(s, fn() -> Unit {
        let lb = clone_big25(shared_b, tid)
        let sb = spread_big25(lb, tid + 10)
        let lw = clone_wide66(shared_w)
        let _ = ch.send(sum_big25(sb) + sum_wide66(lw))
      })
      t = t + 1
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
  io_println(world, "p136_ok:" + total.to_string())
  0
}
""")
open(sys.argv[1], "w").write("\n".join(lines))
PY

# 1. Build dev + release native binaries and inspect SSA for mask calls.
"$PIONC" build -o "$TMP_DIR/p136_dev" "$TMP_DIR/p136.pion"
"$PIONC" build --release --emit-ssa "$TMP_DIR/p136_rel.ssa" -o "$TMP_DIR/p136_rel" "$TMP_DIR/p136.pion"

python3 -S - "$TMP_DIR/p136_rel.ssa" <<'PY'
import sys
ssa = open(sys.argv[1]).read()
assert "$pion_rc_dec_mask(" in ssa, "expected $pion_rc_dec_mask in release SSA"
assert "$pion_rc_inc_mask(" in ssa, "expected $pion_rc_inc_mask in release SSA"
assert "=l add %p, 504" in ssa, "expected 63-slot chunk offset 504 for Wide66"
i = ssa.find("function l $pion_fn_make_clo6(")
assert i >= 0, "expected $pion_fn_make_clo6 in release SSA"
j = ssa.find("\n}", i)
clo_ssa = ssa[i:j if j >= 0 else len(ssa)]
assert "$pion_rc_inc_mask(" in clo_ssa, f"expected $pion_rc_inc_mask in make_clo6:\n{clo_ssa}"
for fn_name in ("make_sret_tup", "test_branch_and_sret_tup"):
    fi = -1
    for pref in (f"function $pion_fn_{fn_name}(", f"function l $pion_fn_{fn_name}(", f"function w $pion_fn_{fn_name}("):
        fi = ssa.find(pref)
        if fi >= 0:
            break
    assert fi >= 0, f"expected $pion_fn_{fn_name} in release SSA"
    fj = ssa.find("\n}", fi)
    fssa = ssa[fi:fj if fj >= 0 else len(ssa)]
    assert "$pion_rc_inc_mask(" in fssa, f"expected $pion_rc_inc_mask in {fn_name}:\n{fssa}"
PY

DEV_OUT="$("$TMP_DIR/p136_dev")"
REL_OUT="$("$TMP_DIR/p136_rel")"
echo "p136_rc_batch_mask -> dev=$DEV_OUT release=$REL_OUT"
[ "$DEV_OUT" = "p136_ok:15143" ] || { echo "FAIL: unexpected dev output ($DEV_OUT, expected p136_ok:15143)" >&2; exit 1; }
[ "$DEV_OUT" = "$REL_OUT" ] || { echo "FAIL: dev/release mismatch ($DEV_OUT vs $REL_OUT)" >&2; exit 1; }

# 2. ASan/LSan and TSan checks when sanitizer runtimes are available.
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
  "$PIONC" build --release --emit-obj "$TMP_DIR/p136.o" "$TMP_DIR/p136.pion"
fi
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$CC_BIN" -fsanitize=address "$TMP_DIR/p136.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p136_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p136_asan")"
  [ "$ASAN_OUT" = "$REL_OUT" ] || { echo "FAIL: asan mismatch ($ASAN_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p136_rc_batch_mask ASan/LSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "p136_rc_batch_mask ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi
if [ -n "$TSAN_RT" ] && [ -f "$TSAN_RT" ]; then
  "$CC_BIN" -fsanitize=thread "$TMP_DIR/p136.o" "$TSAN_RT" -lm -lpthread -o "$TMP_DIR/p136_tsan"
  TSAN_OUT="$("$TMP_DIR/p136_tsan")"
  [ "$TSAN_OUT" = "$REL_OUT" ] || { echo "FAIL: tsan mismatch ($TSAN_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p136_rc_batch_mask TSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but TSan runtime archive is missing" >&2
  exit 1
else
  echo "p136_rc_batch_mask TSan: SKIP (no PION_TSAN_RT_LIB)"
fi

# 2b. Exact RC & zero-leak check via --profile=alloc,rc --retained (works on macOS + Linux).
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  PROF_JSON="$("$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$TMP_DIR/p136.pion")"
  printf '%s' "$PROF_JSON" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
m = d["managed"]
rc = d["rc"]
assert m["inuse_bytes"] == 0, f"expected inuse_bytes==0, got {m}"
assert m["inuse_count"] == 0, f"expected inuse_count==0, got {m}"
assert rc["inc"] > 0 and rc["dec"] > 0 and rc["destroy"] > 0, f"expected rc counts > 0, got {rc}"
print("p136_rc_batch_mask profile=alloc,rc: OK (inuse=0 inc=%d dec=%d destroy=%d)" % (rc["inc"], rc["dec"], rc["destroy"]))
'
else
  echo "p136_rc_batch_mask profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 3. Wasm32 parity (must emit zero native mask helpers and produce identical non-MT result).
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/p136_wasm.ssa" -o "$TMP_DIR/p136.wasm" "$TMP_DIR/p136.pion"
  if grep -q 'pion_rc_.*_mask' "$TMP_DIR/p136_wasm.ssa"; then
    echo "FAIL: wasm32 SSA must not reference native pion_rc_*_mask" >&2
    exit 1
  fi
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p136.wasm")"
  [ "$WASM_OUT" = "$REL_OUT" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT vs $REL_OUT)" >&2; exit 1; }
  echo "p136_rc_batch_mask Wasm32: OK"
else
  echo "p136_rc_batch_mask Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E p136_rc_batch_mask"
