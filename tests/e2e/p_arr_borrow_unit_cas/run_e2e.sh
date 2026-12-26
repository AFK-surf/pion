#!/bin/sh
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
FIX_DIR="$TMP_DIR"
CR="$(printf '\r')"
trap 'rm -rf "$FIX_DIR"' EXIT

# Shared dual-mode helper for PION_J2_DISABLE=pir_borrow (same CAS: default -> pir_borrow -> default):
# uses PION_KEEP_NATIVE_SSA=1 on real builds (never bypassing unit pipeline via --emit-ssa), verifies
# distinct bin/unit keys under pir_borrow, RC increase, optional fail-closed negative fn retention,
# original traced bin key HIT + linked image parity on switch-back, and Wasm32 parity.
verify_pir_borrow_dual_mode() {
  _lbl="$1"; _exp="$2"; _neg_fn="$3"; shift 3
  _d="$TMP_DIR/dual_$_lbl"
  _c="$_d/cas"
  mkdir -p "$_c" "$_d/def1" "$_d/def2" "$_d/off"
  PION_CACHE_DIR="$_c" PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 \
    "$PIONC" build --release -o "$_d/def1/app.bin" "$@" 2>"$_d/def1.trace"
  _o1="$("$_d/def1/app.bin")"
  [ "$_o1" = "$_exp" ] || { echo "FAIL: dual[$_lbl] def1 output ($_o1 vs $_exp)" >&2; exit 1; }
  _k1="$(cas_bin_trace_key MISS "$_d/def1.trace")"
  [ -n "$_k1" ] || { echo "FAIL: dual[$_lbl] def1 missing bin MISS key" >&2; cat "$_d/def1.trace" >&2; exit 1; }
  find "$_c/ssa" -maxdepth 1 -name '*.ssa' 2>/dev/null | sort > "$_d/ssa1.list"
  [ -s "$_d/ssa1.list" ] || { echo "FAIL: dual[$_lbl] def1 wrote no ssa/*.ssa" >&2; exit 1; }

  record_darwin_bin_hit "$_c" "$_d/hit/app.bin" "$_k1" "$_exp" "$@"
  PION_CACHE_DIR="$_c" PION_J2_DISABLE=pir_borrow PION_KEEP_NATIVE_SSA=1 PION_CAS_TRACE=1 \
    "$PIONC" build --release -o "$_d/off/app.bin" "$@" 2>"$_d/off.trace"
  _o2="$("$_d/off/app.bin")"
  [ "$_o2" = "$_exp" ] || { echo "FAIL: dual[$_lbl] pir_borrow output ($_o2 vs $_exp)" >&2; exit 1; }
  _k2="$(cas_bin_trace_key MISS "$_d/off.trace")"
  [ -n "$_k2" ] && [ "$_k2" != "$_k1" ] || { echo "FAIL: dual[$_lbl] pir_borrow did not use distinct bin key ($_k2 vs $_k1)" >&2; exit 1; }
  find "$_c/ssa" -maxdepth 1 -name '*.ssa' 2>/dev/null | sort > "$_d/ssa_after_off.list"
  comm -13 "$_d/ssa1.list" "$_d/ssa_after_off.list" > "$_d/ssa2.list"
  [ -s "$_d/ssa2.list" ] || { echo "FAIL: dual[$_lbl] pir_borrow wrote no new ssa/*.ssa unit" >&2; exit 1; }

  _nat_rc="$(python3 -S - "$_d/ssa1.list" "$_d/ssa2.list" "$_neg_fn" <<'PY'
import re, sys
if hasattr(sys.stdout, "reconfigure"): sys.stdout.reconfigure(newline="\n")
def totals(lp):
    inc = dec = 0
    for p in open(lp, encoding="utf-8").read().splitlines():
        if not p:
            continue
        s = open(p, encoding="utf-8", errors="ignore").read()
        inc += s.count("$pion_rc_inc(")
        dec += s.count("$pion_rc_dec(")
    return inc, dec
def fn_rc(lp, fn):
    pat = re.compile(rf"(?m)^(?:export\s+)?function\b[^\n]*\$pion_fn_{re.escape(fn)}\([^\n]*\)\s*\{{\n(.*?)\n\}}(?:\n|$)", re.S)
    bodies = []
    for p in open(lp, encoding="utf-8").read().splitlines():
        if not p:
            continue
        s = open(p, encoding="utf-8", errors="ignore").read()
        bodies.extend(pat.findall(s))
    assert len(bodies) == 1, f"expected unique function def pion_fn_{fn} in {lp}, found {len(bodies)}"
    body = bodies[0]
    return body.count("$pion_rc_inc("), body.count("$pion_rc_dec(")
d_i, d_d = totals(sys.argv[1])
o_i, o_d = totals(sys.argv[2])
assert o_i > d_i and o_d > d_d, f"RC did not increase: def={d_i}/{d_d} vs off={o_i}/{o_d}"
neg = sys.argv[3]
neg_s = ""
if neg != "-":
    ni1, nd1 = fn_rc(sys.argv[1], neg)
    ni2, nd2 = fn_rc(sys.argv[2], neg)
    assert ni1 >= 1 and nd1 >= 1, f"negative fn {neg} lost RC in default mode: {ni1}/{nd1}"
    assert (ni1, nd1) == (ni2, nd2), f"negative fn {neg} RC differed: def={ni1}/{nd1} vs off={ni2}/{nd2}"
    neg_s = f" {neg}={ni1}/{nd1}"
print(f"{d_i}/{d_d}->{o_i}/{o_d}{neg_s}")
PY
)"
  _nat_rc="${_nat_rc%"$CR"}"

  PION_CACHE_DIR="$_c" PION_CAS_TRACE=1 "$PIONC" build --release -o "$_d/def2/app.bin" "$@" 2>"$_d/def2.trace"
  _o3="$("$_d/def2/app.bin")"
  [ "$_o3" = "$_exp" ] || { echo "FAIL: dual[$_lbl] switch-back output ($_o3 vs $_exp)" >&2; exit 1; }
  _k3="$(cas_bin_trace_key HIT "$_d/def2.trace")"
  [ "$_k3" = "$_k1" ] || { echo "FAIL: dual[$_lbl] switch-back did not HIT traced bin key ($_k3 vs $_k1)" >&2; cat "$_d/def2.trace" >&2; exit 1; }
  same_bin_after_switch "$_d/def1/app.bin" "$_d/hit/app.bin" "$_d/def2/app.bin" || { echo "FAIL: dual[$_lbl] switch-back binary differs" >&2; exit 1; }

  _wasm_s="wasm=SKIP"
  if command -v node >/dev/null 2>&1; then
    PION_CACHE_DIR="$_c" "$PIONC" build --release --target wasm32 --emit-ssa "$_d/w1.ssa" -o "$_d/w1.wasm" "$@"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$_d/w1.wasm")" = "$_exp" ] || { echo "FAIL: dual[$_lbl] wasm def1" >&2; exit 1; }
    PION_CACHE_DIR="$_c" PION_J2_DISABLE=pir_borrow "$PIONC" build --release --target wasm32 --emit-ssa "$_d/w2.ssa" -o "$_d/w2.wasm" "$@"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$_d/w2.wasm")" = "$_exp" ] || { echo "FAIL: dual[$_lbl] wasm pir_borrow" >&2; exit 1; }
    _wasm_rc="$(python3 -S - "$_d/w1.ssa" "$_d/w2.ssa" <<'PY'
import sys
if hasattr(sys.stdout, "reconfigure"): sys.stdout.reconfigure(newline="\n")
def cnt(p):
    s = open(p, encoding="utf-8", errors="ignore").read()
    return s.count("$pion_rc_inc("), s.count("$pion_rc_dec(")
a_i, a_d = cnt(sys.argv[1])
b_i, b_d = cnt(sys.argv[2])
assert b_i > a_i and b_d > a_d, f"wasm RC did not increase: {a_i}/{a_d} vs {b_i}/{b_d}"
print(f"{a_i}/{a_d}->{b_i}/{b_d}")
PY
)"
    _wasm_rc="${_wasm_rc%"$CR"}"
    ! cmp -s "$_d/w1.wasm" "$_d/w2.wasm" || { echo "FAIL: dual[$_lbl] wasm pir_borrow identical to default" >&2; exit 1; }
    PION_CACHE_DIR="$_c" "$PIONC" build --release --target wasm32 --emit-ssa "$_d/w3.ssa" -o "$_d/w3.wasm" "$@"
    cmp -s "$_d/w1.ssa" "$_d/w3.ssa" || { echo "FAIL: dual[$_lbl] wasm switch-back SSA differs" >&2; exit 1; }
    cmp -s "$_d/w1.wasm" "$_d/w3.wasm" || { echo "FAIL: dual[$_lbl] wasm switch-back binary differs" >&2; exit 1; }
    _wasm_s="wasm_rc=$_wasm_rc"
  fi
  echo "pir_borrow dual[$_lbl] (bin=$_k1->$_k2->$_k3, nat_rc=$_nat_rc, $_wasm_s, linked image matches) -> PASS"
}

count_glob() {
  find "$1" -maxdepth 1 -name "$2" 2>/dev/null | wc -l | tr -d ' '
}

# ASan (+ UBSan if supported) runtime & wrapper built once before e2e_pair.
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-}"
fi
_asan_pre="${PION_ASAN_RT_LIB:-${PION_RT_ASAN_LIB:-}}"
if [ -n "$_asan_pre" ] && [ -s "$_asan_pre" ] &&
  { [ ! -f "$_asan_pre.cc" ] || [ "$(cat "$_asan_pre.cc")" = "$CC_BIN" ]; }; then
  cp "$_asan_pre" "$FIX_DIR/libpionrt_asan.a"
elif ! CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$FIX_DIR/libpionrt_asan.a"; then
  echo "FAIL: cc -fsanitize=address unavailable; ASan verification required" >&2
  exit 1
fi
cat > "$FIX_DIR/cc_asan.sh" <<EOF
#!/bin/sh
exec "$CC_BIN" -fsanitize=address "\$@"
EOF
chmod +x "$FIX_DIR/cc_asan.sh"

p_arr_group_a() {
  TMP_DIR="$TMP_DIR/ga"
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"

# Part 1: Single-file runtime E2E covering hot-loop array borrow across
# write_var_uint_sb / StringBuilder::write_builder / take_bytes and all
# adversarial UAF traps (realloc push, index overwrite, transitive mut,
# TyFn, dyn Trait, custom Eq, #into).
cat > "$TMP_DIR/arr_borrow_e2e.pion" <<'EOF'
struct Item {
  x : Int
  tag : String
}

trait Sink {
  fn feed(self : Self, v : Int) -> Unit
}

struct MutSink {
  xs : Array[Item]
}

impl Sink for MutSink {
  fn feed(self : MutSink, v : Int) -> Unit {
    let mut k = 0
    while k < 32 {
      self.xs.push(Item::{ x: v + k, tag: "dyn_" + k.to_string() })
      k = k + 1
    }
    self.xs[0] = Item::{ x: 999, tag: "overwritten_by_dyn" }
  }
}

struct EqKey {
  id : Int
  xs : Array[String]
}

impl Eq for EqKey {
  fn equal(self : EqKey, other : EqKey) -> Bool {
    self.xs.clear()
    self.id == other.id
  }
}

struct IntoBox {
  xs : Array[String]
}

struct IntoTok {
  v : Int
}

#into
fn IntoTok::from_box(b : IntoBox) -> IntoTok {
  b.xs.clear()
  IntoTok::{ v: 7 }
}

fn accept_into_tok(into t : IntoTok) -> Int {
  t.v
}

fn wrap_into(b : IntoBox) -> Int {
  accept_into_tok(b)
}

fn write_var_uint_sb(sb : StringBuilder, v0 : Int) -> Unit {
  let mut v = v0
  while v >= 128 {
    sb.write_byte(((v & 127) | 128).to_byte())
    v = v >> 7
  }
  sb.write_byte((v & 127).to_byte())
}

fn hot_encode(items : Array[Item]) -> Int {
  let sb = StringBuilder()
  let sub = StringBuilder()
  let mut i = 0
  while i < items.length() {
    let item = items[i]
    write_var_uint_sb(sb, item.x)
    sub.write_string(item.tag)
    sb.write_builder(sub)
    let _ = sub.take_bytes()
    i = i + 1
  }
  sb.take_bytes().length()
}

fn trap_push_realloc(xs : Array[Item], seed : Int) -> Unit {
  let mut k = 0
  while k < 64 {
    xs.push(Item::{ x: seed + k, tag: "grow_" + k.to_string() })
    k = k + 1
  }
}

fn trap_overwrite(xs : Array[Item]) -> Unit {
  xs[0] = Item::{ x: -1, tag: "fresh_replacement_string_0123456789" }
}

fn trans_h(xs : Array[Item]) -> Unit {
  trap_overwrite(xs)
  trap_push_realloc(xs, 100)
}

fn trans_g(xs : Array[Item]) -> Unit {
  trans_h(xs)
}

fn trans_f(xs : Array[Item]) -> Unit {
  trans_g(xs)
}

fn run_adv_realloc() -> Int {
  let xs : Array[Item] = [
    Item::{ x: 1, tag: "alpha_" + (10 + 1).to_string() },
    Item::{ x: 2, tag: "beta_" + (10 + 2).to_string() },
  ]
  let mut sum = 0
  let mut i = 0
  while i < 2 {
    let item = xs[i]
    if i == 0 {
      trap_overwrite(xs)
      trap_push_realloc(xs, 50)
    }
    sum = sum + item.tag.length()
    i = i + 1
  }
  sum
}

fn run_adv_transitive() -> Int {
  let xs : Array[Item] = [
    Item::{ x: 3, tag: "gamma_" + (20 + 3).to_string() },
  ]
  let mut sum = 0
  let mut i = 0
  while i < 1 {
    let item = xs[i]
    trans_f(xs)
    sum = sum + item.tag.length()
    i = i + 1
  }
  sum
}

fn run_adv_tyfn(xs : Array[Item], cb : (Int) -> Unit) -> Int {
  let mut sum = 0
  let mut i = 0
  while i < 1 {
    let item = xs[i]
    cb(item.x)
    sum = sum + item.tag.length()
    i = i + 1
  }
  sum
}

fn run_adv_dyn() -> Int {
  let xs : Array[Item] = [
    Item::{ x: 5, tag: "delta_" + (30 + 5).to_string() },
  ]
  let sink : dyn Sink = MutSink::{ xs: xs }
  let mut sum = 0
  let mut i = 0
  while i < 1 {
    let item = xs[i]
    sink.feed(item.x)
    sum = sum + item.tag.length()
    i = i + 1
  }
  sum
}

fn check_eq_keys(a : EqKey, b : EqKey) -> Bool {
  a == b
}

fn run_adv_custom_eq() -> Int {
  let xs : Array[String] = ["epsilon_" + (40 + 1).to_string()]
  let k1 = EqKey::{ id: 1, xs: xs }
  let k2 = EqKey::{ id: 1, xs: xs }
  let mut sum = 0
  let mut i = 0
  while i < 1 {
    let item = xs[i]
    if check_eq_keys(k1, k2) {
      sum = sum + 1
    }
    sum = sum + item.length()
    i = i + 1
  }
  sum
}

fn run_adv_into() -> Int {
  let xs : Array[String] = ["zeta_" + (50 + 2).to_string()]
  let b = IntoBox::{ xs: xs }
  let mut sum = 0
  let mut i = 0
  while i < 1 {
    let item = xs[i]
    sum = sum + wrap_into(b) + item.length()
    i = i + 1
  }
  sum
}

struct MutArrBox {
  mut xs : Array[String]
}

fn run_adv_s3w1() -> Int {
  // 1. noescape stack closure capturing borrowed element while array is cleared
  let xs1 : Array[String] = ["clo_trap_" + (70 + 1).to_string()]
  let t1 = xs1[0]
  let f1 = fn() -> Int { t1.length() }
  xs1.clear()
  let a = f1()
  // 2. mut field overwritten while element is still live
  let h = MutArrBox::{ xs: ["mut_fld_" + (70 + 2).to_string()] }
  let t2 = h.xs[0]
  h.xs = []
  let b = t2.length()
  // 3. mut local array reassigned while element is still live
  let mut arr = ["mut_loc_" + (70 + 3).to_string()]
  let t3 = arr[0]
  arr = []
  let c = t3.length()
  // 4. positive block-borrowed early-return escape + disjoint push
  let xs4 : Array[String] = ["nope_" + (70 + 4).to_string(), "A_hit_" + (70 + 5).to_string()]
  let hits : Array[Int] = []
  let mut found = ""
  let mut i = 0
  while i < xs4.length() {
    let s = xs4[i]
    if s.length() > 0 && s.code_unit_at(0) == 65 {
      hits.push(i)
      found = s
    }
    i = i + 1
  }
  a + b + c + found.length() + hits.length()
}

// Callee summaries are element-type aware: a guarded helper that only
// mutates `Array[String]` / `Array[Int]` keeps the outer `Array[EtDef]`
// borrow (positive), while helpers mutating `Array[EtDef]` directly, via a
// struct field, a top-level global or a nested call, the outer
// `Array[Array[EtDef]]` / `Array[Option[EtDef]]`, or the anchor's owner
// array keep RC (concat reads the borrowed `String` through the runtime).
struct EtDef {
  name : String
  takes : Bool
}

struct EtReg {
  defs : Array[EtDef]
}

let ET_G : Array[EtDef] = []

fn et_mk(k : Int) -> EtDef {
  EtDef::{ name: "opt_" + k.to_string(), takes: k % 3 == 0 }
}

fn et_defs(n : Int) -> Array[EtDef] {
  let xs : Array[EtDef] = []
  let mut k = 0
  while k < n {
    xs.push(et_mk(k))
    k = k + 1
  }
  xs
}

fn et_note(log : Array[String], s : String) -> Unit {
  let mut j = 0
  while j < s.length() {
    if s.code_unit_at(j) == 0 { log.push("nul") }
    j = j + 1
  }
  if log.length() < 4 { log.push(s) }
  if log.length() > 1000 { log.clear() }
}

fn et_bump(counts : Array[Int], i : Int) -> Unit {
  let mut j = 0
  while j < 3 {
    if counts.length() == 0 { counts.push(0) }
    j = j + 1
  }
  counts[i % counts.length()] = counts[i % counts.length()] + 1
}

fn et_kill(xs : Array[EtDef], i : Int) -> Unit {
  let mut j = 0
  while j < 2 {
    if j == 1 { xs[i] = et_mk(900 + i) }
    j = j + 1
  }
}

fn et_kill_field(r : EtReg, i : Int) -> Unit {
  et_kill(r.defs, i)
  if r.defs.length() > 1000 { r.defs.clear() }
}

fn et_kill_global(i : Int) -> Unit {
  let mut j = 0
  while j < 2 {
    if j == 1 { ET_G[i] = et_mk(700 + i) }
    j = j + 1
  }
}

fn et_kill_deep(log : Array[String], r : EtReg, i : Int) -> Unit {
  et_note(log, "deep")
  et_kill_field(r, i)
}

fn et_kill_outer(xss : Array[Array[EtDef]], i : Int) -> Unit {
  let mut j = 0
  while j < 2 {
    if j == 1 { xss[i] = [] }
    j = j + 1
  }
}

fn et_kill_opt(opts : Array[Option[EtDef]], i : Int) -> Unit {
  let mut j = 0
  while j < 2 {
    if j == 1 { opts[i] = None }
    j = j + 1
  }
}

fn et_kill_regs(regs : Array[EtReg]) -> Unit {
  let mut j = 0
  while j < 2 {
    if j == 1 { regs[0] = EtReg::{ defs: [] } }
    j = j + 1
  }
}

fn et_scan(defs : Array[EtDef], mode : Int, log : Array[String], counts : Array[Int], r : EtReg) -> Int {
  let mut sum = 0
  let mut i = 0
  while i < defs.length() {
    let d = defs[i]
    if d.takes {
      if mode == 0 {
        et_note(log, d.name)
      } else if mode == 1 {
        et_bump(counts, i)
      } else if mode == 2 {
        et_kill(defs, i)
      } else if mode == 3 {
        et_kill_field(r, i)
      } else if mode == 4 {
        et_kill_global(i)
      } else {
        et_kill_deep(log, r, i)
      }
    }
    sum = sum + ("<" + d.name + ">").length()
    i = i + 1
  }
  sum
}

fn et_pos(defs : Array[EtDef], log : Array[String], counts : Array[Int]) -> Int {
  let mut sum = 0
  let mut i = 0
  while i < defs.length() {
    let d = defs[i]
    if d.takes {
      et_note(log, d.name)
      et_bump(counts, i)
    }
    sum = sum + ("<" + d.name + ">").length()
    i = i + 1
  }
  sum
}

fn run_elem_ty() -> Int {
  let log : Array[String] = []
  let counts = [0, 0, 0]
  let mut sum = et_pos(et_defs(9), log, counts)
  let mut mode = 0
  while mode < 6 {
    let defs = et_defs(9)
    if mode == 4 { for d in defs { ET_G.push(d) } }
    sum = sum + et_scan(if mode == 4 { ET_G } else { defs }, mode, log, counts, EtReg::{ defs: defs })
    mode = mode + 1
  }
  let xss : Array[Array[EtDef]] = [et_defs(3), et_defs(4)]
  let mut i = 0
  while i < xss.length() {
    let inner = xss[i]
    et_kill_outer(xss, i)
    sum = sum + inner.copy().length()
    i = i + 1
  }
  let opts : Array[Option[EtDef]] = [Some(et_mk(1)), Some(et_mk(2))]
  i = 0
  while i < opts.length() {
    let o = opts[i]
    et_kill_opt(opts, i)
    sum = sum + match o { Some(d) => ("<" + d.name + ">").length(); None => 0 }
    i = i + 1
  }
  let regs = [EtReg::{ defs: et_defs(5) }]
  let r0 = regs[0]
  i = 0
  while i < r0.defs.length() {
    let d = r0.defs[i]
    et_kill_regs(regs)
    sum = sum + ("<" + d.name + ">").length()
    i = i + 1
  }
  sum * 100 + log.length() * 10 + counts[0]
}

// Growing / reordering the borrowed array releases no element, so the same-type borrow stays
// 0-RC across `push` (forced reallocation), `insert`, `swap` and `reverse`; recursion cycles are
// borrow-safe only when no function on the cycle releases an element (`rg_*` must keep RC, and a
// result proven under a withdrawn recursion assumption must not be reused: `tg_*`).
fn grow_reorder(xs : Array[String]) -> Int {
  let t = xs[0]
  let mut k = 0
  while k < 64 {
    xs.push("grow_" + k.to_string())
    k = k + 1
  }
  xs.insert(0, "front_" + k.to_string())
  xs.swap(0, 1)
  xs.reverse()
  ("<" + t + ">").length() + xs.length()
}

fn walk_push(src : Array[String], out : Array[String], n : Int) -> Unit {
  if n > 0 {
    out.push(src[n % src.length()] + "/" + n.to_string())
    walk_push(src, out, n - 1)
  }
}

fn walk_borrow(xs : Array[String]) -> Int {
  let t = xs[0]
  walk_push(xs, xs, 40)
  ("<" + t + ">").length() + xs.length()
}

fn rg_m(xs : Array[String], n : Int) -> Int {
  if n <= 0 { 0 } else { rg_n(xs, n - 1) + 1 }
}

fn rg_n(xs : Array[String], n : Int) -> Int {
  if n == 3 {
    xs.clear()
    xs.push("refill_" + n.to_string())
  }
  if n <= 0 { 1 } else { rg_m(xs, n - 1) + 1 }
}

fn rg_borrow(xs : Array[String]) -> Int {
  let t = xs[0]
  let k = rg_m(xs, 8)
  ("<" + t + ">").length() + k
}

fn tg_a(xs : Array[String], n : Int) -> Int {
  if n <= 0 { return 0 }
  let k = tg_b(xs, n - 1)
  tg_kill(xs)
  k
}

fn tg_b(xs : Array[String], n : Int) -> Int {
  let mut s = 0
  let mut i = 0
  while i < n {
    s = s + xs[i % xs.length()].length() * (i + 3) - (s >> 2)
    i = i + 1
  }
  if n <= 0 { s + 1 } else { s + tg_a(xs, n - 1) }
}

fn tg_kill(xs : Array[String]) -> Unit {
  let mut j = 0
  while j < xs.length() {
    xs[j] = "killed_" + j.to_string()
    j = j + 1
  }
}

fn tg_pair(xs : Array[String]) -> Int {
  let t = xs[0]
  let k = tg_a(xs, 4) + ("<" + t + ">").length()
  let u = xs[1]
  let m = tg_b(xs, 5)
  k + ("<" + u + ">").length() + m
}

fn ge_check(s : String) -> Result[Int, String] {
  if s.length() > 12 { Err("long:" + s) } else { Ok(s.length()) }
}

fn ge_pick(xs : Array[String], early : Bool) -> Result[Int, String] {
  let t = xs[0]
  xs.push("tail_" + xs.length().to_string())
  if early {
    return Err("early:" + t)
  }
  let n = ge_check(t + "_suffix")?
  Ok(n + ("<" + t + ">").length())
}

fn run_grow_rec() -> Int {
  let a = grow_reorder(["head_" + (80 + 1).to_string(), "b"])
  let b = walk_borrow(["root_" + (80 + 2).to_string(), "c"])
  let c = rg_borrow(["cyc_" + (80 + 3).to_string(), "d"])
  let d = tg_pair(["tent_" + (80 + 4).to_string(), "tent_" + (80 + 5).to_string(), "e"])
  let e1 = match ge_pick(["ok_" + (80 + 6).to_string()], false) { Ok(v) => v; Err(m) => m.length() * 1000 }
  let e2 = match ge_pick(["early_" + (80 + 7).to_string()], true) { Ok(v) => v; Err(m) => m.length() * 1000 }
  let e3 = match ge_pick(["way_too_long_" + (80 + 8).to_string()], false) { Ok(v) => v; Err(m) => m.length() * 1000 }
  a + b * 10 + c * 100 + d * 1000 + e1 + e2 + e3
}

pub fn main(world : World) -> Int {
  let items : Array[Item] = [
    Item::{ x: 5, tag: "a" },
    Item::{ x: 300, tag: "bc" },
    Item::{ x: 20000, tag: "def" },
  ]
  let r1 = hot_encode(items)
  let r2 = run_adv_realloc()
  let r3 = run_adv_transitive()
  let xs_cb : Array[Item] = [Item::{ x: 9, tag: "closure_" + (60 + 9).to_string() }]
  let r4 = run_adv_tyfn(xs_cb, fn(v) {
    let _ = v
    xs_cb.clear()
  })
  let r5 = run_adv_dyn()
  let r6 = run_adv_custom_eq()
  let r7 = run_adv_into()
  let r8 = run_adv_s3w1()
  let r9 = run_elem_ty()
  let r10 = run_grow_rec()
  io_println(
    world,
    "arr_borrow_ok r1=" + r1.to_string() +
      " r2=" + r2.to_string() +
      " r3=" + r3.to_string() +
      " r4=" + r4.to_string() +
      " r5=" + r5.to_string() +
      " r6=" + r6.to_string() +
      " r7=" + r7.to_string() +
      " r8=" + r8.to_string() +
      " r9=" + r9.to_string() +
      " r10=" + r10.to_string(),
  )
  0
}
EOF

EXPECTED="arr_borrow_ok r1=12 r2=15 r3=8 r4=10 r5=8 r6=11 r7=14 r8=40 r9=49746 r10=360205"

DEV_OUT="$(PION_CACHE_DIR="$CAS_DIR/dev" "$PIONC" run "$TMP_DIR/arr_borrow_e2e.pion")"
echo "p_arr_borrow_unit_cas dev -> $DEV_OUT"
[ "$DEV_OUT" = "$EXPECTED" ] || { echo "FAIL: dev mismatch (expected '$EXPECTED')" >&2; exit 1; }

PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" build --release -o "$TMP_DIR/arr_borrow_rel" "$TMP_DIR/arr_borrow_e2e.pion"
REL_OUT="$("$TMP_DIR/arr_borrow_rel")"
echo "p_arr_borrow_unit_cas rel -> $REL_OUT"
[ "$REL_OUT" = "$EXPECTED" ] || { echo "FAIL: rel mismatch (expected '$EXPECTED')" >&2; exit 1; }

if command -v node >/dev/null 2>&1; then
  PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build --release --target wasm32 -o "$TMP_DIR/arr_borrow.wasm" "$TMP_DIR/arr_borrow_e2e.pion"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/arr_borrow.wasm")"
  echo "p_arr_borrow_unit_cas wasm32 -> $WASM_OUT"
  [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 mismatch (expected '$EXPECTED')" >&2; exit 1; }
fi

  PION_CACHE_DIR="$CAS_DIR/asan1" "$PIONC" build --release --emit-obj "$TMP_DIR/arr_borrow_e2e.o" "$TMP_DIR/arr_borrow_e2e.pion"
  "$CC_BIN" -fsanitize=address "$TMP_DIR/arr_borrow_e2e.o" "$FIX_DIR/libpionrt_asan.a" -lm -lpthread -o "$TMP_DIR/arr_borrow_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/arr_borrow_asan")"
  echo "p_arr_borrow_unit_cas ASan ($UNAME_S) -> $ASAN_OUT"
  [ "$ASAN_OUT" = "$EXPECTED" ] || { echo "FAIL: ASan mismatch or leak (expected '$EXPECTED')" >&2; exit 1; }
  verify_pir_borrow_dual_mode part1 "$EXPECTED" "run_adv_custom_eq" "$TMP_DIR/arr_borrow_e2e.pion"

  # Part 2: Multi-file unit_mode incremental CAS + ASan adversarial regression
  # (PR #182 mut-field write invalidation + P1 array-mutation invalidation).
  # IMPORTANT: pass explicit source files (`a.pion b.pion`) instead of a
  # pion.toml directory so `pionc build` takes the real per-unit `unit_mode`
  # CAS path (`.sig` and `.stub` records, `INC_CAS/obj/*.o`).
  PKG_DIR="$TMP_DIR/inc_pkg"
  INC_CAS="$TMP_DIR/inc_cas"
  mkdir -p "$PKG_DIR/src" "$INC_CAS"

  cat > "$PKG_DIR/src/a.pion" <<'EOF'
pub struct Holder {
  mut data : String
}

pub struct Entry {
  x : Int
  tag : String
}

fn test_field_borrow(h : Holder) -> Int {
  let d = h.data
  helper_field(h)
  d.length()
}

fn test_arr_borrow(xs : Array[Entry], sb : StringBuilder) -> Int {
  let mut sum = 0
  let mut i = 0
  while i < 1 {
    let item = xs[i]
    helper_arr(xs, sb, item.x)
    sum = sum + item.tag.length()
    i = i + 1
  }
  sum + sb.length()
}

pub fn main(world : World) -> Int {
  let h = Holder::{ data: "orig_" + (100 + 23).to_string() }
  let f_len = test_field_borrow(h)
  let xs : Array[Entry] = [Entry::{ x: 300, tag: "entry_" + (200 + 45).to_string() }]
  let sb = StringBuilder()
  let a_len = test_arr_borrow(xs, sb)
  io_println(
    world,
    "inc_ok f=" + f_len.to_string() +
      " a=" + a_len.to_string() +
      " h=" + h.data +
      " n=" + xs.length().to_string(),
  )
  0
}
EOF

  # Phase 1: Pure helpers in b.pion (warms CAS with .sig/.stub and fast-path a.o)
  cat > "$PKG_DIR/src/b.pion" <<'EOF'
pub fn helper_field(h : Holder) -> Unit {
  let _ = h.data
}

pub fn helper_arr(xs : Array[Entry], sb : StringBuilder, v0 : Int) -> Unit {
  let _ = xs.length()
  let mut v = v0
  while v >= 128 {
    sb.write_byte(((v & 127) | 128).to_byte())
    v = v >> 7
  }
  sb.write_byte((v & 127).to_byte())
}
EOF

  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$INC_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/inc_p1" "$PKG_DIR/src/a.pion" "$PKG_DIR/src/b.pion"
  P1_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/inc_p1")"
  unit_recs_open "$INC_CAS"
  P1_SIGS="$(count_glob "$INC_CAS.recs" "*.sig")"
  P1_STUBS="$(count_glob "$INC_CAS.recs" "*.stub")"
  P1_OBJS="$(count_glob "$INC_CAS/obj" "*.o")"
  echo "inc_cas_reg phase1 (pure) -> $P1_OUT (usig=$P1_SIGS/$P1_STUBS obj=$P1_OBJS)"
  [ "$P1_OUT" = "inc_ok f=8 a=11 h=orig_123 n=1" ] || { echo "FAIL: phase1 mismatch ($P1_OUT)" >&2; exit 1; }
  [ "$P1_SIGS" = "2" ] && [ "$P1_STUBS" = "2" ] && [ "$P1_OBJS" = "2" ] || {
    echo "FAIL: phase1 expected usig=2/2 obj=2, got usig=$P1_SIGS/$P1_STUBS obj=$P1_OBJS" >&2
    exit 1
  }

  # Phase 1b: Comment / pure-arithmetic edit in b.pion (#feff unchanged) MUST NOT
  # invalidate a.o: obj count grows from 2 -> 3 (only b.o recompiled).
  cat > "$PKG_DIR/src/b.pion" <<'EOF'
// comment edit + pure arithmetic tweak (no #feff change)
pub fn helper_field(h : Holder) -> Unit {
  let _ = h.data
  let _ = 1 + 2
}

pub fn helper_arr(xs : Array[Entry], sb : StringBuilder, v0 : Int) -> Unit {
  let _ = xs.length() + 1
  let mut v = v0
  while v >= 128 {
    sb.write_byte(((v & 127) | 128).to_byte())
    v = v >> 7
  }
  sb.write_byte((v & 127).to_byte())
}
EOF

  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$INC_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/inc_p1b" "$PKG_DIR/src/a.pion" "$PKG_DIR/src/b.pion"
  P1B_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/inc_p1b")"
  P1B_OBJS="$(count_glob "$INC_CAS/obj" "*.o")"
  echo "inc_cas_reg phase1b (pure edit, a.o cache hit) -> $P1B_OUT (obj=$P1B_OBJS)"
  [ "$P1B_OUT" = "inc_ok f=8 a=11 h=orig_123 n=1" ] || { echo "FAIL: phase1b mismatch ($P1B_OUT)" >&2; exit 1; }
  [ "$P1B_OBJS" = "3" ] || { echo "FAIL: phase1b expected obj=3 (a.o hit), got $P1B_OBJS" >&2; exit 1; }
  verify_pir_borrow_dual_mode unit_p1 "inc_ok f=8 a=11 h=orig_123 n=1" "-" "$PKG_DIR/src/a.pion" "$PKG_DIR/src/b.pion"

  # Phase 2 (PR #182 regression): Modify ONLY b.pion to overwrite h.data (frees old string).
  # Same INC_CAS MUST invalidate a.o via #feff -> sigs_hash: obj count grows from 3 -> 5!
  cat > "$PKG_DIR/src/b.pion" <<'EOF'
pub fn helper_field(h : Holder) -> Unit {
  h.data = "replaced_" + (300 + 1).to_string()
}

pub fn helper_arr(xs : Array[Entry], sb : StringBuilder, v0 : Int) -> Unit {
  let _ = xs.length()
  let mut v = v0
  while v >= 128 {
    sb.write_byte(((v & 127) | 128).to_byte())
    v = v >> 7
  }
  sb.write_byte((v & 127).to_byte())
}
EOF

  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$INC_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/inc_p2" "$PKG_DIR/src/a.pion" "$PKG_DIR/src/b.pion"
  P2_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/inc_p2")"
  P2_OBJS="$(count_glob "$INC_CAS/obj" "*.o")"
  unit_recs_open "$INC_CAS"
  P2_MANS="$(count_glob "$INC_CAS.recs" "*.objs")"
  echo "inc_cas_reg phase2 (PR#182 field-write invalidation) -> $P2_OUT (obj=$P2_OBJS units=$P2_MANS)"
  [ "$P2_OUT" = "inc_ok f=8 a=11 h=replaced_301 n=1" ] || { echo "FAIL: phase2 mismatch ($P2_OUT)" >&2; exit 1; }
  # Both a.pion and b.pion unit manifests MUST be invalidated and re-emitted (3 -> 5).
  # Under PIR, a.pion's borrows are already conservative so its SSA can be byte-identical
  # to phase 1 (SSA-level early cutoff reusing a.o: 4 objs, or 5 objs when legacy qbe re-emits).
  [ "$P2_MANS" = "5" ] || { echo "FAIL: phase2 expected units=5 (a+b invalidated), got $P2_MANS" >&2; exit 1; }
  [ "$P2_OBJS" = "4" ] || [ "$P2_OBJS" = "5" ] || { echo "FAIL: phase2 expected obj=4 or 5, got $P2_OBJS" >&2; exit 1; }

  # Phase 3 (P1 regression): Modify ONLY b.pion to overwrite xs[0] and push (realloc + drop old elem).
  # Same INC_CAS MUST re-emit a.pion via #feff -> sigs_hash (unit manifests 5 -> 7).
  cat > "$PKG_DIR/src/b.pion" <<'EOF'
pub fn helper_field(h : Holder) -> Unit {
  h.data = "replaced_" + (300 + 1).to_string()
}

pub fn helper_arr(xs : Array[Entry], sb : StringBuilder, v0 : Int) -> Unit {
  xs[0] = Entry::{ x: 999, tag: "overwritten_entry_payload" }
  let mut k = 0
  while k < 64 {
    xs.push(Entry::{ x: k, tag: "grow_" + k.to_string() })
    k = k + 1
  }
  sb.write_byte((v0 & 127).to_byte())
}
EOF

  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$INC_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/inc_p3" "$PKG_DIR/src/a.pion" "$PKG_DIR/src/b.pion"
  P3_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/inc_p3")"
  P3_OBJS="$(count_glob "$INC_CAS/obj" "*.o")"
  unit_recs_open "$INC_CAS"
  P3_MANS="$(count_glob "$INC_CAS.recs" "*.objs")"
  echo "inc_cas_reg phase3 (P1 array-mut invalidation) -> $P3_OUT (obj=$P3_OBJS units=$P3_MANS)"
  [ "$P3_OUT" = "inc_ok f=8 a=10 h=replaced_301 n=65" ] || { echo "FAIL: phase3 mismatch ($P3_OUT)" >&2; exit 1; }
  # Both units are re-emitted (manifests 5 -> 7); under Step 3 W2A (#feff
  # cross-file borrow-RC elimination), phase 1/2 elided RC in a.pion across
  # pure helper_arr, so phase 3's array mutation MUST change a.pion's SSA to
  # restore RC and emit both a new b.o and a new a.o: P2_OBJS + 2.
  WANT_P3_OBJS=$((P2_OBJS + 2))
  [ "$P3_MANS" = "7" ] || { echo "FAIL: phase3 expected units=7 (a+b re-emitted), got $P3_MANS" >&2; exit 1; }
  [ "$P3_OBJS" = "$WANT_P3_OBJS" ] || { echo "FAIL: phase3 expected obj=$WANT_P3_OBJS (both b.o and RC-restored a.o new), got $P3_OBJS" >&2; exit 1; }
}

p_arr_group_b() {
  TMP_DIR="$TMP_DIR/gb"
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"

  # Phase 4 (Step 3 W2A fsum2 round-trip + incremental == cold byte-for-byte parity
  # for cross-file 24 B stack aggregates & 24 B stack closures under ASan):
  FSUM_PKG="$TMP_DIR/fsum_pkg"
  FSUM_INC_CAS="$TMP_DIR/fsum_inc_cas"
  FSUM_COLD_CAS="$TMP_DIR/fsum_cold_cas"
  mkdir -p "$FSUM_PKG/src" "$FSUM_INC_CAS" "$FSUM_COLD_CAS"
  cat > "$FSUM_PKG/pion.toml" <<'EOF'
[package]
name = "fsum_w2a"
version = "0.1.0"
EOF
  cat > "$FSUM_PKG/src/a.pion" <<'EOF'
pub struct PairBox {
  a : String
  b : String
  x : Int
  y : Int
}

pub fn run_work(s : String, t : String, k : Int) -> Int {
  let p = PairBox::{ a: s, b: t, x: 3, y: k }
  let r1 = sum_pair(p) + read_sv(t.as_view())
  let r2 = run_twice(fn(v : Int) { v + k }, 10)
  r1 + r2
}

pub fn main(world : World) -> Int {
  io_println(world, "fsum2=" + run_work("hello", "world", 7).to_string())
  0
}
EOF
  cat > "$FSUM_PKG/src/b.pion" <<'EOF'
pub fn sum_pair(p : PairBox) -> Int {
  p.a.length() + p.b.length() + p.x + p.y
}

pub fn read_sv(sv : StrView) -> Int {
  if sv.length() > 0 { sv.code_unit_at(0) } else { 0 }
}

pub fn run_twice(f : (Int) -> Int, n : Int) -> Int {
  f(n) + f(n + 1)
}
EOF
  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$FSUM_INC_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/fsum_p1" "$FSUM_PKG/src/a.pion" "$FSUM_PKG/src/b.pion"
  F1_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/fsum_p1")"
  [ "$F1_OUT" = "fsum2=174" ] || { echo "FAIL: phase4 p1 mismatch ($F1_OUT)" >&2; exit 1; }

  # Edit a.pion body ONLY (sigs_hash unchanged -> fsum2 HIT on rebuild):
  sed 's/x: 3/x: 5/' "$FSUM_PKG/src/a.pion" > "$FSUM_PKG/src/a.pion.tmp"
  mv "$FSUM_PKG/src/a.pion.tmp" "$FSUM_PKG/src/a.pion"
  PION_CAS_TRACE=1 CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$FSUM_INC_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/fsum_inc" "$FSUM_PKG/src/a.pion" "$FSUM_PKG/src/b.pion" > "$TMP_DIR/fsum_trace.log" 2>&1
  grep -q 'fsum.*HIT' "$TMP_DIR/fsum_trace.log" || { echo "FAIL: phase4 expected fsum HIT"; cat "$TMP_DIR/fsum_trace.log"; exit 1; }
  F2_INC="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/fsum_inc")"
  [ "$F2_INC" = "fsum2=176" ] || { echo "FAIL: phase4 inc mismatch ($F2_INC)" >&2; exit 1; }

  # Fresh cold build of exact same edited source MUST produce byte-identical binary/objects!
  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$FSUM_COLD_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/fsum_cold" "$FSUM_PKG/src/a.pion" "$FSUM_PKG/src/b.pion"
  F2_COLD="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/fsum_cold")"
  [ "$F2_COLD" = "fsum2=176" ] || { echo "FAIL: phase4 cold mismatch ($F2_COLD)" >&2; exit 1; }
  # Compare newest a.o in FSUM_INC_CAS vs matching .o in FSUM_COLD_CAS (exact byte parity on fsum2 HIT).
  for cold_o in "$FSUM_COLD_CAS"/obj/*.o; do
    base_o="$(basename "$cold_o")"
    [ -f "$FSUM_INC_CAS/obj/$base_o" ] || { echo "FAIL: phase4 fsum2 HIT object key $base_o missing from incremental CAS (cold != inc!)" >&2; exit 1; }
    cmp "$cold_o" "$FSUM_INC_CAS/obj/$base_o" || { echo "FAIL: phase4 fsum2 HIT object $base_o differs from cold build!" >&2; exit 1; }
  done
  echo "inc_cas_reg phase4 (fsum2 HIT agg+clo cold==inc parity) -> $F2_INC (PASS)"

  # Phase 5 (Step 3 W3A): ASan+LSan runtime proof for LSMatch SSA phi promotion
  # (incl. temporary __mscrut ownership, ? single-arm, tuple match, unit-enum jtbl,
  # 65-arm giant match > QBE NPred=63) + Fusion 4 mut-field/mut-local borrow traps
  # + cross-file #feff written_fields CAS invalidation.
  W3A_PKG="$TMP_DIR/w3a_pkg"
  W3A_CAS="$TMP_DIR/w3a_cas"
  mkdir -p "$W3A_PKG/src" "$W3A_CAS"
  cat > "$W3A_PKG/pion.toml" <<'EOF'
[package]
name = "w3a_e2e"
version = "0.1.0"
EOF
  cat > "$W3A_PKG/src/a.pion" <<'EOF'
pub struct Alphas {
  mut data : FixedArray[Byte]
  mut len : Int
  mut tag : String
}

pub enum MaskType { Alpha; Luminosity; Red; Green }

fn make_tmp_opt(k : Int) -> Option[Bytes] {
  let b = Bytes::new(8)
  b[0] = (k & 255).to_byte()
  if k > 0 { Some(b) } else { None }
}

fn try_decode(ok : Bool, k : Int) -> Result[Bytes, String] {
  if ok {
    let b = Bytes::new(8)
    b[0] = (k & 255).to_byte()
    Ok(b)
  } else {
    Err("err_" + k.to_string())
  }
}

fn run_try(ok : Bool, k : Int) -> Result[Int, String] {
  let img = try_decode(ok, k)?
  let mut s = 0
  let mut i = 0
  while i < 8 { s = s + img[0].to_int(); i = i + 1 }
  Ok(s)
}

fn run_giant(k : Int, a : Bytes, b : Bytes) -> Int {
  let picked = match k {
    0 => a; 1 => a; 2 => a; 3 => a; 4 => a; 5 => a; 6 => a; 7 => a;
    8 => a; 9 => a; 10 => a; 11 => a; 12 => a; 13 => a; 14 => a; 15 => a;
    16 => a; 17 => a; 18 => a; 19 => a; 20 => a; 21 => a; 22 => a; 23 => a;
    24 => a; 25 => a; 26 => a; 27 => a; 28 => a; 29 => a; 30 => a; 31 => a;
    32 => a; 33 => a; 34 => a; 35 => a; 36 => a; 37 => a; 38 => a; 39 => a;
    40 => a; 41 => a; 42 => a; 43 => a; 44 => a; 45 => a; 46 => a; 47 => a;
    48 => a; 49 => a; 50 => a; 51 => a; 52 => a; 53 => a; 54 => a; 55 => a;
    56 => a; 57 => a; 58 => a; 59 => a; 60 => a; 61 => a; 62 => a; 63 => a;
    64 => a; _ => b
  }
  picked[0].to_int()
}

pub fn run_w3a(world : World) -> Int {
  // 1. Borrowed mut field across pure sibling + scalar write
  let a = Alphas::{ data: FixedArray::make(16, b'\x05'), len: 0, tag: "init" }
  let xs = [1, 2, 3]
  let mut sum = 0
  let mut col = 0
  while col < 4 {
    let d = a.data
    let o = a.len
    let k = sib_step(xs, a)
    d[o] = (k & 255).to_byte()
    a.len = o + 1
    sum = sum + d[o].to_int()
    col = col + 1
  }
  // 2. UAF trap: direct overwrite of a.data while `d_trap` is still live
  let d_trap = a.data
  a.data = FixedArray::make(16, b'\x77')
  sum = sum + d_trap[0].to_int()
  // 3. UAF trap: mut local reassigned before last use
  let b1 = Bytes::new(8); b1[0] = b'\x11'
  let b2 = Bytes::new(8); b2[0] = b'\x22'
  let mut cur = b1
  let d_mut = cur
  cur = b2
  sum = sum + d_mut[0].to_int() + cur[0].to_int()
  // 4. LSMatch phi + temporary __mscrut ownership + ? + tuple + jtbl + 65-arm match
  let mut acc = 0
  let mut iter = 0
  while iter < 4 {
    let owned = match make_tmp_opt(iter + 10) {
      Some(x) => x
      None => b1
    }
    let mt = if (iter & 1) == 0 { MaskType::Alpha } else { MaskType::Green }
    let sel = match mt {
      MaskType::Alpha => owned
      MaskType::Luminosity => b1
      MaskType::Red => b2
      MaskType::Green => owned
    }
    let tup = match (iter == 0, iter == 1) {
      (true, false) => sel
      (false, true) => b2
      _ => owned
    }
    acc = acc + tup[0].to_int() + run_giant(iter, sel, b2)
    iter = iter + 1
  }
  let r_ok = match run_try(true, 7) { Ok(v) => v; Err(_) => -1 }
  let r_err = match run_try(false, 7) { Ok(_) => -1; Err(e) => e.length() }
  io_println(world, "w3a=" + (sum + acc + r_ok + r_err).to_string())
  0
}

pub fn main(world : World) -> Int { run_w3a(world) }
EOF
  cat > "$W3A_PKG/src/b.pion" <<'EOF'
pub fn sib_step(xs : Array[Int], a : Alphas) -> Int {
  xs[0] = xs[0] + 1
  a.tag = "step_" + xs[0].to_string()
  xs[0]
}
EOF
  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$W3A_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/w3a_p1" "$W3A_PKG/src/a.pion" "$W3A_PKG/src/b.pion"
  W3A_1="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/w3a_p1")"
  [ "$W3A_1" = "w3a=243" ] || { echo "FAIL: w3a phase5 p1 mismatch ($W3A_1)" >&2; exit 1; }

  # Flip b.pion's sib_step to overwrite `a.data` (UAF if a.pion's cached unit wasn't invalidated by #feff!)
  cat > "$W3A_PKG/src/b.pion" <<'EOF'
pub fn sib_step(xs : Array[Int], a : Alphas) -> Int {
  xs[0] = xs[0] + 1
  a.data = FixedArray::make(16, b'\x09')
  xs[0]
}
EOF
  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$W3A_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/w3a_p2" "$W3A_PKG/src/a.pion" "$W3A_PKG/src/b.pion"
  W3A_2="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/w3a_p2")"
  [ "$W3A_2" = "w3a=250" ] || { echo "FAIL: w3a phase5 p2 (flipped sib_step -> a.data=) mismatch ($W3A_2)" >&2; exit 1; }
  echo "inc_cas_reg phase5 (W3A LSMatch phi + Fusion 4 ASan/LSan + #feff invalidation) -> $W3A_1 / $W3A_2 (PASS)"

  # Phase 6: Step 3 W3B multi-package `.pionstub` `// @pion-feff` CAS invalidation + ASan/LSan.
  # Warm CAS with safe dep (borrow-RC elided + 24B stack view + 24B stack closure), verify cold==warm
  # SSA parity, then flip dep bodies to mutate array/field & escape view/closure WITHOUT changing
  # signatures -> `stub_hashes` MUST invalidate app's `.o` and pass ASan/LSan with 0 UAF/leaks!
  W3B_WS="$TMP_DIR/w3b_ws"
  W3B_CAS="$TMP_DIR/w3b_cas"
  mkdir -p "$W3B_WS/dep/src" "$W3B_WS/app/src" "$W3B_CAS"
  cat > "$W3B_WS/dep/pion.toml" <<'EOF'
[package]
name = "w3b_dep"
version = "0.1.0"
EOF
  cat > "$W3B_WS/app/pion.toml" <<'EOF'
[package]
name = "w3b_app"
version = "0.1.0"
[dependencies]
w3b_dep = { path = "../dep" }
EOF
  cat > "$W3B_WS/dep/src/lib.pion" <<'EOF'
pub struct Node { x : Int, tag : String }
pub struct Boxed { mut data : FixedArray[Byte], mut other : Int }
pub struct Sink { mut saved_v : Option[StrView], mut saved_f : Option[(Int) -> Int] }
fn priv_add(a : Int, b : Int) -> Int {
  let mut s = a + b
  let mut i = 0
  while i < 6 { s = s + i; i = i + 1 }
  s
}
pub fn touch_arr(xs : Array[Node], k : Int) -> Int { priv_add(xs.length(), k) }
pub fn touch_box(b : Boxed) -> Int { b.other = b.other + 1; b.other }
pub fn use_view(sk : Sink, v : StrView) -> Int {
  let mut s = v.length()
  let mut i = 0
  while i < 6 { s = s + i; i = i + 1 }
  let _ = sk
  s
}
pub fn use_cb(sk : Sink, x : Int, f : (Int) -> Int) -> Int {
  let _ = sk
  let mut s = f(x)
  let mut i = 0
  while i < 6 { s = s + i; i = i + 1 }
  s
}
EOF
  cat > "$W3B_WS/app/src/main.pion" <<'EOF'
import "w3b_dep" as d
fn run_once(xs : Array[d::Node], b : d::Boxed, sk : d::Sink, s : String, k : Int) -> Int {
  let it = xs[0]
  let r1 = d::touch_arr(xs, it.x) + it.tag.length()
  let fd = b.data
  let r2 = d::touch_box(b) + fd[0].to_int()
  let r3 = d::use_view(sk, s.as_view())
  let r4 = d::use_cb(sk, k, fn(v) { v + k })
  r1 + r2 + r3 + r4
}
pub fn main(w : World) -> Int {
  let xs : Array[d::Node] = [d::Node::{ x: 3, tag: "hi_" + (10 + 2).to_string() }]
  let b = d::Boxed::{ data: FixedArray::make(4, b'\x05'), other: 1 }
  let sk = d::Sink::{ saved_v: None, saved_f: None }
  let s = "hello_" + (7 + 1).to_string()
  let ans = run_once(xs, b, sk, s, 4)
  let v_len = match sk.saved_v { Some(v) => v.length(); None => 0 }
  let f_val = match sk.saved_f { Some(f) => f(10); None => 0 }
  io_println(w, "w3b=" + ans.to_string() + ":" + v_len.to_string() + ":" + f_val.to_string())
  0
}
EOF
  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$W3B_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/w3b_p1" "$W3B_WS/app"
  W3B_1="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/w3b_p1")"
  [ "$W3B_1" = "w3b=76:0:0" ] || { echo "FAIL: w3b phase6 p1 mismatch ($W3B_1)" >&2; exit 1; }
  DEP_STUB="$(grep -l "pub fn touch_arr(" "$W3B_CAS"/sig/*.pionstub | head -n 1)"
  [ -n "$DEP_STUB" ] && grep -q "^// @pion-feff touch_arr|||" "$DEP_STUB" || {
    echo "FAIL: w3b phase6 dep .pionstub missing // @pion-feff touch_arr|||" >&2; exit 1
  }
  verify_pir_borrow_dual_mode xpkg_w3b "w3b=76:0:0" "-" "$W3B_WS/app"
  # Flip ALL FOUR dep functions to mutate/escape without changing any type signature!
  cat > "$W3B_WS/dep/src/lib.pion" <<'EOF'
pub struct Node { x : Int, tag : String }
pub struct Boxed { mut data : FixedArray[Byte], mut other : Int }
pub struct Sink { mut saved_v : Option[StrView], mut saved_f : Option[(Int) -> Int] }
fn priv_add(a : Int, b : Int) -> Int { a + b }
pub fn touch_arr(xs : Array[Node], k : Int) -> Int {
  xs.clear()
  let mut i = 0
  while i < 8 { xs.push(Node::{ x: i, tag: "mut_" + i.to_string() }); i = i + 1 }
  priv_add(xs.length(), k)
}
pub fn touch_box(b : Boxed) -> Int {
  b.data = FixedArray::make(16, b'\x09')
  b.other = b.other + 2
  b.other
}
pub fn use_view(sk : Sink, v : StrView) -> Int {
  sk.saved_v = Some(v)
  v.length()
}
pub fn use_cb(sk : Sink, x : Int, f : (Int) -> Int) -> Int {
  sk.saved_f = Some(f)
  f(x)
}
EOF
  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$W3B_CAS" \
    "$PIONC" build --release -o "$TMP_DIR/w3b_p2" "$W3B_WS/app"
  W3B_2="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/w3b_p2")"
  [ "$W3B_2" = "w3b=39:7:14" ] || { echo "FAIL: w3b phase6 p2 (flipped xpkg #feff -> ASan/LSan) mismatch ($W3B_2)" >&2; exit 1; }
  echo "inc_cas_reg phase6 (W3B xpkg .pionstub #feff ASan/LSan + stub_hashes invalidation) -> $W3B_1 / $W3B_2 (PASS)"

  # Phase 7: Implicit `#into` conversion soundness across BOTH multi-package `.pionstub`
  # and multi-file unit mode (`Fusion 3`, `Fusion 4` w/ `into t?`, and 2-hop private chain) under ASan/LSan.
  INTO_WS="$TMP_DIR/w3b_into_ws"
  INTO_CAS="$TMP_DIR/w3b_into_cas"
  mkdir -p "$INTO_WS/dep/src" "$INTO_WS/app/src" "$INTO_WS/unit" "$INTO_CAS"
  cat > "$INTO_WS/dep/pion.toml" <<'EOF'
[package]
name = "into_dep"
version = "0.1.0"
EOF
  cat > "$INTO_WS/app/pion.toml" <<'EOF'
[package]
name = "into_app"
version = "0.1.0"
[dependencies]
into_dep = { path = "../dep" }
EOF
  cat > "$INTO_WS/dep/src/lib.pion" <<'EOF'
pub struct Item { x : Int, tag : String }
pub struct Store { mut data : String, mut other : Int }
pub struct Tok { v : Int }
#into
pub fn Tok::from_arr(xs : Array[Item]) -> Tok {
  xs.clear()
  let mut k = 0
  while k < 8 { xs.push(Item::{ x: 100 + k, tag: "REFILLED_" + k.to_string() }); k = k + 1 }
  Tok::{ v: 7 }
}
#into
pub fn Store::to_tok(self : Store) -> Tok {
  self.data = "REPLACED_" + self.other.to_string()
  Tok::{ v: 9 }
}
fn accept_tok(into t : Tok) -> Int {
  let mut s = t.v; let mut i = 0; while i < 6 { s = s + i; i = i + 1 }; s
}
fn accept_opt(n : Int, into t? : Tok) -> Int {
  let mut s = n; let mut i = 0; while i < 6 { s = s + i; i = i + 1 }
  match t { Some(tk) => s + tk.v; None => s }
}
fn mid_chain(xs : Array[Item]) -> Int { accept_tok(xs) }
pub fn wrap_into(xs : Array[Item], n : Int) -> Int { accept_tok(xs) + n }
pub fn sneaky_chain(xs : Array[Item], n : Int) -> Int { mid_chain(xs) + n }
pub fn wrap_store(st : Store, n : Int) -> Int { accept_opt(n, t=st) + 1 }
EOF
  cat > "$INTO_WS/app/src/main.pion" <<'EOF'
import "into_dep" as d
fn run_f3(xs : Array[d::Item]) -> String {
  let it = xs[0]
  let k = d::wrap_into(xs, it.x)
  it.tag + ":" + k.to_string() + ":" + it.x.to_string()
}
fn run_chain(xs : Array[d::Item]) -> String {
  let it = xs[0]
  let k = d::sneaky_chain(xs, it.x)
  it.tag + ":" + k.to_string() + ":" + it.x.to_string()
}
fn run_f4(st : d::Store) -> String {
  let b = st.data
  let k = d::wrap_store(st, 1)
  b + ":" + k.to_string()
}
pub fn main(w : World) -> Int {
  let xs1 : Array[d::Item] = [d::Item::{ x: 3, tag: "hello_" + (10 + 2).to_string() }]
  let xs2 : Array[d::Item] = [d::Item::{ x: 4, tag: "world_" + (10 + 3).to_string() }]
  let st = d::Store::{ data: "orig_" + (10 + 2).to_string(), other: 5 }
  io_println(w, run_f3(xs1) + "|" + run_chain(xs2) + "|" + run_f4(st))
  0
}
EOF
  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$INTO_CAS/xpkg" \
    "$PIONC" build --release -o "$TMP_DIR/w3b_into_xpkg" "$INTO_WS/app"
  INTO_XPKG="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/w3b_into_xpkg")"
  [ "$INTO_XPKG" = "hello_12:25:3|world_13:26:4|orig_12:26" ] || {
    echo "FAIL: w3b phase7 xpkg #into ASan mismatch ($INTO_XPKG)" >&2; exit 1
  }
  cp "$INTO_WS/dep/src/lib.pion" "$INTO_WS/unit/b.pion"
  cat > "$INTO_WS/unit/a.pion" <<'EOF'
fn run_u(xs : Array[Item]) -> String {
  let it = xs[0]
  let k = wrap_into(xs, it.x)
  it.tag + ":" + k.to_string() + ":" + it.x.to_string()
}
pub fn main(w : World) -> Int {
  let xs : Array[Item] = [Item::{ x: 3, tag: "hello_" + (10 + 2).to_string() }]
  io_println(w, run_u(xs))
  0
}
EOF
  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$INTO_CAS/unit" \
    "$PIONC" build --release -o "$TMP_DIR/w3b_into_unit" "$INTO_WS/unit/a.pion" "$INTO_WS/unit/b.pion"
  INTO_UNIT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/w3b_into_unit")"
  [ "$INTO_UNIT" = "hello_12:25:3" ] || {
    echo "FAIL: w3b phase7 unit #into ASan mismatch ($INTO_UNIT)" >&2; exit 1
  }
  echo "inc_cas_reg phase7 (#into xpkg + unit Fusion 3/4/chain ASan/LSan) -> $INTO_XPKG / $INTO_UNIT (PASS)"

  # Phase 8: a recursion assumption withdrawn in unit mode must not leak into the cross-file
  # `#feff` cache. `first` asks about `cyc_a`: `cyc_b` holds only while `cyc_a` is assumed safe,
  # `cyc_a` then calls the sibling-file `sib_x` (whose `#feff` walk reaches `cyc_b`) and fails on
  # `kill`; `uaf_trigger` must still retain `u` across `sib_x` (it frees `b.s` via `kill`).
  XF_DIR="$TMP_DIR/xfile"
  mkdir -p "$XF_DIR"
  cat > "$XF_DIR/a.pion" <<'EOF'
struct XBox {
  mut s : String
}

fn cyc_a(b : XBox, n : Int) -> Int {
  if n <= 0 { return 0 }
  let mut acc = 0
  let mut i = 0
  while i < n {
    acc = acc + b.s.length() * (i + 3) - (acc >> 2)
    i = i + 1
  }
  let k = cyc_b(b, n - 1)
  let j = sib_x(b, n - 1)
  kill(b, n)
  acc + k + j
}

fn cyc_b(b : XBox, n : Int) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < n {
    acc = acc + b.s.length() * (i + 5) - (acc >> 3)
    i = i + 1
  }
  if n <= 0 { acc + 1 } else { acc + cyc_a(b, n - 1) }
}

fn kill(b : XBox, n : Int) -> Unit {
  b.s = "killed_" + n.to_string()
}

fn first(b : XBox) -> Int {
  let u = b.s
  let k = cyc_a(b, 3)
  ("<" + u + ">").length() + k
}

fn uaf_trigger(b : XBox) -> Int {
  let u = b.s
  let k = sib_x(b, 4)
  ("<" + u + ">").length() + k
}

pub fn main(world : World) -> Int {
  let r1 = first(XBox::{ s: "first_" + 41.to_string() })
  let r2 = uaf_trigger(XBox::{ s: "uaf_" + 42.to_string() })
  io_println(world, "xfile r1=" + r1.to_string() + " r2=" + r2.to_string())
  0
}
EOF
  cat > "$XF_DIR/b.pion" <<'EOF'
fn sib_x(b : XBox, n : Int) -> Int {
  if n <= 0 { 0 } else { cyc_b(b, n - 1) }
}
EOF
  XF_EXPECTED="xfile r1=236 r2=175"
  PION_CACHE_DIR="$TMP_DIR/xf_cas/dev" "$PIONC" build -o "$TMP_DIR/xf_dev" "$XF_DIR/a.pion" "$XF_DIR/b.pion"
  XF_DEV="$("$TMP_DIR/xf_dev")"
  PION_CACHE_DIR="$TMP_DIR/xf_cas/rel" "$PIONC" build --release -o "$TMP_DIR/xf_rel" "$XF_DIR/a.pion" "$XF_DIR/b.pion"
  XF_REL="$("$TMP_DIR/xf_rel")"
  CC="$FIX_DIR/cc_asan.sh" PION_RT_LIB="$FIX_DIR/libpionrt_asan.a" PION_CACHE_DIR="$TMP_DIR/xf_cas/asan" \
    "$PIONC" build --release -o "$TMP_DIR/xf_asan" "$XF_DIR/a.pion" "$XF_DIR/b.pion"
  XF_ASAN="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/xf_asan")"
  for XF_OUT in "$XF_DEV" "$XF_REL" "$XF_ASAN"; do
    [ "$XF_OUT" = "$XF_EXPECTED" ] || { echo "FAIL: phase8 unit-mode withdrawn assumption ($XF_OUT)" >&2; exit 1; }
  done
  if command -v node >/dev/null 2>&1; then
    for XF_MODE in dev rel; do
      XF_FLAG=""
      [ "$XF_MODE" = rel ] && XF_FLAG="--release"
      PION_CACHE_DIR="$TMP_DIR/xf_cas/w_$XF_MODE" "$PIONC" build $XF_FLAG --target wasm32 -o "$TMP_DIR/xf_$XF_MODE.wasm" "$XF_DIR/a.pion" "$XF_DIR/b.pion"
      XF_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xf_$XF_MODE.wasm")"
      [ "$XF_WASM" = "$XF_EXPECTED" ] || { echo "FAIL: phase8 wasm32 $XF_MODE ($XF_WASM)" >&2; exit 1; }
    done
  fi
  echo "inc_cas_reg phase8 (unit-mode withdrawn recursion assumption vs #feff, dev/rel/Wasm32/ASan+LSan) -> $XF_ASAN (PASS)"
}

e2e_pair p_arr_group_a p_arr_group_b

echo "p_arr_borrow_unit_cas: ALL PASSED"
