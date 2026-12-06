#!/bin/sh
# Wave G Track G3-B (P85): Pure-scalar small enum / nested Result[Enum, E] SROA
# stack allocation + local single-use `let r = call(); match r`.
# Verifies:
#   1. Native release vs dev bit-for-bit identical output across:
#      - nested `match decode(...) { Ok(Complete(ok, n)) => ..., Ok(Incomplete) => ..., Err(e) => ... }`
#      - two-step `match decode(...) { Ok(st) => match st { ... }, Err(e) => ... }`
#      - `let st = decode(...)?; match st { ... }` (incl. repeated `Err(String)` paths)
#      - local single-use `let r = decode(...); match r { ... }`
#      - `Option[DecodeStatus]` scalarized match + `let st = opt_decode(...)?`
#      - escape fallbacks (returning enum, pushing into `Array[DecodeStatus]`, passing to helper)
#   2. Release SSA audit: 0 `$pion_alloc_uninit` in hot `Ok` paths + immortal header (`storeh 11,`).
#   3. ASan + LSan (0 leaks, 0 double-free, 0 stack UAF, 0 OOB read on unit variant).
#   4. Wasm32 (Node.js) bit-for-bit identical output.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/p85.pion" <<'PION'
pub enum DecodeStatus {
  Incomplete
  Complete(Bool, Int)
  TagOnly(Int64)
}

fn decode(tag : Int, ok : Bool, n : Int) -> Result[DecodeStatus, String] {
  if tag < 0 {
    return Err("err_" + tag.to_string())
  }
  if tag == 0 {
    return Ok(DecodeStatus::Incomplete)
  }
  Ok(DecodeStatus::Complete(ok, n))
}

fn opt_decode(tag : Int, ok : Bool, n : Int) -> Option[DecodeStatus] {
  if tag < 0 {
    return None
  }
  if tag == 0 {
    return Some(DecodeStatus::Incomplete)
  }
  if tag == 2 {
    return Some(DecodeStatus::TagOnly(n.to_int64()))
  }
  Some(DecodeStatus::Complete(ok, n))
}

fn hot_nested_match(tag : Int, ok : Bool, n : Int) -> Int {
  match decode(tag, ok, n) {
    Ok(DecodeStatus::Complete(flag, k)) => if flag { k * 2 + 1 } else { k * 2 }
    Ok(DecodeStatus::TagOnly(v)) => v.to_int()
    Ok(DecodeStatus::Incomplete) => -1
    Err(e) => -100 - e.length()
  }
}

fn hot_two_step_match(tag : Int, ok : Bool, n : Int) -> Int {
  match decode(tag, ok, n) {
    Ok(st) =>
      match st {
        DecodeStatus::Complete(flag, k) => if flag { k + 10 } else { k + 20 }
        DecodeStatus::TagOnly(v) => v.to_int() + 5
        DecodeStatus::Incomplete => -3
      }
    Err(e) => -200 - e.length()
  }
}

fn hot_try_let_match(tag : Int, ok : Bool, n : Int) -> Result[Int, String] {
  let st = decode(tag, ok, n)?
  match st {
    DecodeStatus::Complete(flag, k) => Ok(if flag { k + 100 } else { k + 200 })
    DecodeStatus::TagOnly(v) => Ok(v.to_int() + 300)
    DecodeStatus::Incomplete => Ok(0)
  }
}

fn hot_let_r_match(tag : Int, ok : Bool, n : Int) -> Int {
  let r = decode(tag, ok, n)
  match r {
    Ok(DecodeStatus::Complete(flag, k)) => if flag { k + 7 } else { k + 9 }
    Ok(DecodeStatus::TagOnly(v)) => v.to_int() + 11
    Ok(DecodeStatus::Incomplete) => -5
    Err(e) => -300 - e.length()
  }
}

fn hot_opt_match(tag : Int, ok : Bool, n : Int) -> Int {
  match opt_decode(tag, ok, n) {
    Some(DecodeStatus::Complete(flag, k)) => if flag { k + 3 } else { k }
    Some(DecodeStatus::Incomplete) => 1
    Some(DecodeStatus::TagOnly(v)) => v.to_int()
    None => -9
  }
}

fn inspect_escaped(st : DecodeStatus) -> Int {
  match st {
    DecodeStatus::Complete(flag, k) => if flag { k + 50 } else { k + 60 }
    DecodeStatus::TagOnly(v) => v.to_int()
    DecodeStatus::Incomplete => 7
  }
}

fn escape_cases(tag : Int, ok : Bool, n : Int) -> Int {
  let arr : Array[DecodeStatus] = []
  let s1 = match decode(tag, ok, n) {
    Ok(st) => {
      arr.push(st)
      inspect_escaped(arr[0])
    }
    Err(_) => -1
  }
  let s2 = match decode(tag, ok, n) {
    Ok(st) => inspect_escaped(st)
    Err(_) => -1
  }
  s1 + s2
}

// Regression 1: closure returning Double / Unit / Int via `let r = decode(...); return match r`
fn regression_closures(tag : Int) -> Int {
  let mut side = 0
  let f_dbl : (Int) -> Double = fn(t : Int) -> Double {
    let r = decode(t, true, 5)
    return match r {
      Ok(_) => 1.5
      Err(_) => 2.5
    }
  }
  let f_unit : (Int) -> Unit = fn(t : Int) -> Unit {
    let r = decode(t, false, 3)
    return match r {
      Ok(_) => ()
      Err(_) => ()
    }
  }
  let f_int : (Int) -> Int = fn(t : Int) -> Int {
    let r = decode(t, true, 12)
    return match r {
      Ok(DecodeStatus::Complete(_, k)) => k
      Ok(_) => 1
      Err(_) => -1
    }
  }
  f_unit(tag)
  f_unit(-1)
  let d1 = f_dbl(tag)
  let d2 = f_dbl(-1)
  side = (d1 * 10.0).to_int() + (d2 * 10.0).to_int() + f_int(tag) + f_int(-1)
  side
}

// Regression 2: TCO deep recursion with `let r = step(n); return match r`
fn step_down(n : Int) -> Option[Int] {
  if n > 0 { Some(n - 1) } else { None }
}

fn countdown(n : Int, acc : Int) -> Int {
  let r = step_down(n)
  return match r {
    Some(m) => countdown(m, acc + 1)
    None => acc
  }
}

// Regression 3: `if opt is Some(n)` shadowing outer `let n = 91` inside POD enum SROA
pub enum BindEnum {
  Empty
  Val(Int)
}

fn mk_bind_enum(opt : Option[Int]) -> Result[BindEnum, String] {
  let n = 91
  let e = if opt is Some(n) { BindEnum::Val(n) } else { BindEnum::Empty }
  Ok(e)
}

fn mk_bind_enum_direct(opt : Option[Int]) -> Result[BindEnum, String] {
  let n = 91
  Ok(if opt is Some(n) { BindEnum::Val(n) } else { BindEnum::Empty })
}

fn mk_bind_enum_outer_if(opt : Option[Int]) -> Result[BindEnum, String] {
  let n = 91
  if opt is Some(n) {
    Ok(BindEnum::Val(n))
  } else {
    Ok(BindEnum::Empty)
  }
}

fn regression_is_bind() -> Int {
  let r1 = match mk_bind_enum(Some(7)) {
    Ok(BindEnum::Val(v)) => v
    Ok(BindEnum::Empty) => -100
    Err(_) => -200
  }
  let r2 = match mk_bind_enum_direct(Some(7)) {
    Ok(BindEnum::Val(v)) => v
    Ok(BindEnum::Empty) => -100
    Err(_) => -200
  }
  let r3 = match mk_bind_enum_direct(None) {
    Ok(BindEnum::Val(v)) => v
    Ok(BindEnum::Empty) => 13
    Err(_) => -200
  }
  let r4 = match mk_bind_enum_outer_if(Some(8)) {
    Ok(BindEnum::Val(v)) => v
    Ok(BindEnum::Empty) => -100
    Err(_) => -200
  }
  r1 * 10000 + r2 * 100 + r3 + r4 * 1000000
}

// Regression 4: user local named `__scmn_ok` / `__scmn_err` must not be shadowed
fn regression_scmn_shadow(tag : Int) -> Int {
  let __scmn_ok = 42
  let __scmn_err = 99
  let v1 = match decode(tag, true, 5) {
    Ok(DecodeStatus::Complete(_, _)) => __scmn_ok
    Ok(_) => -1
    Err(_) => __scmn_err
  }
  let v2 = match decode(-2, true, 5) {
    Ok(_) => -1
    Err(_) => __scmn_err
  }
  v1 * 1000 + v2
}

// Regression 5 (Astra P1-5): shadowing unit variant ctor name inside POD enum SROA branch
fn regression_shadow_ctor(flag : Bool) -> Int {
  let e : BindEnum = if flag {
    let Empty = BindEnum::Val(7)
    Empty
  } else {
    BindEnum::Empty
  }
  match e {
    BindEnum::Val(v) => v
    BindEnum::Empty => -1
  }
}

fn mk_shadow_ctor_res(flag : Bool) -> Result[BindEnum, String] {
  Ok(if flag {
    let Empty = BindEnum::Val(7)
    Empty
  } else {
    BindEnum::Empty
  })
}

fn regression_shadow_ctor_nested(flag : Bool) -> Int {
  match mk_shadow_ctor_res(flag) {
    Ok(BindEnum::Val(v)) => v
    Ok(BindEnum::Empty) => -1
    Err(_) => -99
  }
}

pub fn main(world : World) -> Int {
  let mut acc = 0
  let mut err_cnt = 0
  let mut i = -5
  while i < 20 {
    let tag = if i < 0 { i } else { i % 3 }
    let ok = (i & 1) == 0
    acc = acc + hot_nested_match(tag, ok, i + 10)
    acc = acc + hot_two_step_match(tag, ok, i + 10)
    acc = acc + hot_let_r_match(tag, ok, i + 10)
    acc = acc + hot_opt_match(tag, ok, i + 10)
    acc = acc + escape_cases(tag, ok, i + 10)
    match hot_try_let_match(tag, ok, i + 10) {
      Ok(v) => acc = acc + v
      Err(e) => err_cnt = err_cnt + e.length()
    }
    i = i + 1
  }
  let r_cls = regression_closures(1)
  let r_tco = countdown(200000, 0)
  let r_is = regression_is_bind()
  let r_sh = regression_scmn_shadow(1)
  let r_sc1 = regression_shadow_ctor(true)
  let r_sc2 = regression_shadow_ctor(false)
  let r_sc3 = regression_shadow_ctor_nested(true)
  let r_sc4 = regression_shadow_ctor_nested(false)
  if r_cls != 51 {
    io_println(world, "FAIL r_cls=" + r_cls.to_string())
    return 1
  }
  if r_tco != 200000 {
    io_println(world, "FAIL r_tco=" + r_tco.to_string())
    return 1
  }
  if r_is != 8070713 {
    io_println(world, "FAIL r_is=" + r_is.to_string())
    return 1
  }
  if r_sh != 42099 {
    io_println(world, "FAIL r_sh=" + r_sh.to_string())
    return 1
  }
  if r_sc1 != 7 || r_sc2 != -1 || r_sc3 != 7 || r_sc4 != -1 {
    io_println(world, "FAIL r_sc=" + r_sc1.to_string() + "/" + r_sc2.to_string() + "/" + r_sc3.to_string() + "/" + r_sc4.to_string())
    return 1
  }
  io_println(world, "p85 ok acc=" + acc.to_string() + " err=" + err_cnt.to_string() + " r2=" + r_cls.to_string() + "/" + r_tco.to_string() + "/" + r_is.to_string() + "/" + r_sh.to_string() + "/" + r_sc1.to_string() + "/" + r_sc2.to_string() + "/" + r_sc3.to_string() + "/" + r_sc4.to_string())
  0
}
PION

# Legacy qbe.pion SSA audit (enum SROA); runtime binaries below stay on default PION_PIR=1.
PION_PIR=0 "$PIONC" build --release --emit-ssa "$TMP_DIR/p85.ssa" "$TMP_DIR/p85.pion"
"$PIONC" build --release -o "$TMP_DIR/p85_rel" "$TMP_DIR/p85.pion"
"$PIONC" build -o "$TMP_DIR/p85_dev" "$TMP_DIR/p85.pion"

REL_OUT="$("$TMP_DIR/p85_rel")"
DEV_OUT="$("$TMP_DIR/p85_dev")"
echo "p85 native release -> $REL_OUT"
echo "p85 native dev -> $DEV_OUT"
if [ "$REL_OUT" != "$DEV_OUT" ]; then
  echo "FAIL: p85 release vs dev mismatch: '$REL_OUT' vs '$DEV_OUT'" >&2
  exit 1
fi
case "$REL_OUT" in
  "p85 ok acc="*) ;;
  *) echo "FAIL: unexpected p85 output: $REL_OUT" >&2; exit 1 ;;
esac

# Release SSA audit: hot_nested_match, hot_two_step_match, hot_let_r_match, hot_opt_match have 0 $pion_alloc_uninit.
python3 - "$TMP_DIR/p85.ssa" <<'PYEOF'
import sys
ssa = open(sys.argv[1]).read()
funcs = ssa.split("function ")
want_zero = ["hot_nested_match(", "hot_two_step_match(", "hot_let_r_match(", "hot_opt_match("]
for name in want_zero:
    matched = [f for f in funcs if name in f.splitlines()[0]]
    assert matched, f"missing function {name}"
    body = matched[0]
    assert "$pion_alloc_uninit" not in body, f"{name} unexpectedly calls $pion_alloc_uninit:\n{body}"
    assert "storeh 11," in body, f"{name} missing immortal stack enum header:\n{body}"
print("p85 SSA audit: PASS (0 $pion_alloc_uninit + immortal header in all 4 hot functions)")
PYEOF

# ASan/LSan check (0 leaks, 0 UAF, 0 OOB read on unit variant).
CC_BIN="${CC:-cc}"
ASAN_RT="$TMP_DIR/libpionrt_asan.a"
CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$ASAN_RT"
printf '#!/bin/sh\nexec %s -fsanitize=address -fno-omit-frame-pointer "$@"\n' "$CC_BIN" > "$TMP_DIR/cc-asan"
chmod +x "$TMP_DIR/cc-asan"
CC="$TMP_DIR/cc-asan" PION_RT_LIB="$ASAN_RT" PION_CACHE_DIR="$TMP_DIR/cas_asan" \
  "$PIONC" build --release -o "$TMP_DIR/p85_asan" "$TMP_DIR/p85.pion"
if [ "$(uname -s)" = "Linux" ]; then
  ASAN_OUT="$(ASAN_OPTIONS="detect_leaks=1:halt_on_error=1" "$TMP_DIR/p85_asan")"
else
  ASAN_OUT="$(ASAN_OPTIONS="halt_on_error=1" "$TMP_DIR/p85_asan")"
fi
echo "p85 ASan/LSan -> $ASAN_OUT"
if [ "$ASAN_OUT" != "$REL_OUT" ]; then
  echo "FAIL: p85 ASan output mismatch: '$ASAN_OUT' vs '$REL_OUT'" >&2
  exit 1
fi

# Wasm32 check (Node.js)
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/p85.wasm" "$TMP_DIR/p85.pion"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p85.wasm")"
  echo "p85 wasm32 -> $WASM_OUT"
  if [ "$WASM_OUT" != "$REL_OUT" ]; then
    echo "FAIL: p85 wasm32 output mismatch: '$WASM_OUT' vs '$REL_OUT'" >&2
    exit 1
  fi
fi

# Astra P2-3: Guard-page negative control (mmap + mprotect PROT_NONE) + SSA structural check
# Proves qbe_emit_copy_pod_enum_slots never reads +8/+16 past an 8-byte unit variant.
cat > "$TMP_DIR/guard_helper.c" <<'CEOF'
#define _DEFAULT_SOURCE
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/mman.h>
#ifndef MAP_ANON
#define MAP_ANON MAP_ANONYMOUS
#endif

typedef struct {
    uint32_t owner_tid;
    uint32_t local_rc;
    uint32_t shared_rc;
    uint16_t type_tag;
    uint16_t flags;
    void *drop_fn;
} GuardPionHeader;

static void *g_guard_base = NULL;
static size_t g_guard_size = 0;
static void *g_saved_slot = NULL;

void p85_install_guarded_incomplete(void *arr_data) {
    long pg_l = sysconf(_SC_PAGESIZE);
    size_t pg = (pg_l > 0) ? (size_t)pg_l : 4096u;
    void *base = mmap(NULL, 2u * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (base == MAP_FAILED) abort();
    if (mprotect((char *)base + pg, pg, PROT_NONE) != 0) abort();
    g_guard_base = base;
    g_guard_size = 2u * pg;
    GuardPionHeader *hdr = (GuardPionHeader *)((char *)base + pg - 32u);
    hdr->owner_tid = 0u;
    hdr->local_rc = 0u;
    hdr->shared_rc = 1u;
    hdr->type_tag = 5u;   /* PION_TAG_ENUM */
    hdr->flags = 11u;     /* FROZEN | IMMORTAL | DEEP_FROZEN */
    hdr->drop_fn = NULL;
    int64_t *payload = (int64_t *)((char *)base + pg - 8u);
    *payload = 0;         /* DecodeStatus::Incomplete tag = 0 */
    void **slots = (void **)arr_data;
    g_saved_slot = slots[0];
    slots[0] = (void *)payload;
}

void p85_free_guarded_incomplete(void *arr_data) {
    if (arr_data && g_saved_slot) {
        ((void **)arr_data)[0] = g_saved_slot;
        g_saved_slot = NULL;
    }
    if (g_guard_base) {
        munmap(g_guard_base, g_guard_size);
        g_guard_base = NULL;
        g_guard_size = 0;
    }
}
CEOF

cat > "$TMP_DIR/p85_guard.pion" <<'PION'
pub enum DecodeStatus {
  Incomplete
  Complete(Bool, Int)
  TagOnly(Int64)
}

extern "C" fn p85_install_guarded_incomplete(arr_data : Ptr) -> Unit
extern "C" fn p85_free_guarded_incomplete(arr_data : Ptr) -> Unit

fn trigger_guarded_sroa_copy(arr : Array[DecodeStatus], flag : Bool) -> Int {
  let e : DecodeStatus = if flag {
    let Incomplete = arr[0]
    Incomplete
  } else {
    DecodeStatus::Complete(true, 9)
  }
  match e {
    DecodeStatus::Incomplete => 42
    DecodeStatus::Complete(ok, n) => if ok { n } else { -n }
    DecodeStatus::TagOnly(v) => v.to_int()
  }
}

pub fn main(world : World) -> Int {
  let arr : Array[DecodeStatus] = [DecodeStatus::Incomplete]
  p85_install_guarded_incomplete(array_data_ptr(arr))
  let r1 = trigger_guarded_sroa_copy(arr, true)
  let r2 = trigger_guarded_sroa_copy(arr, false)
  p85_free_guarded_incomplete(array_data_ptr(arr))
  if r1 != 42 || r2 != 9 {
    io_println(world, "FAIL guard r1=" + r1.to_string() + " r2=" + r2.to_string())
    return 1
  }
  io_println(world, "p85 guard ok r1=42 r2=9")
  0
}
PION

"$CC_BIN" -std=c11 -O2 -Wall -Wextra -Werror -c "$TMP_DIR/guard_helper.c" -o "$TMP_DIR/guard_helper.o"
cat > "$TMP_DIR/cc-guard" <<WRAP
#!/bin/sh
for arg in "\$@"; do
  case "\$arg" in
    -c|-S|-E) exec "$CC_BIN" "\$@" ;;
  esac
done
exec "$CC_BIN" "\$@" "$TMP_DIR/guard_helper.o"
WRAP
chmod +x "$TMP_DIR/cc-guard"
# Legacy qbe.pion SSA audit (@cpe_hit_ guard-page copy); runtime binary stays on default PION_PIR=1.
PION_PIR=0 CC="$TMP_DIR/cc-guard" PION_CACHE_DIR="$TMP_DIR/cas_guard" \
  "$PIONC" build --release --emit-ssa "$TMP_DIR/p85_guard.ssa" "$TMP_DIR/p85_guard.pion"
CC="$TMP_DIR/cc-guard" PION_CACHE_DIR="$TMP_DIR/cas_guard" \
  "$PIONC" build --release -o "$TMP_DIR/p85_guard" "$TMP_DIR/p85_guard.pion"
GUARD_OUT="$("$TMP_DIR/p85_guard")"
echo "p85 guard-page -> $GUARD_OUT"
if [ "$GUARD_OUT" != "p85 guard ok r1=42 r2=9" ]; then
  echo "FAIL: p85 guard-page output mismatch: '$GUARD_OUT'" >&2
  exit 1
fi

# SSA structural negative control: in trigger_guarded_sroa_copy, payload +8/+16 loads from
# the copied enum source pointer MUST only appear inside @cpe_hit_ blocks after ceql + jnz.
python3 - "$TMP_DIR/p85_guard.ssa" <<'PYEOF'
import re, sys
ssa = open(sys.argv[1]).read()
funcs = ssa.split("function ")
matched = [f for f in funcs if "trigger_guarded_sroa_copy(" in f.splitlines()[0]]
assert matched, "missing trigger_guarded_sroa_copy in p85_guard.ssa"
body = matched[0]
assert "@cpe_hit_" in body and "@cpe_next_" in body and "@cpe_done_" in body, \
    f"trigger_guarded_sroa_copy did not emit qbe_emit_copy_pod_enum_slots:\n{body}"

blocks = []
cur_lbl = "@entry"
cur_lines = []
for ln in body.splitlines()[1:]:
    s = ln.strip()
    if s.startswith("@"):
        blocks.append((cur_lbl, cur_lines))
        cur_lbl = s
        cur_lines = []
    elif s and s != "}":
        cur_lines.append(s)
blocks.append((cur_lbl, cur_lines))

# Locate the `cpe` source pointer: the register whose tag is loaded right before `ceql` + `jnz ..., @cpe_hit_`.
cpe_src_ptrs = set()
for lbl, lines in blocks:
    last_load_src = {}
    for idx, s in enumerate(lines):
        m = re.match(r"(%\w+)\s*=l\s+loadl\s+(%\w+)$", s)
        if m:
            last_load_src[m.group(1)] = m.group(2)
        m = re.match(r"(%\w+)\s*=w\s+ceql\s+(%\w+),\s+[12]$", s)
        if m and m.group(2) in last_load_src and idx + 1 < len(lines) and "@cpe_hit_" in lines[idx + 1]:
            cpe_src_ptrs.add(last_load_src[m.group(2)])

assert cpe_src_ptrs, f"failed to locate cpe source pointer register in:\n{body}"

# Verify that any `+ 8` or `+ 16` address computation on the copied source pointer ONLY occurs in @cpe_hit_ blocks!
cpe_hit_payload_reads = 0
for lbl, lines in blocks:
    for s in lines:
        m = re.match(r"(%\w+)\s*=l\s+add\s+(%\w+),\s+(8|16)$", s)
        if m and m.group(2) in cpe_src_ptrs:
            assert lbl.startswith("@cpe_hit_"), \
                f"unconditional payload +{m.group(3)} read on cpe src ptr {m.group(2)} in {lbl}:\n{body}"
            cpe_hit_payload_reads += 1

assert cpe_hit_payload_reads >= 2, \
    f"expected guarded +8/+16 reads inside @cpe_hit_ blocks, got {cpe_hit_payload_reads}:\n{body}"
assert re.search(r"=w ceql %\w+, [12]\b", body), f"missing variant tag ceql guard:\n{body}"
print(f"p85 guard-page SSA audit: PASS ({cpe_hit_payload_reads} payload reads strictly gated in @cpe_hit_ blocks)")
PYEOF

echo "PASS: p85_enum_sroa (Native rel+dev + SSA 0 alloc + ASan/LSan + Wasm32 + Guard-page & SSA negative control)"
